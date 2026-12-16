import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../ide/terminal/terminal_colors.dart';
import '../../l10n/l10n.dart';

import 'package:bao_xterm/addons/addon_unicode_graphemes/unicode_grapheme_provider.dart';
import 'package:bao_xterm/common/buffer/cell_data.dart';
import 'package:bao_xterm/common/buffer/constants.dart';
import 'package:bao_xterm/common/buffer/types.dart';
import 'package:bao_xterm/common/types.dart';
import 'package:bao_xterm/headless/terminal.dart' as xterm;

import '../../theme/app_theme.dart';
import '../../theme/workbench_theme.dart' show WorkbenchColors, themeColors;
import '../derived_cache.dart';
import '../selection/chat_selection.dart';
import '../side_panel/file_open.dart';

/// What a command printed, as a terminal shows it: in color, and with what
/// it wrote over (a `\r` progress line, a line erased and printed again) as
/// it ended up.
///
/// Output that asks nothing of a terminal (no escape, `\r` or backspace)
/// comes back as it is, trimmed at the end. The rest goes through a headless
/// terminal wide and long enough to hold it, read back from its buffer.
/// Results are kept in a bounded, content-addressed cache: the key is the
/// output's content digest, the workspace scope and the theme, never the
/// output string itself; entries and accounted bytes are both limited, with
/// the least recently used dropped first. A new theme or another project
/// never hits another's entry.
const _defaultTerminalScope = '__default__';

TerminalOutput terminalOutput(
  String output, {
  String scope = _defaultTerminalScope,
}) {
  if (!output.contains('\x1b') &&
      !output.contains('\r') &&
      !output.contains('\b')) {
    return TerminalOutput._plain(output.trimRight());
  }
  // No workspace/project scope: do not put rendered output into the global
  // cross-project cache; render directly.
  if (scope.isEmpty) return _render(output);
  final colors = themeColors;
  final terminal = terminalColorTheme.value;
  if (!identical(colors, _cacheColors) ||
      !identical(terminal, _cacheTerminal)) {
    _terminalCache.clear();
    _terminalDigest.clear();
    _cacheColors = colors;
    _cacheTerminal = terminal;
    _themeSignature = _themeKey(colors, terminal);
  }
  final signature = _themeSignature ??= _themeKey(colors, terminal);
  if (_terminalDigestScope != scope) {
    _terminalDigest.clear();
    _terminalDigestScope = scope;
  }
  final key = ContentCacheKey(
    namespace: 'terminal-output',
    scope: scope,
    content: _terminalDigest.of(output),
    variant: signature,
  );
  if (_terminalCache.get(key) case final cached?) return cached;
  final result = _render(output);
  _terminalCache.put(key, result);
  return result;
}

/// A workspace scope for terminal output: its project root and folders on
/// its host. Two projects with the same output never share an entry.
String terminalOutputScope(BuildContext context) {
  final files = FileOpenScope.find(context);
  if (files == null) return '';
  return '${files.host ?? ''}|${files.root}|${files.roots.join('\u0000')}';
}

final _terminalCache = ContentAddressedCache<TerminalOutput>(
  namespace: 'terminal-output',
  maxEntries: 48,
  maxBytes: 4 << 20,
  sizeOf: _terminalOutputBytes,
);

const _defaultTerminalCacheEntries = 48;
const _defaultTerminalCacheBytes = 4 << 20;

final _terminalDigest = ContentDigestMemo();
String? _terminalDigestScope;

WorkbenchColors? _cacheColors;
TerminalColorTheme? _cacheTerminal;
String? _themeSignature;

String _themeKey(WorkbenchColors colors, TerminalColorTheme terminal) =>
    '${colors.theme.id}|${colors.theme.settingsId}|${colors.type.index}|'
    '${identityHashCode(colors)}|${identityHashCode(terminal)}';

int _terminalOutputBytes(TerminalOutput output) {
  // UTF-16 text, the runs that make it up, and the spans built from them.
  var bytes = output.text.length * 2 + 48;
  for (final run in output.runs) {
    bytes += run.text.length * 2 + 48;
  }
  if (output._spanBuilt) bytes += output.runs.length * 24;
  return bytes;
}

/// The bounded terminal-output cache, for the resource registry.
ContentAddressedCache<TerminalOutput> get terminalOutputCache => _terminalCache;

@visibleForTesting
int get debugTerminalOutputCacheEntries => _terminalCache.length;

@visibleForTesting
int get debugTerminalOutputCacheBytes => _terminalCache.bytes;

@visibleForTesting
int get debugTerminalOutputCacheHits => _terminalCache.hits;

@visibleForTesting
int get debugTerminalOutputCacheMisses => _terminalCache.misses;

@visibleForTesting
int get debugTerminalOutputCacheEvictions => _terminalCache.evictions;

@visibleForTesting
void debugClearTerminalOutputCache() {
  _terminalCache
    ..clear()
    ..resetStats();
  _cacheColors = null;
  _cacheTerminal = null;
  _themeSignature = null;
  _terminalDigest.clear();
  _terminalDigestScope = null;
}

@visibleForTesting
void debugSetTerminalOutputCacheLimits({int? maxEntries, int? maxBytes}) {
  _terminalCache
    ..maxEntries = maxEntries ?? _defaultTerminalCacheEntries
    ..maxBytes = maxBytes ?? _defaultTerminalCacheBytes
    ..trim();
}

/// The widest a line gets before it wraps (and is joined back).
const _maxColumns = 500;

/// The fewest columns: programs assume a screen at least this wide, e.g.
/// to move right.
const _minColumns = 80;

/// The terminal's rows: how far up a program can move to rewrite.
const _screenRows = 50;

/// The most lines kept; longer output keeps its end, as a terminal's
/// scrollback does.
const _maxLines = 10000;

/// The most cells the terminal holds (12 bytes each): very long output gets
/// fewer columns, its long lines wrapping and joined back.
const _maxCells = 1 << 20;

/// The step's own colors stand for the terminal's default ones: its text on
/// its box.
Color get _foreground => AppColors.textMuted;
Color get _background => AppColors.code;

/// The terminal's palette, the color theme's ([terminalColorTheme]).
List<Color> get _palette => terminalColorTheme.value.palette;

/// [output] written to a headless terminal and read back.
TerminalOutput _render(String output) {
  // One column per code unit of the longest line (two where it may be
  // wide, eight for a tab), so that nothing wraps that would not on a wide
  // screen.
  var lines = 1;
  var widest = 0;
  var width = 0;
  var total = 0;
  for (var i = 0; i < output.length; i++) {
    final unit = output.codeUnitAt(i);
    if (unit == 0x0A) {
      lines++;
      widest = math.max(widest, width);
      width = 0;
      continue;
    }
    final cells = unit == 0x09 ? 8 : (unit < 0x1100 ? 1 : 2);
    width += cells;
    total += cells;
  }
  widest = math.max(widest, width);
  final cols = math.min(
    widest.clamp(_minColumns, _maxColumns),
    math.max(_minColumns, _maxCells ~/ math.min(lines, _maxLines)),
  );
  final rows = math.min(lines, _screenRows);
  // Every line (the long ones wrapped), the screen on top: room for a clear
  // to push it up.
  final scrollback = math.min(lines + total ~/ cols, _maxLines);

  final terminal = xterm.Terminal(
    ITerminalOptions(
      cols: cols,
      rows: rows,
      scrollback: scrollback,
      // Agents' output has bare `\n`s.
      convertEol: true,
      // A clear keeps what was printed before it, as in VS Code.
      scrollOnEraseInDisplay: true,
      logLevel: 'off',
    ),
  );
  terminal.unicodeService
    ..register(UnicodeGraphemeProvider(true))
    ..activeVersion = '15-graphemes';
  try {
    terminal.writeSync(output);
    final buffers = terminal.buffers;
    return _output([
      ..._lines(buffers.normal),
      // Still on the alternate screen (a full-screen program cut short):
      // what it shows follows.
      if (buffers.active == buffers.alt) ..._lines(buffers.alt),
    ]);
  } finally {
    terminal.dispose();
  }
}

typedef _Style = ({
  Color? foreground,
  Color? background,
  bool bold,
  bool italic,
  bool underline,
  bool strikethrough,
});

/// [buffer]'s lines, rows that wrap joined, as pieces of one style each;
/// without the empty lines at the end.
List<List<(String, _Style)>> _lines(IBuffer buffer) {
  final lines = <List<(String, _Style)>>[];
  final cell = CellData();
  final rows = buffer.lines;
  for (var y = 0; y < rows.length; y++) {
    final row = rows.get(y)!;
    if (!row.isWrapped || lines.isEmpty) lines.add([]);
    final line = lines.last;
    // A row the next continues counts whole.
    final end = (y + 1 < rows.length && rows.get(y + 1)!.isWrapped)
        ? row.length
        : row.getTrimmedLength();
    var start = 0;
    while (start < end) {
      final fg = row.getFg(start);
      final bg = row.getBg(start);
      var stop = start + 1;
      while (stop < end &&
          (row.getWidth(stop) == 0 ||
              (row.getFg(stop) == fg && row.getBg(stop) == bg))) {
        stop++;
      }
      row.loadCell(start, cell);
      line.add((row.translateToString(false, start, stop), _styleOf(cell)));
      start = stop;
    }
  }
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines.removeLast();
  }
  return lines;
}

/// [cell]'s look as VS Code's terminal draws it: inverse swaps the colors
/// (the default ones too), bold brightens the first eight, a color too close
/// to what is behind it is moved to the minimum contrast (half of it for
/// dim text, and then not dimmed), dim halves the text's opacity and
/// invisible text is not seen. The step's own text color is left as it is.
_Style _styleOf(CellData cell) {
  final inverse = cell.isInverse() != 0;
  final bold = cell.isBold() != 0;
  final dim = cell.isDim() != 0;
  var foreground =
      _color(inverse ? cell.bg : cell.fg, bright: bold) ??
      (inverse ? _background : null);
  final background =
      _color(inverse ? cell.fg : cell.bg) ?? (inverse ? _foreground : null);
  var contrasted = false;
  if (foreground case final color?) {
    foreground = terminalContrast(
      color,
      background ?? _background,
      ratio: terminalMinimumContrastRatio / (dim ? 2 : 1),
    );
    contrasted = foreground != color;
  }
  if (cell.isInvisible() != 0) {
    foreground = const Color(0x00000000);
  } else if (dim && !contrasted) {
    foreground = (foreground ?? _foreground).withValues(alpha: 0.5);
  }
  return (
    foreground: foreground,
    background: background,
    bold: bold,
    italic: cell.isItalic() != 0,
    underline: cell.isUnderline() != 0,
    strikethrough: cell.isStrikethrough() != 0,
  );
}

/// The color of an attribute word, null for the default.
Color? _color(int word, {bool bright = false}) {
  switch (word & Attributes.cmMask) {
    case Attributes.cmP16:
    case Attributes.cmP256:
      final index = word & Attributes.pcolorMask;
      return _palette[bright && index < 8 ? index + 8 : index];
    case Attributes.cmRgb:
      return Color(0xFF000000 | (word & Attributes.rgbMask));
  }
  return null;
}

/// [lines] as runs of one style, trimmed at the end.
TerminalOutput _output(List<List<(String, _Style)>> lines) {
  final runs = <TerminalRun>[];
  final text = StringBuffer();
  _Style? style;
  void flush() {
    if (style case final style? when text.isNotEmpty) {
      runs.add(
        TerminalRun(
          text.toString(),
          foreground: style.foreground,
          background: style.background,
          bold: style.bold,
          italic: style.italic,
          underline: style.underline,
          strikethrough: style.strikethrough,
        ),
      );
    }
    text.clear();
  }

  for (var i = 0; i < lines.length; i++) {
    // A line break goes with whatever comes before it.
    if (i > 0) text.write('\n');
    for (final (piece, pieceStyle) in lines[i]) {
      if (pieceStyle != style && text.isNotEmpty) flush();
      style = pieceStyle;
      text.write(piece);
    }
    style ??= _plainStyle;
  }
  flush();

  while (runs.isNotEmpty) {
    final last = runs.removeLast();
    final trimmed = last.text.trimRight();
    if (trimmed.isEmpty) continue;
    runs.add(last._withText(trimmed));
    break;
  }
  return TerminalOutput._(runs);
}

const _Style _plainStyle = (
  foreground: null,
  background: null,
  bold: false,
  italic: false,
  underline: false,
  strikethrough: false,
);

/// What a command printed, as shown: [terminalOutput].
class TerminalOutput {
  TerminalOutput._(this.runs)
    : text = runs.map((run) => run.text).join(),
      styled = runs.any((run) => run.style != null);

  TerminalOutput._plain(this.text)
    : runs = [if (text.isNotEmpty) TerminalRun(text)],
      styled = false;

  /// The text shown, its lines joined with `\n`: what copying it gives.
  final String text;

  /// [text] in runs of one style each.
  final List<TerminalRun> runs;

  /// Whether any run has a style of its own; else [text] shows plain.
  final bool styled;

  /// [runs] as spans, over the step's style.
  late final TextSpan span = _buildSpan();

  bool _spanBuilt = false;

  TextSpan _buildSpan() {
    _spanBuilt = true;
    return TextSpan(
      children: [
        for (final run in runs) TextSpan(text: run.text, style: run.style),
      ],
    );
  }

  /// How many lines [text] has (at least one for non-empty text).
  int get lineCount => _lineCount ??= _countLines(0, text.length);
  int? _lineCount;

  int _countLines(int start, int end) {
    if (end <= start) return 0;
    var lines = 1;
    for (var i = start; i < end; i++) {
      if (text.codeUnitAt(i) == 0x0A) lines++;
    }
    return lines;
  }

  /// Whether the output is long enough that showing it as one paragraph
  /// would build an invisible subtree: it is shown a page at a time.
  bool get isLong =>
      lineCount > terminalOutputLazyLines ||
      text.length > terminalOutputLazyChars;

  /// Pages of [text] (with their spans built only when shown): at most
  /// [linesPerPage] lines and about [maxChars] characters each, cut only
  /// between lines so that copying pages joins back to [text] unchanged.
  List<TerminalOutputPage> pages({
    int linesPerPage = terminalOutputPageLines,
    int maxChars = terminalOutputPageChars,
  }) {
    final key = (linesPerPage, maxChars);
    if (_pagesCache[key] case final cached?) return cached;
    final pages = <TerminalOutputPage>[];
    var pageStart = 0;
    var linesInPage = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) != 0x0A) continue;
      linesInPage++;
      final chars = i + 1 - pageStart;
      if ((linesInPage >= linesPerPage || chars >= maxChars) &&
          i + 1 < text.length) {
        pages.add(TerminalOutputPage._(this, pageStart, i));
        pageStart = i + 1;
        linesInPage = 0;
      }
    }
    if (pageStart < text.length) {
      pages.add(TerminalOutputPage._(this, pageStart, text.length));
    }
    _pagesCache[key] = pages;
    return pages;
  }

  final Map<(int, int), List<TerminalOutputPage>> _pagesCache = {};

  TextSpan _spanBetween(int start, int end) {
    final children = <InlineSpan>[];
    var offset = 0;
    for (final run in runs) {
      final runEnd = offset + run.text.length;
      if (runEnd > start && offset < end) {
        final from = math.max(start, offset) - offset;
        final to = math.min(end, runEnd) - offset;
        if (to > from) {
          children.add(
            TextSpan(text: run.text.substring(from, to), style: run.style),
          );
        }
      }
      offset = runEnd;
      if (offset >= end) break;
    }
    return TextSpan(children: children);
  }
}

/// How many lines a [TerminalOutput] has before it is shown a page at a
/// time (and how many characters, for long lines).
const terminalOutputLazyLines = 500;
const terminalOutputLazyChars = 200000;

/// A page of a long [TerminalOutput]: a line range no paragraph builds
/// unless shown.
const terminalOutputPageLines = 200;
const terminalOutputPageChars = 64 * 1024;

/// One page of a long [TerminalOutput], its text and span made on first
/// use.
class TerminalOutputPage {
  TerminalOutputPage._(this._output, this.startChar, this.endChar);

  final TerminalOutput _output;
  final int startChar;
  final int endChar;

  String? _text;
  TextSpan? _span;

  /// The page's text, without the line break before the next page.
  String get text => _text ??= _output.text.substring(startChar, endChar);

  /// The page's runs as spans; built once shown.
  TextSpan get span => _span ??= _output._spanBetween(startChar, endChar);

  int get lineCount => _output._countLines(startChar, endChar);

  Widget build(TextStyle style) =>
      _output.styled ? Text.rich(span, style: style) : Text(text, style: style);
}

/// A long terminal output shown a page at a time: only the pages asked for
/// are built, the rest behind a "Show more" row that copies their text as
/// part of a selection. Scrolling stays the step's own.
///
/// With [followEnd] (a command still running) it starts at the last page,
/// the end it follows, and pages earlier ones in as asked: the newest
/// lines are what shows, as they were before.
class TerminalOutputView extends StatefulWidget {
  const TerminalOutputView(
    this.output, {
    super.key,
    required this.style,
    this.followEnd = false,
  });

  final TerminalOutput output;
  final TextStyle style;
  final bool followEnd;

  @override
  State<TerminalOutputView> createState() => _TerminalOutputViewState();
}

class _TerminalOutputViewState extends State<TerminalOutputView> {
  late List<TerminalOutputPage> _pages = widget.output.pages();
  late int _firstPage = widget.followEnd ? math.max(0, _pages.length - 1) : 0;
  late int _lastPage = widget.followEnd
      ? _pages.length
      : math.min(1, _pages.length);

  @override
  void didUpdateWidget(TerminalOutputView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final pages = widget.output.pages();
    final sameContent = oldWidget.output.text == widget.output.text;
    _pages = pages;
    if (!sameContent) {
      _firstPage = widget.followEnd ? math.max(0, pages.length - 1) : 0;
      _lastPage = widget.followEnd ? pages.length : math.min(1, pages.length);
      return;
    }
    if (widget.followEnd && !oldWidget.followEnd) {
      _firstPage = math.max(0, pages.length - 1);
      _lastPage = pages.length;
      return;
    }
    // Same output, e.g. a running command finishing (followEnd true -> false):
    // keep the visible page window instead of jumping back to page 0, so
    // finishing a followed log stays at its tail.
    final maxFirst = pages.isEmpty ? 0 : pages.length - 1;
    _firstPage = _firstPage.clamp(0, maxFirst);
    _lastPage = _lastPage.clamp(_firstPage, pages.length);
  }

  int _lines(int from, int to) =>
      _pages.skip(from).take(to - from).fold(0, (sum, p) => sum + p.lineCount);

  @override
  Widget build(BuildContext context) {
    final total = _pages.fold<int>(0, (lines, page) => lines + page.lineCount);
    final earlier = _firstPage > 0 ? _lines(0, _firstPage) : 0;
    final shownLines = _lines(_firstPage, _lastPage);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_firstPage > 0)
          _LogShowMore(
            fullText: widget.output.text,
            fromChar: 0,
            toChar: _pages[_firstPage].startChar - 1,
            label: '${context.l10n.sessionShowMore} ($earlier)',
            onShow: () => setState(() {
              _firstPage = math.max(0, _firstPage - 1);
            }),
          ),
        for (var i = _firstPage; i < _lastPage; i++)
          _pages[i].build(widget.style),
        if (_lastPage < _pages.length)
          _LogShowMore(
            fullText: widget.output.text,
            fromChar: _pages[_lastPage].startChar,
            label: '${context.l10n.sessionShowMore} (${total - shownLines})',
            onShow: () => setState(() {
              _lastPage = math.min(_pages.length, _lastPage + 1);
            }),
          ),
      ],
    );
  }
}

/// The "Show more" row while pages of a long output are hidden: its label
/// is a button, and as a selection leaf it copies every hidden line, so
/// selecting the whole step copies the whole output as before.
class _LogShowMore extends StatelessWidget {
  const _LogShowMore({
    required this.fullText,
    required this.fromChar,
    this.toChar,
    required this.label,
    required this.onShow,
  });

  final String fullText;
  final int fromChar;
  final int? toChar;
  final String label;
  final VoidCallback onShow;

  @override
  Widget build(BuildContext context) {
    return _LogTailLeafBox(
      fullText: fullText,
      fromChar: fromChar,
      toChar: toChar,
      child: Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: onShow,
          style: TextButton.styleFrom(
            foregroundColor: AppColors.textMuted,
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            minimumSize: const Size(0, 28),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(fontSize: 12),
          ),
          child: Text(label),
        ),
      ),
    );
  }
}

class _LogTailLeafBox extends SingleChildRenderObjectWidget {
  const _LogTailLeafBox({
    required this.fullText,
    required this.fromChar,
    this.toChar,
    required super.child,
  });

  final String fullText;
  final int fromChar;
  final int? toChar;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderLogTail(fullText, fromChar, toChar);

  @override
  void updateRenderObject(BuildContext context, _RenderLogTail renderObject) {
    renderObject
      ..fullText = fullText
      ..fromChar = fromChar
      ..toChar = toChar;
  }
}

class _RenderLogTail extends RenderProxyBox implements ChatTextLeafSource {
  _RenderLogTail(this._fullText, this._fromChar, this._toChar);

  String _fullText;
  int _fromChar;
  int? _toChar;
  String? _tail;

  set fullText(String value) {
    if (value == _fullText) return;
    _fullText = value;
    _tail = null;
  }

  set fromChar(int value) {
    if (value == _fromChar) return;
    _fromChar = value;
    _tail = null;
  }

  set toChar(int? value) {
    if (value == _toChar) return;
    _toChar = value;
    _tail = null;
  }

  String get tail => _tail ??= _fullText.substring(_fromChar, _toChar);

  @override
  ChatTextLeaf get chatTextLeaf => _LogTailLeaf(this);
}

class _LogTailLeaf implements ChatTextLeaf {
  _LogTailLeaf(this._render);

  final _RenderLogTail _render;

  @override
  RenderBox get box => _render;

  /// One placeholder character: in or out as a whole.
  @override
  String get text => '\uFFFC';

  @override
  String copyOf(int start, int end) => start < end ? _render.tail : '';

  @override
  String Function()? get richCopy => null;

  @override
  String richCopyOf(int start, int end) => copyOf(start, end);

  @override
  List<String Function()?> richPlaceholders() => const [];

  @override
  int positionAt(Offset local) => local.dx < _render.size.width / 2 ? 0 : 1;

  @override
  List<Rect> rectsFor(int start, int end) =>
      start < end ? [Offset.zero & _render.size] : const [];

  @override
  TextRange wordAt(int offset) => const TextRange(start: 0, end: 1);
}

/// A run of output in one style. A null color is the step's own: its text's,
/// or no background.
class TerminalRun {
  const TerminalRun(
    this.text, {
    this.foreground,
    this.background,
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strikethrough = false,
  });

  final String text;
  final Color? foreground;
  final Color? background;
  final bool bold;
  final bool italic;
  final bool underline;
  final bool strikethrough;

  /// Its style over the step's, null when it has none.
  TextStyle? get style {
    if (foreground == null &&
        background == null &&
        !bold &&
        !italic &&
        !underline &&
        !strikethrough) {
      return null;
    }
    return TextStyle(
      color: foreground,
      backgroundColor: background,
      fontWeight: bold ? FontWeight.bold : null,
      fontStyle: italic ? FontStyle.italic : null,
      decoration: underline || strikethrough
          ? TextDecoration.combine([
              if (underline) TextDecoration.underline,
              if (strikethrough) TextDecoration.lineThrough,
            ])
          : null,
    );
  }

  TerminalRun _withText(String text) => TerminalRun(
    text,
    foreground: foreground,
    background: background,
    bold: bold,
    italic: italic,
    underline: underline,
    strikethrough: strikethrough,
  );

  @override
  bool operator ==(Object other) =>
      other is TerminalRun &&
      other.text == text &&
      other.foreground == foreground &&
      other.background == background &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.strikethrough == strikethrough;

  @override
  int get hashCode => Object.hash(
    text,
    foreground,
    background,
    bold,
    italic,
    underline,
    strikethrough,
  );

  @override
  String toString() {
    final attributes = [
      if (foreground case final color?) 'foreground: $color',
      if (background case final color?) 'background: $color',
      if (bold) 'bold',
      if (italic) 'italic',
      if (underline) 'underline',
      if (strikethrough) 'strikethrough',
    ];
    return 'TerminalRun(${[jsonEncode(text), ...attributes].join(', ')})';
  }
}

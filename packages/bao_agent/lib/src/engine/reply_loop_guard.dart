import 'dart:convert';

// Ported in part from an MIT-licensed project's reply loop guard.
//
// A model can fall into a loop it never leaves: its thinking goes on as
// "Now." "Writing." "Go." "Let me write." "OK." ... with a word or two changing
// between rounds, until the reply's token limit. The guard reads the reply's
// thinking and text as they stream and says when either has become such a loop,
// so the stream can be ended with an error instead of running on.
//
// The reply is cut into units, its lines and sentences. A loop is a long run of
// units that are nearly all the same few: of the last [loopWindow] units of a
// channel, no more than [loopDistinct] different ones. Code, a table, a list or a
// log differ line to line in their names, numbers and cells, and a unit with no
// word and no emoji in it (a brace, a rule, a row of hex or numbers) is not
// counted at all. An emoji counts as a word. A loop with no break in it
// ("mcp mcp mcp ...", "🤯🤯🤯...") is read on its own once a unit grows to
// [_unitMost] characters. Such a run may also be marks alone, with no letter,
// digit or emoji (">>>>...", "✗ ✗ ✗ ..."); those are read as a loop only when
// one short piece repeats exactly, since a long line of a few marks can be a
// real answer (Morse code, a Brainfuck program).

/// Units of a channel looked at.
const int loopWindow = 256;

/// Most different units the window may hold and still be a loop; kept low so
/// ordinary repetitive output is further from the line.
const int loopDistinct = 16;

/// How long a unit grows without a break before it is taken whole.
const int _unitMost = 4096;

/// How much of a unit tells it apart.
const int _unitKept = 256;

/// Units cut at [_unitMost] in a row, each the same few words, that are a loop.
const int _runOnUnits = 3;

/// Most different words a run-on loop has.
const int _runOnDistinct = 8;

/// What a loop looked like when it was caught.
class ReplyLoopTrip {
  const ReplyLoopTrip({
    required this.thinking,
    required this.units,
    required this.window,
    required this.runOn,
  });

  /// The loop was in the thinking channel (else in the text).
  final bool thinking;

  /// The different units, the most frequent first (at most 40 characters
  /// each).
  final List<String> units;

  /// Units looked at; for a [runOn] loop, its length in characters.
  final int window;

  /// The loop had no break: [units] are its words.
  final bool runOn;

  ReplyLoopTrip _in({required bool thinking}) => ReplyLoopTrip(
    thinking: thinking,
    units: units,
    window: window,
    runOn: runOn,
  );
}

/// What the agent and the logs are told of a loop. Never carries more than a
/// few short quotes.
String replyLoopMessage(ReplyLoopTrip trip) {
  final what = trip.thinking ? 'thinking' : 'text';
  final quoted = [for (final unit in trip.units.take(6)) jsonEncode(unit)];
  if (trip.units.length > 6) quoted.add('...');
  return trip.runOn
      ? 'The reply was stopped: the model\'s $what was stuck in a loop, its '
            'last ${trip.window} characters the same few words over and over '
            'without a break (${quoted.join(' ')}), and would have run on to '
            'its output limit. Ask again.'
      : 'The reply was stopped: the model\'s $what was stuck in a loop, its '
            'last ${trip.window} lines and sentences all among the same '
            '${trip.units.length} (${quoted.join(' ')}), and would have run '
            'on to its output limit. Ask again.';
}

/// Reads one reply's stream events; one guard per physical attempt.
class ReplyLoopGuard {
  final UnitRun _think = UnitRun();
  final UnitRun _text = UnitRun();

  /// The reply has said something the agent acts on: text or a tool call.
  bool spoke = false;

  /// Takes one streamed event (as the API sends it); returns the loop the
  /// reply has become, if it has.
  ReplyLoopTrip? feed(Map<String, Object?> event) {
    switch (event['type']) {
      case 'content_block_start':
        final block = event['content_block'];
        if (block is Map &&
            (block['type'] == 'tool_use' ||
                block['type'] == 'server_tool_use' ||
                block['type'] == 'mcp_tool_use')) {
          spoke = true;
        }
      case 'content_block_delta':
        final delta = event['delta'];
        if (delta is! Map) return null;
        switch (delta['type']) {
          case 'thinking_delta':
            return _think
                .add('${delta['thinking'] ?? ''}')
                ?._in(thinking: true);
          case 'text_delta':
            final text = '${delta['text'] ?? ''}';
            if (text.trim().isNotEmpty) spoke = true;
            return _text.add(text);
          case 'input_json_delta':
            spoke = true;
        }
    }
    return null;
  }
}

class _UnitCount {
  _UnitCount(this.text, this.at);

  int n = 0;

  /// As it was first written, for the error to quote.
  final String text;

  /// When it first came, to quote them in order.
  final int at;
}

final RegExp _letter = RegExp(r'\p{L}', unicode: true);
final RegExp _digit = RegExp(r'\p{Nd}', unicode: true);
final RegExp _wordChar = RegExp(r'[\p{L}\p{Nd}_]', unicode: true);
final RegExp _space = RegExp(r'\s', unicode: true);
final RegExp _letterOrDigit = RegExp(r'[\p{L}\p{Nd}]', unicode: true);
final RegExp _visible = RegExp(r'\S', unicode: true);
final RegExp _unitTail = RegExp(r'[.!?。！？,，;；:：…\s]+$', unicode: true);

// The analyzer's pattern check does not know the property
// Extended_Pictographic; the VM's regexps do.

/// A word, or one emoji: the tokens a run-on loop is counted in.
final RegExp _token = RegExp(
  // ignore: valid_regexps
  r'[\p{L}\p{Nd}_]+|\p{Extended_Pictographic}',
  unicode: true,
);
// ignore: valid_regexps
final RegExp _pictograph = RegExp(r'\p{Extended_Pictographic}', unicode: true);

/// The units of one channel (thinking or text), cut as they arrive, and the
/// window of the last [loopWindow] of them.
class UnitRun {
  final StringBuffer _cur = StringBuffer();

  /// `_cur` ends in a sentence's stop: a space after it ends the unit.
  bool _stop = false;

  /// `_cur` has a letter, for a stop after it to end a sentence.
  bool _lettered = false;
  final List<String?> _ring = List<String?>.filled(loopWindow, null);
  int _n = 0;
  final Map<String, _UnitCount> _counts = {};

  /// Units in a row cut at [_unitMost], each the same few words over and over.
  int _runOn = 0;

  /// Takes the next piece of the channel; says whether it has become a loop.
  ReplyLoopTrip? add(String s) {
    for (final rune in s.runes) {
      final c = String.fromCharCode(rune);
      if (c == '\n' || (_stop && _space.hasMatch(c))) {
        final trip = _end();
        if (trip != null) return trip;
        continue;
      }
      _cur.write(c);
      if (c == '.' || c == '!' || c == '?') {
        // A sentence's stop, not a list's number (1.) or a decimal.
        _stop = _lettered;
      } else if (c == '。' || c == '！' || c == '？') {
        final trip = _end();
        if (trip != null) return trip;
        continue;
      } else {
        _stop = false;
        _lettered = _lettered || _letter.hasMatch(c);
      }
      if (_cur.length >= _unitMost) {
        final words = runOnWords(_cur.toString());
        if (words != null) {
          _runOn += 1;
          if (_runOn >= _runOnUnits) {
            return ReplyLoopTrip(
              thinking: false,
              units: words,
              window: _runOn * _unitMost,
              runOn: true,
            );
          }
        } else {
          _runOn = 0;
        }
        final trip = _end();
        if (trip != null) return trip;
      }
    }
    return null;
  }

  /// Takes the unit written so far; says whether the window has become a loop
  /// with it.
  ReplyLoopTrip? _end() {
    final raw = _cur.toString();
    if (raw.length < _unitMost) {
      // A break; a long unit before it that still runs on keeps the count.
      if (raw.length < _unitMost ~/ 8 || runOnWords(raw) == null) _runOn = 0;
    }
    _cur.clear();
    _stop = false;
    _lettered = false;
    final key = _unitKey(raw);
    if (key == null) return null;
    final slot = _n % loopWindow;
    if (_n >= loopWindow) {
      final old = _ring[slot];
      final count = old == null ? null : _counts[old];
      if (count != null && old != null) {
        count.n -= 1;
        if (count.n == 0) _counts.remove(old);
      }
    }
    _ring[slot] = key;
    var count = _counts[key];
    if (count == null) {
      final trimmed = raw.trim();
      final chars = trimmed.runes.toList();
      count = _UnitCount(
        chars.length > 40
            ? '${String.fromCharCodes(chars.take(40))}…'
            : trimmed,
        _n,
      );
      _counts[key] = count;
    }
    count.n += 1;
    _n += 1;
    if (_n < loopWindow || _counts.length > loopDistinct) return null;
    final all = _counts.values.toList()
      ..sort((a, b) => b.n != a.n ? b.n - a.n : a.at - b.at);
    return ReplyLoopTrip(
      thinking: false,
      units: [for (final entry in all) entry.text],
      window: loopWindow,
      runOn: false,
    );
  }
}

/// Whether [s], written with no break, is the same few words, emoji or marks
/// over and over, and which. A long line of prose, code, JSON, base64 or a
/// table row has many different words (its names, numbers and cells) or none;
/// marks alone count only as one short piece repeated exactly.
List<String>? runOnWords(String s) {
  final worded = _hasWordOrEmoji(s);
  // Otherwise marks alone (">>>", "⇒ ⇒", "✗ ✗"): no letter or digit, and not
  // blank.
  if (!worded && (_letterOrDigit.hasMatch(s) || !_visible.hasMatch(s))) {
    return null;
  }
  // One piece repeated: a word or a few with no space between.
  for (var p = 1; p <= 64 && 4 * p <= s.length; p += 1) {
    var i = p;
    while (i < s.length && s.codeUnitAt(i) == s.codeUnitAt(i - p)) {
      i += 1;
    }
    if (i == s.length) {
      return [s.substring(0, 3 * p < s.length ? 3 * p : s.length).trim()];
    }
  }
  if (!worded) return null;
  final counts = <String, int>{};
  var words = 0;
  for (final match in _token.allMatches(s.toLowerCase())) {
    final word = match[0]!;
    words += 1;
    counts[word] = (counts[word] ?? 0) + 1;
    if (counts.length > _runOnDistinct) return null;
  }
  // A few long words: not read as a loop.
  if (words * 32 < s.length) return null;
  final sorted = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return [for (final entry in sorted) entry.key];
}

/// What tells a unit apart, and whether it counts: its words, without case or
/// its closing stop. A unit with no word and no emoji in it is no sentence and
/// is left out.
String? _unitKey(String raw) {
  final s = raw.trim().replaceFirst(_unitTail, '');
  if (!_hasWordOrEmoji(s)) return null;
  final lower = s.toLowerCase();
  return lower.length > _unitKept ? lower.substring(0, _unitKept) : lower;
}

bool _hasWordOrEmoji(String s) => _hasWord(s) || _pictograph.hasMatch(s);

/// A run of letters with no digit in it (Now, Writing, 好), not 0x00, v2 or a
/// hash.
bool _hasWord(String s) {
  var letters = false;
  var digits = false;
  for (final rune in '$s '.runes) {
    final c = String.fromCharCode(rune);
    if (_wordChar.hasMatch(c)) {
      letters = letters || _letter.hasMatch(c);
      digits = digits || _digit.hasMatch(c);
      continue;
    }
    if (letters && !digits) return true;
    letters = false;
    digits = false;
  }
  return false;
}

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../encoding/encoding_detector.dart';
import '../encoding/text_encodings.dart';
import 'diff.dart';

/// A file as the agent last read or wrote it: what it held, and when it
/// was last changed then. An edit is refused when the file changed since.
class FileRecord {
  const FileRecord({
    required this.content,
    required this.modified,
    this.offset,
    this.limit,
    this.shownBy,
    this.shownByAliases = const [],
    this.observedAt,
  });

  final String content;
  final DateTime modified;

  /// The part read, when not all of it was.
  final int? offset;
  final int? limit;

  bool get partial => offset != null || limit != null;

  /// The Read call whose result showed it to the model, while that result
  /// is still in the conversation: a read the same again is not repeated.
  final String? shownBy;

  /// Other tool_use_ids whose Read results were shared with [shownBy] by
  /// in-flight single-flight: each is a real place the model was shown the
  /// same observation, so evidence may cite any of them.
  final List<String> shownByAliases;

  /// Whether [toolUseId] is one of the Read calls that showed this record.
  bool wasShownBy(String? toolUseId) =>
      toolUseId != null &&
      (shownBy == toolUseId || shownByAliases.contains(toolUseId));

  /// A record that also names [toolUseId] as a call whose result showed it.
  FileRecord alsoShownBy(String toolUseId) {
    if (toolUseId.isEmpty || shownBy == toolUseId) return this;
    if (shownByAliases.contains(toolUseId)) return this;
    return FileRecord(
      content: content,
      modified: modified,
      offset: offset,
      limit: limit,
      shownBy: shownBy,
      shownByAliases: [...shownByAliases, toolUseId],
      observedAt: observedAt,
    );
  }

  /// When this record was last produced by a Read call (evidence metadata).
  final DateTime? observedAt;

  /// SHA-256 of the content shown, used to trace evidence observations to
  /// the exact bytes the tool saw without persisting the content.
  String get contentDigest => sha256.convert(utf8.encode(content)).toString();

  /// This record, no longer in the conversation the model sees.
  FileRecord get unshown => shownBy == null
      ? this
      : FileRecord(
          content: content,
          modified: modified,
          offset: offset,
          limit: limit,
          observedAt: observedAt,
        );
}

/// The files an agent has read, by path.
class ReadFileState {
  final Map<String, FileRecord> _records = {};

  FileRecord? operator [](String path) => _records[path];

  void operator []=(String path, FileRecord record) => _records[path] = record;

  void remove(String path) => _records.remove(path);

  Iterable<String> get paths => _records.keys;

  void clear() => _records.clear();

  /// A state of its own that starts with what this one has read (a
  /// subagent's, which may change what its caller read).
  /// What it was shown is not in that agent's conversation.
  ReadFileState copy() => ReadFileState()
    .._records.addAll({
      for (final MapEntry(:key, :value) in _records.entries) key: value.unshown,
    });

  /// What was read is no longer in the conversation (compacted, rewound):
  /// the next read of it is given in full.
  void forgetShown() {
    for (final MapEntry(:key, :value) in _records.entries.toList()) {
      _records[key] = value.unshown;
    }
  }

  /// What is wrong with changing [path] now: not read, or changed since.
  /// Null when it may be changed.
  String? staleness(String path) {
    final record = _records[path];
    if (record == null) {
      return 'This file has not been read in this conversation: read it before '
          'changing it.';
    }
    final file = File(path);
    if (!file.existsSync()) return null;
    final modified = file.lastModifiedSync();
    if (modified.isAfter(record.modified)) {
      // Touched, not changed (a formatter that left it as it was): fine.
      if (!record.partial) {
        try {
          if (readText(file).text == record.content) return null;
        } on FileSystemException {
          // Said below.
        }
      }
      return 'The file has changed since it was read (the user, or a tool '
          'such as a formatter, touched it): read it again, then make the '
          'change.';
    }
    return null;
  }
}

/// A text file's content, its line endings made `\n`, and what it had.
class FileText {
  const FileText(this.text, {this.crlf = false, this.encoding = 'utf8'});

  final String text;

  /// Whether its lines ended `\r\n`: written back so.
  final bool crlf;

  /// Canonical encoding id from [TextEncodings] (e.g. `utf8`, `utf8bom`,
  /// `utf16le`, `utf16be`, `gbk`, `shiftjis`, …).
  final String encoding;

  /// [content] as it is to be written to a file read as this one was.
  List<int> encode(String content) {
    final text = crlf
        ? content.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n')
        : content;
    return TextEncodings.encode(text, encoding);
  }
}

/// [file]'s text in its detected encoding, its line endings made `\n`.
FileText readText(File file) => decodeText(file.readAsBytesSync());

FileText decodeText(List<int> bytes) {
  final decoded = decodeTextBytes(bytes);
  final crlf = decoded.text.contains('\r\n');
  return FileText(
    crlf ? decoded.text.replaceAll('\r\n', '\n') : decoded.text,
    crlf: crlf,
    encoding: decoded.encoding,
  );
}

/// Whether [bytes] (the start of a file) look like anything but text.
bool looksBinary(List<int> bytes) => isBinaryBytes(bytes);

/// [lines] numbered from [first]: each its number, a tab, the line.
String numberLines(List<String> lines, int first) {
  final out = StringBuffer();
  for (final (i, line) in lines.indexed) {
    if (i > 0) out.write('\n');
    out.write('${first + i}\t$line');
  }
  return out.toString();
}

/// The lines around the changes [hunks] made to [content] (after the
/// change), numbered: what the model is shown of its edit.
String snippetAround(String content, List<Hunk> hunks, {int maxLines = 60}) {
  final lines = content.split('\n');
  if (hunks.isEmpty) {
    return numberLines(lines.take(10).toList(), 1);
  }
  final first = hunks.first;
  final last = hunks.last;
  var from = (first.newStart - 1).clamp(0, lines.length);
  var to = (last.newStart - 1 + last.newLines).clamp(from, lines.length);
  if (from == to) {
    // A deletion left no new lines in the hunk (e.g. the whole text was
    // taken out): show where it was instead of the start of the file.
    from = (first.newStart - 4).clamp(0, lines.length);
    to = (first.newStart + 4).clamp(from, lines.length);
  }
  // A long change shown in part.
  final end = to - from > maxLines ? from + maxLines : to;
  return numberLines(lines.sublist(from, end), from + 1);
}

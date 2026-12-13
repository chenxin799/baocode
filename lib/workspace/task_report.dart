// The structured envelope a sub-conversation's report back carries, and
// the paging of its reply: a fixed header (who handed it work, where it
// stands, the user's own words, the criteria it was given, what it
// delivered and what evidence there is for that), then only the opening
// of its reply, with the rest read by `session_read` at a character
// offset. Field values and reply lines that would look like the header
// are escaped, so a reply cannot forge a header of its own.

import '../chat/chat_models.dart';

/// How much of a reply a report carries whole: about 300 tokens of plain
/// text. What follows is read with `session_read(session: …, offset: …)`
/// (see [replySlice] and [replyContinuation]).
const taskReportExcerptChars = 2000;

/// [reply] trimmed, cut from character [offset] (clamped to its length),
/// at most [max] characters: what reading continues at. [nextOffset] is
/// where the next page starts; past the end the text is empty and
/// [nextOffset] is the reply's length.
({String text, int totalChars, int nextOffset}) replySlice(
  String reply,
  int offset, {
  int max = taskReportExcerptChars,
}) {
  final trimmed = reply.trim();
  final start = offset.clamp(0, trimmed.length);
  final end = start + max > trimmed.length ? trimmed.length : start + max;
  return (
    text: trimmed.substring(start, end),
    totalChars: trimmed.length,
    nextOffset: end,
  );
}

/// Where a reply cut at [offset] of [totalChars] characters continues:
/// the pointer a truncated report ends with, naming the conversation
/// and the character offset its next page starts at.
String replyContinuation(String sessionId, int offset, int totalChars) {
  final id = sessionId.replaceAll('"', "'").replaceAll('\n', ' ');
  return '… (its reply continues: session_read(session: "$id", '
      'offset: $offset) — $totalChars chars in all)';
}

/// [value] on one line, for a header field: backslashes doubled first,
/// then line breaks and tabs written out, so nothing in it can start a
/// line of its own — least of all a forged `Status:` or `From:`.
String escapeTaskReportField(String value) => value
    .trim()
    .replaceAll(r'\', r'\\')
    .replaceAll('\r\n', r'\n')
    .replaceAll('\n', r'\n')
    .replaceAll('\r', r'\r')
    .replaceAll('\t', ' ');

/// [text] with every line that would read as a report header (or as the
/// continuation pointer) escaped with a leading backslash: the reply's
/// own words, kept, but unable to pose as the envelope around them.
String escapeForgedReportLines(String text) => text
    .split('\n')
    .map((line) => _reportLine.hasMatch(line) ? '\\$line' : line)
    .join('\n');

final _reportLine = RegExp(
  r'^(Task report:|From:|Status:|Session:|User words:|Done when:|'
  r'Delivered:|Evidence:|Its reply:|… \(its reply continues:)',
);

/// One header field's value: escaped, and cut at [max] characters.
String _field(String value, int max, {required String none}) {
  final escaped = escapeTaskReportField(value);
  if (escaped.isEmpty) return none;
  return escaped.length > max ? '${escaped.substring(0, max)}…' : escaped;
}

/// The fixed header of a task report: who handed the work [from], where
/// it [status] stands, the conversation it is [sessionId] of, the user's
/// words as given, what it had to satisfy ([doneWhen]), what it
/// delivered ([delivered], at most 50 named) and the [evidence] there
/// is (a machine precheck's outcome, an error). Every value is escaped
/// onto its own line (see [escapeTaskReportField]); absent ones say so
/// rather than vanish, so the fields are always all there.
String taskReportHeader({
  required String from,
  required String status,
  String? sessionId,
  required String userWords,
  required List<String> doneWhen,
  required List<String> delivered,
  required String evidence,
}) {
  const shown = 50;
  final criteria = doneWhen.isEmpty
      ? '- none given'
      : doneWhen.map((c) => _field(c, 300, none: '-')).join('; ');
  return [
    'Task report:',
    'From: ${_field(from, 200, none: '- unknown')}',
    'Status: ${_field(status, 200, none: '- unknown')}',
    if (sessionId != null && sessionId.isNotEmpty)
      'Session: ${escapeTaskReportField(sessionId)}',
    'User words: ${_field(userWords, 500, none: '- none given')}',
    'Done when: $criteria',
    'Delivered: ${delivered.isEmpty ? '- none' : [for (final path in delivered.take(shown)) escapeTaskReportField(path), if (delivered.length > shown) '… and ${delivered.length - shown} more'].join(', ')}',
    'Evidence: ${_field(evidence, 800, none: '- none')}',
  ].join('\n');
}

/// The latest message sent to the conversation [items] belong to: the
/// one its last reply answers.
UserMessageItem? lastIncomingMessage(Iterable<ChatItem> items) {
  UserMessageItem? found;
  for (final item in items) {
    if (item is UserMessageItem) found = item;
  }
  return found;
}

/// Who handed the work [items]' conversation last worked on: the agent
/// that sent its latest message (with its session, where known), the
/// user, or unknown where nothing was sent.
String taskReportFrom(Iterable<ChatItem> items) {
  final message = lastIncomingMessage(items);
  if (message == null) return 'unknown';
  final from = message.fromAgent;
  if (from == null) return 'user';
  final session = message.fromSession;
  return session == null ? from : '$from ($session)';
}

/// The user's words behind the latest message, as they were quoted to the
/// conversation doing the work; without such a quoting, the message
/// itself that its last reply answers (empty where there is none).
String taskReportUserWords(Iterable<ChatItem> items) {
  final text = lastIncomingMessage(items)?.text.trim() ?? '';
  final quoted = RegExp(
    r"The user's words, quoted verbatim:\s*([\s\S]*?)</system-reminder>",
  ).firstMatch(text);
  return (quoted?.group(1) ?? text).trim();
}

/// The completion criteria the latest message carried, as written; none
/// where it carried none.
List<String> taskReportDoneWhen(Iterable<ChatItem> items) {
  final text = lastIncomingMessage(items)?.text ?? '';
  final block = RegExp(
    r'Acceptance criteria[^:\n]*:\n([\s\S]*?)</system-reminder>',
  ).firstMatch(text);
  if (block == null) return const [];
  return [
    for (final line in block.group(1)!.split('\n'))
      if (line.trim().startsWith('- ')) line.trim().substring(2).trim(),
  ].where((criterion) => criterion.isNotEmpty).toList();
}

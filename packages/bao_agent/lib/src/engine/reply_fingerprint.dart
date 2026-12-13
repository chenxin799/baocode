/// A cross-turn double fingerprint of what the agent replied, so that
/// "the same sentence again, only the numbers moved" is caught before the
/// goal verifier is paid for another look.
///
/// Two SHA-256 hashes are kept, joined as `<loose>:<exact>`:
///
/// * `exact` — over the normalized reply (whitespace collapsed, trimmed,
///   lower-cased), numbers kept. Byte-identical replies share it.
/// * `loose` — the same normalized text with every number replaced by `#`,
///   so a reply that moved only in its counters still shares it.
///
/// Comparing two fingerprints gives three states ([ReplyFingerprintRelation]):
/// `exact` (both sides equal: a true repeat), `numbers_only` (only the
/// numbers moved: a counter ticking, e.g. "已跑 80 分钟" → "已跑 81 分钟",
/// which may be legitimate progress and must not be killed), and `different`.
/// The exact side is kept precisely so a numbers-only change is never
/// mistaken for a repeat.
///
/// Tool calls fingerprint as tool name + stable serialization of the
/// arguments (the canonical key the runaway reminder uses) + result text,
/// through the same double hash, so repeating the same call with the same
/// answer is an `exact` repeat while paging with a moving offset is only
/// `numbers_only`.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import '../util/json.dart';
import 'runaway_reminder.dart' show actionFingerprint;

/// How one reply fingerprint stands to the previous one.
enum ReplyFingerprintRelation {
  /// Both hashes match: the reply is the same, numbers included.
  exact('exact'),

  /// Only the number-insensitive hash matches: the same reply with
  /// different numbers — a counter moved, which is not a repeat.
  numbersOnly('numbers_only'),

  /// The replies differ beyond their numbers.
  different('different');

  const ReplyFingerprintRelation(this.wire);

  /// The name in a `goal_status` record or a log line.
  final String wire;
}

/// The double fingerprint of one reply or one turn segment:
/// `<number-insensitive sha256>:<exact sha256>`, both hex.
class ReplyFingerprint {
  const ReplyFingerprint(this.loose, this.exact);

  /// SHA-256 of the normalized reply with every number replaced by `#`.
  final String loose;

  /// SHA-256 of the normalized reply, numbers kept.
  final String exact;

  /// The wire form, `<loose>:<exact>`.
  String get wire => '$loose:$exact';

  /// Fingerprints [text] as reply prose: whitespace collapsed, trimmed,
  /// lower-cased; the loose side then has its numbers masked.
  factory ReplyFingerprint.ofText(String text) =>
      ReplyFingerprint._fromPrepared(normalizeReplyText(text));

  /// Fingerprints one tool call: its [name], the stable serialization of
  /// its [input] arguments (map keys sorted recursively, list order and
  /// values kept), and its [result] text. Case is preserved on this side —
  /// a path's case is meaning, unlike prose.
  factory ReplyFingerprint.ofToolCall({
    required String name,
    Object? input,
    String result = '',
    bool isError = false,
  }) {
    final payload =
        'tool:$name\n${actionFingerprint(input)}\n'
        '${isError ? 'error' : 'ok'}:${_collapseWhitespace(result)}';
    return ReplyFingerprint._fromPrepared(payload);
  }

  factory ReplyFingerprint._fromPrepared(String prepared) {
    String hash(String text) =>
        crypto.sha256.convert(utf8.encode(text)).toString();
    return ReplyFingerprint(
      hash(stripReplyNumbers(prepared)),
      hash(prepared),
    );
  }

  /// How this fingerprint stands to [previous]: `exact` when both sides
  /// match, `numbersOnly` when only the loose side matches, else
  /// `different`.
  ReplyFingerprintRelation relateTo(ReplyFingerprint previous) {
    if (exact == previous.exact) return ReplyFingerprintRelation.exact;
    if (loose == previous.loose) return ReplyFingerprintRelation.numbersOnly;
    return ReplyFingerprintRelation.different;
  }

  @override
  bool operator ==(Object other) =>
      other is ReplyFingerprint && other.wire == wire;

  @override
  int get hashCode => wire.hashCode;

  @override
  String toString() => wire;
}

/// [text] ready to fingerprint as prose: carriage returns gone, every
/// whitespace run one space, trimmed, lower-cased.
String normalizeReplyText(String text) =>
    _collapseWhitespace(text.replaceAll('\r\n', '\n')).toLowerCase();

/// [normalized] with every number masked by `#`: `80`, `1,234`, `1.5`,
/// `80%` → `#`, `#`, `#`, `#%`. Full-width digits count as digits.
/// Chinese numerals are left alone, so a reply that changed only there is
/// `different`, never a suspected repeat.
String stripReplyNumbers(String normalized) =>
    normalized.replaceAll(_numberPattern, '#');

final RegExp _numberPattern = RegExp(
  r'(?:[0-9０-９]+(?:,[0-9０-９]+)*(?:\.[0-9０-９]+)?|\.[0-9０-９]+)',
);

String _collapseWhitespace(String text) =>
    text.replaceAll(RegExp(r'\s+'), ' ').trim();

/// The fingerprint of the agent's own content in [messages] (as the API
/// takes them): its text blocks and its tool calls — name, stable argument
/// serialization and result — in order. User text is not the agent's reply
/// and is skipped; a tool result with no call in view is skipped with it.
/// Null when the messages hold no assistant text or tool call at all.
ReplyFingerprint? replyFingerprintOfMessages(
  List<Map<String, Object?>> messages,
) {
  final parts = <Object>[];
  final byId = <String, _CallPart>{};
  for (final message in messages) {
    final assistant = message['role'] == 'assistant';
    final content = message['content'];
    if (content is String) {
      if (assistant && content.trim().isNotEmpty) {
        parts.add('text:${normalizeReplyText(content)}');
      }
      continue;
    }
    for (final raw in asList(content)) {
      final block = asMap(raw);
      switch (block['type']) {
        case 'text' when assistant:
          final text = '${block['text'] ?? ''}';
          if (text.trim().isNotEmpty) {
            parts.add('text:${normalizeReplyText(text)}');
          }
        case 'tool_use' when assistant:
          final part = _CallPart('${block['name']}', asMap(block['input']));
          parts.add(part);
          final id = asString(block['id']);
          if (id != null) byId[id] = part;
        case 'tool_result':
          final part = byId[asString(block['tool_use_id'])];
          if (part != null) {
            part.isError = block['is_error'] == true;
            part.result = _resultText(block['content']);
          }
      }
    }
  }
  if (parts.isEmpty) return null;
  final payload = [
    for (final part in parts) part is String ? part : (part as _CallPart).render(),
  ].join('\n');
  return ReplyFingerprint._fromPrepared(payload);
}

String _resultText(Object? content) => switch (content) {
  final String text => text,
  final List<Object?> blocks => [
    for (final block in blocks)
      if (asMap(block)['type'] == 'text') '${asMap(block)['text']}',
  ].join('\n'),
  _ => '',
};

/// One tool call while its messages are read: its result comes later.
class _CallPart {
  _CallPart(this.name, this.input);

  final String name;
  final Map<String, Object?> input;
  String result = '';
  bool isError = false;

  String render() =>
      'tool:$name\n${actionFingerprint(input)}\n'
      '${isError ? 'error' : 'ok'}:${_collapseWhitespace(result)}';
}

/// What one observation found: how the reply stood to the last one, and
/// whether the consecutive-repeat streak reached the limit.
class ReplyFingerprintObservation {
  const ReplyFingerprintObservation({
    required this.relation,
    required this.streak,
    required this.limit,
    required this.fingerprint,
  });

  /// How this reply stood to the previous one (`exact` on the first).
  final ReplyFingerprintRelation relation;

  /// Consecutive replies with this exact fingerprint, this one included.
  /// A `numbers_only` or `different` reply restarts it at one.
  final int streak;

  /// The streak that breaks.
  final int limit;

  /// This reply's fingerprint.
  final ReplyFingerprint fingerprint;

  /// An `exact` repeat at the limit: the caller gives up instead of
  /// paying for another verifier call. `numbers_only` never breaks —
  /// a moving counter is progress until proven otherwise.
  bool get breaks =>
      relation == ReplyFingerprintRelation.exact && streak >= limit;
}

/// Counts consecutive exact repeats of the agent's reply across a goal's
/// checks, per goal condition.
///
/// [observeMessages] fingerprints only what was said since the observer's
/// last look (a message-count watermark), so asking twice with nothing new
/// in between observes nothing — a repeat needs a new reply that happens
/// to be the same. The first look under a condition only sets the
/// watermark. State is per tracker; [reset] clears it, as a goal ending
/// does in the engine.
class ReplyFingerprintTracker {
  ReplyFingerprintTracker({this.limit = defaultLimit}) : assert(limit >= 1);

  /// Consecutive exact repeats that break a goal by default.
  static const defaultLimit = 3;

  /// Consecutive `exact` repeats that break.
  final int limit;

  String? _condition;
  int _watermark = 0;
  ReplyFingerprint? _last;
  int _streak = 0;

  /// The current consecutive-exact streak (0 before any observation).
  int get streak => _streak;

  /// The last observed fingerprint, if any.
  ReplyFingerprint? get last => _last;

  /// Clears all state: the next condition starts its watermark afresh.
  void reset() {
    _condition = null;
    _watermark = 0;
    _last = null;
    _streak = 0;
  }

  /// Observes the reply [condition] was last checked on, fingerprinting
  /// only the messages since the last observation. Null when there is no
  /// new assistant content — including the first look under a condition,
  /// which only marks where "new" begins, and a look with no messages
  /// since the last one.
  ReplyFingerprintObservation? observeMessages(
    String condition,
    List<Map<String, Object?>> messages,
  ) {
    if (_condition != condition) {
      _condition = condition;
      _last = null;
      _streak = 0;
      _watermark = messages.length;
      return null;
    }
    // A rewound or compacted conversation can shrink under the watermark;
    // then the whole of it is the segment, observed once.
    final segment = _watermark <= messages.length
        ? messages.sublist(_watermark)
        : messages;
    _watermark = messages.length;
    final fingerprint = replyFingerprintOfMessages(segment);
    if (fingerprint == null) return null;
    return observeFingerprint(condition, fingerprint);
  }

  /// Observes one reply fingerprint under [condition]. A changed condition
  /// restarts the streak: one goal's repeats never count against the next.
  ReplyFingerprintObservation observeFingerprint(
    String condition,
    ReplyFingerprint fingerprint,
  ) {
    if (_condition != condition) {
      _condition = condition;
      _last = null;
      _streak = 0;
    }
    final relation = _last == null
        ? ReplyFingerprintRelation.different
        : fingerprint.relateTo(_last!);
    _streak = relation == ReplyFingerprintRelation.exact ? _streak + 1 : 1;
    _last = fingerprint;
    return ReplyFingerprintObservation(
      relation: relation,
      streak: _streak,
      limit: limit,
      fingerprint: fingerprint,
    );
  }
}

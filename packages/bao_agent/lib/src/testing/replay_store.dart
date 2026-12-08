/// Sanitized session recording and offline replay (see `testing.dart`).
///
/// A test records the model's turns as JSONL — one JSON object a line —
/// with [SessionSanitizer] washing out secrets, private paths and heavy
/// image payloads first. [FakeModel.fromJsonl] and [FakeApi.replay] then
/// play such a file back with no network, matching each request to its
/// recording by [ReplayEntry]'s fingerprint, or in order.
library;

import 'dart:convert';

/// One recorded model turn: its request's fingerprint and its answer.
///
/// `messages` counts the request's messages, `last_kind` names its last
/// block (`text` or `tool_result`) and `last_excerpt` sketches it; blank
/// fields fit any request. `blocks` holds the answer's content blocks —
/// `text`, `thinking` and `tool_use` shapes, as a `Reply` takes them —
/// with `stop_reason` and `usage`; `error` answers with an API error
/// instead.
class ReplayEntry {
  const ReplayEntry({
    this.messageCount = -1,
    this.lastKind = '',
    this.lastExcerpt = '',
    this.blocks = const [],
    this.stopReason,
    this.usage,
    this.requestId,
    this.error,
  });

  /// The request's message count, or -1 for any.
  final int messageCount;

  /// The request's last block kind, or '' for any.
  final String lastKind;

  /// A sketch of the request's last block, or '' for any.
  final String lastExcerpt;

  /// The answer's content blocks, as a `Reply` takes them.
  final List<Map<String, Object?>> blocks;

  /// Why the answer stopped, if not `end_turn`.
  final String? stopReason;

  /// What the answer spent, if kept.
  final Map<String, Object?>? usage;

  /// The answer's request id, if kept.
  final String? requestId;

  /// The API error answered instead, if any: `message`, `status` and
  /// `type`.
  final Map<String, Object?>? error;

  factory ReplayEntry.fromJson(Map<String, Object?> json) {
    return ReplayEntry(
      messageCount: (json['messages'] as num?)?.toInt() ?? -1,
      lastKind: '${json['last_kind'] ?? ''}',
      lastExcerpt: '${json['last_excerpt'] ?? ''}',
      blocks: [
        for (final block in (json['blocks'] as List?) ?? const [])
          if (block is Map) block.cast<String, Object?>(),
      ],
      stopReason: json['stop_reason'] as String?,
      usage: (json['usage'] as Map?)?.cast<String, Object?>(),
      requestId: json['request_id'] as String?,
      error: (json['error'] as Map?)?.cast<String, Object?>(),
    );
  }

  Map<String, Object?> toJson() {
    return {
      'messages': messageCount,
      'last_kind': lastKind,
      'last_excerpt': lastExcerpt,
      'blocks': blocks,
      'stop_reason': ?stopReason,
      'usage': ?usage,
      'request_id': ?requestId,
      'error': ?error,
    };
  }

  /// Whether the request [fingerprintOfRequest] describes fits this
  /// entry: blank fields fit anything, an excerpt fits when the
  /// request's sketch of its last block contains it.
  bool matches(int messageCount, String lastKind, String lastExcerpt) {
    if (this.messageCount >= 0 && this.messageCount != messageCount) {
      return false;
    }
    if (this.lastKind.isNotEmpty && this.lastKind != lastKind) {
      return false;
    }
    final want = this.lastExcerpt;
    return want.isEmpty || lastExcerpt.contains(want);
  }
}

/// What a request to the model looked like: its message count and a
/// sketch of its last block (a user text, or a tool result's summary).
/// Never any secret: excerpts are capped at [excerptLength].
({int messageCount, String lastKind, String lastExcerpt})
fingerprintOfRequest(Map<String, Object?> body) {
  final messages = body['messages'];
  final list = messages is List ? messages : const [];
  for (var i = list.length - 1; i >= 0; i--) {
    final message = list[i];
    if (message is! Map) continue;
    if (_lastBlock(message) case final found?) {
      return (
        messageCount: list.length,
        lastKind: found.$1,
        lastExcerpt: found.$2,
      );
    }
  }
  return (messageCount: list.length, lastKind: '', lastExcerpt: '');
}

/// How long a fingerprint's excerpt of a last block may be.
const excerptLength = 120;

/// The last block of [message] worth fingerprinting: its kind and a
/// short sketch of it.
(String, String)? _lastBlock(Map message) {
  final content = message['content'];
  if (content is String) return ('text', _short(content));
  if (content is! List) return null;
  for (var i = content.length - 1; i >= 0; i--) {
    final block = content[i];
    if (block is! Map) continue;
    switch (block['type']) {
      case 'tool_result':
        return ('tool_result', _short('${block['content']}'));
      case 'text':
        return ('text', _short('${block['text']}'));
    }
  }
  return null;
}

String _short(String text) {
  final trimmed = text.trim();
  if (trimmed.length <= excerptLength) return trimmed;
  return trimmed.substring(0, excerptLength);
}

/// The entries [jsonl] holds, one JSON object a line; blank lines are
/// skipped.
List<ReplayEntry> parseReplayJsonl(String jsonl) {
  return [
    for (final line in jsonl.split('\n'))
      if (line.trim().isNotEmpty)
        ReplayEntry.fromJson(
          (jsonDecode(line) as Map).cast<String, Object?>(),
        ),
  ];
}

/// [entries] as JSONL, one object a line.
String encodeReplayJsonl(List<ReplayEntry> entries) {
  final lines = [for (final entry in entries) jsonEncode(entry.toJson())];
  if (lines.isEmpty) return '';
  return '${lines.join('\n')}\n';
}

/// Washes recorded transcripts clean: secrets, private paths and heavy
/// image payloads (see [sanitizeText]).
class SessionSanitizer {
  SessionSanitizer({this.home, this.workspace});

  /// A login's home folder, shown as `/home`.
  final String? home;

  /// The recorded checkout, shown as `/workspace`.
  final String? workspace;

  /// [text] with secrets, private paths and heavy blobs redacted.
  String sanitizeText(String text) {
    var out = text;
    if (workspace case final root? when root.isNotEmpty) {
      out = out.replaceAll(root, '/workspace');
    }
    if (home case final root? when root.isNotEmpty) {
      out = out.replaceAll(root, '/home');
    }
    out = out.replaceAllMapped(
      _longBase64,
      (m) => '<base64 ${m[0]!.length} chars>',
    );
    out = out.replaceAll(_anthropicKey, '[REDACTED_ANTHROPIC_KEY]');
    out = out.replaceAll(_genericKey, '[REDACTED_KEY]');
    out = out.replaceAll(_googleKey, '[REDACTED_GOOGLE_KEY]');
    out = out.replaceAll(_githubToken, '[REDACTED_GITHUB_TOKEN]');
    out = out.replaceAllMapped(_bearer, (m) => 'Bearer [REDACTED]');
    out = out.replaceAllMapped(
      _credentialField,
      (m) => '${m[1]}[REDACTED]',
    );
    return out;
  }

  /// [json] with every string in it washed (see [sanitizeText]);
  /// credential fields are blanked outright.
  Map<String, Object?> sanitizeJson(Map<String, Object?> json) {
    return {
      for (final entry in json.entries)
        entry.key: _sanitizeValue(entry.key, entry.value),
    };
  }

  /// One JSONL [line] washed; lines that are not JSON are washed as
  /// plain text.
  String sanitizeLine(String line) {
    if (line.trim().isEmpty) return line;
    try {
      final decoded = jsonDecode(line.trim());
      if (decoded is Map) {
        return jsonEncode(
          sanitizeJson(decoded.cast<String, Object?>()),
        );
      }
    } on FormatException {
      // Not JSON: washed as text below.
    }
    return sanitizeText(line);
  }

  Object? _sanitizeValue(String key, Object? value) {
    if (value is String) {
      if (_secretKey.hasMatch(key)) return '[REDACTED]';
      return sanitizeText(value);
    }
    if (value is Map) {
      return {
        for (final entry in value.entries)
          '${entry.key}': _sanitizeValue(
            '${entry.key}',
            entry.value,
          ),
      };
    }
    if (value is List) {
      return [for (final item in value) _sanitizeLoose(item)];
    }
    return value;
  }

  Object? _sanitizeLoose(Object? value) {
    if (value is String) return sanitizeText(value);
    if (value is Map) {
      return {
        for (final entry in value.entries)
          '${entry.key}': _sanitizeValue(
            '${entry.key}',
            entry.value,
          ),
      };
    }
    if (value is List) {
      return [for (final item in value) _sanitizeLoose(item)];
    }
    return value;
  }

  /// A run of base64 long enough to be an image payload, not a token.
  static final _longBase64 = RegExp(r'[A-Za-z0-9+/]{512,}={0,2}');

  static final _anthropicKey = RegExp(r'sk-ant-[A-Za-z0-9\-_]{8,}');
  static final _genericKey = RegExp(r'sk-[A-Za-z0-9]{8,}');
  static final _googleKey = RegExp(r'AIza[A-Za-z0-9\-_]{20,}');
  static final _githubToken = RegExp(r'gh[pousr]_[A-Za-z0-9]{8,}');
  static final _bearer = RegExp(r'Bearer [A-Za-z0-9\-._~+/=]{8,}');

  /// `"authorization": "..."` and `"x-api-key": "..."` answers, in any
  /// case; the name kept, the secret dropped.
  static final _credentialField = RegExp(
    r'("(?:authorization|x-api-key)"\s*:\s*")[^"]*',
    caseSensitive: false,
  );

  /// Fields blanked outright, wherever they sit.
  static final _secretKey = RegExp(
    r'^(authorization|x-api-key|api[_-]?key)$',
    caseSensitive: false,
  );
}

/// Every line of [lines] washed (see [SessionSanitizer]).
List<String> sanitizeTranscriptLines(
  List<String> lines, {
  String? home,
  String? workspace,
}) {
  final sanitizer = SessionSanitizer(home: home, workspace: workspace);
  return [for (final line in lines) sanitizer.sanitizeLine(line)];
}

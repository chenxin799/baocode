/// The goal's verifier: an independent, read-only check that settles
/// whether a goal is met. Anything short of a provable `met` is fail-closed:
/// a strict parse, a timeout or an error all come back `inconclusive`, never
/// a silent pass.
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import '../hooks/hooks.dart';
import '../prompts/task_prompts.dart';
import '../util/cancel.dart';
import '../util/json.dart';

/// What a verifier may answer. Only [met] settles a goal as achieved.
enum VerdictKind {
  met('met'),
  notMet('not_met'),
  inconclusive('inconclusive');

  const VerdictKind(this.wire);

  /// The name in a verdict payload and a `goal_status` record.
  final String wire;

  static VerdictKind? fromWire(Object? value) {
    if (value is! String) return null;
    final wire = value.trim().toLowerCase();
    for (final kind in VerdictKind.values) {
      if (kind.wire == wire) return kind;
    }
    return null;
  }
}

/// The verifier's answer, strictly one of [VerdictKind.values].
class VerifierVerdict {
  const VerifierVerdict(
    this.kind, {
    this.reason = '',
    this.code,
    this.gaps = const [],
  });

  const VerifierVerdict.inconclusive(this.reason, {this.code})
    : kind = VerdictKind.inconclusive,
      gaps = const [];

  final VerdictKind kind;

  /// Why: the evidence for `met`, what is missing otherwise.
  final String reason;

  /// A machine-readable cause for `inconclusive` (`schema_error`, `timeout`,
  /// `verifier_error`, `empty_evidence`, `no_goal`).
  final String? code;

  /// What still stands between the evidence and `met`.
  final List<String> gaps;

  /// Only a strict `met` may settle a goal as achieved.
  bool get allowsSettlement => kind == VerdictKind.met;

  bool get isInconclusive => kind == VerdictKind.inconclusive;

  Map<String, Object?> toJson() => {
    'verdict': kind.wire,
    'reason': reason,
    if (code != null) 'code': code,
    if (gaps.isNotEmpty) 'gaps': gaps,
  };
}

/// Parses a verifier's [raw] answer into a strict verdict. Anything that is
/// not a well-formed verdict — empty, unparsable, an unknown or mistyped
/// `verdict`, a `met` with no reason, a payload that disagrees with itself —
/// is `inconclusive` with `code: schema_error`, never a pass. The legacy
/// `{"ok": …}` shape is read for compatibility, under the same strictness.
VerifierVerdict parseVerifierVerdict(String raw) {
  VerifierVerdict inconclusive(String why) =>
      VerifierVerdict.inconclusive(why, code: 'schema_error');

  if (raw.trim().isEmpty) {
    return inconclusive('The verifier answered nothing.');
  }
  final payload = extractJson(raw);
  if (payload.isEmpty) {
    return inconclusive('The verifier answered no verdict object.');
  }
  final reason = asText(payload['reason']) ?? '';
  final gaps = <String>[
    for (final gap in asList(payload['gaps']))
      if (gap is String && gap.trim().isNotEmpty) gap.trim(),
  ];

  final declared = payload.containsKey('verdict')
      ? VerdictKind.fromWire(payload['verdict'])
      : null;
  if (payload.containsKey('verdict') && declared == null) {
    return inconclusive('The verifier gave an unknown verdict.');
  }
  // The legacy shape, strictly boolean.
  final legacy = switch (payload['ok']) {
    true => VerdictKind.met,
    false => VerdictKind.notMet,
    _ => null,
  };
  if (payload.containsKey('ok') && legacy == null) {
    return inconclusive('The verifier gave a malformed verdict.');
  }
  if (declared != null && legacy != null && declared != legacy) {
    return inconclusive('The verifier disagreed with itself.');
  }
  final kind = declared ?? legacy;
  if (kind == null) return inconclusive('The verifier gave no verdict.');
  if (kind == VerdictKind.met && reason.isEmpty) {
    return inconclusive('The verifier called the goal met with no evidence.');
  }
  return VerifierVerdict(
    kind,
    reason: reason.isEmpty
        ? switch (kind) {
            VerdictKind.met => 'The goal is met.',
            VerdictKind.notMet => 'The goal is not met yet.',
            VerdictKind.inconclusive => 'The verifier gave no reason.',
          }
        : reason,
    gaps: kind == VerdictKind.notMet && gaps.isEmpty && reason.isNotEmpty
        ? [reason]
        : gaps,
  );
}

/// The gaps of a `not_met` verdict, normalized so that whitespace, order and
/// duplicates do not change the fingerprint: each item trimmed with internal
/// whitespace collapsed, empty items dropped, de-duplicated, then sorted.
List<String> normalizeGaps(Iterable<String> gaps) {
  final normalized = <String>{};
  for (final gap in gaps) {
    final collapsed = gap.trim().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.isNotEmpty) normalized.add(collapsed);
  }
  final sorted = normalized.toList()..sort();
  return sorted;
}

/// The SHA-256 fingerprint of the normalized gaps, hex encoded: the same
/// gaps in any whitespace, order or duplication give the same fingerprint.
String gapFingerprint(List<String> gaps) => crypto.sha256
    .convert(utf8.encode(jsonEncode(normalizeGaps(gaps))))
    .toString();

/// [GoalVerifierPort] over a [VerifierQuery]: one tool-less errand, bounded
/// by [timeout], under [cancel]. A timeout, an error or an empty answer is
/// `inconclusive` — the one result that can never settle a goal.
/// Cancellation itself propagates, as everywhere.
typedef VerifierQuery = Future<String> Function({
  required String system,
  required String prompt,
  CancelToken? cancel,
  int maxTokens,
});

abstract interface class GoalVerifierPort {
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  });
}

class QuickQueryGoalVerifier implements GoalVerifierPort {
  const QuickQueryGoalVerifier(
    this.query, {
    this.timeout = const Duration(seconds: 60),
    this.maxTokens = 600,
  });

  final VerifierQuery query;

  /// How long one verification may run before it is inconclusive.
  final Duration timeout;

  final int maxTokens;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    if (condition.trim().isEmpty) {
      return const VerifierVerdict.inconclusive(
        'No goal to verify.',
        code: 'no_goal',
      );
    }
    if (evidence.trim().isEmpty) {
      return const VerifierVerdict.inconclusive(
        'There is no evidence to verify against.',
        code: 'empty_evidence',
      );
    }
    final String answer;
    try {
      final Future<String> asked = query(
        system: goalCheckSystem,
        prompt: goalCheckPrompt(condition, evidence),
        cancel: cancel,
        maxTokens: maxTokens,
      );
      answer = await asked.timeout(timeout);
    } on Cancelled {
      rethrow;
    } on TimeoutException {
      return const VerifierVerdict.inconclusive(
        'The verifier did not answer in time.',
        code: 'timeout',
      );
    } on Object catch (error) {
      return VerifierVerdict.inconclusive(
        'The verifier failed: $error',
        code: 'verifier_error',
      );
    }
    return parseVerifierVerdict(answer);
  }
}

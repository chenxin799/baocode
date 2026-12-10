/// The goal's verifier: an independent, read-only check that settles
/// whether a goal is met, kept apart from the worker that did the work.
///
/// The worker's own say-so never settles a goal. Settlement goes through
/// [GoalVerifierPort.verify] with the restricted evidence of the *current*
/// goal (an AC1 proposal, once AC1 lands, is the same port's input), and
/// only a strict `met` verdict lets it through: an illegal, empty or
/// unknown payload, a timeout, an exception, or too little evidence is
/// all `inconclusive`, never `met` — fail-closed, not by prompt alone.
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import '../hooks/hooks.dart';
import '../prompts/task_prompts.dart';
import '../util/cancel.dart';
import '../util/json.dart';

/// What a verifier may answer. Only [met] settles anything.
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

/// The digest of a goal's condition, hex SHA-256: the same definition
/// AC1's `KernelGoal.objectiveDigestOf` uses (condition trimmed), so a
/// proposal minted against either binds identically after merge.
String objectiveDigestOf(String condition) =>
    crypto.sha256.convert(utf8.encode(condition.trim())).toString();

/// What a worker may propose about a goal, mirroring AC1's
/// `GoalProposalType` by name: a proposal never *is* met or failed,
/// only the verifier's verdict settles.
enum GoalProposalType {
  claimMet('claimMet'),
  claimFailed('claimFailed');

  const GoalProposalType(this.wire);

  final String wire;

  static GoalProposalType? fromWire(Object? value) {
    if (value is! String) return null;
    for (final type in GoalProposalType.values) {
      if (type.wire == value.trim()) return type;
    }
    return null;
  }
}

/// AC1's proposal as the verifier consumes it (`GoalCompletionProposal`,
/// same fields): bound to one goal instance, turn and epoch, carrying
/// [evidenceRefs] for the verifier to inspect — AC1 does not judge
/// evidence, and neither are the refs themselves evidence until an
/// [EvidenceResolver] resolves them to restricted summaries. The
/// worker's [note] rides along as a claim, never as evidence.
class GoalProposal {
  const GoalProposal({
    required this.goalId,
    required this.turnId,
    required this.epoch,
    required this.objectiveDigest,
    required this.proposalType,
    required this.evidenceRefs,
    this.note,
  });

  final String goalId;
  final String turnId;
  final int epoch;
  final String objectiveDigest;
  final GoalProposalType proposalType;

  /// Refs to evidence (test runs, tool results…), not the evidence
  /// itself: resolved through [EvidenceResolver] before use.
  final List<String> evidenceRefs;

  /// The worker's account. A claim, not evidence.
  final String? note;

  /// Malformed or legacy records parse to null, never throw (AC1's
  /// `tryFromJson` rule, mirrored here).
  static GoalProposal? tryFromJson(Map<String, Object?> json) {
    final type = GoalProposalType.fromWire(json['proposalType']);
    if (type == null) return null;
    final refs = json['evidenceRefs'];
    final epoch = json['epoch'];
    final goalId = json['goalId'];
    final turnId = json['turnId'];
    final digest = json['objectiveDigest'];
    if (goalId is! String ||
        turnId is! String ||
        digest is! String ||
        epoch is! num) {
      return null;
    }
    return GoalProposal(
      goalId: goalId,
      turnId: turnId,
      epoch: epoch.toInt(),
      objectiveDigest: digest,
      proposalType: type,
      evidenceRefs: refs is List
          ? [
              for (final ref in refs)
                if (ref is String) ref,
            ]
          : const [],
      note: json['note'] is String ? json['note'] as String : null,
    );
  }

  Map<String, Object?> toJson() => {
    'goalId': goalId,
    'turnId': turnId,
    'epoch': epoch,
    'objectiveDigest': objectiveDigest,
    'proposalType': proposalType.wire,
    'evidenceRefs': evidenceRefs,
    if (note != null) 'note': note,
  };

  /// Why this proposal does not bind to the goal identified by
  /// [goalId] and [condition] at [epoch] on turn [activeTurnId]
  /// (AC3's CAS fields, bound here as AC1's `rejectReason` does);
  /// null when it binds.
  String? rejectReason({
    required String? goalId,
    required String condition,
    required int epoch,
    String? activeTurnId,
  }) {
    if (goalId == null || goalId != this.goalId) {
      return 'goalId does not match the current goal';
    }
    if (epoch != this.epoch) {
      return 'epoch does not match the current goal';
    }
    if (objectiveDigest != objectiveDigestOf(condition)) {
      return 'objectiveDigest does not match the current goal';
    }
    if (activeTurnId == null || turnId != activeTurnId) {
      return 'turnId does not match the current turn';
    }
    return null;
  }

  bool bindsTo({
    required String? goalId,
    required String condition,
    required int epoch,
    String? activeTurnId,
  }) =>
      rejectReason(
        goalId: goalId,
        condition: condition,
        epoch: epoch,
        activeTurnId: activeTurnId,
      ) ==
      null;
}

/// Resolves [GoalProposal.evidenceRefs] to the restricted evidence
/// summaries a verdict may rest on (AC1 leaves resolution to AC2).
/// Null for a ref that resolves to nothing: an unresolvable ref is
/// missing evidence, never invented evidence.
typedef EvidenceResolver = String? Function(String ref);

/// What one verification runs on: the current goal and its restricted
/// evidence, and optionally the AC1 proposal for it.
class GoalVerificationRequest {
  const GoalVerificationRequest({
    required this.condition,
    this.evidence = const [],
    this.proposal,
    this.goalId,
    this.epoch = 0,
    this.activeTurnId,
    this.workerSelfReport,
  });

  /// The goal being checked.
  final String condition;

  /// Restricted evidence summaries (tool results, test output, diffs…).
  final List<String> evidence;

  /// AC1's proposal for [condition], when there is one.
  final GoalProposal? proposal;

  /// Identity of the current goal instance (AC1's `KernelGoal.goalId`;
  /// null on legacy goals, which no proposal can bind to).
  final String? goalId;

  /// The current goal's epoch (AC3's CAS counter).
  final int epoch;

  /// The turn a proposal must have been made on, when proposals are
  /// turn-bound (AC1); null skips the turn check.
  final String? activeTurnId;

  /// What the worker says it did. Carried for context only: it is never
  /// evidence, and alone it proves nothing.
  final String? workerSelfReport;

  bool get proposalBinds =>
      proposal?.bindsTo(
        goalId: goalId,
        condition: condition,
        epoch: epoch,
        activeTurnId: activeTurnId,
      ) ??
      false;

  /// The evidence the verdict may rest on: this request's, and the
  /// proposal's [GoalProposal.evidenceRefs] resolved through [resolve]
  /// when the proposal binds. The worker's [workerSelfReport] and the
  /// proposal's note are not in it, by construction.
  List<String> effectiveEvidence(EvidenceResolver? resolve) {
    final resolved = <String>[];
    if (proposalBinds && resolve != null) {
      for (final ref in proposal!.evidenceRefs) {
        if (resolve(ref) case final summary?) resolved.add(summary);
      }
    }
    return restrictEvidence([...evidence, ...resolved]);
  }
}

/// The verifier's answer, strictly one of [VerdictKind.values].
class VerifierVerdict {
  const VerifierVerdict(this.kind, {this.reason = '', this.gaps = const []});

  const VerifierVerdict.inconclusive(this.reason)
    : kind = VerdictKind.inconclusive,
      gaps = const [];

  final VerdictKind kind;

  /// Why: the evidence for `met`, what is missing otherwise.
  final String reason;

  /// What still stands between the evidence and `met` (`not_met` only,
  /// as far as the verdict named any).
  final List<String> gaps;

  /// Only a strict `met` may enter settlement.
  bool get allowsSettlement => kind == VerdictKind.met;

  bool get isInconclusive => kind == VerdictKind.inconclusive;

  Map<String, Object?> toJson() => {
    'verdict': kind.wire,
    'reason': reason,
    if (gaps.isNotEmpty) 'gaps': gaps,
  };
}

/// The settlement gate, stated once so no caller re-derives it: `met`
/// — and only `met` — may settle.
bool settlementAllowed(VerifierVerdict verdict) => verdict.allowsSettlement;

/// The port AC1/AC3 settle through: a proposal goes in, a strict verdict
/// comes out. Implementations fail closed: anything but a provable `met`
/// is `not_met` with its gaps, or `inconclusive`.
abstract interface class GoalVerifierPort {
  Future<VerifierVerdict> verify(
    GoalVerificationRequest request, {
    CancelToken? cancel,
  });
}

/// Answers one verifier prompt: the small-model errand of
/// [AgentSession.quickQuery], with no tools offered to it at all.
typedef VerifierQuery = Future<String> Function({
  required String system,
  required String prompt,
  CancelToken? cancel,
  int maxTokens,
});

/// The tools a verifier may be offered, were it run as an agent: the
/// reading ones only. Nothing that writes a file, runs a command,
/// dispatches work or ends a turn — the verifier settles nothing by
/// acting, only by answering. (The quickQuery verifier below is offered
/// no tools at all, which is stricter still.)
abstract final class VerifierToolPolicy {
  /// Tools that only read.
  static const allowedTools = {'Read', 'Glob', 'Grep', 'LS', 'NotebookRead'};

  static bool allows(String toolName) => allowedTools.contains(toolName);

  /// [offered] narrowed to the read-only tools, in their given order.
  static List<String> filter(Iterable<String> offered) => [
    for (final name in offered)
      if (allows(name)) name,
  ];
}

/// Caps evidence to the restricted summary the verifier may consume:
/// blanks dropped, at most [maxItems] items, at most [maxChars] in all.
List<String> restrictEvidence(
  Iterable<String> evidence, {
  int maxItems = 20,
  int maxChars = 40000,
}) {
  final restricted = <String>[];
  var chars = 0;
  for (final item in evidence) {
    final trimmed = item.trim();
    if (trimmed.isEmpty) continue;
    if (restricted.length >= maxItems || chars >= maxChars) break;
    final room = maxChars - chars;
    final kept = trimmed.length <= room ? trimmed : trimmed.substring(0, room);
    restricted.add(kept);
    chars += kept.length;
  }
  return restricted;
}

/// Parses a verifier's [raw] answer into a strict verdict. Anything
/// that is not a well-formed verdict — empty, unparsable, an unknown or
/// mistyped `verdict`, a `met` with no reason, a payload that disagrees
/// with itself — is `inconclusive`. The legacy `{"ok": …}` shape is
/// read for compatibility, under the same strictness.
VerifierVerdict parseVerifierVerdict(String raw) {
  VerifierVerdict inconclusive(String why) => VerifierVerdict.inconclusive(why);

  if (raw.trim().isEmpty) return inconclusive('The verifier answered nothing.');
  final payload = extractJson(raw);
  if (payload.isEmpty) {
    return inconclusive('The verifier answered no verdict object.');
  }
  final reason = asText(payload['reason']) ?? '';
  final gaps = switch (payload['gaps']) {
    final List gaps => restrictEvidence([
      for (final gap in gaps)
        if (gap is String) gap,
    ]),
    _ => const <String>[],
  };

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

/// [GoalVerifierPort] over a [VerifierQuery]: one tool-less errand,
/// bounded by [timeout], under [cancel]. A timeout, an error, or too
/// little evidence is `inconclusive` — the one result that can never
/// settle a goal. Cancellation itself propagates, as everywhere.
class QuickQueryGoalVerifier implements GoalVerifierPort {
  const QuickQueryGoalVerifier(
    this.query, {
    this.resolveEvidence,
    this.timeout = const Duration(seconds: 60),
    this.maxTokens = 600,
  });

  final VerifierQuery query;

  /// How the proposal's `evidenceRefs` resolve to summaries; null means
  /// refs resolve to nothing (missing evidence, never invented).
  final EvidenceResolver? resolveEvidence;

  /// How long one verification may run before it is inconclusive.
  final Duration timeout;

  final int maxTokens;

  @override
  Future<VerifierVerdict> verify(
    GoalVerificationRequest request, {
    CancelToken? cancel,
  }) async {
    final condition = request.condition.trim();
    if (condition.isEmpty) {
      return const VerifierVerdict.inconclusive('No goal to verify.');
    }
    if (request.proposal case final proposal? when !request.proposalBinds) {
      return VerifierVerdict.inconclusive(
        'The proposal does not bind to this goal: ${proposal.rejectReason(goalId: request.goalId, condition: condition, epoch: request.epoch, activeTurnId: request.activeTurnId)}',
      );
    }
    final evidence = request.effectiveEvidence(resolveEvidence);
    if (evidence.isEmpty) {
      // The worker's self-report, the proposal's note, unresolved refs,
      // and silence are not evidence.
      return const VerifierVerdict.inconclusive(
        'There is no evidence to verify against.',
      );
    }
    final String answer;
    try {
      final Future<String> asked = _ask(condition, evidence, cancel);
      answer = await (cancel?.guard(asked) ?? asked).timeout(timeout);
    } on Cancelled {
      rethrow;
    } on TimeoutException {
      return VerifierVerdict.inconclusive(
        'The verifier did not answer in time.',
      );
    } on Object catch (error) {
      return VerifierVerdict.inconclusive('The verifier failed: $error');
    }
    return parseVerifierVerdict(answer);
  }

  Future<String> _ask(
    String condition,
    List<String> evidence,
    CancelToken? cancel,
  ) => query(
    system: goalCheckSystem,
    prompt: goalCheckPrompt(condition, evidence.join('\n\n')),
    cancel: cancel,
    maxTokens: maxTokens,
  );
}

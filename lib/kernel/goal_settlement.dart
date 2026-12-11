// AC3: monotonic epoch + objective digest + conditional (CAS) settlement
// for a session goal.
//
// Binding rule: every worker proposal and verifier verdict is bound to
// (goalId, turnId, admitted epoch, objectiveDigest, active). A settlement
// lands only when all five still match the current goal; anything else is
// recorded as stale and never overwrites the current goal.
//
// Epoch is monotonic per goal lineage and bumps exactly on: objective
// change, reopen (met/failed -> active again), and a new execution
// generation (resume). Wait projections (permission, questionnaire,
// background tasks) and check-only updates never bump it. Event `seq` is
// only a dedupe cursor in the transcript and is never used as an epoch.
//
// Legacy migration: a goal kept before AC3 (JSONL `goal_status` records
// without epoch/digest) admits as epoch 0 with a digest computed from its
// condition text. The first AC3 mutation (change, reopen, resume) promotes
// it to epoch 1; epoch 0 bindings from before the upgrade therefore fail
// the CAS against any promoted goal, which is the safe direction.
//
// Persistence boundary: settlement is one synchronous step -- decide,
// then append exactly one ledger entry through [GoalAppend]. Callers that
// persist to JSONL append that entry as a single line in the same
// transaction as the state change; replaying the appended lines rebuilds
// the ledger (see [GoalSettlement.replay]). Nothing here does I/O.

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'kernel_types.dart';

/// Digest of an objective's exact text, hex SHA-256. Same definition as
/// AC1's `KernelGoal.objectiveDigestOf`, so a proposal minted against
/// either shape carries the same value after merge.
String objectiveDigest(String condition) =>
    sha256.convert(utf8.encode(condition)).toString();

/// The version a binding is admitted against: identity plus epoch plus
/// digest of the objective it was admitted for. Field names match AC1's
/// `GoalCompletionProposal` (`goalId`/`epoch`/`objectiveDigest`).
typedef GoalBinding = ({String goalId, int epoch, String objectiveDigest});

/// A binding minted for [condition] at [epoch]: the check a CAS compares
/// a returned proposal/verdict against.
GoalBinding bindingForObjective(
  String goalId,
  String condition, {
  int epoch = 0,
}) =>
    (goalId: goalId, epoch: epoch, objectiveDigest: objectiveDigest(condition));

/// Whether [b] is the binding of the goal ([goalId], [condition]) at
/// [epoch] right now, the goal being active. This is the whole CAS
/// predicate in one place; [GoalSettlement.settle] uses it internally.
bool bindingMatchesCurrent(
  GoalBinding b, {
  required String goalId,
  required String condition,
  required int epoch,
  required bool active,
}) =>
    active &&
    b.goalId == goalId &&
    b.epoch == epoch &&
    b.objectiveDigest == objectiveDigest(condition);

/// A worker's claim that the goal is met, admitted for one turn.
typedef GoalProposal = ({
  String proposalId,
  String turnId,
  GoalBinding binding,
});

/// The verifier's judgment on a [GoalProposal].
typedef GoalVerdict = ({
  String verdictId,
  String proposalId,
  String turnId,
  GoalBinding binding,
  bool met,
  String? reason,
});

enum GoalSettlementOutcome {
  /// CAS passed; the goal is now met (or failed).
  settled,

  /// This verdictId already settled this goal: idempotent no-op.
  duplicate,

  /// Epoch, digest, goal, turn, or state no longer matches: recorded,
  /// goal untouched.
  stale,

  /// No such proposal was admitted (or it was for another turn).
  unknownProposal,
}

/// One appended ledger line. [kind] is `proposal`, `settled`, `duplicate`,
/// or `stale` (with [staleReason]); a stale/duplicate line is the audit
/// trace of a late packet and changes no goal state.
typedef GoalLedgerEntry = ({
  String kind,
  String? goalId,
  String? turnId,
  int? epoch,
  String? objectiveDigest,
  String? proposalId,
  String? verdictId,
  bool? met,
  String? staleReason,
  String? condition,
});

/// Appends one ledger entry; must be atomic with the state change it
/// records (one JSONL line, flushed, per settlement attempt).
typedef GoalAppend = void Function(GoalLedgerEntry entry);

Map<String, Object?> ledgerEntryToJson(GoalLedgerEntry e) => {
  'type': 'baocode_goal_ledger',
  'kind': e.kind,
  if (e.goalId != null) 'goalId': e.goalId,
  if (e.turnId != null) 'turnId': e.turnId,
  if (e.epoch != null) 'epoch': e.epoch,
  if (e.objectiveDigest != null) 'objectiveDigest': e.objectiveDigest,
  if (e.proposalId != null) 'proposalId': e.proposalId,
  if (e.verdictId != null) 'verdictId': e.verdictId,
  if (e.met != null) 'met': e.met,
  if (e.staleReason != null) 'staleReason': e.staleReason,
  if (e.condition != null) 'condition': e.condition,
};

GoalLedgerEntry ledgerEntryFromJson(Map<String, Object?> json) => (
  kind: json['kind'] as String? ?? '',
  goalId: json['goalId'] as String?,
  turnId: json['turnId'] as String?,
  epoch: (json['epoch'] as num?)?.toInt(),
  objectiveDigest: json['objectiveDigest'] as String?,
  proposalId: json['proposalId'] as String?,
  verdictId: json['verdictId'] as String?,
  met: json['met'] as bool?,
  staleReason: json['staleReason'] as String?,
  condition: json['condition'] as String?,
);

/// The goal's settlement state: one lineage, monotonic epoch, CAS writes.
class GoalSettlement {
  GoalSettlement({GoalAppend? append}) : _append = append ?? _ignore;

  static void _ignore(GoalLedgerEntry _) {}

  final GoalAppend _append;
  final List<GoalLedgerEntry> history = [];

  String? _goalId;
  String? _condition;
  int _epoch = 0;
  GoalState _state = GoalState.failed; // no goal until admitted
  bool _hasGoal = false;
  bool _legacy = false;
  final Map<String, GoalProposal> _proposals = {};
  final Set<String> _settledVerdicts = {};

  bool get hasGoal => _hasGoal;
  String? get goalId => _goalId;
  String? get condition => _condition;
  int get epoch => _epoch;
  GoalState get state => _state;
  bool get isActive => _hasGoal && _state == GoalState.active;
  String get currentDigest => objectiveDigest(_condition ?? '');
  GoalBinding get binding =>
      (goalId: _goalId ?? '', epoch: _epoch, objectiveDigest: currentDigest);

  void _record(GoalLedgerEntry e) {
    history.add(e);
    _append(e);
  }

  /// Sets (or replaces) the objective. A changed condition, or setting
  /// after a terminal state, is a reopen: epoch bumps and state reactivates.
  /// Re-setting the same condition while active keeps the epoch.
  GoalBinding setObjective(String goalId, String condition) {
    final cond = condition.trim();
    final sameGoal = _hasGoal && _goalId == goalId;
    final changed = !sameGoal || _condition != cond;
    if (!_hasGoal) {
      _goalId = goalId;
      _condition = cond;
      _epoch = 0;
      _hasGoal = true;
    } else if (changed || _state != GoalState.active || _legacy) {
      _goalId = goalId;
      _condition = cond;
      _epoch += 1;
      _legacy = false;
    }
    _state = GoalState.active;
    _record((
      kind: 'set',
      goalId: _goalId,
      turnId: null,
      epoch: _epoch,
      objectiveDigest: currentDigest,
      proposalId: null,
      verdictId: null,
      met: null,
      staleReason: null,
      condition: _condition,
    ));
    return binding;
  }

  /// Admits a pre-AC3 goal (no epoch/digest on disk): epoch 0, digest from
  /// its condition. Only valid once, before any AC3 mutation.
  GoalBinding admitLegacy(String goalId, KernelGoal kept) {
    assert(!_hasGoal);
    _goalId = goalId;
    _condition = kept.condition;
    _epoch = 0;
    _state = kept.state;
    _hasGoal = true;
    _legacy = true;
    _record((
      kind: 'legacy',
      goalId: goalId,
      turnId: null,
      epoch: 0,
      objectiveDigest: currentDigest,
      proposalId: null,
      verdictId: null,
      met: null,
      // The kept goal's state name: replay has no other slot for it.
      staleReason: kept.state.name,
      condition: _condition,
    ));
    return binding;
  }

  /// A new execution generation (resume/relaunch): same objective, new
  /// epoch, so bindings admitted by the previous generation go stale.
  /// A terminal goal stays terminal; only its epoch moves.
  void resume() {
    if (!_hasGoal) return;
    _epoch += 1;
    _record((
      kind: 'resume',
      goalId: _goalId,
      turnId: null,
      epoch: _epoch,
      objectiveDigest: currentDigest,
      proposalId: null,
      verdictId: null,
      met: null,
      staleReason: null,
      condition: _condition,
    ));
  }

  /// A wait projection (permission/questionnaire/background task) or a
  /// check-only update: deliberately does not touch epoch or state.
  void noteWaiting() {}

  /// The current binding, for a worker about to propose in [turnId].
  GoalBinding admitForTurn() => binding;

  /// Records a worker proposal bound to its admitted epoch/digest/turn.
  /// Proposals are admitted only against the current binding; a proposal
  /// minted against an older binding is recorded stale, not admitted.
  GoalProposal propose(String proposalId, String turnId, GoalBinding admitted) {
    final proposal = (
      proposalId: proposalId,
      turnId: turnId,
      binding: admitted,
    );
    final mismatch = _mismatch(admitted, null);
    if (mismatch != null) {
      _record((
        kind: 'stale',
        goalId: admitted.goalId,
        turnId: turnId,
        epoch: admitted.epoch,
        objectiveDigest: admitted.objectiveDigest,
        proposalId: proposalId,
        verdictId: null,
        met: null,
        staleReason: mismatch,
        condition: null,
      ));
      return proposal;
    }
    _proposals[proposalId] = proposal;
    _record((
      kind: 'proposal',
      goalId: admitted.goalId,
      turnId: turnId,
      epoch: admitted.epoch,
      objectiveDigest: admitted.objectiveDigest,
      proposalId: proposalId,
      verdictId: null,
      met: null,
      staleReason: null,
      condition: null,
    ));
    return proposal;
  }

  /// Why [b] cannot settle against the current goal; null when it can.
  /// [turnId], when given, must be the turn the proposal was admitted for.
  String? _mismatch(GoalBinding b, String? turnId) {
    if (!_hasGoal) return 'no-goal';
    if (b.goalId != _goalId) return 'goal-mismatch';
    if (b.epoch != _epoch) return 'stale-epoch';
    if (b.objectiveDigest != currentDigest) return 'stale-digest';
    if (_state != GoalState.active) return 'not-active';
    return null;
  }

  /// Settles [verdict] on [proposalId] by compare-and-swap on
  /// (goalId, epoch, digest, active, admitted turn), atomically with its
  /// ledger append. Exactly one entry is appended per call:
  /// `settled` (goal becomes met/failed), `duplicate` (same verdictId,
  /// no-op), or `stale`/`unknown` (goal untouched, attempt kept as trace).
  GoalSettlementOutcome settle(String proposalId, GoalVerdict verdict) {
    GoalSettlementOutcome stale(String reason) {
      _record((
        kind: 'stale',
        goalId: verdict.binding.goalId,
        turnId: verdict.turnId,
        epoch: verdict.binding.epoch,
        objectiveDigest: verdict.binding.objectiveDigest,
        proposalId: proposalId,
        verdictId: verdict.verdictId,
        met: verdict.met,
        staleReason: reason,
        condition: null,
      ));
      return GoalSettlementOutcome.stale;
    }

    if (_settledVerdicts.contains(verdict.verdictId)) {
      _record((
        kind: 'duplicate',
        goalId: verdict.binding.goalId,
        turnId: verdict.turnId,
        epoch: verdict.binding.epoch,
        objectiveDigest: verdict.binding.objectiveDigest,
        proposalId: proposalId,
        verdictId: verdict.verdictId,
        met: verdict.met,
        staleReason: null,
        condition: null,
      ));
      return GoalSettlementOutcome.duplicate;
    }
    final proposal = _proposals[proposalId];
    if (proposal == null || proposal.turnId != verdict.turnId) {
      return stale('unknown-proposal');
    }
    if (verdict.binding != proposal.binding) return stale('binding-mismatch');
    final mismatch = _mismatch(verdict.binding, verdict.turnId);
    if (mismatch != null) return stale(mismatch);

    _state = verdict.met ? GoalState.met : GoalState.failed;
    _settledVerdicts.add(verdict.verdictId);
    _record((
      kind: 'settled',
      goalId: _goalId,
      turnId: verdict.turnId,
      epoch: _epoch,
      objectiveDigest: currentDigest,
      proposalId: proposalId,
      verdictId: verdict.verdictId,
      met: verdict.met,
      staleReason: verdict.reason,
      condition: _condition,
    ));
    return GoalSettlementOutcome.settled;
  }

  /// Rebuilds state by replaying appended entries (JSONL order). Stale and
  /// duplicate lines are history only; they never move the goal.
  static GoalSettlement replay(Iterable<GoalLedgerEntry> entries) {
    final s = GoalSettlement();
    for (final e in entries) {
      s.history.add(e);
      switch (e.kind) {
        case 'set':
        case 'legacy':
          s._goalId = e.goalId;
          s._condition = e.condition;
          s._epoch = e.epoch ?? 0;
          s._state = e.kind == 'legacy' ? GoalState.active : s._state;
          s._hasGoal = true;
          if (e.kind == 'legacy') {
            s._state = GoalState.values.firstWhere(
              (v) => v.name == e.staleReason,
              orElse: () => GoalState.active,
            );
          } else {
            s._state = GoalState.active;
          }
        case 'resume':
          s._epoch = e.epoch ?? s._epoch;
        case 'proposal':
          s._proposals[e.proposalId ?? ''] = (
            proposalId: e.proposalId ?? '',
            turnId: e.turnId ?? '',
            binding: (
              goalId: e.goalId ?? '',
              epoch: e.epoch ?? 0,
              objectiveDigest: e.objectiveDigest ?? '',
            ),
          );
        case 'settled':
          s._state = (e.met ?? false) ? GoalState.met : GoalState.failed;
          if (e.verdictId != null) s._settledVerdicts.add(e.verdictId!);
      }
    }
    return s;
  }
}

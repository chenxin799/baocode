// AC3: monotonic epoch + objective digest + conditional (CAS) settlement
// for a session goal, on top of AC1's single binding shape.
//
// Binding rule: every worker proposal and verifier verdict is bound to
// (goalId, turnId, admitted epoch, objectiveDigest, active). A settlement
// lands only when all five still match the current goal; anything else is
// recorded as stale and never overwrites the current goal.
//
// One epoch/digest definition: [KernelGoal.epoch] and
// [KernelGoal.objectiveDigestOf] (AC1) are the truth; this file keeps no
// second copy. Epoch is monotonic per goal lineage and bumps exactly on:
// objective change, reopen (met/failed -> active again), and a new
// execution generation (resume). Wait projections (permission,
// questionnaire, background tasks) and check-only updates never bump it.
// Event `seq` is only a dedupe cursor in the transcript, never an epoch.
//
// Legacy migration: a goal kept before AC1/AC3 (JSONL `goal_status`
// records without epoch/digest/setAt) admits at epoch 0 with goalId null;
// its digest is computed from its condition text. The first AC3 mutation
// (change, reopen, resume) promotes it to epoch 1, so epoch-0 bindings
// from before the upgrade fail the CAS against any promoted goal.
//
// Persistence boundary: settlement is one synchronous step -- decide,
// then append exactly one ledger entry through [GoalAppend]. Callers that
// persist to JSONL append that entry as a single line in the same
// transaction as the state change; replaying the appended lines rebuilds
// the ledger (see [GoalSettlement.replay]). Nothing here does I/O.

import 'kernel_types.dart';

/// The version a binding is admitted against, in AC1's shape: identity
/// plus epoch plus digest of the objective it was admitted for. Prefer
/// [KernelGoal.binding] / [GoalCompletionProposal] fields directly; this
/// typedef only names the tuple at the settlement seam.
typedef GoalBinding = ({String? goalId, int epoch, String objectiveDigest});

/// Extracts the binding a [GoalCompletionProposal] was admitted with.
GoalBinding bindingOfProposal(GoalCompletionProposal p) =>
    (goalId: p.goalId, epoch: p.epoch, objectiveDigest: p.objectiveDigest);

/// Whether [b] is the binding of [goal] right now, the goal being active.
/// This is the whole CAS predicate in one place; callers compare a
/// returned proposal/verdict binding with the live goal through it.
bool bindingMatchesCurrent(GoalBinding b, KernelGoal? goal) =>
    goal != null &&
    goal.state == GoalState.active &&
    b.goalId == goal.goalId &&
    b.epoch == goal.epoch &&
    b.objectiveDigest == KernelGoal.objectiveDigestOf(goal.condition);

/// The verifier's judgment. Only [met] settles (AC2's `VerdictKind.met`);
/// `notMet`/`inconclusive` verdicts are recorded on the proposal's ledger
/// trail but never call [GoalSettlement.settleMet] -- see `goal_verifier`.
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

  /// Epoch, digest, goal, turn, or state no longer matches, or no such
  /// proposal was admitted: recorded, goal untouched.
  stale,
}

/// One appended ledger line. [kind] is `set`, `legacy`, `resume`,
/// `proposal`, `settled`, `duplicate`, or `stale` (with [staleReason]);
/// a stale/duplicate line is the audit trace of a late packet and changes
/// no goal state.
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
/// Callers mirror each successful mutation onto their live [KernelGoal]
/// (see [applyToGoal]); [goal] here is the settlement-side copy.
class GoalSettlement {
  GoalSettlement({GoalAppend? append}) : _append = append ?? _ignore;

  static void _ignore(GoalLedgerEntry _) {}

  final GoalAppend _append;
  final List<GoalLedgerEntry> _history = [];

  /// The ledger lines appended so far, in order. Read-only view: the
  /// ledger changes only through this class's own operations.
  List<GoalLedgerEntry> get history => List.unmodifiable(_history);

  KernelGoal? _goal;
  bool _legacy = false;
  final Map<String, GoalCompletionProposal> _proposals = {};
  final Set<String> _settledVerdicts = {};

  bool get hasGoal => _goal != null;
  KernelGoal? get goal => _goal;
  String? get goalId => _goal?.goalId;
  String? get condition => _goal?.condition;
  int get epoch => _goal?.epoch ?? 0;
  GoalState? get state => _goal?.state;
  bool get isActive => _goal?.state == GoalState.active;
  String get currentDigest =>
      KernelGoal.objectiveDigestOf(_goal?.condition ?? '');
  GoalBinding get binding =>
      _goal?.binding ??
      (goalId: null, epoch: 0, objectiveDigest: currentDigest);

  /// This goal as a live [KernelGoal] to report (goal state, epoch) once a
  /// settlement or epoch move lands; null with no goal. Mirrors the
  /// settlement-side copy onto whatever progress fields the caller had.
  KernelGoal? applyToGoal(KernelGoal? live) {
    final g = _goal;
    if (g == null) return live;
    return (live ?? g).copyWith(state: g.state, epoch: g.epoch);
  }

  void _record(GoalLedgerEntry e) {
    _history.add(e);
    _append(e);
  }

  /// Sets (or replaces) the objective. A changed condition, or setting
  /// after a terminal state, is a reopen: epoch bumps and state
  /// reactivates. Re-setting the same condition under the same goalId
  /// while active keeps the epoch, unless the goal is a legacy admission.
  GoalBinding setObjective(String condition, {required DateTime setAt}) {
    final cond = condition.trim();
    final goalId = KernelGoal.goalIdOf(cond, setAt);
    final current = _goal;
    if (current == null) {
      _goal = KernelGoal(cond, setAt: setAt);
    } else if (current.goalId != goalId ||
        current.condition != cond ||
        current.state != GoalState.active ||
        _legacy) {
      _goal = KernelGoal(cond, setAt: setAt, epoch: current.epoch + 1);
      _legacy = false;
    }
    _record((
      kind: 'set',
      goalId: _goal!.goalId,
      turnId: null,
      epoch: _goal!.epoch,
      objectiveDigest: currentDigest,
      proposalId: null,
      verdictId: null,
      met: null,
      staleReason: null,
      condition: _goal!.condition,
    ));
    return binding;
  }

  /// Admits a pre-AC1/AC3 goal (no epoch/digest/setAt on disk): epoch 0,
  /// goalId as kept (often null). Only valid once, before any mutation.
  GoalBinding admitLegacy(KernelGoal kept) {
    assert(_goal == null);
    _goal = kept;
    _legacy = true;
    _record((
      kind: 'legacy',
      goalId: kept.goalId,
      turnId: null,
      epoch: kept.epoch,
      objectiveDigest: currentDigest,
      proposalId: null,
      verdictId: null,
      met: null,
      // The kept goal's state name: replay has no other slot for it.
      staleReason: kept.state.name,
      condition: kept.condition,
    ));
    return binding;
  }

  /// A new execution generation (resume/relaunch): same objective, new
  /// epoch, so bindings admitted by the previous generation go stale.
  /// A terminal goal stays terminal; only its epoch moves.
  void resume() {
    final g = _goal;
    if (g == null) return;
    _goal = g.copyWith(epoch: g.epoch + 1);
    _legacy = false;
    _record((
      kind: 'resume',
      goalId: g.goalId,
      turnId: null,
      epoch: _goal!.epoch,
      objectiveDigest: currentDigest,
      proposalId: null,
      verdictId: null,
      met: null,
      staleReason: null,
      condition: g.condition,
    ));
  }

  /// A wait projection (permission/questionnaire/background task) or a
  /// check-only update: deliberately does not touch epoch or state.
  void noteWaiting() {}

  /// Records a worker proposal (AC1's [GoalCompletionProposal]) against
  /// its admitted epoch/digest/turn. Proposals are admitted only against
  /// the current binding; a proposal minted against an older binding is
  /// recorded stale, not admitted. Returns whether it was admitted.
  bool propose(String proposalId, GoalCompletionProposal proposal) {
    final admitted = bindingOfProposal(proposal);
    final mismatch = _mismatch(admitted);
    if (mismatch != null) {
      _record((
        kind: 'stale',
        goalId: admitted.goalId,
        turnId: proposal.turnId,
        epoch: admitted.epoch,
        objectiveDigest: admitted.objectiveDigest,
        proposalId: proposalId,
        verdictId: null,
        met: null,
        staleReason: mismatch,
        condition: null,
      ));
      return false;
    }
    _proposals[proposalId] = proposal;
    _record((
      kind: 'proposal',
      goalId: admitted.goalId,
      turnId: proposal.turnId,
      epoch: admitted.epoch,
      objectiveDigest: admitted.objectiveDigest,
      proposalId: proposalId,
      verdictId: null,
      met: null,
      staleReason: null,
      condition: null,
    ));
    return true;
  }

  /// Why [b] cannot settle against the current goal; null when it can.
  String? _mismatch(GoalBinding b) {
    final g = _goal;
    if (g == null) return 'no-goal';
    if (b.epoch != g.epoch) return 'stale-epoch';
    final bindingGoalId = b.goalId?.isEmpty ?? true ? null : b.goalId;
    if (bindingGoalId != g.goalId && bindingGoalId != null &&
        g.goalId != null) {
      return 'goal-mismatch';
    }
    if (b.objectiveDigest != currentDigest) return 'stale-digest';
    if (g.state != GoalState.active) return 'not-active';
    return null;
  }

  /// Settles a `met` verdict (AC2, after its own fail-closed check) on
  /// [proposalId] by compare-and-swap on (goalId, epoch, digest, active,
  /// admitted turn), atomically with its ledger append. Exactly one entry
  /// is appended per call: `settled` (goal becomes met/failed),
  /// `duplicate` (same verdictId, no-op), or `stale` (goal untouched, the
  /// attempt kept as trace). Non-met verdicts never reach here.
  GoalSettlementOutcome settleMet(String proposalId, GoalVerdict verdict) {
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
    final proposalBinding = bindingOfProposal(proposal);
    bool bindingsMatch(GoalBinding a, GoalBinding b) =>
        a.epoch == b.epoch &&
        a.objectiveDigest == b.objectiveDigest &&
        (a.goalId == b.goalId ||
            a.goalId == null ||
            a.goalId.isEmpty ||
            b.goalId == null ||
            b.goalId.isEmpty);
    if (!bindingsMatch(verdict.binding, proposalBinding)) {
      return stale('binding-mismatch');
    }
    final mismatch = _mismatch(verdict.binding);
    if (mismatch != null) return stale(mismatch);

    _goal = _goal!.copyWith(
      state: verdict.met ? GoalState.met : GoalState.failed,
    );
    _settledVerdicts.add(verdict.verdictId);
    _record((
      kind: 'settled',
      goalId: _goal!.goalId,
      turnId: verdict.turnId,
      epoch: _goal!.epoch,
      objectiveDigest: currentDigest,
      proposalId: proposalId,
      verdictId: verdict.verdictId,
      met: verdict.met,
      staleReason: verdict.reason,
      condition: _goal!.condition,
    ));
    return GoalSettlementOutcome.settled;
  }

  /// Rebuilds state by replaying appended entries (JSONL order). Stale and
  /// duplicate lines are history only; they never move the goal.
  static GoalSettlement replay(Iterable<GoalLedgerEntry> entries) {
    final s = GoalSettlement();
    for (final e in entries) {
      s._history.add(e);
      switch (e.kind) {
        case 'set':
          s._goal = KernelGoal(
            e.condition ?? '',
            epoch: e.epoch ?? 0,
            goalIdOverride: e.goalId,
          );
          s._legacy = false;
        case 'legacy':
          s._goal = KernelGoal(
            e.condition ?? '',
            state: GoalState.values.firstWhere(
              (v) => v.name == e.staleReason,
              orElse: () => GoalState.active,
            ),
            epoch: e.epoch ?? 0,
          );
          s._legacy = true;
        case 'resume':
          final g = s._goal;
          if (g != null) {
            s._goal = g.copyWith(epoch: e.epoch ?? g.epoch);
            s._legacy = false;
          }
        case 'proposal':
          // The proposal body is not in the ledger line; what replay must
          // restore is the binding + turn a verdict is checked against.
          s._proposals[e.proposalId ?? ''] = GoalCompletionProposal(
            goalId: e.goalId ?? '',
            turnId: e.turnId ?? '',
            epoch: e.epoch ?? 0,
            objectiveDigest: e.objectiveDigest ?? '',
            proposalType: GoalProposalType.claimMet,
            evidenceRefs: const [],
          );
        case 'settled':
          final g = s._goal;
          if (g != null) {
            s._goal = g.copyWith(
              state: (e.met ?? false) ? GoalState.met : GoalState.failed,
            );
          }
          if (e.verdictId != null) s._settledVerdicts.add(e.verdictId!);
      }
    }
    return s;
  }
}

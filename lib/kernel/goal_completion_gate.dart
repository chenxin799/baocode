// AC1 gate: the single worker-visible path to talk about goal completion.
//
// A worker (model, subagent, task) may only *propose*; it cannot write
// met/failed. This gate is the isolation point:
// - field validation (GoalCompletionProposal.validate)
// - binding check against the live goal + active turn (cross
//   goal/turn/digest/epoch proposals are rejected, never emitted)
// - on accept, it hands the proposal to [emit]; the kernel translator
//   stamps it with the next seq as GoalCompletionProposed, which
//   Transcript records and leaves the goal active.
//
// AC2 will hook in here: the verifier consumes accepted proposals and
// is the only writer of GoalState.met/failed (via GoalReported).
// AC3 will consume the same accepted-proposal stream for delivery.
// Neither is implemented here; the seams are [onAccepted] and the
// accepted list on Transcript.

import 'kernel_types.dart';

/// Result of [GoalCompletionGate.propose]: accepted, or rejected with
/// the AC1 reason (binding/validation). AC2/AC3 only ever see accepted.
sealed class GoalProposalOutcome {
  const GoalProposalOutcome();
}

final class GoalProposalAccepted extends GoalProposalOutcome {
  const GoalProposalAccepted(this.proposal);
  final GoalCompletionProposal proposal;
}

final class GoalProposalRejected extends GoalProposalOutcome {
  const GoalProposalRejected(this.reason);
  final String reason;
}

class GoalCompletionGate {
  GoalCompletionGate({
    required KernelGoal? Function() goal,
    required String? Function() activeTurnId,
    required void Function(GoalCompletionProposal proposal) emit,
    this.onAccepted,
  }) : // Keep the public constructor names independent of private fields.
       // ignore: prefer_initializing_formals
       _goal = goal,
       // ignore: prefer_initializing_formals
       _activeTurnId = activeTurnId,
       // ignore: prefer_initializing_formals
       _emit = emit;

  final KernelGoal? Function() _goal;
  final String? Function() _activeTurnId;
  final void Function(GoalCompletionProposal proposal) _emit;

  /// AC2/AC3 seam: called only for proposals that bound correctly.
  /// AC1 passes nothing (or a recorder); verifier logic lives in AC2.
  final void Function(GoalCompletionProposal proposal)? onAccepted;

  /// The only worker-visible completion entry point: an intent to
  /// propose, never a state. There is intentionally no complete/markMet
  /// here — the type system is the isolation.
  GoalProposalOutcome propose(GoalCompletionProposal proposal) {
    final invalid = proposal.validate();
    if (invalid != null) return GoalProposalRejected(invalid);
    final mismatch = proposal.rejectReason(
      goal: _goal(),
      activeTurnId: _activeTurnId(),
    );
    if (mismatch != null) return GoalProposalRejected(mismatch);
    _emit(proposal);
    onAccepted?.call(proposal);
    return GoalProposalAccepted(proposal);
  }
}

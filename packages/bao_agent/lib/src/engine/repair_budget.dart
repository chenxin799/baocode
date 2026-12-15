/// A bounded repair budget: how many times a failed independent check may
/// send the producer back to work automatically before the goal ends as
/// not met / needing a human.
///
/// Only a verdict with explicit, actionable gaps consumes a round: a bare
/// `not_met` with no gaps, an inconclusive verdict, a timeout or a crash
/// never burns automatic repair rounds trying to guess what to fix.
library;

import 'goal_verifier.dart';

/// The default number of automatic rework rounds.
const int defaultMaxRepairRounds = 2;

/// Tracks the automatic rework rounds spent on one goal.
class RepairBudget {
  RepairBudget({int maxRounds = defaultMaxRepairRounds})
    : maxRounds = maxRounds < 0 ? 0 : maxRounds;

  final int maxRounds;

  int _used = 0;

  int get used => _used;

  int get remaining => maxRounds - _used;

  bool get exhausted => remaining <= 0;

  bool get canRework => !exhausted && maxRounds > 0;

  /// Whether [verdict] names explicit gaps that may be worked on. A bare
  /// `not_met` with no gaps is not repairable: guessing would be unbounded.
  static bool isRepairable(VerifierVerdict verdict) =>
      verdict.kind == VerdictKind.notMet &&
      normalizeGaps(verdict.gaps).isNotEmpty;

  /// The normalized gaps of a repairable [verdict], or empty when it is not
  /// repairable.
  static List<String> gapsFor(VerifierVerdict verdict) =>
      isRepairable(verdict) ? normalizeGaps(verdict.gaps) : const [];

  /// Consumes one round. Returns false without changing the count when no
  /// round is left.
  bool consume() {
    if (!canRework) return false;
    _used++;
    return true;
  }

  void reset() {
    _used = 0;
  }

  Map<String, Object?> toJson() => {
    'maxRounds': maxRounds,
    'used': _used,
    'remaining': remaining,
    'exhausted': exhausted,
  };
}

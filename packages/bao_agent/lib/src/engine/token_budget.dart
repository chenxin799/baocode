import 'dart:math' as math;

/// Budget arithmetic for compaction and the output budget of requests,
/// adapted from MiniMax's `provider-budget` resolution. The point is that a
/// large configured output must not collapse the input budget of a small
/// window: a real request shrinks its output down to a floor when the input
/// grows, so the trigger reserves a window-capped share of the output, not
/// the whole configured `max_tokens`.

/// The reserve a large window keeps of itself for one turn's output.
const int reserveTokens = 16384;
const int safetyMarginTokens = 2048;

/// A request's output budget never shrinks below this floor.
int outputFloor(int configuredMaxTokens) =>
    math.min(configuredMaxTokens, reserveTokens);

/// The `max_tokens` actually sent for [estimatedInputTokens]: as configured
/// while there is room, shrinking down to the floor when the input is large
/// so the request is still admitted.
int resolveDynamicMaxTokens(
  int contextWindow,
  int configuredMaxTokens,
  int estimatedInputTokens,
) {
  if (contextWindow <= 0 || configuredMaxTokens <= 0) return configuredMaxTokens;
  final remaining = contextWindow - estimatedInputTokens - safetyMarginTokens;
  return math.min(
    configuredMaxTokens,
    math.max(outputFloor(configuredMaxTokens), remaining),
  );
}

/// Where to compact at, and the hard input limit a provider would accept.
/// The output reserve is capped at a quarter of the window so a huge
/// `max_tokens` cannot collapse a small window's input budget.
({int providerInputLimit, int automaticTriggerAt})
    resolveCompactionTokenBudget(
  int contextWindow,
  int configuredMaxOutputTokens,
) {
  final configured = configuredMaxOutputTokens > 0 ? configuredMaxOutputTokens : 0;
  final baseBuffer = contextWindow >= 100000 ? 33000 : contextWindow ~/ 5;
  final outputReserve = math.min(configured, contextWindow ~/ 4);
  // Admission mirrors resolveDynamicMaxTokens: reserve at most the floor and
  // leave room for the answer, but never more than half the window.
  final buffer = math.max(
    baseBuffer,
    math.min(outputReserve + safetyMarginTokens, contextWindow ~/ 2),
  );
  // The provider's own hard input limit (95% of the window, less the reserve
  // and the safety margin).
  final inputLimit = math.max(
    1,
    math.min(
      (contextWindow * 0.95).floor(),
      contextWindow - math.min(reserveTokens, outputReserve) - safetyMarginTokens,
    ),
  ).toInt();
  return (
    providerInputLimit: inputLimit,
    automaticTriggerAt: contextWindow - math.max(1, buffer),
  );
}

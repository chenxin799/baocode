/// The goal contract: how a goal's budget is stated, parsed and spent, and
/// how the model proposes that a goal is complete (or blocked) before the
/// host verifier settles it.
///
/// Budget limits are inferred only from explicit numbers in the goal text
/// (「token 不超过 500 万」, "at most 20 requests", 「30 分钟内」): vague words
/// such as "尽快" or "尽量少" never yield a number. A limit the user stated
/// is user-locked and the model cannot raise, lower or clear it through
/// the `update_goal` tool.
library;

/// One dimension of a [GoalBudget].
enum BudgetDimension {
  tokenBudget('tokenBudget'),
  requestLimit('requestLimit'),
  activeSecondsLimit('activeSecondsLimit');

  const BudgetDimension(this.wire);

  /// The name in records and tool results.
  final String wire;

  /// What running out of it is called, for the model and the user.
  String get label => switch (this) {
    BudgetDimension.tokenBudget => 'token budget',
    BudgetDimension.requestLimit => 'request limit',
    BudgetDimension.activeSecondsLimit => 'active time limit',
  };
}

/// How much work a goal may take, per dimension; null means unlimited.
class GoalBudget {
  const GoalBudget({
    this.tokenBudget,
    this.requestLimit,
    this.activeSecondsLimit,
    this.userLockedTokenBudget = false,
    this.userLockedRequestLimit = false,
    this.userLockedActiveSecondsLimit = false,
  });

  /// Cumulative input + output + cache-read + cache-creation tokens since
  /// the goal was set.
  final int? tokenBudget;

  /// LLM requests made while the goal stands (the tool-less wrap-up
  /// request counts as one of them, and is always allowed once).
  final int? requestLimit;

  /// Seconds elapsed since the goal was set.
  final int? activeSecondsLimit;

  /// Whether the user stated this limit (in the goal text): the model
  /// must not change it.
  final bool userLockedTokenBudget;
  final bool userLockedRequestLimit;
  final bool userLockedActiveSecondsLimit;

  bool get hasAny =>
      tokenBudget != null ||
      requestLimit != null ||
      activeSecondsLimit != null;

  bool isUserLocked(BudgetDimension dimension) => switch (dimension) {
    BudgetDimension.tokenBudget => userLockedTokenBudget,
    BudgetDimension.requestLimit => userLockedRequestLimit,
    BudgetDimension.activeSecondsLimit => userLockedActiveSecondsLimit,
  };

  int? valueOf(BudgetDimension dimension) => switch (dimension) {
    BudgetDimension.tokenBudget => tokenBudget,
    BudgetDimension.requestLimit => requestLimit,
    BudgetDimension.activeSecondsLimit => activeSecondsLimit,
  };

  /// Whether [dimension] is spent at the given usage: tokens and requests
  /// count from the goal's start, active seconds from its start too.
  bool isExhausted(
    BudgetDimension dimension, {
    required int tokensUsed,
    required int requestsUsed,
    required int activeSeconds,
  }) {
    final limit = valueOf(dimension);
    if (limit == null) return false;
    return switch (dimension) {
      BudgetDimension.tokenBudget => tokensUsed >= limit,
      BudgetDimension.requestLimit => requestsUsed >= limit,
      BudgetDimension.activeSecondsLimit => activeSeconds >= limit,
    };
  }

  GoalBudget copyWith({
    int? tokenBudget,
    int? requestLimit,
    int? activeSecondsLimit,
    bool? userLockedTokenBudget,
    bool? userLockedRequestLimit,
    bool? userLockedActiveSecondsLimit,
  }) => GoalBudget(
    tokenBudget: tokenBudget ?? this.tokenBudget,
    requestLimit: requestLimit ?? this.requestLimit,
    activeSecondsLimit: activeSecondsLimit ?? this.activeSecondsLimit,
    userLockedTokenBudget:
        userLockedTokenBudget ?? this.userLockedTokenBudget,
    userLockedRequestLimit:
        userLockedRequestLimit ?? this.userLockedRequestLimit,
    userLockedActiveSecondsLimit:
        userLockedActiveSecondsLimit ?? this.userLockedActiveSecondsLimit,
  );

  Map<String, Object?> toJson() => {
    if (tokenBudget != null) 'tokenBudget': tokenBudget,
    if (requestLimit != null) 'requestLimit': requestLimit,
    if (activeSecondsLimit != null)
      'activeSecondsLimit': activeSecondsLimit,
    if (userLockedTokenBudget) 'userLockedTokenBudget': true,
    if (userLockedRequestLimit) 'userLockedRequestLimit': true,
    if (userLockedActiveSecondsLimit) 'userLockedActiveSecondsLimit': true,
  };

  factory GoalBudget.fromJson(Map<String, Object?> json) {
    int? asPositive(Object? value) =>
        value is num && value > 0 ? value.toInt() : null;
    return GoalBudget(
      tokenBudget: asPositive(json['tokenBudget']),
      requestLimit: asPositive(json['requestLimit']),
      activeSecondsLimit: asPositive(json['activeSecondsLimit']),
      userLockedTokenBudget: json['userLockedTokenBudget'] == true,
      userLockedRequestLimit: json['userLockedRequestLimit'] == true,
      userLockedActiveSecondsLimit:
          json['userLockedActiveSecondsLimit'] == true,
    );
  }
}

/// Where a goal's spending stands against its [GoalBudget].
class GoalBudgetStatus {
  const GoalBudgetStatus({
    required this.tokensUsed,
    required this.requestsUsed,
    required this.activeSeconds,
    this.exhaustedDimension,
  });

  final int tokensUsed;
  final int requestsUsed;
  final int activeSeconds;

  /// The first dimension spent, in token, request, active-second order.
  final BudgetDimension? exhaustedDimension;

  bool get exhausted => exhaustedDimension != null;

  String describe() =>
      'tokens used $tokensUsed, requests used $requestsUsed, '
      'active seconds $activeSeconds';
}

/// The status of [budget] at the given usage counted from the goal's start.
GoalBudgetStatus evaluateGoalBudget(
  GoalBudget? budget, {
  required int tokensUsed,
  required int requestsUsed,
  required int activeSeconds,
}) {
  BudgetDimension? spent;
  if (budget != null) {
    for (final dimension in BudgetDimension.values) {
      if (budget.isExhausted(
        dimension,
        tokensUsed: tokensUsed,
        requestsUsed: requestsUsed,
        activeSeconds: activeSeconds,
      )) {
        spent = dimension;
        break;
      }
    }
  }
  return GoalBudgetStatus(
    tokensUsed: tokensUsed,
    requestsUsed: requestsUsed,
    activeSeconds: activeSeconds,
    exhaustedDimension: spent,
  );
}

/// All tokens in a session's per-model usage together: input, output and
/// both caches, the full口径 a token budget is spent in.
int totalTokensFromModelUsage(
  Map<String, Map<String, num>> modelUsage,
) => modelUsage.values.fold(
  0,
  (sum, usage) =>
      sum +
      (usage['inputTokens'] ?? 0).toInt() +
      (usage['outputTokens'] ?? 0).toInt() +
      (usage['cacheReadInputTokens'] ?? 0).toInt() +
      (usage['cacheCreationInputTokens'] ?? 0).toInt(),
);

/// Applies the model's budget update to [current]: a dimension the user
/// locked keeps the user's value, whatever the model asked. Returns the
/// budget to keep and the dimensions kept for that reason
/// (`keptUserLimits`).
(GoalBudget, List<BudgetDimension>) applyModelBudgetUpdate(
  GoalBudget? current, {
  int? tokenBudget,
  int? requestLimit,
  int? activeSecondsLimit,
}) {
  final kept = <BudgetDimension>[];
  var next = current ?? const GoalBudget();
  void apply(BudgetDimension dimension, int? value) {
    if (value == null) return;
    if (next.isUserLocked(dimension) && next.valueOf(dimension) != value) {
      kept.add(dimension);
      return;
    }
    next = switch (dimension) {
      BudgetDimension.tokenBudget => next.copyWith(tokenBudget: value),
      BudgetDimension.requestLimit => next.copyWith(requestLimit: value),
      BudgetDimension.activeSecondsLimit => next.copyWith(
        activeSecondsLimit: value,
      ),
    };
  }

  apply(BudgetDimension.tokenBudget, tokenBudget);
  apply(BudgetDimension.requestLimit, requestLimit);
  apply(BudgetDimension.activeSecondsLimit, activeSecondsLimit);
  return (next, kept);
}

/// What the model proposes for the goal: done, or blocked. A completion
/// proposal, once accepted by the host, locks tools for the rest of the
/// turn so the model writes its final reply instead of working on; the
/// host verifier still settles the goal afterwards.
enum GoalProposalStatus {
  complete,
  blocked;

  static GoalProposalStatus? fromWire(Object? value) {
    if (value is! String) return null;
    return switch (value.trim().toLowerCase()) {
      'complete' || 'completed' || 'done' || 'met' => GoalProposalStatus.complete,
      'blocked' || 'block' => GoalProposalStatus.blocked,
      _ => null,
    };
  }
}

/// A model's `update_goal` proposal for the session's goal.
class GoalProposal {
  const GoalProposal({required this.status, this.summary = ''});

  final GoalProposalStatus status;
  final String summary;

  /// Whether accepting it stops every further tool call this turn.
  bool get locksTools => status == GoalProposalStatus.complete;

  Map<String, Object?> toJson() => {
    'status': status.name,
    if (summary.isNotEmpty) 'summary': summary,
  };
}

/// The instruction a completion proposal's acceptance is answered with:
/// the turn now belongs to the final reply, and nothing in it may be
/// claimed verified before the host verifier has said so.
const goalCompletionFinalInstructions =
    'GOAL_COMPLETION_PROPOSED: your completion proposal for this goal has '
    'been accepted for checking. From now on in this turn you must not '
    'call any more tools at all, including update_goal — every further '
    'tool call will be rejected. Write your final reply now, as plain '
    'text with no tool calls: summarise what was delivered and list '
    'every deliverable file path explicitly. Do not claim that '
    'host-side verification has passed or that the goal is met: a host '
    'verifier checks the goal after this reply, and if it is not met '
    'you will be told what is missing and may use tools again.';

/// The one retry prompt when the locked turn's final reply came back
/// empty.
const goalFinalReplyRetryPrompt =
    'Your final reply was empty, but your completion proposal for this '
    'goal has already been accepted. Do not call any tools in this '
    'turn. Write your final reply now as plain text: summarise what '
    'was delivered and list every deliverable file path explicitly. '
    'Do not claim that host-side verification has passed.';

/// What the model is told on the one tool-less request after a budget
/// dimension is spent: where the work stands, and why it stops. It must
/// not present the goal as completed.
String goalBudgetWrapUpNote(BudgetDimension dimension) =>
    'The goal\'s ${dimension.label} (${dimension.wire}) is exhausted, so '
    'no more tools can be used for this goal and the goal stops here '
    'as budget-limited, not completed. Do not call tools or change any '
    'file. Using only the results so far, say briefly what is done, '
    'what is not done yet, and that the work stopped because the '
    '${dimension.label} ran out. Do not say the goal is complete or '
    'met.';

// --- Explicit-number parsing -------------------------------------------------

int _scaled(String number, String unit) {
  final value = double.tryParse(number.replaceAll(',', '')) ?? 0;
  final multiplier = switch (unit.toLowerCase()) {
    '万' => 10000,
    '百万' => 1000000,
    'k' => 1000,
    'm' => 1000000,
    'million' => 1000000,
    'billion' => 1000000000,
    _ => 1,
  };
  return (value * multiplier).round();
}

int _secondsOf(String number, String unit) {
  final value = double.tryParse(number.replaceAll(',', '')) ?? 0;
  final multiplier = switch (unit.toLowerCase()) {
    '小时' || 'hour' || 'hours' || 'hr' || 'hrs' || 'h' => 3600,
    '分钟' || '分' || 'minute' || 'minutes' || 'min' || 'mins' => 60,
    _ => 1,
  };
  return (value * multiplier).round();
}

const _num = r'(\d[\d,]*(?:\.\d+)?)';

/// Token limits stated with an explicit number near the word "token"
/// (万/百万/K/M/million multipliers included). A multiplier, a limit
/// word next to "token", or a bare large count right before "tokens"
/// is required, so a number that merely follows the word later in the
/// sentence (a request count, say) is never taken for tokens. No `\b`
/// after the Chinese alternatives: they are not word characters here.
final _tokenPatterns = [
  RegExp(
    '$_num\\s*(百万|万|k|m|million|billion)\\s*tokens?',
    caseSensitive: false,
  ),
  RegExp(
    'tokens?[^\\d\\n]{0,16}?$_num\\s*(百万|万|k|m|million|billion)',
    caseSensitive: false,
  ),
  RegExp(
    '(?:不超过|最多|上限为?|at most|no more than|up to|max(?:imum)?(?:\\s+of)?)\\s*'
    '$_num\\s*(百万|万|k|m|million|billion)?\\s*tokens?',
    caseSensitive: false,
  ),
  RegExp(
    'tokens?\\s*(?:budget|limit|cap|上限|不超过|最多|≤|<=|:|：)\\s*'
    '$_num\\s*(百万|万|k|m|million|billion)?',
    caseSensitive: false,
  ),
  RegExp(r'(\d[\d,]{2,}(?:\.\d+)?)\s*tokens?\b', caseSensitive: false),
];

/// Request limits stated with an explicit number next to 请求/requests.
final _requestPatterns = [
  RegExp(
    '(?:不超过|最多|上限为?|at most|no more than|max(?:imum)?(?:\\s+of)?|'
    'limit(?:ed)?\\s+to)\\s*$_num\\s*(?:次\\s*)?(?:请求|requests?|api\\s*calls?|'
    '次调用|调用次数)',
    caseSensitive: false,
  ),
  RegExp(
    '(?:请求|requests?|api\\s*calls?)[^\\d\\n]{0,12}?(?:上限|限制|不超过|最多|'
    'limit|cap)\\s*(?:为|of|to|:|：)?\\s*$_num',
    caseSensitive: false,
  ),
  RegExp(
    '$_num\\s*(?:次请求|请求上限|requests?|api\\s*calls?)',
    caseSensitive: false,
  ),
  RegExp(
    '(?:请求次数|request\\s*count)[^\\d\\n]{0,12}?$_num',
    caseSensitive: false,
  ),
];

/// Active-time limits stated with an explicit number of 小时/分钟/秒 (or
/// hours/minutes/seconds) bounded by 内/within or a limit word.
final _activeSecondsPatterns = [
  RegExp(
    '$_num\\s*(小时|分钟|秒|hours?|minutes?|seconds?)\\s*(?:内|以内|之内)',
    caseSensitive: false,
  ),
  RegExp(
    '(?:不超过|最多|限时|时间上限|在|within|at most|max(?:imum)?(?:\\s+of)?|'
    'under|in under)\\s*$_num\\s*'
    '(小时|分钟|秒|hours?|minutes?|seconds?|h|mins?|secs?|s)',
    caseSensitive: false,
  ),
  RegExp(
    '(?:time\\s*limit|active\\s*(?:time|seconds)|时间上限|限时)'
    '[^\\d\\n]{0,12}?$_num\\s*(小时|分钟|秒|hours?|minutes?|seconds?)',
    caseSensitive: false,
  ),
];

int? _firstMatch(List<RegExp> patterns, String text, int Function(RegExpMatch) read) {
  for (final pattern in patterns) {
    if (pattern.firstMatch(text) case final match?) {
      final value = read(match);
      if (value > 0) return value;
    }
  }
  return null;
}

/// The budget stated in a goal's [text], from explicit numbers only:
/// 「token 不超过 500 万」is 5,000,000 tokens, 「最多 20 次请求」twenty
/// requests, 「30 分钟内」1800 active seconds. Words like 「尽快」or
/// "as soon as possible" state no number and limit nothing. Every limit
/// found here is the user's, so it comes back user-locked.
GoalBudget parseGoalBudget(String text) {
  final tokens = _firstMatch(_tokenPatterns, text, (match) {
    // A plain number right after "token" with no multiplier, and the
    // bare "N tokens" form (no second group), both count as-is.
    final unit = match.groupCount >= 2 ? match.group(2) ?? '' : '';
    return _scaled(match.group(1)!, unit);
  });
  final requests = _firstMatch(
    _requestPatterns,
    text,
    (match) => int.tryParse(match.group(1)!.replaceAll(',', '')) ?? 0,
  );
  final activeSeconds = _firstMatch(_activeSecondsPatterns, text, (match) {
    return _secondsOf(match.group(1)!, match.group(2)!);
  });
  return GoalBudget(
    tokenBudget: tokens,
    requestLimit: requests,
    activeSecondsLimit: activeSeconds,
    userLockedTokenBudget: tokens != null,
    userLockedRequestLimit: requests != null,
    userLockedActiveSecondsLimit: activeSeconds != null,
  );
}

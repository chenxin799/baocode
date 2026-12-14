import '../engine/goal_contract.dart';
import '../engine/session.dart';
import '../util/json.dart';
import 'tool.dart';

/// The model's handle on the session's goal: propose that it is complete
/// or blocked, and view or adjust the goal's budget where the user has
/// not locked a limit. Offered only while a goal stands, so sessions
/// without one never spend a tool slot on it.
class UpdateGoalTool extends Tool {
  const UpdateGoalTool();

  @override
  String get name => 'update_goal';

  @override
  List<String> get aliases => const ['UpdateGoal'];

  @override
  String get description =>
      'Reports on the goal the user set for this session, and adjusts '
      'its budget. Call it with status "complete" when the work for '
      'the goal is finished: the proposal is accepted, no more tools '
      'may be called in that turn, and you then write your final reply '
      'listing every deliverable file path (a host verifier still '
      'checks the goal afterwards, and you may work again if it is not '
      'met). Call it with status "blocked" when the goal cannot '
      'proceed, with a summary of what blocks it. With mode "status" '
      'it answers with the goal, its budget and what has been spent. '
      'With mode "update_budget" it sets tokenBudget / requestLimit / '
      'activeSecondsLimit — but a limit the user stated in the goal '
      'itself is locked and is kept unchanged, whatever you ask.';

  @override
  Map<String, Object?> get inputSchema => const {
    'type': 'object',
    'properties': {
      'mode': {
        'type': 'string',
        'description':
            'propose (with status), update_budget, or status (the '
            'default when nothing else is given)',
        'enum': ['propose', 'update_budget', 'status'],
      },
      'status': {
        'type': 'string',
        'description': 'complete when the goal work is finished, '
            'blocked when it cannot proceed',
        'enum': ['complete', 'blocked'],
      },
      'summary': {
        'type': 'string',
        'description': 'What was delivered, or what blocks the goal',
      },
      'tokenBudget': {
        'type': 'integer',
        'description': 'Cumulative tokens (input + output + cache) '
            'the goal may use from when it was set',
      },
      'requestLimit': {
        'type': 'integer',
        'description': 'LLM requests the goal may make',
      },
      'activeSecondsLimit': {
        'type': 'integer',
        'description': 'Seconds the goal may run for, from when it '
            'was set',
      },
    },
    'additionalProperties': false,
  };

  @override
  bool isEnabled(AgentSession session) => session.goal != null;

  @override
  bool isReadOnly(Map<String, Object?> input) =>
      input['status'] == null &&
      input['tokenBudget'] == null &&
      input['requestLimit'] == null &&
      input['activeSecondsLimit'] == null;

  @override
  Future<ToolOutput> call(
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    final session = context.session;
    final goal = session.goal;
    if (goal == null) {
      return ToolOutput.error(
        'No goal is set for this session, so there is nothing to '
        'propose or budget.',
        result: {'ok': false, 'error': 'no_goal'},
      );
    }
    final hasBudgetFields =
        input['tokenBudget'] != null ||
        input['requestLimit'] != null ||
        input['activeSecondsLimit'] != null;
    final status = GoalProposalStatus.fromWire(input['status']);
    final summary = asString(input['summary'])?.trim() ?? '';

    if (status != null || input['mode'] == 'propose') {
      if (status == null) {
        return ToolOutput.error(
          'A proposal needs status "complete" or "blocked".',
          result: {'ok': false, 'error': 'missing_status'},
        );
      }
      final proposal = GoalProposal(status: status, summary: summary);
      session.pendingGoalProposal = proposal;
      if (proposal.locksTools) {
        return ToolOutput(
          goalCompletionFinalInstructions,
          result: {
            'ok': true,
            'proposal': 'complete',
            if (summary.isNotEmpty) 'summary': summary,
            'toolsLocked': true,
          },
        );
      }
      return ToolOutput(
        'Blocked proposal recorded for this goal'
        '${summary.isEmpty ? '' : ': $summary'}. '
        'Write your final reply now as plain text, without calling '
        'more tools: say what is blocked and what would unblock it. '
        'Do not present the goal as complete; when you stop, the goal '
        'is recorded as blocked.',
        result: {
          'ok': true,
          'proposal': 'blocked',
          if (summary.isNotEmpty) 'summary': summary,
          'toolsLocked': false,
        },
      );
    }

    if (hasBudgetFields || input['mode'] == 'update_budget') {
      int? budgetField(String key) {
        final value = input[key];
        if (value == null) return null;
        final number = value is num ? value.toInt() : null;
        return number != null && number > 0 ? number : null;
      }

      final tokenBudget = budgetField('tokenBudget');
      final requestLimit = budgetField('requestLimit');
      final activeSecondsLimit = budgetField('activeSecondsLimit');
      if ((input.containsKey('tokenBudget') && tokenBudget == null) ||
          (input.containsKey('requestLimit') && requestLimit == null) ||
          (input.containsKey('activeSecondsLimit') &&
              activeSecondsLimit == null)) {
        return ToolOutput.error(
          'Budget values must be positive integers.',
          result: {'ok': false, 'error': 'invalid_budget'},
        );
      }
      final (budget, kept) = applyModelBudgetUpdate(
        session.goalBudget,
        tokenBudget: tokenBudget,
        requestLimit: requestLimit,
        activeSecondsLimit: activeSecondsLimit,
      );
      session.goalBudget = budget.hasAny ? budget : null;
      final keptText = kept.isEmpty
          ? ''
          : ' keptUserLimits: ${kept.map((d) => d.wire).join(', ')} '
                'unchanged because the user set them.';
      return ToolOutput(
        'Goal budget updated: ${_budgetText(session.goalBudget)}.$keptText',
        result: {
          'ok': true,
          'budget': session.goalBudget?.toJson() ?? const {},
          'keptUserLimits': [for (final d in kept) d.wire],
        },
      );
    }

    final statusNow = session.goalBudgetStatusAt(session.goalClock());
    final lockedNote = session.goalToolsLocked
        ? '\nA completion proposal is already accepted for this turn: '
              'write the final reply without calling more tools.'
        : '';
    return ToolOutput(
      'Goal: $goal\n'
      'Budget: ${_budgetText(session.goalBudget)}\n'
      'Spent so far: ${statusNow.describe()}.$lockedNote',
      result: {
        'ok': true,
        'goal': goal,
        'budget': session.goalBudget?.toJson() ?? const {},
        'tokensUsed': statusNow.tokensUsed,
        'requestsUsed': statusNow.requestsUsed,
        'activeSeconds': statusNow.activeSeconds,
      },
    );
  }

  static String _budgetText(GoalBudget? budget) {
    if (budget == null || !budget.hasAny) return 'unlimited';
    return [
      if (budget.tokenBudget != null)
        'tokenBudget ${budget.tokenBudget}'
            '${budget.userLockedTokenBudget ? ' (set by the user)' : ''}',
      if (budget.requestLimit != null)
        'requestLimit ${budget.requestLimit}'
            '${budget.userLockedRequestLimit ? ' (set by the user)' : ''}',
      if (budget.activeSecondsLimit != null)
        'activeSecondsLimit ${budget.activeSecondsLimit}'
            '${budget.userLockedActiveSecondsLimit ? ' (set by the user)' : ''}',
    ].join(', ');
  }
}

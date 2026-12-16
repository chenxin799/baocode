import 'dart:async';

import '../api/message_accumulator.dart';
import '../api/model_catalog.dart';
import '../api/model_client.dart';
import '../config/settings.dart';
import '../hooks/hooks.dart';
import 'host_evidence.dart';
import '../permissions/decision.dart';
import '../prompts/system_prompt.dart';
import '../prompts/task_prompts.dart';
import '../tools/mcp_tools.dart';
import '../tools/tool.dart';
import '../util/cancel.dart';
import '../util/ids.dart';
import '../util/json.dart';
import 'agent_run.dart';
import 'compaction.dart';
import 'goal_contract.dart';
import 'context.dart';
import 'execution_change_tracker.dart';
import 'outbound_projection.dart';
import 'reply_loop_guard.dart';
import 'runaway_reminder.dart';
import 'session.dart';
import 'session_store.dart';
import 'single_flight.dart';
import 'task_orchestrator.dart';
import 'transcript.dart';

/// The tools an agent has, by name.
class ToolSet {
  ToolSet(this.tools);

  final List<Tool> tools;

  Tool? find(String name) {
    for (final tool in tools) {
      if (tool.name == name || tool.aliases.contains(name)) return tool;
    }
    return null;
  }

  List<Map<String, Object?>> toApi(AgentSession session) => [
    for (final tool in tools) tool.toApi(session),
  ];
}

/// How an agent's turn ended.
class LoopResult {
  const LoopResult({
    required this.reason,
    required this.lastText,
    required this.requests,
    required this.usage,
    required this.apiDuration,
    this.error,
    this.stopReason,
  });

  /// `end_turn`, `interrupted`, `error`, `max_turns`, `stopped`.
  final String reason;
  final String lastText;
  final int requests;

  /// The turn's tokens, all its requests together.
  final Map<String, Object?> usage;
  final Duration apiDuration;
  final String? error;
  final String? stopReason;

  bool get ok => reason == 'end_turn';
}

/// One call of a tool, as the model made it.
class _Call {
  _Call(this.id, this.name, this.input);

  final String id;
  final String name;
  Map<String, Object?> input;
  bool done = false;

  /// The result's content, as the model is sent it.
  Object? sent;
}

/// What a request to the model came to.
class _Answer {
  _Answer(
    this.blocks,
    this.stopReason,
    this.usage, {
    this.stopDetails,
    this.requestId,
    this.messageId,
    this.firstWritten,
    this.loop,
    this.spoke = false,
  });

  final List<Map<String, Object?>> blocks;
  final String? stopReason;
  final Map<String, Object?>? stopDetails;
  final Map<String, Object?> usage;
  final String? requestId;
  final String? messageId;

  /// The line id of the first block of this answer kept in the conversation
  /// (the answer's lines end the chain from there), if any was.
  final String? firstWritten;

  /// The loop the answer fell into and was cut off at: its blocks are void
  /// and gone from the conversation.
  final ReplyLoopTrip? loop;

  /// Whether the answer said something the agent acts on (text or a tool
  /// call) before it ended or was cut off.
  final bool spoke;
}

/// Whether [answer] is a reply with nothing in it to act on: it ended as the
/// model's own end of a turn, with no tool call and no text, only thinking or
/// nothing at all.
///
/// An empty reply the API counted (it has tokens: the prompt it read, the
/// output it made) and that has no thinking either is the model's answer, not
/// a lost one: Anthropic's Messages API counts every whole reply, and a turn
/// ending after a tool result with nothing more to say is such a reply, so it
/// is not asked again. A reply with no tokens counted at all (a relay that
/// lost the answer) and one that only thought and then said nothing are lost
/// replies, whatever was counted for them: the user gets nothing from them.
bool _isEmptyReply(_Answer answer) {
  if (answer.loop != null) return false;
  if (answer.stopReason != null &&
      answer.stopReason != 'end_turn' &&
      answer.stopReason != 'stop') {
    return false;
  }
  var thought = false;
  for (final block in answer.blocks) {
    switch (block['type']) {
      case 'tool_use':
        return false;
      case 'text' when '${block['text'] ?? ''}'.trim().isNotEmpty:
        return false;
      case 'thinking' || 'redacted_thinking':
        thought = true;
    }
  }
  return thought || !_countedUsage(answer.usage);
}

/// Whether the API counted any token of the reply.
bool _countedUsage(Map<String, Object?> usage) =>
    (asInt(usage['input_tokens']) ?? 0) > 0 ||
    (asInt(usage['output_tokens']) ?? 0) > 0 ||
    (asInt(usage['cache_read_input_tokens']) ?? 0) > 0 ||
    (asInt(usage['cache_creation_input_tokens']) ?? 0) > 0;

/// An agent at work: the model asked, its tool calls weighed, run and
/// answered, until it ends its turn. The main agent's events stream to the
/// host; a subagent's messages go to the host under its call.
class AgentLoop {
  AgentLoop({
    required this.session,
    required this.run,
    required this.store,
    required this.tools,
    required this.prompt,
    required this.model,
    this.maxTurns,
    this.takeQueued,
  });

  final AgentSession session;
  final AgentRun run;
  final SessionStore store;
  final ToolSet tools;

  /// What the model is told besides the conversation: not kept in it.
  final AgentPrompt prompt;

  /// The model's id.
  String model;
  final int? maxTurns;

  /// The messages sent while the turn runs, to be taken up between its
  /// tool calls (the main agent's).
  final List<Map<String, Object?>> Function()? takeQueued;

  bool get isMain => run.isMain;

  String? get _parent => run.parentToolUseId;

  /// Sends [message] to the host, unless the run is a quiet one.
  void _emit(Map<String, Object?> message) {
    if (!run.quiet) session.emit(message);
  }

  /// What was found not to be taken by the model or its provider, and is
  /// not sent again.
  static final Set<String> _refusedThinking = {};
  static final Set<String> _refusedEffort = {};
  static final Set<String> _refusedDisplay = {};
  static final Set<String> _refusedContextEdits = {};
  static final Set<String> _refusedBetas = {};
  static final Map<String, int> _maxOutput = {};

  /// The betas asked for along with what they are for.
  static const _thinkingBeta = 'interleaved-thinking-2025-05-14';
  static const _contextBeta = 'context-management-2025-06-27';
  static const _effortBeta = 'effort-2025-11-24';

  /// What Anthropic's own API is asked for: system messages within the
  /// conversation among them.
  static const _firstPartyBetas = [
    _thinkingBeta,
    'thinking-token-count-2026-05-13',
    _contextBeta,
    'prompt-caching-scope-2026-01-05',
    'mid-conversation-system-2026-04-07',
    'per-turn-control-2026-07-01',
    'mid-conversation-tool-changes-2026-07-01',
    _effortBeta,
  ];

  final Map<String, Object?> _usage = {
    'input_tokens': 0,
    'cache_creation_input_tokens': 0,
    'cache_read_input_tokens': 0,
    'output_tokens': 0,
  };
  int _requests = 0;
  Duration _apiTime = Duration.zero;

  /// The calls refused, as the result reports them.
  final List<Map<String, Object?>> denials = [];
  String _lastText = '';

  /// A call the user said no to ends the turn once its batch is answered
  /// (see [Tool.endsTurnWhenDenied]).
  bool _endsTurn = false;

  /// Per-turn, non-blocking repetition detection. Never refuses a tool or
  /// stops a turn: it only decides whether to add one temporary reminder.
  final RunawayReminder _runaway = RunawayReminder();

  /// Identical read-only calls in flight in this session's run share one
  /// execution; nothing is kept once the flight ends.
  final SingleFlightGroup<ToolOutput> _singleFlight =
      SingleFlightGroup<ToolOutput>();

  /// Goal-turn state: whether the tool-less budget wrap-up already ran,
  /// and how many empty-final retries the accepted completion proposal
  /// has spent (at most one).
  bool _goalWrappedUp = false;
  int _goalFinalEmptyRetries = 0;

  /// Runs the agent until it ends its turn.
  Future<LoopResult> runTurn(CancelToken cancel) async {
    var stopHookActive = false;
    var compactedForLength = false;
    var wrappedUp = false;
    _endsTurn = false;
    _goalWrappedUp = false;
    _goalFinalEmptyRetries = 0;
    _runaway.reset();
    // A proposal lock belongs to its turn: a new main turn starts
    // unlocked (an accepted proposal whose final reply stayed empty
    // after its one retry ends its turn through the Stop hooks).
    if (isMain) {
      session.resetGoalProposal();
      session.goalBudgetExhausted = null;
    }
    while (true) {
      if (cancel.isCancelled) return _interrupted(during: false);
      // A spent goal budget dimension stops normal work at once: one
      // tool-less wrap-up request, then the Stop hook ends the goal as
      // budget-limited (see _goalBudgetWrapUp).
      final exhaustedDimension = _goalWrappedUp ? null : _goalExhausted();
      if (exhaustedDimension != null) {
        _goalWrappedUp = true;
        session.goalBudgetExhausted = exhaustedDimension.wire;
        return _goalBudgetWrapUp(cancel, exhaustedDimension);
      }
      if (maxTurns != null && _requests >= maxTurns!) {
        // Stopped by the limit in the middle of the work: one last request,
        // without tools, so the user is told where it stands.
        if (!wrappedUp && _endedInToolCalls()) {
          wrappedUp = true;
          return _wrapUp(cancel);
        }
        return _result('max_turns');
      }
      if (isMain && !compactedForLength) {
        try {
          await Compaction(
            session,
            mainLoop: this,
          ).autoCompactIfNeeded(store, cancel);
        } on Cancelled {
          return _interrupted(during: false);
        } on ApiError catch (error) {
          return _failed(_describe(error));
        }
      }
      _noteBudget();
      final _Answer answer;
      try {
        answer = await _ask(cancel);
      } on Cancelled {
        return _interrupted(during: false);
      } on ApiError catch (error) {
        if (error.promptTooLong && isMain && !compactedForLength) {
          compactedForLength = true;
          try {
            if (await Compaction(
              session,
              mainLoop: this,
            ).compact(store, trigger: 'auto', tooLong: true, cancel: cancel)) {
              continue;
            }
          } on Cancelled {
            return _interrupted(during: false);
          } on ApiError catch (error) {
            return _failed(_describe(error));
          }
        }
        return _failed(_describe(error));
      } on MissingCredentials {
        return _failed(MissingCredentials.message);
      }
      compactedForLength = false;
      if (answer.stopReason == 'refusal') {
        return _failed(
          _describeRefusal(answer),
          stopReason: 'refusal',
          stopDetails: answer.stopDetails,
          requestId: answer.requestId,
        );
      }
      if (answer.stopReason == 'model_context_window_exceeded') {
        return _failed(
          _describeContextWindowExceeded(answer),
          stopReason: 'model_context_window_exceeded',
          requestId: answer.requestId,
        );
      }
      if (answer.loop case final trip?) {
        return _failed(replyLoopMessage(trip), requestId: answer.requestId);
      }
      final calls = [
        for (final block in answer.blocks)
          if (block['type'] == 'tool_use')
            _Call('${block['id']}', '${block['name']}', asMap(block['input'])),
      ];
      if (calls.isEmpty) {
        // An accepted completion proposal locked the tools for its
        // final reply: an empty one earns exactly one retry prompt,
        // then the turn ends through the Stop hooks all the same (the
        // host verifier settles the goal, never this loop).
        if (isMain &&
            session.goalToolsLocked &&
            _goalFinalEmptyRetries == 0 &&
            !answer.blocks.any(
              (block) =>
                  block['type'] == 'text' &&
                  '${block['text'] ?? ''}'.trim().isNotEmpty,
            )) {
          _goalFinalEmptyRetries++;
          stopHookActive = true;
          _appendUser(goalFinalReplyRetryPrompt, meta: true);
          continue;
        }
        if (answer.stopReason == 'max_tokens') {
          session.emitSystem('informational', {
            'level': 'warning',
            'content': 'The answer was cut off at the model\'s output limit.',
          });
        }
        final stop = await _stopHooks(stopHookActive, cancel);
        if (stop == null) return _interrupted(during: false);
        if (stop.stop) return _result('stopped');
        if (stop.blocked) {
          stopHookActive = true;
          _appendUser('Stop hook feedback:\n${stop.feedback}', meta: true);
          continue;
        }
        return _result('end_turn');
      }
      final stopped = await _runCalls(calls, cancel);
      if (cancel.isCancelled) return _interrupted(during: true, calls: calls);
      if (stopped) return _result('stopped');
      if (await _batchHooks(calls, cancel)) return _result('stopped');
      if (cancel.isCancelled) return _interrupted(during: false);
      if (_endsTurn) {
        _endsTurn = false;
        return _result('end_turn');
      }
      // Messages sent meanwhile join the turn here.
      for (final message
          in takeQueued?.call() ?? const <Map<String, Object?>>[]) {
        _appendQueued(message);
      }
    }
  }

  // --- Asking the model --------------------------------------------------------

  /// What the model is told when the turn limit stops it mid-work.
  static const _wrapUpNote =
      'The turn limit has been reached, so you cannot use any more tools. '
      'Do not call tools or change any file. Using only the results so far, '
      'say briefly what is done, what is not done yet, and what the next '
      'step would be.';

  /// Whether the last thing the model did was call tools (not give the
  /// user words): the turn limit has cut its work off.
  bool _endedInToolCalls() {
    for (final message in store.apiMessages().reversed) {
      if (message['role'] != 'assistant') continue;
      return asList(message['content'])
          .any((block) => asMap(block)['type'] == 'tool_use');
    }
    return false;
  }

  /// The one request after the turn limit: no tools, asking for a summary
  /// of where the work stands. A failed request leaves the turn ending as
  /// `max_turns` all the same; cancelling it interrupts the turn.
  Future<LoopResult> _wrapUp(CancelToken cancel) async {
    _appendUser(_wrapUpNote, meta: true);
    final built = buildRequest();
    final request = built.copyWith(
      body: {...built.body, 'tools': const <Object?>[]},
    );
    try {
      await _stream(request, cancel);
    } on Cancelled {
      return _interrupted(during: false);
    } on ApiError {
      // Ends as `max_turns` without the summary.
    } on MissingCredentials {
      // Likewise.
    }
    return _result('max_turns');
  }

  /// The goal budget dimension spent right now, for the main agent with
  /// a goal and a budget: checked before each request at the top of
  /// [runTurn] (as the turn limit is), so spent work stops instead of
  /// running on. The request that spent the last of a dimension still
  /// gets its tool calls run; the next step is the wrap-up.
  BudgetDimension? _goalExhausted() {
    if (!isMain || session.goal == null) return null;
    final budget = session.goalBudget;
    if (budget == null || !budget.hasAny) return null;
    return session.goalBudgetStatusAt(session.goalClock()).exhaustedDimension;
  }

  /// The one tool-less request after a goal budget dimension is spent
  /// (it counts as a request too): a summary of what is done, what is
  /// not, and the exhausted dimension — never a claim the goal is met.
  /// The Stop hooks then end the goal as budget-limited.
  Future<LoopResult> _goalBudgetWrapUp(
    CancelToken cancel,
    BudgetDimension dimension,
  ) async {
    _appendUser(goalBudgetWrapUpNote(dimension), meta: true);
    final built = buildRequest();
    final request = built.copyWith(
      body: {...built.body, 'tools': const <Object?>[]},
    );
    try {
      await _stream(request, cancel);
    } on Cancelled {
      return _interrupted(during: false);
    } on ApiError {
      // Ends as budget-limited without the summary.
    } on MissingCredentials {
      // Likewise.
    }
    if (cancel.isCancelled) return _interrupted(during: false);
    final stop = await _stopHooks(false, cancel);
    if (stop == null) return _interrupted(during: false);
    return _result('end_turn');
  }

  /// Whether the conversation holds system messages (the context, what is
  /// left of the budget): Anthropic's own API, which takes them.
  bool get _systemMessages {
    try {
      return session.client.firstParty && !_refusedBetas.contains(model);
    } on MissingCredentials {
      return false;
    }
  }

  /// Tells the model what is left of the turn's budget after what was
  /// added since its last answer (a prompt, results): kept in the
  /// conversation, so the cache holds.
  void _noteBudget() {
    if (!_systemMessages || store.chain.isEmpty) return;
    if (store.chain.last['type'] != 'user') return;
    final left = AgentPrompt.budget - (asInt(_usage['output_tokens']) ?? 0);
    store.append({
      'type': 'attachment',
      'attachment': {'type': 'total_tokens_reminder', 'text': budgetNote(left)},
      'renderedRole': 'system',
      if (!isMain) ...{'agentId': run.agentId, 'isSidechain': true},
    });
  }

  /// The part of this request that a compaction request can repeat: the
  /// conversation as the provider sees it, the system blocks, the tools,
  /// the model's settings and the cache marks. A shared prefix is only a
  /// real one when the bytes here match the main request's.
  RequestPrefix projectPrefix({List<Map<String, Object?>>? messages}) {
    final info = session.catalog.info(model);
    final inline = _systemMessages;
    final List<Map<String, Object?>> built;
    List<String?>? sources;
    if (messages == null) {
      final tracked = toApiMessagesWithSources(
        store.chain,
        systemNotes: inline,
      );
      built = tracked.messages;
      sources = tracked.sourceModels;
    } else {
      built = messages;
    }
    // A request copy, shaped for this model; the stored chain is never
    // touched, and an already-shaped copy passes through unchanged (see
    // projectOutboundMessages). A caller-supplied [messages] carries no
    // per-message makers, so its thinking is judged by the target alone.
    final conversation = projectOutboundMessages(
      built,
      target: info,
      catalog: session.catalog,
      messageSourceModelIds: sources,
      environment: session.environment,
    );
    final cache = !_truthy(session.environment['DISABLE_PROMPT_CACHING']);
    final maxTokens = _maxTokens(info);
    final settings = _thinking(info, maxTokens);
    _addContext(conversation, inline: inline, settings: settings);
    final texts = [
      ...prompt.system,
      if (!inline) prompt.context,
    ].where((text) => text.trim().isNotEmpty).toList();
    final systemBlocks = [
      for (final (i, text) in texts.indexed)
        {
          'type': 'text',
          'text': text,
          if (cache && (inline || i == texts.length - 1))
            'cache_control': {'type': 'ephemeral'},
        },
    ];
    final toolList = tools.toApi(session);
    if (cache && !inline && toolList.isNotEmpty) {
      toolList[toolList.length - 1] = {
        ...toolList.last,
        'cache_control': {'type': 'ephemeral'},
      };
    }
    if (cache) _markCache(conversation, last: inline ? 1 : 2);
    _addTailReminders(conversation);
    _addPlanReminder(conversation);
    return RequestPrefix(
      model: model,
      info: info,
      messages: conversation,
      system: systemBlocks,
      tools: toolList,
      settings: settings,
      maxTokens: maxTokens,
      cache: cache,
      inline: inline,
      betas: _betas(info, settings, inline: inline),
    );
  }

  /// The request as it stands: the conversation, the tools, the system
  /// prompt, the model's settings.
  ModelRequest buildRequest({List<Map<String, Object?>>? messages}) {
    final prefix = projectPrefix(messages: messages);
    final body = prefix.body;
    return ModelRequest(
      body,
      betas: prefix.betas,
      headers: requestHints(
        session.environment,
        requestClass: isMain ? 'main' : 'subagent',
        agentId: run.agentId,
        agentType: run.agentType,
      ),
    );
  }

  static bool _truthy(String? value) =>
      value != null && value.isNotEmpty && value != '0' && value != 'false';

  int _maxTokens(ModelInfo info) {
    final env = asInt(session.environment['CLAUDE_CODE_MAX_OUTPUT_TOKENS']);
    final asked = env ?? (info.known ? info.defaultMaxTokens : 32000);
    final capped = _maxOutput[model];
    return capped != null && capped < asked ? capped : asked;
  }

  Map<String, Object?> _thinking(ModelInfo info, int maxTokens) {
    final out = <String, Object?>{};
    final chosen = run.effort ?? session.effectiveEffort;
    // None chosen: a known model's own, said (what the API takes for none
    // is higher than some models are best at).
    final effort = chosen ?? (info.known ? info.defaultEffort : null);
    final thinkingOn = session.settings.alwaysThinkingEnabled;
    if (!_refusedThinking.contains(model)) {
      switch (info.thinking) {
        case ThinkingStyle.adaptive:
          if ((thinkingOn == false || effort == 'none') &&
              info.canDisableThinking) {
            out['thinking'] = {'type': 'disabled'};
          } else if (thinkingOn != false) {
            out['thinking'] = {'type': 'adaptive'};
          }
        case ThinkingStyle.budget:
          // On unless turned off: all the output can spare, unless a
          // lower effort was chosen.
          if (thinkingOn != false && effort != 'none' && maxTokens > 1024) {
            final budget =
                asInt(session.environment['MAX_THINKING_TOKENS']) ??
                switch (chosen) {
                  'low' => 4000,
                  'medium' => 10000,
                  _ => 31999,
                };
            out['thinking'] = {
              'type': 'enabled',
              'budget_tokens': budget.clamp(1024, maxTokens - 1),
            };
          }
        case ThinkingStyle.none:
          // A provider's model: only what the user turned on.
          if (!info.known && thinkingOn == true) {
            out['thinking'] = {
              'type': 'enabled',
              'budget_tokens': (maxTokens ~/ 2).clamp(1024, 16000),
            };
          }
      }
    }
    final thinks = switch (out['thinking']) {
      {'type': final String type} => type != 'disabled',
      _ => false,
    };
    // Its thinking as the host asked to see it (summarized, or left out).
    if (session.options.thinkingDisplay case final display?
        when thinks && info.known && !_refusedDisplay.contains(model)) {
      out['thinking'] = {...asMap(out['thinking']), 'display': display};
    }
    // The thinking of earlier turns kept as it was: what was cached still
    // matches.
    if (thinks &&
        info.known &&
        !_refusedContextEdits.contains(model) &&
        !_refusedBetas.contains(model)) {
      out['context_management'] = {
        'edits': [
          {'type': 'clear_thinking_20251015', 'keep': 'all'},
        ],
      };
    }
    final alwaysEffort = _truthy(
      session.environment['CLAUDE_CODE_ALWAYS_ENABLE_EFFORT'],
    );
    if (effort != null &&
        effort != 'none' &&
        !_refusedEffort.contains(model) &&
        ((info.known && info.effortLevels.contains(effort)) || alwaysEffort)) {
      out['output_config'] = {'effort': effort};
    }
    return out;
  }

  List<String> _betas(
    ModelInfo info,
    Map<String, Object?> body, {
    required bool inline,
  }) {
    final betas = <String>[
      if (inline) ..._firstPartyBetas,
      for (final beta in (session.environment['ANTHROPIC_BETAS'] ?? '').split(
        ',',
      ))
        if (beta.trim().isNotEmpty) beta.trim(),
    ];
    // What the request uses of the API's betas, for a model known (one
    // not may be on a provider that knows none).
    if (!inline && info.known && !_refusedBetas.contains(model)) {
      if (body['thinking'] case {'type': final String type}
          when type != 'disabled') {
        betas.add(_thinkingBeta);
      }
      if (body.containsKey('context_management')) betas.add(_contextBeta);
      if (body.containsKey('output_config')) betas.add(_effortBeta);
    }
    // The million-token window of the 4.x models that need asking for it.
    if (session.longContext &&
        isMain &&
        info.known &&
        info.contextWindow <= 200000 &&
        info.family == 'sonnet') {
      betas.add('context-1m-2025-08-07');
    }
    return betas;
  }

  /// Tells the model of its context: the stable reminders with the first
  /// message (the volatile ones go at the tail, in [_addTailReminders]),
  /// and (when [inline]) where it works in a system message after it,
  /// with the turn's settings; system messages in a row made one.
  void _addContext(
    List<Map<String, Object?>> conversation, {
    required bool inline,
    required Map<String, Object?> settings,
  }) {
    if (conversation.isEmpty) return;
    final reminders = [
      for (final text in prompt.reminders)
        if (text.trim().isNotEmpty) {'type': 'text', 'text': text},
    ];
    if (reminders.isNotEmpty) {
      final first = conversation.first;
      conversation[0] = {
        ...first,
        'content': [...reminders, ..._asBlocks(first['content'])],
      };
    }
    if (inline && prompt.context.trim().isNotEmpty) {
      conversation.insert(1, {
        'role': 'system',
        'content': [
          {'type': 'text', 'text': prompt.context},
        ],
        'output_config': ?settings['output_config'],
      });
    }
    for (var i = conversation.length - 1; i > 0; i--) {
      final message = conversation[i];
      final before = conversation[i - 1];
      if (message['role'] != 'system' || before['role'] != 'system') continue;
      final text = [
        for (final m in [before, message])
          for (final block in _asBlocks(m['content'])) '${block['text']}',
      ].join('\n\n');
      conversation[i - 1] = {
        ...before,
        'content': [
          {'type': 'text', 'text': text},
        ],
      };
      conversation.removeAt(i);
    }
  }

  /// Tells the model of the volatile reminders (the repository's state,
  /// the host's notes) with the last message. Added after the cache is
  /// marked, like the plan reminder: recomputed on every request, they
  /// would break the cached prefix of the whole history from an earlier
  /// message, and at the tail they are read fresh instead. The store is
  /// untouched, so next turn they sit at the new tail.
  void _addTailReminders(List<Map<String, Object?>> conversation) {
    if (conversation.isEmpty) return;
    final blocks = [
      for (final text in prompt.tailReminders)
        if (text.trim().isNotEmpty) {'type': 'text', 'text': text},
    ];
    if (blocks.isEmpty) return;
    final last = conversation.last;
    if (last['role'] == 'assistant') return;
    conversation[conversation.length - 1] = {
      ...last,
      'content': [..._asBlocks(last['content']), ...blocks],
    };
  }

  /// Tells the model of plan mode with the last message. Added after the
  /// cache is marked: the reminder is gone from it next turn, and a cache
  /// ending on it would never be read.
  void _addPlanReminder(List<Map<String, Object?>> conversation) {
    if (conversation.isEmpty) return;
    if (isMain && session.permissionMode == 'plan') {
      final last = conversation.last;
      if (last['role'] != 'assistant') {
        final path = session.planFilePath;
        conversation[conversation.length - 1] = {
          ...last,
          'content': [
            ..._asBlocks(last['content']),
            {
              'type': 'text',
              'text': planModeReminder(
                planFile: path,
                exists: session.planExists,
              ),
            },
          ],
        };
      }
    }
  }

  static List<Map<String, Object?>> _asBlocks(Object? content) =>
      switch (content) {
        final String text => [
          {'type': 'text', 'text': text},
        ],
        final List<Object?> blocks => [for (final b in blocks) asMap(b)],
        _ => const [],
      };

  /// Marks where the cache ends: the last message, and (for [last] 2) the
  /// user's message before it, so the next turn reads what this one wrote.
  static void _markCache(
    List<Map<String, Object?>> conversation, {
    required int last,
  }) {
    var marked = 0;
    for (var i = conversation.length - 1; i >= 0 && marked < last; i--) {
      final message = conversation[i];
      if (i != conversation.length - 1 && message['role'] != 'user') continue;
      final blocks = _asBlocks(message['content']);
      if (blocks.isEmpty) continue;
      final lastIndex = blocks.lastIndexWhere(
        (b) => b['type'] != 'thinking' && b['type'] != 'redacted_thinking',
      );
      if (lastIndex < 0) continue;
      blocks[lastIndex] = {
        ...blocks[lastIndex],
        'cache_control': {'type': 'ephemeral'},
      };
      conversation[i] = {...message, 'content': blocks};
      marked++;
    }
  }

  Future<_Answer> _ask(CancelToken cancel) async {
    var attempts = 0;
    while (true) {
      attempts++;
      final request = buildRequest();
      try {
        return await _streamAgain(request, cancel);
      } on ApiError catch (error) {
        // A model the provider does not have (a subagent's `haiku`): the
        // session's own.
        if (error.status == 404 &&
            model != session.resolvedModel &&
            attempts <= 3) {
          model = session.resolvedModel;
          continue;
        }
        if (attempts > 3 || error.status != 400) {
          if (error.authentication &&
              session.settings.apiKeyHelper != null &&
              attempts == 1) {
            session.resetClient();
            continue;
          }
          rethrow;
        }
        // What this model or provider does not take: asked again without.
        final message = error.message.toLowerCase();
        if (message.contains('beta') &&
            request.betas.any(
              (beta) => const [
                _thinkingBeta,
                _contextBeta,
                _effortBeta,
              ].contains(beta),
            ) &&
            !_refusedBetas.contains(model)) {
          _refusedBetas.add(model);
          continue;
        }
        // System messages within the conversation not taken: the layout
        // of other providers from now on.
        if (_systemMessages &&
            message.contains('system') &&
            (message.contains('role') || message.contains('message'))) {
          _refusedBetas.add(model);
          continue;
        }
        if ((message.contains('context_management') ||
                message.contains('clear_thinking')) &&
            request.body.containsKey('context_management')) {
          _refusedContextEdits.add(model);
          continue;
        }
        if (message.contains('display') &&
            asMap(request.body['thinking']).containsKey('display')) {
          _refusedDisplay.add(model);
          continue;
        }
        if (message.contains('thinking') && !_refusedThinking.contains(model)) {
          _refusedThinking.add(model);
          continue;
        }
        if ((message.contains('effort') || message.contains('output_config')) &&
            !_refusedEffort.contains(model)) {
          _refusedEffort.add(model);
          continue;
        }
        if (message.contains('max_tokens') &&
            (_maxOutput[model] ?? 1 << 30) > 8192) {
          final limit = RegExp(r'(\d{4,6})')
              .allMatches(error.message)
              .map((m) => int.parse(m[1]!))
              .where(
                (n) => n >= 1024 && n < (request.body['max_tokens'] as int),
              )
              .fold<int?>(null, (a, b) => a == null || b < a ? b : a);
          _maxOutput[model] = limit ?? 8192;
          continue;
        }
        rethrow;
      }
    }
  }

  /// How many times a reply is asked for again for coming back empty.
  static const _emptyRetries = 2;

  /// How many times a reply is asked for again for thinking in a loop before
  /// it said anything.
  static const _loopRetries = 1;

  /// [_stream], asked again when the reply is lost: one that came back empty
  /// (see [_isEmptyReply]), or whose thinking looped before it said anything
  /// (what it said is void then, and is gone from the conversation). The
  /// conversation is as it was before the request, so the same [request]
  /// asks again. What is not got after the retries is returned as it is.
  Future<_Answer> _streamAgain(ModelRequest request, CancelToken cancel) async {
    var emptied = 0;
    var looped = 0;
    while (true) {
      final answer = await _stream(request, cancel);
      if (cancel.isCancelled) return answer;
      if (answer.loop != null) {
        if (answer.spoke || looped >= _loopRetries) return answer;
        looped++;
        continue;
      }
      if (!_isEmptyReply(answer)) return answer;
      if (emptied >= _emptyRetries) {
        session.emitSystem('informational', {
          'level': 'warning',
          'content':
              'The model answered with nothing, even asked again '
              '$_emptyRetries times.',
        });
        return answer;
      }
      emptied++;
      // Its thinking was kept as lines of the conversation: not to stay in
      // front of the next try.
      if (answer.firstWritten case final first?) store.rewindTo(first);
    }
  }

  Future<_Answer> _stream(ModelRequest request, CancelToken cancel) async {
    if (isMain) session.emitSystem('status', {'status': 'requesting'});
    var started = DateTime.now();
    var accumulator = MessageAccumulator();
    var guard = ReplyLoopGuard();
    ReplyLoopTrip? loop;
    final written = <String>[];
    final blocks = <Map<String, Object?>>[];
    try {
      await for (final event in session.client.stream(
        request,
        cancel: cancel,
        onRetry: (info) => session.emitSystem('api_retry', {
          'attempt': info.attempt,
          'max_retries': info.maxRetries,
          'retry_delay_ms': info.delay.inMilliseconds,
          'error_status': ?info.status,
          'error': ?info.message,
        }),
      )) {
        if (event['type'] == 'stream_restart') {
          // The cut-off attempt was still billed: count its usage before
          // its accumulator is thrown away, and time the next attempt
          // from here so this segment is not counted twice.
          _countUsage(accumulator, started);
          started = DateTime.now();
          // What was kept of the answer cut off is gone with it.
          if (written.isNotEmpty) store.rewindTo(written.first);
          written.clear();
          blocks.clear();
          accumulator = MessageAccumulator();
          guard = ReplyLoopGuard();
          continue;
        }
        if (isMain) {
          _emit({
            'type': 'stream_event',
            'event': event,
            'parent_tool_use_id': null,
            'uuid': newUuid(),
          });
        }
        final finished = accumulator.add(event);
        if (finished != null) {
          blocks.add(finished.block);
          written.add(_keepBlock(accumulator, finished.block));
        }
        loop = guard.feed(event);
        if (loop != null) break;
      }
    } on Cancelled {
      _countUsage(accumulator, started);
      rethrow;
    }
    _countUsage(accumulator, started);
    if (isMain) {
      session.lastUsage = {...accumulator.usage};
      session.requested = true;
    }
    if (loop != null) {
      // Cut off: what was kept of the looping answer goes with it, so no
      // broken block stays in the conversation.
      if (written.isNotEmpty) store.rewindTo(written.first);
      return _Answer(
        const [],
        accumulator.stopReason,
        accumulator.usage,
        requestId: accumulator.requestId,
        messageId: accumulator.id,
        loop: loop,
        spoke: guard.spoke,
      );
    }
    for (final block in blocks) {
      if (block['type'] == 'text') {
        final text = '${block['text'] ?? ''}'.trim();
        if (text.isNotEmpty) _lastText = text;
      }
    }
    return _Answer(
      blocks,
      accumulator.stopReason,
      accumulator.usage,
      stopDetails: accumulator.stopDetails,
      requestId: accumulator.requestId,
      messageId: accumulator.id,
      firstWritten: written.firstOrNull,
    );
  }

  void _countUsage(MessageAccumulator accumulator, DateTime started) {
    if (!accumulator.started) return;
    _requests++;
    // The goal's request budget counts every main-agent request (the
    // tool-less wrap-up included); the goal's start is snapshotted when
    // it is set, so earlier requests never spend it.
    if (isMain) session.goalRequestsUsed++;
    _apiTime += DateTime.now().difference(started);
    final usage = accumulator.usage;
    for (final key in _usage.keys) {
      _usage[key] = (asInt(_usage[key]) ?? 0) + (asInt(usage[key]) ?? 0);
    }
    session.addUsage(accumulator.model ?? model, usage);
    run.tokens +=
        (asInt(usage['input_tokens']) ?? 0) +
        (asInt(usage['cache_read_input_tokens']) ?? 0) +
        (asInt(usage['cache_creation_input_tokens']) ?? 0) +
        (asInt(usage['output_tokens']) ?? 0);
  }

  /// Keeps [block] of the answer in the conversation and tells the host:
  /// one message a block, as Claude Code writes them. Returns its line's
  /// id.
  String _keepBlock(
    MessageAccumulator accumulator,
    Map<String, Object?> block,
  ) {
    Map<String, Object?> messageOf(Map<String, Object?> block) => {
      'id': accumulator.id,
      'type': 'message',
      'role': 'assistant',
      'model': accumulator.model ?? model,
      'content': [block],
      'stop_reason': null,
      'stop_sequence': null,
      'usage': {...accumulator.usage},
    };
    final entry = store.append({
      'type': 'assistant',
      'message': messageOf(block),
      'requestId': ?accumulator.requestId,
      if (!isMain) ...{'agentId': run.agentId, 'isSidechain': true},
    });
    var shown = block;
    if (block['type'] == 'tool_use') {
      if (tools.find('${block['name']}') case final tool?) {
        final input = _safelyMap(
          () => tool.observableInput(asMap(block['input']), session),
        );
        if (input != null) shown = {...block, 'input': input};
      }
    }
    _emit({
      'type': 'assistant',
      'message': messageOf(shown),
      'parent_tool_use_id': _parent,
      'uuid': entry['uuid'],
    });
    if (block['type'] == 'tool_use') {
      run.toolUses++;
      run.lastTool = '${block['name']}';
      run.onToolUse?.call('${block['name']}');
    }
    return entry['uuid'] as String;
  }

  /// Ends the turn with what went wrong said, as the model would say it.
  LoopResult _failed(
    String error, {
    String? stopReason,
    Map<String, Object?>? stopDetails,
    String? requestId,
  }) {
    if (isMain) {
      session.hooks.notify(HookEvent.stopFailure, {
        ..._who,
        'error': error,
        'last_assistant_message': _lastText,
      });
    }
    final message = {
      'id': 'msg_${randomId(20)}',
      'type': 'message',
      'role': 'assistant',
      'model': '<synthetic>',
      'content': [
        {'type': 'text', 'text': error},
      ],
      'stop_reason': stopReason ?? 'stop_sequence',
      'stop_sequence': '',
      'stop_details': ?stopDetails,
      'usage': const {'input_tokens': 0, 'output_tokens': 0},
    };
    final entry = store.append({
      'type': 'assistant',
      'message': message,
      'isApiErrorMessage': true,
      'requestId': ?requestId,
      if (!isMain) ...{'agentId': run.agentId, 'isSidechain': true},
    });
    // The main agent's error is the result's to tell.
    if (!isMain) {
      _emit({
        'type': 'assistant',
        'message': message,
        'parent_tool_use_id': _parent,
        'uuid': entry['uuid'],
        'error': 'api_error',
      });
    }
    return _result('error', error: error, stopReason: stopReason);
  }

  static String _describe(ApiError error) {
    if (error.authentication) {
      return 'API Error: ${error.status ?? ''} ${error.message} · Check the '
              'API key (or the provider set up in BaoCode)'
          .replaceAll('  ', ' ');
    }
    if (error.promptTooLong) return 'Prompt is too long';
    return error.toString();
  }

  static String _describeRefusal(_Answer answer) {
    final category = '${answer.stopDetails?['category'] ?? ''}'.trim();
    final explanation = '${answer.stopDetails?['explanation'] ?? ''}'.trim();
    final String text;
    if (explanation.isNotEmpty) {
      text =
          category.isNotEmpty &&
              !explanation.toLowerCase().contains(category.toLowerCase())
          ? 'The model declined to answer ($category): $explanation'
          : 'The model declined to answer: $explanation';
    } else if (category.isNotEmpty) {
      text =
          'The model declined to answer because its safety filters flagged '
          'this request (category: $category). Try rephrasing your message, '
          'switching models, or starting a new session.';
    } else {
      text =
          'The model declined to answer this request because of its safety '
          'filters. Try rephrasing your message, switching models, or '
          'starting a new session.';
    }
    return _withAnswerIds(text, answer);
  }

  static String _describeContextWindowExceeded(_Answer answer) =>
      _withAnswerIds(
        'The model stopped because the conversation reached its context window '
        'limit. Use /compact or start a new session to continue.',
        answer,
      );

  static String _withAnswerIds(String text, _Answer answer) {
    final ids = [
      if (answer.requestId case final id? when id.isNotEmpty) 'Request ID: $id',
      if (answer.messageId case final id? when id.isNotEmpty) 'Message ID: $id',
    ];
    return ids.isEmpty ? text : '$text\n${ids.join(' · ')}';
  }

  LoopResult _result(String reason, {String? error, String? stopReason}) =>
      LoopResult(
        reason: reason,
        lastText: _lastText,
        requests: _requests,
        usage: {..._usage},
        apiDuration: _apiTime,
        error: error,
        stopReason: stopReason,
      );

  /// The turn was stopped: the calls left unanswered are answered as
  /// stopped, and the model told.
  LoopResult _interrupted({
    required bool during,
    List<_Call> calls = const [],
  }) {
    for (final call in calls) {
      if (call.done) continue;
      call.done = true;
      _appendResult(
        call,
        const ToolOutput('The user interrupted this tool call.', isError: true),
        emitResult: false,
      );
    }
    _appendUser(
      during
          ? '[Request interrupted by user for tool use]'
          : '[Request interrupted by user]',
      emitIt: false,
    );
    return _result('interrupted');
  }

  // --- Messages kept --------------------------------------------------------------

  Map<String, Object?> _appendUser(
    String text, {
    bool meta = false,
    bool emitIt = true,
  }) {
    final entry = store.append({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': text},
        ],
      },
      if (meta) 'isMeta': true,
      if (!isMain) ...{'agentId': run.agentId, 'isSidechain': true},
    });
    if (emitIt) {
      _emit({
        'type': 'user',
        'message': entry['message'],
        'parent_tool_use_id': _parent,
        'uuid': entry['uuid'],
        if (meta) 'isMeta': true,
      });
    }
    return entry;
  }

  /// A message sent while the turn ran, taken up now.
  void _appendQueued(Map<String, Object?> message) {
    if (!isMain) {
      final entry = store.append({
        'type': 'user',
        'message': asMap(message['message']),
        'agentId': run.agentId,
        'isSidechain': true,
      });
      _emit({
        'type': 'user',
        'message': entry['message'],
        'parent_tool_use_id': _parent,
        'uuid': entry['uuid'],
      });
      return;
    }
    final uuid = asString(message['uuid']) ?? newUuid();
    _emit({
      'type': 'command_lifecycle',
      'command_uuid': uuid,
      'state': 'started',
    });
    final entry = store.append({
      'type': 'user',
      'message': asMap(message['message']),
      'uuid': uuid,
    });
    session.checkpoints.begin(uuid);
    _emit({
      'type': 'user',
      'message': entry['message'],
      'parent_tool_use_id': null,
      'uuid': uuid,
      'isReplay': true,
      'timestamp': entry['timestamp'],
    });
  }

  void _appendResult(_Call call, ToolOutput output, {bool emitResult = true}) {
    final content = output.content;
    final block = <String, Object?>{
      'type': 'tool_result',
      'tool_use_id': call.id,
      'content': content is String && content.isEmpty ? '(no output)' : content,
      if (output.isError) 'is_error': true,
    };
    call.sent = block['content'];
    final entry = store.append({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [block],
      },
      'toolUseResult': ?output.result,
      if (!isMain) ...{'agentId': run.agentId, 'isSidechain': true},
    });
    try {
      final resultUuid = asText(entry['uuid']);
      HostFactRecorder.recordToolResult(
        session: session,
        cwd: run.cwd,
        toolName: call.name,
        toolUseId: call.id,
        input: call.input,
        isError: output.isError,
        result: output.result,
        resultEntryUuid: resultUuid,
        isMain: isMain,
      );
      if (!output.isError &&
          (call.name == 'Edit' ||
              call.name == 'Write' ||
              call.name == 'NotebookEdit')) {
        HostFactRecorder.recordFileDiff(
          session: session,
          cwd: run.cwd,
          toolName: call.name,
          toolUseId: call.id,
          input: call.input,
          result: output.result,
          resultEntryUuid: resultUuid,
          isMain: isMain,
        );
      }
    } on Object catch (error) {
      // Host fact recording is best-effort for the tool result itself, but
      // the failure is surfaced and fails acceptance closed instead of being
      // swallowed.
      session.noteHostEvidenceIssue(
        'tool_result ${call.id}: $error',
        taskId: HostFactRecorder.activeTaskFor(session, cwd: run.cwd)?.taskId,
      );
    }
    if (emitResult) {
      _emit({
        'type': 'user',
        'message': entry['message'],
        'parent_tool_use_id': _parent,
        'uuid': entry['uuid'],
        'tool_use_result': ?output.result,
      });
    }
    for (final followUp in output.followUp) {
      final extra = store.append({
        'type': 'user',
        'message': {'role': 'user', 'content': followUp['content']},
        if (followUp['isMeta'] == true) 'isMeta': true,
        if (!isMain) ...{'agentId': run.agentId, 'isSidechain': true},
      });
      _emit({
        'type': 'user',
        'message': extra['message'],
        'parent_tool_use_id': _parent,
        'uuid': extra['uuid'],
        if (followUp['isMeta'] == true) 'isMeta': true,
      });
    }
  }

  // --- Tool calls -------------------------------------------------------------------

  /// How many calls that may run together run at once, in shards: a
  /// model answering with dozens of reads would otherwise start them all
  /// at once. `BAOCODE_MAX_CONCURRENT_TOOLS` in the environment, when it
  /// is a positive number; anything else is the default.
  static const defaultMaxConcurrentTools = 8;

  int get _maxConcurrentTools {
    final fromEnv = asInt(session.environment['BAOCODE_MAX_CONCURRENT_TOOLS']);
    return fromEnv != null && fromEnv > 0 ? fromEnv : defaultMaxConcurrentTools;
  }

  /// Runs [calls]: those that may run together at once, the others in
  /// turn. Returns whether a hook stopped the turn.
  Future<bool> _runCalls(List<_Call> calls, CancelToken cancel) async {
    // What the whole model answer asked for, so the runaway check can see a
    // batch alternating with another (`A -> B -> A -> B`).
    final batchKey = [
      for (final call in calls)
        '${call.name}\u0000${actionFingerprint(call.input)}',
    ].join('\u0000');
    final groups = <List<_Call>>[];
    var groupSafe = false;
    for (final call in calls) {
      final tool = tools.find(call.name);
      final safe =
          tool != null && _safely(() => tool.isConcurrencySafe(call.input));
      if (safe && groupSafe && groups.isNotEmpty) {
        groups.last.add(call);
      } else {
        groups.add([call]);
      }
      groupSafe = safe;
    }
    var stopped = false;
    for (final group in groups) {
      if (cancel.isCancelled) break;
      if (group.length == 1) {
        if (await _runCall(group.single, cancel, batchKey: batchKey)) {
          stopped = true;
        }
      } else {
        // In shards of at most the concurrent limit, so a group of any
        // size never runs all at once. A shard that stops the turn or is
        // cancelled starts no further shard: what was not started is
        // answered as interrupted (or not at all, when stopped).
        final limit = _maxConcurrentTools;
        for (var at = 0; at < group.length; at += limit) {
          if (cancel.isCancelled) break;
          final shard = group.skip(at).take(limit);
          final results = await Future.wait([
            for (final call in shard)
              _runCall(call, cancel, batchKey: batchKey),
          ]);
          if (results.any((r) => r)) stopped = true;
          if (stopped || cancel.isCancelled) break;
        }
      }
      if (stopped) break;
    }
    return stopped;
  }

  static Map<String, Object?>? _safelyMap(
    Map<String, Object?> Function() make,
  ) {
    try {
      return make();
    } on Object {
      return null;
    }
  }

  static bool _safely(bool Function() test) {
    try {
      return test();
    } on Object {
      return false;
    }
  }

  /// Runs one call, from its checks to its answer. Returns whether a hook
  /// stopped the turn.
  Future<bool> _runCall(
    _Call call,
    CancelToken cancel, {
    String? batchKey,
  }) async {
    final tool = tools.find(call.name);
    final context = ToolContext(
      session: session,
      run: run,
      toolUseId: call.id,
      cancel: CancelToken(cancel),
    );
    ToolOutput output;
    var stop = false;
    try {
      if (isMain && session.goalToolsLocked) {
        // The completion proposal was accepted: this turn's remaining
        // work is the final reply, so every later call — update_goal
        // included — is refused without running.
        output = ToolOutput.error(
          'GOAL_COMPLETION_PROPOSED: tool calls are locked for the '
          'rest of this turn because your completion proposal was '
          'accepted. Do not call any more tools; write your final '
          'reply now as plain text, listing every deliverable file '
          'path, and do not claim host-side verification has passed.',
        );
      } else if (tool == null) {
        output = ToolOutput.error(
          '<tool_use_error>There is no tool named ${call.name}.</tool_use_error>',
        );
      } else if (call.input.containsKey('_unparsed')) {
        output = ToolOutput.error(
          '<tool_use_error>The input was not valid JSON.</tool_use_error>',
        );
      } else {
        var input = coerceInput(tool.inputSchema, call.input);
        input = _safelyMap(() => tool.observableInput(input, session)) ?? input;
        // Join before the first await: every call of a shard is registered
        // before any of them reaches execution, so identical calls share it
        // deterministically.
        final ticket = _canJoinInFlight(tool, input)
            ? _singleFlight.join(
                key: singleFlightKey(
                  sessionId: session.sessionId,
                  toolName: tool.name,
                  input: input,
                  cwd: context.cwd,
                ),
                waiterId: call.id,
                turnCancel: cancel,
                waiterCancel: context.cancel,
              )
            : null;
        try {
          final invalid =
              validateSchema(tool.inputSchema, input) ??
              await tool.validate(input, context);
          if (invalid != null) {
            ticket?.abandon();
            output = ToolOutput.error(
              '<tool_use_error>$invalid</tool_use_error>',
            );
          } else {
            PermissionDecision? sharedAllow;
            if (ticket != null) {
              sharedAllow = await _inFlightAllow(tool, input, context);
              if (sharedAllow == null) ticket.abandon();
            }
            final verdict =
                sharedAllow ?? await _authorize(tool, input, context);
            switch (verdict) {
              case PermissionAllow(:final updatedInput):
                input = updatedInput ?? input;
                call.input = input;
                final allowReason = verdict.reason ?? '';
                if (allowReason == 'user' ||
                    allowReason == 'hook' ||
                    allowReason == 'classifier') {
                  _recordPermissionFact(
                    call: call,
                    toolName: tool.name,
                    input: input,
                    decision: 'allow',
                    origin: allowReason,
                    reasonType: allowReason,
                    message: null,
                    context: context,
                  );
                }
                if (ticket != null && sharedAllow != null) {
                  final key = singleFlightKey(
                    sessionId: session.sessionId,
                    toolName: tool.name,
                    input: input,
                    cwd: context.cwd,
                  );
                  if (key == ticket.key) {
                    output = await _runShared(
                      tool,
                      input,
                      context,
                      call,
                      ticket,
                    );
                  } else {
                    ticket.abandon();
                    output = await _executeBudgeted(tool, input, context);
                  }
                } else {
                  output = await _executeBudgeted(tool, input, context);
                }
              case PermissionDeny(:final message, :final interrupt):
                ticket?.abandon();
                _recordPermissionFact(
                  call: call,
                  toolName: tool.name,
                  input: input,
                  decision: 'deny',
                  origin: verdict.reasonType ?? 'policy',
                  reasonType: verdict.reasonType,
                  message: message,
                  context: context,
                );
                denials.add({
                  'tool_name': tool.name,
                  'tool_use_id': call.id,
                  'tool_input': input,
                });
                session.hooks.notify(HookEvent.permissionDenied, {
                  ..._who,
                  'tool_name': tool.name,
                  'tool_input': input,
                  'tool_use_id': call.id,
                  'reason': message,
                  'mcp_server': ?_mcpServer(tool),
                }, query: tool.name);
                session.emitSystem('permission_denied', {
                  'tool_use_id': call.id,
                  'tool_name': tool.name,
                  'message': message,
                });
                output = ToolOutput(message, isError: true);
                if (interrupt) cancel.cancel('denied');
                if (tool.endsTurnWhenDenied && verdict.reasonType == 'user') {
                  _endsTurn = true;
                }
              default:
                ticket?.abandon();
                output = ToolOutput.error('Permission was not granted.');
            }
            if (verdict is PermissionDeny && verdict.reasonType == 'hookStop') {
              stop = true;
            }
          }
        } on Object {
          ticket?.abandon();
          rethrow;
        }
      }
    } on Cancelled {
      return false;
    }
    if (cancel.isCancelled && !call.done) {
      // Answered as stopped by [_interrupted].
      return false;
    }
    call.done = true;
    _appendResult(call, output);
    final reminder = _runaway.observe(
      RunawayObservation(
        actionKey:
            '${tool?.name ?? call.name}\x00${actionFingerprint(call.input)}',
        toolName: tool?.name ?? call.name,
        input: call.input,
        outputText: output.text,
        isError: output.isError,
        errorFamily: output.isError ? errorFamily(output.text) : null,
        batchKey: batchKey,
      ),
    );
    if (reminder != null) _appendUser(reminder, meta: true);
    return stop;
  }

  void _recordPermissionFact({
    required _Call call,
    required String toolName,
    required Map<String, Object?> input,
    required String decision,
    required String origin,
    required String? reasonType,
    required String? message,
    required ToolContext context,
  }) {
    try {
      HostFactRecorder.recordPermissionDecision(
        session: session,
        cwd: context.cwd,
        toolName: toolName,
        toolUseId: call.id,
        input: input,
        decision: decision,
        origin: origin,
        reasonType: reasonType,
        isMain: isMain,
        agentId: isMain ? null : run.agentId,
        message: message,
      );
    } on Object catch (error) {
      // A missing permission fact fails closed at authorization; keep the
      // tool flow going but surface the write failure explicitly.
      session.noteHostEvidenceIssue(
        'permission ${call.id}: $error',
        taskId: HostFactRecorder.activeTaskFor(session, cwd: context.cwd)?.taskId,
      );
    }
  }

  /// Whether [tool] explicitly opted in to in-flight sharing for [input],
  /// with no hook that could see or change each call.
  bool _canJoinInFlight(Tool tool, Map<String, Object?> input) {
    if (!_safely(() => tool.allowsInFlightSharing(input))) return false;
    if (tool.requiresUserInteraction || tool.changesMode) return false;
    return !_hasPerCallHooks;
  }

  bool get _hasPerCallHooks =>
      session.hooks.has(HookEvent.preToolUse) ||
      session.hooks.has(HookEvent.postToolUse) ||
      session.hooks.has(HookEvent.postToolUseFailure) ||
      session.hooks.has(HookEvent.permissionRequest);

  /// Sharing needs a permission answer that needs no user, classifier or
  /// hook: a static allow, reused as the call's verdict so the permission
  /// check is not run twice. Anything else runs each call on its own.
  Future<PermissionAllow?> _inFlightAllow(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    if (_hasPerCallHooks) return null;
    try {
      final verdict = await session.permissions.check(tool, input, context);
      if (verdict is! PermissionAllow || _hasPerCallHooks) return null;
      return verdict;
    } on Object {
      return null;
    }
  }

  /// Runs [tool] once for [ticket]'s flight and marks a result that was
  /// shared with its origin and the calls it was shared with.
  Future<ToolOutput> _runShared(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
    _Call call,
    SingleFlightWaiter<ToolOutput> ticket,
  ) async {
    // Single-flight execution still needs a slot in the unified budget: all
    // waiters of the same flight share one lease (one slot), and a flight
    // that cannot get a slot is refused instead of bypassing the cap.
    final lease = session.resourceBudget.tryAcquire(
      kind: 'tool',
      ownerId: session.sessionId,
      // A tool running inside a delivery task is part of that task's one
      // budget slot; outside a task the flight gets its own slot.
      resourceKey: run.taskId == null
          ? 'tool:${ticket.key}'
          : 'task:${run.taskId}',
    );
    if (lease == null) {
      ticket.abandon();
      return ToolOutput.error(
        'Concurrency budget exhausted '
        '(${session.resourceBudget.active}/'
        '${session.resourceBudget.totalLimit}).',
        result: {
          'status': 'rejected',
          'reason': 'resource_budget',
          ...session.resourceBudget.snapshot().toJson(),
        },
      );
    }
    final SingleFlightResult<ToolOutput> outcome;
    try {
      outcome = await ticket.run((flightCancel) {
        final sharedContext = ToolContext(
          session: session,
          run: run,
          toolUseId: call.id,
          cancel: flightCancel,
        );
        return _execute(tool, input, sharedContext);
      });
    } finally {
      lease.release();
    }
    final participants = outcome.participants;
    // Every tool_use_id that received this Read observation is a valid
    // origin for evidence metadata, not only the one that ran it.
    if (tool.name == 'Read' && !outcome.value.isError) {
      final rawPath = input['file_path'];
      if (rawPath is String) {
        final abs = session.permissions.absolute(rawPath, context.cwd);
        final record = run.readFiles[abs];
        if (record != null && record.shownBy != null) {
          var updated = record;
          for (final id in participants) {
            updated = updated.alsoShownBy(id);
          }
          if (outcome.shared) updated = updated.alsoShownBy(context.toolUseId);
          run.readFiles[abs] = updated;
        }
      }
    }
    if (!outcome.shared && participants.length <= 1) return outcome.value;
    final origin = outcome.originToolUseId;
    final others = [
      for (final id in participants)
        if (id != origin) id,
    ];
    final marker = <String, Object?>{
      'sharedInFlight': true,
      'originToolUseId': origin,
      if (outcome.shared) 'sharedFromToolUseId': origin,
      if (others.isNotEmpty) 'sharedWithToolUseIds': others,
    };
    final result = switch (outcome.value.result) {
      final Map map => <String, Object?>{
        for (final MapEntry(:key, :value) in map.entries) '$key': value,
        ...marker,
      },
      null => marker,
      final other => <String, Object?>{...marker, 'value': other},
    };
    return ToolOutput(
      outcome.value.content,
      isError: outcome.value.isError,
      result: result,
      followUp: outcome.value.followUp,
    );
  }

  Future<void> _settleChangeOperation(
    ExecutionOperationHandle? handle, {
    bool isError = false,
    bool cancelled = false,
    Map<String, Object?>? result,
    String? error,
  }) async {
    if (handle == null) return;
    try {
      await handle.finish(
        isError: isError,
        cancelled: cancelled,
        result: result,
        error: error,
      );
    } on Object {
      // Settlement failures are reflected by the tracker's fail-closed
      // flags; they never hide the tool result from the model.
    }
  }

  Future<ToolOutput> _executeBudgeted(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    final taskId = run.taskId;
    if (taskId == null) return _execute(tool, input, context);
    final lease = session.resourceBudget.tryAcquire(
      kind: 'tool',
      ownerId: session.sessionId,
      resourceKey: 'task:$taskId',
    );
    if (lease == null) {
      return ToolOutput.error(
        'Concurrency budget exhausted '
        '(${session.resourceBudget.active}/'
        '${session.resourceBudget.totalLimit}).',
        result: {
          'status': 'rejected',
          'reason': 'resource_budget',
          ...session.resourceBudget.snapshot().toJson(),
        },
      );
    }
    try {
      return await _execute(tool, input, context);
    } finally {
      lease.release();
    }
  }

  Future<ToolOutput> _execute(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    ToolOutput output;
    final took = Stopwatch()..start();
    final tracker = context.session.changeTracker;
    ExecutionOperationHandle? handle;
    var cancelledDuringCall = false;
    try {
      final readOnly = _safely(() => tool.isReadOnly(input));
      handle = await tracker.beginOperation(
        toolName: tool.name,
        isReadOnly: readOnly,
        input: input,
        cwd: context.cwd,
        agentId: context.run.agentId,
        agentType: context.run.agentType,
        parentToolUseId: context.run.parentToolUseId,
        toolUseId: context.toolUseId,
        cancel: context.cancel,
      );
    } on Cancelled {
      rethrow;
    } on Object {
      // Tracking never blocks tool execution; the operation is absent but
      // the completion gate still uses the baseline snapshot and fails
      // closed on gaps.
      handle = null;
    }
    try {
      handle?.markToolStarted();
      output = await tool.call(input, context);
    } on ToolFailure catch (failure) {
      output = ToolOutput.error(failure.message, result: failure.result);
    } on Cancelled {
      cancelledDuringCall = true;
      await _settleChangeOperation(handle, cancelled: true, error: 'cancelled');
      rethrow;
    } on Object catch (error) {
      output = ToolOutput.error('Error: $error');
    }
    await _settleChangeOperation(
      handle,
      isError: output.isError,
      cancelled: cancelledDuringCall || context.cancel.isCancelled,
      result: output.result is Map
          ? (output.result as Map).cast<String, Object?>()
          : null,
      error: output.isError ? output.text.split('\n').first : null,
    );
    final event = output.isError
        ? HookEvent.postToolUseFailure
        : HookEvent.postToolUse;
    if (session.hooks.has(event)) {
      final post = await session.hooks.run(
        event,
        {
          ..._who,
          'tool_name': tool.name,
          'tool_input': input,
          if (!output.isError) 'tool_response': output.result ?? output.text,
          'tool_use_id': context.toolUseId,
          if (output.isError) ...{
            'error': output.text,
            'is_interrupt': context.cancel.isCancelled,
          },
          'duration_ms': took.elapsedMilliseconds,
          'mcp_server': ?_mcpServer(tool),
        },
        query: tool.name,
        cancel: context.cancel,
      );
      _notifyHookMessages(post);
      final notes = [
        if (post.blocked) '$event hook feedback:\n${post.blockReason}',
        ...post.additionalContext,
      ];
      if (notes.isNotEmpty) {
        output = ToolOutput(
          [
            ..._contentBlocks(output.content),
            for (final note in notes)
              {
                'type': 'text',
                'text': '<system-reminder>\n$note\n</system-reminder>',
              },
          ],
          isError: output.isError,
          result: output.result,
          followUp: output.followUp,
        );
      }
    }
    return output;
  }

  static List<Map<String, Object?>> _contentBlocks(Object content) =>
      switch (content) {
        final String text => [
          if (text.isNotEmpty) {'type': 'text', 'text': text},
        ],
        final List<Object?> blocks => [for (final b in blocks) asMap(b)],
        _ => [
          {'type': 'text', 'text': '$content'},
        ],
      };

  void _notifyHookMessages(HookOutcome outcome) {
    for (final message in [...outcome.systemMessages, ...outcome.errors]) {
      session.emitSystem('informational', {
        'level': outcome.errors.contains(message) ? 'warning' : 'notice',
        'content': message,
      });
    }
  }

  /// Whether [tool] may run with [input]: hooks, rules, the mode, the
  /// classifier, the user.
  Future<PermissionDecision> _authorize(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    var current = input;
    PermissionDecision? decided;
    if (session.hooks.has(HookEvent.preToolUse)) {
      final pre = await session.hooks.run(
        HookEvent.preToolUse,
        {
          ..._who,
          'tool_name': tool.name,
          'tool_input': input,
          'tool_use_id': context.toolUseId,
          'mcp_server': ?_mcpServer(tool),
        },
        query: tool.name,
        cancel: context.cancel,
      );
      _notifyHookMessages(pre);
      if (pre.stop) {
        return PermissionDeny(
          pre.stopReason ?? 'A hook stopped the turn.',
          reasonType: 'hookStop',
        );
      }
      current = pre.updatedInput ?? input;
      if (pre.blocked || pre.decision == 'deny') {
        return PermissionDeny(
          pre.decisionReason ??
              pre.blockReason.trim().nullIfEmpty ??
              'Blocked by a PreToolUse hook',
          reasonType: 'hook',
        );
      }
      if (pre.decision == 'allow') {
        return PermissionAllow(updatedInput: current, reason: 'hook');
      }
      if (pre.decision == 'ask') {
        decided = PermissionAsk(
          message: pre.decisionReason,
          reasonType: 'hook',
        );
      }
    }
    final decision =
        decided ?? await session.permissions.check(tool, current, context);
    switch (decision) {
      case PermissionAllow(:final updatedInput, :final reason):
        return PermissionAllow(
          updatedInput: updatedInput ?? current,
          reason: reason,
        );
      case PermissionDeny():
        return decision;
      case PermissionAsk():
        return _askUser(tool, current, context, decision);
      case PermissionPassthrough(:final suggestions):
        return _askUser(
          tool,
          current,
          context,
          PermissionAsk(suggestions: suggestions),
        );
    }
  }

  Future<PermissionDecision> _askUser(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
    PermissionAsk ask,
  ) async {
    final mode = run.permissionMode;
    final userOnly =
        ask.requiresUserInteraction || tool.requiresUserInteraction;
    if (mode == 'dontAsk' && !userOnly) {
      return PermissionDeny(
        'Permission to use ${tool.name} has not been granted, and the session '
        'does not ask (don\'t-ask mode).',
        reasonType: 'mode',
      );
    }
    final classifies =
        mode == 'auto' ||
        (mode == 'plan' && session.settings.useAutoModeDuringPlan == true);
    if (classifies &&
        !userOnly &&
        ask.classifierApprovable &&
        ask.matchedAskRule == null) {
      final verdict = await _classify(
        tool,
        input,
        context,
        plan: mode == 'plan',
      );
      if (verdict != null) return verdict;
    }
    if (session.hooks.has(HookEvent.permissionRequest)) {
      final hook = await session.hooks.run(
        HookEvent.permissionRequest,
        {
          ..._who,
          'tool_name': tool.name,
          'tool_input': input,
          'permission_suggestions': ask.suggestions,
          'mcp_server': ?_mcpServer(tool),
        },
        query: tool.name,
        cancel: context.cancel,
      );
      if (hook.permissionRequest case final answer?) {
        if (answer['behavior'] == 'allow') {
          return PermissionAllow(
            updatedInput: switch (answer['updatedInput']) {
              final Map<Object?, Object?> updated =>
                updated.cast<String, Object?>(),
              _ => input,
            },
            reason: 'hook',
          );
        }
        if (answer['behavior'] == 'deny') {
          return PermissionDeny(
            asString(answer['message']) ?? 'Denied by a PermissionRequest hook',
            reasonType: 'hook',
            interrupt: answer['interrupt'] == true,
          );
        }
      }
    }
    final Map<String, Object?> response;
    // While the user is asked, a task the run belongs to waits in
    // waiting_input: its timeout is suspended, recovery keeps it open, and
    // the task is not mistaken for closed or done.
    final taskId = run.taskId;
    var parked = false;
    if (taskId != null) {
      try {
        parked = session.orchestrator.markWaitingInput(
          taskId,
          'permission:${tool.name}',
        );
      } on Object catch (error) {
        // Without a durable waiting state, asking could race the task's
        // timeout/recovery: fail closed instead of swallowing the error.
        return PermissionDeny(
          'Permission wait could not be recorded safely: $error',
          reasonType: 'other',
        );
      }
    }
    try {
      response = await context.cancel.guard(
        session.hostRequest('can_use_tool', {
          'tool_name': tool.name,
          'display_name': tool.name,
          'input': input,
          'tool_use_id': context.toolUseId,
          'permission_suggestions': ask.suggestions,
          'description': ?tool.describe(input),
          'decision_reason': ?ask.message,
          'decision_reason_type': ?ask.reasonType,
          'matched_ask_rule': ?ask.matchedAskRule,
          'classifier_approvable': ask.classifierApprovable,
          'requires_user_interaction': userOnly,
          'blocked_path': ?ask.blockedPath,
          if (!isMain) 'agent_id': run.agentId,
        }),
      );
    } on Cancelled {
      if (parked) {
        await _releasePermissionWait(taskId!, reason: 'permission cancelled');
      }
      rethrow;
    } on Object catch (error) {
      if (parked) {
        final resumeError = await _releasePermissionWait(
          taskId!,
          reason: 'permission failed',
        );
        if (resumeError != null) {
          return PermissionDeny(
            'Permission wait could not be resumed safely: $resumeError',
            reasonType: 'other',
          );
        }
      }
      return PermissionDeny(
        'Permission could not be asked for: $error',
        reasonType: 'other',
      );
    }
    if (parked) {
      final resumeError = await _releasePermissionWait(
        taskId!,
        reason: 'permission answered',
      );
      if (resumeError != null) {
        return PermissionDeny(
          'Permission wait could not be resumed safely: $resumeError',
          reasonType: 'other',
        );
      }
    }
    if (response['behavior'] == 'allow') {
      _applyUpdates(asList(response['updatedPermissions']));
      return PermissionAllow(
        updatedInput: switch (response['updatedInput']) {
          final Map<Object?, Object?> updated when updated.isNotEmpty =>
            updated.cast<String, Object?>(),
          _ => input,
        },
        reason: 'user',
      );
    }
    final message = asText(response['message']);
    return PermissionDeny(
      message ??
          'The user said no to this call, so it was not made (an edit, say, '
              'was not written). Stop here, and wait for the user to say how '
              'to go on.',
      reasonType: 'user',
      interrupt: response['interrupt'] == true,
    );
  }

  /// Releases one permission wait and returns an error text when the
  /// durable state could not be resumed (the task is then failed closed).
  Future<String?> _releasePermissionWait(
    String taskId, {
    required String reason,
  }) async {
    try {
      session.orchestrator.resumeInput(taskId, reason: reason);
      return null;
    } on Object catch (error) {
      try {
        final view = session.orchestrator.task(taskId);
        await session.orchestrator.fail(
          taskId: taskId,
          code: OrchestrationFailureCode.stateError,
          reason: 'permission wait state error: $error',
          requesterId: view?.ownerId,
          idempotencyKey: 'orch:wait-state-error:$taskId',
        );
      } on Object {
        // The failure is still returned to the caller.
      }
      return '$error';
    }
  }

  /// Applies what the user allowed from now on.
  void _applyUpdates(List<Object?> updates) {
    for (final raw in updates) {
      final update = asMap(raw);
      final destination =
          SettingsSource.parse(update['destination']) ?? SettingsSource.session;
      switch (update['type']) {
        case 'addRules' || 'replaceRules':
          final rules = [
            for (final rule in asList(update['rules'])) ruleString(asMap(rule)),
          ];
          final behavior = asString(update['behavior']) ?? 'allow';
          session.settings.addRules(rules, behavior, destination);
          session.reloadSettings();
        case 'setMode':
          if (asString(update['mode']) case final mode?) {
            session.setPermissionMode(mode);
          }
        case 'addDirectories':
          final dirs = [...asList(update['directories']).whereType<String>()];
          session.sessionDirectories.addAll(dirs);
          for (final dir in dirs) {
            session.hooks.notify(HookEvent.directoryAdded, {
              'directory': dir,
              'destination': destination.wire,
            });
          }
          if (destination != SettingsSource.session) {
            session.settings.addDirectories(dirs, destination);
            session.reloadSettings();
          }
      }
    }
  }

  /// Auto mode's classifier on a call: allowed, refused, or null to ask
  /// the user (it could not tell).
  Future<PermissionDecision?> _classify(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context, {
    required bool plan,
  }) async {
    try {
      final transcript = transcriptText(store.apiMessages(), maxChars: 12000);
      final action =
          '${tool.name}: ${_actionText(input)}'
          '${plan ? '\n(The session is in plan mode: only actions that change nothing may be allowed.)' : ''}';
      final answer = await session.quickQuery(
        system: classifierSystem,
        prompt: classifierPrompt(transcript, action),
        model: session.resolvedModel,
        cancel: context.cancel,
        maxTokens: 400,
      );
      final json = extractJson(answer);
      switch (json['decision']) {
        case 'allow':
          return PermissionAllow(updatedInput: input, reason: 'classifier');
        case 'block':
          return PermissionDeny(
            'Blocked by auto mode: ${asText(json['reason']) ?? 'this action could be risky'}. '
            'Find a safer way, or ask the user to run it themselves.',
            reasonType: 'classifier',
          );
      }
    } on Cancelled {
      rethrow;
    } on Object {
      // Asked of the user instead.
    }
    return null;
  }

  static String _actionText(Map<String, Object?> input) {
    final text = input.entries
        .where((e) => e.key != 'content' || '${e.value}'.length < 2000)
        .map((e) => '${e.key}: ${e.value}')
        .join('\n');
    return text.length > 4000 ? '${text.substring(0, 4000)}…' : text;
  }

  /// Which subagent a hook fires in: nothing for the main agent.
  Map<String, Object?> get _who => isMain
      ? const {}
      : {'agent_id': run.agentId, 'agent_type': run.agentType ?? ''};

  /// The server of an MCP tool, as hooks are told it.
  static Map<String, Object?>? _mcpServer(Tool tool) => tool is McpTool
      ? {
          'name': tool.server.name,
          'source': tool.server.scope == 'flag' ? 'dynamic' : tool.server.scope,
        }
      : null;

  /// The work in the background that will wake the session, for the Stop
  /// hooks to tell a session done from one waiting.
  List<Map<String, Object?>> _backgroundTasks() => [
    for (final task in session.tasks.running)
      if (task.backgrounded)
        {
          'id': task.id,
          'type': task.isShell ? 'shell' : 'subagent',
          'status': task.status.name,
          'description': _clip(task.description),
          if (task.command case final command?) 'command': _clip(command),
          if (!task.isShell) 'agent_type': ?task.agentType,
        },
  ];

  /// The session's own scheduled prompts (not those kept on disk).
  List<Map<String, Object?>> _sessionCrons() {
    final scheduler = session.scheduler;
    return [
      for (final job in scheduler.jobs.values)
        if (!job.durable)
          {
            'id': job.id,
            'schedule': job.cron,
            'recurring': job.recurring,
            'prompt': _clip(job.prompt),
          },
      if (scheduler.wakeup case final wakeup?)
        {
          'id': 'wakeup',
          'schedule':
              '${wakeup.at.minute} ${wakeup.at.hour} ${wakeup.at.day} '
              '${wakeup.at.month} *',
          'recurring': false,
          'prompt': _clip(wakeup.prompt),
        },
    ];
  }

  /// The PostToolBatch hooks, once all the calls of an answer have run:
  /// what they add goes to the model with the results. Returns whether
  /// one stopped the turn.
  Future<bool> _batchHooks(List<_Call> calls, CancelToken cancel) async {
    if (!session.hooks.has(HookEvent.postToolBatch)) return false;
    final HookOutcome outcome;
    try {
      outcome = await session.hooks.run(HookEvent.postToolBatch, {
        ..._who,
        'tool_calls': [
          for (final call in calls)
            {
              'tool_name': call.name,
              'tool_input': call.input,
              'tool_use_id': call.id,
              'tool_response': ?call.sent,
            },
        ],
      }, cancel: cancel);
    } on Cancelled {
      return false;
    }
    _notifyHookMessages(outcome);
    if (outcome.stop) return true;
    final notes = [
      if (outcome.blocked)
        'PostToolBatch hook feedback:\n${outcome.blockReason}',
      ...outcome.additionalContext,
    ];
    if (notes.isNotEmpty) _appendUser(notes.join('\n\n'), meta: true);
    return false;
  }

  // --- Stopping ---------------------------------------------------------------------

  /// The Stop (or SubagentStop) hooks' say on ending the turn; null when
  /// the turn was stopped meanwhile.
  Future<HookOutcome?> _stopHooks(bool active, CancelToken cancel) async {
    final event = isMain ? HookEvent.stop : HookEvent.subagentStop;
    if (!session.hooks.has(event)) return HookOutcome.empty;
    try {
      final outcome = await session.hooks.run(
        event,
        {
          ..._who,
          'stop_hook_active': active,
          if (!isMain) 'agent_transcript_path': ?store.file,
          'last_assistant_message': _lastText,
          'background_tasks': _backgroundTasks(),
          'session_crons': _sessionCrons(),
        },
        query: isMain ? null : run.agentType,
        cancel: cancel,
      );
      _notifyHookMessages(outcome);
      return outcome;
    } on Cancelled {
      return null;
    }
  }
}

/// A main request's prefix, shared with the compaction request so the
/// provider reads the cache the main request wrote. Repeating it byte for
/// byte is what makes the sharing real: append the compaction control after
/// these messages rather than changing the last one.
class RequestPrefix {
  const RequestPrefix({
    required this.model,
    required this.info,
    required this.messages,
    required this.system,
    required this.tools,
    required this.settings,
    required this.maxTokens,
    required this.cache,
    required this.inline,
    required this.betas,
  });

  final String model;
  final ModelInfo info;
  final List<Map<String, Object?>> messages;
  final List<Map<String, Object?>> system;
  final List<Map<String, Object?>> tools;
  final Map<String, Object?> settings;
  final int maxTokens;
  final bool cache;
  final bool inline;
  final List<String> betas;

  /// The main request's body, built from exactly the parts shared with a
  /// compaction request.
  Map<String, Object?> get body => {
    'model': model,
    'messages': messages,
    'system': system,
    if (tools.isNotEmpty) 'tools': tools,
    'max_tokens': maxTokens,
    ...settings,
  };

  /// A body for the compaction request: its own system blocks and messages
  /// replace the shared ones; everything before them stays identical.
  Map<String, Object?> bodyWith({
    required List<Map<String, Object?>> system,
    required List<Map<String, Object?>> messages,
    int? maxTokens,
    Map<String, Object?>? settings,
  }) => {
    'model': model,
    'messages': messages,
    'system': system,
    if (tools.isNotEmpty) 'tools': tools,
    'max_tokens': maxTokens ?? this.maxTokens,
    ...settings ?? this.settings,
  };
}

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}

/// [text], clipped at 1000 characters as hooks are told long values.
String _clip(String text) => text.length <= 1000
    ? text
    : '${text.substring(0, 1000)}… [+${text.length - 1000} chars]';

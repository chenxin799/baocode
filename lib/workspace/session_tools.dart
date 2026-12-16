import 'dart:async';

import 'package:bao_agent/bao_agent.dart'
    show
        CancelToken,
        Cancelled,
        DeliveryBaseline,
        DeliveryPhase,
        DeliveryTaskStore,
        DoneCriterion,
        HostSessionTools,
        OrchestratedTask,
        OrchestrationDeliveryRejected,
        OrchestrationError,
        OrchestrationErrorCode,
        OrchestrationResult,
        OrchestrationTree,
        parseDoneWhen,
        precheckSection,
        ResourceBudget,
        runDoneChecks,
        TaskOrchestrator;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../bots/bot_tools.dart';
import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../ide/git/git_checkout.dart' show ideSanitizeBranchName;
import '../ide/git/git_service.dart';
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/claude_code/claude_sdk_tools.dart';
import '../kernel/kernel_types.dart';
import '../remote/project_host.dart';
import '../remote/remote_services.dart' show remoteGitService;
import '../platform/data_dir.dart';
import '../remote/ssh_host.dart' show SshHost;
import 'conversation_search_tool.dart';
import 'preference_store.dart';
import 'round_budget.dart';
import 'agent_work_path.dart';
import 'task_report.dart';
import 'chat_branch_bar.dart' show ideNewWorktreePath;
import 'workspace.dart';

/// A completion criterion a machine may check against a file, or plain text.
/// The report carries a precheck of each check; it never blocks or judges
/// success. Mirrors the Agent tool's `done_when`.
const Map<String, Object?> _doneWhenSchema = {
  'type': 'array',
  'description':
      'Structured acceptance criteria. A machine-checkable item is '
      '{text, check:{kind, file, all?/any?}}, where kind is file_exists | '
      'contains | not_contains | heading. Plain strings need no check.',
  'items': {
    'oneOf': [
      {'type': 'string'},
      {
        'type': 'object',
        'properties': {
          'text': {'type': 'string'},
          'check': {
            'type': 'object',
            'properties': {
              'kind': {
                'type': 'string',
                'enum': ['file_exists', 'contains', 'not_contains', 'heading'],
              },
              'file': {'type': 'string'},
              'all': {
                'type': 'array',
                'items': {'type': 'string'},
              },
              'any': {
                'type': 'array',
                'items': {'type': 'string'},
              },
            },
            'required': ['kind', 'file'],
            'additionalProperties': false,
          },
        },
        'required': ['text', 'check'],
        'additionalProperties': false,
      },
    ],
  },
};

/// Whether a project's agents may see the user's other conversations and
/// write to them (#934): the `chat.sessionTools` setting, off unless set.
/// Read as an agent starts: one started before has the tools as it had.
abstract final class SessionToolsSetting {
  static const settingKey = 'chat.sessionTools';

  /// Written when off; on, the setting is left out.
  static const off = false;

  /// On unless set to false.
  static bool enabled(Object? setting) => setting != false;

  /// The setting as it is now; main() points it at settings.json.
  static bool Function() current = () => true;

  /// The most conversations one conversation hands work to that run at
  /// once (`chat.sessionMaxConcurrent`): starting or resuming past it is
  /// refused with the count, until one finishes.
  static const maxConcurrentKey = 'chat.sessionMaxConcurrent';

  /// The limit when unset or not positive.
  static const defaultMaxConcurrent = 4;

  /// The limit [setting] names: a positive integer (or its text), else
  /// the default.
  static int limitOf(Object? setting) {
    final value = switch (setting) {
      final int number => number,
      final num number => number.toInt(),
      final String text => int.tryParse(text.trim()),
      _ => null,
    };
    return value != null && value > 0 ? value : defaultMaxConcurrent;
  }

  /// The limit as it is now; main() points it at settings.json. A
  /// non-positive value stands for the default.
  static int Function() maxConcurrent = () => defaultMaxConcurrent;

  /// Whether a conversation that is itself a sub-conversation (started
  /// from another by `session_new`, or asked beside it) may itself hand
  /// work on (`chat.allowNestedSubagents`): off unless set true, for a
  /// bot's legitimate multi-level delegation.
  static const nestedKey = 'chat.allowNestedSubagents';

  /// On only when set to true.
  static bool nestedOf(Object? setting) => setting == true;

  /// Whether nested handing-on is allowed now; main() points it at
  /// settings.json.
  static bool Function() nestedCurrent = () => false;
}

/// The bots, as the session tools see them: a bot looking after the user's
/// agents has the tools as a project's agent does, but for what it is told
/// of those it hands work to, which its own rules decide.
abstract interface class SessionToolsBots {
  /// The name of the bot working in [cwd]; null for none.
  String? botNameAt(String cwd);

  /// The bot in [cwd] handed [thread] work: told of it as its rules say.
  void handed(String cwd, AgentThread thread);

  /// Those the bot in [cwd] handed work to.
  Set<AgentThread> handedBy(String cwd);

  /// What the bot in [cwd] is told of one it handed work to, for the
  /// tools' answers.
  String toldOf(String cwd);
}

/// The tools an agent coordinating others has (`mcp__baocode__session_*`),
/// with [SessionToolsSetting] on: the user's conversations listed, read
/// (without waking them), started, written to (one with no process
/// resumed as it was, one at work given it in its queue), stopped and
/// waited on, and the files each edited listed. Each the agent started or
/// wrote to reports back to it by itself ([_Reports]). The bots that look
/// after the user's agents have them too ([SessionToolsBots]).
abstract final class SessionTools {
  static const names = [
    'session_list',
    'session_read',
    'conversation_search',
    'session_new',
    'session_send',
    'session_models',
    'session_wait',
    'session_stop',
    'session_rename',
    'session_changes',
  ];

  /// What the agent is told of them, as the server's instructions.
  static const _feature = 'sessions';

  static const _instructions =
      "Coordinating the user's other agent conversations, when they ask "
      'you to (session_* tools): session_new starts one on a task, in a '
      'project of theirs (worktree: on a branch of its own, for work beside '
      'others in one repository); session_send hands one more work. Only a '
      'few conversations you handed work to run at once: past the limit a '
      'new one (or a resumed one) is refused with the count (active/limit) '
      'until one finishes, and a conversation started from another cannot '
      'hand work onward itself. Each '
      'you start or write to reports back by itself, in a message to you, '
      'once it is done, fails or waits on the user, with its whole reply: '
      'hand out the work, go on with your own, and take up each report as '
      'it comes rather than waiting (session_wait only when there is '
      'nothing else to do). Only the user answers what one waits on them '
      'for: tell them. session_changes lists the files one edited, to '
      'check its work; session_rename updates a conversation\'s title '
      'without waking or interrupting it; session_models, the models one '
      'can be on, as the user picks them.';

  /// What was sent lately, by whom to whom: the same task not sent twice.
  /// Keyed by the asking conversation (or where one with none works),
  /// pruned as they age out.
  static final Map<(String, String), (String, DateTime)> _sent = {};

  /// Places taken between admission and handing over (a worktree being
  /// made, say), by the caller asking: counted with those at work, so
  /// dispatches at once cannot pass together.
  static final Map<String, int> _pending = {};

  static const _resendAfter = Duration(minutes: 10);

  /// A reply read whole: long enough for an agent's report. A report
  /// itself carries only [taskReportExcerptChars] of it, the rest by
  /// `session_read` offset (see task_report.dart).
  static const _whole = 20000;

  static _Reports? _reports;

  static SessionToolsBots? _bots;

  /// App-side AC4 task orchestration and unified budget for session_* work
  /// (model and host entry share one TaskOrchestrator/ResourceBudget).
  static _SessionTaskBridge? _bridge;

  static void register(
    Workspace workspace, {
    SessionToolsBots? bots,
    PreferenceStore? store,
    String? taskStateFile,
  }) {
    _reports?.dispose();
    _bridge = _SessionTaskBridge(workspace, stateFile: taskStateFile);
    _reports = _Reports(workspace, store: store);
    _bots = bots;
    for (final tool in _tools(workspace)) {
      ClaudeSdkTools.register(tool);
    }
    ClaudeSdkTools.instructFor(
      _feature,
      (cwd) => _offeredIn(workspace, cwd) ? _instructions : null,
    );
  }

  static void unregister() {
    for (final name in names) {
      ClaudeSdkTools.unregister(name);
    }
    ClaudeSdkTools.instruct(_feature, null);
    _reports?.dispose();
    _reports = null;
    _bridge = null;
    _bots = null;
    _sent.clear();
    _pending.clear();
  }

  /// The app-side task orchestrator (AC4) used by the session_* tools and
  /// host entry; null when session tools are not registered.
  static TaskOrchestrator? get taskOrchestrator => _bridge?.orchestrator;

  /// The app-side unified resource budget shared by handed conversations.
  static ResourceBudget? get resourceBudget => _bridge?.budget;

  /// The owner key the host entry uses when [ownerId] is not given.
  static String hostOwnerId({
    required String cwd,
    String? sessionId,
    String? ownerId,
  }) {
    if (ownerId != null && ownerId.trim().isNotEmpty) return ownerId.trim();
    final bot = _botAt(cwd);
    if (bot != null) return 'bot:$cwd';
    return 'caller:${sessionId ?? cwd}';
  }

  /// Host-callable entry: start a real conversation through the AC4
  /// orchestrator and unified budget. Replaying [idempotencyKey] returns
  /// the same task/thread without creating another conversation.
  static Future<OrchestrationResult> hostStart({
    required String cwd,
    required String text,
    String? sessionId,
    String? project,
    String? title,
    String? model,
    String? worktree,
    Object? doneWhen,
    String? userWords,
    String? idempotencyKey,
    String? taskId,
    String? ownerId,
    List<String> dependencies = const [],
    List<String> files = const [],
    String? parentTaskId,
    bool checkConflicts = false,
    bool autoStart = true,
  }) async {
    final bridge = _requireBridge();
    bridge.syncNow();
    final projectEntry = bridge.projectFor(project, cwd);
    final caller = _threadWithId(bridge.workspace, sessionId);
    final owner = hostOwnerId(cwd: cwd, sessionId: sessionId, ownerId: ownerId);
    final modelOption = switch (model) {
      final String name when name.trim().isNotEmpty => _modelNamed(
        caller?.session.models?.options ?? const [],
        name.trim(),
      ),
      _ => null,
    };
    final criteria = doneWhen == null
        ? const <DoneCriterion>[]
        : parseDoneWhen(doneWhen);
    final words = switch (userWords) {
      final String value when value.trim().isNotEmpty => value.trim(),
      _ => null,
    };
    final key =
        idempotencyKey ??
        'app:host:new:$owner:${DateTime.now().microsecondsSinceEpoch}:'
            '${bridge.nextSequence()}';
    return bridge.startConversation(
      project: projectEntry,
      caller: caller,
      callerCwd: cwd,
      callerSessionId: sessionId,
      text: text,
      title: title,
      model: modelOption,
      worktree: worktree,
      doneWhen: criteria,
      userWords: words,
      idempotencyKey: key,
      taskId: taskId,
      ownerId: owner,
      dependencies: dependencies,
      files: files,
      parentTaskId: parentTaskId,
      checkConflicts: checkConflicts,
      autoStart: autoStart,
    );
  }

  /// Host-callable entry: idempotently send a message to the conversation
  /// bound to [taskId]. Fails with [OrchestrationDeliveryRejected] when no
  /// live conversation is bound (never records a fake `sent`).
  static Future<OrchestrationResult> hostSend({
    required String taskId,
    required String idempotencyKey,
    required String message,
    String? cwd,
    String? sessionId,
    String? ownerId,
  }) async {
    final bridge = _requireBridge();
    bridge.syncNow();
    final task = bridge.orchestrator.task(taskId);
    if (task == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'task $taskId does not exist',
      );
    }
    final owner =
        ownerId ??
        (cwd != null
            ? hostOwnerId(cwd: cwd, sessionId: sessionId)
            : task.ownerId);
    return bridge.sendHost(
      taskId: taskId,
      idempotencyKey: idempotencyKey,
      message: message,
      requesterId: owner,
      callerCwd: cwd ?? task.meta.cwd,
      callerSessionId: sessionId,
    );
  }

  /// Host-callable entry: cancel one owned orchestration task (and its
  /// conversations/children), never touching unrelated conversations.
  static Future<OrchestrationResult> hostStop({
    required String taskId,
    required String idempotencyKey,
    String reason = 'stopped by host',
    String? ownerId,
    String? cwd,
    String? sessionId,
  }) async {
    final bridge = _requireBridge();
    bridge.syncNow();
    final task = bridge.orchestrator.task(taskId);
    if (task == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'task $taskId does not exist',
      );
    }
    final owner =
        ownerId ??
        (cwd != null
            ? hostOwnerId(cwd: cwd, sessionId: sessionId)
            : task.ownerId);
    final result = await bridge.hostTools.stop(
      taskId: taskId,
      idempotencyKey: idempotencyKey,
      reason: reason,
      requesterId: owner,
    );
    bridge.cleanupStopped(result);
    return result;
  }

  /// Host-callable entry: retry a failed/cancelled task as a new attempt
  /// with a real conversation launch (idempotent by [idempotencyKey]).
  static Future<OrchestrationResult> hostRetry({
    required String taskId,
    required String idempotencyKey,
    String? ownerId,
    String? cwd,
    String? sessionId,
  }) async {
    final bridge = _requireBridge();
    bridge.syncNow();
    final task = bridge.orchestrator.task(taskId);
    if (task == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'task $taskId does not exist',
      );
    }
    final owner =
        ownerId ??
        (cwd != null
            ? hostOwnerId(cwd: cwd, sessionId: sessionId)
            : task.ownerId);
    return bridge.retryHost(
      taskId: taskId,
      idempotencyKey: idempotencyKey,
      ownerId: owner,
    );
  }

  static List<OrchestratedTask> hostTasks() {
    final bridge = _bridge;
    if (bridge == null) return const [];
    bridge.syncNow();
    return bridge.orchestrator.tasks();
  }

  static OrchestrationTree? hostTaskTree(String taskId) {
    final bridge = _bridge;
    if (bridge == null) return null;
    bridge.syncNow();
    return bridge.orchestrator.tree(taskId);
  }

  static Future<void> syncHostTasks() async {
    _bridge?.syncNow();
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }

  static _SessionTaskBridge _requireBridge() {
    final bridge = _bridge;
    if (bridge == null) {
      throw StateError('Session tools are not registered.');
    }
    return bridge;
  }

  /// A project's agent's with the setting on; a bot's whatever it says
  /// (its abilities decide, [ClaudeSdkTools.gate]).
  static bool _offeredIn(Workspace workspace, String cwd) =>
      _botAt(cwd) != null ||
      SessionToolsSetting.current() && !workspace.isAppFolder(cwd);

  static String? _botAt(String cwd) => _bots?.botNameAt(cwd);

  /// What the agent in [cwd] is told of one it handed work to.
  static String _toldOf(String cwd) => _botAt(cwd) == null
      ? 'It reports back to you by itself: go on meanwhile.'
      : _bots!.toldOf(cwd);

  static List<ClaudeSdkTool> _tools(Workspace workspace) {
    bool offeredIn(String cwd) => _offeredIn(workspace, cwd);

    /// The conversations listed, but the one asking.
    List<AgentThread> chats(ClaudeSdkCall call) => [
      for (final thread in workspace.threads)
        if (!thread.archived &&
            !workspace.isAppFolder(thread.project.path) &&
            workspace.listsInSidebar(thread) &&
            !_isCaller(thread, call))
          thread,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    AgentThread chat(Object? id, ClaudeSdkCall call) {
      for (final thread in workspace.threads) {
        if (thread.id != id && BotTools.idOf(thread) != id) continue;
        if (_isCaller(thread, call)) {
          throw ArgumentError('That is this conversation.');
        }
        if (workspace.isAppFolder(thread.project.path)) break;
        return thread;
      }
      throw StateError('No session $id. List them with session_list.');
    }

    /// Those the agent asking started or wrote to.
    Set<AgentThread> mine(ClaudeSdkCall call) => _botAt(call.cwd) == null
        ? _reports?.mine[call.sessionId] ?? const {}
        : _bots!.handedBy(call.cwd);

    /// Who asks, for places taken but not handed over yet: the bot in
    /// [call]'s folder, else its conversation (or the folder, lacking one).
    String callerKey(ClaudeSdkCall call) => _botAt(call.cwd) != null
        ? 'bot:${call.cwd}'
        : 'caller:${call.sessionId ?? call.cwd}';

    /// Takes a place for [call], held until handed over (see [_pending]).
    void takePlace(ClaudeSdkCall call) {
      final key = callerKey(call);
      _pending[key] = (_pending[key] ?? 0) + 1;
    }

    /// Gives back a place [takePlace] took for [call].
    void giveBack(ClaudeSdkCall call) {
      final key = callerKey(call);
      final left = (_pending[key] ?? 1) - 1;
      if (left > 0) {
        _pending[key] = left;
      } else {
        _pending.remove(key);
      }
    }

    /// Whether [thread] holds one of its asker's places: at work, with
    /// work queued behind its turn, or waiting on the user.
    bool occupies(AgentThread thread) {
      final state = _stateOf(thread);
      return _working(state) || state == _State.waiting;
    }

    /// Those handed work by [call] is counted by: the ones it started or
    /// wrote to, and the sub-conversations listed under it.
    Set<AgentThread> handedSet(ClaudeSdkCall call) => {
      ...mine(call),
      if (_callerOf(workspace, call) case final caller?)
        ...workspace.asidesOf(caller),
    };

    /// How many places [call]'s handed conversations hold now, with no
    /// place taken but not handed over.
    int activeHanded(ClaudeSdkCall call) =>
        handedSet(call).where(occupies).length +
        (_pending[callerKey(call)] ?? 0);

    /// Why [call] may not hand work on: it is itself a sub-conversation
    /// (started from another, or asked beside it), and nested handing-on
    /// is off. Null when it may: a top-level conversation, no
    /// conversation asking (a bot by folder), or the switch on.
    String? nestedRefusal(ClaudeSdkCall call, {required bool started}) {
      if (SessionToolsSetting.nestedCurrent()) return null;
      final caller = _callerOf(workspace, call);
      if (caller == null || workspace.parentOf(caller) == null) return null;
      return started
          ? 'Not started: nested delegation is off. This conversation is '
                'itself a sub-conversation, so it cannot start another: '
                'do the work itself, or hand it back to the conversation '
                'above it.'
          : 'Not delivered: nested delegation is off. This conversation '
                'is itself a sub-conversation, so it cannot hand work on: '
                'do the work itself, or hand it back to the conversation '
                'above it.';
    }

    /// Why [call] may not take another place: too many of those it handed
    /// work to are at work already, with the count. Null when it may.
    String? limitRefusal(ClaudeSdkCall call, {required bool started}) {
      SessionTools._bridge?.syncNow();
      final limit = SessionToolsSetting.maxConcurrent();
      final effective = limit > 0
          ? limit
          : SessionToolsSetting.defaultMaxConcurrent;
      final active = activeHanded(call);
      if (active < effective) return null;
      return '${started ? 'Not started' : 'Not delivered'}: too many '
          'conversations handed work are at work (active '
          '$active/$effective). Wait for one to finish, then try again.';
    }

    /// The project [name] names (its name or folder); the asking agent's
    /// own for none, a project's agent's.
    Project projectNamed(Object? name, ClaudeSdkCall call) {
      final listed = [
        for (final project in workspace.sidebarProjects)
          if (!workspace.isAppFolder(project.path)) project,
      ];
      String theirs() =>
          'Theirs: ${listed.map((project) => '${project.name} (${project.path})').join(', ')}';
      if (name is! String || name.trim().isEmpty) {
        final own =
            _callerOf(workspace, call)?.project ??
            workspace.projectAt(call.cwd);
        if (workspace.isAppFolder(own.path)) {
          throw ArgumentError('Name its project. ${theirs()}');
        }
        return own;
      }
      final named = name.trim();
      return listed.where((project) => project.path == named).firstOrNull ??
          listed.where((project) => project.name == named).firstOrNull ??
          (throw ArgumentError('No project "$named". ${theirs()}'));
    }

    String titled(Map<String, Object?> input, String? _) =>
        '${input['session'] ?? ''}';

    ClaudeSdkTool tool(
      String name,
      String description,
      Map<String, Object?> properties,
      Future<Object> Function(Map<String, Object?> input, ClaudeSdkCall call)
      run, {
      List<String> required = const [],
      String Function(Map<String, Object?> input, String? output)? summary,
    }) => ClaudeSdkTool(
      name: name,
      description: description,
      inputSchema: {
        'type': 'object',
        'properties': properties,
        if (required.isNotEmpty) 'required': required,
      },
      run: run,
      kind: ToolKind.other,
      summary: summary,
      offeredIn: offeredIn,
    );

    const sessionId = {
      'type': 'string',
      'description': "The conversation's id, as session_list gives it.",
    };

    return [
      tool(
        'session_list',
        "Lists the user's other agent conversations in BaoCode, latest "
            'first: id | project | title | status (waiting = on the user; '
            'running; failed; idle) | when it last moved | its model, and '
            '"yours" for one you started or wrote to. Those with no process now are '
            'listed too. Only for when the user has you coordinate other '
            'conversations: do not look through them unasked.',
        {
          'project': {
            'type': 'string',
            'description': "Only this project's (its name or folder).",
          },
          'status': {
            'type': 'string',
            'enum': ['all', 'waiting', 'running', 'failed', 'idle'],
          },
          'query': {
            'type': 'string',
            'description': 'Only those whose title has this in it.',
          },
          'mine': {
            'type': 'boolean',
            'description': 'Only those you started or wrote to.',
          },
          'limit': {'type': 'integer', 'description': 'At most; 20 if none.'},
        },
        (input, call) async {
          final project = input['project'] as String?;
          final status = input['status'] as String? ?? 'all';
          final query = (input['query'] as String?)?.toLowerCase();
          final yours = mine(call);
          final onlyMine = input['mine'] == true;
          final limit = ((input['limit'] as num?)?.toInt() ?? 20).clamp(1, 100);
          final lines = [
            for (final thread in chats(call))
              if ((project == null ||
                      thread.project.name == project ||
                      thread.project.path == project) &&
                  (status == 'all' || BotTools.statusOf(thread) == status) &&
                  (query == null ||
                      thread.title.toLowerCase().contains(query)) &&
                  (!onlyMine || yours.contains(thread)))
                '${idOf(thread)} | ${thread.project.name} | '
                    '${thread.title} | ${BotTools.statusOf(thread)} | '
                    '${BotTools.ago(thread.updatedAt)}'
                    '${switch (_modelOf(thread)) {
                      final model? => ' | $model',
                      null => '',
                    }}'
                    '${yours.contains(thread) ? ' | yours' : ''}',
          ];
          return lines.isEmpty ? 'None.' : lines.take(limit).join('\n');
        },
      ),
      tool(
        'session_read',
        "Where another conversation stands: its status, what waits in its "
            'queue, what it waits on the user for, and its last items (the '
            "user's messages, its replies, its steps in short). With "
            'offset, its last reply continues from that character, as a '
            "report's continuation pointer gives it. Reading does "
            'not wake it.',
        {
          'session': sessionId,
          'count': {
            'type': 'integer',
            'description': 'How many of its last items; 12 if none.',
          },
          'skip': {
            'type': 'integer',
            'description':
                'How many of its last items to pass over first: to read '
                'further back.',
          },
          'full': {
            'type': 'boolean',
            'description':
                'Messages and replies whole, not clipped at 600 characters.',
          },
          'offset': {
            'type': 'integer',
            'description':
                'Character offset into its last reply to continue reading '
                'from, as a truncated report\'s continuation pointer gives '
                'it — session_read(session: …, offset: 2000), then 4000, '
                'and so on. 0 or omitted reads as before. With an offset, '
                'the reply from there is read one page at a time (2000 '
                'characters, or a whole-reply page with full), past the '
                'end saying so; a conversation that said nothing last '
                'continues its items shown instead.',
          },
        },
        (input, call) async {
          final thread = chat(input['session'], call);
          final (:session, :loaded) = await _opened(thread);
          final count = ((input['count'] as num?)?.toInt() ?? 12).clamp(1, 60);
          var skip = ((input['skip'] as num?)?.toInt() ?? 0).clamp(0, 100000);
          final max = input['full'] == true ? _whole : 600;
          final lines = <String>[];
          for (
            var i = session.itemCount - 1;
            i >= 0 && lines.length < count;
            i--
          ) {
            if (BotTools.lineOf(session.itemAt(i), max: max) case final line?) {
              if (skip > 0) {
                skip--;
              } else {
                lines.add(line);
              }
            }
          }
          final head =
              '"${thread.title}" in ${thread.project.name} '
              '(${thread.project.path}): ${BotTools.statusOf(thread)}, '
              'last moved ${BotTools.ago(thread.updatedAt)}'
              '${switch (_modelOf(thread)) {
                final model? => ', on $model',
                null => '',
              }}.';
          final middle = <String>[
            if (!loaded)
              '(Its history was still loading: this may be incomplete.)',
            if (_waitsFor(session) case final asked?)
              '$asked Only the user can answer it.',
            for (final (_, message) in session.queued)
              'Queued: ${message.text.trim()}',
          ];
          // Continuing a reply by character offset (a report's pointer):
          // its last reply from there, one page at a time; with none
          // said, the items above continued by offset instead. Without
          // an offset, reads exactly as before.
          final offset = ((input['offset'] as num?)?.toInt() ?? 0).clamp(
            0,
            1 << 30,
          );
          if (offset > 0) {
            final page = input['full'] == true
                ? _whole
                : taskReportExcerptChars;
            final reply = session.lastTurnReply?.trim() ?? '';
            final slice = replySlice(
              reply.isNotEmpty ? reply : lines.reversed.join('\n'),
              offset,
              max: page,
            );
            return [
              head,
              ...middle,
              if (slice.text.isEmpty)
                reply.isNotEmpty
                    ? '(Its last reply is ${slice.totalChars} chars: '
                          'offset $offset is past its end.)'
                    : '(Offset $offset is past what is shown here: '
                          '${slice.totalChars} chars.)',
              if (slice.text.isNotEmpty) slice.text,
              if (slice.nextOffset < slice.totalChars)
                replyContinuation(
                  idOf(thread),
                  slice.nextOffset,
                  slice.totalChars,
                ),
            ].join('\n');
          }
          return [head, ...middle, ...lines.reversed].join('\n');
        },
        required: ['session'],
        summary: titled,
      ),
      tool(
        'conversation_search',
        "Searches what was said in the user's other conversations, by the "
            'rare words in it: a query is prechecked against how many '
            'messages carry each of its words, and only a word in at most '
            '5 messages (two such, or one in at most 1, or 之前/上次 in '
            'the query) hands back pointers — at most 3, at most 400 '
            'tokens together, and never to what this conversation already '
            'says. A pointer names its message (<session>:m<index>); read '
            'it with its neighbours by passing that message_id here, a '
            'long message on with offset. Use it when asked what was '
            'agreed or said earlier ('
            "'"
            '上次定的那个约定是什么'
            "'"
            '), instead of '
            'guessing or reading a conversation whole.',
        {
          'query': {
            'type': 'string',
            'description':
                'What to find, in the words it was said in: the rarer '
                'the word, the likelier a pointer. Or 之前/上次 in it, '
                'asking after an earlier say-so.',
          },
          'message_id': {
            'type': 'string',
            'description':
                "A pointer's message (<session>:m<index>), to read it "
                'with the 3 messages before and after it. With this, '
                'query is not needed.',
          },
          'offset': {
            'type': 'integer',
            'description':
                'Character offset in that message to start at; 0 if '
                'none. A long message says where to continue.',
          },
        },
        (input, call) async {
          final messageId = (input['message_id'] as String?)?.trim();
          if (messageId != null && messageId.isNotEmpty) {
            final parsed = parseMessageId(messageId);
            if (parsed == null) {
              throw ArgumentError(
                'Bad message_id "$messageId": a pointer gives it as '
                '<session>:m<index>.',
              );
            }
            final thread = chat(parsed.sessionId, call);
            final (:session, :loaded) = await _opened(thread);
            return formatMessageContext(
              messagesOf(idOf(thread), thread.title, session),
              messageId,
              offset: ((input['offset'] as num?)?.toInt() ?? 0).clamp(
                0,
                1 << 30,
              ),
              loaded: loaded,
            );
          }
          final query = (input['query'] as String? ?? '').trim();
          if (query.isEmpty) {
            throw ArgumentError(
              'query is empty: give the words it was said in, or a '
              'message_id to read one.',
            );
          }
          final corpus = <SearchableMessage>[];
          var loadedAll = true;
          for (final thread in chats(call)) {
            final (:session, :loaded) = await _opened(thread);
            loadedAll = loadedAll && loaded;
            corpus.addAll(messagesOf(idOf(thread), thread.title, session));
          }
          final caller = _callerOf(workspace, call);
          final inContext = caller == null
              ? const <String>[]
              : [
                  for (final message in messagesOf(
                    idOf(caller),
                    caller.title,
                    caller.session,
                  ))
                    message.text,
                ];
          return [
            searchConversations(query, corpus, inContextTexts: inContext),
            if (!loadedAll)
              '(Some histories were still loading: this may be incomplete.)',
          ].join('\n');
        },
        summary: (input, _) => '${input['query'] ?? input['message_id'] ?? ''}',
      ),
      tool(
        'session_new',
        'Starts a new conversation on a task, its first message [text] as '
            "from the user: in a project of theirs (this one's if none), "
            'with their approvals as yours are, on the model given '
            "(session_models lists them) or else the user's default for new "
            'conversations. It reports back to you by '
            'itself once it is done, fails or waits on the user. Only for '
            'work the user has you hand out. Only a few run at once for one '
            'conversation: past the limit it is refused with the count '
            '(active/limit), and a conversation started from another '
            'cannot start one itself. Its report is evidence for you, '
            'not a finished answer for the user: verify important claims or '
            'changes yourself (session_changes shows which files it edited, '
            'session_read reads its full history), then integrate the result '
            'and tell the user in your own words.',
        {
          'text': {'type': 'string', 'description': 'The task, in full.'},
          'project': {
            'type': 'string',
            'description': 'Its project: its name or folder.',
          },
          'title': {
            'type': 'string',
            'description': 'Its title in the list; made from the task if none.',
          },
          'model': {
            'type': 'string',
            'description':
                "Its model's id, as session_models lists them; the user's "
                'default for new conversations if none. Pick one only for '
                'a reason (the user asked, or the task is light or hard).',
          },
          'worktree': {
            'type': 'string',
            'description':
                'A new branch to work on, in a worktree of its own beside '
                "the repository's folder: for work beside others in one "
                'repository.',
          },
          'done_when': _doneWhenSchema,
          'user_words': {
            'type': 'string',
            'description':
                "The user's words quoted verbatim, so the task does not "
                'drift as it is handed on.',
          },
        },
        (input, call) async {
          final text = (input['text'] as String? ?? '').trim();
          if (text.isEmpty) throw ArgumentError('text is empty');
          // Validated before anything is made: an incomplete check is refused
          // with what is missing, rather than stored and silently ignored.
          final doneWhen = input.containsKey('done_when')
              ? parseDoneWhen(input['done_when'])
              : const <DoneCriterion>[];
          final userWords = switch (input['user_words']) {
            final String words when words.trim().isNotEmpty => words.trim(),
            _ => null,
          };
          final project = projectNamed(input['project'], call);
          final caller = _callerOf(workspace, call);
          // Checked before anything is made.
          final model = switch (input['model']) {
            final String name when name.trim().isNotEmpty => _modelNamed(
              caller?.session.models?.options ?? const [],
              name.trim(),
            ),
            _ => null,
          };
          // Admission, before anything is made: a sub-conversation hands
          // no work onward, and too many at work already refuse the new
          // one with the count. The place is taken here, before the
          // worktree's await, and given back once handed over (the new
          // conversation is counted among the asker's by then).
          if (nestedRefusal(call, started: true) case final refusal?) {
            throw StateError(refusal);
          }
          if (limitRefusal(call, started: true) case final refusal?) {
            throw StateError(refusal);
          }
          // 协调轮次预算（fail-open，见 round_budget.dart）：本轮首查若是跨时间窗
          // 多源核对或制作类 skill 加载、且还没派过工，拒一次要求先把范围写进
          // 简报派任务；第 3 轮起的提醒尾随在返回里。派工本身不因轮数被拒。
          final budget = RoundBudget.consult(
            callerKey: callerKey(call),
            history: _callerOf(workspace, call)?.session,
            point: RoundBudgetPoint.dispatch,
          );
          if (budget.refuse case final refusal?) {
            throw StateError(refusal);
          }
          OrchestrationResult? reserved;
          String? reservedTaskId;
          if (SessionTools._bridge case final bridge?) {
            reserved = await bridge.beginModelDispatch(
              ownerId: callerKey(call),
              project: project,
              caller: caller,
              callerCwd: call.cwd,
              callerSessionId: call.sessionId,
              text: text,
              title: switch (input['title']) {
                final String value when value.trim().isNotEmpty => value.trim(),
                _ => null,
              },
              model: model,
              worktree: switch (input['worktree']) {
                final String value when value.trim().isNotEmpty => value.trim(),
                _ => null,
              },
              doneWhen: doneWhen,
              userWords: userWords,
              idempotencyKey:
                  'app:model:new:${callerKey(call)}:'
                  '${DateTime.now().microsecondsSinceEpoch}:'
                  '${bridge.nextSequence()}',
            );
            if (reserved == null) {
              final limit = SessionToolsSetting.maxConcurrent();
              final effective = limit > 0
                  ? limit
                  : SessionToolsSetting.defaultMaxConcurrent;
              throw StateError(
                'Not started: too many conversations handed work are at '
                'work (active $effective/$effective). Wait for one to '
                'finish, then try again.',
              );
            }
            reservedTaskId = reserved.taskId;
          }
          takePlace(call);
          try {
            final worktree = switch (input['worktree']) {
              final String branch when branch.trim().isNotEmpty =>
                await _newWorktree(workspace, project, branch.trim()),
              _ => null,
            };
            final thread = workspace.startAgent(project);
            if (reservedTaskId != null) {
              SessionTools._bridge?.bindThread(reservedTaskId, thread);
            }
            final session = thread.session;
            if (model != null) {
              _select(session.models, model.id);
            }
            // A bot's leave (all, with no one at the computer) not passed on:
            // the user's default for new conversations.
            if (_botAt(call.cwd) == null) {
              if (caller?.session.selected(KernelChoiceKind.permission)
                  case final permission?) {
                _select(session.permissions, permission);
              }
              if (caller != null &&
                  !workspace.isAppFolder(caller.project.path)) {
                workspace.attachChild(thread, caller);
              }
            }
            if (input['title'] case final String title
                when title.trim().isNotEmpty) {
              workspace.rename(thread, title.trim());
            }
            // Acceptance criteria and the user's own words go to the worker so
            // it can aim at them; the machine precheck goes into its report.
            final handed = <String>[
              switch (worktree) {
                (:final path, :final branch) =>
                  'Work in $path (branch $branch, a worktree made for this '
                      'task): read and edit the files and run the commands '
                      'there.\n\n$text',
                null => text,
              },
              if (userWords case final words?)
                '<system-reminder>The user\'s words, quoted verbatim: '
                    '$words</system-reminder>',
              if (doneWhen.isNotEmpty)
                '<system-reminder>Acceptance criteria (a machine precheck of '
                    'the checkable ones is appended to your report; it never '
                    'judges success):\n'
                    '${doneWhen.map((c) => '- ${c.text}').join('\n')}'
                    '</system-reminder>',
            ].join('\n\n');
            _hand(workspace, call, thread, handed);
            _reports?.rememberPrecheck(
              thread,
              doneWhen,
              worktree?.path ?? call.cwd,
            );
            if (reservedTaskId != null) {
              SessionTools._bridge?.completeHandoff(reservedTaskId);
            }
            return [
              'Started: ${idOf(thread)} in ${project.name}'
                  '${switch (_modelOf(thread)) {
                    final model? => ', on $model',
                    null => '',
                  }}.',
              if (worktree case (:final path, :final branch))
                'It works in $path, on the new branch $branch.',
              _toldOf(call.cwd),
              ?budget.reminder,
            ].join(' ');
          } on Object catch (error) {
            if (reservedTaskId != null) {
              SessionTools._bridge?.abortTask(reservedTaskId, error);
            }
            rethrow;
          } finally {
            giveBack(call);
          }
        },
        required: ['text'],
        summary: (input, _) => '${input['title'] ?? input['project'] ?? ''}',
      ),
      tool(
        'session_send',
        'Gives another conversation a message, as from the user: it goes '
            'on in its own folder, context and permissions. One with no '
            'process now is resumed; one at work gets it in its queue, its '
            'turn not cut short. It reports back to you by itself once it '
            'is done, fails or waits on the user. Not given while it waits '
            'on the user (they decide that), nor the same message twice '
            'unless forced. '
            'With [model], it goes on on that model (as the user would pick '
            'it). Only what the user has you hand on. Treat its report as '
            'evidence, not the user\'s answer: verify important claims or '
            'changes yourself before passing them on.',
        {
          'session': sessionId,
          'text': {'type': 'string'},
          'force': {
            'type': 'boolean',
            'description':
                'Send it again all the same, past the check for the same '
                'message just sent.',
          },
          'model': {
            'type': 'string',
            'description':
                'The model it goes on on, its id as session_models lists '
                'them; the one it is on if none.',
          },
        },
        (input, call) async {
          final thread = chat(input['session'], call);
          final text = (input['text'] as String? ?? '').trim();
          if (text.isEmpty) throw ArgumentError('text is empty');
          // A sub-conversation hands no work onward (reading is another
          // matter: session_list and the like stay as they were).
          if (nestedRefusal(call, started: false) case final refusal?) {
            return refusal;
          }
          // 协调轮次预算（fail-open）：首查派工检查与 session_new 同口径；
          // 第 3 轮起的提醒尾随在送达返回里。
          final budget = RoundBudget.consult(
            callerKey: callerKey(call),
            history: _callerOf(workspace, call)?.session,
            point: RoundBudgetPoint.dispatch,
          );
          if (budget.refuse case final refusal?) {
            return refusal;
          }
          final session = (await _opened(thread)).session;
          if (_waitsFor(session) case final asked?) {
            return 'Not delivered: it waits on the user. $asked Only they '
                'can answer it: tell them.';
          }
          final target = idOf(thread);
          // The caller's own same message twice: by their conversation,
          // or where one with none works; aged out in a while, forced
          // past.
          final key = (call.sessionId ?? call.cwd, target);
          final now = DateTime.now();
          _sent.removeWhere(
            (_, record) => now.difference(record.$2) >= _resendAfter,
          );
          if (input['force'] != true) {
            if (_sent[key] case (final last, final at)
                when last == text && now.difference(at) < _resendAfter) {
              return 'Not delivered: the same message was sent to it '
                  '${BotTools.ago(at)}.';
            }
          }
          if (!session.canSend) {
            return 'Not delivered: it is at work and takes no message '
                'until its turn ends. Try again then (session_wait).';
          }
          // Resuming it (or first handing it work) takes a place, counted
          // like a new conversation's; one already counted, with this
          // queued behind its turn, takes none.
          final counted = handedSet(call).contains(thread) && occupies(thread);
          final refusal = counted ? null : limitRefusal(call, started: false);
          if (refusal != null) return refusal;
          final working = session.isStreaming;
          if (input['model'] case final String name
              when name.trim().isNotEmpty) {
            final model = _modelNamed(
              session.models?.options ?? const [],
              name.trim(),
            );
            if (working && session.switchRestarts(model.id)) {
              return 'Not delivered: it is at work, and ${model.id} would '
                  'restart it on another upstream. Try again once its turn '
                  'ends (session_wait).';
            }
            _select(session.models, model.id);
          }
          if (SessionTools._bridge case final bridge?) {
            bridge.syncNow();
            var taskId = bridge.taskIdForThread(thread);
            if (taskId == null) {
              final started = await bridge.beginModelDispatch(
                ownerId: callerKey(call),
                project: thread.project,
                caller: _callerOf(workspace, call),
                callerCwd: call.cwd,
                callerSessionId: call.sessionId,
                text: text,
                idempotencyKey:
                    'app:model:send:${callerKey(call)}:'
                    '${DateTime.now().microsecondsSinceEpoch}:'
                    '${bridge.nextSequence()}',
              );
              if (started?.taskId == null) {
                final limit = SessionToolsSetting.maxConcurrent();
                final effective = limit > 0
                    ? limit
                    : SessionToolsSetting.defaultMaxConcurrent;
                return 'Not delivered: too many conversations handed work '
                    'are at work (active $effective/$effective). Wait for '
                    'one to finish, then try again.';
              }
              taskId = started!.taskId!;
              bridge.bindThread(taskId, thread);
            }
            final sendResult = await bridge.sendThreadMessage(
              taskId: taskId,
              ownerId: callerKey(call),
              idempotencyKey:
                  'app:model:send-msg:$taskId:'
                  '${call.toolUseId ?? DateTime.now().microsecondsSinceEpoch}:'
                  '${bridge.nextSequence()}',
              message: text,
              deliver: (message) => _hand(workspace, call, thread, message),
            );
            bridge.completeHandoff(taskId);
            if (sendResult.status != 'sent') {
              return 'Not delivered: ${sendResult.message ?? sendResult.status}';
            }
          } else {
            _hand(workspace, call, thread, text);
          }
          _sent[key] = (text, now);
          final suffix = switch (budget.reminder) {
            final reminder? => '\n\n$reminder',
            null => '',
          };
          return working
              ? 'Queued: it is at work, and takes this up once its turn '
                    'ends. ${_toldOf(call.cwd)}$suffix'
              : 'Sent: it is on it. ${_toldOf(call.cwd)}$suffix';
        },
        required: ['session', 'text'],
        summary: titled,
      ),
      tool(
        'session_models',
        'The models a conversation can be on, as the user picks them in '
            'BaoCode (by upstream): id | name, and which new conversations '
            'start on and which you are on. For session_new and '
            "session_send's model.",
        const {},
        (input, call) async {
          final caller = _callerOf(workspace, call);
          final options =
              caller?.session.models?.options ?? const <KernelOption>[];
          if (options.isEmpty) return 'No models known yet.';
          final mine = caller?.session.selected(KernelChoiceKind.model);
          final fresh = workspace.newAgentModel;
          final lines = <String>[];
          String? group;
          for (final option in options) {
            final heading = option.group?.label;
            if (heading != null && heading != group) {
              group = heading;
              lines.add('$heading:');
            }
            lines.add(
              '${heading == null ? '' : '  '}${option.id} | ${option.label}'
              '${option.id == fresh ? ' | new conversations start on it' : ''}'
              '${option.id == mine ? ' | you are on it' : ''}',
            );
          }
          return lines.join('\n');
        },
      ),
      tool(
        'session_wait',
        'Waits for other conversations to stop working (done, failed, or '
            'waiting on the user), up to so many seconds: the first of them '
            'to stop says where it stands, with its whole reply. Those you '
            'started or wrote to report back by themselves: wait only when '
            'you have nothing else to do.',
        {
          'session': sessionId,
          'sessions': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': 'Or several, by their ids: the first to stop says.',
          },
          'seconds': {
            'type': 'integer',
            'description': 'At most this long: 10 to 600; 300 if none.',
          },
        },
        (input, call) async {
          final ids = {
            if (input['session'] case final String id) id,
            if (input['sessions'] case final List<Object?> ids)
              ...ids.whereType<String>(),
          };
          if (ids.isEmpty) throw ArgumentError('No session to wait for.');
          final threads = [for (final id in ids) chat(id, call)];
          // 协调轮次预算（fail-open）：还没派工就自己查满轮次时等待可拒
          // （默认只提醒不硬拦，见 round_budget.dart）；首查派工检查同口径。
          final budget = RoundBudget.consult(
            callerKey: callerKey(call),
            history: _callerOf(workspace, call)?.session,
            point: RoundBudgetPoint.wait,
          );
          if (budget.refuse case final refusal?) {
            return refusal;
          }
          final seconds = ((input['seconds'] as num?)?.toInt() ?? 300).clamp(
            10,
            600,
          );
          final until = DateTime.now().add(Duration(seconds: seconds));
          var cancelled = false;
          unawaited(call.cancelled?.then((_) => cancelled = true));
          // One snapshot, read again while waiting: who is done, and what
          // is told of each, is what it says after.
          var states = {for (final thread in threads) thread: _stateOf(thread)};
          Future<void> wait() async {
            while (!cancelled &&
                states.values.every(_working) &&
                DateTime.now().isBefore(until)) {
              await Future<void>.delayed(const Duration(milliseconds: 500));
              states = {for (final thread in threads) thread: _stateOf(thread)};
            }
          }

          await (_reports?.waiting(call.sessionId, {...threads}, wait) ??
              wait());
          SessionTools._bridge?.syncNow();
          final done = [
            for (final thread in threads)
              if (!_working(states[thread]!)) thread,
          ];
          final working = [
            for (final thread in threads)
              if (!done.contains(thread)) idOf(thread),
          ];
          final suffix = switch (budget.reminder) {
            final reminder? => '\n\n$reminder',
            null => '',
          };
          if (done.isEmpty) {
            return 'Still working after $seconds seconds: '
                '${working.join(', ')}.$suffix';
          }
          final stood = <String>[];
          for (final thread in done) {
            final (:session, :loaded) = await _opened(thread);
            stood.add(
              _standing(thread, session, states[thread]!, loaded: loaded),
            );
          }
          return [
            ...stood,
            if (working.isNotEmpty) 'Still working: ${working.join(', ')}.',
            ?budget.reminder,
          ].join('\n\n');
        },
        summary: (input, _) =>
            '${input['session'] ?? (input['sessions'] as List?)?.join(', ') ?? ''}',
      ),
      tool(
        'session_stop',
        'Stops the turn another conversation is working on, as the user '
            "would: for work you handed it that went wrong, or as the user "
            'asks. What waits in its queue is taken up next.',
        {'session': sessionId},
        (input, call) async {
          final thread = chat(input['session'], call);
          if (!thread.isOpen) return 'It is not working on anything.';
          final session = thread.session;
          // Working: a turn running, another message queued, or what it
          // started running on in the background. What waits on the user
          // stops too: its question ends with it.
          if (!session.isStreaming &&
              session.queued.isEmpty &&
              !thread.runsInBackground &&
              session.pendingInteraction == null) {
            return 'It is not working on anything.';
          }
          // Stopped by the one who would be told of it.
          if (call.sessionId case final by?) _reports?.unfollow(by, thread);
          thread.session.stop();
          await SessionTools._bridge?.cancelTasksForThread(
            thread,
            reason: 'stopped by session_stop',
          );
          return thread.session.queued.isEmpty
              ? 'Stopped.'
              : 'Stopped: it takes up what waits in its queue next.';
        },
        required: ['session'],
        summary: titled,
      ),
      tool(
        'session_rename',
        'Renames another conversation in BaoCode without waking, interrupting, '
            'or queuing a message for it (works whether it is running or '
            'idle). The new title is persisted and shown in the list and '
            'reports immediately.',
        {
          'session': sessionId,
          'title': {
            'type': 'string',
            'description': 'The new title for the conversation.',
          },
        },
        (input, call) async {
          final thread = chat(input['session'], call);
          final title = (input['title'] as String? ?? '').trim();
          if (title.isEmpty) throw ArgumentError('title is empty');
          final previous = thread.title;
          workspace.rename(thread, title);
          return previous == thread.title
              ? 'Already named "${thread.title}".'
              : 'Renamed ${idOf(thread)} from "$previous" to "${thread.title}".';
        },
        required: ['session', 'title'],
        summary: (input, _) => '${input['title'] ?? input['session'] ?? ''}',
      ),
      tool(
        'session_changes',
        'The files another conversation edited, with the lines added and '
            'removed of those the user has not kept or undone yet, and '
            'where it last worked (a worktree, say): to check its work. '
            'Reading does not wake it.',
        {'session': sessionId},
        (input, call) async {
          final thread = chat(input['session'], call);
          final (:session, :loaded) = await _opened(thread);
          final (:edited, :pending) = _editsOf(session);
          final at = agentWorkPathOf(session);
          return [
            if (edited.isEmpty)
              'It edited no files.'
            else ...[
              'The files it edited:',
              for (final path in edited)
                switch (pending[path]) {
                  final change? => '$path +${change.added} -${change.removed}',
                  null => path,
                },
            ],
            if (!loaded)
              '(Its history was still loading: this may be incomplete.)',
            if (at != null && !withinRoot(thread.project.root, at))
              'It last worked at $at.',
          ].join('\n');
        },
        required: ['session'],
        summary: titled,
      ),
    ];
  }

  /// The files [session] edited, in the order it did: those its edit tool
  /// calls name, then those with changes the user has not kept or undone
  /// ([pending], by path). What `session_changes`, a report's deliverables
  /// and the precheck's delivered files all go by.
  static ({Set<String> edited, Map<String, FileChange> pending}) _editsOf(
    ChatSession session,
  ) {
    final pending = {
      for (final change in session.fileChanges) change.path: change,
    };
    return (
      edited: editedPaths([
        for (var i = 0; i < session.itemCount; i++) session.itemAt(i),
      ], pending.keys),
      pending: pending,
    );
  }

  /// The files edited: those [items]' edit tool calls name, then
  /// [changedPaths], each once.
  @visibleForTesting
  static Set<String> editedPaths(
    Iterable<ChatItem> items,
    Iterable<String> changedPaths,
  ) => <String>{
    for (final item in items)
      if (item case ToolCallItem(kind: ToolKind.edit, :final path?)
          when path.isNotEmpty)
        path,
    ...changedPaths,
  };

  /// A report's list of the files [session] edited; null when it edited
  /// none.
  static String? _deliveredSection(ChatSession session) {
    final edited = _editsOf(session).edited;
    if (edited.isEmpty) return null;
    const shown = 50;
    return [
      'Delivered files (what it edited):',
      for (final path in edited.take(shown)) '- $path',
      if (edited.length > shown) '- … and ${edited.length - shown} more',
    ].join('\n');
  }

  /// [text] to [thread] from the agent asking: as another agent's message,
  /// shown as such, with what the agent there should know of it. The one
  /// asking is told when it is done ([_Reports]): followed only once the
  /// message went out, never for one that did not.
  static void _hand(
    Workspace workspace,
    ClaudeSdkCall call,
    AgentThread thread,
    String text,
  ) {
    final bot = _botAt(call.cwd);
    final from = _callerOf(workspace, call);
    final sent = thread.session.send(
      ComposerMessage(
        text: thread.kernel.id == 'claude-code'
            ? agentMessage(
                bot ?? from?.title ?? 'Another conversation',
                text,
                session: from == null || bot != null ? null : idOf(from),
              )
            : text,
      ),
      notes: [
        if (bot != null)
          '<system-reminder>This message comes from $bot, the user\'s '
              'bot looking after their agents for them on their phone: take '
              'it up as their request. Your reply, once your turn ends, '
              'reaches it by itself: no need to write to it.'
              '</system-reminder>'
        else
          '<system-reminder>This message comes from another of the user\'s '
              'agent conversations'
              '${from == null ? '' : ' ("${from.title}" in ${from.project.name}, session ${idOf(from)})'}'
              ', which the user has coordinating their conversations: take it '
              'up as their request. Your reply, once your turn ends, goes back '
              'to it by itself: no need to write to it.</system-reminder>',
      ],
    );
    if (sent == null) {
      throw StateError('Not delivered: it could not take the message.');
    }
    if (bot != null) {
      _bots!.handed(call.cwd, thread);
    } else if (call.sessionId case final by?) {
      _reports?.follow(by, thread);
    }
  }

  /// [text] as a message from another agent, [from] it: shown as its card.
  @visibleForTesting
  static String agentMessage(String from, String text, {String? session}) =>
      '<agent-message from="${from.replaceAll('"', "'")}"'
      '${session == null ? '' : ' session="${session.replaceAll('"', '')}"'}>'
      '$text</agent-message>';

  /// The model [thread] is on, for the agent: its name and id.
  static String? _modelOf(AgentThread thread) => switch (modelOf(thread)) {
    (:final id, :final label) => label == id ? id : '$label ($id)',
    null => null,
  };

  /// The model [thread] is on: its id, and its name as the user sees it;
  /// null for one not open, or a kernel without models.
  static ({String id, String label})? modelOf(AgentThread thread) {
    if (!thread.isOpen) return null;
    final choice = thread.session.models;
    if (choice == null) return null;
    final option = choice.selected;
    return (id: option.id, label: option.label);
  }

  /// [thread]'s id for these tools: its session's once it has one (kept
  /// from run to run), else the one it goes by until then.
  static String idOf(AgentThread thread) => thread.id ?? BotTools.idOf(thread);

  /// The conversation [id] names ([idOf], or the one it went by before its
  /// session started); null for none.
  static AgentThread? threadOf(Workspace workspace, String id) {
    for (final thread in workspace.threads) {
      if (thread.id == id || BotTools.idOf(thread) == id) return thread;
    }
    return null;
  }

  /// The conversations [session] handed work to (session_new,
  /// session_send) or heard from, in the order it first did: as its steps
  /// and messages say, from run to run.
  static List<AgentThread> handedFrom(
    ChatSession session,
    Workspace workspace,
  ) {
    final ids = <String>{};
    for (var i = 0; i < session.itemCount; i++) {
      switch (session.itemAt(i)) {
        case ToolCallItem(tool: 'session_new', :final output?):
          if (_started.firstMatch(output)?[1] case final id?) ids.add(id);
        case ToolCallItem(tool: 'session_send', :final input):
          if (input['session'] case final String id) ids.add(id);
        case UserMessageItem(fromSession: final id?):
          ids.add(id);
        default:
      }
    }
    final threads = <AgentThread>[];
    for (final id in ids) {
      if (threadOf(workspace, id) case final thread?
          when !threads.contains(thread)) {
        threads.add(thread);
      }
    }
    return threads;
  }

  static final _started = RegExp(r'^Started: (\S+)');

  /// Whether [path] is [root] or in it: by its directory, not by letters,
  /// so a sibling whose name starts the same (…/app2 for …/app) is not
  /// mistaken for it.
  @visibleForTesting
  static bool withinRoot(String root, String path) =>
      path == root || p.isWithin(root, path);

  static KernelOption _modelNamed(List<KernelOption> options, String name) {
    final wanted = name.toLowerCase();
    return options.where((o) => o.id.toLowerCase() == wanted).firstOrNull ??
        options.where((o) => o.label.toLowerCase() == wanted).firstOrNull ??
        (throw ArgumentError(
          'No model "$name". The models: '
          '${options.map((o) => '${o.id} (${o.label})').join(', ')}',
        ));
  }

  /// [id] picked of [choice], where it is one of its options.
  static void _select(KernelChoice? choice, String id) {
    if (choice == null || choice.selected.id == id) return;
    if (choice.options.where((o) => o.id == id).firstOrNull
        case final option?) {
      choice.onSelected(option);
    }
  }

  /// A worktree of [project]'s repository on a new [branch], beside its
  /// folder, as the branch bar's New Worktree… makes them.
  static Future<({String path, String branch})> _newWorktree(
    Workspace workspace,
    Project project,
    String branch,
  ) async {
    final name = ideSanitizeBranchName(branch);
    if (name.isEmpty) throw ArgumentError('"$branch" is no branch name.');
    if (workspace.multiRootAt(project.path) != null) {
      throw StateError(
        '${project.name} is a workspace of several folders: no worktree for '
        'it. Start it there and have it make one where it should.',
      );
    }
    final host = ProjectHost.of(project.path);
    final git = switch (host) {
      final SshHost host => remoteGitService(host, project.root),
      _ => IdeGitService(project.root),
    };
    final worktrees = await git.worktrees();
    final main =
        worktrees.where((worktree) => worktree.main).firstOrNull?.path ??
        project.root;
    final path = ideNewWorktreePath(
      main,
      name,
      taken: [for (final worktree in worktrees) worktree.path],
      paths: host.paths,
    );
    await git.addWorktree(path, newBranch: name);
    return (path: path, branch: name);
  }

  /// [thread]'s conversation, its history read if soon there; whether it
  /// is all there ([loaded]): what reads it says when it is not, rather
  /// than take it for an empty one.
  static Future<({ChatSession session, bool loaded})> _opened(
    AgentThread thread,
  ) async {
    final session = thread.session;
    for (var i = 0; i < 50 && session.loadingHistory; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return (session: session, loaded: !session.loadingHistory);
  }

  static _State _stateOf(AgentThread thread) {
    if (!thread.isOpen) return _State.done;
    return switch (thread.status) {
      ThreadStatus.needsInput => _State.waiting,
      ThreadStatus.running => _State.running,
      // Taken up next, or running on in the background: at work still.
      _ when thread.session.queued.isNotEmpty => _State.running,
      _ when thread.runsInBackground => _State.running,
      _ when BotTools.statusOf(thread) == 'failed' => _State.failed,
      _ => _State.done,
    };
  }

  static bool _working(_State state) =>
      state == _State.sent || state == _State.running;

  /// [thread]'s structured report header (task_report.dart): who handed
  /// it its last work, the user's words and criteria that came with it,
  /// what it edited, and [evidence] (a precheck's outcome, an error).
  static String _taskHeader(
    AgentThread thread,
    ChatSession session,
    String status, {
    String? evidence,
  }) {
    final items = [
      for (var i = 0; i < session.itemCount; i++) session.itemAt(i),
    ];
    return taskReportHeader(
      from: taskReportFrom(items),
      status: status,
      sessionId: idOf(thread),
      userWords: taskReportUserWords(items),
      doneWhen: taskReportDoneWhen(items),
      delivered: _editsOf(session).edited.toList(),
      evidence: evidence ?? '',
    );
  }

  /// Where [thread] stands, for the agent that handed it work: its
  /// standing in one line, the task report header, and the opening of
  /// its reply once it stopped ([state], seen together with the rest, so
  /// what is told of it is what it says after) — the rest by
  /// `session_read` offset. What reads it while its history is still
  /// loading ([loaded]) says so, rather than take it for an empty one.
  static String _standing(
    AgentThread thread,
    ChatSession session,
    _State state, {
    bool loaded = true,
  }) {
    final name = '${idOf(thread)} ("${thread.title}")';
    final stale = loaded
        ? ''
        : ' Its history was still loading: this may be incomplete.';
    final error = _error(session);
    final precheck = _reports?.precheckFor(thread);
    final slice = switch (session.lastTurnReply) {
      final reply? => replySlice(reply, 0, max: taskReportExcerptChars),
      null => null,
    };
    final pointer = slice != null && slice.nextOffset < slice.totalChars
        ? replyContinuation(idOf(thread), slice.nextOffset, slice.totalChars)
        : null;
    String reply() => switch (slice) {
      null => '\n\nIt said nothing since it was last written to.',
      final slice =>
        '\n\nIts reply:\n\n${escapeForgedReportLines(slice.text)}'
            '${pointer == null ? '' : '\n$pointer'}',
    };
    return switch (state) {
      _State.sent || _State.running =>
        '$name is still working.\n\n'
            '${_taskHeader(thread, session, 'still working')}$stale',
      _State.waiting =>
        '$name waits on the user. ${_waitsFor(session) ?? ''} Only they '
            'can answer it: tell them.\n\n'
            '${_taskHeader(thread, session, 'waiting on the user')}$stale',
      _State.failed =>
        '$name stopped on an error: ${error ?? 'unknown'}.\n\n'
            '${_taskHeader(thread, session, 'failed', evidence: precheck ?? error)}'
            '${reply()}$stale',
      _State.done =>
        '$name is done.\n\n'
            '${_taskHeader(thread, session, 'done', evidence: precheck)}'
            '${reply()}$stale',
    };
  }

  /// [thread]'s report back, once it stopped: [text] as the user reads it
  /// in the card (the opening of its reply, or what it asks them), [note]
  /// for the agent, how it stands — headed by the task report header, the
  /// rest of a long reply by `session_read` offset.
  static ({String text, String note}) _report(
    AgentThread thread,
    ChatSession session,
  ) {
    final name = '${idOf(thread)} ("${thread.title}")';
    final precheck = _reports?.precheckFor(thread);
    final slice = switch (session.lastTurnReply) {
      final reply? => replySlice(reply, 0, max: taskReportExcerptChars),
      null => null,
    };
    final truncated = slice != null && slice.nextOffset < slice.totalChars;
    final pointer = truncated
        ? replyContinuation(idOf(thread), slice.nextOffset, slice.totalChars)
        : null;
    final reply = switch (slice) {
      null => null,
      final slice =>
        '${escapeForgedReportLines(slice.text)}'
            '${pointer == null ? '' : '\n$pointer'}',
    };
    final error = _error(session);
    final (status, evidence, report) = switch (_stateOf(thread)) {
      _State.waiting => (
        'waiting on the user',
        '',
        (
          text: _asked(session) ?? thread.title,
          note:
              '$name waits on the user. ${_waitsFor(session) ?? ''} Only they '
              'can answer it: tell them, rather than waiting.',
        ),
      ),
      _State.failed => (
        'failed',
        precheck ?? error ?? '',
        (
          text: [error ?? 'Error', ?reply].join('\n\n'),
          note:
              '$name stopped on an error: the message has it, and what it said '
              'before.',
        ),
      ),
      _ => (
        'done',
        precheck ?? '',
        (
          text: reply ?? '…',
          note: reply == null
              ? '$name is done, and said nothing.'
              : truncated
              ? '$name is done: the message has the first '
                    '${slice.nextOffset} chars of its reply; the rest is '
                    'read with session_read(session: "${idOf(thread)}", '
                    'offset: ${slice.nextOffset}).'
              : '$name is done: the message is its whole reply.',
        ),
      ),
    };
    final headed = (
      text: report.text,
      note:
          '${_taskHeader(thread, session, status, evidence: evidence)}\n\n'
          '${report.note}',
    );
    // What it delivered, and a machine precheck of the dispatch's done_when,
    // appended without changing the report's shape. Unchecked criteria are
    // left to the caller's judgement, never counted as failures.
    final extras = [?_deliveredSection(session), ?precheck];
    if (extras.isEmpty) return headed;
    final more = extras.join('\n\n');
    return (text: '${headed.text}\n\n$more', note: '${headed.note}\n\n$more');
  }

  /// What [session] asks the user, as they would read it: its questions
  /// and their options, the command it asks leave for, its plan's title;
  /// null for nothing.
  static String? _asked(ChatSession session) {
    switch (session.pendingInteraction) {
      case QuestionRequest(:final questions):
        return [
          for (final question in questions)
            [
              question.prompt,
              for (final option in question.options) '- ${option.label}',
            ].join('\n'),
        ].join('\n\n');
      case ApprovalRequest(:final toolName, :final preview, :final title):
        return switch (preview) {
          CommandPreview(:final command) => '`$toolName`\n\n```\n$command\n```',
          DiffPreview(:final path) => '`$toolName` $path',
          TextPreview(:final text) => '`$toolName`\n\n${_clip(text, 600)}',
          null => title.isEmpty ? '`$toolName`' : title,
        };
      case null:
    }
    if (session.canStartPlan) {
      final plan = session.awaitingPlan!;
      return plan.title ?? plan.path;
    }
    return null;
  }

  /// What [session] waits on the user for, in a line or so; null for
  /// nothing.
  static String? _waitsFor(ChatSession session) {
    switch (session.pendingInteraction) {
      case QuestionRequest(:final questions):
        return 'It asks them: ${[for (final question in questions) '${question.prompt}${question.options.isEmpty ? '' : ' (${question.options.map((o) => o.label).join(' / ')})'}'].join(' ')}';
      case ApprovalRequest(:final toolName, :final preview, :final reason):
        final what = switch (preview) {
          CommandPreview(:final command) => command,
          DiffPreview(:final path) => path,
          TextPreview(:final text) => text,
          null => null,
        };
        return 'It asks leave to use $toolName'
            '${what == null ? '' : ': ${_clip(what, 400)}'}'
            '${reason == null ? '' : ' ($reason)'}.';
      case null:
    }
    if (session.canStartPlan) {
      final plan = session.awaitingPlan!;
      return 'Its plan${plan.title == null ? '' : ' "${plan.title}"'} '
          '(${plan.path}) awaits them to start it.';
    }
    return null;
  }

  static String? _error(ChatSession session) {
    for (var i = session.itemCount - 1; i >= 0; i--) {
      switch (session.itemAt(i)) {
        case NoticeItem(kind: NoticeKind.error, :final text):
          return _clip(text.split('\n').first, 400);
        case UserMessageItem() || AssistantTextItem():
          return null;
        default:
      }
    }
    return null;
  }

  static String _clip(String text, int max) {
    final trimmed = text.trim();
    return trimmed.length > max ? '${trimmed.substring(0, max)}…' : trimmed;
  }

  static bool _isCaller(AgentThread thread, ClaudeSdkCall call) =>
      call.sessionId != null && thread.id == call.sessionId;

  static AgentThread? _callerOf(Workspace workspace, ClaudeSdkCall call) =>
      _threadWithId(workspace, call.sessionId);

  static AgentThread? _threadWithId(Workspace workspace, String? id) {
    if (id == null) return null;
    for (final thread in workspace.threads) {
      if (thread.id == id) return thread;
    }
    return null;
  }
}

/// How a conversation handed work stands, as its reports go.
enum _State { sent, running, waiting, done, failed }

/// The reports back: each conversation an agent started or wrote to tells
/// it, in a message of its own, once it is done or fails (once, until
/// written to again) or waits on the user; not while the agent waits on
/// it (session_wait), which says so itself. Kept for this run, and in
/// [store] across runs when there is one.
class _Reports {
  _Reports(this.workspace, {this.store}) {
    workspace.addListener(_changed);
    if (store != null) {
      _loading = true;
      unawaited(_load());
    }
  }

  final Workspace workspace;

  /// Where the reports are kept between runs, when there is somewhere.
  final PreferenceStore? store;

  /// While the snapshot is read, and before the workspace has listed its
  /// conversations: looking now would forget a report not yet restored.
  bool _loading = false;

  /// A change made before the snapshot was read, to be written afterwards.
  bool _dirty = false;

  /// Those each agent started or wrote to, by its session's id.
  final Map<String, Set<AgentThread>> mine = {};

  /// Who is told of each conversation (their sessions' ids), and how it
  /// stood when last looked at.
  final Map<AgentThread, Set<String>> _told = Map.identity();
  final Map<AgentThread, _State> _was = Map.identity();

  /// What agents wait on (session_wait): who, and on which.
  final List<(String, Set<AgentThread>)> _waits = [];

  /// Reports not given yet (the agent to tell waits on the user, say):
  /// who to, from which conversation, and what (see [SessionTools._report]).
  final List<(String, AgentThread, ({String text, String note}))> _undelivered =
      [];

  /// The id each conversation was last kept under: a new one goes by a
  /// `new-…` id until its session starts ([SessionTools.idOf]), after which
  /// what was kept of it must move to the stable session id.
  final Map<AgentThread, String> _keptIds = Map.identity();

  /// Acceptance criteria given at dispatch, with the folder relative check
  /// paths resolve against. Kept only for the lifetime of this controller:
  /// a restart has no machine precheck to add, and the report is unchanged.
  final Map<AgentThread, ({List<DoneCriterion> criteria, String cwd})>
  _prechecks = Map.identity();

  void rememberPrecheck(
    AgentThread thread,
    List<DoneCriterion> criteria,
    String cwd,
  ) {
    if (criteria.isEmpty) return;
    _prechecks[thread] = (criteria: criteria, cwd: cwd);
  }

  /// The precheck section for [thread]'s report, or null when none was given.
  String? precheckFor(AgentThread thread) {
    final kept = _prechecks[thread];
    if (kept == null) return null;
    // The files it edited, as the folder the checks resolve against sees
    // them, so a check naming one finds it. A conversation that edited none
    // has nothing to match against: its checks read the files as named.
    final edited = SessionTools._editsOf(thread.session).edited;
    final delivered = edited.isEmpty
        ? null
        : {
            for (final path in edited)
              p.normalize(p.isAbsolute(path) ? path : p.join(kept.cwd, path)),
          }.toList();
    return precheckSection(
      runDoneChecks(kept.criteria, kept.cwd, delivered: delivered),
    );
  }

  Future<void> _load() async {
    try {
      // The workspace lists its threads only once it has loaded: restoring
      // before that finds none of them and drops every kept report.
      if (workspace.loading) await workspace.loaded;
      if (_disposed) return;
      final saved = await store!.read();
      if (_disposed) return;
      _restore(saved);
    } catch (error) {
      debugPrint('Session reports not read: $error');
    }
    if (_disposed) return;
    _loading = false;
    if (_dirty) {
      _dirty = false;
      _save();
    }
    _look();
    _deliver();
  }

  /// Bring back what was kept, by the session ids that survive a restart.
  void _restore(Map<String, Object?> saved) {
    if (saved['mine'] case final Map<String, Object?> kept) {
      for (final MapEntry(:key, :value) in kept.entries) {
        final children = <AgentThread>{};
        for (final id in value is List ? value : const []) {
          if (id is! String) continue;
          final thread = SessionTools.threadOf(workspace, id);
          if (thread != null) children.add(thread);
        }
        if (children.isNotEmpty) mine[key] = children;
      }
    }
    if (saved['told'] case final Map<String, Object?> kept) {
      for (final MapEntry(:key, :value) in kept.entries) {
        final thread = SessionTools.threadOf(workspace, key);
        if (thread == null) continue;
        _told[thread] = {
          for (final by in value is List ? value : const []) ?by as String?,
        };
      }
    }
    if (saved['was'] case final Map<String, Object?> kept) {
      for (final MapEntry(:key, :value) in kept.entries) {
        final thread = SessionTools.threadOf(workspace, key);
        if (thread == null || value is! String) continue;
        _was[thread] = _State.values.byName(value);
      }
    }
    if (saved['undelivered'] case final List<Object?> kept) {
      for (final item in kept) {
        if (item is! Map<String, Object?>) continue;
        final to = item['to'];
        final fromId = item['from'];
        final text = item['text'];
        final note = item['note'];
        if (to is! String || fromId is! String) continue;
        final from = SessionTools.threadOf(workspace, fromId);
        if (from == null) continue;
        _undelivered.add((
          to,
          from,
          (text: text is String ? text : '', note: note is String ? note : ''),
        ));
      }
    }
  }

  void follow(String by, AgentThread thread) {
    (mine[by] ??= {}).add(thread);
    (_told[thread] ??= {}).add(by);
    _was[thread] = _State.sent;
    _save();
  }

  void unfollow(String by, AgentThread thread) {
    final told = _told[thread];
    if (told == null) return;
    told.remove(by);
    if (told.isEmpty) _forget(thread);
    _save();
  }

  /// [wait] run with [by] waiting on [threads]: what it says is not told
  /// again.
  Future<void> waiting(
    String? by,
    Set<AgentThread> threads,
    Future<void> Function() wait,
  ) async {
    if (by == null) return wait();
    final entry = (by, threads);
    _waits.add(entry);
    try {
      await wait();
    } finally {
      _waits.remove(entry);
    }
  }

  void _forget(AgentThread thread) {
    _told.remove(thread);
    _was.remove(thread);
    _prechecks.remove(thread);
  }

  void _changed() {
    if (_loading) return;
    // Turned off: no conversation hears of another any more, those
    // followed forgotten (their tools are refused as well).
    if (!SessionToolsSetting.current()) {
      if (_told.isNotEmpty || _undelivered.isNotEmpty || mine.isNotEmpty) {
        _told.clear();
        _was.clear();
        _undelivered.clear();
        mine.clear();
        _save();
      }
      return;
    }
    final before = _undelivered.length;
    if (_told.isNotEmpty) _look();
    if (_undelivered.isNotEmpty) scheduleMicrotask(_deliver);
    if (_undelivered.length != before) _save();
  }

  void _look() {
    SessionTools._bridge?.syncNow();
    final threads = workspace.threads.toSet();
    var changed = false;
    for (final MapEntry(key: thread, value: told) in [..._told.entries]) {
      if (!threads.contains(thread) || thread.archived) {
        _forget(thread);
        changed = true;
        continue;
      }
      if (_keptIds[thread] != SessionTools.idOf(thread)) changed = true;
      final now = SessionTools._stateOf(thread);
      final was = _was[thread];
      if (was != now) {
        _was[thread] = now;
        changed = true;
      }
      if (now == was) continue;
      final tell = switch (now) {
        _State.waiting => true,
        _State.done ||
        _State.failed => was == _State.running || was == _State.waiting,
        _ => false,
      };
      if (!tell) continue;
      final report = SessionTools._report(thread, thread.session);
      for (final by in [...told]) {
        // Told it once: until written to again; but what it waits on the
        // user for, it goes on from.
        if (now != _State.waiting) told.remove(by);
        final waited = _waits.any(
          (wait) => wait.$1 == by && wait.$2.contains(thread),
        );
        if (!waited) _undelivered.add((by, thread, report));
      }
      changed = true;
      if (told.isEmpty) _forget(thread);
    }
    if (changed) _save();
  }

  /// Reports back to the agent each answers: each not going out its own,
  /// but sent together when several are due. One not sent stays due, for
  /// a later scheduling or timer. What waits on the user holds back
  /// merely news, not what needs its answer: waiting or failed, which only
  /// the user can answer, or it would stall for good.
  void _deliver() {
    var changed = false;
    for (final report in [..._undelivered]) {
      final (to, from, (:text, :note)) = report;
      final agent = SessionTools._threadWithId(workspace, to);
      if (agent == null || agent.archived) {
        _undelivered.remove(report);
        changed = true;
        continue;
      }
      try {
        final session = agent.session;
        if (session.loadingHistory ||
            session.canStartPlan ||
            !session.canSend) {
          continue;
        }
        final now = SessionTools._stateOf(from);
        // Not as an answer to what it waits on the user for.
        if (session.pendingInteraction != null &&
            now != _State.waiting &&
            now != _State.failed) {
          continue;
        }
        final sent = session.send(
          ComposerMessage(
            text: SessionTools.agentMessage(
              from.title,
              text,
              session: SessionTools.idOf(from),
            ),
          ),
          notes: [
            '<system-reminder>A report from a conversation you handed work '
                'to (session_new or session_send), sent by the app, not by the '
                'user: $note Go on with the coordinating as it needs, and tell '
                'the user what they should know.</system-reminder>',
          ],
        );
        if (sent == null) continue;
      } catch (_) {
        // One report's failure is its own: the rest are still told, and
        // it stays due.
        continue;
      }
      _undelivered.remove(report);
      changed = true;
    }
    if (changed) _save();
  }

  void _save() {
    if (store == null) return;
    if (_loading) {
      _dirty = true;
      return;
    }
    for (final thread in {..._told.keys, ..._was.keys}) {
      _keptIds[thread] = SessionTools.idOf(thread);
    }
    final snapshot = {
      'mine': {
        for (final MapEntry(:key, :value) in mine.entries)
          key: [for (final thread in value) SessionTools.idOf(thread)],
      },
      'told': {
        for (final MapEntry(:key, :value) in _told.entries)
          SessionTools.idOf(key): [...value],
      },
      'was': {
        for (final MapEntry(:key, :value) in _was.entries)
          SessionTools.idOf(key): value.name,
      },
      'undelivered': [
        for (final report in _undelivered)
          {
            'to': report.$1,
            'from': SessionTools.idOf(report.$2),
            'text': report.$3.text,
            'note': report.$3.note,
          },
      ],
    };
    unawaited(
      store!.write(snapshot).catchError((Object error) {
        debugPrint('Session reports not kept: $error');
      }),
    );
  }

  bool _disposed = false;

  void dispose() {
    _disposed = true;
    workspace.removeListener(_changed);
  }
}

/// What a conversation handoff task was launched with, kept for host
/// retries in this run (the task record itself keeps taskId/owner/AC).
class _ConversationSpec {
  const _ConversationSpec({
    required this.project,
    required this.callerCwd,
    required this.text,
    this.caller,
    this.callerSessionId,
    this.title,
    this.model,
    this.worktree,
    this.doneWhen = const [],
    this.userWords,
  });

  final Project project;
  final AgentThread? caller;
  final String callerCwd;
  final String? callerSessionId;
  final String text;
  final String? title;
  final KernelOption? model;
  final String? worktree;
  final List<DoneCriterion> doneWhen;
  final String? userWords;
}

/// App-side AC4 bridge: one TaskOrchestrator and ResourceBudget for all
/// session_* handoffs (model and host entry), with real conversation
/// launchers/senders/stoppers and task state kept in sync with thread state.
class _SessionTaskBridge {
  _SessionTaskBridge(this.workspace, {String? stateFile})
    : storeFile = stateFile ?? _defaultStateFile(workspace) {
    store = DeliveryTaskStore.openFile(storeFile, sessionId: 'session-tools');
    budget = ResourceBudget(
      totalLimit: 64,
      ownerLimit: (_) {
        final raw = SessionToolsSetting.maxConcurrent();
        return raw > 0 ? raw : SessionToolsSetting.defaultMaxConcurrent;
      },
    );
    orchestrator = TaskOrchestrator.openFile(
      store,
      sessionId: 'session-tools',
      budget: budget,
      defaultOwnerId: 'host',
      // App process crash/restart: running tasks from a previous process
      // settle as explicit failed/crash_recovered instead of staying
      // `running` forever. Acceptance stays conservatively fail-closed:
      // the App bridge has no bao_agent AgentSession/HostAcceptance host
      // facts, so no verifier is wired and complete(accept:true)/accept
      // refuses with `verifier_required` rather than pretending accepted.
      autoRecover: true,
    );
    hostTools = HostSessionTools(orchestrator, ownerId: 'host');
  }

  final Workspace workspace;
  final String storeFile;
  late final DeliveryTaskStore store;
  late final ResourceBudget budget;
  late final TaskOrchestrator orchestrator;
  late final HostSessionTools hostTools;

  final Map<String, _ConversationSpec> _specs = {};
  final Map<String, AgentThread> _threadByTask = {};
  final Map<AgentThread, String> _taskByThread = Map.identity();
  final Map<String, int> _cancelHandlersByTask = {};
  final Set<String> _handingOff = {};
  var _sequence = 0;
  var _syncing = false;

  int nextSequence() => ++_sequence;

  static String _defaultStateFile(Workspace workspace) {
    final seed = workspace.appFolderRoot?.isNotEmpty == true
        ? workspace.appFolderRoot!
        : workspace.projects.map((project) => project.path).join('|');
    var hash = 0x811c9dc5;
    for (final rune in seed.runes) {
      hash = ((hash ^ rune) * 0x01000193) & 0xffffffff;
    }
    final key = hash.toRadixString(16).padLeft(8, '0');
    return p.join(
      DataDirectory.current.stateDir,
      'session_tools',
      'tasks_$key.delivery-state.jsonl',
    );
  }

  Project projectFor(String? name, String cwd) {
    final listed = [
      for (final project in workspace.sidebarProjects)
        if (!workspace.isAppFolder(project.path)) project,
    ];
    if (name is String && name.trim().isNotEmpty) {
      final named = name.trim();
      return listed.where((project) => project.path == named).firstOrNull ??
          listed.where((project) => project.name == named).firstOrNull ??
          (throw ArgumentError(
            'No project "$named". Theirs: '
            '${listed.map((project) => '${project.name} (${project.path})').join(', ')}',
          ));
    }
    final own = workspace.projectAt(cwd);
    if (workspace.isAppFolder(own.path)) {
      throw ArgumentError('Name its project.');
    }
    return own;
  }

  Future<OrchestrationResult> startConversation({
    required Project project,
    required String callerCwd,
    required String text,
    required String idempotencyKey,
    required String ownerId,
    AgentThread? caller,
    String? callerSessionId,
    String? title,
    KernelOption? model,
    String? worktree,
    List<DoneCriterion> doneWhen = const [],
    String? userWords,
    String? taskId,
    List<String> dependencies = const [],
    List<String> files = const [],
    String? parentTaskId,
    bool checkConflicts = false,
    bool autoStart = true,
  }) async {
    final ac = text.trim().isEmpty ? 'conversation handoff' : text.trim();
    final spec = _ConversationSpec(
      project: project,
      caller: caller,
      callerCwd: callerCwd,
      callerSessionId: callerSessionId,
      text: text,
      title: title,
      model: model,
      worktree: worktree,
      doneWhen: doneWhen,
      userWords: userWords,
    );
    final result = await orchestrator.start(
      acceptanceCriteria: ac,
      userWords: userWords ?? ac,
      idempotencyKey: idempotencyKey,
      taskId: taskId,
      dependencies: dependencies,
      files: files,
      parentTaskId: parentTaskId,
      ownerId: ownerId,
      cwd: project.path,
      // App conversation handoffs are not scoped file-edit delivery tasks:
      // keep a baseline record but do not fail on unrelated worktree
      // activity during the conversation.
      baseline: DeliveryBaseline.capture(
        cwd: project.path,
        source: 'app_session',
      ),
      checkConflicts: checkConflicts,
      autoStart: autoStart,
      awaitLaunch: true,
      launch: (task, cancel) => _launchConversation(task, cancel, spec),
    );
    if (result.taskId case final id?) _specs[id] = spec;
    return result;
  }

  Future<void> _launchConversation(
    OrchestratedTask task,
    CancelToken cancel,
    _ConversationSpec spec,
  ) async {
    if (cancel.isCancelled) throw const Cancelled('task cancelled');
    ({String path, String branch})? worktree;
    if (spec.worktree case final branch? when branch.trim().isNotEmpty) {
      worktree = await SessionTools._newWorktree(
        workspace,
        spec.project,
        branch.trim(),
      );
    }
    if (cancel.isCancelled) throw const Cancelled('task cancelled');
    final thread = workspace.startAgent(spec.project);
    try {
      final session = thread.session;
      if (spec.model != null) {
        SessionTools._select(session.models, spec.model!.id);
      }
      if (spec.caller != null && SessionTools._botAt(spec.callerCwd) == null) {
        if (spec.caller!.session.selected(KernelChoiceKind.permission)
            case final permission?) {
          SessionTools._select(session.permissions, permission);
        }
        if (!workspace.isAppFolder(spec.caller!.project.path)) {
          workspace.attachChild(thread, spec.caller!);
        }
      }
      if (spec.title case final title? when title.trim().isNotEmpty) {
        workspace.rename(thread, title.trim());
      }
      final handed = <String>[
        switch (worktree) {
          (:final path, :final branch) =>
            'Work in $path (branch $branch, a worktree made for this task): '
                'read and edit the files and run the commands there.\n\n'
                '${spec.text}',
          null => spec.text,
        },
        if (spec.userWords case final words?)
          '<system-reminder>The user\'s words, quoted verbatim: '
              '$words</system-reminder>',
        if (spec.doneWhen.isNotEmpty)
          '<system-reminder>Acceptance criteria (a machine precheck of the '
              'checkable ones is appended to your report; it never judges '
              'success):\n'
              '${spec.doneWhen.map((c) => '- ${c.text}').join('\n')}'
              '</system-reminder>',
      ].join('\n\n');
      final call = ClaudeSdkCall(
        cwd: spec.callerCwd,
        sessionId: spec.callerSessionId,
      );
      bindThread(task.taskId, thread);
      SessionTools._hand(workspace, call, thread, handed);
      if (spec.doneWhen.isNotEmpty) {
        SessionTools._reports?.rememberPrecheck(
          thread,
          spec.doneWhen,
          worktree?.path ?? spec.callerCwd,
        );
      }
      completeHandoff(task.taskId);
      if (cancel.isCancelled) {
        if (thread.isOpen) thread.session.stop();
        throw const Cancelled('task cancelled');
      }
    } on Object {
      if (thread.isOpen) thread.session.stop();
      rethrow;
    }
  }

  Future<OrchestrationResult?> beginModelDispatch({
    required String ownerId,
    required Project project,
    required String callerCwd,
    required String text,
    required String idempotencyKey,
    AgentThread? caller,
    String? callerSessionId,
    String? title,
    KernelOption? model,
    String? worktree,
    List<DoneCriterion> doneWhen = const [],
    String? userWords,
  }) async {
    final ac = text.trim().isEmpty ? 'conversation handoff' : text.trim();
    final spec = _ConversationSpec(
      project: project,
      caller: caller,
      callerCwd: callerCwd,
      callerSessionId: callerSessionId,
      text: text,
      title: title,
      model: model,
      worktree: worktree,
      doneWhen: doneWhen,
      userWords: userWords,
    );
    final created = await orchestrator.start(
      acceptanceCriteria: ac,
      userWords: userWords ?? ac,
      idempotencyKey: idempotencyKey,
      ownerId: ownerId,
      cwd: project.path,
      baseline: DeliveryBaseline.capture(
        cwd: project.path,
        source: 'app_session',
      ),
      checkConflicts: false,
      autoStart: false,
    );
    final id = created.taskId;
    if (id == null) return null;
    _specs[id] = spec;
    final started = await orchestrator.startTask(
      id,
      idempotencyKey: 'app:model:start:$id',
      requesterId: ownerId,
      awaitLaunch: false,
      launch: (_, _) async {},
    );
    if (started.task?.phase != DeliveryPhase.running) {
      try {
        await orchestrator.fail(
          taskId: id,
          code: OrchestrationErrorCode.concurrencyLimit,
          reason: 'dispatch refused: ${started.status}',
          requesterId: ownerId,
          idempotencyKey: 'app:model:refuse:$id',
        );
      } on Object {
        // Best effort refusal; the caller still gets null.
      }
      return null;
    }
    return started;
  }

  String? taskIdForThread(AgentThread thread) {
    final mapped = _taskByThread[thread];
    if (mapped != null) {
      final task = orchestrator.task(mapped);
      if (task != null &&
          !task.isTerminal &&
          task.phase != DeliveryPhase.verify &&
          task.phase != DeliveryPhase.accepted) {
        return mapped;
      }
      _taskByThread.remove(thread);
      _threadByTask.remove(mapped);
      _releaseCancel(mapped);
    }
    final currentId = SessionTools.idOf(thread);
    for (final task in orchestrator.tasks()) {
      if (task.isTerminal ||
          task.phase == DeliveryPhase.verify ||
          task.phase == DeliveryPhase.accepted) {
        continue;
      }
      if (task.agentIds.contains(currentId) ||
          task.agentIds.any(
            (id) => SessionTools.threadOf(workspace, id) == thread,
          )) {
        _taskByThread[thread] = task.taskId;
        _threadByTask[task.taskId] = thread;
        return task.taskId;
      }
    }
    return null;
  }

  void bindThread(String taskId, AgentThread thread) {
    _threadByTask[taskId] = thread;
    _taskByThread[thread] = taskId;
    _handingOff.add(taskId);
    workspace.noteOrchestratedTaskThread(taskId, thread, active: true);
    try {
      orchestrator.bindWork(taskId, agentId: SessionTools.idOf(thread));
      _cancelHandlersByTask[taskId] ??= orchestrator.registerCancelHandler(
        taskId,
        (reason) {
          if (thread.isOpen) thread.session.stop();
        },
      );
    } on Object {
      // The conversation still runs; the next sync repairs the binding.
    }
  }

  void completeHandoff(String taskId) {
    _handingOff.remove(taskId);
    syncNow();
  }

  void _releaseCancel(String taskId) {
    final handlerId = _cancelHandlersByTask.remove(taskId);
    if (handlerId == null) return;
    try {
      orchestrator.unregisterCancelHandler(taskId, handlerId);
    } on Object {
      // Best effort.
    }
  }

  Future<OrchestrationResult> sendThreadMessage({
    required String taskId,
    required String ownerId,
    required String idempotencyKey,
    required String message,
    required void Function(String message) deliver,
  }) => orchestrator.send(
    taskId: taskId,
    idempotencyKey: idempotencyKey,
    message: message,
    requesterId: ownerId,
    deliver: (_, text) async => deliver(text),
  );

  Future<OrchestrationResult> sendHost({
    required String taskId,
    required String idempotencyKey,
    required String message,
    required String requesterId,
    required String callerCwd,
    String? callerSessionId,
  }) {
    syncNow();
    return orchestrator.send(
      taskId: taskId,
      idempotencyKey: idempotencyKey,
      message: message,
      requesterId: requesterId,
      deliver: (task, text) async {
        final threads = _threadsForTask(task);
        if (threads.isEmpty) {
          throw OrchestrationDeliveryRejected(
            'No conversation is bound to task ${task.taskId}; not sent.',
          );
        }
        final call = ClaudeSdkCall(cwd: callerCwd, sessionId: callerSessionId);
        for (final thread in threads) {
          final session = thread.session;
          if (SessionTools._waitsFor(session) case final asked?) {
            throw OrchestrationDeliveryRejected(
              'Not delivered: it waits on the user. $asked',
            );
          }
          try {
            SessionTools._hand(workspace, call, thread, text);
          } on StateError catch (error) {
            throw OrchestrationDeliveryRejected(error.message);
          }
        }
      },
    );
  }

  List<AgentThread> _threadsForTask(OrchestratedTask task) {
    final out = <AgentThread>[];
    void add(AgentThread? thread) {
      if (thread == null) return;
      if (out.any((existing) => identical(existing, thread))) return;
      out.add(thread);
    }

    add(_threadByTask[task.taskId]);
    for (final id in task.agentIds) {
      add(SessionTools.threadOf(workspace, id));
    }
    return out;
  }

  Future<OrchestrationResult> retryHost({
    required String taskId,
    required String idempotencyKey,
    required String ownerId,
  }) async {
    final spec = _findSpec(taskId);
    if (spec == null) {
      throw StateError(
        'No launch details are available to retry task $taskId.',
      );
    }
    final result = await orchestrator.retry(
      taskId: taskId,
      idempotencyKey: idempotencyKey,
      ownerId: ownerId,
      cwd: spec.project.path,
      awaitLaunch: true,
      launch: (task, cancel) => _launchConversation(task, cancel, spec),
    );
    if (result.taskId case final id?) _specs[id] = spec;
    return result;
  }

  _ConversationSpec? _findSpec(String taskId) {
    if (_specs[taskId] case final spec?) return spec;
    String? cursor = taskId;
    final seen = <String>{};
    while (cursor != null && seen.add(cursor)) {
      if (_specs[cursor] case final spec?) return spec;
      final task = orchestrator.task(cursor);
      cursor = task?.meta.retryOf ?? task?.meta.rootTaskId;
    }
    return null;
  }

  Future<void> cancelTasksForThread(
    AgentThread thread, {
    required String reason,
  }) async {
    final currentId = SessionTools.idOf(thread);
    final matching = <OrchestratedTask>[];
    for (final task in orchestrator.tasks()) {
      if (task.isTerminal) continue;
      if (_threadByTask[task.taskId] == thread ||
          _taskByThread[thread] == task.taskId ||
          task.agentIds.contains(currentId)) {
        matching.add(task);
      }
    }
    for (final task in matching) {
      try {
        await orchestrator.stop(
          taskId: task.taskId,
          idempotencyKey:
              'app:stop:${task.taskId}:${DateTime.now().microsecondsSinceEpoch}',
          reason: reason,
          requesterId: task.ownerId,
          cascadeChildren: true,
        );
      } on Object {
        // Best effort; the conversation itself is stopped by the caller.
      }
      cleanupTask(task.taskId);
    }
  }

  void abortTask(String taskId, Object error) {
    final task = orchestrator.task(taskId);
    if (task == null || task.isTerminal) return;
    final thread = _threadByTask[taskId];
    if (thread != null && thread.isOpen) thread.session.stop();
    cleanupTask(taskId);
    unawaited(
      Future<void>.sync(() async {
        try {
          await orchestrator.fail(
            taskId: taskId,
            code: 'launch_failed',
            reason: 'Dispatch failed: $error',
            requesterId: task.ownerId,
            idempotencyKey: 'app:abort:$taskId',
          );
        } on Object {
          // The dispatch already failed to the caller.
        }
      }),
    );
  }

  void cleanupStopped(OrchestrationResult result) {
    final ids = result.details['cancelledTaskIds'];
    if (ids is List) {
      for (final id in ids) {
        if (id is String) cleanupTask(id);
      }
    }
    if (result.taskId case final id?) cleanupTask(id);
  }

  void cleanupTask(String taskId) {
    _releaseCancel(taskId);
    _handingOff.remove(taskId);
    final thread = _threadByTask.remove(taskId);
    if (thread != null && _taskByThread[thread] == taskId) {
      _taskByThread.remove(thread);
    }
    if (thread != null) {
      workspace.noteOrchestratedTaskThread(taskId, thread, active: false);
    }
  }

  /// Reconciles durable task phases with live thread states: a thread
  /// waiting on the user parks the task in waiting_input, a resumed thread
  /// resumes it, and a finished/failed thread settles it and frees its
  /// budget slot. Synchronous lease/transition parts run before returning.
  void syncNow() {
    if (_syncing) return;
    _syncing = true;
    try {
      final all = orchestrator.tasks();
      for (final task in all) {
        if (task.isTerminal) {
          cleanupTask(task.taskId);
          continue;
        }
        if (_handingOff.contains(task.taskId)) continue;
        final thread = _threadForTask(task);
        if (thread == null) continue;
        if (task.phase != DeliveryPhase.verify &&
            task.phase != DeliveryPhase.accepted &&
            task.phase != DeliveryPhase.releaseReady &&
            task.phase != DeliveryPhase.deploying) {
          workspace.noteOrchestratedTaskThread(task.taskId, thread, active: true);
        }
        final currentId = SessionTools.idOf(thread);
        if (!task.agentIds.contains(currentId)) {
          try {
            orchestrator.bindWork(task.taskId, agentId: currentId);
          } on Object {
            // Keep going; the other tasks still reconcile.
          }
        }
        if (task.phase == DeliveryPhase.verify ||
            task.phase == DeliveryPhase.accepted ||
            task.phase == DeliveryPhase.releaseReady ||
            task.phase == DeliveryPhase.deploying) {
          cleanupTask(task.taskId);
          continue;
        }
        final state = SessionTools._stateOf(thread);
        if (task.phase == DeliveryPhase.running) {
          if (state == _State.waiting) {
            try {
              orchestrator.markWaitingInput(task.taskId, 'waiting_on_user');
            } on Object catch (error) {
              _failTask(task, 'state_error', '$error');
            }
          } else if (state == _State.done || state == _State.failed) {
            _finishTask(task, failed: state == _State.failed);
          }
        } else if (task.phase == DeliveryPhase.waitingInput) {
          if (state == _State.waiting) continue;
          if (state == _State.running) {
            try {
              orchestrator.resumeInput(task.taskId, reason: 'thread resumed');
            } on Object catch (error) {
              _failTask(task, 'state_error', '$error');
            }
          } else if (state == _State.done || state == _State.failed) {
            try {
              orchestrator.resumeInput(task.taskId, reason: 'thread ended');
            } on Object {
              // Continue to settle explicitly below.
            }
            _finishTask(task, failed: state == _State.failed);
          }
        }
      }
    } on Object catch (error) {
      debugPrint('Session task state sync failed: $error');
    } finally {
      _syncing = false;
    }
  }

  AgentThread? _threadForTask(OrchestratedTask task) {
    final mapped = _threadByTask[task.taskId];
    if (mapped != null) return mapped;
    for (final id in task.agentIds) {
      final thread = SessionTools.threadOf(workspace, id);
      if (thread != null) {
        _threadByTask[task.taskId] = thread;
        _taskByThread[thread] = task.taskId;
        return thread;
      }
    }
    return null;
  }

  void _finishTask(OrchestratedTask task, {required bool failed}) {
    cleanupTask(task.taskId);
    unawaited(
      Future<void>.sync(() async {
        try {
          if (failed) {
            await orchestrator.fail(
              taskId: task.taskId,
              code: 'thread_failed',
              reason: 'conversation ended with an error',
              requesterId: task.ownerId,
              idempotencyKey: 'app:thread-failed:${task.taskId}',
            );
          } else {
            await orchestrator.complete(
              taskId: task.taskId,
              idempotencyKey: 'app:thread-done:${task.taskId}',
              requesterId: task.ownerId,
              summary: 'conversation finished',
            );
          }
        } on Object {
          // The task stays inspectable in its durable phase; next sync retries.
        }
      }),
    );
  }

  void _failTask(OrchestratedTask task, String code, String reason) {
    cleanupTask(task.taskId);
    unawaited(
      Future<void>.sync(() async {
        try {
          await orchestrator.fail(
            taskId: task.taskId,
            code: code,
            reason: reason,
            requesterId: task.ownerId,
            idempotencyKey: 'app:fail:${task.taskId}:$code',
          );
        } on Object {
          // The failure was already reported by the caller path.
        }
      }),
    );
  }
}

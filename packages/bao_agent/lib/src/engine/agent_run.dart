import '../hooks/hooks.dart';
import '../tools/file_state.dart';
import 'session.dart';

/// One agent at work in a session: the main one, or a subagent a call of
/// the Agent tool started. What it read, where its shell is, the mode it
/// works in.
class AgentRun {
  AgentRun({
    required this.session,
    this.agentId,
    this.parentToolUseId,
    this.agentType,
    String? cwd,
    this.modeOverride,
    this.effort,
    this.readOnly = false,
    this.independent = false,
    this.taskId,
    ReadFileState? readFiles,
  }) : _cwd = cwd ?? session.cwd,
       readFiles = readFiles ?? ReadFileState();

  final AgentSession session;

  /// Null for the main agent.
  final String? agentId;

  /// The call of the Agent tool that started it.
  final String? parentToolUseId;

  /// The kind of subagent (`Explore`, `general-purpose`…).
  final String? agentType;

  /// The orchestrated delivery task this run belongs to (AC4), shared with
  /// host dispatch and its subagents; null for ordinary work.
  String? taskId;

  /// Where its shell is: a `cd` in one command holds for the next.
  String get cwd => _cwd;
  String _cwd;

  set cwd(String to) {
    final from = _cwd;
    _cwd = to;
    if (from != to && isMain) {
      session.hooks.notify(HookEvent.cwdChanged, {
        'old_cwd': from,
        'new_cwd': to,
      });
    }
  }

  /// Its own permission mode, if its definition sets one.
  String? modeOverride;

  /// Its own effort, if it was given one.
  final String? effort;

  /// Whether what it says is kept from the host (a hook's agent).
  bool quiet = false;

  /// Whether it may only read: a verifier never writes, whatever the
  /// session's mode is.
  final bool readOnly;

  /// Whether it runs in a clean context of its own (a verifier started
  /// from the goal completion gate): its store starts at the verification
  /// prompt and carries none of the producer's conversation.
  final bool independent;

  /// Whether this is the independent, clean-context read-only verifier.
  bool get isIndependentReadOnlyVerifier =>
      readOnly && independent && agentType?.toLowerCase() == 'verifier';

  final ReadFileState readFiles;

  /// The instruction files it has been given (a nested `CLAUDE.md`, a
  /// rule), so each is given once.
  final Set<String> givenMemory = {};

  bool get isMain => agentId == null;

  /// The mode its calls are weighed in.
  String get permissionMode {
    // A read-only run (the verifier) is fixed in don't-ask mode: the
    // session's bypassPermissions cannot open it up.
    if (readOnly) return 'dontAsk';
    final own = modeOverride;
    final session = this.session.permissionMode;
    // A quiet run (a hook's checker) keeps the mode it was given.
    if (quiet && own != null) return own;
    // A subagent's own mode gives way to one that asks less, and to plan.
    if (own == null || session == 'bypassPermissions' || session == 'plan') {
      return session;
    }
    return own;
  }

  /// Told of each tool call it makes (by name), for a subagent's progress.
  void Function(String toolName)? onToolUse;

  /// Tool calls made, tokens used: a subagent's report.
  int toolUses = 0;
  int tokens = 0;
  String? lastTool;
}

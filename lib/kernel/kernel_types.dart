import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/widgets.dart';

import '../chat/chat_models.dart';

/// One entry of a kernel's choice, e.g. a model or a mode.
class KernelOption {
  const KernelOption(
    this.id,
    this.label,
    this.icon,
    this.description, {
    this.caution = false,
    this.iconBuilder,
    this.group,
  });

  /// What the kernel is told (a model name, a permission mode, …).
  final String id;
  final String label;
  final IconData icon;
  final String description;

  /// Risky to pick (e.g. no permission checks): shown as a warning.
  final bool caution;

  /// Drawn in place of [icon], at a size and in a color (a project's own
  /// icon).
  final Widget Function(double size, Color color)? iconBuilder;

  /// What it is listed under, e.g. the provider of a model.
  final KernelOptionGroup? group;

  @override
  bool operator ==(Object other) =>
      other is KernelOption &&
      other.id == id &&
      other.label == label &&
      other.description == description &&
      other.caution == caution &&
      other.group == group;

  @override
  int get hashCode => Object.hash(id, label, description, caution, group);
}

/// Options listed together under a heading, e.g. a provider's models.
class KernelOptionGroup {
  const KernelOptionGroup(
    this.id,
    this.label, {
    this.warning,
    this.iconBuilder,
  });

  final String id;
  final String label;

  /// What went wrong with it, marked on its heading.
  final String? warning;

  /// Drawn before its heading, at a size and in a color (an upstream's
  /// icon); none when null.
  final Widget Function(double size, Color color)? iconBuilder;

  @override
  bool operator ==(Object other) =>
      other is KernelOptionGroup &&
      other.id == id &&
      other.label == label &&
      other.warning == warning;

  @override
  int get hashCode => Object.hash(id, label, warning);
}

/// A `/command` a kernel understands.
class KernelCommand {
  const KernelCommand(
    this.name,
    this.description,
    this.icon, {
    this.argumentHint = '',
  });

  final String name;
  final String description;
  final IconData icon;

  /// What may follow it, e.g. `[low|medium|high]`.
  final String argumentHint;
}

/// A file the kernel offers for an `@mention`, relative to the project.
class FileSuggestion {
  const FileSuggestion(this.path);

  final String path;

  bool get isDirectory => path.endsWith('/');
}

enum ContextKind {
  /// Occupies the window.
  used,

  /// Left to fill.
  free,

  /// Kept back for compaction.
  buffer,

  /// Out of the window until needed (e.g. deferred tool schemas).
  deferred,
}

class ContextSegment {
  const ContextSegment(this.label, this.tokens, {this.kind = ContextKind.used});

  final String label;
  final int tokens;
  final ContextKind kind;
}

/// A thing in the context by name (a tool, a server's tool, a skill, a
/// file…), what it takes.
class ContextItem {
  const ContextItem(
    this.name,
    this.tokens, {
    this.group,
    this.source,
    this.loaded = true,
    this.results = 0,
  });

  final String name;
  final int tokens;

  /// What it is of: an MCP tool's server, a skill's plugin.
  final String? group;

  /// Where it is from: a skill's or an agent's source, a memory file's
  /// type.
  final String? source;

  /// Its schema in the window; else deferred, out of it until needed.
  final bool loaded;

  /// A tool's results in the messages ([tokens] its calls').
  final int results;
}

/// The things in each part of the context, as Claude Code counts them
/// (`get_context_usage`).
class ContextDetail {
  const ContextDetail({
    this.systemPrompt = const [],
    this.systemTools = const [],
    this.deferredTools = const [],
    this.mcpTools = const [],
    this.agents = const [],
    this.memoryFiles = const [],
    this.skills = const [],
    this.toolUses = const [],
    this.attachments = const [],
    this.userMessages = 0,
    this.assistantMessages = 0,
    this.toolCalls = 0,
    this.toolResults = 0,
    this.attachmentTokens = 0,
    this.autoCompactAt,
  });

  final List<ContextItem> systemPrompt;
  final List<ContextItem> systemTools;

  /// Built-in tools out of the window until used.
  final List<ContextItem> deferredTools;

  /// [ContextItem.group] the server, by the name it is configured by.
  final List<ContextItem> mcpTools;
  final List<ContextItem> agents;
  final List<ContextItem> memoryFiles;

  /// [ContextItem.group] a plugin's skill's plugin.
  final List<ContextItem> skills;

  /// The messages' tool calls by tool, [ContextItem.results] their
  /// results.
  final List<ContextItem> toolUses;
  final List<ContextItem> attachments;

  /// The messages by kind, estimated.
  final int userMessages;
  final int assistantMessages;
  final int toolCalls;
  final int toolResults;
  final int attachmentTokens;

  /// Where the conversation is compacted, in tokens; null when it is not.
  final int? autoCompactAt;

  int get messages =>
      userMessages +
      assistantMessages +
      toolCalls +
      toolResults +
      attachmentTokens;

  /// As told, but the tool calls' results as [results] (by tool) has
  /// them.
  ContextDetail withToolResults(Map<String, int> results) {
    final told = {for (final item in toolUses) item.name};
    return ContextDetail(
      systemPrompt: systemPrompt,
      systemTools: systemTools,
      deferredTools: deferredTools,
      mcpTools: mcpTools,
      agents: agents,
      memoryFiles: memoryFiles,
      skills: skills,
      toolUses: [
        for (final item in toolUses)
          ContextItem(
            item.name,
            item.tokens,
            group: item.group,
            source: item.source,
            loaded: item.loaded,
            results: results[item.name] ?? 0,
          ),
        for (final MapEntry(:key, :value) in results.entries)
          if (!told.contains(key)) ContextItem(key, 0, results: value),
      ],
      attachments: attachments,
      userMessages: userMessages,
      assistantMessages: assistantMessages,
      toolCalls: toolCalls,
      toolResults: results.values.fold(0, (sum, tokens) => sum + tokens),
      attachmentTokens: attachmentTokens,
      autoCompactAt: autoCompactAt,
    );
  }

  /// From Claude Code's `get_context_usage` answer; null without one
  /// thing in it.
  static ContextDetail? parse(Map<Object?, Object?> usage) {
    int tokens(Object? raw) => raw is num ? raw.toInt() : 0;
    String? text(Object? raw) => raw is String && raw.isNotEmpty ? raw : null;
    List<ContextItem> items(
      Object? raw,
      ContextItem? Function(Map<Object?, Object?> item) read,
    ) => [
      if (raw is List)
        for (final item in raw)
          if (item is Map) ?read(item),
    ];
    ContextItem? named(Map<Object?, Object?> item) =>
        switch (text(item['name'])) {
          final name? => ContextItem(
            name,
            tokens(item['tokens']),
            loaded: item['isLoaded'] != false,
          ),
          null => null,
        };
    final skills = usage['skills'];
    final messages = usage['messageBreakdown'];
    final breakdown = messages is Map ? messages : const {};
    final detail = ContextDetail(
      systemPrompt: items(usage['systemPromptSections'], named),
      systemTools: items(usage['systemTools'], named),
      deferredTools: items(usage['deferredBuiltinTools'], named),
      mcpTools: items(usage['mcpTools'], (item) {
        final name = text(item['name']);
        if (name == null) return null;
        final server = text(item['serverName']);
        // As Claude Code names it to the model: `mcp__server__tool`.
        final prefix = server == null ? null : 'mcp__';
        var tool = name;
        if (prefix != null && name.startsWith(prefix)) {
          final rest = name.substring(prefix.length);
          final at = rest.indexOf('__');
          if (at >= 0) tool = rest.substring(at + 2);
        }
        return ContextItem(
          tool,
          tokens(item['tokens']),
          group: server,
          loaded: item['isLoaded'] != false,
        );
      }),
      agents: items(
        usage['agents'],
        (item) => switch (text(item['agentType'])) {
          final name? => ContextItem(
            name,
            tokens(item['tokens']),
            source: text(item['source']),
          ),
          null => null,
        },
      ),
      memoryFiles: items(
        usage['memoryFiles'],
        (item) => switch (text(item['path'])) {
          final path? => ContextItem(
            path,
            tokens(item['tokens']),
            source: text(item['type']),
          ),
          null => null,
        },
      ),
      skills: items(
        skills is Map ? skills['skillFrontmatter'] : null,
        (item) => switch (text(item['name'])) {
          final name? => ContextItem(
            name,
            tokens(item['tokens']),
            group: text(item['pluginName']),
            source: text(item['source']),
          ),
          null => null,
        },
      ),
      toolUses: items(
        breakdown['toolCallsByType'],
        (item) => switch (text(item['name'])) {
          final name? => ContextItem(
            name,
            tokens(item['callTokens']),
            results: tokens(item['resultTokens']),
          ),
          null => null,
        },
      ),
      attachments: items(breakdown['attachmentsByType'], named),
      userMessages: tokens(breakdown['userMessageTokens']),
      assistantMessages: tokens(breakdown['assistantMessageTokens']),
      toolCalls: tokens(breakdown['toolCallTokens']),
      toolResults: tokens(breakdown['toolResultTokens']),
      attachmentTokens: tokens(breakdown['attachmentTokens']),
      autoCompactAt: usage['isAutoCompactEnabled'] == false
          ? null
          : switch (usage['autoCompactThreshold']) {
              final num at => at.toInt(),
              _ => null,
            },
    );
    final empty =
        detail.systemPrompt.isEmpty &&
        detail.systemTools.isEmpty &&
        detail.mcpTools.isEmpty &&
        detail.agents.isEmpty &&
        detail.memoryFiles.isEmpty &&
        detail.skills.isEmpty &&
        detail.toolUses.isEmpty &&
        detail.messages == 0 &&
        detail.autoCompactAt == null;
    return empty ? null : detail;
  }
}

/// How full the context window is, as last reported: a snapshot that
/// replaces the one before.
class ContextUsage {
  const ContextUsage({
    required this.window,
    required this.used,
    this.segments = const [],
    this.detail,
  });

  final int window;
  final int used;

  /// What the tokens are spent on, when the kernel says; else empty.
  final List<ContextSegment> segments;

  /// Each part's things by name, where the kernel tells them.
  final ContextDetail? detail;

  double get fraction => window == 0 ? 0 : used / window;
}

/// A usage limit of the account, e.g. its five-hour window.
class RateLimitWindow {
  const RateLimitWindow(this.label, this.utilization, {this.resetsAt});

  final String label;

  /// 0 to 1.
  final double utilization;
  final DateTime? resetsAt;
}

/// Where asking for the account's limits stands.
enum LimitsState {
  /// Not being asked for; or they do not apply (e.g. an API key).
  idle,
  checking,

  /// Asked for, and not told.
  unavailable,

  /// Not to be asked for: the user has turned that off (see
  /// [UsageStats.limitsOffBy]). Replies may still tell them.
  off,
}

/// The input of requests to the model by what the prompt cache made of it.
class CacheTokens {
  const CacheTokens({this.read = 0, this.written = 0, this.uncached = 0});

  /// Read from the cache.
  final int read;

  /// Written to it, for the requests after.
  final int written;

  /// Neither: past the last cache breakpoint, or on a model without one.
  final int uncached;

  int get total => read + written + uncached;

  /// What of the input was read from the cache, 0 to 1.
  double get hitRate => total == 0 ? 0 : read / total;

  CacheTokens operator +(CacheTokens other) => CacheTokens(
    read: read + other.read,
    written: written + other.written,
    uncached: uncached + other.uncached,
  );
}

/// How the prompt cache served the conversation: its last request, and
/// all of them.
class PromptCache {
  const PromptCache({required this.last, required this.conversation});

  final CacheTokens last;
  final CacheTokens conversation;
}

/// What the session has cost so far, and the account's limits.
class UsageStats {
  const UsageStats({
    this.costUsd,
    this.limits = const [],
    this.limitsState = LimitsState.idle,
    this.limitsOffBy,
    this.cache,
    this.account,
  });

  final double? costUsd;
  final List<RateLimitWindow> limits;
  final LimitsState limitsState;

  /// The setting that turned asking for the limits [LimitsState.off].
  final String? limitsOffBy;

  /// Null until a request to the model is known.
  final PromptCache? cache;

  /// Masked account identifier (e.g. `al***th@gmail.com`) whose plan usage
  /// is shown, when known.
  final String? account;
}

/// What the agent is busy with while nothing of it shows: waiting on its
/// model, or compacting the conversation.
enum KernelActivityKind { waiting, compacting }

class KernelActivity {
  const KernelActivity(this.kind, this.since);

  final KernelActivityKind kind;
  final DateTime since;
}

/// Where an MCP server stands, as its kernel reports it.
enum McpServerStatus { connected, pending, failed, needsAuth, disabled }

/// An MCP server a kernel uses: tools it adds, and whether it is up.
class McpServer {
  const McpServer({
    required this.name,
    required this.status,
    this.error,
    this.scope,
    this.version,
    this.tools = const [],
  });

  final String name;
  final McpServerStatus status;

  /// Why it failed.
  final String? error;

  /// Where it is configured (user, project, …).
  final String? scope;
  final String? version;

  /// The names of its tools, once connected.
  final List<String> tools;

  bool get needsAttention =>
      status == McpServerStatus.failed || status == McpServerStatus.needsAuth;
}

/// Where a kernel's runtime is: it may need installing, logging in, or
/// restarting after a crash.
enum KernelHealthStatus { idle, starting, ready, failed }

class KernelHealth {
  const KernelHealth(
    this.status, {
    this.message,
    this.detail,
    this.missingFolder,
    this.noModel = false,
    this.noModelNote,
  });

  static const idle = KernelHealth(KernelHealthStatus.idle);
  static const ready = KernelHealth(KernelHealthStatus.ready);

  final KernelHealthStatus status;

  /// For [KernelHealthStatus.failed]: what went wrong, for the user.
  final String? message;

  /// More, e.g. the last lines the process printed.
  final String? detail;

  /// The project folder it was to work in, when that is what is not there:
  /// said in the user's language rather than [message].
  final String? missingFolder;

  /// Whether what it lacks is a model to run on (BaoCode's own core with
  /// no upstream turned on): offered setting one up rather than a retry.
  final bool noModel;

  /// With [noModel]: said in place of the usual offer, for the user (the
  /// welcome demo's: that it is one).
  final String? noModelNote;
}

/// A task the kernel runs beside the conversation: a background command, a
/// subagent. Reported whole by the kernel.
class KernelTask {
  const KernelTask({
    required this.id,
    required this.description,
    required this.kind,
    required this.status,
    required this.startedAt,
    this.toolUseId,
    this.background = true,
    this.stoppable = true,
    this.summary,
    this.outputFile,
  });

  final String id;
  final String description;
  final KernelTaskKind kind;
  final CommandStatus status;
  final DateTime startedAt;

  /// The tool call that started it; a subagent's, even when continued (on a
  /// call of its own): where its card is.
  final String? toolUseId;
  final bool background;

  /// Whether the user can stop this task directly from the UI via `stop_task`.
  final bool stoppable;

  /// Its last progress line, or how it ended.
  final String? summary;

  /// The command's output on the project's host, reported by the CLI.
  final String? outputFile;

  KernelTask copyWith({
    CommandStatus? status,
    String? summary,
    bool? background,
    bool? stoppable,
    String? description,
    String? outputFile,
  }) => KernelTask(
    id: id,
    description: description ?? this.description,
    kind: kind,
    status: status ?? this.status,
    startedAt: startedAt,
    toolUseId: toolUseId,
    background: background ?? this.background,
    stoppable: stoppable ?? this.stoppable,
    summary: summary ?? this.summary,
    outputFile: outputFile ?? this.outputFile,
  );
}

enum KernelTaskKind { command, agent, other }

// --- Goal -----------------------------------------------------------------------

enum GoalState {
  /// Being worked toward: the agent does not stop until it is met.
  active,

  /// Met, as the evaluator judged.
  met,

  /// Given up on: the evaluator judged it cannot be met.
  failed,
}

/// The session's goal (Claude Code's `/goal`): a condition the agent works
/// toward, checked by an evaluator each time it would stop.
class KernelGoal {
  const KernelGoal(
    this.condition, {
    this.state = GoalState.active,
    this.checks = 0,
    this.lastReason,
    this.setAt,
    this.duration,
    this.tokens,
    this.epoch = 0,
    String? goalIdOverride,
  }) : _goalIdOverride = goalIdOverride;

  final String condition;
  final String? _goalIdOverride;

  /// Monotonic counter for this goal instance, bumped when its condition
  /// is replaced. AC1 only carries it; CAS enforcement is AC2.
  final int epoch;

  /// Stable identity of the goal instance: condition + setAt. A new goal
  /// (same text, new set time) is a new instance. Null on legacy goals
  /// read from records written before completion proposals existed
  /// (no setAt known); such goals predate AC1 and are read back as-is,
  /// never as proposals. Derived, so it stays const-constructible.
  String? get goalId =>
      _goalIdOverride ?? (setAt == null ? null : goalIdOf(condition, setAt));

  final GoalState state;

  /// How many times it was checked and found not met yet.
  final int checks;

  /// Why the last check found it not met (or, once met, why it is).
  final String? lastReason;

  /// When it was set, as far as is known.
  final DateTime? setAt;

  /// How long it took to meet, once met.
  final Duration? duration;

  /// The tokens spent meeting it, once met (as Claude Code counts them).
  final int? tokens;

  KernelGoal copyWith({
    GoalState? state,
    int? checks,
    String? lastReason,
    Duration? duration,
    int? tokens,
    int? epoch,
  }) => KernelGoal(
    condition,
    state: state ?? this.state,
    checks: checks ?? this.checks,
    lastReason: lastReason ?? this.lastReason,
    setAt: setAt,
    duration: duration ?? this.duration,
    tokens: tokens ?? this.tokens,
    epoch: epoch ?? this.epoch,
    goalIdOverride: _goalIdOverride,
  );

  /// SHA-256 of the condition (hex). A proposal must carry the digest of
  /// the goal it claims to complete (AC1), so a proposal bound to a
  /// different condition is rejected before any verifier logic (AC2).
  /// One definition everywhere (AC3 settles against it): the condition
  /// trimmed, so leading/trailing whitespace never changes the digest.
  static String objectiveDigestOf(String condition) =>
      crypto.sha256.convert(utf8.encode(condition.trim())).toString();

  /// Identity of a goal instance: digest of condition + set time.
  static String goalIdOf(String condition, DateTime? setAt) => crypto.sha256
      .convert(
        utf8.encode(
          '${objectiveDigestOf(condition)}:${setAt?.toIso8601String() ?? ""}',
        ),
      )
      .toString();

  /// Binding a new proposal must match: goalId, epoch, digest.
  /// Workers build proposals from this via the gate seam — see
  /// `GoalCompletionGate.propose` and translator `proposeGoalCompletion`.
  ({String? goalId, int epoch, String objectiveDigest}) get binding => (
    goalId: goalId,
    epoch: epoch,
    objectiveDigest: objectiveDigestOf(condition),
  );

  /// Build a proposal bound to this goal (test/seam helper; turn and
  /// evidence are the worker's to supply, the binding fields are not).
  GoalCompletionProposal proposalFor({
    required String turnId,
    required GoalProposalType proposalType,
    List<String> evidenceRefs = const [],
    DateTime? proposedAt,
    String? note,
  }) => GoalCompletionProposal(
    goalId: goalId ?? '',
    turnId: turnId,
    epoch: epoch,
    objectiveDigest: objectiveDigestOf(condition),
    proposalType: proposalType,
    evidenceRefs: evidenceRefs,
    proposedAt: proposedAt,
    note: note,
  );

  @override
  bool operator ==(Object other) =>
      other is KernelGoal &&
      other.condition == condition &&
      other.state == state &&
      other.checks == checks &&
      other.lastReason == lastReason &&
      other.setAt == setAt &&
      other.duration == duration &&
      other.tokens == tokens &&
      other.epoch == epoch;

  @override
  int get hashCode => Object.hash(
    condition,
    state,
    checks,
    lastReason,
    setAt,
    duration,
    tokens,
    epoch,
  );
}

// --- Completion proposals (AC1) ------------------------------------------------

/// What a worker may propose about a goal. Deliberately separate from
/// [GoalState]: a proposal never *is* met/failed. Only the AC2 verifier
/// may turn an accepted proposal into [GoalState.met]/[GoalState.failed].
enum GoalProposalType {
  /// Worker believes the condition is satisfied.
  claimMet,

  /// Worker believes the condition cannot be satisfied.
  claimFailed,
}

/// A worker's completion proposal (AC1): a constrained record, not a
/// state. Carries the binding ([goalId], [turnId], [epoch],
/// [objectiveDigest]) so AC2 can reject cross-goal/turn/digest proposals
/// without trusting the worker's prose, plus [evidenceRefs] the verifier
/// (AC2) will inspect — AC1 does not judge evidence.
///
/// This class is the *only* worker-visible way to speak about completion.
/// It has no path to [GoalState.met]: see `GoalCompletionGate` and
/// `Transcript` — applying a proposal records it and leaves the goal
/// `active` until AC2's verifier accepts it.
class GoalCompletionProposal {
  GoalCompletionProposal({
    required this.goalId,
    required this.turnId,
    required this.epoch,
    required this.objectiveDigest,
    required this.proposalType,
    required this.evidenceRefs,
    this.proposedAt,
    this.note,
  }) {
    final error = validate();
    if (error != null) throw ArgumentError(error);
  }

  final String goalId;
  final String turnId;
  final int epoch;
  final String objectiveDigest;
  final GoalProposalType proposalType;
  final List<String> evidenceRefs;
  final DateTime? proposedAt;
  final String? note;

  static const _digestLen = 64; // hex sha256

  /// Field-level validation; null when valid. Cross-goal/turn/digest
  /// binding is [rejectReason] (it needs the live goal/turn).
  String? validate() {
    // Empty is the explicit legacy binding: pre AC1 goals have no goal id.
    if (turnId.trim().isEmpty) return 'turnId must be non-empty';
    if (epoch < 0) return 'epoch must be >= 0';
    if (objectiveDigest.length != _digestLen ||
        !RegExp(r'^[0-9a-f]+$').hasMatch(objectiveDigest)) {
      return 'objectiveDigest must be 64 hex chars';
    }
    if (evidenceRefs.any((r) => r.trim().isEmpty)) {
      return 'evidenceRefs must not contain blank refs';
    }
    return null;
  }

  /// Why this proposal does not bind to [goal]/[activeTurnId]; null when
  /// it binds. This is the AC1 isolation check: a proposal for another
  /// goal, another turn, or another condition (digest) is rejected here,
  /// before AC2 ever sees it.
  String? rejectReason({
    required KernelGoal? goal,
    required String? activeTurnId,
  }) {
    if (goal == null) return 'no active goal';
    if (goal.state != GoalState.active) return 'goal is not active';
    if (goal.goalId != null && goal.goalId != goalId) {
      return 'goalId does not match the active goal';
    }
    if (epoch != goal.epoch) return 'epoch does not match the active goal';
    if (objectiveDigest != KernelGoal.objectiveDigestOf(goal.condition)) {
      return 'objectiveDigest does not match the active goal';
    }
    if (activeTurnId == null || turnId != activeTurnId) {
      return 'turnId does not match the active turn';
    }
    return null;
  }

  bool bindsTo({required KernelGoal? goal, required String? activeTurnId}) =>
      rejectReason(goal: goal, activeTurnId: activeTurnId) == null;

  Map<String, Object?> toJson() => {
    'kind': 'goal_completion_proposal',
    'version': 1,
    'goalId': goalId,
    'turnId': turnId,
    'epoch': epoch,
    'objectiveDigest': objectiveDigest,
    'proposalType': proposalType.name,
    'evidenceRefs': evidenceRefs,
    if (proposedAt != null) 'proposedAt': proposedAt!.toIso8601String(),
    if (note != null) 'note': note,
  };

  /// Parses a kept proposal record. Returns null (never throws) for a
  /// malformed or legacy record: old sessions simply have no proposals,
  /// and replay must not fail on them. Legacy `goal_status` lines (no
  /// `kind: goal_completion_proposal`) are handled by `keptGoal`, not here.
  static GoalCompletionProposal? tryFromJson(Map<String, Object?> json) {
    try {
      if (json['kind'] != 'goal_completion_proposal') return null;
      final type = GoalProposalType.values.asNameMap()[json['proposalType']];
      if (type == null) return null;
      final refs = json['evidenceRefs'];
      return GoalCompletionProposal(
        goalId: json['goalId'] as String? ?? '',
        turnId: json['turnId'] as String? ?? '',
        epoch: (json['epoch'] as num?)?.toInt() ?? -1,
        objectiveDigest: json['objectiveDigest'] as String? ?? '',
        proposalType: type,
        evidenceRefs: refs is List
            ? [for (final r in refs) r.toString()]
            : const [],
        proposedAt: json['proposedAt'] is String
            ? DateTime.tryParse(json['proposedAt'] as String)
            : null,
        note: json['note'] as String?,
      );
    } on Object {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is GoalCompletionProposal &&
      other.goalId == goalId &&
      other.turnId == turnId &&
      other.epoch == epoch &&
      other.objectiveDigest == objectiveDigest &&
      other.proposalType == proposalType &&
      other.evidenceRefs.length == evidenceRefs.length &&
      _sameRefs(other.evidenceRefs, evidenceRefs) &&
      other.proposedAt == proposedAt &&
      other.note == note;

  static bool _sameRefs(List<String> a, List<String> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    goalId,
    turnId,
    epoch,
    objectiveDigest,
    proposalType,
    Object.hashAll(evidenceRefs),
    proposedAt,
    note,
  );
}

// --- Interactions -------------------------------------------------------------

/// Something the agent waits on the user for.
sealed class InteractionRequest {
  const InteractionRequest({required this.id, required this.title});

  final String id;
  final String title;
}

class QuestionOption {
  const QuestionOption(this.label, {this.description = '', this.preview});

  final String label;
  final String description;

  /// Shown while the option is focused, e.g. a mockup.
  final String? preview;
}

class Question {
  const Question({
    required this.prompt,
    required this.options,
    this.header = '',
    this.allowMultiple = false,
    this.allowOther = true,
    this.otherLabel,
  });

  final String prompt;

  /// A short tag for the question, e.g. "Library".
  final String header;
  final List<QuestionOption> options;
  final bool allowMultiple;

  /// Whether the user may answer in their own words.
  final bool allowOther;

  /// The option to answer in their own words, as it shows ("Other" when
  /// null); left empty, the answer is this label.
  final String? otherLabel;
}

/// The agent asks the user to choose.
class QuestionRequest extends InteractionRequest {
  const QuestionRequest({
    required super.id,
    required super.title,
    required this.questions,
  });

  final List<Question> questions;
}

/// What an approval is for, as the user should see it.
sealed class ApprovalPreview {
  const ApprovalPreview();
}

class CommandPreview extends ApprovalPreview {
  const CommandPreview(this.command, {this.description});

  final String command;
  final String? description;
}

class DiffPreview extends ApprovalPreview {
  const DiffPreview(this.path, this.lines);

  final String path;
  final List<DiffLine> lines;
}

class TextPreview extends ApprovalPreview {
  const TextPreview(this.text);

  final String text;
}

/// The agent asks leave to use a tool.
class ApprovalRequest extends InteractionRequest {
  const ApprovalRequest({
    required super.id,
    required super.title,
    required this.toolName,
    this.reason,
    this.preview,
    this.alwaysAllowLabel,
  });

  final String toolName;

  /// Why it asks, when the kernel says.
  final String? reason;
  final ApprovalPreview? preview;

  /// What "always allow" would allow, when the kernel offers it (e.g.
  /// "Auto-accept edits"); null for no such option.
  final String? alwaysAllowLabel;
}

sealed class InteractionAnswer {
  const InteractionAnswer();
}

/// For each question, the labels picked (an answer of their own included).
class QuestionAnswer extends InteractionAnswer {
  const QuestionAnswer(this.picks, {this.skipped = false});

  final List<List<String>> picks;

  /// Dismissed without answering.
  final bool skipped;

  /// One line, e.g. for a kernel that takes text.
  String get summary => skipped
      ? '用户跳过了问题，按默认方案继续'
      : [for (final pick in picks) pick.isEmpty ? '（跳过）' : pick.join('、')]
            .join('；');
}

enum ApprovalDecision { allowOnce, allowAlways, deny }

class ApprovalAnswer extends InteractionAnswer {
  const ApprovalAnswer(this.decision, {this.message});

  final ApprovalDecision decision;

  /// With a denial: what to do instead.
  final String? message;
}

/// One message to send, with the settings it runs under.
class KernelTurn {
  const KernelTurn({
    required this.id,
    required this.text,
    this.mentions = const [],
    this.images = const [],
    this.now = false,
    this.notes = const [],
  });

  /// Made by the client: sending the same turn twice runs it once.
  final String id;
  final String text;
  final List<String> mentions;

  /// Told the model after [text], not shown: what the client adds of its
  /// own (e.g. the file open in the editor), as system reminders.
  final List<String> notes;

  /// Taken up at once rather than after the turn running, which is stopped
  /// for it (where a kernel queues messages).
  final bool now;

  /// Only for kernels that accept images.
  final List<ImageAttachment> images;
}

/// Execution-level change tracking for delivery tasks (Stash #20 AC3).
///
/// Only file-changing tools (`Edit`, `Write`, `NotebookEdit`), `Bash` and
/// subagent calls of those tools are bracketed by a bounded, async,
/// cancellable worktree snapshot diff and a bounded file watcher. Read-only
/// calls, non-file tools (RecordRisk, TaskStop, scheduling…) and ordinary
/// tasks with no active AC1 delivery task take zero snapshots.
///
/// Attribution comes from the real filesystem diff plus watcher-observed
/// transient paths, bound to the AC1 taskId, caller agent and worktree.
/// Changes outside the tool's provable scope, changes when no tool execution
/// was marked, overlapping operations (including cross-session leases in the
/// same worktree) and out-of-operation drift are marked `unknown`/fail
/// closed, never silently attributed to the current task.
///
/// History is kept per task/worktree/agent with rolling summaries: trimming
/// old settled operations folds them into that task's summary instead of
/// poisoning every task in the session. An incomplete task can only be
/// cleared by a new task or the explicit host [recoverIncomplete] path.
///
/// Observations are emitted as AC1 evidence refs of kind
/// `execution_observation` via [ExecutionObservation] (references only,
/// never an authorization or an acceptance; see execution_observation.dart
/// for the AC2 integration contract).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../util/cancel.dart';
import '../util/json.dart';
import 'delivery_ledger.dart' show DeliveryWorktree;
import 'delivery_state.dart';
import 'delivery_task_store.dart';
import 'execution_observation.dart';
import 'risk_test_matrix.dart';
import 'session.dart';
import 'tasks.dart';

const executionChangeSchemaVersion = 2;
const maxExecutionChangeOperations = 120;
const maxExecutionChangeSummaries = 48;
const maxExecutionChangeFileBytes = 512 * 1024;
const maxExecutionEvidenceRefs = 180;
const maxSummaryPathEntries = 64;
const maxExecutionRiskIndexes = 256;
const maxRiskPathEntries = 32;
const _maxOperationPathEntries = 200;
const _maxOperationIssues = 32;

const defaultExecutionSnapshotMaxFiles = 20000;
const defaultExecutionSnapshotMaxTotalBytes = 256 * 1024 * 1024;
const defaultExecutionSnapshotMaxDuration = Duration(seconds: 30);
const defaultExecutionWatchMaxDirs = 4096;
const defaultExecutionWatchMaxEvents = 16384;
const defaultExecutionWatchMaxPaths = 4096;
const defaultExecutionWatchMaxDuration = Duration(minutes: 30);
const defaultExecutionWatchDrain = Duration(milliseconds: 12);

/// Tools that can change files (or run arbitrary commands); other tools are
/// not bracketed by full worktree snapshots.
const trackedExecutionTools = {'Edit', 'Write', 'NotebookEdit', 'Bash'};

/// Built-in tools that do not write workspace files and are therefore never
/// bracketed by worktree snapshots. Unknown/custom tools (including MCP
/// tools) with `isReadOnly(input) == false` ARE tracked so mutable MCP/custom
/// file writers cannot bypass execution tracking.
const nonFileExecutionToolNames = {
  'Agent',
  'AskUserQuestion',
  'CronCreate',
  'CronDelete',
  'CronList',
  'EnterPlanMode',
  'EnterWorktree',
  'ExitPlanMode',
  'ExitWorktree',
  'ListAgents',
  'ListMcpResourcesTool',
  'Read',
  'ReadMcpResourceTool',
  'ReportFindings',
  'ScheduleWakeup',
  'SendMessage',
  'Skill',
  'TaskStop',
  'WebFetch',
  'WebSearch',
  'record_decision',
  'record_risk',
  'update_goal',
};

bool isTrackedExecutionTool(String toolName) =>
    trackedExecutionTools.contains(toolName) ||
    !nonFileExecutionToolNames.contains(toolName);

enum ExecutionOperationStatus {
  pending,
  completed,
  failed,
  cancelled,
  interrupted;

  static ExecutionOperationStatus fromWire(Object? value) {
    if (value is! String) return ExecutionOperationStatus.pending;
    for (final status in ExecutionOperationStatus.values) {
      if (status.name == value) return status;
    }
    return ExecutionOperationStatus.pending;
  }
}

String _now() => DateTime.now().toUtc().toIso8601String();

String _normRoot(String path) {
  final absolute = p.normalize(p.absolute(path));
  try {
    final dir = Directory(absolute);
    if (dir.existsSync()) return dir.resolveSymbolicLinksSync();
  } on FileSystemException {
    // Use the normalized path.
  }
  return absolute;
}

bool _withinOrSame(String root, String path) =>
    p.equals(root, path) || p.isWithin(root, path);

List<String> _boundedPaths(Iterable<String> paths) {
  final sorted = {for (final path in paths) p.normalize(path)}.toList()..sort();
  if (sorted.length <= _maxOperationPathEntries) return sorted;
  return sorted.take(_maxOperationPathEntries).toList();
}

List<String> _boundedIssues(Iterable<String> issues) =>
    issues.take(_maxOperationIssues).toList();

int? _envInt(Map<String, String> env, String key) {
  final raw = env[key]?.trim();
  if (raw == null || raw.isEmpty) return null;
  final value = int.tryParse(raw);
  return value != null && value > 0 ? value : null;
}

class ExecutionOperation {
  ExecutionOperation({
    required this.id,
    required this.seq,
    required this.taskId,
    required this.agentId,
    required this.agentType,
    required this.parentToolUseId,
    required this.toolName,
    required this.toolUseId,
    required this.worktreeRoot,
    required this.worktreeVersion,
    required this.baselineDigest,
    required this.declaredPaths,
    required this.startedAt,
    required this.status,
    required this.complete,
    this.endedAt,
    this.backgroundTaskId,
    this.retryOf,
    this.error,
    this.toolStarted = false,
    List<String> changedPaths = const [],
    List<String> transientPaths = const [],
    List<String> unknownPaths = const [],
    List<String> issues = const [],
  }) : changedPaths = _boundedPaths(changedPaths),
       transientPaths = _boundedPaths(transientPaths),
       unknownPaths = _boundedPaths(unknownPaths),
       issues = _boundedIssues(issues);

  final String id;
  final int seq;
  final String taskId;
  final String agentId;
  final String? agentType;
  final String? parentToolUseId;
  final String toolName;
  final String toolUseId;
  final String worktreeRoot;
  String worktreeVersion;
  String baselineDigest;
  final List<String> declaredPaths;
  final String startedAt;
  String? endedAt;
  String? backgroundTaskId;
  String? retryOf;
  String? error;
  ExecutionOperationStatus status;
  bool complete;
  bool toolStarted;
  List<String> changedPaths;
  List<String> transientPaths;
  List<String> unknownPaths;
  List<String> issues;

  bool get settled => status != ExecutionOperationStatus.pending;

  Map<String, Object?> toJson() => {
    'schemaVersion': executionChangeSchemaVersion,
    'id': id,
    'seq': seq,
    'taskId': taskId,
    'agentId': agentId,
    if (agentType != null) 'agentType': agentType,
    if (parentToolUseId != null) 'parentToolUseId': parentToolUseId,
    'toolName': toolName,
    'toolUseId': toolUseId,
    'worktreeRoot': worktreeRoot,
    'worktreeVersion': worktreeVersion,
    'baselineDigest': baselineDigest,
    'declaredPaths': declaredPaths,
    'startedAt': startedAt,
    if (endedAt != null) 'endedAt': endedAt,
    if (backgroundTaskId != null) 'backgroundTaskId': backgroundTaskId,
    if (retryOf != null) 'retryOf': retryOf,
    if (error != null) 'error': error,
    'toolStarted': toolStarted,
    'status': status.name,
    'complete': complete,
    'changedPaths': changedPaths,
    'transientPaths': transientPaths,
    'unknownPaths': unknownPaths,
    'issues': issues,
  };

  static ExecutionOperation? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final id = asText(map['id']);
    final taskId = asText(map['taskId']);
    final agentId = asText(map['agentId']);
    final toolName = asText(map['toolName']);
    final toolUseId = asText(map['toolUseId']);
    final worktreeRoot = asText(map['worktreeRoot']);
    final startedAt = asText(map['startedAt']);
    if (id == null ||
        taskId == null ||
        agentId == null ||
        toolName == null ||
        toolUseId == null ||
        worktreeRoot == null ||
        startedAt == null) {
      return null;
    }
    List<String> strings(Object? value) => [
      for (final item in asList(value))
        if (item is String) item,
    ];
    return ExecutionOperation(
      id: id,
      seq: asInt(map['seq']) ?? 0,
      taskId: taskId,
      agentId: agentId,
      agentType: asText(map['agentType']),
      parentToolUseId: asText(map['parentToolUseId']),
      toolName: toolName,
      toolUseId: toolUseId,
      worktreeRoot: worktreeRoot,
      worktreeVersion: asText(map['worktreeVersion']) ?? 'unknown',
      baselineDigest: asText(map['baselineDigest']) ?? '',
      declaredPaths: _boundedPaths(strings(map['declaredPaths'])),
      startedAt: startedAt,
      endedAt: asText(map['endedAt']),
      backgroundTaskId: asText(map['backgroundTaskId']),
      retryOf: asText(map['retryOf']),
      error: asText(map['error']),
      toolStarted: map['toolStarted'] == true,
      status: ExecutionOperationStatus.fromWire(map['status']),
      complete: map['complete'] == true,
      changedPaths: strings(map['changedPaths']),
      transientPaths: strings(map['transientPaths']),
      unknownPaths: strings(map['unknownPaths']),
      issues: strings(map['issues']),
    );
  }
}

/// Rolling per-task/worktree/agent summary of folded older operations.
class ExecutionTaskSummary {
  ExecutionTaskSummary({
    required this.taskId,
    required this.worktreeRoot,
    required this.agentId,
    this.agentType,
    this.operations = 0,
    this.completed = 0,
    this.failed = 0,
    this.cancelled = 0,
    this.interrupted = 0,
    this.incomplete = 0,
    this.unknownCount = 0,
    this.maxSeq = 0,
    this.overflow = false,
    this.epoch = 0,
    List<String> changedPaths = const [],
    List<String> transientPaths = const [],
    List<String> unknownPaths = const [],
    List<String> issues = const [],
    this.updatedAt = '',
  }) : changedPaths = changedPaths.toList(),
       transientPaths = transientPaths.toList(),
       unknownPaths = unknownPaths.toList(),
       issues = issues.toList();

  final String taskId;
  final String worktreeRoot;
  final String agentId;
  final String? agentType;
  int operations;
  int completed;
  int failed;
  int cancelled;
  int interrupted;
  int incomplete;
  int unknownCount;
  int maxSeq;
  bool overflow;
  int epoch;
  final List<String> changedPaths;
  final List<String> transientPaths;
  final List<String> unknownPaths;
  final List<String> issues;
  String updatedAt;

  String get key => '$taskId\u0000$worktreeRoot\u0000$agentId\u0000$epoch';

  void add(
    Iterable<String> changed,
    Iterable<String> transient,
    Iterable<String> unknown,
    Iterable<String> newIssues,
  ) {
    void merge(List<String> into, Iterable<String> source) {
      for (final path in source) {
        final normalized = p.normalize(path);
        if (into.contains(normalized)) continue;
        if (into.length >= maxSummaryPathEntries) {
          overflow = true;
          if (issues.length < _maxOperationIssues) {
            issues.add('summary_path_limit_exceeded');
          }
          continue;
        }
        into.add(normalized);
      }
    }

    merge(changedPaths, changed);
    merge(transientPaths, transient);
    merge(unknownPaths, unknown);
    for (final issue in newIssues) {
      if (issues.length >= _maxOperationIssues) break;
      if (!issues.contains(issue)) issues.add(issue);
    }
  }

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    'worktreeRoot': worktreeRoot,
    'agentId': agentId,
    if (agentType != null) 'agentType': agentType,
    'operations': operations,
    'completed': completed,
    'failed': failed,
    'cancelled': cancelled,
    'interrupted': interrupted,
    'incomplete': incomplete,
    'unknownCount': unknownCount,
    'maxSeq': maxSeq,
    'overflow': overflow,
    'epoch': epoch,
    'changedPaths': changedPaths,
    'transientPaths': transientPaths,
    'unknownPaths': unknownPaths,
    'issues': issues,
    'updatedAt': updatedAt,
  };

  static ExecutionTaskSummary? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final taskId = asText(map['taskId']);
    final root = asText(map['worktreeRoot']);
    final agentId = asText(map['agentId']);
    if (taskId == null || root == null || agentId == null) return null;
    List<String> strings(Object? value) => [
      for (final item in asList(value))
        if (item is String) item,
    ];
    return ExecutionTaskSummary(
      taskId: taskId,
      worktreeRoot: root,
      agentId: agentId,
      agentType: asText(map['agentType']),
      operations: asInt(map['operations']) ?? 0,
      completed: asInt(map['completed']) ?? 0,
      failed: asInt(map['failed']) ?? 0,
      cancelled: asInt(map['cancelled']) ?? 0,
      interrupted: asInt(map['interrupted']) ?? 0,
      incomplete: asInt(map['incomplete']) ?? 0,
      unknownCount: asInt(map['unknownCount']) ?? 0,
      maxSeq: asInt(map['maxSeq']) ?? 0,
      overflow: map['overflow'] == true,
      epoch: asInt(map['epoch']) ?? 0,
      changedPaths: strings(map['changedPaths']),
      transientPaths: strings(map['transientPaths']),
      unknownPaths: strings(map['unknownPaths']),
      issues: strings(map['issues']),
      updatedAt: asText(map['updatedAt']) ?? '',
    );
  }
}

/// Fail-closed risk index kept when bounded history trimming drops a task
/// summary. It preserves incomplete/unknown/transient/change paths and
/// issues for that task/worktree/agent at that recovery epoch so trimming
/// can never make an incomplete task look clean.
class ExecutionRiskIndex {
  ExecutionRiskIndex({
    required this.taskId,
    required this.worktreeRoot,
    required this.agentId,
    this.agentType,
    this.epoch = 0,
    this.maxSeq = 0,
    this.operations = 0,
    this.incomplete = false,
    this.overflow = false,
    List<String> changedPaths = const [],
    List<String> transientPaths = const [],
    List<String> unknownPaths = const [],
    List<String> issues = const [],
    this.updatedAt = '',
  }) : changedPaths = changedPaths.toList(),
       transientPaths = transientPaths.toList(),
       unknownPaths = unknownPaths.toList(),
       issues = issues.toList();

  final String taskId;
  final String worktreeRoot;
  final String agentId;
  final String? agentType;
  int epoch;
  int maxSeq;
  int operations;
  bool incomplete;
  bool overflow;
  final List<String> changedPaths;
  final List<String> transientPaths;
  final List<String> unknownPaths;
  final List<String> issues;
  String updatedAt;

  String get key => '$taskId\u0000$worktreeRoot\u0000$agentId\u0000$epoch';

  void add({
    required int opCount,
    required int seq,
    required bool risky,
    required bool didOverflow,
    required Iterable<String> changed,
    required Iterable<String> transient,
    required Iterable<String> unknown,
    required Iterable<String> newIssues,
  }) {
    operations += opCount;
    if (seq > maxSeq) maxSeq = seq;
    if (risky) incomplete = true;
    if (didOverflow) overflow = true;
    void merge(List<String> into, Iterable<String> source) {
      for (final raw in source) {
        final path = p.normalize(raw);
        if (into.contains(path)) continue;
        if (into.length >= maxRiskPathEntries) {
          overflow = true;
          incomplete = true;
          if (issues.length < _maxOperationIssues &&
              !issues.contains('risk_index_path_limit_exceeded')) {
            issues.add('risk_index_path_limit_exceeded');
          }
          continue;
        }
        into.add(path);
      }
    }

    merge(changedPaths, changed);
    merge(transientPaths, transient);
    merge(unknownPaths, unknown);
    for (final issue in newIssues) {
      if (issues.length >= _maxOperationIssues) {
        incomplete = true;
        if (!issues.contains('risk_index_issue_limit_exceeded')) {
          issues.add('risk_index_issue_limit_exceeded');
        }
        break;
      }
      if (!issues.contains(issue)) issues.add(issue);
    }
  }

  void compactForStorage() {
    if (changedPaths.length > 8) {
      changedPaths.removeRange(8, changedPaths.length);
      overflow = true;
      incomplete = true;
      if (!issues.contains('risk_index_paths_truncated')) {
        issues.add('risk_index_paths_truncated');
      }
    }
    if (transientPaths.length > 8) {
      transientPaths.removeRange(8, transientPaths.length);
      overflow = true;
      incomplete = true;
      if (!issues.contains('risk_index_paths_truncated')) {
        issues.add('risk_index_paths_truncated');
      }
    }
    if (unknownPaths.length > 8) {
      unknownPaths.removeRange(8, unknownPaths.length);
      overflow = true;
      incomplete = true;
      if (!issues.contains('risk_index_paths_truncated')) {
        issues.add('risk_index_paths_truncated');
      }
    }
    if (issues.length > 8) {
      issues.removeRange(8, issues.length);
      incomplete = true;
      if (!issues.contains('risk_index_paths_truncated')) {
        issues.add('risk_index_paths_truncated');
      }
    }
  }

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    'worktreeRoot': worktreeRoot,
    'agentId': agentId,
    if (agentType != null) 'agentType': agentType,
    'epoch': epoch,
    'maxSeq': maxSeq,
    'operations': operations,
    'incomplete': incomplete,
    'overflow': overflow,
    'changedPaths': changedPaths,
    'transientPaths': transientPaths,
    'unknownPaths': unknownPaths,
    'issues': issues,
    'updatedAt': updatedAt,
  };

  static ExecutionRiskIndex? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final taskId = asText(map['taskId']);
    final root = asText(map['worktreeRoot']);
    final agentId = asText(map['agentId']);
    if (taskId == null || root == null || agentId == null) return null;
    List<String> strings(Object? value) => [
      for (final item in asList(value))
        if (item is String) item,
    ];
    return ExecutionRiskIndex(
      taskId: taskId,
      worktreeRoot: root,
      agentId: agentId,
      agentType: asText(map['agentType']),
      epoch: asInt(map['epoch']) ?? 0,
      maxSeq: asInt(map['maxSeq']) ?? 0,
      operations: asInt(map['operations']) ?? 0,
      incomplete: map['incomplete'] == true,
      overflow: map['overflow'] == true,
      changedPaths: strings(map['changedPaths']),
      transientPaths: strings(map['transientPaths']),
      unknownPaths: strings(map['unknownPaths']),
      issues: strings(map['issues']),
      updatedAt: asText(map['updatedAt']) ?? '',
    );
  }
}

class ExecutionRecovery {
  const ExecutionRecovery({
    required this.taskId,
    required this.worktreeRoot,
    required this.reason,
    required this.seq,
    required this.recoveredAt,
  });

  final String taskId;
  final String worktreeRoot;
  final String reason;
  final int seq;
  final String recoveredAt;

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    'worktreeRoot': worktreeRoot,
    'reason': reason,
    'seq': seq,
    'recoveredAt': recoveredAt,
  };

  static ExecutionRecovery? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final taskId = asText(map['taskId']);
    final root = asText(map['worktreeRoot']);
    final reason = asText(map['reason']);
    final seq = asInt(map['seq']);
    final at = asText(map['recoveredAt']);
    if (taskId == null || root == null || reason == null || seq == null || at == null) {
      return null;
    }
    return ExecutionRecovery(
      taskId: taskId,
      worktreeRoot: root,
      reason: reason,
      seq: seq,
      recoveredAt: at,
    );
  }
}

/// What execution tracking observed for one task (optionally one worktree).
class ExecutionChangeReport {
  const ExecutionChangeReport({
    required this.taskId,
    required this.operations,
    required this.changedPaths,
    required this.transientPaths,
    required this.unknownPaths,
    required this.incomplete,
    required this.issues,
    required this.pendingCount,
    this.summarizedOperations = 0,
  });

  final String taskId;
  final List<ExecutionOperation> operations;
  final List<String> changedPaths;
  final List<String> transientPaths;
  final List<String> unknownPaths;
  final bool incomplete;
  final List<String> issues;
  final int pendingCount;
  final int summarizedOperations;

  bool get hasObservations =>
      changedPaths.isNotEmpty ||
      transientPaths.isNotEmpty ||
      unknownPaths.isNotEmpty ||
      incomplete;

  ExecutionGateParameters get gateParameters => ExecutionGateParameters(
    transientWorktreePaths: transientPaths,
    unknownWorktreePaths: unknownPaths,
    executionTrackingIncomplete: incomplete,
    executionTrackingIssues: issues,
  );
}

class _WatchToken {
  _WatchToken({
    required this.id,
    required this.hub,
    required this.maxEvents,
    required this.maxPaths,
    required this.beforeFileRels,
    required this.beforeDirRels,
  });

  final String id;
  final _WorktreeWatchHub hub;
  final int maxEvents;
  final int maxPaths;
  final Set<String> beforeFileRels;
  final Set<String> beforeDirRels;

  final Set<String> paths = {};
  final Set<String> observedFileRels = {};
  final Set<String> observedDirRels = {};
  final Set<String> revokedDirRels = {};
  final List<String> issues = [];
  var events = 0;
  var complete = true;
  var draining = false;
  var stopped = false;

  void issue(String issue) {
    complete = false;
    if (issues.length < _maxOperationIssues && !issues.contains(issue)) {
      issues.add(issue);
    }
  }

  void recordPath(String rawPath) {
    final absolute = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(hub.root, rawPath),
    );
    if (!_withinOrSame(hub.root, absolute)) return;
    final rel = p.relative(absolute, from: hub.root).replaceAll(r'\', '/');
    if (rel.isEmpty || isSkippedWorktreeRelativePath(rel)) return;
    if (paths.contains(absolute)) return;
    if (paths.length >= maxPaths) {
      issue('watch_path_limit_exceeded');
      return;
    }
    paths.add(absolute);
  }
}

/// One bounded watcher per worktree root, shared by overlapping operations.
/// It skips generated dirs and nested `.claude/worktrees`, attaches watchers
/// to new directories recursively, records all observed transient paths,
/// drains queued events before stopping, and stops subscriptions when the
/// last operation ends.
class _WorktreeWatchHub {
  _WorktreeWatchHub(
    this.root, {
    required this.maxDirs,
    required this.drain,
  });

  final String root;
  final int maxDirs;
  final Duration drain;

  final Map<String, _WatchToken> _tokens = {};
  final Map<String, StreamSubscription<FileSystemEvent>> _subscriptions = {};
  final Set<String> _watchedDirs = {};
  final Set<String> _attachingDirs = {};
  final Set<String> _seenDirs = {};
  final Map<String, int> _dirGenerations = {};
  var _closed = false;
  var _limitIssued = false;

  bool get hasTokens => _tokens.isNotEmpty;

  void _allTokensIssue(String issue) {
    for (final token in _tokens.values) {
      token.issue(issue);
    }
  }

  Future<void> watchDirectory(String dirPath) async {
    if (_closed) return;
    final normalized = p.normalize(dirPath);
    if (_subscriptions.containsKey(normalized) ||
        _attachingDirs.contains(normalized)) {
      return;
    }
    final rel = p.relative(normalized, from: root).replaceAll(r'\', '/');
    if (rel.isNotEmpty && isSkippedWorktreeRelativePath(rel)) return;
    if (_subscriptions.length >= maxDirs) {
      if (!_limitIssued) {
        _limitIssued = true;
        _allTokensIssue('watch_dir_limit_exceeded');
      }
      return;
    }
    _attachingDirs.add(normalized);
    try {
      final stream = Directory(normalized).watch(recursive: false);
      final generation = (_dirGenerations[normalized] ?? 0) + 1;
      _dirGenerations[normalized] = generation;
      late StreamSubscription<FileSystemEvent> subscription;
      subscription = stream.listen(
        (event) {
          if (_closed) return;
          if (!identical(_subscriptions[normalized], subscription)) return;
          if (_dirGenerations[normalized] != generation) return;
          _onEvent(event);
        },
        onError: (Object _) {
          if (_dirGenerations[normalized] != generation) return;
          _allTokensIssue(
            'watch_stream_failed:${p.relative(normalized, from: root)}',
          );
        },
      );
      _subscriptions[normalized] = subscription;
      _watchedDirs.add(normalized);
      _seenDirs.add(rel);
    } on Object {
      _allTokensIssue(
        'watch_failed:${p.relative(normalized, from: root)}',
      );
    } finally {
      _attachingDirs.remove(normalized);
    }
  }

  /// Revokes a directory path's lifecycle state when it is deleted or moved
  /// away: cancels its watcher, bumps its generation and clears the
  /// per-token before/observed known-directory sets. Creating the same path
  /// again is then treated as a brand-new directory.
  void _revokeDirectoryPath(String absPath) {
    final normalized = p.normalize(absPath);
    final rel = p.relative(normalized, from: root).replaceAll(r'\', '/');
    final dirs = <String>[];
    for (final watched in _watchedDirs) {
      if (watched == normalized || p.isWithin(normalized, watched)) {
        dirs.add(watched);
      }
    }
    for (final dir in dirs) {
      final dirRel = p.relative(dir, from: root).replaceAll(r'\', '/');
      _dirGenerations[dir] = (_dirGenerations[dir] ?? 0) + 1;
      final subscription = _subscriptions.remove(dir);
      _watchedDirs.remove(dir);
      _seenDirs.remove(dirRel);
      _attachingDirs.remove(dir);
      if (subscription != null) unawaited(subscription.cancel());
    }
    _dirGenerations[normalized] = (_dirGenerations[normalized] ?? 0) + 1;
    _attachingDirs.remove(normalized);
    for (final token in _tokens.values) {
      token.beforeDirRels.removeWhere(
        (item) => item == rel || item.startsWith('$rel/'),
      );
      token.observedDirRels.removeWhere(
        (item) => item == rel || item.startsWith('$rel/'),
      );
    }
  }

  Future<void> _attachDirectoryTree(String dirPath) async {
    if (_closed) return;
    final normalized = p.normalize(dirPath);
    if (_watchedDirs.contains(normalized) ||
        _attachingDirs.contains(normalized)) {
      return;
    }
    if (!_withinOrSame(root, normalized)) return;
    final rel = p.relative(normalized, from: root).replaceAll(r'\', '/');
    if (rel.isNotEmpty && isSkippedWorktreeRelativePath(rel)) return;
    if (_subscriptions.length >= maxDirs) {
      if (!_limitIssued) {
        _limitIssued = true;
        _allTokensIssue('watch_dir_limit_exceeded');
      }
      return;
    }
    final dir = Directory(normalized);
    // Attach the directory watcher before the async listing so file events
    // occurring while the listing is in flight are still observed.
    await watchDirectory(normalized);
    List<FileSystemEntity> entries;
    try {
      entries = await dir.list(followLinks: false).toList();
    } on FileSystemException {
      final exists = await dir.exists();
      if (!exists) {
        _allTokensIssue('watch_directory_vanished:$rel');
      } else {
        _allTokensIssue('watch_directory_failed:$rel');
      }
      return;
    }
    for (final entity in entries) {
      final childRel = p
          .relative(entity.path, from: root)
          .replaceAll(r'\', '/');
      if (isSkippedWorktreeRelativePath(childRel)) continue;
      if (entity is Directory) {
        for (final token in [..._tokens.values]) {
          token.observedDirRels.add(childRel);
        }
        await _attachDirectoryTree(entity.path);
      } else if (entity is File || entity is Link) {
        final normalizedPath = p.normalize(entity.path);
        for (final token in [..._tokens.values]) {
          token.recordPath(normalizedPath);
        }
      }
    }
  }

  void _onEvent(FileSystemEvent event) {
    if (_closed) return;
    final bool? eventIsDirectory = switch (event) {
      FileSystemCreateEvent(:final isDirectory) => isDirectory,
      FileSystemModifyEvent(:final isDirectory) => isDirectory,
      FileSystemMoveEvent(:final isDirectory) => isDirectory,
      // FileSystemDeleteEvent always reports isDirectory=false in Dart even
      // for directories, so it carries no reliable type hint.
      _ => null,
    };
    final isCreateOrMove =
        event is FileSystemCreateEvent || event is FileSystemMoveEvent;
    final candidates = <({String path, bool? isDir, bool isSource})>[
      (path: event.path, isDir: eventIsDirectory, isSource: true),
      if (event is FileSystemMoveEvent && event.destination != null)
        (path: event.destination!, isDir: eventIsDirectory, isSource: false),
    ];
    for (final token in [..._tokens.values]) {
      token.events++;
      if (token.events > token.maxEvents) {
        token.issue('watch_event_limit_exceeded');
        continue;
      }
    }
    for (final candidate in candidates) {
      final raw = candidate.path;
      final hint = candidate.isDir;
      final absolute = p.normalize(
        p.isAbsolute(raw) ? raw : p.join(root, raw),
      );
      if (!_withinOrSame(root, absolute)) continue;
      final rel = p.relative(absolute, from: root).replaceAll(r'\', '/');
      if (rel.isEmpty || isSkippedWorktreeRelativePath(rel)) continue;
      final type = FileSystemEntity.typeSync(absolute, followLinks: false);
      final isDeleteOrMoveAway = candidate.isSource &&
          (event is FileSystemDeleteEvent || event is FileSystemMoveEvent);
      final tokens = [..._tokens.values];
      if (isDeleteOrMoveAway) {
        final existingTokens = tokens
            .where((token) => token.beforeDirRels.contains(rel))
            .toList();
        if (existingTokens.isNotEmpty) {
          // Event-order lifecycle revocation: a delete/move-away of a
          // directory that existed before the operation revokes its old
          // known state and watcher generation unconditionally, even if by
          // the time Dart processes the event a same-name recreated
          // directory already exists (typeSync == directory). Later create
          // / delete events for the path are therefore handled as a new
          // directory lifecycle.
          for (final token in tokens) {
            token.recordPath(absolute);
          }
          for (final token in existingTokens) {
            token.revokedDirRels.add(rel);
          }
          _revokeDirectoryPath(absolute);
          if (type == FileSystemEntityType.directory) {
            // Same-name recreation is already visible while the old
            // delete/move-away event is processed. The content written
            // between the old directory's deletion and the new watcher
            // becoming stable is an unobserved window; fail closed.
            for (final token in tokens) {
              token.observedDirRels.add(rel);
            }
            for (final token in existingTokens) {
              token.issue('watch_directory_recreated_gap:$rel');
            }
            unawaited(_attachDirectoryTree(absolute));
          }
          continue;
        }
      }
      for (final token in tokens) {
        token.recordPath(absolute);
        final wasExistingDir = token.beforeDirRels.contains(rel);
        final wasCreatedDir = token.observedDirRels.contains(rel);
        final createdNewDir = !wasExistingDir &&
            (wasCreatedDir || (isCreateOrMove && hint == true));
        if (hint == true && isCreateOrMove && !wasExistingDir) {
          token.observedDirRels.add(rel);
          if (token.revokedDirRels.contains(rel)) {
            // Same-name directory recreation after an existing directory
            // was deleted/moved away: the window before its watcher is
            // stable is unobserved and must fail closed even if the new
            // directory remains at the end of the operation.
            token.issue('watch_directory_recreated_gap:$rel');
          }
        }
        if (hint == false) token.observedFileRels.add(rel);
        if (isCreateOrMove && hint == true && !wasExistingDir) {
          // A recreated directory path starts a fresh lifecycle.
          token.revokedDirRels.remove(rel);
        }
        if (type == FileSystemEntityType.notFound) {
          if (createdNewDir) {
            // A directory created during this operation either vanished
            // before it could be watched/observed, or was removed after a
            // same-name recreation: its transient contents cannot be
            // vouched for. Fail closed.
            token.issue('watch_directory_vanished:$rel');
            _revokeDirectoryPath(absolute);
          } else if (wasExistingDir) {
            // Normal deletion/move of a directory that existed before this
            // operation: revoke its known/watched state so a same-name
            // recreation is treated as a new directory, but do not fail.
            token.revokedDirRels.add(rel);
            _revokeDirectoryPath(absolute);
          } else if (token.revokedDirRels.contains(rel) &&
              hint != false &&
              !token.observedFileRels.contains(rel)) {
            // Duplicate delete event for an already revoked existing dir.
          } else {
            final knownFile = hint == false ||
                token.observedFileRels.contains(rel) ||
                token.beforeFileRels.contains(rel);
            if (!knownFile) {
              final knownWatchedDir = _seenDirs.contains(rel) ||
                  _watchedDirs.contains(absolute);
              if (knownWatchedDir) {
                token.revokedDirRels.add(rel);
                _revokeDirectoryPath(absolute);
              } else {
                token.issue('watch_directory_vanished:$rel');
              }
            }
          }
        }
      }
      if (type == FileSystemEntityType.directory) {
        unawaited(_attachDirectoryTree(absolute));
      }
    }
  }

  _WatchToken register({
    required String tokenId,
    required List<String> directories,
    required Set<String> beforeFileRels,
    required Set<String> beforeDirRels,
    required int maxEvents,
    required int maxPaths,
  }) {
    final token = _WatchToken(
      id: tokenId,
      hub: this,
      maxEvents: maxEvents,
      maxPaths: maxPaths,
      beforeFileRels: beforeFileRels,
      beforeDirRels: beforeDirRels,
    );
    _tokens[tokenId] = token;
    return token;
  }

  /// Starts watching [directories] (from the before snapshot) bounded by
  /// [maxDirs]. Called after the token is registered.
  Future<void> startInitial(List<String> directories) async {
    final candidates = <String>[];
    if (directories.isEmpty) {
      candidates.add(root);
    } else {
      for (final directory in directories) {
        final normalized = p.normalize(directory);
        if (!_withinOrSame(root, normalized)) continue;
        final rel = p.relative(normalized, from: root).replaceAll(r'\', '/');
        if (rel.isNotEmpty && isSkippedWorktreeRelativePath(rel)) continue;
        candidates.add(normalized);
      }
    }
    for (final directory in candidates) {
      if (_closed) break;
      if (_subscriptions.length >= maxDirs) {
        if (!_limitIssued) {
          _limitIssued = true;
          _allTokensIssue('watch_dir_limit_exceeded');
        }
        break;
      }
      await watchDirectory(directory);
    }
  }

  Future<Set<String>> stopToken(String tokenId) async {
    final token = _tokens[tokenId];
    if (token == null) return Set<String>.of(const {});
    token.draining = true;
    // Give queued inotify events (including fast create/delete races) a
    // bounded chance to drain while this token is still subscribed.
    if (drain > Duration.zero) {
      await Future<void>.delayed(drain);
    }
    token.draining = false;
    token.stopped = true;
    _tokens.remove(tokenId);
    if (_tokens.isEmpty) {
      await _cancelAll();
      _watchedDirs.clear();
      _limitIssued = false;
    }
    return Set<String>.of(token.paths);
  }

  /// Stops watching for one token after the per-operation watch duration cap
  /// is reached. The token stays inspectable and is marked incomplete with
  /// `watch_duration_exceeded` so missed events fail closed instead of being
  /// silently accepted as clean.
  void expireToken(String tokenId) {
    final token = _tokens.remove(tokenId);
    if (token == null) return;
    token
      ..stopped = true
      ..issue('watch_duration_exceeded');
    if (_tokens.isEmpty) unawaited(_cancelAll());
  }

  Future<void> _cancelAll() async {
    final subscriptions = [..._subscriptions.values];
    _subscriptions.clear();
    for (final subscription in subscriptions) {
      try {
        await subscription.cancel();
      } on Object {
        // Ignore cancellation errors.
      }
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final token in _tokens.values) {
      token.stopped = true;
    }
    _tokens.clear();
    await _cancelAll();
    _watchedDirs.clear();
    _seenDirs.clear();
    _dirGenerations.clear();
  }
}

/// Cross-session worktree lease registry: overlapping operations from
/// another tracker/session in the same worktree mark each other unknown.
class _LeaseOutcome {
  const _LeaseOutcome(this.overlaps, this.issue);

  final Set<String> overlaps;
  final String? issue;
}

String _leasePathForRoot(String root) {
  final digest = sha256.convert(utf8.encode(root)).toString().substring(0, 32);
  return p.join(
    Directory.systemTemp.path,
    'baocode-worktree-leases',
    '$digest.json',
  );
}

bool _pidAlive(int pid) {
  if (pid <= 0) return false;
  if (Platform.isLinux) return Directory('/proc/$pid').existsSync();
  return true;
}

T _withLeaseLock<T>(
  String root,
  T Function(Map<String, Object?> state) action,
  T Function() fallback, {
  required String issue,
}) {
  RandomAccessFile? raf;
  final path = _leasePathForRoot(root);
  try {
    final dir = File(path).parent;
    dir.createSync(recursive: true);
    raf = File('$path.lock').openSync(mode: FileMode.append);
    raf.lockSync(FileLock.exclusive);
    Map<String, Object?> state;
    try {
      final file = File(path);
      if (file.existsSync() && file.lengthSync() <= 256 * 1024) {
        final decoded = jsonDecode(file.readAsStringSync());
        state = decoded is Map
            ? decoded.cast<String, Object?>()
            : <String, Object?>{};
      } else {
        state = <String, Object?>{};
      }
      if (state['version'] != 1) state = {'version': 1, 'leases': {}};
    } on Object {
      state = {'version': 1, 'leases': {}};
    }
    final leasesRaw = state['leases'];
    final leases = leasesRaw is Map
        ? leasesRaw.map((key, value) => MapEntry('$key', value))
        : <String, Object?>{};
    leases.removeWhere((key, value) {
      if (value is! Map) return true;
      final pid = asInt(value['pid']) ?? 0;
      return !_pidAlive(pid);
    });
    state['leases'] = leases;
    final result = action(state);
    final tmp = File('$path.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}');
    tmp.writeAsStringSync(jsonEncode(state), flush: true);
    try {
      tmp.renameSync(path);
    } on FileSystemException {
      if (File(path).existsSync()) File(path).deleteSync();
      tmp.renameSync(path);
    }
    return result;
  } on Object {
    return fallback();
  } finally {
    try {
      raf?.unlockSync();
      raf?.closeSync();
    } on Object {
      // Ignore.
    }
  }
}

_LeaseOutcome _acquireLease(String root, String opId) {
  var overlaps = <String>{};
  var issue = false;
  _withLeaseLock<void>(root, (state) {
    final leases = (state['leases'] as Map).cast<String, Object?>();
    final active = leases.keys.where((id) => id != opId).toList();
    overlaps = active.toSet();
    for (final otherId in active) {
      final entry = leases[otherId];
      if (entry is! Map) continue;
      final existing = {
        for (final id in asList(entry['overlaps']))
          if (id is String) id,
      }..add(opId);
      leases[otherId] = {...entry.cast<String, Object?>(), 'overlaps': existing.toList()};
    }
    leases[opId] = {
      'pid': pid,
      'root': root,
      'startedAt': _now(),
      'overlaps': overlaps.toList(),
    };
  }, () {
    issue = true;
  }, issue: 'worktree_lease_failed');
  return _LeaseOutcome(overlaps, issue ? 'worktree_lease_failed' : null);
}

_LeaseOutcome _releaseLease(String root, String opId) {
  var overlaps = <String>{};
  var lost = false;
  final outcome = _withLeaseLock<bool>(root, (state) {
    final leases = (state['leases'] as Map).cast<String, Object?>();
    final own = leases.remove(opId);
    if (own is! Map) {
      lost = true;
      return false;
    }
    overlaps = {
      for (final id in asList(own['overlaps']))
        if (id is String) id,
    };
    return true;
  }, () {
    lost = true;
    return false;
  }, issue: 'worktree_lease_failed');
  if (!outcome || lost) {
    return _LeaseOutcome(overlaps, 'worktree_lease_lost');
  }
  return _LeaseOutcome(overlaps, null);
}

class _BashScope {
  const _BashScope({
    required this.readOnly,
    required this.opaque,
    required this.targets,
  });

  final bool readOnly;
  final bool opaque;
  final List<String> targets;

  bool allows(String path) {
    if (opaque) return true;
    if (readOnly) return false;
    for (final target in targets) {
      if (p.equals(target, path) ||
          p.isWithin(target, path) ||
          p.isWithin(path, target)) {
        return true;
      }
    }
    return false;
  }
}

class ExecutionOperationHandle {
  ExecutionOperationHandle._(
    this._tracker,
    this.operation,
    this._before,
    this._token,
    this._overlapped,
    this._driftUnknown,
    this._bashScope,
    this._exactDeclaredScope,
    this._observedScope,
  );

  final ExecutionChangeTracker _tracker;
  final ExecutionOperation operation;
  final WorktreeFileSnapshot _before;
  final _WatchToken _token;
  final Set<String> _overlapped;
  final Set<String> _driftUnknown;
  final _BashScope? _bashScope;
  final bool _exactDeclaredScope;
  final bool _observedScope;
  var _finished = false;

  /// Marks that the host actually started running the tool. Direct tracker
  /// use that never invokes a tool leaves this false, so filesystem changes
  /// during its window are treated as external/unknown.
  void markToolStarted() {
    operation.toolStarted = true;
  }

  Future<void> finish({
    bool isError = false,
    bool cancelled = false,
    Map<String, Object?>? result,
    String? error,
  }) async {
    if (_finished) return;
    _finished = true;
    final backgroundId = asText(asMap(result)['backgroundTaskId']);
    if (backgroundId != null) {
      final task = _tracker.session.tasks.tasks[backgroundId];
      if (task != null && task.status == TaskStatus.running) {
        await _tracker._holdPending(this, backgroundId, task);
        return;
      }
      if (task != null && task.status.done) {
        await _tracker._settle(
          this,
          status: _statusForTask(task),
          error: task.error ?? error,
        );
        return;
      }
    }
    await _tracker._settle(
      this,
      status: cancelled
          ? ExecutionOperationStatus.cancelled
          : isError
          ? ExecutionOperationStatus.failed
          : ExecutionOperationStatus.completed,
      error: error,
    );
  }

  static ExecutionOperationStatus _statusForTask(BackgroundTask task) =>
      switch (task.status) {
        TaskStatus.completed => ExecutionOperationStatus.completed,
        TaskStatus.failed => ExecutionOperationStatus.failed,
        TaskStatus.killed => ExecutionOperationStatus.cancelled,
        TaskStatus.running => ExecutionOperationStatus.pending,
      };
}

/// Per-session execution change tracker.
class ExecutionChangeTracker {
  ExecutionChangeTracker(
    AgentSession session, {
    int? snapshotMaxFiles,
    int? snapshotMaxTotalBytes,
    Duration? snapshotMaxDuration,
    int? watchMaxDirs,
    int? watchMaxEvents,
    int? watchMaxPaths,
    Duration? watchMaxDuration,
    Duration? watchDrain,
    this.injectSnapshotFault,
    this.onSnapshot,
    this.emitEvidenceRefs = true,
  }) : session = session,
       snapshotMaxFiles =
           snapshotMaxFiles ??
           _envInt(session.environment, 'BAOCODE_EXECUTION_SNAPSHOT_MAX_FILES') ??
           defaultExecutionSnapshotMaxFiles,
       snapshotMaxTotalBytes =
           snapshotMaxTotalBytes ??
           _envInt(
             session.environment,
             'BAOCODE_EXECUTION_SNAPSHOT_MAX_BYTES',
           ) ??
           defaultExecutionSnapshotMaxTotalBytes,
       snapshotMaxDuration =
           snapshotMaxDuration ??
           Duration(
             milliseconds:
                 _envInt(
                   session.environment,
                   'BAOCODE_EXECUTION_SNAPSHOT_MAX_MS',
                 ) ??
                 defaultExecutionSnapshotMaxDuration.inMilliseconds,
           ),
       watchMaxDirs =
           watchMaxDirs ??
           _envInt(session.environment, 'BAOCODE_EXECUTION_WATCH_MAX_DIRS') ??
           defaultExecutionWatchMaxDirs,
       watchMaxEvents =
           watchMaxEvents ??
           _envInt(
             session.environment,
             'BAOCODE_EXECUTION_WATCH_MAX_EVENTS',
           ) ??
           defaultExecutionWatchMaxEvents,
       watchMaxPaths =
           watchMaxPaths ??
           _envInt(session.environment, 'BAOCODE_EXECUTION_WATCH_MAX_PATHS') ??
           defaultExecutionWatchMaxPaths,
       watchMaxDuration =
           watchMaxDuration ??
           Duration(
             milliseconds:
                 _envInt(
                   session.environment,
                   'BAOCODE_EXECUTION_WATCH_MAX_DURATION_MS',
                 ) ??
                 defaultExecutionWatchMaxDuration.inMilliseconds,
           ),
       watchDrain =
           watchDrain ??
           Duration(
             milliseconds:
                 _envInt(
                   session.environment,
                   'BAOCODE_EXECUTION_WATCH_DRAIN_MS',
                 ) ??
                 defaultExecutionWatchDrain.inMilliseconds,
           ) {
    _load();
  }

  final AgentSession session;
  final int snapshotMaxFiles;
  final int snapshotMaxTotalBytes;
  final Duration snapshotMaxDuration;
  final int watchMaxDirs;
  final int watchMaxEvents;
  final int watchMaxPaths;
  final Duration watchMaxDuration;
  final Duration watchDrain;
  final WorktreeSnapshotFault? injectSnapshotFault;
  final void Function(String phase, String root)? onSnapshot;
  final bool emitEvidenceRefs;

  late final String file = p.join(
    session.paths.projectDir(session.cwd),
    '${session.sessionId}.execution-changes.json',
  );

  final List<ExecutionOperation> _operations = [];
  final Map<String, ExecutionTaskSummary> _summaries = {};
  final Map<String, ExecutionRiskIndex> _riskIndexes = {};
  final List<ExecutionRecovery> _recoveries = [];
  final List<Map<String, Object?>> _recoveryLog = [];
  final Map<String, String> _rootBaselines = {};
  final Map<String, String> _rootBaselineVersions = {};
  final Set<String> _legacyTruncatedTasks = {};
  final Map<String, Set<String>> _activeByRoot = {};
  final Map<String, Set<String>> _overlapsByOp = {};
  final Map<String, WorktreeFileSnapshot> _lastSettled = {};
  final Map<String, Set<String>> _driftUnknown = {};
  final Map<String, WorktreeSnapshotCache> _snapshotCaches = {};
  final Map<String, _WorktreeWatchHub> _watchHubs = {};
  final Map<String, Timer> _watchTimers = {};
  final Map<String, ExecutionOperationHandle> _pendingHandles = {};
  final Set<Future<void>> _settlementFutures = {};
  var _seq = 0;
  var _disposed = false;
  var _summariesDropped = false;
  bool degraded = false;
  final List<String> issues = [];

  bool get historyTruncated =>
      _summariesDropped || degraded || _legacyTruncatedTasks.isNotEmpty;

  int get operationCount => _operations.length;
  int get summaryCount => _summaries.length;
  int get riskIndexCount => _riskIndexes.length;

  List<ExecutionOperation> get operations => [for (final op in _operations) op];

  bool _rootMatches(String? root, String opRoot) =>
      root == null ||
      opRoot.isEmpty ||
      _withinOrSame(root, opRoot) ||
      _withinOrSame(opRoot, root);

  // --- Persistence ---------------------------------------------------------------

  void _load() {
    var migrated = false;
    var degradedNeedsTombstone = false;
    try {
      final f = File(file);
      if (!f.existsSync()) return;
      if (f.lengthSync() > maxExecutionChangeFileBytes) {
        degraded = true;
        issues.add('execution_changes_oversized');
        return;
      }
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is! Map) {
        degraded = true;
        issues.add('execution_changes_corrupt');
        return;
      }
      final version = asInt(decoded['version']);
      if (version != 1 && version != executionChangeSchemaVersion) {
        degraded = true;
        issues.add('execution_changes_version');
        return;
      }
      if (version == 1) migrated = true;
      final rawOps = decoded['ops'];
      if (rawOps is! List) {
        degraded = true;
        issues.add('execution_changes_corrupt');
        return;
      }
      _seq = asInt(decoded['nextSeq']) ?? 0;
      for (final raw in rawOps) {
        final op = ExecutionOperation.fromJson(raw);
        if (op == null) continue;
        _operations.add(op);
        if (op.seq > _seq) _seq = op.seq;
      }
      // Legacy v1 sidecars predate seq ordering: assign non-zero seq values
      // (after any already-numbered ops) so reportFor never filters them out.
      var maxExisting = _seq;
      for (var i = 0; i < _operations.length; i++) {
        final op = _operations[i];
        if (op.seq <= 0) {
          final next = ++maxExisting;
          // ExecutionOperation.seq is final; rebuild via JSON round-trip.
          final map = op.toJson()..['seq'] = next;
          final migratedOp = ExecutionOperation.fromJson(map);
          if (migratedOp != null) _operations[i] = migratedOp;
          migrated = true;
        }
      }
      _seq = maxExisting;
      final rawSummaries = decoded['summaries'];
      if (rawSummaries is List) {
        for (final raw in rawSummaries) {
          final summary = ExecutionTaskSummary.fromJson(raw);
          if (summary != null) _summaries[summary.key] = summary;
        }
      }
      final rawRisks = decoded['riskIndexes'];
      if (rawRisks is List) {
        for (final raw in rawRisks) {
          final risk = ExecutionRiskIndex.fromJson(raw);
          if (risk != null) _riskIndexes[risk.key] = risk;
        }
      }
      final rawBaselines = decoded['rootBaselines'];
      if (rawBaselines is Map) {
        for (final entry in rawBaselines.entries) {
          if (entry.key is String && entry.value is String) {
            _rootBaselines['${entry.key}'] = '${entry.value}';
          }
        }
      }
      final rawBaselineVersions = decoded['rootBaselineVersions'];
      if (rawBaselineVersions is Map) {
        for (final entry in rawBaselineVersions.entries) {
          if (entry.key is String && entry.value is String) {
            _rootBaselineVersions['${entry.key}'] = '${entry.value}';
          }
        }
      }
      final rawRecoveries = decoded['recoveries'];
      if (rawRecoveries is List) {
        for (final raw in rawRecoveries) {
          final recovery = ExecutionRecovery.fromJson(raw);
          if (recovery != null) _recoveries.add(recovery);
        }
      }
      final rawRecoveryLog = decoded['recoveryLog'];
      if (rawRecoveryLog is List) {
        for (final raw in rawRecoveryLog) {
          if (raw is Map) {
            _recoveryLog.add({
              for (final entry in raw.entries) '${entry.key}': entry.value,
            });
          }
        }
      }
      if (decoded['degraded'] == true) {
        degraded = true;
        for (final issue in asList(decoded['issues'])) {
          if (issue is String && !issues.contains(issue)) issues.add(issue);
        }
      }
      final rawLegacyTasks = decoded['legacyHistoryTruncatedTasks'];
      if (rawLegacyTasks is List) {
        for (final id in rawLegacyTasks) {
          if (id is String && id.isNotEmpty) _legacyTruncatedTasks.add(id);
        }
      }
      if ((decoded['legacyHistoryTruncated'] == true ||
              (version == 1 && decoded['historyTruncated'] == true)) &&
          _legacyTruncatedTasks.isEmpty) {
        for (final op in _operations) {
          _legacyTruncatedTasks.add(op.taskId);
        }
        for (final summary in _summaries.values) {
          _legacyTruncatedTasks.add(summary.taskId);
        }
        for (final risk in _riskIndexes.values) {
          _legacyTruncatedTasks.add(risk.taskId);
        }
        migrated = true;
      }
      if (_riskIndexes.length > maxExecutionRiskIndexes && !degraded) {
        degraded = true;
        issues.add('execution_risk_index_limit');
        degradedNeedsTombstone = true;
      }
    } on FormatException {
      degraded = true;
      issues.add('execution_changes_corrupt');
    } on Object {
      degraded = true;
      issues.add('execution_changes_unreadable');
    }
    var recovered = false;
    final now = _now();
    for (var i = 0; i < _operations.length; i++) {
      final op = _operations[i];
      if (op.seq <= 0) {
        final map = op.toJson()..['seq'] = ++_seq;
        final migratedOp = ExecutionOperation.fromJson(map);
        if (migratedOp != null) {
          _operations[i] = migratedOp;
          migrated = true;
        }
      }
    }
    for (final op in _operations) {
      if (op.status != ExecutionOperationStatus.pending) continue;
      op
        ..status = ExecutionOperationStatus.interrupted
        ..complete = false
        ..endedAt = now
        ..issues = _boundedIssues([
          ...op.issues,
          'process_restart_before_settlement',
        ]);
      recovered = true;
      _releaseLease(op.worktreeRoot, op.id);
      _emitEvidence(op);
    }
    if (recovered || migrated) {
      _persist();
    } else if (degradedNeedsTombstone) {
      _persistDegradedTombstone();
    }
  }

  /// Recovery epoch of an operation: latest recovery strictly before the
  /// operation's sequence (0 when none). Operations already present when a
  /// recovery is recorded keep their earlier epoch even if they are folded
  /// into a summary later, so recovered tasks cannot reappear dirty.
  int _epochForOperation(ExecutionOperation op) {
    var epoch = 0;
    for (final recovery in _recoveries) {
      if (recovery.taskId != op.taskId) continue;
      if (!_rootMatches(recovery.worktreeRoot, op.worktreeRoot)) continue;
      if (recovery.seq < op.seq && recovery.seq > epoch) {
        epoch = recovery.seq;
      }
    }
    return epoch;
  }

  String _summaryKey(
    String taskId,
    String root,
    String agentId, [
    int epoch = 0,
  ]) => '$taskId\u0000$root\u0000$agentId\u0000$epoch';

  void _foldOperation(ExecutionOperation op) {
    if (!op.settled) return;
    final epoch = _epochForOperation(op);
    final key = _summaryKey(op.taskId, op.worktreeRoot, op.agentId, epoch);
    final summary = _summaries.putIfAbsent(
      key,
      () => ExecutionTaskSummary(
        taskId: op.taskId,
        worktreeRoot: op.worktreeRoot,
        agentId: op.agentId,
        agentType: op.agentType,
        epoch: epoch,
      ),
    );
    summary.operations++;
    summary.maxSeq = op.seq > summary.maxSeq ? op.seq : summary.maxSeq;
    summary.updatedAt = op.endedAt ?? _now();
    switch (op.status) {
      case ExecutionOperationStatus.completed:
        summary.completed++;
      case ExecutionOperationStatus.failed:
        summary.failed++;
      case ExecutionOperationStatus.cancelled:
        summary.cancelled++;
      case ExecutionOperationStatus.interrupted:
        summary.interrupted++;
      case ExecutionOperationStatus.pending:
        break;
    }
    final incompleteOp =
        !op.complete ||
        op.status == ExecutionOperationStatus.interrupted ||
        op.unknownPaths.isNotEmpty;
    if (incompleteOp) summary.incomplete++;
    summary.unknownCount += op.unknownPaths.length;
    summary.add(
      op.changedPaths,
      op.transientPaths,
      op.unknownPaths,
      op.issues,
    );
  }

  void _foldSummaryIntoRisk(ExecutionTaskSummary summary) {
    final key = _summaryKey(
      summary.taskId,
      summary.worktreeRoot,
      summary.agentId,
      summary.epoch,
    );
    final risk = _riskIndexes.putIfAbsent(
      key,
      () => ExecutionRiskIndex(
        taskId: summary.taskId,
        worktreeRoot: summary.worktreeRoot,
        agentId: summary.agentId,
        agentType: summary.agentType,
        epoch: summary.epoch,
      ),
    );
    risk.add(
      opCount: summary.operations,
      seq: summary.maxSeq,
      risky: summary.incomplete > 0 || summary.overflow,
      didOverflow: summary.overflow,
      changed: summary.changedPaths,
      transient: summary.transientPaths,
      unknown: summary.unknownPaths,
      newIssues: summary.issues,
    );
    risk.updatedAt = summary.updatedAt;
  }

  bool _dropOldestSummary() {
    if (_summaries.isEmpty) return false;
    final oldest = _summaries.values.toList()
      ..sort((a, b) {
        final bySeq = a.maxSeq.compareTo(b.maxSeq);
        return bySeq != 0 ? bySeq : a.epoch.compareTo(b.epoch);
      });
    final victim = oldest.first;
    _foldSummaryIntoRisk(victim);
    _summaries.remove(victim.key);
    _summariesDropped = true;
    return true;
  }

  void _persist() {
    try {
      Map<String, Object?> payload() => {
        'version': executionChangeSchemaVersion,
        'sessionId': session.sessionId,
        'updatedAt': _now(),
        'nextSeq': _seq,
        'degraded': degraded,
        'issues': issues.take(_maxOperationIssues).toList(),
        'legacyHistoryTruncatedTasks': _legacyTruncatedTasks.toList()..sort(),
        'ops': [for (final op in _operations) op.toJson()],
        'summaries': [for (final s in _summaries.values) s.toJson()],
        'riskIndexes': [for (final r in _riskIndexes.values) r.toJson()],
        'rootBaselines': _rootBaselines,
        'rootBaselineVersions': _rootBaselineVersions,
        'recoveries': [for (final r in _recoveries) r.toJson()],
        'recoveryLog': _recoveryLog.take(64).toList(),
      };

      bool foldOne() {
        final index = _operations.indexWhere((op) => op.settled);
        if (index < 0) return false;
        _foldOperation(_operations.removeAt(index));
        return true;
      }

      while (_operations.length > maxExecutionChangeOperations) {
        if (!foldOne()) break;
      }
      while (_summaries.length > maxExecutionChangeSummaries) {
        if (!_dropOldestSummary()) break;
      }
      if (_riskIndexes.length > maxExecutionRiskIndexes) {
        degraded = true;
        if (!issues.contains('execution_risk_index_limit')) {
          issues.add('execution_risk_index_limit');
        }
        _persistDegradedTombstone();
        return;
      }
      var text = jsonEncode(payload());
      while (utf8.encode(text).length > maxExecutionChangeFileBytes) {
        if (foldOne()) {
          while (_summaries.length > maxExecutionChangeSummaries) {
            if (!_dropOldestSummary()) break;
          }
          while (_riskIndexes.length > maxExecutionRiskIndexes) {
            degraded = true;
            if (!issues.contains('execution_risk_index_limit')) {
              issues.add('execution_risk_index_limit');
            }
            break;
          }
          if (degraded) {
            _persistDegradedTombstone();
            return;
          }
          text = jsonEncode(payload());
          continue;
        }
        if (_dropOldestSummary()) {
          text = jsonEncode(payload());
          continue;
        }
        var compacted = false;
        for (final risk in _riskIndexes.values) {
          final before = jsonEncode(risk.toJson());
          risk.compactForStorage();
          if (jsonEncode(risk.toJson()) != before) compacted = true;
        }
        if (compacted) {
          if (_riskIndexes.length > maxExecutionRiskIndexes) {
            degraded = true;
            if (!issues.contains('execution_risk_index_limit')) {
              issues.add('execution_risk_index_limit');
            }
            _persistDegradedTombstone();
            return;
          }
          text = jsonEncode(payload());
          continue;
        }
        break;
      }
      if (utf8.encode(text).length > maxExecutionChangeFileBytes) {
        degraded = true;
        if (!issues.contains('execution_changes_too_large')) {
          issues.add('execution_changes_too_large');
        }
        _persistDegradedTombstone();
        return;
      }
      _writeAtomicText(text);
    } on Object {
      degraded = true;
      if (!issues.contains('execution_changes_persist_failed')) {
        issues.add('execution_changes_persist_failed');
      }
      _persistDegradedTombstone();
    }
  }

  void _writeAtomicText(String text) {
    final target = File(file);
    target.parent.createSync(recursive: true);
    final tmp = File(
      '${target.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}',
    );
    tmp.writeAsStringSync(text, flush: true);
    try {
      tmp.renameSync(target.path);
    } on FileSystemException {
      if (target.existsSync()) target.deleteSync();
      tmp.renameSync(target.path);
    }
  }

  /// Persist a minimal fail-closed tombstone when full state cannot be kept
  /// within bounds. This prevents a restart from loading an older clean
  /// sidecar and washing away the degraded/risk state.
  void _persistDegradedTombstone() {
    try {
      final tombstone = <String, Object?>{
        'version': executionChangeSchemaVersion,
        'sessionId': session.sessionId,
        'updatedAt': _now(),
        'nextSeq': _seq,
        'degraded': true,
        'issues': issues.take(_maxOperationIssues).toList(),
        'legacyHistoryTruncatedTasks':
            _legacyTruncatedTasks.toList()..sort(),
        'ops': <Object?>[],
        'summaries': <Object?>[],
        'riskIndexes': <Object?>[],
        'rootBaselines': <String, String>{},
        'rootBaselineVersions': <String, String>{},
        'recoveries': <Object?>[],
        'recoveryLog': _recoveryLog.take(64).toList(),
      };
      _writeAtomicText(jsonEncode(tombstone));
    } on Object {
      // Best effort; in-process degraded state remains fail closed.
    }
  }

  // --- Evidence observations (AC1/AC2 contract) ----------------------------------

  String _relativePath(String root, String path) =>
      p.relative(path, from: root).replaceAll(r'\', '/');

  Map<String, Object?> _observationFacts(
    ExecutionOperation op,
    DeliveryTask task,
  ) {
    List<String> relativeList(Iterable<String> paths) => [
      for (final path in paths) _relativePath(op.worktreeRoot, path),
    ];
    final taskRoot = _normRoot(task.worktree.root);
    final nested = !p.equals(_normRoot(op.worktreeRoot), taskRoot);
    return {
      'tool': op.toolName,
      'toolUseId': op.toolUseId,
      'agentId': op.agentId,
      if (op.agentType != null) 'agentType': op.agentType,
      'status': op.status.name,
      'complete': op.complete,
      'toolStarted': op.toolStarted,
      'changed': relativeList(op.changedPaths),
      'transient': relativeList(op.transientPaths),
      'unknown': relativeList(op.unknownPaths),
      if (op.declaredPaths.isNotEmpty)
        'declared': relativeList(op.declaredPaths),
      if (op.backgroundTaskId != null) 'backgroundTaskId': op.backgroundTaskId,
      if (op.retryOf != null) 'retryOf': op.retryOf,
      if (op.issues.isNotEmpty) 'issues': op.issues.take(8).toList(),
      if (op.error != null) 'error': op.error.toString().split('\n').first,
      'seq': op.seq,
      if (nested) ...{
        'nestedWorktree': true,
        'parentWorktreeVersion': task.worktree.version,
        'parentBaselineDigest': task.baseline.manifestDigest ?? '',
      },
    };
  }

  void _emitEvidence(ExecutionOperation op) {
    if (!emitEvidenceRefs) return;
    try {
      final store = DeliveryTaskStore.forSession(session);
      final task = store.task(op.taskId);
      if (task == null || task.isTerminal) return;
      final refId = 'obs_${op.id}';
      if (task.evidenceRefs.any((ref) => ref.id == refId)) return;
      if (task.evidenceRefs.length >= maxExecutionEvidenceRefs) {
        final taskOps = _operations
            .where(
              (o) =>
                  o.taskId == op.taskId &&
                  o.status != ExecutionOperationStatus.pending,
            )
            .toList()
          ..sort((a, b) => a.seq.compareTo(b.seq));
        final taskSummaries = _summaries.values
            .where((s) => s.taskId == op.taskId)
            .toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        final taskRisks = _riskIndexes.values
            .where((r) => r.taskId == op.taskId)
            .toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        final state = canonicalExecutionJson({
          'ops': [
            for (final o in taskOps)
              {
                'id': o.id,
                'seq': o.seq,
                'status': o.status.name,
                'complete': o.complete,
                'changed': o.changedPaths,
                'transient': o.transientPaths,
                'unknown': o.unknownPaths,
                'issues': o.issues,
              },
          ],
          'summaries': [for (final s in taskSummaries) s.toJson()],
          'risks': [for (final r in taskRisks) r.toJson()],
        });
        final digest = sha256.convert(utf8.encode(state)).toString();
        final overflowId =
            'obs_overflow_${op.taskId}_${digest.substring(0, 12)}';
        if (task.evidenceRefs.any((ref) => ref.id == overflowId)) return;
        if (task.evidenceRefs.length >= maxDeliveryEvidenceRefs) return;
        final summarizedOperations = taskSummaries.fold<int>(
          0,
          (sum, s) => sum + s.operations,
        );
        final overflow = ExecutionObservation.create(
          id: overflowId,
          kind: executionObservationOverflowKind,
          taskId: op.taskId,
          worktreeRoot: op.worktreeRoot,
          worktreeVersion: op.worktreeVersion,
          baselineDigest: op.baselineDigest,
          sourceId: 'seq_$_seq',
          facts: {
            'omitted': true,
            'taskId': op.taskId,
            'digest': digest,
            'operations': taskOps.length,
            'summaries': taskSummaries.length,
            'summarizedOperations': summarizedOperations,
            'riskIndexes': taskRisks.length,
          },
        );
        _addRefs(store, op.taskId, [overflow.toDeliveryRef()]);
        return;
      }
      final observation = ExecutionObservation.create(
        id: refId,
        kind: executionObservationKind,
        taskId: op.taskId,
        worktreeRoot: op.worktreeRoot,
        worktreeVersion: op.worktreeVersion,
        baselineDigest: op.baselineDigest,
        sourceId: op.id,
        facts: _observationFacts(op, task),
        recordedAt: DateTime.now().toUtc(),
      );
      _addRefs(store, op.taskId, [observation.toDeliveryRef()]);
    } on Object {
      if (!issues.contains('execution_evidence_emit_failed')) {
        issues.add('execution_evidence_emit_failed');
      }
    }
  }

  void _addRefs(
    DeliveryTaskStore store,
    String taskId,
    List<DeliveryEvidenceRef> refs,
  ) {
    try {
      store.addEvidenceRefs(
        taskId: taskId,
        refs: refs,
        actor: DeliveryActor.system,
      );
    } on DeliveryTaskError {
      // Task became terminal or the store is write-blocked: no trusted
      // evidence is invented. The observation stays in the local journal.
    }
  }

  // --- Start / settle ------------------------------------------------------------

  DeliveryTask? _activeTask() {
    try {
      if (!File(DeliveryTaskStore.fileForSession(session)).existsSync()) {
        return null;
      }
      return DeliveryTaskStore.forSession(session).activeTask;
    } on Object {
      return null;
    }
  }

  String _resolveRoot(String cwd, DeliveryTask task) {
    final normalizedCwd = _normRoot(cwd);
    final taskRoot = _normRoot(task.worktree.root);
    final resolved = DeliveryWorktree.resolve(cwd);
    final resolvedRoot = _normRoot(resolved.root);
    if (resolved.version != 'nogit') {
      // A nested git worktree (for example `.claude/worktrees/agent-x`)
      // resolves to its own root and must not bind to the parent worktree.
      return resolvedRoot;
    }
    if (_withinOrSame(taskRoot, normalizedCwd)) return taskRoot;
    return resolvedRoot;
  }

  List<String> _declaredPaths(
    String toolName,
    Map<String, Object?> input,
    String root,
    String cwd,
  ) {
    final paths = <String>[];
    final base = _normRoot(cwd);
    if (toolName == 'Edit' ||
        toolName == 'Write' ||
        toolName == 'NotebookEdit') {
      final raw = asText(input['file_path'] ?? input['notebook_path']);
      if (raw != null && raw.trim().isNotEmpty) {
        // Relative tool paths resolve against the calling agent's cwd
        // (which is the isolated worktree for a worktree subagent).
        final abs = p.isAbsolute(raw) ? raw : p.join(base, raw);
        paths.add(p.normalize(abs));
      }
    } else if (toolName == 'Bash') {
      final command = asText(input['command']) ?? '';
      paths.addAll(bashCommandWriteTargets(command, root: base));
    } else {
      // MCP/custom tools: trust only explicit path-like input arguments as
      // a declared scope hint; unmentioned changes are external/unknown.
      for (final key in const [
        'file_path',
        'path',
        'notebook_path',
        'file',
        'filename',
        'target',
        'destination',
        'output',
      ]) {
        final raw = asText(input[key]);
        if (raw == null || raw.trim().isEmpty) continue;
        if (raw.contains('\n')) continue;
        final abs = p.isAbsolute(raw) ? raw : p.join(base, raw);
        paths.add(p.normalize(abs));
      }
    }
    return _boundedPaths(paths);
  }

  _BashScope? _bashScope(
    String root,
    Map<String, Object?> input,
    String cwd,
  ) {
    final command = asText(input['command']) ?? '';
    final base = _normRoot(cwd);
    final targets = bashCommandWriteTargets(command, root: base);
    final opaqueWrite = bashHasOpaqueWrite(command);
    final provablyReadOnly = bashCommandProvablyReadOnly(command);
    final opaque = opaqueWrite || (!provablyReadOnly && targets.isEmpty);
    final readOnly = provablyReadOnly && !opaqueWrite && targets.isEmpty;
    return _BashScope(
      readOnly: readOnly,
      opaque: opaque,
      targets: _boundedPaths(targets),
    );
  }

  Future<ExecutionOperationHandle?> beginOperation({
    required String toolName,
    required bool isReadOnly,
    required Map<String, Object?> input,
    required String cwd,
    required String? agentId,
    required String? agentType,
    required String? parentToolUseId,
    required String toolUseId,
    required CancelToken cancel,
  }) async {
    if (_disposed) return null;
    if (degraded) return null;
    if (isReadOnly) return null;
    if (!isTrackedExecutionTool(toolName)) return null;
    final task = _activeTask();
    if (task == null) return null;
    final taskRoot = _normRoot(task.worktree.root);
    final root = _resolveRoot(cwd, task);
    final isNestedRoot = !p.equals(root, taskRoot);
    final worktreeVersion = isNestedRoot
        ? immutableWorktreeVersion(root)
        : task.worktree.version;
    final effectiveAgent = agentId ?? 'main';
    final op = ExecutionOperation(
      id: newDeliveryId('op'),
      seq: ++_seq,
      taskId: task.taskId,
      agentId: effectiveAgent,
      agentType: agentType,
      parentToolUseId: parentToolUseId,
      toolName: toolName,
      toolUseId: toolUseId,
      worktreeRoot: root,
      worktreeVersion: worktreeVersion,
      baselineDigest: isNestedRoot
          ? (_rootBaselines[root] ?? '')
          : (task.baseline.manifestDigest ?? ''),
      declaredPaths: _declaredPaths(toolName, input, root, cwd),
      startedAt: _now(),
      status: ExecutionOperationStatus.pending,
      complete: false,
    );
    for (final earlier in _operations.reversed) {
      if (earlier.taskId == task.taskId &&
          earlier.toolUseId == toolUseId &&
          earlier.id != op.id) {
        op.retryOf = earlier.id;
        break;
      }
    }
    final lease = _acquireLease(root, op.id);
    if (lease.issue != null) {
      op.issues = _boundedIssues([...op.issues, lease.issue!]);
    }
    final overlapping = <String>{
      ...?_activeByRoot[root],
      ...lease.overlaps,
    };
    _overlapsByOp[op.id] = overlapping;
    for (final otherId in overlapping) {
      _overlapsByOp.putIfAbsent(otherId, () => <String>{}).add(op.id);
      final other = _operations.where((o) => o.id == otherId).firstOrNull;
      if (other != null &&
          !other.issues.contains('concurrent_operation_overlap')) {
        other.issues = _boundedIssues([
          ...other.issues,
          'concurrent_operation_overlap',
        ]);
      }
    }
    _activeByRoot.putIfAbsent(root, () => <String>{}).add(op.id);
    onSnapshot?.call('before', root);
    cancel.check();
    final cache = _snapshotCaches.putIfAbsent(
      root,
      () =>
          WorktreeSnapshotCache(),
    );
    final before = await snapshotWorktreeFilesAsync(
      root,
      maxFiles: snapshotMaxFiles,
      maxTotalBytes: snapshotMaxTotalBytes,
      maxDuration: snapshotMaxDuration,
      cancel: cancel,
      injectFault: injectSnapshotFault,
      cache: cache,
    );
    try {
      cancel.check();
    } on Object {
      _activeByRoot[root]?.remove(op.id);
      _overlapsByOp.remove(op.id);
      _releaseLease(root, op.id);
      if (!before.complete) cache.clear();
      rethrow;
    }
    if (!before.complete) cache.clear();
    if (isNestedRoot) {
      final storedBaseline = _rootBaselines[root];
      final storedVersion = _rootBaselineVersions[root];
      if (storedBaseline == null ||
          storedBaseline.isEmpty ||
          storedVersion != worktreeVersion) {
        op.baselineDigest = manifestDigestFor(before.files);
        _rootBaselines[root] = op.baselineDigest;
        _rootBaselineVersions[root] = worktreeVersion;
      } else {
        op.baselineDigest = storedBaseline;
      }
    }
    final beforeFiles = {
      for (final key in before.files.keys) key,
    };
    final beforeDirs = {
      for (final directory in before.directories)
        _relativePath(root, directory),
    };
    final hub = _watchHubs.putIfAbsent(
      root,
      () => _WorktreeWatchHub(root, maxDirs: watchMaxDirs, drain: watchDrain),
    );
    final token = hub.register(
      tokenId: op.id,
      directories: before.directories,
      beforeFileRels: beforeFiles,
      beforeDirRels: beforeDirs,
      maxEvents: watchMaxEvents,
      maxPaths: watchMaxPaths,
    );
    await hub.startInitial(before.directories);
    try {
      cancel.check();
    } on Object {
      await hub.stopToken(op.id);
      if (!hub.hasTokens) {
        await hub.close();
        _watchHubs.remove(root);
      }
      _activeByRoot[root]?.remove(op.id);
      _overlapsByOp.remove(op.id);
      _releaseLease(root, op.id);
      rethrow;
    }
    final drifted = <String>{};
    final previous = _lastSettled[root];
    if (previous != null) {
      for (final path in changedWorktreePaths(root, previous, before)) {
        drifted.add(p.normalize(path));
      }
    }
    _operations.add(op);
    if (watchMaxDuration > Duration.zero) {
      _watchTimers[op.id] = Timer(watchMaxDuration, () {
        _watchTimers.remove(op.id);
        final watchHub = _watchHubs[root];
        if (watchHub == null) return;
        watchHub.expireToken(op.id);
        if (!watchHub.hasTokens) {
          unawaited(watchHub.close());
          if (_watchHubs[root] == watchHub) _watchHubs.remove(root);
        }
      });
    }
    _persist();
    return ExecutionOperationHandle._(
      this,
      op,
      before,
      token,
      overlapping,
      drifted,
      toolName == 'Bash' ? _bashScope(root, input, cwd) : null,
      const {'Edit', 'Write', 'NotebookEdit'}.contains(toolName) ||
          (toolName != 'Bash' && op.declaredPaths.isNotEmpty),
      toolName != 'Bash' &&
          !const {'Edit', 'Write', 'NotebookEdit'}.contains(toolName) &&
          op.declaredPaths.isEmpty,
    );
  }

  Future<void> _holdPending(
    ExecutionOperationHandle handle,
    String backgroundTaskId,
    BackgroundTask task,
  ) async {
    final op = handle.operation;
    op
      ..status = ExecutionOperationStatus.pending
      ..backgroundTaskId = backgroundTaskId;
    _pendingHandles[op.id] = handle;
    _persist();
    if (task.status.done) {
      _trackSettlement(_settleBackground(op.id, task));
      return;
    }
    task.onFinished.add(() {
      _trackSettlement(_settleBackground(op.id, task));
    });
  }

  void _trackSettlement(Future<void> settlement) {
    _settlementFutures.add(settlement);
    settlement.then(
      (_) => _settlementFutures.remove(settlement),
      onError: (_) => _settlementFutures.remove(settlement),
    );
  }

  Future<void> _settleBackground(String opId, BackgroundTask task) async {
    final handle = _pendingHandles.remove(opId);
    if (handle == null) return;
    final status = switch (task.status) {
      TaskStatus.completed => ExecutionOperationStatus.completed,
      TaskStatus.failed => ExecutionOperationStatus.failed,
      TaskStatus.killed => ExecutionOperationStatus.cancelled,
      TaskStatus.running => ExecutionOperationStatus.pending,
    };
    await _settle(
      handle,
      status: status,
      error: task.error,
      backgroundFinished: true,
    );
  }

  bool _allowedByScope(ExecutionOperationHandle handle, String path) {
    if (handle._bashScope case final scope?) return scope.allows(path);
    if (handle._exactDeclaredScope) {
      return handle.operation.declaredPaths.any(
        (declared) => p.equals(declared, path),
      );
    }
    if (handle._observedScope) return true;
    return false;
  }

  Future<void> _settle(
    ExecutionOperationHandle handle, {
    required ExecutionOperationStatus status,
    String? error,
    bool backgroundFinished = false,
  }) async {
    final op = handle.operation;
    if (op.settled && !backgroundFinished) return;
    _watchTimers.remove(op.id)?.cancel();
    final root = op.worktreeRoot;
    Set<String> watchedPaths;
    try {
      watchedPaths = await handle._token.hub.stopToken(op.id);
    } on Object {
      watchedPaths = {};
      op.issues = _boundedIssues([...op.issues, 'watch_stop_failed']);
    }
    final hub = handle._token.hub;
    if (!hub.hasTokens) {
      await hub.close();
      if (_watchHubs[root] == hub) _watchHubs.remove(root);
    }
    if (!handle._token.complete) {
      op.issues = _boundedIssues([...op.issues, ...handle._token.issues]);
    }
    onSnapshot?.call('after', root);
    WorktreeFileSnapshot? after;
    final cache = _snapshotCaches.putIfAbsent(
      root,
      () => WorktreeSnapshotCache(),
    );
    try {
      after = await snapshotWorktreeFilesAsync(
        root,
        maxFiles: snapshotMaxFiles,
        maxTotalBytes: snapshotMaxTotalBytes,
        maxDuration: snapshotMaxDuration,
        cancel: CancelToken(),
        injectFault: injectSnapshotFault,
        cache: cache,
      );
    } on Object catch (snapshotError) {
      op.issues = _boundedIssues([
        ...op.issues,
        'after_snapshot_failed:${snapshotError.runtimeType}',
      ]);
    }
    final before = handle._before;
    if (!before.complete) {
      op.issues = _boundedIssues([
        ...op.issues,
        ...before.issues.map((issue) => 'before_snapshot:$issue'),
      ]);
    }
    if (after != null && !after.complete) {
      cache.clear();
      op.issues = _boundedIssues([
        ...op.issues,
        ...after.issues.map((issue) => 'after_snapshot:$issue'),
      ]);
    }
    var complete =
        before.complete &&
        handle._token.complete &&
        (after != null && after.complete) &&
        op.issues.isEmpty;

    var changed = <String>{};
    if (after != null) {
      changed.addAll(
        changedWorktreePaths(root, before, after).map(p.normalize),
      );
    }
    var transient = <String>{
      for (final path in watchedPaths)
        if (!changed.contains(p.normalize(path))) p.normalize(path),
    };
    final lease = _releaseLease(root, op.id);
    final overlapping = <String>{
      ...handle._overlapped,
      ...?(_overlapsByOp[op.id]),
      ...?_activeByRoot[root]?.where((id) => id != op.id),
      ...lease.overlaps,
    };
    final unknown = <String>{...handle._driftUnknown};
    if (lease.issue != null) {
      op.issues = _boundedIssues([...op.issues, lease.issue!]);
    }
    if (handle._driftUnknown.isNotEmpty) {
      op.issues = _boundedIssues([
        ...op.issues,
        'change_outside_operation',
      ]);
    }

    // Scope and execution attribution: changes outside the tool's provable
    // scope, or changes when no tool execution was started, are unknown.
    if (overlapping.isNotEmpty) {
      op.issues = _boundedIssues([
        ...op.issues,
        'concurrent_operation_overlap',
      ]);
      unknown
        ..addAll(changed)
        ..addAll(transient);
      changed = <String>{};
      transient = <String>{};
    } else if (!op.toolStarted) {
      if (changed.isNotEmpty) {
        // No tool execution was marked for this operation, so real
        // persistent changes in its window are external/unknown.
        op.issues = _boundedIssues([...op.issues, 'tool_not_started']);
        unknown.addAll(changed);
        changed = <String>{};
      }
    } else if (handle._observedScope) {
      if (changed.isNotEmpty || transient.isNotEmpty) {
        // Without a declared path scope for this custom/MCP tool, changes in
        // its window cannot be distinguished from external concurrent
        // writes; record them conservatively as unknown/fail closed.
        unknown
          ..addAll(changed)
          ..addAll(transient);
        changed = <String>{};
        transient = <String>{};
        op.issues = _boundedIssues([
          ...op.issues,
          'observed_scope_unattributed',
        ]);
      }
    } else {
      final unexpected = <String>{};
      for (final path in changed.toList()) {
        if (!_allowedByScope(handle, path)) {
          changed.remove(path);
          unexpected.add(path);
        }
      }
      for (final path in transient.toList()) {
        if (!_allowedByScope(handle, path)) {
          final rel = _relativePath(root, path);
          final observedFile = handle._token.observedFileRels.contains(rel);
          final sameDirAsTarget = handle._bashScope?.targets.any(
                (target) => p.dirname(target) == p.dirname(path),
              ) ??
              false;
          if (observedFile && sameDirAsTarget) {
            // Known temp file created/moved/deleted inside a target's
            // directory (for example GNU sed -i temp files or atomic
            // write temp files) is a controlled transient observation.
            continue;
          }
          transient.remove(path);
          unexpected.add(path);
        }
      }
      if (unexpected.isNotEmpty) {
        unknown.addAll(unexpected);
        op.issues = _boundedIssues([
          ...op.issues,
          'unexpected_change_outside_tool_scope',
        ]);
      }
    }

    complete =
        complete &&
        overlapping.isEmpty &&
        unknown.isEmpty &&
        op.issues.isEmpty;
    op
      ..status = status
      ..error = error
      ..complete = complete
      ..endedAt = _now()
      ..changedPaths = _boundedPaths(changed)
      ..transientPaths = _boundedPaths(transient)
      ..unknownPaths = _boundedPaths(unknown)
      ..issues = _boundedIssues(op.issues);
    if (after != null && after.complete) {
      _lastSettled[root] = after;
      if (unknown.isEmpty && overlapping.isEmpty) _driftUnknown.remove(root);
    } else {
      _lastSettled.remove(root);
      if (complete && unknown.isEmpty) _driftUnknown.remove(root);
    }
    _activeByRoot[root]?.remove(op.id);
    if (_activeByRoot[root]?.isEmpty == true) _activeByRoot.remove(root);
    _pendingHandles.remove(op.id);
    _overlapsByOp.remove(op.id);
    _persist();
    _emitEvidence(op);
  }

  Future<void> flush() async {
    while (_settlementFutures.isNotEmpty) {
      final pending = [..._settlementFutures];
      try {
        await Future.wait(pending);
      } on Object {
        // Individual settlement errors are recorded on the operation.
      }
    }
  }

  Future<void> settleBackground(BackgroundTask task) async {
    final op = _operations
        .where(
          (o) =>
              o.backgroundTaskId == task.id &&
              o.status == ExecutionOperationStatus.pending,
        )
        .firstOrNull;
    if (op == null) return;
    await _settleBackground(op.id, task);
  }

  /// Explicit host recovery path for an incomplete task. Records a recovery
  /// marker (reason/time/seq) so the gate only consumes later observations;
  /// earlier operations stay in the journal/evidence history and are not
  /// deleted. A new task needs no recovery.
  Future<void> recoverIncomplete({
    required String taskId,
    required String worktreeRoot,
    required String reason,
  }) async {
    final cleaned = reason.trim();
    if (cleaned.isEmpty) {
      throw ArgumentError.value(reason, 'reason', 'must not be empty');
    }
    final root = _normRoot(worktreeRoot);
    _recoveries.add(
      ExecutionRecovery(
        taskId: taskId,
        worktreeRoot: root,
        reason: cleaned,
        seq: _seq,
        recoveredAt: _now(),
      ),
    );
    _recordRecoveryLog('recoverIncomplete', cleaned, taskId: taskId);
    _legacyTruncatedTasks.remove(taskId);
    _persist();
  }

  /// Explicitly acknowledge/clear a migrated legacy v1 history-truncation
  /// marker for [taskId] (other tasks stay unaffected; new tasks are never
  /// added to the legacy set). The reason is persisted in the recovery log.
  Future<void> recoverLegacyHistoryTruncated({
    required String taskId,
    required String reason,
  }) async {
    final cleaned = reason.trim();
    if (cleaned.isEmpty) {
      throw ArgumentError.value(reason, 'reason', 'must not be empty');
    }
    _legacyTruncatedTasks.remove(taskId);
    _recordRecoveryLog('recoverLegacyHistoryTruncated', cleaned, taskId: taskId);
    _persist();
  }

  /// Explicit host recovery for a degraded tracker (corrupt/oversized
  /// sidecar, risk-index overflow tombstone, failed persist). Clears the
  /// degraded flag/issues after recording the host's reason and the counts
  /// discarded so the recovery is auditable and never silent. With a
  /// [taskId] (and optional [worktreeRoot], empty wildcard), also records a
  /// recovery epoch that hides past incomplete observations of that task from
  /// the completion gate. Without a taskId, the degraded epoch's summaries
  /// and risk indexes are discarded while operations/history stay in the
  /// journal. Fail-closed remains the default until this explicit call.
  Future<void> recoverDegraded({
    required String reason,
    String? taskId,
    String? worktreeRoot,
  }) async {
    final cleaned = reason.trim();
    if (cleaned.isEmpty) {
      throw ArgumentError.value(reason, 'reason', 'must not be empty');
    }
    final details = <String, Object?>{
      'was_degraded': degraded,
      'issues': issues.take(_maxOperationIssues).toList(),
      'operations': _operations.length,
      'summaries': _summaries.length,
      'risk_indexes': _riskIndexes.length,
    };
    if (taskId != null) {
      final root = worktreeRoot == null ? '' : _normRoot(worktreeRoot);
      _recoveries.add(
        ExecutionRecovery(
          taskId: taskId,
          worktreeRoot: root,
          reason: cleaned,
          seq: _seq,
          recoveredAt: _now(),
        ),
      );
      _legacyTruncatedTasks.remove(taskId);
    } else {
      _legacyTruncatedTasks.clear();
    }
    // The degraded epoch's summaries/risk indexes are no longer
    // authoritative and may exceed their cap (the tombstone reason); drop
    // them while keeping the operations journal and recovery log.
    _riskIndexes.clear();
    _summaries.clear();
    degraded = false;
    issues.clear();
    _recordRecoveryLog(
      'recoverDegraded',
      cleaned,
      taskId: taskId,
      details: details,
    );
    _persist();
  }

  void _recordRecoveryLog(
    String kind,
    String reason, {
    String? taskId,
    Map<String, Object?>? details,
  }) {
    _recoveryLog.add({
      'kind': kind,
      'taskId': ?taskId,
      'reason': reason,
      'at': _now(),
      ...?details,
    });
    if (_recoveryLog.length > 64) {
      _recoveryLog.removeRange(0, _recoveryLog.length - 64);
    }
  }

  /// Cancels watchers, awaits in-flight settlements and closes subscriptions
  /// (called by engine close). Any still-pending operation is explicitly
  /// interrupted/incomplete, never silently completed.
  Future<void> dispose() async {
    if (_disposed) return;
    await flush();
    final pending = [
      for (final handle in _pendingHandles.values)
        if (handle.operation.status == ExecutionOperationStatus.pending) handle,
    ];
    for (final handle in pending) {
      final task = handle.operation.backgroundTaskId == null
          ? null
          : session.tasks.tasks[handle.operation.backgroundTaskId];
      await _settle(
        handle,
        status: task != null && task.status == TaskStatus.completed
            ? ExecutionOperationStatus.completed
            : task != null && task.status == TaskStatus.killed
            ? ExecutionOperationStatus.cancelled
            : ExecutionOperationStatus.interrupted,
        error: 'tracker_disposed',
        backgroundFinished: true,
      );
    }
    _disposed = true;
    for (final timer in _watchTimers.values) {
      timer.cancel();
    }
    _watchTimers.clear();
    for (final hub in [..._watchHubs.values]) {
      await hub.close();
    }
    _watchHubs.clear();
    _snapshotCaches.clear();
    _lastSettled.clear();
    await flush();
  }

  ExecutionChangeReport reportFor({
    required String taskId,
    String? worktreeRoot,
    String? agentId,
  }) {
    final root = worktreeRoot == null ? null : _normRoot(worktreeRoot);
    var recoverySeq = 0;
    for (final recovery in _recoveries) {
      if (recovery.taskId != taskId) continue;
      if (!_rootMatches(root, recovery.worktreeRoot)) continue;
      if (recovery.seq > recoverySeq) recoverySeq = recovery.seq;
    }
    final ops = <ExecutionOperation>[];
    final changed = <String>{};
    final transient = <String>{};
    final unknown = <String>{};
    final reportIssues = <String>[];
    var incomplete = degraded;
    var pendingCount = 0;
    var summarized = 0;
    if (degraded) reportIssues.addAll(issues);
    if (_legacyTruncatedTasks.contains(taskId)) {
      incomplete = true;
      reportIssues.add('legacy_history_truncated');
    }

    for (final risk in _riskIndexes.values) {
      if (risk.taskId != taskId) continue;
      if (!_rootMatches(root, risk.worktreeRoot)) continue;
      if (risk.epoch < recoverySeq || risk.maxSeq <= recoverySeq) continue;
      final ownAgent = agentId == null || risk.agentId == agentId;
      summarized += risk.operations;
      if (ownAgent) {
        changed.addAll(risk.changedPaths);
        transient.addAll(risk.transientPaths);
      }
      unknown.addAll(risk.unknownPaths);
      if (risk.incomplete ||
          risk.overflow ||
          risk.unknownPaths.isNotEmpty) {
        incomplete = true;
        reportIssues.addAll(
          risk.issues.isEmpty
              ? ['risk_index_incomplete:${risk.operations}']
              : risk.issues,
        );
      }
    }
    for (final summary in _summaries.values) {
      if (summary.taskId != taskId) continue;
      if (!_rootMatches(root, summary.worktreeRoot)) continue;
      if (summary.epoch < recoverySeq || summary.maxSeq <= recoverySeq) {
        continue;
      }
      final ownAgent = agentId == null || summary.agentId == agentId;
      summarized += summary.operations;
      if (ownAgent) {
        changed.addAll(summary.changedPaths);
        transient.addAll(summary.transientPaths);
      }
      unknown.addAll(summary.unknownPaths);
      if (summary.incomplete > 0 || summary.overflow) {
        incomplete = true;
        reportIssues.addAll(
          summary.issues.isEmpty
              ? ['summary_incomplete:${summary.operations}']
              : summary.issues,
        );
      }
    }
    for (final op in _operations) {
      if (op.taskId != taskId) continue;
      if (!_rootMatches(root, op.worktreeRoot)) continue;
      if (op.seq <= recoverySeq) continue;
      ops.add(op);
      if (op.status == ExecutionOperationStatus.pending) pendingCount++;
      final ownAgent = agentId == null || op.agentId == agentId;
      if (ownAgent) {
        changed.addAll(op.changedPaths);
        transient.addAll(op.transientPaths);
      }
      unknown.addAll(op.unknownPaths);
      if (!op.complete ||
          op.status == ExecutionOperationStatus.pending ||
          op.status == ExecutionOperationStatus.interrupted) {
        incomplete = true;
        reportIssues.addAll(
          op.issues.isEmpty
              ? ['${op.id}:${op.status.name}']
              : op.issues.map((issue) => '${op.id}:$issue'),
        );
      }
    }
    return ExecutionChangeReport(
      taskId: taskId,
      operations: ops,
      changedPaths: changed.toList()..sort(),
      transientPaths: transient.toList()..sort(),
      unknownPaths: unknown.toList()..sort(),
      incomplete: incomplete,
      issues: reportIssues.toSet().toList(),
      pendingCount: pendingCount,
      summarizedOperations: summarized,
    );
  }
}

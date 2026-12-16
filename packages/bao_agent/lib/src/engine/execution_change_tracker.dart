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

const executionChangeSchemaVersion = 1;
const maxExecutionChangeOperations = 120;
const maxExecutionChangeSummaries = 48;
const maxExecutionChangeFileBytes = 512 * 1024;
const maxExecutionEvidenceRefs = 180;
const maxSummaryPathEntries = 64;
const _maxOperationPathEntries = 200;
const _maxOperationIssues = 32;

const defaultExecutionSnapshotMaxFiles = 20000;
const defaultExecutionSnapshotMaxTotalBytes = 256 * 1024 * 1024;
const defaultExecutionSnapshotMaxDuration = Duration(seconds: 30);
const defaultExecutionWatchMaxDirs = 4096;
const defaultExecutionWatchMaxEvents = 16384;
const defaultExecutionWatchMaxPaths = 4096;
const defaultExecutionWatchDrain = Duration(milliseconds: 12);

/// Tools that can change files (or run arbitrary commands); other tools are
/// not bracketed by full worktree snapshots.
const trackedExecutionTools = {'Edit', 'Write', 'NotebookEdit', 'Bash'};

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
  final String worktreeVersion;
  final String baselineDigest;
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
  final List<String> changedPaths;
  final List<String> transientPaths;
  final List<String> unknownPaths;
  final List<String> issues;
  String updatedAt;

  String get key => '$taskId\u0000$worktreeRoot\u0000$agentId';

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
  });

  final String id;
  final _WorktreeWatchHub hub;
  final int maxEvents;
  final int maxPaths;
  final Set<String> beforeFileRels;

  final Set<String> paths = {};
  final List<String> issues = [];
  var events = 0;
  var complete = true;
  var draining = false;
  var stopped = false;

  void issue(String issue) {
    complete = false;
    if (issues.length < _maxOperationIssues) issues.add(issue);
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
      final subscription = stream.listen(
        _onEvent,
        onError: (Object _) {
          _allTokensIssue(
            'watch_stream_failed:${p.relative(normalized, from: root)}',
          );
        },
      );
      _subscriptions[normalized] = subscription;
      _watchedDirs.add(normalized);
    } on Object {
      _allTokensIssue(
        'watch_failed:${p.relative(normalized, from: root)}',
      );
    } finally {
      _attachingDirs.remove(normalized);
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
    await watchDirectory(normalized);
    for (final entity in entries) {
      final childRel = p
          .relative(entity.path, from: root)
          .replaceAll(r'\', '/');
      if (isSkippedWorktreeRelativePath(childRel)) continue;
      if (entity is Directory) {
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
    final candidates = <String>[
      event.path,
      if (event is FileSystemMoveEvent && event.destination != null)
        event.destination!,
    ];
    for (final token in [..._tokens.values]) {
      token.events++;
      if (token.events > token.maxEvents) {
        token.issue('watch_event_limit_exceeded');
        continue;
      }
    }
    for (final raw in candidates) {
      final absolute = p.normalize(
        p.isAbsolute(raw) ? raw : p.join(root, raw),
      );
      if (!_withinOrSame(root, absolute)) continue;
      final rel = p.relative(absolute, from: root).replaceAll(r'\', '/');
      if (rel.isEmpty || isSkippedWorktreeRelativePath(rel)) continue;
      final type = FileSystemEntity.typeSync(absolute, followLinks: false);
      for (final token in [..._tokens.values]) {
        token.recordPath(absolute);
        if (type == FileSystemEntityType.notFound &&
            !token.beforeFileRels.contains(rel) &&
            !p.basename(rel).contains('.')) {
          // A created path that vanished before the watcher could attach
          // looks like a directory that was created and removed inside the
          // operation; its contents could not be observed (fail closed).
          token.issue('watch_directory_vanished:$rel');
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
    required int maxEvents,
    required int maxPaths,
  }) {
    final token = _WatchToken(
      id: tokenId,
      hub: this,
      maxEvents: maxEvents,
      maxPaths: maxPaths,
      beforeFileRels: beforeFileRels,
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
      if (p.equals(target, path) || p.isWithin(target, path)) return true;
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
  );

  final ExecutionChangeTracker _tracker;
  final ExecutionOperation operation;
  final WorktreeFileSnapshot _before;
  final _WatchToken _token;
  final Set<String> _overlapped;
  final Set<String> _driftUnknown;
  final _BashScope? _bashScope;
  final bool _exactDeclaredScope;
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
  final List<ExecutionRecovery> _recoveries = [];
  final Map<String, Set<String>> _activeByRoot = {};
  final Map<String, Set<String>> _overlapsByOp = {};
  final Map<String, WorktreeFileSnapshot> _lastSettled = {};
  final Map<String, Set<String>> _driftUnknown = {};
  final Map<String, WorktreeSnapshotCache> _snapshotCaches = {};
  final Map<String, _WorktreeWatchHub> _watchHubs = {};
  final Map<String, ExecutionOperationHandle> _pendingHandles = {};
  final Set<Future<void>> _settlementFutures = {};
  final Set<String> _emittedOverflowTasks = {};
  var _seq = 0;
  var _disposed = false;
  var _summariesDropped = false;
  bool degraded = false;
  final List<String> issues = [];

  /// Reserved for compatibility: normal per-task summarization never sets
  /// this; only a corrupt/oversized sidecar or dropped summaries do.
  bool get historyTruncated => _summariesDropped || degraded;

  int get operationCount => _operations.length;
  int get summaryCount => _summaries.length;

  List<ExecutionOperation> get operations => [for (final op in _operations) op];

  // --- Persistence ---------------------------------------------------------------

  void _load() {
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
      if (decoded['version'] != executionChangeSchemaVersion) {
        degraded = true;
        issues.add('execution_changes_version');
        return;
      }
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
      final rawSummaries = decoded['summaries'];
      if (rawSummaries is List) {
        for (final raw in rawSummaries) {
          final summary = ExecutionTaskSummary.fromJson(raw);
          if (summary != null) _summaries[summary.key] = summary;
        }
      }
      final rawRecoveries = decoded['recoveries'];
      if (rawRecoveries is List) {
        for (final raw in rawRecoveries) {
          final recovery = ExecutionRecovery.fromJson(raw);
          if (recovery != null) _recoveries.add(recovery);
        }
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
    if (recovered) _persist();
  }

  String _summaryKey(String taskId, String root, String agentId) =>
      '$taskId\u0000$root\u0000$agentId';

  void _foldOperation(ExecutionOperation op) {
    if (!op.settled) return;
    final key = _summaryKey(op.taskId, op.worktreeRoot, op.agentId);
    final summary = _summaries.putIfAbsent(
      key,
      () => ExecutionTaskSummary(
        taskId: op.taskId,
        worktreeRoot: op.worktreeRoot,
        agentId: op.agentId,
        agentType: op.agentType,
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
        op.unknownPaths.isNotEmpty ||
        op.transientPaths.isNotEmpty && !op.complete;
    if (incompleteOp) summary.incomplete++;
    summary.unknownCount += op.unknownPaths.length;
    summary.add(
      op.changedPaths,
      op.transientPaths,
      op.unknownPaths,
      op.issues,
    );
  }

  void _persist() {
    try {
      Map<String, Object?> payload() => {
        'version': executionChangeSchemaVersion,
        'sessionId': session.sessionId,
        'updatedAt': _now(),
        'nextSeq': _seq,
        'ops': [for (final op in _operations) op.toJson()],
        'summaries': [for (final s in _summaries.values) s.toJson()],
        'recoveries': [for (final r in _recoveries) r.toJson()],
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
        final oldest = _summaries.values.toList()
          ..sort((a, b) => a.maxSeq.compareTo(b.maxSeq));
        _summaries.remove(oldest.first.key);
        _summariesDropped = true;
      }
      var text = jsonEncode(payload());
      while (utf8.encode(text).length > maxExecutionChangeFileBytes) {
        if (!foldOne()) {
          if (_summaries.length > 1) {
            final oldest = _summaries.values.toList()
              ..sort((a, b) => a.maxSeq.compareTo(b.maxSeq));
            _summaries.remove(oldest.first.key);
            _summariesDropped = true;
          } else {
            break;
          }
        }
        text = jsonEncode(payload());
      }
      if (utf8.encode(text).length > maxExecutionChangeFileBytes) {
        degraded = true;
        if (!issues.contains('execution_changes_too_large')) {
          issues.add('execution_changes_too_large');
        }
        return;
      }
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
    } on Object {
      degraded = true;
      if (!issues.contains('execution_changes_persist_failed')) {
        issues.add('execution_changes_persist_failed');
      }
    }
  }

  // --- Evidence observations (AC1/AC2 contract) ----------------------------------

  String _relativePath(String root, String path) =>
      p.relative(path, from: root).replaceAll(r'\', '/');

  Map<String, Object?> _observationFacts(ExecutionOperation op) {
    List<String> relativeList(Iterable<String> paths) => [
      for (final path in paths) _relativePath(op.worktreeRoot, path),
    ];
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
        if (_emittedOverflowTasks.add(op.taskId)) {
          final digest = sha256
              .convert(
                utf8.encode(
                  _operations
                      .where(
                        (o) =>
                            o.taskId == op.taskId &&
                            o.status != ExecutionOperationStatus.pending,
                      )
                      .map((o) => '${o.id}:${o.status.name}:${o.complete}')
                      .join('\n'),
                ),
              )
              .toString();
          final overflow = ExecutionObservation.create(
            id: 'obs_overflow_${op.taskId}',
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
              'operations': _operations.length,
            },
          );
          _addRefs(store, op.taskId, [overflow.toDeliveryRef()]);
        }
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
        facts: _observationFacts(op),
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
  ) {
    final paths = <String>[];
    if (toolName == 'Edit' ||
        toolName == 'Write' ||
        toolName == 'NotebookEdit') {
      final raw = asText(input['file_path'] ?? input['notebook_path']);
      if (raw != null && raw.trim().isNotEmpty) {
        final abs = p.isAbsolute(raw) ? raw : p.join(session.cwd, raw);
        paths.add(p.normalize(abs));
      }
    } else if (toolName == 'Bash') {
      final command = asText(input['command']) ?? '';
      for (final raw in bashWriteTargets(command)) {
        final abs = p.isAbsolute(raw) ? raw : p.join(root, raw);
        paths.add(p.normalize(abs));
      }
    }
    return _boundedPaths(paths);
  }

  _BashScope? _bashScope(String root, Map<String, Object?> input) {
    final command = asText(input['command']) ?? '';
    final targets = <String>[];
    for (final raw in bashWriteTargets(command)) {
      final abs = p.isAbsolute(raw) ? raw : p.join(root, raw);
      targets.add(p.normalize(abs));
    }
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
    if (isReadOnly) return null;
    if (!trackedExecutionTools.contains(toolName)) return null;
    final task = _activeTask();
    if (task == null) return null;
    final root = _resolveRoot(cwd, task);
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
      worktreeVersion: task.worktree.version,
      baselineDigest: task.baseline.manifestDigest ?? '',
      declaredPaths: _declaredPaths(toolName, input, root),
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
    final beforeFiles = {
      for (final key in before.files.keys) key,
    };
    final hub = _watchHubs.putIfAbsent(
      root,
      () => _WorktreeWatchHub(root, maxDirs: watchMaxDirs, drain: watchDrain),
    );
    final token = hub.register(
      tokenId: op.id,
      directories: before.directories,
      beforeFileRels: beforeFiles,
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
    _persist();
    return ExecutionOperationHandle._(
      this,
      op,
      before,
      token,
      overlapping,
      drifted,
      toolName == 'Bash' ? _bashScope(root, input) : null,
      toolName != 'Bash',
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
    _persist();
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
    bool rootMatches(String opRoot) =>
        root == null ||
        _withinOrSame(root, opRoot) ||
        _withinOrSame(opRoot, root);
    var recoverySeq = 0;
    for (final recovery in _recoveries) {
      if (recovery.taskId != taskId) continue;
      if (!rootMatches(recovery.worktreeRoot)) continue;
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

    for (final summary in _summaries.values) {
      if (summary.taskId != taskId) continue;
      if (!rootMatches(summary.worktreeRoot)) continue;
      if (summary.maxSeq <= recoverySeq) continue;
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
      if (!rootMatches(op.worktreeRoot)) continue;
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

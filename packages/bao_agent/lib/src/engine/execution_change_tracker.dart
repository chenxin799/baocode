/// Execution-level change tracking for delivery tasks (Stash #20 AC3).
///
/// Every mutating tool call of an active delivery task is bracketed by a
/// bounded, async, cancellable worktree snapshot and a bounded file watcher.
/// Attribution comes from the real filesystem before/after diff (plus
/// transient paths seen by the watcher), never from an Edit declaration or a
/// shell command string. Operations are bound to the AC1 taskId, the calling
/// agent and the worktree they ran in; observations are emitted as AC1
/// evidence references (references only, never an authorization or an
/// acceptance verdict — those stay with AC2/the host gate).
///
/// Fail-closed rules:
/// - missing root, enumeration/permission failure, limits, cancellation and
///   watcher failure make the operation incomplete and the completion gate
///   rejects settlement;
/// - overlapping operations in one worktree, or a change seen between
///   operations outside any operation, are recorded as unknown instead of
///   being silently attributed to the current task;
/// - pending background operations, cancelled operations and operations left
///   pending by a process crash have explicit settlements (completed/failed/
///   cancelled/interrupted), and a crash recovery marks them incomplete.
///
/// Ordinary tasks (no active AC1 delivery task) do no snapshot, no watcher
/// and no worktree read at all. Read-only tool calls are not scanned.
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
import 'risk_test_matrix.dart';
import 'session.dart';
import 'tasks.dart';

const executionChangeSchemaVersion = 1;
const maxExecutionChangeOperations = 120;
const maxExecutionChangeFileBytes = 512 * 1024;
const maxExecutionEvidenceRefs = 180;
const _maxOperationPathEntries = 200;
const _maxOperationIssues = 32;
const _maxEvidenceRefChars = 760;

/// Where one tracked operation stands: pending while a background task is
/// still running, settled as completed/failed/cancelled, or interrupted when
/// a restarted process recovers a pending operation.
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

class ExecutionOperation {
  ExecutionOperation({
    required this.id,
    required this.taskId,
    required this.agentId,
    required this.agentType,
    required this.parentToolUseId,
    required this.toolName,
    required this.toolUseId,
    required this.worktreeRoot,
    required this.worktreeVersion,
    required this.declaredPaths,
    required this.startedAt,
    required this.status,
    required this.complete,
    this.endedAt,
    this.backgroundTaskId,
    this.retryOf,
    this.error,
    List<String> changedPaths = const [],
    List<String> transientPaths = const [],
    List<String> unknownPaths = const [],
    List<String> issues = const [],
  }) : changedPaths = _boundedPaths(changedPaths),
       transientPaths = _boundedPaths(transientPaths),
       unknownPaths = _boundedPaths(unknownPaths),
       issues = _boundedIssues(issues);

  final String id;
  final String taskId;
  final String agentId;
  final String? agentType;
  final String? parentToolUseId;
  final String toolName;
  final String toolUseId;
  final String worktreeRoot;
  final String worktreeVersion;
  final List<String> declaredPaths;
  final String startedAt;
  String? endedAt;
  String? backgroundTaskId;
  String? retryOf;
  String? error;
  ExecutionOperationStatus status;
  bool complete;
  List<String> changedPaths;
  List<String> transientPaths;
  List<String> unknownPaths;
  List<String> issues;

  bool get settled => status != ExecutionOperationStatus.pending;

  Map<String, Object?> toJson() => {
    'schemaVersion': executionChangeSchemaVersion,
    'id': id,
    'taskId': taskId,
    'agentId': agentId,
    if (agentType != null) 'agentType': agentType,
    if (parentToolUseId != null) 'parentToolUseId': parentToolUseId,
    'toolName': toolName,
    'toolUseId': toolUseId,
    'worktreeRoot': worktreeRoot,
    'worktreeVersion': worktreeVersion,
    'declaredPaths': declaredPaths,
    'startedAt': startedAt,
    if (endedAt != null) 'endedAt': endedAt,
    if (backgroundTaskId != null) 'backgroundTaskId': backgroundTaskId,
    if (retryOf != null) 'retryOf': retryOf,
    if (error != null) 'error': error,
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
      taskId: taskId,
      agentId: agentId,
      agentType: asText(map['agentType']),
      parentToolUseId: asText(map['parentToolUseId']),
      toolName: toolName,
      toolUseId: toolUseId,
      worktreeRoot: worktreeRoot,
      worktreeVersion: asText(map['worktreeVersion']) ?? 'unknown',
      declaredPaths: _boundedPaths(strings(map['declaredPaths'])),
      startedAt: startedAt,
      endedAt: asText(map['endedAt']),
      backgroundTaskId: asText(map['backgroundTaskId']),
      retryOf: asText(map['retryOf']),
      error: asText(map['error']),
      status: ExecutionOperationStatus.fromWire(map['status']),
      complete: map['complete'] == true,
      changedPaths: strings(map['changedPaths']),
      transientPaths: strings(map['transientPaths']),
      unknownPaths: strings(map['unknownPaths']),
      issues: strings(map['issues']),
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
  });

  final String taskId;
  final List<ExecutionOperation> operations;
  final List<String> changedPaths;
  final List<String> transientPaths;
  final List<String> unknownPaths;
  final bool incomplete;
  final List<String> issues;
  final int pendingCount;

  bool get hasObservations =>
      changedPaths.isNotEmpty ||
      transientPaths.isNotEmpty ||
      unknownPaths.isNotEmpty ||
      incomplete;
}

/// A bounded file watcher: watches directories under [root] (skipping
/// generated/dependency folders and never following symlinks), with caps on
/// directory watchers, queued paths and events. Failure or an exceeded cap
/// marks it incomplete so the operation and completion gate fail closed.
class _BoundedWorktreeWatcher {
  _BoundedWorktreeWatcher(
    this.root, {
    this.maxDirs = 256,
    this.maxEvents = 4096,
    this.maxPaths = 2048,
    this.cancel,
  });

  final String root;
  final int maxDirs;
  final int maxEvents;
  final int maxPaths;
  final CancelToken? cancel;

  final Set<String> paths = {};
  final List<String> issues = [];
  final List<StreamSubscription<FileSystemEvent>> _subscriptions = [];
  var _events = 0;
  var complete = true;
  var _stopped = false;

  void _issue(String issue) {
    complete = false;
    if (issues.length < _maxOperationIssues) issues.add(issue);
  }

  Future<void> start() async {
    if (cancel?.isCancelled == true) {
      _issue('watch_cancelled');
      return;
    }
    final directories = <String>[];
    final queue = <String>[root];
    try {
      while (queue.isNotEmpty) {
        if (cancel?.isCancelled == true) {
          _issue('watch_cancelled');
          return;
        }
        final current = queue.removeAt(queue.length - 1);
        final dir = Directory(current);
        List<FileSystemEntity> entries = const [];
        try {
          entries = await dir.list(followLinks: false).toList();
        } on FileSystemException {
          _issue('watch_list_failed:${p.relative(current, from: root)}');
          continue;
        }
        directories.add(current);
        if (directories.length > maxDirs) {
          _issue('watch_dir_limit_exceeded');
          directories.removeLast();
          break;
        }
        for (final entity in entries) {
          if (entity is Directory &&
              !worktreeSnapshotSkippedDirs.contains(p.basename(entity.path))) {
            queue.add(p.normalize(entity.path));
          }
        }
      }
    } catch (_) {
      _issue('watch_scan_failed');
    }
    for (final directory in directories) {
      if (_stopped) break;
      if (cancel?.isCancelled == true) {
        _issue('watch_cancelled');
        break;
      }
      try {
        final stream = Directory(directory).watch(recursive: false);
        _subscriptions.add(
          stream.listen(
            _onEvent,
            onError: (Object _) =>
                _issue('watch_stream_failed:${p.relative(directory, from: root)}'),
          ),
        );
      } on Object {
        _issue('watch_failed:${p.relative(directory, from: root)}');
      }
    }
    if (cancel != null) {
      cancel!.whenCancelled.then((_) {
        if (!_stopped) unawaited(stop());
      });
    }
  }

  void _onEvent(FileSystemEvent event) {
    if (_stopped) return;
    _events++;
    if (_events > maxEvents) {
      _issue('watch_event_limit_exceeded');
      unawaited(stop());
      return;
    }
    final candidates = <String>[
      event.path,
      if (event is FileSystemMoveEvent && event.destination != null)
        event.destination!,
    ];
    for (final raw in candidates) {
      final absolute = p.normalize(
        p.isAbsolute(raw) ? raw : p.join(root, raw),
      );
      if (!_withinOrSame(root, absolute)) continue;
      final rel = p.relative(absolute, from: root).replaceAll(r'\', '/');
      if (rel.isEmpty) continue;
      if (rel
          .split('/')
          .any(worktreeSnapshotSkippedDirs.contains)) {
        continue;
      }
      if (paths.length >= maxPaths && !paths.contains(absolute)) {
        _issue('watch_path_limit_exceeded');
        unawaited(stop());
        return;
      }
      paths.add(absolute);
    }
  }

  Future<Set<String>> stop() async {
    if (_stopped) return Set<String>.of(paths);
    _stopped = true;
    // Let already queued stream events drain before dropping watchers.
    await Future<void>.delayed(Duration.zero);
    for (final subscription in _subscriptions) {
      try {
        await subscription.cancel();
      } on Object {
        // Ignore cancellation errors.
      }
    }
    _subscriptions.clear();
    return Set<String>.of(paths);
  }
}

/// One tracked tool execution. [finish] settles it (or keeps it pending when
/// the tool started a background task); a background settlement runs when
/// the task finishes.
class ExecutionOperationHandle {
  ExecutionOperationHandle._(
    this._tracker,
    this.operation,
    this._before,
    this._watcher,
    this._overlapped,
    this._driftUnknown,
  );

  final ExecutionChangeTracker _tracker;
  final ExecutionOperation operation;
  final WorktreeFileSnapshot _before;
  final _BoundedWorktreeWatcher _watcher;
  final Set<String> _overlapped;
  final Set<String> _driftUnknown;
  var _finished = false;

  /// Settles the operation after the tool call returned. When the result
  /// names a still-running background task, the operation stays pending and
  /// is settled by [ExecutionChangeTracker] when that task ends.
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

/// Per-session execution change tracker. Persisted atomically and bounded
/// beside the session conversation, recovered across restarts.
class ExecutionChangeTracker {
  ExecutionChangeTracker(
    this.session, {
    this.snapshotMaxFiles = 20000,
    this.snapshotMaxTotalBytes = 256 * 1024 * 1024,
    this.snapshotMaxDuration = const Duration(seconds: 30),
    this.watchMaxDirs = 256,
    this.watchMaxEvents = 4096,
    this.watchMaxPaths = 2048,
    this.injectSnapshotFault,
    this.onSnapshot,
    this.emitEvidenceRefs = true,
  }) {
    _load();
  }

  final AgentSession session;
  final int snapshotMaxFiles;
  final int snapshotMaxTotalBytes;
  final Duration snapshotMaxDuration;
  final int watchMaxDirs;
  final int watchMaxEvents;
  final int watchMaxPaths;

  /// Test-only fault injection passed to the snapshot.
  final WorktreeSnapshotFault? injectSnapshotFault;

  /// Test-only observation hook invoked before each snapshot scan.
  final void Function(String phase, String root)? onSnapshot;

  /// Whether settled operations are emitted as AC1 evidence references.
  final bool emitEvidenceRefs;

  late final String file = p.join(
    session.paths.projectDir(session.cwd),
    '${session.sessionId}.execution-changes.json',
  );

  final List<ExecutionOperation> _operations = [];
  final Map<String, Set<String>> _activeByRoot = {};
  final Map<String, WorktreeFileSnapshot> _lastSettled = {};
  final Map<String, Set<String>> _driftUnknown = {};
  final Map<String, ExecutionOperationHandle> _pendingHandles = {};
  final Map<String, Set<String>> _overlapsByOp = {};
  final Set<Future<void>> _settlementFutures = {};
  final Set<String> _emittedOverflowTasks = {};
  bool degraded = false;
  bool historyTruncated = false;
  final List<String> issues = [];

  int get operationCount => _operations.length;

  List<ExecutionOperation> get operations => [
    for (final op in _operations) op,
  ];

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
      if (decoded['historyTruncated'] == true) historyTruncated = true;
      for (final raw in rawOps) {
        final op = ExecutionOperation.fromJson(raw);
        if (op != null) _operations.add(op);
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
      _emitEvidence(op);
    }
    if (recovered) _persist();
  }

  void _persist() {
    try {
      Map<String, Object?> payload() => {
        'version': executionChangeSchemaVersion,
        'sessionId': session.sessionId,
        'updatedAt': _now(),
        'historyTruncated': historyTruncated,
        'ops': [for (final op in _operations) op.toJson()],
      };
      bool dropOldestSettled(bool Function() over) {
        var dropped = false;
        while (over() && _operations.length > 1) {
          final index = _operations.indexWhere((op) => op.settled);
          if (index < 0) break;
          _operations.removeAt(index);
          historyTruncated = true;
          dropped = true;
        }
        return dropped;
      }

      dropOldestSettled(
        () => _operations.length > maxExecutionChangeOperations,
      );
      var text = jsonEncode(payload());
      while (utf8.encode(text).length > maxExecutionChangeFileBytes &&
          _operations.length > 1) {
        if (!dropOldestSettled(() => true)) break;
        text = jsonEncode(payload());
      }
      if (utf8.encode(text).length > maxExecutionChangeFileBytes) {
        historyTruncated = true;
        return;
      }
      final target = File(file);
      target.parent.createSync(recursive: true);
      final tmp = File('${target.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}');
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

  // --- Evidence references (AC1) -------------------------------------------------

  String _relativePath(String root, String path) =>
      p.relative(path, from: root).replaceAll(r'\', '/');

  Map<String, Object?> _evidencePayload(ExecutionOperation op) => {
    'op': op.id,
    'task': op.taskId,
    'agent': op.agentId,
    if (op.agentType != null) 'agentType': op.agentType,
    'tool': op.toolName,
    'use': op.toolUseId,
    'worktree': op.worktreeRoot,
    'version': op.worktreeVersion,
    'status': op.status.name,
    'complete': op.complete,
    'changed': [
      for (final path in op.changedPaths) _relativePath(op.worktreeRoot, path),
    ],
    'transient': [
      for (final path in op.transientPaths)
        _relativePath(op.worktreeRoot, path),
    ],
    'unknown': [
      for (final path in op.unknownPaths) _relativePath(op.worktreeRoot, path),
    ],
    if (op.declaredPaths.isNotEmpty)
      'declared': [
        for (final path in op.declaredPaths)
          _relativePath(op.worktreeRoot, path),
      ],
    if (op.backgroundTaskId != null) 'bg': op.backgroundTaskId,
    if (op.retryOf != null) 'retryOf': op.retryOf,
    if (op.issues.isNotEmpty) 'issues': op.issues.take(8).toList(),
    if (op.error != null) 'error': op.error.toString().split('\n').first,
  };

  String _evidenceRefText(ExecutionOperation op) {
    final full = _evidencePayload(op);
    var encoded = jsonEncode(full);
    if (encoded.length <= _maxEvidenceRefChars) return encoded;
    // Clip path lists first, then issue detail: the reference is bounded in
    // AC1 (maxDeliveryEvidenceRefTextChars = 800).
    final clipped = Map<String, Object?>.of(full);
    for (final key in const ['changed', 'transient', 'unknown', 'declared']) {
      final value = clipped[key];
      if (value is List && value.length > 4) {
        clipped[key] = [
          ...value.take(4),
          '...(${value.length - 4} more)',
        ];
      }
    }
    clipped['clipped'] = true;
    encoded = jsonEncode(clipped);
    if (encoded.length <= _maxEvidenceRefChars) return encoded;
    clipped.remove('issues');
    clipped.remove('error');
    encoded = jsonEncode(clipped);
    return encoded.length <= _maxEvidenceRefChars
        ? encoded
        : encoded.substring(0, _maxEvidenceRefChars);
  }

  void _emitEvidence(ExecutionOperation op) {
    if (!emitEvidenceRefs) return;
    try {
      final store = DeliveryTaskStore.forSession(session);
      final task = store.task(op.taskId);
      if (task == null || task.isTerminal) return;
      final refId = 'exec_${op.id}';
      if (task.evidenceRefs.any((ref) => ref.id == refId)) return;
      if (task.evidenceRefs.length >= maxExecutionEvidenceRefs) {
        if (_emittedOverflowTasks.add(op.taskId)) {
          final digest = sha256
              .convert(
                utf8.encode(
                  _operations
                      .where(
                        (o) => o.taskId == op.taskId && o.status != ExecutionOperationStatus.pending,
                      )
                      .map((o) => '${o.id}:${o.status.name}:${o.complete}')
                      .join('\n'),
                ),
              )
              .toString();
          _addRefs(store, op.taskId, [
            DeliveryEvidenceRef(
              id: 'exec_overflow_${op.taskId}',
              kind: 'execution_change_overflow',
              ref: '{"digest":"$digest","omitted":true}',
              actor: DeliveryActor.system,
              recordedAt: _now(),
              taskId: op.taskId,
              note:
                  'execution change evidence reference cap reached; further '
                  'operations are summarized by digest, fail closed on gaps',
            ),
          ]);
        }
        return;
      }
      final ref = DeliveryEvidenceRef(
        id: refId,
        kind: 'execution_change',
        ref: _evidenceRefText(op),
        actor: DeliveryActor.system,
        recordedAt: op.endedAt ?? _now(),
        taskId: op.taskId,
        note:
            'host execution observation for task ${op.taskId}, agent '
            '${op.agentId}, worktree ${op.worktreeRoot}; evidence reference '
            'only, not an authorization or acceptance',
      );
      _addRefs(store, op.taskId, [ref]);
    } on Object {
      // The execution layer never fails a tool call because evidence ref
      // persistence could not be written; the local journal still has it,
      // and the host gate fails closed on incomplete state.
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
    if (_withinOrSame(taskRoot, normalizedCwd)) return taskRoot;
    try {
      return DeliveryWorktree.resolve(cwd).root;
    } on Object {
      return normalizedCwd;
    }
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
        final normalized = p.normalize(abs);
        paths.add(
          _withinOrSame(root, normalized)
              ? normalized
              : _relativePath(root, normalized),
        );
      }
    } else if (toolName == 'Bash') {
      final command = asText(input['command']) ?? '';
      for (final raw in bashWriteTargets(command)) {
        final abs = p.isAbsolute(raw) ? raw : p.join(root, raw);
        final normalized = p.normalize(abs);
        if (_withinOrSame(root, normalized)) paths.add(normalized);
      }
    }
    return _boundedPaths(paths);
  }

  /// Starts tracking one mutating tool call. Returns null when there is no
  /// active delivery task, when the call is read-only, or when tracking
  /// cannot begin; ordinary sessions never take a worktree snapshot.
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
    if (isReadOnly) return null;
    final task = _activeTask();
    if (task == null) return null;
    final root = _resolveRoot(cwd, task);
    final effectiveAgent = agentId ?? 'main';
    final op = ExecutionOperation(
      id: newDeliveryId('op'),
      taskId: task.taskId,
      agentId: effectiveAgent,
      agentType: agentType,
      parentToolUseId: parentToolUseId,
      toolName: toolName,
      toolUseId: toolUseId,
      worktreeRoot: root,
      worktreeVersion: task.worktree.version,
      declaredPaths: _declaredPaths(toolName, input, root),
      startedAt: _now(),
      status: ExecutionOperationStatus.pending,
      complete: false,
    );
    // Explicit retry linkage: a repeated call for the same task/toolUseId
    // never erases the earlier unsettled history.
    for (final earlier in _operations.reversed) {
      if (earlier.taskId == task.taskId &&
          earlier.toolUseId == toolUseId &&
          earlier.id != op.id) {
        op.retryOf = earlier.id;
        break;
      }
    }
    onSnapshot?.call('before', root);
    cancel.check();
    final before = await snapshotWorktreeFilesAsync(
      root,
      maxFiles: snapshotMaxFiles,
      maxTotalBytes: snapshotMaxTotalBytes,
      maxDuration: snapshotMaxDuration,
      cancel: cancel,
      injectFault: injectSnapshotFault,
    );
    cancel.check();
    final watcher = _BoundedWorktreeWatcher(
      root,
      maxDirs: watchMaxDirs,
      maxEvents: watchMaxEvents,
      maxPaths: watchMaxPaths,
      cancel: cancel,
    );
    await watcher.start();
    try {
      cancel.check();
    } on Object {
      await watcher.stop();
      rethrow;
    }

    final drifted = <String>{};
    final previous = _lastSettled[root];
    if (previous != null) {
      for (final path in changedWorktreePaths(root, previous, before)) {
        drifted.add(p.normalize(path));
      }
    }
    final overlapping = <String>{...?_activeByRoot[root]};
    _overlapsByOp[op.id] = overlapping;
    for (final otherId in overlapping) {
      _overlapsByOp.putIfAbsent(otherId, () => <String>{}).add(op.id);
      final other = _operations.where((o) => o.id == otherId).firstOrNull;
      if (other != null && !other.issues.contains('concurrent_operation_overlap')) {
        other.issues = _boundedIssues([
          ...other.issues,
          'concurrent_operation_overlap',
        ]);
      }
    }
    _activeByRoot.putIfAbsent(root, () => <String>{}).add(op.id);
    _operations.add(op);
    _persist();
    return ExecutionOperationHandle._(
      this,
      op,
      before,
      watcher,
      overlapping,
      drifted,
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
      ..backgroundTaskId = backgroundTaskId
      ..issues = _boundedIssues([
        ...op.issues,
        if (handle._overlapped.isNotEmpty) 'concurrent_operation_overlap',
      ]);
    _pendingHandles[op.id] = handle;
    _persist();
    // A task that ended between the check and this registration still settles.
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
      watchedPaths = await handle._watcher.stop();
    } on Object {
      watchedPaths = {};
      op.issues = _boundedIssues([...op.issues, 'watch_stop_failed']);
    }
    if (!handle._watcher.complete) {
      op.issues = _boundedIssues([...op.issues, ...handle._watcher.issues]);
    }
    // Settlement snapshot uses its own bounded scan even after cancellation
    // so partial changes of a cancelled/failed call are still recorded.
    onSnapshot?.call('after', root);
    WorktreeFileSnapshot? after;
    try {
      after = await snapshotWorktreeFilesAsync(
        root,
        maxFiles: snapshotMaxFiles,
        maxTotalBytes: snapshotMaxTotalBytes,
        maxDuration: snapshotMaxDuration,
        cancel: CancelToken(),
        injectFault: injectSnapshotFault,
      );
    } on Object catch (snapshotError) {
      op.issues = _boundedIssues([
        ...op.issues,
        'after_snapshot_failed:${snapshotError.runtimeType}',
      ]);
    }
    final before = handle._before;
    var complete =
        before.complete &&
        handle._watcher.complete &&
        (after != null && after.complete) &&
        op.issues.isEmpty;
    if (!before.complete) {
      op.issues = _boundedIssues([
        ...op.issues,
        ...before.issues.map((issue) => 'before_snapshot:$issue'),
      ]);
    }
    if (after != null && !after.complete) {
      op.issues = _boundedIssues([
        ...op.issues,
        ...after.issues.map((issue) => 'after_snapshot:$issue'),
      ]);
    }
    final changed = <String>{};
    if (after != null) {
      changed.addAll(
        changedWorktreePaths(root, before, after).map(p.normalize),
      );
    }
    final transient = <String>{
      for (final path in watchedPaths)
        if (!changed.contains(p.normalize(path))) p.normalize(path),
    };
    final overlapping = {
      ...handle._overlapped,
      ...?_activeByRoot[root]?.where((id) => id != op.id),
    };
    final unknown = <String>{...handle._driftUnknown};
    if (handle._driftUnknown.isNotEmpty) {
      op.issues = _boundedIssues([
        ...op.issues,
        'change_outside_operation',
      ]);
    }
    if (overlapping.isNotEmpty) {
      // Another tracked operation was in this worktree while this one ran:
      // the real changes cannot be uniquely attributed, so they are marked
      // unknown rather than silently claimed by this task.
      op.issues = _boundedIssues([
        ...op.issues,
        'concurrent_operation_overlap',
      ]);
      unknown
        ..addAll(changed)
        ..addAll(transient);
      changed.clear();
      transient.clear();
    }
    op
      ..status = status
      ..error = error
      ..complete = complete && overlapping.isEmpty && unknown.isEmpty
      ..endedAt = _now()
      ..changedPaths = _boundedPaths(changed)
      ..transientPaths = _boundedPaths(transient)
      ..unknownPaths = _boundedPaths(unknown)
      ..issues = _boundedIssues(op.issues);
    if (!op.complete) {
      // The final snapshot still records what was observable; callers fail
      // closed from `complete`.
    }
    if (after != null && after.complete && overlapping.isEmpty) {
      _lastSettled[root] = after;
      _driftUnknown.remove(root);
    } else {
      _lastSettled.remove(root);
      if (complete && unknown.isEmpty) _driftUnknown.remove(root);
    }
    _activeByRoot[root]?.remove(op.id);
    if (_activeByRoot[root]?.isEmpty == true) _activeByRoot.remove(root);
    _pendingHandles.remove(op.id);
    _overlapsByOp.remove(op.id);
    _persist();
    // Keep the observation even if the task became terminal meanwhile; the
    // AC1 store refuses refs on terminal tasks, so no trusted claim is made.
    _emitEvidence(op);
  }

  /// Waits for settlements already in flight (for example a background task
  /// that just finished). Still-running background operations stay pending
  /// and are reported incomplete/fail closed.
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

  /// Waits for a background settlement registered via [finish] when a test
  /// or host wants the explicit outcome before reading the report.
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

  /// Builds the report consumed by acceptance_guard for completion.
  ExecutionChangeReport reportFor({
    required String taskId,
    String? worktreeRoot,
    String? agentId,
    int? sinceSequence,
  }) {
    final root = worktreeRoot == null ? null : _normRoot(worktreeRoot);
    final ops = <ExecutionOperation>[];
    final changed = <String>{};
    final transient = <String>{};
    final unknown = <String>{};
    final reportIssues = <String>[];
    var incomplete = degraded || historyTruncated;
    var pendingCount = 0;
    if (degraded) reportIssues.addAll(issues);
    if (historyTruncated) reportIssues.add('execution_change_history_truncated');
    final ordered = [..._operations];
    for (var i = 0; i < ordered.length; i++) {
      final op = ordered[i];
      if (op.taskId != taskId) continue;
      if (sinceSequence != null && i < sinceSequence) continue;
      if (root != null && !_withinOrSame(root, op.worktreeRoot) &&
          !_withinOrSame(op.worktreeRoot, root)) {
        continue;
      }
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
    );
  }
}

/// Task dependency DAG, cancellation, idempotent retry and lifecycle
/// orchestration built on the AC1 persistent delivery state machine
/// (Stash #20 AC4).
///
/// The authoritative task lifecycle (phases, allowed transitions, actors,
/// evidence, budgets, append-only events) stays in [DeliveryTaskStore]. This
/// module adds the orchestration metadata and operations that AC1 does not
/// own:
///
/// * dependency graph validation (cycle detection, diamond dependencies,
///   sequential wait, failure propagation, resumable waiting);
/// * conflict detection (shared worktree, overlapping declared file scope)
///   and stale/unusable baseline detection;
/// * idempotency receipts for start/send/stop/retry (in-process
///   single-flight plus durable operation records, never double-creating a
///   task, event, dispatch or cancel);
/// * parent/child relationships, cascading parent cancellation, queued
///   cancellation, timeout, crash recovery and context/quota failures that
///   keep the ticket and settle to an explicit non-`done` terminal state;
/// * a unified [ResourceBudget] lease per active task shared with subagent
///   dispatch, background tasks and single-flight execution;
/// * permission-wait handling that parks a task in `waiting_input` without
///   timing it out or closing it.
///
/// Ordinary question/answer sessions never create an orchestration task.
/// Trusted authorization and evidence integrity are AC2's job and change
/// tracking is AC3's; this module does not depend on either.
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
import 'resource_budget.dart';
import 'risk_test_matrix.dart' show snapshotWorktreeFiles;
import 'session.dart';

/// Error codes raised by [TaskOrchestrator] validations and operations.
abstract final class OrchestrationErrorCode {
  static const dependencyCycle = 'dependency_cycle';
  static const unknownDependency = 'unknown_dependency';
  static const sharedWorktree = 'shared_worktree_conflict';
  static const fileConflict = 'file_conflict';
  static const staleBaseline = 'stale_baseline';
  static const idempotencyConflict = 'idempotency_conflict';
  static const invalidInput = 'invalid_input';
  static const taskNotFound = 'task_not_found';
  static const notOwned = 'not_owned';
  static const taskTerminal = 'task_terminal';
  static const concurrencyLimit = 'concurrency_limit';
  static const budgetExhausted = 'budget_exhausted';
  static const retryLimit = 'retry_limit';
  static const storeCorrupt = 'store_corrupt';
  static const storeTooLarge = 'store_too_large';
  static const illegalTransition = 'illegal_transition';
  static const waitingInput = 'waiting_input';
  static const verifierRequired = 'verifier_required';
  static const deliveryIndeterminate = 'delivery_indeterminate';
  static const stateError = 'state_error';
}

/// Stable failure codes recorded in metadata and `finalReason`.
abstract final class OrchestrationFailureCode {
  static const timeout = 'timeout';
  static const crashRecovered = 'crash_recovered';
  static const contextOverflow = 'context_overflow';
  static const quotaExhausted = 'quota_exhausted';
  static const dependencyFailed = 'dependency_failed';
  static const dependencyCancelled = 'dependency_cancelled';
  static const staleBaseline = 'stale_baseline';
  static const parentCancelled = 'parent_cancelled';
  static const parentFailed = 'parent_failed';
  static const stateError = 'state_error';
  static const verificationRejected = 'verification_rejected';
  static const completionRejected = 'completion_rejected';
  static const stopped = 'stopped';
  static const modelError = 'model_error';
  static const launchFailed = 'launch_failed';
}

class OrchestrationError implements Exception {
  const OrchestrationError(this.code, this.message, {this.details});

  final String code;
  final String message;
  final Map<String, Object?>? details;

  @override
  String toString() => 'OrchestrationError($code): $message';
}

/// Delivered work was explicitly refused before any side effect (for
/// example, no live receiver is bound). The send operation is not
/// recorded as consumed, so the same idempotency key may be retried once a
/// receiver is available.
class OrchestrationDeliveryRejected implements Exception {
  const OrchestrationDeliveryRejected(this.message);

  final String message;

  @override
  String toString() => 'OrchestrationDeliveryRejected: $message';
}

/// Trusted verification port for settling a task from `verify` to
/// `accepted`. AC4 does not implement AC2's authorization/evidence checks:
/// production orchestrators have no verifier and fail closed; AC2 plugs in
/// here, and tests may inject a fixture.
abstract interface class TaskVerifier {
  Future<bool> verify(OrchestratedTask task, {String? reason});
}

/// Where an orchestrated task's run stands in its dependency graph, as
/// derived from the AC1 phase and orchestration metadata.
class OrchestratedTask {
  const OrchestratedTask({required this.task, required this.meta});

  final DeliveryTask task;
  final OrchestrationMeta meta;

  String get taskId => task.taskId;
  DeliveryPhase get phase => task.phase;
  List<String> get dependencies => task.dependencies;
  String? get parentTaskId => meta.parentTaskId;
  String? get retryOf => meta.retryOf;
  String get ownerId => meta.ownerId;
  List<String> get files => meta.files;
  String get worktreeRoot => meta.worktreeRoot;
  String? get agentId => meta.agentIds.isEmpty ? null : meta.agentIds.last;
  String? get backgroundTaskId =>
      meta.backgroundTaskIds.isEmpty ? null : meta.backgroundTaskIds.last;
  List<String> get agentIds => meta.agentIds;
  List<String> get backgroundTaskIds => meta.backgroundTaskIds;
  int get waitingCount => meta.waitingCount;
  int get attempt => meta.attempt;
  int get maxAttempts => meta.maxAttempts;
  String? get cancelReason => task.cancelReason;
  String? get finalReason => task.finalReason;
  bool get isTerminal => task.isTerminal;
  bool get waitingInput => task.phase == DeliveryPhase.waitingInput;
  DateTime? get deadlineAt => meta.deadlineAt == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(meta.deadlineAt!);
  String? get lastFailureCode => meta.lastFailureCode;

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    'phase': phase.wire,
    'acceptanceCriteria': task.acceptanceCriteria,
    'dependencies': dependencies,
    'parentTaskId': ?parentTaskId,
    'retryOf': ?retryOf,
    'ownerId': ownerId,
    'files': files,
    'worktreeRoot': worktreeRoot,
    'worktreeVersion': meta.worktreeVersion,
    'agentId': ?agentId,
    'backgroundTaskId': ?backgroundTaskId,
    'attempt': attempt,
    'maxAttempts': maxAttempts,
    'waitingInput': waitingInput,
    if (meta.waitingReason != null) 'waitingReason': meta.waitingReason,
    'waitingCount': meta.waitingCount,
    if (meta.agentIds.isNotEmpty) 'agentIds': meta.agentIds,
    if (meta.backgroundTaskIds.isNotEmpty)
      'backgroundTaskIds': meta.backgroundTaskIds,
    if (task.cancelReason != null) 'cancelReason': task.cancelReason,
    if (task.finalReason != null) 'finalReason': task.finalReason,
    if (meta.lastFailureCode != null) 'lastFailureCode': meta.lastFailureCode,
    if (meta.deadlineAt != null)
      'deadlineAt': DateTime.fromMillisecondsSinceEpoch(meta.deadlineAt!)
          .toUtc()
          .toIso8601String(),
    'evidenceRefs': [for (final ref in task.evidenceRefs) ref.toJson()],
  };
}

/// A task and its parent/child tree, for host inspection and tests.
class OrchestrationTree {
  const OrchestrationTree({required this.task, required this.children});

  final OrchestratedTask task;
  final List<OrchestrationTree> children;

  Map<String, Object?> toJson() => {
    ...task.toJson(),
    'children': [for (final child in children) child.toJson()],
  };
}

/// Result of an orchestrated operation (`start`, `send`, `stop`, `retry`,
/// `complete`, `fail`). [status] is stable for idempotent replay:
/// `started`, `queued`, `waiting`, `running`, `waiting_input`, `cancelled`,
/// `failed`, `sent`, `not_sent`, `retried`, `completed`, `accepted`,
/// `duplicate`, `terminal`.
class OrchestrationResult {
  const OrchestrationResult({
    required this.operation,
    required this.status,
    this.task,
    this.duplicate = false,
    this.eventId,
    this.message,
    this.details = const {},
  });

  final String operation;
  final String status;
  final OrchestratedTask? task;
  final bool duplicate;
  final String? eventId;
  final String? message;
  final Map<String, Object?> details;

  bool get ok => const {
    'started',
    'queued',
    'waiting',
    'running',
    'waiting_input',
    'sent',
    'not_sent',
    'retried',
    'completed',
    'accepted',
    'cancelled',
    'failed',
    'duplicate',
    'terminal',
  }.contains(status);

  String? get taskId => task?.taskId ?? asText(details['taskId']);
  DeliveryPhase? get phase => task?.phase;

  Map<String, Object?> toJson() => {
    'operation': operation,
    'status': status,
    'duplicate': duplicate,
    if (task != null) 'task': task!.toJson(),
    if (taskId != null) 'taskId': taskId,
    if (phase != null) 'phase': phase!.wire,
    if (eventId != null) 'eventId': eventId,
    if (message != null) 'message': message,
    ...details,
  };
}

/// What [TaskOrchestrator.recover] did when opening a sidecar after a
/// restart or crash.
class OrchestrationRecoveryReport {
  const OrchestrationRecoveryReport({
    this.recoveredFailed = const [],
    this.propagated = const [],
    this.preservedWaitingInput = const [],
    this.pendingDependencies = const [],
  });

  /// Running tasks from the previous process settled as failed
  /// (`crash_recovered`).
  final List<String> recoveredFailed;

  /// Dependents propagated as failed because a dependency failed/cancelled.
  final List<String> propagated;

  /// `waiting_input` tasks kept open (permission waiting is not closed by
  /// recovery).
  final List<String> preservedWaitingInput;

  /// Ready tasks still waiting on dependencies (resumable).
  final List<String> pendingDependencies;

  bool get clean =>
      recoveredFailed.isEmpty &&
      propagated.isEmpty &&
      preservedWaitingInput.isEmpty &&
      pendingDependencies.isEmpty;

  Map<String, Object?> toJson() => {
    'recoveredFailed': recoveredFailed,
    'propagated': propagated,
    'preservedWaitingInput': preservedWaitingInput,
    'pendingDependencies': pendingDependencies,
  };
}

/// Orchestration-only metadata for one task, persisted in the session's
/// `<session>.orchestration.json` sidecar beside the AC1 delivery state.
class OrchestrationMeta {
  const OrchestrationMeta({
    required this.taskId,
    required this.ownerId,
    required this.files,
    required this.cwd,
    required this.worktreeRoot,
    required this.worktreeVersion,
    required this.createdAt,
    required this.updatedAt,
    this.parentTaskId,
    this.retryOf,
    this.rootTaskId,
    this.capturedBaseline = false,
    this.timeoutMs,
    this.deadlineAt,
    this.remainingMs,
    this.waitingReason,
    this.waitSeq = 0,
    this.waitingCount = 0,
    this.enforceConflicts = true,
    this.agentIds = const [],
    this.backgroundTaskIds = const [],
    this.attempt = 1,
    this.maxAttempts = 3,
    this.lastFailureCode,
    this.lastFailureReason,
    this.lastSummary,
  });

  final String taskId;
  final String? parentTaskId;
  final String? retryOf;
  final String? rootTaskId;
  final String ownerId;
  final List<String> files;
  final String cwd;
  final String worktreeRoot;
  final String worktreeVersion;
  final bool capturedBaseline;
  final int? timeoutMs;

  /// Wall-clock deadline while running; suspended to null while
  /// [waitingReason] is set (permission wait).
  final int? deadlineAt;
  final int? remainingMs;
  final String? waitingReason;
  final int waitSeq;

  /// How many permission/question waits are currently parked. The task
  /// resumes only when the last one answers.
  final int waitingCount;

  /// Whether start/pump enforce shared-worktree/file conflicts. App
  /// conversation handoffs and linked subagent children set this false
  /// (their shared project is intentional); delivery tasks default true.
  final bool enforceConflicts;

  /// Every agent (subagent) bound to this task; several may work on the
  /// same task at once, and all are cancelled or messaged together.
  final List<String> agentIds;

  /// Every background task bound to this task (shells and agents).
  final List<String> backgroundTaskIds;

  final int attempt;
  final int maxAttempts;
  final String? lastFailureCode;
  final String? lastFailureReason;
  final String? lastSummary;
  final String createdAt;
  final String updatedAt;

  OrchestrationMeta copyWith({
    String? parentTaskId,
    String? retryOf,
    String? rootTaskId,
    String? ownerId,
    List<String>? files,
    String? cwd,
    String? worktreeRoot,
    String? worktreeVersion,
    bool? capturedBaseline,
    int? timeoutMs,
    int? deadlineAt,
    bool clearDeadline = false,
    int? remainingMs,
    bool clearRemaining = false,
    String? waitingReason,
    bool clearWaiting = false,
    int? waitSeq,
    int? waitingCount,
    bool? enforceConflicts,
    List<String>? agentIds,
    List<String>? backgroundTaskIds,
    int? attempt,
    int? maxAttempts,
    String? lastFailureCode,
    String? lastFailureReason,
    String? lastSummary,
    String? updatedAt,
  }) => OrchestrationMeta(
    taskId: taskId,
    parentTaskId: parentTaskId ?? this.parentTaskId,
    retryOf: retryOf ?? this.retryOf,
    rootTaskId: rootTaskId ?? this.rootTaskId,
    ownerId: ownerId ?? this.ownerId,
    files: files ?? this.files,
    cwd: cwd ?? this.cwd,
    worktreeRoot: worktreeRoot ?? this.worktreeRoot,
    worktreeVersion: worktreeVersion ?? this.worktreeVersion,
    capturedBaseline: capturedBaseline ?? this.capturedBaseline,
    timeoutMs: timeoutMs ?? this.timeoutMs,
    deadlineAt: clearDeadline ? null : (deadlineAt ?? this.deadlineAt),
    remainingMs: clearRemaining ? null : (remainingMs ?? this.remainingMs),
    waitingReason: clearWaiting ? null : (waitingReason ?? this.waitingReason),
    waitSeq: waitSeq ?? this.waitSeq,
    waitingCount: waitingCount ?? this.waitingCount,
    enforceConflicts: enforceConflicts ?? this.enforceConflicts,
    agentIds: agentIds ?? this.agentIds,
    backgroundTaskIds: backgroundTaskIds ?? this.backgroundTaskIds,
    attempt: attempt ?? this.attempt,
    maxAttempts: maxAttempts ?? this.maxAttempts,
    lastFailureCode: lastFailureCode ?? this.lastFailureCode,
    lastFailureReason: lastFailureReason ?? this.lastFailureReason,
    lastSummary: lastSummary ?? this.lastSummary,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    if (parentTaskId != null) 'parentTaskId': parentTaskId,
    if (retryOf != null) 'retryOf': retryOf,
    if (rootTaskId != null) 'rootTaskId': rootTaskId,
    'ownerId': ownerId,
    'files': files,
    'cwd': cwd,
    'worktreeRoot': worktreeRoot,
    'worktreeVersion': worktreeVersion,
    'capturedBaseline': capturedBaseline,
    if (timeoutMs != null) 'timeoutMs': timeoutMs,
    if (deadlineAt != null) 'deadlineAt': deadlineAt,
    if (remainingMs != null) 'remainingMs': remainingMs,
    if (waitingReason != null) 'waitingReason': waitingReason,
    'waitSeq': waitSeq,
    'waitingCount': waitingCount,
    if (!enforceConflicts) 'enforceConflicts': false,
    if (agentIds.isNotEmpty) 'agentIds': agentIds,
    if (backgroundTaskIds.isNotEmpty) 'backgroundTaskIds': backgroundTaskIds,
    'attempt': attempt,
    'maxAttempts': maxAttempts,
    if (lastFailureCode != null) 'lastFailureCode': lastFailureCode,
    if (lastFailureReason != null) 'lastFailureReason': lastFailureReason,
    if (lastSummary != null) 'lastSummary': lastSummary,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };

  static OrchestrationMeta? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final taskId = asText(map['taskId']);
    final ownerId = asText(map['ownerId']);
    final worktreeRoot = asText(map['worktreeRoot']);
    final worktreeVersion = asText(map['worktreeVersion']);
    final cwd = asText(map['cwd']);
    final createdAt = asText(map['createdAt']);
    final updatedAt = asText(map['updatedAt']);
    if (taskId == null ||
        ownerId == null ||
        worktreeRoot == null ||
        worktreeVersion == null ||
        cwd == null ||
        createdAt == null ||
        updatedAt == null) {
      return null;
    }
    final rawFiles = map['files'];
    final files = <String>[];
    if (rawFiles is List) {
      for (final file in rawFiles) {
        if (file is String) files.add(file);
      }
    }
    List<String> idList(Object? raw, Object? legacy) {
      final out = <String>[];
      if (raw is List) {
        for (final item in raw) {
          if (item is String && item.isNotEmpty && !out.contains(item)) {
            out.add(item);
          }
        }
      }
      final old = asText(legacy);
      if (out.isEmpty && old != null && old.isNotEmpty) out.add(old);
      return out;
    }

    final waitingReason = asText(map['waitingReason']);
    return OrchestrationMeta(
      taskId: taskId,
      parentTaskId: asText(map['parentTaskId']),
      retryOf: asText(map['retryOf']),
      rootTaskId: asText(map['rootTaskId']),
      ownerId: ownerId,
      files: files,
      cwd: cwd,
      worktreeRoot: worktreeRoot,
      worktreeVersion: worktreeVersion,
      capturedBaseline: map['capturedBaseline'] == true,
      timeoutMs: asInt(map['timeoutMs']),
      deadlineAt: asInt(map['deadlineAt']),
      remainingMs: asInt(map['remainingMs']),
      waitingReason: waitingReason,
      waitSeq: asInt(map['waitSeq']) ?? 0,
      waitingCount:
          asInt(map['waitingCount']) ?? (waitingReason == null ? 0 : 1),
      enforceConflicts: map['enforceConflicts'] != false,
      agentIds: idList(map['agentIds'], map['agentId']),
      backgroundTaskIds: idList(
        map['backgroundTaskIds'],
        map['backgroundTaskId'],
      ),
      attempt: asInt(map['attempt']) ?? 1,
      maxAttempts: asInt(map['maxAttempts']) ?? 3,
      lastFailureCode: asText(map['lastFailureCode']),
      lastFailureReason: asText(map['lastFailureReason']),
      lastSummary: asText(map['lastSummary']),
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }
}

class _OperationRecord {
  const _OperationRecord({
    required this.key,
    required this.operation,
    required this.fingerprint,
    required this.result,
    required this.at,
    this.taskId,
  });

  final String key;
  final String operation;
  final String fingerprint;
  final Map<String, Object?> result;
  final String at;
  final String? taskId;

  Map<String, Object?> toJson() => {
    'key': key,
    'operation': operation,
    'fingerprint': fingerprint,
    'result': result,
    if (taskId != null) 'taskId': taskId,
    'at': at,
  };

  static _OperationRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final key = asText(map['key']);
    final operation = asText(map['operation']);
    final fingerprint = asText(map['fingerprint']);
    final at = asText(map['at']);
    final result = asMap(map['result']);
    if (key == null ||
        operation == null ||
        fingerprint == null ||
        at == null ||
        result.isEmpty) {
      return null;
    }
    return _OperationRecord(
      key: key,
      operation: operation,
      fingerprint: fingerprint,
      taskId: asText(map['taskId']),
      result: Map<String, Object?>.from(result),
      at: at,
    );
  }
}

class _SidecarState {
  final Map<String, OrchestrationMeta> tasks = {};
  final Map<String, _OperationRecord> operations = {};
}

/// Start/send/stop/retry orchestration over a [DeliveryTaskStore].
class TaskOrchestrator {
  TaskOrchestrator({
    required this.store,
    String? sessionId,
    String? file,
    ResourceBudget? budget,
    DateTime Function()? clock,
    String? defaultOwnerId,
    this.verifier,
    this.chainLength,
    bool autoRecover = true,
  }) : sessionId = sessionId ?? store.sessionId,
       file = file ?? orchestrationFileFor(store.file),
       budget = budget ?? ResourceBudget(),
       clock = clock ?? DateTime.now,
       defaultOwnerId =
           defaultOwnerId ?? sessionId ?? store.sessionId ?? 'local' {
    if (autoRecover) recover();
  }

  /// The orchestrator of an agent session, sharing its unified resource
  /// budget and delivery task store.
  factory TaskOrchestrator.forSession(
    AgentSession session, {
    ResourceBudget? budget,
    DateTime Function()? clock,
    TaskVerifier? verifier,
    bool autoRecover = true,
  }) => TaskOrchestrator(
    store: DeliveryTaskStore.forSession(session),
    sessionId: session.sessionId,
    budget: budget ?? session.resourceBudget,
    clock: clock,
    defaultOwnerId: session.sessionId,
    verifier: verifier,
    chainLength: () => session.store.chain.length,
    autoRecover: autoRecover,
  );

  /// Opens an orchestrator beside an explicit delivery store file.
  factory TaskOrchestrator.openFile(
    DeliveryTaskStore store, {
    String? file,
    String? sessionId,
    ResourceBudget? budget,
    DateTime Function()? clock,
    String? defaultOwnerId,
    TaskVerifier? verifier,
    int? Function()? chainLength,
    bool autoRecover = true,
  }) => TaskOrchestrator(
    store: store,
    file: file,
    sessionId: sessionId,
    budget: budget,
    clock: clock,
    defaultOwnerId: defaultOwnerId,
    verifier: verifier,
    chainLength: chainLength,
    autoRecover: autoRecover,
  );

  final DeliveryTaskStore store;
  final String? sessionId;
  final String file;
  final ResourceBudget budget;
  final DateTime Function() clock;
  final String defaultOwnerId;

  /// Current session chain length when the orchestrator is bound to an agent
  /// session; captured into a new task baseline so acceptance only audits
  /// the task's own window (not earlier conversation edits/tests).
  final int? Function()? chainLength;

  int? _baselineStartIndex() {
    try {
      return chainLength?.call();
    } on Object {
      return null;
    }
  }

  /// Trusted verification port; null in production until AC2 plugs in, in
  /// which case acceptance fails closed (`verifier_required`).
  TaskVerifier? verifier;

  final Map<String, ResourceLease> _leases = {};
  final Map<String, CancelToken> _tokens = {};
  final Map<String, Future<void> Function(OrchestratedTask, CancelToken)>
  _launchers = {};
  final Map<String, Map<int, void Function(String reason)>> _cancelHandlers =
      {};
  int _cancelHandlerSeq = 0;
  final Map<String, _PendingOperation> _inFlight = {};
  final Set<String> _notifiedCancel = {};
  int _tmpCounter = 0;

  static const int maxSidecarBytes = 1024 * 1024;
  static const int sidecarSchemaVersion = 1;

  /// `<delivery-state-file>.orchestration.json`, beside the delivery state.
  static String orchestrationFileFor(String deliveryFile) {
    const suffix = '.jsonl';
    final stem = deliveryFile.endsWith(suffix)
        ? deliveryFile.substring(0, deliveryFile.length - suffix.length)
        : deliveryFile;
    return '$stem.orchestration.json';
  }

  String get backupFile => '$file.bak';

  // --- Reads -------------------------------------------------------------------

  OrchestrationMeta? meta(String taskId, {bool synthesize = false}) {
    final state = _readState();
    final found = state.tasks[taskId];
    if (found != null) return found;
    if (!synthesize) return null;
    final task = store.task(taskId);
    if (task == null) return null;
    return _synthesizeMeta(task);
  }

  OrchestratedTask? task(String taskId) => _view(taskId);

  List<OrchestratedTask> tasks() {
    final view = store.load();
    final state = _readState();
    final out = <OrchestratedTask>[];
    for (final delivery in view.taskList) {
      final meta = state.tasks[delivery.taskId] ?? _synthesizeMeta(delivery);
      out.add(OrchestratedTask(task: delivery, meta: meta));
    }
    out.sort((a, b) => a.task.createdAt.compareTo(b.task.createdAt));
    return out;
  }

  List<OrchestratedTask> activeTasks() =>
      tasks().where((task) => !task.isTerminal).toList();

  /// Tasks ready to run once their dependencies and budget allow.
  List<OrchestratedTask> runnableTasks() {
    final all = tasks();
    final byId = {for (final task in all) task.taskId: task};
    return [
      for (final task in all)
        if (task.phase == DeliveryPhase.ready &&
            !_waitingForInput(task) &&
            _dependenciesSatisfied(task, byId))
          task,
    ];
  }

  List<String> dependenciesOf(String taskId) =>
      store.task(taskId)?.dependencies ?? const [];

  List<String> dependentsOf(String taskId) {
    final out = <String>[];
    for (final task in tasks()) {
      if (task.dependencies.contains(taskId)) out.add(task.taskId);
    }
    return out;
  }

  OrchestrationTree? tree(String taskId) {
    final all = tasks();
    final byId = {for (final task in all) task.taskId: task};
    final root = byId[taskId];
    if (root == null) return null;
    final children = <String, List<OrchestratedTask>>{};
    for (final task in all) {
      final parent = task.parentTaskId;
      if (parent != null) (children[parent] ??= []).add(task);
    }
    OrchestrationTree build(OrchestratedTask task, Set<String> seen) {
      if (!seen.add(task.taskId)) {
        return OrchestrationTree(task: task, children: const []);
      }
      return OrchestrationTree(
        task: task,
        children: [
          for (final child
              in children[task.taskId] ?? const <OrchestratedTask>[])
            build(child, seen),
        ],
      );
    }

    return build(root, {});
  }

  /// Checks the stored dependency graph for cycles.
  void validateGraph() {
    final view = store.load();
    final deps = {
      for (final task in view.taskList) task.taskId: [...task.dependencies],
    };
    final cycle = _findCycle(deps);
    if (cycle != null) {
      throw OrchestrationError(
        OrchestrationErrorCode.dependencyCycle,
        'dependency cycle: ${cycle.join(' -> ')}',
        details: {'path': cycle},
      );
    }
  }

  /// Reports the baseline problem of [taskId] as a stable code, or null
  /// when the baseline is usable and current.
  String? checkBaseline(String taskId) {
    final view = _view(taskId);
    if (view == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'orchestration task $taskId does not exist',
      );
    }
    return _baselineProblem(view);
  }

  /// Reports a file/worktree conflict between [files] in [worktreeRoot]
  /// and an existing active task, ignoring tasks that are dependency- or
  /// parent/child-related. Detection is limited to explicit declared file
  /// scopes and worktree roots (plus dependency/parent links): undeclared
  /// concurrent or external writes are NOT attributed or proven safe here
  /// (AC3 is not assumed to have solved external writers). AC3 independently
  /// marks overlapping/out-of-scope writes as unknown/incomplete and the
  /// completion gate consumes those gate parameters fail closed, so a shared
  /// worktree concurrency can never be accepted on this module's word. A
  /// task created with `checkConflicts:false` (app conversation handoffs,
  /// parallel sibling subagents) opts out of this explicit-scope check only,
  /// not of AC3/AC2 acceptance.
  String? checkConflicts({
    required String worktreeRoot,
    required List<String> files,
    List<String> dependencies = const [],
    String? parentTaskId,
    String? ignoreTaskId,
  }) {
    final all = tasks();
    final root = _canonicalPath(worktreeRoot);
    final normalizedFiles = {for (final file in files) _canonicalPath(file)};
    for (final other in all) {
      if (other.taskId == ignoreTaskId || other.isTerminal) continue;
      if (other.taskId == parentTaskId) continue;
      if (parentTaskId != null &&
          _isAncestorParent(other.taskId, parentTaskId, all)) {
        continue;
      }
      // A task below this one in the parent tree (or one that depends on
      // this task) is sequential, not a concurrent conflict: remember the
      // downstream dependent is also waiting on this task to finish.
      if (ignoreTaskId != null &&
          _isAncestorParent(ignoreTaskId, other.taskId, all)) {
        continue;
      }
      if (_relatedDependencies(
        dependencies,
        other.taskId,
        all,
        proposedTaskId: ignoreTaskId,
      )) {
        continue;
      }
      if (parentTaskId != null &&
          _relatedParent(other.taskId, parentTaskId, all)) {
        continue;
      }
      if (_canonicalPath(other.worktreeRoot) == root) {
        throw OrchestrationError(
          OrchestrationErrorCode.sharedWorktree,
          'worktree $worktreeRoot is already used by active task '
          '${other.taskId}',
          details: {
            'worktreeRoot': worktreeRoot,
            'conflictingTaskId': other.taskId,
          },
        );
      }
      final overlap = {
        for (final file in other.files)
          if (normalizedFiles.contains(_canonicalPath(file))) file,
      };
      if (overlap.isNotEmpty) {
        throw OrchestrationError(
          OrchestrationErrorCode.fileConflict,
          'declared files overlap with active task ${other.taskId}: '
          '${overlap.join(', ')}',
          details: {
            'files': overlap.toList()..sort(),
            'conflictingTaskId': other.taskId,
          },
        );
      }
    }
    return null;
  }

  // --- Start / create -----------------------------------------------------------

  /// Starts (creating if needed) a task, idempotently keyed by
  /// [idempotencyKey]. Repeating the same operation returns the same task
  /// without creating another task, event, dispatch or lease.
  ///
  /// A task whose dependencies are not yet accepted/done stays `ready` and
  /// is reported as `waiting`; one whose dependencies or budget keep it
  /// from starting is reported as `queued`. [launch] is invoked once when
  /// the task actually enters `running`.
  Future<OrchestrationResult> start({
    required String acceptanceCriteria,
    required String idempotencyKey,
    String userWords = '',
    String? taskId,
    List<String> dependencies = const [],
    List<String> files = const [],
    String? parentTaskId,
    String? ownerId,
    String? cwd,
    DeliveryBaseline? baseline,
    DeliveryWorktree? worktree,
    DeliveryBudget? repairBudget,
    DeliveryBudget? deployBudget,
    Duration? timeout,
    int? maxAttempts,
    bool checkConflicts = true,
    bool autoStart = true,
    bool awaitLaunch = false,
    String? origin,
    Future<void> Function(OrchestratedTask, CancelToken)? launch,
  }) async {
    final key = _requireKey(idempotencyKey);
    final chosenOwner = ownerId ?? defaultOwnerId;
    final fingerprint = _fingerprint({
      'op': 'start',
      'ac': acceptanceCriteria.trim(),
      'userWords': userWords.trim(),
      'taskId': taskId,
      'dependencies': [...dependencies]..sort(),
      'files': [...files]..sort(),
      'parentTaskId': parentTaskId,
      'ownerId': chosenOwner,
      'cwd': cwd,
      'timeoutMs': timeout?.inMilliseconds,
      'checkConflicts': checkConflicts,
      'autoStart': autoStart,
      'origin': origin,
      'baseline': _baselineFingerprint(baseline),
      'worktree': worktree?.toJson(),
      'repairBudget': repairBudget?.toJson(),
      'deployBudget': deployBudget?.toJson(),
      'maxAttempts': maxAttempts,
    });
    return _singleFlight(key, 'start', fingerprint, () async {
      final replay = _replayOperation(key, 'start', fingerprint);
      if (replay != null) return replay;

      final storeView = store.load();
      _rejectUntrusted(storeView);
      final existingTask = taskId == null ? null : storeView.tasks[taskId];
      if (existingTask != null) {
        // Starting a task that already exists (for example created as a
        // draft or re-dispatched): never create a second task.
        return _startExistingLocked(
          existingTask.taskId,
          key: key,
          operation: 'start',
          fingerprint: fingerprint,
          launch: launch,
          checkBaselineNow: true,
          requesterId: chosenOwner,
          awaitLaunch: awaitLaunch,
        );
      }

      final ac = sanitizeDeliveryText(acceptanceCriteria);
      if (ac.trim().isEmpty) {
        throw const OrchestrationError(
          OrchestrationErrorCode.invalidInput,
          'acceptanceCriteria must not be empty',
        );
      }
      final effectiveTaskId =
          taskId ??
          'task_${sha256.convert(utf8.encode('$chosenOwner:$key')).toString().substring(0, 16)}';
      if (storeView.tasks.containsKey(effectiveTaskId)) {
        return _startExistingLocked(
          effectiveTaskId,
          key: key,
          operation: 'start',
          fingerprint: fingerprint,
          launch: launch,
          checkBaselineNow: true,
          requesterId: chosenOwner,
          awaitLaunch: awaitLaunch,
        );
      }
      final deps = <String>[];
      for (final raw in dependencies) {
        final dep = raw.trim();
        if (dep.isEmpty) {
          throw const OrchestrationError(
            OrchestrationErrorCode.invalidInput,
            'dependency ids must not be empty',
          );
        }
        if (dep == effectiveTaskId) {
          throw const OrchestrationError(
            OrchestrationErrorCode.dependencyCycle,
            'a task cannot depend on itself',
          );
        }
        if (!deps.contains(dep)) deps.add(dep);
      }

      // Parent linkage.
      OrchestrationMeta? parentMeta;
      if (parentTaskId != null) {
        final parent = storeView.tasks[parentTaskId];
        if (parent == null) {
          throw OrchestrationError(
            OrchestrationErrorCode.taskNotFound,
            'parent task $parentTaskId does not exist',
          );
        }
        parentMeta =
            _readState().tasks[parentTaskId] ?? _synthesizeMeta(parent);
        if (parentMeta.ownerId != chosenOwner) {
          throw OrchestrationError(
            OrchestrationErrorCode.notOwned,
            'parent task $parentTaskId belongs to ${parentMeta.ownerId}',
          );
        }
      }

      // DAG cycle detection including the prospective task.
      final graph = <String, List<String>>{
        for (final task in storeView.taskList)
          task.taskId: [...task.dependencies],
        effectiveTaskId: deps,
      };
      final cycle = _findCycle(graph);
      if (cycle != null) {
        throw OrchestrationError(
          OrchestrationErrorCode.dependencyCycle,
          'dependency cycle: ${cycle.join(' -> ')}',
          details: {'path': cycle, 'taskId': effectiveTaskId},
        );
      }

      // Baseline / worktree resolution and stale/unusable baseline refusal.
      final effectiveCwd = cwd ?? worktree?.root ?? parentMeta?.cwd;
      final effectiveBaseline =
          baseline ??
          (effectiveCwd == null
              ? null
              : DeliveryBaseline.capture(
                  cwd: effectiveCwd,
                  source: 'orchestrator',
                  startIndex: _baselineStartIndex(),
                ));
      if (effectiveBaseline == null) {
        throw const OrchestrationError(
          OrchestrationErrorCode.invalidInput,
          'baseline or cwd is required to create a task',
        );
      }
      if (!effectiveBaseline.usable) {
        throw OrchestrationError(
          OrchestrationErrorCode.staleBaseline,
          'baseline is not usable (${effectiveBaseline.status.wire}'
          '${effectiveBaseline.issues.isEmpty ? '' : ': ${effectiveBaseline.issues.join(', ')}'})',
          details: {
            'status': effectiveBaseline.status.wire,
            'issues': [...effectiveBaseline.issues],
          },
        );
      }
      final effectiveWorktree =
          worktree ??
          effectiveBaseline.worktree ??
          (effectiveCwd == null
              ? null
              : DeliveryWorktree.resolve(effectiveCwd));
      if (effectiveWorktree == null) {
        throw const OrchestrationError(
          OrchestrationErrorCode.invalidInput,
          'worktree is required to create a task',
        );
      }
      if (effectiveBaseline.worktree case final baselineWt?) {
        if (_canonicalPath(baselineWt.root) !=
                _canonicalPath(effectiveWorktree.root) ||
            baselineWt.version != effectiveWorktree.version) {
          throw OrchestrationError(
            OrchestrationErrorCode.staleBaseline,
            'baseline worktree $baselineWt does not match task worktree '
            '$effectiveWorktree',
            details: {
              'baselineWorktree': baselineWt.toJson(),
              'worktree': effectiveWorktree.toJson(),
            },
          );
        }
      }
      final root = _canonicalPath(effectiveWorktree.root);
      final normalizedFiles = _normalizeFiles(files, root);
      if (checkConflicts) {
        this.checkConflicts(
          worktreeRoot: root,
          files: normalizedFiles,
          dependencies: deps,
          parentTaskId: parentTaskId,
          ignoreTaskId: effectiveTaskId,
        );
      }

      final created = sanitizeDeliveryText(nowIso(), maxChars: 80);
      final write = store.createTask(
        acceptanceCriteria: ac,
        userWords: userWords.trim().isEmpty ? ac : userWords,
        idempotencyKey: key,
        actor: DeliveryActor.host,
        sessionId: sessionId,
        taskId: effectiveTaskId,
        dependencies: deps,
        origin: origin ?? 'orchestrator',
        baseline: effectiveBaseline,
        worktree: effectiveWorktree,
        cwd: effectiveCwd,
        repairBudget: repairBudget,
        deployBudget: deployBudget,
        createdAt: created,
      );
      final delivery = write.task;
      final meta = OrchestrationMeta(
        taskId: delivery.taskId,
        parentTaskId: parentTaskId,
        rootTaskId: parentTaskId == null
            ? delivery.taskId
            : (parentMeta?.rootTaskId ?? parentTaskId),
        ownerId: chosenOwner,
        files: normalizedFiles,
        cwd: effectiveCwd ?? root,
        worktreeRoot: root,
        worktreeVersion: effectiveWorktree.version,
        capturedBaseline: baseline == null,
        enforceConflicts: checkConflicts,
        timeoutMs: timeout?.inMilliseconds,
        attempt: 1,
        maxAttempts:
            maxAttempts ?? ((repairBudget ?? delivery.repairBudget).limit + 1),
        createdAt: delivery.createdAt,
        updatedAt: nowIso(),
      );
      _saveMeta(meta);
      if (launch != null) _launchers[delivery.taskId] = launch;
      if (!autoStart) {
        final result = OrchestrationResult(
          operation: 'start',
          status: 'waiting',
          task: _view(delivery.taskId),
          duplicate: write.duplicate,
          message: 'created; not started yet',
        );
        _recordOperation(
          key: key,
          operation: 'start',
          fingerprint: fingerprint,
          taskId: delivery.taskId,
          result: result.toJson(),
        );
        return result;
      }
      return _scheduleAndStart(
        delivery.taskId,
        operation: 'start',
        key: key,
        fingerprint: fingerprint,
        createdTask: !write.duplicate,
        writeDuplicate: write.duplicate,
        awaitLaunch: awaitLaunch,
      );
    });
  }

  /// Starts an existing task that was created by [start] (or by AC1) in
  /// `ready`/`draft`, registering [launch] for when it runs. Idempotent:
  /// running/terminal phases return the current state without new events.
  Future<OrchestrationResult> startTask(
    String taskId, {
    required String idempotencyKey,
    String? requesterId,
    bool awaitLaunch = false,
    Future<void> Function(OrchestratedTask, CancelToken)? launch,
  }) async {
    final key = _requireKey(idempotencyKey);
    final fingerprint = _fingerprint({
      'op': 'start_existing',
      'taskId': taskId,
      'requesterId': requesterId ?? defaultOwnerId,
      'awaitLaunch': awaitLaunch,
    });
    return _singleFlight(key, 'start', fingerprint, () async {
      final replay = _replayOperation(key, 'start', fingerprint);
      if (replay != null) return replay;
      return _startExistingLocked(
        taskId,
        key: key,
        operation: 'start',
        fingerprint: fingerprint,
        launch: launch,
        checkBaselineNow: true,
        requesterId: requesterId ?? defaultOwnerId,
        awaitLaunch: awaitLaunch,
      );
    });
  }

  Future<OrchestrationResult> _startExistingLocked(
    String taskId, {
    required String key,
    required String operation,
    required String fingerprint,
    Future<void> Function(OrchestratedTask, CancelToken)? launch,
    required bool checkBaselineNow,
    required String requesterId,
    bool awaitLaunch = false,
  }) async {
    var existing = store.task(taskId);
    if (existing == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'task $taskId does not exist',
      );
    }
    final state = _readState();
    final currentMeta = state.tasks[taskId] ?? _synthesizeMeta(existing);
    if (currentMeta.ownerId != requesterId) {
      throw OrchestrationError(
        OrchestrationErrorCode.notOwned,
        'task $taskId belongs to ${currentMeta.ownerId}, not $requesterId',
        details: {
          'taskId': taskId,
          'ownerId': currentMeta.ownerId,
          'requesterId': requesterId,
        },
      );
    }
    if (launch != null) _launchers[taskId] = launch;
    switch (existing.phase) {
      case DeliveryPhase.running:
      case DeliveryPhase.verify:
      case DeliveryPhase.accepted:
      case DeliveryPhase.releaseReady:
      case DeliveryPhase.deploying:
        final replayResult = OrchestrationResult(
          operation: operation,
          status: 'running',
          task: _view(taskId),
          duplicate: true,
          message: 'task is already ${existing.phase.wire}',
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: replayResult.toJson(),
        );
        return replayResult;
      case DeliveryPhase.waitingInput:
        final replayResult = OrchestrationResult(
          operation: operation,
          status: 'waiting_input',
          task: _view(taskId),
          duplicate: true,
          message: 'task waits on input',
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: replayResult.toJson(),
        );
        return replayResult;
      case DeliveryPhase.done:
      case DeliveryPhase.failed:
      case DeliveryPhase.cancelled:
        throw OrchestrationError(
          OrchestrationErrorCode.taskTerminal,
          'task $taskId is already terminal (${existing.phase.wire})',
          details: {'phase': existing.phase.wire},
        );
      case DeliveryPhase.draft:
        final moved = store
            .transition(
              taskId: taskId,
              to: DeliveryPhase.ready,
              actor: DeliveryActor.host,
              idempotencyKey: 'orch:draft-ready:$taskId',
              reason: 'orchestration start',
            )
            .task;
        existing = moved;
      case DeliveryPhase.ready:
        break;
    }
    if (currentMeta.parentTaskId case final parentId?) {
      final parent = store.task(parentId);
      if (parent != null && parent.isTerminal) {
        final failed = await _failTaskInternal(
          taskId,
          code: parent.phase == DeliveryPhase.cancelled
              ? OrchestrationFailureCode.parentCancelled
              : OrchestrationFailureCode.parentFailed,
          reason: 'parent task $parentId is ${parent.phase.wire}',
          propagate: true,
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: failed.toJson(),
        );
        return failed;
      }
    }
    return _scheduleAndStart(
      taskId,
      operation: operation,
      key: key,
      fingerprint: fingerprint,
      createdTask: false,
      writeDuplicate: false,
      checkBaselineNow: checkBaselineNow,
      awaitLaunch: awaitLaunch,
    );
  }

  Future<OrchestrationResult> _scheduleAndStart(
    String taskId, {
    required String operation,
    required String key,
    required String fingerprint,
    required bool createdTask,
    required bool writeDuplicate,
    bool checkBaselineNow = true,
    bool awaitLaunch = false,
  }) async {
    final view = store.load();
    final byId = {for (final task in view.taskList) task.taskId: task};
    final delivery = byId[taskId]!;
    if (delivery.phase != DeliveryPhase.ready) {
      final result = OrchestrationResult(
        operation: operation,
        status: delivery.phase == DeliveryPhase.draft
            ? 'waiting'
            : delivery.phase.wire,
        task: _view(taskId),
        duplicate: writeDuplicate || !createdTask,
      );
      _recordOperation(
        key: key,
        operation: operation,
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    }

    final meta = _readState().tasks[taskId] ?? _synthesizeMeta(delivery);
    if (meta.parentTaskId case final parentId?) {
      final parent = byId[parentId];
      if (parent != null && parent.isTerminal) {
        final failed = await _failTaskInternal(
          taskId,
          code: parent.phase == DeliveryPhase.cancelled
              ? OrchestrationFailureCode.parentCancelled
              : OrchestrationFailureCode.parentFailed,
          reason: 'parent task $parentId is ${parent.phase.wire}',
          propagate: true,
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: failed.toJson(),
        );
        return failed;
      }
    }
    // Dependencies: failed/cancelled propagate; pending/missing wait.
    for (final depId in delivery.dependencies) {
      final dep = byId[depId];
      if (dep == null) continue;
      if (dep.phase == DeliveryPhase.failed ||
          dep.phase == DeliveryPhase.cancelled) {
        final failed = await _failTaskInternal(
          taskId,
          code: dep.phase == DeliveryPhase.cancelled
              ? OrchestrationFailureCode.dependencyCancelled
              : OrchestrationFailureCode.dependencyFailed,
          reason: 'dependency $depId is ${dep.phase.wire}',
          propagate: true,
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: failed.toJson(),
        );
        return failed;
      }
    }
    final waiting = [
      for (final depId in delivery.dependencies)
        if (!_dependencySatisfied(byId[depId])) depId,
    ];
    if (waiting.isNotEmpty) {
      final result = OrchestrationResult(
        operation: operation,
        status: 'waiting',
        task: _view(taskId),
        duplicate: writeDuplicate || !createdTask,
        message: 'waiting on dependencies: ${waiting.join(', ')}',
        details: {'waitingFor': waiting},
      );
      _recordOperation(
        key: key,
        operation: operation,
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    }

    final currentMeta = _readState().tasks[taskId] ?? _synthesizeMeta(delivery);
    if (checkBaselineNow) {
      final problem = _baselineProblem(
        OrchestratedTask(task: delivery, meta: currentMeta),
      );
      if (problem != null) {
        final failed = await _failTaskInternal(
          taskId,
          code: OrchestrationFailureCode.staleBaseline,
          reason: problem,
          propagate: true,
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: failed.toJson(),
        );
        return failed;
      }
    }
    // Conflicts may have appeared since creation (unless this task's scope
    // explicitly opts out, e.g. conversation handoffs/parallel siblings).
    if (currentMeta.enforceConflicts) {
      try {
        checkConflicts(
          worktreeRoot: currentMeta.worktreeRoot,
          files: currentMeta.files,
          dependencies: delivery.dependencies,
          parentTaskId: currentMeta.parentTaskId,
          ignoreTaskId: taskId,
        );
      } on OrchestrationError catch (error) {
        final failed = await _failTaskInternal(
          taskId,
          code: error.code,
          reason: error.message,
          propagate: true,
        );
        _recordOperation(
          key: key,
          operation: operation,
          fingerprint: fingerprint,
          taskId: taskId,
          result: failed.toJson(),
        );
        return failed;
      }
    }

    // Unified resource budget: one slot per task (resource key) shared
    // with its subagent/background work and single-flight callers.
    final lease = _leaseFor(
      taskId: taskId,
      ownerId: currentMeta.ownerId,
      kind: 'task',
    );
    if (lease == null) {
      final result = OrchestrationResult(
        operation: operation,
        status: 'queued',
        task: _view(taskId),
        duplicate: writeDuplicate || !createdTask,
        message:
            'queued: resource budget in use '
            '(${budget.active}/${budget.totalLimit})',
        details: {'budget': budget.snapshot().toJson()},
      );
      _recordOperation(
        key: key,
        operation: operation,
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    }
    final now = nowIso();
    final deadline = currentMeta.timeoutMs == null
        ? null
        : clock().millisecondsSinceEpoch + currentMeta.timeoutMs!;
    DeliveryTaskWriteResult write;
    var keepLease = false;
    try {
      write = store.transition(
        taskId: taskId,
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'orch:start:$taskId',
        reason: 'orchestration start',
      );
      _saveMeta(
        currentMeta.copyWith(
          deadlineAt: deadline,
          clearRemaining: true,
          clearWaiting: true,
          updatedAt: now,
        ),
      );
      keepLease = true;
    } finally {
      if (!keepLease) _releaseLease(taskId);
    }
    var result = OrchestrationResult(
      operation: operation,
      status: 'started',
      task: _view(taskId),
      duplicate: write.duplicate || writeDuplicate || !createdTask,
      eventId: write.eventId,
    );
    _recordOperation(
      key: key,
      operation: operation,
      fingerprint: fingerprint,
      taskId: taskId,
      result: result.toJson(),
    );
    if (awaitLaunch) {
      await _invokeLauncher(taskId);
      final after = _view(taskId);
      if (after != null && after.isTerminal) {
        result = OrchestrationResult(
          operation: operation,
          status: after.phase.wire,
          task: after,
          duplicate: result.duplicate,
          eventId: result.eventId,
          message: after.finalReason,
        );
      } else if (after != null) {
        result = OrchestrationResult(
          operation: operation,
          status: result.status,
          task: after,
          duplicate: result.duplicate,
          eventId: result.eventId,
          message: result.message,
          details: result.details,
        );
      }
      // The awaited launch can fail and settle the task terminal. The
      // receipt is rewritten so an idempotent replay returns the same
      // terminal outcome as the first call (R10).
      _recordOperation(
        key: key,
        operation: operation,
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
    } else {
      unawaited(_invokeLauncher(taskId));
    }
    return result;
  }

  // --- Send ---------------------------------------------------------------------

  /// Sends [message] to a task idempotently. The same key and payload
  /// replays the first result without delivering again; the same key with
  /// a different payload is refused. A task waiting on input is not
  /// disturbed.
  Future<OrchestrationResult> send({
    required String taskId,
    required String idempotencyKey,
    required String message,
    String? requesterId,
    Future<void> Function(OrchestratedTask task, String message)? deliver,
  }) async {
    final key = _requireKey(idempotencyKey);
    final fingerprint = _fingerprint({
      'op': 'send',
      'taskId': taskId,
      'message': message,
      'requesterId': requesterId ?? defaultOwnerId,
    });
    return _singleFlight(key, 'send', fingerprint, () async {
      final replay = _replayOperation(key, 'send', fingerprint);
      if (replay != null) return replay;
      final view = _view(taskId);
      if (view == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      final requester = requesterId ?? defaultOwnerId;
      if (view.ownerId != requester) {
        throw OrchestrationError(
          OrchestrationErrorCode.notOwned,
          'task $taskId belongs to ${view.ownerId}, not $requester',
          details: {
            'taskId': taskId,
            'ownerId': view.ownerId,
            'requesterId': requester,
          },
        );
      }
      if (view.isTerminal) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskTerminal,
          'task $taskId is terminal (${view.phase.wire})',
          details: {'phase': view.phase.wire},
        );
      }
      if (view.phase == DeliveryPhase.waitingInput) {
        final result = OrchestrationResult(
          operation: 'send',
          status: 'not_sent',
          task: view,
          message: 'not delivered: task waits on input',
          details: {'reason': 'waiting_input'},
        );
        _recordOperation(
          key: key,
          operation: 'send',
          fingerprint: fingerprint,
          taskId: taskId,
          result: result.toJson(),
        );
        return result;
      }
      if (deliver != null) {
        // Record the attempt before any side effect. A crash or a failure
        // after delivery starts leaves the receipt indeterminate, so the
        // same key never delivers a second time; an explicit
        // [OrchestrationDeliveryRejected] proves nothing was sent and
        // removes the receipt so a later retry may deliver.
        _recordOperation(
          key: key,
          operation: 'send',
          fingerprint: fingerprint,
          taskId: taskId,
          result: {
            'operation': 'send',
            'status': 'delivering',
            'duplicate': false,
            'taskId': taskId,
          },
        );
        try {
          await deliver(view, message);
        } on OrchestrationDeliveryRejected {
          _deleteOperation(key);
          rethrow;
        } on Object catch (error) {
          _recordOperation(
            key: key,
            operation: 'send',
            fingerprint: fingerprint,
            taskId: taskId,
            result: {
              'operation': 'send',
              'status': 'delivery_indeterminate',
              'duplicate': false,
              'taskId': taskId,
              'message': '$error',
            },
          );
          rethrow;
        }
      }
      final result = OrchestrationResult(
        operation: 'send',
        status: 'sent',
        task: _view(taskId),
        message: 'message delivered',
      );
      _recordOperation(
        key: key,
        operation: 'send',
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    });
  }

  // --- Stop / cancel ------------------------------------------------------------

  /// Cancels one owned task, idempotently. Cancel cascades to child tasks
  /// (including queued ones) and marks dependency dependents failed; it
  /// never touches a task owned by someone else, nor any process not bound
  /// to an owned task.
  Future<OrchestrationResult> stop({
    required String taskId,
    required String idempotencyKey,
    String reason = 'stopped by host',
    String? requesterId,
    bool cascadeChildren = true,
  }) async {
    final key = _requireKey(idempotencyKey);
    final fingerprint = _fingerprint({
      'op': 'stop',
      'taskId': taskId,
      'reason': reason.trim(),
      'requesterId': requesterId ?? defaultOwnerId,
      'cascade': cascadeChildren,
    });
    return _singleFlight(key, 'stop', fingerprint, () async {
      final replay = _replayOperation(key, 'stop', fingerprint);
      if (replay != null) return replay;
      final view = _view(taskId);
      if (view == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      final requester = requesterId ?? defaultOwnerId;
      if (view.ownerId != requester) {
        throw OrchestrationError(
          OrchestrationErrorCode.notOwned,
          'task $taskId belongs to ${view.ownerId}, not $requester',
          details: {
            'taskId': taskId,
            'ownerId': view.ownerId,
            'requesterId': requester,
          },
        );
      }
      if (view.isTerminal) {
        final result = OrchestrationResult(
          operation: 'stop',
          status: view.phase == DeliveryPhase.cancelled
              ? 'cancelled'
              : 'terminal',
          task: view,
          duplicate: true,
          message: 'task is already ${view.phase.wire}',
        );
        _recordOperation(
          key: key,
          operation: 'stop',
          fingerprint: fingerprint,
          taskId: taskId,
          result: result.toJson(),
        );
        return result;
      }
      final children = cascadeChildren
          ? _descendantTaskIds(taskId)
          : const <String>[];
      // Children (deepest first) are cancelled before the parent, and
      // dependents are propagated only after every owned descendant is
      // already explicitly cancelled: a child that also depends on its
      // parent must end as parent_cancelled, not dependency_cancelled.
      final cancelledIds = <String>[...children.reversed, taskId];
      String? eventId;
      for (final id in cancelledIds) {
        final current = _view(id);
        if (current == null || current.isTerminal) continue;
        final why = id == taskId
            ? reason
            : '${OrchestrationFailureCode.parentCancelled}:$taskId';
        final write = store.cancelTask(
          taskId: id,
          reason: why,
          actor: DeliveryActor.host,
          idempotencyKey: id == taskId
              ? 'orch:stop:$taskId:$key'
              : 'orch:parentcancel:$id:$taskId',
        );
        if (id == taskId) eventId = write.eventId;
        _releaseLease(id);
        _saveMeta(
          _readState().tasks[id]?.copyWith(
                clearDeadline: true,
                clearWaiting: true,
                lastFailureCode: id == taskId
                    ? null
                    : OrchestrationFailureCode.parentCancelled,
                lastFailureReason: why,
                updatedAt: nowIso(),
              ) ??
              _synthesizeMeta(write.task),
        );
        _cancelBoundWork(id, why);
      }
      for (final id in cancelledIds) {
        await _propagateDependents(id, cancelled: true);
      }
      final result = OrchestrationResult(
        operation: 'stop',
        status: 'cancelled',
        task: _view(taskId),
        eventId: eventId,
        message: reason,
        details: {
          'cancelledTaskIds': [
            for (final id in cancelledIds)
              if (store.task(id)?.phase == DeliveryPhase.cancelled) id,
          ],
        },
      );
      _recordOperation(
        key: key,
        operation: 'stop',
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    });
  }

  // --- Retry --------------------------------------------------------------------

  /// Retries a failed or cancelled task as a new attempt linked by
  /// `retryOf`/`rootTaskId`, keeping the acceptance criteria and user words.
  /// Idempotent by [idempotencyKey] and bounded by the task's repair budget.
  Future<OrchestrationResult> retry({
    required String taskId,
    required String idempotencyKey,
    String? ownerId,
    String? cwd,
    DeliveryBaseline? baseline,
    Duration? timeout,
    bool awaitLaunch = false,
    Future<void> Function(OrchestratedTask, CancelToken)? launch,
  }) async {
    final key = _requireKey(idempotencyKey);
    final fingerprint = _fingerprint({
      'op': 'retry',
      'taskId': taskId,
      'ownerId': ownerId ?? defaultOwnerId,
      'cwd': cwd,
      'baseline': _baselineFingerprint(baseline),
      'timeoutMs': timeout?.inMilliseconds,
      'awaitLaunch': awaitLaunch,
    });
    return _singleFlight(key, 'retry', fingerprint, () async {
      final replay = _replayOperation(key, 'retry', fingerprint);
      if (replay != null) return replay;
      final original = _view(taskId);
      if (original == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      final requester = ownerId ?? defaultOwnerId;
      if (original.ownerId != requester) {
        throw OrchestrationError(
          OrchestrationErrorCode.notOwned,
          'task $taskId belongs to ${original.ownerId}, not $requester',
        );
      }
      if (original.phase != DeliveryPhase.failed &&
          original.phase != DeliveryPhase.cancelled) {
        throw OrchestrationError(
          OrchestrationErrorCode.illegalTransition,
          'only a failed or cancelled task may be retried '
          '(phase ${original.phase.wire})',
          details: {'phase': original.phase.wire},
        );
      }
      final attempt = original.attempt + 1;
      if (attempt > original.maxAttempts) {
        throw OrchestrationError(
          OrchestrationErrorCode.retryLimit,
          'retry limit reached for $taskId '
          '(${original.attempt}/${original.maxAttempts} attempts)',
          details: {
            'attempt': original.attempt,
            'maxAttempts': original.maxAttempts,
          },
        );
      }
      final retryId = '${taskId}_retry_$attempt';
      final storeView = store.load();
      _rejectUntrusted(storeView);
      final rootId = original.meta.rootTaskId ?? taskId;
      final effectiveCwd = cwd ?? original.meta.cwd;
      final existing = storeView.tasks[retryId];
      if (existing != null) {
        // Crash between task creation and operation receipt: adopt it and
        // drive it through scheduling instead of leaving it stuck ready.
        var meta = _readState().tasks[retryId];
        if (meta == null) {
          meta = OrchestrationMeta(
            taskId: retryId,
            parentTaskId: original.parentTaskId,
            retryOf: taskId,
            rootTaskId: rootId,
            ownerId: original.ownerId,
            files: original.files,
            cwd: effectiveCwd,
            worktreeRoot: original.meta.worktreeRoot,
            worktreeVersion: original.task.worktree.version,
            capturedBaseline: original.meta.capturedBaseline,
            enforceConflicts: original.meta.enforceConflicts,
            timeoutMs: original.meta.timeoutMs,
            attempt: attempt,
            maxAttempts: original.maxAttempts,
            createdAt: existing.createdAt,
            updatedAt: nowIso(),
          );
          _saveMeta(meta);
        }
        if (launch != null) _launchers[retryId] = launch;
        if (existing.phase == DeliveryPhase.ready ||
            existing.phase == DeliveryPhase.draft) {
          final scheduled = await _scheduleAndStart(
            retryId,
            operation: 'retry',
            key: key,
            fingerprint: fingerprint,
            createdTask: false,
            writeDuplicate: true,
            awaitLaunch: awaitLaunch,
          );
          final result = OrchestrationResult(
            operation: 'retry',
            status:
                scheduled.status == 'started' ||
                    scheduled.status == 'queued' ||
                    scheduled.status == 'waiting' ||
                    scheduled.status == 'failed'
                ? 'retried'
                : scheduled.status,
            task: scheduled.task,
            duplicate: true,
            eventId: scheduled.eventId,
            message: scheduled.message,
            details: {
              ...scheduled.details,
              'retryOf': taskId,
              'attempt': attempt,
              'startStatus': scheduled.status,
            },
          );
          _recordOperation(
            key: key,
            operation: 'retry',
            fingerprint: fingerprint,
            taskId: retryId,
            result: result.toJson(),
          );
          return result;
        }
        final view = _view(retryId)!;
        final result = OrchestrationResult(
          operation: 'retry',
          status: 'retried',
          task: view,
          duplicate: true,
          details: {'retryOf': taskId, 'attempt': attempt},
        );
        _recordOperation(
          key: key,
          operation: 'retry',
          fingerprint: fingerprint,
          taskId: retryId,
          result: result.toJson(),
        );
        return result;
      }
      // Conservative retry baseline: reuse the original baseline unless
      // the host explicitly supplies a new one; never silently refresh a
      // stale baseline by re-capturing the current worktree.
      final DeliveryBaseline effectiveBaseline =
          baseline ?? original.task.baseline;
      if (!effectiveBaseline.usable) {
        throw OrchestrationError(
          OrchestrationErrorCode.staleBaseline,
          'retry baseline is not usable (${effectiveBaseline.status.wire})',
        );
      }
      final budgetLimit = original.task.repairBudget.limit;
      final used = (attempt - 1).clamp(0, budgetLimit);
      final deps = original.dependencies;
      final graph = <String, List<String>>{
        for (final task in storeView.taskList)
          if (task.taskId != retryId) task.taskId: [...task.dependencies],
        retryId: [...deps],
      };
      final cycle = _findCycle(graph);
      if (cycle != null) {
        throw OrchestrationError(
          OrchestrationErrorCode.dependencyCycle,
          'dependency cycle on retry: ${cycle.join(' -> ')}',
        );
      }
      final write = store.createTask(
        acceptanceCriteria: original.task.acceptanceCriteria,
        userWords: original.task.userWords,
        idempotencyKey: 'orch:retry:$key',
        actor: DeliveryActor.host,
        sessionId: sessionId,
        taskId: retryId,
        dependencies: deps,
        origin: 'orchestrator_retry',
        baseline: effectiveBaseline,
        worktree: original.task.worktree,
        cwd: effectiveCwd,
        repairBudget: DeliveryBudget(limit: budgetLimit, used: used),
        deployBudget: original.task.deployBudget,
      );
      final delivery = write.task;
      final meta = OrchestrationMeta(
        taskId: retryId,
        parentTaskId: original.parentTaskId,
        retryOf: taskId,
        rootTaskId: rootId,
        ownerId: original.ownerId,
        files: original.files,
        cwd: effectiveCwd,
        worktreeRoot: original.meta.worktreeRoot,
        worktreeVersion: original.task.worktree.version,
        capturedBaseline: baseline == null
            ? original.meta.capturedBaseline
            : true,
        enforceConflicts: original.meta.enforceConflicts,
        timeoutMs: timeout?.inMilliseconds ?? original.meta.timeoutMs,
        attempt: attempt,
        maxAttempts: original.maxAttempts,
        createdAt: delivery.createdAt,
        updatedAt: nowIso(),
      );
      _saveMeta(meta);
      if (launch != null) {
        _launchers[retryId] = launch;
      } else if (_launchers[taskId] != null) {
        _launchers[retryId] = _launchers[taskId]!;
      }
      // The retry replaces the original in the tree: any descendants that
      // depended on the original were failed with it and stay explicit.
      final scheduled = await _scheduleAndStart(
        retryId,
        operation: 'retry',
        key: key,
        fingerprint: fingerprint,
        createdTask: !write.duplicate,
        writeDuplicate: write.duplicate,
        awaitLaunch: awaitLaunch,
      );
      final result = OrchestrationResult(
        operation: 'retry',
        status:
            scheduled.status == 'started' ||
                scheduled.status == 'queued' ||
                scheduled.status == 'waiting' ||
                scheduled.status == 'failed'
            ? 'retried'
            : scheduled.status,
        task: scheduled.task,
        duplicate: scheduled.duplicate,
        eventId: scheduled.eventId,
        message: scheduled.message,
        details: {
          ...scheduled.details,
          'retryOf': taskId,
          'attempt': attempt,
          'startStatus': scheduled.status,
        },
      );
      _recordOperation(
        key: key,
        operation: 'retry',
        fingerprint: fingerprint,
        taskId: retryId,
        result: result.toJson(),
      );
      return result;
    });
  }

  // --- Completion / failure -----------------------------------------------------

  /// Records successful completion of a running task: it moves to `verify`
  /// (never directly to `done`). With [accept] it also settles
  /// `verify -> accepted` as the verifier actor; acceptance still fails
  /// closed when AC1's baseline/store guard rejects it. Dependents are
  /// pumped when the task becomes accepted.
  Future<OrchestrationResult> complete({
    required String taskId,
    String? idempotencyKey,
    bool accept = false,
    String? reason,
    String? summary,
    String? requesterId,
    List<DeliveryEvidenceRef> evidenceRefs = const [],
  }) async {
    final key = _requireKey(idempotencyKey ?? 'orch:complete:$taskId');
    final requester = requesterId ?? defaultOwnerId;
    final fingerprint = _fingerprint({
      'op': 'complete',
      'taskId': taskId,
      'accept': accept,
      'reason': reason ?? '',
      'summary': summary ?? '',
      'requesterId': requester,
    });
    return _singleFlight(key, 'complete', fingerprint, () async {
      final replay = _replayOperation(key, 'complete', fingerprint);
      if (replay != null) return replay;
      final view = _view(taskId);
      if (view == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      _requireOwner(view, requester);
      if (view.phase == DeliveryPhase.accepted ||
          view.phase == DeliveryPhase.done ||
          view.phase == DeliveryPhase.releaseReady ||
          view.phase == DeliveryPhase.deploying) {
        final result = OrchestrationResult(
          operation: 'complete',
          status: view.phase == DeliveryPhase.accepted
              ? 'accepted'
              : 'completed',
          task: view,
          duplicate: true,
        );
        _recordOperation(
          key: key,
          operation: 'complete',
          fingerprint: fingerprint,
          taskId: taskId,
          result: result.toJson(),
        );
        return result;
      }
      if (view.isTerminal) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskTerminal,
          'task $taskId is terminal (${view.phase.wire})',
        );
      }
      if (view.phase == DeliveryPhase.waitingInput) {
        throw OrchestrationError(
          OrchestrationErrorCode.waitingInput,
          'task $taskId waits on input and cannot complete',
        );
      }
      if (view.phase != DeliveryPhase.running &&
          view.phase != DeliveryPhase.verify) {
        throw OrchestrationError(
          OrchestrationErrorCode.illegalTransition,
          'cannot complete task in phase ${view.phase.wire}',
        );
      }
      if (accept && verifier == null) {
        throw const OrchestrationError(
          OrchestrationErrorCode.verifierRequired,
          'acceptance requires a trusted verifier port (AC2); fail closed',
        );
      }
      if (view.phase == DeliveryPhase.verify) {
        if (evidenceRefs.isNotEmpty) {
          store.addEvidenceRefs(
            taskId: taskId,
            refs: evidenceRefs,
            actor: DeliveryActor.host,
            idempotencyKey: 'orch:complete-evidence:$key',
          );
        }
        if (!accept) {
          final result = OrchestrationResult(
            operation: 'complete',
            status: 'completed',
            task: _view(taskId),
            duplicate: true,
          );
          _recordOperation(
            key: key,
            operation: 'complete',
            fingerprint: fingerprint,
            taskId: taskId,
            result: result.toJson(),
          );
          return result;
        }
      }
      DeliveryTaskWriteResult write;
      if (view.phase == DeliveryPhase.verify) {
        write = DeliveryTaskWriteResult(
          task: _view(taskId)!.task,
          duplicate: true,
        );
      } else {
        write = store.transition(
          taskId: taskId,
          to: DeliveryPhase.verify,
          actor: DeliveryActor.host,
          reason: reason ?? 'orchestrated work reported complete',
          idempotencyKey: 'orch:verify:$taskId',
          evidenceRefs: evidenceRefs,
        );
        _releaseLease(taskId);
      }
      if (accept) {
        final failed = await _runVerifierAndAccept(
          taskId,
          reason: reason,
          summary: summary,
        );
        if (failed != null) {
          _recordOperation(
            key: key,
            operation: 'complete',
            fingerprint: fingerprint,
            taskId: taskId,
            result: failed.toJson(),
          );
          return failed;
        }
        final accepted = store.task(taskId)!;
        write = DeliveryTaskWriteResult(task: accepted, duplicate: false);
      }
      _saveMeta(
        _readState().tasks[taskId]?.copyWith(
              lastSummary: summary,
              deadlineAt: null,
              clearDeadline: true,
              updatedAt: nowIso(),
            ) ??
            _synthesizeMeta(_view(taskId)!.task),
      );
      final result = OrchestrationResult(
        operation: 'complete',
        status: accept ? 'accepted' : 'completed',
        task: _view(taskId),
        eventId: write.eventId,
      );
      _recordOperation(
        key: key,
        operation: 'complete',
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      await pump();
      return result;
    });
  }

  /// Settles a verified task to `accepted` (verifier actor). Used by the
  /// host after verification (AC2) accepts a task.
  Future<OrchestrationResult> accept({
    required String taskId,
    String? idempotencyKey,
    String? reason,
    String? summary,
    String? requesterId,
  }) async {
    final key = _requireKey(idempotencyKey ?? 'orch:accept-op:$taskId');
    final requester = requesterId ?? defaultOwnerId;
    final fingerprint = _fingerprint({
      'op': 'accept',
      'taskId': taskId,
      'reason': reason ?? '',
      'requesterId': requester,
    });
    return _singleFlight(key, 'complete', fingerprint, () async {
      final replay = _replayOperation(key, 'complete', fingerprint);
      if (replay != null) return replay;
      final view = _view(taskId);
      if (view == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      _requireOwner(view, requester);
      if (view.phase == DeliveryPhase.accepted ||
          view.phase == DeliveryPhase.done) {
        final result = OrchestrationResult(
          operation: 'complete',
          status: 'accepted',
          task: view,
          duplicate: true,
        );
        _recordOperation(
          key: key,
          operation: 'complete',
          fingerprint: fingerprint,
          taskId: taskId,
          result: result.toJson(),
        );
        return result;
      }
      if (verifier == null) {
        throw const OrchestrationError(
          OrchestrationErrorCode.verifierRequired,
          'acceptance requires a trusted verifier port (AC2); fail closed',
        );
      }
      if (view.phase == DeliveryPhase.running) {
        store.transition(
          taskId: taskId,
          to: DeliveryPhase.verify,
          actor: DeliveryActor.host,
          idempotencyKey: 'orch:verify:$taskId',
          reason: reason ?? 'reported complete before acceptance',
        );
        _releaseLease(taskId);
      } else if (view.phase != DeliveryPhase.verify) {
        throw OrchestrationError(
          OrchestrationErrorCode.illegalTransition,
          'cannot accept task in phase ${view.phase.wire}',
        );
      }
      final failed = await _runVerifierAndAccept(
        taskId,
        reason: reason,
        summary: summary,
      );
      if (failed != null) {
        _recordOperation(
          key: key,
          operation: 'complete',
          fingerprint: fingerprint,
          taskId: taskId,
          result: failed.toJson(),
        );
        return failed;
      }
      final write = store.task(taskId)!;
      _saveMeta(
        _readState().tasks[taskId]?.copyWith(
              lastSummary: summary,
              clearDeadline: true,
              updatedAt: nowIso(),
            ) ??
            _synthesizeMeta(write),
      );
      final result = OrchestrationResult(
        operation: 'complete',
        status: 'accepted',
        task: _view(taskId),
      );
      _recordOperation(
        key: key,
        operation: 'complete',
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      await pump();
      return result;
    });
  }

  Future<OrchestrationResult?> _runVerifierAndAccept(
    String taskId, {
    String? reason,
    String? summary,
  }) async {
    final verifier = this.verifier;
    if (verifier == null) {
      throw const OrchestrationError(
        OrchestrationErrorCode.verifierRequired,
        'acceptance requires a trusted verifier port (AC2); fail closed',
      );
    }
    final view = _view(taskId);
    if (view == null) return null;
    bool ok;
    try {
      ok = await verifier.verify(view, reason: reason);
    } on Object catch (error) {
      return _failTaskInternal(
        taskId,
        code: OrchestrationFailureCode.verificationRejected,
        reason: 'verifier failed: $error',
        propagate: true,
      );
    }
    if (!ok) {
      return _failTaskInternal(
        taskId,
        code: OrchestrationFailureCode.verificationRejected,
        reason: reason ?? 'verifier rejected the work',
        propagate: true,
      );
    }
    store.transition(
      taskId: taskId,
      to: DeliveryPhase.accepted,
      actor: DeliveryActor.verifier,
      reason: reason ?? 'accepted by trusted verifier',
      idempotencyKey: 'orch:accept:$taskId',
    );
    return null;
  }

  /// Settles an active task as failed with an explicit terminal reason,
  /// preserving the ticket and propagating failure to dependents. Never
  /// settles to `done`.
  Future<OrchestrationResult> fail({
    required String taskId,
    required String code,
    String reason = '',
    String? idempotencyKey,
    String? requesterId,
    List<DeliveryEvidenceRef> evidenceRefs = const [],
  }) async {
    final requester = requesterId ?? defaultOwnerId;
    final key = _requireKey(idempotencyKey ?? 'orch:fail:$taskId:$code');
    final fingerprint = _fingerprint({
      'op': 'fail',
      'taskId': taskId,
      'code': code,
      'reason': reason,
      'requesterId': requester,
    });
    return _singleFlight(key, 'fail', fingerprint, () async {
      final replay = _replayOperation(key, 'fail', fingerprint);
      if (replay != null) return replay;
      final current = _view(taskId);
      if (current == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      _requireOwner(current, requester);
      final result = await _failTaskInternal(
        taskId,
        code: code,
        reason: reason,
        evidenceRefs: evidenceRefs,
        operationKey: key,
        fingerprint: fingerprint,
      );
      _recordOperation(
        key: key,
        operation: 'fail',
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    });
  }

  /// Fails a task from an error text, classifying context-overflow and
  /// quota failures into stable codes; the ticket is kept.
  Future<OrchestrationResult> failWithError({
    required String taskId,
    required String error,
    String fallbackCode = OrchestrationFailureCode.modelError,
    String? idempotencyKey,
    String? requesterId,
  }) {
    final code = classifyResourceFailure(error) ?? fallbackCode;
    return fail(
      taskId: taskId,
      code: code,
      reason: error,
      idempotencyKey: idempotencyKey,
      requesterId: requesterId,
    );
  }

  Future<OrchestrationResult> _failTaskInternal(
    String taskId, {
    required String code,
    required String reason,
    List<DeliveryEvidenceRef> evidenceRefs = const [],
    bool propagate = true,
    String? operationKey,
    String? fingerprint,
  }) async {
    final view = _view(taskId);
    if (view == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'task $taskId does not exist',
      );
    }
    if (view.isTerminal) {
      return OrchestrationResult(
        operation: 'fail',
        status: 'failed',
        task: view,
        duplicate: true,
        message: 'task is already ${view.phase.wire}',
      );
    }
    final why = reason.trim().isEmpty
        ? code
        : (reason.toLowerCase().contains(code.toLowerCase())
              ? reason
              : '$code: $reason');
    final write = store.transition(
      taskId: taskId,
      to: DeliveryPhase.failed,
      actor: DeliveryActor.host,
      reason: why,
      finalReason: why,
      idempotencyKey: operationKey == null
          ? 'orch:fail:$taskId:$code'
          : 'orch:fail:${sha256.convert(utf8.encode('$taskId:$code:$operationKey')).toString().substring(0, 32)}',
      evidenceRefs: evidenceRefs,
    );
    _releaseLease(taskId);
    _saveMeta(
      _readState().tasks[taskId]?.copyWith(
            lastFailureCode: code,
            lastFailureReason: why,
            clearDeadline: true,
            clearWaiting: true,
            updatedAt: nowIso(),
          ) ??
          _synthesizeMeta(write.task),
    );
    _cancelBoundWork(taskId, why);
    if (propagate) {
      final childIds = _descendantTaskIds(taskId);
      for (final childId in childIds.reversed) {
        final child = _view(childId);
        if (child == null || child.isTerminal) continue;
        final childWhy = '${OrchestrationFailureCode.parentFailed}:$taskId';
        try {
          store.transition(
            taskId: childId,
            to: DeliveryPhase.failed,
            actor: DeliveryActor.host,
            reason: childWhy,
            finalReason: childWhy,
            idempotencyKey: 'orch:parentfail:$childId:$taskId',
          );
          _releaseLease(childId);
          _saveMeta(
            (_readState().tasks[childId] ?? child.meta).copyWith(
              lastFailureCode: OrchestrationFailureCode.parentFailed,
              lastFailureReason: childWhy,
              clearDeadline: true,
              clearWaiting: true,
              updatedAt: nowIso(),
            ),
          );
          _cancelBoundWork(childId, childWhy);
        } on Object {
          // Already settled; its explicit terminal state remains.
        }
      }
      await _propagateDependents(taskId, cancelled: false);
      for (final childId in childIds) {
        await _propagateDependents(childId, cancelled: false);
      }
    }
    return OrchestrationResult(
      operation: 'fail',
      status: 'failed',
      task: _view(taskId),
      eventId: write.eventId,
      message: why,
      details: {'code': code},
    );
  }

  // --- Subagent integration hooks ----------------------------------------------

  /// Binds an agent/background task to the orchestration task (same
  /// taskId) for tracing and targeted cancellation.
  void bindWork(String taskId, {String? agentId, String? backgroundTaskId}) {
    final meta = _readState().tasks[taskId];
    if (meta == null) return;
    final agents = [...meta.agentIds];
    final backgrounds = [...meta.backgroundTaskIds];
    if (agentId != null && agentId.isNotEmpty && !agents.contains(agentId)) {
      agents.add(agentId);
    }
    if (backgroundTaskId != null &&
        backgroundTaskId.isNotEmpty &&
        !backgrounds.contains(backgroundTaskId)) {
      backgrounds.add(backgroundTaskId);
    }
    _saveMeta(
      meta.copyWith(
        agentIds: agents,
        backgroundTaskIds: backgrounds,
        updatedAt: nowIso(),
      ),
    );
  }

  /// Removes a finished background task/agent from the task's bindings.
  void unbindWork(String taskId, {String? agentId, String? backgroundTaskId}) {
    final meta = _readState().tasks[taskId];
    if (meta == null) return;
    final agents = [...meta.agentIds]..remove(agentId);
    final backgrounds = [...meta.backgroundTaskIds]..remove(backgroundTaskId);
    _saveMeta(
      meta.copyWith(
        agentIds: agents,
        backgroundTaskIds: backgrounds,
        updatedAt: nowIso(),
      ),
    );
  }

  /// Updates the worktree a task's agent actually works in (for example
  /// an isolation worktree), keeping the original AC1 baseline untouched.
  void updateWorktree(String taskId, DeliveryWorktree worktree) {
    final meta = _readState().tasks[taskId];
    if (meta == null) return;
    _saveMeta(
      meta.copyWith(
        worktreeRoot: _canonicalPath(worktree.root),
        worktreeVersion: worktree.version,
        updatedAt: nowIso(),
      ),
    );
  }

  /// Registers a cancellation hook invoked once when the task is cancelled,
  /// fails or times out. It must only stop work this task owns.
  int registerCancelHandler(
    String taskId,
    void Function(String reason) handler,
  ) {
    final id = ++_cancelHandlerSeq;
    (_cancelHandlers[taskId] ??= {})[id] = handler;
    return id;
  }

  /// Removes one handler by [handlerId], or all handlers of [taskId] when
  /// omitted.
  void unregisterCancelHandler(String taskId, [int? handlerId]) {
    if (handlerId == null) {
      _cancelHandlers.remove(taskId);
      return;
    }
    final handlers = _cancelHandlers[taskId];
    if (handlers == null) return;
    handlers.remove(handlerId);
    if (handlers.isEmpty) _cancelHandlers.remove(taskId);
  }

  /// Records a subagent's report as evidence on the task and moves a
  /// running task to `verify` (not `done`). Idempotent by run/evidence key.
  Future<OrchestrationResult> recordSubagentReport({
    required String taskId,
    required String agentId,
    required String report,
    String? outputFile,
    String? runId,
    String? idempotencyKey,
  }) async {
    final key = _requireKey(
      idempotencyKey ?? 'orch:report:$taskId:$agentId:${runId ?? 'run'}',
    );
    final fingerprint = _fingerprint({
      'op': 'report',
      'taskId': taskId,
      'agentId': agentId,
      'reportHash': sha256.convert(utf8.encode(report)).toString(),
      'outputFile': outputFile ?? '',
    });
    return _singleFlight(key, 'report', fingerprint, () async {
      final replay = _replayOperation(key, 'report', fingerprint);
      if (replay != null) return replay;
      final view = _view(taskId);
      if (view == null) {
        throw OrchestrationError(
          OrchestrationErrorCode.taskNotFound,
          'task $taskId does not exist',
        );
      }
      if (view.isTerminal) {
        final result = OrchestrationResult(
          operation: 'report',
          status: 'terminal',
          task: view,
          duplicate: true,
        );
        _recordOperation(
          key: key,
          operation: 'report',
          fingerprint: fingerprint,
          taskId: taskId,
          result: result.toJson(),
        );
        return result;
      }
      final evidence = DeliveryEvidenceRef(
        id: 'report_${taskId}_${runId ?? agentId}_${DateTime.now().microsecondsSinceEpoch}',
        kind: 'agent_report',
        ref: outputFile ?? 'agent:$agentId',
        actor: DeliveryActor.host,
        recordedAt: nowIso(),
        taskId: taskId,
        note: report.trim(),
      );
      String? eventId;
      if (view.phase == DeliveryPhase.running) {
        final write = store.transition(
          taskId: taskId,
          to: DeliveryPhase.verify,
          actor: DeliveryActor.host,
          reason: 'subagent $agentId reported work',
          idempotencyKey: 'orch:verify:$taskId',
          evidenceRefs: [evidence],
        );
        eventId = write.eventId;
        _releaseLease(taskId);
      } else {
        final write = store.addEvidenceRefs(
          taskId: taskId,
          refs: [evidence],
          actor: DeliveryActor.host,
          idempotencyKey: 'orch:evidence:$key',
        );
        eventId = write.eventId;
      }
      _saveMeta(
        _readState().tasks[taskId]?.copyWith(
              lastSummary: report.trim(),
              deadlineAt: null,
              clearDeadline: true,
              updatedAt: nowIso(),
            ) ??
            _synthesizeMeta(store.task(taskId)!),
      );
      final result = OrchestrationResult(
        operation: 'report',
        status: 'completed',
        task: _view(taskId),
        eventId: eventId,
      );
      _recordOperation(
        key: key,
        operation: 'report',
        fingerprint: fingerprint,
        taskId: taskId,
        result: result.toJson(),
      );
      return result;
    });
  }

  /// Settles a subagent run's failure. Context/quota failures become
  /// explicit `failed` terminal states (never `done`); an explicit stop
  /// becomes `cancelled`; the ticket and its AC are preserved.
  Future<OrchestrationResult> recordSubagentFailure({
    required String taskId,
    required String agentId,
    String? error,
    bool cancelled = false,
    String? reason,
    String? idempotencyKey,
  }) async {
    final key = _requireKey(
      idempotencyKey ?? 'orch:subagent_fail:$taskId:$agentId',
    );
    final view = _view(taskId);
    if (view == null) {
      throw OrchestrationError(
        OrchestrationErrorCode.taskNotFound,
        'task $taskId does not exist',
      );
    }
    if (view.isTerminal) {
      return OrchestrationResult(
        operation: 'report',
        status: view.phase.wire,
        task: view,
        duplicate: true,
      );
    }
    if (cancelled) {
      return stop(
        taskId: taskId,
        idempotencyKey: key,
        reason: reason ?? 'subagent $agentId stopped',
        requesterId: view.ownerId,
      );
    }
    final code =
        classifyResourceFailure(error) ??
        reason ??
        OrchestrationFailureCode.modelError;
    return fail(
      taskId: taskId,
      code: code,
      reason: error ?? reason ?? 'subagent $agentId failed',
      idempotencyKey: key,
      requesterId: view.ownerId,
    );
  }

  // --- Permission wait / timeout / recovery -------------------------------------

  /// Parks a running task in `waiting_input` while a tool asks the user
  /// (permission/questions). Its timeout clock is suspended and recovery
  /// will not close it. Calling again while already waiting is a no-op.
  bool markWaitingInput(String taskId, String reason) {
    final view = _view(taskId);
    if (view == null || view.isTerminal) return false;
    final meta = view.meta;
    if (view.phase == DeliveryPhase.waitingInput) {
      // A second concurrent permission/question wait on the same task: keep
      // the task parked until every waiter answers.
      _saveMeta(
        meta.copyWith(
          waitingCount: (meta.waitingCount <= 0 ? 1 : meta.waitingCount) + 1,
          updatedAt: nowIso(),
        ),
      );
      return true;
    }
    if (view.phase != DeliveryPhase.running) return false;
    final nowMs = clock().millisecondsSinceEpoch;
    final remaining = meta.deadlineAt == null
        ? meta.remainingMs
        : (meta.deadlineAt! - nowMs).clamp(0, 1 << 40);
    final waitSeq = meta.waitSeq + 1;
    store.transition(
      taskId: taskId,
      to: DeliveryPhase.waitingInput,
      actor: DeliveryActor.host,
      reason: reason,
      idempotencyKey: 'orch:wait:$taskId:$waitSeq',
    );
    _saveMeta(
      meta.copyWith(
        waitingReason: reason,
        waitingCount: 1,
        remainingMs: remaining,
        clearDeadline: true,
        waitSeq: waitSeq,
        updatedAt: nowIso(),
      ),
    );
    return true;
  }

  /// Resumes a `waiting_input` task after the last user answer, restoring
  /// its suspended timeout deadline.
  bool resumeInput(String taskId, {String? reason}) {
    final view = _view(taskId);
    if (view == null || view.phase != DeliveryPhase.waitingInput) {
      return false;
    }
    final meta = view.meta;
    final waiting = meta.waitingCount <= 0 ? 1 : meta.waitingCount;
    if (waiting > 1) {
      _saveMeta(meta.copyWith(waitingCount: waiting - 1, updatedAt: nowIso()));
      return true;
    }
    final nowMs = clock().millisecondsSinceEpoch;
    final restoredDeadline = meta.remainingMs == null
        ? null
        : nowMs + meta.remainingMs!;
    store.transition(
      taskId: taskId,
      to: DeliveryPhase.running,
      actor: DeliveryActor.host,
      reason: reason ?? 'user answered; work resumes',
      idempotencyKey: 'orch:resume:$taskId:${meta.waitSeq}',
    );
    _saveMeta(
      meta.copyWith(
        clearWaiting: true,
        clearRemaining: true,
        waitingCount: 0,
        deadlineAt: restoredDeadline,
        updatedAt: nowIso(),
      ),
    );
    return true;
  }

  /// Fails running tasks whose deadline passed. Tasks in `waiting_input`
  /// are never timed out (their clock is suspended).
  Future<List<OrchestrationResult>> sweepTimeouts([DateTime? at]) async {
    final now = (at ?? clock()).millisecondsSinceEpoch;
    final results = <OrchestrationResult>[];
    for (final view in tasks()) {
      if (view.phase != DeliveryPhase.running) continue;
      final deadline = view.meta.deadlineAt;
      if (deadline == null || deadline > now) continue;
      results.add(
        await fail(
          taskId: view.taskId,
          code: OrchestrationFailureCode.timeout,
          reason: 'timeout after ${view.meta.timeoutMs ?? 0}ms',
          idempotencyKey: 'orch:timeout:${view.taskId}:$deadline',
        ),
      );
    }
    return results;
  }

  /// Crash recovery, idempotent. Running tasks from the previous process
  /// are settled as explicit failed (`crash_recovered`), their dependents
  /// propagate, ready tasks with pending dependencies stay resumable, and
  /// `waiting_input` tasks are preserved (permission waiting is not
  /// closed). Dependents of already failed/cancelled tasks are settled.
  OrchestrationRecoveryReport recover() {
    final recovered = <String>[];
    final propagated = <String>[];
    final preserved = <String>[];
    final pending = <String>[];
    final storeView = store.load();
    final state = _readState();
    // 1. Settle tasks left running in a previous process.
    bool managed(DeliveryTask task) =>
        state.tasks.containsKey(task.taskId) ||
        task.origin.startsWith('orchestrator');
    for (final delivery in storeView.taskList) {
      if (!managed(delivery)) continue;
      final meta = state.tasks[delivery.taskId] ?? _synthesizeMeta(delivery);
      switch (delivery.phase) {
        case DeliveryPhase.running:
          // A running task that holds a live lease in this orchestrator
          // instance was started by this process, not left by a crash.
          if (_leases[delivery.taskId]?.active == true) break;
          final why =
              '${OrchestrationFailureCode.crashRecovered}: process ended while task was running';
          try {
            store.transition(
              taskId: delivery.taskId,
              to: DeliveryPhase.failed,
              actor: DeliveryActor.host,
              reason: why,
              finalReason: why,
              idempotencyKey: 'orch:recover:${delivery.taskId}',
            );
            _saveMeta(
              meta.copyWith(
                lastFailureCode: OrchestrationFailureCode.crashRecovered,
                lastFailureReason: why,
                clearDeadline: true,
                clearWaiting: true,
                updatedAt: nowIso(),
              ),
            );
            recovered.add(delivery.taskId);
          } on Object {
            // A store recovery failure must not stop the rest.
          }
        case DeliveryPhase.waitingInput:
          preserved.add(delivery.taskId);
        case DeliveryPhase.done:
        case DeliveryPhase.failed:
        case DeliveryPhase.cancelled:
          break;
        default:
          break;
      }
    }
    // 2. Propagate failures/cancellations to dependents and note waits.
    final after = store.load();
    final byId = {for (final task in after.taskList) task.taskId: task};
    for (final task in after.taskList) {
      if (!managed(task)) continue;
      if (task.phase != DeliveryPhase.ready &&
          task.phase != DeliveryPhase.draft) {
        continue;
      }
      final meta = state.tasks[task.taskId] ?? _synthesizeMeta(task);
      final parentId = meta.parentTaskId;
      final parent = parentId == null ? null : byId[parentId];
      if (parent != null && parent.isTerminal) {
        final code = parent.phase == DeliveryPhase.cancelled
            ? OrchestrationFailureCode.parentCancelled
            : OrchestrationFailureCode.parentFailed;
        final why = '$code:$parentId';
        try {
          store.transition(
            taskId: task.taskId,
            to: DeliveryPhase.failed,
            actor: DeliveryActor.host,
            reason: why,
            finalReason: why,
            idempotencyKey: 'orch:parentfail:${task.taskId}:$parentId',
          );
          _saveMeta(
            meta.copyWith(
              lastFailureCode: code,
              lastFailureReason: why,
              clearDeadline: true,
              clearWaiting: true,
              updatedAt: nowIso(),
            ),
          );
          propagated.add(task.taskId);
        } on Object {
          // Ignore an individual transition failure.
        }
        continue;
      }
      final failedDep = [
        for (final depId in task.dependencies)
          if (byId[depId] != null &&
              (byId[depId]!.phase == DeliveryPhase.failed ||
                  byId[depId]!.phase == DeliveryPhase.cancelled))
            depId,
      ];
      if (failedDep.isNotEmpty) {
        final dep = byId[failedDep.first]!;
        final why =
            '${dep.phase == DeliveryPhase.cancelled ? OrchestrationFailureCode.dependencyCancelled : OrchestrationFailureCode.dependencyFailed}:${dep.taskId}';
        try {
          store.transition(
            taskId: task.taskId,
            to: DeliveryPhase.failed,
            actor: DeliveryActor.host,
            reason: why,
            finalReason: why,
            idempotencyKey: 'orch:depfail:${task.taskId}:${dep.taskId}',
          );
          final meta = state.tasks[task.taskId] ?? _synthesizeMeta(task);
          _saveMeta(
            meta.copyWith(
              lastFailureCode: dep.phase == DeliveryPhase.cancelled
                  ? OrchestrationFailureCode.dependencyCancelled
                  : OrchestrationFailureCode.dependencyFailed,
              lastFailureReason: why,
              updatedAt: nowIso(),
            ),
          );
          propagated.add(task.taskId);
        } on Object {
          // Ignore an individual transition failure.
        }
      } else if (task.dependencies.isNotEmpty) {
        final waiting = [
          for (final depId in task.dependencies)
            if (!_dependencySatisfied(byId[depId])) depId,
        ];
        if (waiting.isNotEmpty) pending.add(task.taskId);
      }
    }
    return OrchestrationRecoveryReport(
      recoveredFailed: recovered,
      propagated: propagated,
      preservedWaitingInput: preserved,
      pendingDependencies: pending,
    );
  }

  /// Starts all ready tasks whose dependencies are satisfied while budget
  /// allows; tasks that cannot take a slot stay `ready` (queued) and are
  /// not bypassed.
  Future<List<OrchestrationResult>> pump() async {
    await sweepTimeouts();
    final results = <OrchestrationResult>[];
    var progress = true;
    while (progress) {
      progress = false;
      final all = tasks();
      final byId = {for (final task in all) task.taskId: task};
      for (final task in all) {
        if (task.phase != DeliveryPhase.ready) continue;
        final meta = task.meta;
        // Parent terminal -> explicit failure, never start an orphan child.
        if (meta.parentTaskId case final parentId?) {
          final parent = byId[parentId];
          if (parent != null && parent.isTerminal) {
            results.add(
              await _failTaskInternal(
                task.taskId,
                code: parent.phase == DeliveryPhase.cancelled
                    ? OrchestrationFailureCode.parentCancelled
                    : OrchestrationFailureCode.parentFailed,
                reason: 'parent task $parentId is ${parent.phase.wire}',
                propagate: true,
              ),
            );
            progress = true;
            continue;
          }
        }
        // Dependencies failed/cancelled -> explicit failure.
        final broken = [
          for (final depId in task.dependencies)
            if (byId[depId] != null &&
                (byId[depId]!.phase == DeliveryPhase.failed ||
                    byId[depId]!.phase == DeliveryPhase.cancelled))
              depId,
        ];
        if (broken.isNotEmpty) {
          final dep = byId[broken.first]!;
          results.add(
            await _failTaskInternal(
              task.taskId,
              code: dep.phase == DeliveryPhase.cancelled
                  ? OrchestrationFailureCode.dependencyCancelled
                  : OrchestrationFailureCode.dependencyFailed,
              reason: 'dependency ${dep.taskId} is ${dep.phase.wire}',
              propagate: true,
            ),
          );
          progress = true;
          continue;
        }
        if (!_dependenciesSatisfied(task, byId)) continue;
        // The same stale-baseline and conflict gates as an explicit start:
        // pump cannot bypass them.
        final stale = _baselineProblem(task);
        if (stale != null) {
          results.add(
            await _failTaskInternal(
              task.taskId,
              code: OrchestrationFailureCode.staleBaseline,
              reason: stale,
              propagate: true,
            ),
          );
          progress = true;
          continue;
        }
        if (meta.enforceConflicts) {
          try {
            checkConflicts(
              worktreeRoot: meta.worktreeRoot,
              files: meta.files,
              dependencies: task.dependencies,
              parentTaskId: meta.parentTaskId,
              ignoreTaskId: task.taskId,
            );
          } on OrchestrationError catch (error) {
            results.add(
              await _failTaskInternal(
                task.taskId,
                code: error.code,
                reason: error.message,
                propagate: true,
              ),
            );
            progress = true;
            continue;
          }
        }
        final lease = _leaseFor(
          taskId: task.taskId,
          ownerId: meta.ownerId,
          kind: 'task',
        );
        if (lease == null) continue;
        final deadline = meta.timeoutMs == null
            ? null
            : clock().millisecondsSinceEpoch + meta.timeoutMs!;
        DeliveryTaskWriteResult write;
        var keepLease = false;
        try {
          write = store.transition(
            taskId: task.taskId,
            to: DeliveryPhase.running,
            actor: DeliveryActor.host,
            idempotencyKey: 'orch:pump:${task.taskId}',
            reason: 'dependencies satisfied; pump started task',
          );
          _saveMeta(
            meta.copyWith(
              deadlineAt: deadline,
              clearRemaining: true,
              clearWaiting: true,
              updatedAt: nowIso(),
            ),
          );
          keepLease = true;
        } finally {
          if (!keepLease) _releaseLease(task.taskId);
        }
        results.add(
          OrchestrationResult(
            operation: 'start',
            status: 'started',
            task: _view(task.taskId),
            eventId: write.eventId,
          ),
        );
        progress = true;
        unawaited(_invokeLauncher(task.taskId));
      }
    }
    return results;
  }

  /// Waits for [taskId] to reach a terminal or `waiting_input` state, or
  /// until [timeout]. Periodically sweeps task timeouts.
  Future<OrchestratedTask?> waitFor(
    String taskId, {
    Duration timeout = const Duration(seconds: 30),
    Duration poll = const Duration(milliseconds: 25),
  }) async {
    final end = DateTime.now().add(timeout);
    while (true) {
      await sweepTimeouts();
      final view = _view(taskId);
      if (view == null) return null;
      if (view.isTerminal || view.phase == DeliveryPhase.waitingInput) {
        return view;
      }
      if (!DateTime.now().isBefore(end)) return view;
      await Future<void>.delayed(poll);
    }
  }

  // --- Internals -----------------------------------------------------------------

  String _requireKey(String key) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) {
      throw const OrchestrationError(
        OrchestrationErrorCode.invalidInput,
        'idempotencyKey must not be empty',
      );
    }
    return trimmed;
  }

  String nowIso() => clock().toUtc().toIso8601String();

  void _requireOwner(OrchestratedTask view, String requesterId) {
    if (view.ownerId != requesterId) {
      throw OrchestrationError(
        OrchestrationErrorCode.notOwned,
        'task ${view.taskId} belongs to ${view.ownerId}, not $requesterId',
        details: {
          'taskId': view.taskId,
          'ownerId': view.ownerId,
          'requesterId': requesterId,
        },
      );
    }
  }

  OrchestratedTask? _view(String taskId) {
    final delivery = store.task(taskId);
    if (delivery == null) return null;
    final state = _readState();
    final meta = state.tasks[taskId] ?? _synthesizeMeta(delivery);
    return OrchestratedTask(task: delivery, meta: meta);
  }

  OrchestrationMeta _synthesizeMeta(DeliveryTask task) => OrchestrationMeta(
    taskId: task.taskId,
    ownerId: defaultOwnerId,
    files: const [],
    cwd: task.worktree.root,
    worktreeRoot: _canonicalPath(task.worktree.root),
    worktreeVersion: task.worktree.version,
    capturedBaseline: false,
    timeoutMs: null,
    attempt: 1,
    maxAttempts: task.repairBudget.limit + 1,
    createdAt: task.createdAt,
    updatedAt: task.updatedAt,
  );

  Future<OrchestrationResult> _singleFlight(
    String key,
    String operation,
    String fingerprint,
    Future<OrchestrationResult> Function() body,
  ) {
    final existing = _inFlight[key];
    if (existing != null) {
      if (existing.fingerprint != fingerprint) {
        return Future.error(
          const OrchestrationError(
            OrchestrationErrorCode.idempotencyConflict,
            'idempotency key is in flight for a different operation',
          ),
        );
      }
      return existing.future.then((result) {
        final task = result.task == null ? null : _view(result.taskId ?? '');
        return OrchestrationResult(
          operation: result.operation,
          status: result.status,
          task: task ?? result.task,
          duplicate: true,
          eventId: result.eventId,
          message: result.message,
          details: result.details,
        );
      });
    }
    final future = Future<OrchestrationResult>.sync(body);
    final pending = _PendingOperation(fingerprint, future);
    _inFlight[key] = pending;
    return future.whenComplete(() {
      if (identical(_inFlight[key], pending)) _inFlight.remove(key);
    });
  }

  OrchestrationResult? _replayOperation(
    String key,
    String operation,
    String fingerprint,
  ) {
    final record = _readState().operations[key];
    if (record == null) return null;
    if (record.fingerprint != fingerprint) {
      throw OrchestrationError(
        OrchestrationErrorCode.idempotencyConflict,
        'idempotency key "$key" was already used for a different '
        '$operation operation',
        details: {
          'key': key,
          'operation': record.operation,
          'existingTaskId': record.taskId,
        },
      );
    }
    final storedStatus = asText(record.result['status']) ?? 'duplicate';
    if (storedStatus == 'delivering' ||
        storedStatus == 'delivery_indeterminate') {
      throw OrchestrationError(
        OrchestrationErrorCode.deliveryIndeterminate,
        'delivery for idempotency key "$key" was attempted but its outcome '
        'is unknown; use a new idempotency key rather than risk a duplicate',
        details: {
          'key': key,
          'operation': record.operation,
          'status': storedStatus,
        },
      );
    }
    final storedTaskId = record.taskId ?? asText(record.result['taskId']) ?? '';
    final current = storedTaskId.isEmpty ? null : _view(storedTaskId);
    var status = storedStatus;
    var message = asText(record.result['message']);
    if (status == 'started' && current != null && current.isTerminal) {
      // Older receipts were written before an awaited launch settled the
      // task; replay must report the real terminal outcome, not `started`.
      status = current.phase.wire;
      message = current.task.finalReason ?? message;
    }
    return OrchestrationResult(
      operation: operation,
      status: status,
      task: current,
      duplicate: true,
      eventId: asText(record.result['eventId']),
      message: message,
      details: {
        for (final entry in record.result.entries)
          if (!const {
            'operation',
            'status',
            'duplicate',
            'task',
            'taskId',
            'phase',
            'eventId',
            'message',
          }.contains(entry.key))
            entry.key: entry.value,
        if (current != null) 'task': current.toJson(),
      },
    );
  }

  void _recordOperation({
    required String key,
    required String operation,
    required String fingerprint,
    required Map<String, Object?> result,
    String? taskId,
  }) {
    _withStateLock((state) {
      state.operations[key] = _OperationRecord(
        key: key,
        operation: operation,
        fingerprint: fingerprint,
        taskId: taskId,
        result: Map<String, Object?>.from(result),
        at: nowIso(),
      );
      _writeState(state);
    });
  }

  void _deleteOperation(String key) {
    _withStateLock((state) {
      if (state.operations.remove(key) != null) _writeState(state);
    });
  }

  void _saveMeta(OrchestrationMeta meta) {
    _withStateLock((state) {
      state.tasks[meta.taskId] = meta;
      _writeState(state);
    });
  }

  void _withStateLock(void Function(_SidecarState state) body) {
    final lock = File('$file.lock');
    RandomAccessFile? opened;
    late final RandomAccessFile raf;
    try {
      lock.parent.createSync(recursive: true);
      opened = lock.openSync(mode: FileMode.append);
      raf = opened;
      raf.lockSync(FileLock.blockingExclusive);
    } on Object catch (error) {
      try {
        opened?.closeSync();
      } on Object {
        // Ignored.
      }
      throw OrchestrationError(
        OrchestrationErrorCode.storeCorrupt,
        'could not lock orchestration state: $error',
      );
    }
    try {
      final state = _readStateUnlocked();
      body(state);
    } finally {
      try {
        raf.unlockSync();
      } on Object {
        // Closing releases.
      }
      try {
        raf.closeSync();
      } on Object {
        // Ignored.
      }
    }
  }

  _SidecarState _readState() {
    if (!File(file).existsSync() && !File(backupFile).existsSync()) {
      return _emptyState();
    }
    final lock = File('$file.lock');
    RandomAccessFile? opened;
    late final RandomAccessFile raf;
    try {
      lock.parent.createSync(recursive: true);
      opened = lock.openSync(mode: FileMode.append);
      raf = opened;
      raf.lockSync(FileLock.blockingExclusive);
    } on Object catch (error) {
      try {
        opened?.closeSync();
      } on Object {
        // Ignored.
      }
      throw OrchestrationError(
        OrchestrationErrorCode.storeCorrupt,
        'could not lock orchestration state: $error',
      );
    }
    try {
      return _readStateUnlocked();
    } finally {
      try {
        raf.unlockSync();
      } on Object {
        // Ignored.
      }
      try {
        raf.closeSync();
      } on Object {
        // Ignored.
      }
    }
  }

  _SidecarState _emptyState() => _SidecarState();

  _SidecarState _readStateUnlocked() {
    final main = File(file);
    final backup = File(backupFile);
    List<int>? bytes;
    var usedBackup = false;
    if (main.existsSync()) {
      try {
        bytes = main.readAsBytesSync();
      } on FileSystemException {
        bytes = null;
      }
    }
    _SidecarState? parsed;
    if (bytes != null && bytes.isNotEmpty) {
      try {
        parsed = _parseState(bytes);
      } on FormatException {
        parsed = null;
      }
    }
    if (parsed == null && backup.existsSync()) {
      try {
        parsed = _parseState(backup.readAsBytesSync());
        usedBackup = true;
      } on FormatException {
        parsed = null;
      }
    }
    if (parsed == null) {
      if (bytes != null && bytes.isNotEmpty) {
        throw const OrchestrationError(
          OrchestrationErrorCode.storeCorrupt,
          'orchestration sidecar is corrupt and has no usable backup',
        );
      }
      // Missing or empty main is an empty state (the store may only hold
      // AC1 tasks); backup existing but unreadable was handled above.
      if (backup.existsSync() && bytes == null) {
        throw const OrchestrationError(
          OrchestrationErrorCode.storeCorrupt,
          'orchestration backup cannot be read',
        );
      }
      return _emptyState();
    }
    if (usedBackup) {
      // Keep using the recovered state; the next write repairs main.
    }
    return parsed;
  }

  _SidecarState _parseState(List<int> bytes) {
    if (bytes.length > maxSidecarBytes) {
      throw const FormatException('orchestration sidecar too large');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
    } on Object catch (error) {
      throw FormatException('invalid orchestration JSON: $error');
    }
    if (decoded is! Map) {
      throw const FormatException('sidecar is not an object');
    }
    final map = decoded.cast<String, Object?>();
    if (map['schemaVersion'] != sidecarSchemaVersion) {
      throw const FormatException('unsupported orchestration schema version');
    }
    final state = _SidecarState();
    final rawTasks = map['tasks'];
    if (rawTasks != null) {
      if (rawTasks is! Map) throw const FormatException('bad tasks map');
      for (final entry in rawTasks.entries) {
        final meta = OrchestrationMeta.fromJson(entry.value);
        if (meta == null) throw const FormatException('bad task metadata');
        if (entry.key is! String || entry.key != meta.taskId) {
          throw const FormatException('task key mismatch');
        }
        state.tasks[meta.taskId] = meta;
      }
    }
    final rawOps = map['operations'];
    if (rawOps != null) {
      if (rawOps is! Map) throw const FormatException('bad operations map');
      for (final entry in rawOps.entries) {
        final op = _OperationRecord.fromJson(entry.value);
        if (op == null) throw const FormatException('bad operation record');
        if (entry.key is! String || entry.key != op.key) {
          throw const FormatException('operation key mismatch');
        }
        state.operations[op.key] = op;
      }
    }
    return state;
  }

  static const int maxOperationRecords = 512;

  void _writeState(_SidecarState state) {
    if (state.operations.length > maxOperationRecords) {
      final entries = state.operations.entries.toList()
        ..sort((a, b) => a.value.at.compareTo(b.value.at));
      final drop = entries.length - maxOperationRecords;
      for (var i = 0; i < drop; i++) {
        state.operations.remove(entries[i].key);
      }
    }
    final map = <String, Object?>{
      'schemaVersion': sidecarSchemaVersion,
      'sessionId': sessionId,
      'updatedAt': nowIso(),
      'tasks': {
        for (final entry in state.tasks.entries)
          entry.key: entry.value.toJson(),
      },
      'operations': {
        for (final entry in state.operations.entries)
          entry.key: entry.value.toJson(),
      },
    };
    final bytes = utf8.encode(jsonEncode(map));
    if (bytes.length > maxSidecarBytes) {
      throw const OrchestrationError(
        OrchestrationErrorCode.storeTooLarge,
        'orchestration sidecar exceeds the bounded size limit',
      );
    }
    final target = File(file);
    try {
      target.parent.createSync(recursive: true);
      final tmp = File('$file.tmp.${pid}_${++_tmpCounter}');
      tmp.writeAsBytesSync(bytes, flush: true);
      if (target.existsSync()) {
        final bakTmp = File('$backupFile.tmp.${pid}_$_tmpCounter');
        bakTmp.writeAsBytesSync(target.readAsBytesSync(), flush: true);
        bakTmp.renameSync(backupFile);
      }
      tmp.renameSync(file);
    } on OrchestrationError {
      rethrow;
    } on Object catch (error) {
      throw OrchestrationError(
        OrchestrationErrorCode.storeCorrupt,
        'could not write orchestration sidecar: $error',
      );
    }
  }

  void _rejectUntrusted(DeliveryTaskStoreView view) {
    if (view.untrusted) {
      throw OrchestrationError(
        OrchestrationErrorCode.storeCorrupt,
        'delivery task store cannot be trusted: ${view.issues.join('; ')}',
      );
    }
  }

  ResourceLease? _leaseFor({
    required String taskId,
    required String ownerId,
    required String kind,
  }) {
    final existing = _leases[taskId];
    if (existing != null && existing.active) return existing;
    final lease = budget.tryAcquire(
      kind: kind,
      ownerId: ownerId,
      resourceKey: 'task:$taskId',
    );
    if (lease != null) _leases[taskId] = lease;
    return lease;
  }

  void _releaseLease(String taskId) {
    final lease = _leases.remove(taskId);
    if (lease != null && lease.active) lease.release();
  }

  Future<void> _invokeLauncher(String taskId) async {
    final launch = _launchers[taskId];
    if (launch == null) return;
    final view = _view(taskId);
    if (view == null) return;
    final token = _tokens[taskId] ??= CancelToken();
    try {
      await Future<void>.sync(() => launch(view, token));
    } on Object catch (error) {
      final code =
          classifyResourceFailure('$error') ??
          OrchestrationFailureCode.launchFailed;
      try {
        await fail(
          taskId: taskId,
          code: code,
          reason: '$error',
          requesterId: view.ownerId,
          idempotencyKey: 'orch:launch-fail:$taskId',
        );
      } on Object {
        // The launch failure is already reported through the task state if
        // possible; never leave the caller with an unhandled future.
      }
    }
  }

  void _cancelBoundWork(String taskId, String reason) {
    final token = _tokens.remove(taskId);
    token?.cancel(reason);
    if (_notifiedCancel.add(taskId)) {
      final handlers = _cancelHandlers.remove(taskId);
      if (handlers != null) {
        for (final handler in [...handlers.values]) {
          try {
            handler(reason);
          } on Object {
            // A failing hook must not leave cancellation half done.
          }
        }
      }
    }
    _launchers.remove(taskId);
  }

  Future<void> _propagateDependents(
    String failedTaskId, {
    required bool cancelled,
  }) async {
    final all = tasks();
    final byId = {for (final task in all) task.taskId: task};
    final affected = <String>[];
    final seen = <String>{failedTaskId};
    bool grows() {
      var added = false;
      for (final task in all) {
        if (seen.contains(task.taskId)) continue;
        if (task.dependencies.any(seen.contains)) {
          affected.add(task.taskId);
          seen.add(task.taskId);
          added = true;
        }
      }
      return added;
    }

    while (grows()) {}
    for (final id in affected) {
      final task = byId[id];
      if (task == null || task.isTerminal) continue;
      final directDep = task.dependencies.firstWhere(
        seen.contains,
        orElse: () => failedTaskId,
      );
      final code = cancelled
          ? OrchestrationFailureCode.dependencyCancelled
          : OrchestrationFailureCode.dependencyFailed;
      final why = '$code:$directDep';
      try {
        store.transition(
          taskId: id,
          to: DeliveryPhase.failed,
          actor: DeliveryActor.host,
          reason: why,
          finalReason: why,
          idempotencyKey: 'orch:depfail:$id:$directDep',
        );
        _releaseLease(id);
        _saveMeta(
          task.meta.copyWith(
            lastFailureCode: code,
            lastFailureReason: why,
            clearDeadline: true,
            clearWaiting: true,
            updatedAt: nowIso(),
          ),
        );
        _cancelBoundWork(id, why);
      } on Object {
        // Already transitioned; leave the explicit terminal state.
      }
    }
  }

  List<String> _descendantTaskIds(String taskId) {
    final all = tasks();
    final children = <String, List<String>>{};
    for (final task in all) {
      final parent = task.parentTaskId;
      if (parent != null) (children[parent] ??= []).add(task.taskId);
    }
    final out = <String>[];
    final stack = [...?children[taskId]];
    final seen = {taskId};
    while (stack.isNotEmpty) {
      final id = stack.removeLast();
      if (!seen.add(id)) continue;
      out.add(id);
      stack.addAll(children[id] ?? const []);
    }
    return out;
  }

  bool _waitingForInput(OrchestratedTask task) =>
      task.phase == DeliveryPhase.waitingInput;

  bool _dependenciesSatisfied(
    OrchestratedTask task,
    Map<String, OrchestratedTask> byId,
  ) {
    for (final depId in task.dependencies) {
      if (!_dependencySatisfied(byId[depId])) return false;
    }
    return true;
  }

  bool _dependencySatisfied(Object? dep) {
    final phase = switch (dep) {
      OrchestratedTask(:final phase) => phase,
      DeliveryTask(:final phase) => phase,
      _ => null,
    };
    return phase == DeliveryPhase.accepted || phase == DeliveryPhase.done;
  }

  bool _relatedDependencies(
    List<String> deps,
    String otherTaskId,
    List<OrchestratedTask> all, {
    String? proposedTaskId,
  }) {
    final byId = {for (final task in all) task.taskId: task};
    // Whether [from] depends (directly or transitively) on [target].
    bool reaches(String from, String target, Set<String> seen) {
      if (from == target) return true;
      if (!seen.add(from)) return false;
      final task = byId[from];
      if (task == null) return false;
      for (final dep in task.dependencies) {
        if (dep == target || reaches(dep, target, seen)) return true;
      }
      return false;
    }

    // `other` is upstream of this proposed task (its dependency or an
    // ancestor of one), so this task waits for it: sequential.
    for (final dep in deps) {
      if (dep == otherTaskId || reaches(dep, otherTaskId, {})) return true;
    }
    // `other` is downstream: it already depends on this proposed task and
    // will not run until this one settles.
    if (proposedTaskId != null && reaches(otherTaskId, proposedTaskId, {})) {
      return true;
    }
    return false;
  }

  bool _relatedParent(
    String otherTaskId,
    String parentTaskId,
    List<OrchestratedTask> all,
  ) {
    final byId = {for (final task in all) task.taskId: task};
    if (otherTaskId == parentTaskId) return true;
    String? cursor = parentTaskId;
    final seen = <String>{};
    while (cursor != null && seen.add(cursor)) {
      if (cursor == otherTaskId) return true;
      cursor = byId[cursor]?.parentTaskId;
    }
    return _isAncestorParent(otherTaskId, parentTaskId, all);
  }

  bool _isAncestorParent(
    String taskId,
    String descendantId,
    List<OrchestratedTask> all,
  ) {
    final byId = {for (final task in all) task.taskId: task};
    String? cursor = descendantId;
    final seen = <String>{};
    while (cursor != null && seen.add(cursor)) {
      final parent = byId[cursor]?.parentTaskId;
      if (parent == taskId) return true;
      cursor = parent;
    }
    return false;
  }

  String? _baselineProblem(OrchestratedTask view) {
    final baseline = view.task.baseline;
    if (!baseline.usable) {
      return 'baseline_${baseline.status.wire}'
          '${baseline.issues.isEmpty ? '' : ': ${baseline.issues.join(', ')}'}';
    }
    final baselineWorktree = baseline.worktree;
    final taskWorktree = view.task.worktree;
    if (baselineWorktree != null) {
      if (_canonicalPath(baselineWorktree.root) !=
              _canonicalPath(taskWorktree.root) ||
          baselineWorktree.version != taskWorktree.version) {
        return 'baseline_worktree_mismatch';
      }
    }
    if (view.meta.capturedBaseline &&
        Directory(view.meta.worktreeRoot).existsSync()) {
      final live = DeliveryWorktree.resolve(view.meta.worktreeRoot);
      if (taskWorktree.version.startsWith('git:') &&
          live.version != taskWorktree.version) {
        return 'baseline_worktree_moved: ${taskWorktree.version} -> '
            '${live.version}';
      }
      final snapshot = snapshotWorktreeFiles(view.meta.worktreeRoot);
      final digest = manifestDigestFor(snapshot.files);
      if (baseline.manifestDigest != null &&
          digest != baseline.manifestDigest) {
        return 'baseline_manifest_changed';
      }
    }
    return null;
  }

  List<String> _normalizeFiles(List<String> files, String root) {
    final out = <String>[];
    for (final raw in files) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final resolved = p.isAbsolute(trimmed)
          ? p.normalize(trimmed)
          : p.normalize(p.join(root, trimmed));
      final canonical = _canonicalPath(resolved);
      if (!out.contains(canonical)) out.add(canonical);
    }
    return out;
  }

  static String _canonicalPath(String path) {
    try {
      final resolved = Directory(path).existsSync() || File(path).existsSync()
          ? File(path).existsSync()
                ? File(path).resolveSymbolicLinksSync()
                : Directory(path).resolveSymbolicLinksSync()
          : null;
      if (resolved != null) return p.normalize(resolved);
    } on FileSystemException {
      // Fall through to lexical normalization.
    }
    return p.normalize(path);
  }

  static List<String>? _findCycle(Map<String, List<String>> graph) {
    // 0 unvisited, 1 visiting, 2 done.
    final mark = <String, int>{};
    final stack = <String>[];
    List<String>? visit(String node) {
      final state = mark[node] ?? 0;
      if (state == 2) return null;
      if (state == 1) {
        final at = stack.indexOf(node);
        return [...stack.sublist(at), node];
      }
      mark[node] = 1;
      stack.add(node);
      for (final dep in graph[node] ?? const <String>[]) {
        final found = visit(dep);
        if (found != null) return found;
      }
      stack.removeLast();
      mark[node] = 2;
      return null;
    }

    for (final node in graph.keys) {
      final found = visit(node);
      if (found != null) return found;
    }
    return null;
  }

  static String _fingerprint(Map<String, Object?> value) =>
      sha256.convert(utf8.encode(_canonicalJson(value))).toString();
}

class _PendingOperation {
  _PendingOperation(this.fingerprint, this.future);
  final String fingerprint;
  final Future<OrchestrationResult> future;
}

Map<String, Object?>? _baselineFingerprint(DeliveryBaseline? baseline) {
  if (baseline == null) return null;
  return {
    'status': baseline.status.wire,
    'source': baseline.source,
    'root': baseline.worktree?.root,
    'version': baseline.worktree?.version,
    'manifestDigest': baseline.manifestDigest,
    'truncated': baseline.truncated,
    'issues': baseline.issues,
  };
}

String _canonicalJson(Object? value) {
  Object? normalize(Object? node) {
    if (node is Map) {
      final keys = node.keys.map((k) => '$k').toList()..sort();
      return {for (final key in keys) key: normalize(node[key])};
    }
    if (node is Iterable) return [for (final item in node) normalize(item)];
    return node;
  }

  return jsonEncode(normalize(value));
}

/// Persistent event-sourced storage for delivery tasks (Stash #20 AC1).
///
/// One sidecar per session sits beside the conversation and legacy ledgers:
/// `<config>/projects/<project>/<session>.delivery-state.jsonl`. It is a
/// versioned JSONL log: a `meta` line
/// (`type,schemaVersion,sessionId,createdAt`), optional bounded `snapshot`
/// lines (`seq,tasks,seenEvents,idempotency`) and append-only `event` lines
/// (`type,schemaVersion,seq,id,taskId,kind,at,actor,idempotencyKey?,data`)
/// with kinds `created`, `transition`, `evidence` and `budget`. Every write
/// takes a blocking exclusive file lock on `<file>.lock`, re-reads the latest
/// state, validates the state-machine transition or idempotent replay, writes
/// a temp file atomically and renames it over the main file, and keeps the
/// latest complete atomic write in `.bak` (including a compacted snapshot).
///
/// Recovery and rollback rules: files are never edited in place and rejected
/// transitions append nothing; a phase has no general backward transition
/// (only `verify -> running` for verifier-requested rework), and
/// `deploying -> failed` is the terminal failure path with recovery evidence
/// left to AC7. If the main file is damaged (corrupt line, unreadable or
/// structure-invalid snapshot, missing snapshot base, conflicting events) a
/// valid `.bak` is preferred, merging any valid newer event tail, and the
/// recovered state stays `degraded` (persisted in metadata) so completion
/// stays fail-closed. If no usable backup exists, reads degrade to the
/// salvaged view with `writeBlocked` set and every write is refused
/// (`store_corrupt`) so the damaged main is not overwritten with partial
/// data. A newer or unknown schema version is not trusted at all
/// (`untrusted`), and writes are refused rather than overwriting it; there is
/// no automatic schema downgrade.
///
/// Legacy bridge (#19): sessions with a `DeliveryLedger` host declaration or
/// an active `/goal` but no state-machine record are migrated on resume (or
/// explicitly via [DeliveryTaskStore.migrateLegacy]). The task's authoritative
/// lifecycle lives here; the delivery ledger keeps its ticket/evidence role
/// and GoalStateStore keeps the goal baseline manifest. Migration imports the
/// original GoalStateStore baseline when it is valid; when it is missing or
/// corrupt the migrated task is explicitly `baseline.unavailable`, which
/// blocks `verify -> accepted` and `deploying -> done` instead of pretending
/// the current worktree is the original baseline. Migration never modifies the
/// legacy declaration, ledger or goal state files, so rolling back to #19 is
/// removing/archiving this sidecar (the old files remain intact); a migrated
/// task with unavailable baseline stays readable and cancellable but cannot
/// auto-complete. [DeliveryTaskStore.inspectLegacy] reports any contradiction
/// between the sidecar and the legacy declaration instead of double-writing.
///
/// Trust boundary: the sidecar is protected like the session conversation and
/// ledger (local file permissions only). A process that can already write the
/// config directory can alter it; this is not tamper-proof against such a
/// process and does not claim to be. Trusted facts and evidence integrity are
/// the host/verifier's job (AC2).
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../util/json.dart';
import 'delivery_ledger.dart';
import 'delivery_state.dart';
import 'goal_state_store.dart';
import 'risk_test_matrix.dart' show extractBaselineFailures;
import 'session.dart';

/// Largest sidecar we will read or write. Writes that cannot fit after
/// compaction are refused (`store_too_large`) rather than truncated.
const maxDeliveryStateFileBytes = 1024 * 1024;

/// Event count after which the writer replaces the event log with a snapshot
/// plus subsequent events.
const maxDeliveryStateEvents = 240;

/// Error codes returned by [DeliveryTaskError].
abstract final class DeliveryTaskErrorCode {
  static const notFound = 'task_not_found';
  static const illegalTransition = 'illegal_transition';
  static const actorNotAllowed = 'actor_not_allowed';
  static const invalidInput = 'invalid_input';
  static const idempotencyConflict = 'idempotency_conflict';
  static const duplicateConflict = 'duplicate_conflict';
  static const storeUntrusted = 'store_untrusted';
  static const storeDegraded = 'store_degraded';
  static const storeTooLarge = 'store_too_large';
  static const baselineUnavailable = 'baseline_unavailable';
  static const budgetExhausted = 'budget_exhausted';
  static const taskTerminal = 'task_terminal';
  static const lockFailed = 'lock_failed';
  static const ioError = 'store_io_error';
  static const storeCorrupt = 'store_corrupt';
}

class DeliveryTaskError implements Exception {
  const DeliveryTaskError(this.code, this.message, {this.details});

  final String code;
  final String message;
  final Map<String, Object?>? details;

  @override
  String toString() => 'DeliveryTaskError($code): $message';
}

class DeliveryTaskWriteResult {
  const DeliveryTaskWriteResult({
    required this.task,
    required this.duplicate,
    this.eventId,
  });

  final DeliveryTask task;

  /// True when an event id or idempotency key matched an earlier operation:
  /// nothing was appended and [task] is the current persisted task.
  final bool duplicate;

  final String? eventId;
}

class DeliveryTaskStoreView {
  const DeliveryTaskStoreView({
    required this.tasks,
    required this.events,
    required this.degraded,
    required this.issues,
    required this.untrusted,
    required this.schemaVersion,
    required this.duplicateEvents,
    this.writeBlocked = false,
  });

  final Map<String, DeliveryTask> tasks;

  /// The retained event lines as stored (after the last snapshot).
  final List<Map<String, Object?>> events;
  final bool degraded;
  final List<String> issues;
  final bool untrusted;

  /// True when the main file is damaged and no valid backup restores a
  /// complete state; writes are refused so the damaged main is not
  /// overwritten with partial data.
  final bool writeBlocked;
  final int? schemaVersion;
  final int duplicateEvents;

  List<DeliveryTask> get taskList {
    final list = tasks.values.toList();
    list.sort((a, b) {
      final byCreated = a.createdAt.compareTo(b.createdAt);
      if (byCreated != 0) return byCreated;
      return a.taskId.compareTo(b.taskId);
    });
    return list;
  }

  List<DeliveryTask> get activeTasks => [
    for (final task in taskList)
      if (!task.isTerminal) task,
  ];

  /// The most recently created active task, if any.
  DeliveryTask? get activeTask {
    final active = activeTasks;
    return active.isEmpty ? null : active.last;
  }
}

class DeliveryMigrationResult {
  const DeliveryMigrationResult({
    required this.migrated,
    this.task,
    this.source,
    this.issues = const [],
  });

  /// Whether this call created the migrated task.
  final bool migrated;
  final DeliveryTask? task;

  /// `delivery-task` (legacy host declaration) or `goal` (/goal).
  final String? source;
  final List<String> issues;
}

class DeliveryBridgeReport {
  const DeliveryBridgeReport({
    required this.activeTask,
    required this.legacyAcceptanceCriteria,
    required this.legacySource,
    required this.issues,
    required this.degraded,
    required this.untrusted,
  });

  final DeliveryTask? activeTask;
  final String? legacyAcceptanceCriteria;
  final String? legacySource;

  /// Contradictions between the state machine and #19 legacy state, plus
  /// store health issues. Empty means the bridge is consistent.
  final List<String> issues;
  final bool degraded;
  final bool untrusted;

  bool get consistent => issues.isEmpty;
}

/// The delivery task store of one session (or explicit sidecar file).
class DeliveryTaskStore {
  DeliveryTaskStore._(this.file, this.sessionId);

  final String file;
  final String? sessionId;

  static int _tmpCounter = 0;

  static String fileForSession(AgentSession session) => p.join(
    session.paths.projectDir(session.cwd),
    '${session.sessionId}.delivery-state.jsonl',
  );

  static DeliveryTaskStore forSession(AgentSession session) =>
      DeliveryTaskStore._(fileForSession(session), session.sessionId);

  static DeliveryTaskStore openFile(String file, {String? sessionId}) =>
      DeliveryTaskStore._(file, sessionId);

  String get backupFile => '$file.bak';

  // --- Public reads --------------------------------------------------------------

  DeliveryTaskStoreView load() {
    final state = _loadState();
    final tasks = LinkedHashMap<String, DeliveryTask>.from(state.tasks);
    return DeliveryTaskStoreView(
      tasks: Map.unmodifiable(tasks),
      events: [for (final event in state.events) Map<String, Object?>.of(event)],
      degraded: state.degraded,
      issues: List.unmodifiable([...state.issues]),
      untrusted: state.untrusted,
      writeBlocked: state.writeBlocked,
      schemaVersion: state.schemaVersion,
      duplicateEvents: state.duplicateEvents,
    );
  }

  List<DeliveryTask> get tasks => load().taskList;

  DeliveryTask? task(String taskId) => load().tasks[taskId];

  DeliveryTask? taskByIdempotencyKey(String idempotencyKey) {
    final key = idempotencyKey.trim();
    if (key.isEmpty) return null;
    final state = _loadState();
    for (final task in state.tasks.values) {
      if (task.idempotencyKey == key) return task;
    }
    return null;
  }

  /// Whether the legacy host declaration of [session] currently matches
  /// [acceptanceCriteria].
  bool legacyDeclarationMatches(
    AgentSession session,
    String acceptanceCriteria,
  ) {
    final declaration = _readLegacyDeclaration(session);
    if (declaration == null) return false;
    final ac = asText(declaration['acceptanceCriteria']);
    return ac != null && _legacyAcMatches(acceptanceCriteria, ac);
  }

  DeliveryTask? get activeTask => load().activeTask;

  List<DeliveryTask> get activeTasks => load().activeTasks;

  bool get degraded => load().degraded;

  List<String> get issues => load().issues;

  bool get untrusted => load().untrusted;

  // --- Creation ------------------------------------------------------------------

  DeliveryTaskWriteResult createTask({
    required String acceptanceCriteria,
    required String userWords,
    required String idempotencyKey,
    required DeliveryActor actor,
    String? sessionId,
    String? taskId,
    List<String> dependencies = const [],
    String? origin,
    String? migratedFrom,
    DeliveryBaseline? baseline,
    DeliveryWorktree? worktree,
    String? cwd,
    DeliveryBudget? repairBudget,
    DeliveryBudget? deployBudget,
    List<DeliveryEvidenceRef> evidenceRefs = const [],
    DeliveryPhase initialPhase = DeliveryPhase.ready,
    String? createdAt,
  }) {
    if (actor != DeliveryActor.host && actor != DeliveryActor.system) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.actorNotAllowed,
        'only host or system may create a host delivery task',
      );
    }
    if (initialPhase != DeliveryPhase.draft &&
        initialPhase != DeliveryPhase.ready) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'a task may only start in draft or ready',
      );
    }
    final ac = sanitizeDeliveryText(acceptanceCriteria);
    if (ac.trim().isEmpty) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'acceptanceCriteria must not be empty',
      );
    }
    final wordsRaw = sanitizeDeliveryText(userWords);
    final words = wordsRaw.trim().isEmpty ? ac : wordsRaw;
    final key = idempotencyKey.trim();
    if (key.isEmpty) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'idempotencyKey must not be empty',
      );
    }
    final requestedSession = sessionId?.trim();
    if (this.sessionId != null &&
        requestedSession != null &&
        requestedSession.isNotEmpty &&
        requestedSession != this.sessionId) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'sessionId does not match this delivery task store',
      );
    }
    final effectiveSession =
        requestedSession != null && requestedSession.isNotEmpty
        ? requestedSession
        : (this.sessionId ?? 'local');
    final trimmedTaskId = taskId?.trim();
    final requestedTaskId = trimmedTaskId == null || trimmedTaskId.isEmpty
        ? null
        : trimmedTaskId;
    if (requestedTaskId != null && !_validTaskId(requestedTaskId)) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'taskId is not a safe identifier',
      );
    }
    final effectiveTaskId = requestedTaskId ?? newDeliveryId('task');
    final deps = <String>[];
    for (final raw in dependencies) {
      final dep = raw.trim();
      if (dep.isEmpty) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.invalidInput,
          'dependency ids must not be empty',
        );
      }
      if (dep == effectiveTaskId) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.invalidInput,
          'a task cannot depend on itself',
        );
      }
      if (!deps.contains(dep)) deps.add(dep);
      if (deps.length > maxDeliveryDependencies) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.invalidInput,
          'too many dependencies',
        );
      }
    }
    DeliveryBaseline effectiveBaseline;
    if (baseline != null) {
      effectiveBaseline = baseline;
    } else {
      if (cwd == null) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.invalidInput,
          'baseline or cwd is required to create a task',
        );
      }
      effectiveBaseline = DeliveryBaseline.capture(
        cwd: cwd,
        source: origin ?? 'host_declared',
      );
    }
    final effectiveWorktree =
        worktree ??
        effectiveBaseline.worktree ??
        (cwd == null ? null : DeliveryWorktree.resolve(cwd));
    if (effectiveWorktree == null) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'worktree is required to create a task',
      );
    }
    final repair = repairBudget ?? DeliveryBudget.defaults(kind: 'repair');
    final deploy = deployBudget ?? DeliveryBudget.defaults(kind: 'deploy');
    _validateBudget(repair);
    _validateBudget(deploy);
    final created = sanitizeDeliveryText(
      createdAt ?? DateTime.now().toUtc().toIso8601String(),
      maxChars: 80,
    );

    return _withLock(() {
      final state = _loadState();
      _requireWritable(state);
      for (final existing in state.tasks.values) {
        if (existing.idempotencyKey != key) continue;
        if (requestedTaskId != null && requestedTaskId != existing.taskId) {
          throw DeliveryTaskError(
            DeliveryTaskErrorCode.idempotencyConflict,
            'idempotency key already created task ${existing.taskId}',
          );
        }
        if (normalizeDeliveryAc(existing.acceptanceCriteria) !=
                normalizeDeliveryAc(ac) ||
            existing.sessionId != effectiveSession) {
          throw const DeliveryTaskError(
            DeliveryTaskErrorCode.idempotencyConflict,
            'idempotency key was used for a different task scope',
          );
        }
        return DeliveryTaskWriteResult(task: existing, duplicate: true);
      }
      if (state.tasks.containsKey(effectiveTaskId)) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.idempotencyConflict,
          'task id $effectiveTaskId already exists with another key',
        );
      }
      final now = _now();
      final refs = _prepareIncomingRefs(evidenceRefs, effectiveTaskId, now);
      if (_mergeEvidenceRefs(const [], refs) == null) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.duplicateConflict,
          'duplicate evidence reference ids with different content',
        );
      }
      final seq = state.lastSeq + 1;
      final task = DeliveryTask(
        taskId: effectiveTaskId,
        sessionId: effectiveSession,
        userWords: words,
        acceptanceCriteria: ac,
        dependencies: List.unmodifiable(deps),
        worktree: effectiveWorktree,
        baseline: effectiveBaseline,
        phase: initialPhase,
        evidenceRefs: List.unmodifiable(refs),
        repairBudget: repair,
        deployBudget: deploy,
        idempotencyKey: key,
        origin: origin ?? 'host',
        migratedFrom: migratedFrom,
        createdBy: actor,
        createdAt: created,
        updatedAt: now,
        lastSeq: seq,
      );
      final eventId = newDeliveryId('evt');
      final event = <String, Object?>{
        'type': 'event',
        'schemaVersion': deliveryTaskSchemaVersion,
        'seq': seq,
        'id': eventId,
        'taskId': effectiveTaskId,
        'kind': 'created',
        'at': now,
        'actor': actor.wire,
        'data': {'task': task.toJson()},
      };
      final fingerprint = _eventFingerprintFromFields(
        taskId: effectiveTaskId,
        kind: 'created',
        actor: actor.wire,
        idempotencyKey: null,
        data: asMap(event['data']),
      );
      state.tasks[effectiveTaskId] = task;
      state.events.add(event);
      state.eventFingerprints[eventId] = fingerprint;
      state.lastSeq = seq;
      state.meta ??= {
        'type': 'meta',
        'schemaVersion': deliveryTaskSchemaVersion,
        'sessionId': effectiveSession,
        'createdAt': now,
      };
      _persistUnlocked(state);
      return DeliveryTaskWriteResult(
        task: task,
        duplicate: false,
        eventId: eventId,
      );
    });
  }

  // --- State transitions ---------------------------------------------------------

  DeliveryTaskWriteResult transition({
    required String taskId,
    required DeliveryPhase to,
    required DeliveryActor actor,
    String? reason,
    String? cancelReason,
    String? finalReason,
    String? idempotencyKey,
    String? eventId,
    List<DeliveryEvidenceRef> evidenceRefs = const [],
  }) {
    final rawKey = idempotencyKey?.trim();
    final key = rawKey == null || rawKey.isEmpty ? null : rawKey;
    final rawEventId = eventId?.trim();
    final providedEventId =
        rawEventId == null || rawEventId.isEmpty ? null : rawEventId;
    if (providedEventId != null && !_validEventId(providedEventId)) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'eventId is not a safe identifier',
      );
    }
    final cleanedReason = sanitizeDeliveryText(reason ?? '', maxChars: 1200);
    String? cancelText;
    String? finalText;
    if (to == DeliveryPhase.cancelled) {
      cancelText = sanitizeDeliveryText(
        cancelReason ?? reason ?? '',
        maxChars: 1200,
      );
      if (cancelText.isEmpty) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.invalidInput,
          'cancellation requires a non-empty reason',
        );
      }
      final candidate = sanitizeDeliveryText(
        finalReason ?? cancelText,
        maxChars: 1200,
      );
      finalText = candidate.isEmpty ? cancelText : candidate;
    } else if (to.isTerminal) {
      final why = sanitizeDeliveryText(
        finalReason ?? reason ?? '',
        maxChars: 1200,
      );
      finalText = why.isEmpty ? to.wire : why;
    }

    return _withLock(() {
      final state = _loadState();
      _requireWritable(state);
      final task = state.tasks[taskId];
      if (task == null) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.notFound,
          'delivery task $taskId does not exist',
        );
      }
      final now = _now();
      final normalizedRefs = _prepareIncomingRefs(
        evidenceRefs,
        taskId,
        now,
      );
      if (_mergeEvidenceRefs(task.evidenceRefs, normalizedRefs) == null) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.duplicateConflict,
          'duplicate evidence reference ids with different content',
        );
      }
      final data = <String, Object?>{
        'from': task.phase.wire,
        'to': to.wire,
        if (cleanedReason.isNotEmpty) 'reason': cleanedReason,
        if (to == DeliveryPhase.cancelled) 'cancelReason': cancelText,
        if (to.isTerminal) 'finalReason': finalText,
        if (normalizedRefs.isNotEmpty)
          'evidenceRefs': [for (final ref in normalizedRefs) ref.toJson()],
      };
      final fingerprint = _eventFingerprintFromFields(
        taskId: taskId,
        kind: 'transition',
        actor: actor.wire,
        idempotencyKey: key,
        data: data,
      );
      if (providedEventId != null) {
        final existingFingerprint = state.eventFingerprints[providedEventId];
        if (existingFingerprint != null) {
          if (existingFingerprint == fingerprint) {
            return DeliveryTaskWriteResult(
              task: task,
              duplicate: true,
              eventId: providedEventId,
            );
          }
          throw DeliveryTaskError(
            DeliveryTaskErrorCode.duplicateConflict,
            'event id $providedEventId was already used for another event',
          );
        }
      }
      if (key != null) {
        final existing =
            state.idempotency[_idempotencyNamespace(taskId, key)];
        if (existing != null) {
          if (existing.fingerprint == fingerprint) {
            return DeliveryTaskWriteResult(
              task: task,
              duplicate: true,
              eventId: existing.eventId,
            );
          }
          throw const DeliveryTaskError(
            DeliveryTaskErrorCode.idempotencyConflict,
            'idempotency key was already used for a different operation',
          );
        }
      }
      if (task.isTerminal) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.taskTerminal,
          'task is already terminal in phase ${task.phase.wire}',
          details: {'phase': task.phase.wire},
        );
      }
      if (!isDeliveryTransitionLegal(task.phase, to)) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.illegalTransition,
          'illegal delivery transition ${task.phase.wire} -> ${to.wire}',
          details: {
            'from': task.phase.wire,
            'to': to.wire,
            'allowed': [
              for (final next in deliveryTransitionActors[task.phase]?.keys ??
                  const <DeliveryPhase>[])
                next.wire,
            ],
          },
        );
      }
      if (!isDeliveryActorAllowed(actor, task.phase, to)) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.actorNotAllowed,
          'actor ${actor.wire} may not perform '
          '${task.phase.wire} -> ${to.wire}',
          details: {
            'from': task.phase.wire,
            'to': to.wire,
            'actor': actor.wire,
            'allowedActors': [
              for (final allowed in deliveryActorsForTransition(
                task.phase,
                to,
              ))
                allowed.wire,
            ],
          },
        );
      }
      if (to == DeliveryPhase.accepted || to == DeliveryPhase.done) {
        if (state.degraded) {
          throw DeliveryTaskError(
            DeliveryTaskErrorCode.storeDegraded,
            'delivery state is degraded after recovery; completion fails closed',
            details: {'issues': [...state.issues]},
          );
        }
        final blocker = task.completionBlocker;
        if (blocker != null) {
          throw DeliveryTaskError(
            DeliveryTaskErrorCode.baselineUnavailable,
            'completion blocked: $blocker',
            details: {
              'blocker': blocker,
              'baselineStatus': task.baseline.status.wire,
              'baselineIssues': [...task.baseline.issues],
            },
          );
        }
      }
      final seq = state.lastSeq + 1;
      final eventIdOut = providedEventId ?? newDeliveryId('evt');
      final updated = _applyTransitionToTask(
        task,
        to: to,
        at: now,
        seq: seq,
        incomingRefs: normalizedRefs,
        cancelText: cancelText,
        finalText: finalText,
      );
      if (updated == null) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.duplicateConflict,
          'evidence reference conflict while transitioning',
        );
      }
      final event = <String, Object?>{
        'type': 'event',
        'schemaVersion': deliveryTaskSchemaVersion,
        'seq': seq,
        'id': eventIdOut,
        'taskId': taskId,
        'kind': 'transition',
        'at': now,
        'actor': actor.wire,
        'idempotencyKey': ?key,
        'data': data,
      };
      state.tasks[taskId] = updated;
      state.events.add(event);
      state.eventFingerprints[eventIdOut] = fingerprint;
      state.lastSeq = seq;
      if (key != null) {
        state.idempotency[_idempotencyNamespace(taskId, key)] =
            _IdempotencyRecord(
              taskId: taskId,
              eventId: eventIdOut,
              fingerprint: fingerprint,
            );
      }
      _persistUnlocked(state);
      return DeliveryTaskWriteResult(
        task: updated,
        duplicate: false,
        eventId: eventIdOut,
      );
    });
  }

  /// Cancels an active task; [reason] is required and becomes both the
  /// cancellation reason and final reason. Repeated cancel with the same
  /// idempotency key replays as a duplicate; a later different cancel is
  /// rejected because `cancelled` is terminal.
  DeliveryTaskWriteResult cancelTask({
    required String taskId,
    required String reason,
    required DeliveryActor actor,
    String? idempotencyKey,
    String? eventId,
  }) {
    final cleaned = sanitizeDeliveryText(reason, maxChars: 1200);
    if (cleaned.isEmpty) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'cancellation requires a non-empty reason',
      );
    }
    return transition(
      taskId: taskId,
      to: DeliveryPhase.cancelled,
      actor: actor,
      reason: cleaned,
      cancelReason: cleaned,
      idempotencyKey: idempotencyKey,
      eventId: eventId,
    );
  }

  // --- Evidence references and budgets -------------------------------------------

  /// Appends evidence references to an active task. Only the reference text
  /// and who supplied it are recorded; trust/integrity is judged elsewhere.
  DeliveryTaskWriteResult addEvidenceRefs({
    required String taskId,
    required List<DeliveryEvidenceRef> refs,
    required DeliveryActor actor,
    String? idempotencyKey,
    String? eventId,
  }) {
    if (refs.isEmpty) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'at least one evidence reference is required',
      );
    }
    final rawKey = idempotencyKey?.trim();
    final key = rawKey == null || rawKey.isEmpty ? null : rawKey;
    final rawEventId = eventId?.trim();
    final providedEventId =
        rawEventId == null || rawEventId.isEmpty ? null : rawEventId;
    if (providedEventId != null && !_validEventId(providedEventId)) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'eventId is not a safe identifier',
      );
    }
    return _withLock(() {
      final state = _loadState();
      _requireWritable(state);
      final task = state.tasks[taskId];
      if (task == null) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.notFound,
          'delivery task $taskId does not exist',
        );
      }
      final now = _now();
      final normalized = _prepareIncomingRefs(refs, taskId, now);
      final data = <String, Object?>{
        'refs': [for (final ref in normalized) ref.toJson()],
      };
      final fingerprint = _eventFingerprintFromFields(
        taskId: taskId,
        kind: 'evidence',
        actor: actor.wire,
        idempotencyKey: key,
        data: data,
      );
      if (providedEventId != null) {
        final existingFingerprint = state.eventFingerprints[providedEventId];
        if (existingFingerprint != null) {
          if (existingFingerprint == fingerprint) {
            return DeliveryTaskWriteResult(
              task: task,
              duplicate: true,
              eventId: providedEventId,
            );
          }
          throw DeliveryTaskError(
            DeliveryTaskErrorCode.duplicateConflict,
            'event id $providedEventId was already used for another event',
          );
        }
      }
      if (key != null) {
        final existing =
            state.idempotency[_idempotencyNamespace(taskId, key)];
        if (existing != null) {
          if (existing.fingerprint == fingerprint) {
            return DeliveryTaskWriteResult(
              task: task,
              duplicate: true,
              eventId: existing.eventId,
            );
          }
          throw const DeliveryTaskError(
            DeliveryTaskErrorCode.idempotencyConflict,
            'idempotency key was already used for a different operation',
          );
        }
      }
      if (task.isTerminal) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.taskTerminal,
          'task is already terminal in phase ${task.phase.wire}',
          details: {'phase': task.phase.wire},
        );
      }
      final merged = _mergeEvidenceRefs(task.evidenceRefs, normalized);
      if (merged == null) {
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.duplicateConflict,
          'duplicate evidence reference ids with different content',
        );
      }
      final noChange = merged.length == task.evidenceRefs.length;
      if (noChange && key == null && providedEventId == null) {
        return DeliveryTaskWriteResult(task: task, duplicate: true);
      }
      // A no-op call that supplies an eventId/idempotencyKey still records
      // the event so those identifiers are occupied and later different
      // operations cannot silently reuse them.
      final seq = state.lastSeq + 1;
      final eventIdOut = providedEventId ?? newDeliveryId('evt');
      final updated = task.copyWith(
        evidenceRefs: merged,
        updatedAt: now,
        lastSeq: seq,
      );
      final event = <String, Object?>{
        'type': 'event',
        'schemaVersion': deliveryTaskSchemaVersion,
        'seq': seq,
        'id': eventIdOut,
        'taskId': taskId,
        'kind': 'evidence',
        'at': now,
        'actor': actor.wire,
        'idempotencyKey': ?key,
        'data': data,
      };
      state.tasks[taskId] = updated;
      state.events.add(event);
      state.eventFingerprints[eventIdOut] = fingerprint;
      state.lastSeq = seq;
      if (key != null) {
        state.idempotency[_idempotencyNamespace(taskId, key)] =
            _IdempotencyRecord(
              taskId: taskId,
              eventId: eventIdOut,
              fingerprint: fingerprint,
            );
      }
      _persistUnlocked(state);
      return DeliveryTaskWriteResult(
        task: updated,
        duplicate: noChange,
        eventId: eventIdOut,
      );
    });
  }

  /// Consumes one unit of a task's repair (`repair`) or deployment (`deploy`)
  /// budget. Requires an idempotency key so a retried call cannot double
  /// spend; a retry with the same key replays as a duplicate even if the
  /// budget has since become exhausted.
  DeliveryTaskWriteResult consumeBudget({
    required String taskId,
    required String kind,
    required DeliveryActor actor,
    required String idempotencyKey,
    String? reason,
  }) {
    if (kind != 'repair' && kind != 'deploy') {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        "budget kind must be 'repair' or 'deploy'",
      );
    }
    final key = idempotencyKey.trim();
    if (key.isEmpty) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'consumeBudget requires a non-empty idempotencyKey',
      );
    }
    final allowedActors = kind == 'repair'
        ? const {
            DeliveryActor.host,
            DeliveryActor.verifier,
            DeliveryActor.system,
          }
        : const {DeliveryActor.host, DeliveryActor.system};
    if (!allowedActors.contains(actor)) {
      throw DeliveryTaskError(
        DeliveryTaskErrorCode.actorNotAllowed,
        'actor ${actor.wire} may not consume the $kind budget',
      );
    }
    final cleanedReason = sanitizeDeliveryText(reason ?? '', maxChars: 1200);
    return _withLock(() {
      final state = _loadState();
      _requireWritable(state);
      final task = state.tasks[taskId];
      if (task == null) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.notFound,
          'delivery task $taskId does not exist',
        );
      }
      final data = <String, Object?>{
        'kind': kind,
        if (cleanedReason.isNotEmpty) 'reason': cleanedReason,
      };
      final fingerprint = _eventFingerprintFromFields(
        taskId: taskId,
        kind: 'budget',
        actor: actor.wire,
        idempotencyKey: key,
        data: data,
      );
      final existing = state.idempotency[_idempotencyNamespace(taskId, key)];
      if (existing != null) {
        if (existing.fingerprint == fingerprint) {
          return DeliveryTaskWriteResult(
            task: task,
            duplicate: true,
            eventId: existing.eventId,
          );
        }
        throw const DeliveryTaskError(
          DeliveryTaskErrorCode.idempotencyConflict,
          'idempotency key was already used for a different operation',
        );
      }
      if (task.isTerminal) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.taskTerminal,
          'task is already terminal in phase ${task.phase.wire}',
          details: {'phase': task.phase.wire},
        );
      }
      final before = kind == 'repair' ? task.repairBudget : task.deployBudget;
      if (before.exhausted) {
        throw DeliveryTaskError(
          DeliveryTaskErrorCode.budgetExhausted,
          '$kind budget exhausted (${before.used}/${before.limit})',
          details: {
            'kind': kind,
            'used': before.used,
            'limit': before.limit,
          },
        );
      }
      final now = _now();
      final seq = state.lastSeq + 1;
      final eventId = newDeliveryId('evt');
      final after = before.consume();
      final updated = task.copyWith(
        repairBudget: kind == 'repair' ? after : null,
        deployBudget: kind == 'deploy' ? after : null,
        updatedAt: now,
        lastSeq: seq,
      );
      final event = <String, Object?>{
        'type': 'event',
        'schemaVersion': deliveryTaskSchemaVersion,
        'seq': seq,
        'id': eventId,
        'taskId': taskId,
        'kind': 'budget',
        'at': now,
        'actor': actor.wire,
        'idempotencyKey': key,
        'data': data,
      };
      state.tasks[taskId] = updated;
      state.events.add(event);
      state.eventFingerprints[eventId] = fingerprint;
      state.lastSeq = seq;
      state.idempotency[_idempotencyNamespace(taskId, key)] =
          _IdempotencyRecord(
            taskId: taskId,
            eventId: eventId,
            fingerprint: fingerprint,
          );
      _persistUnlocked(state);
      return DeliveryTaskWriteResult(
        task: updated,
        duplicate: false,
        eventId: eventId,
      );
    });
  }

  // --- Legacy #19 bridge and migration -------------------------------------------

  /// Migrates a session's current legacy #19 task declaration or active goal
  /// into a state-machine record, matching the current legacy record even
  /// when earlier terminal tasks remain in the sidecar. Idempotent: a
  /// repeated call returns the already-active matching task. A legacy session
  /// with no declaration and no active delivery goal is left alone (no sidecar
  /// is created), so ordinary sessions stay ordinary.
  DeliveryMigrationResult migrateLegacy(AgentSession session) {
    final state = _loadState();
    if (state.untrusted) {
      return DeliveryMigrationResult(
        migrated: false,
        issues: [...state.issues, 'delivery_state_untrusted'],
      );
    }
    if (state.writeBlocked) {
      return DeliveryMigrationResult(
        migrated: false,
        issues: [...state.issues, 'delivery_state_write_blocked'],
      );
    }
    final declaration = _readLegacyDeclaration(session);
    if (declaration != null) {
      final ac = asText(declaration['acceptanceCriteria']);
      if (ac != null) {
        return _migrateDeclared(session, declaration, state.issues);
      }
    }
    final goal = _activeLegacyGoal(session);
    if (goal != null && DeliveryLedger.hasActiveTask(session)) {
      return _migrateGoal(session, goal.condition, goal.recordUuid, state.issues);
    }
    return DeliveryMigrationResult(
      migrated: false,
      issues: List.unmodifiable(state.issues),
    );
  }

  DeliveryMigrationResult _cancelSupersededActive(
    List<DeliveryTask> active,
    String reason,
  ) {
    for (final task in active) {
      if (task.isTerminal) continue;
      try {
        cancelTask(
          taskId: task.taskId,
          reason: reason,
          actor: DeliveryActor.system,
        );
      } on DeliveryTaskError catch (error) {
        if (error.code == DeliveryTaskErrorCode.taskTerminal) continue;
        return DeliveryMigrationResult(
          migrated: false,
          issues: [error.code, error.message],
        );
      } on Object catch (error) {
        return DeliveryMigrationResult(migrated: false, issues: ['$error']);
      }
    }
    return const DeliveryMigrationResult(migrated: false);
  }

  DeliveryMigrationResult _migrateDeclared(
    AgentSession session,
    Map<String, Object?> declaration,
    List<String> storeIssues,
  ) {
    final ac = asText(declaration['acceptanceCriteria']);
    if (ac == null) {
      return DeliveryMigrationResult(
        migrated: false,
        issues: [...storeIssues, 'legacy_declaration_missing_ac'],
      );
    }
    final state = _loadState();
    final active = state.activeTasks;
    for (final task in active) {
      if (_legacyAcMatches(task.acceptanceCriteria, ac)) {
        return DeliveryMigrationResult(
          migrated: false,
          task: task,
          source: 'delivery-task',
          issues: [...storeIssues],
        );
      }
    }
    final cancelled = _cancelSupersededActive(
      active,
      'superseded by legacy declaration migration',
    );
    if (cancelled.issues.isNotEmpty) {
      return DeliveryMigrationResult(
        migrated: false,
        source: 'delivery-task',
        issues: [...storeIssues, ...cancelled.issues],
      );
    }
    final now = _now();
    final storedWorktree = _storedWorktree(declaration['worktree']);
    final liveWorktree = DeliveryWorktree.resolve(session.cwd);
    final worktree = storedWorktree ?? liveWorktree;
    final baseline = DeliveryBaseline.unavailable(
      source: 'legacy_declaration',
      issues: const ['legacy_baseline_unavailable'],
      worktreeRoot: storedWorktree?.root,
      worktreeVersion: storedWorktree?.version,
    );
    final evidenceRefs = <DeliveryEvidenceRef>[];
    final ledgerRef = _legacyFileRef(
      DeliveryLedger.fileFor(session),
      'delivery_ledger',
      now,
    );
    if (ledgerRef != null) evidenceRefs.add(ledgerRef);
    final digest = _shortHash(
      '${session.sessionId}\u0000${normalizeDeliveryAc(ac)}',
    );
    final baseKey = 'legacy_declaration:$digest';
    for (var attempt = 0; attempt < 10; attempt++) {
      final key = attempt == 0 ? baseKey : '$baseKey:attempt:$attempt';
      final candidateId = attempt == 0
          ? 'legacy_${digest.substring(0, 16)}'
          : 'legacy_${digest.substring(0, 12)}_$attempt';
      try {
        final result = createTask(
          acceptanceCriteria: ac,
          userWords: lastUserPrompt(session) ?? ac,
          idempotencyKey: key,
          actor: DeliveryActor.system,
          sessionId: session.sessionId,
          taskId: candidateId,
          baseline: baseline,
          worktree: worktree,
          origin: 'declared',
          migratedFrom: 'legacy_declaration',
          evidenceRefs: evidenceRefs,
          createdAt: now,
        );
        if (result.task.isTerminal) continue;
        return DeliveryMigrationResult(
          migrated: !result.duplicate,
          task: result.task,
          source: 'delivery-task',
          issues: [...storeIssues, ...baseline.issues],
        );
      } on DeliveryTaskError catch (error) {
        if (error.code == DeliveryTaskErrorCode.idempotencyConflict &&
            attempt < 9) {
          continue;
        }
        return DeliveryMigrationResult(
          migrated: false,
          source: 'delivery-task',
          issues: [...storeIssues, error.code, error.message],
        );
      }
    }
    return DeliveryMigrationResult(
      migrated: false,
      source: 'delivery-task',
      issues: [...storeIssues, 'legacy_declaration_migration_attempts_exhausted'],
    );
  }

  DeliveryMigrationResult _migrateGoal(
    AgentSession session,
    String condition,
    String? recordUuid,
    List<String> storeIssues,
  ) {
    final state = _loadState();
    final active = state.activeTasks;
    final matching = [
      for (final task in active)
        if (_legacyAcMatches(task.acceptanceCriteria, condition)) task,
    ];
    final currentMatching = matching.isEmpty ? null : matching.last;
    final sameRecord =
        currentMatching == null ||
        recordUuid == null ||
        currentMatching.baseline.goalRecordUuid == recordUuid;
    if (currentMatching != null &&
        sameRecord &&
        matching.length == active.length) {
      return DeliveryMigrationResult(
        migrated: false,
        task: currentMatching,
        source: 'goal',
        issues: [...storeIssues],
      );
    }
    final superseded = [
      for (final task in active)
        if (!matching.contains(task)) task,
    ];
    final cancelResult = _cancelSupersededActive(
      superseded,
      'superseded by legacy goal migration',
    );
    if (cancelResult.issues.isNotEmpty) {
      return DeliveryMigrationResult(
        migrated: false,
        source: 'goal',
        issues: [...storeIssues, ...cancelResult.issues],
      );
    }
    if (currentMatching != null && sameRecord) {
      return DeliveryMigrationResult(
        migrated: false,
        task: currentMatching,
        source: 'goal',
        issues: [...storeIssues],
      );
    }
    if (currentMatching != null && !sameRecord) {
      final replaced = _cancelSupersededActive(
        matching,
        'goal baseline replaced by a new goal record',
      );
      if (replaced.issues.isNotEmpty) {
        return DeliveryMigrationResult(
          migrated: false,
          source: 'goal',
          issues: [...storeIssues, ...replaced.issues],
        );
      }
    }
    final now = _now();
    final chain = _sessionChain(session);
    final liveWorktree = DeliveryWorktree.resolve(session.cwd);
    final evidenceRefs = <DeliveryEvidenceRef>[];
    DeliveryBaseline baseline;
    if (recordUuid != null) {
      final restored = GoalStateStore.load(
        session: session,
        condition: condition,
        goalRecordUuid: recordUuid,
        chain: chain,
      );
      if (restored != null) {
        final failures = extractBaselineFailures(
          chain,
          beforeIndex: restored.startIndex,
        );
        baseline = DeliveryBaseline.fromSnapshot(
          worktree: DeliveryWorktree(
            root: liveWorktree.root,
            version: 'legacy_unknown',
          ),
          snapshot: restored.baseline,
          source: 'goal_state',
          startIndex: restored.startIndex,
          goalRecordUuid: recordUuid,
          conditionDigest: _sha256(condition),
          baselineFailuresDigest: baselineFailuresDigestFor(failures),
          capturedAt: now,
        );
        final ref = _legacyFileRef(
          GoalStateStore.fileFor(session),
          'goal_state',
          now,
        );
        if (ref != null) evidenceRefs.add(ref);
      } else {
        baseline = DeliveryBaseline.unavailable(
          source: 'legacy_goal_state',
          issues: const ['legacy_baseline_unavailable'],
          worktreeRoot: liveWorktree.root,
          worktreeVersion: 'legacy_unknown',
          goalRecordUuid: recordUuid,
          conditionDigest: _sha256(condition),
        );
      }
    } else {
      baseline = DeliveryBaseline.unavailable(
        source: 'legacy_goal_state',
        issues: const ['legacy_baseline_unavailable'],
        worktreeRoot: liveWorktree.root,
        worktreeVersion: 'legacy_unknown',
        conditionDigest: _sha256(condition),
      );
    }
    final ledgerRef = _legacyFileRef(
      DeliveryLedger.fileFor(session),
      'delivery_ledger',
      now,
    );
    if (ledgerRef != null) evidenceRefs.add(ledgerRef);
    final digest = _shortHash(
      '${session.sessionId}\u0000${recordUuid ?? _sha256(condition)}',
    );
    final baseKey = 'legacy_goal:$digest';
    for (var attempt = 0; attempt < 10; attempt++) {
      final key = attempt == 0 ? baseKey : '$baseKey:attempt:$attempt';
      final candidateId = attempt == 0
          ? 'legacy_${digest.substring(0, 16)}'
          : 'legacy_${digest.substring(0, 12)}_$attempt';
      try {
        final result = createTask(
          acceptanceCriteria: condition,
          userWords: lastUserPrompt(session) ?? condition,
          idempotencyKey: key,
          actor: DeliveryActor.system,
          sessionId: session.sessionId,
          taskId: candidateId,
          baseline: baseline,
          worktree: liveWorktree,
          origin: 'goal',
          migratedFrom: 'legacy_goal_state',
          evidenceRefs: evidenceRefs,
          createdAt: now,
        );
        if (result.task.isTerminal) continue;
        return DeliveryMigrationResult(
          migrated: !result.duplicate,
          task: result.task,
          source: 'goal',
          issues: [...storeIssues, ...baseline.issues],
        );
      } on DeliveryTaskError catch (error) {
        if (error.code == DeliveryTaskErrorCode.idempotencyConflict &&
            attempt < 9) {
          continue;
        }
        return DeliveryMigrationResult(
          migrated: false,
          source: 'goal',
          issues: [...storeIssues, error.code, error.message],
        );
      }
    }
    return DeliveryMigrationResult(
      migrated: false,
      source: 'goal',
      issues: [...storeIssues, 'legacy_goal_migration_attempts_exhausted'],
    );
  }

  /// Fail-closed check for the legacy edit gate: when legacy declaration/goal
  /// is active but the state-machine record has no active matching task
  /// (terminal or missing), edits are refused instead of proceeding on a
  /// contradictory legacy view. Returns null when consistent or when no task
  /// record exists yet (pre-migration legacy sessions stay unchanged).
  String? legacyGateProblem(
    AgentSession session,
    String legacyAcceptanceCriteria,
  ) {
    final state = _loadState();
    if (state.untrusted) return 'delivery state is untrusted';
    if (state.writeBlocked) return 'delivery state needs recovery';
    if (state.tasks.isEmpty) return null;
    for (final task in state.activeTasks) {
      if (_legacyAcMatches(task.acceptanceCriteria, legacyAcceptanceCriteria)) {
        return null;
      }
    }
    DeliveryTask? terminal;
    for (final task in state.tasks.values) {
      if (_legacyAcMatches(task.acceptanceCriteria, legacyAcceptanceCriteria)) {
        terminal = task;
      }
    }
    if (terminal != null && terminal.isTerminal) {
      return 'delivery task ${terminal.taskId} is already terminal '
          '(${terminal.phase.wire}) while the legacy declaration is active';
    }
    return 'delivery state has no active task matching the active legacy '
        'declaration';
  }

  /// Compares the state-machine view with #19 legacy state so callers/tests
  /// can detect a contradictory double-write instead of silently trusting
  /// either side.
  DeliveryBridgeReport inspectLegacy(AgentSession session) {
    final state = _loadState();
    final issues = <String>[...state.issues];
    if (state.untrusted) issues.add('delivery_state_untrusted');
    if (state.writeBlocked) issues.add('delivery_state_write_blocked');
    final active = state.activeTask;
    final declaration = _readLegacyDeclaration(session);
    final declarationAc = declaration == null
        ? null
        : asText(declaration['acceptanceCriteria']);
    final goal = _activeLegacyGoal(session);
    final goalActive = goal != null && DeliveryLedger.hasActiveTask(session);
    final legacyAc =
        declarationAc ?? (goalActive ? goal.condition : null);
    final legacySource = declarationAc != null
        ? 'delivery-task'
        : (goalActive ? 'goal' : null);
    if (active != null && legacyAc != null) {
      if (!_legacyAcMatches(active.acceptanceCriteria, legacyAc)) {
        issues.add('legacy_acceptance_criteria_mismatch');
      }
      if (declaration != null && active.origin == 'declared') {
        final stored = _storedWorktree(declaration['worktree']);
        if (stored != null &&
            (stored.root != active.worktree.root ||
                stored.version != active.worktree.version)) {
          issues.add('legacy_worktree_mismatch');
        }
      }
    }
    if (active != null &&
        active.origin == 'declared' &&
        declaration == null) {
      issues.add('legacy_declaration_missing');
    }
    if (active == null && legacyAc != null) {
      final terminalMatches = state.tasks.values.where(
        (task) =>
            task.isTerminal &&
            _legacyAcMatches(task.acceptanceCriteria, legacyAc),
      );
      issues.add(
        terminalMatches.isNotEmpty
            ? 'state_terminal_with_active_legacy'
            : 'missing_state_machine_record',
      );
    }
    if (goalActive &&
        active != null &&
        (active.origin == 'goal' ||
            active.migratedFrom == 'legacy_goal_state')) {
      final recordUuid = goal.recordUuid;
      if (recordUuid != null &&
          active.baseline.goalRecordUuid != recordUuid) {
        issues.add('legacy_goal_record_mismatch');
      }
      if (recordUuid != null &&
          active.baseline.usable &&
          active.baseline.manifestDigest != null) {
        final restored = GoalStateStore.load(
          session: session,
          condition: goal.condition,
          goalRecordUuid: recordUuid,
          chain: _sessionChain(session),
        );
        if (restored == null) {
          issues.add('legacy_goal_state_unavailable');
        } else if (manifestDigestFor(restored.baseline.files) !=
            active.baseline.manifestDigest) {
          issues.add('legacy_goal_baseline_mismatch');
        }
      }
    }
    return DeliveryBridgeReport(
      activeTask: active,
      legacyAcceptanceCriteria: legacyAc,
      legacySource: legacySource,
      issues: List.unmodifiable(issues),
      degraded: state.degraded,
      untrusted: state.untrusted,
    );
  }

  /// The last user prompt text of [session], bounded and redacted, for use
  /// as a task's `userWords` when the host did not pass them explicitly.
  static String? lastUserPrompt(AgentSession session) {
    try {
      for (final entry in session.store.prompts.toList().reversed) {
        final content = asMap(entry['message'])['content'];
        final parts = <String>[];
        if (content is String) {
          parts.add(content);
        } else {
          for (final raw in asList(content)) {
            final block = asMap(raw);
            if (block['type'] == 'text' && block['text'] is String) {
              parts.add(block['text'] as String);
            }
          }
        }
        final text = parts.join('\n').trim();
        if (text.isEmpty) continue;
        if (text.startsWith('<system-reminder>')) continue;
        final clean = sanitizeDeliveryText(text);
        if (clean.isNotEmpty) return clean;
      }
    } on Object {
      return null;
    }
    return null;
  }

  // --- Persistence internals -----------------------------------------------------

  T _withLock<T>(T Function() body) {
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
      throw DeliveryTaskError(
        DeliveryTaskErrorCode.lockFailed,
        'could not lock delivery state: $error',
      );
    }
    try {
      return body();
    } finally {
      try {
        raf.unlockSync();
      } on Object {
        // Closing the handle releases the lock.
      }
      try {
        raf.closeSync();
      } on Object {
        // Ignored.
      }
    }
  }

  void _requireWritable(_LoadedState state) {
    if (state.untrusted) {
      throw DeliveryTaskError(
        DeliveryTaskErrorCode.storeUntrusted,
        'delivery state cannot be trusted: ${state.issues.join('; ')}',
        details: {
          if (state.schemaVersion != null) 'schemaVersion': state.schemaVersion,
          'issues': [...state.issues],
        },
      );
    }
    if (state.writeBlocked) {
      throw DeliveryTaskError(
        DeliveryTaskErrorCode.storeCorrupt,
        'delivery state is damaged with no usable backup; writes are refused',
        details: {'issues': [...state.issues]},
      );
    }
  }

  _LoadedState _loadState() {
    final main = File(file);
    var exists = false;
    List<int>? mainBytes;
    try {
      exists = main.existsSync();
      if (exists) mainBytes = main.readAsBytesSync();
    } on FileSystemException {
      exists = true;
      mainBytes = null;
    }
    if (mainBytes != null && mainBytes.length > maxDeliveryStateFileBytes * 8) {
      return _LoadedState()
        ..degraded = true
        ..untrusted = true
        ..issues.add('delivery_state_file_too_large');
    }
    final parsedMain = mainBytes == null ? null : _parseFileBytes(mainBytes);
    if (parsedMain != null && parsedMain.unsupportedVersion != null) {
      return _LoadedState()
        ..degraded = true
        ..untrusted = true
        ..schemaVersion = parsedMain.unsupportedVersion
        ..issues.add(
          'unsupported_schema_version: ${parsedMain.unsupportedVersion}',
        );
    }
    if (parsedMain != null && parsedMain.meta != null) {
      final meta = asMap(parsedMain.meta);
      final metaSession = asText(meta['sessionId']);
      if (sessionId != null && metaSession != sessionId) {
        return _LoadedState()
          ..degraded = true
          ..untrusted = true
          ..meta = meta
          ..schemaVersion = deliveryTaskSchemaVersion
          ..issues.add('delivery state metadata does not match this session');
      }
    }
    _LoadedState? mainState;
    if (parsedMain != null && parsedMain.meta != null) {
      mainState = _stateFromParsed(parsedMain, fromBackup: false);
    }
    if (mainState != null && !mainState.damaged) return mainState;

    _ParsedFile? parsedBackup;
    var backupRead = false;
    var backupExists = false;
    List<int>? backupBytes;
    try {
      final backup = File('$file.bak');
      backupExists = backup.existsSync();
      if (backupExists &&
          backup.lengthSync() <= maxDeliveryStateFileBytes * 8) {
        backupBytes = backup.readAsBytesSync();
        backupRead = true;
      }
    } on FileSystemException {
      backupBytes = null;
    }
    if (!exists && !backupExists) return _LoadedState();
    if (backupRead && backupBytes != null) {
      parsedBackup = _parseFileBytes(backupBytes);
      if (parsedBackup.unsupportedVersion != null) {
        return _LoadedState()
          ..degraded = true
          ..untrusted = true
          ..schemaVersion = parsedBackup.unsupportedVersion
          ..issues.add(
            'unsupported_schema_version: ${parsedBackup.unsupportedVersion}',
          );
      }
    }
    _LoadedState? backupState;
    if (parsedBackup != null && parsedBackup.meta != null) {
      final backupMeta = asMap(parsedBackup.meta);
      final backupSession = asText(backupMeta['sessionId']);
      if (sessionId == null || backupSession == sessionId) {
        final candidate = _stateFromParsed(parsedBackup, fromBackup: true);
        if (!candidate.untrusted && !candidate.damaged) {
          backupState = candidate;
        } else if (mainState == null && !candidate.untrusted) {
          backupState = candidate..writeBlocked = true;
        }
      }
    }
    if (backupState != null && backupState.writeBlocked) {
      backupState.degraded = true;
      backupState.issues.add(
        'delivery state backup was partially damaged; writes blocked',
      );
      return backupState;
    }
    if (backupState != null && !backupState.writeBlocked) {
      if (parsedMain != null && parsedMain.meta != null) {
        _mergeMainTail(backupState, parsedMain);
      }
      backupState.degraded = true;
      backupState.mainWasValid = false;
      if (mainState != null) {
        for (final issue in mainState.issues) {
          if (!backupState.issues.contains(issue)) {
            backupState.issues.add(issue);
          }
        }
      }
      final mainCorrupt = parsedMain?.corruptLines ?? 0;
      final mainIssue = !exists
          ? 'delivery state file is missing'
          : mainState != null
          ? (mainState.hadSnapshotFailure
                ? 'delivery state snapshot was unreadable'
                : (mainCorrupt > 0
                      ? 'main delivery state had $mainCorrupt corrupt line(s)'
                      : 'main delivery state had an invalid record'))
          : (mainCorrupt > 0
                ? 'main delivery state had $mainCorrupt corrupt line(s)'
                : 'delivery state file had no readable metadata');
      backupState.issues.add('$mainIssue; recovered from backup');
      return backupState;
    }
    if (mainState != null) {
      mainState.degraded = true;
      mainState.writeBlocked = true;
      mainState.mainWasValid = false;
      mainState.issues.add(
        mainState.hadSnapshotFailure
            ? 'delivery state snapshot was unreadable and no usable backup '
                  'exists; writes blocked'
            : 'delivery state had corrupt data and no usable backup exists; '
                  'writes blocked',
      );
      return mainState;
    }
    final state = _LoadedState()
      ..degraded = true
      ..writeBlocked = true
      ..mainWasValid = false;
    final corrupt = parsedMain?.corruptLines ?? 0;
    state.issues.add(
      !exists
          ? 'delivery state file is missing and no usable backup exists; '
                'started with no tasks'
          : corrupt > 0
          ? 'delivery state file was corrupted ($corrupt corrupt line(s)) '
                'and no usable backup exists; started with no tasks'
          : 'delivery state file had no readable metadata; started with '
                'no tasks',
    );
    return state;
  }

  _LoadedState _stateFromParsed(_ParsedFile parsed, {required bool fromBackup}) {
    final meta = asMap(parsed.meta);
    final state = _LoadedState()
      ..meta = meta
      ..schemaVersion = deliveryTaskSchemaVersion
      ..mainWasValid = !fromBackup && parsed.corruptLines == 0;
    if (meta['degraded'] == true) {
      state.degraded = true;
      final saved = meta['issues'];
      if (saved is List) {
        for (final item in saved) {
          if (item is String && !state.issues.contains(item)) {
            state.issues.add(item);
          }
        }
      }
    }
    if (parsed.corruptLines > 0) {
      state.degraded = true;
      state.damaged = true;
      state.issues.add(
        '${parsed.corruptLines} corrupt line(s) skipped in '
        'delivery state file',
      );
    }
    _replayEntries(state, parsed.entries);
    if (state.hadSnapshotFailure ||
        state.missingSnapshotBase ||
        state.replayDamaged) {
      state.damaged = true;
      state.degraded = true;
    }
    if (state.damaged) state.mainWasValid = false;
    return state;
  }

  void _mergeMainTail(_LoadedState state, _ParsedFile mainParsed) {
    for (final entry in mainParsed.entries) {
      if (entry['type'] != 'event') continue;
      final seq = asInt(entry['seq']);
      final id = asText(entry['id']);
      if (seq == null || id == null) continue;
      if (seq <= state.lastSeq) continue;
      if (state.eventFingerprints.containsKey(id)) continue;
      _replayEvent(state, entry);
    }
  }

  void _persistUnlocked(_LoadedState state) {
    final now = _now();
    final meta = <String, Object?>{
      'type': 'meta',
      'schemaVersion': deliveryTaskSchemaVersion,
      'sessionId': asText(state.meta?['sessionId']) ?? sessionId ?? 'local',
      'createdAt': asText(state.meta?['createdAt']) ?? now,
      if (state.degraded) 'degraded': true,
      if (state.issues.isNotEmpty) 'issues': state.issues.take(20).toList(),
    };
    var lines = <String>[
      jsonEncode(meta),
      if (state.snapshotEntry != null) jsonEncode(state.snapshotEntry),
      for (final event in state.events) jsonEncode(event),
    ];
    var content = '${lines.join('\n')}\n';
    if (state.events.length > maxDeliveryStateEvents ||
        utf8.encode(content).length > maxDeliveryStateFileBytes) {
      final sortedTasks = state.tasks.values.toList()
        ..sort((a, b) {
          final byCreated = a.createdAt.compareTo(b.createdAt);
          return byCreated != 0 ? byCreated : a.taskId.compareTo(b.taskId);
        });
      final snapshot = <String, Object?>{
        'type': 'snapshot',
        'schemaVersion': deliveryTaskSchemaVersion,
        'seq': state.lastSeq,
        'at': now,
        'tasks': {
          for (final task in sortedTasks) task.taskId: task.toJson(),
        },
        'seenEvents': Map<String, Object?>.from(state.eventFingerprints),
        'idempotency': {
          for (final entry in state.idempotency.entries)
            entry.key: {
              'taskId': entry.value.taskId,
              'eventId': entry.value.eventId,
              'fingerprint': entry.value.fingerprint,
            },
        },
      };
      state.snapshotEntry = snapshot;
      state.events.clear();
      lines = [jsonEncode(meta), jsonEncode(snapshot)];
      content = '${lines.join('\n')}\n';
    }
    final bytes = utf8.encode(content);
    if (bytes.length > maxDeliveryStateFileBytes) {
      throw DeliveryTaskError(
        DeliveryTaskErrorCode.storeTooLarge,
        'delivery state exceeds $maxDeliveryStateFileBytes bytes after '
        'compaction',
        details: {'bytes': bytes.length, 'limit': maxDeliveryStateFileBytes},
      );
    }
    final target = File(file);
    try {
      target.parent.createSync(recursive: true);
      _atomicWriteBytes(file, bytes);
      // Keep the backup as the latest complete atomic write, including a
      // compacted snapshot; a corrupted snapshot/event line in main can then
      // recover all tasks instead of reverting to an older pre-compaction log.
      try {
        _atomicWriteBytes('$file.bak', bytes);
      } on FileSystemException {
        // Best effort; the main write is still atomic and valid.
      }
    } on FileSystemException catch (error) {
      throw DeliveryTaskError(
        DeliveryTaskErrorCode.ioError,
        'could not write delivery state: $error',
      );
    }
    state.meta = meta;
    state.mainWasValid = true;
  }

  void _atomicWriteBytes(String path, List<int> bytes) {
    final target = File(path);
    target.parent.createSync(recursive: true);
    final tmp = File('$path.tmp.$pid.${_tmpCounter++}');
    tmp.writeAsBytesSync(bytes, flush: true);
    try {
      tmp.renameSync(path);
    } on FileSystemException {
      if (target.existsSync()) target.deleteSync();
      tmp.renameSync(path);
    }
  }
}

// --- Internal loaded state and replay ------------------------------------------

class _IdempotencyRecord {
  const _IdempotencyRecord({
    required this.taskId,
    required this.eventId,
    required this.fingerprint,
  });

  final String taskId;
  final String eventId;
  final String fingerprint;
}

class _LoadedState {
  Map<String, Object?>? meta;
  Map<String, Object?>? snapshotEntry;
  final Map<String, DeliveryTask> tasks = {};
  final List<Map<String, Object?>> events = [];
  final Map<String, String> eventFingerprints = {};
  final Map<String, _IdempotencyRecord> idempotency = {};
  final List<String> issues = [];
  bool degraded = false;
  bool untrusted = false;
  bool writeBlocked = false;
  bool mainWasValid = false;
  bool damaged = false;
  bool hadSnapshotFailure = false;
  bool missingSnapshotBase = false;
  bool replayDamaged = false;
  int duplicateEvents = 0;
  int lastSeq = 0;
  int? schemaVersion;

  List<DeliveryTask> get taskList {
    final list = tasks.values.toList();
    list.sort((a, b) {
      final byCreated = a.createdAt.compareTo(b.createdAt);
      if (byCreated != 0) return byCreated;
      return a.taskId.compareTo(b.taskId);
    });
    return list;
  }

  DeliveryTask? get activeTask {
    final active = activeTasks;
    return active.isEmpty ? null : active.last;
  }

  List<DeliveryTask> get activeTasks => [
    for (final task in taskList)
      if (!task.isTerminal) task,
  ];
}

class _ParsedFile {
  const _ParsedFile({
    this.meta,
    this.unsupportedVersion,
    this.entries = const [],
    this.corruptLines = 0,
  });

  final Map<String, Object?>? meta;
  final int? unsupportedVersion;
  final List<Map<String, Object?>> entries;
  final int corruptLines;
}

_ParsedFile _parseFileBytes(List<int> bytes) {
  final text = utf8.decode(bytes, allowMalformed: true);
  Map<String, Object?>? meta;
  final entries = <Map<String, Object?>>[];
  var corrupt = 0;
  for (final rawLine in const LineSplitter().convert(text)) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on Object {
      corrupt++;
      continue;
    }
    if (decoded is! Map) {
      corrupt++;
      continue;
    }
    final map = decoded.cast<String, Object?>();
    final type = map['type'];
    if (type == 'meta') {
      if (meta != null) {
        corrupt++;
        continue;
      }
      final version = map['schemaVersion'];
      if (version != deliveryTaskSchemaVersion) {
        return _ParsedFile(unsupportedVersion: asInt(version) ?? -1);
      }
      if (asText(map['sessionId']) == null) {
        corrupt++;
        continue;
      }
      meta = map;
      continue;
    }
    if (type == 'event') {
      final seq = asInt(map['seq']);
      if (map['schemaVersion'] != deliveryTaskSchemaVersion ||
          seq == null ||
          seq < 1 ||
          asText(map['id']) == null ||
          asText(map['taskId']) == null ||
          asText(map['kind']) == null ||
          asText(map['at']) == null ||
          asText(map['actor']) == null ||
          map['data'] is! Map) {
        corrupt++;
        continue;
      }
      entries.add(map);
      continue;
    }
    if (type == 'snapshot') {
      final seq = asInt(map['seq']);
      if (map['schemaVersion'] != deliveryTaskSchemaVersion ||
          seq == null ||
          seq < 0 ||
          map['tasks'] is! Map) {
        corrupt++;
        continue;
      }
      entries.add(map);
      continue;
    }
    corrupt++;
  }
  return _ParsedFile(meta: meta, entries: entries, corruptLines: corrupt);
}

void _replayEntries(_LoadedState state, List<Map<String, Object?>> entries) {
  if (entries.isEmpty) return;
  var lastSnapshot = -1;
  for (var i = 0; i < entries.length; i++) {
    if (entries[i]['type'] == 'snapshot') lastSnapshot = i;
  }
  var start = 0;
  var appliedSnapshot = false;
  if (lastSnapshot >= 0) {
    if (_applySnapshot(state, entries[lastSnapshot])) {
      appliedSnapshot = true;
      start = lastSnapshot + 1;
    } else {
      state.degraded = true;
      state.hadSnapshotFailure = true;
      state.issues.add(
        'delivery state snapshot was unreadable; started with no tasks',
      );
      start = lastSnapshot + 1;
    }
  }
  if (!appliedSnapshot && lastSnapshot < 0 && start < entries.length) {
    final first = entries[start];
    final firstSeq = asInt(first['seq']);
    if (first['type'] == 'event' &&
        firstSeq != null &&
        firstSeq > 1) {
      state.degraded = true;
      state.missingSnapshotBase = true;
      state.issues.add(
        'delivery state events start at seq $firstSeq without a readable '
        'snapshot',
      );
    }
  }
  for (var i = start; i < entries.length; i++) {
    final entry = entries[i];
    if (entry['type'] != 'event') {
      state.degraded = true;
      state.replayDamaged = true;
      state.issues.add('unexpected snapshot position in delivery state');
      continue;
    }
    _replayEvent(state, entry);
  }
}

bool _applySnapshot(_LoadedState state, Map<String, Object?> snapshot) {
  final seq = asInt(snapshot['seq']);
  final rawTasks = snapshot['tasks'];
  if (seq == null || seq < 0 || rawTasks is! Map) return false;
  final parsed = <String, DeliveryTask>{};
  for (final entry in rawTasks.entries) {
    if (entry.key is! String) return false;
    final task = DeliveryTask.fromJson(entry.value);
    if (task == null || task.taskId != entry.key) return false;
    if (task.lastSeq > seq) return false;
    parsed[task.taskId] = task;
  }
  final seenEvents = <String, String>{};
  final rawSeen = snapshot['seenEvents'];
  if (rawSeen != null) {
    if (rawSeen is! Map) return false;
    for (final entry in rawSeen.entries) {
      if (entry.key is! String || entry.value is! String) return false;
      seenEvents[entry.key as String] = entry.value as String;
    }
  }
  final idempotency = <String, _IdempotencyRecord>{};
  final rawIdem = snapshot['idempotency'];
  if (rawIdem != null) {
    if (rawIdem is! Map) return false;
    for (final entry in rawIdem.entries) {
      if (entry.key is! String || entry.value is! Map) return false;
      final record = entry.value as Map;
      final taskId = asText(record['taskId']);
      final eventId = asText(record['eventId']);
      final fingerprint = asText(record['fingerprint']);
      if (taskId == null || eventId == null || fingerprint == null) {
        return false;
      }
      idempotency[entry.key as String] = _IdempotencyRecord(
        taskId: taskId,
        eventId: eventId,
        fingerprint: fingerprint,
      );
    }
  }
  state.tasks
    ..clear()
    ..addAll(parsed);
  state.snapshotEntry = snapshot;
  state.events.clear();
  state.eventFingerprints
    ..clear()
    ..addAll(seenEvents);
  state.idempotency
    ..clear()
    ..addAll(idempotency);
  state.lastSeq = seq;
  return true;
}

void _replayEvent(_LoadedState state, Map<String, Object?> event) {
  final id = asText(event['id']);
  final taskId = asText(event['taskId']);
  final kind = asText(event['kind']);
  final actorText = asText(event['actor']);
  final at = asText(event['at']);
  final seq = asInt(event['seq']);
  final data = asMap(event['data']);
  if (id == null ||
      taskId == null ||
      kind == null ||
      actorText == null ||
      at == null ||
      seq == null) {
    state.degraded = true;
    state.replayDamaged = true;
    state.issues.add('malformed delivery event; ignored');
    return;
  }
  final actor = DeliveryActor.fromWire(actorText);
  if (actor == null) {
    state.degraded = true;
    state.replayDamaged = true;
    state.issues.add('delivery event $id has an unknown actor; ignored');
    return;
  }
  final idemKey = asText(event['idempotencyKey']);
  final fingerprint = _eventFingerprintFromFields(
    taskId: taskId,
    kind: kind,
    actor: actorText,
    idempotencyKey: idemKey,
    data: data,
  );
  final existingFingerprint = state.eventFingerprints[id];
  if (existingFingerprint != null) {
    if (existingFingerprint == fingerprint) {
      state.duplicateEvents++;
      return;
    }
    state.degraded = true;
    state.replayDamaged = true;
    state.issues.add('conflicting duplicate event id $id; ignored');
    return;
  }
  if (seq <= state.lastSeq) {
    state.degraded = true;
    state.replayDamaged = true;
    state.issues.add(
      'non-monotonic event sequence $seq <= ${state.lastSeq} ($id); ignored',
    );
    return;
  }
  if (seq > state.lastSeq + 1) {
    state.degraded = true;
    state.replayDamaged = true;
    state.issues.add(
      'delivery event sequence gap: expected ${state.lastSeq + 1}, got $seq',
    );
  }
  _IdempotencyRecord? idempotencyRecord;
  if (idemKey != null && kind != 'created') {
    final namespace = _idempotencyNamespace(taskId, idemKey);
    final existing = state.idempotency[namespace];
    if (existing != null) {
      state.lastSeq = seq;
      if (existing.fingerprint == fingerprint) {
        state.duplicateEvents++;
      } else {
        state.degraded = true;
        state.replayDamaged = true;
        state.issues.add(
          'idempotency key conflict in delivery event $id; ignored',
        );
      }
      return;
    }
    idempotencyRecord = _IdempotencyRecord(
      taskId: taskId,
      eventId: id,
      fingerprint: fingerprint,
    );
  }
  final applied = _applyStoredEvent(
    state,
    taskId: taskId,
    kind: kind,
    actor: actor,
    at: at,
    seq: seq,
    data: data,
  );
  state.lastSeq = seq;
  if (!applied) {
    state.degraded = true;
    state.replayDamaged = true;
    state.issues.add('invalid $kind event $id; ignored');
    return;
  }
  state.eventFingerprints[id] = fingerprint;
  if (idempotencyRecord != null && idemKey != null) {
    state.idempotency[_idempotencyNamespace(taskId, idemKey)] =
        idempotencyRecord;
  }
  state.events.add(event);
}

bool _applyStoredEvent(
  _LoadedState state, {
  required String taskId,
  required String kind,
  required DeliveryActor actor,
  required String at,
  required int seq,
  required Map<String, Object?> data,
}) {
  switch (kind) {
    case 'created':
      final task = DeliveryTask.fromJson(data['task']);
      if (task == null || task.taskId != taskId || task.lastSeq != seq) {
        return false;
      }
      if (state.tasks.containsKey(taskId)) return false;
      state.tasks[taskId] = task;
      return true;
    case 'transition':
      final task = state.tasks[taskId];
      if (task == null) return false;
      final from = DeliveryPhase.fromWire(data['from']);
      final to = DeliveryPhase.fromWire(data['to']);
      if (from == null || to == null || from != task.phase) return false;
      if (!isDeliveryActorAllowed(actor, from, to)) return false;
      if ((to == DeliveryPhase.accepted || to == DeliveryPhase.done) &&
          !task.baseline.usable) {
        return false;
      }
      final rawRefs = data['evidenceRefs'];
      final refs = <DeliveryEvidenceRef>[];
      if (rawRefs != null) {
        if (rawRefs is! List || rawRefs.length > maxDeliveryEvidenceRefs) {
          return false;
        }
        for (final raw in rawRefs) {
          final ref = DeliveryEvidenceRef.fromJson(raw);
          if (ref == null || ref.taskId != taskId) return false;
          refs.add(ref);
        }
      }
      final cancelText = asString(data['cancelReason']);
      final finalText = asString(data['finalReason']);
      if (to == DeliveryPhase.cancelled &&
          (cancelText == null || cancelText.isEmpty)) {
        return false;
      }
      if (to.isTerminal && (finalText == null || finalText.isEmpty)) {
        return false;
      }
      final updated = _applyTransitionToTask(
        task,
        to: to,
        at: at,
        seq: seq,
        incomingRefs: refs,
        cancelText: cancelText,
        finalText: finalText,
      );
      if (updated == null) return false;
      state.tasks[taskId] = updated;
      return true;
    case 'evidence':
      final task = state.tasks[taskId];
      if (task == null || task.isTerminal) return false;
      final rawRefs = data['refs'];
      if (rawRefs is! List ||
          rawRefs.isEmpty ||
          rawRefs.length > maxDeliveryEvidenceRefs) {
        return false;
      }
      final refs = <DeliveryEvidenceRef>[];
      for (final raw in rawRefs) {
        final ref = DeliveryEvidenceRef.fromJson(raw);
        if (ref == null || ref.taskId != taskId) return false;
        refs.add(ref);
      }
      final merged = _mergeEvidenceRefs(task.evidenceRefs, refs);
      if (merged == null) return false;
      state.tasks[taskId] = task.copyWith(
        evidenceRefs: merged,
        updatedAt: at,
        lastSeq: seq,
      );
      return true;
    case 'budget':
      final task = state.tasks[taskId];
      if (task == null || task.isTerminal) return false;
      final budgetKind = asText(data['kind']);
      if (budgetKind != 'repair' && budgetKind != 'deploy') return false;
      final allowed = budgetKind == 'repair'
          ? const {
              DeliveryActor.host,
              DeliveryActor.verifier,
              DeliveryActor.system,
            }
          : const {DeliveryActor.host, DeliveryActor.system};
      if (!allowed.contains(actor)) return false;
      final before = budgetKind == 'repair'
          ? task.repairBudget
          : task.deployBudget;
      if (before.exhausted) return false;
      final after = before.consume();
      state.tasks[taskId] = task.copyWith(
        repairBudget: budgetKind == 'repair' ? after : null,
        deployBudget: budgetKind == 'deploy' ? after : null,
        updatedAt: at,
        lastSeq: seq,
      );
      return true;
    default:
      return false;
  }
}

DeliveryTask? _applyTransitionToTask(
  DeliveryTask task, {
  required DeliveryPhase to,
  required String at,
  required int seq,
  required List<DeliveryEvidenceRef> incomingRefs,
  String? cancelText,
  String? finalText,
}) {
  final merged = _mergeEvidenceRefs(task.evidenceRefs, incomingRefs);
  if (merged == null) return null;
  if (to == DeliveryPhase.cancelled) {
    if (cancelText == null || cancelText.isEmpty) return null;
    final reason = finalText == null || finalText.isEmpty
        ? cancelText
        : finalText;
    return task.copyWith(
      phase: to,
      evidenceRefs: merged,
      updatedAt: at,
      lastSeq: seq,
      cancelReason: cancelText,
      finalReason: reason,
      finalState: to.wire,
      finalizedAt: at,
    );
  }
  if (to.isTerminal) {
    if (finalText == null || finalText.isEmpty) return null;
    return task.copyWith(
      phase: to,
      evidenceRefs: merged,
      updatedAt: at,
      lastSeq: seq,
      finalReason: finalText,
      finalState: to.wire,
      finalizedAt: at,
    );
  }
  return task.copyWith(
    phase: to,
    evidenceRefs: merged,
    updatedAt: at,
    lastSeq: seq,
  );
}

List<DeliveryEvidenceRef> _prepareIncomingRefs(
  List<DeliveryEvidenceRef> refs,
  String taskId,
  String at,
) {
  final out = <DeliveryEvidenceRef>[];
  for (final ref in refs) {
    final id = sanitizeDeliveryText(ref.id, maxChars: 120);
    final kind = sanitizeDeliveryText(ref.kind, maxChars: 64);
    final refText = sanitizeDeliveryText(
      ref.ref,
      maxChars: maxDeliveryEvidenceRefTextChars,
    );
    if (id.isEmpty || kind.isEmpty || refText.isEmpty) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'evidence reference id, kind and ref must not be empty',
      );
    }
    if (ref.taskId != null && ref.taskId != taskId) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'evidence reference taskId does not match the task',
      );
    }
    final recorded = ref.recordedAt.trim().isEmpty
        ? at
        : sanitizeDeliveryText(ref.recordedAt, maxChars: 80);
    final rawNote = ref.note;
    final note = rawNote == null
        ? null
        : sanitizeDeliveryText(rawNote, maxChars: 800);
    out.add(
      DeliveryEvidenceRef(
        id: id,
        kind: kind,
        ref: refText,
        actor: ref.actor,
        recordedAt: recorded,
        taskId: taskId,
        note: note == null || note.isEmpty ? null : note,
      ),
    );
    if (out.length > maxDeliveryEvidenceRefs) {
      throw const DeliveryTaskError(
        DeliveryTaskErrorCode.invalidInput,
        'too many evidence references',
      );
    }
  }
  return out;
}

List<DeliveryEvidenceRef>? _mergeEvidenceRefs(
  List<DeliveryEvidenceRef> existing,
  List<DeliveryEvidenceRef> incoming,
) {
  final out = <DeliveryEvidenceRef>[];
  final byId = <String, DeliveryEvidenceRef>{};
  for (final ref in [...existing, ...incoming]) {
    final previous = byId[ref.id];
    if (previous != null) {
      if (_refSemantic(previous) != _refSemantic(ref)) return null;
      continue;
    }
    byId[ref.id] = ref;
    out.add(ref);
    if (out.length > maxDeliveryEvidenceRefs) return null;
  }
  return out;
}

String _refSemantic(DeliveryEvidenceRef ref) => _canonicalString({
  'id': ref.id,
  'kind': ref.kind,
  'ref': ref.ref,
  'actor': ref.actor.wire,
  'taskId': ref.taskId,
  if (ref.note != null) 'note': ref.note,
});

String _eventFingerprintFromFields({
  required String taskId,
  required String kind,
  required String actor,
  required String? idempotencyKey,
  required Map<String, Object?> data,
}) => _sha256(
  _canonicalString({
    'taskId': taskId,
    'kind': kind,
    'actor': actor,
    'idempotencyKey': idempotencyKey,
    'data': _fingerprintData(data),
  }),
);

Map<String, Object?> _fingerprintData(Map<String, Object?> data) {
  final copy = <String, Object?>{...data}..remove('from');
  final key = copy.containsKey('evidenceRefs')
      ? 'evidenceRefs'
      : (copy.containsKey('refs') ? 'refs' : null);
  if (key == null) return copy;
  final rawRefs = copy[key];
  if (rawRefs is! List) return copy;
  final refs = <Map<String, Object?>>[];
  for (final raw in rawRefs) {
    final map = <String, Object?>{...asMap(raw)}..remove('recordedAt');
    refs.add(map);
  }
  refs.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
  copy[key] = refs;
  return copy;
}

String _canonicalString(Object? value) => jsonEncode(_canonicalValue(value));

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final entries = <MapEntry<String, Object?>>[];
    for (final entry in value.entries) {
      entries.add(MapEntry('${entry.key}', _canonicalValue(entry.value)));
    }
    entries.sort((a, b) => a.key.compareTo(b.key));
    return {for (final entry in entries) entry.key: entry.value};
  }
  if (value is List) {
    return [for (final item in value) _canonicalValue(item)];
  }
  return value;
}

String _idempotencyNamespace(String taskId, String key) =>
    '$taskId\u0000$key';

bool _validTaskId(String id) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$').hasMatch(id);

bool _validEventId(String id) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$').hasMatch(id);

void _validateBudget(DeliveryBudget budget) {
  if (budget.limit < 0 || budget.used < 0 || budget.used > budget.limit) {
    throw const DeliveryTaskError(
      DeliveryTaskErrorCode.invalidInput,
      'budget values are out of range',
    );
  }
}

String _now() => DateTime.now().toUtc().toIso8601String();

String _sha256(String text) => sha256.convert(utf8.encode(text)).toString();

String _shortHash(String text) => _sha256(text).substring(0, 16);

// --- Legacy #19 bridge helpers -------------------------------------------------

Map<String, Object?>? _readLegacyDeclaration(AgentSession session) {
  try {
    final file = File(DeliveryLedger.taskFileFor(session));
    if (!file.existsSync()) return null;
    if (file.lengthSync() > 128 * 1024) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map) return null;
    final map = decoded.cast<String, Object?>();
    if (map['format'] != 1) return null;
    if (asText(map['sessionId']) != session.sessionId) return null;
    if (asText(map['acceptanceCriteria']) == null) return null;
    return map;
  } on Object {
    return null;
  }
}

({String condition, String? recordUuid})? _activeLegacyGoal(
  AgentSession session,
) {
  try {
    String? active;
    String? uuid;
    var sawGoalRecord = false;
    for (final entry in session.store.chain) {
      if (entry['type'] != 'attachment') continue;
      final record = asMap(entry['attachment']);
      if (record['type'] != 'goal_status') continue;
      final condition = asText(record['condition']);
      if (condition == null) continue;
      sawGoalRecord = true;
      if (record['sentinel'] == true) {
        active = record['met'] == true ? null : condition;
        uuid = active == null ? null : asText(entry['uuid']);
      } else if (record['met'] == true || record['failed'] == true) {
        active = null;
        uuid = null;
      }
    }
    if (active != null) return (condition: active, recordUuid: uuid);
    if (!sawGoalRecord) {
      final live = asText(session.goal);
      if (live != null) return (condition: live, recordUuid: null);
    }
    return null;
  } on Object {
    return null;
  }
}

List<Map<String, Object?>> _sessionChain(AgentSession session) {
  try {
    return [...session.store.chain];
  } on Object {
    return const [];
  }
}

bool _legacyAcMatches(String taskAc, String legacyAc) {
  final a = normalizeDeliveryAc(sanitizeDeliveryText(taskAc, maxChars: 1200));
  final b = normalizeDeliveryAc(sanitizeDeliveryText(legacyAc, maxChars: 1200));
  return a == b;
}

DeliveryWorktree? _storedWorktree(Object? raw) {
  if (raw is! Map) return null;
  final map = raw.cast<String, Object?>();
  final root = asText(map['root']);
  final version = asText(map['version']);
  if (root == null || version == null) return null;
  return DeliveryWorktree(root: root, version: version);
}

DeliveryEvidenceRef? _legacyFileRef(String path, String kind, String now) {
  try {
    final file = File(path);
    if (!file.existsSync()) return null;
    if (file.lengthSync() > maxDeliveryStateFileBytes) return null;
    final digest = sha256.convert(file.readAsBytesSync()).toString();
    final name = p.basename(path);
    final id = 'ref_${kind}_${_sha256('$name:$digest').substring(0, 12)}';
    return DeliveryEvidenceRef(
      id: id,
      kind: kind,
      ref: '$name@${digest.substring(0, 16)}',
      actor: DeliveryActor.system,
      recordedAt: now,
      note: 'legacy #19 $kind reference (file digest; not a trust assertion)',
    );
  } on Object {
    return null;
  }
}

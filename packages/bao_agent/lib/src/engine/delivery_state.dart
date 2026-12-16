/// Persistent delivery task state machine shared by the host, the main and
/// sub agents, session tools and an independent verifier.
///
/// A delivery task is a host first-class object: it carries its identity,
/// the user's words and acceptance criteria, dependencies, worktree, the
/// original baseline it started from, its phase, evidence references, repair
/// and deployment budgets, idempotency key, cancellation reason and final
/// state. Ordinary question/answer sessions never create one.
///
/// Phases and allowed transitions are declared once in
/// [deliveryTransitionActors]. The model (`main_agent`/`sub_agent`) may only
/// claim work is ready for verification (`running -> verify`); it cannot
/// accept its own work or jump straight to `done`. Verification acceptance
/// belongs to the `verifier` actor; release/deployment settlement belongs to
/// the `host`/`system` actor. `done`, `failed` and `cancelled` are terminal;
/// human takeover is recorded as a terminal `cancelled` with its reason, or
/// as `failed` with a `needs_human` final reason from the host gate.
///
/// Trust boundary: this state and its JSONL sidecar live beside the session
/// conversation under the config directory, with the same file permissions
/// as the session store, delivery ledger and goal state. They are not
/// cryptographically authenticated: anyone already able to write the config
/// directory can alter them. Actor labels are cooperative provenance for the
/// state machine and tests, not proof against a compromised host; trusted
/// facts and evidence integrity belong to the host execution layer.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../util/ids.dart';
import '../util/json.dart';
import 'delivery_ledger.dart' show DeliveryWorktree;
import 'risk_test_matrix.dart'
    show
        TestFailureRecord,
        WorktreeFileSnapshot,
        snapshotWorktreeFiles;

/// Version written on the task store metadata, snapshot and event lines.
const deliveryTaskSchemaVersion = 1;

/// Longest persisted field (user words, AC, reason, evidence reference).
const maxDeliveryTaskTextChars = 4000;
const maxDeliveryEvidenceRefTextChars = 800;
const maxDeliveryEvidenceRefs = 200;
const maxDeliveryDependencies = 64;
const maxDeliveryBaselineManifestBytes = 256 * 1024;

const defaultDeliveryRepairLimit = 2;
const defaultDeliveryDeployLimit = 1;

/// The lifecycle phases a delivery task moves through.
enum DeliveryPhase {
  draft('draft'),
  ready('ready'),
  running('running'),
  waitingInput('waiting_input'),
  verify('verify'),
  accepted('accepted'),
  releaseReady('release_ready'),
  deploying('deploying'),
  done('done'),
  failed('failed'),
  cancelled('cancelled');

  const DeliveryPhase(this.wire);

  /// The stable value persisted in events and the task record.
  final String wire;

  bool get isTerminal =>
      this == DeliveryPhase.done ||
      this == DeliveryPhase.failed ||
      this == DeliveryPhase.cancelled;

  static DeliveryPhase? fromWire(Object? value) {
    if (value is! String) return null;
    for (final phase in DeliveryPhase.values) {
      if (phase.wire == value) return phase;
    }
    return null;
  }
}

/// Who is asking for a task change. Model actors are deliberately restricted.
enum DeliveryActor {
  mainAgent('main_agent'),
  subAgent('sub_agent'),
  host('host'),
  verifier('verifier'),
  system('system');

  const DeliveryActor(this.wire);

  final String wire;

  bool get isModel => this == mainAgent || this == subAgent;

  static DeliveryActor? fromWire(Object? value) {
    if (value is! String) return null;
    for (final actor in DeliveryActor.values) {
      if (actor.wire == value) return actor;
    }
    return null;
  }
}

/// The legal transition table: any edge not here is an illegal jump.
///
/// Notably absent: `running -> done`, `running -> accepted`,
/// `verify -> done`, `accepted -> done`, any `draft -> running` and any
/// edge leaving a terminal state.
const Map<DeliveryPhase, Map<DeliveryPhase, Set<DeliveryActor>>>
deliveryTransitionActors = {
  DeliveryPhase.draft: {
    DeliveryPhase.ready: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.failed: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.ready: {
    DeliveryPhase.running: {
      DeliveryActor.mainAgent,
      DeliveryActor.subAgent,
      DeliveryActor.host,
      DeliveryActor.system,
    },
    DeliveryPhase.failed: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.running: {
    DeliveryPhase.waitingInput: {
      DeliveryActor.mainAgent,
      DeliveryActor.subAgent,
      DeliveryActor.host,
      DeliveryActor.system,
    },
    DeliveryPhase.verify: {
      DeliveryActor.mainAgent,
      DeliveryActor.subAgent,
      DeliveryActor.host,
      DeliveryActor.system,
    },
    DeliveryPhase.failed: {
      DeliveryActor.host,
      DeliveryActor.verifier,
      DeliveryActor.system,
    },
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.waitingInput: {
    DeliveryPhase.running: {
      DeliveryActor.mainAgent,
      DeliveryActor.subAgent,
      DeliveryActor.host,
      DeliveryActor.system,
    },
    DeliveryPhase.failed: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.verify: {
    DeliveryPhase.running: {
      DeliveryActor.verifier,
      DeliveryActor.host,
      DeliveryActor.system,
    },
    DeliveryPhase.accepted: {DeliveryActor.verifier},
    DeliveryPhase.failed: {
      DeliveryActor.verifier,
      DeliveryActor.host,
      DeliveryActor.system,
    },
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.accepted: {
    DeliveryPhase.releaseReady: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.failed: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.releaseReady: {
    DeliveryPhase.deploying: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.failed: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
  DeliveryPhase.deploying: {
    DeliveryPhase.done: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.failed: {DeliveryActor.host, DeliveryActor.system},
    DeliveryPhase.cancelled: {DeliveryActor.host, DeliveryActor.system},
  },
};

/// Whether [from] -> [to] is a declared legal edge (ignoring the actor).
bool isDeliveryTransitionLegal(DeliveryPhase from, DeliveryPhase to) =>
    deliveryTransitionActors[from]?.containsKey(to) ?? false;

/// Actors allowed on the legal edge [from] -> [to] (empty when illegal).
Set<DeliveryActor> deliveryActorsForTransition(
  DeliveryPhase from,
  DeliveryPhase to,
) => deliveryTransitionActors[from]?[to] ?? const {};

/// Whether [actor] may perform [from] -> [to].
bool isDeliveryActorAllowed(
  DeliveryActor actor,
  DeliveryPhase from,
  DeliveryPhase to,
) => deliveryActorsForTransition(from, to).contains(actor);

/// Stateless access to the transition table for host prechecks, session
/// tools, subagents and verifiers that do not need to touch storage.
abstract final class DeliveryStateMachine {
  static bool isLegal(DeliveryPhase from, DeliveryPhase to) =>
      isDeliveryTransitionLegal(from, to);

  static bool actorAllowed(
    DeliveryActor actor,
    DeliveryPhase from,
    DeliveryPhase to,
  ) => isDeliveryActorAllowed(actor, from, to);

  static Set<DeliveryPhase> nextPhases(DeliveryPhase from) => {
    ...?deliveryTransitionActors[from]?.keys,
  };

  static Set<DeliveryActor> actorsFor(DeliveryPhase from, DeliveryPhase to) =>
      deliveryActorsForTransition(from, to);
}

/// A bounded repair or deployment budget attached to a task.
class DeliveryBudget {
  const DeliveryBudget({required this.limit, this.used = 0});

  factory DeliveryBudget.defaults({required String kind}) => DeliveryBudget(
    limit: kind == 'repair'
        ? defaultDeliveryRepairLimit
        : defaultDeliveryDeployLimit,
  );

  final int limit;
  final int used;

  int get remaining => limit - used;
  bool get exhausted => used >= limit;

  DeliveryBudget consume() =>
      exhausted ? this : DeliveryBudget(limit: limit, used: used + 1);

  Map<String, Object?> toJson() => {'limit': limit, 'used': used};

  static DeliveryBudget? fromJson(Object? raw) {
    final map = asMap(raw);
    final limit = asInt(map['limit']);
    final used = asInt(map['used']);
    if (limit == null || used == null) return null;
    if (limit < 0 || used < 0 || used > limit) return null;
    return DeliveryBudget(limit: limit, used: used);
  }
}

/// One reference to evidence, with who supplied it. AC1 stores only the
/// reference; whether it is trusted/current is judged by the host/verifier.
class DeliveryEvidenceRef {
  const DeliveryEvidenceRef({
    required this.id,
    required this.kind,
    required this.ref,
    required this.actor,
    required this.recordedAt,
    this.taskId,
    this.note,
  });

  final String id;
  final String kind;
  final String ref;
  final DeliveryActor actor;
  final String recordedAt;
  final String? taskId;
  final String? note;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'ref': ref,
    'actor': actor.wire,
    'recordedAt': recordedAt,
    if (taskId != null) 'taskId': taskId,
    if (note != null) 'note': note,
  };

  static DeliveryEvidenceRef? fromJson(Object? raw) {
    final map = asMap(raw);
    final id = asText(map['id']);
    final kind = asText(map['kind']);
    final ref = asText(map['ref']);
    final actor = DeliveryActor.fromWire(map['actor']);
    final recordedAt = asText(map['recordedAt']);
    if (id == null ||
        kind == null ||
        ref == null ||
        actor == null ||
        recordedAt == null) {
      return null;
    }
    return DeliveryEvidenceRef(
      id: id,
      kind: kind,
      ref: ref,
      actor: actor,
      recordedAt: recordedAt,
      taskId: asText(map['taskId']),
      note: asText(map['note']),
    );
  }
}

enum DeliveryBaselineStatus {
  established('established'),
  incomplete('incomplete'),
  unavailable('unavailable');

  const DeliveryBaselineStatus(this.wire);

  final String wire;

  static DeliveryBaselineStatus? fromWire(Object? value) {
    if (value is! String) return null;
    for (final status in DeliveryBaselineStatus.values) {
      if (status.wire == value) return status;
    }
    return null;
  }
}

/// The original worktree/baseline a task started from. Completion fails
/// closed when this baseline is incomplete, truncated or unavailable: the
/// current worktree is never substituted for it.
class DeliveryBaseline {
  const DeliveryBaseline({
    required this.status,
    required this.source,
    required this.capturedAt,
    required this.files,
    this.worktree,
    this.startIndex,
    this.goalRecordUuid,
    this.conditionDigest,
    this.baselineFailuresDigest,
    this.manifestDigest,
    this.truncated = false,
    this.issues = const [],
  });

  final DeliveryBaselineStatus status;
  final String source;
  final String capturedAt;
  final DeliveryWorktree? worktree;
  final int? startIndex;
  final String? goalRecordUuid;
  final String? conditionDigest;
  final String? baselineFailuresDigest;
  final String? manifestDigest;
  final Map<String, String> files;
  final bool truncated;
  final List<String> issues;

  /// Whether completion may settle against this baseline. Missing legacy
  /// state, truncated manifests and scan issues all fail closed.
  bool get usable =>
      status == DeliveryBaselineStatus.established &&
      !truncated &&
      issues.isEmpty;

  /// Captures the current worktree as a task's original baseline.
  static DeliveryBaseline capture({
    required String cwd,
    required String source,
    int? startIndex,
  }) {
    final worktree = DeliveryWorktree.resolve(cwd);
    final snapshot = snapshotWorktreeFiles(cwd);
    return fromSnapshot(
      worktree: worktree,
      snapshot: snapshot,
      source: source,
      startIndex: startIndex,
    );
  }

  /// Builds a baseline from an already captured snapshot (the goal path
  /// reuses [snapshotWorktreeFiles] exactly as GoalStateStore does).
  static DeliveryBaseline fromSnapshot({
    required DeliveryWorktree worktree,
    required WorktreeFileSnapshot snapshot,
    required String source,
    int? startIndex,
    String? goalRecordUuid,
    String? conditionDigest,
    String? baselineFailuresDigest,
    String? capturedAt,
  }) {
    final manifest = manifestDigestFor(snapshot.files);
    var files = snapshot.files;
    var truncated = snapshot.truncated;
    final issues = [...snapshot.issues];
    final size = utf8.encode(jsonEncode(files)).length;
    if (size > maxDeliveryBaselineManifestBytes) {
      files = const {};
      truncated = true;
      issues.add('baseline_manifest_exceeds_limit');
    }
    final complete = !truncated && issues.isEmpty;
    return DeliveryBaseline(
      status: complete
          ? DeliveryBaselineStatus.established
          : DeliveryBaselineStatus.incomplete,
      source: source,
      capturedAt: sanitizeDeliveryText(
        capturedAt ?? DateTime.now().toUtc().toIso8601String(),
        maxChars: 80,
      ),
      worktree: worktree,
      startIndex: startIndex,
      goalRecordUuid: goalRecordUuid,
      conditionDigest: conditionDigest,
      baselineFailuresDigest: baselineFailuresDigest,
      manifestDigest: manifest,
      files: files,
      truncated: truncated,
      issues: issues.take(20).toList(),
    );
  }

  /// A baseline that is explicitly not available (for example an old
  /// session without a persisted state-machine record).
  factory DeliveryBaseline.unavailable({
    required String source,
    List<String> issues = const ['legacy_baseline_unavailable'],
    String? worktreeRoot,
    String? worktreeVersion,
    int? startIndex,
    String? goalRecordUuid,
    String? conditionDigest,
  }) => DeliveryBaseline(
    status: DeliveryBaselineStatus.unavailable,
    source: source,
    capturedAt: DateTime.now().toUtc().toIso8601String(),
    worktree:
        worktreeRoot == null || worktreeVersion == null
            ? null
            : DeliveryWorktree(root: worktreeRoot, version: worktreeVersion),
    startIndex: startIndex,
    goalRecordUuid: goalRecordUuid,
    conditionDigest: conditionDigest,
    files: const {},
    truncated: false,
    issues: issues,
  );

  Map<String, Object?> toJson() => {
    'status': status.wire,
    'source': source,
    'capturedAt': capturedAt,
    if (worktree != null) 'worktree': worktree!.toJson(),
    if (startIndex != null) 'startIndex': startIndex,
    if (goalRecordUuid != null) 'goalRecordUuid': goalRecordUuid,
    if (conditionDigest != null) 'conditionDigest': conditionDigest,
    if (baselineFailuresDigest != null)
      'baselineFailuresDigest': baselineFailuresDigest,
    if (manifestDigest != null) 'manifestDigest': manifestDigest,
    if (files.isNotEmpty) 'files': files,
    if (truncated) 'truncated': true,
    if (issues.isNotEmpty) 'issues': issues,
  };

  static DeliveryBaseline? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final status = DeliveryBaselineStatus.fromWire(map['status']);
    final source = asText(map['source']);
    final capturedAt = asText(map['capturedAt']);
    if (status == null || source == null || capturedAt == null) return null;
    DeliveryWorktree? worktree;
    final rawWorktree = map['worktree'];
    if (rawWorktree != null) {
      final parsed = _worktreeFromJson(rawWorktree);
      if (parsed == null) return null;
      worktree = parsed;
    }
    final startIndex = map['startIndex'] == null
        ? null
        : asInt(map['startIndex']);
    if (map['startIndex'] != null && startIndex == null) return null;
    final rawFiles = map['files'];
    final files = <String, String>{};
    if (rawFiles != null) {
      if (rawFiles is! Map) return null;
      for (final entry in rawFiles.entries) {
        if (entry.key is! String || entry.value is! String) return null;
        files[entry.key as String] = entry.value as String;
      }
    }
    final rawIssues = map['issues'];
    final issues = <String>[];
    if (rawIssues != null) {
      if (rawIssues is! List) return null;
      for (final issue in rawIssues) {
        if (issue is! String) return null;
        issues.add(issue);
      }
    }
    final truncated = map['truncated'];
    if (truncated != null && truncated is! bool) return null;
    return DeliveryBaseline(
      status: status,
      source: source,
      capturedAt: capturedAt,
      worktree: worktree,
      startIndex: startIndex,
      goalRecordUuid: asText(map['goalRecordUuid']),
      conditionDigest: asText(map['conditionDigest']),
      baselineFailuresDigest: asText(map['baselineFailuresDigest']),
      manifestDigest: asText(map['manifestDigest']),
      files: files,
      truncated: truncated == true,
      issues: issues,
    );
  }
}

/// SHA-256 over the sorted relative-path/digest manifest.
String manifestDigestFor(Map<String, String> files) {
  final keys = files.keys.toList()..sort();
  final builder = StringBuffer();
  for (final key in keys) {
    builder
      ..write(key)
      ..write('\u0000')
      ..write(files[key])
      ..write('\n');
  }
  return sha256.convert(utf8.encode(builder.toString())).toString();
}

/// Same digest shape as GoalStateStore's baseline failure binding.
String baselineFailuresDigestFor(List<TestFailureRecord> failures) {
  final keys = [
    for (final failure in failures)
      '${failure.command.trim()}\u0000${failure.signature}'
          '\u0000${failure.resultRef}',
  ]..sort();
  return sha256.convert(utf8.encode(keys.join('\n'))).toString();
}

/// One persisted delivery task.
class DeliveryTask {
  const DeliveryTask({
    required this.taskId,
    required this.sessionId,
    required this.userWords,
    required this.acceptanceCriteria,
    required this.dependencies,
    required this.worktree,
    required this.baseline,
    required this.phase,
    required this.evidenceRefs,
    required this.repairBudget,
    required this.deployBudget,
    required this.idempotencyKey,
    required this.origin,
    required this.createdBy,
    required this.createdAt,
    required this.updatedAt,
    required this.lastSeq,
    this.migratedFrom,
    this.cancelReason,
    this.finalReason,
    this.finalState,
    this.finalizedAt,
  });

  final String taskId;
  final String sessionId;
  final String userWords;
  final String acceptanceCriteria;
  final List<String> dependencies;
  final DeliveryWorktree worktree;
  final DeliveryBaseline baseline;
  final DeliveryPhase phase;
  final List<DeliveryEvidenceRef> evidenceRefs;
  final DeliveryBudget repairBudget;
  final DeliveryBudget deployBudget;
  final String idempotencyKey;
  final String origin;
  final String? migratedFrom;
  final DeliveryActor createdBy;
  final String createdAt;
  final String updatedAt;
  final int lastSeq;
  final String? cancelReason;
  final String? finalReason;
  final String? finalState;
  final String? finalizedAt;

  bool get isTerminal => phase.isTerminal;

  /// Why this task may not settle acceptance/done, or null when its
  /// original baseline is usable. [degraded] is checked by the store.
  String? get completionBlocker {
    if (!baseline.usable) {
      if (baseline.issues.contains('legacy_baseline_unavailable')) {
        return 'legacy_baseline_unavailable';
      }
      return 'baseline_${baseline.status.wire}';
    }
    return null;
  }

  DeliveryTask copyWith({
    DeliveryPhase? phase,
    List<DeliveryEvidenceRef>? evidenceRefs,
    DeliveryBudget? repairBudget,
    DeliveryBudget? deployBudget,
    String? updatedAt,
    int? lastSeq,
    String? cancelReason,
    String? finalReason,
    String? finalState,
    String? finalizedAt,
  }) => DeliveryTask(
    taskId: taskId,
    sessionId: sessionId,
    userWords: userWords,
    acceptanceCriteria: acceptanceCriteria,
    dependencies: dependencies,
    worktree: worktree,
    baseline: baseline,
    phase: phase ?? this.phase,
    evidenceRefs: evidenceRefs ?? this.evidenceRefs,
    repairBudget: repairBudget ?? this.repairBudget,
    deployBudget: deployBudget ?? this.deployBudget,
    idempotencyKey: idempotencyKey,
    origin: origin,
    migratedFrom: migratedFrom,
    createdBy: createdBy,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    lastSeq: lastSeq ?? this.lastSeq,
    cancelReason: cancelReason ?? this.cancelReason,
    finalReason: finalReason ?? this.finalReason,
    finalState: finalState ?? this.finalState,
    finalizedAt: finalizedAt ?? this.finalizedAt,
  );

  Map<String, Object?> toJson() => {
    'schemaVersion': deliveryTaskSchemaVersion,
    'taskId': taskId,
    'sessionId': sessionId,
    'userWords': userWords,
    'acceptanceCriteria': acceptanceCriteria,
    'dependencies': dependencies,
    'worktree': worktree.toJson(),
    'baseline': baseline.toJson(),
    'phase': phase.wire,
    'evidenceRefs': [for (final ref in evidenceRefs) ref.toJson()],
    'repairBudget': repairBudget.toJson(),
    'deployBudget': deployBudget.toJson(),
    'idempotencyKey': idempotencyKey,
    'origin': origin,
    if (migratedFrom != null) 'migratedFrom': migratedFrom,
    'createdBy': createdBy.wire,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'lastSeq': lastSeq,
    if (cancelReason != null) 'cancelReason': cancelReason,
    if (finalReason != null) 'finalReason': finalReason,
    if (finalState != null) 'finalState': finalState,
    if (finalizedAt != null) 'finalizedAt': finalizedAt,
  };

  static DeliveryTask? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    if (map['schemaVersion'] != deliveryTaskSchemaVersion) return null;
    final taskId = asText(map['taskId']);
    final sessionId = asText(map['sessionId']);
    final userWords = asText(map['userWords']);
    final acceptanceCriteria = asText(map['acceptanceCriteria']);
    final idempotencyKey = asText(map['idempotencyKey']);
    final origin = asText(map['origin']);
    final createdBy = DeliveryActor.fromWire(map['createdBy']);
    final createdAt = asText(map['createdAt']);
    final updatedAt = asText(map['updatedAt']);
    final lastSeq = asInt(map['lastSeq']);
    final phase = DeliveryPhase.fromWire(map['phase']);
    final worktree = _worktreeFromJson(map['worktree']);
    final baseline = DeliveryBaseline.fromJson(map['baseline']);
    final repairBudget = DeliveryBudget.fromJson(map['repairBudget']);
    final deployBudget = DeliveryBudget.fromJson(map['deployBudget']);
    if (taskId == null ||
        sessionId == null ||
        userWords == null ||
        acceptanceCriteria == null ||
        idempotencyKey == null ||
        origin == null ||
        createdBy == null ||
        createdAt == null ||
        updatedAt == null ||
        lastSeq == null ||
        lastSeq < 1 ||
        phase == null ||
        worktree == null ||
        baseline == null ||
        repairBudget == null ||
        deployBudget == null) {
      return null;
    }
    final rawDeps = map['dependencies'];
    if (rawDeps is! List) return null;
    final dependencies = <String>[];
    for (final dep in rawDeps) {
      if (dep is! String || dep.trim().isEmpty) return null;
      if (!dependencies.contains(dep)) dependencies.add(dep);
    }
    if (dependencies.length > maxDeliveryDependencies) return null;
    final rawRefs = map['evidenceRefs'];
    if (rawRefs is! List) return null;
    final refs = <DeliveryEvidenceRef>[];
    for (final rawRef in rawRefs) {
      final ref = DeliveryEvidenceRef.fromJson(rawRef);
      if (ref == null) return null;
      if (refs.length >= maxDeliveryEvidenceRefs) return null;
      refs.add(ref);
    }
    final cancelReason = asText(map['cancelReason']);
    final finalReason = asText(map['finalReason']);
    final finalState = asText(map['finalState']);
    final finalizedAt = asText(map['finalizedAt']);
    if (phase.isTerminal) {
      if (finalState != phase.wire ||
          finalReason == null ||
          finalizedAt == null) {
        return null;
      }
      if (phase == DeliveryPhase.cancelled && cancelReason == null) {
        return null;
      }
      if (phase != DeliveryPhase.cancelled && cancelReason != null) {
        return null;
      }
    } else {
      if (finalState != null ||
          finalReason != null ||
          finalizedAt != null ||
          cancelReason != null) {
        return null;
      }
    }
    return DeliveryTask(
      taskId: taskId,
      sessionId: sessionId,
      userWords: userWords,
      acceptanceCriteria: acceptanceCriteria,
      dependencies: dependencies,
      worktree: worktree,
      baseline: baseline,
      phase: phase,
      evidenceRefs: refs,
      repairBudget: repairBudget,
      deployBudget: deployBudget,
      idempotencyKey: idempotencyKey,
      origin: origin,
      migratedFrom: asText(map['migratedFrom']),
      createdBy: createdBy,
      createdAt: createdAt,
      updatedAt: updatedAt,
      lastSeq: lastSeq,
      cancelReason: cancelReason,
      finalReason: finalReason,
      finalState: finalState,
      finalizedAt: finalizedAt,
    );
  }
}

DeliveryWorktree? _worktreeFromJson(Object? raw) {
  if (raw is! Map) return null;
  final map = raw.cast<String, Object?>();
  final root = asText(map['root']);
  final version = asText(map['version']);
  if (root == null || version == null) return null;
  return DeliveryWorktree(root: root, version: version);
}

/// Text persisted in task records is bounded and redacted like the delivery
/// ledger; file contents and secrets never enter the state store.
String sanitizeDeliveryText(
  String text, {
  int maxChars = maxDeliveryTaskTextChars,
}) {
  final clean = _redactDeliverySecrets(text.trim());
  if (clean.length <= maxChars) return clean;
  if (maxChars <= 1) return '…';
  return '${clean.substring(0, maxChars - 1)}…';
}

/// New ids for tasks, events and evidence references.
String newDeliveryId(String prefix, {int length = 16}) =>
    '${prefix}_${randomId(length)}';

String _redactDeliverySecrets(String text) {
  var out = text.replaceAllMapped(
    RegExp(
      r'-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----',
    ),
    (_) => '[redacted-private-key]',
  );
  out = out.replaceAll(
    RegExp(r'\b(?:AKIA|ASIA)[0-9A-Z]{16}\b'),
    '[redacted-secret]',
  );
  out = out.replaceAll(
    RegExp(r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{10,})\b'),
    '[redacted-secret]',
  );
  out = out.replaceAll(
    RegExp(r'\bAIza[0-9A-Za-z_-]{20,}\b'),
    '[redacted-secret]',
  );
  out = out.replaceAll(
    RegExp(r'\bsk-[A-Za-z0-9_-]{8,}\b'),
    '[redacted-secret]',
  );
  out = out.replaceAllMapped(
    RegExp(r'\bBearer\s+[A-Za-z0-9._~+/=-]{8,}', caseSensitive: false),
    (_) => 'Bearer [redacted]',
  );
  out = out.replaceAllMapped(
    RegExp(
      r'\b(api[_-]?key|auth[_-]?token|access[_-]?token|password|secret|token)\b(\s*[:=]\s*)([\x22\x27]?)([^\s\x22\x27,;]{4,})',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}${match.group(2)}${match.group(3)}[redacted]',
  );
  return out;
}

/// Normalized acceptance criteria used to compare a task with the legacy
/// declaration/goal scope.
String normalizeDeliveryAc(String text) =>
    text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

/// SHA-256 hex digest of [text], shared by the task store and engine bridge.
String deliveryDigest(String text) =>
    sha256.convert(utf8.encode(text)).toString();

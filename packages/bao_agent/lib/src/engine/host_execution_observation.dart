/// Adapter contract between AC3 execution observations and AC2 acceptance.
///
/// AC3 emits read-only execution observations as AC1 [DeliveryEvidenceRef]s.
/// They are NOT declarative host facts, authorization grants or acceptance
/// proof. The standard payload is:
///
/// ```json
/// {
///   "id": "obs_...",
///   "kind": "execution_observation" | "execution_observation_overflow",
///   "taskId": "...",
///   "worktree": "/abs/root",
///   "version": "git:<sha>" | "nogit",
///   "baselineDigest": "...",
///   "sourceId": "...",
///   "recordedAt": "ISO-8601",
///   "expiresAt": "ISO-8601",
///   "facts": {...},
///   "digest": "sha256(canonical_json(payload without digest))"
/// }
/// ```
///
/// The legacy kinds `execution_change` / `execution_change_overflow` are
/// also recognized as observations so an older ref is never mistaken for a
/// declarative host-fact proposal (`evidence_missing`). They are not trusted
/// observations: their binding/risk must come from the live execution report
/// gate parameters, not from this ref. Legacy refs are skipped by the
/// declarative-proposal filter; malformed/expired/tampered standard
/// observations fail closed.
///
/// The local sidecar/journal trust boundary is unchanged: these records are
/// local files, not cryptographically authenticated against a host account
/// that can already write the config directory.
library;

import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'delivery_state.dart';
import 'host_evidence.dart';

const hostExecutionObservationKind = 'execution_observation';
const hostExecutionObservationOverflowKind = 'execution_observation_overflow';
const hostExecutionObservationLegacyKinds = {
  'execution_change',
  'execution_change_overflow',
};
const hostExecutionObservationTtl = Duration(minutes: 30);

bool hostIsExecutionObservationKind(String kind) =>
    kind == hostExecutionObservationKind ||
    kind == hostExecutionObservationOverflowKind ||
    hostExecutionObservationLegacyKinds.contains(kind) ||
    kind.startsWith('execution_observation');

bool hostIsExecutionObservationRef(DeliveryEvidenceRef ref) =>
    hostIsExecutionObservationKind(ref.kind);

/// Declarative evidence refs AC2 may adjudicate as untrusted host-fact
/// proposals. Execution observations are excluded by contract.
List<DeliveryEvidenceRef> hostDeclarativeEvidenceRefs(
  Iterable<DeliveryEvidenceRef> refs,
) => [
  for (final ref in refs)
    if (!hostIsExecutionObservationRef(ref)) ref,
];

List<DeliveryEvidenceRef> hostExecutionObservationRefs(
  Iterable<DeliveryEvidenceRef> refs,
) => [
  for (final ref in refs)
    if (hostIsExecutionObservationRef(ref)) ref,
];

String hostExecutionObservationDigest(Map<String, Object?> payload) {
  final withoutDigest = Map<String, Object?>.of(payload)..remove('digest');
  return sha256
      .convert(utf8.encode(canonicalHostJson(withoutDigest)))
      .toString();
}

/// A parsed AC3 execution observation. It remains an observation only: it
/// never proves user authorization or completion acceptance.
class HostExecutionObservation {
  const HostExecutionObservation({
    required this.id,
    required this.kind,
    required this.taskId,
    required this.worktreeRoot,
    required this.worktreeVersion,
    required this.baselineDigest,
    required this.sourceId,
    required this.recordedAt,
    required this.expiresAt,
    required this.facts,
    required this.digest,
  });

  factory HostExecutionObservation.create({
    required String id,
    required String kind,
    required String taskId,
    required String worktreeRoot,
    required String worktreeVersion,
    required String baselineDigest,
    required String sourceId,
    required Map<String, Object?> facts,
    DateTime? recordedAt,
    Duration ttl = hostExecutionObservationTtl,
  }) {
    final at = (recordedAt ?? DateTime.now()).toUtc();
    final payload = <String, Object?>{
      'id': id,
      'kind': kind,
      'taskId': taskId,
      'worktree': worktreeRoot,
      'version': worktreeVersion,
      'baselineDigest': baselineDigest,
      'sourceId': sourceId,
      'recordedAt': at.toIso8601String(),
      'expiresAt': at.add(ttl).toIso8601String(),
      'facts': _boundedFacts(facts),
    };
    final digest = hostExecutionObservationDigest(payload);
    return HostExecutionObservation(
      id: id,
      kind: kind,
      taskId: taskId,
      worktreeRoot: worktreeRoot,
      worktreeVersion: worktreeVersion,
      baselineDigest: baselineDigest,
      sourceId: sourceId,
      recordedAt: payload['recordedAt']! as String,
      expiresAt: payload['expiresAt']! as String,
      facts: payload['facts']! as Map<String, Object?>,
      digest: digest,
    );
  }

  final String id;
  final String kind;
  final String taskId;
  final String worktreeRoot;
  final String worktreeVersion;
  final String baselineDigest;
  final String sourceId;
  final String recordedAt;
  final String expiresAt;
  final Map<String, Object?> facts;
  final String digest;

  Map<String, Object?> toJson({bool includeDigest = true}) => {
    'id': id,
    'kind': kind,
    'taskId': taskId,
    'worktree': worktreeRoot,
    'version': worktreeVersion,
    'baselineDigest': baselineDigest,
    'sourceId': sourceId,
    'recordedAt': recordedAt,
    'expiresAt': expiresAt,
    'facts': facts,
    if (includeDigest) 'digest': digest,
  };

  bool get digestValid =>
      hostExecutionObservationDigest(toJson(includeDigest: false)) == digest;

  static HostExecutionObservation? fromJson(
    Object? raw, {
    bool verifyDigest = true,
  }) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final id = _text(map['id']);
    final kind = _text(map['kind']);
    final taskId = _text(map['taskId']);
    final worktree = _text(map['worktree']);
    final version = _text(map['version']) ?? 'unknown';
    final baseline = _text(map['baselineDigest']) ?? '';
    final sourceId = _text(map['sourceId']);
    final recordedAt = _text(map['recordedAt']);
    final expiresAt = _text(map['expiresAt']);
    final factsRaw = map['facts'];
    final digest = _text(map['digest']);
    if (id == null ||
        kind == null ||
        taskId == null ||
        worktree == null ||
        sourceId == null ||
        recordedAt == null ||
        expiresAt == null ||
        factsRaw is! Map ||
        digest == null) {
      return null;
    }
    final facts = <String, Object?>{};
    for (final entry in factsRaw.entries) {
      if (entry.key is! String) return null;
      facts[entry.key as String] = entry.value;
    }
    final observation = HostExecutionObservation(
      id: id,
      kind: kind,
      taskId: taskId,
      worktreeRoot: worktree,
      worktreeVersion: version,
      baselineDigest: baseline,
      sourceId: sourceId,
      recordedAt: recordedAt,
      expiresAt: expiresAt,
      facts: facts,
      digest: digest,
    );
    if (verifyDigest && !observation.digestValid) return null;
    return observation;
  }

  DeliveryEvidenceRef toDeliveryRef({DateTime? recordedAt}) =>
      DeliveryEvidenceRef(
        id: id,
        kind: kind,
        ref: jsonEncode(toJson()),
        actor: DeliveryActor.system,
        recordedAt:
            (recordedAt ?? DateTime.now()).toUtc().toIso8601String(),
        taskId: taskId,
        note:
            'host execution observation (not a declarative evidence claim, '
            'authorization or acceptance); consume as observation/gate '
            'parameters, not a HostEvidenceProposal',
      );

  /// Same checks as the AC3 observation contract (taskId, worktree, cwd,
  /// version, baseline, expiry). Empty means a current, well-formed
  /// observation for [task], still not proof of authorization or acceptance.
  List<String> validateForTask(
    DeliveryTask task, {
    DateTime? now,
    String? cwd,
    bool checkExpiry = true,
  }) {
    final problems = <String>[];
    if (!digestValid) problems.add('observation_digest_invalid');
    if (taskId != task.taskId) problems.add('observation_task_mismatch');
    final taskRoot = p.normalize(p.absolute(task.worktree.root));
    final wt = p.normalize(p.absolute(worktreeRoot));
    if (!(wt == taskRoot || p.isWithin(taskRoot, wt))) {
      problems.add('observation_worktree_mismatch');
    }
    if (cwd != null &&
        cwd.trim().isNotEmpty &&
        !(p.normalize(p.absolute(cwd)) == wt ||
            p.isWithin(wt, p.normalize(p.absolute(cwd))))) {
      problems.add('observation_cwd_outside_worktree');
    }
    if (worktreeVersion != task.worktree.version) {
      problems.add('observation_worktree_version_mismatch');
    }
    final expectedBaseline = task.baseline.manifestDigest ?? '';
    if (baselineDigest != expectedBaseline) {
      problems.add('observation_baseline_mismatch');
    }
    if (checkExpiry) {
      final expiry = DateTime.tryParse(expiresAt)?.toUtc();
      final at = (now ?? DateTime.now()).toUtc();
      if (expiry == null || !expiry.isAfter(at)) {
        problems.add('observation_expired');
      }
    }
    return problems;
  }
}

HostExecutionObservation? hostExecutionObservationFromRef(
  DeliveryEvidenceRef ref, {
  bool verifyDigest = true,
}) {
  if (!hostIsExecutionObservationRef(ref)) return null;
  if (hostExecutionObservationLegacyKinds.contains(ref.kind)) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(ref.ref);
  } on Object {
    return null;
  }
  final observation = HostExecutionObservation.fromJson(
    decoded,
    verifyDigest: verifyDigest,
  );
  if (observation == null) return null;
  if (ref.taskId != null && ref.taskId != observation.taskId) return null;
  if (ref.id.isNotEmpty && ref.id != observation.id) return null;
  return observation;
}

class HostExecutionObservationAudit {
  const HostExecutionObservationAudit({
    required this.observations,
    required this.legacyRefCount,
    required this.violations,
  });

  final List<HostExecutionObservation> observations;
  final int legacyRefCount;
  final List<HostEvidenceViolation> violations;

  bool get ok => violations.isEmpty;
}

/// Audits standard execution observations on a task's refs. Legacy refs are
/// counted as read-only unbound observations and never become declarative
/// `evidence_missing` claims; malformed/expired/tampered standard
/// observations fail closed with concrete violations.
HostExecutionObservationAudit hostAuditExecutionObservations({
  required DeliveryTask task,
  required Iterable<DeliveryEvidenceRef> refs,
  DateTime? now,
  String? cwd,
  bool checkExpiry = true,
}) {
  final observations = <HostExecutionObservation>[];
  final violations = <HostEvidenceViolation>[];
  var legacyCount = 0;
  for (final ref in refs) {
    if (!hostIsExecutionObservationRef(ref)) continue;
    if (hostExecutionObservationLegacyKinds.contains(ref.kind)) {
      legacyCount++;
      continue;
    }
    final observation = hostExecutionObservationFromRef(ref);
    if (observation == null) {
      violations.add(
        HostEvidenceViolation(
          'execution_observation_malformed',
          'execution observation ${ref.id} is malformed or its digest does '
              'not match its payload',
        ),
      );
      continue;
    }
    final problems = observation.validateForTask(
      task,
      now: now,
      cwd: cwd,
      checkExpiry: checkExpiry,
    );
    if (problems.isEmpty) {
      observations.add(observation);
      continue;
    }
    for (final problem in problems) {
      violations.add(
        HostEvidenceViolation(
          'execution_$problem',
          'execution observation ${ref.id}: $problem',
        ),
      );
    }
  }
  return HostExecutionObservationAudit(
    observations: List.unmodifiable(observations),
    legacyRefCount: legacyCount,
    violations: List.unmodifiable(violations),
  );
}

Map<String, Object?> _boundedFacts(Map<String, Object?> facts) {
  Object? bounded(Object? value, int depth) {
    if (value == null || value is num || value is bool) return value;
    if (value is String) {
      return value.length <= 240 ? value : '${value.substring(0, 237)}...';
    }
    if (depth >= 4) return '$value';
    if (value is List) {
      return [for (final item in value.take(32)) bounded(item, depth + 1)];
    }
    if (value is Map) {
      return {
        for (final entry in value.entries.take(80))
          '${entry.key}': bounded(entry.value, depth + 1),
      };
    }
    return '$value';
  }

  return {
    for (final entry in facts.entries) entry.key: bounded(entry.value, 0),
  };
}

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

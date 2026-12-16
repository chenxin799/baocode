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
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'delivery_ledger.dart' show DeliveryWorktree;
import 'delivery_state.dart';
import 'host_evidence.dart';

const hostExecutionObservationKind = 'execution_observation';
const hostExecutionObservationOverflowKind = 'execution_observation_overflow';
const hostExecutionObservationLegacyKinds = {
  'execution_change',
  'execution_change_overflow',
};
const hostExecutionObservationTtl = Duration(days: 3650);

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

// AC3 contract aliases (single implementation, both spellings exported).
const executionObservationKind = hostExecutionObservationKind;
const executionObservationOverflowKind = hostExecutionObservationOverflowKind;
const executionObservationLegacyKinds = hostExecutionObservationLegacyKinds;
const executionObservationTtl = hostExecutionObservationTtl;
const maxExecutionObservationRefChars = 760;

bool isExecutionObservationKind(String kind) =>
    hostIsExecutionObservationKind(kind);
bool isExecutionObservationRef(DeliveryEvidenceRef ref) =>
    hostIsExecutionObservationRef(ref);
List<DeliveryEvidenceRef> declarativeEvidenceRefs(
  Iterable<DeliveryEvidenceRef> refs,
) => hostDeclarativeEvidenceRefs(refs);
List<DeliveryEvidenceRef> executionObservationRefs(
  Iterable<DeliveryEvidenceRef> refs,
) => hostExecutionObservationRefs(refs);
String executionObservationDigest(Map<String, Object?> payload) =>
    hostExecutionObservationDigest(payload);

/// Resolves the real immutable commit SHA of a git worktree (including a
/// linked worktree whose `.git` is a file and whose branch ref lives in the
/// common git directory), matching AC3's immutable version contract. Falls
/// back to [DeliveryWorktree.resolve] only if no git HEAD can be resolved.
String immutableWorktreeVersion(String root) {
  final canonical = p.normalize(p.absolute(root));
  String? gitDir;
  try {
    final dotGit = p.join(canonical, '.git');
    final type = FileSystemEntity.typeSync(dotGit, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      gitDir = dotGit;
    } else if (type == FileSystemEntityType.file) {
      final text = File(dotGit).readAsStringSync();
      final match = RegExp(
        r'^\s*gitdir:\s*(.+?)\s*$',
        multiLine: true,
      ).firstMatch(text);
      if (match != null) {
        final raw = match.group(1)!;
        gitDir = p.normalize(
          p.isAbsolute(raw) ? raw : p.join(canonical, raw),
        );
      }
    }
  } on Object {
    gitDir = null;
  }
  final resolvedGitDir = gitDir;
  if (resolvedGitDir == null || !Directory(resolvedGitDir).existsSync()) {
    return DeliveryWorktree.resolve(root).version;
  }
  var commonDir = resolvedGitDir;
  try {
    final commondir = File(p.join(resolvedGitDir, 'commondir'));
    if (commondir.existsSync()) {
      final raw = commondir.readAsStringSync().trim();
      if (raw.isNotEmpty) {
        commonDir = p.normalize(
          p.isAbsolute(raw) ? raw : p.join(resolvedGitDir, raw),
        );
      }
    }
  } on Object {
    commonDir = resolvedGitDir;
  }
  bool isSha(String value) => RegExp(r'^[0-9a-fA-F]{7,64}$').hasMatch(value);
  String? resolveRef(String ref) {
    for (final dir in [resolvedGitDir, commonDir]) {
      try {
        final file = File(p.join(dir, ref));
        if (file.existsSync()) {
          final value = file.readAsStringSync().trim();
          if (isSha(value)) return value;
        }
      } on Object {
        // Try next location.
      }
    }
    for (final dir in [resolvedGitDir, commonDir]) {
      try {
        final packed = File(p.join(dir, 'packed-refs'));
        if (!packed.existsSync()) continue;
        for (final line in packed.readAsLinesSync()) {
          final trimmed = line.trim();
          if (trimmed.isEmpty ||
              trimmed.startsWith('#') ||
              trimmed.startsWith('^')) {
            continue;
          }
          final parts = trimmed.split(RegExp(r'\s+'));
          if (parts.length >= 2 && parts[1] == ref && isSha(parts[0])) {
            return parts[0];
          }
        }
      } on Object {
        // Try next location.
      }
    }
    return null;
  }

  try {
    final headFile = File(p.join(resolvedGitDir, 'HEAD'));
    if (headFile.existsSync()) {
      final head = headFile.readAsStringSync().trim();
      if (isSha(head)) return 'git:$head';
      if (head.startsWith('ref: ')) {
        final ref = head.substring(5).trim();
        final sha = resolveRef(ref);
        if (sha != null) return 'git:$sha';
      }
    }
  } on Object {
    // Fall through.
  }
  return DeliveryWorktree.resolve(root).version;
}

/// Legacy observations emitted before the historical audit horizon used a
/// short TTL (30 minutes). They are historical audit records and their TTL
/// never permanently vetoes a current delivery; binding (task/worktree/
/// version/baseline/digest) is still validated and never bypassed.
bool hostObservationHasLegacyShortTtl(HostExecutionObservation observation) {
  final recorded = DateTime.tryParse(observation.recordedAt)?.toUtc();
  final expiry = DateTime.tryParse(observation.expiresAt)?.toUtc();
  if (recorded == null || expiry == null) return false;
  final span = expiry.difference(recorded);
  return span > Duration.zero && span <= const Duration(hours: 1);
}

String hostExecutionObservationDigest(Map<String, Object?> payload) {
  final withoutDigest = Map<String, Object?>.of(payload)..remove('digest');
  return sha256
      .convert(utf8.encode(canonicalHostJson(withoutDigest)))
      .toString();
}

String canonicalExecutionJson(Object? value) => canonicalHostJson(value);

Map<String, Object?> mapCast(Object? raw) {
  if (raw is Map<String, Object?>) return raw;
  if (raw is Map) {
    return {
      for (final MapEntry(:key, :value) in raw.entries) '$key': value,
    };
  }
  return const {};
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

  bool get hasLegacyShortTtl => hostObservationHasLegacyShortTtl(this);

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

  DeliveryEvidenceRef toDeliveryRef({DateTime? recordedAt}) {
    var facts = _boundedFacts(this.facts);
    Map<String, Object?> payload() => {
      'id': id,
      'kind': kind,
      'taskId': taskId,
      'worktree': worktreeRoot,
      'version': worktreeVersion,
      'baselineDigest': baselineDigest,
      'sourceId': sourceId,
      'recordedAt': this.recordedAt,
      'expiresAt': expiresAt,
      'facts': facts,
    };
    String encode() {
      final base = payload();
      final digestNow = hostExecutionObservationDigest(base);
      return jsonEncode({...base, 'digest': digestNow});
    }

    const maxRefChars = 780;
    const nestedBindingKeys = [
      'nestedWorktree',
      'parentWorktreeVersion',
      'parentBaselineDigest',
    ];
    var text = encode();
    if (text.length > maxRefChars) {
      // Compact facts before touching the binding fields: lists become a
      // bounded first item plus a summary marker; the digest is recomputed
      // over the compact payload. The live execution report (gate parameters)
      // remains the authoritative risk input, not the historical ref detail.
      Map<String, Object?> compact(Map<String, Object?> input, int keepItems) {
        Object? shrink(Object? value) {
          if (value is String) {
            return value.length <= 120
                ? value
                : '${value.substring(0, 117)}...';
          }
          if (value is num || value is bool || value == null) return value;
          if (value is List) {
            if (value.length <= keepItems) {
              return [for (final item in value) shrink(item)];
            }
            return [
              for (final item in value.take(keepItems)) shrink(item),
              '...(${value.length - keepItems} more)',
            ];
          }
          if (value is Map) {
            return {
              for (final entry in value.entries.take(12))
                '${entry.key}': shrink(entry.value),
            };
          }
          return shrink('$value');
        }

        return {
          for (final entry in input.entries)
            entry.key: shrink(entry.value),
        };
      }

      for (final keep in const [2, 1, 0]) {
        facts = compact(_boundedFacts(this.facts), keep);
        text = encode();
        if (text.length <= maxRefChars) break;
      }
      if (text.length > maxRefChars) {
        final source = _boundedFacts(this.facts);
        facts = {
          for (final key in [
            'status',
            'complete',
            'tool',
            'agentId',
            ...nestedBindingKeys,
          ])
            if (source.containsKey(key)) key: source[key],
          'clipped': true,
        };
        text = encode();
      }
      if (text.length > maxRefChars) {
        final source = _boundedFacts(this.facts);
        facts = {
          for (final key in nestedBindingKeys)
            if (source.containsKey(key)) key: source[key],
          'clipped': true,
        };
        text = encode();
      }
      if (text.length > maxRefChars) {
        // Never drop the nested parent binding facts: they are required for
        // historical audit. Drop the optional marker instead.
        final source = _boundedFacts(this.facts);
        facts = {
          for (final key in nestedBindingKeys)
            if (source.containsKey(key)) key: source[key],
        };
        text = encode();
      }
    }
    return DeliveryEvidenceRef(
      id: id,
      kind: kind,
      ref: text,
      actor: DeliveryActor.system,
      recordedAt:
          (recordedAt ?? DateTime.now()).toUtc().toIso8601String(),
      taskId: taskId,
      note:
          'host execution observation (not a declarative evidence claim, '
          'authorization or acceptance); consume as observation/gate '
          'parameters, not a HostEvidenceProposal',
    );
  }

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
    final nested = wt != taskRoot && p.isWithin(taskRoot, wt);
    if (!(wt == taskRoot || nested)) {
      problems.add('observation_worktree_mismatch');
    }
    if (cwd != null && cwd.trim().isNotEmpty) {
      final c = p.normalize(p.absolute(cwd));
      final inTask = c == taskRoot ||
          p.isWithin(taskRoot, c) ||
          c == wt ||
          p.isWithin(wt, c);
      if (!nested) {
        if (!(c == wt || p.isWithin(wt, c))) {
          problems.add('observation_cwd_outside_worktree');
        }
      } else if (!inTask) {
        // A task-level audit runs with the parent task cwd; a nested
        // worktree observation is valid when cwd is inside the task root or
        // inside the child worktree itself.
        problems.add('observation_cwd_outside_worktree');
      }
    }
    final expectedBaseline = task.baseline.manifestDigest ?? '';
    if (!nested) {
      if (worktreeVersion != task.worktree.version) {
        problems.add('observation_worktree_version_mismatch');
      }
      if (baselineDigest != expectedBaseline) {
        problems.add('observation_baseline_mismatch');
      }
    } else {
      // Nested worktree observations bind the real child worktree path,
      // HEAD version and child baseline; parent task binding facts must
      // match the owning task when present.
      if (worktreeVersion.trim().isEmpty ||
          worktreeVersion == 'unknown' ||
          worktreeVersion.startsWith('git:ref:')) {
        problems.add('observation_worktree_version_mismatch');
      } else if (!Directory(worktreeRoot).existsSync()) {
        // The child worktree was cleaned up after the observation was
        // recorded. This is a historical audit record: keep the recorded
        // (shape-checked) version binding and let the parent task binding,
        // baseline digest and canonical payload digest carry the audit
        // instead of comparing against the parent worktree's fallback.
      } else {
        try {
          final current = immutableWorktreeVersion(worktreeRoot);
          if (!current.startsWith('git:') ||
              current.startsWith('git:ref:') ||
              current != worktreeVersion) {
            problems.add('observation_worktree_version_mismatch');
          }
        } on Object {
          // If the child worktree is gone, keep the recorded version binding.
        }
      }
      if (baselineDigest.trim().isEmpty) {
        problems.add('observation_baseline_mismatch');
      }
      final parentVersion = facts['parentWorktreeVersion'];
      if (parentVersion is! String || parentVersion.isEmpty) {
        problems.add('observation_parent_binding_missing');
      } else if (parentVersion != task.worktree.version) {
        problems.add('observation_worktree_version_mismatch');
      }
      final parentBaseline = facts['parentBaselineDigest'];
      if (parentBaseline is! String || parentBaseline.isEmpty) {
        problems.add('observation_parent_binding_missing');
      } else if (parentBaseline != expectedBaseline) {
        problems.add('observation_baseline_mismatch');
      }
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

/// AC3 spelling of [HostExecutionObservation]. Semantics are identical except
/// that the default validation horizon ignores legacy 30-minute TTL records
/// (historical audit records never permanently veto a current task).
class ExecutionObservation extends HostExecutionObservation {
  const ExecutionObservation({
    required super.id,
    required super.kind,
    required super.taskId,
    required super.worktreeRoot,
    required super.worktreeVersion,
    required super.baselineDigest,
    required super.sourceId,
    required super.recordedAt,
    required super.expiresAt,
    required super.facts,
    required super.digest,
  });

  factory ExecutionObservation.fromHost(HostExecutionObservation observation) =>
      ExecutionObservation(
        id: observation.id,
        kind: observation.kind,
        taskId: observation.taskId,
        worktreeRoot: observation.worktreeRoot,
        worktreeVersion: observation.worktreeVersion,
        baselineDigest: observation.baselineDigest,
        sourceId: observation.sourceId,
        recordedAt: observation.recordedAt,
        expiresAt: observation.expiresAt,
        facts: observation.facts,
        digest: observation.digest,
      );

  static ExecutionObservation create({
    required String id,
    required String kind,
    required String taskId,
    required String worktreeRoot,
    required String worktreeVersion,
    required String baselineDigest,
    required String sourceId,
    required Map<String, Object?> facts,
    DateTime? recordedAt,
    Duration ttl = executionObservationTtl,
  }) => ExecutionObservation.fromHost(
    HostExecutionObservation.create(
      id: id,
      kind: kind,
      taskId: taskId,
      worktreeRoot: worktreeRoot,
      worktreeVersion: worktreeVersion,
      baselineDigest: baselineDigest,
      sourceId: sourceId,
      facts: facts,
      recordedAt: recordedAt,
      ttl: ttl,
    ),
  );

  static ExecutionObservation? fromJson(
    Object? raw, {
    bool verifyDigest = true,
  }) {
    final parsed = HostExecutionObservation.fromJson(
      raw,
      verifyDigest: verifyDigest,
    );
    return parsed == null ? null : ExecutionObservation.fromHost(parsed);
  }

  @override
  List<String> validateForTask(
    DeliveryTask task, {
    DateTime? now,
    String? cwd,
    bool checkExpiry = true,
  }) => super.validateForTask(
    task,
    now: now,
    cwd: cwd,
    checkExpiry: checkExpiry && !hasLegacyShortTtl,
  );
}

ExecutionObservation? executionObservationFromRef(
  DeliveryEvidenceRef ref, {
  bool verifyDigest = true,
}) {
  if (hostExecutionObservationLegacyKinds.contains(ref.kind)) return null;
  final parsed = hostExecutionObservationFromRef(
    ref,
    verifyDigest: verifyDigest,
  );
  return parsed == null ? null : ExecutionObservation.fromHost(parsed);
}

List<ExecutionObservation> executionObservationsFromTask(
  DeliveryTask task, {
  bool verifyDigest = true,
}) => [
  for (final observation in executionObservationRefs(task.evidenceRefs))
    if (() {
      final obs = executionObservationFromRef(observation);
      if (obs == null) return false;
      return !verifyDigest || obs.digestValid;
    }())
      executionObservationFromRef(observation)!,
];

List<String> auditExecutionObservationsForTask(
  DeliveryTask task, {
  DateTime? now,
  String? cwd,
  bool checkExpiry = true,
}) => [
  for (final observation in executionObservationsFromTask(task))
    ...observation
        .validateForTask(
          task,
          now: now,
          cwd: cwd,
          checkExpiry: checkExpiry,
        )
        .map((problem) => '${observation.id}:$problem'),
];

/// Parameters AC3's tracker exposes for AC2's HostAcceptanceGate.assess to
/// forward to #19 assessment/report (the live execution gate inputs).
class ExecutionGateParameters {
  const ExecutionGateParameters({
    required this.transientWorktreePaths,
    required this.unknownWorktreePaths,
    required this.executionTrackingIncomplete,
    required this.executionTrackingIssues,
  });

  final List<String> transientWorktreePaths;
  final List<String> unknownWorktreePaths;
  final bool executionTrackingIncomplete;
  final List<String> executionTrackingIssues;

  Map<String, Object?> toMap() => {
    'transientWorktreePaths': transientWorktreePaths,
    'unknownWorktreePaths': unknownWorktreePaths,
    'executionTrackingIncomplete': executionTrackingIncomplete,
    'executionTrackingIssues': executionTrackingIssues,
  };
}

HostExecutionObservation? hostExecutionObservationFromRef(
  DeliveryEvidenceRef ref, {
  bool verifyDigest = true,
}) {
  if (!hostIsExecutionObservationRef(ref)) return null;
  if (hostExecutionObservationLegacyKinds.contains(ref.kind)) return null;
  if (ref.kind != hostExecutionObservationKind &&
      ref.kind != hostExecutionObservationOverflowKind) {
    return null;
  }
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
  if (observation.kind != ref.kind) return null;
  if (observation.kind != hostExecutionObservationKind &&
      observation.kind != hostExecutionObservationOverflowKind) {
    return null;
  }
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
  bool checkExpiry = false,
}) {
  final observations = <HostExecutionObservation>[];
  final violations = <HostEvidenceViolation>[];
  var legacyCount = 0;
  for (final ref in refs) {
    if (!hostIsExecutionObservationRef(ref)) continue;
    if (hostExecutionObservationLegacyKinds.contains(ref.kind)) {
      legacyCount++;
      Object? decoded;
      try {
        decoded = jsonDecode(ref.ref);
      } on Object {
        violations.add(
          HostEvidenceViolation(
            'execution_observation_legacy_malformed',
            'legacy execution observation ${ref.id} is not valid JSON',
          ),
        );
        continue;
      }
      if (decoded is! Map) {
        violations.add(
          HostEvidenceViolation(
            'execution_observation_legacy_malformed',
            'legacy execution observation ${ref.id} is not a JSON object',
          ),
        );
        continue;
      }
      final payload = decoded.cast<String, Object?>();
      violations.add(
        HostEvidenceViolation(
          'execution_observation_legacy_unverified',
          'legacy execution observation ${ref.id} lacks the standard '
              'task/worktree/baseline/expiry/digest binding and cannot be '
              'trusted as acceptance evidence',
        ),
      );
      final legacyTask = payload['task'];
      if (legacyTask is String &&
          legacyTask.isNotEmpty &&
          legacyTask != task.taskId) {
        violations.add(
          HostEvidenceViolation(
            'execution_observation_task_mismatch',
            'legacy execution observation ${ref.id} belongs to task '
                '$legacyTask, not ${task.taskId}',
          ),
        );
      }
      final unknown = payload['unknown'];
      if (unknown is List && unknown.isNotEmpty) {
        violations.add(
          HostEvidenceViolation(
            'workspace_change_unknown',
            'legacy execution observation ${ref.id} recorded unknown '
                'changes',
          ),
        );
      }
      final transient = payload['transient'];
      if (transient is List && transient.isNotEmpty) {
        violations.add(
          HostEvidenceViolation(
            'execution_observation_legacy_transient',
            'legacy execution observation ${ref.id} recorded transient '
                'changes; consume live execution gate parameters to attribute '
                'them',
          ),
        );
      }
      if (payload['complete'] == false) {
        violations.add(
          HostEvidenceViolation(
            'execution_observation_legacy_incomplete',
            'legacy execution observation ${ref.id} is incomplete',
          ),
        );
      }
      final issues = payload['issues'];
      if (issues is List && issues.isNotEmpty) {
        violations.add(
          HostEvidenceViolation(
            'execution_observation_legacy_issues',
            'legacy execution observation ${ref.id} has issues: '
                '${issues.take(3).join('; ')}',
          ),
        );
      }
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

/// AC3 execution observation references and their AC2 integration contract.
///
/// Execution tracking emits AC1 [DeliveryEvidenceRef]s as *observations*
/// (`execution_observation` / `execution_observation_overflow`), never as
/// declarative host facts or authorization claims. They carry a standard
/// observation payload (`id`, `kind`, `taskId`, `worktree`, `version`,
/// `baselineDigest`, `sourceId`, `recordedAt`, `expiresAt`, `facts`, and a
/// canonical `digest`) and are bounded to fit AC1's 800-char ref limit.
///
/// AC2's HostAcceptance should:
/// 1. treat only [declarativeEvidenceRefs] as untrusted evidence proposals
///    (skip [isExecutionObservationRef] refs, which are not HostEvidenceKind
///    claims and must not become `evidence_missing` violations);
/// 2. consume the tracker's actual execution report through
///    [ExecutionGateParameters] (`transientWorktreePaths`,
///    `unknownWorktreePaths`, `executionTrackingIncomplete`,
///    `executionTrackingIssues`) forwarded to `assessCompletion` /
///    `evaluateDeliveryIntegrity`;
/// 3. optionally audit [executionObservationsFromTask], checking
///    [ExecutionObservation.validateForTask] (taskId, worktree, baseline,
///    expiry, digest) without treating the observation as proof the task was
///    authorized or accepted.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'delivery_ledger.dart' show DeliveryWorktree;
import 'delivery_state.dart';

const executionObservationKind = 'execution_observation';
const executionObservationOverflowKind = 'execution_observation_overflow';
const executionObservationLegacyKinds = {
  'execution_change',
  'execution_change_overflow',
};
/// Historical observation audit horizon. Execution observations are
/// audit records, not authorization tokens: expiry must not permanently
/// invalidate old history and block a later current task gate. The live
/// gate state is ExecutionChangeReport, not observation expiry.
const executionObservationTtl = Duration(days: 3650);
const maxExecutionObservationRefChars = 760;

/// Resolves the real immutable commit SHA of a git worktree (including a
/// linked worktree whose `.git` is a file and whose branch ref lives in the
/// common git directory). Falls back to [DeliveryWorktree.resolve] only if
/// no git HEAD can be resolved.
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
          if (trimmed.isEmpty || trimmed.startsWith('#') || trimmed.startsWith('^')) {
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

String canonicalExecutionJson(Object? value) {
  Object? normalize(Object? item) {
    if (item is Map) {
      final keys = [for (final key in item.keys) '$key']..sort();
      return {for (final key in keys) key: normalize(item[key])};
    }
    if (item is List) return [for (final entry in item) normalize(entry)];
    return item;
  }

  return jsonEncode(normalize(value));
}

String executionObservationDigest(Map<String, Object?> payload) {
  final withoutDigest = Map<String, Object?>.of(payload)..remove('digest');
  return sha256.convert(utf8.encode(canonicalExecutionJson(withoutDigest))).toString();
}

bool isExecutionObservationKind(String kind) =>
    kind == executionObservationKind ||
    kind == executionObservationOverflowKind ||
    executionObservationLegacyKinds.contains(kind);

bool isExecutionObservationRef(DeliveryEvidenceRef ref) =>
    isExecutionObservationKind(ref.kind) ||
    ref.kind.startsWith('execution_observation');

/// Declarative evidence refs AC2 may adjudicate as untrusted proposals.
/// Execution observation refs are excluded by contract.
List<DeliveryEvidenceRef> declarativeEvidenceRefs(
  Iterable<DeliveryEvidenceRef> refs,
) => [
  for (final ref in refs)
    if (!isExecutionObservationRef(ref)) ref,
];

/// All execution observation refs of a task.
List<DeliveryEvidenceRef> executionObservationRefs(
  Iterable<DeliveryEvidenceRef> refs,
) => [
  for (final ref in refs)
    if (isExecutionObservationRef(ref)) ref,
];

/// One standard execution observation payload. Trust remains with the host
/// gate; this record is an observation, not an authorization or acceptance.
class ExecutionObservation {
  const ExecutionObservation({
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

  factory ExecutionObservation.create({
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
    final digest = executionObservationDigest(payload);
    return ExecutionObservation(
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
      executionObservationDigest(toJson(includeDigest: false)) == digest;

  /// Legacy observations emitted before the historical audit horizon used a
  /// 30-minute expiry. They are historical audit records, ignored by the
  /// current gate rather than permanently rejecting it.
  bool get hasLegacyShortTtl {
    final recorded = DateTime.tryParse(recordedAt)?.toUtc();
    final expiry = DateTime.tryParse(expiresAt)?.toUtc();
    if (recorded == null || expiry == null) return false;
    final span = expiry.difference(recorded);
    return span > Duration.zero && span <= const Duration(hours: 1);
  }

  /// Parses and, by default, verifies the canonical digest.
  static ExecutionObservation? fromJson(
    Object? raw, {
    bool verifyDigest = true,
  }) {
    if (raw is! Map) return null;
    final map = mapCast(raw);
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
    final observation = ExecutionObservation(
      id: id,
      kind: kind,
      taskId: taskId,
      worktreeRoot: worktree,
      worktreeVersion: version,
      baselineDigest: baseline,
      sourceId: sourceId,
      recordedAt: recordedAt,
      expiresAt: expiresAt,
      facts: mapCast(factsRaw),
      digest: digest,
    );
    if (verifyDigest && !observation.digestValid) return null;
    return observation;
  }

  /// Builds the bounded AC1 ref. Facts are clipped (recomputing the digest
  /// over the clipped payload) so the stored ref stays valid JSON and within
  /// AC1's 800-char ref limit.
  DeliveryEvidenceRef toDeliveryRef() {
    var facts = Map<String, Object?>.of(this.facts);
    Map<String, Object?> payload() => {
      ...toJson(includeDigest: false),
      'facts': facts,
    };
    String encode() {
      final base = payload();
      final digestNow = executionObservationDigest(base);
      return jsonEncode({...base, 'digest': digestNow});
    }

    var text = encode();
    const listKeys = [
      'changed',
      'transient',
      'unknown',
      'declared',
      'issues',
    ];
    for (final keep in const [2, 1, 0]) {
      if (text.length <= maxExecutionObservationRefChars) break;
      for (final key in listKeys) {
        final value = facts[key];
        if (value is List && value.length > keep) {
          facts = Map<String, Object?>.of(facts)
            ..[key] = [
              ...value.take(keep),
              '...(${value.length - keep} more)',
            ];
        }
      }
      text = encode();
    }
    if (text.length > maxExecutionObservationRefChars) {
      facts = {
        for (final key in const [
          'status',
          'complete',
          'tool',
          'agentId',
          'nestedWorktree',
          'parentWorktreeVersion',
          'parentBaselineDigest',
        ])
          if (facts.containsKey(key)) key: facts[key],
        'clipped': true,
      };
      text = encode();
    }
    return DeliveryEvidenceRef(
      id: id,
      kind: kind,
      ref: text,
      actor: DeliveryActor.system,
      recordedAt: recordedAt,
      taskId: taskId,
      note:
          'host execution observation (not a declarative evidence claim, '
          'authorization or acceptance); consume as observation/gate '
          'parameters, not a HostEvidenceProposal',
    );
  }

  /// Checks this observation against [task] (taskId, worktree, baseline,
  /// expiry and digest). Returns human-readable problems; empty means it is
  /// a current, well-formed observation for this task (still not proof of
  /// authorization or acceptance).
  List<String> validateForTask(
    DeliveryTask task, {
    DateTime? now,
    String? cwd,
    bool checkExpiry = true,
  }) {
    final problems = <String>[];
    if (!digestValid) problems.add('observation_digest_invalid');
    if (taskId != task.taskId) problems.add('observation_task_mismatch');
    if (hasLegacyShortTtl) {
      // Migrated historical observation from the old 30m contract: keep
      // digest/task integrity only, never block current acceptance.
      return problems;
    }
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
        if (!(c == wt || p.isWithin(wt, c) || c == taskRoot)) {
          problems.add('observation_cwd_outside_worktree');
        }
      } else if (!inTask) {
        // A task-level audit runs with the parent task cwd; a nested
        // worktree observation is still valid when cwd is inside the task
        // root or inside the child worktree itself.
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
      // HEAD version and child baseline; when present, the parent task
      // binding facts must match the owning task.
      if (worktreeVersion.trim().isEmpty ||
          worktreeVersion == 'unknown' ||
          worktreeVersion.startsWith('git:ref:')) {
        problems.add('observation_worktree_version_mismatch');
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
      if (parentVersion is String &&
          parentVersion.isNotEmpty &&
          parentVersion != task.worktree.version) {
        problems.add('observation_worktree_version_mismatch');
      }
      final parentBaseline = facts['parentBaselineDigest'];
      if (parentBaseline is String &&
          parentBaseline.isNotEmpty &&
          parentBaseline != expectedBaseline) {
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

Map<String, Object?> _boundedFacts(Map<String, Object?> facts) {
  final out = <String, Object?>{};
  for (final entry in facts.entries) {
    final value = entry.value;
    if (value == null) continue;
    if (value is List) {
      final list = [
        for (final item in value.take(80))
          if (item == null) null else _boundedValue(item),
      ];
      out[entry.key] = list;
      continue;
    }
    out[entry.key] = _boundedValue(value);
  }
  return out;
}

Object? _boundedValue(Object? value) {
  if (value is String) {
    return value.length <= 240 ? value : '${value.substring(0, 237)}...';
  }
  if (value is num || value is bool) return value;
  if (value is List) {
    return [for (final item in value.take(32)) _boundedValue(item)];
  }
  if (value is Map) {
    return _boundedFacts(mapCast(value));
  }
  return '$value';
}

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

Map<String, Object?> mapCast(Object? raw) {
  if (raw is Map<String, Object?>) return raw;
  if (raw is Map) {
    return {
      for (final MapEntry(:key, :value) in raw.entries) '$key': value,
    };
  }
  return const {};
}

/// Parses an observation from an AC1 ref, returning null when it is not an
/// execution observation, is corrupt, has a bad digest, or has a mismatched
/// ref/task id.
ExecutionObservation? executionObservationFromRef(DeliveryEvidenceRef ref) {
  if (!isExecutionObservationRef(ref)) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(ref.ref);
  } on Object {
    return null;
  }
  final observation = ExecutionObservation.fromJson(decoded);
  if (observation == null) return null;
  if (ref.taskId != null && ref.taskId != observation.taskId) return null;
  if (ref.id.isNotEmpty && ref.id != observation.id) return null;
  return observation;
}

/// All valid execution observations stored on [task].
List<ExecutionObservation> executionObservationsFromTask(
  DeliveryTask task, {
  bool verifyDigest = true,
}) => [
  for (final ref in executionObservationRefs(task.evidenceRefs))
    if (() {
      final obs = executionObservationFromRef(ref);
      if (obs == null) return false;
      return !verifyDigest || obs.digestValid;
    }())
      executionObservationFromRef(ref)!,
];

/// Audits all standard execution observations on [task] with the AC3
/// contract (real nested worktree path/version/baseline, parent task
/// binding facts, historical TTL, canonical digest). AC2 may delegate to
/// this instead of applying its own exact parent-only worktree checks.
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

/// Parameters AC2's HostAcceptanceGate.assess must forward to #19
/// assessment/report (the actual execution gate inputs).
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

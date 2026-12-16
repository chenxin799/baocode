import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../util/json.dart';
import 'risk_test_matrix.dart';
import 'session.dart';

/// Version of the persisted goal baseline file. A newer or unknown version is
/// not trusted: the goal fails closed instead of using the current worktree.
const goalStateVersion = 1;

/// Upper bound on one persisted goal baseline file. Larger manifests are
/// persisted as an explicitly truncated baseline (fail closed) rather than
/// written unbounded; no file contents or secrets enter the file.
const maxGoalStateFileBytes = 512 * 1024;

/// The goal state restored from disk: where the goal started and the exact
/// worktree digest manifest it started from.
class RestoredGoalState {
  const RestoredGoalState({required this.startIndex, required this.baseline});

  final int startIndex;
  final WorktreeFileSnapshot baseline;
}

/// Persists the goal's start index and original worktree digest manifest
/// beside the session conversation (`<config>/projects/<project>/`), so a
/// restart restores the real baseline instead of resetting it to the evolved
/// worktree. Writes are atomic and bounded; only relative paths and bounded
/// digests are stored.
class GoalStateStore {
  static int _tmpCounter = 0;

  static String fileFor(AgentSession session) => p.join(
    session.paths.projectDir(session.cwd),
    '${session.sessionId}.goal-state.json',
  );

  static String _sha256(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  static String _baselineDigest(List<TestFailureRecord> failures) {
    final keys = [
      for (final failure in failures)
        '${failure.command.trim()}\u0000${failure.signature}'
            '\u0000${failure.resultRef}',
    ]..sort();
    return _sha256(keys.join('\n'));
  }

  static void save({
    required AgentSession session,
    required String condition,
    required String goalRecordUuid,
    required int startIndex,
    required WorktreeFileSnapshot baseline,
    required List<TestFailureRecord> baselineFailures,
    String? taskId,
  }) {
    try {
      final chain = session.store.chain;
      final startLeafUuid = startIndex > 0 && startIndex <= chain.length
          ? asText(chain[startIndex - 1]['uuid'])
          : null;
      final payload = <String, Object?>{
        'version': goalStateVersion,
        'sessionId': session.sessionId,
        'cwd': p.normalize(p.absolute(session.cwd)),
        'goalRecordUuid': goalRecordUuid,
        'startIndex': startIndex,
        'startLeafUuid': startLeafUuid,
        'conditionDigest': _sha256(condition),
        'baselineDigest': _baselineDigest(baselineFailures),
        if (taskId != null && taskId.trim().isNotEmpty) 'taskId': taskId.trim(),
        'worktree': {
          'truncated': baseline.truncated,
          'issues': baseline.issues.take(20).toList(),
          'files': baseline.files,
        },
      };
      var text = jsonEncode(payload);
      if (utf8.encode(text).length > maxGoalStateFileBytes) {
        text = jsonEncode({
          ...payload,
          'worktree': const {
            'truncated': true,
            'issues': ['manifest_exceeds_size_limit'],
            'files': <String, String>{},
          },
        });
        if (utf8.encode(text).length > maxGoalStateFileBytes) return;
      }
      final target = File(fileFor(session));
      target.parent.createSync(recursive: true);
      final tmp = File('${target.path}.tmp.$pid.${_tmpCounter++}');
      tmp.writeAsStringSync(text, flush: true);
      try {
        tmp.renameSync(target.path);
      } on FileSystemException {
        if (target.existsSync()) target.deleteSync();
        tmp.renameSync(target.path);
      }
    } on FileSystemException {
      // Best effort; a restart without the sidecar fails closed.
    }
  }

  /// Loads and validates the baseline bound to the active goal record. Any
  /// missing, corrupt, oversized, older/unknown-version or mismatched file
  /// returns null, which callers must treat as an unavailable baseline.
  static RestoredGoalState? load({
    required AgentSession session,
    required String condition,
    required String goalRecordUuid,
    required List<Map<String, Object?>> chain,
    String? expectedTaskId,
  }) {
    try {
      final file = File(fileFor(session));
      if (!file.existsSync()) return null;
      if (file.lengthSync() > maxGoalStateFileBytes) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      if (decoded['version'] != goalStateVersion) return null;
      if (decoded['sessionId'] != session.sessionId) return null;
      if (decoded['cwd'] != p.normalize(p.absolute(session.cwd))) {
        return null;
      }
      if (decoded['goalRecordUuid'] != goalRecordUuid) return null;
      final storedTaskId = asText(decoded['taskId']);
      final expected = expectedTaskId?.trim();
      if (expected != null &&
          expected.isNotEmpty &&
          storedTaskId != null &&
          storedTaskId.isNotEmpty &&
          storedTaskId != expected) {
        return null;
      }
      if (decoded['conditionDigest'] != _sha256(condition)) return null;
      final startIndex = decoded['startIndex'];
      if (startIndex is! int || startIndex < 0 || startIndex > chain.length) {
        return null;
      }
      final actualLeaf = startIndex == 0
          ? null
          : asText(chain[startIndex - 1]['uuid']);
      if (decoded['startLeafUuid'] != actualLeaf) return null;
      final failures = extractBaselineFailures(chain, beforeIndex: startIndex);
      if (decoded['baselineDigest'] != _baselineDigest(failures)) return null;
      final worktree = decoded['worktree'];
      if (worktree is! Map) return null;
      final rawFiles = worktree['files'];
      if (rawFiles is! Map) return null;
      final files = <String, String>{};
      for (final entry in rawFiles.entries) {
        if (entry.key is! String || entry.value is! String) return null;
        files[entry.key as String] = entry.value as String;
      }
      final issues = <String>[];
      final rawIssues = worktree['issues'];
      if (rawIssues is List) {
        for (final issue in rawIssues) {
          if (issue is String) issues.add(issue);
        }
      }
      final truncated = worktree['truncated'] == true;
      return RestoredGoalState(
        startIndex: startIndex,
        baseline: WorktreeFileSnapshot(
          files,
          truncated: truncated || issues.isNotEmpty,
          issues: issues,
        ),
      );
    } on Object {
      // Corrupt JSON, unreadable file or unexpected types: fail closed.
      return null;
    }
  }

  static void clear(AgentSession session) {
    try {
      final file = File(fileFor(session));
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Ignored; the stale file cannot match a future goal record.
    }
  }
}

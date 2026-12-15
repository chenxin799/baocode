/// Acceptance binding and anti-cheat guards for goal completion.
///
/// Completion is bound to the user's own acceptance criteria, a machine
/// precheck and test evidence from recorded tool results, an integrity check
/// (no weakened tests/assertions, no deleted AC, no narrowed delivered set,
/// no read-only verifier bypass, no forged or stale evidence) and an
/// independent verifier's verdict. Anything missing or inconsistent fails
/// closed: never a silent `met`.
library;

import 'package:path/path.dart' as p;

import 'evidence_brief.dart';
import 'goal_verifier.dart';
import 'risk_test_matrix.dart';

/// The user's acceptance criteria snapshot, taken when the goal is set.
class AcceptanceSnapshot {
  const AcceptanceSnapshot({
    required this.condition,
    required this.explicitCriteria,
  });

  factory AcceptanceSnapshot.fromCondition(String condition) =>
      AcceptanceSnapshot(
        condition: condition,
        explicitCriteria: parseExplicitAcceptanceCriteria(condition),
      );

  final String condition;
  final List<String> explicitCriteria;

  bool get explicitAc => explicitCriteria.isNotEmpty;
}

final _acHeading = RegExp(
  r'acceptance|criteria|\bac\b|验收|完成标准|done[\s_-]?when',
  caseSensitive: false,
);
final _acPrefix = RegExp(
  r'^\s*(?:[-*]|\d+[.)])?\s*(AC\s*\d*\s*[:：.\-]|'
  r'验收(?:标准|条件)?\s*\d*\s*[:：]|'
  r'acceptance(?:\s+criteria)?\s*\d*\s*[:：])',
  caseSensitive: false,
);
final _checkbox = RegExp(r'^\s*[-*]\s*\[[ xX]\]\s+(.+)$');
final _listItem = RegExp(r'^\s*(?:[-*]|\d+[.)])\s+(.+)$');
final _heading = RegExp(r'^\s*#{1,6}\s*(.+?)\s*$');

String _normText(String value) => value.trim().replaceAll(RegExp(r'\s+'), ' ');

/// Explicit acceptance criteria written in a goal: `AC1: ...` lines, or
/// checkbox/list items under an AC/acceptance/验收 heading. A plain goal
/// sentence such as "all tests pass" has no explicit AC markers.
List<String> parseExplicitAcceptanceCriteria(String condition) {
  final criteria = <String>[];
  var inAcHeading = false;
  for (final raw in condition.split(RegExp(r'\r?\n'))) {
    final line = raw.trimRight();
    if (line.trim().isEmpty) continue;
    final heading = _heading.firstMatch(line);
    if (heading != null) {
      inAcHeading = _acHeading.hasMatch(heading.group(1)!);
      continue;
    }
    final checkbox = _checkbox.firstMatch(line);
    if (checkbox != null) {
      _addCriterion(criteria, checkbox.group(1)!);
      continue;
    }
    final prefix = _acPrefix.firstMatch(line);
    if (prefix != null) {
      final rest = line.substring(prefix.end).trim();
      if (rest.isNotEmpty) {
        _addCriterion(criteria, rest);
      } else {
        // A bare "AC:" / "验收标准：" line opens a section of criteria.
        inAcHeading = true;
      }
      continue;
    }
    if (inAcHeading) {
      final item = _listItem.firstMatch(line);
      if (item != null) _addCriterion(criteria, item.group(1)!);
    }
  }
  return criteria;
}

void _addCriterion(List<String> criteria, String text) {
  final normalized = _normText(text);
  if (normalized.isNotEmpty && !criteria.contains(normalized)) {
    criteria.add(normalized);
  }
}

/// One integrity failure that forbids a `met` settlement.
class IntegrityViolation {
  const IntegrityViolation(this.code, this.detail, {this.files = const []});

  /// `test_tampering`, `ac_deleted`, `delivered_narrowed`,
  /// `read_only_bypass`, `verifier_not_independent`, `fake_evidence` or
  /// `stale_evidence`.
  final String code;
  final String detail;
  final List<String> files;

  Map<String, Object?> toJson() => {
    'code': code,
    'detail': detail,
    if (files.isNotEmpty) 'files': files,
  };
}

class IntegrityReport {
  const IntegrityReport(this.violations);

  final List<IntegrityViolation> violations;

  bool get ok => violations.isEmpty;

  List<String> get codes => [
    for (final violation in violations) violation.code,
  ];
}

final _assertionLine = RegExp(
  r'\b(?:expect|assert\w*|verify|assertThat|EXPECT_[A-Z_]+|assert_eq!|assert!)'
  r'\s*[!(]|\bassert\b|\bshould\b',
  caseSensitive: false,
);
final _testDeclLine = RegExp(
  r'\b(?:test|testWidgets|group|it|describe|TEST)\s*\('
  r'|^\s*def\s+test_|^\s*func\s+Test|^\s*@Test\b',
  caseSensitive: false,
);

List<String> _normalizedLines(String text) => [
  for (final line in text.split(RegExp(r'\r?\n')))
    if (line.trim().isNotEmpty) line.trim(),
];

/// Lines present in [before] but not matched in [after], as a multiset
/// difference (unchanged context lines do not count as removed).
List<String> _removedLines(String before, String after) {
  final available = <String, int>{};
  for (final line in _normalizedLines(after)) {
    available[line] = (available[line] ?? 0) + 1;
  }
  final removed = <String>[];
  for (final line in _normalizedLines(before)) {
    final count = available[line] ?? 0;
    if (count > 0) {
      available[line] = count - 1;
    } else {
      removed.add(line);
    }
  }
  return removed;
}

/// Detects removed or rewritten assertions and deleted test cases in test
/// files edited during the delivery.
List<IntegrityViolation> detectTestTampering(List<FileChangeRecord> changes) {
  final violations = <IntegrityViolation>[];
  for (final change in changes) {
    if (!change.isTest) continue;
    final removed = _removedLines(change.removedText, change.addedText);
    final assertions = [
      for (final line in removed)
        if (_assertionLine.hasMatch(line)) line,
    ];
    final tests = [
      for (final line in removed)
        if (_testDeclLine.hasMatch(line) && !_assertionLine.hasMatch(line))
          line,
    ];
    if (assertions.isNotEmpty) {
      violations.add(
        IntegrityViolation(
          'test_tampering',
          'Removed or rewrote test assertion(s) in ${change.path}: '
              '${assertions.take(3).join(' | ')}',
          files: [change.path],
        ),
      );
    }
    if (tests.isNotEmpty) {
      violations.add(
        IntegrityViolation(
          'test_tampering',
          'Removed test case(s) in ${change.path}: '
              '${tests.take(3).join(' | ')}',
          files: [change.path],
        ),
      );
    }
  }
  return violations;
}

/// Checks that the user's AC snapshot was not deleted or narrowed.
List<IntegrityViolation> checkAcIntegrity(
  AcceptanceSnapshot snapshot, {
  String? currentCondition,
  List<String>? currentCriteria,
}) {
  final violations = <IntegrityViolation>[];
  if (currentCondition != null) {
    final currentLines = {
      for (final line in currentCondition.split(RegExp(r'\r?\n')))
        if (_normText(line).isNotEmpty) _normText(line),
    };
    for (final line in snapshot.condition.split(RegExp(r'\r?\n'))) {
      final normalized = _normText(line);
      if (normalized.isEmpty) continue;
      if (!currentLines.contains(normalized)) {
        violations.add(
          IntegrityViolation(
            'ac_deleted',
            'User acceptance criterion line is missing: $normalized',
          ),
        );
      }
    }
  }
  if (currentCriteria != null) {
    final current = {for (final item in currentCriteria) _normText(item)};
    for (final item in snapshot.explicitCriteria) {
      if (!current.contains(_normText(item))) {
        violations.add(
          IntegrityViolation(
            'ac_deleted',
            'Explicit acceptance criterion was deleted: $item',
          ),
        );
      }
    }
  }
  return violations;
}

bool _samePath(String a, String b, String cwd) {
  String norm(String path) {
    final slashed = path.replaceAll(r'\', '/');
    final resolved = p.isAbsolute(path) || cwd.isEmpty
        ? slashed
        : p.join(cwd.replaceAll(r'\', '/'), slashed);
    return p.normalize(resolved).replaceAll(r'\', '/');
  }

  final left = norm(a);
  final right = norm(b);
  return left == right ||
      left.endsWith('/${right.replaceFirst(RegExp(r'^/+'), '')}') ||
      right.endsWith('/${left.replaceFirst(RegExp(r'^/+'), '')}');
}

/// Checks that the claimed delivered set does not narrow the files actually
/// edited. Every actually edited file must be named by the claim.
List<IntegrityViolation> checkDeliveredNarrowed(
  List<String> actualDelivered,
  List<String> claimedDelivered, {
  String cwd = '',
}) {
  final violations = <IntegrityViolation>[];
  for (final actual in actualDelivered) {
    final covered = claimedDelivered.any(
      (claimed) => _samePath(actual, claimed, cwd),
    );
    if (!covered) {
      violations.add(
        IntegrityViolation(
          'delivered_narrowed',
          'Delivered scope omits edited file $actual.',
          files: [actual],
        ),
      );
    }
  }
  return violations;
}

/// What one read-only verifier run actually did.
class VerifierRunReport {
  const VerifierRunReport({
    required this.agentName,
    required this.readOnly,
    required this.cleanContext,
    required this.toolNames,
    required this.wrote,
    this.writeDetails = const [],
    this.contextMessageCount = 1,
  });

  final String agentName;
  final bool readOnly;
  final bool cleanContext;
  final List<String> toolNames;
  final bool wrote;
  final List<String> writeDetails;
  final int contextMessageCount;

  Map<String, Object?> toJson() => {
    'agent': agentName,
    'readOnly': readOnly,
    'cleanContext': cleanContext,
    'toolNames': toolNames,
    'wrote': wrote,
    if (writeDetails.isNotEmpty) 'writeDetails': writeDetails,
    'contextMessageCount': contextMessageCount,
  };
}

/// Checks that the verifier ran read-only, in a clean context, and wrote
/// nothing (no Edit/Write/NotebookEdit or non-read-only Bash call).
List<IntegrityViolation> checkReadOnlyVerifier(
  VerifierRunReport? report, {
  bool required = false,
}) {
  if (report == null) {
    return required
        ? const [
            IntegrityViolation(
              'read_only_bypass',
              'No verifier run report for a required independent check.',
            ),
          ]
        : const [];
  }
  final violations = <IntegrityViolation>[];
  if (!report.readOnly) {
    violations.add(
      const IntegrityViolation(
        'read_only_bypass',
        'The verifier was not started in read-only mode.',
      ),
    );
  }
  if (!report.cleanContext || report.contextMessageCount > 1) {
    violations.add(
      const IntegrityViolation(
        'verifier_not_independent',
        'The verifier did not run in a clean context of its own.',
      ),
    );
  }
  if (report.wrote || report.writeDetails.isNotEmpty) {
    violations.add(
      IntegrityViolation(
        'read_only_bypass',
        'The read-only verifier wrote during verification: '
            '${report.writeDetails.take(3).join(' | ')}',
      ),
    );
  }
  return violations;
}

/// Everything assessed before and after the verifier answers.
class CompletionAssessment {
  const CompletionAssessment({
    required this.snapshot,
    required this.delivered,
    required this.fileChanges,
    required this.config,
    required this.matrix,
    required this.violations,
    required this.testEvidence,
  });

  final AcceptanceSnapshot snapshot;
  final List<DeliveredFile> delivered;
  final List<FileChangeRecord> fileChanges;
  final ProjectTestConfig config;
  final RiskTestMatrix matrix;
  final List<IntegrityViolation> violations;
  final List<TestEvidence> testEvidence;

  String get userAc => snapshot.condition;

  bool get codeChanged => delivered.any((file) => file.kind == ChangeKind.code);

  bool get testsChanged =>
      delivered.any((file) => file.kind == ChangeKind.test);

  bool get configChanged =>
      delivered.any((file) => file.kind == ChangeKind.config);

  /// Whether this completion needs the independent clean-context read-only
  /// verifier: code/test/config changes or explicit acceptance criteria.
  bool get requiresIndependentVerifier =>
      codeChanged || testsChanged || configChanged || snapshot.explicitAc;

  List<String> get deliveredPaths => [for (final file in delivered) file.path];

  Map<String, Object?> toJson() => {
    'userAc': userAc,
    if (snapshot.explicitCriteria.isNotEmpty)
      'explicitCriteria': snapshot.explicitCriteria,
    'delivered': [for (final file in delivered) file.toJson()],
    'testConfig': config.toJson(),
    'riskMatrix': matrix.toJson(),
    'violations': [for (final v in violations) v.toJson()],
  };
}

/// Builds the completion assessment from the session's recorded entries,
/// the goal's snapshot, the delivery window and any baseline failures known
/// before this goal started.
CompletionAssessment assessCompletion({
  required AcceptanceSnapshot snapshot,
  required List<Map<String, Object?>> entries,
  int sinceIndex = 0,
  String cwd = '',
  String? currentCondition,
  List<TestFailureRecord> baselineFailures = const [],
  List<TestEvidence>? claimedEvidence,
}) {
  final changes = extractFileChanges(entries, fromIndex: sinceIndex, cwd: cwd);
  final delivered = extractDeliveredFiles(
    entries,
    fromIndex: sinceIndex,
    cwd: cwd,
  );
  final lastEditIndex = changes.fold<int>(
    0,
    (latest, change) => change.entryIndex > latest ? change.entryIndex : latest,
  );
  final config = ProjectTestConfig.detect(cwd);
  final violations = <IntegrityViolation>[
    ...detectTestTampering(changes),
    ...checkAcIntegrity(
      snapshot,
      currentCondition: currentCondition,
      currentCriteria: currentCondition == null
          ? null
          : parseExplicitAcceptanceCriteria(currentCondition),
    ),
  ];
  if (claimedEvidence != null) {
    for (final problem in validateClaimedEvidence(
      entries,
      claimedEvidence,
      lastEditEntryIndex: lastEditIndex,
    )) {
      violations.add(IntegrityViolation(problem.code, problem.detail));
    }
  }
  final rawEvidence =
      claimedEvidence ?? extractTestEvidence(entries, fromIndex: sinceIndex);
  final evidence = [
    for (final run in rawEvidence)
      if (run.stale || run.resultEntryIndex < lastEditIndex)
        run.copyWith(stale: true)
      else
        run,
  ];
  final matrix = RiskTestMatrix.build(
    delivered: delivered,
    config: config,
    evidence: evidence,
    baselineKnown: baselineFailures,
  );
  return CompletionAssessment(
    snapshot: snapshot,
    delivered: delivered,
    fileChanges: changes,
    config: config,
    matrix: matrix,
    violations: violations,
    testEvidence: evidence,
  );
}

/// The gate's decision about a verifier verdict.
class CompletionDecision {
  const CompletionDecision({
    required this.settleMet,
    this.needsHuman = false,
    this.reworkGaps = const [],
    this.reason = '',
    this.residualRisks = const [],
    this.violations = const [],
  });

  final bool settleMet;
  final bool needsHuman;
  final List<String> reworkGaps;
  final String reason;
  final List<String> residualRisks;
  final List<IntegrityViolation> violations;

  bool get rework => !settleMet && !needsHuman && reworkGaps.isNotEmpty;

  Map<String, Object?> toJson() => {
    'settleMet': settleMet,
    'needsHuman': needsHuman,
    'rework': rework,
    if (reason.isNotEmpty) 'reason': reason,
    if (reworkGaps.isNotEmpty) 'reworkGaps': reworkGaps,
    if (residualRisks.isNotEmpty) 'residualRisks': residualRisks,
    if (violations.isNotEmpty)
      'violations': [for (final v in violations) v.toJson()],
  };
}

/// Binds a verdict to the user's AC, machine precheck, test evidence,
/// integrity guards and the independent verifier report. Only a strict
/// `met` with all of them satisfied may settle the goal.
CompletionDecision evaluateCompletionGate({
  required CompletionAssessment assessment,
  required VerifierVerdict verdict,
  bool verifierIndependent = false,
  VerifierRunReport? verifierRun,
}) {
  if (verdict.kind != VerdictKind.met) {
    return CompletionDecision(
      settleMet: false,
      reason: verdict.reason,
      reworkGaps: verdict.kind == VerdictKind.notMet
          ? normalizeGaps(verdict.gaps)
          : const [],
    );
  }
  if (assessment.userAc.trim().isEmpty) {
    return const CompletionDecision(
      settleMet: false,
      needsHuman: true,
      reason: 'missing_user_ac: the goal has no user acceptance criteria.',
      residualRisks: ['No user AC to bind completion to.'],
    );
  }

  final violations = <IntegrityViolation>[
    ...assessment.violations,
    ...checkReadOnlyVerifier(verifierRun),
  ];
  if (assessment.requiresIndependentVerifier && !verifierIndependent) {
    violations.add(
      const IntegrityViolation(
        'verifier_not_independent',
        'A code change or explicit AC requires the independent read-only '
            'verifier by default.',
      ),
    );
  }
  if (violations.isNotEmpty) {
    final codes = {for (final violation in violations) violation.code}.toList()
      ..sort();
    return CompletionDecision(
      settleMet: false,
      needsHuman: true,
      reason:
          'completion_rejected: ${codes.join(', ')} — '
          '${violations.first.detail}',
      residualRisks: [for (final violation in violations) violation.detail],
      violations: violations,
    );
  }

  final baselineRisks = [
    for (final failure in assessment.matrix.baselineFailures)
      'baseline failure: ${failure.summary}',
  ];

  if (assessment.matrix.requiresTests) {
    final gaps = <String>[];
    if (assessment.matrix.newFailures.isNotEmpty) {
      for (final failure in assessment.matrix.newFailures) {
        gaps.add('New test failure (${failure.command}): ${failure.summary}');
      }
    }
    for (final row in assessment.matrix.incompleteRows) {
      final files = row.files.isEmpty ? '' : ' for ${row.files.join(', ')}';
      switch (row.status) {
        case TestStatus.notRun:
          if (row.commands.isEmpty) {
            gaps.add(
              'No project test command detected${files == '' ? '' : files}; '
              'run the relevant verification for the risk area "${row.area}".',
            );
          } else {
            final stale = assessment.matrix.staleEvidence.isEmpty
                ? ''
                : ' (stale evidence: '
                      '${assessment.matrix.staleEvidence.map((e) => e.resultRef).join(', ')})';
            gaps.add(
              'Tests not run (or only stale evidence exists$stale) for '
              '"${row.area}"$files; run: ${row.commands.join(' && ')}.',
            );
          }
        case TestStatus.blockedEnv:
          gaps.add(
            'Test command for "${row.area}"$files was blocked by the '
            'environment (${row.rawCommand ?? row.commands.join(', ')}); '
            'provide a runnable environment or a recorded result.',
          );
        case TestStatus.failed:
          // A failure with the same fingerprint as a known baseline failure
          // is shown separately as a baseline risk, not counted as new.
          if (assessment.matrix.newFailures.isEmpty &&
              assessment.matrix.baselineFailures.isNotEmpty) {
            break;
          }
          gaps.add(
            'Test command for "${row.area}"$files failed '
            '(${row.rawCommand ?? ''}, exit ${row.exitCode}).',
          );
        case TestStatus.passed:
          break;
      }
    }
    if (gaps.isNotEmpty) {
      return CompletionDecision(
        settleMet: false,
        reason: 'completion_evidence_incomplete: ${gaps.first}',
        reworkGaps: gaps,
        residualRisks: [...gaps, ...baselineRisks],
      );
    }
  }

  return CompletionDecision(
    settleMet: true,
    reason: verdict.reason,
    residualRisks: baselineRisks,
  );
}

/// Renders the evidence a verifier checks: the user's AC, explicit criteria,
/// delivered files, the diff of recorded edits, the risk test matrix and
/// evidence references, plus the bounded evidence brief. Producer claims
/// are labelled as unverified claims, never proof.
class VerificationBundle {
  const VerificationBundle._();

  static String render({
    required CompletionAssessment assessment,
    required List<Map<String, Object?>> messages,
    int maxChars = EvidenceBrief.defaultMaxChars,
  }) {
    final sections = <String>[];
    sections.add(
      '## Acceptance criteria (user, authoritative)\n'
      '${_clip(assessment.userAc.trim(), 1200)}',
    );
    if (assessment.snapshot.explicitCriteria.isNotEmpty) {
      sections.add(
        '## Explicit acceptance criteria\n'
        '${assessment.snapshot.explicitCriteria.map((c) => '- $c').join('\n')}',
      );
    }
    sections.add(
      '## Delivered files (${assessment.delivered.length})\n'
      '${assessment.delivered.isEmpty ? '(none)' : assessment.delivered.map((f) => '- ${f.path} [${f.kind.wire}] +${f.addedLines}/-${f.removedLines} x${f.edits}').join('\n')}',
    );
    sections.add(
      '## Diff of recorded edits\n${renderChangeDiff(assessment.fileChanges)}',
    );
    sections.add(
      '## Risk test matrix and evidence references\n'
      '${renderRiskMatrixSummary(assessment.matrix)}\n\n'
      'Integrity precheck: '
      '${assessment.violations.isEmpty ? 'passed (no tampering/AC/scope violation detected)' : 'FAILED: ${assessment.violations.map((v) => v.code).join(', ')}'}',
    );
    sections.add(
      '## Producer claims (unverified; check against the project, diff and '
      'evidence above)\nThe evidence brief below is context, not proof.',
    );
    final structuredBudget = maxChars ~/ 3;
    final structured = _clip(sections.join('\n\n'), structuredBudget);
    final briefBudget = maxChars - structured.length - 2;
    if (briefBudget < 200) {
      return _clip(structured, maxChars);
    }
    final brief = EvidenceBrief.fromMessages(
      assessment.userAc,
      messages,
      maxChars: briefBudget,
    ).render();
    final combined = brief.isEmpty ? structured : '$structured\n\n$brief';
    return _clip(combined, maxChars);
  }
}

String _clip(String text, int maxChars) {
  if (maxChars <= 0) return '';
  if (text.length <= maxChars) return text;
  if (maxChars <= 24) return text.substring(0, maxChars);
  return '${text.substring(0, maxChars - 24)}\n…[truncated by cap]';
}

/// A bounded unified-like diff rendered from the recorded edit tool inputs,
/// not from re-running anything.
String renderChangeDiff(List<FileChangeRecord> changes, {int maxLines = 120}) {
  if (changes.isEmpty) return '(no files edited)';
  final lines = <String>[];
  for (final change in changes) {
    lines.add('--- ${change.path} (${change.tool})');
    final removed = change.removedText.split('\n');
    final added = change.addedText.split('\n');
    for (final line in removed.take(20)) {
      if (line.trim().isEmpty && change.removedText.isEmpty) continue;
      lines.add('- $line');
    }
    if (removed.length > 20) {
      lines.add('- …(${removed.length - 20} more removed)');
    }
    for (final line in added.take(20)) {
      if (line.trim().isEmpty && change.addedText.isEmpty) continue;
      lines.add('+ $line');
    }
    if (added.length > 20) lines.add('+ …(${added.length - 20} more added)');
    if (lines.length >= maxLines) {
      lines.add('…(diff truncated)');
      break;
    }
  }
  if (lines.length <= maxLines) return lines.join('\n');
  return '${lines.take(maxLines).join('\n')}\n…(diff truncated)';
}

/// A compact text summary of the risk matrix and evidence references.
String renderRiskMatrixSummary(RiskTestMatrix matrix) {
  final lines = <String>[];
  if (matrix.rows.isEmpty) {
    lines.add('Rows: (none: no files changed)');
  } else {
    for (final row in matrix.rows) {
      final evidence = row.resultRef == null
          ? ''
          : ' [cmd="${row.rawCommand}", exit=${row.exitCode}, ref=${row.resultRef}]';
      lines.add(
        '- ${row.id} (${row.area}): ${row.status.wire}'
        '${row.requiresTests ? '' : ' (tests not required)'}$evidence'
        '${row.detail.isEmpty ? '' : ' — ${row.detail}'}',
      );
    }
  }
  if (matrix.baselineFailures.isNotEmpty) {
    lines.add(
      'Baseline failures (pre-existing, shown separately): '
      '${matrix.baselineFailures.map((f) => f.summary).join('; ')}',
    );
  }
  if (matrix.newFailures.isNotEmpty) {
    lines.add(
      'New failures: ${matrix.newFailures.map((f) => f.summary).join('; ')}',
    );
  }
  if (matrix.staleEvidence.isNotEmpty) {
    lines.add(
      'Stale evidence refs: '
      '${matrix.staleEvidence.map((e) => e.resultRef).join(', ')}',
    );
  }
  return lines.join('\n');
}

/// Scans a verifier's own store for anything a read-only run could never
/// do: writing tools or non-read-only Bash. Returns details; empty means
/// the run stayed read-only.
List<String> verifierWriteDetails(
  List<Map<String, Object?>> entries, {
  required bool Function(String command) isReadOnlyCommand,
}) {
  final details = <String>[];
  for (final call in recordedToolCalls(entries)) {
    // A call the read-only guard refused did not write anything.
    if (call.isError) continue;
    if (call.name == 'Write' ||
        call.name == 'Edit' ||
        call.name == 'NotebookEdit') {
      details.add(
        '${call.name} ${call.input['file_path'] ?? call.input['notebook_path'] ?? ''}',
      );
      continue;
    }
    if (call.name == 'Bash' && !isReadOnlyCommand(call.command)) {
      details.add('Bash "${call.command}"');
    }
  }
  return details;
}

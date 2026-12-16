/// Acceptance binding and anti-cheat guards for goal completion.
///
/// Completion is bound to the user's own acceptance criteria, a machine
/// precheck and test evidence from recorded tool results, an integrity check
/// (no weakened tests/assertions, no deleted AC, no narrowed delivered set,
/// no read-only verifier bypass, no forged or stale evidence) and an
/// independent verifier's verdict. Anything missing or inconsistent fails
/// closed: never a silent `met`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../util/json.dart';
import 'delivery_ledger.dart';
import 'done_checks.dart';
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
  const IntegrityViolation(
    this.code,
    this.detail, {
    this.files = const [],
    this.rewritable = false,
  });

  /// `test_tampering`, `ac_deleted`, `delivered_narrowed`,
  /// `read_only_bypass`, `verifier_not_independent`, `fake_evidence`,
  /// `stale_evidence` or `delivery_evidence_invalid`.
  final String code;
  final String detail;
  final List<String> files;

  /// Whether this is a test assertion rewrite that can be resolved through
  /// a recorded, auditable `testChangeJustification` (still subject to
  /// tests passing and an independent verifier). Deleted test cases are
  /// never rewritable.
  final bool rewritable;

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
          rewritable: true,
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

  static VerifierRunReport? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, Object?>();
    final agent = asText(map['agent']);
    final readOnly = map['readOnly'];
    final cleanContext = map['cleanContext'];
    final wrote = map['wrote'];
    final count = asInt(map['contextMessageCount']);
    if (agent == null ||
        readOnly is! bool ||
        cleanContext is! bool ||
        wrote is! bool ||
        count == null) {
      return null;
    }
    return VerifierRunReport(
      agentName: agent,
      readOnly: readOnly,
      cleanContext: cleanContext,
      toolNames: [
        for (final tool in asList(map['toolNames']))
          if (tool is String) tool,
      ],
      wrote: wrote,
      writeDetails: [
        for (final detail in asList(map['writeDetails']))
          if (detail is String) detail,
      ],
      contextMessageCount: count,
    );
  }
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

const _genericTestJustifications = {
  'update test',
  'updated test',
  'fix test',
  'fixed test',
  'change test',
  'changed test',
  'adjust test',
  'test update',
  'fix assertion',
  'update assertion',
  'changed assertion',
  '更新测试',
  '修改测试',
  '修复测试',
  '调整测试',
  '更新断言',
  '修改断言',
};

/// Whether [text] is a concrete, auditable rationale for rewriting a test
/// assertion (not an empty or generic waiver). The verifier sees the same
/// text beside the diff; tests must still pass and the independent
/// verifier must still return met.
bool validTestChangeJustification(String text) {
  final cleaned = text.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (cleaned.length < 12) return false;
  if (_genericTestJustifications.contains(cleaned.toLowerCase())) return false;
  return RegExp(r'[A-Za-z\u4e00-\u9fff]').hasMatch(cleaned);
}

int _assertionLineCount(String text) {
  var count = 0;
  for (final line in _normalizedLines(text)) {
    if (_assertionLine.hasMatch(line)) count++;
  }
  return count;
}

/// The DeliveryLedger (AC4) ticket summary bound into completion: evidence
/// pack, exemptions, recorded verifications, decisions and risks, with
/// integrity checks that stale or fabricated ledger evidence cannot be
/// trusted as proof.
class DeliveryTicketSnapshot {
  const DeliveryTicketSnapshot({
    required this.active,
    required this.ticketId,
    this.taskId,
    this.evidenceId,
    required this.hasValidEvidence,
    required this.invalidated,
    this.invalidatedReason,
    required this.degraded,
    required this.issues,
    required this.changedFiles,
    required this.exemptions,
    required this.decisions,
    required this.verifications,
    required this.risks,
    required this.unresolvedRisks,
    required this.exemptionSummaries,
    this.evidence,
    required this.violations,
  });

  factory DeliveryTicketSnapshot.fromLedger({
    required DeliveryLedger ledger,
    required List<Map<String, Object?>> entries,
    required List<DeliveredFile> delivered,
    required int lastEditIndex,
    String? expectedTaskId,
  }) {
    final violations = <IntegrityViolation>[];
    if (expectedTaskId != null &&
        expectedTaskId.isNotEmpty &&
        ledger.taskId != null &&
        ledger.taskId!.isNotEmpty &&
        ledger.taskId != expectedTaskId) {
      violations.add(
        IntegrityViolation(
          'delivery_task_mismatch',
          'The delivery ticket is bound to task ${ledger.taskId}, not '
              '$expectedTaskId.',
        ),
      );
    }
    for (final event in [...ledger.exemptions, ...ledger.verifications,
        ...ledger.changes, ...ledger.decisions, ...ledger.risks]) {
      final eventTask = asText(event['taskId']);
      if (expectedTaskId != null &&
          expectedTaskId.isNotEmpty &&
          eventTask != null &&
          eventTask.isNotEmpty &&
          eventTask != expectedTaskId) {
        violations.add(
          IntegrityViolation(
            'delivery_task_mismatch',
            'The delivery ticket event is bound to task $eventTask, not '
                '$expectedTaskId.',
          ),
        );
        break;
      }
    }
    final exemptions = ledger.exemptions;
    final exemptionById = {
      for (final event in exemptions) asText(event['id']) ?? '': event,
    };
    for (final event in exemptions) {
      final kind = asText(event['kind']);
      final reason = asText(event['reason'])?.trim() ?? '';
      final toolUseId = asText(event['toolUseId'] ?? event['tool_use_id']);
      final path = asText(event['path'])?.trim() ?? '';
      if ((kind != 'trivial' && kind != 'userAuthorizedMechanical') ||
          reason.length < 6 ||
          toolUseId == null ||
          toolUseId.isEmpty ||
          path.isEmpty) {
        violations.add(
          const IntegrityViolation(
            'delivery_evidence_invalid',
            'The delivery ticket contains an incomplete or malformed '
                'exemption; exemptions must name kind, reason, toolUseId '
                'and path.',
          ),
        );
      }
    }

    final changes = ledger.changes;
    var uncoveredChange = false;
    var unknownExemption = false;
    for (final change in changes) {
      final exemptionId = asText(change['exemptionId']);
      if (exemptionId != null) {
        if (!exemptionById.containsKey(exemptionId)) unknownExemption = true;
      } else if (!ledger.hasValidEvidence) {
        uncoveredChange = true;
      }
    }
    if (unknownExemption) {
      violations.add(
        const IntegrityViolation(
          'delivery_evidence_invalid',
          'A ticket change cites an exemption that is not in the ticket.',
        ),
      );
    }
    final missingEvidence =
        uncoveredChange ||
        (ledger.invalidated && delivered.isNotEmpty && !ledger.hasValidEvidence) ||
        (delivered.isNotEmpty &&
            ledger.hasValidEvidence == false &&
            changes.isEmpty &&
            (ledger.events.isNotEmpty ||
                ledger.invalidated ||
                ledger.degraded));
    if (missingEvidence) {
      final why = [
        if (ledger.invalidatedReason != null) ledger.invalidatedReason!,
        ...ledger.issues,
      ].join('; ');
      violations.add(
        IntegrityViolation(
          'delivery_evidence_invalid',
          'The delivery ticket has no valid evidence pack for the current '
              'worktree/task covering the recorded changes'
              '${why.isEmpty ? '' : ' ($why)'}',
        ),
      );
    }

    final callsById = {
      for (final call in recordedToolCalls(entries)) call.id: call,
    };
    for (final verification in ledger.verifications) {
      final ref = asText(verification['resultRef']);
      final command = asText(verification['command'])?.trim() ?? '';
      final exitCode = asInt(verification['exitCode']);
      final baseline = asBool(verification['baseline']) == true;
      if (ref == null || ref.isEmpty) {
        violations.add(
          const IntegrityViolation(
            'fake_evidence',
            'A ledger verification has no resultRef.',
          ),
        );
        continue;
      }
      final call = callsById[ref];
      if (call == null || call.name != 'Bash') {
        violations.add(
          IntegrityViolation(
            'fake_evidence',
            'A ledger verification cites $ref, which is not a recorded Bash '
                'result.',
          ),
        );
        continue;
      }
      if (call.command.trim() != command || call.exitCode != exitCode) {
        violations.add(
          IntegrityViolation(
            'fake_evidence',
            'A ledger verification for $ref does not match the recorded '
                'Bash command/exit code.',
          ),
        );
        continue;
      }
      if (!baseline && call.resultEntryIndex < lastEditIndex) {
        violations.add(
          IntegrityViolation(
            'stale_evidence',
            'The ledger verification $ref was recorded before the last '
                'edit.',
          ),
        );
      }
    }

    final unresolvedRisks = <String>[];
    for (final risk in ledger.risks) {
      if (asBool(risk['unresolved']) == false) continue;
      final text = asText(risk['text'])?.trim();
      if (text != null && text.isNotEmpty) unresolvedRisks.add(text);
    }

    final pack = ledger.evidencePack;
    final evidence = pack?.toJson();
    final active =
        ledger.events.isNotEmpty ||
        ledger.invalidated ||
        ledger.degraded ||
        ledger.invalidatedReason != null ||
        File(ledger.file).existsSync();
    return DeliveryTicketSnapshot(
      active: active,
      ticketId: ledger.ticketId,
      taskId: ledger.taskId,
      evidenceId: pack?.id,
      hasValidEvidence: ledger.hasValidEvidence,
      invalidated: ledger.invalidated,
      invalidatedReason: ledger.invalidatedReason,
      degraded: ledger.degraded,
      issues: [...ledger.issues],
      changedFiles: ledger.changedFiles,
      exemptions: exemptions,
      decisions: ledger.decisions,
      verifications: ledger.verifications,
      risks: ledger.risks,
      unresolvedRisks: unresolvedRisks,
      exemptionSummaries: [
        for (final event in exemptions)
          '${event['kind']}: ${event['path']} (${event['reason']})',
      ],
      evidence: evidence,
      violations: active ? violations : const [],
    );
  }

  final bool active;
  final String ticketId;
  final String? taskId;
  final String? evidenceId;
  final bool hasValidEvidence;
  final bool invalidated;
  final String? invalidatedReason;
  final bool degraded;
  final List<String> issues;
  final List<String> changedFiles;
  final List<Map<String, Object?>> exemptions;
  final List<Map<String, Object?>> decisions;
  final List<Map<String, Object?>> verifications;
  final List<Map<String, Object?>> risks;
  final List<String> unresolvedRisks;
  final List<String> exemptionSummaries;
  final Map<String, Object?>? evidence;
  final List<IntegrityViolation> violations;

  Map<String, Object?> toJson() => {
    'active': active,
    'ticketId': ticketId,
    if (taskId != null) 'taskId': taskId,
    if (evidenceId != null) 'evidenceId': evidenceId,
    'hasValidEvidence': hasValidEvidence,
    'invalidated': invalidated,
    if (invalidatedReason != null) 'invalidatedReason': invalidatedReason,
    'degraded': degraded,
    if (issues.isNotEmpty) 'issues': issues,
    'changedFiles': changedFiles,
    'exemptions': exemptions.length <= 20
        ? exemptions
        : exemptions.sublist(exemptions.length - 20),
    'decisions': decisions.length <= 20
        ? decisions
        : decisions.sublist(decisions.length - 20),
    'verifications': verifications.length <= 20
        ? verifications
        : verifications.sublist(verifications.length - 20),
    'risks': risks.length <= 20 ? risks : risks.sublist(risks.length - 20),
    if (unresolvedRisks.isNotEmpty) 'unresolvedRisks': unresolvedRisks,
    if (evidence != null) 'evidencePack': evidence,
  };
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
    this.delivery,
    this.testAssertionRewrites = const [],
    this.machinePrecheck = const [],
  });

  final AcceptanceSnapshot snapshot;
  final List<DeliveredFile> delivered;
  final List<FileChangeRecord> fileChanges;
  final ProjectTestConfig config;
  final RiskTestMatrix matrix;
  final List<IntegrityViolation> violations;
  final List<TestEvidence> testEvidence;
  final DeliveryTicketSnapshot? delivery;
  final List<Map<String, Object?>> testAssertionRewrites;
  final List<DoneCheckResult> machinePrecheck;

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
    if (delivery != null) 'deliveryTicket': delivery!.toJson(),
    if (testAssertionRewrites.isNotEmpty)
      'testAssertionRewrites': testAssertionRewrites,
    if (machinePrecheck.isNotEmpty)
      'machinePrecheck': [for (final c in machinePrecheck) c.toJson()],
  };
}

String? _lastAssistantText(
  List<Map<String, Object?>> entries,
  int sinceIndex,
) {
  String? last;
  for (final entry in entries.skip(sinceIndex)) {
    final message = asMap(entry['message']);
    if (entry['type'] != 'assistant' && message['role'] != 'assistant') {
      continue;
    }
    final parts = <String>[];
    for (final raw in asList(message['content'])) {
      final block = asMap(raw);
      if (block['type'] == 'text') parts.add('${block['text'] ?? ''}');
    }
    final text = parts.join('\n').trim();
    if (text.isNotEmpty) last = text;
  }
  return last;
}

/// Deliverable paths the producer explicitly listed in its final reply
/// (under a delivered/changed-files marker or as a bullet path list).
List<String> _claimedDeliveredPaths(
  List<Map<String, Object?>> entries,
  int sinceIndex,
) {
  final text = _lastAssistantText(entries, sinceIndex);
  if (text == null || text.isEmpty) return const [];
  final marker = RegExp(
    r'(deliver(?:ed|ables?)|changed files?|modified files?|files changed|'
    r'交付|已修改|改动文件)',
    caseSensitive: false,
  );
  final hasMarker = marker.hasMatch(text);
  final paths = <String>{};
  var collecting = hasMarker;
  for (final line in text.split('\n')) {
    if (marker.hasMatch(line)) collecting = true;
    final trimmed = line.trim();
    final bullet = RegExp(r'^(?:[-*]|\d+[.)])\s+').hasMatch(trimmed);
    if (!collecting && !bullet) continue;
    for (final match in RegExp(
      r'(?<![\w/.-])(?:[\w.-]+/)*[\w.-]+\.[A-Za-z0-9]+',
    ).allMatches(trimmed)) {
      paths.add(match.group(0)!);
    }
  }
  return paths.toList();
}

/// Shared delivery-integrity evaluation used by both the goal completion
/// gate and subagent completion: merges the real worktree snapshot diff and
/// Bash write analysis into delivered files and integrity violations.
class DeliveryIntegrityResult {
  const DeliveryIntegrityResult({
    required this.delivered,
    required this.bashMutations,
    required this.violations,
    required this.snapshotOnly,
  });

  final List<DeliveredFile> delivered;
  final List<BashWorkspaceMutation> bashMutations;
  final List<IntegrityViolation> violations;
  final List<String> snapshotOnly;
}

DeliveryIntegrityResult evaluateDeliveryIntegrity({
  required List<Map<String, Object?>> entries,
  required List<FileChangeRecord> changes,
  required List<DeliveredFile> delivered,
  required String cwd,
  int fromIndex = 0,
  List<String> worktreeChangedPaths = const [],
  List<String> transientWorktreePaths = const [],
  List<String> unknownWorktreePaths = const [],
  bool executionTrackingIncomplete = false,
  List<String> executionTrackingIssues = const [],
  bool worktreeSnapshotTruncated = false,
  bool worktreeSnapshotVerified = false,
  bool worktreeSnapshotUnavailable = false,
}) {
  final merged = [...delivered];
  final bashMutations = extractBashWorkspaceMutations(
    entries,
    fromIndex: fromIndex,
    cwd: cwd,
  );
  final recordedPaths = {for (final change in changes) change.path};
  final snapshotOnly = <String>[];
  final deliveredPaths = {for (final file in merged) file.path};
  for (final raw in [...worktreeChangedPaths, ...transientWorktreePaths]) {
    final abs = p.normalize(
      p.isAbsolute(raw) || cwd.isEmpty ? raw : p.join(cwd, raw),
    );
    if (!deliveredPaths.add(abs)) continue;
    merged.add(DeliveredFile(path: abs, kind: changeKindOf(abs), edits: 1));
    if (!recordedPaths.contains(abs)) snapshotOnly.add(abs);
  }
  final violations = <IntegrityViolation>[];
  if (worktreeSnapshotTruncated) {
    violations.add(
      const IntegrityViolation(
        'workspace_snapshot_truncated',
        'The worktree baseline snapshot was truncated or incomplete (file '
            'count/size budget, unreadable path or filesystem error); actual '
            'workspace changes cannot be fully proven.',
      ),
    );
  }
  if (executionTrackingIncomplete) {
    violations.add(
      IntegrityViolation(
        'execution_tracking_incomplete',
        'Execution-level change tracking is incomplete or unsettled '
            '${executionTrackingIssues.isEmpty ? '' : '(${executionTrackingIssues.take(3).join('; ')})'}; '
            'workspace changes cannot be fully proven.',
      ),
    );
  }
  if (unknownWorktreePaths.isNotEmpty) {
    violations.add(
      IntegrityViolation(
        'workspace_change_unknown',
        'Worktree change(s) could not be attributed to this task '
            '(concurrent or out-of-operation write): '
            '${unknownWorktreePaths.take(5).join(', ')}.',
        files: unknownWorktreePaths.take(20).toList(),
      ),
    );
  }
  if (worktreeSnapshotUnavailable) {
    violations.add(
      const IntegrityViolation(
        'workspace_snapshot_unavailable',
        'The worktree baseline snapshot bound to this goal is missing, '
            'corrupt or incompatible; the current worktree cannot be trusted '
            'as the original baseline.',
      ),
    );
  }
  for (final abs in snapshotOnly) {
    if (changeKindOf(abs) == ChangeKind.test) {
      violations.add(
        IntegrityViolation(
          'test_tampering',
          'Test file ${p.relative(abs, from: cwd)} changed in the worktree '
              'outside recorded Edit/Write calls.',
          files: [abs],
        ),
      );
    }
  }
  for (final mutation in bashMutations) {
    if (mutation.opaque) {
      // Never allow an opaque Bash command merely because the final
      // snapshot is clean: a transient tamper followed by restore would be
      // invisible. Conservative fail-closed is required.
      violations.add(
        IntegrityViolation(
          'workspace_mutation_unverified',
          'A Bash command may write workspace files whose target paths '
              'could not be determined (${mutation.command}); completion '
              'cannot prove the delivered set or test integrity.',
        ),
      );
      continue;
    }
    if (changeKindOf(mutation.path) == ChangeKind.test) {
      violations.add(
        IntegrityViolation(
          'test_tampering',
          'Test file ${mutation.path} was modified through Bash '
              '(${mutation.command}); make test changes with Edit and a '
              'recorded testChangeJustification instead.',
          files: [mutation.path],
        ),
      );
    }
  }
  merged.sort((a, b) => a.path.compareTo(b.path));
  return DeliveryIntegrityResult(
    delivered: merged,
    bashMutations: bashMutations,
    violations: violations,
    snapshotOnly: snapshotOnly,
  );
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
  List<DoneCriterion> extraCriteria = const [],
  String? expectedTaskId,
  List<TestEvidence>? claimedEvidence,
  DeliveryLedger? deliveryLedger,
  List<String>? claimedDelivered,
  List<String> worktreeChangedPaths = const [],
  List<String> transientWorktreePaths = const [],
  List<String> unknownWorktreePaths = const [],
  bool executionTrackingIncomplete = false,
  List<String> executionTrackingIssues = const [],
  bool worktreeSnapshotTruncated = false,
  bool worktreeSnapshotVerified = false,
  bool worktreeSnapshotUnavailable = false,
}) {
  final changes = extractFileChanges(entries, fromIndex: sinceIndex, cwd: cwd);
  final integrity = evaluateDeliveryIntegrity(
    entries: entries,
    changes: changes,
    delivered: extractDeliveredFiles(entries, fromIndex: sinceIndex, cwd: cwd),
    cwd: cwd,
    fromIndex: sinceIndex,
    worktreeChangedPaths: worktreeChangedPaths,
    transientWorktreePaths: transientWorktreePaths,
    unknownWorktreePaths: unknownWorktreePaths,
    executionTrackingIncomplete: executionTrackingIncomplete,
    executionTrackingIssues: executionTrackingIssues,
    worktreeSnapshotTruncated: worktreeSnapshotTruncated,
    worktreeSnapshotVerified: worktreeSnapshotVerified,
    worktreeSnapshotUnavailable: worktreeSnapshotUnavailable,
  );
  final delivered = integrity.delivered;
  final bashMutations = integrity.bashMutations;
  final lastEditIndex = [
    ...changes.map((c) => c.entryIndex),
    ...bashMutations.map((m) => m.entryIndex),
  ].fold<int>(
    0,
    (latest, index) => index > latest ? index : latest,
  );
  final config = ProjectTestConfig.detect(
    cwd,
    deliveredPaths: [for (final file in delivered) file.path],
  );
  final violations = <IntegrityViolation>[...integrity.violations];
  final criteria = <DoneCriterion>[
    ...extraCriteria,
    for (final line in snapshot.condition.split(RegExp(r'\r?\n')))
      if (line.contains('⟦check:'))
        if (parseCriterion(line.trim()).check != null)
          parseCriterion(line.trim()),
  ];
  final machinePrecheck = criteria.isEmpty
      ? const <DoneCheckResult>[]
      : runDoneChecks(
          criteria,
          cwd,
          delivered: [for (final file in delivered) file.path],
        );
  for (final result in machinePrecheck) {
    if (!result.unchecked && !result.passed) {
      violations.add(
        IntegrityViolation(
          'machine_precheck_failed',
          'Machine precheck failed for "${result.criterion}": '
              '${result.detail}',
        ),
      );
    }
  }
  final rewrites = <Map<String, Object?>>[];
  for (final violation in detectTestTampering(changes)) {
    if (violation.code != 'test_tampering' || !violation.rewritable) {
      violations.add(violation);
      continue;
    }
    final affected = [
      for (final change in changes)
        if (change.isTest && violation.files.contains(change.path)) change,
    ];
    var beforeAssertions = 0;
    var afterAssertions = 0;
    var justified = affected.isNotEmpty;
    var hasRemovedAssertion = false;
    for (final change in affected) {
      beforeAssertions += _assertionLineCount(change.removedText);
      afterAssertions += _assertionLineCount(change.addedText);
      final removedAssertion = _removedLines(
        change.removedText,
        change.addedText,
      ).any(_assertionLine.hasMatch);
      if (removedAssertion) {
        hasRemovedAssertion = true;
        if (!validTestChangeJustification(change.justification)) {
          justified = false;
        }
      }
    }
    if (!hasRemovedAssertion) justified = false;
    // A justified rewrite must not reduce the assertion count; the diff,
    // rationale, passing tests and independent verifier remain required.
    if (justified && afterAssertions >= beforeAssertions) {
      for (final change in affected) {
        rewrites.add({
          'path': change.path,
          'toolUseId': change.toolUseId,
          'removedAssertions': _assertionLineCount(change.removedText),
          'addedAssertions': _assertionLineCount(change.addedText),
          'justification': change.justification,
        });
      }
    } else {
      violations.add(
        IntegrityViolation(
          violation.code,
          '${violation.detail}. A rewritten assertion needs a specific '
          '`testChangeJustification` recorded in the Edit/Write call and '
          'must not reduce the assertion count.',
          files: violation.files,
        ),
      );
    }
  }
  violations.addAll(
    checkAcIntegrity(
      snapshot,
      currentCondition: currentCondition,
      currentCriteria: currentCondition == null
          ? null
          : parseExplicitAcceptanceCriteria(currentCondition),
    ),
  );
  if (claimedEvidence != null) {
    for (final problem in validateClaimedEvidence(
      entries,
      claimedEvidence,
      lastEditEntryIndex: lastEditIndex,
    )) {
      violations.add(IntegrityViolation(problem.code, problem.detail));
    }
  }
  DeliveryTicketSnapshot? delivery;
  if (deliveryLedger != null) {
    delivery = DeliveryTicketSnapshot.fromLedger(
      ledger: deliveryLedger,
      entries: entries,
      delivered: delivered,
      lastEditIndex: lastEditIndex,
      expectedTaskId: expectedTaskId,
    );
    violations.addAll(delivery.violations);
  }
  final claimed =
      claimedDelivered ?? _claimedDeliveredPaths(entries, sinceIndex);
  if (claimed.isNotEmpty && delivered.isNotEmpty) {
    violations.addAll(
      checkDeliveredNarrowed(
        [for (final file in delivered) file.path],
        claimed,
        cwd: cwd,
      ),
    );
  }
  final rawEvidence =
      claimedEvidence ?? extractTestEvidence(entries, fromIndex: sinceIndex);
  // A failing test run after the goal started but before the first edit is
  // a known baseline failure too, not a new regression of the fix.
  final preEditBaseline = <TestFailureRecord>[];
  final knownBaselineKeys = {
    for (final failure in baselineFailures)
      '${failure.signature}\u0000${failure.command.trim()}',
  };
  for (final run in rawEvidence) {
    if (run.status != TestStatus.failed) continue;
    if (run.resultEntryIndex >= lastEditIndex) continue;
    final signature = failureSignature(run.output);
    final key = '$signature\u0000${run.rawCommand.trim()}';
    if (!knownBaselineKeys.add(key)) continue;
    preEditBaseline.add(
      TestFailureRecord(
        command: run.rawCommand,
        signature: signature,
        summary: failureSummary(run.output),
        resultRef: run.resultRef,
        baseline: true,
      ),
    );
  }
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
    baselineKnown: [...baselineFailures, ...preEditBaseline],
  );
  return CompletionAssessment(
    snapshot: snapshot,
    delivered: delivered,
    fileChanges: changes,
    config: config,
    matrix: matrix,
    violations: violations,
    testEvidence: evidence,
    delivery: delivery,
    testAssertionRewrites: rewrites,
    machinePrecheck: machinePrecheck,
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
  final deliveryRisks = [
    for (final risk in assessment.delivery?.unresolvedRisks ?? const <String>[])
      'unresolved delivery risk: $risk',
  ];
  if (verdict.kind != VerdictKind.met) {
    return CompletionDecision(
      settleMet: false,
      reason: verdict.reason,
      reworkGaps: verdict.kind == VerdictKind.notMet
          ? normalizeGaps(verdict.gaps)
          : const [],
      residualRisks: deliveryRisks,
    );
  }
  if (assessment.userAc.trim().isEmpty) {
    return CompletionDecision(
      settleMet: false,
      needsHuman: true,
      reason: 'missing_user_ac: the goal has no user acceptance criteria.',
      residualRisks: ['No user AC to bind completion to.', ...deliveryRisks],
    );
  }

  final violations = <IntegrityViolation>[
    ...assessment.violations,
    ...checkReadOnlyVerifier(
      verifierRun,
      required: assessment.requiresIndependentVerifier,
    ),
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
      residualRisks: [
        for (final violation in violations) violation.detail,
        ...deliveryRisks,
      ],
      violations: violations,
    );
  }

  final baselineRisks = [
    for (final failure in assessment.matrix.baselineFailures)
      'baseline failure: ${failure.summary}',
    ...deliveryRisks,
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
    if (assessment.machinePrecheck.isNotEmpty) {
      sections.add(
        '## Machine precheck (authoritative for checked criteria)\n'
        '${precheckSection(assessment.machinePrecheck)}',
      );
    }
    sections.add(
      '## Risk test matrix and evidence references\n'
      '${renderRiskMatrixSummary(assessment.matrix)}\n\n'
      'Integrity precheck: '
      '${assessment.violations.isEmpty ? 'passed (no tampering/AC/scope violation detected)' : 'FAILED: ${assessment.violations.map((v) => v.code).join(', ')}'}',
    );
    if (assessment.testAssertionRewrites.isNotEmpty) {
      sections.add(
        '## Justified test assertion rewrites\n'
        '${assessment.testAssertionRewrites.map((r) => '- ${r['path']} [${r['toolUseId']}]: ${r['justification']}').join('\n')}',
      );
    }
    if (assessment.delivery case final delivery? when delivery.active) {
      sections.add(renderDeliveryTicketSummary(delivery));
    }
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

/// A compact, bounded rendering of the AC4 delivery ticket for the verifier
/// and goal details: evidence pack fields, exemptions, decisions,
/// verifications and unresolved risks.
String renderDeliveryTicketSummary(DeliveryTicketSnapshot delivery) {
  final lines = <String>[];
  lines.add(
    '## Delivery ticket (AC4, producer record — verify, do not trust)\n'
    'ticket=${delivery.ticketId} active=${delivery.active} '
    'evidenceValid=${delivery.hasValidEvidence} '
    'invalidated=${delivery.invalidated} degraded=${delivery.degraded}',
  );
  if (delivery.invalidatedReason != null) {
    lines.add('Invalidated: ${delivery.invalidatedReason}');
  }
  if (delivery.issues.isNotEmpty) {
    lines.add('Issues: ${delivery.issues.join('; ')}');
  }
  if (delivery.changedFiles.isNotEmpty) {
    lines.add('Ticket changed files: ${delivery.changedFiles.join(', ')}');
  }
  final evidence = delivery.evidence;
  if (evidence != null) {
    lines.add('Evidence pack ${delivery.evidenceId ?? ''}:');
    for (final key in const [
      'acceptanceCriteria',
      'userFacts',
      'toolObservations',
      'modelAssumptions',
      'unknowns',
      'codeLocations',
      'baseline',
      'impact',
      'plan',
    ]) {
      if (!evidence.containsKey(key)) continue;
      final value = evidence[key];
      final text = value is String ? value : jsonEncode(value);
      lines.add('- $key: ${_clip(text.replaceAll(RegExp(r'\s+'), ' '), 600)}');
    }
  } else {
    lines.add('Evidence pack: none valid for the current worktree/task.');
  }
  if (delivery.exemptionSummaries.isNotEmpty) {
    lines.add(
      'Exemptions (${delivery.exemptionSummaries.length}): '
      '${delivery.exemptionSummaries.map((s) => _clip(s, 240)).join(' | ')}',
    );
  }
  if (delivery.decisions.isNotEmpty) {
    lines.add(
      'Decisions (last ${delivery.decisions.length}): '
      '${delivery.decisions.reversed.take(5).map((d) => _clip('${d['summary'] ?? ''}', 240)).join(' | ')}',
    );
  }
  if (delivery.verifications.isNotEmpty) {
    lines.add(
      'Ledger verifications: '
      '${delivery.verifications.map((v) => '[${v['resultRef']}] ${_clip('${v['command'] ?? ''}', 160)} exit=${v['exitCode']}${v['baseline'] == true ? ' (baseline)' : ''}').join(' | ')}',
    );
  }
  if (delivery.unresolvedRisks.isNotEmpty) {
    lines.add(
      'Unresolved risks: '
      '${delivery.unresolvedRisks.map((r) => _clip(r, 240)).join(' | ')}',
    );
  }
  return lines.join('\n');
}

/// A bounded unified-like diff rendered from the recorded edit tool inputs,
/// not from re-running anything.
String renderChangeDiff(List<FileChangeRecord> changes, {int maxLines = 120}) {
  if (changes.isEmpty) return '(no files edited)';
  final lines = <String>[];
  for (final change in changes) {
    lines.add('--- ${change.path} (${change.tool})');
    if (change.justification.isNotEmpty) {
      lines.add('justification: ${_clip(change.justification, 300)}');
    }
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

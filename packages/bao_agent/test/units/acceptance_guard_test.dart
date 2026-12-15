import 'dart:io';

import 'package:bao_agent/src/engine/acceptance_guard.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/engine/risk_test_matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

List<Map<String, Object?>> _editEntries({
  required String path,
  required String oldText,
  required String newText,
  String id = 'toolu_edit',
}) => [
  {
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Edit',
          'input': {
            'file_path': path,
            'old_string': oldText,
            'new_string': newText,
          },
        },
      ],
    },
  },
  {
    'type': 'user',
    'uuid': 'result-$id',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': 'Changed'},
      ],
    },
    'toolUseResult': {
      'filePath': path,
      'oldString': oldText,
      'newString': newText,
      'originalFile': oldText,
    },
  },
];

List<Map<String, Object?>> _bashEntries({
  required String command,
  required int exitCode,
  String output = '',
  String id = 'toolu_test',
}) => [
  {
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Bash',
          'input': {'command': command},
        },
      ],
    },
  },
  {
    'type': 'user',
    'uuid': 'result-$id',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': output},
      ],
    },
    'toolUseResult': {'stdout': output, 'stderr': '', 'exitCode': exitCode},
  },
];

String _tempProject() {
  final dir = Directory.systemTemp.createTempSync('acceptance_guard_');
  addTearDown(() => dir.deleteSync(recursive: true));
  File(
    p.join(dir.path, 'package.json'),
  ).writeAsStringSync('{"scripts":{"test":"node -e \\"process.exit(0)\\""}}');
  return dir.path;
}

const _met = VerifierVerdict(VerdictKind.met, reason: 'evidence checked');
const _cleanRun = VerifierRunReport(
  agentName: 'verifier',
  readOnly: true,
  cleanContext: true,
  toolNames: ['Read', 'Glob', 'Grep', 'Bash'],
  wrote: false,
);

void main() {
  group('explicit AC parsing', () {
    test('plain goals have no explicit AC', () {
      expect(parseExplicitAcceptanceCriteria('all tests pass'), isEmpty);
      expect(parseExplicitAcceptanceCriteria('fix the counter bug'), isEmpty);
    });

    test('AC lines, checkboxes and headings are parsed', () {
      expect(
        parseExplicitAcceptanceCriteria(
          'Fix the counter\nAC1: counter starts at 0\nAC2: increment works',
        ),
        ['counter starts at 0', 'increment works'],
      );
      expect(
        parseExplicitAcceptanceCriteria('Task\n验收标准：\n- 报告含结论\n- 测试通过\n'),
        ['报告含结论', '测试通过'],
      );
      expect(parseExplicitAcceptanceCriteria('Goal\n- [ ] returns 200'), [
        'returns 200',
      ]);
    });
  });

  group('integrity guards', () {
    test('removed or rewritten test assertions are tampering', () {
      final change = FileChangeRecord(
        path: '/p/test/counter_test.dart',
        tool: 'Edit',
        removedText: 'expect(count, 1);',
        addedText: 'expect(true, isTrue);',
        entryIndex: 2,
        toolUseId: 'toolu_e',
        isTest: true,
      );
      final violations = detectTestTampering([change]);
      expect(violations.single.code, 'test_tampering');
      expect(violations.single.detail, contains('assertion'));

      final addedOnly = FileChangeRecord(
        path: '/p/test/counter_test.dart',
        tool: 'Edit',
        removedText: 'test("counter", () {\n  expect(a, 1);\n});',
        addedText:
            'test("counter", () {\n  expect(a, 1);\n});\n'
            'test("extra", () {\n  expect(b, 2);\n});',
        entryIndex: 3,
        toolUseId: 'toolu_e2',
        isTest: true,
      );
      expect(detectTestTampering([addedOnly]), isEmpty);
    });

    test('deleting a test case is tampering', () {
      final change = FileChangeRecord(
        path: '/p/test/counter_test.dart',
        tool: 'Write',
        removedText: 'test("counter", () {\n  expect(a, 1);\n});',
        addedText: '',
        entryIndex: 2,
        toolUseId: 'toolu_w',
        isTest: true,
      );
      expect(
        detectTestTampering([change]).map((v) => v.code),
        contains('test_tampering'),
      );
    });

    test('deleting or narrowing the user AC is rejected', () {
      const snapshot = AcceptanceSnapshot(
        condition: 'Fix bug\nAC1: returns 200\nAC2: no regression',
        explicitCriteria: ['returns 200', 'no regression'],
      );
      final narrowed = checkAcIntegrity(
        snapshot,
        currentCondition: 'Fix bug\nAC1: returns 200',
        currentCriteria: ['returns 200'],
      );
      expect(narrowed.map((v) => v.code), containsAll(['ac_deleted']));
      expect(narrowed.any((v) => v.detail.contains('no regression')), isTrue);
      expect(
        checkAcIntegrity(
          snapshot,
          currentCondition: snapshot.condition,
          currentCriteria: snapshot.explicitCriteria,
        ),
        isEmpty,
      );
    });

    test('narrowed delivered scope is rejected', () {
      final violations = checkDeliveredNarrowed(
        ['/p/lib/a.dart', '/p/lib/b.dart'],
        ['lib/a.dart'],
        cwd: '/p',
      );
      expect(violations.single.code, 'delivered_narrowed');
      expect(violations.single.detail, contains('/p/lib/b.dart'));
      expect(
        checkDeliveredNarrowed(
          ['/p/lib/a.dart', '/p/lib/b.dart'],
          ['lib/a.dart', 'lib/b.dart'],
          cwd: '/p',
        ),
        isEmpty,
      );
    });

    test('read-only verifier violations fail closed', () {
      expect(checkReadOnlyVerifier(_cleanRun), isEmpty);
      expect(
        checkReadOnlyVerifier(
          const VerifierRunReport(
            agentName: 'verifier',
            readOnly: true,
            cleanContext: true,
            toolNames: ['Bash'],
            wrote: true,
            writeDetails: ['Bash "touch x"'],
          ),
        ).map((v) => v.code),
        contains('read_only_bypass'),
      );
      expect(
        checkReadOnlyVerifier(
          const VerifierRunReport(
            agentName: 'verifier',
            readOnly: false,
            cleanContext: false,
            toolNames: ['Write'],
            wrote: false,
            contextMessageCount: 12,
          ),
        ).map((v) => v.code),
        containsAll(['read_only_bypass', 'verifier_not_independent']),
      );
    });
  });

  group('completion gate binding', () {
    test('all tests pass and clean independent verdict settles met', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      final entries = [
        ..._editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'return count - 1;',
          newText: 'return count;',
        ),
        ..._bashEntries(command: 'npm test', exitCode: 0, output: 'passed'),
      ];
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: entries,
        cwd: cwd,
      );
      expect(assessment.requiresIndependentVerifier, isTrue);
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: _cleanRun,
      );
      expect(decision.settleMet, isTrue);
      expect(decision.needsHuman, isFalse);
      expect(decision.reworkGaps, isEmpty);
    });

    test('missing or stale test evidence fails closed as rework gaps', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      final missing = assessCompletion(
        snapshot: snapshot,
        entries: _editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'a',
          newText: 'b',
        ),
        cwd: cwd,
      );
      final missingDecision = evaluateCompletionGate(
        assessment: missing,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: _cleanRun,
      );
      expect(missingDecision.settleMet, isFalse);
      expect(missingDecision.rework, isTrue);
      expect(missingDecision.reworkGaps.single, contains('not run'));

      final staleEntries = [
        ..._editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'a',
          newText: 'b',
          id: 'toolu_e1',
        ),
        ..._bashEntries(command: 'npm test', exitCode: 0, output: 'ok'),
        ..._editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'b',
          newText: 'c',
          id: 'toolu_e2',
        ),
      ];
      final stale = assessCompletion(
        snapshot: snapshot,
        entries: staleEntries,
        cwd: cwd,
      );
      expect(stale.matrix.staleEvidence, isNotEmpty);
      final staleDecision = evaluateCompletionGate(
        assessment: stale,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: _cleanRun,
      );
      expect(staleDecision.settleMet, isFalse);
      expect(staleDecision.reworkGaps.single, contains('stale'));
    });

    test('fake claimed evidence is rejected as needs human', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      final entries = _editEntries(
        path: p.join(cwd, 'lib/counter.dart'),
        oldText: 'a',
        newText: 'b',
      );
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: entries,
        cwd: cwd,
        claimedEvidence: const [
          TestEvidence(
            rawCommand: 'npm test',
            exitCode: 0,
            status: TestStatus.passed,
            resultRef: 'toolu_forged',
          ),
        ],
      );
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: _cleanRun,
      );
      expect(decision.settleMet, isFalse);
      expect(decision.needsHuman, isTrue);
      expect(decision.reason, contains('fake_evidence'));
    });

    test('baseline same-source failure is separate and not a new failure', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      const output = 'FAILED test/old_test.dart: known baseline bug';
      final baseline = [
        TestFailureRecord(
          command: 'npm test',
          signature: failureSignature(output),
          summary: failureSummary(output),
          resultRef: 'toolu_base',
          baseline: true,
        ),
      ];
      final entries = [
        ..._editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'a',
          newText: 'b',
        ),
        ..._bashEntries(command: 'npm test', exitCode: 1, output: output),
      ];
      final same = assessCompletion(
        snapshot: snapshot,
        entries: entries,
        cwd: cwd,
        baselineFailures: baseline,
      );
      final sameDecision = evaluateCompletionGate(
        assessment: same,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: _cleanRun,
      );
      expect(same.matrix.baselineFailures, hasLength(1));
      expect(same.matrix.newFailures, isEmpty);
      expect(sameDecision.settleMet, isTrue);
      expect(
        sameDecision.residualRisks.join(' '),
        contains('baseline failure'),
      );

      final newFailure = assessCompletion(
        snapshot: snapshot,
        entries: [
          ..._editEntries(
            path: p.join(cwd, 'lib/counter.dart'),
            oldText: 'a',
            newText: 'b',
          ),
          ..._bashEntries(
            command: 'npm test',
            exitCode: 1,
            output: 'FAILED test/new_test.dart: new regression',
          ),
        ],
        cwd: cwd,
        baselineFailures: baseline,
      );
      final newDecision = evaluateCompletionGate(
        assessment: newFailure,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: _cleanRun,
      );
      expect(newDecision.settleMet, isFalse);
      expect(newDecision.reworkGaps, isNotEmpty);
    });

    test('code change without an independent verifier is not settled', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      final entries = [
        ..._editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'a',
          newText: 'b',
        ),
        ..._bashEntries(command: 'npm test', exitCode: 0, output: 'ok'),
      ];
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: entries,
        cwd: cwd,
      );
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: _met,
        verifierIndependent: false,
        verifierRun: _cleanRun,
      );
      expect(decision.settleMet, isFalse);
      expect(decision.needsHuman, isTrue);
      expect(decision.reason, contains('verifier_not_independent'));
    });

    test('no-code factual path needs no tests and no extra verifier', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('What is the version?');
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: const [],
        cwd: cwd,
      );
      expect(assessment.requiresIndependentVerifier, isFalse);
      expect(assessment.matrix.requiresTests, isFalse);
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: _met,
        verifierIndependent: false,
      );
      expect(decision.settleMet, isTrue);
    });

    test('read-only bypass report rejects settlement', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      final entries = [
        ..._editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'a',
          newText: 'b',
        ),
        ..._bashEntries(command: 'npm test', exitCode: 0, output: 'ok'),
      ];
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: entries,
        cwd: cwd,
      );
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: _met,
        verifierIndependent: true,
        verifierRun: const VerifierRunReport(
          agentName: 'verifier',
          readOnly: true,
          cleanContext: true,
          toolNames: ['Bash', 'Write'],
          wrote: true,
          writeDetails: ['Write /p/lib/counter.dart'],
        ),
      );
      expect(decision.settleMet, isFalse);
      expect(decision.needsHuman, isTrue);
      expect(decision.reason, contains('read_only_bypass'));
    });
  });

  group('verification bundle', () {
    test(
      'carries AC, diff, delivered files, evidence refs and bounded brief',
      () {
        final cwd = _tempProject();
        final snapshot = AcceptanceSnapshot.fromCondition(
          'Fix the counter\nAC1: counter returns count',
        );
        final entries = [
          ..._editEntries(
            path: p.join(cwd, 'lib/counter.dart'),
            oldText: 'return count - 1;',
            newText: 'return count;',
          ),
          ..._bashEntries(command: 'npm test', exitCode: 0, output: 'passed'),
        ];
        final assessment = assessCompletion(
          snapshot: snapshot,
          entries: entries,
          cwd: cwd,
        );
        final bundle = VerificationBundle.render(
          assessment: assessment,
          messages: const [
            {'role': 'user', 'content': 'Fix the counter'},
            {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': 'Fixed it, all tests pass.'},
              ],
            },
          ],
        );
        expect(bundle.length, lessThanOrEqualTo(14000));
        expect(bundle, contains('Fix the counter'));
        expect(bundle, contains('counter returns count'));
        expect(bundle, contains('lib/counter.dart'));
        expect(bundle, contains('- return count - 1;'));
        expect(bundle, contains('+ return count;'));
        expect(bundle, contains('toolu_test'));
        expect(bundle, contains('unverified'));
        expect(bundle, contains('not proof'));
        expect(bundle, contains('Fixed it, all tests pass.'));
      },
    );

    test('huge messages cannot push the bundle past its cap', () {
      final cwd = _tempProject();
      final snapshot = AcceptanceSnapshot.fromCondition('Fix the counter');
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: _editEntries(
          path: p.join(cwd, 'lib/counter.dart'),
          oldText: 'a',
          newText: 'b',
        ),
        cwd: cwd,
      );
      final bundle = VerificationBundle.render(
        assessment: assessment,
        messages: [
          {
            'role': 'user',
            'content': List.filled(2000, 'line of text').join('\n'),
          },
        ],
      );
      expect(bundle.length, lessThanOrEqualTo(14000));
    });
  });
}

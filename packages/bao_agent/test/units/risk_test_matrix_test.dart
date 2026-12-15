import 'dart:io';

import 'package:bao_agent/src/engine/risk_test_matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

List<Map<String, Object?>> _bashEntries({
  required String command,
  required int exitCode,
  String output = '',
  String id = 'toolu_bash',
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

TestEvidence _evidence(
  String command,
  int exitCode, {
  String output = '',
  String ref = 'toolu_t',
  int entryIndex = 5,
  bool stale = false,
}) => TestEvidence(
  rawCommand: command,
  exitCode: exitCode,
  status: TestEvidence.statusFor(exitCode: exitCode, output: output),
  resultRef: ref,
  output: output,
  resultEntryIndex: entryIndex,
  stale: stale,
);

void main() {
  const codeFile = DeliveredFile(
    path: '/p/lib/foo.dart',
    kind: ChangeKind.code,
    addedLines: 3,
    removedLines: 1,
    edits: 1,
  );

  group('risk test matrix statuses', () {
    test('not_run without a recorded run, with raw fields absent', () {
      final matrix = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: const ProjectTestConfig(commands: ['dart test']),
      );
      final row = matrix.rows.single;
      expect(row.status, TestStatus.notRun);
      expect(row.rawCommand, isNull);
      expect(row.exitCode, isNull);
      expect(row.resultRef, isNull);
      expect(matrix.allRequiredPassed, isFalse);
      expect(row.toJson()['status'], 'not_run');
    });

    test('blocked_env, failed and passed are kept distinct', () {
      final config = const ProjectTestConfig(commands: ['npm test']);

      final blocked = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: config,
        evidence: [
          _evidence('npm test', 127, output: 'sh: dart: command not found'),
        ],
      );
      expect(blocked.rows.single.status, TestStatus.blockedEnv);

      final failed = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: config,
        evidence: [
          _evidence(
            'npm test',
            1,
            output: 'FAILED test/foo_test.dart: expects 1',
          ),
        ],
      );
      expect(failed.rows.single.status, TestStatus.failed);
      expect(failed.newFailures, hasLength(1));

      final passed = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: config,
        evidence: [_evidence('npm test', 0, output: 'All tests passed')],
      );
      expect(passed.rows.single.status, TestStatus.passed);
      expect(passed.allRequiredPassed, isTrue);
      final json = passed.rows.single.toJson();
      expect(json['rawCommand'], 'npm test');
      expect(json['exitCode'], 0);
      expect(json['resultRef'], 'toolu_t');
    });

    test('stale evidence is not a pass', () {
      final matrix = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: const ProjectTestConfig(commands: ['npm test']),
        evidence: [_evidence('npm test', 0, stale: true, ref: 'toolu_old')],
      );
      expect(matrix.rows.single.status, TestStatus.notRun);
      expect(matrix.staleEvidence.single.resultRef, 'toolu_old');
      expect(matrix.rows.single.detail, contains('no fresh recorded run'));
    });

    test('command matching requires the full configured command and refuses '
        'masked or partial subsets', () {
      expect(commandMatches('cd sub && npm test', 'npm test'), isTrue);
      expect(commandMatches('npm test', 'npm test'), isTrue);
      expect(
        commandMatches('cd sub && npm test -- foo', 'npm test'),
        isFalse,
      );
      expect(
        commandMatches('dart test test/only_test.dart', 'dart test'),
        isFalse,
      );
      expect(commandMatches('npm test || true', 'npm test'), isFalse);
      expect(commandMatches('npm test | tee log', 'npm test'), isFalse);
      expect(commandMatches('npm test', 'pytest'), isFalse);
      expect(commandMatches('npm run build', 'npm test'), isFalse);
    });

    test('docs-only changes require no test evidence', () {
      final matrix = RiskTestMatrix.build(
        delivered: const [
          DeliveredFile(path: '/p/README.md', kind: ChangeKind.docs, edits: 1),
        ],
        config: const ProjectTestConfig(commands: ['npm test']),
      );
      final row = matrix.rows.single;
      expect(row.requiresTests, isFalse);
      expect(matrix.requiresTests, isFalse);
      expect(matrix.allRequiredPassed, isTrue);
    });
  });

  group('baseline and new failures are separated', () {
    test('same source failure is baseline, different failure is new', () {
      const output = 'FAILED test/old_test.dart: old known bug';
      final baseline = [
        TestFailureRecord(
          command: 'npm test',
          signature: failureSignature(output),
          summary: failureSummary(output),
          resultRef: 'toolu_base',
          baseline: true,
        ),
      ];
      final same = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: const ProjectTestConfig(commands: ['npm test']),
        evidence: [_evidence('npm test', 1, output: output, ref: 'toolu_now')],
        baselineKnown: baseline,
      );
      expect(same.baselineFailures, hasLength(1));
      expect(same.newFailures, isEmpty);
      expect(same.rows.single.status, TestStatus.failed);
      expect(same.toJson()['baselineFailures'], hasLength(1));

      final changed = RiskTestMatrix.build(
        delivered: const [codeFile],
        config: const ProjectTestConfig(commands: ['npm test']),
        evidence: [
          _evidence(
            'npm test',
            1,
            output: 'FAILED test/new_test.dart: brand new failure',
            ref: 'toolu_now',
          ),
        ],
        baselineKnown: baseline,
      );
      expect(changed.baselineFailures, isEmpty);
      expect(changed.newFailures, hasLength(1));
    });

    test('baseline failures are extracted from runs before the goal', () {
      final entries = [
        ..._bashEntries(
          command: 'npm test',
          exitCode: 1,
          output: 'FAILED old_test: known',
          id: 'toolu_old',
        ),
        ..._bashEntries(
          command: 'npm test',
          exitCode: 0,
          output: 'ok',
          id: 'toolu_new',
        ),
      ];
      final baseline = extractBaselineFailures(entries, beforeIndex: 2);
      expect(baseline, hasLength(1));
      expect(baseline.single.resultRef, 'toolu_old');
      final current = extractTestEvidence(entries, fromIndex: 2);
      expect(current, hasLength(1));
      expect(current.single.resultRef, 'toolu_new');
    });
  });

  group('project test config detection', () {
    test('detects package.json, pubspec, python, rust and go configs', () {
      final dir = Directory.systemTemp.createTempSync('risk_matrix_cfg_');
      addTearDown(() => dir.deleteSync(recursive: true));
      File(p.join(dir.path, 'package.json'))
          .writeAsStringSync('{"scripts":{"test":"node --test"}}');
      final js = ProjectTestConfig.detect(dir.path);
      expect(js.commands, contains('npm test'));

      final flutterDir = Directory.systemTemp.createTempSync('risk_matrix_fl_');
      addTearDown(() => flutterDir.deleteSync(recursive: true));
      File(p.join(flutterDir.path, 'pubspec.yaml')).writeAsStringSync(
        'name: demo\ndependencies:\n  flutter:\n    sdk: flutter\n',
      );
      expect(
        ProjectTestConfig.detect(flutterDir.path).commands,
        contains('flutter test'),
      );

      final dartDir = Directory.systemTemp.createTempSync('risk_matrix_dt_');
      addTearDown(() => dartDir.deleteSync(recursive: true));
      File(p.join(dartDir.path, 'pubspec.yaml'))
          .writeAsStringSync('name: demo\nenvironment:\n  sdk: ^3.0.0\n');
      expect(
        ProjectTestConfig.detect(dartDir.path).commands,
        contains('dart test'),
      );

      final rustDir = Directory.systemTemp.createTempSync('risk_matrix_rs_');
      addTearDown(() => rustDir.deleteSync(recursive: true));
      File(p.join(rustDir.path, 'Cargo.toml')).writeAsStringSync('[package]\n');
      File(p.join(rustDir.path, 'go.mod')).writeAsStringSync('module demo\n');
      final both = ProjectTestConfig.detect(rustDir.path);
      expect(both.commands, containsAll(['cargo test', 'go test ./...']));
    });
  });

  group('claimed evidence validation fails closed', () {
    final entries = [
      ..._bashEntries(
        command: 'npm test',
        exitCode: 0,
        output: 'All tests passed',
        id: 'toolu_ok',
      ),
    ];

    test('valid recorded evidence passes', () {
      final problems = validateClaimedEvidence(entries, [
        _evidence('npm test', 0, output: 'All tests passed', ref: 'toolu_ok'),
      ]);
      expect(problems, isEmpty);
    });

    test('unknown ref, wrong command, wrong exit or wrong status is fake', () {
      expect(
        validateClaimedEvidence(entries, [
          _evidence('npm test', 0, ref: 'toolu_missing'),
        ]).single.code,
        'fake_evidence',
      );
      expect(
        validateClaimedEvidence(entries, [
          _evidence('pytest', 0, ref: 'toolu_ok'),
        ]).single.code,
        'fake_evidence',
      );
      expect(
        validateClaimedEvidence(entries, [
          _evidence('npm test', 1, ref: 'toolu_ok'),
        ]).single.code,
        'fake_evidence',
      );
      expect(
        validateClaimedEvidence(entries, [
          TestEvidence(
            rawCommand: 'npm test',
            exitCode: 0,
            status: TestStatus.failed,
            resultRef: 'toolu_ok',
            resultEntryIndex: 1,
          ),
        ]).single.code,
        'fake_evidence',
      );
    });

    test('evidence before the last edit is stale', () {
      final problems = validateClaimedEvidence(entries, [
        _evidence(
          'npm test',
          0,
          output: 'All tests passed',
          ref: 'toolu_ok',
          entryIndex: 1,
        ),
      ], lastEditEntryIndex: 2);
      expect(problems.single.code, 'stale_evidence');
    });
  });

  test('markStaleEvidence flags runs before the last edit only', () {
    final evidence = [
      _evidence('npm test', 0, ref: 'old', entryIndex: 3),
      _evidence('npm test', 0, ref: 'fresh', entryIndex: 8),
    ];
    final marked = markStaleEvidence(evidence, 5);
    expect(marked[0].stale, isTrue);
    expect(marked[1].stale, isFalse);
  });
}

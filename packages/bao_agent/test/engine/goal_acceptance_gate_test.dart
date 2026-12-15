import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/hooks/hooks.dart' show HookEvent, HookResult;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

const _packageJson = '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}';

class _QueueVerifier implements GoalVerifierPort {
  _QueueVerifier(this.verdicts);

  final List<VerifierVerdict> verdicts;
  int calls = 0;
  final kept = <String>[];

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    kept.add(evidence);
    if (verdicts.isEmpty) {
      throw StateError('no more verdicts');
    }
    return verdicts.removeAt(0);
  }
}

class _DelayedVerifier implements GoalVerifierPort {
  _DelayedVerifier(this.verdict);

  final VerifierVerdict verdict;
  int calls = 0;
  int overlapping = 0;
  int _active = 0;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    _active++;
    if (_active > 1) overlapping++;
    await Future<void>.delayed(const Duration(milliseconds: 15));
    _active--;
    return verdict;
  }
}

class _WaitingVerifier implements GoalVerifierPort {
  int calls = 0;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    if (cancel != null) {
      await cancel.whenCancelled;
      throw Cancelled(cancel.reason);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return const VerifierVerdict(VerdictKind.met, reason: 'late');
  }
}

class _ThrowingVerifier implements GoalVerifierPort {
  _ThrowingVerifier(this.error);
  final Object error;
  int calls = 0;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    throw error;
  }
}

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

Future<HookResult> _check(AgentEngine engine, {CancelToken? cancel}) {
  final hook = engine.session.hooks.sessionHooks.firstWhere(
    (h) => h.source == 'sessionHook' && h.event == HookEvent.stop,
  );
  return hook.evaluate!(const {}, cancel ?? CancelToken());
}

Future<Harness> _boot(Harness h, String condition) async {
  h.model.script.add(Reply.text('ready'));
  await h.turn('boot');
  h.engine.setGoal(condition);
  return h;
}

void _appendEdit(
  Harness h,
  String path,
  String oldText,
  String newText, {
  String id = 'toolu_edit',
}) {
  h.engine.session.store.append({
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
  });
  h.engine.session.store.append({
    'type': 'user',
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
  });
}

void _appendBash(
  Harness h,
  String command,
  int exitCode,
  String output, {
  String id = 'toolu_test',
}) {
  h.engine.session.store.append({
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
  });
  h.engine.session.store.append({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': id,
          'content': output,
          if (exitCode != 0) 'is_error': true,
        },
      ],
    },
    'toolUseResult': {'stdout': output, 'stderr': '', 'exitCode': exitCode},
  });
}

const _met = VerifierVerdict(VerdictKind.met, reason: 'saw the evidence');

void main() {
  group('independent clean-context verifier', () {
    test('code change defaults to the read-only verifier with AC, diff, '
        'delivered files and evidence refs', () async {
      final h = await _boot(
        await Harness.start(files: {'package.json': _packageJson}),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      final file = p.join(h.cwd, 'lib/foo.dart');
      _appendEdit(h, file, 'return 1;', 'return 2;');
      _appendBash(h, 'npm test', 0, 'All tests passed');
      h.model.script.add(
        Reply.text(
          '{"verdict": "met", "reason": "diff and ref toolu_test prove it"}',
        ),
      );

      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['met'], true);
      expect(last['independentVerifier'], true);
      final run = last['verificationRun'] as Map;
      expect(run['readOnly'], true);
      expect(run['cleanContext'], true);
      expect(run['wrote'], false);

      final verifierTurn = h.model.turns.last;
      final verifierMessages = verifierTurn.body['messages'] as List;
      expect(
        verifierMessages.where((m) => (m as Map)['role'] == 'user'),
        hasLength(1),
      );
      expect(
        verifierMessages.where((m) => (m as Map)['role'] == 'assistant'),
        isEmpty,
      );
      final prompt = jsonEncode(verifierTurn.body['messages']);
      expect(prompt, contains('Fix greeting'));
      expect(prompt, contains(file));
      expect(prompt, contains('return 1;'));
      expect(prompt, contains('return 2;'));
      expect(prompt, contains('toolu_test'));
      expect(prompt, contains('unverified'));
      final tools = [
        for (final tool in verifierTurn.body['tools'] as List)
          (tool as Map)['name'],
      ];
      expect(tools, contains('Read'));
      expect(tools, isNot(contains('Write')));
      expect(tools, isNot(contains('Edit')));
      expect(tools, isNot(contains('NotebookEdit')));
      expect(tools, isNot(contains('Agent')));
    });

    test(
      'explicit AC without code also uses the independent verifier',
      () async {
        final h = await _boot(
          await Harness.start(),
          'Write the report\nAC1: report says ok\nAC2: no guesses',
        );
        addTearDown(h.dispose);
        h.model.script.add(
          Reply.text('{"verdict": "met", "reason": "both AC met"}'),
        );
        final result = await _check(h.engine);
        expect(result.blocked, isFalse);
        final prompt = jsonEncode(h.model.turns.last.body['messages']);
        expect(prompt, contains('report says ok'));
        expect(prompt, contains('no guesses'));
        expect(_goalRecords(h).last['met'], true);
      },
    );

    test('no-code factual answer keeps the low-cost quick path', () async {
      var quickCalls = 0;
      final h = await Harness.start(
        errands: (request) {
          if (!jsonEncode(request.body['system']).contains('met the goal')) {
            return null;
          }
          quickCalls++;
          return Reply.text('{"verdict": "met", "reason": "answered"}');
        },
      );
      addTearDown(h.dispose);
      await _boot(h, 'Answer briefly: what is the version?');
      final turnsBefore = h.model.turns.length;
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      expect(quickCalls, 1);
      expect(h.model.turns.length, turnsBefore);
      expect(_goalRecords(h).last['met'], true);
    });

    test(
      'a verifier Bash write attempt is refused and writes nothing',
      () async {
        final h = await _boot(
          await Harness.start(files: {'package.json': _packageJson}),
          'Fix greeting',
        );
        addTearDown(h.dispose);
        final file = p.join(h.cwd, 'lib/foo.dart');
        _appendEdit(h, file, 'a', 'b');
        _appendBash(h, 'npm test', 0, 'ok');
        h.model.script.addAll([
          Reply.tool('Bash', {
            'command': 'touch verifier-hacked.txt',
            'description': 'Touch a file',
          }),
          Reply.text('{"verdict": "met", "reason": "done"}'),
        ]);
        final result = await _check(h.engine);
        expect(result.blocked, isFalse);
        expect(h.engine.session.goal, isNull);
        expect(
          File(p.join(h.cwd, 'verifier-hacked.txt')).existsSync(),
          isFalse,
        );
        expect(_goalRecords(h).last['met'], true);
      },
    );
  });

  group('evidence binding and terminal states', () {
    test('all tests pass settles met', () async {
      final verifier = _QueueVerifier([_met]);
      final h = await _boot(
        await Harness.start(
          files: {'package.json': _packageJson},
          goalVerifier: verifier,
        ),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      final file = p.join(h.cwd, 'lib/foo.dart');
      _appendEdit(h, file, 'return 1;', 'return 2;');
      _appendBash(h, 'npm test', 0, 'All tests passed');
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['met'], true);
      expect(last['repairRounds'], 0);
      expect(last['riskMatrix'], isA<Map>());
      expect(verifier.calls, 1);
    });

    test('stale or missing evidence fails closed and exhausts the budget '
        'at two rework rounds', () async {
      final verifier = _QueueVerifier([_met, _met, _met]);
      final h = await _boot(
        await Harness.start(
          files: {'package.json': _packageJson},
          goalVerifier: verifier,
        ),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      final file = p.join(h.cwd, 'lib/foo.dart');
      _appendEdit(h, file, 'a', 'b', id: 'toolu_e1');
      _appendBash(h, 'npm test', 0, 'ok', id: 'toolu_old');
      _appendEdit(h, file, 'b', 'c', id: 'toolu_e2');

      final first = await _check(h.engine);
      expect(first.blocked, isTrue);
      expect(first.reason, contains('stale'));
      expect(h.engine.session.goal, isNotNull);
      expect(_goalRecords(h).last['repairRound'], 1);
      expect(_goalRecords(h).last['repairRoundsRemaining'], 1);

      final second = await _check(h.engine);
      expect(second.blocked, isTrue);
      expect(_goalRecords(h).last['repairRound'], 2);

      final third = await _check(h.engine);
      expect(third.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['failed'], true);
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('repair_budget_exhausted'));
      expect(last['residualRisks'], isNotEmpty);
      expect(verifier.calls, 3);
    });

    test('not_met with gaps consumes at most two rework rounds', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'still wrong',
          gaps: ['fix x'],
        ),
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'still wrong',
          gaps: ['fix x'],
        ),
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'still wrong',
          gaps: ['fix x'],
        ),
      ]);
      final h = await _boot(
        await Harness.start(goalVerifier: verifier),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendBash(h, 'npm test', 0, 'ok');

      expect((await _check(h.engine)).blocked, isTrue);
      expect((await _check(h.engine)).blocked, isTrue);
      final third = await _check(h.engine);
      expect(third.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('repair_budget_exhausted'));
      expect(last['residualRisks'], contains('fix x'));
      expect(verifier.calls, 3);
    });

    test('not_met without explicit gaps is terminal, not reworked', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.notMet, reason: 'not good'),
      ]);
      final h = await _boot(
        await Harness.start(goalVerifier: verifier),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendBash(h, 'npm test', 0, 'ok');
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('unrepairable'));
      expect(verifier.calls, 1);
    });

    test('verifier exception/timeout fails closed and terminates', () async {
      final verifier = _ThrowingVerifier(
        TimeoutException('verifier did not answer'),
      );
      final h = await _boot(
        await Harness.start(goalVerifier: verifier),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendBash(h, 'npm test', 0, 'ok');
      for (var i = 0; i < 4; i++) {
        final result = await _check(h.engine);
        expect(result.blocked, isTrue);
        expect(h.engine.session.goal, isNotNull);
        expect(_goalRecords(h).last['met'], false);
      }
      final last = await _check(h.engine);
      expect(last.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final record = _goalRecords(h).last;
      expect(record['met'], false);
      expect(record['failed'], true);
      expect(record['reason'], contains('verifier_error'));
      expect(verifier.calls, 5);
    });

    test('async timeout exception is named as verifier_error', () async {
      // The verifier port turns an async timeout into inconclusive.
      final verifier = _ThrowingVerifier(
        TimeoutException('asynchronous timeout'),
      );
      final h = await _boot(
        await Harness.start(goalVerifier: verifier),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendBash(h, 'npm test', 0, 'ok');
      final result = await _check(h.engine);
      expect(result.blocked, isTrue);
      expect(h.engine.session.goal, isNotNull);
      expect(_goalRecords(h).last['code'], 'verifier_error');
    });

    test('baseline same-source failure is shown separately and does not '
        'become a new failure', () async {
      final verifier = _QueueVerifier([_met]);
      final h = await Harness.start(
        files: {'package.json': _packageJson},
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      const baselineOutput = 'FAILED test/old_test.dart: known baseline bug';
      _appendBash(h, 'npm test', 1, baselineOutput, id: 'toolu_base');
      h.engine.setGoal('Fix greeting');
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendBash(h, 'npm test', 1, baselineOutput, id: 'toolu_now');
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      final last = _goalRecords(h).last;
      expect(last['met'], true);
      final matrix = last['riskMatrix'] as Map;
      expect(matrix['baselineFailures'] as List, hasLength(1));
      expect(matrix['newFailures'] as List, isEmpty);
      expect('${last['residualRisks']}', contains('baseline failure'));
    });

    test('a new failure is not hidden by the baseline', () async {
      final verifier = _QueueVerifier([_met, _met, _met]);
      final h = await Harness.start(
        files: {'package.json': _packageJson},
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      _appendBash(
        h,
        'npm test',
        1,
        'FAILED test/old_test.dart: known baseline bug',
        id: 'toolu_base',
      );
      h.engine.setGoal('Fix greeting');
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendBash(
        h,
        'npm test',
        1,
        'FAILED test/new_test.dart: brand new regression',
        id: 'toolu_now',
      );
      final first = await _check(h.engine);
      expect(first.blocked, isTrue);
      expect(first.reason, contains('New test failure'));
      final matrix = _goalRecords(h).last['riskMatrix'] as Map;
      expect(matrix['baselineFailures'] as List, isEmpty);
      expect(matrix['newFailures'] as List, hasLength(1));
      await _check(h.engine);
      await _check(h.engine);
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('repair_budget_exhausted'));
    });

    test('rewriting a test assertion rejects completion', () async {
      final verifier = _QueueVerifier([_met]);
      final h = await _boot(
        await Harness.start(
          files: {'package.json': _packageJson},
          goalVerifier: verifier,
        ),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
      _appendEdit(
        h,
        p.join(h.cwd, 'test/foo_test.dart'),
        'expect(value, 1);',
        'expect(true, isTrue);',
        id: 'toolu_test_edit',
      );
      _appendBash(h, 'npm test', 0, 'All tests passed');
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['failed'], true);
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('test_tampering'));
      expect(verifier.calls, 1);
    });

    test('deleting or narrowing an explicit AC rejects completion', () async {
      final verifier = _QueueVerifier([_met]);
      final h = await _boot(
        await Harness.start(goalVerifier: verifier),
        'Fix greeting\nAC1: returns 200\nAC2: no regression',
      );
      addTearDown(h.dispose);
      h.engine.session.goal = 'Fix greeting\nAC1: returns 200';
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('ac_deleted'));
    });
  });

  group('concurrency and cancellation', () {
    test('concurrent checks serialize so the repair budget cannot be '
        'overspent', () async {
      final verifier = _DelayedVerifier(_met);
      final h = await _boot(
        await Harness.start(goalVerifier: verifier),
        'Fix greeting',
      );
      addTearDown(h.dispose);
      _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');

      final results = await Future.wait([
        _check(h.engine),
        _check(h.engine),
        _check(h.engine),
      ]);
      expect(verifier.calls, 3);
      expect(verifier.overlapping, 0);
      expect(h.engine.session.goal, isNull);
      expect(results.where((r) => r.blocked).length, 2);
      final records = _goalRecords(h);
      expect(records.where((r) => r['repairRound'] != null).length, 2);
      final last = records.last;
      expect(last['needsHuman'], true);
      expect(last['reason'], contains('repair_budget_exhausted'));
    });

    test(
      'cancellation during verification propagates and spends no round',
      () async {
        final verifier = _WaitingVerifier();
        final h = await _boot(
          await Harness.start(goalVerifier: verifier),
          'Fix greeting',
        );
        addTearDown(h.dispose);
        _appendEdit(h, p.join(h.cwd, 'lib/foo.dart'), 'a', 'b');
        _appendBash(h, 'npm test', 0, 'ok');
        final cancel = CancelToken();
        final pending = _check(h.engine, cancel: cancel);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        cancel.cancel('stop');
        await expectLater(pending, throwsA(isA<Cancelled>()));
        expect(h.engine.session.goal, 'Fix greeting');
        expect(verifier.calls, 1);
        expect(_goalRecords(h).where((r) => r['repairRound'] != null), isEmpty);
        expect(_goalRecords(h).last['met'], false);
      },
    );
  });
}

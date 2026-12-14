import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/hooks/hooks.dart' show HookEvent, HookResult;
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

const _condition = 'all tests pass';

/// A verifier whose answers are a script of verdicts (one per check).
class _ScriptedVerifier implements GoalVerifierPort {
  _ScriptedVerifier(this.verdicts);

  final List<VerifierVerdict> verdicts;
  final calls = <String>[];

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls.add(condition);
    if (verdicts.isEmpty) {
      throw StateError('no more verdicts');
    }
    return verdicts.removeAt(0);
  }
}

/// A verifier that throws [error] on every check.
class _ThrowingVerifier implements GoalVerifierPort {
  _ThrowingVerifier(this.error);

  final Object error;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async => throw error;
}

Future<HookResult> _check(AgentEngine engine) {
  final hook = engine.session.hooks.sessionHooks.firstWhere(
    (h) => h.source == 'sessionHook' && h.event == HookEvent.stop,
  );
  return hook.evaluate!(const {}, CancelToken());
}

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

/// Starts the engine fully (one throwaway turn) and sets the test goal.
Future<Harness> _boot(Harness h) async {
  h.model.script.add(Reply.text('ready'));
  await h.turn('boot');
  h.engine.setGoal(_condition);
  return h;
}

void main() {
  test(
    'AC1: a throwing verifier blocks, keeps the goal, records the code',
    () async {
      final h = await _boot(
        await Harness.start(
          goalVerifier: _ThrowingVerifier(StateError('boom')),
        ),
      );
      addTearDown(h.dispose);

      final result = await _check(h.engine);
      expect(result.error, isNull);
      expect(result.blocked, isTrue);
      expect(h.engine.session.goal, _condition);
      final record = _goalRecords(h).last;
      expect(record['verdict'], 'inconclusive');
      expect(record['code'], 'verifier_error');
      expect(record['verdictDetail'], containsPair('code', 'verifier_error'));
    },
  );

  test('AC1: Cancelled from the verifier still propagates', () async {
    final cancelVerifier = _ThrowingVerifier(const Cancelled('stop'));
    final h = await _boot(await Harness.start(goalVerifier: cancelVerifier));
    addTearDown(h.dispose);

    // An injected verifier that throws Cancelled is rethrown by the port;
    // _checkGoal does not swallow it.
    await expectLater(_check(h.engine), throwsA(isA<Cancelled>()));
    expect(h.engine.session.goal, _condition);
  });

  test(
    'AC3: five equivalent not_met gaps trip no_progress at the fifth',
    () async {
      final verifier = _ScriptedVerifier([
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['x fails', 'y fails'],
        ),
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['  y   fails ', 'x fails', 'y fails'],
        ),
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['x fails', 'y fails', 'y fails'],
        ),
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['y fails', 'x fails'],
        ),
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['x fails', 'y fails'],
        ),
      ]);
      final h = await _boot(await Harness.start(goalVerifier: verifier));
      addTearDown(h.dispose);

      for (var i = 0; i < 4; i++) {
        final result = await _check(h.engine);
        expect(result.blocked, isTrue, reason: 'check ${i + 1}');
        expect(h.engine.session.goal, _condition, reason: 'check ${i + 1}');
        expect(h.engine.session.notMetStreak, i + 1);
      }
      final blocking = await _check(h.engine);
      expect(blocking.blocked, isFalse);
      expect(h.engine.session.goal, isNull);
      final records = _goalRecords(h);
      expect(records.last, containsPair('failed', true));
      expect(records.last['reason'], startsWith('no_progress:'));
    },
  );

  test('AC3: a different gap fingerprint resets the streak to one', () async {
    final verifier = _ScriptedVerifier([
      const VerifierVerdict(VerdictKind.notMet, reason: 'r', gaps: ['x fails']),
      const VerifierVerdict(VerdictKind.notMet, reason: 'r', gaps: ['x fails']),
      const VerifierVerdict(VerdictKind.notMet, reason: 'r', gaps: ['z fails']),
    ]);
    final h = await _boot(await Harness.start(goalVerifier: verifier));
    addTearDown(h.dispose);

    await _check(h.engine);
    await _check(h.engine);
    expect(h.engine.session.notMetStreak, 2);
    await _check(h.engine);
    expect(h.engine.session.notMetStreak, 1);
    expect(h.engine.session.goal, _condition);
  });

  test('AC4: five inconclusive checks trip a failed end with a code', () async {
    final verifier = _ScriptedVerifier([
      const VerifierVerdict.inconclusive('boom', code: 'verifier_error'),
      const VerifierVerdict.inconclusive('late', code: 'timeout'),
      parseVerifierVerdict(''), // schema_error
      const VerifierVerdict.inconclusive('unknown', code: 'verifier_error'),
      const VerifierVerdict.inconclusive('late', code: 'timeout'),
    ]);
    final h = await _boot(await Harness.start(goalVerifier: verifier));
    addTearDown(h.dispose);

    for (var i = 0; i < 4; i++) {
      final result = await _check(h.engine);
      expect(result.blocked, isTrue, reason: 'check ${i + 1}');
      expect(result.error, isNull);
      expect(h.engine.session.goal, _condition);
      expect(h.engine.session.inconclusiveStreak, i + 1);
    }
    final blocking = await _check(h.engine);
    expect(blocking.blocked, isFalse);
    expect(h.engine.session.goal, isNull);
    final records = _goalRecords(h);
    expect(records.last, containsPair('failed', true));
    expect(records.last['reason'], contains('timeout:'));
  });

  test('AC4: switching goals and ending a goal clear the counters', () async {
    final verifier = _ScriptedVerifier([
      const VerifierVerdict.inconclusive('boom', code: 'verifier_error'),
      const VerifierVerdict.inconclusive('late', code: 'timeout'),
    ]);
    final h = await _boot(await Harness.start(goalVerifier: verifier));
    addTearDown(h.dispose);

    await _check(h.engine);
    expect(h.engine.session.inconclusiveStreak, 1);
    h.engine.setGoal('a different goal');
    expect(h.engine.session.inconclusiveStreak, 0);
    expect(h.engine.session.notMetStreak, 0);
    expect(h.engine.session.lastGapFingerprint, isNull);

    await _check(h.engine);
    expect(h.engine.session.inconclusiveStreak, 1);
    h.engine.session.goal = null;
    h.engine.setGoal('third goal');
    expect(h.engine.session.inconclusiveStreak, 0);
  });

  test('A11: not_met feedback carries the reason and each gap', () async {
    final verifier = _ScriptedVerifier([
      const VerifierVerdict(
        VerdictKind.notMet,
        reason: 'tests still fail',
        gaps: ['x fails', 'y fails'],
      ),
    ]);
    final h = await _boot(await Harness.start(goalVerifier: verifier));
    addTearDown(h.dispose);

    final result = await _check(h.engine);
    expect(result.blocked, isTrue);
    expect(result.reason, contains('tests still fail'));
    expect(result.reason, contains('- x fails'));
    expect(result.reason, contains('- y fails'));
  });
}

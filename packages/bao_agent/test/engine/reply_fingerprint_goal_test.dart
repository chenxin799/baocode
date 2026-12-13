import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

/// A verifier that counts its calls and answers from [verdicts], then
/// keeps answering the last one.
class _CountingVerifier implements GoalVerifierPort {
  _CountingVerifier(this.verdicts);

  final List<VerifierVerdict> verdicts;
  var calls = 0;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    return verdicts[calls - 1 < verdicts.length ? calls - 1 : verdicts.length - 1];
  }
}

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

const _notMet = VerifierVerdict(
  VerdictKind.notMet,
  reason: 'not yet',
  gaps: ['x'],
);

void main() {
  test('达上限断路: the same reply three times ends the goal without '
      'another verifier call', () async {
    final verifier = _CountingVerifier([_notMet]);
    final h = await Harness.start(goalVerifier: verifier);
    addTearDown(h.dispose);

    // The baseline check plus three identical replies: the replies after
    // the baseline are exact repeats 1, 2, 3 — the third breaks before
    // the verifier is asked again.
    h.model.script.addAll([
      Reply.text('still working on it'),
      Reply.text('still working on it'),
      Reply.text('still working on it'),
      Reply.text('still working on it'),
    ]);
    await h.turn('/goal finish the thing');

    expect(verifier.calls, 3);
    expect(h.engine.session.goal, isNull);
    final records = _goalRecords(h);
    expect(records.last, containsPair('failed', true));
    expect(records.last['reason'], startsWith('repeated_reply:'));
    expect(records.last['reason'], contains('3 times'));
  });

  test('计数器变化不误报: replies that move only in their numbers keep '
      'reaching the verifier', () async {
    final verifier = _CountingVerifier([
      _notMet,
      _notMet,
      const VerifierVerdict(VerdictKind.met, reason: 'saw it done'),
    ]);
    final h = await Harness.start(goalVerifier: verifier);
    addTearDown(h.dispose);

    h.model.script.addAll([
      Reply.text('已跑 80 分钟'),
      Reply.text('已跑 81 分钟'),
      Reply.text('已跑 82 分钟'),
    ]);
    await h.turn('/goal run for 90 minutes');

    // Every check reached the verifier; the third settled the goal.
    expect(verifier.calls, 3);
    expect(h.engine.session.goal, isNull);
    final records = _goalRecords(h);
    expect(records.last, containsPair('met', true));
    expect(records.last['reason'], isNot(startsWith('repeated_reply:')));
  });
}

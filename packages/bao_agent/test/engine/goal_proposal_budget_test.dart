import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/goal_contract.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/engine/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// A verifier answering from a queue, keeping what it was given and the
/// budget standing when it ran.
class _QueueVerifier implements GoalVerifierPort {
  _QueueVerifier(this.verdicts);

  final List<VerifierVerdict> verdicts;
  final kept = <String>[];
  AgentSession? session;
  GoalBudget? budgetAtVerify;
  int calls = 0;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    kept.add(evidence);
    budgetAtVerify = session?.goalBudget;
    return verdicts.removeAt(0);
  }
}

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

List<String> _toolNames(ModelRequest request) => [
  for (final tool in request.body['tools'] as List)
    (tool as Map)['name'] as String,
];

const _metVerdict = VerifierVerdict(VerdictKind.met, reason: 'saw it');

void main() {
  group('parseGoalBudget reads explicit numbers only', () {
    test('Chinese token, request and time limits, user-locked', () {
      final budget = parseGoalBudget(
        '写完报告，token 不超过 500 万，最多 20 次请求，2 小时内完成',
      );
      expect(budget.tokenBudget, 5000000);
      expect(budget.requestLimit, 20);
      expect(budget.activeSecondsLimit, 2 * 3600);
      expect(budget.userLockedTokenBudget, isTrue);
      expect(budget.userLockedRequestLimit, isTrue);
      expect(budget.userLockedActiveSecondsLimit, isTrue);
    });

    test('English limits: 5M tokens, at most requests, under hours', () {
      final budget = parseGoalBudget(
        'finish it with at most 5M tokens, at most 15 requests, '
        'within 30 minutes',
      );
      expect(budget.tokenBudget, 5000000);
      expect(budget.requestLimit, 15);
      expect(budget.activeSecondsLimit, 30 * 60);
    });

    test('a plain large token count and a bare request count', () {
      final budget = parseGoalBudget('keep it under 500000 tokens, 15 requests');
      expect(budget.tokenBudget, 500000);
      expect(budget.requestLimit, 15);
      expect(budget.activeSecondsLimit, isNull);
    });

    test('fuzzy words infer nothing', () {
      for (final text in [
        '尽快完成，尽量少用 token，快点想办法',
        'as soon as possible, keep token use low',
        'write 5 files in 3 folders quickly',
      ]) {
        final budget = parseGoalBudget(text);
        expect(budget.hasAny, isFalse, reason: text);
        expect(budget.tokenBudget, isNull, reason: text);
        expect(budget.requestLimit, isNull, reason: text);
        expect(budget.activeSecondsLimit, isNull, reason: text);
      }
    });
  });

  group('budget evaluation and model updates', () {
    test('every dimension spends, unlimited never does', () {
      final tokens = evaluateGoalBudget(
        const GoalBudget(tokenBudget: 1000),
        tokensUsed: 1000,
        requestsUsed: 0,
        activeSeconds: 0,
      );
      expect(tokens.exhaustedDimension, BudgetDimension.tokenBudget);

      final requests = evaluateGoalBudget(
        const GoalBudget(requestLimit: 3),
        tokensUsed: 0,
        requestsUsed: 3,
        activeSeconds: 0,
      );
      expect(requests.exhaustedDimension, BudgetDimension.requestLimit);

      final active = evaluateGoalBudget(
        const GoalBudget(activeSecondsLimit: 60),
        tokensUsed: 0,
        requestsUsed: 0,
        activeSeconds: 61,
      );
      expect(active.exhaustedDimension, BudgetDimension.activeSecondsLimit);

      final open = evaluateGoalBudget(
        null,
        tokensUsed: 1 << 40,
        requestsUsed: 1 << 20,
        activeSeconds: 1 << 30,
      );
      expect(open.exhausted, isFalse);
    });

    test('the token total is the full four-field口径', () {
      expect(
        totalTokensFromModelUsage({
          'm': {
            'inputTokens': 10,
            'outputTokens': 5,
            'cacheReadInputTokens': 7,
            'cacheCreationInputTokens': 3,
            'costUSD': 1.0,
          },
        }),
        25,
      );
    });

    test('a user-locked limit is kept against a model update', () {
      final (next, kept) = applyModelBudgetUpdate(
        const GoalBudget(
          tokenBudget: 5000000,
          userLockedTokenBudget: true,
        ),
        tokenBudget: 10,
        requestLimit: 7,
      );
      expect(kept, [BudgetDimension.tokenBudget]);
      expect(next.tokenBudget, 5000000);
      expect(next.userLockedTokenBudget, isTrue);
      expect(next.requestLimit, 7);
      expect(next.userLockedRequestLimit, isFalse);
    });
  });

  group('update_goal proposal flow', () {
    late Harness h;
    tearDown(() => h.dispose());

    test('offered only while a goal stands', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.add(Reply.text('hi'));
      await h.turn('say hi');
      expect(_toolNames(h.model.turns.single), isNot(contains('update_goal')));

      h.model.script.add(Reply.text('goal answer'));
      await h.turn('/goal finish the thing');
      expect(_toolNames(h.model.turns.last), contains('update_goal'));
      expect(h.engine.session.goal, isNull);
    });

    test('complete proposal locks tools, final goes to the verifier', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      final out = p.join(h.cwd, 'out.txt');
      h.model.script.addAll([
        Reply.tool('update_goal', {
          'status': 'complete',
          'summary': 'report written',
        }),
        Reply.text('Final reply: delivered $out, all files listed here.'),
      ]);
      await h.turn('/goal out.txt exists');

      expect(verifier.calls, 1);
      expect(h.model.turns, hasLength(2));
      final second = jsonEncode(h.model.turns[1].body['messages']);
      expect(second, contains('GOAL_COMPLETION_PROPOSED'));
      expect(second, contains('deliverable file path'));
      final results = jsonEncode(h.toolResults);
      expect(results, contains('must not'));
      expect(results, contains('verification has passed'));
      expect(h.engine.session.goal, isNull);
      expect(_goalRecords(h).last, containsPair('met', true));
    });

    test('a tool called after acceptance is refused, never run', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      final evil = p.join(h.cwd, 'evil.txt');
      h.model.script.addAll([
        Reply.tool('update_goal', {'status': 'complete', 'summary': 'done'}),
        Reply.tool('Write', {'file_path': evil, 'content': 'nope'}),
        Reply.text('Final reply with no more work.'),
      ]);
      await h.turn('/goal finish it');

      expect(h.model.turns, hasLength(3));
      expect(jsonEncode(h.toolResults), contains('GOAL_COMPLETION_PROPOSED'));
      expect(File(evil).existsSync(), isFalse);
      expect(_goalRecords(h).last, containsPair('met', true));
    });

    test('not_met resets the lock and work continues', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'missing x.txt',
          gaps: ['missing x.txt'],
        ),
        _metVerdict,
      ]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      final x = p.join(h.cwd, 'x.txt');
      h.model.script.addAll([
        Reply.tool('update_goal', {'status': 'complete', 'summary': 'done'}),
        Reply.text('Final one: all delivered.'),
        Reply.tool('Write', {'file_path': x, 'content': 'x'}),
        Reply.text('Final two: x.txt now written.'),
      ]);
      await h.turn('/goal x.txt exists');

      expect(verifier.calls, 2);
      expect(h.model.turns, hasLength(4));
      expect(h.file('x.txt'), 'x');
      expect(h.engine.session.goal, isNull);
      expect(_goalRecords(h).last, containsPair('met', true));
    });

    test('an empty final reply is retried once', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        Reply.tool('update_goal', {'status': 'complete', 'summary': 'done'}),
        Reply.text(''),
        Reply.text('The real final reply, delivered at last.'),
      ]);
      await h.turn('/goal finish it');

      expect(h.model.turns, hasLength(3));
      final third = jsonEncode(h.model.turns[2].body['messages']);
      expect(third, contains('final reply was empty'));
      expect(_goalRecords(h).last, containsPair('met', true));
    });

    test('a second empty final still ends through the verifier', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        Reply.tool('update_goal', {'status': 'complete', 'summary': 'done'}),
        Reply.text(''),
        Reply.text(''),
      ]);
      await h.turn('/goal finish it');

      expect(h.model.turns, hasLength(3));
      expect(_goalRecords(h).last, containsPair('met', true));
    });

    test('a blocked proposal ends the goal failed, unverified', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        Reply.tool('update_goal', {
          'status': 'blocked',
          'summary': 'waiting for the API key',
        }),
        Reply.text('Blocked: waiting for the API key.'),
      ]);
      await h.turn('/goal ship it');

      expect(verifier.calls, 0);
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last, containsPair('failed', true));
      expect(last['reason'], contains('blocked'));
      expect(last['reason'], contains('waiting for the API key'));
    });

    test('status mode reports the goal and its budget', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        Reply.tool('update_goal', {'mode': 'status'}),
        Reply.text('done answering'),
      ]);
      await h.turn('/goal write the report，最多 3 次请求');

      expect(jsonEncode(h.toolResults), contains('requestLimit 3'));
      expect(_goalRecords(h).last, containsPair('met', true));
    });
  });

  group('update_goal budget updates', () {
    late Harness h;
    tearDown(() => h.dispose());

    test('the user-stated token limit survives a model update', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        Reply.tool('update_goal', {
          'mode': 'update_budget',
          'tokenBudget': 10,
          'requestLimit': 7,
        }),
        Reply.text('done for now'),
      ]);
      await h.turn('/goal write the report，token 不超过 500 万');

      expect(jsonEncode(h.toolResults), contains('keptUserLimits'));
      expect(verifier.budgetAtVerify?.tokenBudget, 5000000);
      expect(verifier.budgetAtVerify?.userLockedTokenBudget, isTrue);
      expect(verifier.budgetAtVerify?.requestLimit, 7);
    });

    test('a limit the user did not state may be set by the model', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        Reply.tool('update_goal', {
          'mode': 'update_budget',
          'tokenBudget': 424242,
        }),
        Reply.text('done for now'),
      ]);
      await h.turn('/goal write the report');

      expect(verifier.budgetAtVerify?.tokenBudget, 424242);
      expect(verifier.budgetAtVerify?.userLockedTokenBudget, isFalse);
    });
  });

  group('budget exhaustion wraps up without tools', () {
    late Harness h;
    tearDown(() => h.dispose());

    Reply write(String name) => Reply.tool('Write', {
      'file_path': p.join(h.cwd, name),
      'content': name,
    });

    test('request limit: one tool-less wrap-up, goal budget-limited', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        write('a.txt'),
        write('b.txt'),
        Reply.text('Summary: a and b written; stopped at the request limit.'),
      ]);
      await h.turn('/goal write a.txt and b.txt，最多 2 次请求');

      expect(verifier.calls, 0);
      expect(h.model.turns, hasLength(3));
      expect(h.model.turns.last.body['tools'], isEmpty);
      expect(
        jsonEncode(h.model.turns.last.body['messages']),
        contains('request limit'),
      );
      expect(h.file('a.txt'), 'a.txt');
      expect(h.file('b.txt'), 'b.txt');
      expect(h.engine.session.goal, isNull);
      final last = _goalRecords(h).last;
      expect(last, containsPair('failed', true));
      expect(last, containsPair('met', false));
      expect(last['reason'], contains('budget_limited'));
      expect(last['reason'], contains('requestLimit'));
      expect(h.lastResult['result'], contains('Summary'));
    });

    test('token limit: wrap-up names the token budget', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      h.model.script.addAll([
        write('a.txt'),
        Reply.text('Summary: a written; stopped at the token budget.'),
      ]);
      await h.turn('/goal write a.txt，token 不超过 10');

      expect(verifier.calls, 0);
      expect(h.model.turns, hasLength(2));
      expect(h.model.turns.last.body['tools'], isEmpty);
      final last = _goalRecords(h).last;
      expect(last, containsPair('failed', true));
      expect(last['reason'], contains('tokenBudget'));
    });

    test('active-seconds limit, on an injected clock', () async {
      final verifier = _QueueVerifier([_metVerdict]);
      h = await Harness.start(goalVerifier: verifier);
      verifier.session = h.engine.session;
      var now = DateTime.now();
      h.engine.session.goalClock = () => now;
      h.onPermission = (request) async {
        now = now.add(const Duration(hours: 2));
        return {'behavior': 'allow', 'updatedInput': request['input']};
      };
      h.model.script.addAll([
        write('a.txt'),
        Reply.text('Summary: a written; stopped out of active time.'),
      ]);
      await h.turn('/goal write a.txt，60 秒内完成');

      expect(verifier.calls, 0);
      expect(h.model.turns, hasLength(2));
      expect(h.model.turns.last.body['tools'], isEmpty);
      expect(h.file('a.txt'), 'a.txt');
      final last = _goalRecords(h).last;
      expect(last, containsPair('failed', true));
      expect(last['reason'], contains('activeSecondsLimit'));
    });
  });
}

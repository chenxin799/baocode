import 'dart:convert';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/config/extensions.dart';
import 'package:bao_agent/src/engine/evidence_brief.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// A verifier that keeps the evidence it is given and answers [verdict].
class _Capturing implements GoalVerifierPort {
  _Capturing(this.verdict);

  final VerifierVerdict verdict;
  final kept = <String>[];

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    kept.add(evidence);
    return verdict;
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

const _met = '{"verdict": "met", "reason": "saw the file"}';

/// A [VerifierAgentRun] that answers [text].
VerifierAgentRun _answering(String text, {List<AgentDefinition>? seen}) => ({
  required AgentDefinition agent,
  required CancelToken cancel,
  required int maxTurns,
  required String prompt,
}) async {
  seen?.add(agent);
  return text;
};

void main() {
  group('/goal verifies through a bounded evidence brief', () {
    late Harness h;
    tearDown(() => h.dispose());

    test('the verifier is given the brief, not the raw transcript', () async {
      final verifier = _Capturing(
        const VerifierVerdict(VerdictKind.met, reason: 'ok'),
      );
      h = await Harness.start(goalVerifier: verifier);
      final file = p.join(h.cwd, 'out.txt');
      h.model.script.addAll([
        Reply.tool('Write', {'file_path': file, 'content': 'hello'}),
        Reply.text('Wrote out.txt, the goal is done.'),
      ]);
      await h.turn('/goal out.txt exists');

      expect(verifier.kept, hasLength(1));
      final brief = verifier.kept.single;
      expect(brief, contains('Files changed by write tools (1)'));
      expect(brief, contains(file));
      expect(brief, contains('Wrote out.txt, the goal is done.'));
      expect(brief, contains('Tool calls (1, 0 failed'));
      expect(brief.length, lessThanOrEqualTo(EvidenceBrief.defaultMaxChars));
      expect(h.engine.session.goal, isNull);
      expect(_goalRecords(h).last, containsPair('met', true));
    });

    test('a huge tool output cannot push the brief past its limit', () async {
      final verifier = _Capturing(
        const VerifierVerdict(VerdictKind.met, reason: 'ok'),
      );
      h = await Harness.start(
        goalVerifier: verifier,
        files: {'big.txt': List.filled(2000, 'line of text').join('\n')},
      );
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': p.join(h.cwd, 'big.txt')}),
        Reply.text('read it all'),
      ]);
      await h.turn('/goal read big.txt');

      expect(verifier.kept, hasLength(1));
      expect(
        verifier.kept.single.length,
        lessThanOrEqualTo(EvidenceBrief.defaultMaxChars),
      );
    });
  });

  group('SubagentGoalVerifier', () {
    test('runs the built-in verifier read-only and parses its verdict', () async {
      final seen = <AgentDefinition>[];
      final verifier = SubagentGoalVerifier(_answering(_met, seen: seen));
      final verdict = await verifier.verify('goal', 'a brief');

      expect(verdict.kind, VerdictKind.met);
      expect(verdict.reason, 'saw the file');
      final agent = seen.single;
      expect(agent.name, 'verifier');
      expect(agent.source, 'built-in');
      expect(
        agent.disallowedTools,
        containsAll(const ['Edit', 'Write', 'NotebookEdit', 'Agent']),
      );
      expect(agent.prompt, contains('JSON object only'));
      expect(SubagentGoalVerifier.isReadOnly(agent), isTrue);
    });

    test('the prompt carries the goal and the brief', () {
      final text = subagentGoalPrompt('ship it', 'BRIEF TEXT');
      expect(text, contains('ship it'));
      expect(text, contains('BRIEF TEXT'));
    });

    test('anything but a strict verdict is inconclusive', () async {
      for (final answer in [
        '',
        'VERDICT: PASS',
        'all good, goal met',
        '{"verdict": "met"}',
        '{"verdict": "maybe", "reason": "x"}',
      ]) {
        final verdict = await SubagentGoalVerifier(
          _answering(answer),
        ).verify('goal', 'a brief');
        expect(verdict.kind, VerdictKind.inconclusive, reason: answer);
        expect(verdict.code, 'schema_error', reason: answer);
        expect(verdict.allowsSettlement, isFalse, reason: answer);
      }
    });

    test('an error is verifier_error', () async {
      final verdict = await SubagentGoalVerifier(({
        required AgentDefinition agent,
        required CancelToken cancel,
        required int maxTurns,
        required String prompt,
      }) async => throw StateError('boom')).verify('goal', 'a brief');
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(verdict.code, 'verifier_error');
    });

    test('running out of time is a timeout, and stops the agent', () async {
      CancelToken? given;
      final verifier = SubagentGoalVerifier(
        ({
          required AgentDefinition agent,
          required CancelToken cancel,
          required int maxTurns,
          required String prompt,
        }) async {
          given = cancel;
          await cancel.whenCancelled;
          throw Cancelled(cancel.reason);
        },
        timeout: const Duration(milliseconds: 50),
      );
      final verdict = await verifier.verify('goal', 'a brief');
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(verdict.code, 'timeout');
      expect(given!.isCancelled, isTrue);
    });

    test('the caller cancelling still propagates', () async {
      final parent = CancelToken();
      final verifier = SubagentGoalVerifier(({
        required AgentDefinition agent,
        required CancelToken cancel,
        required int maxTurns,
        required String prompt,
      }) async {
        await cancel.whenCancelled;
        throw Cancelled(cancel.reason);
      });
      final pending = verifier.verify('goal', 'a brief', cancel: parent);
      parent.cancel('stop');
      await expectLater(pending, throwsA(isA<Cancelled>()));
    });

    test('no goal, no evidence, or a verifier that could write', () async {
      var runs = 0;
      Future<String> counted({
        required AgentDefinition agent,
        required CancelToken cancel,
        required int maxTurns,
        required String prompt,
      }) async {
        runs++;
        return _met;
      }

      final verifier = SubagentGoalVerifier(counted);
      expect((await verifier.verify(' ', 'brief')).code, 'no_goal');
      expect((await verifier.verify('goal', ' ')).code, 'empty_evidence');

      final writer = SubagentGoalVerifier(
        counted,
        agent: const AgentDefinition(
          name: 'verifier',
          description: 'd',
          prompt: 'p',
          source: 'built-in',
        ),
      );
      final verdict = await writer.verify('goal', 'brief');
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(verdict.code, 'verifier_error');
      expect(runs, 0);
    });

    test('the engine runs it as a read-only agent when asked to', () async {
      final h = await Harness.start(
        environment: {AgentEngine.goalVerifierEnv: 'subagent'},
        script: [Reply.text('Finished the work.'), Reply.text(_met)],
      );
      addTearDown(h.dispose);
      await h.turn('/goal the work is finished');

      expect(h.model.turns, hasLength(2));
      final tools = _toolNames(h.model.turns[1]);
      expect(tools, isNotEmpty);
      for (final writer in ['Edit', 'Write', 'NotebookEdit', 'Agent']) {
        expect(tools, isNot(contains(writer)));
      }
      final prompt = jsonEncode(h.model.turns[1].body['messages']);
      expect(prompt, contains('the work is finished'));
      expect(prompt, contains('Finished the work.'));
      expect(h.engine.session.goal, isNull);
      expect(_goalRecords(h).last, containsPair('met', true));
    });
  });

  group('max_turns ends with a tool-less wrap-up', () {
    late Harness h;
    tearDown(() => h.dispose());

    Reply write(String name) => Reply.tool('Write', {
      'file_path': p.join(h.cwd, name),
      'content': name,
    });

    test('the turn limit in mid-work asks once, without tools', () async {
      h = await Harness.start(maxTurns: 2);
      h.model.script.addAll([
        write('a.txt'),
        write('b.txt'),
        Reply.text('Done: a and b. Not done: c. Next: write c.'),
      ]);
      await h.turn('write the files');

      expect(h.model.turns, hasLength(3));
      final last = h.model.turns.last;
      expect(last.body['tools'], isEmpty);
      expect(jsonEncode(last.body['messages']), contains('turn limit'));
      final result = h.lastResult;
      expect(result['subtype'], 'error_max_turns');
      expect(result['result'], 'Done: a and b. Not done: c. Next: write c.');
      // The requests before it had their tools.
      expect(h.model.turns.first.body['tools'], isNotEmpty);
      expect(h.file('a.txt'), 'a.txt');
      expect(h.file('b.txt'), 'b.txt');
    });

    test('a model that calls a tool all the same is not asked again', () async {
      h = await Harness.start(maxTurns: 1);
      h.model.script.addAll([write('a.txt'), write('late.txt')]);
      await h.turn('write the files');

      expect(h.model.turns, hasLength(2));
      expect(h.lastResult['subtype'], 'error_max_turns');
      expect(h.model.script, isEmpty);
    });

    test('a turn that ended in words has no wrap-up', () async {
      h = await Harness.start(maxTurns: 1);
      h.model.script.add(Reply.text('Just an answer.'));
      await h.turn('say something');

      expect(h.model.turns, hasLength(1));
      expect(h.lastResult['subtype'], 'success');
      expect(h.lastResult['result'], 'Just an answer.');
    });

    test('without a limit nothing changes', () async {
      h = await Harness.start();
      h.model.script.addAll([write('a.txt'), Reply.text('all done')]);
      await h.turn('write it');

      expect(h.model.turns, hasLength(2));
      for (final request in h.model.turns) {
        expect(request.body['tools'], isNotEmpty);
      }
      expect(h.lastResult['subtype'], 'success');
    });
  });
}

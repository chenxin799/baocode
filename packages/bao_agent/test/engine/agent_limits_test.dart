import 'dart:convert';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/tools/agent_tool.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

void main() {
  Harness? h;

  tearDown(() async => h?.dispose());

  /// Whether [request]'s first message says [marker]: a subagent's task,
  /// or a task-notification starting a turn of the main agent's.
  bool firstHas(ModelRequest request, String marker) =>
      jsonEncode((request.body['messages'] as List).first).contains(marker);

  Future<void> until(
    bool Function() test, {
    String reason = 'condition',
  }) async {
    for (var i = 0; i < 300 && !test(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(test(), isTrue, reason: reason);
  }

  test('the limit parses from its setting, defaulting to 4', () {
    expect(AgentTool.defaultMaxConcurrent, 4);
    expect(AgentTool.limitOfValue(null), 4);
    expect(AgentTool.limitOfValue(0), 4);
    expect(AgentTool.limitOfValue(-2), 4);
    expect(AgentTool.limitOfValue(2), 2);
    expect(AgentTool.limitOfValue('3'), 3);
    expect(AgentTool.limitOfValue('many'), 4);
  });

  test('past the limit a background launch queues and the next is refused '
      'with the count; a foreground one is refused too; the queued one '
      'starts when a place frees', () async {
    h = await Harness.start(settings: {'subagentMaxConcurrent': 1});
    final seen = <String>[];
    final aReplies = [
      Reply.tool('Bash', {
        'command': 'sleep 3',
        'description': 'Hold the place',
      }),
      Reply.text('A done'),
    ];
    h!.model.route = (request) {
      if (firstHas(request, '<task-notification>')) {
        return Reply.text('noted');
      }
      if (firstHas(request, 'SUB-A:')) {
        seen.add('A');
        return aReplies.removeAt(0);
      }
      if (firstHas(request, 'SUB-B:')) {
        seen.add('B');
        return Reply.text('B done');
      }
      if (firstHas(request, 'SUB-C:')) {
        seen.add('C');
        return Reply.text('C should not run');
      }
      if (firstHas(request, 'SUB-D:')) {
        seen.add('D');
        return Reply.text('D should not run');
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'A',
        'prompt': 'SUB-A: a',
        'run_in_background': true,
      }, id: 'toolu_a'),
      Reply.tool('Agent', {
        'description': 'B',
        'prompt': 'SUB-B: b',
        'run_in_background': true,
      }, id: 'toolu_b'),
      Reply.tool('Agent', {
        'description': 'C',
        'prompt': 'SUB-C: c',
        'run_in_background': true,
      }, id: 'toolu_c'),
      Reply.tool('Agent', {
        'description': 'D',
        'prompt': 'SUB-D: d',
        'run_in_background': false,
      }, id: 'toolu_d'),
      Reply.text('ok'),
    ]);
    await h!.turn('go');

    Map resultOf(String id) =>
        h!.toolResults.firstWhere((r) => r['tool_use_id'] == id);
    final a = resultOf('toolu_a');
    expect(a['is_error'], isNot(isTrue));
    expect((a['tool_use_result'] as Map)['status'], 'async_launched');

    final b = resultOf('toolu_b');
    expect(b['is_error'], isNot(isTrue));
    expect('${b['content']}', contains('queued'));
    final bFields = b['tool_use_result'] as Map;
    expect(bFields['queued'], isTrue);
    expect(bFields['active'], 2);
    expect(bFields['limit'], 1);

    final cRejection = resultOf('toolu_c');
    expect(cRejection['is_error'], isTrue);
    expect('${cRejection['content']}', contains('active 2/1'));
    final cFields = cRejection['tool_use_result'] as Map;
    expect(cFields['active'], 2);
    expect(cFields['running'], 1);
    expect(cFields['queued'], 1);
    expect(cFields['limit'], 1);

    final dRejection = resultOf('toolu_d');
    expect(dRejection['is_error'], isTrue);
    expect('${dRejection['content']}', contains('active 2/1'));
    expect('${dRejection['content']}', contains('background'));

    // B was queued, not started, while A held the only place.
    expect(seen, isNot(contains('B')));

    await until(() => seen.contains('B'), reason: 'queued B starts');
    await until(
      () =>
          h!
              .of('system', 'task_notification')
              .where((m) => m['status'] == 'completed')
              .length >=
          2,
      reason: 'A and the queued B both reported',
    );
    expect(seen, isNot(contains('C')));
    expect(seen, isNot(contains('D')));
  });

  test('a resumed agent counts against the limit: queued behind a running '
      'one, and refused past the queue', () async {
    h = await Harness.start(settings: {'subagentMaxConcurrent': 1});
    var aRuns = 0;
    final aReplies = [Reply.text('answer A'), Reply.text('answer A again')];
    final bReplies = [
      Reply.tool('Bash', {
        'command': 'sleep 3',
        'description': 'Hold the place',
      }),
      Reply.text('B done'),
    ];
    var cSeen = false;
    h!.model.route = (request) {
      if (firstHas(request, '<task-notification>')) {
        return Reply.text('noted');
      }
      if (firstHas(request, 'SUB-A:')) {
        aRuns++;
        return aReplies.removeAt(0);
      }
      if (firstHas(request, 'SUB-B:')) {
        return bReplies.removeAt(0);
      }
      if (firstHas(request, 'SUB-C:')) {
        cSeen = true;
        return Reply.text('C should not run');
      }
      return null;
    };
    // A runs in the foreground and finishes: its place is free.
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'A',
        'prompt': 'SUB-A: first',
        'run_in_background': false,
      }, id: 'toolu_first'),
      Reply.text('ok'),
    ]);
    await h!.turn('ask');
    final agentId =
        (h!.toolResults.single['tool_use_result'] as Map)['agentId'] as String;

    // B holds the only place (sleeping in the background). Resuming A
    // queues behind it; a further background launch is refused.
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'B',
        'prompt': 'SUB-B: b',
        'run_in_background': true,
      }, id: 'toolu_b'),
      Reply.tool('SendMessage', {
        'to': agentId,
        'summary': 'again',
        'message': 'resume A please',
      }, id: 'toolu_resume'),
      Reply.tool('Agent', {
        'description': 'C',
        'prompt': 'SUB-C: c',
        'run_in_background': true,
      }, id: 'toolu_c'),
      Reply.text('ok'),
    ]);
    await h!.turn('again');

    Map resultOf(String id) =>
        h!.toolResults.firstWhere((r) => r['tool_use_id'] == id);
    final resumed = resultOf('toolu_resume');
    expect(resumed['is_error'], isNot(isTrue));
    expect('${resumed['content']}', contains('queued'));
    expect((resumed['tool_use_result'] as Map)['queued'], isTrue);
    // Still only B has run: the resume waits its turn.
    expect(aRuns, 1);

    final cRejection = resultOf('toolu_c');
    expect(cRejection['is_error'], isTrue);
    expect('${cRejection['content']}', contains('active 2/1'));

    await until(() => aRuns == 2, reason: 'resumed A runs once B ends');
    expect(cSeen, isFalse);
  });
}

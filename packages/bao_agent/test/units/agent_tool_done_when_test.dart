import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/tools/agent_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  test('Agent tool exposes done_when and user_words in its schema', () {
    const tool = AgentTool();
    final properties = (tool.inputSchema['properties'] as Map).cast<String, Object?>();
    expect(properties, containsPair('done_when', anything));
    expect(properties, containsPair('user_words', anything));

    // A check-bearing item carries the four kinds and rejects unknown keys.
    final doneWhen = properties['done_when'] as Map;
    final variants = (doneWhen['items'] as Map)['oneOf'] as List;
    expect(variants, hasLength(2));
    final object = variants[1] as Map;
    expect(object['additionalProperties'], isFalse);
    final check = (object['properties'] as Map)['check'] as Map;
    expect(check['additionalProperties'], isFalse);
    final kind = (check['properties'] as Map)['kind'] as Map;
    expect(
      kind['enum'],
      orderedEquals(['file_exists', 'contains', 'not_contains', 'heading']),
    );
  });

  group('done_when loop', () {
    Harness? h;
    tearDown(() async => h?.dispose());

    bool firstHas(ModelRequest request, String marker) =>
        jsonEncode((request.body['messages'] as List).first).contains(marker);

    Map resultOf(String id) =>
        h!.toolResults.firstWhere((r) => r['tool_use_id'] == id);

    test('subagent first task carries done_when and user_words reminders',
        () async {
      h = await Harness.start();
      String? seen;
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-INJECT:')) return null;
        seen ??= jsonEncode((request.body['messages'] as List).first);
        return Reply.text('sub done');
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-INJECT: do it',
          'subagent_type': 'general-purpose',
          'run_in_background': false,
          'done_when': [
            {
              'text': 'out has ok',
              'check': {
                'kind': 'contains',
                'file': 'out.txt',
                'all': ['ok'],
              },
            },
            'plain criterion',
          ],
          'user_words': 'please do exactly this',
        }, id: 'toolu_agent_inject'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');

      expect(seen, isNotNull);
      expect(
        seen,
        contains('<system-reminder>The user\'s words, quoted verbatim: '
            'please do exactly this</system-reminder>'),
      );
      expect(seen, contains('<system-reminder>Acceptance criteria'));
      expect(seen, contains('- out has ok'));
      expect(seen, contains('- plain criterion'));
    });

    test('machine precheck failure sets isError and asks to fix the items',
        () async {
      h = await Harness.start();
      final out = p.join(h!.cwd, 'out.txt');
      final replies = <Reply>[
        Reply.tool('Write', {'file_path': out, 'content': 'alpha'}),
        Reply.text('wrote it'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-FAIL:')) return null;
        return replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'checker',
          'prompt': 'SUB-FAIL: write out.txt',
          'run_in_background': false,
          'done_when': [
            {
              'text': 'out has delta',
              'check': {
                'kind': 'contains',
                'file': 'out.txt',
                'all': ['delta'],
              },
            },
          ],
        }, id: 'toolu_agent_fail'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');

      final result = resultOf('toolu_agent_fail');
      expect(result['is_error'], isTrue);
      expect('${result['content']}', contains('未通过，请修复以下项'));
      final fields = result['tool_use_result'] as Map;
      expect(fields['done_when_failed'], isTrue);
      expect(fields['failed_criteria'], contains('out has delta'));
      final rows = fields['done_when_results'] as List;
      expect(rows, hasLength(1));
      expect((rows.single as Map)['passed'], isFalse);
    });

    test('delivered files feed the check and the precheck scope', () async {
      h = await Harness.start();
      final out = p.join(h!.cwd, 'sub', 'out.txt');
      final replies = <Reply>[
        Reply.tool('Write', {'file_path': out, 'content': 'alpha beta'}),
        Reply.text('wrote it'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-DELIVER:')) return null;
        return replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'deliverer',
          'prompt': 'SUB-DELIVER: write sub/out.txt',
          'run_in_background': false,
          'done_when': [
            {
              'text': 'out has alpha',
              'check': {
                'kind': 'contains',
                'file': 'out.txt',
                'all': ['alpha'],
              },
            },
          ],
        }, id: 'toolu_agent_deliver'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');

      final result = resultOf('toolu_agent_deliver');
      expect(result['is_error'], isNot(isTrue));
      final fields = result['tool_use_result'] as Map;
      expect(fields['done_when_failed'], isFalse);
      expect(fields['failed_criteria'], isEmpty);
      final rows = fields['done_when_results'] as List;
      expect(rows, hasLength(1));
      final row = rows.single as Map;
      expect(row['passed'], isTrue);
      expect(row['unchecked'], isNot(isTrue));
      expect(
        '${fields['done_when_precheck']}',
        contains('light delivery: 1 file(s)'),
      );
    });

    test('worktree subagent checks resolve against the worktree path',
        () async {
      h = await Harness.start(files: {'seed.txt': 'seed'});
      for (final args in [
        ['init', '-q', '-b', 'main'],
        ['-c', 'user.email=t@t', '-c', 'user.name=t', 'add', '.'],
        ['-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'one'],
      ]) {
        expect(
          Process.runSync('git', args, workingDirectory: h!.cwd).exitCode,
          0,
        );
      }
      final replies = <Reply>[
        Reply.tool('Write', {'file_path': 'wt.txt', 'content': 'wt-ok'}),
        Reply.text('wrote in worktree'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-WT:')) return null;
        return replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worktree worker',
          'prompt': 'SUB-WT: write wt.txt',
          'run_in_background': false,
          'isolation': 'worktree',
          'done_when': [
            {
              'text': 'wt has ok',
              'check': {
                'kind': 'contains',
                'file': 'wt.txt',
                'all': ['wt-ok'],
              },
            },
          ],
        }, id: 'toolu_agent_wt'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');

      final result = resultOf('toolu_agent_wt');
      expect(result['is_error'], isNot(isTrue));
      final fields = result['tool_use_result'] as Map;
      expect(fields['worktree_path'], isNotNull);
      final rows = fields['done_when_results'] as List;
      expect(rows, hasLength(1));
      final row = rows.single as Map;
      expect(row['passed'], isTrue);
      expect(row['unchecked'], isNot(isTrue));
    });

    test('output reuses the DoneCheckResult computed when the agent ended',
        () async {
      h = await Harness.start();
      h!.model.script.add(Reply.text('ready'));
      await h!.turn('boot');
      final session = h!.engine.session;
      final out = p.join(h!.cwd, 'out.txt');
      final replies = <Reply>[
        Reply.tool('Write', {'file_path': out, 'content': 'alpha'}),
        Reply.text('wrote it'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-REUSE:')) return null;
        return replies.removeAt(0);
      };
      final task = session.tasks.registerAgent(
        description: 'reuse',
        agentId: 'a-reuse',
        toolUseId: 'toolu_reuse',
        agentType: 'general-purpose',
        background: false,
      );
      final job = SubagentJob(
        session: session,
        agent: session.agentDefinitions.first,
        agentId: 'a-reuse',
        description: 'reuse',
        prompt: 'SUB-REUSE: write out.txt',
        model: session.resolvedModel,
        toolUseId: 'toolu_reuse',
        parentReads: session.mainRun.readFiles.copy(),
        doneWhen: parseDoneWhen([
          {
            'text': 'out has alpha',
            'check': {
              'kind': 'contains',
              'file': 'out.txt',
              'all': ['alpha'],
            },
          },
        ]),
        checkCwd: h!.cwd,
      );
      final outcome = await job.start(task, job.prompt);
      expect(File(out).existsSync(), isTrue);
      // Change the file after the agent ended: output must reuse start's
      // check result, not read the file again.
      File(out).writeAsStringSync('changed');
      final output = outcome.output(job);
      expect(output.isError, isFalse);
      final fields = output.result as Map;
      expect(fields['done_when_failed'], isFalse);
      final rows = fields['done_when_results'] as List;
      expect(rows, hasLength(1));
      final row = rows.single as Map;
      expect(row['passed'], isTrue);
      expect('${fields['done_when_precheck']}', contains('do not re-judge'));
    });
  });
}

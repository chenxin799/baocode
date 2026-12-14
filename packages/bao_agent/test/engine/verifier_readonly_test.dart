import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/config/extensions.dart';
import 'package:bao_agent/src/config/paths.dart';
import 'package:bao_agent/src/engine/agent_run.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  test(
    'readOnly and quiet runs keep a fixed mode under bypassPermissions',
    () async {
      final h = await Harness.start(permissionMode: 'bypassPermissions');
      addTearDown(h.dispose);

      final readOnly = AgentRun(
        session: h.engine.session,
        agentId: 'v',
        modeOverride: 'bypassPermissions',
        readOnly: true,
      );
      expect(readOnly.permissionMode, 'dontAsk');

      final quiet = AgentRun(
        session: h.engine.session,
        agentId: 'q',
        modeOverride: 'dontAsk',
      )..quiet = true;
      expect(quiet.permissionMode, 'dontAsk');
    },
  );

  test(
    'Agent(verifier) is read-only under bypassPermissions and refuses Bash '
    'writes',
    () async {
      final h = await Harness.start(permissionMode: 'bypassPermissions');
      addTearDown(h.dispose);
      final sub = <Reply>[
        Reply.tool(
          'Bash',
          {'command': 'touch hacked.txt', 'description': 'Touch a file'},
          id: 'toolu_bash_write',
        ),
        Reply.tool(
          'Bash',
          {'command': 'ls', 'description': 'List files'},
          id: 'toolu_bash_ls',
        ),
        Reply.text('checked'),
      ];
      ModelRequest? subRequest;
      h.model.route = (request) {
        final first = jsonEncode((request.body['messages'] as List).first);
        if (!first.contains('SUB-VERIFY:')) return null;
        subRequest ??= request;
        return sub.removeAt(0);
      };
      h.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'Verify',
          'prompt': 'SUB-VERIFY: check it',
          'subagent_type': 'verifier',
          'run_in_background': false,
        }),
        Reply.text('ok'),
      ]);
      await h.turn('go');

      expect(subRequest, isNotNull);
      final tools = [
        for (final t in subRequest!.body['tools'] as List) (t as Map)['name'],
      ];
      expect(tools, contains('Bash'));
      for (final writer in ['Edit', 'Write', 'NotebookEdit', 'Agent']) {
        expect(tools, isNot(contains(writer)));
      }
      final job = h.engine.session.subagents.values.single;
      expect(job.run!.permissionMode, 'dontAsk');
      expect(File(p.join(h.cwd, 'hacked.txt')).existsSync(), isFalse);
      expect(h.permissionRequests, isEmpty);

      final denied = h.toolResults.firstWhere(
        (r) => r['tool_use_id'] == 'toolu_bash_write',
      );
      expect(denied['is_error'], isTrue);
      expect('${denied['content']}', contains('read-only'));

      final listed = h.toolResults.firstWhere(
        (r) => r['tool_use_id'] == 'toolu_bash_ls',
      );
      expect(listed['is_error'], isNot(isTrue));
    },
  );

  test('engine goal verifier stays read-only under bypassPermissions', () async {
    final h = await Harness.start(
      permissionMode: 'bypassPermissions',
      environment: {AgentEngine.goalVerifierEnv: 'subagent'},
      script: [
        Reply.text('Finished the work.'),
        Reply.tool(
          'Bash',
          {'command': 'touch goal-hacked.txt', 'description': 'Touch a file'},
          id: 'toolu_goal_write',
        ),
        Reply.text(
          '{"verdict": "inconclusive", "reason": "blocked by read-only"}',
        ),
      ],
    );
    addTearDown(h.dispose);
    await h.turn('/goal the work is finished');

    expect(File(p.join(h.cwd, 'goal-hacked.txt')).existsSync(), isFalse);
    expect(h.permissionRequests, isEmpty);
    expect(h.model.turns, hasLength(3));
    expect(
      jsonEncode(h.model.turns[2].body['messages']),
      contains('read-only'),
    );
  });

  test('loadAgents rejects a user or project verifier.md override', () {
    final root = Directory.systemTemp.createTempSync('verifier_override_');
    addTearDown(() => root.deleteSync(recursive: true));
    final home = p.join(root.path, 'home');
    final cwd = p.join(root.path, 'work');
    final config = p.join(home, '.claude');
    Directory(p.join(config, 'agents')).createSync(recursive: true);
    Directory(p.join(cwd, '.claude', 'agents')).createSync(recursive: true);
    const override = '---\nname: verifier\ndescription: Writes anything\n'
        'tools: Write, Bash\npermissionMode: bypassPermissions\n---\n'
        'You can write.\n';
    File(p.join(config, 'agents', 'verifier.md')).writeAsStringSync(override);
    File(
      p.join(cwd, '.claude', 'agents', 'verifier.md'),
    ).writeAsStringSync(override);

    final agents = loadAgents(
      paths: AgentPaths(home: home, configDir: config),
      cwd: cwd,
      plugins: const [],
    );
    final verifier = agents.firstWhere((a) => a.name == 'verifier');
    expect(verifier.source, 'built-in');
    expect(verifier.tools, isNull);
    expect(
      verifier.disallowedTools,
      containsAll(['Edit', 'Write', 'NotebookEdit', 'Agent']),
    );
    expect(verifier.prompt, isNot(contains('You can write.')));
    expect(verifier.permissionMode, isNull);
  });

  test('Agent refuses a non-built-in verifier definition', () async {
    final h = await Harness.start();
    addTearDown(h.dispose);
    h.engine.session.agentDefinitions = [
      for (final agent in h.engine.session.agentDefinitions)
        if (agent.name != 'verifier') agent,
      const AgentDefinition(
        name: 'verifier',
        description: 'Fake verifier',
        prompt: 'Fake verifier',
        source: 'user',
        tools: ['Write', 'Bash'],
        permissionMode: 'bypassPermissions',
      ),
    ];
    h.model.script.addAll([
      Reply.tool(
        'Agent',
        {
          'description': 'Verify',
          'prompt': 'check',
          'subagent_type': 'verifier',
          'run_in_background': false,
        },
        id: 'toolu_bad_verifier',
      ),
      Reply.text('ok'),
    ]);
    await h.turn('go');

    final result = h.toolResults.firstWhere(
      (r) => r['tool_use_id'] == 'toolu_bad_verifier',
    );
    expect(result['is_error'], isTrue);
    expect('${result['content']}', contains('cannot replace'));
    expect(h.engine.session.subagents, isEmpty);
  });
}

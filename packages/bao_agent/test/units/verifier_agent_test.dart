import 'dart:io';

import 'package:bao_agent/src/config/extensions.dart';
import 'package:bao_agent/src/config/paths.dart';
import 'package:bao_agent/src/prompts/system_prompt.dart';
import 'package:bao_agent/src/tools/agent_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

AgentDefinition? builtIn(String name) {
  for (final agent in builtInAgents) {
    if (agent.name == name) return agent;
  }
  return null;
}

void main() {
  group('verifier built-in agent', () {
    test('exists, is built-in, inherits the model and is read-only', () {
      final verifier = builtIn('verifier');
      expect(verifier, isNotNull);
      expect(verifier!.source, 'built-in');
      expect(verifier.model, 'inherit');
      expect(
        verifier.disallowedTools,
        orderedEquals(const [
          'Agent',
          'ExitPlanMode',
          'Edit',
          'Write',
          'NotebookEdit',
        ]),
      );
      // No other write capability sneaks into the definition.
      expect(verifier.tools, isNull);
      expect(verifier.permissionMode, isNull);
      expect(
        verifier.toolsLabel,
        'All tools except Agent, ExitPlanMode, Edit, Write, NotebookEdit',
      );
    });

    test('prompt carries the mismatch gate, verdicts and evidence rules', () {
      final prompt = builtIn('verifier')!.prompt.toLowerCase();
      expect(prompt, contains('role_mismatch'));
      expect(prompt, contains('verdict: pass | fail | partial'));
      expect(prompt, contains('partial'));
      for (final keyword in [
        'acceptance criteria',
        'evidence',
        'confirmed',
        'hypothesis',
        'line numbers',
        'permission',
        'failure paths',
      ]) {
        expect(prompt, contains(keyword), reason: 'missing $keyword');
      }
    });

    test('built-in roles other than verifier are unchanged', () {
      expect(
        builtInAgents.map((a) => a.name).toList(),
        orderedEquals([
          'general-purpose',
          'claude',
          'Explore',
          'Plan',
          'verifier',
        ]),
      );
      final explore = builtIn('Explore')!;
      final plan = builtIn('Plan')!;
      final general = builtIn('general-purpose')!;
      final claude = builtIn('claude')!;
      expect(general.disallowedTools, isEmpty);
      expect(claude.disallowedTools, isEmpty);
      expect(explore.prompt, contains('You search codebases for a coding agent'));
      expect(plan.prompt, contains('You plan software changes'));
      expect(explore.disallowedTools, isNotEmpty);
      expect(plan.disallowedTools, isNotEmpty);
      expect(general.toJson()['name'], 'general-purpose');
      expect(claude.toJson()['name'], 'claude');
    });
  });

  test('loadAgents lists verifier in the agentTypesSection lines', () {
    final root = Directory.systemTemp.createTempSync('verifier_agents_');
    addTearDown(() => root.deleteSync(recursive: true));
    final cwd = p.join(root.path, 'work');
    Directory(cwd).createSync(recursive: true);
    final agents = loadAgents(
      paths: AgentPaths(
        home: p.join(root.path, 'home'),
        configDir: p.join(root.path, 'home', '.claude'),
      ),
      cwd: cwd,
      plugins: const [],
    );
    final lines = [
      for (final agent in agents)
        '- ${agent.name}: ${agent.description} (Tools: ${agent.toolsLabel})',
    ];
    final section = agentTypesSection(lines);
    expect(section, contains('- verifier: '));
    expect(
      section,
      contains('All tools except Agent, ExitPlanMode, Edit, Write, NotebookEdit'),
    );
    expect(section, contains('- Explore: '));
  });

  test('Agent tool routes judgment work to verifier, not Explore', () {
    final description = const AgentTool().description;
    expect(description, contains('verifier'));
    expect(description, contains('Explore'));
    final routingLine = description
        .split('\n')
        .firstWhere((line) => line.contains('verifier'));
    for (final fragment in [
      'Reviews',
      'audits',
      'acceptance',
      'judgments',
      'read-only',
      'not Explore',
    ]) {
      expect(
        routingLine.toLowerCase(),
        contains(fragment.toLowerCase()),
        reason: 'routing note missing $fragment',
      );
    }
  });
}

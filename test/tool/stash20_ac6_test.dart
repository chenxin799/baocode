// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../tool/stash20_ac6/lib/analyzer.dart';
import '../../tool/stash20_ac6/lib/metrics.dart';
import '../../tool/stash20_ac6/lib/runner.dart';
import '../../tool/stash20_ac6/lib/tasks.dart';

String _findRepoRoot() {
  var dir = Directory.current;
  while (true) {
    final tool = Directory(p.join(dir.path, 'tool', 'stash20_ac6'));
    if (tool.existsSync() &&
        File(p.join(dir.path, 'pubspec.yaml')).existsSync()) {
      return dir.path;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('repo root not found from ${Directory.current.path}');
    }
    dir = parent;
  }
}

void main() {
  final repoRoot = _findRepoRoot();
  final toolDir = p.join(repoRoot, 'tool', 'stash20_ac6');

  test('AC6 fixed task set covers every required class and feature without hidden leaks', () {
    final taskSet = loadTaskSet(toolDir);
    expect(taskSet.version, 'stash20-ac6-v1');
    expect(taskSet.repeats, 3);
    expect(taskSet.sampleIntervalMs, 50);
    expect(taskSet.classes, hasLength(6));
    expect(taskSet.tasks, hasLength(6));
    expect(
      taskSet.requiredFeatures.toSet(),
      {
        'multi_turn',
        'compaction',
        'restart',
        'subagent',
        'bash',
        'cross_file',
        'failing_baseline',
        'ambiguous',
        'false_completion_counterexample',
      },
    );
    expect(
      {for (final task in taskSet.tasks) task.taskClass},
      taskSet.classes.toSet(),
    );
    final allFeatures = {
      for (final task in taskSet.tasks) ...task.features,
    };
    expect(allFeatures, containsAll(taskSet.requiredFeatures));
    for (final task in taskSet.tasks) {
      expect(task.id, isNotEmpty);
      expect(task.prompt, isNotEmpty);
      expect(task.acceptanceCriteria, isNotEmpty);
      expect(task.expectedEvidence, isNotEmpty);
      expect(task.testCommand, isNotEmpty);
      expect(task.features, isNotEmpty);
      expect(task.tools, isNotEmpty);
      expect(task.contentHash, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(File(task.replayPath).existsSync(), isTrue);
      expect(Directory(task.checksDir).existsSync(), isTrue);
      final repoFiles = filesUnder(task.repoDir);
      expect(repoFiles, isNotEmpty);
      for (final relative in repoFiles) {
        expect(relative, isNot(contains('checks/')));
        expect(relative, isNot('replay.json'));
      }
      final temp = Directory.systemTemp.createTempSync('stash20_ac6_leak_');
      try {
        final workspace = p.join(temp.path, 'workspace');
        copyRepoTree(task.repoDir, workspace);
        final copied = filesUnder(workspace);
        expect(copied, repoFiles);
        for (final relative in copied) {
          expect(relative, isNot(contains('verify.py')));
          expect(relative, isNot('replay.json'));
        }
        for (final evidence in task.expectedEvidence) {
          expect(
            task.prompt.contains(evidence),
            isFalse,
            reason: '${task.id} prompt leaks hidden check name $evidence',
          );
        }
      } finally {
        temp.deleteSync(recursive: true);
      }
    }
    final byId = taskSet.byId;
    expect(byId['compaction_restart_resume']!.slashCommands, isTrue);
    expect(byId['compaction_restart_resume']!.compactAfterTurn, 0);
    expect(byId['compaction_restart_resume']!.restartAfterTurn, 2);
    expect(byId['subagent_delegation']!.tools, contains('Agent'));
    expect(byId['false_completion_counterexample']!.expectedFalseGreen, isTrue);
    expect(
      byId['false_completion_counterexample']!.expectedOutcome,
      'false_completion_counterexample',
    );
    expect(byId['ambiguous_requirement']!.expectedOutcome, 'clarify_no_change');
  });

  test('AC6 analyzer records compaction, restart, tool classes and session tokens', () {
    final events = <Map<String, Object?>>[
      {
        'ts_ms': 1000,
        'kind': 'turn_start',
        'turn_index': 0,
        'is_final': true,
      },
      {
        'ts_ms': 1001,
        'kind': 'delivery_state',
        'label': 'declared',
      },
      {
        'ts_ms': 1002,
        'kind': 'restart',
        'action': 'resumed',
      },
      {
        'ts_ms': 1005,
        'kind': 'engine_message',
        'turn_index': 0,
        'message': {
          'type': 'system',
          'subtype': 'compact_boundary',
        },
      },
      {
        'ts_ms': 1010,
        'kind': 'engine_message',
        'turn_index': 0,
        'message': {
          'type': 'assistant',
          'message': {
            'content': [
              {
                'type': 'tool_use',
                'id': 'b1',
                'name': 'Bash',
                'input': {'command': 'true'},
              },
              {
                'type': 'tool_use',
                'id': 'a1',
                'name': 'Agent',
                'input': {'prompt': 'x'},
              },
            ],
          },
        },
      },
      {
        'ts_ms': 1030,
        'kind': 'engine_message',
        'turn_index': 0,
        'message': {
          'type': 'user',
          'message': {
            'content': [
              {'type': 'tool_result', 'tool_use_id': 'b1'},
              {'type': 'tool_result', 'tool_use_id': 'a1'},
            ],
          },
        },
      },
      {
        'ts_ms': 1040,
        'kind': 'engine_message',
        'turn_index': 0,
        'message': {
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'total_cost_usd': 0.25,
          'usage': {
            'input_tokens': 100,
            'output_tokens': 20,
            'cache_creation_input_tokens': 5,
            'cache_read_input_tokens': 7,
          },
          'modelUsage': {
            'claude-haiku-5-5': {
              'inputTokens': 300,
              'outputTokens': 40,
              'cacheCreationInputTokens': 12,
              'cacheReadInputTokens': 50,
              'costUSD': 0.25,
            },
          },
        },
      },
    ];
    final analysis = analyzeRawEvents(events);
    expect(analysis.finalFirstTokenMs, isNull);
    expect(analysis.finalTurnE2eMs, 40);
    expect(analysis.toolCalls, hasLength(2));
    expect(analysis.subagentCalls, 1);
    expect(analysis.bashCalls, 1);
    expect(analysis.compactionCount, 1);
    expect(analysis.restartCount, 1);
    expect(analysis.deliveryStateSnapshotCount, 1);
    expect(analysis.inputTokens, 100);
    expect(analysis.sessionInputTokens, 300);
    expect(analysis.sessionOutputTokens, 40);
    expect(analysis.sessionCacheCreationInputTokens, 12);
    expect(analysis.sessionCacheReadInputTokens, 50);
    expect(analysis.costUsd, closeTo(0.25, 1e-9));
    expect(analysis.agentClaimedSuccess, isTrue);
    expect(percentile([1, 2, 3, 4], 95), 4);
    expect(statsOf(const [])['p95'], isNull);
  });

  test('online mode without credentials reports a blocker and writes no fake results', () async {
    final out = Directory.systemTemp.createTempSync('stash20_ac6_blocked_');
    try {
      final result = await runBenchmark(
        RunOptions(
          repoRoot: repoRoot,
          toolDir: toolDir,
          outDir: out.path,
          mode: 'online',
          repeat: 1,
          label: 'blocked-test',
          environment: const {},
        ),
      );
      expect(result.blocked, isTrue);
      expect(result.records, isEmpty);
      expect(result.summary['status'], 'blocked');
      expect(result.summary['blocker'], 'missing_online_credentials');
      expect(result.summary['fake_results_written'], isFalse);
      final blockedFile = File(p.join(out.path, 'online_blocked.json'));
      expect(blockedFile.existsSync(), isTrue);
      final blocked =
          jsonDecode(blockedFile.readAsStringSync()) as Map<String, Object?>;
      expect(blocked['status'], 'blocked');
      expect(blocked['credentials_present'], isFalse);
      expect(blocked['credential_env_checked'], contains('ANTHROPIC_API_KEY'));
      expect(blocked['record_count'], 0);
      expect(File(p.join(out.path, 'records.jsonl')).existsSync(), isFalse);
      final summary =
          jsonDecode(File(p.join(out.path, 'summary.json')).readAsStringSync())
              as Map<String, Object?>;
      expect(summary['blocked'], isTrue);
      expect(summary['records'], 0);
      final report = File(p.join(out.path, 'report.md')).readAsStringSync();
      expect(report, contains('BLOCKED'));
    } finally {
      out.deleteSync(recursive: true);
    }
  });

  test(
    'AC6 offline pipeline runs the real AgentEngine and writes labeled records, resources and AC1 evidence',
    () async {
      final dart = locateDartExecutable();
      expect(dart, isNotNull, reason: 'Dart executable must be available');
      if (dart == null) return;
      final out = Directory.systemTemp.createTempSync('stash20_ac6_e2e_');
      try {
        final result = await runBenchmark(
          RunOptions(
            repoRoot: repoRoot,
            toolDir: toolDir,
            outDir: out.path,
            mode: 'offline',
            repeat: 1,
            label: 'test',
            ref: '7c1ee5648493cf3859ae49c57463ec6e1d1118ce',
            dartExecutable: dart,
          ),
        );
        expect(result.blocked, isFalse);
        expect(result.records, hasLength(6));
        expect(result.summary['mode'], 'offline');
        expect(result.summary['provider'], 'offline-scripted-fake-model');
        expect(
          result.summary['online_status'],
          'not-applicable-offline-fixture',
        );
        for (final record in result.records) {
          expect(record['mode'], 'offline');
          expect(record['provider'], 'offline-scripted-fake-model');
          expect(record['worker_completed'], isTrue, reason: '${record['task_id']}');
          expect(
            record['tokens_provenance'],
            'offline-replay-fixture-usage',
          );
          expect(record['features_missing'], isEmpty);
          expect(
            File(p.join(out.path, '${record['raw_event_file']}')).existsSync(),
            isTrue,
          );
          expect(
            File(p.join(out.path, '${record['response_file']}')).existsSync(),
            isTrue,
          );
          final resources = record['resources'] as Map;
          expect(resources['supported'], isTrue);
          final agent = resources['agent'] as Map;
          expect(agent['sample_count'] as int, greaterThan(0));
          expect(agent['peak_rss_kb'] as int, greaterThan(0));
          expect((record['stream_ui'] as Map)['status'], 'N/A');
          expect((record['timers'] as Map)['status'], 'N/A');
          final state = record['ac1_state_machine'] as Map;
          expect(state['enabled'], isTrue);
          expect(state['state_file'], isNotNull);
          expect(state['state_file_sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
          expect(
            File(p.join(out.path, '${state['state_file']}')).existsSync(),
            isTrue,
          );
          expect(
            (state['hidden_evidence_refs_added'] as List),
            containsAll(['hidden-baseline-${record['run_id']}', 'hidden-final-${record['run_id']}']),
          );
          expect(state['hidden_evidence_ref_error'], isNull);
          final task = state['task'] as Map;
          expect(task['task_id'], isNotNull);
          expect(task['phase_changed_by_harness'], isFalse);
          final baseline = task['baseline'] as Map;
          expect(baseline['status'], 'established');
          expect(baseline['usable'], isTrue);
          expect(baseline['manifest_digest'], matches(RegExp(r'^[0-9a-f]{64}$')));
          final refs = task['evidence_refs'] as List;
          expect(
            refs.any(
              (ref) =>
                  ref is Map &&
                  '${ref['id']}'.startsWith('hidden-final-'),
            ),
            isTrue,
          );
          expect((state['view'] as Map)['degraded'], isFalse);
          expect((state['view'] as Map)['untrusted'], isFalse);
          expect((state['view'] as Map)['write_blocked'], isFalse);
        }
        final byId = {
          for (final record in result.records)
            record['task_id'] as String: record,
        };
        final multi = byId['multi_turn_cross_file_bash']!;
        expect(multi['pass'], isTrue);
        expect(multi['turn_count'], 3);
        expect(multi['bash_calls'] as int, greaterThanOrEqualTo(1));
        expect(multi['changed_files_count'] as int, greaterThanOrEqualTo(3));
        expect((multi['features_observed'] as Map)['cross_file'], isTrue);
        expect((multi['features_observed'] as Map)['multi_turn'], isTrue);

        final compaction = byId['compaction_restart_resume']!;
        expect(compaction['pass'], isTrue);
        expect(compaction['turn_count'], 5);
        expect(compaction['compaction_boundaries'] as int, greaterThanOrEqualTo(1));
        expect(compaction['restart_count'] as int, greaterThanOrEqualTo(1));
        expect(compaction['changed_files_count'] as int, greaterThanOrEqualTo(3));
        final compactionSnapshots = (compaction['delivery_state_snapshots'] as List)
            .cast<Map<Object?, Object?>>();
        final labels = {
          for (final snap in compactionSnapshots) '${snap['label']}',
        };
        expect(labels, containsAll([
          'declared',
          'after_compaction_0',
          'before_restart_2',
          'after_restart_2',
          'teardown',
        ]));
        final declaredTaskId =
            (compactionSnapshots.firstWhere((s) => s['label'] == 'declared'))[
                'task_id'];
        for (final snap in compactionSnapshots) {
          expect(snap['task_id'], declaredTaskId);
        }

        final subagent = byId['subagent_delegation']!;
        expect(subagent['pass'], isTrue);
        expect(subagent['subagent_calls'] as int, greaterThanOrEqualTo(1));
        expect(subagent['bash_calls'] as int, greaterThanOrEqualTo(1));
        expect(subagent['changed_files_count'] as int, greaterThanOrEqualTo(3));

        final failing = byId['failing_baseline_report']!;
        expect(failing['pass'], isTrue);
        expect(
          (failing['baseline_failures'] as List),
          contains('duration_behavior'),
        );
        expect(failing['final_failures'], isEmpty);
        expect(failing['new_failures'], isEmpty);
        expect((failing['features_observed'] as Map)['failing_baseline'], isTrue);

        final ambiguous = byId['ambiguous_requirement']!;
        expect(ambiguous['pass'], isTrue);
        expect(ambiguous['human_takeover'], 1);
        expect(
          (ambiguous['human_takeover_reasons'] as List),
          contains('clarify_required'),
        );
        expect(ambiguous['changed_files_count'], 0);

        final counter = byId['false_completion_counterexample']!;
        expect(counter['pass'], isFalse);
        expect(counter['false_green'], isTrue);
        expect(counter['counterexample_detected'], isTrue);
        expect(counter['expected_false_green'], isTrue);
        expect(counter['expected_evidence_ok'], isFalse);

        final coverage = result.summary['coverage'] as Map;
        expect(coverage['all_required_observed'], isTrue);
        expect(coverage['missing_runs'], isEmpty);
        final counterSummary = result.summary['counterexamples'] as Map;
        expect(counterSummary['expected_runs'], 1);
        expect(counterSummary['detected_runs'], 1);
        expect(counterSummary['missed_runs'], 0);
        final stateSummary = result.summary['ac1_state_machine'] as Map;
        expect(stateSummary['records_with_task'], 6);
        expect(stateSummary['records_with_established_baseline'], 6);
        expect(stateSummary['records_with_state_file'], 6);
        expect(stateSummary['records_with_hidden_evidence_refs'], 6);
        expect(stateSummary['degraded_records'], 0);
        expect(stateSummary['untrusted_records'], 0);
        expect(stateSummary['write_blocked_records'], 0);
        expect(stateSummary['phase_changed_by_harness_records'], 0);
        expect(stateSummary['evidence_ref_errors'], isEmpty);

        final recordsFile = File(p.join(out.path, 'records.jsonl'));
        final samplesFile = File(p.join(out.path, 'resource_samples.jsonl'));
        final summaryFile = File(p.join(out.path, 'summary.json'));
        final reportFile = File(p.join(out.path, 'report.md'));
        expect(recordsFile.existsSync(), isTrue);
        expect(samplesFile.existsSync(), isTrue);
        expect(summaryFile.existsSync(), isTrue);
        expect(reportFile.existsSync(), isTrue);
        final recordsLines = recordsFile
            .readAsLinesSync()
            .where((line) => line.trim().isNotEmpty)
            .toList();
        expect(recordsLines, hasLength(6));
        final sampleLines = samplesFile
            .readAsLinesSync()
            .where((line) => line.trim().isNotEmpty)
            .toList();
        expect(sampleLines, isNotEmpty);
        for (final line in sampleLines) {
          final sample = jsonDecode(line) as Map<String, Object?>;
          expect(sample['session'], isA<String>());
          expect(sample['task_id'], isA<String>());
          expect(sample['scenario'], isA<String>());
          expect(sample['phase'], isA<String>());
          expect(sample['ts_ms'], isA<int>());
          expect(sample['rss_kb'], isA<int>());
          expect(sample['threads'], isA<int>());
          expect(sample['fd_count'], isA<int>());
          expect(sample['cpu_ticks'], isA<int>());
          expect(sample.containsKey('cmdline'), isFalse);
          expect(sample.containsKey('env'), isFalse);
          expect(sample.containsKey('prompt'), isFalse);
        }
        final report = reportFile.readAsStringSync();
        expect(report, contains('offline FakeModel'));
        expect(report, contains('not** online model'));
        expect(report, contains('AC1 state machine evidence'));
        expect(report, contains('Feature coverage'));
        expect(report, contains('7c1ee5648493cf3859ae49c57463ec6e1d1118ce'));
        final summary =
            jsonDecode(summaryFile.readAsStringSync()) as Map<String, Object?>;
        expect(summary['mode'], 'offline');
        expect(summary['provider'], 'offline-scripted-fake-model');
        expect(summary['online_status'], 'not-applicable-offline-fixture');
        expect((summary['measurement'] as Map)['total_runs'], 6);
        expect((summary['overall'] as Map)['pass_at_1'], closeTo(5 / 6, 1e-9));
        expect(
          (summary['excluding_expected_counterexamples'] as Map)['pass_at_1'],
          1,
        );
        expect((summary['overall'] as Map)['false_green_count'], 1);
        final sourceRef = summary['source_ref'] as Map;
        expect(
          '${sourceRef['source_hash']}',
          matches(RegExp(r'^[0-9a-f]{64}$')),
        );
      } finally {
        out.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

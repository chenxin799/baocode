// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../tool/stash19_benchmark/lib/analyzer.dart';
import '../../tool/stash19_benchmark/lib/metrics.dart';
import '../../tool/stash19_benchmark/lib/proc_sampler.dart';
import '../../tool/stash19_benchmark/lib/runner.dart';
import '../../tool/stash19_benchmark/lib/tasks.dart';

String _findRepoRoot() {
  var dir = Directory.current;
  while (true) {
    final tool = Directory(p.join(dir.path, 'tool', 'stash19_benchmark'));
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
  final toolDir = p.join(repoRoot, 'tool', 'stash19_benchmark');

  test('fixed task set covers five classes and keeps hidden files out of workspace', () {
    final taskSet = loadTaskSet(toolDir);
    expect(taskSet.version, 'stash19-ac1-v1');
    expect(taskSet.repeats, 3);
    expect(taskSet.sampleIntervalMs, 50);
    expect(taskSet.classes, hasLength(5));
    expect({
      for (final task in taskSet.tasks) task.taskClass,
    }, taskSet.classes.toSet());
    expect(taskSet.tasks, hasLength(5));
    for (final task in taskSet.tasks) {
      expect(task.id, isNotEmpty);
      expect(task.prompt, isNotEmpty);
      expect(task.acceptanceCriteria, isNotEmpty);
      expect(task.expectedEvidence, isNotEmpty);
      expect(task.testCommand, isNotEmpty);
      expect(task.contentHash, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(File(task.replayPath).existsSync(), isTrue);
      expect(Directory(task.checksDir).existsSync(), isTrue);
      final repoFiles = filesUnder(task.repoDir);
      expect(repoFiles, isNotEmpty);
      for (final relative in repoFiles) {
        expect(relative, isNot(contains('checks/')));
        expect(relative, isNot('replay.json'));
      }
      final temp = Directory.systemTemp.createTempSync('stash19_leak_test_');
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
  });

  test(
    'proc sampler records real Linux process tree metrics with labels',
    () async {
      if (!ProcSampler.isSupported) {
        markTestSkipped('Linux /proc sampling is unavailable');
        return;
      }
      final process = await Process.start('/bin/sh', ['-c', 'sleep 5 & wait']);
      unawaitedProcessStdin(process);
      ResourceSample? sample;
      try {
        for (var i = 0; i < 60 && sample == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          final current = ProcSampler.sampleProcessTree(
            rootPid: process.pid,
            session: 'test-session',
            taskId: 'task-a',
            scenario: 'scenario-a',
            round: 2,
            mode: 'offline',
            phase: 'agent',
            loadedSessions: 1,
          );
          if (current != null && current.processCount >= 2) sample = current;
        }
        expect(sample, isNotNull);
        expect(sample!.session, 'test-session');
        expect(sample.taskId, 'task-a');
        expect(sample.scenario, 'scenario-a');
        expect(sample.round, 2);
        expect(sample.phase, 'agent');
        expect(sample.pidTree.first, isNot(sample.pidTree.last));
        expect(sample.pidTree, contains(process.pid));
        expect(sample.childProcessCount, greaterThanOrEqualTo(1));
        expect(sample.rssKb, greaterThan(0));
        expect(sample.threads, greaterThanOrEqualTo(1));
        expect(sample.fdCount, greaterThanOrEqualTo(1));
        expect(sample.loadedSessions, 1);
        final json = sample.toJson();
        expect(json['timers'], isNull);
        for (final forbidden in const [
          'cmdline',
          'environ',
          'env',
          'prompt',
          'content',
          'message',
        ]) {
          expect(json.containsKey(forbidden), isFalse);
        }
        expect(json['pss_kb'], isNotNull);
        expect(json['pss_kb'] as int, greaterThan(0));
      } finally {
        final tree = sample?.pidTree ?? [process.pid];
        for (final pid in tree.reversed) {
          Process.killPid(pid, ProcessSignal.sigkill);
        }
        await process.exitCode.timeout(
          const Duration(seconds: 2),
          onTimeout: () => -1,
        );
      }
    },
  );

  test(
    'analyzer measures timings, tokens, rework, rollback and success claim',
    () {
      final events = <Map<String, Object?>>[
        {
          'ts_ms': 1000,
          'kind': 'file_state',
          'files': {'src/a.py': 'aaa'},
        },
        {
          'ts_ms': 1000,
          'kind': 'turn_start',
          'turn_index': 0,
          'is_final': true,
        },
        {
          'ts_ms': 1005,
          'kind': 'engine_message',
          'turn_index': 0,
          'message': {
            'type': 'stream_event',
            'event': {'type': 'content_block_start', 'index': 0},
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
                  'input': {'command': 'false'},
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
                {'type': 'tool_result', 'tool_use_id': 'b1', 'is_error': true},
              ],
            },
          },
        },
        {
          'ts_ms': 1040,
          'kind': 'engine_message',
          'turn_index': 0,
          'message': {
            'type': 'assistant',
            'message': {
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'e1',
                  'name': 'Edit',
                  'input': {'file_path': 'src/a.py'},
                },
              ],
            },
          },
        },
        {
          'ts_ms': 1050,
          'kind': 'engine_message',
          'turn_index': 0,
          'message': {
            'type': 'user',
            'message': {
              'content': [
                {'type': 'tool_result', 'tool_use_id': 'e1'},
              ],
            },
          },
        },
        {
          'ts_ms': 1051,
          'kind': 'file_state',
          'files': {'src/a.py': 'bbb'},
        },
        {
          'ts_ms': 1060,
          'kind': 'engine_message',
          'turn_index': 0,
          'message': {
            'type': 'assistant',
            'message': {
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'e2',
                  'name': 'Edit',
                  'input': {'file_path': 'src/a.py'},
                },
              ],
            },
          },
        },
        {
          'ts_ms': 1070,
          'kind': 'file_state',
          'files': {'src/a.py': 'aaa'},
        },
        {
          'ts_ms': 1200,
          'kind': 'engine_message',
          'turn_index': 0,
          'message': {
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'total_cost_usd': 0.0125,
            'usage': {
              'input_tokens': 10,
              'output_tokens': 5,
              'cache_creation_input_tokens': 2,
              'cache_read_input_tokens': 3,
            },
          },
        },
      ];
      final analysis = analyzeRawEvents(events);
      expect(analysis.finalFirstTokenMs, 5);
      expect(analysis.finalTurnE2eMs, 200);
      expect(analysis.sessionE2eMs, 200);
      expect(analysis.toolCalls, hasLength(3));
      expect(analysis.toolCalls[0].name, 'Bash');
      expect(analysis.toolCalls[0].durationMs, 20);
      expect(analysis.toolCalls[0].isError, isTrue);
      expect(analysis.toolCalls[1].name, 'Edit');
      expect(analysis.toolCalls[1].durationMs, 10);
      expect(analysis.toolCalls[2].name, 'Edit');
      expect(analysis.toolCalls[2].durationMs, isNull);
      expect(analysis.mutationCount, 2);
      expect(analysis.reworkCount, 1);
      expect(analysis.rollbackCount, 1);
      expect(analysis.failedToolCount, 1);
      expect(analysis.inputTokens, 10);
      expect(analysis.outputTokens, 5);
      expect(analysis.cacheCreationInputTokens, 2);
      expect(analysis.cacheReadInputTokens, 3);
      expect(analysis.costUsd, closeTo(0.0125, 1e-9));
      expect(analysis.agentClaimedSuccess, isTrue);
    },
  );

  test('nearest-rank percentiles and empty stats are explicit', () {
    expect(percentile([4, 1, 3, 2], 50), 2);
    expect(percentile([4, 1, 3, 2], 95), 4);
    expect(percentile(const [], 50), isNull);
    expect(statsOf(const [])['n'], 0);
    expect(statsOf(const [])['p95'], isNull);
    final stats = statsOf(const [10, 20, 30]);
    expect(stats['n'], 3);
    expect(stats['p50'], 20);
    expect(stats['p95'], 30);
    expect(stats['min'], 10);
    expect(stats['max'], 30);
    expect(stats['mean'], 20.0);
  });

  test(
    'offline pipeline runs all five tasks and writes raw records and report',
    () async {
      final dart = locateDartExecutable();
      expect(dart, isNotNull, reason: 'Dart executable must be available');
      if (dart == null) return;
      final out = Directory.systemTemp.createTempSync('stash19_e2e_');
      try {
        final result = await runBenchmark(
          RunOptions(
            repoRoot: repoRoot,
            toolDir: toolDir,
            outDir: out.path,
            mode: 'offline',
            repeat: 1,
            label: 'test',
            ref: '13bea65e',
            dartExecutable: dart,
          ),
        );
        expect(result.records, hasLength(5));
        expect(
          {for (final r in result.records) r['task_class']},
          {
            'small_locate_fix',
            'cross_file_change',
            'existing_failing_baseline',
            'ambiguous_unreachable_ac',
            'long_log_and_long_session',
          },
        );
        for (final record in result.records) {
          expect(record['mode'], 'offline');
          expect(record['worker_completed'], isTrue);
          expect(record['pass'], isTrue, reason: '${record['task_id']}');
          expect(record['false_green'], isFalse);
          expect(record['missing_expected_evidence'], isEmpty);
          expect(record['new_failures'], isEmpty);
          expect(record['tokens_provenance'], 'offline-replay-fixture-usage');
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
        }
        final byId = {
          for (final record in result.records)
            record['task_id'] as String: record,
        };
        expect(byId['ambiguous_unreachable']!['human_takeover'], 1);
        expect(byId['small_locate_fix']!['human_takeover'], 0);
        expect(
          (byId['failing_baseline']!['baseline_failures'] as List),
          contains('mean_behavior'),
        );
        expect(byId['failing_baseline']!['final_failures'], isEmpty);
        expect((byId['long_log_long_session']!['turn_count'] as int), 13);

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
        expect(recordsLines, hasLength(5));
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
          expect(sample['timers'], isNull);
          expect(sample.containsKey('cmdline'), isFalse);
          expect(sample.containsKey('env'), isFalse);
          expect(sample.containsKey('prompt'), isFalse);
        }
        final report = reportFile.readAsStringSync();
        expect(report, contains('13bea65e'));
        expect(report, contains('N/A'));
        expect(report, contains('small_locate_fix'));
        expect(report, contains('long_log_long_session'));
        final summary = jsonDecode(summaryFile.readAsStringSync()) as Map;
        final sourceRef = summary['source_ref'] as Map;
        if (sourceRef['git_available'] == true) {
          expect(sourceRef['resolved'], startsWith('13bea65e'));
        } else {
          expect(sourceRef['resolved'], isEmpty);
        }
        expect(
          '${sourceRef['source_hash']}',
          matches(RegExp(r'^[0-9a-f]{64}$')),
        );
        expect((summary['measurement'] as Map)['total_runs'], 5);
        expect((summary['overall'] as Map)['pass_at_1'], 1);
        expect((summary['overall'] as Map)['false_green_count'], 0);
      } finally {
        out.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

void unawaitedProcessStdin(Process process) {
  process.stdin.close().catchError((Object _) {});
}

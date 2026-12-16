// One-click Stash #20 AC6 benchmark runner (independent of stash19_benchmark).
//
//   dart run tool/stash20_ac6/run.dart --mode offline --repeat 3 \
//     --label offline --ref <rev>
//   tool/stash20_ac6/run_online.sh --label online
//
// Offline mode replays versioned deterministic FakeModel fixtures through
// the real AgentEngine and samples the real process tree from Linux /proc.
// Online mode uses BaoCode's real model client and the caller's ANTHROPIC_*
// environment; without credentials it writes online_blocked.json and exits
// 64 instead of fabricating results.
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:path/path.dart' as p;

import 'lib/runner.dart';
import 'lib/tasks.dart';

const _usage = '''
Usage: dart run tool/stash20_ac6/run.dart [options]

  --mode offline|online       offline (default) uses deterministic FakeModel
                              replay; online uses the real model client env
  --tasks a,b                 task ids, classes, or prefix* (default all)
  --repeat N                  runs per task (default locked in task_set.json)
  --out DIR                   output directory (default build/stash20_ac6/<time>)
  --label NAME                run label stored in session/sample labels
  --ref REV                   source ref to record (default git HEAD)
  --model ID                  override model id
  --sample-interval-ms N      /proc sampling interval (default locked)
  --dart PATH                 Dart executable used to spawn workers
  --keep-temp                 keep per-run temp workspaces for inspection
  --list                      list the fixed task set and exit
  --help                      this text
''';

Future<void> main(List<String> arguments) async {
  _Parsed? parsed;
  try {
    parsed = _parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln('$error');
    parsed = null;
  }
  if (parsed == null) {
    print(_usage);
    exit(64);
  }
  if (parsed.help) {
    print(_usage);
    return;
  }
  final scriptPath = Platform.script.toFilePath();
  var toolDir = p.dirname(scriptPath);
  if (p.basename(toolDir) != 'stash20_ac6') {
    toolDir = p.join(Directory.current.path, 'tool', 'stash20_ac6');
  }
  final repoRoot = p.dirname(p.dirname(toolDir));
  if (parsed.list) {
    final taskSet = loadTaskSet(toolDir);
    print('task set: ${taskSet.version} (${taskSet.contentHash})');
    print(
      'repeats: ${taskSet.repeats}, sample_interval_ms: '
      '${taskSet.sampleIntervalMs}',
    );
    print('required features: ${taskSet.requiredFeatures.join(', ')}');
    for (final task in taskSet.tasks) {
      print(
        '${task.id.padRight(30)} ${task.taskClass.padRight(38)} '
        'v${task.version} ${task.contentHash}',
      );
    }
    return;
  }
  final stamp = DateTime.now()
      .toIso8601String()
      .replaceAll(RegExp(r'[:.]'), '-')
      .substring(0, 19);
  final outDir =
      parsed.out ?? p.join(repoRoot, 'build', 'stash20_ac6', stamp);
  final result = await runBenchmark(
    RunOptions(
      repoRoot: repoRoot,
      toolDir: toolDir,
      outDir: outDir,
      mode: parsed.mode,
      tasks: parsed.tasks,
      repeat: parsed.repeat,
      label: parsed.label,
      ref: parsed.ref,
      model: parsed.model,
      sampleIntervalMs: parsed.sampleIntervalMs,
      keepTemp: parsed.keepTemp,
      turnTimeoutMs: parsed.turnTimeoutMs,
      processTimeoutMs: parsed.processTimeoutMs,
      dartExecutable: parsed.dart,
    ),
    log: print,
  );
  if (result.blocked) {
    print(
      'BLOCKED: ${result.summary['blocker']}; no online result was fabricated. '
      'See ${p.join(result.outDir, 'online_blocked.json')}',
    );
    exit(64);
  }
  final overall = result.summary['overall'] as Map;
  print(
    'done: ${overall['runs']} runs, pass@1=${overall['pass_at_1']}, '
    'false_green=${overall['false_green_count']}, '
    'out=${result.outDir}',
  );
}

class _Parsed {
  _Parsed({
    this.help = false,
    this.list = false,
    this.mode = 'offline',
    this.tasks = const [],
    this.repeat,
    this.out,
    this.label = 'offline',
    this.ref,
    this.model,
    this.sampleIntervalMs,
    this.keepTemp = false,
    this.turnTimeoutMs = 120000,
    this.processTimeoutMs = 180000,
    this.dart,
  });

  final bool help;
  final bool list;
  final String mode;
  final List<String> tasks;
  final int? repeat;
  final String? out;
  final String label;
  final String? ref;
  final String? model;
  final int? sampleIntervalMs;
  final bool keepTemp;
  final int turnTimeoutMs;
  final int processTimeoutMs;
  final String? dart;
}

_Parsed? _parse(List<String> args) {
  var help = false;
  var list = false;
  var mode = 'offline';
  final tasks = <String>[];
  int? repeat;
  String? out;
  var label = 'offline';
  String? ref;
  String? model;
  int? sampleIntervalMs;
  var keepTemp = false;
  var turnTimeoutMs = 120000;
  var processTimeoutMs = 180000;
  String? dart;
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    String value(String flag) {
      if (i + 1 >= args.length) {
        throw FormatException('$flag takes a value');
      }
      return args[++i];
    }

    switch (arg) {
      case '--help' || '-h':
        help = true;
      case '--list':
        list = true;
      case '--mode':
        mode = value(arg);
      case '--tasks':
        tasks.addAll(
          value(arg).split(',').map((s) => s.trim()).where((s) => s.isNotEmpty),
        );
      case '--repeat':
        repeat = int.tryParse(value(arg));
        if (repeat == null || repeat < 1) return null;
      case '--out':
        out = value(arg);
      case '--label':
        label = value(arg);
      case '--ref':
        ref = value(arg);
      case '--model':
        model = value(arg);
      case '--sample-interval-ms':
        sampleIntervalMs = int.tryParse(value(arg));
        if (sampleIntervalMs == null || sampleIntervalMs < 1) return null;
      case '--keep-temp':
        keepTemp = true;
      case '--turn-timeout-ms':
        turnTimeoutMs = int.tryParse(value(arg)) ?? turnTimeoutMs;
      case '--process-timeout-ms':
        processTimeoutMs = int.tryParse(value(arg)) ?? processTimeoutMs;
      case '--dart':
        dart = value(arg);
      default:
        if (arg.startsWith('--')) return null;
        tasks.add(arg);
    }
  }
  if (mode != 'offline' && mode != 'online') return null;
  return _Parsed(
    help: help,
    list: list,
    mode: mode,
    tasks: tasks,
    repeat: repeat,
    out: out,
    label: label,
    ref: ref,
    model: model,
    sampleIntervalMs: sampleIntervalMs,
    keepTemp: keepTemp,
    turnTimeoutMs: turnTimeoutMs,
    processTimeoutMs: processTimeoutMs,
    dart: dart,
  );
}

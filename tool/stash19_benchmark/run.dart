// One-click Stash #19 AC1 benchmark runner.
//
//   dart run tool/stash19_benchmark/run.dart
//   dart run tool/stash19_benchmark/run.dart --mode offline --repeat 3 \
//     --label baseline --ref 13bea65e --out tool/stash19_benchmark/baseline
//
// Offline mode replays the versioned deterministic FakeModel fixtures and
// samples the real process tree from Linux /proc. Online mode uses BaoCode's
// real model client and the caller's ANTHROPIC_* environment.
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:path/path.dart' as p;

import 'lib/runner.dart';
import 'lib/tasks.dart';

const _usage = '''
Usage: dart run tool/stash19_benchmark/run.dart [options]

  --mode offline|online       offline (default) uses deterministic replay;
                              online uses the real model client and env
  --tasks a,b                 task ids, classes, or prefix* (default all)
  --repeat N                  runs per task (default locked in task_set.json)
  --out DIR                   output directory (default build/stash19_benchmark/<time>)
  --label NAME                run label stored in session/sample labels
  --ref REV                   source ref to record (default git HEAD)
  --model ID                  override model id
  --sample-interval-ms N      /proc sampling interval (default locked in task_set.json)
  --online-config-dir DIR     config dir for online mode (default temp config)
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
  if (p.basename(toolDir) != 'stash19_benchmark') {
    toolDir = p.join(Directory.current.path, 'tool', 'stash19_benchmark');
  }
  final repoRoot = p.dirname(p.dirname(toolDir));
  if (parsed.list) {
    final taskSet = loadTaskSet(toolDir);
    print('task set: ${taskSet.version} (${taskSet.contentHash})');
    print(
      'repeats: ${taskSet.repeats}, sample_interval_ms: '
      '${taskSet.sampleIntervalMs}',
    );
    for (final task in taskSet.tasks) {
      print(
        '${task.id.padRight(24)} ${task.taskClass.padRight(26)} '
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
      parsed.out ?? p.join(repoRoot, 'build', 'stash19_benchmark', stamp);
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
      onlineConfigDir: parsed.onlineConfigDir,
    ),
    log: print,
  );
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
    this.label = 'baseline',
    this.ref,
    this.model,
    this.sampleIntervalMs,
    this.keepTemp = false,
    this.turnTimeoutMs = 120000,
    this.processTimeoutMs = 180000,
    this.dart,
    this.onlineConfigDir,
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
  final String? onlineConfigDir;
}

_Parsed? _parse(List<String> args) {
  var help = false;
  var list = false;
  var mode = 'offline';
  final tasks = <String>[];
  int? repeat;
  String? out;
  var label = 'baseline';
  String? ref;
  String? model;
  int? sampleIntervalMs;
  var keepTemp = false;
  var turnTimeoutMs = 120000;
  var processTimeoutMs = 180000;
  String? dart;
  String? onlineConfigDir;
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
      case '--online-config-dir':
        onlineConfigDir = value(arg);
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
    onlineConfigDir: onlineConfigDir,
  );
}

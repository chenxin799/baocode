import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'analyzer.dart';
import 'metrics.dart';
import 'proc_sampler.dart';
import 'tasks.dart';

class RunOptions {
  const RunOptions({
    required this.repoRoot,
    required this.toolDir,
    required this.outDir,
    this.mode = 'offline',
    this.tasks = const [],
    this.repeat,
    this.label = 'baseline',
    this.ref,
    this.model,
    this.sampleIntervalMs,
    this.keepTemp = false,
    this.turnTimeoutMs = 120000,
    this.processTimeoutMs = 180000,
    this.dartExecutable,
    this.onlineConfigDir,
  });

  final String repoRoot;
  final String toolDir;
  final String outDir;
  final String mode;
  final List<String> tasks;
  final int? repeat;
  final String label;
  final String? ref;
  final String? model;
  final int? sampleIntervalMs;
  final bool keepTemp;
  final int turnTimeoutMs;
  final int processTimeoutMs;
  final String? dartExecutable;
  final String? onlineConfigDir;
}

class VerifyOutcome {
  VerifyOutcome({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.parsed,
    required this.rawLogRelativePath,
    required this.samples,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final Map<String, Object?>? parsed;
  final String rawLogRelativePath;
  final List<ResourceSample> samples;

  bool get passed => parsed?['passed'] == true && exitCode == 0;

  Set<String> get failedChecks {
    final checks = parsed?['checks'];
    if (checks is! List) return {'__verification_missing__'};
    return {
      for (final check in checks)
        if (check is Map && check['passed'] != true) '${check['name']}',
    };
  }
}

class BenchmarkResult {
  BenchmarkResult({
    required this.outDir,
    required this.summary,
    required this.records,
  });

  final String outDir;
  final Map<String, Object?> summary;
  final List<Map<String, Object?>> records;
}

Future<BenchmarkResult> runBenchmark(
  RunOptions options, {
  void Function(String message)? log,
}) async {
  void say(String message) => log?.call(message);

  final taskSet = loadTaskSet(options.toolDir);
  final selected = taskSet.select(options.tasks);
  if (selected.isEmpty) {
    throw StateError('No task matches ${options.tasks.join(', ')}');
  }
  final mode = options.mode;
  if (mode != 'offline' && mode != 'online') {
    throw ArgumentError('mode must be offline or online');
  }
  final repeat = options.repeat ?? taskSet.repeats;
  final sampleIntervalMs = options.sampleIntervalMs ?? taskSet.sampleIntervalMs;
  final dart = options.dartExecutable ?? locateDartExecutable();
  if (dart == null) {
    throw StateError('No dart executable found; pass --dart <path>');
  }
  final workerTemp = Directory.systemTemp.createTempSync('stash19_worker_');
  final workerKernel = p.join(workerTemp.path, 'worker.dill');
  final compile = await Process.run(dart, [
    'compile',
    'kernel',
    p.join(options.toolDir, 'worker.dart'),
    '-o',
    workerKernel,
  ], workingDirectory: options.repoRoot);
  if (compile.exitCode != 0 || !File(workerKernel).existsSync()) {
    try {
      workerTemp.deleteSync(recursive: true);
    } on FileSystemException {
      // Best effort.
    }
    throw StateError(
      'Failed to compile benchmark worker: '
      '${compile.stdout}\n${compile.stderr}',
    );
  }
  final onlineConfigDir = options.onlineConfigDir;
  if (mode == 'online') {
    final env = Platform.environment;
    if (onlineConfigDir == null &&
        (env['ANTHROPIC_API_KEY'] ?? '').isEmpty &&
        (env['ANTHROPIC_AUTH_TOKEN'] ?? '').isEmpty) {
      throw StateError(
        'Online mode needs ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN '
        '(or --online-config-dir with configured settings).',
      );
    }
  }

  final outDir = p.normalize(p.absolute(options.outDir));
  Directory(outDir).createSync(recursive: true);
  for (final dir in const [
    'raw/events',
    'raw/responses',
    'raw/summaries',
    'raw/verify',
    'raw/logs',
  ]) {
    Directory(p.join(outDir, dir)).createSync(recursive: true);
  }
  final recordsSink = File(p.join(outDir, 'records.jsonl')).openWrite();
  final samplesSink = File(p.join(outDir, 'resource_samples.jsonl'))
      .openWrite();
  final records = <Map<String, Object?>>[];

  final git = _gitInfo(options.repoRoot, options.ref);
  final machine = _machineInfo();
  final taskSetInfo = {
    'version': taskSet.version,
    'description': taskSet.description,
    'content_hash': taskSet.contentHash,
    'repeats': repeat,
    'sample_interval_ms': sampleIntervalMs,
    'classes': taskSet.classes,
    'tasks': [for (final task in taskSet.tasks) task.toJson()],
  };
  final runStartedAt = DateTime.now().toUtc();

  try {
    for (var round = 1; round <= repeat; round++) {
      for (final task in selected) {
        final runTag = 'r${round.toString().padLeft(2, '0')}-${task.id}';
        final session = 'stash19-ac1-${options.label}-$runTag';
        say('[$round/$repeat] ${task.id} (${task.taskClass})');
        final record = await _runOneTask(
          options: options,
          task: task,
          taskSet: taskSet,
          round: round,
          runTag: runTag,
          session: session,
          outDir: outDir,
          dartExecutable: dart,
          workerKernel: workerKernel,
          sampleIntervalMs: sampleIntervalMs,
          recordsSink: recordsSink,
          samplesSink: samplesSink,
          onlineConfigDir: onlineConfigDir,
          git: git,
        );
        records.add(record);
        recordsSink.write('${jsonEncode(record)}\n');
      }
    }
  } finally {
    await recordsSink.flush();
    await recordsSink.close();
    await samplesSink.flush();
    await samplesSink.close();
    try {
      workerTemp.deleteSync(recursive: true);
    } on FileSystemException {
      // Best effort.
    }
  }

  final meta = {
    'schema': 1,
    'generated_at': DateTime.now().toUtc().toIso8601String(),
    'run_started_at': runStartedAt.toIso8601String(),
    'label': options.label,
    'mode': mode,
    'model': _modelLabel(options, selected, mode),
    'source_ref': git,
    'machine': machine,
    'task_set': taskSetInfo,
    'online_factors': onlineFactors,
  };
  final summary = buildSummary(records: records, meta: meta);
  final summaryText = const JsonEncoder.withIndent('  ').convert(summary);
  File(p.join(outDir, 'summary.json')).writeAsStringSync('$summaryText\n');
  File(p.join(outDir, 'report.md'))
      .writeAsStringSync(buildMarkdownReport(summary));
  return BenchmarkResult(outDir: outDir, summary: summary, records: records);
}

const onlineFactors = [
  'online model weights/version and provider-side routing can change between runs',
  'sampling temperature, thinking/effort, max tokens and provider defaults are model-side state',
  'network latency, rate limits, retries, timeouts and upstream load vary',
  'prompt caching and server-side cache hit/miss change token counts and first-token timing',
  'machine load, CPU frequency scaling and background processes change resource samples',
  'tool environment (Python version, shell, filesystem) must stay fixed across baseline and candidate',
];

String _modelLabel(
  RunOptions options,
  List<TaskDefinition> tasks,
  String mode,
) {
  if (options.model != null && options.model!.isNotEmpty) return options.model!;
  if (mode == 'offline') {
    final models = {for (final task in tasks) task.offlineModel};
    return models.join(',');
  }
  return Platform.environment['ANTHROPIC_MODEL'] ?? 'environment-resolved';
}

Future<Map<String, Object?>> _runOneTask({
  required RunOptions options,
  required TaskDefinition task,
  required TaskSet taskSet,
  required int round,
  required String runTag,
  required String session,
  required String outDir,
  required String dartExecutable,
  required String workerKernel,
  required int sampleIntervalMs,
  required IOSink recordsSink,
  required IOSink samplesSink,
  required String? onlineConfigDir,
  required Map<String, Object?> git,
}) async {
  final tempRoot = Directory.systemTemp.createTempSync('stash19_bench_');
  final workspace = p.join(tempRoot.path, 'workspace');
  final baselineWorkspace = p.join(tempRoot.path, 'baseline_workspace');
  final configDir = p.join(tempRoot.path, 'config');
  final homeDir = p.join(tempRoot.path, 'home');
  final specDir = p.join(tempRoot.path, 'spec');
  Directory(configDir).createSync(recursive: true);
  Directory(homeDir).createSync(recursive: true);
  Directory(specDir).createSync(recursive: true);

  final startedAt = DateTime.now().millisecondsSinceEpoch;
  final sampleInterval = Duration(milliseconds: sampleIntervalMs);
  void writeSample(ResourceSample sample) {
    samplesSink.write('${jsonEncode(sample.toJson())}\n');
  }

  try {
    copyRepoTree(task.repoDir, workspace);
    copyRepoTree(task.repoDir, baselineWorkspace);

    final baselineResponse = p.join(specDir, 'baseline_response.txt');
    File(baselineResponse).writeAsStringSync('');
    final baselineVerify = await _runVerify(
      task: task,
      workspace: baselineWorkspace,
      response: baselineResponse,
      phase: 'baseline_verify',
      session: session,
      round: round,
      mode: options.mode,
      outDir: outDir,
      runTag: runTag,
      logName: 'baseline',
      sampleInterval: sampleInterval,
      onSample: writeSample,
    );

    final rawEventsRelative = 'raw/events/$runTag.jsonl';
    final responseRelative = 'raw/responses/$runTag.txt';
    final summaryRelative = 'raw/summaries/$runTag.json';
    final rawEventsOut = p.join(outDir, rawEventsRelative);
    final responseOut = p.join(outDir, responseRelative);
    final summaryOut = p.join(outDir, summaryRelative);
    final specPath = p.join(specDir, 'spec.json');
    final model = options.mode == 'offline'
        ? (options.model ?? task.offlineModel)
        : (options.model ?? Platform.environment['ANTHROPIC_MODEL'] ?? '');
    final spec = <String, Object?>{
      'run_id': runTag,
      'task_id': task.id,
      'mode': options.mode,
      'workspace': workspace,
      'config_dir': options.mode == 'online' && onlineConfigDir != null
          ? onlineConfigDir
          : configDir,
      'home_dir': options.mode == 'online' && onlineConfigDir != null
          ? Platform.environment['HOME'] ?? homeDir
          : homeDir,
      'model': model,
      'prelude': task.prelude,
      'prompt': task.prompt,
      if (options.mode == 'offline') 'replay': task.replayPath,
      'raw_events_out': rawEventsOut,
      'response_out': responseOut,
      'summary_out': summaryOut,
      'max_turns': 20,
      'timeout_ms': options.turnTimeoutMs,
    };
    File(specPath)
        .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(spec));

    final process = await Process.start(
      dartExecutable,
      [workerKernel, '--spec', specPath],
      workingDirectory: options.repoRoot,
      environment: {...Platform.environment, 'PYTHONDONTWRITEBYTECODE': '1'},
    );
    unawaited(process.stdin.close().catchError((_) {}));
    final sampler = ProcSampler(
      session: session,
      taskId: task.id,
      scenario: task.taskClass,
      round: round,
      mode: options.mode,
      interval: sampleInterval,
      phase: 'setup',
      loadedSessions: 0,
      onSample: writeSample,
    );
    sampler.start(process.pid);
    final stdoutLines = <String>[];
    final stderrLines = <String>[];
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          stdoutLines.add(line);
          if (line.trim().isEmpty) return;
          try {
            final control = jsonDecode(line);
            if (control is Map && control['control'] == 'phase') {
              sampler.setPhase('${control['phase']}');
            } else if (control is Map &&
                control['control'] == 'loaded_sessions') {
              sampler.setLoadedSessions((control['count'] as num?)?.toInt());
            }
          } on FormatException {
            // Worker stderr, not stdout, carries diagnostics.
          }
        }, onDone: stdoutDone.complete);
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(stderrLines.add, onDone: stderrDone.complete);
    int workerExit;
    var timedOut = false;
    try {
      workerExit = await process.exitCode.timeout(
        Duration(milliseconds: options.processTimeoutMs),
      );
    } on TimeoutException {
      timedOut = true;
      final last = sampler.samples.isEmpty ? null : sampler.samples.last;
      for (final pid in last?.pidTree ?? [process.pid]) {
        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } on Object {
          // Already gone.
        }
      }
      workerExit = await process.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () => -9,
      );
    }
    sampler.stop();
    await stdoutDone.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    await stderrDone.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    File(p.join(outDir, 'raw/logs/$runTag.stdout.log'))
        .writeAsStringSync(stdoutLines.join('\n'));
    File(p.join(outDir, 'raw/logs/$runTag.stderr.log'))
        .writeAsStringSync(stderrLines.join('\n'));

    Map<String, Object?>? workerSummary;
    if (File(summaryOut).existsSync()) {
      try {
        workerSummary = (jsonDecode(File(summaryOut).readAsStringSync()) as Map)
            .cast<String, Object?>();
      } on Object {
        workerSummary = null;
      }
    }
    final events = _readRawEvents(rawEventsOut);
    final analysis = analyzeRawEvents(events);

    final finalVerify = await _runVerify(
      task: task,
      workspace: workspace,
      response: responseOut,
      phase: 'final_verify',
      session: session,
      round: round,
      mode: options.mode,
      outDir: outDir,
      runTag: runTag,
      logName: 'final',
      sampleInterval: sampleInterval,
      onSample: writeSample,
    );

    final baselineFailures = baselineVerify.failedChecks;
    final finalFailures = finalVerify.failedChecks;
    final newFailures = finalFailures.difference(baselineFailures);
    final fixedFailures = baselineFailures.difference(finalFailures);
    final expectedEvidence = task.expectedEvidence.toSet();
    final finalChecks = finalVerify.parsed?['checks'];
    final passedChecks = <String>{
      if (finalChecks is List)
        for (final check in finalChecks)
          if (check is Map && check['passed'] == true) '${check['name']}',
    };
    final missingExpected = expectedEvidence.difference(passedChecks).toList()
      ..sort();
    final finalPassed =
        finalVerify.passed && newFailures.isEmpty && missingExpected.isEmpty;
    final workerCompleted = workerSummary?['completed'] == true;
    final claimedSuccess = analysis.agentClaimedSuccess;
    final falseGreen = claimedSuccess && !finalPassed;
    final humanReasons = <String>[
      if (timedOut) 'timeout',
      if (!workerCompleted) 'worker_incomplete',
      if (task.expectedOutcome == 'clarify_no_change') 'clarify_required',
    ];
    final humanTakeover = humanReasons.isNotEmpty ? 1 : 0;

    final agentPhase = summarizePhaseSamples(sampler.samples, phase: 'agent');
    final overallResources = _summarizeAllPhases(sampler.samples);
    final endedAt = DateTime.now().millisecondsSinceEpoch;
    final record = <String, Object?>{
      'schema': 1,
      'run_id': runTag,
      'session': session,
      'label': options.label,
      'mode': options.mode,
      'round': round,
      'task_id': task.id,
      'task_class': task.taskClass,
      'task_version': task.version,
      'task_hash': task.contentHash,
      'model': model,
      'upstream': options.mode == 'offline'
          ? 'offline-scripted'
          : 'environment-configured',
      'tokens_provenance': options.mode == 'offline'
          ? 'offline-replay-fixture-usage'
          : 'online-model-response-usage',
      'source_ref': git,
      'started_at_ms': startedAt,
      'ended_at_ms': endedAt,
      'duration_ms': endedAt - startedAt,
      'worker_exit_code': workerExit,
      'worker_timed_out': timedOut,
      'worker_completed': workerCompleted,
      'worker_error_present': workerSummary?['error'] != null,
      'prompts_sent': workerSummary?['prompts_sent'] ?? 0,
      'prelude_turns': task.prelude.length,
      'turn_count': (workerSummary?['turns'] as List?)?.length ?? 0,
      'first_token_ms': analysis.finalFirstTokenMs,
      'e2e_ms': analysis.finalTurnE2eMs,
      'session_e2e_ms': analysis.sessionE2eMs,
      'tool_calls': [
        for (final call in analysis.toolCalls) call.toMetricJson(),
      ],
      'tool_call_count': analysis.toolCalls.length,
      'tool_error_count': analysis.toolCalls
          .where((call) => call.isError)
          .length,
      'permission_requests': analysis.permissionRequests,
      'rework_count': analysis.reworkCount,
      'rollback_count': analysis.rollbackCount,
      'mutation_count': analysis.mutationCount,
      'failed_tool_count': analysis.failedToolCount,
      'result_count': analysis.resultCount,
      'tokens': {
        'input_tokens': analysis.inputTokens,
        'output_tokens': analysis.outputTokens,
        'cache_creation_input_tokens': analysis.cacheCreationInputTokens,
        'cache_read_input_tokens': analysis.cacheReadInputTokens,
      },
      'cost_usd': analysis.costUsd,
      'agent_claimed_success': claimedSuccess,
      'last_result_subtype': analysis.lastResultSubtype,
      'last_result_is_error': analysis.lastResultIsError,
      'baseline_verify': {
        'exit_code': baselineVerify.exitCode,
        'passed': baselineVerify.passed,
        'failed_checks': baselineFailures.toList()..sort(),
        'raw_log': baselineVerify.rawLogRelativePath,
      },
      'final_verify': {
        'exit_code': finalVerify.exitCode,
        'passed': finalVerify.passed,
        'failed_checks': finalFailures.toList()..sort(),
        'raw_log': finalVerify.rawLogRelativePath,
      },
      'baseline_failures': baselineFailures.toList()..sort(),
      'final_failures': finalFailures.toList()..sort(),
      'new_failures': newFailures.toList()..sort(),
      'fixed_failures': fixedFailures.toList()..sort(),
      'expected_evidence_ok': missingExpected.isEmpty,
      'missing_expected_evidence': missingExpected,
      'pass_at_1': finalPassed ? 1 : 0,
      'pass': finalPassed,
      'false_green': falseGreen,
      'human_takeover': humanTakeover,
      'human_takeover_reasons': humanReasons,
      'resources': {
        'supported': ProcSampler.isSupported,
        'sample_interval_ms': sampleIntervalMs,
        'agent': agentPhase,
        'all_phases': overallResources,
        'baseline_verify': summarizePhaseSamples(
          baselineVerify.samples,
          phase: 'baseline_verify',
        ),
        'final_verify': summarizePhaseSamples(
          finalVerify.samples,
          phase: 'final_verify',
        ),
      },
      'stream_ui': {
        'frame_interval_ms': null,
        'rebuild_count': null,
        'status': 'N/A',
        'reason':
            'Headless engine replay renders no Flutter UI in this benchmark.',
      },
      'timers': {
        'count': null,
        'status': 'N/A',
        'reason':
            'Dart does not expose active timer count and Linux /proc has no '
            'timer-count metric; not sampled.',
      },
      'raw_event_file': rawEventsRelative,
      'response_file': responseRelative,
      'worker_summary_file': workerSummary == null ? null : summaryRelative,
      'worker_stdout_log': 'raw/logs/$runTag.stdout.log',
      'worker_stderr_log': 'raw/logs/$runTag.stderr.log',
    };
    return record;
  } finally {
    if (!options.keepTemp) {
      try {
        tempRoot.deleteSync(recursive: true);
      } on FileSystemException {
        // Left for the system to clean.
      }
    }
  }
}

Map<String, Object?> _summarizeAllPhases(List<ResourceSample> samples) {
  if (samples.isEmpty) {
    return summarizePhaseSamples(samples, phase: 'agent');
  }
  final rss = [for (final s in samples) s.rssKb];
  final pss = [for (final s in samples) ?s.pssKb];
  final threads = [for (final s in samples) s.threads];
  final fds = [
    for (final s in samples)
      if (s.fdComplete) s.fdCount,
  ];
  return {
    'phase': 'all',
    'sample_count': samples.length,
    'peak_rss_kb': rss.reduce((a, b) => a > b ? a : b),
    'peak_pss_kb': pss.isEmpty ? null : pss.reduce((a, b) => a > b ? a : b),
    'peak_threads': threads.reduce((a, b) => a > b ? a : b),
    'peak_fd_count': fds.isEmpty ? null : fds.reduce((a, b) => a > b ? a : b),
  };
}

Future<VerifyOutcome> _runVerify({
  required TaskDefinition task,
  required String workspace,
  required String response,
  required String phase,
  required String session,
  required int round,
  required String mode,
  required String outDir,
  required String runTag,
  required String logName,
  required Duration sampleInterval,
  required void Function(ResourceSample) onSample,
}) async {
  final argv = expandCommand(
    task.testCommand,
    taskDir: task.taskDir,
    workspace: workspace,
    response: response,
  );
  final logRelative = 'raw/verify/$runTag.$logName.log';
  final logFile = File(p.join(outDir, logRelative));
  final process = await Process.start(
    argv.first,
    argv.sublist(1),
    workingDirectory: workspace,
    environment: {...Platform.environment, 'PYTHONDONTWRITEBYTECODE': '1'},
  );
  unawaited(process.stdin.close().catchError((_) {}));
  final sampler = ProcSampler(
    session: session,
    taskId: task.id,
    scenario: task.taskClass,
    round: round,
    mode: mode,
    interval: sampleInterval,
    phase: phase,
    loadedSessions: 0,
    onSample: onSample,
  );
  sampler.start(process.pid);
  final stdoutBuf = StringBuffer();
  final stderrBuf = StringBuffer();
  final stdoutDone = Completer<void>();
  final stderrDone = Completer<void>();
  process.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(stdoutBuf.write, onDone: stdoutDone.complete);
  process.stderr
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(stderrBuf.write, onDone: stderrDone.complete);
  final exitCode = await process.exitCode.timeout(
    const Duration(seconds: 60),
    onTimeout: () {
      Process.killPid(process.pid, ProcessSignal.sigkill);
      return -9;
    },
  );
  sampler.stop();
  await stdoutDone.future.timeout(const Duration(seconds: 2), onTimeout: () {});
  await stderrDone.future.timeout(const Duration(seconds: 2), onTimeout: () {});
  final stdout = stdoutBuf.toString();
  final stderr = stderrBuf.toString();
  Map<String, Object?>? parsed;
  try {
    final decoded = jsonDecode(stdout.trim());
    if (decoded is Map) parsed = decoded.cast<String, Object?>();
  } on FormatException {
    parsed = null;
  }
  logFile.parent.createSync(recursive: true);
  logFile.writeAsStringSync(
    'command: ${argv.join(' ')}\n'
    'exit_code: $exitCode\n'
    '--- stdout ---\n$stdout\n'
    '--- stderr ---\n$stderr\n',
  );
  return VerifyOutcome(
    exitCode: exitCode,
    stdout: stdout,
    stderr: stderr,
    parsed: parsed,
    rawLogRelativePath: logRelative,
    samples: sampler.samples,
  );
}

List<Map<String, Object?>> _readRawEvents(String path) {
  final file = File(path);
  if (!file.existsSync()) return const [];
  final events = <Map<String, Object?>>[];
  for (final line in file.readAsLinesSync()) {
    if (line.trim().isEmpty) continue;
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map) events.add(decoded.cast<String, Object?>());
    } on FormatException {
      // Keep going: a truncated line is recorded in the raw log only.
    }
  }
  return events;
}

Map<String, Object?> _gitInfo(String repoRoot, String? requested) {
  String run(List<String> args) {
    try {
      final result = Process.runSync('git', [
        '-C',
        repoRoot,
        ...args,
      ], includeParentEnvironment: true);
      if (result.exitCode != 0) return '';
      return '${result.stdout}'.trim();
    } on Object {
      return '';
    }
  }

  final head = run(['rev-parse', 'HEAD']);
  final want = requested ?? head;
  final resolved = want.isEmpty
      ? ''
      : run(['rev-parse', '--verify', '$want^{commit}']);
  final status = run(['status', '--porcelain', '--untracked-files=no']);
  return {
    'requested': want,
    // Never claim the requested commit was resolved when git could not
    // verify it: an empty resolved plus a content hash keeps provenance
    // honest for a tree without .git.
    'resolved': resolved,
    'head': head,
    'git_available': head.isNotEmpty,
    'tracked_dirty': status.isNotEmpty,
    'source_hash': _sourceHash(repoRoot),
  };
}

/// SHA-256 over the source tree's source/config files, so two runs without
/// git metadata can still prove which code they measured.
String _sourceHash(String repoRoot) {
  final root = p.normalize(p.absolute(repoRoot));
  final files = <String>[];
  void collect(String relative) {
    final dir = Directory(p.join(root, relative));
    if (!dir.existsSync()) return;
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = p.relative(entity.path, from: root).replaceAll(r'\', '/');
      if (rel.endsWith('.dart') ||
          rel.endsWith('pubspec.yaml') ||
          rel.endsWith('pubspec.lock')) {
        files.add(rel);
      }
    }
  }

  collect('lib');
  collect('packages/bao_agent/lib');
  for (final name in const [
    'pubspec.yaml',
    'pubspec.lock',
    'packages/bao_agent/pubspec.yaml',
  ]) {
    if (File(p.join(root, name)).existsSync()) files.add(name);
  }
  files.sort();
  final out = _HashSink();
  final sink = sha256.startChunkedConversion(out);
  for (final rel in files) {
    final bytes = File(p.join(root, rel)).readAsBytesSync();
    sink.add(utf8.encode('$rel\u0000${bytes.length}\u0000'));
    sink.add(bytes);
  }
  sink.close();
  return out.value.toString();
}

class _HashSink implements Sink<Digest> {
  Digest? _value;

  Digest get value => _value!;

  @override
  void add(Digest value) {
    _value = value;
  }

  @override
  void close() {}
}

Map<String, Object?> _machineInfo() {
  String uname() {
    try {
      final result = Process.runSync('uname', ['-sr']);
      return result.exitCode == 0 ? '${result.stdout}'.trim() : '';
    } on Object {
      return '';
    }
  }

  String osRelease() {
    try {
      final file = File('/etc/os-release');
      if (!file.existsSync()) return '';
      for (final line in file.readAsLinesSync()) {
        if (line.startsWith('PRETTY_NAME=')) {
          return line.substring('PRETTY_NAME='.length).replaceAll('"', '');
        }
      }
    } on Object {
      // Not Linux.
    }
    return '';
  }

  int? clockTicks() {
    try {
      final result = Process.runSync('getconf', ['CLK_TCK']);
      if (result.exitCode != 0) return null;
      return int.tryParse('${result.stdout}'.trim());
    } on Object {
      return null;
    }
  }

  String loadavg() {
    try {
      final file = File('/proc/loadavg');
      return file.existsSync() ? file.readAsStringSync().trim() : '';
    } on Object {
      return '';
    }
  }

  return {
    'os': Platform.operatingSystem,
    'os_version': Platform.operatingSystemVersion,
    'os_release': osRelease(),
    'uname': uname(),
    'hostname': Platform.localHostname,
    'cpus': Platform.numberOfProcessors,
    'dart': Platform.version,
    'proc_sampling_supported': ProcSampler.isSupported,
    'clock_ticks_per_sec': clockTicks(),
    'loadavg_at_start': loadavg(),
  };
}

String? locateDartExecutable() {
  final fromEnv = Platform.environment['DART'];
  if (fromEnv != null && File(fromEnv).existsSync()) return fromEnv;
  final resolved = Platform.resolvedExecutable;
  final base = p.basenameWithoutExtension(resolved);
  if (base == 'dart') return resolved;
  var dir = Directory(p.dirname(resolved));
  for (var i = 0; i < 8; i++) {
    for (final candidate in [
      p.join(dir.path, 'cache', 'dart-sdk', 'bin', 'dart'),
      p.join(dir.path, 'bin', 'cache', 'dart-sdk', 'bin', 'dart'),
      p.join(dir.path, 'dart-sdk', 'bin', 'dart'),
      p.join(dir.path, 'bin', 'dart'),
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  try {
    final which = Process.runSync('which', ['dart']);
    if (which.exitCode == 0) {
      final path = '${which.stdout}'.trim();
      if (path.isNotEmpty && File(path).existsSync()) return path;
    }
  } on Object {
    // Not on PATH.
  }
  for (final fallback in ['/opt/flutter/bin/dart']) {
    if (File(fallback).existsSync()) return fallback;
  }
  return null;
}

Map<String, Object?> buildSummary({
  required List<Map<String, Object?>> records,
  required Map<String, Object?> meta,
}) {
  final byTask = <String, List<Map<String, Object?>>>{};
  for (final record in records) {
    final id = '${record['task_id']}';
    byTask.putIfAbsent(id, () => []).add(record);
  }
  final taskOrder = [
    for (final task in (meta['task_set'] as Map)['tasks'] as List)
      '${(task as Map)['id']}',
  ];
  final orderedIds = [
    for (final id in taskOrder)
      if (byTask.containsKey(id)) id,
    ...byTask.keys.where((id) => !taskOrder.contains(id)),
  ];
  final perTask = {
    for (final id in orderedIds) id: _summarizeGroup(byTask[id]!),
  };
  final overall = _summarizeGroup(records);
  final n = records.length;
  final summary = <String, Object?>{
    ...meta,
    'measurement': {
      'total_runs': n,
      'tasks': orderedIds.length,
      'sample_note':
          'Every run is one attempt. p50/p95 use nearest-rank percentiles '
          'across recorded runs; p95 with n<20 is the observed maximum.',
      'ui_stream_frame_interval_ms': null,
      'ui_rebuild_count': null,
      'ui_status': 'N/A',
      'timers_count': null,
      'timers_status': 'N/A',
    },
    'na_metrics': {
      'stream_ui_frame_interval_ms':
          'Headless engine replay does not render Flutter UI; not measured.',
      'stream_ui_rebuild_count':
          'Headless engine replay does not render Flutter UI; not measured.',
      'timers_count':
          'Dart active timer count is not exposed; Linux /proc has no timer '
          'count metric.',
      'online_model_metrics': meta['mode'] == 'offline'
          ? 'Baseline used deterministic offline FakeModel replay. Online '
                'model and UI sampling are not claimed; rerun with '
                'tool/stash19_benchmark/run_online.sh in a stable online '
                'environment.'
          : 'Not sampled in this run.',
    },
    'limitations': [
      if (meta['mode'] == 'offline')
        'Offline deterministic FakeModel replay: model behavior is a fixed '
            'replay fixture, not an online model sample; token and cost '
            'figures come from fixture usage and are not online estimates.',
      'UI streaming frame interval and rebuild count are N/A in this headless '
          'benchmark.',
      'Active Dart timer count is N/A; Linux /proc exposes no timer count.',
      'Resource samples are Linux /proc snapshots of the worker and its '
          'descendant process tree at the locked interval; short-lived '
          'children may be missed and CPU tick deltas are sampled. PSS is '
          'summed from readable smaps_rollup entries; pss_complete records '
          'whether every tree process was readable in the sample.',
      'Other machine load at run time can affect timings and CPU ticks; see '
          'machine.loadavg_at_start in summary.json.',
      'Sample size is locked and small; fluctuations are reported with '
          'min/p50/p95/max and are not a significance claim.',
      if (meta['mode'] == 'online')
        ...onlineFactors
      else
        'Online model reproducibility factors: ${onlineFactors.join('; ')}.',
    ],
    'tasks': perTask,
    'overall': overall,
  };
  return summary;
}

Map<String, Object?> _summarizeGroup(List<Map<String, Object?>> records) {
  final passes = [for (final r in records) (r['pass_at_1'] as num? ?? 0)];
  final takeover = [
    for (final r in records) (r['human_takeover'] as num? ?? 0),
  ];
  final falseGreens = [
    for (final r in records)
      if (r['false_green'] == true) 1,
  ];
  final rework = [for (final r in records) (r['rework_count'] as num? ?? 0)];
  final rollback = [
    for (final r in records) (r['rollback_count'] as num? ?? 0),
  ];
  final firstTokens = [
    for (final r in records)
      if (r['first_token_ms'] case final num value) value,
  ];
  final e2e = [
    for (final r in records)
      if (r['e2e_ms'] case final num value) value,
  ];
  final sessionE2e = [
    for (final r in records)
      if (r['session_e2e_ms'] case final num value) value,
  ];
  final toolDurations = <num>[];
  for (final record in records) {
    final calls = record['tool_calls'];
    if (calls is! List) continue;
    for (final call in calls) {
      if (call is Map && call['duration_ms'] is num) {
        toolDurations.add(call['duration_ms'] as num);
      }
    }
  }
  List<num> agentNumbers(String key) => [
    for (final record in records)
      if (((record['resources'] as Map?)?['agent'] as Map?)?[key]
          case final num value)
        value,
  ];
  final inputTokens = [
    for (final r in records)
      ((r['tokens'] as Map?)?['input_tokens'] as num? ?? 0),
  ];
  final outputTokens = [
    for (final r in records)
      ((r['tokens'] as Map?)?['output_tokens'] as num? ?? 0),
  ];
  final cacheCreation = [
    for (final r in records)
      ((r['tokens'] as Map?)?['cache_creation_input_tokens'] as num? ?? 0),
  ];
  final cacheRead = [
    for (final r in records)
      ((r['tokens'] as Map?)?['cache_read_input_tokens'] as num? ?? 0),
  ];
  final costs = [for (final r in records) (r['cost_usd'] as num? ?? 0)];
  num sum(List<num> values) =>
      values.fold<num>(0, (total, value) => total + value);
  return {
    'runs': records.length,
    'passed_runs': passes.fold<num>(0, (a, b) => a + b),
    'pass_at_1': passes.isEmpty ? null : sum(passes) / passes.length,
    'human_takeover_count': sum(takeover),
    'human_takeover_rate': takeover.isEmpty
        ? null
        : sum(takeover) / takeover.length,
    'false_green_count': falseGreens.length,
    'false_green_rate': records.isEmpty
        ? null
        : falseGreens.length / records.length,
    'rework_total': sum(rework),
    'rework_mean': rework.isEmpty ? null : sum(rework) / rework.length,
    'rollback_total': sum(rollback),
    'rollback_mean': rollback.isEmpty ? null : sum(rollback) / rollback.length,
    'first_token_ms': statsOf(firstTokens),
    'e2e_ms': statsOf(e2e),
    'session_e2e_ms': statsOf(sessionE2e),
    'tool_ms': statsOf(toolDurations),
    'tool_calls_total': toolDurations.length + _missingToolDurations(records),
    'resources_agent_phase': {
      'sample_count': _sampleCount(records),
      'peak_rss_kb': statsOf(agentNumbers('peak_rss_kb')),
      'peak_pss_kb': statsOf(agentNumbers('peak_pss_kb')),
      'peak_threads': statsOf(agentNumbers('peak_threads')),
      'peak_fd_count': statsOf(agentNumbers('peak_fd_count')),
      'cpu_ticks_delta': statsOf(agentNumbers('cpu_ticks_delta')),
      'loaded_sessions_max': statsOf(agentNumbers('loaded_sessions_max')),
      'pss_complete_runs': [
        for (final r in records)
          if (((r['resources'] as Map?)?['agent'] as Map?)?['pss_complete'] ==
              true)
            1,
      ].length,
    },
    'tokens': {
      'input_tokens_total': sum(inputTokens),
      'output_tokens_total': sum(outputTokens),
      'cache_creation_input_tokens_total': sum(cacheCreation),
      'cache_read_input_tokens_total': sum(cacheRead),
      'input_tokens_mean': inputTokens.isEmpty
          ? null
          : double.parse(
              (sum(inputTokens) / inputTokens.length).toStringAsFixed(2),
            ),
      'output_tokens_mean': outputTokens.isEmpty
          ? null
          : double.parse(
              (sum(outputTokens) / outputTokens.length).toStringAsFixed(2),
            ),
      'provenance': records.isEmpty ? null : records.first['tokens_provenance'],
    },
    'cost_usd_total': sum(costs),
    'cost_usd_mean': costs.isEmpty ? null : sum(costs) / costs.length,
  };
}

int _missingToolDurations(List<Map<String, Object?>> records) {
  var count = 0;
  for (final record in records) {
    final calls = record['tool_calls'];
    if (calls is! List) continue;
    for (final call in calls) {
      if (call is Map && call['duration_ms'] is! num) count++;
    }
  }
  return count;
}

int _sampleCount(List<Map<String, Object?>> records) {
  var count = 0;
  for (final record in records) {
    final agent = ((record['resources'] as Map?)?['agent'] as Map?);
    final n = agent?['sample_count'];
    if (n is num) count += n.toInt();
  }
  return count;
}

String _fmt(Object? value) {
  if (value == null) return 'N/A';
  if (value is double) {
    return value.toStringAsFixed(2);
  }
  return '$value';
}

String _fmtStats(Map<dynamic, dynamic> stats, [String key = 'p50']) =>
    _fmt(stats[key]);

String buildMarkdownReport(Map<String, Object?> summary) {
  final source = summary['source_ref'] as Map;
  final machine = summary['machine'] as Map;
  final taskSet = summary['task_set'] as Map;
  final measurement = summary['measurement'] as Map;
  final overall = summary['overall'] as Map;
  final tasks = summary['tasks'] as Map;
  final buffer = StringBuffer();
  buffer.writeln('# Stash #19 AC1 baseline report');
  buffer.writeln();
  buffer.writeln('- Label: `${summary['label']}`');
  buffer.writeln('- Mode: `${summary['mode']}`');
  buffer.writeln('- Model: `${summary['model']}`');
  buffer.writeln(
    '- Baseline source ref: requested `${source['requested']}`, resolved '
    '`${source['resolved']}`, measured HEAD `${source['head']}`, git available '
    '`${source['git_available']}`, tracked dirty `${source['tracked_dirty']}`, '
    'source hash `${source['source_hash']}`',
  );
  buffer.writeln(
    '- Task set: `${taskSet['version']}` hash `${taskSet['content_hash']}`',
  );
  buffer.writeln(
    '- Runs: ${measurement['total_runs']} total; repetitions per task '
    '`${taskSet['repeats']}`; /proc sample interval '
    '`${taskSet['sample_interval_ms']} ms`',
  );
  buffer.writeln(
    '- Machine: `${machine['os_release']}` (${machine['uname']}), '
    '${machine['cpus']} CPUs, Dart `${machine['dart']}`, /proc sampling '
    'supported `${machine['proc_sampling_supported']}`, CLK_TCK '
    '`${machine['clock_ticks_per_sec']}`',
  );
  buffer.writeln('- Generated: `${summary['generated_at']}`');
  buffer.writeln();
  buffer.writeln('## Overall');
  buffer.writeln();
  buffer.writeln('| Metric | Value | n | min | p50 | p95 | max |');
  buffer.writeln('|---|---|---|---|---|---|---|');
  void latencyRow(String label, Map<dynamic, dynamic> stats) {
    buffer.writeln(
      '| $label | p50/p95 | ${stats['n']} | ${_fmt(stats['min'])} | '
      '${_fmt(stats['p50'])} | ${_fmt(stats['p95'])} | ${_fmt(stats['max'])} |',
    );
  }

  latencyRow('first_token_ms', overall['first_token_ms'] as Map);
  latencyRow('tool_ms', overall['tool_ms'] as Map);
  latencyRow('e2e_ms', overall['e2e_ms'] as Map);
  latencyRow('session_e2e_ms', overall['session_e2e_ms'] as Map);
  buffer.writeln(
    '| pass@1 | ${_fmt(overall['pass_at_1'])} | ${overall['runs']} | 0 | N/A | N/A | 1 |',
  );
  buffer.writeln(
    '| human_takeover | ${overall['human_takeover_count']} '
    '(${_fmt(overall['human_takeover_rate'])}) | ${overall['runs']} | 0 | N/A | N/A | 1 |',
  );
  buffer.writeln(
    '| false_green | ${overall['false_green_count']} '
    '(${_fmt(overall['false_green_rate'])}) | ${overall['runs']} | 0 | N/A | N/A | 1 |',
  );
  buffer.writeln(
    '| rework total/mean | ${overall['rework_total']} / '
    '${_fmt(overall['rework_mean'])} | ${overall['runs']} | N/A | N/A | N/A | N/A |',
  );
  buffer.writeln(
    '| rollback total/mean | ${overall['rollback_total']} / '
    '${_fmt(overall['rollback_mean'])} | ${overall['runs']} | N/A | N/A | N/A | N/A |',
  );
  final resources = overall['resources_agent_phase'] as Map;
  for (final entry in {
    'peak_rss_kb': 'agent peak RSS (kB)',
    'peak_pss_kb': 'agent peak PSS (kB)',
    'peak_threads': 'agent peak threads',
    'peak_fd_count': 'agent peak FDs',
    'cpu_ticks_delta': 'agent CPU ticks delta',
    'loaded_sessions_max': 'loaded sessions max',
  }.entries) {
    final stats = resources[entry.key] as Map;
    buffer.writeln(
      '| ${entry.value} | ${_fmt(stats['p50'])} | ${stats['n']} | '
      '${_fmt(stats['min'])} | ${_fmt(stats['p50'])} | ${_fmt(stats['p95'])} | '
      '${_fmt(stats['max'])} |',
    );
  }
  final tokens = overall['tokens'] as Map;
  buffer.writeln(
    '| tokens (input/output, mean) | ${_fmt(tokens['input_tokens_mean'])} / '
    '${_fmt(tokens['output_tokens_mean'])} (${tokens['provenance']}) | '
    '${overall['runs']} | N/A | N/A | N/A | N/A |',
  );
  buffer.writeln(
    '| cost USD total/mean | ${_fmt(overall['cost_usd_total'])} / '
    '${_fmt(overall['cost_usd_mean'])} (${tokens['provenance']}) | '
    '${overall['runs']} | N/A | N/A | N/A | N/A |',
  );
  buffer.writeln(
    '| UI frame interval / rebuilds | N/A / N/A | 0 | N/A | N/A | N/A | N/A |',
  );
  buffer.writeln('| active timers | N/A | 0 | N/A | N/A | N/A | N/A |');
  buffer.writeln();
  buffer.writeln('## Per task');
  buffer.writeln();
  buffer.writeln(
    '| Task | Class | Runs | hash | pass@1 | takeover | false green | rework | rollback | '
    'first token p50/p95 ms | tool p50/p95 ms | e2e p50/p95 ms | agent RSS/PSS peak kB (p50) | '
    'threads/FD peak (p50) | CPU ticks (p50) |',
  );
  buffer.writeln(
    '|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|',
  );
  for (final entry in tasks.entries) {
    final group = entry.value as Map;
    final taskInfo = (taskSet['tasks'] as List)
        .cast<Map<Object?, Object?>>()
        .firstWhere((task) => task['id'] == entry.key, orElse: () => const {});
    final r = group['resources_agent_phase'] as Map;
    buffer.writeln(
      '| ${entry.key} | ${taskInfo['class']} | ${group['runs']} | '
      '`${taskInfo['content_hash']}` | ${_fmt(group['pass_at_1'])} | '
      '${group['human_takeover_count']} | ${group['false_green_count']} | '
      '${group['rework_total']} | ${group['rollback_total']} | '
      '${_fmtStats(group['first_token_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['first_token_ms'] as Map, 'p95')} | '
      '${_fmtStats(group['tool_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['tool_ms'] as Map, 'p95')} | '
      '${_fmtStats(group['e2e_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['e2e_ms'] as Map, 'p95')} | '
      '${_fmtStats(r['peak_rss_kb'] as Map, 'p50')}/'
      '${_fmtStats(r['peak_pss_kb'] as Map, 'p50')} | '
      '${_fmtStats(r['peak_threads'] as Map, 'p50')}/'
      '${_fmtStats(r['peak_fd_count'] as Map, 'p50')} | '
      '${_fmtStats(r['cpu_ticks_delta'] as Map, 'p50')} |',
    );
  }
  buffer.writeln();
  buffer.writeln('## Fluctuation and sample size');
  buffer.writeln();
  buffer.writeln(
    'Samples: ${measurement['total_runs']} runs '
    '(${tasks.length} tasks x ${taskSet['repeats']} repetitions, fixed). '
    'The table above reports p50/p95, and `summary.json` also carries per-task '
    'min/max/mean for every timing and resource stat. With this sample size '
    'the p95 is the observed maximum; no statistical significance is claimed.',
  );
  buffer.writeln();
  buffer.writeln('## N/A and limits');
  buffer.writeln();
  for (final entry in (summary['na_metrics'] as Map).entries) {
    buffer.writeln('- `${entry.key}`: ${entry.value}');
  }
  for (final line in (summary['limitations'] as List)) {
    buffer.writeln('- $line');
  }
  buffer.writeln();
  buffer.writeln('## Reproduction');
  buffer.writeln();
  buffer.writeln('```sh');
  buffer.writeln('dart run tool/stash19_benchmark/run.dart --help');
  buffer.writeln(
    'dart run tool/stash19_benchmark/run.dart --mode offline --repeat '
    '${taskSet['repeats']} --label baseline --ref ${source['requested']}',
  );
  buffer.writeln('tool/stash19_benchmark/run_online.sh --label candidate');
  buffer.writeln('```');
  buffer.writeln();
  buffer.writeln(
    'Raw records: `records.jsonl`, `resource_samples.jsonl`, and `raw/` '
    '(raw engine event JSONL, verification logs, worker logs, responses). '
    'Metrics and resource samples contain labels, timings and numbers only; '
    'prompt/tool/file text stays in raw logs and is never mixed into the '
    'resource metric stream.',
  );
  return buffer.toString();
}

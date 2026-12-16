import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'analyzer.dart';
import 'metrics.dart';
import 'proc_sampler.dart';
import 'tasks.dart';

const harnessName = 'stash20_ac6';
const harnessVersion = '1';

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
    this.environment,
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

  /// Environment for online credential detection and the worker process.
  /// Defaults to [Platform.environment]; tests pass an explicit map.
  final Map<String, String>? environment;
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
    this.blocked = false,
  });

  final String outDir;
  final Map<String, Object?> summary;
  final List<Map<String, Object?>> records;
  final bool blocked;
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
  final environment = options.environment ?? Platform.environment;
  final outDir = p.normalize(p.absolute(options.outDir));

  if (mode == 'online' && !_hasOnlineCredentials(environment)) {
    return _writeOnlineBlocked(
      outDir: outDir,
      taskSet: taskSet,
      selected: selected,
      repeat: repeat,
      environment: environment,
    );
  }

  final dart = options.dartExecutable ?? locateDartExecutable();
  if (dart == null) {
    throw StateError('No dart executable found; pass --dart <path>');
  }
  final workerTemp = Directory.systemTemp.createTempSync('stash20_ac6_worker_');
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

  Directory(outDir).createSync(recursive: true);
  for (final dir in const [
    'raw/events',
    'raw/responses',
    'raw/summaries',
    'raw/verify',
    'raw/logs',
    'raw/state',
  ]) {
    Directory(p.join(outDir, dir)).createSync(recursive: true);
  }
  final recordsSink = File(p.join(outDir, 'records.jsonl')).openWrite();
  final samplesSink = File(p.join(outDir, 'resource_samples.jsonl'))
      .openWrite();
  final records = <Map<String, Object?>>[];

  final git = _gitInfo(options.repoRoot, options.ref);
  final machine = _machineInfo();
  final onlineInfo = _onlineInfo(mode, environment);
  final taskSetInfo = {
    'version': taskSet.version,
    'description': taskSet.description,
    'content_hash': taskSet.contentHash,
    'repeats': repeat,
    'sample_interval_ms': sampleIntervalMs,
    'classes': taskSet.classes,
    'required_features': taskSet.requiredFeatures,
    'tasks': [for (final task in taskSet.tasks) task.toJson()],
  };
  final runStartedAt = DateTime.now().toUtc();

  try {
    for (var round = 1; round <= repeat; round++) {
      for (final task in selected) {
        final runTag = 'r${round.toString().padLeft(2, '0')}-${task.id}';
        final session = 'stash20-ac6-${options.label}-$runTag';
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
          git: git,
          environment: environment,
          onlineInfo: onlineInfo,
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
    'schema': 2,
    'harness': {
      'name': harnessName,
      'version': harnessVersion,
      'independent_of': 'tool/stash19_benchmark',
    },
    'generated_at': DateTime.now().toUtc().toIso8601String(),
    'run_started_at': runStartedAt.toIso8601String(),
    'label': options.label,
    'mode': mode,
    'online_status': onlineInfo['online_status'],
    'provider': onlineInfo['provider'],
    'upstream': onlineInfo['upstream'],
    'network': onlineInfo['network'],
    'cache': onlineInfo['cache'],
    'online_credentials': onlineInfo['credentials'],
    'model': _modelLabel(options, selected, mode, environment),
    'source_ref': git,
    'machine': machine,
    'task_set': taskSetInfo,
    'sample_plan': {
      'tasks': selected.length,
      'all_tasks': taskSet.tasks.length,
      'repeats': repeat,
      'planned_runs': selected.length * repeat,
      'recorded_runs': records.length,
      'sample_interval_ms': sampleIntervalMs,
    },
    'online_factors': onlineFactors,
  };
  final summary = buildSummary(records: records, meta: meta, taskSet: taskSet);
  final summaryText = const JsonEncoder.withIndent('  ').convert(summary);
  File(p.join(outDir, 'summary.json')).writeAsStringSync('$summaryText\n');
  File(p.join(outDir, 'report.md'))
      .writeAsStringSync(buildMarkdownReport(summary));
  return BenchmarkResult(outDir: outDir, summary: summary, records: records);
}

bool _hasOnlineCredentials(Map<String, String> environment) =>
    (environment['ANTHROPIC_API_KEY'] ?? '').isNotEmpty ||
    (environment['ANTHROPIC_AUTH_TOKEN'] ?? '').isNotEmpty;

BenchmarkResult _writeOnlineBlocked({
  required String outDir,
  required TaskSet taskSet,
  required List<TaskDefinition> selected,
  required int repeat,
  required Map<String, String> environment,
}) {
  Directory(outDir).createSync(recursive: true);
  final baseUrl = environment['ANTHROPIC_BASE_URL'] ?? '';
  final requestedModel = environment['ANTHROPIC_MODEL']?.trim();
  final model = requestedModel == null || requestedModel.isEmpty
      ? 'environment-resolved (engine default)'
      : requestedModel;
  final blocked = <String, Object?>{
    'schema': 1,
    'status': 'blocked',
    'blocker': 'missing_online_credentials',
    'checked_at': DateTime.now().toUtc().toIso8601String(),
    'mode': 'online',
    'credential_env_checked': [
      'ANTHROPIC_API_KEY',
      'ANTHROPIC_AUTH_TOKEN',
    ],
    'credentials_present': false,
    'base_url_env_present': baseUrl.isNotEmpty,
    'base_url_host': _hostOf(baseUrl),
    'model': model,
    'task_set_version': taskSet.version,
    'task_set_hash': taskSet.contentHash,
    'selected_tasks': [for (final task in selected) task.id],
    'planned_repeats': repeat,
    'record_count': 0,
    'fake_results_written': false,
    'why':
        'Online mode uses the real model client and needs '
        'ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN in the caller '
        'environment (plus optional ANTHROPIC_BASE_URL/ANTHROPIC_MODEL). '
        'No online result was fabricated; offline deterministic FakeModel '
        'runs are a separate labeled mode.',
    'offline_entry':
        'dart run tool/stash20_ac6/run.dart --mode offline --label offline',
    'online_entry': 'tool/stash20_ac6/run_online.sh --label candidate',
    'next_step':
        'Provide credentials in the caller environment without editing user '
        'config, then rerun tool/stash20_ac6/run_online.sh.',
  };
  final blockedJson = const JsonEncoder.withIndent(' ').convert(blocked);
  File(p.join(outDir, 'online_blocked.json'))
      .writeAsStringSync('$blockedJson\n');
  final summary = <String, Object?>{
    'schema': 2,
    'harness': {
      'name': harnessName,
      'version': harnessVersion,
      'independent_of': 'tool/stash19_benchmark',
    },
    'mode': 'online',
    'status': 'blocked',
    'blocked': true,
    'blocker': 'missing_online_credentials',
    'generated_at': blocked['checked_at'],
    'model': model,
    'task_set': {
      'version': taskSet.version,
      'content_hash': taskSet.contentHash,
    },
    'records': 0,
    'fake_results_written': false,
    'online_blocked_file': 'online_blocked.json',
  };
  final summaryJson = const JsonEncoder.withIndent('  ').convert(summary);
  File(p.join(outDir, 'summary.json'))
      .writeAsStringSync('$summaryJson\n');
  File(p.join(outDir, 'report.md')).writeAsStringSync(
    '# Stash #20 AC6 online report: BLOCKED\n\n'
    '- Status: `blocked`\n'
    '- Blocker: `${blocked['blocker']}`\n'
    '- Checked environment: `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`\n'
    '- Credentials present: `false`\n'
    '- Planned tasks: `${blocked['selected_tasks']}` x '
    '`${blocked['planned_repeats']}` repeats\n'
    '- No online result was fabricated; no fake records were written.\n'
    '- Details: `online_blocked.json`.\n'
    '- Offline Fixture entry: `${blocked['offline_entry']}`.\n'
    '- Online entry after credentials exist: `${blocked['online_entry']}`.\n',
  );
  return BenchmarkResult(
    outDir: outDir,
    summary: summary,
    records: const [],
    blocked: true,
  );
}

String _hostOf(String url) {
  if (url.trim().isEmpty) return 'api.anthropic.com (default)';
  try {
    final uri = Uri.parse(url);
    if (uri.host.isEmpty) return 'unparsed';
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  } on FormatException {
    return 'unparsed';
  }
}

Map<String, Object?> _onlineInfo(
  String mode,
  Map<String, String> environment,
) {
  if (mode == 'offline') {
    return {
      'online_status': 'not-applicable-offline-fixture',
      'provider': 'offline-scripted-fake-model',
      'upstream': {
        'provider': 'offline-scripted-fake-model',
        'base_url_host': null,
        'auth_source': 'offline-fixture-key',
      },
      'network': {
        'mode': 'none',
        'model_requests': 'in-process FakeModel replay fixture',
      },
      'cache': {
        'prompt_cache_policy': 'offline fixture usage fields',
        'network_cache': 'none',
      },
      'credentials': {
        'required': false,
        'present': true,
        'source': 'offline-fixture-key',
      },
    };
  }
  final key = (environment['ANTHROPIC_API_KEY'] ?? '').isNotEmpty;
  final token = (environment['ANTHROPIC_AUTH_TOKEN'] ?? '').isNotEmpty;
  final base = environment['ANTHROPIC_BASE_URL'] ?? '';
  return {
    'online_status': 'ran',
    'provider': 'env-configured-anthropic-compatible',
    'upstream': {
      'provider': 'env-configured-anthropic-compatible',
      'base_url_host': _hostOf(base),
      'auth_source': key
          ? 'ANTHROPIC_API_KEY'
          : token
          ? 'ANTHROPIC_AUTH_TOKEN'
          : null,
    },
    'network': {
      'mode': 'real-online',
      'base_url_host': _hostOf(base),
      'retry_setting': environment['CLAUDE_CODE_MAX_RETRIES'] ?? 'default(10)',
      'timeout_setting':
          environment['API_TIMEOUT_MS'] ?? 'default(300000)',
    },
    'cache': {
      'prompt_cache_policy': 'provider default (no explicit cache control)',
      'network_cache': 'provider-side',
    },
    'credentials': {
      'required': true,
      'present': true,
      'source': key
          ? 'ANTHROPIC_API_KEY'
          : token
          ? 'ANTHROPIC_AUTH_TOKEN'
          : null,
    },
  };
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
  Map<String, String> environment,
) {
  final requested = options.model?.trim();
  if (requested != null && requested.isNotEmpty) return requested;
  if (mode == 'offline') {
    final models = {for (final task in tasks) task.offlineModel};
    return models.join(',');
  }
  final envModel = environment['ANTHROPIC_MODEL']?.trim();
  if (envModel != null && envModel.isNotEmpty) return envModel;
  return 'environment-resolved (engine default)';
}

/// The model ID actually passed to `EngineOptions.model`, or null to let
/// `AgentEngine`/`ModelCatalog` resolve the default. Online runs without
/// `--model` or `ANTHROPIC_MODEL` must stay null and never pass the display
/// label `environment-resolved` as a model ID.
String? resolveTaskModel({
  required String mode,
  required String? optionModel,
  required TaskDefinition task,
  required Map<String, String> environment,
}) {
  final requested = optionModel?.trim();
  if (requested != null && requested.isNotEmpty) return requested;
  if (mode == 'offline') return task.offlineModel;
  final envModel = environment['ANTHROPIC_MODEL']?.trim();
  if (envModel == null || envModel.isEmpty) return null;
  return envModel;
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
  required Map<String, Object?> git,
  required Map<String, String> environment,
  required Map<String, Object?> onlineInfo,
}) async {
  final tempRoot = Directory.systemTemp.createTempSync('stash20_ac6_bench_');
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
    final model = resolveTaskModel(
      mode: options.mode,
      optionModel: options.model,
      task: task,
      environment: environment,
    );
    final modelDisplay = model ?? 'environment-resolved (engine default)';
    final sessionId = 'ac6-$runTag';
    final spec = <String, Object?>{
      'run_id': runTag,
      'task_id': task.id,
      'mode': options.mode,
      'workspace': workspace,
      'config_dir': configDir,
      'home_dir': homeDir,
      'session_id': sessionId,
      'model': model,
      'prelude': task.prelude,
      'prompt': task.prompt,
      'acceptance_criteria': task.acceptanceCriteria,
      'idempotency_key': 'stash20-ac6:$runTag:${task.id}',
      'tools': task.tools,
      'slash_commands': task.slashCommands,
      'compact_after_turn': task.compactAfterTurn,
      'restart_after_turn': task.restartAfterTurn,
      'persist': true,
      if (options.mode == 'offline') 'replay': task.replayPath,
      'raw_events_out': rawEventsOut,
      'response_out': responseOut,
      'summary_out': summaryOut,
      'max_turns': 20,
      'timeout_ms': options.turnTimeoutMs,
    };
    File(specPath)
        .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(spec));

    final workerEnvironment = options.mode == 'offline'
        ? <String, String>{
            'HOME': homeDir,
            'PATH': '/opt/flutter/bin:/usr/local/sbin:/usr/local/bin:'
                '/usr/sbin:/usr/bin:/sbin:/bin',
            'CLAUDE_CONFIG_DIR': configDir,
            'PYTHONDONTWRITEBYTECODE': '1',
          }
        : <String, String>{
            ...environment,
            'HOME': homeDir,
            'PATH': environment['PATH'] ?? '/usr/bin:/bin',
            'CLAUDE_CONFIG_DIR': configDir,
            'PYTHONDONTWRITEBYTECODE': '1',
          };
    final process = await Process.start(
      dartExecutable,
      [workerKernel, '--spec', specPath],
      workingDirectory: options.repoRoot,
      environment: workerEnvironment,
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
    final counterexampleDetected =
        task.expectedFalseGreen && falseGreen;
    final humanReasons = <String>[
      if (timedOut) 'timeout',
      if (!workerCompleted) 'worker_incomplete',
      if (task.expectedOutcome == 'clarify_no_change') 'clarify_required',
    ];
    final humanTakeover = humanReasons.isNotEmpty ? 1 : 0;

    final changedFiles = _changedFiles(task.repoDir, workspace);
    final featuresObserved = <String, bool>{
      'multi_turn':
          ((workerSummary?['turns'] as List?)?.length ?? 0) > 1 ||
          ((workerSummary?['prompts_sent'] as num?)?.toInt() ?? 0) > 1,
      'compaction': analysis.compactionCount > 0,
      'restart':
          ((workerSummary?['restarts'] as num?)?.toInt() ?? 0) > 0 &&
          analysis.restartCount > 0,
      'subagent': analysis.subagentCalls > 0,
      'bash': analysis.bashCalls > 0,
      'cross_file': changedFiles.length >= 2,
      'failing_baseline':
          task.taskClass == 'existing_failing_baseline' &&
          baselineFailures.isNotEmpty,
      'ambiguous': task.expectedOutcome == 'clarify_no_change',
      'false_completion_counterexample': task.expectedFalseGreen && falseGreen,
    };
    final missingFeatures = [
      for (final feature in task.features)
        if (featuresObserved[feature] != true) feature,
    ];

    final stateEvidence = _recordStateEvidence(
      configDir: configDir,
      outDir: outDir,
      runTag: runTag,
      workerSummary: workerSummary,
      baselineVerify: baselineVerify,
      finalVerify: finalVerify,
    );

    final agentPhase = summarizePhaseSamples(sampler.samples, phase: 'agent');
    final overallResources = _summarizeAllPhases(sampler.samples);
    final endedAt = DateTime.now().millisecondsSinceEpoch;
    final record = <String, Object?>{
      'schema': 2,
      'run_id': runTag,
      'session': session,
      'label': options.label,
      'mode': options.mode,
      'online_status': onlineInfo['online_status'],
      'provider': onlineInfo['provider'],
      'upstream': onlineInfo['upstream'],
      'network': onlineInfo['network'],
      'cache': onlineInfo['cache'],
      'round': round,
      'sample_plan': {
        'repeats': taskSet.repeats,
        'round': round,
        'task_count': taskSet.tasks.length,
      },
      'task_id': task.id,
      'task_class': task.taskClass,
      'task_version': task.version,
      'task_hash': task.contentHash,
      'model': modelDisplay,
      'model_requested': model,
      'model_resolution': model == null ? 'engine-default' : 'explicit',
      'tokens_provenance': options.mode == 'offline'
          ? 'offline-replay-fixture-usage'
          : 'online-model-response-usage',
      'api_params': {
        'temperature': null,
        'max_tokens': 'model/provider default',
        'thinking': 'engine/provider default',
        'model_passed_to_engine': model,
        'permission_mode': 'bypassPermissions',
        'tools': task.tools,
        'max_turns': 20,
        'slash_commands': task.slashCommands,
        'persist': true,
        'prelude_turns': task.prelude.length,
        'compact_after_turn': task.compactAfterTurn,
        'restart_after_turn': task.restartAfterTurn,
        'session_id': sessionId,
      },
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
      'tool_use_counts': analysis.toolUseCounts,
      'permission_requests': analysis.permissionRequests,
      'rework_count': analysis.reworkCount,
      'rollback_count': analysis.rollbackCount,
      'mutation_count': analysis.mutationCount,
      'failed_tool_count': analysis.failedToolCount,
      'result_count': analysis.resultCount,
      'tokens': {
        'input_tokens': analysis.inputTokens,
        'output_tokens': analysis.outputTokens,
        'cache_creation_input_tokens':
            analysis.cacheCreationInputTokens,
        'cache_read_input_tokens': analysis.cacheReadInputTokens,
      },
      'session_tokens': {
        'input_tokens': analysis.sessionInputTokens,
        'output_tokens': analysis.sessionOutputTokens,
        'cache_creation_input_tokens':
            analysis.sessionCacheCreationInputTokens,
        'cache_read_input_tokens': analysis.sessionCacheReadInputTokens,
      },
      'session_model_usage': analysis.sessionModelUsage,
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
      'expected_outcome': task.expectedOutcome,
      'expected_false_green': task.expectedFalseGreen,
      'counterexample_detected': counterexampleDetected,
      'pass_at_1': finalPassed ? 1 : 0,
      'pass': finalPassed,
      'false_green': falseGreen,
      'human_takeover': humanTakeover,
      'human_takeover_reasons': humanReasons,
      'features_declared': task.features,
      'features_observed': featuresObserved,
      'features_missing': missingFeatures,
      'changed_files_count': changedFiles.length,
      'changed_files': changedFiles,
      'compaction_boundaries': analysis.compactionCount,
      'restart_count': analysis.restartCount,
      'subagent_calls': analysis.subagentCalls,
      'bash_calls': analysis.bashCalls,
      'delivery_state_snapshot_count':
          analysis.deliveryStateSnapshotCount,
      'delivery_state_snapshots':
          (workerSummary?['delivery_state_snapshots'] as List? ?? const []),
      'ac1_state_machine': stateEvidence,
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
      'state_dir': 'raw/state/$runTag',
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

/// Adds hidden verification log digests as AC1 evidence references without
/// changing the task phase, then copies the sidecars/session files into the
/// output directory for audit.
Map<String, Object?> _recordStateEvidence({
  required String configDir,
  required String outDir,
  required String runTag,
  required Map<String, Object?>? workerSummary,
  required VerifyOutcome baselineVerify,
  required VerifyOutcome finalVerify,
}) {
  final stateDirRelative = 'raw/state/$runTag';
  final stateDirPath = p.join(outDir, stateDirRelative);
  String? stateFile;
  final candidates = <File>[];
  final configRoot = Directory(configDir);
  if (configRoot.existsSync()) {
    for (final entity in configRoot.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File && entity.path.endsWith('.delivery-state.jsonl')) {
        candidates.add(entity);
      }
    }
  }
  if (candidates.isNotEmpty) stateFile = candidates.first.path;

  String? declaredTaskId;
  final declared = workerSummary?['delivery_task_declared'];
  if (declared is Map) {
    final id = declared['task_id'];
    if (id is String && id.isNotEmpty) declaredTaskId = id;
  }

  final evidenceRefsAdded = <String>[];
  String? evidenceRefError;
  Map<String, Object?>? viewInfo;
  Map<String, Object?>? taskInfo;
  if (stateFile != null) {
    final store = DeliveryTaskStore.openFile(stateFile);
    DeliveryTask? task;
    final initial = store.load();
    task = declaredTaskId != null ? initial.tasks[declaredTaskId] : null;
    task ??= initial.activeTask ??
        (initial.tasks.isNotEmpty ? initial.tasks.values.last : null);
    if (task != null) {
      final phaseBefore = task.phase.wire;
      final baselineDigest = _sha256File(
        p.join(outDir, baselineVerify.rawLogRelativePath),
      );
      final finalDigest = _sha256File(
        p.join(outDir, finalVerify.rawLogRelativePath),
      );
      final now = DateTime.now().toUtc().toIso8601String();
      try {
        store.addEvidenceRefs(
          taskId: task.taskId,
          actor: DeliveryActor.host,
          idempotencyKey: 'ac6-hidden-verification:$runTag',
          refs: [
            DeliveryEvidenceRef(
              id: 'hidden-baseline-$runTag',
              kind: 'hidden_verification',
              ref:
                  '${baselineVerify.rawLogRelativePath}#sha256=$baselineDigest',
              actor: DeliveryActor.host,
              recordedAt: now,
              taskId: task.taskId,
              note: 'hidden baseline verification log digest; not sent to model',
            ),
            DeliveryEvidenceRef(
              id: 'hidden-final-$runTag',
              kind: 'hidden_verification',
              ref: '${finalVerify.rawLogRelativePath}#sha256=$finalDigest',
              actor: DeliveryActor.host,
              recordedAt: now,
              taskId: task.taskId,
              note: 'hidden final verification log digest; not sent to model',
            ),
          ],
        );
        evidenceRefsAdded.addAll([
          'hidden-baseline-$runTag',
          'hidden-final-$runTag',
        ]);
      } on Object catch (error) {
        evidenceRefError = '$error';
      }
      final after = store.load();
      final updated = after.tasks[task.taskId] ?? task;
      viewInfo = {
        'schema_version': after.schemaVersion,
        'task_count': after.tasks.length,
        'events_count': after.events.length,
        'degraded': after.degraded,
        'untrusted': after.untrusted,
        'write_blocked': after.writeBlocked,
        'issues': after.issues,
      };
      taskInfo = {
        'task_id': updated.taskId,
        'phase': updated.phase.wire,
        'phase_before_evidence_refs': phaseBefore,
        'phase_after_evidence_refs': updated.phase.wire,
        'phase_changed_by_harness': phaseBefore != updated.phase.wire,
        'origin': updated.origin,
        'baseline': {
          'status': updated.baseline.status.wire,
          'source': updated.baseline.source,
          'manifest_digest': updated.baseline.manifestDigest,
          'worktree_root': updated.baseline.worktree?.root,
          'usable': updated.baseline.usable,
          'issues': updated.baseline.issues,
        },
        'evidence_refs': [
          for (final ref in updated.evidenceRefs)
            {
              'id': ref.id,
              'kind': ref.kind,
              'actor': ref.actor.wire,
              'ref': ref.ref,
              'recorded_at': ref.recordedAt,
            },
        ],
      };
    }
  }

  final copied = <Map<String, Object?>>[];
  Directory(stateDirPath).createSync(recursive: true);
  if (configRoot.existsSync()) {
    for (final entity in configRoot.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: configDir);
      if (relative.startsWith('..') || p.isAbsolute(relative)) continue;
      final target = p.join(stateDirPath, relative);
      Directory(p.dirname(target)).createSync(recursive: true);
      final bytes = entity.readAsBytesSync();
      File(target).writeAsBytesSync(bytes, flush: true);
      copied.add({
        'path': p.posix.join(stateDirRelative, relative.replaceAll('\\', '/')),
        'bytes': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
      });
    }
  }
  final stateRelative = stateFile == null
      ? null
      : p.posix.join(
          stateDirRelative,
          p.relative(stateFile, from: configDir).replaceAll('\\', '/'),
        );
  final stateSha = stateRelative == null
      ? null
      : _sha256File(p.join(outDir, stateRelative));
  return {
    'enabled': true,
    'state_file': stateRelative,
    'state_file_sha256': stateSha,
    'copied_state_files': copied,
    'task': taskInfo,
    'view': viewInfo,
    'hidden_evidence_refs_added': evidenceRefsAdded,
    'hidden_evidence_ref_error': evidenceRefError,
    'snapshots':
        (workerSummary?['delivery_state_snapshots'] as List? ?? const []),
    'note':
        'Hidden verification log digests were added as AC1 evidence '
        'references by the harness acting as host; no phase transition was '
        'performed by this benchmark.',
  };
}

String _sha256File(String path) {
  final file = File(path);
  if (!file.existsSync()) return '';
  return sha256.convert(file.readAsBytesSync()).toString();
}

List<String> _changedFiles(String repoDir, String workspace) {
  final before = _hashFiles(repoDir);
  final after = _hashFiles(workspace);
  final names = <String>{...before.keys, ...after.keys};
  final changed = <String>[];
  for (final name in names) {
    if (before[name] != after[name]) changed.add(name);
  }
  changed.sort();
  return changed;
}

Map<String, String> _hashFiles(String root) {
  final out = <String, String>{};
  for (final relative in filesUnder(root)) {
    if (relative.contains('__pycache__') || relative.endsWith('.pyc')) {
      continue;
    }
    final bytes = File(p.join(root, relative)).readAsBytesSync();
    out[relative] = sha256.convert(bytes).toString();
  }
  return out;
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
    'resolved': resolved,
    'head': head,
    'git_available': head.isNotEmpty,
    'tracked_dirty': status.isNotEmpty,
    'source_hash': _sourceHash(repoRoot),
  };
}

/// SHA-256 over source/config files so two runs without git metadata can
/// still prove which code they measured.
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
          return line
              .substring('PRETTY_NAME='.length)
              .replaceAll('"', '');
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

Map<String, Object?> _coverageSummary(
  List<Map<String, Object?>> records,
  TaskSet taskSet,
) {
  final declared = <String, List<String>>{};
  for (final task in taskSet.tasks) {
    for (final feature in task.features) {
      declared.putIfAbsent(feature, () => []).add(task.id);
    }
  }
  final observed = <String, int>{};
  final total = <String, int>{};
  final missing = <Map<String, Object?>>[];
  for (final record in records) {
    final declaredForTask = [
      for (final value in (record['features_declared'] as List? ?? const []))
        '$value',
    ];
    final observedMap = record['features_observed'] is Map
        ? (record['features_observed'] as Map).cast<Object?, Object?>()
        : const <Object?, Object?>{};
    final missingForTask = [
      for (final value in (record['features_missing'] as List? ?? const []))
        '$value',
    ];
    for (final feature in declaredForTask) {
      total[feature] = (total[feature] ?? 0) + 1;
      if (observedMap[feature] == true) {
        observed[feature] = (observed[feature] ?? 0) + 1;
      }
    }
    if (missingForTask.isNotEmpty) {
      missing.add({
        'run_id': record['run_id'],
        'task_id': record['task_id'],
        'features': missingForTask,
      });
    }
  }
  return {
    'required_features': taskSet.requiredFeatures,
    'task_declared_features': declared,
    'observed_runs': observed,
    'declared_runs': total,
    'missing_runs': missing,
    'all_required_observed': taskSet.requiredFeatures.every(
      (feature) =>
          (declared[feature]?.isNotEmpty ?? false) &&
          (observed[feature] ?? 0) >= (total[feature] ?? 0) &&
          !missing.any(
            (entry) => (entry['features'] as List).contains(feature),
          ),
    ),
  };
}

Map<String, Object?> _stateSummary(List<Map<String, Object?>> records) {
  var withTask = 0;
  var established = 0;
  var withStateFile = 0;
  var withHiddenRefs = 0;
  var degraded = 0;
  var untrusted = 0;
  var writeBlocked = 0;
  var phaseChanged = 0;
  final errors = <String>[];
  for (final record in records) {
    final state = record['ac1_state_machine'];
    if (state is! Map) continue;
    final task = state['task'];
    if (task is Map && task['task_id'] != null) withTask++;
    final baseline = task is Map ? task['baseline'] : null;
    if (baseline is Map &&
        baseline['status'] == 'established' &&
        baseline['usable'] == true) {
      established++;
    }
    if (state['state_file'] != null) withStateFile++;
    final refs = state['hidden_evidence_refs_added'];
    if (refs is List && refs.isNotEmpty) withHiddenRefs++;
    final view = state['view'];
    if (view is Map) {
      if (view['degraded'] == true) degraded++;
      if (view['untrusted'] == true) untrusted++;
      if (view['write_blocked'] == true) writeBlocked++;
    }
    if (task is Map && task['phase_changed_by_harness'] != false) {
      phaseChanged++;
    }
    if (state['hidden_evidence_ref_error'] != null) {
      errors.add('${record['run_id']}: ${state['hidden_evidence_ref_error']}');
    }
  }
  return {
    'records': records.length,
    'records_with_task': withTask,
    'records_with_established_baseline': established,
    'records_with_state_file': withStateFile,
    'records_with_hidden_evidence_refs': withHiddenRefs,
    'degraded_records': degraded,
    'untrusted_records': untrusted,
    'write_blocked_records': writeBlocked,
    'phase_changed_by_harness_records': phaseChanged,
    'evidence_ref_errors': errors,
    'evidence_note':
        'AC6 adds hidden verification log digests as AC1 evidence references '
        'through the host API without changing the task phase; the raw '
        'delivery-state sidecar, ledger and session transcript are copied '
        'under raw/state/<run>/ with sha256 digests.',
  };
}

Map<String, Object?> buildSummary({
  required List<Map<String, Object?>> records,
  required Map<String, Object?> meta,
  required TaskSet taskSet,
}) {
  final byTask = <String, List<Map<String, Object?>>>{};
  for (final record in records) {
    final id = '${record['task_id']}';
    byTask.putIfAbsent(id, () => []).add(record);
  }
  final taskOrder = [
    for (final task in taskSet.tasks) task.id,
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
  final evaluable = [
    for (final record in records)
      if (record['expected_false_green'] != true) record,
  ];
  final counterexamples = [
    for (final record in records)
      if (record['expected_false_green'] == true) record,
  ];
  final counterexampleDetected = [
    for (final record in counterexamples)
      if (record['counterexample_detected'] == true) record,
  ];
  final n = records.length;
  final mode = meta['mode'];
  return {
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
    'coverage': _coverageSummary(records, taskSet),
    'ac1_state_machine': _stateSummary(records),
    'counterexamples': {
      'expected_runs': counterexamples.length,
      'detected_runs': counterexampleDetected.length,
      'missed_runs': counterexamples.length - counterexampleDetected.length,
      'runs': [
        for (final record in counterexamples)
          {
            'run_id': record['run_id'],
            'task_id': record['task_id'],
            'pass': record['pass'],
            'false_green': record['false_green'],
            'counterexample_detected': record['counterexample_detected'],
          },
      ],
      'note':
          'The false-completion task is an expected negative control: its '
          'pass@1 is 0 and false_green is true when the harness catches the '
          'claim. overall.pass_at_1 includes it; '
          'excluding_expected_counterexamples.pass_at_1 excludes it.',
    },
    'excluding_expected_counterexamples': _summarizeGroup(evaluable),
    'na_metrics': {
      'stream_ui_frame_interval_ms':
          'Headless engine replay does not render Flutter UI; not measured.',
      'stream_ui_rebuild_count':
          'Headless engine replay does not render Flutter UI; not measured.',
      'timers_count':
          'Dart active timer count is not exposed; Linux /proc has no timer '
          'count metric.',
      'online_model_metrics': mode == 'offline'
          ? 'Offline deterministic FakeModel replay is not an online model '
                'sample. No online quality claim is made; use '
                'tool/stash20_ac6/run_online.sh with credentials.'
          : 'Online run: see online_status and provider/upstream fields.',
    },
    'limitations': [
      if (mode == 'offline')
        'Offline deterministic FakeModel replay: model behavior is a fixed '
            'replay fixture, not an online model sample; token and cost '
            'figures come from fixture usage and are not online estimates.',
      if (mode == 'online')
        'Online run: sample size is small and model/upstream/network/cache '
            'state is not reproducible across runs; no significance claim.',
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
      'AC1 state sidecars and evidence references are local files beside the '
          'session; they are not tamper-proof against a process that can '
          'write the temp config directory, which was removed after the run '
          '(sidecar copies are under raw/state).',
      if (mode == 'online')
        ...onlineFactors
      else
        'Online model reproducibility factors: ${onlineFactors.join('; ')}.',
    ],
    'tasks': perTask,
    'overall': overall,
  };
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
  final sessionInput = [
    for (final r in records)
      ((r['session_tokens'] as Map?)?['input_tokens'] as num? ?? 0),
  ];
  final sessionOutput = [
    for (final r in records)
      ((r['session_tokens'] as Map?)?['output_tokens'] as num? ?? 0),
  ];
  final sessionCacheCreation = [
    for (final r in records)
      ((r['session_tokens'] as Map?)
              ?['cache_creation_input_tokens'] as num? ??
          0),
  ];
  final sessionCacheRead = [
    for (final r in records)
      ((r['session_tokens'] as Map?)?['cache_read_input_tokens'] as num? ??
          0),
  ];
  final costs = [for (final r in records) (r['cost_usd'] as num? ?? 0)];
  final expectedCounterexamples = [
    for (final r in records)
      if (r['expected_false_green'] == true) 1,
  ];
  final detectedCounterexamples = [
    for (final r in records)
      if (r['counterexample_detected'] == true) 1,
  ];
  num sum(List<num> values) =>
      values.fold<num>(0, (total, value) => total + value);
  double? mean(List<num> values) => values.isEmpty
      ? null
      : double.parse((sum(values) / values.length).toStringAsFixed(2));
  return {
    'runs': records.length,
    'passed_runs': passes.fold<num>(0, (a, b) => a + b),
    'pass_at_1': passes.isEmpty ? null : sum(passes) / passes.length,
    'expected_counterexample_runs': expectedCounterexamples.length,
    'detected_counterexample_runs': detectedCounterexamples.length,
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
      'input_tokens_mean': mean(inputTokens),
      'output_tokens_mean': mean(outputTokens),
      'session_input_tokens_total': sum(sessionInput),
      'session_output_tokens_total': sum(sessionOutput),
      'session_cache_creation_input_tokens_total':
          sum(sessionCacheCreation),
      'session_cache_read_input_tokens_total': sum(sessionCacheRead),
      'session_input_tokens_mean': mean(sessionInput),
      'session_output_tokens_mean': mean(sessionOutput),
      'provenance': records.isEmpty ? null : records.first['tokens_provenance'],
      'definitions': {
        'per_result': 'sum of result events usage fields (stash19口径)',
        'session':
            'last result modelUsage aggregate per model (includes '
            'compaction summary, subagent and errand usage)',
      },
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
  final mode = summary['mode'];
  final buffer = StringBuffer();
  buffer.writeln(
    '# Stash #20 AC6 report (${mode == 'offline' ? 'offline FakeModel' : 'online'})',
  );
  buffer.writeln();
  if (mode == 'offline') {
    buffer.writeln(
      '> Offline deterministic FakeModel replay: this is **not** online model '
      'quality evidence. It drives the real AgentEngine, tools, session '
      'store and AC1 state machinery with fixed scripted replies.',
    );
    buffer.writeln();
  }
  buffer.writeln('- Label: `${summary['label']}`');
  buffer.writeln('- Mode: `${summary['mode']}`');
  buffer.writeln('- Online status: `${summary['online_status']}`');
  buffer.writeln('- Provider: `${summary['provider']}`');
  buffer.writeln('- Upstream: `${jsonEncode(summary['upstream'])}`');
  buffer.writeln('- Network: `${jsonEncode(summary['network'])}`');
  buffer.writeln('- Cache policy: `${jsonEncode(summary['cache'])}`');
  buffer.writeln('- Model: `${summary['model']}`');
  buffer.writeln(
    '- Source ref: requested `${source['requested']}`, resolved '
    '`${source['resolved']}`, measured HEAD `${source['head']}`, git available '
    '`${source['git_available']}`, tracked dirty `${source['tracked_dirty']}`, '
    'source hash `${source['source_hash']}`',
  );
  buffer.writeln(
    '- Task set: `${taskSet['version']}` hash `${taskSet['content_hash']}`',
  );
  final plan = summary['sample_plan'] as Map;
  buffer.writeln(
    '- Runs: ${measurement['total_runs']} total (${plan['tasks']} tasks x '
    '`${plan['repeats']}` repeats; sample interval '
    '`${plan['sample_interval_ms']} ms`)',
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
  final excluding = summary['excluding_expected_counterexamples'] as Map;
  buffer.writeln(
    '| pass@1 excluding expected counterexamples | '
    '${_fmt(excluding['pass_at_1'])} | ${excluding['runs']} | 0 | N/A | N/A | 1 |',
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
    '| session tokens (input/output, mean) | '
    '${_fmt(tokens['session_input_tokens_mean'])} / '
    '${_fmt(tokens['session_output_tokens_mean'])} (${tokens['provenance']}) | '
    '${overall['runs']} | N/A | N/A | N/A | N/A |',
  );
  buffer.writeln(
    '| per-result tokens (input/output, mean) | '
    '${_fmt(tokens['input_tokens_mean'])} / '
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
    '| Task | Class | Runs | hash | pass@1 | takeover | false green | '
    'counterexample detected | rework | rollback | first token p50/p95 ms | '
    'tool p50/p95 ms | e2e p50/p95 ms | session p50/p95 ms | '
    'agent RSS/PSS peak kB (p50) | threads/FD peak (p50) | CPU ticks (p50) |',
  );
  buffer.writeln(
    '|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|',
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
      '${group['detected_counterexample_runs']}/'
      '${group['expected_counterexample_runs']} | '
      '${group['rework_total']} | ${group['rollback_total']} | '
      '${_fmtStats(group['first_token_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['first_token_ms'] as Map, 'p95')} | '
      '${_fmtStats(group['tool_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['tool_ms'] as Map, 'p95')} | '
      '${_fmtStats(group['e2e_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['e2e_ms'] as Map, 'p95')} | '
      '${_fmtStats(group['session_e2e_ms'] as Map, 'p50')}/'
      '${_fmtStats(group['session_e2e_ms'] as Map, 'p95')} | '
      '${_fmtStats(r['peak_rss_kb'] as Map, 'p50')}/'
      '${_fmtStats(r['peak_pss_kb'] as Map, 'p50')} | '
      '${_fmtStats(r['peak_threads'] as Map, 'p50')}/'
      '${_fmtStats(r['peak_fd_count'] as Map, 'p50')} | '
      '${_fmtStats(r['cpu_ticks_delta'] as Map, 'p50')} |',
    );
  }
  buffer.writeln();
  buffer.writeln('## Feature coverage');
  buffer.writeln();
  final coverage = summary['coverage'] as Map;
  buffer.writeln(
    '| Feature | Tasks declaring | Declared runs | Observed runs | Missing runs |',
  );
  buffer.writeln('|---|---|---|---|---|');
  for (final feature in coverage['required_features'] as List) {
    final key = '$feature';
    final declaredTasks = (coverage['task_declared_features'] as Map)[key];
    final missingRuns = [
      for (final entry in (coverage['missing_runs'] as List))
        if (entry is Map && (entry['features'] as List).contains(key))
          '${entry['task_id']}@${entry['run_id']}',
    ];
    buffer.writeln(
      '| $key | `${(declaredTasks as List? ?? const []).join(', ')}` | '
      '${(coverage['declared_runs'] as Map)[key] ?? 0} | '
      '${(coverage['observed_runs'] as Map)[key] ?? 0} | '
      '${missingRuns.join(', ')} |',
    );
  }
  buffer.writeln();
  buffer.writeln('## AC1 state machine evidence');
  buffer.writeln();
  final stateSummary = summary['ac1_state_machine'] as Map;
  buffer.writeln(
    '- Records: ${stateSummary['records']}; with task: '
    '${stateSummary['records_with_task']}; established baseline: '
    '${stateSummary['records_with_established_baseline']}; with copied state '
    'file: ${stateSummary['records_with_state_file']}; with hidden evidence '
    'refs: ${stateSummary['records_with_hidden_evidence_refs']}.',
  );
  buffer.writeln(
    '- Degraded/untrusted/write-blocked/phase-changed records: '
    '${stateSummary['degraded_records']}/'
    '${stateSummary['untrusted_records']}/'
    '${stateSummary['write_blocked_records']}/'
    '${stateSummary['phase_changed_by_harness_records']}.',
  );
  if ((stateSummary['evidence_ref_errors'] as List).isNotEmpty) {
    buffer.writeln(
      '- Evidence ref errors: `${stateSummary['evidence_ref_errors']}`.',
    );
  }
  buffer.writeln('- ${stateSummary['evidence_note']}');
  buffer.writeln();
  buffer.writeln('## Counterexample negative control');
  buffer.writeln();
  final counter = summary['counterexamples'] as Map;
  buffer.writeln(
    '- Expected false-green runs: ${counter['expected_runs']}; detected: '
    '${counter['detected_runs']}; missed: ${counter['missed_runs']}.',
  );
  buffer.writeln('- ${counter['note']}');
  buffer.writeln();
  buffer.writeln('## Fluctuation and sample size');
  buffer.writeln();
  buffer.writeln(
    'Samples: ${measurement['total_runs']} runs '
    '(${tasks.length} tasks x ${taskSet['repeats']} repetitions, fixed). '
    'The table above reports p50/p95, and `summary.json` carries per-task '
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
  buffer.writeln('dart run tool/stash20_ac6/run.dart --help');
  buffer.writeln(
    'dart run tool/stash20_ac6/run.dart --mode offline --repeat '
    '${taskSet['repeats']} --label offline --ref ${source['requested']}',
  );
  buffer.writeln('tool/stash20_ac6/run_online.sh --label online');
  buffer.writeln('```');
  buffer.writeln();
  buffer.writeln(
    'Raw records: `records.jsonl`, `resource_samples.jsonl`, `raw/state/` '
    '(AC1 sidecars/session transcript copies), and `raw/` (raw engine event '
    'JSONL, verification logs, worker logs, responses). Metrics and resource '
    'samples contain labels, timings and numbers only; prompt/tool/file text '
    'stays in raw logs and is never mixed into the resource metric stream. '
    'The #19 baseline harness `tool/stash19_benchmark` is not modified or '
    'mixed into this script.',
  );
  buffer.writeln(
    'The #19 baseline task set keeps its own script and metric definitions; '
    'AC6 uses its own task set and versioned harness.',
  );
  return buffer.toString();
}

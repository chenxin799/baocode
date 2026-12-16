// One Stash #20 AC6 benchmark agent session, driven by a spec and writing
// raw JSONL. It drives the real AgentEngine with either deterministic offline
// FakeModel replay or the caller's real online model environment. The worker
// never receives hidden verification files or expected evidence.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/testing.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'lib/analyzer.dart';
import 'lib/replay.dart';
import 'lib/tasks.dart';

Future<void> main(List<String> arguments) async {
  String? specPath;
  for (var i = 0; i < arguments.length; i++) {
    if (arguments[i] == '--spec' && i + 1 < arguments.length) {
      specPath = arguments[++i];
    }
  }
  if (specPath == null) {
    stderr.writeln('usage: worker.dart --spec <spec.json>');
    exit(64);
  }
  final spec = (jsonDecode(File(specPath).readAsStringSync()) as Map)
      .cast<String, Object?>();
  exit(await _runWorker(spec));
}

Future<int> _runWorker(Map<String, Object?> spec) async {
  final workspace = '${spec['workspace']}';
  final configDir = '${spec['config_dir']}';
  final homeDir = '${spec['home_dir']}';
  final mode = '${spec['mode']}';
  final model = '${spec['model'] ?? ''}';
  final sessionId = '${spec['session_id']}';
  final prelude = [
    for (final value in (spec['prelude'] as List? ?? const [])) '$value',
  ];
  final prompt = '${spec['prompt']}';
  final acceptanceCriteria = [
    for (final value
        in (spec['acceptance_criteria'] as List? ?? const []))
      '$value',
  ];
  final idempotencyKey = '${spec['idempotency_key']}';
  final tools = [
    for (final value in (spec['tools'] as List? ?? const [])) '$value',
  ];
  final slashCommands = spec['slash_commands'] == true;
  final compactAfterTurn = (spec['compact_after_turn'] as num?)?.toInt();
  final restartAfterTurn = (spec['restart_after_turn'] as num?)?.toInt();
  final rawEventsOut = '${spec['raw_events_out']}';
  final responseOut = '${spec['response_out']}';
  final summaryOut = '${spec['summary_out']}';
  final maxTurns = (spec['max_turns'] as num?)?.toInt() ?? 20;
  final timeoutMs = (spec['timeout_ms'] as num?)?.toInt() ?? 120000;
  final runId = '${spec['run_id']}';
  final taskId = '${spec['task_id']}';

  Directory(workspace).createSync(recursive: true);
  Directory(configDir).createSync(recursive: true);
  Directory(homeDir).createSync(recursive: true);
  File(rawEventsOut).parent.createSync(recursive: true);
  File(responseOut).parent.createSync(recursive: true);
  File(summaryOut).parent.createSync(recursive: true);

  final rawSink = File(rawEventsOut).openWrite();
  void emitRaw(String kind, [Map<String, Object?> extra = const {}]) {
    rawSink.writeln(
      jsonEncode({
        'ts_ms': DateTime.now().millisecondsSinceEpoch,
        'kind': kind,
        ...extra,
      }),
    );
  }

  var stdoutQueue = Future<void>.value();
  void control(String kind, [Map<String, Object?> extra = const {}]) {
    final line = jsonEncode({'control': kind, ...extra});
    stdoutQueue = stdoutQueue
        .then((_) async {
          stdout.writeln(line);
          await stdout.flush();
        })
        .catchError((Object _) {});
  }

  void setPhase(String phase) {
    emitRaw('phase', {'phase': phase});
    control('phase', {'phase': phase});
  }

  final snapshots = <Map<String, Object?>>[];
  final summary = <String, Object?>{
    'schema': 2,
    'run_id': runId,
    'task_id': taskId,
    'session_id': sessionId,
    'mode': mode,
    'model': model,
    'tools': tools,
    'slash_commands': slashCommands,
    'persist': true,
    'compact_after_turn': compactAfterTurn,
    'restart_after_turn': restartAfterTurn,
    'completed': false,
    'error': null,
    'prompts_sent': 0,
    'turns': <Map<String, Object?>>[],
    'permission_requests': 0,
    'compactions': 0,
    'restarts': 0,
    'delivery_task_declared': null,
    'delivery_state_snapshots': snapshots,
    'final_delivery_state': null,
  };

  var mutationCount = 0;
  var permissionRequests = 0;
  var compactions = 0;
  var restarts = 0;
  try {
    setPhase('setup');
    _emitFileState(emitRaw, workspace);
    emitRaw('phase', {'phase': 'agent'});
    control('phase', {'phase': 'agent'});
    control('loaded_sessions', {'count': 0});

    final Map<String, String> environment;
    if (mode == 'online') {
      environment = {
        ...Platform.environment,
        'HOME': homeDir,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'CLAUDE_CONFIG_DIR': configDir,
        'PYTHONDONTWRITEBYTECODE': '1',
      };
    } else {
      environment = {
        'HOME': homeDir,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'CLAUDE_CONFIG_DIR': configDir,
        'PYTHONDONTWRITEBYTECODE': '1',
        'ANTHROPIC_API_KEY': 'offline-benchmark-key',
      };
    }

    AgentEngine? currentEngine;
    Completer<Map<String, Object?>>? pendingResult;
    var seq = 0;
    int? activeTurnIndex;
    final toolNames = <String, String>{};
    final replay = mode == 'offline'
        ? loadReplayScript('${spec['replay']}', workspace)
        : null;
    final fake = replay == null ? null : FakeModel(replay);

    void logMessage(Map<String, Object?> message) {
      seq++;
      emitRaw('engine_message', {
        'seq': seq,
        'turn_index': activeTurnIndex,
        'message': message,
      });
    }

    void handleHostRequest(Map<String, Object?> message) {
      final id = message['request_id'];
      final request = (message['request'] as Map? ?? const {})
          .cast<String, Object?>();
      final subtype = '${request['subtype'] ?? ''}';
      Map<String, Object?> response;
      if (subtype == 'can_use_tool') {
        permissionRequests++;
        emitRaw('permission_request', {'subtype': subtype});
        response = {
          'behavior': 'allow',
          'updatedInput': request['input'] ?? const <String, Object?>{},
        };
      } else {
        response = const <String, Object?>{};
      }
      Future<void>.microtask(() {
        currentEngine?.receive({
          'type': 'control_response',
          'response': {
            'subtype': 'success',
            'request_id': id,
            'response': response,
          },
        });
      });
    }

    AgentEngine buildEngine({bool resume = false}) {
      return AgentEngine(
        EngineOptions(
          cwd: workspace,
          model: model.isEmpty ? null : model,
          permissionMode: 'bypassPermissions',
          persist: true,
          configDir: configDir,
          tools: tools,
          maxTurns: maxTurns,
          slashCommands: slashCommands,
          sessionId: sessionId,
          resume: resume ? sessionId : null,
          environment: environment,
        ),
        clientFactory: fake == null ? null : (_) => fake,
        send: (message) {
          logMessage(message);
          if (message['type'] == 'control_request') {
            handleHostRequest(message);
          } else if (message['type'] == 'assistant') {
            final nested = message['message'];
            if (nested is Map && nested['content'] is List) {
              for (final block in nested['content'] as List) {
                if (block is Map && block['type'] == 'tool_use') {
                  toolNames['${block['id']}'] = '${block['name']}';
                }
              }
            }
          } else if (message['type'] == 'user') {
            final nested = message['message'];
            if (nested is Map && nested['content'] is List) {
              for (final block in nested['content'] as List) {
                if (block is! Map || block['type'] != 'tool_result') continue;
                final name = toolNames['${block['tool_use_id']}'];
                if (name != null && mutatingToolNames.contains(name)) {
                  mutationCount++;
                  _emitFileState(emitRaw, workspace);
                }
              }
            }
          } else if (message['type'] == 'result') {
            final pending = pendingResult;
            if (pending != null && !pending.isCompleted) {
              pending.complete(message);
            }
          }
        },
      );
    }

    Map<String, Object?> stateSnapshot(String label) {
      try {
        final engine = currentEngine;
        if (engine == null) {
          final missing = {
            'label': label,
            'at_ms': DateTime.now().millisecondsSinceEpoch,
            'error': 'no_engine',
          };
          snapshots.add(missing);
          emitRaw('delivery_state', missing);
          return missing;
        }
        final store = engine.deliveryTaskStore;
        final view = store.load();
        final tasks = view.tasks.values.toList();
        DeliveryTask? task = store.activeTask;
        if (task == null && tasks.isNotEmpty) task = tasks.last;
        final snap = <String, Object?>{
          'label': label,
          'at_ms': DateTime.now().millisecondsSinceEpoch,
          'schema_version': view.schemaVersion,
          'task_id': task?.taskId,
          'phase': task?.phase.wire,
          'origin': task?.origin,
          'baseline_status': task?.baseline.status.wire,
          'baseline_manifest_digest': task?.baseline.manifestDigest,
          'baseline_worktree_root': task?.baseline.worktree?.root,
          'evidence_ref_count': task?.evidenceRefs.length,
          'events_count': view.events.length,
          'task_count': view.tasks.length,
          'degraded': view.degraded,
          'untrusted': view.untrusted,
          'write_blocked': view.writeBlocked,
          'issues': view.issues,
        };
        snapshots.add(snap);
        summary['final_delivery_state'] = snap;
        emitRaw('delivery_state', snap);
        return snap;
      } on Object catch (error) {
        final failed = {
          'label': label,
          'at_ms': DateTime.now().millisecondsSinceEpoch,
          'error': '$error',
        };
        snapshots.add(failed);
        emitRaw('delivery_state', failed);
        return failed;
      }
    }

    currentEngine = buildEngine();
    control('loaded_sessions', {'count': 1});

    // Host-side benchmark task in the AC1 state machine. Created directly
    // through the store (origin host_benchmark) so it does not write a #19
    // legacy delivery declaration and therefore does not force the model's
    // first Edit/Write to carry an interactive delivery evidence pack.
    final declared = currentEngine.deliveryTaskStore.createTask(
      acceptanceCriteria: acceptanceCriteria.join('\n'),
      userWords: prompt,
      idempotencyKey: idempotencyKey,
      actor: DeliveryActor.host,
      origin: 'host_benchmark',
      cwd: workspace,
    ).task;
    summary['delivery_task_declared'] = {
      'task_id': declared.taskId,
      'phase': declared.phase.wire,
      'origin': declared.origin,
      'baseline_status': declared.baseline.status.wire,
      'baseline_manifest_digest': declared.baseline.manifestDigest,
      'worktree_root': declared.baseline.worktree?.root,
    };
    emitRaw('delivery_task_declared', {
      'task_id': declared.taskId,
      'phase': declared.phase.wire,
      'origin': declared.origin,
      'baseline_status': declared.baseline.status.wire,
      'baseline_manifest_digest': declared.baseline.manifestDigest,
      'idempotency_key': idempotencyKey,
    });
    stateSnapshot('declared');

    Future<Map<String, Object?>> sendHostPrompt(
      String text, {
      required String uuid,
      required int? turnIndex,
    }) async {
      activeTurnIndex = turnIndex;
      final completer = Completer<Map<String, Object?>>();
      pendingResult = completer;
      currentEngine!.receive({
        'type': 'user',
        'uuid': uuid,
        'session_id': sessionId,
        'parent_tool_use_id': null,
        'priority': 'later',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': text},
          ],
        },
      });
      final result = await completer.future.timeout(
        Duration(milliseconds: timeoutMs),
      );
      pendingResult = null;
      return result;
    }

    Future<void> runCompaction(int afterTurn) async {
      emitRaw('compact_start', {'after_turn': afterTurn});
      final result = await sendHostPrompt(
        '/compact',
        uuid: 'compact-${afterTurn + 1}',
        turnIndex: null,
      );
      compactions++;
      emitRaw('compact_result', {
        'after_turn': afterTurn,
        'subtype': result['subtype'],
        'is_error': result['is_error'] == true,
        'result': '${result['result'] ?? ''}',
      });
      stateSnapshot('after_compaction_$afterTurn');
    }

    Future<void> runRestart(int afterTurn) async {
      stateSnapshot('before_restart_$afterTurn');
      emitRaw('restart', {
        'action': 'closing',
        'after_turn': afterTurn,
        'session_id': sessionId,
      });
      await currentEngine!.close();
      currentEngine = buildEngine(resume: true);
      restarts++;
      final resumed = stateSnapshot('after_restart_$afterTurn');
      emitRaw('restart', {
        'action': 'resumed',
        'after_turn': afterTurn,
        'session_id': sessionId,
        'task_id': resumed['task_id'],
        'phase': resumed['phase'],
      });
    }

    final allPrompts = [...prelude, prompt];
    for (var index = 0; index < allPrompts.length; index++) {
      final isFinal = index == allPrompts.length - 1;
      final started = DateTime.now().millisecondsSinceEpoch;
      emitRaw('turn_start', {
        'turn_index': index,
        'is_final': isFinal,
        'prelude': !isFinal,
      });
      final result = await sendHostPrompt(
        allPrompts[index],
        uuid: 'user-${index + 1}',
        turnIndex: index,
      );
      final ended = DateTime.now().millisecondsSinceEpoch;
      emitRaw('turn_result', {
        'turn_index': index,
        'is_final': isFinal,
        'duration_ms': ended - started,
        'result_subtype': result['subtype'],
        'is_error': result['is_error'] == true,
      });
      (summary['turns'] as List).add({
        'turn_index': index,
        'is_final': isFinal,
        'duration_ms': ended - started,
        'result_subtype': result['subtype'],
        'is_error': result['is_error'] == true,
      });
      summary['prompts_sent'] = index + 1;
      if (isFinal) {
        File(responseOut)
            .writeAsStringSync('${result['result'] ?? ''}', flush: true);
        summary['final_result_subtype'] = result['subtype'];
        summary['final_result_is_error'] = result['is_error'] == true;
      }
      stateSnapshot('after_turn_$index');
      if (compactAfterTurn == index) {
        await runCompaction(index);
      }
      if (restartAfterTurn == index) {
        await runRestart(index);
      }
    }

    summary['completed'] = true;
    summary['permission_requests'] = permissionRequests;
    summary['mutation_count'] = mutationCount;
    summary['compactions'] = compactions;
    summary['restarts'] = restarts;
    summary['loaded_sessions'] = 1;
    stateSnapshot('teardown');
    setPhase('teardown');
    await currentEngine!.close();
    emitRaw('phase', {'phase': 'done'});
    control('phase', {'phase': 'done'});
  } on Object catch (error) {
    summary['error'] = '$error';
    emitRaw('phase', {'phase': 'failed'});
    control('phase', {'phase': 'failed'});
    control('loaded_sessions', {'count': 0});
    try {
      File(responseOut).writeAsStringSync('', flush: true);
    } on Object {
      // Best effort.
    }
  } finally {
    await stdoutQueue;
    await rawSink.flush();
    await rawSink.close();
    File(summaryOut).writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(summary),
      flush: true,
    );
  }
  return summary['completed'] == true ? 0 : 1;
}

void _emitFileState(
  void Function(String kind, [Map<String, Object?> extra]) emitRaw,
  String workspace,
) {
  final files = <String, String>{};
  for (final relative in filesUnder(workspace)) {
    if (relative.contains('__pycache__') || relative.endsWith('.pyc')) continue;
    final file = File(p.join(workspace, relative));
    files[relative] = sha256.convert(file.readAsBytesSync()).toString();
  }
  emitRaw('file_state', {'files': files});
}

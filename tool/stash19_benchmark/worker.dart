// One benchmark agent session, driven by a spec and writing raw JSONL.
//
// `offline` mode feeds a deterministic FakeModel replay fixture; `online`
// mode uses BaoCode's real model client with the caller's environment.
// The worker never receives hidden verification files or expected evidence.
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
  final prelude = [
    for (final value in (spec['prelude'] as List? ?? const [])) '$value',
  ];
  final prompt = '${spec['prompt']}';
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

  final summary = <String, Object?>{
    'schema': 1,
    'run_id': runId,
    'task_id': taskId,
    'mode': mode,
    'completed': false,
    'error': null,
    'prompts_sent': 0,
    'turns': <Map<String, Object?>>[],
    'permission_requests': 0,
  };

  var mutationCount = 0;
  var permissionRequests = 0;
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

    late AgentEngine engine;
    Completer<Map<String, Object?>>? pendingResult;
    var seq = 0;
    var turnIndex = -1;
    final toolNames = <String, String>{};
    final replay = mode == 'offline'
        ? loadReplayScript('${spec['replay']}', workspace)
        : null;
    final fake = replay == null ? null : FakeModel(replay);

    void logMessage(Map<String, Object?> message) {
      seq++;
      emitRaw('engine_message', {
        'seq': seq,
        'turn_index': turnIndex,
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
        engine.receive({
          'type': 'control_response',
          'response': {
            'subtype': 'success',
            'request_id': id,
            'response': response,
          },
        });
      });
    }

    engine = AgentEngine(
      EngineOptions(
        cwd: workspace,
        model: model.isEmpty ? null : model,
        permissionMode: 'bypassPermissions',
        persist: false,
        configDir: configDir,
        tools: const ['Read', 'Edit', 'Write', 'Bash', 'Glob', 'Grep'],
        maxTurns: maxTurns,
        slashCommands: false,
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
    control('loaded_sessions', {'count': 1});

    final allPrompts = [...prelude, prompt];
    for (var index = 0; index < allPrompts.length; index++) {
      final isFinal = index == allPrompts.length - 1;
      turnIndex = index;
      final started = DateTime.now().millisecondsSinceEpoch;
      emitRaw('turn_start', {
        'turn_index': index,
        'is_final': isFinal,
        'prelude': !isFinal,
      });
      final completer = Completer<Map<String, Object?>>();
      pendingResult = completer;
      engine.receive({
        'type': 'user',
        'uuid': 'user-${index + 1}',
        'session_id': '',
        'parent_tool_use_id': null,
        'priority': 'later',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': allPrompts[index]},
          ],
        },
      });
      final result = await completer.future.timeout(
        Duration(milliseconds: timeoutMs),
      );
      pendingResult = null;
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
    }

    summary['completed'] = true;
    summary['permission_requests'] = permissionRequests;
    summary['mutation_count'] = mutationCount;
    summary['loaded_sessions'] = 1;
    setPhase('teardown');
    await engine.close();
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

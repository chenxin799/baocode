// The incremental LSP error gate on a turn: `PostToolUse` context,
// `Stop` blocking with its anti-loop limits, and the kernel's hook
// wiring (no gate, no hooks; a gate, `Stop` added next to the edit
// hooks).

import 'dart:async';
import 'dart:io';

import 'package:baocode/ide/lsp/diagnostics_gate.dart';
import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/diagnostics_hook.dart';
import 'package:baocode/kernel/claude_code/project_verify.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:flutter_test/flutter_test.dart';

LspDiagnostic _error(int line, String message) => LspDiagnostic(
  range: LspRange(LspPosition(line, 0), LspPosition(line, 8)),
  message: message,
);

/// A gate with scripted answers, recording what the hook asked of it.
class _Gate extends LspDiagnosticsGate {
  _Gate()
    : super(
        cwd: '/p',
        languagesOf: (_) => throw StateError('unused'),
      );

  final snapshots = <String>[];
  final synced = <String>[];
  final answers = <String, List<LspDiagnostic>>{};
  final baselined = <String>{};

  @override
  void beforeEdit(String path) {
    snapshots.add(path);
    baselined.add(path);
  }

  @override
  bool hasBaseline(String path) => baselined.contains(path);

  @override
  Future<List<LspDiagnostic>> checkFile(
    String path, {
    bool sinceBaseline = true,
  }) async {
    synced.add(path);
    return answers[path] ?? const [];
  }

  @override
  Future<Map<String, List<LspDiagnostic>>> checkFiles(
    Iterable<String> paths, {
    bool sinceBaseline = true,
  }) async {
    final found = <String, List<LspDiagnostic>>{};
    for (final path in paths) {
      final errors = await checkFile(path, sinceBaseline: sinceBaseline);
      if (errors.isNotEmpty) found[path] = errors;
    }
    return found;
  }
}

DiagnosticsHook _hook(_Gate gate, {int maxStopBlocks = 1}) =>
    DiagnosticsHook(
      gateOf: (_) => gate,
      cwd: '/p',
      maxStopBlocks: maxStopBlocks,
      // No project check by default: these tests cover the LSP gate.
      readVerify: (_) async => null,
      runVerify: ({required cwd, required command, required timeout}) async =>
          ProjectVerifyOutcome.pass(''),
    );

/// A hook with a scripted `.baocode/verify.json` and runner.
DiagnosticsHook _hookWithVerify(
  _Gate gate, {
  String? verifyJson,
  ProjectVerifyOutcome? outcome,
  int maxStopBlocks = 1,
  void Function()? onRun,
}) {
  return DiagnosticsHook(
    gateOf: (_) => gate,
    cwd: '/p',
    maxStopBlocks: maxStopBlocks,
    readVerify: (_) async => verifyJson,
    runVerify:
        ({required cwd, required command, required timeout}) async {
          onRun?.call();
          return outcome ?? ProjectVerifyOutcome.pass('');
        },
  );
}

/// The CLI's side of the control channel: control requests answered
/// with success, everything written kept.
class _Cli implements ClaudeCodeTransport {
  final written = <Map<String, Object?>>[];
  final _out = StreamController<Map<String, Object?>>.broadcast();
  int _requests = 0;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    if (message['type'] == 'control_request') {
      final id = message['request_id'] as String? ?? 'r${_requests++}';
      scheduleMicrotask(() {
        if (_out.isClosed) return;
        _out.add({
          'type': 'control_response',
          'response': {
            'subtype': 'success',
            'request_id': id,
            'response': <String, Object?>{},
          },
        });
      });
    }
  }

  void push(Map<String, Object?> message) => _out.add(message);

  @override
  void close() => _out.close();

  @override
  Future<void> get exited => _out.done;

  List<Map<String, Object?>> requests(String subtype) => [
    for (final message in written)
      if (message['type'] == 'control_request' &&
          (message['request'] as Map)['subtype'] == subtype)
        (message['request'] as Map).cast<String, Object?>(),
  ];

  Map<String, Object?>? response(String requestId) => [
    for (final message in written)
      if (message['type'] == 'control_response' &&
          ((message['response'] as Map)['request_id'] == requestId))
        ((message['response'] as Map)['response'] as Map)
            .cast<String, Object?>(),
  ].lastOrNull;
}

class _Watch implements EditWatch {
  final before = <String>[];
  final after = <String>[];

  @override
  Future<void> beforeEdit(String path) async {
    before.add(path);
  }

  @override
  Future<void> afterEdit(String path) async {
    after.add(path);
  }
}

void main() {
  group('DiagnosticsHook', () {
    test('afterEdit reports new errors as PostToolUse context', () async {
      final gate = _Gate();
      final hook = _hook(gate);
      hook.beforeEdit('/p/a.dart');
      gate.answers['/p/a.dart'] = [_error(2, 'unknown name')];
      final answer = await hook.afterEdit('/p/a.dart');
      final specific =
          (answer['hookSpecificOutput'] as Map).cast<String, Object?>();
      expect(specific['hookEventName'], 'PostToolUse');
      expect(
        specific['additionalContext'],
        contains('/p/a.dart:3:1: unknown name'),
      );
      expect(hook.hasPending, isTrue);
    });

    test('afterEdit is quiet where the edit added nothing', () async {
      final gate = _Gate();
      final hook = _hook(gate);
      hook.beforeEdit('/p/a.dart');
      expect(await hook.afterEdit('/p/a.dart'), isEmpty);
      expect(hook.hasPending, isFalse);
    });

    test('stop is free with no edits, and after a continued stop', () async {
      final gate = _Gate();
      final hook = _hook(gate);
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
      hook.beforeEdit('/p/a.dart');
      gate.answers['/p/a.dart'] = [_error(0, 'broken')];
      await hook.afterEdit('/p/a.dart');
      expect(
        await hook.stopRequested(stopHookActive: true),
        isEmpty,
      );
      // Let through: the next stop starts over, not blocked.
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('stop blocks once, then lets the turn end', () async {
      final gate = _Gate();
      final hook = _hook(gate);
      hook.beforeEdit('/p/a.dart');
      gate.answers['/p/a.dart'] = [_error(0, 'broken')];
      await hook.afterEdit('/p/a.dart');
      final blocked = await hook.stopRequested(stopHookActive: false);
      expect(blocked['decision'], 'block');
      expect(blocked['reason'], contains('/p/a.dart:1:1: broken'));
      // The repair round is spent: let through, whatever stands.
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('stop lets a repaired turn end', () async {
      final gate = _Gate();
      final hook = _hook(gate);
      hook.beforeEdit('/p/a.dart');
      gate.answers['/p/a.dart'] = [_error(0, 'broken')];
      await hook.afterEdit('/p/a.dart');
      gate.answers.remove('/p/a.dart');
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
      expect(hook.hasPending, isFalse);
    });

    test('files without a snapshot never block a stop', () async {
      final gate = _Gate();
      final hook = _hook(gate);
      // No beforeEdit: the errors cannot be shown to be the turn's own.
      gate.answers['/p/a.dart'] = [_error(0, 'older trouble')];
      expect(await hook.afterEdit('/p/a.dart'), isNotEmpty);
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('resetTurn starts the next turn over', () async {
      final gate = _Gate();
      final hook = _hook(gate, maxStopBlocks: 2);
      hook.beforeEdit('/p/a.dart');
      gate.answers['/p/a.dart'] = [_error(0, 'broken')];
      await hook.afterEdit('/p/a.dart');
      expect(
        (await hook.stopRequested(stopHookActive: false))['decision'],
        'block',
      );
      hook.resetTurn();
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });
  });

  group('DiagnosticsHook project verify', () {
    const verifyJson = '{"command": "npm run check"}';

    Future<DiagnosticsHook> _touchedHook(
      _Gate gate, {
      String? json,
      ProjectVerifyOutcome? outcome,
      void Function()? onRun,
    }) async {
      final hook = _hookWithVerify(
        gate,
        verifyJson: json,
        outcome: outcome,
        onRun: onRun,
      );
      hook.beforeEdit('/p/a.dart');
      await hook.afterEdit('/p/a.dart');
      return hook;
    }

    test('missing config lets the turn through', () async {
      final gate = _Gate();
      final hook = await _touchedHook(gate, json: null);
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('broken JSON lets the turn through', () async {
      final gate = _Gate();
      final hook = await _touchedHook(gate, json: '{broken');
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('a start failure lets the turn through', () async {
      final gate = _Gate();
      final hook = DiagnosticsHook(
        gateOf: (_) => gate,
        cwd: '/p',
        readVerify: (_) async => verifyJson,
        runVerify: ({required cwd, required command, required timeout}) async {
          throw const ProcessException('sh', ['-c']);
        },
      );
      hook.beforeEdit('/p/a.dart');
      await hook.afterEdit('/p/a.dart');
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('no edits never runs the check', () async {
      final gate = _Gate();
      var ran = false;
      final hook = _hookWithVerify(
        gate,
        verifyJson: verifyJson,
        outcome: const ProjectVerifyOutcome(
          exitCode: 1,
          output: 'would fail',
          timedOut: false,
        ),
        onRun: () => ran = true,
      );
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
      expect(ran, isFalse);
    });

    test('a loud LSP stop does not run the check again', () async {
      final gate = _Gate();
      var ran = false;
      final hook = _hookWithVerify(
        gate,
        verifyJson: verifyJson,
        outcome: const ProjectVerifyOutcome(
          exitCode: 1,
          output: 'verify says no',
          timedOut: false,
        ),
        onRun: () => ran = true,
      );
      hook.beforeEdit('/p/a.dart');
      gate.answers['/p/a.dart'] = [_error(0, 'broken')];
      await hook.afterEdit('/p/a.dart');
      final blocked = await hook.stopRequested(stopHookActive: false);
      expect(blocked['decision'], 'block');
      expect(blocked['reason'], contains('broken'));
      expect(blocked['reason'], isNot(contains('verify says no')));
      expect(ran, isFalse);
    });

    test('a passing check lets the turn through', () async {
      final gate = _Gate();
      final hook = await _touchedHook(
        gate,
        json: verifyJson,
        outcome: ProjectVerifyOutcome.pass('ok'),
      );
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('a failing check blocks once, then lets go', () async {
      final gate = _Gate();
      final hook = await _touchedHook(
        gate,
        json: verifyJson,
        outcome: const ProjectVerifyOutcome(
          exitCode: 2,
          output: 'type error on line 3',
          timedOut: false,
        ),
      );
      final blocked = await hook.stopRequested(stopHookActive: false);
      expect(blocked['decision'], 'block');
      expect(blocked['reason'], contains('type error on line 3'));
      expect(
        await hook.stopRequested(stopHookActive: false),
        isEmpty,
      );
    });

    test('a timed-out check blocks, a continued stop lets go', () async {
      final gate = _Gate();
      final hook = await _touchedHook(
        gate,
        json: verifyJson,
        outcome: const ProjectVerifyOutcome(
          exitCode: -1,
          output: 'still running',
          timedOut: true,
        ),
      );
      final blocked = await hook.stopRequested(stopHookActive: false);
      expect(blocked['decision'], 'block');
      expect(blocked['reason'], contains('timed out'));
      expect(
        await hook.stopRequested(stopHookActive: true),
        isEmpty,
      );
    });

    test('a huge failure keeps its head and tail', () async {
      final gate = _Gate();
      final head = List.filled(1500, 'h').join();
      final tail = List.filled(1500, 't').join();
      final hook = await _touchedHook(
        gate,
        json: verifyJson,
        outcome: ProjectVerifyOutcome(
          exitCode: 1,
          output: '$head ${List.filled(5000, 'm').join()} $tail',
          timedOut: false,
        ),
      );
      final blocked = await hook.stopRequested(stopHookActive: false);
      final reason = blocked['reason'] as String;
      expect(reason.length, lessThan(2600));
      expect(reason, contains(head.substring(0, 100)));
      expect(reason, contains(tail.substring(tail.length - 100)));
      expect(reason, contains('truncated'));
    });
  });

  group('kernel hooks', () {
    late _Cli cli;
    late _Gate gate;

    setUp(() {
      cli = _Cli();
      gate = _Gate();
    });

    ClaudeCodeKernel kernel({DiagnosticsHook? hook, EditWatch? watch}) {
      final kernel = ClaudeCodeKernel(
        MockKernels.claudeCode,
        const KernelContext(cwd: '/p'),
        start: (_) async => cli,
      );
      if (hook != null) kernel.diagnosticsHook = hook;
      if (watch != null) kernel.editWatch = watch;
      addTearDown(kernel.dispose);
      return kernel;
    }

    Future<void> launch() async {
      await pumpEventQueue();
      await pumpEventQueue();
    }

    Future<Map<String, Object?>> hookBack(
      String callbackId,
      Map<String, Object?> input,
    ) async {
      final id = 'hook-${callbackId.hashCode}-${input.hashCode}';
      cli.push({
        'type': 'control_request',
        'request_id': id,
        'request': {
          'subtype': 'hook_callback',
          'callback_id': callbackId,
          'input': input,
        },
      });
      await launch();
      return cli.response(id) ?? const {};
    }

    test('no gate, no hooks in initialize', () async {
      kernel().send(const KernelTurn(id: 'u1', text: 'hi'));
      await launch();
      expect(cli.requests('initialize'), hasLength(1));
      expect(cli.requests('initialize').single.containsKey('hooks'), isFalse);
    });

    test('a watch alone keeps the old hooks, with no stop', () async {
      kernel(watch: _Watch())
          .send(const KernelTurn(id: 'u1', text: 'hi'));
      await launch();
      final hooks = cli.requests('initialize').single['hooks'] as Map;
      expect(hooks.containsKey('Stop'), isFalse);
      expect(hooks['PreToolUse'], hasLength(1));
    });

    test('a gate adds the stop hook and answers callbacks', () async {
      final watch = _Watch();
      kernel(hook: _hook(gate), watch: watch)
          .send(const KernelTurn(id: 'u1', text: 'hi'));
      await launch();
      final hooks = cli.requests('initialize').single['hooks'] as Map;
      expect(hooks.containsKey('Stop'), isTrue);
      final before =
          ((hooks['PreToolUse'] as List).single
                  as Map)['hookCallbackIds']
              as List;
      final after =
          ((hooks['PostToolUse'] as List).single
                  as Map)['hookCallbackIds']
              as List;
      final stop =
          ((hooks['Stop'] as List).single as Map)['hookCallbackIds']
              as List;
      const path = '/p/a.dart';

      // PreToolUse: the watch and the gate hear of the edit.
      expect(
        await hookBack(before.single as String, {
          'tool_input': {'file_path': path},
        }),
        isEmpty,
      );
      expect(watch.before, [path]);
      expect(gate.snapshots, [path]);

      // PostToolUse with new errors: the model is told with the edit.
      gate.answers[path] = [_error(2, 'unknown name')];
      final told = await hookBack(after.single as String, {
        'tool_input': {'file_path': path},
      });
      expect(watch.after, [path]);
      final specific =
          (told['hookSpecificOutput'] as Map).cast<String, Object?>();
      expect(specific['hookEventName'], 'PostToolUse');
      expect(
        specific['additionalContext'],
        contains('/p/a.dart:3:1: unknown name'),
      );

      // Stop: held while the turn's errors stand, then let go.
      final blocked = await hookBack(stop.single as String, {
        'stop_hook_active': false,
      });
      expect(blocked['decision'], 'block');
      expect(
        await hookBack(stop.single as String, {
          'stop_hook_active': false,
        }),
        isEmpty,
      );
    });

    test('stop degrades to free where the gate fails', () async {
      kernel(
        hook: DiagnosticsHook(
          gateOf: (_) => throw StateError('no languages'),
          cwd: '/p',
        ),
      ).send(const KernelTurn(id: 'u1', text: 'hi'));
      await launch();
      final hooks = cli.requests('initialize').single['hooks'] as Map;
      final stop =
          ((hooks['Stop'] as List).single as Map)['hookCallbackIds']
              as List;
      expect(
        await hookBack(stop.single as String, {
          'stop_hook_active': false,
        }),
        isEmpty,
      );
    });
  });
}

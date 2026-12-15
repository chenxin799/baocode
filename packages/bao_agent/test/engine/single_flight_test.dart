import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/agent_loop.dart';
import 'package:bao_agent/src/engine/single_flight.dart';
import 'package:bao_agent/src/mcp/mcp_manager.dart';
import 'package:bao_agent/src/permissions/decision.dart';
import 'package:bao_agent/src/tools/agent_tool.dart';
import 'package:bao_agent/src/tools/bash_tool.dart';
import 'package:bao_agent/src/tools/edit_tools.dart';
import 'package:bao_agent/src/tools/mcp_tools.dart';
import 'package:bao_agent/src/tools/read_tool.dart';
import 'package:bao_agent/src/tools/tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// A tool whose name and declarations the test picks: proves sharing is
/// gated on both the opt-in name and the tool's own read-only declaration.
class _DeclaredTool extends Tool {
  const _DeclaredTool(this.name, {required this.readOnly});

  @override
  final String name;
  final bool readOnly;

  @override
  String get description => 'test tool';

  @override
  Map<String, Object?> get inputSchema => const {
    'type': 'object',
    'properties': <String, Object?>{},
  };

  @override
  bool isReadOnly(Map<String, Object?> input) => readOnly;

  @override
  bool isConcurrencySafe(Map<String, Object?> input) => readOnly;

  @override
  Future<PermissionDecision> checkPermissions(
    Map<String, Object?> input,
    ToolContext context,
  ) async => const PermissionAllow(reason: 'test');

  @override
  Future<ToolOutput> call(
    Map<String, Object?> input,
    ToolContext context,
  ) async => const ToolOutput('ok');
}

/// A tool whose calls are counted, still declaring itself read-only and
/// concurrency-safe: proves the engine's allowlist refuses Agent/MCP/Bash.
class _CountingTool extends Tool {
  _CountingTool(this.name, this.onCall);

  @override
  final String name;
  final void Function() onCall;

  @override
  String get description => 'counting test tool';

  @override
  Map<String, Object?> get inputSchema => const {
    'type': 'object',
    'properties': <String, Object?>{},
  };

  @override
  bool isReadOnly(Map<String, Object?> input) => true;

  @override
  bool isConcurrencySafe(Map<String, Object?> input) => true;

  @override
  Future<PermissionDecision> checkPermissions(
    Map<String, Object?> input,
    ToolContext context,
  ) async => const PermissionAllow(reason: 'test');

  @override
  Future<ToolOutput> call(
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    onCall();
    return ToolOutput('$name ok');
  }
}

void main() {
  group('single-flight key and opt-in', () {
    test('key canonicalizes argument order and includes tool and cwd', () {
      final a = singleFlightKey(
        sessionId: 'sess',
        toolName: 'Read',
        input: {'file_path': '/x/a.txt', 'limit': 2, 'offset': 1},
        cwd: '/work',
      );
      final b = singleFlightKey(
        sessionId: 'sess',
        toolName: 'Read',
        input: {'offset': 1, 'file_path': '/x/a.txt', 'limit': 2},
        cwd: '/work',
      );
      final nestedA = singleFlightKey(
        sessionId: 'sess',
        toolName: 'Read',
        input: {
          'file_path': '/x',
          'meta': {
            'b': [2, 1],
            'a': 1,
          },
        },
        cwd: '/work',
      );
      final nestedB = singleFlightKey(
        sessionId: 'sess',
        toolName: 'Read',
        input: {
          'meta': {
            'a': 1,
            'b': [2, 1],
          },
          'file_path': '/x',
        },
        cwd: '/work',
      );
      expect(a, b);
      expect(nestedA, nestedB);
      expect(
        singleFlightKey(
          sessionId: 'sess',
          toolName: 'Read',
          input: {'file_path': '/x/a.txt', 'limit': 2, 'offset': 1},
          cwd: '/other',
        ),
        isNot(a),
      );
      expect(
        singleFlightKey(
          sessionId: 'sess',
          toolName: 'Glob',
          input: {'file_path': '/x/a.txt', 'limit': 2, 'offset': 1},
          cwd: '/work',
        ),
        isNot(a),
      );
      expect(
        singleFlightKey(
          sessionId: 'other-session',
          toolName: 'Read',
          input: {'file_path': '/x/a.txt', 'limit': 2, 'offset': 1},
          cwd: '/work',
        ),
        isNot(a),
      );
      expect(
        singleFlightKey(
          sessionId: 'sess',
          toolName: 'Read',
          input: {'file_path': '/x/a.txt', 'limit': 3, 'offset': 1},
          cwd: '/work',
        ),
        isNot(a),
      );
    });

    test('only reviewed read-only concurrency-safe tools opt in', () {
      const read = ReadTool();
      expect(read.isReadOnly(const {}), isTrue);
      expect(read.isConcurrencySafe(const {}), isTrue);
      expect(read.allowsInFlightSharing({'file_path': '/x'}), isTrue);

      expect(
        const BashTool().allowsInFlightSharing({'command': 'cat a.txt'}),
        isFalse,
      );
      expect(
        WriteTool().allowsInFlightSharing({'file_path': '/x', 'content': 'a'}),
        isFalse,
      );
      expect(
        EditTool().allowsInFlightSharing({
          'file_path': '/x',
          'old_string': 'a',
          'new_string': 'b',
        }),
        isFalse,
      );
      expect(const AgentTool().allowsInFlightSharing({'prompt': 'x'}), isFalse);
      final mcp = McpTool(
        McpServer(name: 'srv', scope: 'user', config: const {}),
        const {
          'name': 'echo',
          'description': 'Echoes',
          'annotations': {'readOnlyHint': true},
        },
      );
      expect(mcp.isReadOnly(const {}), isTrue);
      expect(mcp.isConcurrencySafe(const {}), isTrue);
      expect(mcp.allowsInFlightSharing(const {}), isFalse);

      // A safe name still needs the tool's own declaration.
      expect(
        const _DeclaredTool(
          'Read',
          readOnly: false,
        ).allowsInFlightSharing(const {}),
        isFalse,
      );
      expect(
        const _DeclaredTool(
          'Read',
          readOnly: true,
        ).allowsInFlightSharing(const {}),
        isTrue,
      );
      expect(
        const _DeclaredTool(
          'Custom',
          readOnly: true,
        ).allowsInFlightSharing(const {}),
        isFalse,
      );
    });
  });

  group('SingleFlightGroup', () {
    test('identical waiters run the work once and share one result', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final gate = Completer<String>();
      var runs = 0;
      Future<String> work(CancelToken cancel) {
        runs++;
        return gate.future;
      }

      final waiters = [
        for (final id in ['a', 'b', 'c'])
          group.join(
            key: 'k',
            waiterId: id,
            turnCancel: turn,
            waiterCancel: CancelToken(turn),
          ),
      ];
      final futures = [for (final w in waiters) w.run(work)];
      expect(runs, 1);
      expect(group.inFlight, 1);
      gate.complete('value');
      final results = await Future.wait(futures);
      expect(runs, 1);
      expect(group.inFlight, 0);
      expect([for (final r in results) r.value], ['value', 'value', 'value']);
      expect(results[0].shared, isFalse);
      expect(results[1].shared, isTrue);
      expect(results[2].shared, isTrue);
      expect(results[0].originToolUseId, 'a');
      expect(results[1].originToolUseId, 'a');
      expect(results[0].participants, ['a', 'b', 'c']);
    });

    test('different keys do not share', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      var runs = 0;
      Future<String> work(CancelToken cancel) async {
        runs++;
        final n = runs;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        return 'run-$n';
      }

      final a = group.join(
        key: 'one',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final b = group.join(
        key: 'two',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final results = await Future.wait([a.run(work), b.run(work)]);
      expect(runs, 2);
      expect(results[0].shared, isFalse);
      expect(results[1].shared, isFalse);
      expect(results[0].value, isNot(results[1].value));
    });

    test('one waiter cancelling leaves the others and the work running '
        'until the last waiter leaves, then cancels the work', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final c1 = CancelToken(turn);
      final c2 = CancelToken(turn);
      final started = Completer<void>();
      final gate = Completer<String>();
      CancelToken? workCancel;
      Future<String> work(CancelToken cancel) async {
        workCancel = cancel;
        started.complete();
        return gate.future;
      }

      final w1 = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: c1,
      );
      final w2 = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: c2,
      );
      final f1 = w1.run(work);
      final f2 = w2.run(work);
      await started.future;
      c1.cancel('one waiter gone');
      await expectLater(f1, throwsA(isA<Cancelled>()));
      expect(workCancel!.isCancelled, isFalse);
      expect(group.inFlight, 1);
      gate.complete('ok');
      final r2 = await f2;
      expect(r2.value, 'ok');
      expect(r2.shared, isTrue);
      expect(group.inFlight, 0);
    });

    test('all waiters cancelling cancels the underlying work', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final c1 = CancelToken(turn);
      final c2 = CancelToken(turn);
      final started = Completer<void>();
      final workCancelled = Completer<void>();
      CancelToken? workCancel;
      Future<String> work(CancelToken cancel) async {
        workCancel = cancel;
        started.complete();
        await cancel.whenCancelled;
        workCancelled.complete();
        throw Cancelled('work stopped');
      }

      final w1 = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: c1,
      );
      final w2 = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: c2,
      );
      final f1 = w1.run(work);
      final f2 = w2.run(work);
      await started.future;
      c1.cancel('one');
      await expectLater(f1, throwsA(isA<Cancelled>()));
      expect(workCancel!.isCancelled, isFalse);
      expect(group.inFlight, 1);
      c2.cancel('two');
      await expectLater(f2, throwsA(isA<Cancelled>()));
      await workCancelled.future.timeout(const Duration(seconds: 1));
      expect(workCancel!.isCancelled, isTrue);
      expect(group.inFlight, 0);
    });

    test('turn cancellation cancels the work and every waiter', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final started = Completer<void>();
      final workCancelled = Completer<void>();
      CancelToken? workCancel;
      Future<String> work(CancelToken cancel) async {
        workCancel = cancel;
        started.complete();
        await cancel.whenCancelled;
        workCancelled.complete();
        throw Cancelled('turn stopped');
      }

      final w1 = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final w2 = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final f1 = w1.run(work);
      final f2 = w2.run(work);
      await started.future;
      turn.cancel('interrupted');
      await expectLater(f1, throwsA(isA<Cancelled>()));
      await expectLater(f2, throwsA(isA<Cancelled>()));
      await workCancelled.future.timeout(const Duration(seconds: 1));
      expect(workCancel!.isCancelled, isTrue);
      expect(group.inFlight, 0);
    });

    test('a waiter timeout cancels only that waiter; the other still gets '
        'the shared answer', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final c1 = CancelToken(turn);
      final c2 = CancelToken(turn);
      var cancelledWork = false;
      Future<String> work(CancelToken cancel) async {
        cancel.whenCancelled.then((_) => cancelledWork = true);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return 'late but fine';
      }

      final w1 = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: c1,
      );
      final w2 = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: c2,
      );
      final f1 = w1.run(work);
      final f2 = w2.run(work);
      Timer(const Duration(milliseconds: 15), () => c1.cancel('timeout'));
      await expectLater(f1, throwsA(isA<Cancelled>()));
      final r2 = await f2.timeout(const Duration(seconds: 2));
      expect(r2.value, 'late but fine');
      expect(r2.shared, isTrue);
      expect(cancelledWork, isFalse);
      expect(group.inFlight, 0);
    });

    test('a work failure or timeout fails every waiter the same and is '
        'not cached', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      var runs = 0;
      Future<String> work(CancelToken cancel) async {
        runs++;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (runs == 1) throw TimeoutException('work timed out');
        return 'second';
      }

      final bad = [
        for (final id in ['a', 'b'])
          group.join(
            key: 'k',
            waiterId: id,
            turnCancel: turn,
            waiterCancel: CancelToken(turn),
          ),
      ];
      final failures = await Future.wait([
        for (final w in bad)
          w.run(work).then<Object?>((v) => v, onError: (Object e) => e),
      ]);
      expect(runs, 1);
      expect(failures, everyElement(isA<TimeoutException>()));
      expect(group.inFlight, 0);

      // Nothing was cached: the same key runs again.
      final again = group.join(
        key: 'k',
        waiterId: 'c',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final result = await again.run(work);
      expect(runs, 2);
      expect(result.value, 'second');
      expect(result.shared, isFalse);
      expect(group.inFlight, 0);
    });

    test('abandoned waiters do not keep a flight alive', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final w1 = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final w2 = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      w1.abandon();
      w2.abandon();
      expect(group.inFlight, 0);
    });
  });

  group('SingleFlightGroup isolation and synchronous failure', () {
    test('separate groups (sessions) never share a result', () async {
      final one = SingleFlightGroup<String>();
      final two = SingleFlightGroup<String>();
      final turn = CancelToken();
      var runs = 0;
      Future<String> work(CancelToken cancel) async {
        runs++;
        return 'r$runs';
      }

      final a = one.join(
        key: 'same',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final b = two.join(
        key: 'same',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final results = await Future.wait([a.run(work), b.run(work)]);
      expect(runs, 2);
      expect(results[0].value, isNot(results[1].value));
    });

    test('a synchronous throw fails every waiter and is not cached', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      var runs = 0;
      Future<String> work(CancelToken cancel) {
        runs++;
        throw StateError('boom');
      }

      final waiters = [
        for (final id in ['a', 'b'])
          group.join(
            key: 'k',
            waiterId: id,
            turnCancel: turn,
            waiterCancel: CancelToken(turn),
          ),
      ];
      final failures = await Future.wait([
        for (final w in waiters)
          w.run(work).then<Object?>((v) => v, onError: (Object e) => e),
      ]);
      expect(runs, 1);
      expect(failures, everyElement(isA<StateError>()));
      expect(group.inFlight, 0);

      final again = group.join(
        key: 'k',
        waiterId: 'c',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final result = await again.run((cancel) async {
        runs++;
        return 'ok';
      });
      expect(runs, 2);
      expect(result.value, 'ok');
      expect(result.shared, isFalse);
      expect(group.inFlight, 0);
    });
  });

  group('engine tool scheduling', () {
    late Harness h;

    tearDown(() => h.dispose());

    test('identical Read calls execute once and share the result with '
        'provenance for each tool_use_id', () async {
      h = await Harness.start(files: {'a.txt': 'alpha\nbeta\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path}),
          ('Read', {'file_path': path}),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('read it twice');
      final results = h.toolResults;
      expect(results, hasLength(2));
      final ids = [for (final r in results) '${r['tool_use_id']}'];
      expect(ids[0], isNot(ids[1]));
      for (final r in results) {
        expect(r['is_error'], isNull);
        expect('${r['content']}', contains('1\talpha'));
        expect('${r['content']}', contains('2\tbeta'));
        expect('${r['content']}', isNot(contains('Wasted call')));
      }
      final first = results[0]['tool_use_result'] as Map;
      final second = results[1]['tool_use_result'] as Map;
      expect(first['sharedInFlight'], isTrue);
      expect(second['sharedInFlight'], isTrue);
      expect(first['originToolUseId'], ids[0]);
      expect(second['originToolUseId'], ids[0]);
      expect(second['sharedFromToolUseId'], ids[0]);
      expect(first['sharedWithToolUseIds'], contains(ids[1]));
    });

    test('Reads with different arguments do not merge', () async {
      h = await Harness.start(files: {'a.txt': 'A\n', 'b.txt': 'B\n'});
      final a = p.join(h.cwd, 'a.txt');
      final b = p.join(h.cwd, 'b.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': a}),
          ('Read', {'file_path': b}),
          ('Read', {'file_path': a, 'offset': 1}),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('read different');
      final results = h.toolResults;
      expect(results, hasLength(3));
      expect('${results[0]['content']}', contains('1\tA'));
      expect('${results[1]['content']}', contains('1\tB'));
      expect('${results[2]['content']}', contains('1\tA'));
      for (final r in results) {
        final result = r['tool_use_result'] as Map;
        expect(result.containsKey('sharedInFlight'), isFalse);
      }
    });

    test('identical Write calls do not merge: both execute', () async {
      h = await Harness.start();
      final path = p.join(h.cwd, 'out.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Write', {'file_path': path, 'content': 'same\n'}),
          ('Write', {'file_path': path, 'content': 'same\n'}),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('write twice');
      final results = h.toolResults;
      expect(results, hasLength(2));
      final first = results[0]['tool_use_result'] as Map;
      final second = results[1]['tool_use_result'] as Map;
      // The second write saw the file the first made, so it was executed.
      expect(first['type'], 'create');
      expect(second['type'], 'update');
      expect(first.containsKey('sharedInFlight'), isFalse);
      expect(second.containsKey('sharedInFlight'), isFalse);
      expect(h.file('out.txt'), 'same\n');
    });

    test('identical Bash calls do not merge: both execute', () async {
      h = await Harness.start();
      h.model.script.addAll([
        Reply.tools([
          (
            'Bash',
            {'command': 'printf "x\\n" >> count.txt', 'description': 'Append'},
          ),
          (
            'Bash',
            {'command': 'printf "x\\n" >> count.txt', 'description': 'Append'},
          ),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('bash twice');
      expect(h.file('count.txt'), 'x\nx\n');
      final results = h.toolResults;
      expect(results, hasLength(2));
      for (final r in results) {
        final result = r['tool_use_result'] as Map;
        expect(result.containsKey('sharedInFlight'), isFalse);
      }
    });

    test(
      'a PreToolUse hook disables merging: the hook sees both calls',
      () async {
        h = await Harness.start(files: {'a.txt': 'alpha\n'});
        final seen = <String>[];
        h.onRequest = (request) async {
          if (request['subtype'] != 'hook_callback') return const {};
          final input = (request['input'] as Map).cast<String, Object?>();
          seen.add('${input['tool_use_id']}');
          return const {};
        };
        await h.request('initialize', {
          'hooks': {
            'PreToolUse': [
              {
                'matcher': 'Read',
                'hookCallbackIds': ['before'],
              },
            ],
          },
        });
        final path = p.join(h.cwd, 'a.txt');
        h.model.script.addAll([
          Reply.tools([
            ('Read', {'file_path': path}),
            ('Read', {'file_path': path}),
          ]),
          Reply.text('done'),
        ]);
        await h.turn('read with hook');
        expect(seen, hasLength(2));
        final results = h.toolResults;
        expect(results, hasLength(2));
        for (final r in results) {
          final result = r['tool_use_result'] as Map;
          expect(result.containsKey('sharedInFlight'), isFalse);
        }
      },
    );

    test('a permission prompt disables merging: each call is asked', () async {
      h = await Harness.start();
      final outside = p.join(h.root, 'outside.txt');
      File(outside).writeAsStringSync('outside\n');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': outside}),
          ('Read', {'file_path': outside}),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('read outside');
      expect(h.permissionRequests, hasLength(2));
      final results = h.toolResults;
      expect(results, hasLength(2));
      for (final r in results) {
        final result = r['tool_use_result'] as Map;
        expect(result.containsKey('sharedInFlight'), isFalse);
      }
    });

    test('an identical failing Read fails every waiter alike and is not '
        'cached across turns', () async {
      h = await Harness.start();
      final missing = p.join(h.cwd, 'missing.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': missing}),
          ('Read', {'file_path': missing}),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('missing twice');
      final results = h.toolResults;
      expect(results, hasLength(2));
      expect(results[0]['is_error'], isTrue);
      expect(results[1]['is_error'], isTrue);
      expect('${results[0]['content']}', '${results[1]['content']}');
      final first = results[0]['tool_use_result'] as Map;
      final second = results[1]['tool_use_result'] as Map;
      expect(first['sharedInFlight'], isTrue);
      expect(second['sharedFromToolUseId'], first['originToolUseId']);

      h.model.script.addAll([
        Reply.tool('Read', {'file_path': missing}),
        Reply.text('done'),
      ]);
      await h.turn('again');
      final later = h.toolResults[2];
      expect(later['is_error'], isTrue);
      final laterResult = later['tool_use_result'];
      expect(
        laterResult is Map && laterResult.containsKey('sharedInFlight'),
        isFalse,
      );
    });

    test('identical Read calls execute the tool once and both results '
        'carry the shared origin', () async {
      h = await Harness.start();
      h.model.script.add(Reply.text('seed'));
      await h.turn('seed');
      final session = h.engine.session;
      var reads = 0;
      final tools = ToolSet([_CountingTool('Read', () => reads++)]);
      final loop = AgentLoop(
        session: session,
        run: session.mainRun,
        store: session.store,
        tools: tools,
        prompt: session.context.main(tools: tools),
        model: session.resolvedModel,
      );
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': '/fixture/a.txt'}),
          ('Read', {'file_path': '/fixture/a.txt'}),
        ]),
        Reply.text('done'),
      ]);
      final result = await loop.runTurn(CancelToken());
      expect(result.reason, 'end_turn');
      expect(reads, 1);
      final results = h.toolResults;
      expect(results, hasLength(2));
      final ids = [for (final r in results) '${r['tool_use_id']}'];
      for (final r in results) {
        expect(r['is_error'], isNull);
        expect('${r['content']}', 'Read ok');
        final detail = r['tool_use_result'] as Map;
        expect(detail['sharedInFlight'], isTrue);
        expect(detail['originToolUseId'], ids[0]);
      }
      expect(
        (results[1]['tool_use_result'] as Map)['sharedFromToolUseId'],
        ids[0],
      );
      expect((results[0]['tool_use_result'] as Map)['sharedInFlight'], isTrue);
    });

    test('identical Glob calls share one execution; different patterns do '
        'not merge', () async {
      h = await Harness.start();
      h.model.script.add(Reply.text('seed'));
      await h.turn('seed');
      final session = h.engine.session;
      var glob = 0;
      final tools = ToolSet([_CountingTool('Glob', () => glob++)]);
      final loop = AgentLoop(
        session: session,
        run: session.mainRun,
        store: session.store,
        tools: tools,
        prompt: session.context.main(tools: tools),
        model: session.resolvedModel,
      );
      h.model.script.addAll([
        Reply.tools([
          ('Glob', {'pattern': '*.dart'}),
          ('Glob', {'pattern': '*.dart'}),
          ('Glob', {'pattern': '*.txt'}),
        ]),
        Reply.text('done'),
      ]);
      final result = await loop.runTurn(CancelToken());
      expect(result.reason, 'end_turn');
      expect(glob, 2);
      final results = h.toolResults;
      expect(results, hasLength(3));
      expect((results[0]['tool_use_result'] as Map)['sharedInFlight'], isTrue);
      expect((results[1]['tool_use_result'] as Map)['sharedInFlight'], isTrue);
      final third = results[2]['tool_use_result'];
      expect(third is Map && third.containsKey('sharedInFlight'), isFalse);
    });

    test('Agent, MCP and Bash calls are not shared even when declared '
        'read-only and concurrency-safe', () async {
      h = await Harness.start();
      h.model.script.add(Reply.text('seed'));
      await h.turn('seed');
      final session = h.engine.session;
      var agent = 0;
      var mcp = 0;
      var bash = 0;
      final tools = ToolSet([
        _CountingTool('Agent', () => agent++),
        _CountingTool('mcp__srv__echo', () => mcp++),
        _CountingTool('Bash', () => bash++),
      ]);
      final loop = AgentLoop(
        session: session,
        run: session.mainRun,
        store: session.store,
        tools: tools,
        prompt: session.context.main(tools: tools),
        model: session.resolvedModel,
      );
      h.model.script.addAll([
        Reply.tools([
          ('Agent', {'prompt': 'x'}),
          ('Agent', {'prompt': 'x'}),
          ('mcp__srv__echo', {'q': 1}),
          ('mcp__srv__echo', {'q': 1}),
          ('Bash', {'command': 'cat a.txt'}),
          ('Bash', {'command': 'cat a.txt'}),
        ]),
        Reply.text('done'),
      ]);
      final result = await loop.runTurn(CancelToken());
      expect(result.reason, 'end_turn');
      expect(agent, 2);
      expect(mcp, 2);
      expect(bash, 2);
    });

    test('the 8-way shard limit and call order are preserved with shared '
        'calls in a batch', () async {
      h = await Harness.start(
        environment: {'BAOCODE_MAX_CONCURRENT_TOOLS': '3'},
        files: {'a.txt': 'alpha\n', 'b.txt': 'beta\n'},
      );
      final a = p.join(h.cwd, 'a.txt');
      final b = p.join(h.cwd, 'b.txt');
      h.model.script.addAll([
        Reply.tools([
          for (var i = 0; i < 3; i++) ('Read', {'file_path': a}),
          for (var i = 0; i < 3; i++) ('Read', {'file_path': b}),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('many reads');
      final results = h.toolResults;
      expect(results, hasLength(6));
      for (var i = 0; i < 3; i++) {
        expect('${results[i]['content']}', contains('1\talpha'));
        expect(
          (results[i]['tool_use_result'] as Map)['sharedInFlight'],
          isTrue,
        );
      }
      for (var i = 3; i < 6; i++) {
        expect('${results[i]['content']}', contains('1\tbeta'));
        expect(
          (results[i]['tool_use_result'] as Map)['sharedInFlight'],
          isTrue,
        );
      }
      // Every tool_use_id has a result, in call order.
      final assistantIds = [
        for (final m in h.of('assistant'))
          for (final b in (m['message'] as Map)['content'] as List)
            if (b is Map && b['type'] == 'tool_use') '${b['id']}',
      ];
      expect([
        for (final r in results) '${r['tool_use_id']}',
      ], assistantIds.sublist(0, 6));
    });
  });
}

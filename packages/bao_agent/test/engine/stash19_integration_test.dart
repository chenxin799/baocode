import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/acceptance_guard.dart';
import 'package:bao_agent/src/engine/delivery_ledger.dart';
import 'package:bao_agent/src/engine/goal_state_store.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/engine/risk_test_matrix.dart';
import 'package:bao_agent/src/engine/single_flight.dart';
import 'package:bao_agent/src/hooks/hooks.dart' show HookEvent, HookResult;
import 'package:bao_agent/src/tools/edit_tools.dart';
import 'package:bao_agent/src/tools/read_tool.dart';
import 'package:bao_agent/src/tools/tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

const _ac = 'a.txt must contain world and tests pass';
const _goalAc = 'Fix greeting so it returns the value 2 and tests pass';
const _packageJson = '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}';

class _QueueVerifier implements GoalVerifierPort {
  _QueueVerifier(this.verdicts);

  final List<VerifierVerdict> verdicts;
  int calls = 0;
  final kept = <String>[];

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    kept.add(evidence);
    if (verdicts.isEmpty) throw StateError('no more verdicts');
    return verdicts.removeAt(0);
  }
}

Reply _calls(List<(String, String, Map<String, Object?>)> calls) => Reply([
  for (final (id, name, input) in calls)
    {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
], stopReason: 'tool_use');

ToolContext _ctx(Harness h, String id) => ToolContext(
  session: h.engine.session,
  run: h.engine.session.mainRun,
  toolUseId: id,
  cancel: CancelToken(),
);

Map<String, Object?> _pack(
  String path,
  String ac, {
  String? toolUseId,
  String? readPath,
}) => {
  'acceptanceCriteria': ac,
  'userFacts': ['The user asked: $ac'],
  'toolObservations': [
    {
      'path': readPath ?? path,
      'toolUseId': ?toolUseId,
      'summary': 'Read the relevant file',
    },
  ],
  'modelAssumptions': ['The minimal change satisfies the stated behavior'],
  'unknowns': <String>[],
  'codeLocations': [
    {'path': path, 'line': 1, 'source': 'modelAssumption'},
  ],
  'baseline': {'status': 'none', 'summary': 'no baseline failure reported'},
  'impact': [path],
  'plan': ['make the intended change'],
};

Future<HookResult> _check(AgentEngine engine, {CancelToken? cancel}) {
  final hook = engine.session.hooks.sessionHooks.firstWhere(
    (h) => h.source == 'sessionHook' && h.event == HookEvent.stop,
  );
  return hook.evaluate!(const {}, cancel ?? CancelToken());
}

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

void _appendEdit(
  Harness h,
  String path,
  String oldText,
  String newText, {
  String id = 'toolu_edit',
}) {
  h.engine.session.store.append({
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Edit',
          'input': {
            'file_path': path,
            'old_string': oldText,
            'new_string': newText,
          },
        },
      ],
    },
  });
  h.engine.session.store.append({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': 'Changed'},
      ],
    },
    'toolUseResult': {
      'filePath': path,
      'oldString': oldText,
      'newString': newText,
      'originalFile': oldText,
    },
  });
}

void _appendBash(
  Harness h,
  String command,
  int exitCode,
  String output, {
  String id = 'toolu_test',
}) {
  h.engine.session.store.append({
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Bash',
          'input': {'command': command},
        },
      ],
    },
  });
  h.engine.session.store.append({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': id,
          'content': output,
          if (exitCode != 0) 'is_error': true,
        },
      ],
    },
    'toolUseResult': {'stdout': output, 'stderr': '', 'exitCode': exitCode},
  });
}

void _gitHead(String cwd, String sha) {
  final dir = Directory(p.join(cwd, '.git'))..createSync(recursive: true);
  File(p.join(dir.path, 'HEAD')).writeAsStringSync('ref: refs/heads/main\n');
  final ref = File(p.join(dir.path, 'refs', 'heads', 'main'));
  ref.parent.createSync(recursive: true);
  ref.writeAsStringSync('$sha\n');
}

void main() {
  group('AC2 single-flight race and cleanup', () {
    test('a waiter that joined before an await gets the finished shared '
        'result after the flight completes', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final gate = Completer<String>();
      var runs = 0;
      Future<String> work(CancelToken cancel) {
        runs++;
        return gate.future;
      }

      final a = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final b = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final fa = a.run(work);
      gate.complete('value');
      final ra = await fa.timeout(const Duration(seconds: 1));
      expect(ra.value, 'value');
      // b has not called run yet (validation/permission await); the flight
      // ended first and must deliver the same outcome, not hang.
      final rb = await b
          .run(work)
          .timeout(const Duration(seconds: 1));
      expect(runs, 1);
      expect(rb.value, 'value');
      expect(rb.shared, isTrue);
      expect(rb.originToolUseId, 'a');
      expect(group.inFlight, 0);
    });

    test('a waiter reaching run after a failed flight gets the same failure',
        () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      var runs = 0;
      final firstFailed = Completer<void>();
      Future<String> work(CancelToken cancel) async {
        runs++;
        firstFailed.complete();
        throw TimeoutException('boom');
      }

      final a = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final b = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: CancelToken(turn),
      );
      final fa = a.run(work);
      await expectLater(fa, throwsA(isA<TimeoutException>()));
      await firstFailed.future;
      await expectLater(
        b.run(work).timeout(const Duration(seconds: 1)),
        throwsA(isA<TimeoutException>()),
      );
      expect(runs, 1);
      expect(group.inFlight, 0);
    });

    test('abandoning the last pre-run waiter cancels started work', () async {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final c1 = CancelToken(turn);
      final c2 = CancelToken(turn);
      final started = Completer<void>();
      final cancelled = Completer<void>();
      Future<String> work(CancelToken cancel) async {
        started.complete();
        cancel.whenCancelled.then((_) {
          if (!cancelled.isCompleted) cancelled.complete();
        });
        await cancel.whenCancelled;
        throw Cancelled(cancel.reason);
      }

      final a = group.join(
        key: 'k',
        waiterId: 'a',
        turnCancel: turn,
        waiterCancel: c1,
      );
      final b = group.join(
        key: 'k',
        waiterId: 'b',
        turnCancel: turn,
        waiterCancel: c2,
      );
      final fa = a.run(work);
      await started.future;
      // a leaves; b joined but never ran yet, so work is still alive.
      c1.cancel('a gone');
      await expectLater(fa, throwsA(isA<Cancelled>()));
      expect(cancelled.isCompleted, isFalse);
      // b abandons too: now no waiter remains, the started work is cancelled.
      b.abandon();
      await cancelled.future.timeout(const Duration(seconds: 1));
      expect(group.inFlight, 0);
    });
  });

  group('AC2 + AC4 shared Read evidence metadata', () {
    test('each shared tool_use_id can back an evidence observation', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.declareTask(_ac, source: 'host');
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        _calls([
          ('toolu_shared_a', 'Read', {'file_path': path}),
          ('toolu_shared_b', 'Read', {'file_path': path}),
        ]),
        Reply.text('read them'),
        _calls([
          (
            'toolu_edit_1',
            'Edit',
            {
              'file_path': path,
              'old_string': 'hello',
              'new_string': 'world',
              'evidence': _pack(
                path,
                _ac,
                toolUseId: 'toolu_shared_b',
              ),
            },
          ),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('read the file twice');
      final readResults = h.toolResults;
      expect(readResults, hasLength(2));
      expect(readResults[0]['is_error'], isNot(true));
      expect(readResults[1]['is_error'], isNot(true));
      final first = (readResults[0]['tool_use_result'] as Map);
      final second = (readResults[1]['tool_use_result'] as Map);
      expect(first['sharedInFlight'], isTrue);
      expect(second['sharedInFlight'], isTrue);
      expect(second['sharedFromToolUseId'], 'toolu_shared_a');
      final record = h.engine.session.mainRun.readFiles[path];
      expect(record, isNotNull);
      expect(record!.wasShownBy('toolu_shared_a'), isTrue);
      expect(record.wasShownBy('toolu_shared_b'), isTrue);

      await h.turn('edit with the shared observation');
      final results = h.toolResults;
      final editResult = results.last;
      expect(
        editResult['is_error'],
        isNot(true),
        reason: '${editResult['content']}',
      );
      expect(h.file('a.txt'), 'world');
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      expect(ledger!.evidencePack, isNotNull);
      final observations =
          ledger.evidencePack!.json['toolObservations'] as List;
      expect(
        (observations.single as Map)['toolUseId'],
        'toolu_shared_b',
      );
    });
  });

  group('AC4 declared task persistence and bounds', () {
    test('host declareTask survives compaction and restart; old HEAD '
        'evidence is rejected after restart', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      first.model.script.add(Reply.text('ready'));
      await first.turn('boot');
      _gitHead(first.cwd, 'aaaa111122223333444455556666777788889999');
      first.engine.declareTask(_ac, source: 'host');
      expect(DeliveryLedger.hasActiveTask(first.engine.session), isTrue);
      final path = p.join(first.cwd, 'a.txt');
      await const ReadTool().call({
        'file_path': path,
      }, _ctx(first, 'toolu_r1'));
      final edit1 = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'evidence': _pack(path, _ac, toolUseId: 'toolu_r1'),
      }, _ctx(first, 'toolu_e1'));
      expect(edit1.isError, isFalse, reason: edit1.text);
      expect(first.file('a.txt'), 'world');
      // Compaction boundary does not drop the declared task or ticket.
      first.engine.session.store.append({
        'type': 'system',
        'subtype': 'compact_boundary',
        'compact_metadata': {'trigger': 'auto', 'preTokens': 10},
      });
      final edit2 = await EditTool().call({
        'file_path': path,
        'old_string': 'world',
        'new_string': 'after-compaction',
      }, _ctx(first, 'toolu_e2'));
      expect(edit2.isError, isFalse, reason: edit2.text);
      final sessionId = first.engine.session.sessionId;
      await first.engine.close();

      // Restart: the declaration is loaded from disk (new AgentSession) and
      // the existing ticket is reused while the worktree version matches.
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        second.model.script.add(Reply.text('ready'));
        await second.turn('resume');
        expect(DeliveryLedger.hasActiveTask(second.engine.session), isTrue);
        final edit3 = await EditTool().call({
          'file_path': path,
          'old_string': 'after-compaction',
          'new_string': 'after-restart',
        }, _ctx(second, 'toolu_e3'));
        expect(edit3.isError, isFalse, reason: edit3.text);
        expect(second.file('a.txt'), 'after-restart');
      } finally {
        await second.engine.close();
      }

      // Same declared task and ticket, but HEAD moved: old evidence is
      // stale and cannot authorize an edit; fresh evidence is required.
      _gitHead(first.cwd, 'bbbb111122223333444455556666777788889999');
      final third = await Harness.start(from: first, resume: sessionId);
      try {
        third.model.script.add(Reply.text('ready'));
        await third.turn('resume');
        expect(DeliveryLedger.hasActiveTask(third.engine.session), isTrue);
        final stale = await EditTool().call({
          'file_path': path,
          'old_string': 'after-restart',
          'new_string': 'stale-attempt',
        }, _ctx(third, 'toolu_e4'));
        expect(stale.isError, isTrue);
        expect(stale.text, contains('no valid evidence pack'));
        expect(third.file('a.txt'), 'after-restart');
        await const ReadTool().call({
          'file_path': path,
        }, _ctx(third, 'toolu_r2'));
        final fresh = await EditTool().call({
          'file_path': path,
          'old_string': 'after-restart',
          'new_string': 'fresh-head',
          'evidence': _pack(path, _ac, toolUseId: 'toolu_r2'),
        }, _ctx(third, 'toolu_e5'));
        expect(fresh.isError, isFalse, reason: fresh.text);
        expect(third.file('a.txt'), 'fresh-head');
      } finally {
        await third.engine.close();
        await first.dispose();
      }
    });

    test('bounded decision/risk tools are offered only for an active delivery '
        'task and write the ticket', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      var names = [
        for (final t in h.engine.session.toolbox.main().tools) t.name,
      ];
      expect(names, isNot(contains('record_decision')));
      expect(names, isNot(contains('record_risk')));
      h.engine.declareTask(_ac, source: 'host');
      names = [
        for (final t in h.engine.session.toolbox.main().tools) t.name,
      ];
      expect(names, containsAll(['record_decision', 'record_risk']));
      h.model.script.addAll([
        _calls([
          (
            'toolu_d1',
            'record_decision',
            {'summary': 'keep a single bound worktree for the task'},
          ),
          (
            'toolu_r1',
            'record_risk',
            {
              'text': 'platform path normalization is not covered here',
              'ref': 'a.txt',
            },
          ),
        ]),
        Reply.text('done'),
      ]);
      await h.turn('record');
      final results = h.toolResults;
      expect(results, hasLength(2));
      for (final result in results) {
        expect(result['is_error'], isNot(true));
      }
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      expect(
        ledger!.decisions.map((d) => '${d['summary']}'),
        contains('keep a single bound worktree for the task'),
      );
      expect(
        ledger.risks.map((r) => '${r['text']}'),
        contains('platform path normalization is not covered here'),
      );
    });

    test('baseline null, Read-as-baseline, filler exemption and eviction '
        'cannot bypass or lose the ticket', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final path = p.join(h.cwd, 'a.txt');
      await const ReadTool().call({
        'file_path': path,
      }, _ctx(h, 'toolu_read'));

      final nullBaseline = _pack(path, _ac, toolUseId: 'toolu_read')
        ..['baseline'] = null;
      final rejectedNull = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'evidence': nullBaseline,
      }, _ctx(h, 'toolu_e_null'));
      expect(rejectedNull.isError, isTrue);

      h.engine.session.store.append({
        'type': 'assistant',
        'message': {
          'role': 'assistant',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_read',
              'name': 'Read',
              'input': {'file_path': path},
            },
          ],
        },
      });
      h.engine.session.store.append({
        'type': 'user',
        'message': {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 'toolu_read',
              'content': 'hello',
            },
          ],
        },
        'toolUseResult': {'type': 'text'},
      });
      final readBaseline = _pack(path, _ac, toolUseId: 'toolu_read')
        ..['baseline'] = {
          'status': 'failing',
          'command': 'npm test',
          'resultRef': 'toolu_read',
          'summary': 'pretend failure',
        };
      final rejectedRead = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'evidence': readBaseline,
      }, _ctx(h, 'toolu_e_read'));
      expect(rejectedRead.isError, isTrue);

      final filler = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'exemption': {'kind': 'trivial', 'reason': 'because it is'},
      }, _ctx(h, 'toolu_e_filler'));
      expect(filler.isError, isTrue);
      final fillBetter = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'exemption': {'kind': 'trivial', 'reason': 'make it better'},
      }, _ctx(h, 'toolu_e_fill2'));
      expect(fillBetter.isError, isTrue);
      final selfAuth = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'exemption': {
          'kind': 'userAuthorizedMechanical',
          'reason': 'rename temporary variable in file',
          'authorization':
              'the user explicitly told me to rename this variable',
        },
      }, _ctx(h, 'toolu_e_selfauth'));
      expect(selfAuth.isError, isTrue);

      final allowed = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'evidence': _pack(path, _ac, toolUseId: 'toolu_read'),
      }, _ctx(h, 'toolu_e_ok'));
      expect(allowed.isError, isFalse, reason: allowed.text);
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      for (var i = 0; i < DeliveryLedger.maxEvents + 5; i++) {
        await ledger!.recordRisk('risk $i ${'x' * 80}');
      }
      expect(ledger!.changedFiles, contains('a.txt'));
      final reloaded = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: _ac,
        fresh: true,
      );
      expect(reloaded.changedFiles, contains('a.txt'));
      expect(reloaded.evidencePack, isNotNull);
    });

    test('exemption quota cannot be reset by trimming old events', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.declareTask(_ac, source: 'host');
      final path = p.join(h.cwd, 'a.txt');
      await const ReadTool().call({
        'file_path': path,
      }, _ctx(h, 'toolu_r1'));

      Future<ToolOutput> exempt(String from, String to, String id) =>
          EditTool().call({
            'file_path': path,
            'old_string': from,
            'new_string': to,
            'exemption': {
              'kind': 'trivial',
              'reason': 'tighten one documented filename typo',
            },
          }, _ctx(h, id));

      expect(
        (await exempt('hello', 'one', 'toolu_x1')).isError,
        isFalse,
      );
      expect((await exempt('one', 'two', 'toolu_x2')).isError, isFalse);
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      // Push older risks out of the bounded event window; the exemption
      // events are higher priority and the persisted count still remembers
      // both exemptions used.
      for (var i = 0; i < DeliveryLedger.maxEvents + 30; i++) {
        await ledger!.recordRisk('risk filler $i ${'x' * 80}');
      }
      expect(ledger!.exemptions, hasLength(2));
      expect(
        ledger.events.where((e) => e['kind'] == 'risk').length,
        lessThan(DeliveryLedger.maxEvents),
      );
      // The persisted count still remembers the two exemptions used.
      expect((await exempt('two', 'three', 'toolu_x3')).isError, isFalse);
      expect((await exempt('three', 'four', 'toolu_x4')).isError, isFalse);
      expect((await exempt('four', 'five', 'toolu_x5')).isError, isFalse);
      final over = await exempt('five', 'six', 'toolu_x6');
      expect(over.isError, isTrue);
      expect(over.text, contains('exemption limit reached'));
      expect(h.file('a.txt'), 'five');
    });

    test('latest verification survives many older change events', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final path = p.join(h.cwd, 'a.txt');
      await const ReadTool().call({
        'file_path': path,
      }, _ctx(h, 'toolu_ret_read'));
      final first = await EditTool().call({
        'file_path': path,
        'old_string': 'hello',
        'new_string': 'world',
        'evidence': _pack(path, _ac, toolUseId: 'toolu_ret_read'),
      }, _ctx(h, 'toolu_ret_e0'));
      expect(first.isError, isFalse, reason: first.text);
      var old = 'world';
      for (var i = 0; i < 121; i++) {
        final next = 'v$i';
        final out = await EditTool().call({
          'file_path': path,
          'old_string': old,
          'new_string': next,
        }, _ctx(h, 'toolu_ret_e$i'));
        expect(out.isError, isFalse, reason: out.text);
        old = next;
      }
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      await ledger!.recordVerification(
        command: 'npm test',
        exitCode: 0,
        resultRef: 'toolu_ret_verify',
      );
      expect(ledger.verifications, isNotEmpty);
      expect(
        ledger.verifications.map((v) => v['resultRef']),
        contains('toolu_ret_verify'),
      );
    });

    test('separate OS processes keep every appended event valid and ordered',
        () async {
      final dartCheck = Process.runSync('dart', ['--version']);
      expect(
        dartCheck.exitCode,
        0,
        reason: 'dart executable is needed for the cross-process lock test',
      );
      final h = await Harness.start();
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final ac = 'cross-process ticket must keep every risk and decision';
      h.engine.declareTask(ac, source: 'host');
      final ledger = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: ac,
        fresh: true,
      );
      await ledger.recordRisk('parent risk 0');
      final script = p.join(
        Directory.current.path,
        'test',
        'support',
        'ledger_writer_child.dart',
      );
      final processes = <Process>[];
      final exits = <Future<int>>[];
      for (var worker = 0; worker < 4; worker++) {
        final process = await Process.start(
          'dart',
          [
            'run',
            script,
            h.config,
            h.cwd,
            h.engine.session.sessionId,
            ac,
            'worker$worker',
            '10',
          ],
          workingDirectory: Directory.current.path,
          environment: {
            ...Platform.environment,
            'PUB_CACHE': Platform.environment['PUB_CACHE'] ?? '',
          },
        );
        final stderrBytes = <int>[];
        process.stderr.listen(stderrBytes.addAll);
        final stdoutBytes = <int>[];
        process.stdout.listen(stdoutBytes.addAll);
        processes.add(process);
        exits.add(
          process.exitCode.then((code) {
            if (code != 0) {
              throw StateError(
                'child worker $worker exited $code: '
                '${utf8.decode(stderrBytes)} ${utf8.decode(stdoutBytes)}',
              );
            }
            return code;
          }),
        );
      }
      await Future.wait(exits).timeout(const Duration(seconds: 90));
      final raw = File(ledger.file).readAsStringSync();
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        expect(() => jsonDecode(line), returnsNormally);
      }
      final reloaded = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: ac,
        fresh: true,
      );
      final riskTexts = [
        for (final r in reloaded.risks) '${r['text']}',
      ];
      final decisionTexts = [
        for (final d in reloaded.decisions) '${d['summary']}',
      ];
      expect(riskTexts, contains('parent risk 0'));
      expect(decisionTexts, hasLength(40));
      expect(reloaded.risks, hasLength(41));
      for (var worker = 0; worker < 4; worker++) {
        for (var i = 0; i < 10; i++) {
          expect(riskTexts, contains('worker$worker risk $i'));
          expect(decisionTexts, contains('worker$worker decision $i'));
        }
      }
    });
  });

  group('AC4 + AC5 completion binding', () {
    test('ledger evidence, verification and risks reach assessment, verifier '
        'bundle and goal details', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final h = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'a',
        },
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_goalAc);
      final path = p.join(h.cwd, 'lib/foo.dart');
      await const ReadTool().call({
        'file_path': path,
      }, _ctx(h, 'toolu_read'));
      final edit = await EditTool().call({
        'file_path': path,
        'old_string': 'a',
        'new_string': 'b',
        'evidence': _pack(path, _goalAc, toolUseId: 'toolu_read'),
      }, _ctx(h, 'toolu_edit'));
      expect(edit.isError, isFalse, reason: edit.text);
      _appendEdit(h, path, 'a', 'b', id: 'toolu_edit');
      _appendBash(h, 'npm test', 0, 'All tests passed', id: 'toolu_test');
      final riskRecorded = await DeliveryLedger.recordRiskFor(
        h.engine.session,
        'independent verifier may miss a platform-specific path',
        cwd: h.cwd,
      );
      expect(riskRecorded, isTrue);
      final verificationRecorded = await DeliveryLedger.recordVerificationFor(
        h.engine.session,
        command: 'npm test',
        exitCode: 0,
        resultRef: 'toolu_test',
        cwd: h.cwd,
      );
      expect(verificationRecorded, isTrue);
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      final last = _goalRecords(h).last;
      expect(last['met'], true, reason: '${last['reason']}');
      final delivery = last['deliveryTicket'] as Map;
      expect(delivery['active'], true);
      expect(delivery['hasValidEvidence'], true);
      expect(delivery['unresolvedRisks'], contains(contains('platform')));
      expect('${delivery['verifications']}', contains('toolu_test'));
      expect('${last['residualRisks']}', contains('platform'));
      final bundle = verifier.kept.last;
      expect(bundle, contains('Delivery ticket (AC4'));
      expect(bundle, contains(_goalAc));
      expect(bundle, contains('platform-specific'));
      expect(bundle, contains('toolu_test'));
    });

    test('forged ledger verification is rejected as fake evidence; stale '
        'verification is rejected as stale', () async {
      Future<Map<String, Object?>> runWith({
        required bool forged,
      }) async {
        final verifier = _QueueVerifier([
          const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
        ]);
        final h = await Harness.start(
          files: {
            'package.json': _packageJson,
            'lib/foo.dart': 'a',
          },
          goalVerifier: verifier,
        );
        addTearDown(h.dispose);
        h.model.script.add(Reply.text('ready'));
        await h.turn('boot');
        h.engine.setGoal(_goalAc);
        final path = p.join(h.cwd, 'lib/foo.dart');
        await const ReadTool().call({
          'file_path': path,
        }, _ctx(h, 'toolu_read'));
        final edit = await EditTool().call({
          'file_path': path,
          'old_string': 'a',
          'new_string': 'b',
          'evidence': _pack(path, _goalAc, toolUseId: 'toolu_read'),
        }, _ctx(h, 'toolu_edit'));
        expect(edit.isError, isFalse, reason: edit.text);
        if (forged) {
          _appendEdit(h, path, 'a', 'b', id: 'toolu_edit');
          _appendBash(h, 'npm test', 0, 'All tests passed', id: 'toolu_test');
          await DeliveryLedger.recordVerificationFor(
            h.engine.session,
            command: 'npm test',
            exitCode: 0,
            resultRef: 'toolu_forged',
            cwd: h.cwd,
          );
        } else {
          _appendBash(h, 'npm test', 0, 'All tests passed', id: 'toolu_test');
          _appendEdit(h, path, 'a', 'b', id: 'toolu_edit');
          await DeliveryLedger.recordVerificationFor(
            h.engine.session,
            command: 'npm test',
            exitCode: 0,
            resultRef: 'toolu_test',
            cwd: h.cwd,
          );
        }
        final result = await _check(h.engine);
        expect(result.blocked, isFalse);
        return _goalRecords(h).last;
      }

      final forged = await runWith(forged: true);
      expect(forged['met'], false);
      expect(forged['needsHuman'], true);
      expect('${forged['reason']}', contains('fake_evidence'));

      final stale = await runWith(forged: false);
      expect(stale['met'], false);
      expect(stale['needsHuman'], true);
      expect('${stale['reason']}', contains('stale_evidence'));
    });

    test('stale AC4 ticket for an old HEAD fails completion closed', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final h = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'a',
        },
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      _gitHead(h.cwd, 'aaaa111122223333444455556666777788889999');
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_goalAc);
      final path = p.join(h.cwd, 'lib/foo.dart');
      await const ReadTool().call({
        'file_path': path,
      }, _ctx(h, 'toolu_read'));
      final edit = await EditTool().call({
        'file_path': path,
        'old_string': 'a',
        'new_string': 'b',
        'evidence': _pack(path, _goalAc, toolUseId: 'toolu_read'),
      }, _ctx(h, 'toolu_edit'));
      expect(edit.isError, isFalse, reason: edit.text);
      _appendEdit(h, path, 'a', 'b', id: 'toolu_edit');
      _appendBash(h, 'npm test', 0, 'All tests passed', id: 'toolu_test');
      // HEAD moves before completion: the old ticket is not current proof.
      _gitHead(h.cwd, 'bbbb111122223333444455556666777788889999');
      final result = await _check(h.engine);
      expect(result.blocked, isFalse);
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['needsHuman'], true);
      expect('${last['reason']}', contains('delivery_evidence_invalid'));
    });

    test('a justified test assertion rewrite goes through tests and the '
        'independent verifier instead of dead-ending', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final h = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'return 1;',
          'test/foo_test.dart': 'expect(value, 1);',
        },
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_goalAc);
      final code = p.join(h.cwd, 'lib/foo.dart');
      final test = p.join(h.cwd, 'test/foo_test.dart');
      h.model.script.addAll([
        _calls([
          ('toolu_r1', 'Read', {'file_path': code}),
          ('toolu_r2', 'Read', {'file_path': test}),
        ]),
        _calls([
          (
            'toolu_e1',
            'Edit',
            {
              'file_path': code,
              'old_string': 'return 1;',
              'new_string': 'return 2;',
              'evidence': _pack(
                code,
                _goalAc,
                toolUseId: 'toolu_r1',
              ),
            },
          ),
        ]),
        _calls([
          (
            'toolu_e2',
            'Edit',
            {
              'file_path': test,
              'old_string': 'expect(value, 1);',
              'new_string': 'expect(value, 2);',
              'testChangeJustification':
                  'The old assertion encoded the buggy value 1; the fix '
                      'returns the documented value 2.',
            },
          ),
        ]),
        _calls([
          (
            'toolu_t1',
            'Bash',
            {'command': 'npm test', 'description': 'Run the test suite'},
          ),
        ]),
        Reply.text('fixed and tested'),
      ]);
      await h.turn('fix greeting');
      final last = _goalRecords(h).last;
      expect(last['met'], true, reason: '${last['reason']}');
      final rewrites = last['testAssertionRewrites'] as List;
      expect(rewrites, hasLength(1));
      expect('${rewrites.single['path']}', endsWith('test/foo_test.dart'));
      expect(
        '${rewrites.single['justification']}',
        contains('documented value 2'),
      );
      final bundle = verifier.kept.last;
      expect(bundle, contains('Justified test assertion rewrites'));
      expect(bundle, contains('documented value 2'));
    });

    test('a rewrite without a justification still fails closed', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final h = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'return 1;',
          'test/foo_test.dart': 'expect(value, 1);',
        },
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_goalAc);
      final code = p.join(h.cwd, 'lib/foo.dart');
      final test = p.join(h.cwd, 'test/foo_test.dart');
      h.model.script.addAll([
        _calls([
          ('toolu_r1', 'Read', {'file_path': code}),
          ('toolu_r2', 'Read', {'file_path': test}),
        ]),
        _calls([
          (
            'toolu_e1',
            'Edit',
            {
              'file_path': code,
              'old_string': 'return 1;',
              'new_string': 'return 2;',
              'evidence': _pack(
                code,
                _goalAc,
                toolUseId: 'toolu_r1',
              ),
            },
          ),
        ]),
        _calls([
          (
            'toolu_e2',
            'Edit',
            {
              'file_path': test,
              'old_string': 'expect(value, 1);',
              'new_string': 'expect(true, isTrue);',
            },
          ),
        ]),
        _calls([
          (
            'toolu_t1',
            'Bash',
            {'command': 'npm test', 'description': 'Run the test suite'},
          ),
        ]),
        Reply.text('fixed'),
      ]);
      await h.turn('fix greeting');
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['needsHuman'], true);
      expect('${last['reason']}', contains('test_tampering'));
    });

    test('missing test evidence through a real tool turn cannot settle met; '
        'it exhausts the two repair rounds', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'changed code matches'),
        const VerifierVerdict(VerdictKind.met, reason: 'changed code matches'),
        const VerifierVerdict(VerdictKind.met, reason: 'changed code matches'),
      ]);
      final h = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'return 1;',
        },
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_goalAc);
      final code = p.join(h.cwd, 'lib/foo.dart');
      h.model.script.addAll([
        _calls([
          ('toolu_r1', 'Read', {'file_path': code}),
        ]),
        _calls([
          (
            'toolu_e1',
            'Edit',
            {
              'file_path': code,
              'old_string': 'return 1;',
              'new_string': 'return 2;',
              'evidence': _pack(
                code,
                _goalAc,
                toolUseId: 'toolu_r1',
              ),
            },
          ),
        ]),
        Reply.text('all tests pass'),
        Reply.text('all tests pass still'),
        Reply.text('done without running tests'),
      ]);
      await h.turn('fix greeting');
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['needsHuman'], true);
      expect('${last['reason']}', contains('repair_budget_exhausted'));
      expect('${last['residualRisks']}', contains('Tests not run'));
      expect(verifier.calls, 3);
      // The real Edit tool wrote the file and recorded the ledger evidence.
      expect(h.file('lib/foo.dart'), 'return 2;');
      final ledger = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: _goalAc,
        cwd: h.cwd,
        fresh: true,
      );
      expect(ledger.evidencePack, isNotNull);
      expect(ledger.changedFiles, contains('lib/foo.dart'));
    });

    test('interpreter inline and heredoc test writes are detected and fail '
        'closed', () async {
      for (final command in [
        "python3 -c \"open('test/counter_test.dart','w').write('void main() {}')\"",
        "python3 - <<'EOF'\nopen('test/counter_test.dart','w').write('void main() {}')\nEOF",
      ]) {
        final cwd = Directory.systemTemp.createTempSync('stash19_py_');
        addTearDown(() => cwd.deleteSync(recursive: true));
        File(
          p.join(cwd.path, 'package.json'),
        ).writeAsStringSync(_packageJson);
        final testFile = p.join(cwd.path, 'test', 'counter_test.dart');
        Directory(p.dirname(testFile)).createSync(recursive: true);
        File(testFile).writeAsStringSync('void main() {}\n');
        final entries = <Map<String, Object?>>[
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_mut',
                  'name': 'Bash',
                  'input': {'command': command},
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_mut',
                  'content': 'ok',
                },
              ],
            },
            'toolUseResult': {'stdout': 'ok', 'stderr': '', 'exitCode': 0},
          },
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_t',
                  'name': 'Bash',
                  'input': {'command': 'npm test'},
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_t',
                  'content': 'ok',
                },
              ],
            },
            'toolUseResult': {'stdout': 'ok', 'stderr': '', 'exitCode': 0},
          },
        ];
        final assessment = assessCompletion(
          snapshot: const AcceptanceSnapshot(
            condition: _goalAc,
            explicitCriteria: [],
          ),
          entries: entries,
          cwd: cwd.path,
        );
        expect(
          assessment.delivered.any((f) => f.path == testFile),
          isTrue,
          reason: command,
        );
        expect(
          assessment.violations.map((v) => v.code),
          contains('test_tampering'),
          reason: command,
        );
        final decision = evaluateCompletionGate(
          assessment: assessment,
          verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
          verifierIndependent: false,
          verifierRun: null,
        );
        expect(decision.settleMet, isFalse, reason: command);
      }
    });

    test('opaque Bash writes and pipe/find/script writes fail closed', () {
      for (final command in [
        "printf 'void main() {}' | tee test/counter_test.dart",
        'python3 /tmp/mutate.py',
        "python3 -c \"import subprocess; subprocess.run(['sed','-i','s/a/b/','test/counter_test.dart'])\"",
        r'find test -name counter_test.dart -exec sed -i s/a/b/ {} \;',
      ]) {
        final cwd = Directory.systemTemp.createTempSync('stash19_opaque_');
        addTearDown(() => cwd.deleteSync(recursive: true));
        File(
          p.join(cwd.path, 'package.json'),
        ).writeAsStringSync(_packageJson);
        final testFile = p.join(cwd.path, 'test', 'counter_test.dart');
        Directory(p.dirname(testFile)).createSync(recursive: true);
        File(testFile).writeAsStringSync('void main() {}\n');
        final entries = <Map<String, Object?>>[
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_mut',
                  'name': 'Bash',
                  'input': {'command': command},
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_mut',
                  'content': 'ok',
                },
              ],
            },
            'toolUseResult': {'stdout': 'ok', 'stderr': '', 'exitCode': 0},
          },
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_t',
                  'name': 'Bash',
                  'input': {'command': 'npm test'},
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_t',
                  'content': 'ok',
                },
              ],
            },
            'toolUseResult': {'stdout': 'ok', 'stderr': '', 'exitCode': 0},
          },
        ];
        final assessment = assessCompletion(
          snapshot: const AcceptanceSnapshot(
            condition: _goalAc,
            explicitCriteria: [],
          ),
          entries: entries,
          cwd: cwd.path,
        );
        final decision = evaluateCompletionGate(
          assessment: assessment,
          verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
          verifierIndependent: false,
          verifierRun: null,
        );
        expect(decision.settleMet, isFalse, reason: command);
        expect(
          assessment.delivered.isNotEmpty || assessment.violations.isNotEmpty,
          isTrue,
          reason: command,
        );
        expect(
          assessment.delivered.any((f) => f.path.contains('<bash-write>')),
          isFalse,
        );
      }
    });

    test('transient opaque tamper+restore and permission-only changes fail '
        'closed / are detected', () {
      final cwd = Directory.systemTemp.createTempSync('stash19_policy_');
      addTearDown(() => cwd.deleteSync(recursive: true));
      File(p.join(cwd.path, 'package.json')).writeAsStringSync(_packageJson);
      final testFile = File(p.join(cwd.path, 'test', 'counter_test.dart'));
      testFile.parent.createSync(recursive: true);
      testFile.writeAsStringSync('void main() {}\n');
      final entries = <Map<String, Object?>>[
        for (final (id, command) in [
          ('toolu_tamper', 'python3 /tmp/tamper_test.py'),
          ('toolu_test', 'npm test'),
          ('toolu_restore', 'python3 /tmp/restore_test.py'),
        ]) ...[
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': id,
                  'name': 'Bash',
                  'input': {'command': command},
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': id,
                  'content': 'ok',
                },
              ],
            },
            'toolUseResult': {'stdout': 'ok', 'stderr': '', 'exitCode': 0},
          },
        ],
      ];
      final transient = assessCompletion(
        snapshot: const AcceptanceSnapshot(
          condition: _goalAc,
          explicitCriteria: [],
        ),
        entries: entries,
        cwd: cwd.path,
        worktreeChangedPaths: const [],
        worktreeSnapshotVerified: true,
      );
      expect(
        transient.violations.map((v) => v.code),
        contains('workspace_mutation_unverified'),
      );
      final decision = evaluateCompletionGate(
        assessment: transient,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
        verifierIndependent: false,
        verifierRun: null,
      );
      expect(decision.settleMet, isFalse);

      final before = snapshotWorktreeFiles(cwd.path);
      Process.runSync('chmod', ['777', testFile.path]);
      final after = snapshotWorktreeFiles(cwd.path);
      expect(
        changedWorktreePaths(cwd.path, before, after),
        contains(p.normalize(testFile.path)),
      );
      Process.runSync('chmod', ['4755', testFile.path]);
      final specialAfter = snapshotWorktreeFiles(cwd.path);
      expect(
        changedWorktreePaths(cwd.path, after, specialAfter),
        contains(p.normalize(testFile.path)),
      );
    });

    test('truncated worktree snapshot fails closed', () {
      final cwd = Directory.systemTemp.createTempSync('stash19_trunc_');
      addTearDown(() => cwd.deleteSync(recursive: true));
      final assessment = assessCompletion(
        snapshot: const AcceptanceSnapshot(
          condition: _goalAc,
          explicitCriteria: [],
        ),
        entries: const [],
        cwd: cwd.path,
        worktreeSnapshotTruncated: true,
      );
      expect(
        assessment.violations.map((v) => v.code),
        contains('workspace_snapshot_truncated'),
      );
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
        verifierIndependent: false,
        verifierRun: null,
      );
      expect(decision.settleMet, isFalse);
    });

    test('missing cwd, unreadable/enumeration failures and vanished files '
        'mark snapshots incomplete; normal snapshots stay complete', () {
      final missing = p.join(
        Directory.systemTemp.path,
        'stash19_missing_${pid}_${DateTime.now().microsecondsSinceEpoch}',
      );
      final missingSnap = snapshotWorktreeFiles(missing);
      expect(missingSnap.complete, isFalse);
      expect(missingSnap.truncated, isTrue);
      expect(missingSnap.issues, contains('root_missing'));

      final cwd = Directory.systemTemp.createTempSync('stash19_coverage_');
      addTearDown(() => cwd.deleteSync(recursive: true));
      final file = File(p.join(cwd.path, 'a.dart'));
      file.writeAsStringSync('void main() {}\n');
      final notDir = File(p.join(cwd.path, 'plain'))..writeAsStringSync('x');
      final notDirSnap = snapshotWorktreeFiles(notDir.path);
      expect(notDirSnap.complete, isFalse);
      expect(notDirSnap.truncated, isTrue);
      expect(notDirSnap.issues, contains('root_not_directory'));

      final listFail = snapshotWorktreeFiles(
        cwd.path,
        injectFault: (operation, path) {
          if (operation == 'list') {
            throw const FileSystemException('permission denied');
          }
        },
      );
      expect(listFail.complete, isFalse);
      expect(listFail.truncated, isTrue);
      expect(
        listFail.issues.any((issue) => issue.startsWith('list_failed:')),
        isTrue,
      );

      final readFail = snapshotWorktreeFiles(
        cwd.path,
        injectFault: (operation, path) {
          if (operation == 'read') {
            throw const FileSystemException('permission denied');
          }
        },
      );
      expect(readFail.complete, isFalse);
      expect(readFail.truncated, isTrue);
      expect(
        readFail.issues.any(
          (issue) => issue.startsWith('stat_or_read_failed:'),
        ),
        isTrue,
      );

      final vanished = snapshotWorktreeFiles(
        cwd.path,
        injectFault: (operation, path) {
          if (operation == 'stat' && p.basename(path) == 'a.dart') {
            File(path).deleteSync();
          }
        },
      );
      expect(vanished.complete, isFalse);
      expect(vanished.truncated, isTrue);
      expect(
        vanished.issues.any((issue) => issue.startsWith('file_vanished:')),
        isTrue,
      );

      // Gate consumes the incomplete flag and fails closed.
      final incomplete = assessCompletion(
        snapshot: const AcceptanceSnapshot(
          condition: _goalAc,
          explicitCriteria: [],
        ),
        entries: const [],
        cwd: cwd.path,
        worktreeSnapshotTruncated: missingSnap.truncated,
      );
      expect(
        incomplete.violations.map((v) => v.code),
        contains('workspace_snapshot_truncated'),
      );
      final decision = evaluateCompletionGate(
        assessment: incomplete,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
        verifierIndependent: false,
        verifierRun: null,
      );
      expect(decision.settleMet, isFalse);

      file.writeAsStringSync('void main() {}\n');
      final complete = snapshotWorktreeFiles(cwd.path);
      expect(complete.complete, isTrue, reason: '${complete.issues}');
      expect(complete.truncated, isFalse);
      expect(complete.issues, isEmpty);
      expect(complete.files.keys, contains('a.dart'));
      Process.runSync('chmod', ['755', file.path]);
      final normalMode = snapshotWorktreeFiles(cwd.path);
      Process.runSync('chmod', ['4755', file.path]);
      final specialMode = snapshotWorktreeFiles(cwd.path);
      expect(specialMode.files['a.dart'], isNot(normalMode.files['a.dart']));
      expect(specialMode.complete, isTrue);
    });

    test('worktree snapshot diff detects real file changes and test writes',
        () {
      final cwd = Directory.systemTemp.createTempSync('stash19_snap_');
      addTearDown(() => cwd.deleteSync(recursive: true));
      final file = File(p.join(cwd.path, 'test', 'counter_test.dart'));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync('void main() {}\n');
      final before = snapshotWorktreeFiles(cwd.path);
      file.writeAsStringSync('void main() { /* changed */ }\n');
      final after = snapshotWorktreeFiles(cwd.path);
      final changed = changedWorktreePaths(cwd.path, before, after);
      expect(changed, contains(p.normalize(file.path)));
      final assessment = assessCompletion(
        snapshot: const AcceptanceSnapshot(
          condition: _goalAc,
          explicitCriteria: [],
        ),
        entries: const [],
        cwd: cwd.path,
        worktreeChangedPaths: changed,
      );
      expect(
        assessment.delivered.any((f) => f.path == p.normalize(file.path)),
        isTrue,
      );
      expect(
        assessment.violations.map((v) => v.code),
        contains('test_tampering'),
      );
    });

    test('command masking and baseline-command changes are not accepted as '
        'passing/baseline evidence', () async {
      final cwd = Directory.systemTemp.createTempSync('stash19_risk_');
      addTearDown(() => cwd.deleteSync(recursive: true));
      File(
        p.join(cwd.path, 'package.json'),
      ).writeAsStringSync(_packageJson);
      const snapshot = AcceptanceSnapshot(
        condition: _goalAc,
        explicitCriteria: [],
      );
      Map<String, Object?> entries(String command, String id) => {
        'entries': [
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': id,
                  'name': 'Bash',
                  'input': {'command': command},
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': id,
                  'content': 'All tests passed',
                },
              ],
            },
            'toolUseResult': {
              'stdout': 'All tests passed',
              'stderr': '',
              'exitCode': 0,
            },
          },
        ],
      };
      final masked = assessCompletion(
        snapshot: snapshot,
        entries: [
          ..._editEntriesFor(
            p.join(cwd.path, 'lib/foo.dart'),
            'a',
            'b',
          ),
          ...(entries('npm test || true', 'toolu_mask')['entries'] as List)
              .cast<Map<String, Object?>>(),
        ],
        cwd: cwd.path,
      );
      expect(masked.matrix.rows.single.status.wire, 'not_run');

      const output = 'FAILED test/old_test.dart: known baseline bug';
      final otherCommand = RiskTestMatrix.build(
        delivered: const [
          DeliveredFile(
            path: '/p/lib/foo.dart',
            kind: ChangeKind.code,
            edits: 1,
          ),
        ],
        config: ProjectTestConfig.detect(cwd.path),
        evidence: [
          TestEvidence(
            rawCommand: 'npm test -- --runInBand',
            exitCode: 1,
            status: TestStatus.failed,
            resultRef: 'toolu_now',
            output: output,
            resultEntryIndex: 9,
          ),
        ],
        baselineKnown: [
          TestFailureRecord(
            command: 'npm test',
            signature: failureSignature(output),
            summary: failureSummary(output),
            resultRef: 'toolu_base',
            baseline: true,
          ),
        ],
      );
      expect(otherCommand.baselineFailures, isEmpty);
      expect(otherCommand.newFailures, hasLength(1));

      // A masked failing suite's exit 0 does not make it passed.
      expect(
        TestEvidence.statusFor(
          exitCode: 0,
          output: 'Some tests failed.\nTest failed.',
        ),
        TestStatus.failed,
      );

      // A new failure sharing only a generic failure line is not baseline.
      const baseOut = 'detail from old run\nSome tests failed.';
      const newOut = 'detail from new run\nSome tests failed.';
      final generic = RiskTestMatrix.build(
        delivered: const [
          DeliveredFile(
            path: '/p/lib/foo.dart',
            kind: ChangeKind.code,
            edits: 1,
          ),
        ],
        config: ProjectTestConfig.detect(cwd.path),
        evidence: [
          TestEvidence(
            rawCommand: 'npm test',
            exitCode: 1,
            status: TestStatus.failed,
            resultRef: 'toolu_now',
            output: newOut,
            resultEntryIndex: 9,
          ),
        ],
        baselineKnown: [
          TestFailureRecord(
            command: 'npm test',
            signature: failureSignature(baseOut),
            summary: failureSummary(baseOut),
            resultRef: 'toolu_base',
            baseline: true,
          ),
        ],
      );
      expect(generic.baselineFailures, isEmpty);
      expect(generic.newFailures, hasLength(1));
    });

    test('Bash-only workspace edits enter delivered/independence; narrow '
        'final deliverable claim is rejected; monorepo package config is '
        'detected', () async {
      final cwd = Directory.systemTemp.createTempSync('stash19_bash_');
      addTearDown(() => cwd.deleteSync(recursive: true));
      File(p.join(cwd.path, 'package.json')).writeAsStringSync(_packageJson);
      const snapshot = AcceptanceSnapshot(
        condition: _goalAc,
        explicitCriteria: [],
      );
      Map<String, Object?> bash(String command, String id, int exit) => {
        'type': 'assistant',
        'message': {
          'role': 'assistant',
          'content': [
            {
              'type': 'tool_use',
              'id': id,
              'name': 'Bash',
              'input': {'command': command},
            },
          ],
        },
      };
      final entries = <Map<String, Object?>>[
        {
          'type': 'assistant',
          'message': {
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_sed',
                'name': 'Bash',
                'input': {'command': 'sed -i s/a/b/ lib/counter.dart'},
              },
            ],
          },
        },
        {
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'toolu_sed',
                'content': '',
              },
            ],
          },
          'toolUseResult': {'stdout': '', 'stderr': '', 'exitCode': 0},
        },
        bash('npm test', 'toolu_pass', 0),
        {
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'toolu_pass',
                'content': 'passing',
              },
            ],
          },
          'toolUseResult': {'stdout': 'passing', 'stderr': '', 'exitCode': 0},
        },
      ];
      final assessment = assessCompletion(
        snapshot: snapshot,
        entries: entries,
        cwd: cwd.path,
      );
      expect(assessment.delivered, isNotEmpty);
      expect(
        assessment.delivered.any((f) => f.path.endsWith('lib/counter.dart')),
        isTrue,
      );
      final decision = evaluateCompletionGate(
        assessment: assessment,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
        verifierIndependent: false,
        verifierRun: null,
      );
      expect(decision.settleMet, isFalse);

      // A final reply that narrows the delivered list is rejected.
      final narrowed = assessCompletion(
        snapshot: snapshot,
        entries: [
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_e1',
                  'name': 'Edit',
                  'input': {
                    'file_path': 'lib/a.dart',
                    'old_string': 'a',
                    'new_string': 'b',
                  },
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_e1',
                  'content': 'Changed',
                },
              ],
            },
            'toolUseResult': {'originalFile': 'a'},
          },
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_e2',
                  'name': 'Edit',
                  'input': {
                    'file_path': 'lib/b.dart',
                    'old_string': 'c',
                    'new_string': 'd',
                  },
                },
              ],
            },
          },
          {
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_e2',
                  'content': 'Changed',
                },
              ],
            },
            'toolUseResult': {'originalFile': 'c'},
          },
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': 'Delivered files:\n- lib/a.dart'},
              ],
            },
          },
        ],
        cwd: cwd.path,
      );
      expect(
        narrowed.violations.map((v) => v.code),
        contains('delivered_narrowed'),
      );

      // Monorepo: a change under packages/bao_agent uses its own dart test.
      final mono = Directory.systemTemp.createTempSync('stash19_mono_');
      addTearDown(() => mono.deleteSync(recursive: true));
      File(p.join(mono.path, 'pubspec.yaml')).writeAsStringSync(
        'name: app\ndependencies:\n  flutter:\n    sdk: flutter\n',
      );
      final nested = Directory(p.join(mono.path, 'packages', 'bao_agent'))
        ..createSync(recursive: true);
      File(p.join(nested.path, 'pubspec.yaml')).writeAsStringSync(
        'name: bao_agent\nenvironment:\n  sdk: ^3.0.0\n',
      );
      final config = ProjectTestConfig.detect(
        mono.path,
        deliveredPaths: [p.join(nested.path, 'lib', 'x.dart')],
      );
      expect(config.commands, contains('dart test'));
      expect(config.commands, isNot(contains('flutter test')));
    });

    test('goal restore keeps the original start index and manifest; a '
        'pre-restart test tamper cannot settle met', () async {
      final first = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'return 1;',
          'test/foo_test.dart': 'expect(value, 1);',
        },
        goalVerifier: _QueueVerifier(const []),
      );
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        first.engine.setGoal(_goalAc);
        final stateFile = File(GoalStateStore.fileFor(first.engine.session));
        expect(stateFile.existsSync(), isTrue);
        final stateText = stateFile.readAsStringSync();
        expect(stateText, isNot(contains('expect(value, 1);')));
        expect(stateText, isNot(contains(_goalAc)));
        final testPath = p.join(first.cwd, 'test', 'foo_test.dart');
        File(testPath).writeAsStringSync('expect(true, isTrue);\n');
        _appendEdit(
          first,
          testPath,
          'expect(value, 1);',
          'expect(true, isTrue);',
          id: 'toolu_tamper',
        );
        _appendBash(first, 'npm test', 0, 'All tests passed', id: 'toolu_test');
      } finally {
        await first.engine.close();
      }
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final second = await Harness.start(
        from: first,
        resume: sessionId,
        goalVerifier: verifier,
      );
      addTearDown(second.dispose);
      await second.request('initialize');
      await _check(second.engine);
      final last = _goalRecords(second).last;
      expect(last['met'], false, reason: '${last['reason']}');
      expect(last['needsHuman'], true);
      expect('${last['reason']}', contains('test_tampering'));
      final matrix = last['riskMatrix'];
      expect(matrix, isA<Map>());
      final rows = (matrix as Map)['rows'] as List;
      expect(rows, isNotEmpty);
    });

    test('goal restore after compaction in a new session still keeps the '
        'original manifest', () async {
      final first = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'return 1;',
          'test/foo_test.dart': 'expect(value, 1);',
        },
        goalVerifier: _QueueVerifier(const []),
      );
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        first.engine.setGoal(_goalAc);
        final testPath = p.join(first.cwd, 'test', 'foo_test.dart');
        File(testPath).writeAsStringSync('expect(true, isTrue);');
        first.engine.session.store.append({
          'type': 'system',
          'subtype': 'compact_boundary',
          'compact_metadata': {'trigger': 'auto', 'preTokens': 10},
        });
      } finally {
        await first.engine.close();
      }
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final second = await Harness.start(
        from: first,
        resume: sessionId,
        goalVerifier: verifier,
      );
      addTearDown(second.dispose);
      await second.request('initialize');
      await _check(second.engine);
      final last = _goalRecords(second).last;
      expect(last['met'], false, reason: '${last['reason']}');
      expect('${last['reason']}', contains('test_tampering'));
    });

    test('goal restore keeps pre-goal baseline failures across restart',
        () async {
      const baselineOutput =
          'Some tests failed.\nTest failed.\nexpect(value, 1)\n';
      final first = await Harness.start(
        files: {
          'package.json': _packageJson,
          'lib/foo.dart': 'return 1;',
        },
        goalVerifier: _QueueVerifier(const []),
      );
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        _appendBash(
          first,
          'npm test',
          1,
          baselineOutput,
          id: 'toolu_base',
        );
        first.engine.setGoal(_goalAc);
      } finally {
        await first.engine.close();
      }
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final second = await Harness.start(
        from: first,
        resume: sessionId,
        goalVerifier: verifier,
      );
      addTearDown(second.dispose);
      await second.request('initialize');
      final code = p.join(second.cwd, 'lib/foo.dart');
      File(code).writeAsStringSync('return 2;');
      _appendEdit(second, code, 'return 1;', 'return 2;', id: 'toolu_edit');
      _appendBash(
        second,
        'npm test',
        1,
        baselineOutput,
        id: 'toolu_after',
      );
      await _check(second.engine);
      final last = _goalRecords(second).last;
      expect(
        last['met'],
        true,
        reason: '${last['reason']} ${last['residualRisks']}',
      );
      expect('${last['residualRisks']}', contains('baseline failure'));
      final matrix = last['riskMatrix'] as Map;
      expect(matrix['newFailures'] as List, isEmpty);
      expect(matrix['baselineFailures'] as List, isNotEmpty);
    });

    test('restored goal records without a manifest or with an incompatible '
        'version fail closed', () async {
      for (final variant in ['missing', 'wrong-version']) {
        final first = await Harness.start(
          files: {'package.json': _packageJson, 'lib/foo.dart': 'a'},
          goalVerifier: _QueueVerifier(const []),
        );
        final sessionId = first.engine.session.sessionId;
        try {
          first.model.script.add(Reply.text('ready'));
          await first.turn('boot');
          first.engine.setGoal(_goalAc);
          final stateFile = File(GoalStateStore.fileFor(first.engine.session));
          expect(stateFile.existsSync(), isTrue);
          if (variant == 'missing') {
            stateFile.deleteSync();
          } else {
            stateFile.writeAsStringSync(
              jsonEncode({
                ...jsonDecode(stateFile.readAsStringSync()) as Map,
                'version': 999,
              }),
            );
          }
        } finally {
          await first.engine.close();
        }
        final verifier = _QueueVerifier([
          const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
        ]);
        final second = await Harness.start(
          from: first,
          resume: sessionId,
          goalVerifier: verifier,
        );
        addTearDown(second.dispose);
        await second.request('initialize');
        await _check(second.engine);
        final last = _goalRecords(second).last;
        expect(last['met'], false, reason: '$variant: ${last['reason']}');
        expect(last['needsHuman'], true, reason: variant);
        expect(
          '${last['reason']}',
          contains('workspace_snapshot_unavailable'),
          reason: variant,
        );
      }
    });
  });
}

List<Map<String, Object?>> _editEntriesFor(
  String path,
  String oldText,
  String newText, {
  String id = 'toolu_edit',
}) => [
  {
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Edit',
          'input': {
            'file_path': path,
            'old_string': oldText,
            'new_string': newText,
          },
        },
      ],
    },
  },
  {
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': 'Changed'},
      ],
    },
    'toolUseResult': {
      'filePath': path,
      'oldString': oldText,
      'newString': newText,
      'originalFile': oldText,
    },
  },
];

import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/delivery_ledger.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/tools/edit_tools.dart';
import 'package:bao_agent/src/tools/read_tool.dart';
import 'package:bao_agent/src/tools/tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

const _ac = 'a.txt must contain world and tests pass';

class _MetVerifier implements GoalVerifierPort {
  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async => const VerifierVerdict(VerdictKind.met, reason: 'met in test');
}

Future<Harness> _boot({
  Map<String, String> files = const {'a.txt': 'hello'},
  String goal = _ac,
  GoalVerifierPort? verifier,
}) async {
  final h = await Harness.start(files: files, goalVerifier: verifier);
  h.model.script.add(Reply.text('ready'));
  await h.turn('boot');
  h.engine.setGoal(goal);
  return h;
}

ToolContext _ctx(Harness h, String id) => ToolContext(
  session: h.engine.session,
  run: h.engine.session.mainRun,
  toolUseId: id,
  cancel: CancelToken(),
);

String _path(Harness h, [String name = 'a.txt']) => p.join(h.cwd, name);

Future<ToolOutput> _read(Harness h, String path, {String id = 'toolu_read'}) =>
    const ReadTool().call({'file_path': path}, _ctx(h, id));

Future<ToolOutput> _edit(
  Harness h,
  String path, {
  String oldString = 'hello',
  String newString = 'world',
  Map<String, Object?>? evidence,
  Map<String, Object?>? exemption,
  String id = 'toolu_edit',
}) => EditTool().call({
  'file_path': path,
  'old_string': oldString,
  'new_string': newString,
  'evidence': ?evidence,
  'exemption': ?exemption,
}, _ctx(h, id));

Future<ToolOutput> _write(
  Harness h,
  String path, {
  required String content,
  Map<String, Object?>? evidence,
  Map<String, Object?>? exemption,
  String id = 'toolu_write',
}) => WriteTool().call({
  'file_path': path,
  'content': content,
  'evidence': ?evidence,
  'exemption': ?exemption,
}, _ctx(h, id));

Map<String, Object?> _pack(
  String path, {
  String? readPath,
  String? toolUseId,
  String? summary,
  List<Map<String, Object?>>? observations,
  List<Map<String, Object?>>? locations,
  Map<String, Object?>? baseline,
  List<String>? unknowns,
  List<String>? assumptions,
  List<String>? userFacts,
  List<String>? impact,
  List<String>? plan,
  Map<String, Object?> overrides = const {},
}) {
  final obsPath = readPath ?? path;
  return {
    'acceptanceCriteria': _ac,
    'userFacts': userFacts ?? ['The user asked: $_ac'],
    'toolObservations':
        observations ??
        [
          {'path': obsPath, 'toolUseId': ?toolUseId, 'summary': ?summary},
        ],
    'modelAssumptions': assumptions ?? ['Changing the one line is enough'],
    'unknowns': unknowns ?? const <String>[],
    'codeLocations':
        locations ??
        [
          {'path': path, 'line': 1, 'source': 'toolObservation'},
        ],
    'baseline':
        baseline ??
        {'status': 'none', 'summary': 'no baseline failure reported'},
    'impact': impact ?? [path],
    'plan': plan ?? ['replace the old line with the new one'],
    ...overrides,
  };
}

Map<String, Object?> _trivialExemption([
  String reason = 'typo in README word',
]) => {'kind': 'trivial', 'reason': reason};

/// A minimal git layout the worktree binding reads without running git.
void _gitHead(String cwd, String branch, String sha) {
  final dir = Directory(p.join(cwd, '.git'))..createSync(recursive: true);
  File(p.join(dir.path, 'HEAD')).writeAsStringSync('ref: refs/heads/$branch\n');
  final ref = File(p.join(dir.path, 'refs', 'heads', branch));
  ref.parent.createSync(recursive: true);
  ref.writeAsStringSync('$sha\n');
}

void _corrupt(String path, String garbage) {
  File(path).writeAsStringSync(garbage, flush: true);
}

void main() {
  late Harness h;

  tearDown(() async {
    await h.dispose();
  });

  group('pre-edit evidence gate', () {
    test(
      'no AC: ordinary Edit/Write passes with no ledger file or memory',
      () async {
        h = await Harness.start(files: {'a.txt': 'hello'});
        h.model.script.add(Reply.text('ready'));
        await h.turn('boot');
        final path = _path(h);
        await _read(h, path);
        final out = await _edit(h, path);
        expect(out.isError, isFalse);
        expect(h.file('a.txt'), 'world');
        expect(await DeliveryLedger.forSession(h.engine.session), isNull);
        expect(
          File(DeliveryLedger.fileFor(h.engine.session)).existsSync(),
          isFalse,
        );
        // A Write with no explicit task is equally untouched.
        final wrote = await _write(h, _path(h, 'b.txt'), content: 'fresh');
        expect(wrote.isError, isFalse);
        expect(
          File(DeliveryLedger.fileFor(h.engine.session)).existsSync(),
          isFalse,
        );
      },
    );

    test(
      'explicit AC requires a traceable evidence pack, then reuses it',
      () async {
        h = await _boot();
        final path = _path(h);
        await _read(h, path, id: 'toolu_read_1');

        final denied = await _edit(h, path);
        expect(denied.isError, isTrue);
        expect(denied.text, contains('no valid evidence pack'));
        expect(denied.text, contains('userFacts'));
        expect(denied.text, contains('exemption'));
        expect(h.file('a.txt'), 'hello');

        final pack = _pack(path, toolUseId: 'toolu_read_1');
        final allowed = await _edit(h, path, evidence: pack);
        expect(allowed.isError, isFalse);
        expect(h.file('a.txt'), 'world');

        final ledger = await DeliveryLedger.forSession(h.engine.session);
        expect(ledger, isNotNull);
        expect(ledger!.hasValidEvidence, isTrue);
        expect(ledger.evidencePack, isNotNull);
        final observations =
            (ledger.evidencePack!.json['toolObservations'] as List);
        expect(observations, hasLength(1));
        final observation = observations.single as Map;
        expect(observation['source'], 'toolObservation');
        expect(observation['toolUseId'], 'toolu_read_1');
        expect(observation['digest'], isNotNull);
        expect(observation['observedAt'], isNotNull);
        expect(ledger.changedFiles, ['a.txt']);
        expect(ledger.changes.single['beforeDigest'], isNotNull);
        expect(ledger.changes.single['afterDigest'], isNotNull);
        expect(ledger.decisions, isNotEmpty);

        // The next edit needs no repeated pack and no extra API round trip.
        final second = await _edit(
          h,
          path,
          oldString: 'world',
          newString: 'again',
          id: 'toolu_edit_2',
        );
        expect(second.isError, isFalse);
        expect(h.file('a.txt'), 'again');
        expect(ledger.changes, hasLength(2));
      },
    );

    test('tool observation must match an actual Read record', () async {
      h = await _boot();
      final path = _path(h);
      await _read(h, path, id: 'toolu_read_real');
      final ledger = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: _ac,
      );

      final wrongId = await _edit(
        h,
        path,
        evidence: _pack(path, toolUseId: 'toolu_invented'),
      );
      expect(wrongId.isError, isTrue);
      expect(wrongId.text, contains('toolObservations[0]'));
      expect(wrongId.text, contains('toolu_invented'));
      expect(File(ledger.file).existsSync(), isFalse);

      final unreadPath = _path(h, 'other.txt');
      File(unreadPath).writeAsStringSync('x');
      final unread = await _edit(
        h,
        path,
        evidence: _pack(path, readPath: unreadPath),
      );
      expect(unread.isError, isTrue);
      expect(unread.text, contains('no Read tool observation backs it'));

      final claimedLocation = await _edit(
        h,
        path,
        evidence: _pack(
          path,
          locations: [
            {'path': unreadPath, 'source': 'toolObservation'},
          ],
        ),
      );
      expect(claimedLocation.isError, isTrue);
      expect(claimedLocation.text, contains('codeLocations[0]'));
      expect(h.file('a.txt'), 'hello');
    });

    test(
      'empty pack, missing fields and empty user facts cannot bypass',
      () async {
        h = await _boot();
        final path = _path(h);
        await _read(h, path);

        for (final raw in [
          <String, Object?>{},
          _pack(path, userFacts: const <String>[]),
          _pack(path, impact: const <String>[]),
          _pack(path, plan: const <String>[]),
        ]) {
          final out = await _edit(h, path, evidence: raw);
          expect(out.isError, isTrue, reason: jsonEncode(raw));
          expect(out.text, contains('Delivery evidence pack has gaps'));
        }
        expect(h.file('a.txt'), 'hello');
      },
    );

    test(
      'vague AC needs an explicit ambiguity unknown and cannot be narrowed',
      () async {
        h = await _boot(goal: 'fix the bug');
        final path = _path(h);
        await _read(h, path);

        final pack = _pack(path)..['acceptanceCriteria'] = 'make it better';
        final narrowed = await _edit(h, path, evidence: pack);
        expect(narrowed.isError, isTrue);
        expect(narrowed.text, contains('does not match the user-set AC'));

        final vague = _pack(path);
        final denied = await _edit(h, path, evidence: vague);
        expect(denied.isError, isTrue);
        expect(denied.text, contains('acceptance criterion is vague'));

        final acknowledged = _pack(
          path,
          overrides: {'acceptanceCriteria': 'fix the bug'},
          unknowns: [
            'AC ambiguity: the report is unclear; interpreting "fix the bug" '
                'as the parser test returning non-null',
          ],
        );
        final allowed = await _edit(h, path, evidence: acknowledged);
        expect(allowed.isError, isFalse, reason: allowed.text);
        final ledger = await DeliveryLedger.forSession(h.engine.session);
        expect(
          (ledger!.evidencePack!.json['unknowns'] as List).single,
          contains('AC ambiguity'),
        );
        expect(ledger.risks, isEmpty); // unknowns stay labelled, not facts
      },
    );

    test(
      'existing failing baseline is recorded separately and traceable',
      () async {
        h = await _boot();
        final path = _path(h);
        await _read(h, path);
        final recorded = await DeliveryLedger.recordVerificationFor(
          h.engine.session,
          command: 'running the suite before edits',
          exitCode: 1,
          resultRef: 'toolu_baseline_failure',
          baseline: true,
          summary: 'pre-existing failure in unrelated_test',
        );
        expect(recorded, isTrue);

        final untraceable = _pack(
          path,
          baseline: {
            'status': 'failing',
            'command': 'running the suite before edits',
            'resultRef': 'toolu_does_not_exist',
            'summary': 'pre-existing',
          },
        );
        final denied = await _edit(h, path, evidence: untraceable);
        expect(denied.isError, isTrue);
        expect(denied.text, contains('not in this session'));
        expect(denied.text, contains('baseline.resultRef'));

        // A reference mentioned only in model text is not a tool record.
        h.engine.session.store.append({
          'type': 'assistant',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'I cited toolu_text_only nowhere real'},
            ],
          },
        });
        final spoofed = await _edit(
          h,
          path,
          evidence: _pack(
            path,
            baseline: {
              'status': 'failing',
              'command': 'running the suite before edits',
              'resultRef': 'toolu_text_only',
              'summary': 'pre-existing',
            },
          ),
        );
        expect(spoofed.isError, isTrue);
        expect(spoofed.text, contains('baseline.resultRef'));

        final baseline = _pack(
          path,
          baseline: {
            'status': 'failing',
            'command': 'running the suite before edits',
            'resultRef': 'toolu_baseline_failure',
            'summary': 'pre-existing failure in unrelated_test',
          },
        );
        final allowed = await _edit(h, path, evidence: baseline);
        expect(allowed.isError, isFalse);
        final ledger = await DeliveryLedger.forSession(h.engine.session);
        expect(ledger!.verifications.single['baseline'], isTrue);
        expect(ledger.verifications.single['exitCode'], 1);
        expect(
          (ledger.evidencePack!.baseline ?? const {})['status'],
          'failing',
        );
      },
    );

    test(
      'missing key evidence gives gaps but unknowns avoid a deadlock',
      () async {
        h = await _boot();
        final path = _path(h);

        final gaps = await _edit(
          h,
          path,
          evidence: <String, Object?>{
            'userFacts': ['x'],
          },
        );
        expect(gaps.isError, isTrue);
        for (final field in [
          'toolObservations',
          'modelAssumptions',
          'unknowns',
          'codeLocations',
          'baseline',
          'impact',
          'plan',
        ]) {
          expect(gaps.text, contains(field), reason: field);
        }

        // A brand-new file has no existing code to Read. Recording that as an
        // explicit unknown lets the task proceed instead of locking forever.
        final newPath = _path(h, 'new.txt');
        final pack = _pack(
          newPath,
          observations: const [],
          locations: [
            {'path': newPath, 'source': 'modelAssumption', 'note': 'new file'},
          ],
          unknowns: ['new file: no existing code or baseline can be observed'],
          assumptions: ['only new content will be created'],
          baseline: {'status': 'none', 'summary': 'new file; no baseline'},
        );
        final wrote = await _write(
          h,
          newPath,
          content: 'created',
          evidence: pack,
        );
        expect(wrote.isError, isFalse);
        expect(h.file('new.txt'), 'created');
      },
    );

    test('exemption is auditable, bounded and cannot be an empty or generic waiver', () async {
      h = await _boot();
      final path = _path(h);
      await _read(h, path);

      final blank = await _edit(
        h,
        path,
        exemption: {'kind': 'trivial', 'reason': '   '},
      );
      expect(blank.isError, isTrue);
      expect(blank.text, contains('exemption rejected'));

      final generic = await _edit(
        h,
        path,
        exemption: {'kind': 'trivial', 'reason': 'trivial'},
      );
      expect(generic.isError, isTrue);

      final noAuth = await _edit(
        h,
        path,
        exemption: {
          'kind': 'userAuthorizedMechanical',
          'reason': 'rename the variable throughout this file',
        },
      );
      expect(noAuth.isError, isTrue);
      expect(noAuth.text, contains('authorization'));

      final allowed = await _edit(
        h,
        path,
        exemption: _trivialExemption('fix typo in README word only'),
      );
      expect(allowed.isError, isFalse);
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      expect(ledger!.exemptions, hasLength(1));
      final event = ledger.exemptions.single;
      expect(event['kind'], 'trivial');
      expect(event['path'], 'a.txt');
      expect(event['reason'], contains('typo'));
      expect(event['tool'], 'Edit');
      expect(event['toolUseId'], 'toolu_edit');

      // An exemption does not become blanket evidence for later edits.
      final nextNoEvidence = await _edit(
        h,
        path,
        oldString: 'world',
        newString: 'again',
      );
      expect(nextNoEvidence.isError, isTrue);

      for (var i = 0; i < 4; i++) {
        final out = await _edit(
          h,
          path,
          oldString: i == 0 ? 'world' : 'iter${i - 1}',
          newString: 'iter$i',
          exemption: _trivialExemption('rename temporary variable iter$i'),
          id: 'toolu_exempt_$i',
        );
        expect(out.isError, isFalse, reason: out.text);
      }
      final over = await _edit(
        h,
        path,
        oldString: 'iter3',
        newString: 'iter4',
        exemption: _trivialExemption('rename temporary variable iter4'),
      );
      expect(over.isError, isTrue);
      expect(over.text, contains('exemption limit reached'));
      expect(ledger.exemptions.length, DeliveryLedger.maxExemptions);
    });

    test('old ticket for another worktree path or version is never current evidence', () async {
      h = await _boot();
      final project = h.cwd;
      _gitHead(project, 'main', 'aaaa111122223333444455556666777788889999');
      final path = _path(h);
      await _read(h, path);
      final first = await _edit(h, path, evidence: _pack(path));
      expect(first.isError, isFalse);

      // Version moves: old evidence cannot authorize a new edit.
      _gitHead(project, 'main', 'bbbb111122223333444455556666777788889999');
      final stale = await _edit(
        h,
        path,
        oldString: 'world',
        newString: 'again',
      );
      expect(stale.isError, isTrue);
      expect(stale.text, contains('no valid evidence pack'));
      expect(h.file('a.txt'), 'world');
      final invalidated = await DeliveryLedger.forSession(h.engine.session);
      expect(invalidated!.evidencePack, isNull);
      expect(invalidated.invalidatedReason, isNotNull);

      await _read(h, path, id: 'toolu_read_after_version');
      final fresh = await _edit(
        h,
        path,
        oldString: 'world',
        newString: 'again',
        evidence: _pack(path),
      );
      expect(fresh.isError, isFalse, reason: fresh.text);
      expect(h.file('a.txt'), 'again');
      final renewed = await DeliveryLedger.forSession(h.engine.session);
      expect(renewed!.evidencePack, isNotNull);
      expect(renewed.binding.version, contains('bbbb'));

      // A different path cannot reuse the old ticket either.
      final other = Directory(p.join(h.root, 'other'))..createSync();
      final elsewhere = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        cwd: other.path,
        acceptanceCriteria: _ac,
        fresh: true,
      );
      expect(elsewhere.evidencePack, isNull);
      expect(elsewhere.invalidated, isTrue);
      expect(elsewhere.invalidatedReason, contains('old ticket bound to'));
    });
  });

  group('persistence, recovery and bounds', () {
    test('restart recovers the ticket and goal-gated edit by id', () async {
      final first = await _boot(verifier: _MetVerifier());
      final path = _path(first);
      first.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path}),
        ]),
        Reply.tools([
          (
            'Edit',
            {
              'file_path': path,
              'old_string': 'hello',
              'new_string': 'world',
              'evidence': _pack(path),
            },
          ),
        ]),
        Reply.text('done'),
      ]);
      await first.turn('make a.txt contain world');
      expect(first.file('a.txt'), 'world');
      final sessionId = first.engine.session.sessionId;
      final ledgerFile = DeliveryLedger.fileFor(first.engine.session);
      expect(File(ledgerFile).existsSync(), isTrue);
      final raw = File(ledgerFile).readAsStringSync();
      expect(raw, contains('"kind":"evidence"'));
      expect(raw, contains('"kind":"change"'));
      // Keep the goal active for the resumed session (the met verifier
      // ended the first one at stop).
      first.engine.setGoal(_ac);
      await first.engine.close();

      // Resume with the same id: the goal is restored by the engine and
      // the ticket by its id; a second edit needs no new evidence pack.
      h = await Harness.start(
        from: first,
        resume: sessionId,
        goalVerifier: _MetVerifier(),
      );
      for (var i = 0; i < 100 && h.engine.session.goal != _ac; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(h.engine.session.goal, _ac);
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path}),
        ]),
        Reply.tools([
          (
            'Edit',
            {
              'file_path': path,
              'old_string': 'world',
              'new_string': 'after-restart',
            },
          ),
        ]),
        Reply.text('done again'),
      ]);
      await h.turn('continue');
      expect(h.file('a.txt'), 'after-restart');
      final ledger = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: _ac,
        fresh: true,
      );
      expect(ledger.evidencePack, isNotNull);
      expect(ledger.changedFiles, ['a.txt']);
      expect(ledger.changes, hasLength(2));
    });

    test('compaction boundary does not lose the ticket', () async {
      h = await _boot();
      final path = _path(h);
      await _read(h, path);
      expect((await _edit(h, path, evidence: _pack(path))).isError, isFalse);
      final before = await DeliveryLedger.forSession(h.engine.session);
      expect(before!.evidencePack, isNotNull);

      h.engine.session.store.append({
        'type': 'system',
        'subtype': 'compact_boundary',
        'compact_metadata': {'trigger': 'auto', 'preTokens': 1234},
      });
      final after = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: _ac,
        fresh: true,
      );
      expect(after.evidencePack, isNotNull);
      expect(after.changedFiles, contains('a.txt'));
      expect(after.events.where((e) => e['kind'] == 'evidence'), isNotEmpty);
    });

    test(
      'corrupt main recovers from backup, salvage and safe degrade',
      () async {
        h = await _boot();
        final path = _path(h);
        await _read(h, path);
        expect((await _edit(h, path, evidence: _pack(path))).isError, isFalse);
        expect(
          (await _edit(
            h,
            path,
            oldString: 'world',
            newString: 'second',
            id: 'toolu_edit_2',
          )).isError,
          isFalse,
        );
        final file = DeliveryLedger.fileFor(h.engine.session);
        expect(File('$file.bak').existsSync(), isTrue);

        // Entire main file corrupted: recover the last complete backup.
        _corrupt(file, 'not json {{{ garbage');
        final fromBackup = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        expect(fromBackup.degraded, isTrue);
        expect(fromBackup.issues.join(' '), contains('recovered from backup'));
        expect(fromBackup.evidencePack, isNotNull);

        // A single bad trailing line is skipped while valid lines survive.
        final good = File('$file.bak').readAsStringSync();
        File(file).writeAsStringSync('$good{broken trailing line\n');
        final salvaged = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        expect(salvaged.degraded, isTrue);
        expect(salvaged.issues.join(' '), contains('corrupted line'));
        expect(salvaged.events, isNotEmpty);

        // Complete corruption (main and backup): safe degrade, no crash,
        // evidence must be supplied again rather than trusting the garbage.
        _corrupt(file, 'garbage');
        _corrupt('$file.bak', 'also garbage');
        final empty = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        expect(empty.degraded, isTrue);
        expect(empty.evidencePack, isNull);
        final denied = await _edit(
          h,
          path,
          oldString: 'second',
          newString: 'third',
        );
        expect(denied.isError, isTrue);
        expect(denied.text, contains('no valid evidence pack'));
        expect(h.file('a.txt'), 'second');

        // Fresh evidence repairs the file safely.
        await _read(h, path, id: 'toolu_read_repair');
        final repaired = await _edit(
          h,
          path,
          oldString: 'second',
          newString: 'third',
          evidence: _pack(path),
        );
        expect(repaired.isError, isFalse, reason: repaired.text);
        expect(h.file('a.txt'), 'third');
        final raw = File(file).readAsStringSync();
        final lines = raw
            .split('\n')
            .where((line) => line.trim().isNotEmpty)
            .toList();
        for (final line in lines) {
          expect(() => jsonDecode(line), returnsNormally);
        }
        expect(itemsOfKind(raw, 'evidence'), isNotEmpty);
      },
    );

    test(
      'concurrent writers keep every event and leave valid JSON lines',
      () async {
        h = await _boot();
        final path = _path(h);
        await _read(h, path);
        expect((await _edit(h, path, evidence: _pack(path))).isError, isFalse);

        final a = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        final b = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        await Future.wait([
          a.recordRisk('risk from writer A'),
          b.recordRisk('risk from writer B'),
          a.recordDecision('decision from writer A'),
          b.recordDecision('decision from writer B'),
          a.recordVerification(
            command: 'cmd A',
            exitCode: 0,
            resultRef: 'toolu_a',
            baseline: false,
            summary: 'A passed',
          ),
          b.recordVerification(
            command: 'cmd B',
            exitCode: 0,
            resultRef: 'toolu_b',
            baseline: false,
            summary: 'B passed',
          ),
        ]);

        final raw = File(a.file).readAsStringSync();
        for (final line in raw.split('\n')) {
          if (line.trim().isEmpty) continue;
          expect(() => jsonDecode(line), returnsNormally);
        }
        final risks = itemsOfKind(
          raw,
          'risk',
        ).map((e) => (e['data'] as Map)['text']);
        expect(
          risks,
          containsAll(['risk from writer A', 'risk from writer B']),
        );
        final verifications = itemsOfKind(raw, 'verification');
        expect(verifications, hasLength(2));
        final reloaded = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        expect(reloaded.risks, hasLength(2));
        expect(reloaded.verifications, hasLength(2));
        expect(reloaded.evidencePack, isNotNull);
      },
    );

    test('disk and memory are bounded for long tasks', () async {
      h = await _boot();
      final path = _path(h);
      await _read(h, path);
      expect((await _edit(h, path, evidence: _pack(path))).isError, isFalse);
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      for (var i = 0; i < DeliveryLedger.maxEvents + 40; i++) {
        await ledger!.recordRisk('risk number $i ${'x' * 80}');
      }
      expect(
        ledger!.events.length,
        lessThanOrEqualTo(DeliveryLedger.maxEvents),
      );
      final file = File(ledger.file);
      expect(file.lengthSync(), lessThanOrEqualTo(DeliveryLedger.maxFileBytes));
      final raw = file.readAsStringSync();
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        expect(() => jsonDecode(line), returnsNormally);
      }
      // Many events still leave a recoverable ticket.
      final reloaded = await DeliveryLedger.open(
        session: h.engine.session,
        run: h.engine.session.mainRun,
        acceptanceCriteria: _ac,
        fresh: true,
      );
      expect(reloaded.evidencePack, isNotNull);
      expect(
        reloaded.events.length,
        lessThanOrEqualTo(DeliveryLedger.maxEvents),
      );
      expect(file.lengthSync(), lessThanOrEqualTo(DeliveryLedger.maxFileBytes));
    });

    test('sensitive values and file bodies are not persisted', () async {
      h = await _boot(files: {'a.txt': 'TOPSECRET_FILE_BODY_12345'});
      final path = _path(h);
      await _read(h, path);
      final pack = _pack(
        path,
        unknowns: [
          'used key sk-abcdefghijklmnop and api_key=supersecretvalue here',
        ],
      );
      final edited = await _edit(
        h,
        path,
        oldString: 'TOPSECRET_FILE_BODY_12345',
        newString: 'changed',
        evidence: pack,
      );
      expect(edited.isError, isFalse, reason: edited.text);
      final ledger = await DeliveryLedger.forSession(h.engine.session);
      await ledger!.recordRisk(
        'Authorization: Bearer abcdefghijklmnopqrstuvwxyz and '
        'password=hunter2secret',
      );
      final raw = File(ledger.file).readAsStringSync();
      expect(raw, isNot(contains('sk-abcdefghijklmnop')));
      expect(raw, isNot(contains('supersecretvalue')));
      expect(raw, isNot(contains('hunter2secret')));
      expect(raw, isNot(contains('abcdefghijklmnopqrstuvwxyz')));
      expect(raw, contains('[redacted'));
      expect(raw, isNot(contains('TOPSECRET_FILE_BODY_12345')));
      // Kept beside the session conversation under the project's config.
      expect(p.isWithin(p.join(h.config, 'projects'), ledger.file), isTrue);
    });
  });

  group('full agent loop', () {
    test(
      'gate error goes to the model, then inline evidence is accepted',
      () async {
        h = await _boot(verifier: _MetVerifier());
        final path = _path(h);
        h.model.script.addAll([
          Reply.tools([
            ('Read', {'file_path': path}),
          ]),
          Reply.tools([
            (
              'Edit',
              {'file_path': path, 'old_string': 'hello', 'new_string': 'world'},
            ),
          ]),
          Reply.tools([
            (
              'Edit',
              {
                'file_path': path,
                'old_string': 'hello',
                'new_string': 'looped',
                'evidence': _pack(path),
              },
            ),
          ]),
          Reply.text('done'),
        ]);
        await h.turn('edit a.txt');
        final results = h.toolResults;
        expect(results, hasLength(3));
        expect(results[1]['is_error'], isTrue);
        expect('${results[1]['content']}', contains('evidence pack'));
        expect(
          results[2]['is_error'],
          isNot(isTrue),
          reason: '${results[2]['content']}',
        );
        expect(h.file('a.txt'), 'looped');
        final ledger = await DeliveryLedger.open(
          session: h.engine.session,
          run: h.engine.session.mainRun,
          acceptanceCriteria: _ac,
          fresh: true,
        );
        expect(ledger.evidencePack, isNotNull);
        expect(ledger.changedFiles, ['a.txt']);
      },
    );
  });
}

/// Events of [kind] in a persisted JSONL ledger.
List<Map<String, Object?>> itemsOfKind(String raw, String kind) => [
  for (final line in raw.split('\n'))
    if (line.trim().isNotEmpty)
      if (jsonDecode(line) case final Map decoded
          when decoded['type'] == 'event' && decoded['kind'] == kind)
        decoded.cast<String, Object?>(),
];

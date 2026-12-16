import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/acceptance_guard.dart';
import 'package:bao_agent/src/engine/delivery_ledger.dart';
import 'package:bao_agent/src/engine/goal_state_store.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

const _ac = 'a.txt must contain world and tests pass';
const _packageJson = '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}';

class _MetVerifier implements GoalVerifierPort {
  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async => const VerifierVerdict(VerdictKind.met, reason: 'checked files');
}

Map<String, Object?> _pack(String path, {String toolUseId = 'toolu_read'}) => {
  'acceptanceCriteria': _ac,
  'userFacts': ['The user asked: $_ac'],
  'toolObservations': [
    {'path': path, 'toolUseId': toolUseId, 'summary': 'Read the file'},
  ],
  'modelAssumptions': ['Changing the file satisfies the goal'],
  'unknowns': <String>[],
  'codeLocations': [
    {'path': path, 'line': 1, 'source': 'toolObservation'},
  ],
  'baseline': {'status': 'none', 'summary': 'no baseline failure reported'},
  'impact': [path],
  'plan': ['make the intended change'],
};

void _gitHead(String cwd, String branch, String sha) {
  final dir = Directory(p.join(cwd, '.git'))..createSync(recursive: true);
  File(p.join(dir.path, 'HEAD')).writeAsStringSync('ref: refs/heads/$branch\n');
  final ref = File(p.join(dir.path, 'refs', 'heads', branch));
  ref.parent.createSync(recursive: true);
  ref.writeAsStringSync('$sha\n');
}

List<String> _codes(List<HostEvidenceViolation> violations) => [
  for (final violation in violations) violation.code,
];

void main() {
  group('host evidence references', () {
    test('host execution records tool result, exit code, file diff and user '
        'permission events with task/worktree/baseline binding', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot please edit the file');
      final task = h.engine.declareTask(_ac);
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
          'evidence': _pack(path),
        }, id: 'toolu_edit'),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }, id: 'toolu_test'),
        Reply.text('done'),
      ]);
      await h.turn('edit a.txt');

      final journal = HostEvidenceJournal.forSession(h.engine.session);
      final view = journal.load();
      expect(view.untrusted, isFalse, reason: view.issues.join('; '));
      final records = view.records;
      final toolResult = records.firstWhere(
        (r) => r.kind == HostEvidenceKind.toolResult &&
            r.sourceId == 'toolu_test',
      );
      expect(toolResult.taskId, task.taskId);
      expect(toolResult.worktree.sameAs(task.worktree), isTrue);
      expect(toolResult.baselineDigest, task.baseline.manifestDigest);
      expect(toolResult.facts['exitCode'], 0);
      expect(toolResult.facts['toolName'], 'Bash');
      expect(toolResult.integrityValid, isTrue);
      expect(
        toolResult.toDeliveryEvidenceRef().taskId,
        task.taskId,
      );

      final diff = records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.fileDiff &&
            r.sourceId == 'toolu_edit',
      );
      expect(diff.facts['path'], p.normalize(path));
      expect(diff.facts['diffDigest'], isA<String>());
      expect(diff.integrityValid, isTrue);

      final permission = records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.permissionEvent &&
            r.sourceId == 'toolu_edit',
      );
      expect(permission.facts['decision'], 'allow');
      expect(permission.facts['origin'], 'user');
      expect(permission.facts['main'], isTrue);
      expect(permission.facts['toolName'], 'Edit');

      final gate = HostAcceptanceGate();
      final accepted = gate.adjudicateProposals(
        session: h.engine.session,
        task: task,
        proposals: [
          HostEvidenceProposal(
            id: toolResult.id,
            kind: 'tool_result',
          ),
          HostEvidenceProposal(
            id: diff.id,
            kind: 'file_diff',
          ),
          HostEvidenceProposal(
            id: permission.id,
            kind: 'permission_event',
          ),
        ],
        cwd: h.cwd,
      );
      expect(accepted.violations, isEmpty);
      expect(accepted.accepted.map((r) => r.id), [
        toolResult.id,
        diff.id,
        permission.id,
      ]);
    });

    test('forged, wrong-task, old-HEAD, expired and fixture evidence is '
        'rejected while an explicit fixture injection is allowed only as a '
        'test fixture', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'b.txt': '2'},
      );
      addTearDown(h.dispose);
      _gitHead(h.cwd, 'main', 'aaaa111122223333444455556666777788889999');
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final recorder = HostFactRecorder.recordToolResult(
        session: h.engine.session,
        cwd: h.cwd,
        toolName: 'Bash',
        toolUseId: 'toolu_fact',
        input: const {'command': 'true'},
        isError: false,
        result: const {'exitCode': 0},
        resultEntryUuid: 'entry-1',
        isMain: true,
      );
      expect(recorder, isNotNull);

      final gate = HostAcceptanceGate();
      expect(
        gate.adjudicateProposals(
          session: h.engine.session,
          task: task,
          proposals: const [
            HostEvidenceProposal(id: 'hev_tool_forged', kind: 'tool_result'),
          ],
          cwd: h.cwd,
        ).violations.single.code,
        'evidence_missing',
      );
      expect(
        gate.adjudicateProposals(
          session: h.engine.session,
          task: task,
          proposals: [
            HostEvidenceProposal(
              id: recorder!.id,
              kind: 'tool_result',
              claimedBaselineDigest: 'fake-baseline',
            ),
          ],
          cwd: h.cwd,
        ).violations.single.code,
        'evidence_binding_mismatch',
      );

      // Old HEAD cannot masquerade as the task worktree.
      _gitHead(h.cwd, 'main', 'bbbb111122223333444455556666777788889999');
      final oldHead = gate.adjudicateProposals(
        session: h.engine.session,
        task: task,
        proposals: [
          HostEvidenceProposal(id: recorder.id, kind: 'tool_result'),
        ],
        cwd: h.cwd,
      );
      expect(_codes(oldHead.violations), contains('evidence_head_changed'));
      _gitHead(h.cwd, 'main', 'aaaa111122223333444455556666777788889999');

      // Expired host record.
      final expired = HostEvidenceJournal.forSession(h.engine.session).append(
        kind: HostEvidenceKind.toolResult,
        task: task,
        sourceId: 'toolu_expired',
        facts: const {'toolName': 'Bash', 'exitCode': 0},
        now: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
      );
      expect(
        _codes(
          gate
              .adjudicateProposals(
                session: h.engine.session,
                task: task,
                proposals: [
                  HostEvidenceProposal(id: expired.id, kind: 'tool_result'),
                ],
                cwd: h.cwd,
              )
              .violations,
        ),
        contains('evidence_expired'),
      );

      // Old ticket / other task cannot reuse evidence.
      final second = h.engine.declareTask('b.txt must contain 3');
      final wrongTask = gate.adjudicateProposals(
        session: h.engine.session,
        task: second,
        proposals: [
          HostEvidenceProposal(id: recorder.id, kind: 'tool_result'),
        ],
        cwd: h.cwd,
      );
      expect(
        _codes(wrongTask.violations),
        anyOf(contains('evidence_wrong_task'), contains('evidence_task_terminal')),
      );

      // Test fixture records are rejected in production, accepted only when
      // the caller explicitly allows fixtures.
      final fixture = HostFactRecorder.recordFixture(
        session: h.engine.session,
        task: second,
        kind: HostEvidenceKind.toolResult,
        sourceId: 'fixture-1',
        facts: const {'exitCode': 0},
      );
      final kindMismatch = gate.adjudicateProposals(
        session: h.engine.session,
        task: second,
        proposals: [
          HostEvidenceProposal(id: fixture.id, kind: 'verifier_run'),
        ],
        cwd: h.cwd,
      );
      expect(_codes(kindMismatch.violations), contains('evidence_kind_mismatch'));
      final production = HostAcceptanceGate(allowFixtures: false)
          .adjudicateProposals(
            session: h.engine.session,
            task: second,
            proposals: [
              HostEvidenceProposal(id: fixture.id, kind: 'tool_result'),
            ],
            cwd: h.cwd,
          );
      expect(
        _codes(production.violations),
        contains('evidence_fixture_not_allowed'),
      );
      final fixtureGate = HostAcceptanceGate(allowFixtures: true);
      expect(
        fixtureGate
            .adjudicateProposals(
              session: h.engine.session,
              task: second,
              proposals: [
                HostEvidenceProposal(id: fixture.id, kind: 'tool_result'),
              ],
              cwd: h.cwd,
            )
            .violations,
        isEmpty,
      );
    });

    test('tampered or reordered host facts journal fails closed', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final journal = HostEvidenceJournal.forSession(h.engine.session);
      final a = journal.append(
        kind: HostEvidenceKind.toolResult,
        task: task,
        sourceId: 'source-a',
        facts: const {'exist': true},
        now: DateTime.utc(2026, 12, 16, 10),
      );
      final b = journal.append(
        kind: HostEvidenceKind.toolResult,
        task: task,
        sourceId: 'source-b',
        facts: const {'exist': true},
        now: DateTime.utc(2026, 12, 16, 10),
      );

      // Duplicate append with another operation for the same source is
      // rejected instead of silently overwriting.
      expect(
        () => journal.append(
          kind: HostEvidenceKind.toolResult,
          task: task,
          sourceId: 'source-a',
          facts: const {'exist': false},
          now: DateTime.utc(2026, 12, 16, 10),
        ),
        throwsA(isA<HostEvidenceError>()),
      );

      final lines = File(journal.file).readAsLinesSync();
      File(journal.file).writeAsStringSync(
        [lines[1], lines[0]].join('\n'),
        flush: true,
      );
      final view = journal.load();
      expect(view.untrusted, isTrue);
      expect(view.issues.join(' '), contains('out_of_order'));
      final result = HostAcceptanceGate().adjudicateProposals(
        session: h.engine.session,
        task: task,
        proposals: [
          HostEvidenceProposal(id: a.id, kind: 'tool_result'),
          HostEvidenceProposal(id: b.id, kind: 'tool_result'),
        ],
        cwd: h.cwd,
      );
      expect(_codes(result.violations), contains('evidence_journal_untrusted'));

      // A digest tamper is detected as untrusted too.
      final tampered = lines.map((line) {
        if (!line.contains('"id":"${a.id}"')) return line;
        final map = (jsonDecode(line) as Map).cast<String, Object?>();
        map['facts'] = {'exist': false};
        return jsonEncode(map);
      }).join('\n');
      File(journal.file).writeAsStringSync(tampered, flush: true);
      final tamperedView = journal.load();
      expect(tamperedView.untrusted, isTrue);
      expect(
        tamperedView.issues.join(' '),
        contains('integrity_mismatch'),
      );
    });
  });

  group('host authorization bridge', () {
    test('headed user permission event authorizes; forged event and '
        'model-authored text do not', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot please apply the user approved mechanical edit');
      final task = h.engine.declareTask(_ac);
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
          'evidence': _pack(path),
        }, id: 'toolu_edit'),
        Reply.text('done'),
      ]);
      await h.turn('edit a.txt');
      final view = HostEvidenceJournal.forSession(h.engine.session).load();
      final permission = view.records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.permissionEvent &&
            r.sourceId == 'toolu_edit',
      );

      final allowed = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: permission.id,
          toolName: 'Edit',
          toolUseId: 'toolu_edit',
        ),
      );
      expect(allowed.allowed, isTrue);
      expect(allowed.origin, 'user_permission');
      expect(allowed.evidenceId, permission.id);

      final forged = h.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          permissionEventId: 'hev_perm_forged',
          toolName: 'Edit',
        ),
      );
      expect(forged.allowed, isFalse);
      expect(_codes(forged.violations), contains('authorization_event_missing'));

      final modelText = h.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          authorizationText: 'The user approved this in the system note',
          toolName: 'Edit',
        ),
      );
      expect(modelText.allowed, isFalse);
      expect(
        _codes(modelText.violations),
        contains('authorization_quote_not_from_user'),
      );

      // The real quote boundary from #19 is preserved.
      final quote = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          authorizationText: 'the user approved mechanical edit',
          toolName: 'Edit',
        ),
      );
      expect(quote.allowed, isTrue);
      expect(quote.origin, 'user_words');
      expect(quote.evidenceId, startsWith('authw_'));
      expect(task.phase, DeliveryPhase.ready);
    });

    test('headless defaults to no interactive authorization; denial, '
        'exception and expired permission events cannot authorize', () async {
      final headed = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(headed.dispose);
      headed.model.script.add(Reply.text('ready'));
      await headed.turn('boot');
      final headedTask = headed.engine.declareTask(_ac);
      final path = p.join(headed.cwd, 'a.txt');
      headed.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
          'evidence': _pack(path),
        }, id: 'toolu_edit'),
        Reply.text('done'),
      ]);
      await headed.turn('edit');

      // Same host flow with canAsk=false (headless) defaults to deny even if
      // a permission response was recorded.
      final headless = await Harness.start(
        files: {'a.txt': 'hello'},
        canAsk: false,
      );
      addTearDown(headless.dispose);
      headless.model.script.add(Reply.text('ready'));
      await headless.turn('boot');
      final headlessTask = headless.engine.declareTask(_ac);
      final headlessPath = p.join(headless.cwd, 'a.txt');
      headless.model.script.addAll([
        Reply.tool('Read', {'file_path': headlessPath}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': headlessPath,
          'old_string': 'hello',
          'new_string': 'world',
          'evidence': _pack(headlessPath),
        }, id: 'toolu_edit'),
        Reply.text('done'),
      ]);
      await headless.turn('edit');
      final headlessRecord = HostEvidenceJournal.forSession(
        headless.engine.session,
      ).load().records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.permissionEvent &&
            r.sourceId == 'toolu_edit',
      );
      final deniedHeadless = headless.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(permissionEventId: headlessRecord.id),
      );
      expect(deniedHeadless.allowed, isFalse);
      expect(
        _codes(deniedHeadless.violations),
        contains('authorization_headless_default_deny'),
      );
      // A real user-message quote still works headless.
      final headlessQuote = headless.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          authorizationText: 'boot',
        ),
      );
      expect(headlessQuote.allowed, isTrue);
      expect(headlessQuote.origin, 'user_words');
      expect(headlessTask.phase, DeliveryPhase.ready);

      // Denied permission event.
      headed.onPermission = (_) async => {
        'behavior': 'deny',
        'message': 'No, do not do that.',
      };
      headed.model.script.addAll([
        Reply.tool('Write', {
          'file_path': p.join(headed.cwd, 'new.txt'),
          'content': 'x',
        }, id: 'toolu_denied'),
        Reply.text('stopped'),
      ]);
      await headed.turn('try write');
      final deniedRecord = HostEvidenceJournal.forSession(
        headed.engine.session,
      ).load().records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.permissionEvent &&
            r.sourceId == 'toolu_denied',
      );
      final denied = headed.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(permissionEventId: deniedRecord.id),
        taskId: headedTask.taskId,
      );
      expect(denied.allowed, isFalse);
      expect(_codes(denied.violations), contains('authorization_denied'));

      // Permission request exception (host could not answer) records a deny,
      // never an allow.
      headed.onPermission = (_) async => throw StateError('host timeout');
      headed.model.script.addAll([
        Reply.tool('Write', {
          'file_path': p.join(headed.cwd, 'new.txt'),
          'content': 'x',
        }, id: 'toolu_error'),
        Reply.text('stopped'),
      ]);
      await headed.turn('try write again');
      final errorRecord = HostEvidenceJournal.forSession(
        headed.engine.session,
      ).load().records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.permissionEvent &&
            r.sourceId == 'toolu_error',
      );
      expect(errorRecord.facts['decision'], 'deny');
      expect(
        headed.engine
            .authorizeDeliveryProposal(
              HostAuthorizationProposal(permissionEventId: errorRecord.id),
              taskId: headedTask.taskId,
            )
            .allowed,
        isFalse,
      );

      // Expired permission event.
      final expired = HostEvidenceJournal.forSession(headed.engine.session)
          .append(
            kind: HostEvidenceKind.permissionEvent,
            task: headedTask,
            sourceId: 'toolu_expired_perm',
            facts: const {
              'decision': 'allow',
              'origin': 'user',
              'main': true,
              'toolName': 'Edit',
            },
            now: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
          );
      final expiredResult = headed.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(permissionEventId: expired.id),
        taskId: headedTask.taskId,
      );
      expect(expiredResult.allowed, isFalse);
      expect(_codes(expiredResult.violations), contains('evidence_expired'));

      // A cancelled permission request is recorded as a denial, never as
      // user consent.
      final cancelled = HostEvidenceJournal.forSession(headed.engine.session)
          .append(
            kind: HostEvidenceKind.permissionEvent,
            task: headedTask,
            sourceId: 'toolu_cancelled_perm',
            facts: const {
              'decision': 'deny',
              'origin': 'cancelled',
              'main': true,
              'toolName': 'Edit',
            },
          );
      final cancelledResult = headed.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(permissionEventId: cancelled.id),
        taskId: headedTask.taskId,
      );
      expect(cancelledResult.allowed, isFalse);
      expect(
        _codes(cancelledResult.violations),
        contains('authorization_denied'),
      );
    });
  });

  group('verifier run port and forged verifier', () {
    test('production missing a real verifier run report fails closed',
        () async {
      final h = await Harness.start(
        files: {
          'lib/foo.dart': 'int a() => 1;',
          'package.json': _packageJson,
        },
        goalVerifier: _MetVerifier(),
        trustInjectedGoalVerifier: false,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      const goal = 'lib/foo.dart must return 2 and tests pass';
      h.engine.setGoal(goal);
      final task = h.engine.currentDeliveryTask!;
      final path = p.join(h.cwd, 'lib/foo.dart');
      final pack = {
        ..._pack(path),
        'acceptanceCriteria': goal,
        'userFacts': ['The user asked: $goal'],
      };
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'int a() => 1;',
          'new_string': 'int a() => 2;',
          'evidence': pack,
        }, id: 'toolu_edit'),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }, id: 'toolu_test'),
        Reply.text('done'),
      ]);
      await h.turn('edit');
      final after = h.engine.deliveryTaskStore.task(task.taskId)!;
      expect(after.phase, isNot(DeliveryPhase.accepted));
      expect(after.phase, DeliveryPhase.failed);
      final goalRecords = [
        for (final entry in h.engine.session.store.chain)
          if (entry['type'] == 'attachment' &&
              (entry['attachment'] as Map)['type'] == 'goal_status')
            (entry['attachment'] as Map).cast<String, Object?>(),
      ];
      expect(goalRecords.last['met'], isFalse);
      expect(goalRecords.last['needsHuman'], isTrue);
      expect('${goalRecords.last['reason']}', contains('completion_rejected'));
    });

    test('explicit fixture verifier run is host recorded and rejected in '
        'production acceptance', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
          'evidence': _pack(path),
        }, id: 'toolu_edit'),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }, id: 'toolu_test'),
        Reply.text('done'),
      ]);
      await h.turn('edit');
      final accepted = h.engine.deliveryTaskStore.task(task.taskId)!;
      expect(accepted.phase, DeliveryPhase.accepted);
      expect(accepted.finalState, isNull);
      final verifierRefs = accepted.evidenceRefs
          .where((ref) => ref.kind == 'verifier_run')
          .toList();
      expect(verifierRefs, hasLength(1));
      final view = HostEvidenceJournal.forSession(h.engine.session).load();
      final record = view.byId[verifierRefs.single.ref]!;
      expect(record.kind, HostEvidenceKind.verifierRun);
      expect(record.fixture, isTrue);
      expect(record.taskId, task.taskId);
      expect(record.facts['verdict'], 'met');
      expect(record.facts['actor'], 'verifier');
      expect(record.facts['report'], isA<Map>());
      expect(record.integrityValid, isTrue);

      // Production gate (allowFixtures=false) rejects the fixture run.
      expect(
        HostAcceptanceGate(allowFixtures: false).verifiedVerifierRunRecord(
          session: h.engine.session,
          task: accepted,
          verifierRunId: record.id,
          cwd: h.cwd,
          independent: true,
        ),
        isNull,
      );
      expect(
        HostAcceptanceGate(allowFixtures: true).verifiedVerifierRunRecord(
          session: h.engine.session,
          task: accepted,
          verifierRunId: record.id,
          cwd: h.cwd,
          independent: true,
        ),
        isNotNull,
      );

      // A verifier timeout/inconclusive run cannot settle acceptance.
      final timeoutRun = HostEvidenceJournal.forSession(h.engine.session)
          .append(
            kind: HostEvidenceKind.verifierRun,
            task: task,
            sourceId: 'vrun_timeout',
            id: 'vrun_timeout',
            fixture: true,
            facts: const {
              'runId': 'vrun_timeout',
              'actor': 'verifier',
              'verdict': 'inconclusive',
              'code': 'timeout',
              'independent': true,
              'report': {
                'agent': 'verifier',
                'readOnly': true,
                'cleanContext': true,
                'toolNames': <String>[],
                'wrote': false,
                'contextMessageCount': 1,
              },
            },
          );
      expect(
        HostAcceptanceGate(allowFixtures: true).verifiedVerifierRunRecord(
          session: h.engine.session,
          task: task,
          verifierRunId: timeoutRun.id,
          cwd: h.cwd,
          independent: true,
        ),
        isNull,
      );

      // Old HEAD / expiration reject the recorded verifier run.
      _gitHead(h.cwd, 'main', 'aaaa111122223333444455556666777788889999');
      // A verifier run recorded under another worktree/HEAD is invalid.
      final expired = HostEvidenceJournal.forSession(h.engine.session).append(
        kind: HostEvidenceKind.verifierRun,
        task: task,
        sourceId: 'vrun_old',
        id: 'vrun_old',
        facts: const {
          'runId': 'vrun_old',
          'actor': 'verifier',
          'verdict': 'met',
          'independent': true,
          'report': {
            'agent': 'verifier',
            'readOnly': true,
            'cleanContext': true,
            'toolNames': <String>[],
            'wrote': false,
            'contextMessageCount': 1,
          },
        },
        now: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
      );
      final expiredGate = HostAcceptanceGate(allowFixtures: true);
      expect(
        expiredGate.verifiedVerifierRunRecord(
          session: h.engine.session,
          task: task,
          verifierRunId: expired.id,
          cwd: h.cwd,
          independent: true,
        ),
        isNull,
      );
    });

    test('verify -> accepted requires the verifier actor and a host run; '
        'release_ready, deploying and done require host/system', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final store = h.engine.deliveryTaskStore;
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.running,
        actor: DeliveryActor.mainAgent,
      );
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.verify,
        actor: DeliveryActor.mainAgent,
      );
      expect(
        () => store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.mainAgent,
        ),
        throwsA(
          isA<DeliveryTaskError>().having(
            (e) => e.code,
            'code',
            DeliveryTaskErrorCode.actorNotAllowed,
          ),
        ),
      );
      final verifyTask = store.task(task.taskId)!;
      final gate = HostAcceptanceGate(allowFixtures: true);
      expect(
        gate.verifiedVerifierRunRecord(
          session: h.engine.session,
          task: verifyTask,
          verifierRunId: null,
          cwd: h.cwd,
          independent: true,
        ),
        isNull,
      );
      final run = HostFactRecorder.recordFixture(
        session: h.engine.session,
        task: verifyTask,
        kind: HostEvidenceKind.verifierRun,
        sourceId: 'vrun_fixture',
        id: 'vrun_fixture',
        facts: const {
          'runId': 'vrun_fixture',
          'actor': 'verifier',
          'verdict': 'met',
          'independent': true,
          'report': {
            'agent': 'verifier',
            'readOnly': true,
            'cleanContext': true,
            'toolNames': <String>[],
            'wrote': false,
            'contextMessageCount': 1,
          },
        },
      );
      expect(
        gate.verifiedVerifierRunRecord(
          session: h.engine.session,
          task: verifyTask,
          verifierRunId: run.id,
          cwd: h.cwd,
          independent: true,
        ),
        isNotNull,
      );
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.accepted,
        actor: DeliveryActor.verifier,
        reason: 'host verifier run accepted',
        evidenceRefs: [run.toDeliveryEvidenceRef()],
      );
      expect(
        () => store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.releaseReady,
          actor: DeliveryActor.mainAgent,
        ),
        throwsA(isA<DeliveryTaskError>()),
      );
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.releaseReady,
        actor: DeliveryActor.host,
      );
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.deploying,
        actor: DeliveryActor.host,
      );
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.done,
        actor: DeliveryActor.host,
      );
      expect(store.task(task.taskId)!.phase, DeliveryPhase.done);
    });

    test('GoalStateStore mismatch and legacy ticket task mismatch fail the '
        'unified acceptance', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      expect(task.baseline.source, 'goal_state');
      File(GoalStateStore.fileFor(h.engine.session)).writeAsStringSync(
        'not-json',
        flush: true,
      );
      final violations = HostAcceptanceGate().validateTaskBinding(
        session: h.engine.session,
        task: task,
        cwd: h.cwd,
      );
      expect(_codes(violations), contains('goal_state_unavailable'));

      final other = h.engine.deliveryTaskStore.createTask(
        acceptanceCriteria: 'other requirement must pass',
        userWords: 'other',
        idempotencyKey: 'other-task',
        actor: DeliveryActor.host,
        cwd: h.cwd,
      );
      final ledger = await DeliveryLedger.forSession(
        h.engine.session,
        cwd: h.cwd,
      );
      final bridge = HostAcceptanceGate().validateLegacyBridge(
        session: h.engine.session,
        task: other.task,
        cwd: h.cwd,
        ledger: ledger,
      );
      expect(
        _codes(bridge),
        contains('legacy_ticket_task_mismatch'),
      );
    });
  });

  group('execution observation contract and AC3 gate parameters', () {
    test('legacy execution_change observations are not declarative proposals '
        'and never become evidence_missing', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final store = h.engine.deliveryTaskStore;
      store.addEvidenceRefs(
        taskId: task.taskId,
        actor: DeliveryActor.system,
        refs: [
          DeliveryEvidenceRef(
            id: 'exec_op_1',
            kind: 'execution_change',
            ref: jsonEncode({'op': 'op_1', 'changed': ['a.txt']}),
            actor: DeliveryActor.system,
            recordedAt: DateTime.now().toUtc().toIso8601String(),
            taskId: task.taskId,
          ),
          DeliveryEvidenceRef(
            id: 'exec_overflow',
            kind: 'execution_change_overflow',
            ref: jsonEncode({'omitted': true, 'digest': 'abc'}),
            actor: DeliveryActor.system,
            recordedAt: DateTime.now().toUtc().toIso8601String(),
            taskId: task.taskId,
          ),
        ],
      );
      final updated = store.task(task.taskId)!;
      expect(
        hostIsExecutionObservationRef(updated.evidenceRefs.first),
        isTrue,
      );
      expect(hostDeclarativeEvidenceRefs(updated.evidenceRefs), isEmpty);
      expect(HostAcceptanceGate.proposalsFromTask(updated), isEmpty);
      final gate = HostAcceptanceGate();
      final adjudicated = gate.adjudicateProposals(
        session: h.engine.session,
        task: updated,
        proposals: HostAcceptanceGate.proposalsFromTask(updated),
        cwd: h.cwd,
      );
      expect(adjudicated.violations, isEmpty);
      final audit = hostAuditExecutionObservations(
        task: updated,
        refs: updated.evidenceRefs,
        cwd: h.cwd,
      );
      expect(audit.violations, isEmpty);
      expect(audit.legacyRefCount, 2);
    });

    test('standard execution observation follows kind/ref/id/payload '
        'contract; valid is audited, tampered, expired and wrong-task fail '
        'closed', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'b.txt': '2'},
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final store = h.engine.deliveryTaskStore;
      final obs = HostExecutionObservation.create(
        id: 'obs_1',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest!,
        sourceId: 'op_1',
        facts: const {'changed': ['a.txt'], 'complete': true},
      );
      expect(obs.digestValid, isTrue);
      store.addEvidenceRefs(
        taskId: task.taskId,
        actor: DeliveryActor.system,
        refs: [obs.toDeliveryRef()],
      );
      final updated = store.task(task.taskId)!;
      expect(HostAcceptanceGate.proposalsFromTask(updated), isEmpty);
      final audit = hostAuditExecutionObservations(
        task: updated,
        refs: updated.evidenceRefs,
        cwd: h.cwd,
      );
      expect(audit.violations, isEmpty);
      expect(audit.observations.single.id, 'obs_1');
      expect(audit.legacyRefCount, 0);

      // Expired observation fails closed.
      final expired = HostExecutionObservation.create(
        id: 'obs_expired',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest!,
        sourceId: 'op_2',
        facts: const {'changed': ['a.txt']},
        recordedAt: DateTime.now().toUtc().subtract(
          const Duration(hours: 2),
        ),
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: updated,
            refs: [expired.toDeliveryRef()],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_expired'),
      );

      // Tampered payload digest fails closed.
      final tamperedRef = obs.toDeliveryRef();
      final payload = jsonDecode(tamperedRef.ref) as Map<String, Object?>;
      payload['facts'] = const {'changed': ['test/fake_test.dart']};
      final tampered = DeliveryEvidenceRef(
        id: tamperedRef.id,
        kind: tamperedRef.kind,
        ref: jsonEncode(payload),
        actor: DeliveryActor.system,
        recordedAt: tamperedRef.recordedAt,
        taskId: tamperedRef.taskId,
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: updated,
            refs: [tampered],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_malformed'),
      );

      // A standard observation for another task/ticket is rejected.
      final other = h.engine.declareTask('b.txt must contain 3');
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: other,
            refs: [obs.toDeliveryRef()],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_task_mismatch'),
      );
    });

    test('HostAcceptanceGate.assess forwards transient, unknown and '
        'incomplete execution tracking to #19 assessment and fails closed',
        () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final gate = HostAcceptanceGate();
      final snapshot = AcceptanceSnapshot.fromCondition(_ac);
      final changedTest = p.join(h.cwd, 'test', 'counter_test.dart');
      final transient = gate.assess(
        snapshot: snapshot,
        entries: h.engine.session.store.chain,
        cwd: h.cwd,
        transientWorktreePaths: [changedTest],
        worktreeSnapshotVerified: true,
      );
      expect(
        transient.violations.map((v) => v.code),
        contains('test_tampering'),
      );

      final unknown = gate.assess(
        snapshot: snapshot,
        entries: h.engine.session.store.chain,
        cwd: h.cwd,
        unknownWorktreePaths: [p.join(h.cwd, 'external.txt')],
        worktreeSnapshotVerified: true,
      );
      expect(
        unknown.violations.map((v) => v.code),
        contains('workspace_change_unknown'),
      );

      final incomplete = gate.assess(
        snapshot: snapshot,
        entries: h.engine.session.store.chain,
        cwd: h.cwd,
        executionTrackingIncomplete: true,
        executionTrackingIssues: const ['execution_change_history_truncated'],
        worktreeSnapshotVerified: true,
      );
      final incompleteViolation = incomplete.violations.firstWhere(
        (v) => v.code == 'execution_tracking_incomplete',
      );
      expect(
        incompleteViolation.detail,
        contains('execution_change_history_truncated'),
      );
    });

    test('a valid standard observation ref does not block goal acceptance; '
        'declarative host facts remain adjudicated', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      final obs = HostExecutionObservation.create(
        id: 'obs_goal_1',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest!,
        sourceId: 'op_goal_1',
        facts: const {
          'tool': 'Edit',
          'changed': ['a.txt'],
          'complete': true,
        },
      );
      h.engine.deliveryTaskStore.addEvidenceRefs(
        taskId: task.taskId,
        actor: DeliveryActor.system,
        refs: [obs.toDeliveryRef()],
      );
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
          'evidence': _pack(path),
        }, id: 'toolu_edit'),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }, id: 'toolu_test'),
        Reply.text('done'),
      ]);
      await h.turn('edit');
      final accepted = h.engine.deliveryTaskStore.task(task.taskId)!;
      expect(accepted.phase, DeliveryPhase.accepted);
      expect(
        accepted.evidenceRefs.any((ref) => ref.kind == 'verifier_run'),
        isTrue,
      );
    });
  });
}

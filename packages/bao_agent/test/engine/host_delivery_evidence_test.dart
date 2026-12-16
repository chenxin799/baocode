import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/acceptance_guard.dart';
import 'package:bao_agent/src/engine/delivery_ledger.dart';
import 'package:bao_agent/src/engine/goal_state_store.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/hooks/hooks.dart' show HookEvent, HookResult;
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

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

Future<HookResult> _checkGoal(AgentEngine engine) {
  final hook = engine.session.hooks.sessionHooks.firstWhere(
    (h) => h.source == 'sessionHook' && h.event == HookEvent.stop,
  );
  return hook.evaluate!(const {}, CancelToken());
}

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
  String id = 'toolu_bash',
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
        {'type': 'tool_result', 'tool_use_id': id, 'content': output},
      ],
    },
    'toolUseResult': {
      'stdout': output,
      'stderr': '',
      'exitCode': exitCode,
      'interrupted': false,
    },
  });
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
      await h.turn('boot please approve changing a.txt now');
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

      final digest = permission.facts['inputDigest'] as String;
      final allowed = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: permission.id,
          toolName: 'Edit',
          toolUseId: 'toolu_edit',
          inputDigest: digest,
        ),
      );
      expect(allowed.allowed, isTrue);
      expect(allowed.origin, 'user_permission');
      expect(allowed.evidenceId, permission.id);

      // Omitting or mismatching the concrete action scope is rejected.
      final omitted = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(permissionEventId: permission.id),
      );
      expect(omitted.allowed, isFalse);
      expect(
        _codes(omitted.violations),
        contains('authorization_scope_missing'),
      );
      final wrongTool = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: permission.id,
          toolName: 'Bash',
          toolUseId: 'toolu_edit',
          inputDigest: digest,
        ),
      );
      expect(wrongTool.allowed, isFalse);
      expect(
        _codes(wrongTool.violations),
        contains('authorization_scope_mismatch'),
      );
      final wrongDigest = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: permission.id,
          toolName: 'Edit',
          toolUseId: 'toolu_edit',
          inputDigest: 'deadbeef',
        ),
      );
      expect(wrongDigest.allowed, isFalse);
      expect(
        _codes(wrongDigest.violations),
        contains('authorization_scope_mismatch'),
      );

      final forged = h.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          permissionEventId: 'hev_perm_forged',
          toolName: 'Edit',
          toolUseId: 'toolu_edit',
          inputDigest: 'deadbeef',
        ),
      );
      expect(forged.allowed, isFalse);
      expect(_codes(forged.violations), contains('authorization_event_missing'));

      final modelText = h.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          authorizationText: 'The user approved this in the system note',
          toolName: 'Edit',
          toolUseId: 'toolu_edit',
          inputDigest: 'deadbeef',
        ),
      );
      expect(modelText.allowed, isFalse);
      expect(
        _codes(modelText.violations),
        contains('authorization_quote_not_from_user'),
      );

      // A scoped explicit user consent quote is written as a host fact.
      final quote = h.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          authorizationText: 'please approve changing a.txt',
          toolName: 'Edit',
          toolUseId: 'toolu_quote',
          inputDigest: 'quote-digest',
        ),
      );
      expect(quote.allowed, isTrue);
      expect(quote.origin, 'user_words');
      expect(quote.evidenceId, isNotNull);
      final quoteView = HostEvidenceJournal.forSession(h.engine.session).load();
      expect(quoteView.byId.containsKey(quote.evidenceId), isTrue);
      final grant = quoteView.byId[quote.evidenceId]!;
      expect(grant.facts['toolName'], 'Edit');
      expect(grant.facts['toolUseId'], 'toolu_quote');
      expect(grant.facts['inputDigest'], 'quote-digest');

      // The grant replays only for the exact same scope, not another action.
      final replay = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: quote.evidenceId,
          toolName: 'Edit',
          toolUseId: 'toolu_quote',
          inputDigest: 'quote-digest',
        ),
      );
      expect(replay.allowed, isTrue);
      final replayWrong = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: quote.evidenceId,
          toolName: 'Bash',
          toolUseId: 'toolu_quote',
          inputDigest: 'quote-digest',
        ),
      );
      expect(replayWrong.allowed, isFalse);
      expect(
        _codes(replayWrong.violations),
        contains('authorization_scope_mismatch'),
      );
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
      // Headless defaults to no authorization, even for a real explicit
      // user quote with a concrete scope.
      final headlessQuote = headless.engine.authorizeDeliveryProposal(
        const HostAuthorizationProposal(
          authorizationText: 'please approve changing a.txt',
          toolName: 'Edit',
          toolUseId: 'toolu_quote',
          inputDigest: 'quote-digest',
        ),
      );
      expect(headlessQuote.allowed, isFalse);
      expect(
        _codes(headlessQuote.violations),
        contains('authorization_headless_default_deny'),
      );
      expect(headlessQuote.evidenceId, isNull);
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
              'toolUseId': 'toolu_expired_scope',
              'inputDigest': 'expired-digest',
            },
            now: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
          );
      final expiredResult = headed.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: expired.id,
          toolName: 'Edit',
          toolUseId: 'toolu_expired_scope',
          inputDigest: 'expired-digest',
        ),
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
      expect(
        _codes(audit.violations),
        contains('execution_observation_legacy_unverified'),
      );
      expect(audit.legacyRefCount, 2);
      final malformedLegacy = DeliveryEvidenceRef(
        id: 'exec_bad',
        kind: 'execution_change',
        ref: 'not-json',
        actor: DeliveryActor.system,
        recordedAt: DateTime.now().toUtc().toIso8601String(),
        taskId: task.taskId,
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: updated,
            refs: [malformedLegacy],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_legacy_malformed'),
      );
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
        ttl: const Duration(minutes: 1),
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: updated,
            refs: [expired.toDeliveryRef()],
            cwd: h.cwd,
            checkExpiry: true,
          ).violations,
        ),
        contains('execution_observation_expired'),
      );
      // Historical observation age alone is not an acceptance veto.
      expect(
        hostAuditExecutionObservations(
          task: updated,
          refs: [expired.toDeliveryRef()],
          cwd: h.cwd,
        ).violations,
        isEmpty,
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

      // Payload kind must match the ref kind and be a standard kind.
      final wrongKindObs = HostExecutionObservation.create(
        id: 'obs_kind',
        kind: 'execution_change',
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest!,
        sourceId: 'op_kind',
        facts: const {'complete': true},
      );
      final wrongKindRef = DeliveryEvidenceRef(
        id: wrongKindObs.id,
        kind: hostExecutionObservationKind,
        ref: jsonEncode(wrongKindObs.toJson()),
        actor: DeliveryActor.system,
        recordedAt: DateTime.now().toUtc().toIso8601String(),
        taskId: task.taskId,
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: updated,
            refs: [wrongKindRef],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_malformed'),
      );

      // Large observation facts produce a compact ref under AC1's 800-char
      // limit; storage does not truncate it and the audit still passes.
      final bigObs = HostExecutionObservation.create(
        id: 'obs_big',
        kind: hostExecutionObservationKind,
        taskId: other.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: other.worktree.version,
        baselineDigest: other.baseline.manifestDigest!,
        sourceId: 'op_big',
        facts: {
          'tool': 'Bash',
          'complete': true,
          'changed': [
            for (var i = 0; i < 12; i++) 'packages/very/long/path/file_$i.dart',
          ],
        },
      );
      final bigRef = bigObs.toDeliveryRef();
      expect(bigRef.ref.length, lessThanOrEqualTo(800));
      store.addEvidenceRefs(
        taskId: other.taskId,
        actor: DeliveryActor.system,
        refs: [bigRef],
      );
      final storedBig = store.task(other.taskId)!.evidenceRefs.firstWhere(
        (ref) => ref.id == 'obs_big',
      );
      expect(storedBig.ref, bigRef.ref);
      expect(
        hostAuditExecutionObservations(
          task: store.task(other.taskId)!,
          refs: [storedBig],
          cwd: h.cwd,
        ).violations,
        isEmpty,
      );
    });

    test('nested worktree observation binds child path/version/baseline and '
        'parent task facts, and historical TTL does not veto', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final child = p.join(h.cwd, '.claude', 'worktrees', 'child-1');
      Directory(child).createSync(recursive: true);
      const childSha = 'cccc111122223333444455556666777788889999';
      _gitHead(child, 'child', childSha);
      final nested = HostExecutionObservation.create(
        id: 'obs_nested',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child),
        worktreeVersion: 'git:$childSha',
        baselineDigest: 'child-baseline-digest',
        sourceId: 'op_nested',
        facts: {
          'tool': 'Bash',
          'nestedWorktree': true,
          'parentWorktreeVersion': task.worktree.version,
          'parentBaselineDigest': task.baseline.manifestDigest!,
          'complete': true,
        },
        recordedAt: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
        ttl: const Duration(minutes: 1),
      );
      final ref = nested.toDeliveryRef();
      expect(ref.ref.length, lessThanOrEqualTo(800));
      final audit = hostAuditExecutionObservations(
        task: task,
        refs: [ref],
        cwd: h.cwd,
      );
      expect(audit.violations, isEmpty);
      expect(audit.observations.single.id, 'obs_nested');

      final badParent = HostExecutionObservation.create(
        id: 'obs_nested_bad',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child),
        worktreeVersion: 'git:$childSha',
        baselineDigest: 'child-baseline-digest',
        sourceId: 'op_nested_bad',
        facts: {
          'nestedWorktree': true,
          'parentWorktreeVersion': task.worktree.version,
          'parentBaselineDigest': 'wrong-parent-baseline',
          'complete': true,
        },
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: task,
            refs: [badParent.toDeliveryRef()],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_baseline_mismatch'),
      );
    });

    test('nested linked git worktree resolves the immutable commit SHA, not '
        'git:ref, without worktree-version false mismatch', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      _gitHead(
        h.cwd,
        'main',
        'aaaa111122223333444455556666777788889999',
      );
      final task = h.engine.declareTask(_ac);
      final child = Directory(
        p.join(h.cwd, '.claude', 'worktrees', 'child-1'),
      )..createSync(recursive: true);
      final childGitDir = Directory(
        p.join(h.cwd, '.git', 'worktrees', 'child-1'),
      )..createSync(recursive: true);
      File(p.join(childGitDir.path, 'commondir'))
          .writeAsStringSync('../..\n');
      File(p.join(childGitDir.path, 'HEAD'))
          .writeAsStringSync('ref: refs/heads/feature-1\n');
      final childSha = 'bbbb111122223333444455556666777788889999';
      final childRef = File(
        p.join(h.cwd, '.git', 'refs', 'heads', 'feature-1'),
      )..parent.createSync(recursive: true);
      childRef.writeAsStringSync('$childSha\n');
      File(p.join(child.path, '.git'))
          .writeAsStringSync('gitdir: ${childGitDir.path}\n');
      // Regression: the old resolver follows only the linked worktree's own
      // gitdir and yields git:ref:..., while immutable SHA is git:<sha>.
      expect(
        DeliveryWorktree.resolve(child.path).version,
        contains('ref:'),
      );
      expect(
        immutableWorktreeVersion(child.path),
        'git:$childSha',
      );
      final nested = HostExecutionObservation.create(
        id: 'obs_linked',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child.path),
        worktreeVersion: 'git:$childSha',
        baselineDigest: 'child-baseline-digest',
        sourceId: 'op_linked',
        facts: {
          'nestedWorktree': true,
          'parentWorktreeVersion': task.worktree.version,
          'parentBaselineDigest': task.baseline.manifestDigest!,
          'complete': true,
        },
      );
      final audit = hostAuditExecutionObservations(
        task: task,
        refs: [nested.toDeliveryRef()],
        cwd: h.cwd,
      );
      expect(audit.violations, isEmpty);

      final refVersion = HostExecutionObservation.create(
        id: 'obs_linked_ref',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child.path),
        worktreeVersion: 'git:ref:refs/heads/feature-1',
        baselineDigest: 'child-baseline-digest',
        sourceId: 'op_linked_ref',
        facts: {
          'nestedWorktree': true,
          'parentWorktreeVersion': task.worktree.version,
          'parentBaselineDigest': task.baseline.manifestDigest!,
          'complete': true,
        },
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: task,
            refs: [refVersion.toDeliveryRef()],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_worktree_version_mismatch'),
      );
    });

    test('legacy short-TTL observations never bypass worktree/version/'
        'baseline validation, while historical TTL alone does not veto',
        () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final old = DateTime.now().toUtc().subtract(const Duration(hours: 2));
      final badShort = HostExecutionObservation.create(
        id: 'obs_short_bad',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: 'git:wrong',
        baselineDigest: 'wrong-baseline',
        sourceId: 'op_short_bad',
        facts: const {'complete': true},
        recordedAt: old,
        ttl: const Duration(minutes: 30),
      );
      expect(hostObservationHasLegacyShortTtl(badShort), isTrue);
      final badAudit = hostAuditExecutionObservations(
        task: task,
        refs: [badShort.toDeliveryRef()],
        cwd: h.cwd,
      );
      expect(
        _codes(badAudit.violations),
        containsAll([
          'execution_observation_worktree_version_mismatch',
          'execution_observation_baseline_mismatch',
        ]),
      );

      final validShort = HostExecutionObservation.create(
        id: 'obs_short_valid',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest!,
        sourceId: 'op_short_valid',
        facts: const {'complete': true},
        recordedAt: old,
        ttl: const Duration(minutes: 30),
      );
      expect(hostObservationHasLegacyShortTtl(validShort), isTrue);
      expect(
        hostAuditExecutionObservations(
          task: task,
          refs: [validShort.toDeliveryRef()],
          cwd: h.cwd,
        ).violations,
        isEmpty,
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: task,
            refs: [validShort.toDeliveryRef()],
            cwd: h.cwd,
            checkExpiry: true,
          ).violations,
        ),
        contains('execution_observation_expired'),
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

  group('hardening regressions H1/H2/H4/H5/M2/M4', () {
    test('missing delivery sidecar refuses goal met', () async {
      final h = await Harness.start(
        files: {
          'lib/foo.dart': 'int a() => 1;',
          'package.json': _packageJson,
        },
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      const goal = 'lib/foo.dart must return 2 and tests pass';
      h.engine.setGoal(goal);
      final task = h.engine.currentDeliveryTask!;
      final sidecar = DeliveryTaskStore.fileForSession(h.engine.session);
      for (final file in [sidecar, '$sidecar.bak']) {
        if (File(file).existsSync()) File(file).deleteSync();
      }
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
      final last = _goalRecords(h).last;
      expect(last['met'], isNot(true));
      expect('${last['reason']}', contains('acceptance_task_missing'));
      expect(
        h.engine.deliveryTaskStore.task(task.taskId),
        isNull,
      );
    });

    test('degraded delivery sidecar refuses goal met and never leaves '
        'task accepted', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      final sidecar = DeliveryTaskStore.fileForSession(h.engine.session);
      final main = File(sidecar);
      main.writeAsStringSync(
        '${main.readAsStringSync()}{broken-json-line\n',
      );
      final view = h.engine.deliveryTaskStore.load();
      expect(view.degraded, isTrue);
      expect(view.activeTasks, isNotEmpty);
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
      final last = _goalRecords(h).last;
      expect(last['met'], isNot(true));
      final after = h.engine.deliveryTaskStore.task(task.taskId);
      expect(after?.phase, isNot(DeliveryPhase.accepted));
      expect(h.engine.deliveryTaskStore.load().degraded, isTrue);
    });

    test('declared-origin task is accepted through the same gate before '
        'goal met settles', () async {
      final h = await Harness.start(
        files: {
          'lib/foo.dart': 'int a() => 1;',
          'package.json': _packageJson,
        },
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      const goal = 'lib/foo.dart must return 2 and tests pass';
      final declared = h.engine.declareTask(goal);
      h.engine.setGoal(goal);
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
      final last = _goalRecords(h).last;
      expect(last['met'], isTrue, reason: '${last['reason']}');
      final after = h.engine.deliveryTaskStore.task(declared.taskId)!;
      expect(after.phase, DeliveryPhase.accepted);
    });

    test('a transition write failure converts met=true into an explicit '
        'failed goal with the delivery error', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final path = p.join(h.cwd, 'a.txt');
      _appendEdit(h, path, 'hello', 'world');
      _appendBash(h, 'npm test', 0, 'All tests passed');
      // Make the AC1 store lock fail only at the settlement transition.
      final lockPath =
          '${DeliveryTaskStore.fileForSession(h.engine.session)}.lock';
      final lockFile = File(lockPath);
      if (lockFile.existsSync()) lockFile.deleteSync();
      Directory(lockPath).createSync(recursive: true);
      await _checkGoal(h.engine);
      final last = _goalRecords(h).last;
      expect(last['met'], isFalse);
      expect(last['failed'], isTrue);
      expect(last['needsHuman'], isTrue);
      expect('${last['reason']}', contains('delivery_acceptance_failed'));
      expect(last['deliverySyncError'], isNotNull);
    });

    test('host facts journal rotates bounded segments past 512 records and '
        'still records verifier runs and key facts', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final journal = HostEvidenceJournal.forSession(h.engine.session);
      for (var i = 0; i < maxHostFactsPerSegment + 5; i++) {
        journal.append(
          kind: HostEvidenceKind.toolResult,
          task: task,
          sourceId: 'prefill-$i',
          facts: {'toolName': 'Bash', 'exitCode': 0, 'index': i},
        );
      }
      expect(File('${journal.file}.1').existsSync(), isTrue);
      final run = HostFactRecorder.recordVerifierRun(
        session: h.engine.session,
        cwd: h.cwd,
        runId: 'vrun_after_cap',
        task: task,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'ok'),
        report: const VerifierRunReport(
          agentName: 'verifier',
          readOnly: true,
          cleanContext: true,
          toolNames: [],
          wrote: false,
        ),
        independent: true,
        fixture: false,
        evidenceDigest: 'digest',
      );
      expect(run, isNotNull);
      final view = journal.load();
      expect(view.untrusted, isFalse, reason: view.issues.join('; '));
      expect(view.records.length, greaterThan(maxHostFactsPerSegment + 5));
      expect(view.byId.containsKey(run!.id), isTrue);
      expect(h.engine.session.hostEvidenceIssues, isEmpty);
    });

    test('production quick verifier records a non-independent run but cannot '
        'promote a delivery task to accepted', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello'},
        errands: (request) => Reply.text('{"verdict":"met","reason":"ok"}'),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal('fix the greeting');
      final task = h.engine.currentDeliveryTask!;
      h.model.script.add(Reply.text('done'));
      await h.turn('please fix it');
      final after = h.engine.deliveryTaskStore.task(task.taskId)!;
      final recs = HostEvidenceJournal.forSession(h.engine.session)
          .load()
          .records
          .where((r) => r.kind == HostEvidenceKind.verifierRun)
          .toList();
      expect(after.phase, isNot(DeliveryPhase.accepted));
      expect(after.phase, DeliveryPhase.failed);
      final last = _goalRecords(h).last;
      expect(last['met'], isFalse);
      expect(last['needsHuman'], isTrue);
      expect('${last['reason']}', contains('completion_rejected'));
      expect(recs, isNotEmpty);
      expect(recs.last.facts['report'], isNull);
      expect(recs.last.facts['independent'], isFalse);
    });

    test('generic quick goal without a concrete delivery signal creates no '
        'delivery task and settles consistently', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello'},
        errands: (request) => Reply.text('{"verdict":"met","reason":"ok"}'),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal('all tests pass');
      expect(h.engine.currentDeliveryTask, isNull);
      h.model.script.add(Reply.text('done'));
      await h.turn('finish');
      expect(h.engine.deliveryTaskStore.tasks, isEmpty);
      final last = _goalRecords(h).last;
      expect(last['met'], isTrue, reason: '${last['reason']}');
    });

    test('HostAcceptanceGate.evaluate defaults to fail closed for a task + '
        'met verdict without a host verifier run', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final store = h.engine.deliveryTaskStore;
      store.transition(
        taskId: task.taskId,
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
      );
      final gate = HostAcceptanceGate();
      final assessment = gate.assess(
        snapshot: AcceptanceSnapshot.fromCondition(_ac),
        entries: h.engine.session.store.chain,
        cwd: h.cwd,
      );
      final outcome = gate.evaluate(
        session: h.engine.session,
        cwd: h.cwd,
        assessment: assessment,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'ok'),
        task: store.task(task.taskId),
      );
      expect(outcome.settleMet, isFalse);
      expect(_codes(outcome.hostViolations), contains('verifier_run_missing'));
    });

    test('historical expired observation does not veto real acceptance; '
        'live risk remains gated', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      final oldObservation = HostExecutionObservation.create(
        id: 'obs_old',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest!,
        sourceId: 'op_old',
        facts: const {'changed': ['a.txt'], 'complete': true},
        recordedAt: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
        ttl: const Duration(minutes: 1),
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: task,
            refs: [oldObservation.toDeliveryRef()],
            cwd: h.cwd,
            checkExpiry: true,
          ).violations,
        ),
        contains('execution_observation_expired'),
      );
      h.engine.deliveryTaskStore.addEvidenceRefs(
        taskId: task.taskId,
        actor: DeliveryActor.system,
        refs: [oldObservation.toDeliveryRef()],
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
      expect(_goalRecords(h).last['met'], isTrue);
    });

    test('production host facts are attached to task evidence refs and '
        'adjudicated by the acceptance gate', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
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
      await h.turn('edit');
      final updated = h.engine.deliveryTaskStore.task(task.taskId)!;
      final kinds = updated.evidenceRefs.map((ref) => ref.kind).toSet();
      expect(
        kinds,
        containsAll(['tool_result', 'file_diff', 'permission_event']),
      );
      final gate = HostAcceptanceGate();
      final adjudicated = gate.adjudicateProposals(
        session: h.engine.session,
        task: updated,
        proposals: HostAcceptanceGate.proposalsFromTask(updated),
        cwd: h.cwd,
      );
      expect(adjudicated.violations, isEmpty);
      expect(adjudicated.accepted, isNotEmpty);
    });

    test('subagent permission event with full scope still cannot authorize '
        'the main task', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final record = HostFactRecorder.recordPermissionDecision(
        session: h.engine.session,
        cwd: h.cwd,
        toolName: 'Edit',
        toolUseId: 'toolu_sub_edit',
        input: {'file_path': p.join(h.cwd, 'a.txt')},
        decision: 'allow',
        origin: 'user',
        reasonType: 'user',
        isMain: false,
        agentId: 'sub-1',
      )!;
      final result = h.engine.authorizeDeliveryProposal(
        HostAuthorizationProposal(
          permissionEventId: record.id,
          toolName: 'Edit',
          toolUseId: 'toolu_sub_edit',
          inputDigest: record.facts['inputDigest'] as String,
        ),
        taskId: task.taskId,
      );
      expect(result.allowed, isFalse);
      expect(
        _codes(result.violations),
        contains('authorization_subagent_bypass'),
      );
    });

    test('#19 mechanical exemption is gated in production and writes a '
        'scoped user_words host fact', () async {
      final h = await Harness.start(
        files: {'a.txt': 'hello', 'package.json': _packageJson},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot please approve changing a.txt');
      h.engine.setGoal(_ac);
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}, id: 'toolu_read'),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
          'exemption': {
            'kind': 'userAuthorizedMechanical',
            'reason': 'rename variable throughout a.txt',
            'authorization': 'please approve changing a.txt',
          },
        }, id: 'toolu_edit_exempt'),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }, id: 'toolu_test'),
        Reply.text('done'),
      ]);
      await h.turn('apply the approved edit');
      final editResult = h.toolResults.firstWhere(
        (r) => r['tool_use_id'] == 'toolu_edit_exempt',
      );
      expect(
        editResult['is_error'],
        isNot(true),
        reason: '${editResult['content']}',
      );
      expect(File(path).readAsStringSync(), 'world');
      // Goal ended and task accepted via the unified port.
      final tasks = h.engine.deliveryTaskStore.tasks;
      final accepted = tasks.firstWhere((t) => t.origin == 'goal');
      expect(accepted.phase, DeliveryPhase.accepted);
      final view = HostEvidenceJournal.forSession(h.engine.session).load();
      final grant = view.records.firstWhere(
        (r) =>
            r.kind == HostEvidenceKind.permissionEvent &&
            r.sourceId.startsWith('quote:') &&
            r.facts['toolUseId'] == 'toolu_edit_exempt',
      );
      expect(grant.facts['origin'], 'user_words');
      expect(grant.facts['toolName'], 'Edit');
      expect(grant.facts['inputDigest'], isA<String>());
      expect(grant.fixture, isFalse);
    });
  });

  group('re-review R1/R2 and medium regressions', () {
    test('attached task host facts stay valid past 30min TTL and after '
        'journal rotation loss; unattached proposals still expire', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final record = HostFactRecorder.recordToolResult(
        session: h.engine.session,
        cwd: h.cwd,
        toolName: 'Bash',
        toolUseId: 'toolu_long',
        input: const {'command': 'true'},
        isError: false,
        result: const {'exitCode': 0},
        resultEntryUuid: 'entry-long',
        isMain: true,
      )!;
      final updated = h.engine.deliveryTaskStore.task(task.taskId)!;
      final proposals = HostAcceptanceGate.proposalsFromTask(updated);
      expect(proposals, hasLength(1));
      expect(proposals.single.attachedToTask, isTrue);
      final later = DateTime.now().toUtc().add(const Duration(minutes: 31));
      final gate = HostAcceptanceGate();
      final adjudicated = gate.adjudicateProposals(
        session: h.engine.session,
        task: updated,
        proposals: proposals,
        cwd: h.cwd,
        now: later,
      );
      expect(adjudicated.violations, isEmpty);
      expect(adjudicated.accepted.map((r) => r.id), [record.id]);

      // Unattached model/temporary proposal still obeys expiry.
      final unattached = gate.adjudicateProposals(
        session: h.engine.session,
        task: updated,
        proposals: [HostEvidenceProposal(id: record.id, kind: 'tool_result')],
        cwd: h.cwd,
        now: later,
      );
      expect(_codes(unattached.violations), contains('evidence_expired'));

      // Even after the journal file/segments are gone, the host-generated
      // attached ref keeps its task/worktree/baseline/digest binding and
      // does not turn into evidence_missing for a long task.
      final journalFile = HostEvidenceJournal.fileForSession(h.engine.session);
      for (final suffix in ['', '.1', '.2', '.keys.jsonl']) {
        final file = File('$journalFile$suffix');
        if (file.existsSync()) file.deleteSync();
      }
      final archived = gate.adjudicateProposals(
        session: h.engine.session,
        task: updated,
        proposals: HostAcceptanceGate.proposalsFromTask(updated),
        cwd: h.cwd,
        now: later,
      );
      expect(archived.violations, isEmpty);
      // A forged attached note with wrong binding fails closed.
      final forged = HostEvidenceProposal(
        id: 'hev_forged_attached',
        kind: 'tool_result',
        claim:
            'baseline=wrong worktree=${task.worktree.root}@${task.worktree.version} '
            'task=${task.taskId} digest=${'a' * 64} attached=true',
        attachedToTask: true,
        claimedDigest: 'a' * 64,
      );
      expect(
        _codes(
          gate.adjudicateProposals(
            session: h.engine.session,
            task: updated,
            proposals: [forged],
            cwd: h.cwd,
            now: later,
          ).violations,
        ),
        contains('evidence_binding_mismatch'),
      );
    });

    test('subagent completion under an active delivery task uses the parent '
        'task context without requiring a delivery verifier run', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final subReplies = <Reply>[
        Reply.text('looked around'),
      ];
      h.model.route = (request) {
        final first = jsonEncode((request.body['messages'] as List).first);
        if (!first.contains('SUB-ACTIVE:')) return null;
        return subReplies.isEmpty ? null : subReplies.removeAt(0);
      };
      h.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-ACTIVE: look',
          'subagent_type': 'general-purpose',
          'run_in_background': false,
        }, id: 'toolu_agent_active'),
        Reply.text('main done'),
      ]);
      await h.turn('dispatch');
      final result = h.toolResults.firstWhere(
        (r) => r['tool_use_id'] == 'toolu_agent_active',
      );
      expect(
        result['is_error'],
        isNot(true),
        reason: '${result['content']}',
      );
      final fields = result['tool_use_result'] as Map;
      expect(fields['status'], isNot('rejected'));
      expect(fields['completion_rejected'], isNot(true));
      expect(h.engine.deliveryTaskStore.task(task.taskId)!.phase,
          DeliveryPhase.ready);

      // Isolated worktree nested under the parent root binds the same parent
      // task context.
      final child = Directory(
        p.join(h.cwd, '.claude', 'worktrees', 'sub-1'),
      )..createSync(recursive: true);
      expect(
        HostFactRecorder.activeTaskForContext(
          h.engine.session,
          cwd: child.path,
        )?.taskId,
        task.taskId,
      );
      final gate = HostAcceptanceGate();
      final assessment = gate.assess(
        snapshot: AcceptanceSnapshot.fromCondition(_ac),
        entries: h.engine.session.store.chain,
        cwd: child.path,
      );
      final outcome = gate.evaluate(
        session: h.engine.session,
        cwd: child.path,
        assessment: assessment,
        verdict: const VerifierVerdict(VerdictKind.met, reason: 'subok'),
        task: h.engine.deliveryTaskStore.task(task.taskId),
        subagentReport: true,
      );
      expect(_codes(outcome.hostViolations), isEmpty);
      expect(outcome.decision.settleMet, isTrue);
    });

    test('user_words authorization grant expires on replay', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot please approve changing a.txt');
      final task = h.engine.declareTask(_ac);
      final t0 = DateTime.now().toUtc();
      const proposal = HostAuthorizationProposal(
        authorizationText: 'please approve changing a.txt',
        toolName: 'Edit',
        toolUseId: 'toolu_ttl',
        inputDigest: 'ttl-digest',
      );
      final first = h.engine.authorizeDeliveryProposal(
        proposal,
        taskId: task.taskId,
        now: t0,
      );
      expect(first.allowed, isTrue);
      final expired = h.engine.authorizeDeliveryProposal(
        proposal,
        taskId: task.taskId,
        now: t0.add(const Duration(minutes: 11)),
      );
      expect(expired.allowed, isFalse);
      expect(
        _codes(expired.violations),
        contains('authorization_grant_expired'),
      );
    });

    test('nested observation without parent binding fields fails closed; '
        'compaction keeps nested binding keys', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final child = p.join(h.cwd, '.claude', 'worktrees', 'child-np');
      Directory(child).createSync(recursive: true);
      const childSha = 'dddd111122223333444455556666777788889999';
      _gitHead(child, 'child', childSha);
      final missingParent = HostExecutionObservation.create(
        id: 'obs_no_parent',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child),
        worktreeVersion: 'git:$childSha',
        baselineDigest: 'fake-child-baseline',
        sourceId: 'op_no_parent',
        facts: const {'nestedWorktree': true, 'complete': true},
      );
      expect(
        _codes(
          hostAuditExecutionObservations(
            task: task,
            refs: [missingParent.toDeliveryRef()],
            cwd: h.cwd,
          ).violations,
        ),
        contains('execution_observation_parent_binding_missing'),
      );
      final bigNested = HostExecutionObservation.create(
        id: 'obs_nested_big',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child),
        worktreeVersion: 'git:$childSha',
        baselineDigest: 'child-baseline-digest',
        sourceId: 'op_nested_big',
        facts: {
          'nestedWorktree': true,
          'parentWorktreeVersion': task.worktree.version,
          'parentBaselineDigest': task.baseline.manifestDigest!,
          'complete': true,
          'changed': [
            for (var i = 0; i < 20; i++) 'packages/very/long/path/file_$i.dart',
          ],
          'notes': [
            for (var i = 0; i < 20; i++) 'some observation detail $i',
          ],
        },
      );
      final ref = bigNested.toDeliveryRef();
      expect(ref.ref.length, lessThanOrEqualTo(800));
      final payload = jsonDecode(ref.ref) as Map<String, Object?>;
      final facts = (payload['facts'] as Map).cast<String, Object?>();
      expect(facts['parentWorktreeVersion'], task.worktree.version);
      expect(facts['parentBaselineDigest'], task.baseline.manifestDigest);
      expect(
        hostAuditExecutionObservations(
          task: task,
          refs: [ref],
          cwd: h.cwd,
        ).violations,
        isEmpty,
      );
    });

    test('host evidence write issues are task-scoped and clearable', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final first = h.engine.declareTask(_ac);
      final gate = HostAcceptanceGate();
      final assessment = gate.assess(
        snapshot: AcceptanceSnapshot.fromCondition(_ac),
        entries: h.engine.session.store.chain,
        cwd: h.cwd,
      );
      h.engine.session.noteHostEvidenceIssue(
        'transient journal failure',
        taskId: first.taskId,
      );
      final firstOutcome = gate.evaluate(
        session: h.engine.session,
        cwd: h.cwd,
        assessment: assessment,
        verdict: const VerifierVerdict(
          VerdictKind.inconclusive,
          reason: 'probe',
        ),
        task: h.engine.deliveryTaskStore.task(first.taskId),
      );
      expect(
        _codes(firstOutcome.hostViolations),
        contains('host_evidence_write_failed'),
      );
      final second = h.engine.declareTask('b.txt must contain 3');
      final secondOutcome = gate.evaluate(
        session: h.engine.session,
        cwd: h.cwd,
        assessment: assessment,
        verdict: const VerifierVerdict(
          VerdictKind.inconclusive,
          reason: 'probe',
        ),
        task: h.engine.deliveryTaskStore.task(second.taskId),
      );
      expect(
        _codes(secondOutcome.hostViolations),
        isNot(contains('host_evidence_write_failed')),
      );
      h.engine.clearHostEvidenceIssues(taskId: first.taskId);
      expect(h.engine.session.hostEvidenceIssues, isEmpty);
    });

    test('nested observation remains valid for history audit after its '
        'child worktree is removed', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final child = p.join(h.cwd, '.claude', 'worktrees', 'child-gone');
      Directory(child).createSync(recursive: true);
      const childSha = 'eeee111122223333444455556666777788889999';
      _gitHead(child, 'child', childSha);
      final nested = HostExecutionObservation.create(
        id: 'obs_gone',
        kind: hostExecutionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(child),
        worktreeVersion: 'git:$childSha',
        baselineDigest: 'child-baseline-digest',
        sourceId: 'op_gone',
        facts: {
          'nestedWorktree': true,
          'parentWorktreeVersion': task.worktree.version,
          'parentBaselineDigest': task.baseline.manifestDigest!,
          'complete': true,
        },
      );
      final ref = nested.toDeliveryRef();
      Directory(child).deleteSync(recursive: true);
      final audit = hostAuditExecutionObservations(
        task: task,
        refs: [ref],
        cwd: h.cwd,
      );
      expect(audit.violations, isEmpty);
      expect(audit.observations.single.id, 'obs_gone');
    });

    test('session-level (taskId null) host evidence diagnostics are consumed '
        'by task acceptance and clearable', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac);
      final gate = HostAcceptanceGate();
      final assessment = gate.assess(
        snapshot: AcceptanceSnapshot.fromCondition(_ac),
        entries: h.engine.session.store.chain,
        cwd: h.cwd,
      );
      h.engine.session.noteHostEvidenceIssue('unattributed journal failure');
      final outcome = gate.evaluate(
        session: h.engine.session,
        cwd: h.cwd,
        assessment: assessment,
        verdict: const VerifierVerdict(
          VerdictKind.inconclusive,
          reason: 'probe',
        ),
        task: h.engine.deliveryTaskStore.task(task.taskId),
      );
      expect(
        _codes(outcome.hostViolations),
        contains('host_evidence_write_failed'),
      );
      h.engine.clearHostEvidenceIssues();
      final after = gate.evaluate(
        session: h.engine.session,
        cwd: h.cwd,
        assessment: assessment,
        verdict: const VerifierVerdict(
          VerdictKind.inconclusive,
          reason: 'probe',
        ),
        task: h.engine.deliveryTaskStore.task(task.taskId),
      );
      expect(
        _codes(after.hostViolations),
        isNot(contains('host_evidence_write_failed')),
      );
    });

    test('generic goal upgrades to a delivery task once code changes during '
        'the goal, keeping the goal-start baseline', () async {
      final h = await Harness.start(
        files: {
          'lib/foo.dart': 'int a() => 1;',
          'package.json': _packageJson,
        },
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal('all tests pass');
      expect(h.engine.currentDeliveryTask, isNull);
      final path = p.join(h.cwd, 'lib/foo.dart');
      File(path).writeAsStringSync('int a() => 2;');
      _appendEdit(h, path, 'int a() => 1;', 'int a() => 2;');
      _appendBash(h, 'npm test', 0, 'All tests passed');
      await _checkGoal(h.engine);
      final tasks = h.engine.deliveryTaskStore.tasks;
      expect(tasks, hasLength(1));
      final task = tasks.single;
      expect(task.origin, 'goal');
      expect(task.phase, DeliveryPhase.accepted);
      expect(task.baseline.manifestDigest, isNotNull);
      expect(task.baseline.files.keys, contains('lib/foo.dart'));
      expect(_goalRecords(h).last['met'], isTrue);
    });
  });
}

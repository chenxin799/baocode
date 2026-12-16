import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/acceptance_guard.dart';
import 'package:bao_agent/src/engine/execution_change_tracker.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/engine/risk_test_matrix.dart';
import 'package:bao_agent/src/engine/tasks.dart';
import 'package:bao_agent/src/permissions/shell_command.dart' show isReadOnlyCommand;
import 'package:bao_agent/src/hooks/hooks.dart' show HookEvent, HookResult;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

const _ac = 'Change files correctly and tests pass';

Future<Harness> _boot({Map<String, String> files = const {}}) async {
  final h = await Harness.start(files: files);
  h.model.script.add(Reply.text('ready'));
  await h.turn('boot');
  return h;
}

Future<void> _runBash(Harness h, String command, {String? id}) async {
  h.model.script.addAll([
    Reply.tool('Bash', {
      'command': command,
      'description': 'tracked test command',
    }, id: id),
    Reply.text('ok'),
  ]);
  await h.turn('run command');
}

ExecutionOperation _lastOp(Harness h) =>
    h.engine.session.changeTracker.operations.last;

List<DeliveryEvidenceRef> _execRefs(Harness h, String taskId) {
  final task = DeliveryTaskStore.forSession(h.engine.session).task(taskId);
  return [
    for (final ref in task?.evidenceRefs ?? const <DeliveryEvidenceRef>[])
      if (isExecutionObservationKind(ref.kind)) ref,
  ];
}

CompletionDecision _gateFor(
  Harness h, {
  List<String> changed = const [],
  List<String> transient = const [],
  List<String> unknown = const [],
  bool incomplete = false,
  List<String> issues = const [],
}) {
  final assessment = assessCompletion(
    snapshot: AcceptanceSnapshot.fromCondition(_ac),
    entries: h.engine.session.store.chain,
    cwd: h.cwd,
    worktreeChangedPaths: changed,
    transientWorktreePaths: transient,
    unknownWorktreePaths: unknown,
    executionTrackingIncomplete: incomplete,
    executionTrackingIssues: issues,
    worktreeSnapshotVerified: true,
  );
  return evaluateCompletionGate(
    assessment: assessment,
    verdict: const VerifierVerdict(VerdictKind.met, reason: 'met'),
    verifierIndependent: true,
    verifierRun: const VerifierRunReport(
      agentName: 'verifier',
      readOnly: true,
      cleanContext: true,
      toolNames: [],
      wrote: false,
    ),
  );
}

Future<HookResult> _checkGoal(AgentEngine engine) {
  final hook = engine.session.hooks.sessionHooks.firstWhere(
    (hook) => hook.source == 'sessionHook' && hook.event == HookEvent.stop,
  );
  return hook.evaluate!(const {}, CancelToken());
}

List<Map<String, Object?>> _goalRecords(Harness h) => [
  for (final entry in h.engine.session.store.chain)
    if (entry['type'] == 'attachment' &&
        (entry['attachment'] as Map)['type'] == 'goal_status')
      (entry['attachment'] as Map).cast<String, Object?>(),
];

class _QueueVerifier implements GoalVerifierPort {
  _QueueVerifier(this.verdicts);

  final List<VerifierVerdict> verdicts;
  int calls = 0;

  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async {
    calls++;
    if (verdicts.isEmpty) throw StateError('no more verdicts');
    return verdicts.removeAt(0);
  }
}

void main() {
  group('AC3 execution-level change attribution', () {
    test('mutating tool changes bind taskId/agent/worktree from real '
        'snapshots, not declarations, and emit AC1 evidence refs', () async {
      final h = await _boot(files: {'declared.txt': 'old\n'});
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;

      // A Bash command that declares a target string but writes another
      // real path: attribution must come from the filesystem diff.
      await _runBash(
        h,
        "printf new > real-output.txt",
        id: 'toolu_real',
      );
      var op = _lastOp(h);
      expect(op.taskId, task.taskId);
      expect(op.agentId, 'main');
      expect(op.worktreeRoot, p.normalize(h.cwd));
      expect(op.toolName, 'Bash');
      expect(op.status, ExecutionOperationStatus.completed);
      expect(op.complete, isTrue, reason: '${op.issues}');
      expect(op.changedPaths, contains(p.normalize(p.join(h.cwd, 'real-output.txt'))));
      expect(op.changedPaths, isNot(contains(p.normalize(p.join(h.cwd, 'declared.txt')))));
      expect(File(p.join(h.cwd, 'declared.txt')).readAsStringSync(), 'old\n');

      // A direct tracker operation whose Edit declaration names declared.txt
      // while the real write is elsewhere records the real side effect as
      // unknown/out-of-scope, not as a declared edit.
      final handle = await tracker.beginOperation(
        toolName: 'Edit',
        isReadOnly: false,
        input: {'file_path': p.join(h.cwd, 'declared.txt')},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_declared_only',
        cancel: CancelToken(),
      );
      expect(handle, isNotNull);
      handle!.markToolStarted();
      File(p.join(h.cwd, 'side-effect.txt')).writeAsStringSync('side\n');
      await handle.finish();
      op = _lastOp(h);
      expect(op.toolUseId, 'toolu_declared_only');
      expect(op.declaredPaths, contains(p.normalize(p.join(h.cwd, 'declared.txt'))));
      expect(op.unknownPaths, contains(p.normalize(p.join(h.cwd, 'side-effect.txt'))));
      expect(op.changedPaths, isNot(contains(p.normalize(p.join(h.cwd, 'side-effect.txt')))));
      expect(op.changedPaths, isNot(contains(p.normalize(p.join(h.cwd, 'declared.txt')))));
      expect(op.issues, contains('unexpected_change_outside_tool_scope'));

      final refs = _execRefs(h, task.taskId);
      expect(refs, isNotEmpty);
      for (final ref in refs) {
        expect(ref.taskId, task.taskId);
        expect(ref.actor, DeliveryActor.system);
        expect(ref.note, contains('not a declarative evidence claim'));
        expect(ref.note, contains('authorization'));
        expect(ref.kind, anyOf(
          executionObservationKind,
          executionObservationOverflowKind,
        ));
        final payload = jsonDecode(ref.ref) as Map<String, Object?>;
        expect(payload['id'], ref.id);
        expect(payload['taskId'], task.taskId);
        expect(payload['worktree'], p.normalize(h.cwd));
        final facts = payload['facts'] as Map;
        expect(facts['agentId'], 'main');
      }
      // Tracking records evidence references only; it never claims a
      // transition or an authorization on its own.
      final current = DeliveryTaskStore.forSession(h.engine.session).task(task.taskId)!;
      expect(current.phase, DeliveryPhase.ready);
      expect(
        current.evidenceRefs.any(
          (r) => r.kind == executionObservationKind,
        ),
        isTrue,
      );
    });

    test('covers tee, external script, subprocess, find-exec, untracked '
        'non-git files, delete and mode changes', () async {
      final h = await _boot(files: {
        'd.txt': 'delete me\n',
        'mode.txt': 'mode\n',
        'target.txt': 'find target\n',
        'untracked-old.txt': 'x\n',
      });
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final script = File(p.join(h.root, 'mutate.py'))
        ..writeAsStringSync(
          "from pathlib import Path\n"
          "Path(${jsonEncode(p.join(h.cwd, 'scripted.txt'))}).write_text('scripted')\n",
        );
      final subprocessScript = File(p.join(h.root, 'sub.py'))
        ..writeAsStringSync(
          "import subprocess\n"
          "subprocess.run(['sh','-c','echo sub > ${p.join(h.cwd, 'subprocess.txt')}'])\n",
        );

      await _runBash(h, "printf tee | tee untracked-new.txt", id: 'toolu_tee');
      expect(
        _lastOp(h).changedPaths,
        contains(p.normalize(p.join(h.cwd, 'untracked-new.txt'))),
      );

      await _runBash(h, 'python3 ${script.path}', id: 'toolu_script');
      expect(
        _lastOp(h).changedPaths,
        contains(p.normalize(p.join(h.cwd, 'scripted.txt'))),
      );

      await _runBash(h, 'python3 ${subprocessScript.path}', id: 'toolu_sub');
      expect(
        _lastOp(h).changedPaths,
        contains(p.normalize(p.join(h.cwd, 'subprocess.txt'))),
      );

      await _runBash(
        h,
        "find . -name target.txt -exec sh -c 'echo found >> \"\$1\"' _ {} \\;",
        id: 'toolu_find',
      );
      expect(
        _lastOp(h).changedPaths,
        contains(p.normalize(p.join(h.cwd, 'target.txt'))),
      );

      await _runBash(h, 'rm d.txt', id: 'toolu_delete');
      expect(
        _lastOp(h).changedPaths,
        contains(p.normalize(p.join(h.cwd, 'd.txt'))),
      );

      await _runBash(h, 'chmod 600 mode.txt', id: 'toolu_mode');
      expect(
        _lastOp(h).changedPaths,
        contains(p.normalize(p.join(h.cwd, 'mode.txt'))),
      );

      final report = h.engine.session.changeTracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.incomplete, isFalse, reason: '${report.issues}');
      expect(report.unknownPaths, isEmpty);
      expect(
        report.changedPaths,
        containsAll([
          p.normalize(p.join(h.cwd, 'untracked-new.txt')),
          p.normalize(p.join(h.cwd, 'scripted.txt')),
          p.normalize(p.join(h.cwd, 'subprocess.txt')),
          p.normalize(p.join(h.cwd, 'target.txt')),
          p.normalize(p.join(h.cwd, 'd.txt')),
          p.normalize(p.join(h.cwd, 'mode.txt')),
        ]),
      );
      expect(_execRefs(h, task.taskId).length, greaterThanOrEqualTo(6));
    });

    test('subagent tool changes are bound to the subagent agent id and the '
        'same taskId', () async {
      final h = await _boot(files: {'main-only.txt': 'm\n'});
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final subReplies = <Reply>[
        Reply.tool('Bash', {
          'command': 'printf sub > subagent-out.txt',
          'description': 'subagent write',
        }, id: 'toolu_sub_bash'),
        Reply.text('subagent done'),
      ];
      h.model.route = (request) {
        final first = jsonEncode((request.body['messages'] as List).first);
        if (!first.contains('SUB-AC3:')) return null;
        return subReplies.isEmpty ? null : subReplies.removeAt(0);
      };
      h.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-AC3: write subagent-out.txt',
          'subagent_type': 'general-purpose',
          'run_in_background': false,
        }, id: 'toolu_agent_ac3'),
        Reply.text('main done'),
      ]);
      await h.turn('dispatch');
      final ops = h.engine.session.changeTracker.operations
          .where((o) => o.taskId == task.taskId && o.toolUseId == 'toolu_sub_bash')
          .toList();
      expect(ops, hasLength(1));
      final op = ops.single;
      expect(op.agentId, isNot('main'));
      expect(op.agentType, isNotEmpty);
      expect(op.changedPaths, contains(p.normalize(p.join(h.cwd, 'subagent-out.txt'))));
      final report = h.engine.session.changeTracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
        agentId: op.agentId,
      );
      expect(report.changedPaths, contains(p.normalize(p.join(h.cwd, 'subagent-out.txt'))));
      expect(report.changedPaths, isNot(contains(p.normalize(p.join(h.cwd, 'main-only.txt')))));
    });

    test('background task settles explicitly and is pending/incomplete '
        'until then', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'sleep 0.4; printf bg > bg.txt',
          'description': 'background write',
          'run_in_background': true,
        }, id: 'toolu_bg_ac3'),
        Reply.text('started'),
      ]);
      await h.turn('start background');
      final tracker = h.engine.session.changeTracker;
      final shellTask = h.engine.session.tasks.tasks.values
          .where((t) => t.isShell && t.status == TaskStatus.running)
          .last;
      var op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_bg_ac3')
          .single;
      expect(op.status, ExecutionOperationStatus.pending);
      expect(op.backgroundTaskId, shellTask.id);
      var report = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.incomplete, isTrue);
      expect(report.pendingCount, 1);

      await shellTask.done.timeout(const Duration(seconds: 5));
      await tracker.flush();
      op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_bg_ac3')
          .single;
      expect(op.status, ExecutionOperationStatus.completed);
      expect(op.complete, isTrue, reason: '${op.issues}');
      expect(op.changedPaths, contains(p.normalize(p.join(h.cwd, 'bg.txt'))));
      report = tracker.reportFor(taskId: task.taskId, worktreeRoot: h.cwd);
      expect(report.incomplete, isFalse, reason: '${report.issues}');
      expect(report.changedPaths, contains(p.normalize(p.join(h.cwd, 'bg.txt'))));
    });

    test('background task stop/cancel settles as cancelled with explicit '
        'status', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'sleep 10; printf late > late.txt',
          'description': 'long background',
          'run_in_background': true,
        }, id: 'toolu_bg_cancel'),
        Reply.text('started'),
      ]);
      await h.turn('start background');
      final tracker = h.engine.session.changeTracker;
      final shellTask = h.engine.session.tasks.tasks.values
          .where((t) => t.isShell && t.status == TaskStatus.running)
          .last;
      await h.engine.session.tasks.stop(shellTask.id);
      await tracker.flush();
      final op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_bg_cancel')
          .single;
      expect(op.status, ExecutionOperationStatus.cancelled);
      expect(op.backgroundTaskId, shellTask.id);
      expect(op.endedAt, isNotNull);
      expect(File(p.join(h.cwd, 'late.txt')).existsSync(), isFalse);
    });

    test('foreground cancellation settles the operation explicitly', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      h.model.script.add(Reply.tool('Bash', {
        'command': 'sleep 10; printf late > cancelled.txt',
        'description': 'slow foreground',
      }, id: 'toolu_slow'));
      final idle = h.nextIdle();
      h.send('run slow');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await h.request('interrupt');
      await idle.timeout(const Duration(seconds: 10));
      await tracker.flush();
      final op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_slow')
          .single;
      expect(op.settled, isTrue);
      expect(op.status, ExecutionOperationStatus.cancelled);
      expect(op.endedAt, isNotNull);
      expect(File(p.join(h.cwd, 'cancelled.txt')).existsSync(), isFalse);
    });

    test('crash recovery marks a pending operation interrupted/incomplete', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'sleep 10; printf crash > crash.txt',
          'description': 'crash pending',
          'run_in_background': true,
        }, id: 'toolu_crash_pending'),
        Reply.text('started'),
      ]);
      await h.turn('start pending');
      final pending = tracker.operations
          .where((o) => o.toolUseId == 'toolu_crash_pending')
          .single;
      expect(pending.status, ExecutionOperationStatus.pending);
      // A fresh tracker loads the bounded sidecar as a restarted process
      // would; the pending operation is explicitly settled as interrupted.
      final restarted = ExecutionChangeTracker(h.engine.session);
      final recovered = restarted.operations
          .where((o) => o.id == pending.id)
          .single;
      expect(recovered.status, ExecutionOperationStatus.interrupted);
      expect(recovered.complete, isFalse);
      expect(
        recovered.issues,
        contains('process_restart_before_settlement'),
      );
      final report = restarted.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.incomplete, isTrue);
      expect(
        report.issues.any((i) => i.contains('process_restart_before_settlement')),
        isTrue,
      );
      final decision = _gateFor(
        h,
        incomplete: report.incomplete,
        issues: report.issues,
      );
      expect(decision.settleMet, isFalse);
      expect(
        decision.violations.map((v) => v.code),
        contains('execution_tracking_incomplete'),
      );
      final shellTask = h.engine.session.tasks.tasks.values
          .where((t) => t.isShell && t.status == TaskStatus.running)
          .last;
      await h.engine.session.tasks.stop(shellTask.id);
    });

    test('mid-command modify then restore is recorded as transient (watcher) '
        'and fails closed via acceptance_guard', () async {
      final h = await _boot(files: {
        'test/counter_test.dart': 'void main() {}\n',
      });
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      await _runBash(
        h,
        "printf tamper > test/counter_test.dart; "
        "printf 'void main() {}\\n' > test/counter_test.dart",
        id: 'toolu_transient',
      );
      final op = _lastOp(h);
      final testPath = p.normalize(p.join(h.cwd, 'test', 'counter_test.dart'));
      expect(File(testPath).readAsStringSync(), 'void main() {}\n');
      expect(op.changedPaths, isEmpty);
      expect(op.transientPaths, contains(testPath));
      final decision = _gateFor(
        h,
        transient: op.transientPaths,
        changed: op.changedPaths,
        unknown: op.unknownPaths,
        incomplete: !op.complete,
        issues: op.issues,
      );
      expect(decision.settleMet, isFalse);
      expect(
        decision.violations.map((v) => v.code),
        contains('test_tampering'),
      );
    });

    test('concurrent operations and out-of-operation external writes are '
        'marked unknown, never attributed to the current task', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;

      Future<ExecutionOperationHandle> begin(String id, String tool) =>
          tracker.beginOperation(
            toolName: tool,
            isReadOnly: false,
            input: {'command': 'true'},
            cwd: h.cwd,
            agentId: 'main',
            agentType: null,
            parentToolUseId: null,
            toolUseId: id,
            cancel: CancelToken(),
          ).then((value) => value!);

      final first = await begin('toolu_c1', 'Bash');
      final second = await begin('toolu_c2', 'Bash');
      final concurrentPath = p.normalize(p.join(h.cwd, 'concurrent.txt'));
      File(concurrentPath).writeAsStringSync('concurrent\n');
      await first.finish();
      await second.finish();

      final c1 = tracker.operations.where((o) => o.toolUseId == 'toolu_c1').single;
      final c2 = tracker.operations.where((o) => o.toolUseId == 'toolu_c2').single;
      for (final op in [c1, c2]) {
        expect(op.unknownPaths, contains(concurrentPath));
        expect(op.changedPaths, isNot(contains(concurrentPath)));
        expect(op.complete, isFalse);
        expect(op.issues, contains('concurrent_operation_overlap'));
      }
      var report = tracker.reportFor(taskId: task.taskId, worktreeRoot: h.cwd);
      expect(report.unknownPaths, contains(concurrentPath));
      expect(report.incomplete, isTrue);
      expect(
        _gateFor(h, unknown: report.unknownPaths).violations.map((v) => v.code),
        contains('workspace_change_unknown'),
      );

      // A write between two non-overlapping operations is drift, not the
      // next operation's attributed change.
      final before = await begin('toolu_d1', 'Bash');
      await before.finish();
      final external = p.normalize(p.join(h.cwd, 'external.txt'));
      File(external).writeAsStringSync('outside\n');
      final next = await begin('toolu_d2', 'Bash');
      await next.finish();
      final d2 = tracker.operations.where((o) => o.toolUseId == 'toolu_d2').single;
      expect(d2.unknownPaths, contains(external));
      expect(d2.changedPaths, isNot(contains(external)));
      expect(d2.issues, contains('change_outside_operation'));
      report = tracker.reportFor(taskId: task.taskId, worktreeRoot: h.cwd);
      expect(report.unknownPaths, contains(external));
    });

    test('snapshot/watcher bounds, missing root, permission faults and '
        'overlimit fail closed', () async {
      final h = await _boot(files: {
        for (var i = 0; i < 6; i++) 'f$i.txt': 'v$i\n',
      });
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');

      // Missing root snapshot.
      final missing = p.join(
        Directory.systemTemp.path,
        'ac3_missing_${pid}_${DateTime.now().microsecondsSinceEpoch}',
      );
      final missingSnap = await snapshotWorktreeFilesAsync(missing);
      expect(missingSnap.complete, isFalse);
      expect(missingSnap.issues, contains('root_missing'));

      // Enumeration and read failures (root account bypasses permissions, so
      // the production fault seam simulates the permission error).
      final listFail = await snapshotWorktreeFilesAsync(
        h.cwd,
        injectFault: (operation, path) {
          if (operation == 'list') {
            throw const FileSystemException('permission denied');
          }
        },
      );
      expect(listFail.complete, isFalse);
      expect(listFail.issues.any((i) => i.startsWith('list_failed:')), isTrue);
      final readFail = await snapshotWorktreeFilesAsync(
        h.cwd,
        injectFault: (operation, path) {
          if (operation == 'read') {
            throw const FileSystemException('permission denied');
          }
        },
      );
      expect(readFail.complete, isFalse);
      expect(
        readFail.issues.any((i) => i.startsWith('stat_or_read_failed:')),
        isTrue,
      );

      // Bounded file count limit.
      final limited = await snapshotWorktreeFilesAsync(h.cwd, maxFiles: 2);
      expect(limited.complete, isFalse);
      expect(limited.truncated, isTrue);
      expect(limited.issues, contains('file_limit_exceeded'));

      // Cancellation is observed and throws Cancelled.
      final cancel = CancelToken()..cancel('test cancel');
      await expectLater(
        snapshotWorktreeFilesAsync(h.cwd, cancel: cancel),
        throwsA(isA<Cancelled>()),
      );

      // A tracker configured with a tight budget records an incomplete op
      // and the gate rejects settlement.
      final tight = ExecutionChangeTracker(
        h.engine.session,
        snapshotMaxFiles: 2,
        emitEvidenceRefs: false,
        onSnapshot: (phase, root) {},
      );
      final handle = await tight.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_tight',
        cancel: CancelToken(),
      );
      expect(handle, isNotNull);
      File(p.join(h.cwd, 'tight.txt')).writeAsStringSync('t\n');
      await handle!.finish();
      final tightReport = tight.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(tightReport.incomplete, isTrue);
      expect(
        tightReport.issues.any((i) => i.contains('file_limit_exceeded')),
        isTrue,
      );
      final decision = _gateFor(
        h,
        incomplete: tightReport.incomplete,
        issues: tightReport.issues,
      );
      expect(decision.settleMet, isFalse);
      expect(
        decision.violations.map((v) => v.code),
        contains('execution_tracking_incomplete'),
      );

      // A tracker with an injected list failure is incomplete too.
      final faulty = ExecutionChangeTracker(
        h.engine.session,
        emitEvidenceRefs: false,
        injectSnapshotFault: (operation, path) {
          if (operation == 'list') {
            throw const FileSystemException('permission denied');
          }
        },
      );
      final faultyHandle = await faulty.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_faulty',
        cancel: CancelToken(),
      );
      expect(faultyHandle, isNotNull);
      await faultyHandle!.finish();
      final faultyOp = faulty.operations
          .where((o) => o.toolUseId == 'toolu_faulty')
          .single;
      expect(faultyOp.complete, isFalse);
      expect(
        faultyOp.issues.any((i) => i.contains('list_failed:')),
        isTrue,
      );
    });

    test('symlinks are tracked without following or escaping the worktree', () async {
      final root = Directory.systemTemp.createTempSync('ac3_symlink_');
      addTearDown(() => root.deleteSync(recursive: true));
      final project = Directory(p.join(root.path, 'project'))..createSync();
      final outside = Directory(p.join(root.path, 'outside'))..createSync();
      final outsideFile = File(p.join(outside.path, 'secret.txt'))
        ..writeAsStringSync('one');
      File(p.join(project.path, 'inside.txt')).writeAsStringSync('inside');
      final link = Link(p.join(project.path, 'link_out.txt'))
        ..createSync(outsideFile.path);
      Link(p.join(project.path, 'link_dir')).createSync(outside.path);
      final first = await snapshotWorktreeFilesAsync(project.path);
      expect(first.complete, isTrue, reason: '${first.issues}');
      expect(first.files.keys, contains('link_out.txt'));
      expect(first.files.keys, contains('link_dir'));
      expect(first.files.keys.any((k) => k.contains('secret.txt')), isFalse);
      expect(first.files['link_out.txt'], startsWith('link:'));

      // Changing the outside target is not followed or hashed.
      outsideFile.writeAsStringSync('two');
      final second = await snapshotWorktreeFilesAsync(project.path);
      expect(second.files['link_out.txt'], first.files['link_out.txt']);

      // Changing the link itself is a real detected change.
      link.deleteSync();
      link.createSync(p.join(outside.path, 'other.txt'));
      final third = await snapshotWorktreeFilesAsync(project.path);
      expect(
        changedWorktreePaths(project.path, second, third),
        contains(p.normalize(link.path)),
      );

      // A link read failure leaves the snapshot incomplete.
      final linkFault = await snapshotWorktreeFilesAsync(
        project.path,
        injectFault: (operation, path) {
          if (operation == 'link') {
            throw const FileSystemException('cannot read link');
          }
        },
      );
      expect(linkFault.complete, isFalse);
      expect(linkFault.issues.any((i) => i.startsWith('link_read_failed:')), isTrue);
    });

    test('ordinary tasks and read-only calls take zero snapshots/reads; '
        'active mutating calls are bounded and measured', () async {
      final h = await Harness.start(files: {
        for (var i = 0; i < 250; i++) 'src/file_$i.txt': 'content $i\n',
      });
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');

      // Ordinary task (no active AC1 delivery task): zero snapshots even
      // for a mutating command; no execution-changes sidecar is created.
      var snapshots = 0;
      final ordinary = ExecutionChangeTracker(
        h.engine.session,
        onSnapshot: (phase, root) => snapshots++,
      );
      final ordinaryHandle = await ordinary.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'echo x > ordinary.txt'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_ordinary',
        cancel: CancelToken(),
      );
      expect(ordinaryHandle, isNull);
      expect(snapshots, 0);
      final ordinaryWatch = Stopwatch()..start();
      await _runBash(h, 'printf x > ordinary-turn.txt', id: 'toolu_ordinary2');
      ordinaryWatch.stop();
      expect(h.engine.session.changeTracker.operationCount, 0);
      expect(File(h.engine.session.changeTracker.file).existsSync(), isFalse);

      // With an active task, read-only tools/calls take zero snapshots.
      final task = h.engine.declareTask(_ac, source: 'host');
      final readOnlyTracker = ExecutionChangeTracker(
        h.engine.session,
        onSnapshot: (phase, root) => snapshots++,
      );
      final readOnlyHandle = await readOnlyTracker.beginOperation(
        toolName: 'Read',
        isReadOnly: true,
        input: {'file_path': p.join(h.cwd, 'src/file_0.txt')},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_readonly',
        cancel: CancelToken(),
      );
      expect(readOnlyHandle, isNull);
      expect(snapshots, 0);
      await _runBash(h, 'cat src/file_0.txt', id: 'toolu_cat');
      expect(
        h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == 'toolu_cat'),
        isEmpty,
      );

      // One active mutating operation is measured: bounded scans, async,
      // cancellable, with an actual measured cost.
      final stopwatch = Stopwatch()..start();
      await _runBash(h, 'printf y > tracked.txt', id: 'toolu_measured');
      stopwatch.stop();
      final op = h.engine.session.changeTracker.operations
          .where((o) => o.toolUseId == 'toolu_measured')
          .single;
      expect(op.complete, isTrue, reason: '${op.issues}');
      expect(op.changedPaths, contains(p.normalize(p.join(h.cwd, 'tracked.txt'))));
      expect(stopwatch.elapsedMilliseconds, lessThan(10000));
      final scanWatch = Stopwatch()..start();
      final snap = await snapshotWorktreeFilesAsync(h.cwd);
      scanWatch.stop();
      expect(snap.complete, isTrue);
      expect(snap.files.length, greaterThanOrEqualTo(250));
      // ignore: avoid_print
      print(
        'AC3_BENCH files=${snap.files.length} '
        'snapshotMs=${scanWatch.elapsedMilliseconds} '
        'ordinaryBashTurnMs=${ordinaryWatch.elapsedMilliseconds} '
        'trackedBashTurnMs=${stopwatch.elapsedMilliseconds}',
      );
      expect(_execRefs(h, task.taskId), isNotEmpty);
    });

    test('retries link to earlier operations without erasing history, and a '
        'corrupt sidecar fails closed', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;

      Future<ExecutionOperationHandle> begin() => tracker
          .beginOperation(
            toolName: 'Bash',
            isReadOnly: false,
            input: {'command': 'true'},
            cwd: h.cwd,
            agentId: 'main',
            agentType: null,
            parentToolUseId: null,
            toolUseId: 'toolu_retry',
            cancel: CancelToken(),
          )
          .then((value) => value!);
      final firstAttempt = await begin();
      await firstAttempt.finish(cancelled: true);
      File(p.join(h.cwd, 'retry.txt')).writeAsStringSync('r\n');
      final secondAttempt = await begin();
      await secondAttempt.finish();
      final attempts = tracker.operations
          .where((o) => o.toolUseId == 'toolu_retry')
          .toList();
      expect(attempts, hasLength(2));
      expect(attempts.last.retryOf, attempts.first.id);
      expect(attempts.first.status, ExecutionOperationStatus.cancelled);
      expect(attempts.last.status, ExecutionOperationStatus.completed);
      expect(
        attempts.last.unknownPaths,
        contains(p.normalize(p.join(h.cwd, 'retry.txt'))),
        reason: 'write between attempts is drift unknown, not attributed',
      );

      // A corrupt sidecar is degraded and fails closed on the gate.
      File(tracker.file).writeAsStringSync('{not json');
      final corrupt = ExecutionChangeTracker(h.engine.session);
      expect(corrupt.degraded, isTrue);
      final report = corrupt.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.incomplete, isTrue);
      expect(report.issues, contains('execution_changes_corrupt'));
      expect(
        _gateFor(h, incomplete: report.incomplete, issues: report.issues)
            .violations
            .map((v) => v.code),
        contains('execution_tracking_incomplete'),
      );
    });

    test('goal completion consumes the execution report and rejects '
        'unattributed concurrent changes', () async {
      final verifier = _QueueVerifier([
        const VerifierVerdict(VerdictKind.met, reason: 'checked files'),
      ]);
      final h = await Harness.start(
        files: {
          'package.json':
              '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}',
          'lib/foo.dart': 'a',
        },
        goalVerifier: verifier,
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      const goal = 'Fix greeting so it returns the value 2 and tests pass';
      h.engine.setGoal(goal);
      final task = h.engine.deliveryTaskStore.activeTask;
      expect(task, isNotNull);
      final tracker = h.engine.session.changeTracker;
      final a = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_goal_a',
        cancel: CancelToken(),
      );
      final b = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_goal_b',
        cancel: CancelToken(),
      );
      final concurrent = p.normalize(p.join(h.cwd, 'concurrent-goal.txt'));
      File(concurrent).writeAsStringSync('c');
      await a!.finish();
      await b!.finish();
      final report = tracker.reportFor(
        taskId: task!.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.unknownPaths, contains(concurrent));
      expect(report.incomplete, isTrue);
      // The tracker itself creates no authorization and no transition; it
      // only appends AC1 evidence references.
      final stored = h.engine.deliveryTaskStore.task(task.taskId)!;
      expect(stored.phase, DeliveryPhase.ready);
      expect(
        stored.evidenceRefs.any((r) => r.kind == executionObservationKind),
        isTrue,
      );
      final result = await _checkGoal(h.engine);
      expect(result.blocked, isFalse);
      final last = _goalRecords(h).last;
      expect(last['met'], false);
      expect(last['needsHuman'], true);
      expect('${last['reason']}', contains('workspace_change_unknown'));
      expect(verifier.calls, greaterThanOrEqualTo(1));
    });

    test('H1 awk is not read-only: tracked, transient test tamper recorded, '
        'and both AC3 and #19 gates reject', () async {
      final h = await _boot(files: {
        'test/expected.txt': 'orig\n',
      });
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final testFile = p.normalize(p.join(h.cwd, 'test', 'expected.txt'));
      const command =
          "awk 'BEGIN{system(\"cd test; echo tamper > expected.txt; echo orig > expected.txt\")}'";
      expect(isReadOnlyCommand(command), isFalse);
      await _runBash(h, command, id: 'toolu_awk');
      final op = h.engine.session.changeTracker.operations
          .where((o) => o.toolUseId == 'toolu_awk')
          .single;
      expect(op.taskId, task.taskId);
      expect(op.toolStarted, isTrue);
      expect(op.transientPaths, contains(testFile));
      expect(op.changedPaths, isEmpty);
      final mutations = extractBashWorkspaceMutations(
        h.engine.session.store.chain,
        cwd: h.cwd,
      );
      expect(mutations.any((m) => m.opaque), isTrue);
      expect(File(testFile).readAsStringSync(), 'orig\n');
      final decision = _gateFor(
        h,
        changed: op.changedPaths,
        transient: op.transientPaths,
        unknown: op.unknownPaths,
        incomplete: !op.complete,
        issues: op.issues,
      );
      expect(decision.settleMet, isFalse);
      expect(
        decision.violations.map((v) => v.code),
        containsAll(['test_tampering', 'workspace_mutation_unverified']),
      );
      expect(_execRefs(h, task.taskId), isNotEmpty);
    });

    test('H2 rolling summaries do not poison long tasks or new tasks; an '
        'explicit recovery path clears only that task', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = ExecutionChangeTracker(
        h.engine.session,
        watchDrain: Duration.zero,
        emitEvidenceRefs: false,
      );
      for (var i = 0; i < 121; i++) {
        final handle = await tracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': 'true'},
          cwd: h.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_h$i',
          cancel: CancelToken(),
        );
        await handle!.finish();
      }
      final report = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(tracker.operationCount, lessThanOrEqualTo(maxExecutionChangeOperations));
      expect(tracker.summaryCount, greaterThanOrEqualTo(1));
      expect(report.summarizedOperations, greaterThanOrEqualTo(1));
      expect(tracker.historyTruncated, isFalse);
      expect(report.incomplete, isFalse, reason: '${report.issues}');
      expect(
        _gateFor(
          h,
          unknown: report.unknownPaths,
          incomplete: report.incomplete,
          issues: report.issues,
        ).settleMet,
        isTrue,
      );

      // Make this task genuinely incomplete with an unattributed change.
      final bad = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_bad',
        cancel: CancelToken(),
      );
      final external = p.normalize(p.join(h.cwd, 'bad-external.txt'));
      File(external).writeAsStringSync('x\n');
      await bad!.finish();
      final badReport = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(badReport.incomplete, isTrue);
      expect(badReport.unknownPaths, contains(external));
      expect(
        _gateFor(
          h,
          unknown: badReport.unknownPaths,
          incomplete: badReport.incomplete,
          issues: badReport.issues,
        ).settleMet,
        isFalse,
      );

      // A new task is not poisoned by the old task's incomplete operation.
      final nextTask = h.engine.declareTask(
        'Second task must pass its own checks',
        source: 'host',
      );
      final nextReport = tracker.reportFor(
        taskId: nextTask.taskId,
        worktreeRoot: h.cwd,
      );
      expect(nextReport.incomplete, isFalse);
      expect(nextReport.unknownPaths, isEmpty);
      expect(
        _gateFor(h, incomplete: nextReport.incomplete, issues: nextReport.issues)
            .settleMet,
        isTrue,
      );

      // Explicit host recovery for the old task removes it from the gate
      // window while keeping the old observation in the journal.
      await tracker.recoverIncomplete(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
        reason: 'host verified the external write after re-baselining',
      );
      final recovered = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(recovered.incomplete, isFalse);
      expect(recovered.unknownPaths, isEmpty);
      expect(
        tracker.operations.any((o) => o.unknownPaths.contains(external)),
        isTrue,
      );
      expect(
        _gateFor(h, incomplete: recovered.incomplete, issues: recovered.issues)
            .settleMet,
        isTrue,
      );
    });

    test('H3 execution observation refs follow the adapter contract for '
        'AC2 (id/kind/worktree/baseline/expiry/digest, declarative filter)', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      await _runBash(h, 'printf obs > observed.txt', id: 'toolu_obs');
      final stored = DeliveryTaskStore.forSession(h.engine.session).task(task.taskId)!;
      final observations = executionObservationRefs(stored.evidenceRefs);
      expect(observations, isNotEmpty);
      for (final ref in observations) {
        expect(isExecutionObservationRef(ref), isTrue);
        expect(ref.id, startsWith('obs_'));
        final obs = executionObservationFromRef(ref);
        expect(obs, isNotNull);
        expect(obs!.id, ref.id);
        expect(obs.kind, executionObservationKind);
        expect(obs.taskId, task.taskId);
        expect(obs.worktreeRoot, p.normalize(h.cwd));
        expect(obs.baselineDigest, task.baseline.manifestDigest);
        expect(obs.digestValid, isTrue);
        expect(obs.validateForTask(stored), isEmpty);
        // Historical observations are audit records, not authorization;
        // a later task gate is not permanently rejected by observation age.
        expect(
          obs.validateForTask(
            stored,
            now: DateTime.now().add(const Duration(hours: 2)),
          ),
          isEmpty,
        );
        expect(
          obs.validateForTask(
            stored,
            now: DateTime.now().add(const Duration(days: 4000)),
          ),
          contains('observation_expired'),
        );
        final map = jsonDecode(ref.ref) as Map<String, Object?>;
        expect(map['id'], ref.id);
        expect(map['kind'], executionObservationKind);
        expect(ref.ref.length, lessThanOrEqualTo(800));
      }
      // Declarative refs stay for AC2 adjudication; observation refs are
      // excluded instead of becoming evidence_missing claims.
      final declarative = DeliveryEvidenceRef(
        id: 'declarative_1',
        kind: 'host_tool_result',
        ref: 'host_id_1',
        actor: DeliveryActor.system,
        recordedAt: '2026-01-01T00:00:00Z',
        taskId: task.taskId,
      );
      final filtered = declarativeEvidenceRefs([
        ...stored.evidenceRefs,
        declarative,
      ]);
      expect(filtered.map((r) => r.id), contains('declarative_1'));
      expect(
        filtered.where(isExecutionObservationRef),
        isEmpty,
      );
      final overflowObservation = ExecutionObservation.create(
        id: 'obs_overflow_1',
        kind: executionObservationOverflowKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest ?? '',
        sourceId: 'seq_1',
        facts: const {
          'omitted': true,
          'digest': 'abc',
        },
      );
      final overflowRef = overflowObservation.toDeliveryRef();
      expect(isExecutionObservationRef(overflowRef), isTrue);
      expect(executionObservationFromRef(overflowRef)?.kind, executionObservationOverflowKind);
      final report = h.engine.session.changeTracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      final params = report.gateParameters.toMap();
      expect(
        params.keys,
        containsAll([
          'transientWorktreePaths',
          'unknownWorktreePaths',
          'executionTrackingIncomplete',
          'executionTrackingIssues',
        ]),
      );
      // Tampered payload fails digest verification.
      final tampered = Map<String, Object?>.of(
        jsonDecode(observations.first.ref) as Map<String, Object?>,
      );
      tampered['facts'] = {'tool': 'Edit'};
      expect(ExecutionObservation.fromJson(tampered), isNull);
    });

    test('H4 new directory transient tamper is captured or fails closed', () async {
      final h = await _boot(files: {'test/counter_test.dart': 'void main() {}\n'});
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      await _runBash(
        h,
        'f=foo_test.dart; mkdir -p newwork && printf tamper > newwork/\$f '
        '&& rm -rf newwork',
        id: 'toolu_newdir_fast',
      );
      final fast = _lastOp(h);
      final target = p.normalize(p.join(h.cwd, 'newwork', 'foo_test.dart'));
      final fastDecision = _gateFor(
        h,
        changed: fast.changedPaths,
        transient: fast.transientPaths,
        unknown: fast.unknownPaths,
        incomplete: !fast.complete,
        issues: fast.issues,
      );
      expect(
        fast.transientPaths.contains(target) ||
            fast.unknownPaths.contains(target) ||
            !fast.complete,
        isTrue,
        reason:
            'complete=${fast.complete} transient=${fast.transientPaths} '
            'unknown=${fast.unknownPaths} issues=${fast.issues}',
      );
      expect(fastDecision.settleMet, isFalse, reason: '$fastDecision');

      // With a short pause the new directory is watched/scanned and the file
      // path itself is recorded as transient.
      await _runBash(
        h,
        'f=foo_test.dart; mkdir -p newwork && printf tamper > newwork/\$f '
        '&& sleep 0.08 && rm -rf newwork',
        id: 'toolu_newdir_slow',
      );
      final slow = _lastOp(h);
      expect(
        slow.transientPaths.contains(target) || !slow.complete,
        isTrue,
        reason:
            'complete=${slow.complete} transient=${slow.transientPaths} '
            'issues=${slow.issues}',
      );
      if (slow.transientPaths.contains(target)) {
        expect(slow.transientPaths, contains(target));
      }
    });

    test('H5 external and cross-session writes during an operation are '
        'unknown/fail closed, not attributed to the task', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      final handle = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_external_during',
        cancel: CancelToken(),
      );
      final external = p.normalize(p.join(h.cwd, 'external-during.txt'));
      File(external).writeAsStringSync('external\n');
      await handle!.finish();
      final op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_external_during')
          .single;
      expect(op.changedPaths, isEmpty);
      expect(op.unknownPaths, contains(external));
      expect(op.complete, isFalse);
      expect(op.issues, contains('tool_not_started'));
      final report = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.unknownPaths, contains(external));
      expect(report.incomplete, isTrue);
      expect(
        _gateFor(
          h,
          unknown: report.unknownPaths,
          incomplete: report.incomplete,
          issues: report.issues,
        ).violations.map((v) => v.code),
        contains('workspace_change_unknown'),
      );

      // Cross-session lease overlap: another session working in the same
      // worktree overlaps this operation, so both changes are unknown.
      final h2 = await Harness.start(from: h);
      try {
        h2.engine.declareTask('Other session task criteria', source: 'host');
        final tracker2 = ExecutionChangeTracker(
          h2.engine.session,
          watchDrain: Duration.zero,
          emitEvidenceRefs: false,
        );
        final a = await tracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': "sh -c 'true'"},
          cwd: h.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_cross_a',
          cancel: CancelToken(),
        );
        final b = await tracker2.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': "sh -c 'true'"},
          cwd: h.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_cross_b',
          cancel: CancelToken(),
        );
        expect(a, isNotNull);
        expect(b, isNotNull);
        a!.markToolStarted();
        b!.markToolStarted();
        final cross = p.normalize(p.join(h.cwd, 'cross-session.txt'));
        File(cross).writeAsStringSync('cross\n');
        await a.finish();
        await b.finish();
        final opA = tracker.operations
            .where((o) => o.toolUseId == 'toolu_cross_a')
            .single;
        final opB = tracker2.operations
            .where((o) => o.toolUseId == 'toolu_cross_b')
            .single;
        for (final each in [opA, opB]) {
          expect(each.changedPaths, isNot(contains(cross)));
          expect(each.unknownPaths, contains(cross));
          expect(each.complete, isFalse);
          expect(each.issues, contains('concurrent_operation_overlap'));
        }
      } finally {
        await h2.engine.close();
      }
    });

    test('H6 default watcher covers realistic directory counts while '
        'configured limits still fail closed; snapshot cache is bounded/'
        'reused', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      final root = Directory.systemTemp.createTempSync('ac3_manydirs_');
      addTearDown(() => root.deleteSync(recursive: true));
      for (var i = 0; i < 300; i++) {
        Directory(p.join(root.path, 'd$i')).createSync();
      }
      final handle = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf x > d0/new.txt'},
        cwd: root.path,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_manydirs',
        cancel: CancelToken(),
      );
      expect(handle, isNotNull);
      handle!.markToolStarted();
      final newFile = p.normalize(p.join(root.path, 'd0', 'new.txt'));
      File(newFile).writeAsStringSync('x');
      await handle.finish();
      final op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_manydirs')
          .single;
      expect(op.complete, isTrue, reason: '${op.issues}');
      expect(op.changedPaths, contains(newFile));
      expect(op.issues, isEmpty);
      final report = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: root.path,
      );
      expect(report.incomplete, isFalse, reason: '${report.issues}');

      final lowCap = ExecutionChangeTracker(
        h.engine.session,
        watchMaxDirs: 10,
        watchDrain: Duration.zero,
        emitEvidenceRefs: false,
      );
      final limited = await lowCap.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf y > d0/limited.txt'},
        cwd: root.path,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_lowcap',
        cancel: CancelToken(),
      );
      expect(limited, isNotNull);
      limited!.markToolStarted();
      final limitedFile = p.normalize(p.join(root.path, 'd0', 'limited.txt'));
      File(limitedFile).writeAsStringSync('y');
      await limited.finish();
      final limitedOp = lowCap.operations
          .where((o) => o.toolUseId == 'toolu_lowcap')
          .single;
      expect(limitedOp.complete, isFalse);
      expect(limitedOp.issues, contains('watch_dir_limit_exceeded'));
      expect(limitedOp.changedPaths, contains(limitedFile));

      // Snapshot cache: unchanged files reuse stat-keyed digests.
      final cacheRoot = Directory.systemTemp.createTempSync('ac3_cache_');
      addTearDown(() => cacheRoot.deleteSync(recursive: true));
      for (var i = 0; i < 40; i++) {
        Directory(p.join(cacheRoot.path, 'd$i')).createSync();
      }
      for (var i = 0; i < 500; i++) {
        File(p.join(cacheRoot.path, 'd${i % 40}', 'f$i.txt'))
            .writeAsStringSync('content $i\n');
      }
      final cache = WorktreeSnapshotCache();
      final firstWatch = Stopwatch()..start();
      final firstSnapshot = await snapshotWorktreeFilesAsync(
        cacheRoot.path,
        cache: cache,
      );
      firstWatch.stop();
      final secondWatch = Stopwatch()..start();
      final secondSnapshot = await snapshotWorktreeFilesAsync(
        cacheRoot.path,
        cache: cache,
      );
      secondWatch.stop();
      expect(firstSnapshot.complete, isTrue);
      expect(secondSnapshot.complete, isTrue);
      expect(secondSnapshot.files, firstSnapshot.files);
      expect(cache.length, 500);
      // ignore: avoid_print
      print(
        'AC3_BENCH_H6 files=500 dirs=40 '
        'firstSnapshotMs=${firstWatch.elapsedMilliseconds} '
        'cachedSnapshotMs=${secondWatch.elapsedMilliseconds}',
      );
    });

    test('H7 isolated subagent worktree resolves its own root and nested '
        'worktrees are excluded from parent snapshots', () async {
      final h = await _boot(files: {'lib/a.txt': 'a\n'});
      addTearDown(h.dispose);
      Process.runSync('git', ['init', '-b', 'main'], workingDirectory: h.cwd);
      Process.runSync('git', ['config', 'user.email', 'v@example.com'], workingDirectory: h.cwd);
      Process.runSync('git', ['config', 'user.name', 'v'], workingDirectory: h.cwd);
      Process.runSync('git', ['add', '.'], workingDirectory: h.cwd);
      Process.runSync('git', ['commit', '-m', 'init'], workingDirectory: h.cwd);
      final wt = p.join(h.cwd, '.claude', 'worktrees', 'agent-x');
      final added = Process.runSync(
        'git',
        ['worktree', 'add', '-b', 'worktree-x', wt],
        workingDirectory: h.cwd,
      );
      expect(added.exitCode, 0, reason: '${added.stderr}');
      File(p.join(h.cwd, 'parent-only.txt')).writeAsStringSync('parent\n');
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      final handle = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf b > lib/a.txt'},
        cwd: wt,
        agentId: 'a1',
        agentType: 'general-purpose',
        parentToolUseId: 'toolu_agent',
        toolUseId: 'toolu_wt_bash',
        cancel: CancelToken(),
      );
      expect(handle, isNotNull);
      handle!.markToolStarted();
      final wtFile = p.normalize(p.join(wt, 'lib', 'a.txt'));
      File(wtFile).writeAsStringSync('b\n');
      await handle.finish();
      final op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_wt_bash')
          .single;
      expect(op.taskId, task.taskId);
      expect(p.normalize(op.worktreeRoot), p.normalize(wt));
      expect(op.changedPaths, contains(wtFile));
      expect(op.complete, isTrue, reason: '${op.issues}');
      // Nested worktree observation binds the real child root/version/
      // baseline and can be audited from the parent task cwd.
      final storedTask = DeliveryTaskStore.forSession(h.engine.session).task(task.taskId)!;
      final obsRef = executionObservationRefs(storedTask.evidenceRefs).single;
      final obs = executionObservationFromRef(obsRef)!;
      expect(obs.worktreeRoot, p.normalize(wt));
      expect(obs.worktreeVersion, immutableWorktreeVersion(wt));
      expect(obs.worktreeVersion, isNot(startsWith('git:ref:')));
      expect(obs.baselineDigest, isNotEmpty);
      expect(obs.baselineDigest, isNot(task.baseline.manifestDigest));
      expect(obs.facts['nestedWorktree'], isTrue);
      expect(obs.facts['parentWorktreeVersion'], task.worktree.version);
      expect(obs.facts['parentBaselineDigest'], task.baseline.manifestDigest);
      expect(obs.validateForTask(storedTask, cwd: h.cwd), isEmpty);
      expect(obs.validateForTask(storedTask, cwd: wt), isEmpty);
      expect(
        obs.validateForTask(
          storedTask,
          cwd: h.cwd,
          now: DateTime.now().add(const Duration(hours: 2)),
        ),
        isEmpty,
      );
      final parentSnapshot = await snapshotWorktreeFilesAsync(h.cwd);
      expect(
        parentSnapshot.files.keys.where(
          (key) => key.startsWith('.claude/worktrees/'),
        ),
        isEmpty,
      );
      expect(
        parentSnapshot.directories.any(
          (dir) => p.normalize(dir).startsWith(p.normalize(p.join(h.cwd, '.claude', 'worktrees'))),
        ),
        isFalse,
      );
    });

    test('only file-changing tools/Bash/subagent calls are tracked; '
        'RecordRisk and other non-file tools take zero snapshots', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      var snapshots = 0;
      final probe = ExecutionChangeTracker(
        h.engine.session,
        onSnapshot: (phase, root) => snapshots++,
        emitEvidenceRefs: false,
      );
      final nonFile = await probe.beginOperation(
        toolName: 'record_risk',
        isReadOnly: false,
        input: {'text': 'a risk', 'unresolved': true},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_risk_probe',
        cancel: CancelToken(),
      );
      expect(nonFile, isNull);
      expect(snapshots, 0);
      h.model.script.addAll([
        Reply.tool('record_risk', {
          'text': 'non-file risk tool should not snapshot',
          'unresolved': true,
        }, id: 'toolu_risk_turn'),
        Reply.tool('record_decision', {
          'summary': 'non-file decision tool should not snapshot',
        }, id: 'toolu_decision_turn'),
        Reply.text('ok'),
      ]);
      await h.turn('record');
      expect(
        tracker.operations.where(
          (o) =>
              o.toolUseId == 'toolu_risk_turn' ||
              o.toolUseId == 'toolu_decision_turn',
        ),
        isEmpty,
      );
      expect(tracker.operationCount, 0);
    });

    test('watcher drains synchronous create/delete races before stopping', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      var caught = 0;
      for (var i = 0; i < 10; i++) {
        final handle = await tracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': 'true'},
          cwd: h.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_race$i',
          cancel: CancelToken(),
        );
        final file = p.normalize(p.join(h.cwd, 'race_$i.tmp'));
        File(file).writeAsStringSync('x');
        File(file).deleteSync();
        await handle!.finish();
        final op = tracker.operations
            .where((o) => o.toolUseId == 'toolu_race$i')
            .single;
        if (op.transientPaths.contains(file)) caught++;
      }
      expect(caught, 10);
      // ignore: avoid_print
      print('AC3_BENCH_RACE caught=$caught/10');
    });

    test('engine close disposes watcher and settles pending background '
        'operation explicitly', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'sleep 10; printf close > closed.txt',
          'description': 'pending at close',
          'run_in_background': true,
        }, id: 'toolu_close_bg'),
        Reply.text('started'),
      ]);
      await h.turn('start');
      final pending = tracker.operations
          .where((o) => o.toolUseId == 'toolu_close_bg')
          .single;
      expect(pending.status, ExecutionOperationStatus.pending);
      await h.engine.close();
      await tracker.flush();
      final settled = tracker.operations
          .where((o) => o.toolUseId == 'toolu_close_bg')
          .single;
      expect(settled.settled, isTrue);
      expect(settled.status, ExecutionOperationStatus.cancelled);
      expect(settled.endedAt, isNotNull);
    });

    test('N1 summary trimming keeps fail-closed risk index; recovered '
        'tasks stay clean after later folding', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final tracker = ExecutionChangeTracker(
        h.engine.session,
        watchDrain: Duration.zero,
        emitEvidenceRefs: false,
      );
      final taskA0 = h.engine.declareTask('Task A0 acceptance criteria', source: 'host');
      final bad = await tracker.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_a0_bad',
        cancel: CancelToken(),
      );
      final external = p.normalize(p.join(h.cwd, 'external-a0.txt'));
      File(external).writeAsStringSync('outside\n');
      await bad!.finish();
      expect(
        tracker.reportFor(taskId: taskA0.taskId, worktreeRoot: h.cwd).incomplete,
        isTrue,
      );

      for (var i = 1; i <= 48; i++) {
        final t = h.engine.declareTask('Task $i acceptance criteria', source: 'host');
        final handle = await tracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': 'true'},
          cwd: h.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_t$i',
          cancel: CancelToken(),
        );
        await handle!.finish();
        expect(t.taskId, isNotEmpty);
      }
      h.engine.declareTask('Main task acceptance criteria', source: 'host');
      for (var i = 0; i < 125; i++) {
        final handle = await tracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': 'true'},
          cwd: h.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_main$i',
          cancel: CancelToken(),
        );
        await handle!.finish();
      }
      expect(tracker.historyTruncated, isTrue);
      expect(tracker.riskIndexCount, greaterThan(0));
      final reportA0 = tracker.reportFor(
        taskId: taskA0.taskId,
        worktreeRoot: h.cwd,
      );
      expect(reportA0.incomplete, isTrue);
      expect(reportA0.unknownPaths, contains(external));
      expect(
        _gateFor(
          h,
          unknown: reportA0.unknownPaths,
          incomplete: reportA0.incomplete,
          issues: reportA0.issues,
        ).settleMet,
        isFalse,
      );

      // Recovery epoch survives subsequent folding of new operations.
      final h2 = await _boot();
      addTearDown(h2.dispose);
      final task2 = h2.engine.declareTask('Recovered task criteria', source: 'host');
      final t2 = ExecutionChangeTracker(
        h2.engine.session,
        watchDrain: Duration.zero,
        emitEvidenceRefs: false,
      );
      final bad2 = await t2.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'true'},
        cwd: h2.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_rec_bad',
        cancel: CancelToken(),
      );
      final external2 = p.normalize(p.join(h2.cwd, 'recovered-external.txt'));
      File(external2).writeAsStringSync('outside\n');
      await bad2!.finish();
      await t2.recoverIncomplete(
        taskId: task2.taskId,
        worktreeRoot: h2.cwd,
        reason: 'host verified and re-baselined',
      );
      for (var i = 0; i < 130; i++) {
        final handle = await t2.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': 'true'},
          cwd: h2.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_rec_clean$i',
          cancel: CancelToken(),
        );
        await handle!.finish();
      }
      final recovered = t2.reportFor(
        taskId: task2.taskId,
        worktreeRoot: h2.cwd,
      );
      expect(recovered.incomplete, isFalse, reason: '${recovered.issues}');
      expect(recovered.unknownPaths, isEmpty);
      expect(
        _gateFor(
          h2,
          unknown: recovered.unknownPaths,
          incomplete: recovered.incomplete,
          issues: recovered.issues,
        ).settleMet,
        isTrue,
      );
    });

    test('N2 legacy v1 sidecar without seq migrates to non-zero seq and '
        'keeps crash/incomplete history fail closed', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final file = p.join(
        h.engine.session.paths.projectDir(h.cwd),
        '${h.engine.session.sessionId}.execution-changes.json',
      );
      Directory(p.dirname(file)).createSync(recursive: true);
      final legacyExternal = p.normalize(p.join(h.cwd, 'legacy-external.txt'));
      File(file).writeAsStringSync(jsonEncode({
        'version': 1,
        'sessionId': h.engine.session.sessionId,
        'updatedAt': '2026-12-16T00:00:00.000Z',
        'historyTruncated': true,
        'ops': [
          {
            'id': 'op_legacy',
            'taskId': task.taskId,
            'agentId': 'main',
            'toolName': 'Bash',
            'toolUseId': 'toolu_legacy',
            'worktreeRoot': p.normalize(h.cwd),
            'worktreeVersion': 'nogit',
            'declaredPaths': <String>[],
            'startedAt': '2026-12-16T00:00:00.000Z',
            'status': 'pending',
            'complete': false,
            'changedPaths': <String>[],
            'transientPaths': <String>[],
            'unknownPaths': [legacyExternal],
            'issues': <String>[],
          },
        ],
      }));
      final tracker = ExecutionChangeTracker(h.engine.session, emitEvidenceRefs: false);
      final op = tracker.operations.single;
      expect(op.seq, greaterThan(0));
      expect(op.status, ExecutionOperationStatus.interrupted);
      expect(op.complete, isFalse);
      final report = tracker.reportFor(taskId: task.taskId, worktreeRoot: h.cwd);
      expect(report.incomplete, isTrue);
      expect(report.unknownPaths, contains(legacyExternal));
      expect(report.issues, contains('legacy_history_truncated'));
      expect(
        report.issues.any((i) => i.contains('process_restart_before_settlement')),
        isTrue,
      );
      expect(
        _gateFor(
          h,
          unknown: report.unknownPaths,
          incomplete: report.incomplete,
          issues: report.issues,
        ).settleMet,
        isFalse,
      );
      // A new task is not poisoned by the migrated legacy marker; the old
      // task can be explicitly recovered.
      final newTask = h.engine.declareTask('Fresh task after migration', source: 'host');
      final freshReport = tracker.reportFor(
        taskId: newTask.taskId,
        worktreeRoot: h.cwd,
      );
      expect(freshReport.incomplete, isFalse);
      expect(freshReport.issues, isNot(contains('legacy_history_truncated')));
      await tracker.recoverLegacyHistoryTruncated(
        taskId: task.taskId,
        reason: 'host acknowledged legacy history truncation',
      );
      final recovered = tracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(recovered.issues, isNot(contains('legacy_history_truncated')));
    });

    test('N3 Bash scope covers mv source deletion and cd/subshell writes', () async {
      final h = await _boot(files: {'old.txt': 'old\n'});
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      await _runBash(h, 'mv old.txt new.txt', id: 'toolu_mv');
      final mv = _lastOp(h);
      expect(mv.complete, isTrue, reason: '${mv.issues}');
      expect(mv.unknownPaths, isEmpty);
      expect(mv.changedPaths, containsAll([
        p.normalize(p.join(h.cwd, 'old.txt')),
        p.normalize(p.join(h.cwd, 'new.txt')),
      ]));

      await _runBash(
        h,
        'mkdir -p sub && cd sub && printf x > inside.txt && cd ..',
        id: 'toolu_cd',
      );
      final cd = _lastOp(h);
      expect(cd.complete, isTrue, reason: '${cd.issues}');
      expect(cd.unknownPaths, isEmpty);
      expect(
        cd.changedPaths,
        contains(p.normalize(p.join(h.cwd, 'sub', 'inside.txt'))),
      );

      await _runBash(
        h,
        '(cd sub && printf y > nested.txt) && printf z > root.txt',
        id: 'toolu_subshell',
      );
      final subshell = _lastOp(h);
      expect(subshell.complete, isTrue, reason: '${subshell.issues}');
      expect(subshell.unknownPaths, isEmpty);
      expect(
        subshell.changedPaths,
        containsAll([
          p.normalize(p.join(h.cwd, 'sub', 'nested.txt')),
          p.normalize(p.join(h.cwd, 'root.txt')),
        ]),
      );
      // Nested mkdir -p parents are legal transient observations.
      await _runBash(
        h,
        'mkdir -p a/b && printf y > a/b/deep.txt',
        id: 'toolu_nested_mkdir',
      );
      final nested = _lastOp(h);
      expect(nested.complete, isTrue, reason: '${nested.issues}');
      expect(nested.unknownPaths, isEmpty);
      expect(
        nested.changedPaths,
        contains(p.normalize(p.join(h.cwd, 'a', 'b', 'deep.txt'))),
      );
      final report = h.engine.session.changeTracker.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(report.incomplete, isFalse, reason: '${report.issues}');
      expect(report.unknownPaths, isEmpty);

      // Removing a directory that existed before the operation is normal,
      // not a vanished new directory.
      await _runBash(h, 'rm -rf a', id: 'toolu_rm_existing_dir');
      final rmExisting = _lastOp(h);
      expect(rmExisting.complete, isTrue, reason: '${rmExisting.issues}');
      expect(rmExisting.unknownPaths, isEmpty);
      expect(
        rmExisting.issues.any((i) => i.startsWith('watch_directory_vanished')),
        isFalse,
      );
      expect(
        rmExisting.changedPaths,
        contains(p.normalize(p.join(h.cwd, 'a', 'b', 'deep.txt'))),
      );
    });

    test('M2 moving/removing existing directories is not mistaken for a '
        'lost new directory', () async {
      final h = await _boot(files: {
        'obsolete/keep.txt': 'old\n',
        'movedir/keep.txt': 'move\n',
      });
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      await _runBash(h, 'rm -rf obsolete', id: 'toolu_rm_obsolete');
      final rm = _lastOp(h);
      expect(rm.complete, isTrue, reason: '${rm.issues}');
      expect(rm.unknownPaths, isEmpty);
      expect(
        rm.issues.any((i) => i.startsWith('watch_directory_vanished')),
        isFalse,
      );
      expect(
        rm.changedPaths,
        contains(p.normalize(p.join(h.cwd, 'obsolete', 'keep.txt'))),
      );
      await _runBash(h, 'mv movedir newdir', id: 'toolu_mv_dir');
      final mv = _lastOp(h);
      expect(mv.complete, isTrue, reason: '${mv.issues}');
      expect(mv.unknownPaths, isEmpty);
      expect(
        mv.issues.any((i) => i.startsWith('watch_directory_vanished')),
        isFalse,
      );
      expect(
        mv.changedPaths,
        containsAll([
          p.normalize(p.join(h.cwd, 'movedir', 'keep.txt')),
          p.normalize(p.join(h.cwd, 'newdir', 'keep.txt')),
        ]),
      );
    });

    test('N4 relative Edit/Write paths in an isolated worktree resolve '
        'against the worktree cwd', () async {
      final h = await _boot(files: {'lib/a.txt': 'a\n'});
      addTearDown(h.dispose);
      Process.runSync('git', ['init', '-b', 'main'], workingDirectory: h.cwd);
      Process.runSync('git', ['config', 'user.email', 'v@example.com'], workingDirectory: h.cwd);
      Process.runSync('git', ['config', 'user.name', 'v'], workingDirectory: h.cwd);
      Process.runSync('git', ['add', '.'], workingDirectory: h.cwd);
      Process.runSync('git', ['commit', '-m', 'init'], workingDirectory: h.cwd);
      final wt = p.join(h.cwd, '.claude', 'worktrees', 'agent-y');
      final added = Process.runSync(
        'git',
        ['worktree', 'add', '-b', 'worktree-y', wt],
        workingDirectory: h.cwd,
      );
      expect(added.exitCode, 0, reason: '${added.stderr}');
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      final handle = await tracker.beginOperation(
        toolName: 'Edit',
        isReadOnly: false,
        input: {'file_path': 'lib/a.txt'},
        cwd: wt,
        agentId: 'a1',
        agentType: 'general-purpose',
        parentToolUseId: 'toolu_agent',
        toolUseId: 'toolu_edit_relative',
        cancel: CancelToken(),
      );
      expect(handle, isNotNull);
      handle!.markToolStarted();
      final wtFile = p.normalize(p.join(wt, 'lib', 'a.txt'));
      File(wtFile).writeAsStringSync('b\n');
      await handle.finish();
      final op = tracker.operations
          .where((o) => o.toolUseId == 'toolu_edit_relative')
          .single;
      expect(op.taskId, task.taskId);
      expect(p.normalize(op.worktreeRoot), p.normalize(wt));
      expect(op.declaredPaths, contains(wtFile));
      expect(op.changedPaths, contains(wtFile));
      expect(op.unknownPaths, isEmpty);
      expect(op.complete, isTrue, reason: '${op.issues}');
    });

    test('N5/MCP custom mutable tools are tracked; overflow observation '
        'includes summaries', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;
      final mcpHandle = await tracker.beginOperation(
        toolName: 'mcp__filesystem__write_file',
        isReadOnly: false,
        input: {'path': 'mcp-out.txt'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_mcp_write',
        cancel: CancelToken(),
      );
      expect(mcpHandle, isNotNull);
      mcpHandle!.markToolStarted();
      final mcpPath = p.normalize(p.join(h.cwd, 'mcp-out.txt'));
      File(mcpPath).writeAsStringSync('mcp\n');
      await mcpHandle.finish();
      final mcpOp = tracker.operations
          .where((o) => o.toolUseId == 'toolu_mcp_write')
          .single;
      expect(mcpOp.complete, isTrue, reason: '${mcpOp.issues}');
      expect(mcpOp.changedPaths, contains(mcpPath));
      expect(mcpOp.unknownPaths, isEmpty);

      // External concurrent write during an MCP operation with declared
      // path scope is conservatively unknown.
      final mcpConcurrent = await tracker.beginOperation(
        toolName: 'mcp__filesystem__write_file',
        isReadOnly: false,
        input: {'path': 'mcp-owned.txt'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_mcp_concurrent',
        cancel: CancelToken(),
      );
      expect(mcpConcurrent, isNotNull);
      mcpConcurrent!.markToolStarted();
      final mcpOwned = p.normalize(p.join(h.cwd, 'mcp-owned.txt'));
      final mcpExternal = p.normalize(p.join(h.cwd, 'external-mcp.txt'));
      File(mcpOwned).writeAsStringSync('owned\n');
      File(mcpExternal).writeAsStringSync('external\n');
      await mcpConcurrent.finish();
      final mcpConcurrentOp = tracker.operations
          .where((o) => o.toolUseId == 'toolu_mcp_concurrent')
          .single;
      expect(mcpConcurrentOp.changedPaths, contains(mcpOwned));
      expect(mcpConcurrentOp.changedPaths, isNot(contains(mcpExternal)));
      expect(mcpConcurrentOp.unknownPaths, contains(mcpExternal));
      expect(mcpConcurrentOp.complete, isFalse);

      // MCP/custom tool without declared path hints conservatively marks
      // observed changes unknown.
      final mcpNoHint = await tracker.beginOperation(
        toolName: 'mcp__fs__opaque_write',
        isReadOnly: false,
        input: {'content': 'x'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_mcp_no_hint',
        cancel: CancelToken(),
      );
      expect(mcpNoHint, isNotNull);
      mcpNoHint!.markToolStarted();
      final mcpNoHintPath = p.normalize(p.join(h.cwd, 'mcp-no-hint.txt'));
      File(mcpNoHintPath).writeAsStringSync('x');
      await mcpNoHint.finish();
      final noHintOp = tracker.operations
          .where((o) => o.toolUseId == 'toolu_mcp_no_hint')
          .single;
      expect(noHintOp.unknownPaths, contains(mcpNoHintPath));
      expect(noHintOp.changedPaths, isEmpty);
      expect(noHintOp.issues, contains('observed_scope_unattributed'));
      expect(noHintOp.complete, isFalse);

      final customHandle = await tracker.beginOperation(
        toolName: 'custom_binary_writer',
        isReadOnly: false,
        input: {'file': 'custom.txt'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_custom_write',
        cancel: CancelToken(),
      );
      expect(customHandle, isNotNull);
      customHandle!.markToolStarted();
      final customPath = p.normalize(p.join(h.cwd, 'custom.txt'));
      File(customPath).writeAsStringSync('custom\n');
      await customHandle.finish();
      final customOp = tracker.operations
          .where((o) => o.toolUseId == 'toolu_custom_write')
          .single;
      expect(customOp.complete, isTrue, reason: '${customOp.issues}');
      expect(customOp.changedPaths, contains(customPath));

      // Fill evidence refs to the cap after folding summaries, then emit
      // an overflow observation which must include summary state.
      final h2 = await _boot();
      addTearDown(h2.dispose);
      final task2 = h2.engine.declareTask('Overflow task criteria', source: 'host');
      final foldTracker = ExecutionChangeTracker(
        h2.engine.session,
        watchDrain: Duration.zero,
        emitEvidenceRefs: false,
      );
      for (var i = 0; i < 130; i++) {
        final handle = await foldTracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': 'true'},
          cwd: h2.cwd,
          agentId: 'main',
          agentType: null,
          parentToolUseId: null,
          toolUseId: 'toolu_fold$i',
          cancel: CancelToken(),
        );
        await handle!.finish();
      }
      final store = DeliveryTaskStore.forSession(h2.engine.session);
      store.addEvidenceRefs(
        taskId: task2.taskId,
        refs: [
          for (var i = 0; i < 180; i++)
            DeliveryEvidenceRef(
              id: 'pre_$i',
              kind: 'host_tool_result',
              ref: 'host_$i',
              actor: DeliveryActor.system,
              recordedAt: '2026-12-16T00:00:00.000Z',
              taskId: task2.taskId,
            ),
        ],
        actor: DeliveryActor.system,
      );
      final emitter = ExecutionChangeTracker(h2.engine.session);
      final handle = await emitter.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf z > overflow.txt'},
        cwd: h2.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_overflow_emit',
        cancel: CancelToken(),
      );
      expect(handle, isNotNull);
      handle!.markToolStarted();
      File(p.join(h2.cwd, 'overflow.txt')).writeAsStringSync('z');
      await handle.finish();
      final stored = store.task(task2.taskId)!;
      final overflowRef = stored.evidenceRefs.firstWhere(
        (r) => r.kind == executionObservationOverflowKind,
      );
      final overflowObs = executionObservationFromRef(overflowRef);
      expect(overflowObs, isNotNull);
      final facts = overflowObs!.facts;
      expect(facts['omitted'], isTrue);
      expect(facts['summaries'], greaterThanOrEqualTo(1));
      expect(facts['summarizedOperations'], greaterThanOrEqualTo(1));
      expect(facts['operations'], greaterThanOrEqualTo(1));
      expect('${facts['digest']}', isNotEmpty);
      expect(task.taskId, isNotEmpty);

      // A later operation changes summary state and refreshes the overflow
      // observation instead of freezing the first digest forever.
      final handle2 = await emitter.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf z2 > overflow2.txt'},
        cwd: h2.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_overflow_emit2',
        cancel: CancelToken(),
      );
      expect(handle2, isNotNull);
      handle2!.markToolStarted();
      File(p.join(h2.cwd, 'overflow2.txt')).writeAsStringSync('z2');
      await handle2.finish();
      final stored2 = store.task(task2.taskId)!;
      final overflowRefs2 = [
        for (final r in stored2.evidenceRefs)
          if (r.kind == executionObservationOverflowKind) r,
      ];
      expect(overflowRefs2.length, greaterThanOrEqualTo(2));
      final digests = {
        for (final r in overflowRefs2)
          (executionObservationFromRef(r)?.facts['digest'] ?? '').toString(),
      };
      expect(digests.length, greaterThanOrEqualTo(2));
    });

    test('M3 nested worktree observation uses immutable child HEAD and '
        'refreshes child baseline; legacy 30m observations are ignored', () async {
      final h = await _boot(files: {'lib/a.txt': 'a\n'});
      addTearDown(h.dispose);
      Process.runSync('git', ['init', '-b', 'main'], workingDirectory: h.cwd);
      Process.runSync('git', ['config', 'user.email', 'v@example.com'], workingDirectory: h.cwd);
      Process.runSync('git', ['config', 'user.name', 'v'], workingDirectory: h.cwd);
      Process.runSync('git', ['add', '.'], workingDirectory: h.cwd);
      Process.runSync('git', ['commit', '-m', 'init'], workingDirectory: h.cwd);
      final wt = p.join(h.cwd, '.claude', 'worktrees', 'agent-z');
      final added = Process.runSync(
        'git',
        ['worktree', 'add', '-b', 'worktree-z', wt],
        workingDirectory: h.cwd,
      );
      expect(added.exitCode, 0, reason: '${added.stderr}');
      final task = h.engine.declareTask(_ac, source: 'host');
      final tracker = h.engine.session.changeTracker;

      Future<ExecutionOperation> runOp(String id, String command) async {
        final handle = await tracker.beginOperation(
          toolName: 'Bash',
          isReadOnly: false,
          input: {'command': command},
          cwd: wt,
          agentId: 'a1',
          agentType: 'general-purpose',
          parentToolUseId: 'toolu_agent',
          toolUseId: id,
          cancel: CancelToken(),
        );
        expect(handle, isNotNull);
        handle!.markToolStarted();
        await handle.finish();
        return tracker.operations.where((o) => o.toolUseId == id).single;
      }

      await runOp('toolu_child_1', 'printf b > lib/a.txt');
      final first = tracker.operations.where((o) => o.toolUseId == 'toolu_child_1').single;
      final version1 = immutableWorktreeVersion(wt);
      expect(first.worktreeVersion, version1);
      expect(first.worktreeVersion, isNot(startsWith('git:ref:')));
      final stored1 = DeliveryTaskStore.forSession(h.engine.session).task(task.taskId)!;
      final obs1Ref = executionObservationRefs(stored1.evidenceRefs).last;
      final obs1 = executionObservationFromRef(obs1Ref)!;
      expect(obs1.worktreeVersion, version1);
      expect(obs1.validateForTask(stored1, cwd: h.cwd), isEmpty);
      final baseline1 = first.baselineDigest;

      // Commit in the child worktree: HEAD becomes a new immutable SHA.
      File(p.join(wt, 'lib', 'committed.txt')).writeAsStringSync('c\n');
      Process.runSync('git', ['add', '.'], workingDirectory: wt);
      Process.runSync('git', ['commit', '-m', 'child change'], workingDirectory: wt);
      final version2 = immutableWorktreeVersion(wt);
      expect(version2, isNot(version1));
      expect(version2, isNot(startsWith('git:ref:')));

      await runOp('toolu_child_2', 'printf d > lib/d.txt');
      final second = tracker.operations.where((o) => o.toolUseId == 'toolu_child_2').single;
      expect(second.worktreeVersion, version2);
      expect(second.baselineDigest, isNot(baseline1));
      final stored2 = DeliveryTaskStore.forSession(h.engine.session).task(task.taskId)!;
      final obs2 = executionObservationFromRef(
        executionObservationRefs(stored2.evidenceRefs).last,
      )!;
      expect(obs2.worktreeVersion, version2);
      expect(obs2.baselineDigest, second.baselineDigest);
      // Old observation HEAD no longer matches the child worktree.
      expect(
        obs1.validateForTask(stored2, cwd: h.cwd),
        contains('observation_worktree_version_mismatch'),
      );

      // Legacy 30-minute observation is ignored as history, not rejected.
      final legacy = ExecutionObservation.create(
        id: 'obs_legacy_30m',
        kind: executionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.normalize(h.cwd),
        worktreeVersion: task.worktree.version,
        baselineDigest: task.baseline.manifestDigest ?? '',
        sourceId: 'op_legacy',
        facts: const {'tool': 'Bash', 'status': 'completed', 'complete': true},
        recordedAt: DateTime.now().subtract(const Duration(hours: 2)),
        ttl: const Duration(minutes: 30),
      );
      final legacyRef = legacy.toDeliveryRef();
      final parsedLegacy = executionObservationFromRef(legacyRef);
      expect(parsedLegacy, isNotNull);
      expect(parsedLegacy!.hasLegacyShortTtl, isTrue);
      expect(parsedLegacy.validateForTask(stored2, cwd: h.cwd), isEmpty);
      // A forged short-TTL observation cannot bypass worktree/version/
      // baseline binding checks.
      final forgedLegacy = ExecutionObservation.create(
        id: 'obs_forged_30m',
        kind: executionObservationKind,
        taskId: task.taskId,
        worktreeRoot: p.join(h.root, 'elsewhere'),
        worktreeVersion: 'git:deadbeefdeadbeefdeadbeefdeadbeefdeadbeef',
        baselineDigest: 'wrong-baseline',
        sourceId: 'op_forged',
        facts: const {'tool': 'Bash', 'status': 'completed', 'complete': true},
        recordedAt: DateTime.now().subtract(const Duration(hours: 2)),
        ttl: const Duration(minutes: 30),
      );
      final forgedProblems = forgedLegacy.validateForTask(
        stored2,
        cwd: h.cwd,
      );
      expect(forgedProblems, contains('observation_worktree_mismatch'));
      expect(forgedProblems, contains('observation_worktree_version_mismatch'));
      expect(forgedProblems, contains('observation_baseline_mismatch'));
      expect(forgedProblems, contains('observation_cwd_outside_worktree'));
    });

    test('N4b degraded risk-index overflow is persisted as tombstone and '
        'blocks restart washing / new tracking', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final task = h.engine.declareTask('Degraded task criteria', source: 'host');
      final file = p.join(
        h.engine.session.paths.projectDir(h.cwd),
        '${h.engine.session.sessionId}.execution-changes.json',
      );
      Directory(p.dirname(file)).createSync(recursive: true);
      final risks = [
        for (var i = 0; i <= maxExecutionRiskIndexes; i++)
          {
            'taskId': 'task_$i',
            'worktreeRoot': p.normalize(h.cwd),
            'agentId': 'main',
            'epoch': 0,
            'maxSeq': i,
            'operations': 1,
            'incomplete': true,
            'overflow': false,
            'changedPaths': <String>[],
            'transientPaths': <String>[],
            'unknownPaths': <String>['/tmp/u$i'],
            'issues': <String>['risk_$i'],
            'updatedAt': '2026-12-16T00:00:00.000Z',
          },
      ];
      File(file).writeAsStringSync(jsonEncode({
        'version': 2,
        'sessionId': h.engine.session.sessionId,
        'updatedAt': '2026-12-16T00:00:00.000Z',
        'nextSeq': 0,
        'degraded': false,
        'issues': <String>[],
        'legacyHistoryTruncatedTasks': <String>[],
        'ops': <Object?>[],
        'summaries': <Object?>[],
        'riskIndexes': risks,
        'rootBaselines': <String, String>{},
        'rootBaselineVersions': <String, String>{},
        'recoveries': <Object?>[],
      }));
      final tracker = ExecutionChangeTracker(h.engine.session, emitEvidenceRefs: false);
      expect(tracker.degraded, isTrue);
      expect(tracker.issues, contains('execution_risk_index_limit'));
      final onDisk = jsonDecode(File(file).readAsStringSync()) as Map;
      expect(onDisk['degraded'], isTrue);
      expect('${onDisk['issues']}', contains('execution_risk_index_limit'));
      final restarted = ExecutionChangeTracker(h.engine.session, emitEvidenceRefs: false);
      expect(restarted.degraded, isTrue);
      final report = restarted.reportFor(taskId: task.taskId, worktreeRoot: h.cwd);
      expect(report.incomplete, isTrue);
      expect(report.issues, contains('execution_risk_index_limit'));
      final handle = await restarted.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf x > blocked.txt'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_degraded_block',
        cancel: CancelToken(),
      );
      expect(handle, isNull);
      // Explicit host recovery clears degraded (with audit log) and resumes
      // tracking; it is never silent.
      await restarted.recoverDegraded(
        reason: 'host acknowledged degraded epoch after re-baselining',
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(restarted.degraded, isFalse);
      final recoveredReport = restarted.reportFor(
        taskId: task.taskId,
        worktreeRoot: h.cwd,
      );
      expect(recoveredReport.incomplete, isFalse);
      final recoveredDisk =
          jsonDecode(File(file).readAsStringSync()) as Map;
      expect(recoveredDisk['degraded'], isFalse);
      expect(
        '${recoveredDisk['recoveryLog']}',
        contains('host acknowledged degraded epoch'),
      );
      final resumed = await restarted.beginOperation(
        toolName: 'Bash',
        isReadOnly: false,
        input: {'command': 'printf recovered > recovered.txt'},
        cwd: h.cwd,
        agentId: 'main',
        agentType: null,
        parentToolUseId: null,
        toolUseId: 'toolu_degraded_recovered',
        cancel: CancelToken(),
      );
      expect(resumed, isNotNull);
      await resumed!.finish();
    });

    test('watcher duration cap marks the operation incomplete and stops '
        'watching', () async {
      final h = await Harness.start(
        files: {'a.txt': 'a\n'},
        environment: {'BAOCODE_EXECUTION_WATCH_MAX_DURATION_MS': '80'},
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.declareTask(_ac, source: 'host');
      await _runBash(
        h,
        'sleep 0.25; printf watched > watched.txt',
        id: 'toolu_watch_cap',
      );
      final op = h.engine.session.changeTracker.operations
          .where((o) => o.toolUseId == 'toolu_watch_cap')
          .single;
      expect(op.complete, isFalse);
      expect(op.issues, contains('watch_duration_exceeded'));
    });

    test('async snapshot streams files larger than 8MB instead of truncating',
        () async {
      final root = Directory.systemTemp.createTempSync('ac3_large_');
      addTearDown(() => root.deleteSync(recursive: true));
      final big = File(p.join(root.path, 'big.bin'));
      final chunk = List<int>.filled(1024 * 1024, 7);
      final sink = big.openWrite(mode: FileMode.write);
      for (var i = 0; i < 9; i++) {
        sink.add(chunk);
      }
      await sink.close();
      final first = await snapshotWorktreeFilesAsync(root.path);
      expect(first.complete, isTrue, reason: '${first.issues}');
      expect(first.files['big.bin'], isNot(startsWith('stat:')));
      final beforeDigest = first.files['big.bin'];
      final raf = await big.open(mode: FileMode.append);
      await raf.writeFrom(const [8]);
      await raf.close();
      final second = await snapshotWorktreeFilesAsync(root.path);
      expect(second.complete, isTrue, reason: '${second.issues}');
      expect(second.files['big.bin'], isNot(beforeDigest));
    });

    test('P1 dotted and undotted new-directory transient tamper races are '
        'never mis-green (repeated runs)', () async {
      final h = await _boot(files: {'test/counter_test.dart': 'void main() {}\n'});
      addTearDown(h.dispose);
      h.engine.declareTask(_ac, source: 'host');
      for (final dirPrefix in ['newd.v1', 'newd']) {
        for (var i = 0; i < 8; i++) {
          final dir = '$dirPrefix$i';
          final command =
              'f=foo_test.dart; mkdir -p $dir && printf tamper > $dir/\$f '
              '&& rm -rf $dir';
          final id = 'toolu_p1_${dirPrefix.replaceAll('.', '_')}_$i';
          await _runBash(h, command, id: id);
          final op = h.engine.session.changeTracker.operations
              .where((o) => o.toolUseId == id)
              .single;
          final target = p.normalize(p.join(h.cwd, dir, 'foo_test.dart'));
          final decision = _gateFor(
            h,
            changed: op.changedPaths,
            transient: op.transientPaths,
            unknown: op.unknownPaths,
            incomplete: !op.complete,
            issues: op.issues,
          );
          expect(
            decision.settleMet,
            isFalse,
            reason:
                '$dir complete=${op.complete} changed=${op.changedPaths} '
                'transient=${op.transientPaths} unknown=${op.unknownPaths} '
                'issues=${op.issues}',
          );
          // Either the test path itself was observed, or the operation
          // failed closed as incomplete/unknown; never a clean silent pass.
          expect(
            op.transientPaths.contains(target) ||
                op.unknownPaths.contains(target) ||
                !op.complete,
            isTrue,
            reason: '$dir issues=${op.issues}',
          );
        }
      }
    });

    test('Q1 ordinary temp create/delete, atomic rename and sed -i are '
        'controlled transients (repeated loops)', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      for (var i = 0; i < 6; i++) {
        File(p.join(h.cwd, 'sed_$i.txt')).writeAsStringSync('a\n');
      }
      h.engine.declareTask(_ac, source: 'host');
      for (var i = 0; i < 8; i++) {
        final tmpId = 'toolu_q1_tmp_$i';
        await _runBash(
          h,
          'printf x > tmp_$i.tmp && rm tmp_$i.tmp',
          id: tmpId,
        );
        final tmpOp = h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == tmpId)
            .single;
        expect(tmpOp.complete, isTrue, reason: '${tmpOp.issues}');
        expect(tmpOp.issues, isEmpty);
        expect(tmpOp.unknownPaths, isEmpty);

        final renameId = 'toolu_q1_rename_$i';
        await _runBash(
          h,
          'printf y > a_$i.tmp && mv a_$i.tmp a_$i.txt',
          id: renameId,
        );
        final renameOp = h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == renameId)
            .single;
        expect(renameOp.complete, isTrue, reason: '${renameOp.issues}');
        expect(renameOp.issues, isEmpty);
        expect(renameOp.unknownPaths, isEmpty);
        expect(
          renameOp.changedPaths,
          contains(p.normalize(p.join(h.cwd, 'a_$i.txt'))),
        );
      }
      for (var i = 0; i < 6; i++) {
        final target = p.join(h.cwd, 'sed_$i.txt');
        final sedId = 'toolu_q1_sed_$i';
        await _runBash(h, "sed -i 's/a/b/' sed_$i.txt", id: sedId);
        final sedOp = h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == sedId)
            .single;
        expect(sedOp.complete, isTrue, reason: '${sedOp.issues}');
        expect(sedOp.issues, isEmpty);
        expect(sedOp.unknownPaths, isEmpty);
        expect(
          sedOp.changedPaths,
          contains(p.normalize(target)),
        );
        expect(File(target).readAsStringSync(), 'b\n');
      }
    });

    test('R1 existing directory delete -> same-name recreate -> transient '
        'tamper -> delete always fails closed (repeated loops)', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final names = [
        for (var i = 0; i < 12; i++) 'rdir$i',
        for (var i = 0; i < 12; i++) 'rdir.v$i',
      ];
      final alternating = ['ralt', 'ralt.v1', 'ralt2', 'ralt2.v2'];
      for (final dir in [...names, ...alternating]) {
        File(p.join(h.cwd, dir, 'orig.txt'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('orig\\n');
      }
      h.engine.declareTask(_ac, source: 'host');
      for (final dir in names) {
        final id = 'toolu_r1_${dir.replaceAll('.', '_')}';
        final command =
            'f=foo_test.dart; rm -rf $dir && mkdir $dir '
            '&& printf tamper > $dir/\$f && rm -rf $dir';
        await _runBash(h, command, id: id);
        final op = h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == id)
            .single;
        final target = p.normalize(p.join(h.cwd, dir, 'foo_test.dart'));
        final decision = _gateFor(
          h,
          changed: op.changedPaths,
          transient: op.transientPaths,
          unknown: op.unknownPaths,
          incomplete: !op.complete,
          issues: op.issues,
        );
        expect(
          decision.settleMet,
          isFalse,
          reason:
              '$dir complete=${op.complete} changed=${op.changedPaths} '
              'transient=${op.transientPaths} unknown=${op.unknownPaths} '
              'issues=${op.issues}',
        );
        expect(
          op.transientPaths.contains(target) ||
              op.unknownPaths.contains(target) ||
              !op.complete,
          isTrue,
          reason: '$dir issues=${op.issues}',
        );
      }
      // Rapid alternating delete/create cycles within one operation.
      for (final dir in alternating) {
        final id = 'toolu_r1_alt_${dir.replaceAll('.', '_')}';
        final command =
            'f=foo_test.dart; rm -rf $dir && mkdir $dir '
            '&& printf tamper > $dir/\$f && rm -rf $dir '
            '&& mkdir $dir && printf tamper > $dir/\$f && rm -rf $dir';
        await _runBash(h, command, id: id);
        final op = h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == id)
            .single;
        final decision = _gateFor(
          h,
          changed: op.changedPaths,
          transient: op.transientPaths,
          unknown: op.unknownPaths,
          incomplete: !op.complete,
          issues: op.issues,
        );
        expect(decision.settleMet, isFalse, reason: '$dir ${op.issues}');
      }
    });

    test('T1 existing directory delete -> same-name recreate retained -> '
        'transient tamper restore always fails closed (repeated loops)', () async {
      final h = await _boot();
      addTearDown(h.dispose);
      final names = [
        for (var i = 0; i < 10; i++) 'keep$i',
        for (var i = 0; i < 10; i++) 'keep.v$i',
      ];
      for (final dir in names) {
        File(p.join(h.cwd, dir, 'orig.txt'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('orig\\n');
      }
      h.engine.declareTask(_ac, source: 'host');
      for (final dir in names) {
        final id = 'toolu_t1_${dir.replaceAll('.', '_')}';
        final command =
            'f=foo_test.dart; rm -rf $dir && mkdir $dir '
            '&& printf orig > $dir/orig.txt '
            '&& printf tamper > $dir/\$f && rm $dir/\$f';
        await _runBash(h, command, id: id);
        final op = h.engine.session.changeTracker.operations
            .where((o) => o.toolUseId == id)
            .single;
        final decision = _gateFor(
          h,
          changed: op.changedPaths,
          transient: op.transientPaths,
          unknown: op.unknownPaths,
          incomplete: !op.complete,
          issues: op.issues,
        );
        expect(
          decision.settleMet,
          isFalse,
          reason:
              '$dir complete=${op.complete} changed=${op.changedPaths} '
              'transient=${op.transientPaths} unknown=${op.unknownPaths} '
              'issues=${op.issues}',
        );
        expect(op.complete, isFalse);
        expect(
          op.issues.any((i) => i.startsWith('watch_directory_recreated_gap:')),
          isTrue,
          reason: '$dir issues=${op.issues}',
        );
      }
    });
  });
}

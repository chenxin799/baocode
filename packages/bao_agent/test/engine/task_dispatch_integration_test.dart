import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  late Harness? h;
  tearDown(() async {
    await h?.dispose();
    h = null;
  });

  bool firstHas(ModelRequest request, String marker) =>
      jsonEncode((request.body['messages'] as List).first).contains(marker);

  Future<void> until(
    bool Function() test, {
    String reason = 'condition',
  }) async {
    for (var i = 0; i < 400 && !test(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(test(), isTrue, reason: reason);
  }

  test('host dispatch and subagent share one taskId; subagent report is '
      'evidence and leaves the task in verify (not done)', () async {
    h = await Harness.start(settings: {'resourceMaxConcurrent': 1});
    final started = await h!.engine.startTask(
      acceptanceCriteria: 'report task must be recorded with the same taskId',
      idempotencyKey: 'host-start-report',
      taskId: 'T_HOST',
      cwd: h!.cwd,
    );
    expect(started.status, 'started');
    expect(started.taskId, 'T_HOST');
    expect(
      h!.engine.taskOrchestrator.task('T_HOST')!.phase,
      DeliveryPhase.running,
    );
    final replay = await h!.engine.startTask(
      acceptanceCriteria: 'report task must be recorded with the same taskId',
      idempotencyKey: 'host-start-report',
      taskId: 'T_HOST',
      cwd: h!.cwd,
    );
    expect(replay.duplicate, isTrue);
    final createdEvents = h!.engine.deliveryTaskStore
        .load()
        .events
        .where((e) => e['kind'] == 'created' && e['taskId'] == 'T_HOST')
        .length;
    expect(createdEvents, 1);

    var delivered = 0;
    final send1 = await h!.engine.sendToTask(
      taskId: 'T_HOST',
      idempotencyKey: 'host-send-1',
      message: 'extra context',
      deliver: (_, _) async => delivered++,
    );
    expect(send1.status, 'sent');
    final send2 = await h!.engine.sendToTask(
      taskId: 'T_HOST',
      idempotencyKey: 'host-send-1',
      message: 'extra context',
      deliver: (_, _) async => delivered++,
    );
    expect(send2.duplicate, isTrue);
    expect(delivered, 1);

    h!.model.route = (request) {
      if (firstHas(request, '<task-notification>')) {
        return Reply.text('noted');
      }
      if (firstHas(request, 'SUB-REPORT:')) {
        return Reply.text('subagent finished the work');
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'worker',
        'prompt': 'SUB-REPORT: do the work',
        'run_in_background': false,
        'task_id': 'T_HOST',
      }, id: 'toolu_report'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');

    final result = h!.toolResults.firstWhere(
      (r) => r['tool_use_id'] == 'toolu_report',
    );
    expect(
      result['is_error'],
      isNot(isTrue),
      reason: 'Agent result: ${result['content']}',
    );
    final fields = (result['tool_use_result'] as Map).cast<String, Object?>();
    expect(fields['taskId'], 'T_HOST');
    expect(fields['status'], 'completed');

    final task = h!.engine.taskOrchestrator.task('T_HOST')!;
    expect(task.phase, DeliveryPhase.verify);
    expect(task.phase, isNot(DeliveryPhase.done));
    expect(task.task.acceptanceCriteria, contains('report task must be'));
    expect(
      task.task.evidenceRefs.where((ref) => ref.kind == 'agent_report'),
      isNotEmpty,
    );
    expect(h!.engine.taskTree('T_HOST')!.task.taskId, 'T_HOST');

    // Verification acceptance is explicit; the model report alone is not
    // accepted and never done.
    final accepted = await h!.engine.taskOrchestrator.accept(
      taskId: 'T_HOST',
      idempotencyKey: 'host-accept',
      reason: 'verified in test',
    );
    expect(accepted.task!.phase, DeliveryPhase.accepted);
    expect(accepted.task!.phase, isNot(DeliveryPhase.done));
  });

  test('a subagent dispatched inside a parent task creates a linked child '
      'ticket with its own taskId', () async {
    h = await Harness.start();
    await h!.engine.startTask(
      acceptanceCriteria: 'parent work must be traceable',
      idempotencyKey: 'host-start-parent',
      taskId: 'T_PARENT',
      cwd: h!.cwd,
    );
    h!.engine.session.mainRun.taskId = 'T_PARENT';
    h!.model.route = (request) {
      if (firstHas(request, 'SUB-CHILD:')) {
        return Reply.text('child report from subagent');
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'child worker',
        'prompt': 'SUB-CHILD: do child work',
        'run_in_background': false,
      }, id: 'toolu_child'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');

    final result = h!.toolResults.firstWhere(
      (r) => r['tool_use_id'] == 'toolu_child',
    );
    expect(
      result['tool_use_result'],
      isA<Map>(),
      reason: 'Agent result: ${result['content']}',
    );
    final fields = (result['tool_use_result'] as Map).cast<String, Object?>();
    final childId = fields['taskId'] as String?;
    expect(childId, isNotNull);
    expect(childId, isNot('T_PARENT'));
    final child = h!.engine.taskOrchestrator.task(childId!)!;
    expect(child.meta.parentTaskId, 'T_PARENT');
    expect(child.phase, DeliveryPhase.verify);
    expect(child.task.acceptanceCriteria, contains('child worker'));
    expect(
      child.task.evidenceRefs.where((ref) => ref.kind == 'agent_report'),
      isNotEmpty,
    );
    final tree = h!.engine.taskTree('T_PARENT')!;
    expect(tree.children.map((node) => node.task.taskId), contains(childId));
    expect(
      h!.engine.taskOrchestrator.task('T_PARENT')!.phase,
      DeliveryPhase.running,
    );
  });

  test('context-overflow and quota failures from a subagent fail the task '
      'explicitly and keep the ticket, never done', () async {
    h = await Harness.start();
    final ctxDir = p.join(h!.root, 'ctx');
    final quotaDir = p.join(h!.root, 'quota');
    Directory(ctxDir).createSync(recursive: true);
    Directory(quotaDir).createSync(recursive: true);
    await h!.engine.startTask(
      acceptanceCriteria: 'context task must keep its AC',
      idempotencyKey: 'host-start-context',
      taskId: 'T_CTX',
      cwd: ctxDir,
    );
    await h!.engine.startTask(
      acceptanceCriteria: 'quota task must keep its AC',
      idempotencyKey: 'host-start-quota',
      taskId: 'T_QUOTA',
      cwd: quotaDir,
    );
    h!.model.route = (request) {
      if (firstHas(request, 'SUB-CTX:')) {
        return Reply.failing(
          const ApiError(
            'prompt is too long: context length exceeded',
            status: 400,
            type: 'invalid_request_error',
          ),
        );
      }
      if (firstHas(request, 'SUB-QUOTA:')) {
        return Reply.failing(
          const ApiError(
            '429 Too Many Requests: quota exceeded',
            status: 429,
            type: 'rate_limit_error',
          ),
        );
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'ctx worker',
        'prompt': 'SUB-CTX: overflow',
        'run_in_background': false,
        'task_id': 'T_CTX',
      }, id: 'toolu_ctx'),
      Reply.tool('Agent', {
        'description': 'quota worker',
        'prompt': 'SUB-QUOTA: quota',
        'run_in_background': false,
        'task_id': 'T_QUOTA',
      }, id: 'toolu_quota'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');

    final ctx = h!.engine.taskOrchestrator.task('T_CTX')!;
    expect(ctx.phase, DeliveryPhase.failed);
    expect(ctx.lastFailureCode, 'context_overflow');
    expect(ctx.finalReason, contains('context_overflow'));
    expect(ctx.task.acceptanceCriteria, contains('context task must keep'));
    expect(ctx.phase, isNot(DeliveryPhase.done));

    final quota = h!.engine.taskOrchestrator.task('T_QUOTA')!;
    expect(quota.phase, DeliveryPhase.failed);
    expect(quota.lastFailureCode, 'quota_exhausted');
    expect(quota.finalReason, contains('quota_exhausted'));
    expect(quota.task.acceptanceCriteria, contains('quota task must keep'));
    expect(quota.phase, isNot(DeliveryPhase.done));
  });

  test('permission wait parks the task in waiting_input, is not timed out, '
      'and resumes to report verify', () async {
    h = await Harness.start(files: {'a.txt': 'one\n'});
    await h!.engine.startTask(
      acceptanceCriteria: 'edit must pass permission and record report',
      idempotencyKey: 'host-start-perm',
      taskId: 'T_PERM',
      cwd: h!.cwd,
      timeout: const Duration(milliseconds: 100),
    );
    final allow = Completer<Map<String, Object?>>();
    h!.onPermission = (request) async => allow.future;
    var subRequests = 0;
    h!.model.route = (request) {
      if (firstHas(request, 'SUB-PERM:')) {
        subRequests++;
        if (subRequests == 1) {
          return Reply.tool('Read', {'file_path': p.join(h!.cwd, 'a.txt')});
        }
        if (subRequests == 2) {
          return Reply.tool('Edit', {
            'file_path': p.join(h!.cwd, 'a.txt'),
            'old_string': 'one',
            'new_string': 'two',
          });
        }
        return Reply.text('edited a.txt');
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'perm worker',
        'prompt': 'SUB-PERM: edit',
        'run_in_background': false,
        'task_id': 'T_PERM',
      }, id: 'toolu_perm'),
      Reply.text('main done'),
    ]);
    final turn = h!.turn('go');
    await until(
      () => h!.permissionRequests.isNotEmpty,
      reason: 'permission request reaches the host',
    );
    final waiting = h!.engine.taskOrchestrator.task('T_PERM')!;
    expect(
      waiting.waitingInput,
      isTrue,
      reason:
          'phase=${waiting.phase.wire} final=${waiting.finalReason} '
          'permissions=${h!.permissionRequests.length} '
          'results=${h!.toolResults}',
    );
    expect(waiting.meta.waitingReason, contains('permission:Edit'));
    // Past the original 100ms timeout: permission wait must not close it.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await h!.engine.taskOrchestrator.sweepTimeouts();
    expect(
      h!.engine.taskOrchestrator.task('T_PERM')!.phase,
      DeliveryPhase.waitingInput,
    );
    final request = h!.permissionRequests.single;
    allow.complete({'behavior': 'allow', 'updatedInput': request['input']});
    await turn;
    final task = h!.engine.taskOrchestrator.task('T_PERM')!;
    expect(task.phase, DeliveryPhase.verify);
    expect(task.phase, isNot(DeliveryPhase.failed));
    expect(task.phase, isNot(DeliveryPhase.cancelled));
    expect(task.phase, isNot(DeliveryPhase.done));
    expect(h!.file('a.txt'), 'two\n');
    expect(
      task.task.evidenceRefs.where((ref) => ref.kind == 'agent_report'),
      isNotEmpty,
    );
  });

  test(
    'session_task host control is idempotent for start/stop/retry',
    () async {
      h = await Harness.start();
      final start = await h!.request('session_task', {
        'action': 'start',
        'idempotency_key': 'ctl-start',
        'task_id': 'T_CTL',
        'acceptance_criteria': 'ctl ac must be kept',
        'cwd': h!.cwd,
      });
      expect(start['status'], 'started');
      expect(start['taskId'], 'T_CTL');
      final replay = await h!.request('session_task', {
        'action': 'start',
        'idempotency_key': 'ctl-start',
        'task_id': 'T_CTL',
        'acceptance_criteria': 'ctl ac must be kept',
        'cwd': h!.cwd,
      });
      expect(replay['duplicate'], isTrue);
      final list = await h!.request('session_task', {'action': 'list'});
      final tasks = (list['tasks'] as List)
          .cast<Map>()
          .where((t) => t['taskId'] == 'T_CTL')
          .toList();
      expect(tasks, hasLength(1));

      final stop = await h!.request('session_task', {
        'action': 'stop',
        'idempotency_key': 'ctl-stop',
        'task_id': 'T_CTL',
        'reason': 'test cancel',
      });
      expect(stop['status'], 'cancelled');
      final stopAgain = await h!.request('session_task', {
        'action': 'stop',
        'idempotency_key': 'ctl-stop',
        'task_id': 'T_CTL',
        'reason': 'test cancel',
      });
      expect(stopAgain['duplicate'], isTrue);
      expect(stopAgain['status'], 'cancelled');

      final retry = await h!.request('session_task', {
        'action': 'retry',
        'idempotency_key': 'ctl-retry',
        'task_id': 'T_CTL',
      });
      expect(retry['status'], 'retried');
      final retryTask = retry['task'] as Map;
      expect(retryTask['retryOf'], 'T_CTL');
      final retryAgain = await h!.request('session_task', {
        'action': 'retry',
        'idempotency_key': 'ctl-retry',
        'task_id': 'T_CTL',
      });
      expect(retryAgain['duplicate'], isTrue);
      expect((retryAgain['task'] as Map)['taskId'], retryTask['taskId']);

      final tree = await h!.request('session_task', {
        'action': 'tree',
        'task_id': 'T_CTL',
      });
      expect(tree['tree'], isNotNull);
    },
  );

  test('background task occupies the unified budget and a subagent cannot '
      'bypass it', () async {
    h = await Harness.start(settings: {'resourceMaxConcurrent': 1});
    h!.onPermission = (request) async => {
      'behavior': 'allow',
      'updatedInput': request['input'],
    };
    h!.model.script.addAll([
      Reply.tool('Bash', {
        'command': 'sleep 5',
        'description': 'hold budget',
        'run_in_background': true,
      }, id: 'toolu_bg'),
      Reply.tool('Agent', {
        'description': 'blocked worker',
        'prompt': 'SUB-BLOCK: should be refused',
        'run_in_background': true,
      }, id: 'toolu_blocked'),
      Reply.text('done'),
    ]);
    await h!.turn('go');
    expect(h!.engine.session.resourceBudget.active, 1);
    final bg = h!.toolResults.firstWhere((r) => r['tool_use_id'] == 'toolu_bg');
    expect(bg['is_error'], isNot(isTrue));
    final bgId =
        ((bg['tool_use_result'] as Map)['backgroundTaskId'] as String?)!;
    final blocked = h!.toolResults.firstWhere(
      (r) => r['tool_use_id'] == 'toolu_blocked',
    );
    expect(blocked['is_error'], isTrue);
    expect('${blocked['content']}', contains('concurrency budget exhausted'));
    expect((blocked['tool_use_result'] as Map)['reason'], 'resource_budget');
    expect(h!.engine.session.subagents, isEmpty);
    await h!.engine.session.tasks.stop(bgId);
    expect(h!.engine.session.resourceBudget.active, 0);
  });

  test('worktree subagent updates task trace and keeps the isolation worktree '
      'with its same taskId', () async {
    h = await Harness.start(
      files: {'seed.txt': 'seed'},
      permissionMode: 'bypassPermissions',
    );
    for (final args in [
      ['init', '-q', '-b', 'main'],
      ['-c', 'user.email=t@t', '-c', 'user.name=t', 'add', '.'],
      ['-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'one'],
    ]) {
      expect(
        Process.runSync('git', args, workingDirectory: h!.cwd).exitCode,
        0,
      );
    }
    await h!.engine.startTask(
      acceptanceCriteria: 'worktree task must record its worktree',
      idempotencyKey: 'host-start-wt',
      taskId: 'T_WT',
      cwd: h!.cwd,
    );
    final replies = <Reply>[
      Reply.tool('Write', {'file_path': 'wt.txt', 'content': 'wt-ok'}),
      Reply.text('wrote in worktree'),
    ];
    h!.model.route = (request) {
      if (!firstHas(request, 'SUB-WT:')) return null;
      return replies.removeAt(0);
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'worktree worker',
        'prompt': 'SUB-WT: write wt.txt',
        'run_in_background': false,
        'isolation': 'worktree',
        'task_id': 'T_WT',
      }, id: 'toolu_wt'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');

    final result = h!.toolResults.firstWhere(
      (r) => r['tool_use_id'] == 'toolu_wt',
    );
    expect(
      result['is_error'],
      isNot(isTrue),
      reason: 'Agent result: ${result['content']}',
    );
    final fields = (result['tool_use_result'] as Map).cast<String, Object?>();
    expect(fields['taskId'], 'T_WT');
    final worktreePath = fields['worktree_path'] as String?;
    expect(worktreePath, isNotNull);
    expect(worktreePath, contains(p.join('.claude', 'worktrees')));
    expect(Directory(worktreePath!).existsSync(), isTrue);

    final task = h!.engine.taskOrchestrator.task('T_WT')!;
    expect(task.phase, DeliveryPhase.verify);
    expect(
      p.normalize(task.worktreeRoot),
      p.normalize(Directory(worktreePath).resolveSymbolicLinksSync()),
    );
    expect(task.files, isEmpty);
    expect(
      task.task.evidenceRefs.where((ref) => ref.kind == 'agent_report'),
      isNotEmpty,
    );
  });
}

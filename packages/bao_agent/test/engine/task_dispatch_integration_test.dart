import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/acceptance_guard.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

class _AllowVerifier implements TaskVerifier {
  @override
  Future<bool> verify(OrchestratedTask task, {String? reason}) async => true;
}

const _packageJson = '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}';

const _cleanVerifierReport = VerifierRunReport(
  agentName: 'verifier',
  readOnly: true,
  cleanContext: true,
  toolNames: [],
  wrote: false,
);

void _appendTaskEdit(
  Harness h,
  String path,
  String oldText,
  String newText, {
  required String id,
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

void _appendTaskBash(
  Harness h,
  String command,
  int exitCode,
  String output, {
  required String id,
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
      launch: (_, _) async {},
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
      launch: (_, _) async {},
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
    h!.engine.taskOrchestrator.verifier = _AllowVerifier();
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
      launch: (_, _) async {},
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
      launch: (_, _) async {},
    );
    await h!.engine.startTask(
      acceptanceCriteria: 'quota task must keep its AC',
      idempotencyKey: 'host-start-quota',
      taskId: 'T_QUOTA',
      cwd: quotaDir,
      launch: (_, _) async {},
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
      launch: (_, _) async {},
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
      h!.model.route = (request) => Reply.text('ok');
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
      expect(
        stop['status'],
        'cancelled',
        reason: 'task=${h!.engine.taskOrchestrator.task('T_CTL')?.toJson()}',
      );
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
      launch: (_, _) async {},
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

  test('explicit task_id with unresolved dependency refuses dispatch without '
      'running the model', () async {
    h = await Harness.start();
    await h!.engine.startTask(
      acceptanceCriteria: 'dependent task must wait',
      idempotencyKey: 'dep-start',
      taskId: 'T_DEP',
      cwd: h!.cwd,
      dependencies: ['T_MISSING'],
      launch: (_, _) async {},
    );
    expect(
      h!.engine.taskOrchestrator.task('T_DEP')!.phase,
      DeliveryPhase.ready,
    );
    var ran = 0;
    h!.model.route = (request) {
      if (firstHas(request, 'SUB-DEP:')) {
        ran++;
        return Reply.text('ran despite dependency');
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'dep worker',
        'prompt': 'SUB-DEP: should wait',
        'run_in_background': false,
        'task_id': 'T_DEP',
      }, id: 'toolu_dep'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');
    expect(ran, 0);
    final result = h!.toolResults.firstWhere(
      (r) => r['tool_use_id'] == 'toolu_dep',
    );
    expect(result['is_error'], isTrue);
    expect('${result['content']}', contains('cannot start yet'));
    expect(
      h!.engine.taskOrchestrator.task('T_DEP')!.phase,
      DeliveryPhase.ready,
    );
  });

  test('a tool running inside a task shares the task budget slot at total '
      'limit 1', () async {
    h = await Harness.start(
      settings: {'resourceMaxConcurrent': 1},
      permissionMode: 'bypassPermissions',
      files: {'a.txt': 'one\n'},
    );
    await h!.engine.startTask(
      acceptanceCriteria: 'task tool must run',
      idempotencyKey: 'tool-start',
      taskId: 'T_TOOL',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    var subReq = 0;
    h!.model.route = (request) {
      if (firstHas(request, 'SUB-TOOL:')) {
        subReq++;
        if (subReq == 1) {
          return Reply.tool('Read', {'file_path': p.join(h!.cwd, 'a.txt')});
        }
        return Reply.text('done');
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'tool worker',
        'prompt': 'SUB-TOOL: read a.txt',
        'run_in_background': false,
        'task_id': 'T_TOOL',
      }, id: 'toolu_tool'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');
    final sawReject = h!.model.requests.any(
      (r) => jsonEncode(r.body).contains('Concurrency budget exhausted'),
    );
    expect(sawReject, isFalse);
    expect(
      h!.engine.taskOrchestrator.task('T_TOOL')!.phase,
      DeliveryPhase.verify,
    );
  });

  test('host start launches a real subagent; send fails closed without a '
      'live receiver and is not consumed as sent', () async {
    h = await Harness.start();
    var hostRequests = 0;
    h!.model.route = (request) {
      if (firstHas(request, '<task-notification>')) {
        return Reply.text('noted');
      }
      if (firstHas(request, 'HOST-REAL:')) {
        hostRequests++;
        return Reply.text('real worker reported');
      }
      return null;
    };
    final started = await h!.engine.startTask(
      acceptanceCriteria: 'HOST-REAL: do real work',
      idempotencyKey: 'real-start',
      taskId: 'T_REAL',
      cwd: h!.cwd,
    );
    expect(started.status, 'started');
    final bound = h!.engine.taskOrchestrator.task('T_REAL')!;
    expect(bound.agentId, isNotNull);
    expect(h!.engine.session.subagents, isNotEmpty);
    final sent = await h!.engine.sendToTask(
      taskId: 'T_REAL',
      idempotencyKey: 'real-send',
      message: 'more context',
    );
    expect(sent.status, 'sent');
    await until(
      () => hostRequests >= 1,
      reason: 'host-launched background subagent made a model request',
    );
    expect(hostRequests, greaterThanOrEqualTo(1));

    final otherDirPath = p.join(h!.root, 'noworker');
    Directory(otherDirPath).createSync(recursive: true);
    await h!.engine.taskOrchestrator.start(
      acceptanceCriteria: 'no worker task',
      idempotencyKey: 'no-worker',
      taskId: 'T_NOWORKER',
      cwd: otherDirPath,
      ownerId: h!.engine.session.sessionId,
      autoStart: false,
    );
    await expectLater(
      h!.engine.sendToTask(
        taskId: 'T_NOWORKER',
        idempotencyKey: 'no-send',
        message: 'dropped?',
      ),
      throwsA(isA<OrchestrationDeliveryRejected>()),
    );
    // A rejected delivery did not consume the key as sent/indeterminate.
    await expectLater(
      h!.engine.sendToTask(
        taskId: 'T_NOWORKER',
        idempotencyKey: 'no-send',
        message: 'dropped?',
      ),
      throwsA(isA<OrchestrationDeliveryRejected>()),
    );
  });

  test('cancelling a task stops every subagent bound to it', () async {
    h = await Harness.start(permissionMode: 'bypassPermissions');
    await h!.engine.startTask(
      acceptanceCriteria: 'cancel both workers',
      idempotencyKey: 'multi-start',
      taskId: 'T_MULTI',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    final counts = <String, int>{};
    h!.model.route = (request) {
      for (final tag in ['SUB-A:', 'SUB-B:']) {
        if (firstHas(request, tag)) {
          counts[tag] = (counts[tag] ?? 0) + 1;
          if (counts[tag] == 1) {
            return Reply.tool('Bash', {
              'command': 'sleep 6',
              'description': 'hold $tag',
            });
          }
          return Reply.text('done $tag');
        }
      }
      return null;
    };
    h!.model.script.addAll([
      Reply.tool('Agent', {
        'description': 'worker A',
        'prompt': 'SUB-A: start',
        'run_in_background': true,
        'task_id': 'T_MULTI',
      }, id: 'toolu_a'),
      Reply.tool('Agent', {
        'description': 'worker B',
        'prompt': 'SUB-B: start',
        'run_in_background': true,
        'task_id': 'T_MULTI',
      }, id: 'toolu_b'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');
    await until(
      () => (counts['SUB-A:'] ?? 0) >= 1 && (counts['SUB-B:'] ?? 0) >= 1,
      reason: 'both subagents reached the model',
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(h!.engine.taskOrchestrator.task('T_MULTI')!.agentIds, hasLength(2));
    final stopped = await h!.engine.stopTask(
      taskId: 'T_MULTI',
      idempotencyKey: 'multi-stop',
      reason: 'cancel all',
    );
    expect(stopped.task!.phase, DeliveryPhase.cancelled);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final runningAgents = h!.engine.session.tasks.running
        .where((task) => task.type == 'local_agent')
        .toList();
    expect(runningAgents, isEmpty);
  });

  test('adoptShell budget refusal leaves the command foreground and creates '
      'no unleased background shell', () async {
    h = await Harness.start(
      settings: {'resourceMaxConcurrent': 1},
      permissionMode: 'bypassPermissions',
    );
    h!.model.script.addAll([
      Reply.tool('Bash', {
        'command': 'sleep 6',
        'description': 'hold one slot',
        'run_in_background': true,
      }, id: 'toolu_bg1'),
      Reply.tool('Bash', {
        'command': 'sleep 2',
        'description': 'fg to move',
        'run_in_background': false,
      }, id: 'toolu_fg1'),
      Reply.text('main done'),
    ]);
    final turning = h!.turn('go');
    await until(
      () => h!.engine.session.tasks.foreground.containsKey('toolu_fg1'),
      reason: 'foreground bash started',
    );
    Object? error;
    try {
      await h!.request('background_tasks', {'tool_use_id': 'toolu_fg1'});
    } on Object catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    final foreground = h!.engine.session.tasks.foreground['toolu_fg1']!;
    expect(foreground.task, isNull);
    expect(
      h!.engine.session.tasks.tasks.values.where(
        (task) => task.toolUseId == 'toolu_fg1',
      ),
      isEmpty,
    );
    final backgroundedShells = h!.engine.session.tasks.running
        .where((task) => task.isShell && task.backgrounded)
        .toList();
    expect(backgroundedShells, hasLength(1));
    expect(backgroundedShells.single.budgetLease, isNotNull);
    expect(h!.engine.session.resourceBudget.active, 1);
    await turning;
    for (final task in [...h!.engine.session.tasks.running]) {
      await h!.engine.session.tasks.stop(task.id);
    }
  });

  test('a background shell owned by a task is bound and stopped on task '
      'cancel', () async {
    h = await Harness.start(permissionMode: 'bypassPermissions');
    await h!.engine.startTask(
      acceptanceCriteria: 'owns background shell',
      idempotencyKey: 'bg-task-start',
      taskId: 'T_BG',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    h!.engine.session.mainRun.taskId = 'T_BG';
    h!.model.script.addAll([
      Reply.tool('Bash', {
        'command': 'sleep 6',
        'description': 'owned shell',
        'run_in_background': true,
      }, id: 'toolu_owned_bg'),
      Reply.text('main done'),
    ]);
    await h!.turn('go');
    final task = h!.engine.taskOrchestrator.task('T_BG')!;
    expect(task.backgroundTaskIds, isNotEmpty);
    final shellId = task.backgroundTaskIds.single;
    final shell = h!.engine.session.tasks[shellId]!;
    expect(shell.status.done, isFalse);
    await h!.engine.stopTask(
      taskId: 'T_BG',
      idempotencyKey: 'bg-task-stop',
      reason: 'cancel owned shell',
    );
    await until(
      () => shell.status.done,
      reason: 'owned background shell stopped with task',
    );
    expect(
      h!.engine.taskOrchestrator.task('T_BG')!.phase,
      DeliveryPhase.cancelled,
    );
    h!.engine.session.mainRun.taskId = null;
  });

  test('engine orchestrator uses the real HostAcceptance verifier port and '
      'acceptance fails closed without a host-recorded independent run', () async {
    h = await Harness.start(files: {'a.txt': 'hello'});
    await h!.engine.startTask(
      acceptanceCriteria: 'a.txt must contain world',
      idempotencyKey: 'host-verifier-start',
      taskId: 'T_VERIFY',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    final task = h!.engine.taskOrchestrator.task('T_VERIFY')!;
    expect(task.phase, DeliveryPhase.running);
    expect(
      h!.engine.taskOrchestrator.verifier,
      isA<HostAcceptanceTaskVerifier>(),
    );
    final rejected = await h!.engine.taskOrchestrator.accept(
      taskId: 'T_VERIFY',
      idempotencyKey: 'host-verifier-accept-no-run',
    );
    expect(rejected.status, 'failed');
    expect(
      h!.engine.taskOrchestrator.task('T_VERIFY')!.lastFailureCode,
      OrchestrationFailureCode.verificationRejected,
    );
    expect(
      h!.engine.taskOrchestrator.task('T_VERIFY')!.phase,
      DeliveryPhase.failed,
    );
  });

  test('HostAcceptanceTaskVerifier accepts only with a valid independent '
      'host verifier run (fixture allowed only when trusted)', () async {
    h = await Harness.start(
      files: {'a.txt': 'hello'},
      trustInjectedGoalVerifier: true,
    );
    await h!.engine.startTask(
      acceptanceCriteria: 'a.txt must contain world',
      idempotencyKey: 'host-verifier-fixture-start',
      taskId: 'T_VERIFY_OK',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    final task = h!.engine.deliveryTaskStore.task('T_VERIFY_OK')!;
    final verifier = h!.engine.taskOrchestrator.verifier!;
    expect(verifier, isA<HostAcceptanceTaskVerifier>());
    final digest = await (verifier as HostAcceptanceTaskVerifier)
        .evidenceDigestFor(h!.engine.taskOrchestrator.task('T_VERIFY_OK')!);
    final run = HostFactRecorder.recordVerifierRun(
      session: h!.engine.session,
      cwd: h!.cwd,
      runId: 'vrun_host_port_1',
      task: task,
      verdict: const VerifierVerdict(VerdictKind.met, reason: 'checked'),
      report: _cleanVerifierReport,
      independent: true,
      fixture: true,
      evidenceDigest: digest,
    );
    expect(run, isNotNull);
    final accepted = await h!.engine.taskOrchestrator.accept(
      taskId: 'T_VERIFY_OK',
      idempotencyKey: 'host-verifier-fixture-accept',
    );
    expect(accepted.status, 'accepted');
    expect(accepted.task!.phase, DeliveryPhase.accepted);
  });

  test('HostAcceptanceTaskVerifier accepts changed code + passing tests with '
      'a real independent host verifier run bound to the current bundle '
      'digest (High-1), while a stale digest run is rejected (Medium-1) and '
      'the task baseline records its session startIndex (Medium-2)', () async {
    h = await Harness.start(
      files: {
        'lib/foo.dart': 'int a() => 1;',
        'package.json': _packageJson,
      },
    );
    h!.model.script.add(Reply.text('ready'));
    await h!.turn('boot');
    // Evidence recorded before the task starts must not be audited as part
    // of this task's window (Medium-2).
    _appendTaskBash(
      h!,
      'npm test',
      1,
      'pre-task failure',
      id: 'toolu_pre_task_failure',
    );
    final chainBefore = h!.engine.session.store.chain.length;
    await h!.engine.startTask(
      acceptanceCriteria: 'lib/foo.dart must contain 2 and npm tests pass',
      idempotencyKey: 'changed-code-start',
      taskId: 'T_CHANGED',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    final orchestrator = h!.engine.taskOrchestrator;
    final startedTask = h!.engine.deliveryTaskStore.task('T_CHANGED')!;
    expect(startedTask.baseline.startIndex, chainBefore);
    final path = p.join(h!.cwd, 'lib/foo.dart');
    File(path).writeAsStringSync('int a() => 2;');
    _appendTaskEdit(
      h!,
      path,
      'int a() => 1;',
      'int a() => 2;',
      id: 'toolu_changed_edit',
    );
    _appendTaskBash(
      h!,
      'npm test',
      0,
      'All tests passed',
      id: 'toolu_changed_test',
    );
    final verifier = orchestrator.verifier! as HostAcceptanceTaskVerifier;
    final digest = await verifier.evidenceDigestFor(
      orchestrator.task('T_CHANGED')!,
    );
    final run = HostFactRecorder.recordVerifierRun(
      session: h!.engine.session,
      cwd: h!.cwd,
      runId: 'vrun_changed_real',
      task: h!.engine.deliveryTaskStore.task('T_CHANGED')!,
      verdict: const VerifierVerdict(VerdictKind.met, reason: 'checked 2'),
      report: _cleanVerifierReport,
      independent: true,
      fixture: false,
      evidenceDigest: digest,
    );
    expect(run, isNotNull);
    final accepted = await orchestrator.accept(
      taskId: 'T_CHANGED',
      idempotencyKey: 'changed-code-accept',
    );
    expect(
      accepted.status,
      'accepted',
      reason: '${accepted.message} ${accepted.task?.lastFailureCode}',
    );
    expect(accepted.task!.phase, DeliveryPhase.accepted);

    // A valid run recorded for an earlier bundle cannot accept newer edits.
    await h!.engine.startTask(
      acceptanceCriteria: 'lib/foo.dart must contain 3 and npm tests pass',
      idempotencyKey: 'stale-digest-start',
      taskId: 'T_STALE',
      cwd: h!.cwd,
      checkConflicts: false,
      launch: (_, _) async {},
    );
    final staleTask = h!.engine.deliveryTaskStore.task('T_STALE')!;
    expect(staleTask.baseline.startIndex, isNotNull);
    File(path).writeAsStringSync('int a() => 3;');
    _appendTaskEdit(
      h!,
      path,
      'int a() => 2;',
      'int a() => 3;',
      id: 'toolu_stale_edit_1',
    );
    _appendTaskBash(
      h!,
      'npm test',
      0,
      'All tests passed',
      id: 'toolu_stale_test_1',
    );
    final oldDigest = await verifier.evidenceDigestFor(
      orchestrator.task('T_STALE')!,
    );
    final staleRun = HostFactRecorder.recordVerifierRun(
      session: h!.engine.session,
      cwd: h!.cwd,
      runId: 'vrun_stale_digest',
      task: h!.engine.deliveryTaskStore.task('T_STALE')!,
      verdict: const VerifierVerdict(VerdictKind.met, reason: 'stale'),
      report: _cleanVerifierReport,
      independent: true,
      fixture: false,
      evidenceDigest: oldDigest,
    );
    expect(staleRun, isNotNull);
    File(path).writeAsStringSync('int a() => 4;');
    _appendTaskEdit(
      h!,
      path,
      'int a() => 3;',
      'int a() => 4;',
      id: 'toolu_stale_edit_2',
    );
    final rejected = await orchestrator.accept(
      taskId: 'T_STALE',
      idempotencyKey: 'stale-digest-accept',
    );
    expect(rejected.status, 'failed');
    expect(
      orchestrator.task('T_STALE')!.lastFailureCode,
      OrchestrationFailureCode.verificationRejected,
    );
  });

  test('production HostAcceptanceTaskVerifier rejects fixture and '
      'non-independent verifier runs even with the current digest', () async {
    h = await Harness.start(
      files: {
        'lib/foo.dart': 'int a() => 1;',
        'package.json': _packageJson,
      },
    );
    h!.model.script.add(Reply.text('ready'));
    await h!.turn('boot');
    await h!.engine.startTask(
      acceptanceCriteria: 'lib/foo.dart must contain 2 and npm tests pass',
      idempotencyKey: 'neg-fixture-start',
      taskId: 'T_NEG_FIXTURE',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    final orchestrator = h!.engine.taskOrchestrator;
    final path = p.join(h!.cwd, 'lib/foo.dart');
    File(path).writeAsStringSync('int a() => 2;');
    _appendTaskEdit(
      h!,
      path,
      'int a() => 1;',
      'int a() => 2;',
      id: 'toolu_neg_edit_1',
    );
    _appendTaskBash(
      h!,
      'npm test',
      0,
      'All tests passed',
      id: 'toolu_neg_test_1',
    );
    final verifier = orchestrator.verifier! as HostAcceptanceTaskVerifier;
    final fixtureDigest = await verifier.evidenceDigestFor(
      orchestrator.task('T_NEG_FIXTURE')!,
    );
    final fixtureRun = HostFactRecorder.recordVerifierRun(
      session: h!.engine.session,
      cwd: h!.cwd,
      runId: 'vrun_neg_fixture',
      task: h!.engine.deliveryTaskStore.task('T_NEG_FIXTURE')!,
      verdict: const VerifierVerdict(VerdictKind.met, reason: 'fixture'),
      report: _cleanVerifierReport,
      independent: true,
      fixture: true,
      evidenceDigest: fixtureDigest,
    );
    expect(fixtureRun, isNotNull);
    final fixtureRejected = await orchestrator.accept(
      taskId: 'T_NEG_FIXTURE',
      idempotencyKey: 'neg-fixture-accept',
    );
    expect(fixtureRejected.status, 'failed');
    expect(
      orchestrator.task('T_NEG_FIXTURE')!.lastFailureCode,
      OrchestrationFailureCode.verificationRejected,
    );

    await h!.engine.startTask(
      acceptanceCriteria: 'lib/foo.dart must contain 3 and npm tests pass',
      idempotencyKey: 'neg-nonindependent-start',
      taskId: 'T_NEG_IND',
      cwd: h!.cwd,
      checkConflicts: false,
      launch: (_, _) async {},
    );
    File(path).writeAsStringSync('int a() => 3;');
    _appendTaskEdit(
      h!,
      path,
      'int a() => 2;',
      'int a() => 3;',
      id: 'toolu_neg_edit_2',
    );
    _appendTaskBash(
      h!,
      'npm test',
      0,
      'All tests passed',
      id: 'toolu_neg_test_2',
    );
    final nonIndDigest = await verifier.evidenceDigestFor(
      orchestrator.task('T_NEG_IND')!,
    );
    final nonIndRun = HostFactRecorder.recordVerifierRun(
      session: h!.engine.session,
      cwd: h!.cwd,
      runId: 'vrun_neg_nonind',
      task: h!.engine.deliveryTaskStore.task('T_NEG_IND')!,
      verdict: const VerifierVerdict(VerdictKind.met, reason: 'non-independent'),
      report: _cleanVerifierReport,
      independent: false,
      fixture: false,
      evidenceDigest: nonIndDigest,
    );
    expect(nonIndRun, isNotNull);
    final nonIndRejected = await orchestrator.accept(
      taskId: 'T_NEG_IND',
      idempotencyKey: 'neg-nonindependent-accept',
    );
    expect(nonIndRejected.status, 'failed');
    expect(
      orchestrator.task('T_NEG_IND')!.lastFailureCode,
      OrchestrationFailureCode.verificationRejected,
    );
  });

  test('shared worktree concurrency is rejected by explicit-scope conflict '
      'check or stays fail-closed at acceptance (AC4 does not assume AC3 '
      'attribution solved external writers)', () async {
    h = await Harness.start(files: {'a.txt': 'hello'});
    await h!.engine.startTask(
      acceptanceCriteria: 'first shared task',
      idempotencyKey: 'shared-first',
      taskId: 'T_SH1',
      cwd: h!.cwd,
      launch: (_, _) async {},
    );
    await expectLater(
      h!.engine.startTask(
        acceptanceCriteria: 'second conflicting shared task',
        idempotencyKey: 'shared-second-conflict',
        taskId: 'T_SH2',
        cwd: h!.cwd,
        launch: (_, _) async {},
      ),
      throwsA(
        isA<OrchestrationError>().having(
          (error) => error.code,
          'code',
          OrchestrationErrorCode.sharedWorktree,
        ),
      ),
    );
    final second = await h!.engine.startTask(
      acceptanceCriteria: 'second shared task opts out of explicit scope',
      idempotencyKey: 'shared-second-optout',
      taskId: 'T_SH3',
      cwd: h!.cwd,
      checkConflicts: false,
      launch: (_, _) async {},
    );
    expect(second.status, 'started');
    final rejected = await h!.engine.taskOrchestrator.accept(
      taskId: 'T_SH3',
      idempotencyKey: 'shared-second-accept',
    );
    expect(rejected.status, 'failed');
    expect(
      h!.engine.taskOrchestrator.task('T_SH3')!.lastFailureCode,
      OrchestrationFailureCode.verificationRejected,
    );
  });
}

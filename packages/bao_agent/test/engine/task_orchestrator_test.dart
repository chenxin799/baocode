import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _AllowVerifier implements TaskVerifier {
  @override
  Future<bool> verify(OrchestratedTask task, {String? reason}) async => true;
}

Matcher _throwsCode(String code) => throwsA(
  isA<OrchestrationError>().having((error) => error.code, 'code', code),
);

Future<Matcher> _throwsCodeAsync(Future<Object?> future, String code) async {
  await expectLater(future, _throwsCode(code));
  return anything;
}

void main() {
  late Directory root;
  late String deliverFile;
  late DateTime now;

  setUp(() {
    root = Directory.systemTemp.createTempSync('orch_ac4_');
    deliverFile = p.join(root.path, 'state', 'session.delivery-state.jsonl');
    now = DateTime.utc(2026, 12, 16, 12);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  String dir(String name) {
    final path = p.join(root.path, name);
    Directory(path).createSync(recursive: true);
    return path;
  }

  TaskOrchestrator orchestrator({
    int budget = 8,
    bool autoRecover = true,
    ResourceBudget? resourceBudget,
  }) {
    final store = DeliveryTaskStore.openFile(
      deliverFile,
      sessionId: 'test-session',
    );
    return TaskOrchestrator.openFile(
      store,
      sessionId: 'test-session',
      budget: resourceBudget ?? ResourceBudget(totalLimit: budget),
      clock: () => now,
      verifier: _AllowVerifier(),
      autoRecover: autoRecover,
    );
  }

  Future<OrchestrationResult> start(
    TaskOrchestrator o, {
    required String key,
    required String taskId,
    required String cwd,
    String ac = 'a.txt must contain world',
    List<String> dependencies = const [],
    List<String> files = const [],
    String? parentTaskId,
    Duration? timeout,
    bool checkConflicts = true,
    bool autoStart = true,
    Future<void> Function(OrchestratedTask, CancelToken)? launch,
  }) => o.start(
    acceptanceCriteria: ac,
    userWords: 'do $taskId',
    idempotencyKey: key,
    taskId: taskId,
    cwd: cwd,
    dependencies: dependencies,
    files: files,
    parentTaskId: parentTaskId,
    timeout: timeout,
    checkConflicts: checkConflicts,
    autoStart: autoStart,
    launch: launch,
  );

  test('diamond dependency: sequential wait, independent parallel, acceptance '
      'unblocks dependents', () async {
    final o = orchestrator(budget: 4);
    final d = dir('d');
    final b = dir('b');
    final c = dir('c');
    final a = dir('a');
    await start(o, key: 'd-start', taskId: 'T_D', cwd: d);
    expect(o.task('T_D')!.phase, DeliveryPhase.running);

    final rb = await start(
      o,
      key: 'b-start',
      taskId: 'T_B',
      cwd: b,
      dependencies: ['T_D'],
    );
    expect(rb.status, 'waiting');
    expect(o.task('T_B')!.phase, DeliveryPhase.ready);
    final rc = await start(
      o,
      key: 'c-start',
      taskId: 'T_C',
      cwd: c,
      dependencies: ['T_D'],
    );
    expect(rc.status, 'waiting');
    final ra = await start(
      o,
      key: 'a-start',
      taskId: 'T_A',
      cwd: a,
      dependencies: ['T_B', 'T_C'],
    );
    expect(ra.status, 'waiting');

    final acceptedD = await o.complete(
      taskId: 'T_D',
      accept: true,
      idempotencyKey: 'd-accept',
    );
    expect(acceptedD.status, 'accepted');
    expect(o.task('T_B')!.phase, DeliveryPhase.running);
    expect(o.task('T_C')!.phase, DeliveryPhase.running);
    expect(o.task('T_A')!.phase, DeliveryPhase.ready);

    await o.complete(taskId: 'T_B', accept: true, idempotencyKey: 'b-accept');
    expect(o.task('T_A')!.phase, DeliveryPhase.ready);
    await o.complete(taskId: 'T_C', accept: true, idempotencyKey: 'c-accept');
    expect(o.task('T_A')!.phase, DeliveryPhase.running);
    final acceptedA = await o.complete(
      taskId: 'T_A',
      accept: true,
      idempotencyKey: 'a-accept',
    );
    expect(acceptedA.task!.phase, DeliveryPhase.accepted);
    // No task was ever settled to done by the orchestrator.
    expect(
      o.tasks().where((task) => task.phase == DeliveryPhase.done),
      isEmpty,
    );
    expect(o.dependentsOf('T_D'), containsAll(['T_B', 'T_C']));
    expect(o.tree('T_D'), isNotNull);
  });

  test(
    'dependency cycle (direct and via forward reference) is refused',
    () async {
      final o = orchestrator();
      final a = dir('a');
      final b = dir('b');
      // Forward dependency A -> B is allowed as a pending wait...
      final first = await start(
        o,
        key: 'a-start',
        taskId: 'T_A',
        cwd: a,
        dependencies: ['T_B'],
      );
      expect(first.status, 'waiting');
      // ...but B -> A closes a cycle and is refused before creating a task.
      await _throwsCodeAsync(
        start(o, key: 'b-start', taskId: 'T_B', cwd: b, dependencies: ['T_A']),
        OrchestrationErrorCode.dependencyCycle,
      );
      expect(o.task('T_B'), isNull);
      // Self dependency is refused too.
      await _throwsCodeAsync(
        start(
          o,
          key: 'self',
          taskId: 'T_SELF',
          cwd: a,
          dependencies: ['T_SELF'],
        ),
        OrchestrationErrorCode.dependencyCycle,
      );
    },
  );

  test('shared worktree and conflicting files are refused for independent '
      'tasks, allowed for a dependent chain', () async {
    final o = orchestrator();
    final one = dir('one');
    final two = dir('two');
    final shared = p.join(root.path, 'shared.txt');
    await start(
      o,
      key: 'one-start',
      taskId: 'T_ONE',
      cwd: one,
      files: ['a.txt'],
    );
    await _throwsCodeAsync(
      start(o, key: 'same-wt', taskId: 'T_SAME', cwd: one),
      OrchestrationErrorCode.sharedWorktree,
    );
    await start(
      o,
      key: 'same-file',
      taskId: 'T_FILE_A',
      cwd: two,
      files: [shared],
    );
    await _throwsCodeAsync(
      start(
        o,
        key: 'same-file-2',
        taskId: 'T_FILE_B',
        cwd: dir('three'),
        files: [shared],
      ),
      OrchestrationErrorCode.fileConflict,
    );
    // A dependent task may reuse the same worktree/files sequentially.
    final dependent = await start(
      o,
      key: 'dep-start',
      taskId: 'T_DEP',
      cwd: one,
      files: ['a.txt'],
      dependencies: ['T_ONE'],
    );
    expect(dependent.status, 'waiting');
    expect(o.task('T_DEP')!.phase, DeliveryPhase.ready);
  });

  test('unusable and stale baselines are detected and fail closed with the '
      'ticket kept', () async {
    final store = DeliveryTaskStore.openFile(
      deliverFile,
      sessionId: 'test-session',
    );
    final o = orchestrator();
    final d = dir('stale');
    final taskDir = DeliveryWorktree.resolve(d);
    store.createTask(
      acceptanceCriteria: 'old baseline task must fail closed',
      userWords: 'old',
      idempotencyKey: 'old-create',
      actor: DeliveryActor.host,
      sessionId: 'test-session',
      taskId: 'T_OLD',
      baseline: DeliveryBaseline.unavailable(
        source: 'test',
        worktreeRoot: taskDir.root,
        worktreeVersion: taskDir.version,
      ),
      worktree: taskDir,
    );
    final failedOld = await o.startTask('T_OLD', idempotencyKey: 'old-start');
    expect(failedOld.task!.phase, DeliveryPhase.failed);
    expect(failedOld.task!.finalReason, contains('stale_baseline'));
    expect(failedOld.task!.task.acceptanceCriteria, contains('old baseline'));

    // A captured baseline whose files changed under it is stale at start.
    await start(
      o,
      key: 'cap-create',
      taskId: 'T_CAP',
      cwd: d,
      autoStart: false,
    );
    File(p.join(d, 'changed.txt')).writeAsStringSync('new');
    final failedCap = await o.startTask('T_CAP', idempotencyKey: 'cap-start');
    expect(failedCap.task!.phase, DeliveryPhase.failed);
    expect(failedCap.task!.finalReason, contains('stale_baseline'));
    expect(o.checkBaseline('T_CAP'), isNotNull);

    // Creating with an explicitly unusable baseline is refused too.
    await _throwsCodeAsync(
      o.start(
        acceptanceCriteria: 'unusable baseline must be refused',
        idempotencyKey: 'bad-baseline',
        taskId: 'T_BAD',
        baseline: DeliveryBaseline.unavailable(source: 'test'),
        worktree: taskDir,
      ),
      OrchestrationErrorCode.staleBaseline,
    );
  });

  test('failure propagates to dependents and retries are bounded and '
      'idempotent', () async {
    final o = orchestrator();
    var launchCount = 0;
    final d = dir('d');
    await start(
      o,
      key: 'd-start',
      taskId: 'T_D',
      cwd: d,
      launch: (_, _) async => launchCount++,
    );
    await start(
      o,
      key: 'b-start',
      taskId: 'T_B',
      cwd: dir('b'),
      dependencies: ['T_D'],
    );
    await start(
      o,
      key: 'a-start',
      taskId: 'T_A',
      cwd: dir('a'),
      dependencies: ['T_B'],
    );
    final failed = await o.fail(
      taskId: 'T_D',
      code: 'boom',
      reason: 'dependency failed test',
      idempotencyKey: 'd-fail',
    );
    expect(failed.task!.phase, DeliveryPhase.failed);
    expect(o.task('T_B')!.phase, DeliveryPhase.failed);
    expect(o.task('T_A')!.phase, DeliveryPhase.failed);
    expect(o.task('T_B')!.finalReason, contains('dependency_failed'));
    expect(o.task('T_A')!.task.acceptanceCriteria, isNotEmpty);
    expect(o.task('T_D')!.phase, isNot(DeliveryPhase.done));
    expect(launchCount, 1);

    final r1 = await o.retry(taskId: 'T_D', idempotencyKey: 'retry-1', cwd: d);
    expect(r1.status, 'retried');
    expect(r1.task!.meta.retryOf, 'T_D');
    expect(r1.task!.attempt, 2);
    expect(r1.task!.phase, DeliveryPhase.running);
    final retryTaskId = r1.task!.taskId;

    final replay = await o.retry(
      taskId: 'T_D',
      idempotencyKey: 'retry-1',
      cwd: d,
    );
    expect(replay.duplicate, isTrue);
    expect(replay.task!.taskId, retryTaskId);
    final allTasks = o.tasks();
    expect(allTasks.where((task) => task.meta.retryOf == 'T_D'), hasLength(1));

    await o.fail(
      taskId: retryTaskId,
      code: 'boom',
      reason: 'second attempt failed',
      idempotencyKey: 'retry-1-fail',
    );
    final r2 = await o.retry(
      taskId: retryTaskId,
      idempotencyKey: 'retry-2',
      cwd: d,
    );
    expect(r2.task!.attempt, 3);
    await o.fail(
      taskId: r2.task!.taskId,
      code: 'boom',
      reason: 'third attempt failed',
      idempotencyKey: 'retry-2-fail',
    );
    await _throwsCodeAsync(
      o.retry(taskId: r2.task!.taskId, idempotencyKey: 'retry-3', cwd: d),
      OrchestrationErrorCode.retryLimit,
    );
  });

  test('start/send/stop idempotency keys never duplicate tasks, deliveries, '
      'events or cancel unrelated tasks', () async {
    final o = orchestrator();
    var launches = 0;
    final d = dir('d');
    final one = start(
      o,
      key: 'idem-start',
      taskId: 'T_1',
      cwd: d,
      launch: (_, _) async => launches++,
    );
    final two = start(
      o,
      key: 'idem-start',
      taskId: 'T_1',
      cwd: d,
      launch: (_, _) async => launches++,
    );
    final results = await Future.wait([one, two]);
    expect(results[0].taskId, 'T_1');
    expect(results[1].taskId, 'T_1');
    expect(results.where((r) => !r.duplicate), hasLength(1));
    expect(launches, 1);
    final createdEvents = o.store
        .load()
        .events
        .where((e) => e['kind'] == 'created' && e['taskId'] == 'T_1')
        .length;
    expect(createdEvents, 1);

    final replay = await start(o, key: 'idem-start', taskId: 'T_1', cwd: d);
    expect(replay.duplicate, isTrue);
    await _throwsCodeAsync(
      start(o, key: 'idem-start', taskId: 'T_2', cwd: d, ac: 'different ac'),
      OrchestrationErrorCode.idempotencyConflict,
    );
    await start(o, key: 'other-start', taskId: 'T_2', cwd: dir('two'));

    var delivered = 0;
    final sent = await o.send(
      taskId: 'T_1',
      idempotencyKey: 'send-1',
      message: 'hello',
      deliver: (_, message) async => delivered++,
    );
    expect(sent.status, 'sent');
    final sentAgain = await o.send(
      taskId: 'T_1',
      idempotencyKey: 'send-1',
      message: 'hello',
      deliver: (_, message) async => delivered++,
    );
    expect(sentAgain.duplicate, isTrue);
    expect(delivered, 1);
    await _throwsCodeAsync(
      o.send(
        taskId: 'T_1',
        idempotencyKey: 'send-1',
        message: 'other message',
        deliver: (_, message) async => delivered++,
      ),
      OrchestrationErrorCode.idempotencyConflict,
    );

    // Another owner may not cancel T_1.
    await _throwsCodeAsync(
      o.stop(
        taskId: 'T_1',
        idempotencyKey: 'stop-other-owner',
        requesterId: 'someone-else',
      ),
      OrchestrationErrorCode.notOwned,
    );
    expect(o.task('T_1')!.phase, DeliveryPhase.running);

    final stop1 = await o.stop(taskId: 'T_1', idempotencyKey: 'stop-1');
    expect(stop1.status, 'cancelled');
    expect(stop1.task!.phase, DeliveryPhase.cancelled);
    final stop2 = await o.stop(taskId: 'T_1', idempotencyKey: 'stop-1');
    expect(stop2.duplicate, isTrue);
    final stopOtherKey = await o.stop(taskId: 'T_1', idempotencyKey: 'stop-2');
    expect(stopOtherKey.duplicate, isTrue);
    expect(stopOtherKey.task!.phase, DeliveryPhase.cancelled);
    final cancelEventsBefore = o.store
        .load()
        .events
        .where((e) => e['taskId'] == 'T_1' && e['kind'] == 'transition')
        .length;
    await o.stop(taskId: 'T_1', idempotencyKey: 'stop-3');
    final cancelEventsAfter = o.store
        .load()
        .events
        .where((e) => e['taskId'] == 'T_1' && e['kind'] == 'transition')
        .length;
    expect(cancelEventsAfter, cancelEventsBefore);
    // The unrelated task is untouched.
    expect(o.task('T_2')!.phase, DeliveryPhase.running);
  });

  test('parent cancel cascades to queued children and fails dependency '
      'dependents, leaving unrelated tasks running', () async {
    final o = orchestrator(budget: 2);
    final launched = <String>[];
    final parentDir = dir('parent');
    final unrelatedDir = dir('unrelated');
    await start(
      o,
      key: 'parent-start',
      taskId: 'T_PARENT',
      cwd: parentDir,
      launch: (task, _) async => launched.add(task.taskId),
    );
    await start(
      o,
      key: 'unrelated-start',
      taskId: 'T_UNRELATED',
      cwd: unrelatedDir,
      launch: (task, _) async => launched.add(task.taskId),
    );
    // Budget is full: the child and grandchild are created but queued.
    final child = await start(
      o,
      key: 'child-start',
      taskId: 'T_CHILD',
      cwd: dir('child'),
      parentTaskId: 'T_PARENT',
      launch: (task, _) async => launched.add(task.taskId),
    );
    expect(child.status, 'queued');
    expect(o.task('T_CHILD')!.phase, DeliveryPhase.ready);
    final grand = await start(
      o,
      key: 'grand-start',
      taskId: 'T_GRAND',
      cwd: dir('grand'),
      parentTaskId: 'T_CHILD',
      launch: (task, _) async => launched.add(task.taskId),
    );
    expect(grand.status, 'queued');
    final dependent = await start(
      o,
      key: 'dep-start',
      taskId: 'T_DEP',
      cwd: dir('dep'),
      dependencies: ['T_PARENT'],
    );
    expect(dependent.status, 'waiting');

    final stopped = await o.stop(
      taskId: 'T_PARENT',
      idempotencyKey: 'parent-stop',
    );
    expect(stopped.task!.phase, DeliveryPhase.cancelled);
    expect(o.task('T_CHILD')!.phase, DeliveryPhase.cancelled);
    expect(o.task('T_GRAND')!.phase, DeliveryPhase.cancelled);
    expect(o.task('T_CHILD')!.finalReason, contains('parent_cancelled'));
    expect(o.task('T_DEP')!.phase, DeliveryPhase.failed);
    expect(o.task('T_DEP')!.finalReason, contains('dependency_cancelled'));
    // Unrelated task keeps running and queued work never launched.
    expect(o.task('T_UNRELATED')!.phase, DeliveryPhase.running);
    expect(launched, ['T_PARENT', 'T_UNRELATED']);
    expect(o.tree('T_PARENT')!.children.single.task.taskId, 'T_CHILD');
  });

  test('timeout fails explicitly, while permission waiting pauses the clock, '
      'survives recovery and resumes', () async {
    final o = orchestrator();
    final d = dir('timeout');
    await start(
      o,
      key: 'timeout-start',
      taskId: 'T_TIMEOUT',
      cwd: d,
      timeout: const Duration(milliseconds: 100),
    );
    await start(
      o,
      key: 'timeout-dep',
      taskId: 'T_TIMEOUT_DEP',
      cwd: dir('dep'),
      dependencies: ['T_TIMEOUT'],
    );
    now = now.add(const Duration(milliseconds: 200));
    final swept = await o.sweepTimeouts();
    expect(swept, hasLength(1));
    expect(o.task('T_TIMEOUT')!.phase, DeliveryPhase.failed);
    expect(o.task('T_TIMEOUT')!.finalReason, contains('timeout'));
    expect(o.task('T_TIMEOUT')!.phase, isNot(DeliveryPhase.done));
    expect(o.task('T_TIMEOUT_DEP')!.phase, DeliveryPhase.failed);

    await start(
      o,
      key: 'wait-start',
      taskId: 'T_WAIT',
      cwd: dir('wait'),
      timeout: const Duration(milliseconds: 100),
    );
    expect(o.markWaitingInput('T_WAIT', 'permission:Edit'), isTrue);
    expect(o.task('T_WAIT')!.phase, DeliveryPhase.waitingInput);
    now = now.add(const Duration(hours: 1));
    expect(await o.sweepTimeouts(), isEmpty);
    expect(o.task('T_WAIT')!.phase, DeliveryPhase.waitingInput);
    final report = o.recover();
    expect(report.preservedWaitingInput, contains('T_WAIT'));
    expect(o.task('T_WAIT')!.phase, DeliveryPhase.waitingInput);
    expect(o.resumeInput('T_WAIT'), isTrue);
    expect(o.task('T_WAIT')!.phase, DeliveryPhase.running);
    now = now.add(const Duration(milliseconds: 50));
    expect(await o.sweepTimeouts(), isEmpty);
    now = now.add(const Duration(milliseconds: 100));
    final timedOut = await o.sweepTimeouts();
    expect(timedOut.single.taskId, 'T_WAIT');
    expect(o.task('T_WAIT')!.finalReason, contains('timeout'));
    expect(o.task('T_WAIT')!.phase, DeliveryPhase.failed);
  });

  test(
    'crash recovery settles running tasks failed, propagates to '
    'dependents, keeps waiting_input open and ready waits resumable',
    () async {
      final first = orchestrator(autoRecover: false);
      final d = dir('crash');
      await start(first, key: 'run-start', taskId: 'T_RUN', cwd: d);
      await start(
        first,
        key: 'wait-dep-start',
        taskId: 'T_WAIT_DEP',
        cwd: dir('waitdep'),
        dependencies: ['T_RUN'],
      );
      await start(first, key: 'park-start', taskId: 'T_PARK', cwd: dir('park'));
      expect(first.markWaitingInput('T_PARK', 'permission:Bash'), isTrue);
      // A ready task waiting on another ready task stays resumable.
      await start(
        first,
        key: 'r1-start',
        taskId: 'T_R1',
        cwd: dir('r1'),
        autoStart: false,
      );
      await start(
        first,
        key: 'r2-start',
        taskId: 'T_R2',
        cwd: dir('r2'),
        dependencies: ['T_R1'],
      );

      final second = orchestrator(autoRecover: false);
      final report = second.recover();
      expect(report.recoveredFailed, contains('T_RUN'));
      expect(report.propagated, contains('T_WAIT_DEP'));
      expect(report.preservedWaitingInput, contains('T_PARK'));
      expect(second.task('T_RUN')!.phase, DeliveryPhase.failed);
      expect(second.task('T_RUN')!.finalReason, contains('crash_recovered'));
      expect(second.task('T_WAIT_DEP')!.phase, DeliveryPhase.failed);
      expect(
        second.task('T_WAIT_DEP')!.finalReason,
        contains('dependency_failed'),
      );
      expect(second.task('T_PARK')!.phase, DeliveryPhase.waitingInput);
      expect(second.task('T_R1')!.phase, DeliveryPhase.ready);
      expect(second.task('T_R2')!.phase, DeliveryPhase.ready);
      expect(report.pendingDependencies, contains('T_R2'));
      expect(second.task('T_RUN')!.phase, isNot(DeliveryPhase.done));
      // Resuming the dependency after restart unblocks the waiting task.
      await second.startTask('T_R1', idempotencyKey: 'r1-resume');
      await second.complete(
        taskId: 'T_R1',
        accept: true,
        idempotencyKey: 'r1-accept',
      );
      expect(second.task('T_R2')!.phase, DeliveryPhase.running);
      // Recovery is idempotent and stays quiet after the first pass.
      final eventsBefore = second.store.load().events.length;
      final again = second.recover();
      expect(again.clean || again.propagated.isEmpty, isTrue);
      expect(second.store.load().events.length, eventsBefore);
    },
  );

  test('context and quota failures settle failed with a stable code and keep '
      'the ticket, never done', () async {
    final o = orchestrator();
    await start(o, key: 'ctx-start', taskId: 'T_CTX', cwd: dir('ctx'));
    final ctx = await o.failWithError(
      taskId: 'T_CTX',
      error:
          'The model stopped because the conversation reached its context '
          'window limit.',
      idempotencyKey: 'ctx-fail',
    );
    expect(ctx.task!.phase, DeliveryPhase.failed);
    expect(ctx.task!.lastFailureCode, 'context_overflow');
    expect(ctx.task!.finalReason, contains('context_overflow'));
    expect(ctx.task!.task.acceptanceCriteria, 'a.txt must contain world');
    expect(ctx.task!.phase, isNot(DeliveryPhase.done));

    await start(o, key: 'quota-start', taskId: 'T_QUOTA', cwd: dir('quota'));
    final quota = await o.failWithError(
      taskId: 'T_QUOTA',
      error: 'API Error 429 Too Many Requests: quota exceeded',
      idempotencyKey: 'quota-fail',
    );
    expect(quota.task!.phase, DeliveryPhase.failed);
    expect(quota.task!.lastFailureCode, 'quota_exhausted');
    expect(quota.task!.phase, isNot(DeliveryPhase.done));
    expect(classifyResourceFailure('prompt is too long'), 'context_overflow');
    expect(classifyResourceFailure('rate limit reached'), 'quota_exhausted');
    expect(classifyResourceFailure('disk full'), isNull);
  });

  test('unified budget: one slot across kinds, shared single-flight counts '
      'once, orchestrator queues past its limit', () async {
    final budget = ResourceBudget(totalLimit: 1);
    final first = budget.tryAcquire(
      kind: 'task',
      ownerId: 'o',
      resourceKey: 'task:T1',
    );
    expect(first, isNotNull);
    expect(first!.shared, isFalse);
    expect(budget.tryAcquire(kind: 'background', ownerId: 'o'), isNull);
    final shared = budget.tryAcquire(
      kind: 'subagent',
      ownerId: 'o',
      resourceKey: 'task:T1',
    );
    expect(shared, isNotNull);
    expect(shared!.shared, isTrue);
    expect(budget.snapshot().active, 1);
    first.release();
    expect(budget.snapshot().active, 1);
    shared.release();
    shared.release();
    expect(budget.snapshot().active, 0);

    // Single-flight callers coalesce work and share one slot; a different
    // key cannot bypass the cap while the slot is held.
    var workCalls = 0;
    final gate = Completer<void>();
    Future<String> work() async {
      workCalls++;
      await gate.future;
      return 'done';
    }

    final flightA = budget.runSingleFlight(
      kind: 'tool',
      ownerId: 'o',
      resourceKey: 'tool:read:x',
      work: work,
    );
    final flightB = budget.runSingleFlight(
      kind: 'tool',
      ownerId: 'o',
      resourceKey: 'tool:read:x',
      work: work,
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(workCalls, 1);
    expect(budget.snapshot().active, 1);
    await expectLater(
      budget.runSingleFlight(
        kind: 'tool',
        ownerId: 'o',
        resourceKey: 'tool:read:y',
        work: () async => 'other',
      ),
      throwsA(isA<ResourceBudgetExceeded>()),
    );
    gate.complete();
    expect(await flightA, 'done');
    expect(await flightB, 'done');
    expect(workCalls, 1);
    expect(budget.snapshot().active, 0);

    // Orchestrator concurrency limit queues a ready task rather than
    // launching past the cap, and pump starts it once a slot frees.
    final o = orchestrator(budget: 1);
    final launches = <String>[];
    final r1 = await start(
      o,
      key: 'q1',
      taskId: 'T_Q1',
      cwd: dir('q1'),
      launch: (task, _) async => launches.add(task.taskId),
    );
    expect(r1.status, 'started');
    final r2 = await start(
      o,
      key: 'q2',
      taskId: 'T_Q2',
      cwd: dir('q2'),
      launch: (task, _) async => launches.add(task.taskId),
    );
    expect(r2.status, 'queued');
    expect(o.task('T_Q2')!.phase, DeliveryPhase.ready);
    expect(launches, ['T_Q1']);
    await o.complete(
      taskId: 'T_Q1',
      accept: true,
      idempotencyKey: 'q1-complete',
    );
    expect(o.task('T_Q2')!.phase, DeliveryPhase.running);
    expect(launches, ['T_Q1', 'T_Q2']);
  });

  test('send to a waiting_input task is not delivered and does not close it; '
      'wrong task ids fail closed', () async {
    final o = orchestrator();
    await start(o, key: 'w-start', taskId: 'T_W', cwd: dir('w'));
    expect(o.markWaitingInput('T_W', 'permission:Read'), isTrue);
    var delivered = 0;
    final result = await o.send(
      taskId: 'T_W',
      idempotencyKey: 'w-send',
      message: 'hello',
      deliver: (_, _) async => delivered++,
    );
    expect(result.status, 'not_sent');
    expect(delivered, 0);
    expect(o.task('T_W')!.phase, DeliveryPhase.waitingInput);
    await _throwsCodeAsync(
      o.stop(taskId: 'T_MISSING', idempotencyKey: 'missing-stop'),
      OrchestrationErrorCode.taskNotFound,
    );
    await _throwsCodeAsync(
      o.send(taskId: 'T_MISSING', idempotencyKey: 'missing-send', message: 'x'),
      OrchestrationErrorCode.taskNotFound,
    );
  });

  test('acceptance fails closed without a trusted verifier; ownership is '
      'checked on complete/fail/startTask', () async {
    final store = DeliveryTaskStore.openFile(
      deliverFile,
      sessionId: 'test-session',
    );
    final o = TaskOrchestrator.openFile(
      store,
      sessionId: 'test-session',
      budget: ResourceBudget(totalLimit: 8),
      clock: () => now,
      defaultOwnerId: 'owner-a',
      autoRecover: false,
    );
    await start(o, key: 'own-start', taskId: 'T_OWN', cwd: dir('own'));
    await _throwsCodeAsync(
      o.fail(taskId: 'T_OWN', code: 'x', requesterId: 'other'),
      OrchestrationErrorCode.notOwned,
    );
    await _throwsCodeAsync(
      o.complete(taskId: 'T_OWN', requesterId: 'other'),
      OrchestrationErrorCode.notOwned,
    );
    final completed = await o.complete(
      taskId: 'T_OWN',
      requesterId: 'owner-a',
      idempotencyKey: 'own-complete',
    );
    expect(completed.task!.phase, DeliveryPhase.verify);
    await _throwsCodeAsync(
      o.accept(taskId: 'T_OWN', requesterId: 'owner-a'),
      OrchestrationErrorCode.verifierRequired,
    );
    // Even with accept:true, no trusted verifier means not accepted.
    await _throwsCodeAsync(
      o.complete(
        taskId: 'T_OWN',
        accept: true,
        requesterId: 'owner-a',
        idempotencyKey: 'own-accept',
      ),
      OrchestrationErrorCode.verifierRequired,
    );
    expect(o.task('T_OWN')!.phase, isNot(DeliveryPhase.accepted));

    await start(
      o,
      key: 'own-ready',
      taskId: 'T_READY',
      cwd: dir('ready'),
      autoStart: false,
    );
    await _throwsCodeAsync(
      o.startTask(
        'T_READY',
        idempotencyKey: 'ready-start-other',
        requesterId: 'other',
      ),
      OrchestrationErrorCode.notOwned,
    );
  });

  test('pump enforces stale baseline and parent terminal; downstream '
      'dependent does not block starting its dependency', () async {
    final o = orchestrator();
    final d = dir('pump');
    await start(o, key: 'a-create', taskId: 'A', cwd: d, autoStart: false);
    await start(o, key: 'b-create', taskId: 'B', cwd: d, dependencies: ['A']);
    final startedA = await o.startTask('A', idempotencyKey: 'a-start');
    expect(startedA.task!.phase, DeliveryPhase.running);
    expect(o.task('B')!.phase, DeliveryPhase.ready);
    File(p.join(d, 'changed.txt')).writeAsStringSync('new');
    expect(o.checkBaseline('B'), isNotNull);
    await o.complete(taskId: 'A', accept: true, idempotencyKey: 'a-accept');
    final b = o.task('B')!;
    expect(b.phase, DeliveryPhase.failed);
    expect(b.finalReason, contains('stale_baseline'));

    // Failed parent propagates explicitly to its child and pump refuses it.
    await start(o, key: 'parent-start', taskId: 'P', cwd: dir('parent'));
    await start(
      o,
      key: 'child-start',
      taskId: 'C',
      cwd: dir('child'),
      parentTaskId: 'P',
      autoStart: false,
    );
    await o.fail(
      taskId: 'P',
      code: 'boom',
      reason: 'parent broke',
      idempotencyKey: 'parent-fail',
    );
    expect(o.task('C')!.phase, DeliveryPhase.failed);
    expect(o.task('C')!.finalReason, contains('parent_failed'));
  });

  test('kind cap is not bypassed by sharing a resourceKey lease', () async {
    final budget = ResourceBudget(
      totalLimit: 4,
      kindLimits: {'task': 1, 'subagent': 2},
    );
    final o = TaskOrchestrator.openFile(
      DeliveryTaskStore.openFile(deliverFile, sessionId: 'test-session'),
      sessionId: 'test-session',
      budget: budget,
      clock: () => now,
      verifier: _AllowVerifier(),
      autoRecover: false,
    );
    await start(o, key: 't1', taskId: 'T1', cwd: dir('t1'));
    await start(o, key: 't2c', taskId: 'T2', cwd: dir('t2'), autoStart: false);
    final pre = budget.tryAcquire(
      kind: 'subagent',
      ownerId: 'test-session',
      resourceKey: 'task:T2',
    );
    expect(pre, isNotNull);
    final started = await o.startTask('T2', idempotencyKey: 't2s');
    expect(started.task!.phase, DeliveryPhase.ready);
    expect(started.status, 'queued');
    expect(budget.countOfKind('task'), 1);
    pre!.release();
    await o.stop(taskId: 'T2', idempotencyKey: 't2-stop');
    await o.stop(taskId: 'T1', idempotencyKey: 't1-stop');
  });

  test('concurrent permission waits keep the task parked until every waiter '
      'answers; indeterminate send is not retried', () async {
    final o = orchestrator();
    await start(o, key: 'w', taskId: 'T_W', cwd: dir('w'));
    expect(o.markWaitingInput('T_W', 'permission:Read'), isTrue);
    expect(o.markWaitingInput('T_W', 'permission:Edit'), isTrue);
    expect(o.task('T_W')!.waitingCount, 2);
    expect(o.resumeInput('T_W'), isTrue);
    expect(o.task('T_W')!.phase, DeliveryPhase.waitingInput);
    expect(o.resumeInput('T_W'), isTrue);
    expect(o.task('T_W')!.phase, DeliveryPhase.running);

    var deliveries = 0;
    await expectLater(
      o.send(
        taskId: 'T_W',
        idempotencyKey: 'send-once',
        message: 'hello',
        deliver: (_, _) async {
          deliveries++;
          throw StateError('side effect uncertain');
        },
      ),
      throwsA(isA<StateError>()),
    );
    expect(deliveries, 1);
    await _throwsCodeAsync(
      o.send(
        taskId: 'T_W',
        idempotencyKey: 'send-once',
        message: 'hello',
        deliver: (_, _) async => deliveries++,
      ),
      OrchestrationErrorCode.deliveryIndeterminate,
    );
    expect(deliveries, 1);
  });

  test('crash-adopted retry is scheduled instead of staying ready', () async {
    final store = DeliveryTaskStore.openFile(
      deliverFile,
      sessionId: 'test-session',
    );
    final o = TaskOrchestrator.openFile(
      store,
      sessionId: 'test-session',
      budget: ResourceBudget(totalLimit: 8),
      clock: () => now,
      verifier: _AllowVerifier(),
      autoRecover: false,
    );
    final d = dir('r');
    await start(o, key: 'r-start', taskId: 'T_RETRY', cwd: d);
    await o.fail(
      taskId: 'T_RETRY',
      code: 'boom',
      reason: 'failed',
      idempotencyKey: 'r-fail',
    );
    final original = store.task('T_RETRY')!;
    store.createTask(
      acceptanceCriteria: original.acceptanceCriteria,
      userWords: original.userWords,
      idempotencyKey: 'orch:retry:adv9-retry',
      actor: DeliveryActor.host,
      sessionId: 'test-session',
      taskId: 'T_RETRY_retry_2',
      dependencies: original.dependencies,
      origin: 'orchestrator_retry',
      baseline: original.baseline,
      worktree: original.worktree,
      cwd: d,
    );
    final retried = await o.retry(
      taskId: 'T_RETRY',
      idempotencyKey: 'adv9-retry',
      cwd: d,
    );
    expect(retried.status, 'retried');
    expect(retried.task!.taskId, 'T_RETRY_retry_2');
    expect(retried.task!.phase, DeliveryPhase.running);
  });

  test('awaitLaunch failure rewrites the receipt so an idempotent replay '
      'reports the same terminal failure (R10)', () async {
    final o = orchestrator();
    final d = dir('r10');
    Future<void> explode(OrchestratedTask task, CancelToken cancel) async {
      throw StateError('launcher exploded');
    }

    final first = await o.start(
      acceptanceCriteria: 'a.txt must contain world',
      userWords: 'do T_R10',
      idempotencyKey: 'r10-start',
      taskId: 'T_R10',
      cwd: d,
      awaitLaunch: true,
      launch: explode,
    );
    expect(first.status, 'failed');
    expect(o.task('T_R10')!.phase, DeliveryPhase.failed);
    final replay = await o.start(
      acceptanceCriteria: 'a.txt must contain world',
      userWords: 'do T_R10',
      idempotencyKey: 'r10-start',
      taskId: 'T_R10',
      cwd: d,
      awaitLaunch: true,
      launch: explode,
    );
    expect(replay.duplicate, isTrue);
    expect(replay.status, first.status);
    expect(replay.task!.phase, DeliveryPhase.failed);
  });
}

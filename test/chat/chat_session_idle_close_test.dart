import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/swarm/swarm_model.dart';

/// A kernel whose state the test drives: scheduled jobs, health and
/// history loading are fields; the rest is events, applied synchronously
/// as a real kernel's are.
class _FakeKernel with KernelEventSource
    implements AgentKernel, LoadsHistory, RunsBackgroundTasks, StartsPlans {
  @override
  late final KernelDescriptor descriptor;

  bool scheduled = false;

  @override
  bool get hasScheduledJobs => scheduled;

  KernelHealth healthValue = KernelHealth.ready;

  @override
  KernelHealth get health => healthValue;

  @override
  String? get sessionId => 'fake-session';

  @override
  Future<void> get stopped => Future.value();

  bool historyLoading = false;
  bool earlierLoading = false;

  @override
  bool get loadingHistory => historyLoading;

  @override
  bool get hasEarlierHistory => false;

  @override
  bool get loadingEarlier => earlierLoading;

  @override
  Future<void> loadEarlier() async {}

  @override
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async => const [];

  @override
  Future<void> loadUntil(String promptUuid) async {}

  @override
  void send(KernelTurn turn) {}

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void cancel() {}

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release() {}

  @override
  void dispose() => closeEvents();

  @override
  void stopTask(String taskId) {}

  @override
  void moveToBackground(String toolUseId) {}

  @override
  void startBuilding() {}

  void startTurn(String id) {
    emit(TurnStarted(nextSeq, id));
    emit(ItemUpserted(nextSeq, id, UserMessageItem(text: 'hi')));
  }

  void endTurn(String id) => emit(TurnEnded(nextSeq, id));

  void queueMessage(String id) => emit(
    ItemUpserted(
      nextSeq,
      id,
      UserMessageItem(text: 'later', queued: true),
    ),
  );

  void removeQueued(String id) => emit(ItemRemoved(nextSeq, id));

  void ask() => emit(
    InteractionRequested(
      nextSeq,
      const QuestionRequest(id: 'q1', title: 'Question', questions: []),
    ),
  );

  void resolveAsk() => emit(InteractionResolved(nextSeq, 'q1'));

  void plan(PlanStatus status) => emit(
    ItemUpserted(
      nextSeq,
      'plan1',
      PlanItem(path: 'plan.md', round: 1, status: status),
    ),
  );

  void reportTasks(List<KernelTask> tasks) =>
      emit(TasksReported(nextSeq, tasks));

  void reportSwarm(SwarmSnapshot? snapshot) =>
      emit(SwarmReported(nextSeq, snapshot));
}

({ChatSession session, _FakeKernel kernel}) _make() {
  final kernel = _FakeKernel();
  final descriptor = KernelDescriptor(
    id: 'idle-close-test',
    label: 'Idle close test',
    icon: Icons.abc,
    description: '',
    create: (_) => kernel,
  );
  kernel.descriptor = descriptor;
  final session = ChatSession(
    kernel: descriptor,
    kernels: [descriptor],
    kernelContext: const KernelContext(cwd: '/p'),
    historyCount: 0,
  );
  addTearDown(session.dispose);
  return (session: session, kernel: kernel);
}

KernelTask _task(CommandStatus status) => KernelTask(
  id: 't1',
  description: 'dev server',
  kind: KernelTaskKind.command,
  status: status,
  startedAt: DateTime(2026),
);

void main() {
  test('an idle session with nothing pending can close', () {
    final (:session, :kernel) = _make();
    expect(session.hasScheduledJobs, isFalse);
    expect(session.canCloseWhenIdle, isTrue);
    expect(kernel.hasScheduledJobs, isFalse);
  });

  test('a turn running blocks closing, its end allows it', () {
    final (:session, :kernel) = _make();
    kernel.startTurn('u1');
    expect(session.isStreaming, isTrue);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.endTurn('u1');
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a queued message blocks closing until it is taken back', () {
    final (:session, :kernel) = _make();
    kernel.queueMessage('u2');
    expect(session.queued, hasLength(1));
    expect(session.canCloseWhenIdle, isFalse);
    kernel.removeQueued('u2');
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a pending interaction blocks closing until it is answered', () {
    final (:session, :kernel) = _make();
    kernel.ask();
    expect(session.pendingInteraction, isNotNull);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.resolveAsk();
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a plan awaiting its start blocks closing', () {
    final (:session, :kernel) = _make();
    kernel.plan(PlanStatus.awaiting);
    expect(session.canStartPlan, isTrue);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.plan(PlanStatus.approved);
    expect(session.canStartPlan, isFalse);
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a task running in the background blocks closing', () {
    final (:session, :kernel) = _make();
    kernel.reportTasks([_task(CommandStatus.running)]);
    expect(session.tasks, hasLength(1));
    expect(session.canCloseWhenIdle, isFalse);
    kernel.reportTasks([_task(CommandStatus.succeeded)]);
    expect(session.tasks, isEmpty);
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('jobs scheduled in the kernel block closing', () {
    final (:session, :kernel) = _make();
    kernel.scheduled = true;
    expect(session.hasScheduledJobs, isTrue);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.scheduled = false;
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('history still being read blocks closing', () {
    final (:session, :kernel) = _make();
    kernel.historyLoading = true;
    expect(session.loadingHistory, isTrue);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.historyLoading = false;
    kernel.earlierLoading = true;
    expect(session.loadingEarlier, isTrue);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.earlierLoading = false;
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a swarm reported blocks closing (conservative)', () {
    final (:session, :kernel) = _make();
    kernel.reportSwarm(
      const SwarmSnapshot(swarmId: 's1', title: 'Swarm'),
    );
    expect(session.swarm, isNotNull);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.reportSwarm(null);
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a kernel still starting blocks closing', () {
    final (:session, :kernel) = _make();
    kernel.healthValue = const KernelHealth(KernelHealthStatus.starting);
    expect(session.canCloseWhenIdle, isFalse);
    kernel.healthValue = KernelHealth.ready;
    expect(session.canCloseWhenIdle, isTrue);
  });

  test('a kernel running no background tasks (tasks null) can close idle',
      () {
    final session = ChatSession(
      kernel: MockKernels.codex,
      kernels: [MockKernels.codex],
      kernelContext: const KernelContext(cwd: '/p'),
      historyCount: 0,
    );
    addTearDown(session.dispose);
    expect(session.tasks, isNull);
    expect(session.hasScheduledJobs, isFalse);
    expect(session.canCloseWhenIdle, isTrue);
  });
}

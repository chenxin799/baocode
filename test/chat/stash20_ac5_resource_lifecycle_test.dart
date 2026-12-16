import 'dart:async';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/resources/resource_registry.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

/// A kernel whose events are driven by the test and whose disposal is
/// observable; it deliberately does not close its event stream on dispose so
/// the session's own subscription release is what removes the listener.
class _FakeKernel implements AgentKernel, LoadsHistory, RunsBackgroundTasks {
  _FakeKernel(this.id);

  final String id;
  @override
  late final KernelDescriptor descriptor;
  final StreamController<KernelEvent> controller =
      StreamController<KernelEvent>.broadcast(sync: true);
  int _seq = 0;

  int disposeCount = 0;
  int cancelCount = 0;
  int stopTaskCount = 0;
  final List<String> stoppedTasks = [];
  bool scheduled = false;
  bool historyLoading = false;
  KernelHealth healthValue = KernelHealth.ready;

  @override
  Stream<KernelEvent> get events => controller.stream;
  @override
  bool get hasScheduledJobs => scheduled;
  @override
  KernelHealth get health => healthValue;
  @override
  String? get sessionId => id;
  @override
  Future<void> get stopped => Future.value();
  @override
  bool get loadingHistory => historyLoading;
  @override
  bool get hasEarlierHistory => false;
  @override
  bool get loadingEarlier => false;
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
  void cancel() => cancelCount++;
  @override
  void restart() {}
  @override
  void prepare() {}
  @override
  void release() {}
  @override
  void dispose() => disposeCount++;
  @override
  void stopTask(String taskId) {
    stopTaskCount++;
    stoppedTasks.add(taskId);
  }

  @override
  void moveToBackground(String toolUseId) {}

  void emit(KernelEvent event) {
    if (!controller.isClosed) controller.add(event);
  }

  void turn(String id) {
    emit(TurnStarted(++_seq, id));
    emit(ItemUpserted(++_seq, id, const UserMessageItem(text: 'hi')));
    emit(TurnEnded(++_seq, id));
  }

  void startTurn(String id) {
    emit(TurnStarted(++_seq, id));
    emit(ItemUpserted(++_seq, id, const UserMessageItem(text: 'hi')));
  }

  void endTurn(String id) => emit(TurnEnded(++_seq, id));

  void streamText(String turnId) {
    emit(TurnStarted(++_seq, turnId));
    emit(
      ItemUpserted(
        ++_seq,
        'answer',
        const AssistantTextItem(''),
        streaming: true,
      ),
    );
  }

  void read(String path) => emit(
    ItemUpserted(
      ++_seq,
      'read-$path',
      ToolCallItem(kind: ToolKind.read, target: path, path: 'lib/$path'),
    ),
  );

  void ask() => emit(
    InteractionRequested(
      ++_seq,
      const ApprovalRequest(id: 'a1', title: 'Approve?', toolName: 'Bash'),
    ),
  );

  void resolveAsk() => emit(InteractionResolved(++_seq, 'a1'));

  void reportTasks(List<KernelTask> tasks) =>
      emit(TasksReported(++_seq, tasks));

  Future<void> close() => controller.close();
}

KernelTask _task(CommandStatus status) => KernelTask(
  id: 't1',
  description: 'dev server',
  kind: KernelTaskKind.command,
  status: status,
  startedAt: DateTime(2026),
);

({ChatSession session, _FakeKernel kernel, ResourceRegistry registry})
_makeSession() {
  final registry = ResourceRegistry();
  final kernel = _FakeKernel('s1');
  late final KernelDescriptor descriptor;
  descriptor = KernelDescriptor(
    id: 'resource-test',
    label: 'Resource test',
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
    resources: registry,
  );
  return (session: session, kernel: kernel, registry: registry);
}

/// A catalog keeping [records] in one project.
class _Catalog implements SessionCatalog {
  _Catalog(this.records);

  final List<SessionRecord> records;

  @override
  Future<List<ProjectRecord>> projects() async =>
      [ProjectRecord(path: '/p', sessions: records)];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => const [];

  @override
  Future<void> delete(String id) async {}
}

class _WorkspaceHarness {
  _WorkspaceHarness(int kept) {
    final records = [
      for (var i = 1; i <= kept; i++)
        SessionRecord(
          id: 's$i',
          title: 'Agent $i',
          updatedAt: DateTime(2026),
          cwd: '/p',
          path: '/p/s$i.jsonl',
        ),
    ];
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'resource-workspace-test',
      label: 'Resource workspace test',
      icon: Icons.abc,
      description: '',
      catalog: _Catalog(records),
      create: (context) {
        final kernel = _FakeKernel(
          context.resume?.id ?? 'new-${kernels.length}',
        )..descriptor = descriptor;
        kernels[kernel.id] = kernel;
        return kernel;
      },
    );
    workspace = Workspace(
      kernels: [descriptor],
      clock: () => now,
      resources: registry,
    );
  }

  final ResourceRegistry registry = ResourceRegistry();
  late final Workspace workspace;
  final Map<String, _FakeKernel> kernels = {};
  DateTime now = DateTime(2026, 12, 16, 12);

  Future<void> load() => workspace.load();

  AgentThread kept(String id) =>
      workspace.threads.firstWhere((thread) => thread.record?.id == id);

  AgentThread open(String id, DateTime at) {
    now = at;
    return kept(id)..session;
  }

  void dispose() => workspace.dispose();
}

void main() {
  setUp(() {
    AppPlatform.debugHeadless = true;
  });

  tearDown(() {
    AppPlatform.debugHeadless = null;
  });

  test('session registers and really releases subscription, timer, cache, '
      'client and derived projections', () async {
    final (:session, :kernel, :registry) = _makeSession();
    final owner = session.resourceOwner;
    var snap = registry.snapshotOf(owner)!;
    expect(snap.kind, 'session');
    expect(snap.sessionId, 's1');
    expect(snap.worktree, '/p');
    expect(snap.usage.subscriptions, 1);
    expect(snap.usage.clients, 1);
    expect(snap.usage.cacheEntries, 0);
    expect(snap.usage.cacheMaxEntries, 16);
    expect(registry.ownersFor(sessionId: 's1').single, owner);

    // A streaming assistant text schedules the quiet timer as a tracked timer.
    kernel.streamText('u1');
    snap = registry.snapshotOf(owner)!;
    expect(snap.usage.timers, 1);
    expect(
      snap.resources.any((r) => r.kind == ResourceKind.timer && r.active),
      isTrue,
    );

    // Derived projections are counted and bounded in the registry.
    kernel.turn('u2');
    kernel.read('a.dart');
    session.filesSeen;
    snap = registry.snapshotOf(owner)!;
    expect(snap.usage.cacheEntries, greaterThan(0));
    expect(snap.usage.cacheBytes, greaterThan(0));
    expect(snap.usage.cacheMaxBytes, 8 << 20);

    // Running background tasks are tracked; disposing stops them.
    kernel.reportTasks([_task(CommandStatus.running)]);
    snap = registry.snapshotOf(owner)!;
    expect(snap.usage.backgroundTasks, 1);
    expect(session.canCloseWhenIdle, isFalse);

    session.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(kernel.disposeCount, 1);
    expect(kernel.stopTaskCount, 1);
    expect(kernel.stoppedTasks, ['t1']);
    expect(registry.snapshotOf(owner), isNull);
    expect(registry.ownersFor(sessionId: 's1'), isEmpty);
    expect(registry.usage.total, 0);
    expect(kernel.controller.hasListener, isFalse);
    expect(session.resourceSnapshot, isNull);
    // Disposing twice is harmless and does not close the kernel again.
    session.dispose();
    expect(kernel.disposeCount, 1);
    await kernel.close();
  });

  test('a finished background task releases its resource and allows idle '
      'closing', () async {
    final (:session, :kernel, :registry) = _makeSession();
    final owner = session.resourceOwner;
    kernel.reportTasks([_task(CommandStatus.running)]);
    expect(registry.snapshotOf(owner)!.usage.backgroundTasks, 1);
    kernel.reportTasks([_task(CommandStatus.succeeded)]);
    expect(registry.snapshotOf(owner)!.usage.backgroundTasks, 0);
    expect(session.canCloseWhenIdle, isTrue);
    expect(kernel.stoppedTasks, isEmpty);
    session.dispose();
    await kernel.close();
  });

  test('ignoring the kernel stream closes the real subscription', () async {
    final (:session, :kernel, :registry) = _makeSession();
    expect(kernel.controller.hasListener, isTrue);
    session.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(kernel.controller.hasListener, isFalse);
    // Events after disposal change nothing and add no resource.
    kernel.turn('late');
    expect(registry.usage.total, 0);
    await kernel.close();
  });

  test('switching kernel releases the old subscription and client, keeping '
      'the session owner', () async {
    final registry = ResourceRegistry();
    final oldKernel = _FakeKernel('old');
    final newKernel = _FakeKernel('new');
    late final KernelDescriptor first;
    late final KernelDescriptor second;
    first = KernelDescriptor(
      id: 'first',
      label: 'First',
      icon: Icons.abc,
      description: '',
      create: (_) => oldKernel,
    );
    second = KernelDescriptor(
      id: 'second',
      label: 'Second',
      icon: Icons.abc,
      description: '',
      create: (_) => newKernel,
    );
    oldKernel.descriptor = first;
    newKernel.descriptor = second;
    final session = ChatSession(
      kernel: first,
      kernels: [first, second],
      kernelContext: const KernelContext(cwd: '/p'),
      historyCount: 0,
      resources: registry,
    );
    final owner = session.resourceOwner;
    expect(registry.snapshotOf(owner)!.usage.subscriptions, 1);
    expect(registry.snapshotOf(owner)!.usage.clients, 1);
    session.setKernel(second);
    await Future<void>.delayed(Duration.zero);
    expect(oldKernel.disposeCount, 1);
    expect(oldKernel.controller.hasListener, isFalse);
    expect(newKernel.disposeCount, 0);
    expect(newKernel.controller.hasListener, isTrue);
    expect(registry.snapshotOf(owner)!.usage.subscriptions, 1);
    expect(registry.snapshotOf(owner)!.usage.clients, 1);
    expect(registry.owners, hasLength(1));
    session.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(newKernel.disposeCount, 1);
    expect(registry.usage.total, 0);
    await oldKernel.close();
    await newKernel.close();
  });

  test('idle close releases the closed sessions resources and keeps the '
      'kept ones', () async {
    final harness = _WorkspaceHarness(4);
    addTearDown(harness.dispose);
    final base = harness.now;
    await harness.load();
    final s1 = harness.open('s1', base);
    harness.kernels['s1']!.turn('turn-s1');
    final s2 = harness.open('s2', base.add(const Duration(minutes: 1)));
    harness.kernels['s2']!.turn('turn-s2');
    final s3 = harness.open('s3', base.add(const Duration(minutes: 2)));
    harness.kernels['s3']!.turn('turn-s3');
    final s4 = harness.open('s4', base.add(const Duration(minutes: 3)));
    harness.kernels['s4']!.turn('turn-s4');
    expect(harness.registry.ownersFor(sessionId: 's1'), hasLength(1));
    expect(harness.registry.ownersFor(sessionId: 's4'), hasLength(1));
    expect(
      harness.registry.snapshotOf(harness.workspace.resourceOwner)!
          .usage
          .subscriptions,
      greaterThanOrEqualTo(4),
    );
    expect(harness.workspace.hasIdleCloseTimer, isTrue);

    harness.workspace.pruneIdleSessions(
      now: base.add(const Duration(hours: 1)),
    );
    expect(s1.isOpen, isFalse);
    expect(s2.isOpen, isFalse);
    expect(s3.isOpen && s4.isOpen, isTrue);
    expect(harness.registry.ownersFor(sessionId: 's1'), isEmpty);
    expect(harness.registry.ownersFor(sessionId: 's2'), isEmpty);
    expect(harness.registry.ownersFor(sessionId: 's3'), hasLength(1));
    expect(harness.registry.ownersFor(sessionId: 's4'), hasLength(1));
    expect(harness.kernels['s1']!.disposeCount, 1);
    expect(harness.kernels['s2']!.disposeCount, 1);
    expect(harness.kernels['s3']!.disposeCount, 0);
    expect(harness.kernels['s1']!.controller.hasListener, isFalse);
    expect(harness.workspace.hasIdleCloseTimer, isFalse);
    final ws = harness.registry.snapshotOf(harness.workspace.resourceOwner)!;
    expect(ws.usage.timers, 0);
    // The kept sessions, the untouched new conversation and the icon
    // library listener remain.
    expect(ws.usage.subscriptions, 4);

    harness.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(harness.registry.ownersFor(kind: 'session'), isEmpty);
    expect(harness.registry.ownersFor(kind: 'workspace'), isEmpty);
    expect(harness.kernels['s3']!.disposeCount, 1);
    expect(harness.kernels['s4']!.disposeCount, 1);
    for (final kernel in harness.kernels.values) {
      await kernel.close();
    }
  });

  test('active turn, permission wait and background task are not closed '
      'idle; after they end they close and release', () async {
    final harness = _WorkspaceHarness(3);
    addTearDown(harness.dispose);
    final base = harness.now;
    await harness.load();
    final s1 = harness.open('s1', base);
    final k1 = harness.kernels['s1']!;
    harness.open('s2', base.add(const Duration(minutes: 1)));
    harness.open('s3', base.add(const Duration(minutes: 2)));
    // Keep s2 and s3 newer than s1 so s1 is the one beyond the keep.
    harness.now = base.add(const Duration(minutes: 5));
    harness.kernels['s2']!.turn('v1');
    harness.now = base.add(const Duration(minutes: 6));
    harness.kernels['s3']!.turn('w1');
    // Keep the protected s1's activity older than the kept s2/s3.
    harness.now = base.add(const Duration(minutes: 3));

    k1.startTurn('u1');
    harness.workspace.pruneIdleSessions(
      now: base.add(const Duration(hours: 1)),
    );
    expect(s1.isOpen, isTrue, reason: 'active turn');
    expect(harness.registry.ownersFor(sessionId: 's1'), hasLength(1));

    k1.endTurn('u1');
    k1.ask();
    harness.workspace.pruneIdleSessions(
      now: base.add(const Duration(hours: 1)),
    );
    expect(s1.isOpen, isTrue, reason: 'waiting on permission');
    expect(harness.registry.ownersFor(sessionId: 's1'), hasLength(1));

    k1.resolveAsk();
    k1.reportTasks([_task(CommandStatus.running)]);
    harness.workspace.pruneIdleSessions(
      now: base.add(const Duration(hours: 1)),
    );
    expect(s1.isOpen, isTrue, reason: 'background task running');
    expect(harness.registry.ownersFor(sessionId: 's1'), hasLength(1));
    expect(
      harness.registry.snapshotOf(harness.registry.ownersFor(sessionId: 's1').single)!
          .usage
          .backgroundTasks,
      1,
    );

    k1.reportTasks([_task(CommandStatus.succeeded)]);
    harness.workspace.pruneIdleSessions(
      now: base.add(const Duration(hours: 1)),
    );
    expect(s1.isOpen, isFalse);
    expect(harness.registry.ownersFor(sessionId: 's1'), isEmpty);
    expect(k1.disposeCount, 1);
    await k1.close();
    await harness.kernels['s2']!.close();
    await harness.kernels['s3']!.close();
  });

  test('workspace dispose cancels pending timers and releases its owner and '
      'all open sessions', () async {
    final harness = _WorkspaceHarness(2);
    final base = harness.now;
    await harness.load();
    final s1 = harness.open('s1', base);
    harness.open('s2', base.add(const Duration(minutes: 1)));
    final cancelled = harness.workspace.deleteLater([s1]);
    expect(
      harness.registry.snapshotOf(harness.workspace.resourceOwner)!
          .usage
          .timers,
      greaterThanOrEqualTo(1),
    );
    harness.workspace.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(harness.registry.ownersFor(kind: 'workspace'), isEmpty);
    expect(harness.registry.ownersFor(kind: 'session'), isEmpty);
    expect(
      harness.registry.snapshotOf(harness.workspace.resourceOwner),
      isNull,
    );
    // The pending delete timer was cancelled: calling it off is a no-op now.
    cancelled();
    // s1, s2 and the untouched new conversation opened by load() were open.
    expect(harness.kernels.values.where((k) => k.disposeCount > 0).length, 3);
    for (final kernel in harness.kernels.values) {
      await kernel.close();
    }
  });
}

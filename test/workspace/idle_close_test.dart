import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/workspace/workspace.dart';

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

/// A kernel whose state the test drives, as in `chat_session_idle_close_test`.
class _FakeKernel with KernelEventSource
    implements AgentKernel, LoadsHistory {
  _FakeKernel(this.id);

  final String id;

  @override
  late final KernelDescriptor descriptor;

  bool scheduled = false;

  @override
  bool get hasScheduledJobs => scheduled;

  KernelHealth healthValue = KernelHealth.ready;

  @override
  KernelHealth get health => healthValue;

  @override
  String? get sessionId => id;

  @override
  Future<void> get stopped => Future.value();

  bool historyLoading = false;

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
  void cancel() {}

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release() {}

  @override
  void dispose() => closeEvents();

  void turn(String id) {
    emit(TurnStarted(nextSeq, id));
    emit(ItemUpserted(nextSeq, id, UserMessageItem(text: 'hi')));
    emit(TurnEnded(nextSeq, id));
  }

  void startTurn(String id) {
    emit(TurnStarted(nextSeq, id));
    emit(ItemUpserted(nextSeq, id, UserMessageItem(text: 'hi')));
  }

  void endTurn(String id) => emit(TurnEnded(nextSeq, id));
}

/// A workspace over kept sessions `s1`… in `/p`, on a clock the test
/// moves by hand: threads are opened at the times given, so their
/// recency and quiet spans are the test's to say.
class _Harness {
  _Harness(int kept) {
    final records = [
      for (var i = 1; i <= kept; i++)
        SessionRecord(
          id: 's$i',
          title: 'Agent $i',
          updatedAt: DateTime(2026, 1, 1),
          cwd: '/p',
          path: '/p/s$i.jsonl',
        ),
    ];
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'idle-close-test',
      label: 'Idle close test',
      icon: Icons.abc,
      description: '',
      catalog: _Catalog(records),
      create: (context) {
        final kernel = _FakeKernel(
          context.resume?.id ?? 'new-${kernels.length}',
        )..descriptor = descriptor;
        kernel.historyLoading = loading.contains(kernel.id);
        kernels[kernel.id] = kernel;
        return kernel;
      },
    );
    workspace = Workspace(kernels: [descriptor], clock: () => now);
  }

  late final Workspace workspace;

  /// The kernels of the sessions opened, by the id they resume.
  final Map<String, _FakeKernel> kernels = {};

  /// Session ids whose next kernel starts still reading history.
  final Set<String> loading = {};

  /// The time, as the workspace has it.
  DateTime now = DateTime(2026, 10, 29, 14);

  Future<void> load() => workspace.load();

  AgentThread kept(String id) =>
      workspace.threads.firstWhere((thread) => thread.record?.id == id);

  /// Opens [id]'s conversation at [at].
  AgentThread open(String id, DateTime at) {
    now = at;
    return kept(id)..session;
  }

  void dispose() => workspace.dispose();
}

void main() {
  late bool? headlessWas;

  setUp(() {
    headlessWas = AppPlatform.debugHeadless;
  });

  tearDown(() {
    AppPlatform.debugHeadless = headlessWas;
  });

  group('headless', () {
    setUp(() => AppPlatform.debugHeadless = true);

    test('keeps the two most recent, closes the rest quiet three '
        'minutes', () async {
      final harness = _Harness(4);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      final s2 = harness.open('s2', base.add(const Duration(minutes: 1)));
      final s3 = harness.open('s3', base.add(const Duration(minutes: 2)));
      final s4 = harness.open('s4', base.add(const Duration(minutes: 3)));

      // s1 quiet for a little under three minutes: nothing closes.
      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(minutes: 2, seconds: 59)),
      );
      expect(s1.isOpen, isTrue);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(minutes: 6)),
      );
      expect(s1.isOpen, isFalse, reason: 'oldest, quiet long enough');
      expect(s2.isOpen, isFalse, reason: 'past the keep, quiet long enough');
      expect(s3.isOpen, isTrue, reason: 'within the keep');
      expect(s4.isOpen, isTrue, reason: 'within the keep');
      // Closed, not deleted: still listed.
      expect(harness.workspace.threads, contains(s1));
      // Nothing beyond the keep remains: no wake-up is set.
      expect(harness.workspace.hasIdleCloseTimer, isFalse);
    });

    test('no timer is set while nothing is beyond the keep', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      expect(harness.workspace.hasIdleCloseTimer, isFalse);
      harness.open('s1', base);
      harness.open('s2', base.add(const Duration(minutes: 1)));
      expect(
        harness.workspace.hasIdleCloseTimer,
        isFalse,
        reason: 'two kept, none due: headless stays at zero wake-ups',
      );
      harness.open('s3', base.add(const Duration(minutes: 2)));
      expect(
        harness.workspace.hasIdleCloseTimer,
        isTrue,
        reason: 's1 beyond the keep, its closing set for when it is due',
      );
    });

    test('a conversation with nothing kept is never closed', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final fresh = harness.workspace.startAgent(
        harness.workspace.projects.first,
      );
      final s1 = harness.open('s1', base.add(const Duration(minutes: 1)));
      final s2 = harness.open('s2', base.add(const Duration(minutes: 2)));
      final s3 = harness.open('s3', base.add(const Duration(minutes: 3)));
      expect(fresh.record, isNull);
      expect(fresh.isOpen, isTrue);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(fresh.isOpen, isTrue, reason: 'no record: never closed idle');
      expect(s1.isOpen, isFalse);
      expect(s2.isOpen && s3.isOpen, isTrue);
    });

    test('what shows is never closed, and does not use the keep', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      harness.workspace.select(s1);
      expect(harness.workspace.isShown(s1), isTrue);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isTrue, reason: 'shown');
      expect(harness.kept('s2').isOpen && harness.kept('s3').isOpen, isTrue);
    });

    test('what a phone follows is never closed, until it stops', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      Set<String> followed() => {'s1'};
      harness.workspace.registerPhoneFollowedIds(followed);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isTrue, reason: 'the phone has it open');

      harness.workspace.unregisterPhoneFollowedIds(followed);
      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isFalse, reason: 'unregistered: closable again');
    });

    test('a turn running, and jobs scheduled, keep it open', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      final kernel = harness.kernels['s1']!;
      kernel.startTurn('u1');
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      harness.now = base.add(const Duration(hours: 1));
      harness.workspace.pruneIdleSessions();
      expect(s1.isOpen, isTrue, reason: 'streaming');
      kernel.endTurn('u1');
      // s2 and s3 active since: s1 beyond the keep again.
      harness.now = base.add(const Duration(hours: 1, minutes: 5));
      harness.kernels['s2']!.turn('v1');
      harness.now = base.add(const Duration(hours: 1, minutes: 6));
      harness.kernels['s3']!.turn('w1');
      kernel.scheduled = true;
      harness.now = base.add(const Duration(hours: 1, minutes: 10));
      harness.workspace.pruneIdleSessions();
      expect(
        s1.isOpen,
        isTrue,
        reason: 'the kernel has work scheduled in its process',
      );
      kernel.scheduled = false;
      harness.workspace.pruneIdleSessions();
      expect(s1.isOpen, isFalse, reason: 'nothing going on any more');
    });

    test('unread when closed stays unread when opened again', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.kernels['s1']!
        ..turn('u1')
        ..turn('u2');
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      expect(s1.unread, isTrue);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isFalse);
      expect(s1.unread, isTrue, reason: 'unread is kept while closed');

      s1.session;
      expect(s1.isOpen, isTrue);
      expect(s1.unread, isTrue, reason: 'reopened: still unread');
      harness.workspace.select(s1);
      expect(s1.unread, isFalse, reason: 'looked at: seen');
    });

    test('a conversation bound to an active orchestrated task is never '
        'closed idle and carries the task identity on its resource owner',
        () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      harness.workspace.noteOrchestratedTaskThread(
        'T_IDLE',
        s1,
        active: true,
      );
      expect(s1.session.resourceOwner.taskId, 'T_IDLE');
      expect(
        harness.workspace.resources.ownersFor(taskId: 'T_IDLE'),
        contains(s1.session.resourceOwner),
      );
      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isTrue, reason: 'active task keeps its conversation');
      harness.workspace.noteOrchestratedTaskThread(
        'T_IDLE',
        s1,
        active: false,
      );
      expect(s1.session.resourceOwner.taskId, isNull);
      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 2)),
      );
      expect(s1.isOpen, isFalse, reason: 'task finished: idle close resumes');
    });

    test('read when closed does not turn unread on reopening, and a '
        'turn there is unread again', () async {
      final harness = _Harness(4);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.kernels['s1']!
        ..turn('u1')
        ..turn('u2')
        ..turn('u3');
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      final s4 = harness.open('s4', base.add(const Duration(minutes: 3)));
      // Seen, then looked away: read, not shown, when it closes.
      harness.workspace.select(s1);
      harness.workspace.select(s4);
      expect(s1.unread, isFalse);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isFalse);

      s1.session;
      expect(
        s1.unread,
        isFalse,
        reason: 'aligned to the reopened conversation: not unread',
      );
      // A turn ending in the reopened conversation counts from there,
      // not from below the count it closed with.
      harness.kernels['s1']!.turn('u9');
      expect(s1.unread, isTrue);
    });

    test('the seen baseline waits for the history being read', () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.kernels['s1']!.turn('u1');
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      expect(s1.unread, isTrue);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 1)),
      );
      expect(s1.isOpen, isFalse);

      harness.loading.add('s1');
      s1.session;
      expect(s1.isOpen, isTrue);
      final kernel = harness.kernels['s1']!;
      expect(kernel.loadingHistory, isTrue);
      kernel.historyLoading = false;
      kernel.emitInfoChanged();
      expect(s1.unread, isTrue, reason: 'aligned once the reading ended');
    });

    testWidgets('the one-shot timer closes it when it comes due', (
      tester,
    ) async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      final base = harness.now;
      await tester.runAsync(harness.load);
      final s1 = harness.open('s1', base);
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      expect(harness.workspace.hasIdleCloseTimer, isTrue);

      harness.now = base.add(const Duration(minutes: 10));
      await tester.pump(const Duration(minutes: 10));
      expect(s1.isOpen, isFalse, reason: 'closed at its due time, by timer');
      expect(harness.kept('s2').isOpen && harness.kept('s3').isOpen, isTrue);
    });
  });

  group('headed', () {
    setUp(() => AppPlatform.debugHeadless = false);

    test('keeps what shows and eight more, quiet ten minutes', () async {
      final harness = _Harness(10);
      addTearDown(harness.dispose);
      final base = harness.now;
      await harness.load();
      final threads = [
        for (var i = 1; i <= 10; i++)
          harness.open('s$i', base.add(Duration(minutes: i - 1))),
      ];
      // s1 shown: kept besides the eight.
      harness.workspace.select(threads.first);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(minutes: 10)),
      );
      expect(
        threads[1].isOpen,
        isTrue,
        reason: 's2 quiet nine minutes: not yet',
      );
      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(minutes: 11)),
      );
      expect(threads[1].isOpen, isFalse, reason: 's2 quiet ten minutes');
      expect(threads.first.isOpen, isTrue, reason: 's1 shows');
      expect(
        threads.skip(2).every((thread) => thread.isOpen),
        isTrue,
        reason: 'the eight most recent stay',
      );
    });

    test("an app folder's conversation is never closed", () async {
      final harness = _Harness(3);
      addTearDown(harness.dispose);
      harness.workspace.appFolderRoot = '/p';
      final base = harness.now;
      await harness.load();
      final s1 = harness.open('s1', base);
      harness.open('s2', base.add(const Duration(minutes: 1)));
      harness.open('s3', base.add(const Duration(minutes: 2)));
      expect(harness.workspace.isAppFolder('/p'), isTrue);

      harness.workspace.pruneIdleSessions(
        now: base.add(const Duration(hours: 2)),
      );
      expect(
        s1.isOpen,
        isTrue,
        reason: "a bot's own folder: written to at once it is read anew",
      );
    });
  });
}

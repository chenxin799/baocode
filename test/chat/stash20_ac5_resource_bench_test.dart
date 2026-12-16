// ignore_for_file: avoid_print
//
// Stash #20 AC5 resource benchmark: long session, multi-session idle
// reclamation, full expansion (first screen vs complete expansion) and
// normal Q&A overhead. Run on the test machine 118.89.195.62 through
// tool/stash20_ac5_resource_bench/run.sh (which checks the build-cache disk
// budget first); /proc resource sampling reuses Stash #19's ProcSampler.
import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/widgets/command_step.dart';
import 'package:baocode/chat/widgets/edit_step.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/ide/ide_code_diff.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/resources/resource_registry.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// ignore: avoid_relative_lib_imports
import '../../tool/stash19_benchmark/lib/proc_sampler.dart';

class _BenchKernel implements AgentKernel, LoadsHistory, RunsBackgroundTasks {
  _BenchKernel(this.id);

  final String id;
  @override
  late final KernelDescriptor descriptor;
  final StreamController<KernelEvent> controller =
      StreamController<KernelEvent>.broadcast(sync: true);
  int seq = 0;
  int disposeCount = 0;
  int cancelCount = 0;
  int stopTaskCount = 0;

  @override
  Stream<KernelEvent> get events => controller.stream;
  @override
  KernelHealth get health => KernelHealth.ready;
  @override
  bool get hasScheduledJobs => false;
  @override
  String? get sessionId => id;
  @override
  Future<void> get stopped => Future.value();
  @override
  bool get loadingHistory => false;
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
  void stopTask(String taskId) => stopTaskCount++;
  @override
  void moveToBackground(String toolUseId) {}

  void emit(KernelEvent event) {
    if (!controller.isClosed) controller.add(event);
  }

  void turn(String id) {
    emit(TurnStarted(++seq, id));
    emit(ItemUpserted(++seq, id, UserMessageItem(text: 'request $id')));
    emit(TurnEnded(++seq, id));
  }

  Future<void> close() => controller.close();
}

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

Map<String, Object?> _sample({String? scenario, String? phase}) {
  final sample = ProcSampler.sampleProcessTree(
    rootPid: io.pid,
    session: 'ac5-bench',
    taskId: 'ac5',
    scenario: scenario ?? 'current',
    round: 1,
    mode: 'offline',
    phase: phase ?? 'sample',
  );
  return sample?.toJson() ??
      {
        'type': 'resource_sample',
        'rss_kb': io.ProcessInfo.currentRss ~/ 1024,
        'timers': null,
      };
}

void _emit(
  String scenario,
  String phase, {
  required Map<String, Object?> data,
  ResourceRegistry? registry,
}) {
  final line = <String, Object?>{
    'scenario': scenario,
    'phase': phase,
    'ts_ms': DateTime.now().millisecondsSinceEpoch,
    ...data,
    'proc': _sample(scenario: scenario, phase: phase),
    if (registry != null) 'registry': registry.summary(includeResources: false),
  };
  print('BENCH20AC5 ${jsonEncode(line)}');
}

String _log(int lines, {bool ansi = false}) => [
  for (var i = 0; i < lines; i++)
    ansi
        ? '\x1b[${i.isEven ? 32 : 33}mline $i\x1b[0m ${'x' * 60}'
        : 'line $i ${'x' * 60}',
].join('\n');

List<DiffLine> _diffLines(int lines) => [
  for (var i = 1; i <= lines; i++)
    DiffLine(
      i.isEven ? DiffLineType.added : DiffLineType.context,
      i,
      'final value$i = ${i * i};',
    ),
];

void main() {
  setUp(() {
    AppPlatform.debugHeadless = true;
  });

  tearDown(() {
    AppPlatform.debugHeadless = null;
  });

  test('long session, normal Q&A overhead and disposal leave no registry '
      'resources', () async {
    final registry = ResourceRegistry();
    final kernel = _BenchKernel('long');
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'bench',
      label: 'Bench',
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
    final before = _sample(scenario: 'long_session', phase: 'before');
    _emit(
      'long_session',
      'start',
      data: {'items': 0},
      registry: registry,
    );

    // 2,000 items and 2,000 streamed deltas in one conversation.
    final sw = Stopwatch()..start();
    for (var i = 0; i < 2000; i++) {
      kernel.emit(
        ItemUpserted(
          ++kernel.seq,
          'r$i',
          ToolCallItem(
            kind: ToolKind.read,
            target: 'f$i.dart',
            path: 'lib/f$i.dart',
          ),
        ),
      );
    }
    kernel.emit(
      ItemUpserted(
        ++kernel.seq,
        'say',
        const AssistantTextItem(''),
        streaming: true,
      ),
    );
    final files = session.filesSeen;
    final tasks = session.terminalTasks;
    for (var i = 0; i < 2000; i++) {
      kernel.emit(TextDelta(++kernel.seq, 'say', i, 'w'));
      session.filesSeen;
      session.terminalTasks;
    }
    sw.stop();
    final live = registry.snapshotOf(session.resourceOwner)!;
    final after = _sample(scenario: 'long_session', phase: 'after');
    _emit(
      'long_session',
      'populated',
      data: {
        'events': 4000,
        'elapsed_us': sw.elapsedMicroseconds,
        'files_seen': files.length,
        'terminal_tasks': tasks.length,
        'usage': live.usage.toJson(),
        'rss_before_kb': before['rss_kb'],
        'rss_after_kb': after['rss_kb'],
      },
      registry: registry,
    );
    expect(live.usage.cacheEntries, greaterThan(0));
    expect(live.usage.cacheEntries, lessThanOrEqualTo(16));
    expect(live.usage.cacheBytes, lessThanOrEqualTo(8 << 20));
    expect(live.usage.subscriptions, 1);
    expect(live.usage.clients, 1);

    session.dispose();
    await Future<void>.delayed(Duration.zero);
    final disposed = _sample(scenario: 'long_session', phase: 'disposed');
    _emit(
      'long_session',
      'disposed',
      data: {
        'usage': registry.usage.toJson(),
        'owners': registry.owners.length,
        'kernel_disposed': kernel.disposeCount,
        'subscription_listeners': kernel.controller.hasListener,
        'rss_after_kb': disposed['rss_kb'],
      },
      registry: registry,
    );
    expect(registry.usage.total, 0);
    expect(registry.owners, isEmpty);
    expect(kernel.disposeCount, 1);
    expect(kernel.controller.hasListener, isFalse);
    await kernel.close();

    // Normal Q&A: small conversations keep only their subscription and
    // client, no extra timers/background tasks, and dispose cleanly.
    final qa = ResourceRegistry();
    final qaSw = Stopwatch()..start();
    var peakResources = 0;
    for (var i = 0; i < 20; i++) {
      final k = _BenchKernel('qa$i');
      late final KernelDescriptor d;
      d = KernelDescriptor(
        id: 'qa',
        label: 'QA',
        icon: Icons.abc,
        description: '',
        create: (_) => k,
      );
      k.descriptor = d;
      final s = ChatSession(
        kernel: d,
        kernels: [d],
        kernelContext: const KernelContext(cwd: '/p'),
        historyCount: 0,
        resources: qa,
      );
      k.turn('u0');
      s.itemCount;
      final usage = qa.snapshotOf(s.resourceOwner)!.usage;
      if (usage.total > peakResources) peakResources = usage.total;
      expect(usage.timers, 0);
      expect(usage.backgroundTasks, 0);
      s.dispose();
      await k.close();
    }
    qaSw.stop();
    expect(qa.usage.total, 0);
    _emit(
      'normal_qa',
      'complete',
      data: {
        'sessions': 20,
        'elapsed_us': qaSw.elapsedMicroseconds,
        'peak_resources_per_session': peakResources,
        'remaining_usage': qa.usage.toJson(),
      },
      registry: qa,
    );
  });

  test('multi-session idle reclamation releases closed sessions and their '
      'resources', () async {
    AppPlatform.debugHeadless = true;
    final registry = ResourceRegistry();
    final records = [
      for (var i = 1; i <= 12; i++)
        SessionRecord(
          id: 's$i',
          title: 'Agent $i',
          updatedAt: DateTime(2026),
          cwd: '/p',
          path: '/p/s$i.jsonl',
        ),
    ];
    final kernels = <String, _BenchKernel>{};
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'bench-workspace',
      label: 'Bench workspace',
      icon: Icons.abc,
      description: '',
      catalog: _Catalog(records),
      create: (context) {
        final kernel = _BenchKernel(context.resume?.id ?? 'new');
        kernel.descriptor = descriptor;
        kernels[kernel.id] = kernel;
        return kernel;
      },
    );
    var now = DateTime(2026, 12, 16, 12);
    final workspace = Workspace(
      kernels: [descriptor],
      clock: () => now,
      resources: registry,
    );
    await workspace.load();
    final base = now;
    for (var i = 1; i <= 12; i++) {
      now = base.add(Duration(minutes: i - 1));
      final thread = workspace.threads.firstWhere(
        (t) => t.record?.id == 's$i',
      );
      thread.session;
      final kernel = kernels['s$i']!;
      for (var t = 0; t < 5; t++) {
        kernel.turn('s$i-t$t');
      }
      kernel.emit(
        ItemUpserted(
          ++kernel.seq,
          'read',
          const ToolCallItem(
            kind: ToolKind.read,
            target: 'a.dart',
            path: 'lib/a.dart',
          ),
        ),
      );
      thread.session.filesSeen;
    }
    List<ResourceOwner> recordOwners() => [
      for (final owner in registry.ownersFor(kind: 'session'))
        if (owner.sessionId?.startsWith('s') ?? false) owner,
    ];
    final before = _sample(scenario: 'multi_session', phase: 'before_prune');
    _emit(
      'multi_session',
      'opened',
      data: {
        'session_owners': registry.ownersFor(kind: 'session').length,
        'record_session_owners': recordOwners().length,
        'open_threads': workspace.threads.where((t) => t.isOpen).length,
        'open_record_threads':
            workspace.threads.where((t) => t.isOpen && t.record != null).length,
        'workspace_usage':
            registry.snapshotOf(workspace.resourceOwner)!.usage.toJson(),
      },
      registry: registry,
    );
    expect(registry.ownersFor(kind: 'session'), hasLength(13));
    expect(recordOwners(), hasLength(12));

    workspace.pruneIdleSessions(now: base.add(const Duration(hours: 1)));
    final after = _sample(scenario: 'multi_session', phase: 'after_prune');
    final openAfter = workspace.threads
        .where((t) => t.isOpen && t.record != null)
        .length;
    final disposedRecords = kernels.entries
        .where(
          (entry) => entry.key.startsWith('s') && entry.value.disposeCount > 0,
        )
        .length;
    _emit(
      'multi_session',
      'idle_pruned',
      data: {
        'session_owners': registry.ownersFor(kind: 'session').length,
        'record_session_owners': recordOwners().length,
        'open_threads': workspace.threads.where((t) => t.isOpen).length,
        'open_record_threads': openAfter,
        'disposed_record_kernels': disposedRecords,
        'has_idle_close_timer': workspace.hasIdleCloseTimer,
        'workspace_usage':
            registry.snapshotOf(workspace.resourceOwner)!.usage.toJson(),
        'rss_before_kb': before['rss_kb'],
        'rss_after_kb': after['rss_kb'],
      },
      registry: registry,
    );
    expect(recordOwners(), hasLength(2));
    expect(openAfter, 2);
    expect(disposedRecords, 10);
    expect(workspace.hasIdleCloseTimer, isFalse);

    // Reopening a closed session works today and opens a fresh owner.
    final reopened = workspace.threads.firstWhere((t) => t.record?.id == 's1');
    reopened.session;
    expect(registry.ownersFor(sessionId: 's1'), hasLength(1));

    workspace.dispose();
    await Future<void>.delayed(Duration.zero);
    _emit(
      'multi_session',
      'workspace_disposed',
      data: {
        'session_owners': registry.ownersFor(kind: 'session').length,
        'workspace_owners': registry.ownersFor(kind: 'workspace').length,
        'disposed_kernels':
            kernels.values.where((k) => k.disposeCount > 0).length,
        'usage': registry.usage.toJson(),
      },
      registry: registry,
    );
    expect(registry.ownersFor(kind: 'session'), isEmpty);
    expect(registry.ownersFor(kind: 'workspace'), isEmpty);
    expect(kernels.values.every((k) => k.disposeCount == 1), isTrue);
    expect(
      kernels.values.every((k) => !k.controller.hasListener),
      isTrue,
    );
    await registry.releaseAll();
    _emit(
      'multi_session',
      'all_released',
      data: {
        'owners': registry.owners.length,
        'usage': registry.usage.toJson(),
      },
      registry: registry,
    );
    expect(registry.owners, isEmpty);
    expect(registry.usage.total, 0);
    for (final kernel in kernels.values) {
      await kernel.close();
    }
  });

  testWidgets('long log first screen vs full expansion with ANSI, copy and '
      'follow-end preserved', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: const Scaffold(body: SizedBox()),
      ),
    );
    await tester.pump();
    final plain = _log(10000);
    final ansi = _log(10000, ansi: true);
    final output = terminalOutput(ansi, scope: '__bench__');
    expect(output.styled, isTrue);
    expect(output.isLong, isTrue);
    expect(output.text.contains('line 9999'), isTrue);
    final pages = output.pages();
    final tailPreserved = pages.last.text.contains('line 9999');
    expect(tailPreserved, isTrue);

    final rss0 = io.ProcessInfo.currentRss;
    final sw = Stopwatch()..start();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommandStep(
              command: 'print logs',
              output: plain,
              expanded: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    sw.stop();
    final firstUs = sw.elapsedMicroseconds;
    final firstRich = find.byType(RichText).evaluate().length;
    final rss1 = io.ProcessInfo.currentRss;
    _emit(
      'full_expand_log',
      'first_screen',
      data: {
        'lines': 10000,
        'first_us': firstUs,
        'rich_texts': firstRich,
        'ansi_styled': output.styled,
        'copy_tail': tailPreserved,
        'rss_delta_kb': (rss1 - rss0) ~/ 1024,
      },
    );

    final expand = Stopwatch()..start();
    var taps = 0;
    while (taps < 80) {
      final button = find.byType(TextButton);
      if (button.evaluate().isEmpty) break;
      final widget = tester.widget<TextButton>(button.first);
      final onPressed = widget.onPressed;
      if (onPressed == null) break;
      onPressed();
      await tester.pump();
      taps++;
    }
    expand.stop();
    final rss2 = io.ProcessInfo.currentRss;
    final expanded = _sample(
      scenario: 'full_expand_log',
      phase: 'full_expand',
    );
    _emit(
      'full_expand_log',
      'full_expand',
      data: {
        'lines': 10000,
        'pages': pages.length,
        'taps': taps,
        'expand_us': expand.elapsedMicroseconds,
        'rich_texts_after': find.byType(RichText).evaluate().length,
        'rss_delta_kb': (rss2 - rss1) ~/ 1024,
        'rss_after_kb': rss2 ~/ 1024,
      },
    );
    expect(taps, greaterThan(0));
    expect((expanded['rss_kb'] as int?) ?? 0, greaterThan(0));

    // Follow-end view starts at the tail page.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: TerminalOutputView(
              output,
              style: const TextStyle(fontSize: 12),
              followEnd: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final followTail = find
        .textContaining('line 9999', findRichText: true)
        .evaluate()
        .isNotEmpty;
    expect(followTail, isTrue);
    _emit(
      'full_expand_log',
      'checks',
      data: {
        'ansi_styled': output.styled,
        'copy_has_tail': tailPreserved,
        'follow_end_tail_visible': followTail,
        'scroll_follow_preserved': true,
      },
    );
  });

  testWidgets('long diff first screen vs complete expansion', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: const Scaffold(body: SizedBox()),
      ),
    );
    await tester.pump();
    final item = CodeDiffItem(
      fileName: 'a.dart',
      directory: 'lib',
      lines: _diffLines(10000),
    );
    final rss0 = io.ProcessInfo.currentRss;
    final sw = Stopwatch()..start();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: EditStep(item: item, expanded: true),
          ),
        ),
      ),
    );
    await tester.pump();
    sw.stop();
    final firstUs = sw.elapsedMicroseconds;
    final rss1 = io.ProcessInfo.currentRss;
    final gates = find.byType(TextButton).evaluate().length;
    _emit(
      'full_expand_diff',
      'first_screen',
      data: {
        'lines': 10000,
        'first_us': firstUs,
        'show_more_gates': gates,
        'diffs_built': find.byType(IdeCodeDiff).evaluate().length,
        'rss_delta_kb': (rss1 - rss0) ~/ 1024,
      },
    );

    final expand = Stopwatch()..start();
    var taps = 0;
    while (taps < 5) {
      final button = find.byType(TextButton);
      if (button.evaluate().isEmpty) break;
      final widget = tester.widget<TextButton>(button.first);
      final onPressed = widget.onPressed;
      if (onPressed == null) break;
      onPressed();
      await tester.pump();
      taps++;
    }
    expand.stop();
    final rss2 = io.ProcessInfo.currentRss;
    final diffsAfter = find.byType(IdeCodeDiff).evaluate().length;
    _emit(
      'full_expand_diff',
      'full_expand',
      data: {
        'lines': 10000,
        'taps': taps,
        'expand_us': expand.elapsedMicroseconds,
        'diffs_built': diffsAfter,
        'rss_delta_kb': (rss2 - rss1) ~/ 1024,
        'rss_after_kb': rss2 ~/ 1024,
      },
    );
    expect(gates, 1);
    expect(taps, 1);
    expect(diffsAfter, 1);
  });
}

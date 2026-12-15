import 'dart:async';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/widgets/edit_step.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/ide/ide_code_diff.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Kernel implements AgentKernel {
  _Kernel(this.descriptor, this.events);

  @override
  final KernelDescriptor descriptor;
  @override
  final Stream<KernelEvent> events;
  @override
  bool get hasScheduledJobs => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

({ChatSession session, StreamController<KernelEvent> live}) _session() {
  final live = StreamController<KernelEvent>.broadcast(sync: true);
  addTearDown(live.close);
  late final KernelDescriptor descriptor;
  descriptor = KernelDescriptor(
    id: 'cache-test',
    label: 'Cache test',
    icon: Icons.abc,
    description: '',
    create: (_) => _Kernel(descriptor, live.stream),
  );
  final session = ChatSession(
    kernel: descriptor,
    kernels: [descriptor],
    kernelContext: const KernelContext(cwd: '/p'),
    historyCount: 0,
  );
  addTearDown(session.dispose);
  return (session: session, live: live);
}

void main() {
  group('markdown parse cache', () {
    setUp(() {
      AppPlatform.debugHeadless = false;
      debugClearParsedMarkdown();
    });

    tearDown(() {
      AppPlatform.debugHeadless = null;
      debugClearParsedMarkdown();
    });

    test('hits equal content in one project, misses another project and '
        'changed content', () {
      final a = debugParseMarkdown('alpha **one**', scope: '/p/a');
      expect(debugParsedMisses, 1);
      expect(debugParsedHits, 0);
      final again = debugParseMarkdown('alpha **one**', scope: '/p/a');
      expect(identical(again, a), isTrue);
      expect(debugParsedHits, 1);

      final otherProject = debugParseMarkdown('alpha **one**', scope: '/p/b');
      expect(identical(otherProject, a), isFalse);
      expect(debugParsedMisses, 2);
      expect(debugParsedHits, 1);

      final changed = debugParseMarkdown('alpha **two**', scope: '/p/a');
      expect(identical(changed, a), isFalse);
      expect(debugParsedMisses, 3);
      expect(debugParsedCount, 3);
    });

    test('headless keeps at most 32 texts / 128 KiB and evicts the oldest', () {
      AppPlatform.debugHeadless = true;
      final first = debugParseMarkdown('text ${'x' * 90} 0', scope: '/p');
      for (var i = 1; i < 33; i++) {
        debugParseMarkdown('text ${'x' * 90} $i', scope: '/p');
      }
      expect(debugParsedCount, 32);
      expect(debugParsedChars, lessThanOrEqualTo(128 * 1024));
      final again = debugParseMarkdown('text ${'x' * 90} 0', scope: '/p');
      expect(identical(again, first), isFalse);
      expect(debugParsedMisses, 34);
    });
  });

  group('diff sides cache', () {
    setUp(() {
      debugClearDiffSidesCache();
      debugSetDiffSidesCacheLimits();
    });

    tearDown(() {
      debugClearDiffSidesCache();
      debugSetDiffSidesCacheLimits();
      debugEditStepLargeDiffLines = null;
    });

    CodeDiffItem item(List<DiffLine> lines) =>
        CodeDiffItem(fileName: 'a.dart', directory: 'lib', lines: lines);

    test('hits the same lines, path and project; misses another project, '
        'path or changed lines', () {
      final source = item(const [
        DiffLine(DiffLineType.context, 1, 'a'),
        DiffLine(DiffLineType.removed, 2, 'b'),
        DiffLine(DiffLineType.added, 2, 'B'),
      ]);
      final first = diffSidesFor(source, scope: 'p1');
      expect(debugDiffSidesCacheMisses, 1);
      expect(diffSidesFor(source, scope: 'p1'), same(first));
      expect(debugDiffSidesCacheHits, 1);

      expect(diffSidesFor(source, scope: 'p2'), isNot(same(first)));
      expect(debugDiffSidesCacheMisses, 2);

      final renamed = item(source.lines);
      // Same file path and lines: content-addressed, a hit.
      expect(diffSidesFor(renamed, scope: 'p1'), same(first));
      expect(debugDiffSidesCacheHits, 2);

      final otherPath = CodeDiffItem(
        fileName: 'b.dart',
        directory: 'lib',
        lines: source.lines,
      );
      expect(diffSidesFor(otherPath, scope: 'p1'), isNot(same(first)));

      final changed = item(const [
        DiffLine(DiffLineType.context, 1, 'a'),
        DiffLine(DiffLineType.added, 2, 'B2'),
      ]);
      expect(diffSidesFor(changed, scope: 'p1'), isNot(same(first)));
    });

    test('bounds entries and bytes', () {
      debugSetDiffSidesCacheLimits(maxEntries: 10, maxBytes: 500);
      CodeDiffItem source(int i) => item([
        DiffLine(DiffLineType.added, i, 'value $i'),
        DiffLine(DiffLineType.context, i + 1, 'same'),
      ]);
      for (var i = 0; i < 5; i++) {
        diffSidesFor(source(i), scope: 'p');
      }
      expect(debugDiffSidesCacheEntries, lessThanOrEqualTo(3));
      expect(debugDiffSidesCacheBytes, lessThanOrEqualTo(500));
      // A single diff larger than the limit is not kept.
      debugSetDiffSidesCacheLimits(maxEntries: 10, maxBytes: 100);
      debugClearDiffSidesCache();
      diffSidesFor(source(99), scope: 'p');
      expect(debugDiffSidesCacheEntries, 0);
    });

    testWidgets('a long diff waits behind Show more, then builds same diff', (
      tester,
    ) async {
      debugEditStepLargeDiffLines = 3;
      final source = item(const [
        DiffLine(DiffLineType.context, 1, 'a'),
        DiffLine(DiffLineType.removed, 2, 'b'),
        DiffLine(DiffLineType.added, 2, 'B'),
        DiffLine(DiffLineType.context, 3, 'c'),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: EditStep(item: source, expanded: true),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(IdeCodeDiff), findsNothing);
      expect(find.byType(TextButton), findsOneWidget);
      expect(find.textContaining('4 lines'), findsOneWidget);

      await tester.tap(find.byType(TextButton));
      await tester.pump();
      expect(find.byType(IdeCodeDiff), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
      final diff = tester.widget<IdeCodeDiff>(find.byType(IdeCodeDiff));
      expect(diff.original, 'a\nb\nc');
      expect(diff.modified, 'a\nB\nc');
    });
  });

  group('ChatSession derived caches', () {
    test('streamed text deltas reuse every projection; structural changes '
        'invalidate only what they affect', () {
      final (:session, :live) = _session();
      var seq = 0;
      live.add(
        ItemUpserted(++seq, 'u1', const UserMessageItem(text: 'Fix it')),
      );
      for (var i = 0; i < 500; i++) {
        live.add(
          ItemUpserted(
            ++seq,
            'r$i',
            ToolCallItem(
              kind: ToolKind.read,
              target: 'f$i.dart',
              path: 'lib/f$i.dart',
            ),
          ),
        );
      }
      live.add(
        FileEdited(
          ++seq,
          const FileChange(path: 'old.dart', added: 1, removed: 0),
          turnId: 'u1',
        ),
      );
      live.add(ItemUpserted(++seq, 'say', const AssistantTextItem('')));
      final files = session.filesSeen;
      final tasks = session.terminalTasks;
      final edits = session.turnEdits;
      expect(files, hasLength(501));
      expect(edits, hasLength(1));

      session.debugResetDerivedStats();
      for (var i = 0; i < 50; i++) {
        live.add(TextDelta(++seq, 'say', i, 'w'));
        expect(session.filesSeen, same(files));
        expect(session.terminalTasks, same(tasks));
        expect(session.turnEdits, same(edits));
      }
      expect(session.debugDerivedComputes, 0);
      expect(session.debugDerivedHits, 150);

      // A file edit invalidates files, changes and turn edits; tasks stay.
      live.add(
        FileEdited(
          ++seq,
          const FileChange(path: 'a.dart', added: 1, removed: 0),
          turnId: 'u1',
        ),
      );
      expect(session.terminalTasks, same(tasks));
      expect(session.filesSeen, contains('/p/a.dart'));
      expect(session.turnEdits.last.path, '/p/a.dart');
      final filesAfterEdit = session.filesSeen;

      // A task report invalidates tasks only.
      live.add(
        TasksReported(++seq, [
          KernelTask(
            id: 't1',
            description: 'server',
            kind: KernelTaskKind.command,
            status: CommandStatus.running,
            startedAt: DateTime(2026),
          ),
        ]),
      );
      expect(session.terminalTasks, hasLength(1));
      expect(session.filesSeen, same(filesAfterEdit));

      // A new item invalidates everything; a rewind does too.
      live.add(
        ItemUpserted(
          ++seq,
          'r-extra',
          const ToolCallItem(
            kind: ToolKind.read,
            target: 'extra',
            path: 'extra.dart',
          ),
        ),
      );
      expect(session.filesSeen, contains('/p/extra.dart'));
      expect(session.terminalTasks, same(session.terminalTasks));

      // Clear tasks only invalidates terminalTasks.
      live.add(
        TasksReported(++seq, [
          KernelTask(
            id: 't2',
            description: 'server',
            kind: KernelTaskKind.command,
            status: CommandStatus.succeeded,
            startedAt: DateTime(2026),
          ),
        ]),
      );
      final beforeClear = session.filesSeen;
      session.clearTasks(session.terminalTasks);
      expect(session.terminalTasks, isEmpty);
      expect(session.filesSeen, same(beforeClear));
    });
  });
}

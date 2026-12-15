// ignore_for_file: avoid_print
//
// Stash #19 AC3 benchmark: representative 10k-line log/diff and streaming
// session costs. Run on the test machine (118.89.195.62) through
// /root/baocode-stash19/remote_test_lock.sh ac3.
import 'dart:async';
import 'dart:io' show ProcessInfo;

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/widgets/command_step.dart';
import 'package:baocode/chat/widgets/edit_step.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/ide/ide_code_diff.dart';
import 'package:baocode/theme/app_theme.dart';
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
  test('terminalOutput 10k ANSI lines', () {
    final output = _log(10000, ansi: true);
    final sw = Stopwatch()..start();
    final first = terminalOutput(output);
    sw.stop();
    final firstUs = sw.elapsedMicroseconds;
    final hits = Stopwatch()..start();
    for (var i = 0; i < 1000; i++) {
      terminalOutput(output);
    }
    hits.stop();
    final rss0 = ProcessInfo.currentRss;
    final distinct = Stopwatch()..start();
    for (var i = 0; i < 80; i++) {
      terminalOutput('\x1b[31mout$i ${'y' * 20000}\x1b[0m');
    }
    distinct.stop();
    final rss1 = ProcessInfo.currentRss;
    print(
      'BENCH terminal_first_us=$firstUs hits1000_us='
      '${hits.elapsedMicroseconds} text=${first.text.length} '
      'runs=${first.runs.length} input=${output.length} '
      'distinct80_ms=${distinct.elapsedMicroseconds ~/ 1000} '
      'rss_delta_kb=${(rss1 - rss0) ~/ 1024} rss_kb=${rss1 ~/ 1024}',
    );
  });

  testWidgets('CommandStep 10k log lines', (tester) async {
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
    final output = _log(10000);
    final rss0 = ProcessInfo.currentRss;
    final sw = Stopwatch()..start();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommandStep(
              command: 'print logs',
              output: output,
              expanded: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    sw.stop();
    final firstUs = sw.elapsedMicroseconds;
    final rss1 = ProcessInfo.currentRss;
    final second = Stopwatch()..start();
    await tester.pump();
    second.stop();
    final richTexts = find.byType(RichText).evaluate().length;
    print(
      'BENCH command_10k_first_us=$firstUs second_us='
      '${second.elapsedMicroseconds} richTexts=$richTexts '
      'rss_delta_kb=${(rss1 - rss0) ~/ 1024} rss_kb=${rss1 ~/ 1024}',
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
    print(
      'BENCH command_10k_expand_us=${expand.elapsedMicroseconds} taps=$taps '
      'richTexts_after=${find.byType(RichText).evaluate().length} '
      'rss_after_kb=${ProcessInfo.currentRss ~/ 1024}',
    );
  });

  testWidgets('EditStep 10k diff lines', (tester) async {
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
    final rss0 = ProcessInfo.currentRss;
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
    final rss1 = ProcessInfo.currentRss;
    final diffs = find.byType(IdeCodeDiff).evaluate().length;
    final second = Stopwatch()..start();
    await tester.pump();
    second.stop();
    print(
      'BENCH diff_10k_first_us=$firstUs second_us='
      '${second.elapsedMicroseconds} diffs=$diffs '
      'rss_delta_kb=${(rss1 - rss0) ~/ 1024} rss_kb=${rss1 ~/ 1024}',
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
    print(
      'BENCH diff_10k_expand_us=${expand.elapsedMicroseconds} taps=$taps '
      'diffs_after=${find.byType(IdeCodeDiff).evaluate().length} '
      'rss_after_kb=${ProcessInfo.currentRss ~/ 1024}',
    );
  });

  test('ChatSession streaming 500 deltas derived caches', () {
    final live = StreamController<KernelEvent>.broadcast(sync: true);
    addTearDown(live.close);
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'test',
      label: 'Test',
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
    var seq = 0;
    for (var i = 0; i < 2000; i++) {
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
    live.add(ItemUpserted(++seq, 'say', const AssistantTextItem('')));
    expect(session.filesSeen, hasLength(2000));
    final sw = Stopwatch()..start();
    for (var i = 0; i < 500; i++) {
      live.add(TextDelta(++seq, 'say', i, 'w'));
      session.filesSeen;
      session.terminalTasks;
      session.turnEdits;
    }
    sw.stop();
    print(
      'BENCH session_500_deltas_us=${sw.elapsedMicroseconds} '
      'files=${session.filesSeen.length}',
    );
  });

  test('markdown parse cache 10k log text', () {
    debugClearParsedMarkdown();
    final text = _log(10000);
    final sw = Stopwatch()..start();
    final nodes = debugParseMarkdown(text);
    sw.stop();
    final firstUs = sw.elapsedMicroseconds;
    debugClearParsedMarkdown();
    // Kept by the parse cache (within its per-entry limit): 2,000 lines.
    final kept = _log(2000);
    debugParseMarkdown(kept);
    final hits = Stopwatch()..start();
    for (var i = 0; i < 1000; i++) {
      debugParseMarkdown(kept);
    }
    hits.stop();
    print(
      'BENCH markdown_parse_10k_us=$firstUs kept2000_hits1000_us='
      '${hits.elapsedMicroseconds} nodes=${nodes.length} '
      'kept=$debugParsedCount',
    );
    debugClearParsedMarkdown();
  });
}

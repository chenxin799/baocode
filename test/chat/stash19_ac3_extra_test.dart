import 'dart:async';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/derived_cache.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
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
    id: 'ac3-extra',
    label: 'AC3 extra',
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
  test('content digest is SHA-256 (collision-resistant) and content-addressed',
      () {
    expect(
      contentDigestOf('abc').hex,
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(contentDigestOf('abc').length, 3);
    expect(contentDigestOf('abc') == contentDigestOf('abd'), isFalse);
    final hasher = ContentHasher()
      ..addString('a')
      ..addInt(1);
    final other = ContentHasher()
      ..addString('a')
      ..addInt(1);
    expect(hasher.digest == other.digest, isTrue);
  });

  test('ChatSession invalidates projections on revert and turn boundary '
      'events while keeping text-delta hits', () {
    final (:session, :live) = _session();
    var seq = 0;
    live.add(
      ItemUpserted(
        ++seq,
        'u1',
        const UserMessageItem(text: 'Fix it'),
      ),
    );
    live.add(
      ItemUpserted(
        ++seq,
        'r1',
        const ToolCallItem(
          kind: ToolKind.read,
          target: 'a.dart',
          path: 'lib/a.dart',
        ),
      ),
    );
    live.add(
      FileEdited(
        ++seq,
        const FileChange(path: 'lib/a.dart', added: 1, removed: 0),
        turnId: 'u1',
      ),
    );
    expect(session.fileChanges, hasLength(1));
    expect(session.turnEdits, hasLength(1));
    expect(session.filesSeen, contains('/p/lib/a.dart'));

    // Reverting changes invalidates fileChanges/turnEdits (and filesSeen).
    live.add(ChangesReverted(++seq));
    expect(session.fileChanges, isEmpty);
    expect(session.turnEdits, isEmpty);

    // A streaming text delta keeps projections cached.
    live.add(
      ItemUpserted(++seq, 'say', const AssistantTextItem('')),
    );
    final files = session.filesSeen;
    final tasks = session.terminalTasks;
    session.debugResetDerivedStats();
    for (var i = 0; i < 10; i++) {
      live.add(TextDelta(++seq, 'say', i, 'w'));
      expect(session.filesSeen, same(files));
      expect(session.terminalTasks, same(tasks));
    }
    expect(session.debugDerivedComputes, 0);

    // Turn boundaries mutate items (final reply/usage), so cached
    // projections are recomputed rather than left stale.
    session.debugResetDerivedStats();
    live.add(TurnStarted(++seq, 't1'));
    expect(session.filesSeen, files);
    expect(session.debugDerivedComputes, 1);
    session.debugResetDerivedStats();
    live.add(TurnEnded(++seq, 't1'));
    expect(session.filesSeen, files);
    expect(session.debugDerivedComputes, 1);
  });

  testWidgets('finishing a followed long command keeps the tail page',
      (tester) async {
    final output = [for (var i = 0; i < 600; i++) 'tail line $i'].join('\n');
    Widget app({required bool followEnd}) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: SizedBox(
            width: 900,
            child: TerminalOutputView(
              terminalOutput(output, scope: 'test'),
              style: const TextStyle(fontSize: 12),
              followEnd: followEnd,
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(app(followEnd: true));
    await tester.pump();
    expect(find.textContaining('tail line 599'), findsOneWidget);
    expect(find.textContaining('tail line 0'), findsNothing);
    await tester.pumpWidget(app(followEnd: false));
    await tester.pump();
    expect(find.textContaining('tail line 599'), findsOneWidget);
    expect(find.textContaining('tail line 0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a running long output follows its growing end and pages back',
      (tester) async {
    String log(int lines) => [for (var i = 0; i < lines; i++) 'line $i']
        .join('\n');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 900,
              child: TerminalOutputView(
                terminalOutput(log(500), scope: 'test'),
                style: const TextStyle(fontSize: 12),
                followEnd: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('line 499'), findsOneWidget);
    expect(find.textContaining('line 250'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 900,
              child: TerminalOutputView(
                terminalOutput(log(700), scope: 'test'),
                style: const TextStyle(fontSize: 12),
                followEnd: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('line 699'), findsOneWidget);
    expect(find.textContaining('line 499'), findsNothing);

    await tester.tap(find.byType(TextButton));
    await tester.pump();
    expect(find.textContaining('line 450'), findsOneWidget);
    await tester.tap(find.byType(TextButton));
    await tester.pump();
    expect(find.textContaining('line 250'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

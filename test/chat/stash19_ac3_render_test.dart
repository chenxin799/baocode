import 'package:baocode/chat/chat_feed.dart';
import 'package:baocode/chat/chat_history_view.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer_draft.dart';
import 'package:baocode/chat/widgets/command_step.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Feed extends ChangeNotifier implements ChatFeed {
  _Feed(this.items, {this.streaming = false});

  final List<ChatItem> items;
  bool streaming;

  void write(int n) {
    final answer = items.last as AssistantTextItem;
    items.last = AssistantTextItem('${answer.text} word$n');
    notifyListeners();
  }

  void finish(String text) {
    items.last = AssistantTextItem(text);
    streaming = false;
    notifyListeners();
  }

  @override
  int get itemCount => items.length + (streaming ? 1 : 0);

  @override
  ChatItem itemAt(int index) => index < items.length
      ? items[index]
      : const LiveStatusItem('Planning next move', visible: false);

  @override
  bool get isStreaming => streaming;

  @override
  bool get isUnprompted => false;

  @override
  bool get canEditMessages => false;

  @override
  ({int index, ComposerDraft draft})? get editing => null;

  @override
  set editing(({int index, ComposerDraft draft})? value) {}

  @override
  void editMessage(int index, ComposerMessage message, {UserPlace? from}) {}

  @override
  VoidCallback? moveToBackgroundAt(int index) => null;

  @override
  VoidCallback? stopAt(int index) => null;
}

Finder _text(String text) => find.textContaining(text, findRichText: true);

void main() {
  testWidgets('a long terminal output is paged; Select All still copies every '
      'hidden line', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 700);
    addTearDown(tester.view.reset);
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final lines = [for (var i = 0; i < 600; i++) 'line $i ${'x' * 10}'];
    final output = lines.join('\n');
    final feed = _Feed([
      const UserMessageItem(text: 'Run it'),
      TerminalItem(command: 'print logs', output: output),
      const AssistantTextItem('Done.'),
    ]);
    addTearDown(feed.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(body: ChatHistoryView(feed: feed)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.textContaining('print logs', findRichText: true).first,
    );
    await tester.pumpAndSettle();
    expect(find.byType(TerminalOutputView), findsOneWidget);
    expect(_text('line 0 '), findsOneWidget);
    expect(_text('line 250 '), findsNothing);

    final mouse = await tester.startGesture(
      tester.getCenter(_text('line 0 ')),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(copied, isNotNull);
    expect(copied, contains('line 0 ${'x' * 10}'));
    expect(copied, contains('line 250 ${'x' * 10}'));
    expect(copied, contains('line 599 ${'x' * 10}'));
    expect(copied, contains(output));

    // Show more builds the next page; scrolling still works in the card.
    await tester.ensureVisible(find.byType(TextButton));
    await tester.pump();
    await tester.tap(find.byType(TextButton));
    await tester.pump();
    expect(_text('line 250 '), findsOneWidget);
    final position = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(CommandStep),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('streamed words coalesce by frame, the last packet arrives '
      'after the cooldown and turn end shows the final state at once', (
    tester,
  ) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    final feed = _Feed([
      const UserMessageItem(text: 'A question'),
      const AssistantTextItem('word0'),
    ], streaming: true);
    addTearDown(feed.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(body: ChatHistoryView(feed: feed)),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    var built = 0;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      if (element.widget is ChatHistoryView) built++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);

    feed.write(1);
    await tester.pump();
    expect(_text('word1'), findsOneWidget);
    expect(built, 1);

    for (var n = 2; n <= 31; n++) {
      feed.write(n);
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(built, inInclusiveRange(4, 6));
    expect(_text('word31'), findsNothing, reason: 'waiting for its frame');
    await tester.pump(const Duration(milliseconds: 66));
    expect(_text('word31'), findsOneWidget);
    // Let the frame timer finish so the next word is the first after a pause.
    await tester.pump(const Duration(milliseconds: 66));

    // A packet sent while a frame is cooling down shows at its end, last.
    feed.write(32);
    await tester.pump();
    expect(_text('word32'), findsOneWidget);
    final beforeTail = built;
    feed.write(33);
    await tester.pump(const Duration(milliseconds: 10));
    expect(built, beforeTail, reason: 'waiting for the cooldown');
    expect(_text('word33'), findsNothing);
    await tester.pump(const Duration(milliseconds: 66));
    expect(_text('word33'), findsOneWidget);

    // A turn ending with a final packet shows it at once.
    feed.finish('final answer word36');
    await tester.pump();
    expect(_text('final answer word36'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

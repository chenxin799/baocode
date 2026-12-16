import 'dart:convert';
import 'dart:typed_data';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/chat/widgets/content_image.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/platform/memory_budget.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;

// A 1x1 PNG, as in content_image_test.
const _pixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

/// Lets the images on screen be decoded.
Future<void> _decode(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await tester.pump();
}

/// Images of a chosen size (or a chosen payload, for a real picture),
/// counted as they are read.
class _Source {
  final sizes = <String, int>{};
  final payloads = <String, Uint8List>{};
  final reads = <String, int>{};
  final existence = FileExistence((_) async => true);

  Future<Uint8List> readBytes(String path) async {
    reads[path] = (reads[path] ?? 0) + 1;
    return payloads[path] ?? Uint8List(sizes[path] ?? 0);
  }

  FileOpenScope scope({Widget child = const SizedBox()}) => FileOpenScope(
    root: '/p',
    onOpen: (_) {},
    existence: existence,
    readBytes: readBytes,
    child: child,
  );
}

String _textOf(List<md.Node> nodes) =>
    nodes.map((node) => node.textContent).join();

void main() {
  group('ChatFileImageCache', () {
    late _Source source;
    late FileOpenScope files;

    setUp(() {
      ChatFileImageCache.clear();
      ChatFileImageCache.debugTotalBytesBudget = null;
      source = _Source();
      files = source.scope();
      addTearDown(source.existence.dispose);
    });

    tearDown(() {
      ChatFileImageCache.clear();
      ChatFileImageCache.debugTotalBytesBudget = null;
      AppPlatform.debugHeadless = null;
    });

    Future<ChatFileImageRead> load(String path) async {
      final read = ChatFileImageCache.readOf(files, path);
      await read.future;
      return read;
    }

    test('the total budget is the engine image cache’s, headless or '
        'desktop', () {
      AppPlatform.debugHeadless = true;
      expect(ChatFileImageCache.totalBytesBudget, MemoryBudget.imageCacheBytes);
      expect(MemoryBudget.imageCacheBytes, 8 << 20);
      AppPlatform.debugHeadless = false;
      expect(ChatFileImageCache.totalBytesBudget, MemoryBudget.imageCacheBytes);
      expect(MemoryBudget.imageCacheBytes, 48 << 20);
    });

    test('over the headless budget the oldest is dropped and read again', () async {
      AppPlatform.debugHeadless = true;
      const mb = 1 << 20;
      source.sizes.addAll({
        '/p/a.png': 3 * mb,
        '/p/b.png': 3 * mb,
        '/p/c.png': 3 * mb,
      });
      await load('/p/a.png');
      final b = await load('/p/b.png');
      final c = await load('/p/c.png');
      expect(
        ChatFileImageCache.debugCachedBytes,
        6 * mb,
        reason: 'a dropped: 9MB over an 8MB budget',
      );
      expect(ChatFileImageCache.debugCachedCount, 2);
      expect(
        identical(ChatFileImageCache.readOf(files, '/p/b.png'), b),
        isTrue,
        reason: 'b still kept',
      );
      expect(identical(ChatFileImageCache.readOf(files, '/p/c.png'), c), isTrue);

      final a = ChatFileImageCache.readOf(files, '/p/a.png');
      expect(await a.future, isNotNull, reason: 'dropped, so read again');
      expect(a.image?.bytes.length, 3 * mb);
      expect(source.reads['/p/a.png'], 2);
      expect(source.reads['/p/b.png'], 1);
      expect(source.reads['/p/c.png'], 1);
    });

    test('one image past the headless budget is read but not kept', () async {
      AppPlatform.debugHeadless = true;
      source.sizes['/p/big.png'] = 9 << 20;
      final first = await load('/p/big.png');
      expect(first.image?.bytes.length, 9 << 20, reason: 'the reader gets it');
      expect(
        ChatFileImageCache.debugCachedBytes,
        0,
        reason: 'nothing kept is over budget',
      );
      final second = ChatFileImageCache.readOf(files, '/p/big.png');
      expect(identical(second, first), isFalse);
      expect(await second.future, isNotNull);
      expect(source.reads['/p/big.png'], 2);
    });

    test('an image put by update counts toward the headless budget', () async {
      AppPlatform.debugHeadless = true;
      source.sizes['/p/a.png'] = 3 << 20;
      await load('/p/a.png');
      ImageAttachment put() => ImageAttachment(
        bytes: Uint8List(3 << 20),
        mediaType: 'image/png',
      );
      ChatFileImageCache.update(files, '/p/b.png', put());
      ChatFileImageCache.update(files, '/p/c.png', put());
      expect(ChatFileImageCache.debugCachedBytes, 6 << 20);
      final a = ChatFileImageCache.readOf(files, '/p/a.png');
      await a.future;
      expect(source.reads['/p/a.png'], 2, reason: 'a dropped when c was put');
    });

    test('on the desktop bytes alone drop nothing', () async {
      AppPlatform.debugHeadless = false;
      const mb = 1 << 20;
      ChatFileImageRead? first;
      for (var i = 0; i < 10; i++) {
        source.sizes['/p/d$i.png'] = mb;
        final read = await load('/p/d$i.png');
        first ??= read;
      }
      expect(ChatFileImageCache.totalBytesBudget, 48 << 20);
      expect(
        ChatFileImageCache.debugCachedBytes,
        10 * mb,
        reason: '10MB stays within the desktop 48MB total budget',
      );
      expect(identical(ChatFileImageCache.readOf(files, '/p/d0.png'), first), isTrue);
    });

    test('on the desktop past twenty-four the oldest is dropped', () async {
      AppPlatform.debugHeadless = false;
      for (var i = 0; i < 25; i++) {
        source.sizes['/p/e$i.png'] = 1;
        await load('/p/e$i.png');
      }
      expect(ChatFileImageCache.debugCachedCount, 24);
      final again = ChatFileImageCache.readOf(files, '/p/e0.png');
      await again.future;
      expect(source.reads['/p/e0.png'], 2);
    });

    testWidgets('headless: a dropped image still shows mounted, and is '
        'read again when it returns', (tester) async {
      AppPlatform.debugHeadless = true;
      final pixel = base64Decode(_pixel);
      ChatFileImageCache.debugTotalBytesBudget = pixel.length + 10;
      source.payloads['/p/a.png'] = pixel;
      source.payloads['/p/b.png'] = pixel;

      Future<void> mount(String markdown) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: source.scope(child: MarkdownView(markdown)),
            ),
          ),
        );
        await _decode(tester);
        await _decode(tester);
      }

      await mount('![a](a.png)\n\n![b](b.png)');
      // Two such pictures are over the budget, so a is dropped from the
      // cache; its mounted widget still holds and shows it.
      expect(find.byType(ContentImage), findsNWidgets(2));
      expect(source.reads['/p/a.png'], 1);
      expect(source.reads['/p/b.png'], 1);

      await tester.pumpWidget(const SizedBox());
      await mount('![a](a.png)');
      expect(source.reads['/p/a.png'], 2, reason: 'dropped, so read again');
      expect(find.byType(ContentImage), findsOneWidget);
      expect(find.text('[a]'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('the markdown parse cache', () {
    setUp(() {
      AppPlatform.debugHeadless = null;
      debugClearParsedMarkdown();
    });

    tearDown(() {
      AppPlatform.debugHeadless = null;
      debugClearParsedMarkdown();
    });

    test('headless keeps 32 texts / 128K characters, the desktop as before', () {
      AppPlatform.debugHeadless = false;
      expect(debugParsedKept, 480);
      expect(debugParsedMaxChars, 2 * 1024 * 1024);
      AppPlatform.debugHeadless = true;
      expect(debugParsedKept, 32);
      expect(debugParsedMaxChars, 128 * 1024);
    });

    test('headless past thirty-two the oldest is parsed again', () {
      AppPlatform.debugHeadless = true;
      final first = debugParseMarkdown('alpha 0');
      List<md.Node>? newest;
      for (var i = 1; i < 33; i++) {
        newest = debugParseMarkdown('alpha $i');
      }
      expect(debugParsedCount, 32);
      expect(
        identical(debugParseMarkdown('alpha 32'), newest),
        isTrue,
        reason: 'the newest is kept',
      );
      final reparsed = debugParseMarkdown('alpha 0');
      expect(identical(reparsed, first), isFalse, reason: 'the oldest dropped');
      expect(_textOf(reparsed), _textOf(first));
      expect(debugParsedCount, 32);
    });

    test('headless past 128K characters the oldest is parsed again', () {
      AppPlatform.debugHeadless = true;
      String big(int i) => "${'a' * 19999}$i";
      final first = debugParseMarkdown(big(0));
      List<md.Node>? newest;
      for (var i = 1; i < 7; i++) {
        newest = debugParseMarkdown(big(i));
      }
      expect(debugParsedChars, 6 * 20000, reason: 'characters, not count');
      expect(debugParsedCount, 6);
      expect(identical(debugParseMarkdown(big(6)), newest), isTrue);
      final reparsed = debugParseMarkdown(big(0));
      expect(identical(reparsed, first), isFalse);
      expect(_textOf(reparsed), _textOf(first));
    });

    test('on the desktop 480 are kept, as before', () {
      AppPlatform.debugHeadless = false;
      final first = debugParseMarkdown('beta 0');
      for (var i = 1; i < 481; i++) {
        debugParseMarkdown('beta $i');
      }
      expect(debugParsedCount, 480);
      final reparsed = debugParseMarkdown('beta 0');
      expect(identical(reparsed, first), isFalse);
      expect(_textOf(reparsed), _textOf(first));
    });

    testWidgets('headless: a text parsed again after eviction still shows', (tester) async {
      AppPlatform.debugHeadless = true;
      Widget tree() => const MaterialApp(
        home: Scaffold(body: MarkdownView('cached **bold** words')),
      );

      await tester.pumpWidget(tree());
      expect(find.textContaining('cached', findRichText: true), findsOneWidget);

      for (var i = 0; i < 40; i++) {
        debugParseMarkdown('filler $i');
      }
      expect(debugParsedCount, 32);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(tree());
      expect(find.textContaining('cached', findRichText: true), findsOneWidget);
      expect(find.textContaining('bold', findRichText: true), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

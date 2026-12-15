import 'package:baocode/chat/derived_cache.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/ide/terminal/terminal_colors.dart';
import 'package:bao_editor/monaco/vs/platform/theme/common/theme.dart'
    show ColorScheme;
import 'package:flutter/material.dart' hide ColorScheme;
import 'package:flutter_test/flutter_test.dart';

ContentCacheKey _key(
  String content, {
  String namespace = 'test',
  String scope = '',
  String variant = '',
}) => ContentCacheKey(
  namespace: namespace,
  scope: scope,
  content: contentDigestOf(content),
  variant: variant,
);

void main() {
  group('ContentAddressedCache', () {
    test('is addressed by content, scope and variant', () {
      final cache = ContentAddressedCache<String>(
        namespace: 'test',
        maxEntries: 10,
        maxBytes: 100,
        sizeOf: (value) => value.length,
      );
      final key = _key('same text', scope: 'project-a', variant: 'v1');
      expect(cache.get(key), isNull);
      expect(cache.misses, 1);
      cache.put(key, 'value');
      expect(
        cache.get(_key('same text', scope: 'project-a', variant: 'v1')),
        'value',
      );
      expect(cache.hits, 1);
      // Same content, another project: never the other project's entry.
      expect(
        cache.get(_key('same text', scope: 'project-b', variant: 'v1')),
        isNull,
      );
      // Same content and scope, another theme/version: a miss.
      expect(
        cache.get(_key('same text', scope: 'project-a', variant: 'v2')),
        isNull,
      );
      // Another content: a miss.
      expect(
        cache.get(_key('other text', scope: 'project-a', variant: 'v1')),
        isNull,
      );
      expect(cache.length, 1);
    });

    test('content digest is equal for equal content, different otherwise', () {
      expect(contentDigestOf('hello') == contentDigestOf('hello'), isTrue);
      expect(contentDigestOf('hello') == contentDigestOf('hellO'), isFalse);
      expect(contentDigestOf('') == contentDigestOf('0'), isFalse);
      final hasher = ContentHasher()
        ..addString('ab')
        ..addInt(3);
      final other = ContentHasher()
        ..addString('ab')
        ..addInt(3);
      expect(hasher.digest == other.digest, isTrue);
    });

    test('bounds entries and bytes, evicting least recently used', () {
      final cache = ContentAddressedCache<String>(
        namespace: 'test',
        maxEntries: 3,
        maxBytes: 100,
        sizeOf: (value) => value.length,
      );
      cache.put(_key('a'), 'aa');
      cache.put(_key('b'), 'bb');
      cache.put(_key('c'), 'cc');
      // Touch a: b is now the oldest for eviction.
      expect(cache.get(_key('a')), 'aa');
      cache.put(_key('d'), 'dd');
      expect(cache.length, 3);
      expect(cache.get(_key('b')), isNull);
      expect(cache.get(_key('a')), 'aa');
      expect(cache.get(_key('c')), 'cc');
      expect(cache.get(_key('d')), 'dd');

      // Byte limit: four 10-byte values with maxBytes 35 keep three.
      cache.maxBytes = 35;
      cache.clear();
      for (var i = 0; i < 4; i++) {
        cache.put(_key('k$i'), 'x' * 10);
      }
      expect(cache.length, 3);
      expect(cache.bytes, 30);
      expect(cache.get(_key('k0')), isNull);
      expect(cache.get(_key('k3')), 'x' * 10);
      expect(cache.evictions, greaterThan(0));
    });

    test(
      'a value over the byte limit is not kept, and replaces an old one',
      () {
        final cache = ContentAddressedCache<String>(
          namespace: 'test',
          maxEntries: 10,
          maxBytes: 10,
          sizeOf: (value) => value.length,
        );
        cache.put(_key('a'), 'old');
        expect(cache.length, 1);
        cache.put(_key('a'), 'x' * 11);
        expect(cache.length, 0);
        expect(cache.bytes, 0);
        cache.put(_key('big'), 'x' * 11);
        expect(cache.length, 0);
        expect(cache.get(_key('big')), isNull);
      },
    );

    test('invalidates one scope without touching another', () {
      final cache = ContentAddressedCache<String>(
        namespace: 'test',
        maxEntries: 10,
        maxBytes: 100,
        sizeOf: (value) => value.length,
      );
      cache.put(_key('a', scope: 'one'), '1');
      cache.put(_key('b', scope: 'one'), '2');
      cache.put(_key('a', scope: 'two'), '3');
      expect(cache.invalidateScope('one'), 2);
      expect(cache.length, 1);
      expect(cache.get(_key('a', scope: 'one')), isNull);
      expect(cache.get(_key('a', scope: 'two')), '3');
    });
  });

  group('terminalOutput cache', () {
    setUp(() {
      debugClearTerminalOutputCache();
      debugSetTerminalOutputCacheLimits();
    });

    tearDown(() {
      debugClearTerminalOutputCache();
      debugSetTerminalOutputCacheLimits();
      terminalColorTheme.value = TerminalColorTheme.dark2026;
    });

    test(
      'hits by content in one scope, misses in another or on other content',
      () {
        const output = '\x1b[31merror\x1b[0m: one\n';
        final first = terminalOutput(output, scope: 'project-a');
        expect(debugTerminalOutputCacheMisses, 1);
        expect(debugTerminalOutputCacheHits, 0);
        final again = terminalOutput(
          // A different string object with the same content.
          '\x1b[31merror\x1b[0m: one\n',
          scope: 'project-a',
        );
        expect(identical(again, first), isTrue);
        expect(debugTerminalOutputCacheHits, 1);

        final otherProject = terminalOutput(output, scope: 'project-b');
        expect(identical(otherProject, first), isFalse);
        expect(debugTerminalOutputCacheMisses, 2);
        expect(debugTerminalOutputCacheHits, 1);

        final otherContent = terminalOutput(
          '\x1b[31merror\x1b[0m: two\n',
          scope: 'project-a',
        );
        expect(identical(otherContent, first), isFalse);
        expect(debugTerminalOutputCacheMisses, 3);
        expect(debugTerminalOutputCacheEntries, 3);
      },
    );

    test('theme change invalidates the cached rendering', () {
      const output = '\x1b[31mred\x1b[0m';
      final dark = terminalOutput(output, scope: 'p');
      expect(terminalOutput(output, scope: 'p'), same(dark));
      expect(debugTerminalOutputCacheHits, 1);

      terminalColorTheme.value = TerminalColorTheme.resolve(
        (_) => const Color(0xFF123456),
        type: ColorScheme.light,
      );
      final light = terminalOutput(output, scope: 'p');
      expect(identical(light, dark), isFalse);
      expect(debugTerminalOutputCacheMisses, 2);
      // The old theme's entry was dropped.
      expect(debugTerminalOutputCacheEntries, 1);
      expect(terminalOutput(output, scope: 'p'), same(light));
      expect(debugTerminalOutputCacheHits, 2);
    });

    test('bounds entries and bytes and drops the least recently used', () {
      debugSetTerminalOutputCacheLimits(maxEntries: 2, maxBytes: 1 << 20);
      final a = terminalOutput('\x1b[31maaa\x1b[0m');
      terminalOutput('\x1b[31mbbb\x1b[0m');
      // Touch a, so the baa entry is older than a and b.
      expect(terminalOutput('\x1b[31maaa\x1b[0m'), same(a));
      terminalOutput('\x1b[31mccc\x1b[0m');
      expect(debugTerminalOutputCacheEntries, 2);
      expect(
        identical(terminalOutput('\x1b[31maaa\x1b[0m'), a),
        isTrue,
        reason: 'a was recently used and stayed',
      );
      expect(debugTerminalOutputCacheEntries, 2);

      debugSetTerminalOutputCacheLimits(maxEntries: 10, maxBytes: 1200);
      debugClearTerminalOutputCache();
      final long = '\x1b[31m${'x' * 100}\x1b[0m';
      for (var i = 0; i < 3; i++) {
        terminalOutput('$long$i');
      }
      expect(debugTerminalOutputCacheEntries, 2);
      expect(debugTerminalOutputCacheBytes, lessThanOrEqualTo(1200));

      debugSetTerminalOutputCacheLimits(maxEntries: 10, maxBytes: 100);
      debugClearTerminalOutputCache();
      terminalOutput('\x1b[31m${'y' * 100}\x1b[0m');
      expect(debugTerminalOutputCacheEntries, 0);
      expect(terminalOutput('\x1b[31m${'y' * 100}\x1b[0m').text, 'y' * 100);
      expect(debugTerminalOutputCacheMisses, 2);
    });

    test('long output is paged and the tail leaf keeps the hidden text', () {
      final output = [for (var i = 0; i < 600; i++) 'line $i'].join('\n');
      final shown = terminalOutput(output);
      expect(shown.lineCount, 600);
      expect(shown.isLong, isTrue);
      final pages = shown.pages();
      expect(pages.length, 3);
      expect(pages.map((page) => page.text).join('\n'), shown.text);
      expect(pages.first.text.split('\n').length, 200);
    });

    testWidgets('only the pages asked for are built; Show more expands them', (
      tester,
    ) async {
      final output = [for (var i = 0; i < 600; i++) '\x1b[32mline $i\x1b[0m']
          .join('\n');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 900,
                child: CommandStepForTest(output: output),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('line 0', findRichText: true), findsOneWidget);
      expect(find.textContaining('line 250', findRichText: true), findsNothing);
      final rich = tester
          .widgetList<RichText>(find.byType(RichText))
          .where((widget) => widget.text.toPlainText().contains('line 0'))
          .first;
      expect(rich.text.toPlainText(), contains('line 199'));
      // The first line's ANSI green is still a span style.
      expect(
        rich.text.visitChildren((span) {
          if (span is TextSpan && span.style?.color != null) return false;
          return true;
        }),
        isFalse,
      );

      await tester.ensureVisible(find.byType(TextButton));
      await tester.pump();
      await tester.tap(find.byType(TextButton));
      await tester.pump();
      expect(
        find.textContaining('line 250', findRichText: true),
        findsOneWidget,
      );
      expect(find.textContaining('line 450', findRichText: true), findsNothing);
      await tester.ensureVisible(find.byType(TextButton));
      await tester.pump();
      await tester.tap(find.byType(TextButton));
      await tester.pump();
      expect(
        find.textContaining('line 599', findRichText: true),
        findsOneWidget,
      );
      expect(find.byType(TextButton), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'a running long output starts at its end and pages earlier in',
      (tester) async {
        final output = [for (var i = 0; i < 600; i++) 'line $i'].join('\n');
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: SizedBox(
                  width: 900,
                  child: TerminalOutputView(
                    terminalOutput(output, scope: 'test'),
                    style: const TextStyle(fontSize: 12),
                    followEnd: true,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        // The last page first: the end a running command's output follows.
        expect(find.textContaining('line 599'), findsOneWidget);
        expect(find.textContaining('line 450'), findsOneWidget);
        expect(find.textContaining('line 250'), findsNothing);

        await tester.tap(find.byType(TextButton));
        await tester.pump();
        expect(find.textContaining('line 250'), findsOneWidget);
        expect(find.textContaining('line 0'), findsNothing);

        await tester.tap(find.byType(TextButton));
        await tester.pump();
        expect(find.textContaining('line 0'), findsOneWidget);
        expect(find.byType(TextButton), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

/// A [CommandStep] for a long output without the command header's other
/// dependencies.
class CommandStepForTest extends StatelessWidget {
  const CommandStepForTest({super.key, required this.output});

  final String output;

  @override
  Widget build(BuildContext context) => TerminalOutputView(
    terminalOutput(output, scope: 'test'),
    style: const TextStyle(fontSize: 12),
  );
}

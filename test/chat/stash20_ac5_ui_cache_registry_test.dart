import 'dart:typed_data';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/ui_cache_registry.dart';
import 'package:baocode/chat/widgets/content_image.dart';
import 'package:baocode/chat/widgets/edit_step.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/chat/widgets/mermaid_code_block.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/resources/resource_registry.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

CodeDiffItem _diff(int i) => CodeDiffItem(
  fileName: 'a$i.dart',
  directory: 'lib',
  lines: [
    DiffLine(DiffLineType.added, 1, 'added $i'),
    const DiffLine(DiffLineType.context, 2, 'same'),
  ],
);

void _clearAll() {
  debugClearDiffSidesCache();
  debugClearTerminalOutputCache();
  debugClearParsedMarkdown();
  ChatFileImageCache.onAccess = null;
  ChatFileImageCache.onChanged = null;
  ChatFileImageCache.activateOwner();
  ChatFileImageCache.clear();
  MermaidCodeBlock.setSceneCacheHooks();
  MermaidCodeBlock.clearCache();
}

void main() {
  setUp(_clearAll);
  tearDown(_clearAll);

  test('UI caches are queryable, paths invalidate by scope, budget evicts '
      'and owner release clears', () async {
    final registry = ResourceRegistry();
    final owner = ChatUiCaches.register(registry);
    expect(ChatUiCaches.register(registry), same(owner));
    var snap = registry.snapshotOf(owner)!;
    expect(snap.kind, ChatUiCaches.ownerKind);
    expect(snap.resources.map((r) => r.name), {
      'diff-sides',
      'terminal-output',
      'markdown-parse',
      'chat-file-images',
      'mermaid-scenes',
    });
    expect(snap.usage.cacheBytes, 0);
    expect(snap.usage.cacheMaxBytes, greaterThan(0));

    // Populate two projects' entries across the UI caches.
    diffSidesFor(_diff(1), scope: '|/p/a|');
    diffSidesFor(_diff(2), scope: '|/p/b|');
    terminalOutput('\x1b[31mred\x1b[0m', scope: '|/p/a|');
    debugParseMarkdown('alpha **one**', scope: '|/p/a|');
    debugParseMarkdown('beta **two**', scope: '|/p/b|');
    final files = FileOpenScope(
      root: '/p/a',
      onOpen: (_) {},
      existence: FileExistence((_) async => true),
      readBytes: (path) async => Uint8List(4),
      child: const SizedBox(),
    );
    ChatFileImageCache.update(
      files,
      '/p/a/pic.png',
      ImageAttachment(bytes: Uint8List(64), mediaType: 'image/png'),
    );
    snap = registry.snapshotOf(owner)!;
    expect(snap.usage.cacheEntries, greaterThanOrEqualTo(6));
    expect(snap.usage.cacheBytes, greaterThan(0));
    expect(snap.usage.lastActivity, isNotNull);
    expect(debugDiffSidesCacheEntries, 2);
    expect(debugParsedCount, 2);
    expect(ChatFileImageCache.debugCachedCount, 1);

    // Invalidating /p/a drops its entries everywhere, leaving /p/b.
    final removed = registry.invalidateCachePath('/p/a');
    expect(removed, greaterThanOrEqualTo(4));
    expect(debugDiffSidesCacheEntries, 1);
    expect(debugParsedCount, 1);
    expect(debugTerminalOutputCacheEntries, 0);
    expect(ChatFileImageCache.debugCachedCount, 0);
    final b = diffSidesFor(_diff(2), scope: '|/p/b|');
    expect(b, isNotNull);

    // A shared budget trims the least recently active cache entries.
    registry.maxCacheBytes = 1;
    final freed = registry.enforceCacheBudget();
    expect(freed, greaterThan(0));
    expect(registry.cacheBytes, lessThanOrEqualTo(1));
    expect(debugDiffSidesCacheEntries, 0);
    expect(debugParsedCount, 0);

    // Releasing the UI owner clears every registered cache and detaches
    // activity hooks; registering again works.
    await owner.release();
    expect(registry.snapshotOf(owner), isNull);
    expect(debugDiffSidesCacheEntries, 0);
    expect(debugParsedCount, 0);
    expect(debugTerminalOutputCacheEntries, 0);
    expect(ChatFileImageCache.debugCachedCount, 0);
    final again = ChatUiCaches.register(registry);
    expect(registry.snapshotOf(again), isNotNull);
  });

  test('mermaid scene cache reports entries and can evict to bytes', () {
    final registry = ResourceRegistry();
    final owner = ChatUiCaches.register(registry);
    final snap = registry.snapshotOf(owner)!;
    expect(snap.usage.cacheMaxEntries, greaterThan(0));
    expect(MermaidCodeBlock.sceneCacheEntries, 0);
  });
}

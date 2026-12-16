import 'dart:async';
import 'dart:typed_data';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/derived_cache.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/chat/ui_cache_registry.dart';
import 'package:baocode/chat/widgets/content_image.dart';
import 'package:baocode/chat/widgets/mermaid_code_block.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/chat/widgets/edit_step.dart';
import 'package:baocode/chat/widgets/terminal_output.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/platform/memory_budget.dart';
import 'package:baocode/resources/resource_registry.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

FileOpenScope _scope({
  Future<Uint8List> Function(String path)? readBytes,
  Future<Object?> Function(String path)? fileStamp,
}) => FileOpenScope(
  root: '/p',
  onOpen: (_) {},
  existence: FileExistence((_) async => true),
  readBytes: readBytes ?? (_) async => Uint8List(0),
  fileStamp: fileStamp,
  child: const SizedBox(),
);

ImageAttachment _image(int bytes) =>
    ImageAttachment(bytes: Uint8List(bytes), mediaType: 'image/png');

ContentCacheKey _key(String text) => ContentCacheKey(
  namespace: 'budget-test',
  scope: 'p',
  content: contentDigestOf(text),
);

void main() {
  setUp(() {
    AppPlatform.debugHeadless = false;
    ChatFileImageCache.onAccess = null;
    ChatFileImageCache.onChanged = null;
    ChatFileImageCache.debugTotalBytesBudget = null;
    ChatFileImageCache.activateOwner();
    ChatFileImageCache.clear();
    debugClearDiffSidesCache();
    debugClearTerminalOutputCache();
    debugClearParsedMarkdown();
    MermaidCodeBlock.setSceneCacheHooks();
    MermaidCodeBlock.clearCache();
  });

  tearDown(() {
    ChatFileImageCache.onAccess = null;
    ChatFileImageCache.onChanged = null;
    ChatFileImageCache.debugTotalBytesBudget = null;
    ChatFileImageCache.activateOwner();
    ChatFileImageCache.clear();
    debugClearDiffSidesCache();
    debugClearTerminalOutputCache();
    debugClearParsedMarkdown();
    MermaidCodeBlock.setSceneCacheHooks();
    MermaidCodeBlock.clearCache();
    AppPlatform.debugHeadless = null;
  });

  test('High-1 sync: image update without manual enforce stays in shared '
      'budget', () async {
    final registry = ResourceRegistry(maxCacheBytes: 100);
    addTearDown(registry.releaseAll);
    final owner = ChatUiCaches.register(registry);
    final files = _scope();
    ChatFileImageCache.update(files, '/p/a.png', _image(80));
    expect(registry.cacheBytes, 80);
    ChatFileImageCache.update(files, '/p/b.png', _image(80));
    expect(ChatFileImageCache.cachedBytes, lessThanOrEqualTo(100));
    expect(ChatFileImageCache.cachedCount, 1);
    expect(registry.cacheBytes, lessThanOrEqualTo(100));
    expect(registry.snapshotOf(owner)!.usage.cacheBytes, lessThanOrEqualTo(100));
  });

  test('High-1 content-addressed cache write enforces shared budget '
      'immediately', () {
    final registry = ResourceRegistry(maxCacheBytes: 100);
    final owner = registry.owner(kind: 'session');
    final cache = ContentAddressedCache<String>(
      namespace: 'budget-test',
      maxEntries: 10,
      maxBytes: 1000,
      sizeOf: (value) => value.length,
    );
    final handle = owner.trackCache(
      name: 'test',
      readBytes: () => cache.bytes,
      readEntries: () => cache.length,
      readMaxBytes: () => cache.maxBytes,
      readMaxEntries: () => cache.maxEntries,
      clear: cache.clear,
      trimToBytes: cache.evictToBytes,
    );
    cache
      ..onAccess = handle.touch
      ..onMutated = handle.changed;
    cache.put(_key('a'), 'x' * 80);
    expect(registry.cacheBytes, 80);
    cache.put(_key('b'), 'y' * 80);
    expect(cache.bytes, lessThanOrEqualTo(100));
    expect(cache.length, 1);
    expect(registry.cacheBytes, lessThanOrEqualTo(100));
  });

  test('High-1 async: image reads completing over the shared budget are '
      'trimmed immediately', () async {
    final registry = ResourceRegistry(maxCacheBytes: 100);
    addTearDown(registry.releaseAll);
    final owner = ChatUiCaches.register(registry);
    final a = Completer<Uint8List>();
    final b = Completer<Uint8List>();
    final files = _scope(
      readBytes: (path) => path.endsWith('a.png') ? a.future : b.future,
    );
    final first = ChatFileImageCache.readOf(files, '/p/a.png');
    final second = ChatFileImageCache.readOf(files, '/p/b.png');
    a.complete(Uint8List(80));
    expect((await first.future)?.bytes.length, 80);
    b.complete(Uint8List(80));
    expect((await second.future)?.bytes.length, 80);
    expect(ChatFileImageCache.cachedBytes, lessThanOrEqualTo(100));
    expect(ChatFileImageCache.cachedCount, 1);
    expect(registry.cacheBytes, lessThanOrEqualTo(100));
    expect(registry.snapshotOf(owner)!.usage.cacheBytes, lessThanOrEqualTo(100));
  });

  test('High-1 registration: existing cache bytes are trimmed immediately '
      'when the UI owner registers', () async {
    final files = _scope();
    ChatFileImageCache.update(files, '/p/a.png', _image(80));
    ChatFileImageCache.update(files, '/p/b.png', _image(80));
    expect(ChatFileImageCache.cachedBytes, 160);
    final registry = ResourceRegistry(maxCacheBytes: 100);
    addTearDown(registry.releaseAll);
    ChatUiCaches.register(registry);
    expect(ChatFileImageCache.cachedBytes, lessThanOrEqualTo(100));
    expect(registry.cacheBytes, lessThanOrEqualTo(100));
  });

  test('High-1 desktop image cache has its own total byte budget', () {
    AppPlatform.debugHeadless = false;
    expect(ChatFileImageCache.totalBytesBudget, MemoryBudget.imageCacheBytes);
    ChatFileImageCache.debugTotalBytesBudget = 100;
    final files = _scope();
    ChatFileImageCache.update(files, '/p/a.png', _image(80));
    ChatFileImageCache.update(files, '/p/b.png', _image(80));
    expect(ChatFileImageCache.cachedBytes, lessThanOrEqualTo(100));
    expect(ChatFileImageCache.cachedCount, 1);
  });

  test('High-2 release race: in-flight fileStamp update is ignored after '
      'owner release', () async {
    final registry = ResourceRegistry(maxCacheBytes: 100);
    addTearDown(registry.releaseAll);
    final owner = ChatUiCaches.register(registry);
    final stamp = Completer<Object?>();
    final files = _scope(fileStamp: (_) => stamp.future);
    ChatFileImageCache.update(files, '/p/pic.png', _image(64));
    await owner.release();
    expect(ChatFileImageCache.cachedCount, 0);
    expect(registry.snapshotOf(owner), isNull);
    stamp.complete('stamp-1');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(ChatFileImageCache.cachedCount, 0);
    expect(ChatFileImageCache.cachedBytes, 0);
    expect(registry.usage.total, 0);
    expect(registry.owners, isEmpty);
  });

  test('High-2 release race: in-flight image read completes uncached after '
      'owner release', () async {
    final registry = ResourceRegistry(maxCacheBytes: 100);
    addTearDown(registry.releaseAll);
    final owner = ChatUiCaches.register(registry);
    final bytes = Completer<Uint8List>();
    final files = _scope(readBytes: (_) => bytes.future);
    final read = ChatFileImageCache.readOf(files, '/p/late.png');
    await owner.release();
    expect(ChatFileImageCache.cachedCount, 0);
    bytes.complete(Uint8List(64));
    expect((await read.future)?.bytes.length, 64);
    await Future<void>.delayed(Duration.zero);
    expect(ChatFileImageCache.cachedCount, 0);
    expect(ChatFileImageCache.cachedBytes, 0);
    expect(registry.usage.total, 0);
  });

  test('High-2 reactivation: new owner works and stale generation updates '
      'are still ignored', () async {
    final registry = ResourceRegistry(maxCacheBytes: 100);
    addTearDown(registry.releaseAll);
    final first = ChatUiCaches.register(registry);
    final staleStamp = Completer<Object?>();
    final staleFiles = _scope(fileStamp: (_) => staleStamp.future);
    ChatFileImageCache.update(staleFiles, '/p/old.png', _image(64));
    await first.release();

    final second = ChatUiCaches.register(registry);
    expect(second, isNot(same(first)));
    final freshFiles = _scope();
    ChatFileImageCache.update(freshFiles, '/p/new.png', _image(64));
    expect(ChatFileImageCache.cachedCount, 1);
    expect(registry.cacheBytes, 64);

    // Completing the update from the released generation must not refill
    // the reactivated cache.
    staleStamp.complete('stamp-stale');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(ChatFileImageCache.cachedCount, 1);
    expect(ChatFileImageCache.cachedBytes, 64);
    expect(registry.cacheBytes, 64);
  });
}

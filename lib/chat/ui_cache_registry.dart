import '../resources/resource_registry.dart';
import 'derived_cache.dart';
import 'widgets/content_image.dart';
import 'widgets/edit_step.dart';
import 'widgets/markdown_view.dart';
import 'widgets/mermaid_code_block.dart';
import 'widgets/terminal_output.dart';

/// Registers the chat's global content-addressed UI caches under one owner in
/// a [ResourceRegistry]: their bytes, entries and limits become queryable,
/// scope invalidation reaches all of them, shared budget eviction trims the
/// least recently used, and releasing the owner clears them. Registration is
/// idempotent per registry.
abstract final class ChatUiCaches {
  static const ownerId = 'chat-ui-caches';
  static const ownerKind = 'ui';

  static ResourceOwner register(ResourceRegistry registry) {
    final owner = registry.owner(
      id: ownerId,
      kind: ownerKind,
      label: 'Chat UI caches',
    );
    if (registry.holds(owner, ResourceKind.cache, 'diff-sides')) return owner;

    void trackContentCache<V extends Object>({
      required String name,
      required ContentAddressedCache<V> cache,
      required int Function() maxEntries,
      required int Function() maxBytes,
      required void Function() clear,
    }) {
      late ResourceHandle handle;
      handle = owner.trackCache(
        name: name,
        readBytes: () => cache.bytes,
        readEntries: () => cache.length,
        readMaxBytes: maxBytes,
        readMaxEntries: maxEntries,
        clear: () {
          cache
            ..onAccess = null
            ..onMutated = null;
          clear();
        },
        invalidateScope: cache.invalidateScope,
        invalidateScopeWhere: cache.invalidateScopeWhere,
        trimToBytes: cache.evictToBytes,
      );
      cache
        ..onAccess = handle.touch
        ..onMutated = handle.changed;
    }

    trackContentCache(
      name: 'diff-sides',
      cache: diffSidesCache,
      maxEntries: () => diffSidesCache.maxEntries,
      maxBytes: () => diffSidesCache.maxBytes,
      clear: () => diffSidesCache.clear(),
    );
    trackContentCache(
      name: 'terminal-output',
      cache: terminalOutputCache,
      maxEntries: () => terminalOutputCache.maxEntries,
      maxBytes: () => terminalOutputCache.maxBytes,
      clear: () => terminalOutputCache.clear(),
    );

    late ResourceHandle markdownHandle;
    markdownHandle = owner.trackCache(
      name: 'markdown-parse',
      readBytes: () => markdownParseCacheBytes,
      readEntries: () => markdownParseCacheEntries,
      readMaxBytes: () => markdownParseCacheMaxBytes,
      readMaxEntries: () => markdownParseCacheMaxEntries,
      clear: () {
        setMarkdownParseCacheOnAccess(null);
        setMarkdownParseCacheOnMutated(null);
        clearMarkdownParseCache();
      },
      invalidateScope: markdownParseCacheInvalidateScope,
      invalidateScopeWhere: markdownParseCacheInvalidateScopeWhere,
      trimToBytes: markdownParseCacheEvictToBytes,
    );
    setMarkdownParseCacheOnAccess(markdownHandle.touch);
    setMarkdownParseCacheOnMutated(markdownHandle.changed);

    ChatFileImageCache.activateOwner();
    late ResourceHandle imageHandle;
    imageHandle = owner.trackCache(
      name: 'chat-file-images',
      readBytes: () => ChatFileImageCache.cachedBytes,
      readEntries: () => ChatFileImageCache.cachedCount,
      readMaxBytes: () => ChatFileImageCache.totalBytesBudget,
      readMaxEntries: () => ChatFileImageCache.maxEntries,
      clear: () {
        ChatFileImageCache.onAccess = null;
        ChatFileImageCache.onChanged = null;
        ChatFileImageCache.releaseOwner();
      },
      invalidateScopeWhere: (test) => ChatFileImageCache.invalidatePathWhere(
        // A file's path belongs to the scope whose root contains it.
        (path) => test('|$path|'),
      ),
      trimToBytes: ChatFileImageCache.evictToBytes,
    );
    ChatFileImageCache.onAccess = imageHandle.touch;
    ChatFileImageCache.onChanged = imageHandle.changed;

    late ResourceHandle mermaidHandle;
    mermaidHandle = owner.trackCache(
      name: 'mermaid-scenes',
      readBytes: () => MermaidCodeBlock.sceneCacheBytes,
      readEntries: () => MermaidCodeBlock.sceneCacheEntries,
      readMaxEntries: () => MermaidCodeBlock.sceneCacheMaxEntries,
      clear: () {
        MermaidCodeBlock.setSceneCacheHooks();
        MermaidCodeBlock.clearSceneCache();
      },
      trimToBytes: MermaidCodeBlock.evictSceneCacheToBytes,
    );
    MermaidCodeBlock.setSceneCacheHooks(
      onAccess: mermaidHandle.touch,
      onMutated: mermaidHandle.changed,
    );
    return owner;
  }
}

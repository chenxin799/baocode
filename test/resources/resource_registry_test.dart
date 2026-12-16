import 'dart:async';

import 'package:baocode/chat/derived_cache.dart';
import 'package:baocode/resources/resource_registry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('tracks ownership, capacity, activity and releases for real', () async {
    var now = DateTime(2026, 12, 16, 12);
    final registry = ResourceRegistry(clock: () => now);
    final workspace = registry.owner(
      id: 'workspace:1',
      kind: 'workspace',
      worktree: '/p',
    );
    final session = registry.owner(
      id: 'session:1',
      kind: 'session',
      sessionId: 's1',
      worktree: '/p',
    );

    var cacheBytes = 20;
    var cleared = false;
    final cache = session.trackCache(
      name: 'projection',
      readBytes: () => cacheBytes,
      readEntries: () => 2,
      readMaxBytes: () => 100,
      readMaxEntries: () => 8,
      clear: () {
        cleared = true;
        cacheBytes = 0;
      },
      trimToBytes: (target) {
        final before = cacheBytes;
        if (cacheBytes > target) cacheBytes = target;
        return before - cacheBytes;
      },
    );
    final events = StreamController<void>.broadcast();
    final realSub = events.stream.listen((_) {});
    final subHandle = session.track(
      kind: ResourceKind.subscription,
      name: 'real-events',
      onDispose: () => realSub.cancel(),
    );
    final timer = session.timer('quiet');
    timer.schedule(const Duration(hours: 1), () {});
    var taskStopped = false;
    session.track(
      kind: ResourceKind.backgroundTask,
      name: 'task:1',
      onDispose: () => taskStopped = true,
    );
    var clientClosed = false;
    session.track(
      kind: ResourceKind.client,
      name: 'kernel',
      onDispose: () => clientClosed = true,
    );
    var processClosed = false;
    session.track(
      kind: ResourceKind.process,
      name: 'child',
      onDispose: () => processClosed = true,
    );
    session.track(
      kind: ResourceKind.derived,
      name: 'review',
      bytes: 50,
      entries: 1,
    );
    workspace.track(
      kind: ResourceKind.cache,
      name: 'workspace-cache',
      readBytes: () => 10,
      readEntries: () => 1,
    );

    final snap = registry.snapshotOf(session)!;
    expect(snap.kind, 'session');
    expect(snap.sessionId, 's1');
    expect(snap.worktree, '/p');
    expect(snap.usage.cacheBytes, 20);
    expect(snap.usage.cacheMaxBytes, 100);
    expect(snap.usage.cacheEntries, 2);
    expect(snap.usage.cacheMaxEntries, 8);
    expect(snap.usage.subscriptions, 1);
    expect(snap.usage.timers, 1);
    expect(snap.usage.backgroundTasks, 1);
    expect(snap.usage.clients, 1);
    expect(snap.usage.processes, 1);
    expect(snap.usage.derived, 1);
    expect(snap.usage.derivedBytes, 50);
    expect(snap.usage.total, 7);
    expect(registry.ownersFor(sessionId: 's1').single, same(session));
    expect(registry.ownersFor(worktree: '/p'), hasLength(2));

    now = now.add(const Duration(minutes: 1));
    cache.touch();
    expect(session.lastActivity, now);
    expect(registry.snapshotOf(session)!.usage.lastActivity, now);

    // Other owners do not appear in the session's usage.
    expect(registry.ownerById('workspace:1')!.usage.cacheBytes, 10);
    expect(registry.usage.cacheBytes, 30);

    await session.release();
    expect(cleared, isTrue);
    expect(cacheBytes, 0);
    expect(taskStopped, isTrue);
    expect(clientClosed, isTrue);
    expect(processClosed, isTrue);
    expect(timer.isActive, isFalse);
    expect(subHandle.isClosed, isTrue);
    expect(cache.isClosed, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(events.hasListener, isFalse);
    expect(registry.snapshotOf(session), isNull);
    expect(registry.ownersFor(sessionId: 's1'), isEmpty);
    // Releasing again is harmless.
    await session.release();
    await events.close();
  });

  test('ResourceTimer schedules one shot, replaces and releases on cancel',
      () async {
    var now = DateTime(2026);
    final registry = ResourceRegistry(clock: () => now);
    final owner = registry.owner(kind: 'session');
    final timer = owner.timer('one-shot');
    var fires = 0;
    timer.schedule(const Duration(milliseconds: 20), () => fires++);
    expect(timer.isActive, isTrue);
    expect(owner.usage.timers, 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(fires, 1);
    expect(timer.isActive, isFalse);
    expect(owner.usage.timers, 0);

    timer.schedule(const Duration(milliseconds: 20), () => fires++);
    timer
      ..cancel()
      ..cancel();
    expect(timer.isActive, isFalse);
    expect(owner.usage.timers, 0);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(fires, 1, reason: 'cancelled timer must not fire');

    timer.schedule(const Duration(hours: 1), () => fires++);
    expect(owner.usage.timers, 1);
    await owner.release();
    expect(timer.isActive, isFalse);
    expect(owner.usage.timers, 0);
  });

  test('shared cache budget evicts least recently active cache first', () {
    var now = DateTime(2026);
    final registry = ResourceRegistry(
      clock: () => now,
      maxCacheBytes: 50,
    );
    final a = registry.owner(kind: 'session', sessionId: 'a');
    final b = registry.owner(kind: 'session', sessionId: 'b');
    final cacheA = ContentAddressedCache<String>(
      namespace: 'a',
      maxEntries: 10,
      maxBytes: 100,
      sizeOf: (value) => value.length,
    );
    final cacheB = ContentAddressedCache<String>(
      namespace: 'b',
      maxEntries: 10,
      maxBytes: 100,
      sizeOf: (value) => value.length,
    );
    ContentCacheKey key(String text, String scope) => ContentCacheKey(
      namespace: 'a',
      scope: scope,
      content: contentDigestOf(text),
    );
    a.trackCache(
      name: 'a',
      readBytes: () => cacheA.bytes,
      readEntries: () => cacheA.length,
      readMaxBytes: () => cacheA.maxBytes,
      readMaxEntries: () => cacheA.maxEntries,
      clear: cacheA.clear,
      invalidateScope: cacheA.invalidateScope,
      invalidateScopeWhere: cacheA.invalidateScopeWhere,
      trimToBytes: cacheA.evictToBytes,
    );
    b.trackCache(
      name: 'b',
      readBytes: () => cacheB.bytes,
      readEntries: () => cacheB.length,
      readMaxBytes: () => cacheB.maxBytes,
      readMaxEntries: () => cacheB.maxEntries,
      clear: cacheB.clear,
      invalidateScope: cacheB.invalidateScope,
      invalidateScopeWhere: cacheB.invalidateScopeWhere,
      trimToBytes: cacheB.evictToBytes,
    );
    cacheA.put(key('a1', '|/p/a|'), 'x' * 30);
    now = now.add(const Duration(seconds: 1));
    cacheB.put(key('b1', '|/p/b|'), 'y' * 30);
    expect(registry.cacheBytes, 60);

    final freed = registry.enforceCacheBudget();
    expect(freed, greaterThanOrEqualTo(10));
    expect(registry.cacheBytes, lessThanOrEqualTo(50));
    expect(cacheA.bytes, 0, reason: 'older cache is trimmed first');
    expect(cacheB.bytes, 30, reason: 'newer cache stays');

    // Scope invalidation is exact and leaves other projects alone.
    cacheB.put(key('b2', '|/p/b|'), 'z' * 10);
    cacheA.put(key('a2', '|/p/a|'), 'w' * 10);
    expect(registry.invalidateCacheScope('|/p/a|'), 1);
    expect(cacheA.length, 0);
    expect(cacheB.length, 2);
    expect(registry.invalidateCachePath('/p/b'), 2);
    expect(cacheB.length, 0);
  });
}

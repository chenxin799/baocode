import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// A content digest: the content's UTF-16 length and its SHA-256 digest.
/// A cryptographic digest keeps accidental or adversarial collisions from
/// returning another content's cached value; the source text itself is not
/// kept in a cache key.
@immutable
class ContentDigest {
  const ContentDigest(this.length, this.hex);

  final int length;
  final String hex;

  @override
  bool operator ==(Object other) =>
      other is ContentDigest && other.length == length && other.hex == hex;

  @override
  int get hashCode => Object.hash(length, hex);

  @override
  String toString() => '$length:$hex';
}

class _DigestSink implements Sink<Digest> {
  Digest? _value;

  Digest get value => _value!;

  @override
  void add(Digest value) {
    _value = value;
  }

  @override
  void close() {}
}

/// Builds a [ContentDigest] over several values as a streaming SHA-256
/// without joining them into one string first.
class ContentHasher {
  ContentHasher();

  final _DigestSink _out = _DigestSink();
  late final ByteConversionSink _input = sha256.startChunkedConversion(_out);
  int _length = 0;
  ContentDigest? _digest;

  void addInt(int value) {
    if (_digest != null) throw StateError('ContentHasher already finished');
    // Four bytes, little endian, so values of any Dart int width hash alike.
    _input.add([
      value & 0xFF,
      (value >> 8) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 24) & 0xFF,
    ]);
    _length += 4;
  }

  void addString(String value) {
    if (_digest != null) throw StateError('ContentHasher already finished');
    _input.add(utf8.encode(value));
    _length += value.length;
  }

  ContentDigest get digest {
    final cached = _digest;
    if (cached != null) return cached;
    _input.close();
    final result = ContentDigest(_length, _out.value.toString());
    _digest = result;
    return result;
  }
}

/// The digest of [text]'s content.
ContentDigest contentDigestOf(String text) {
  final hasher = ContentHasher()..addString(text);
  return hasher.digest;
}

/// Remembers the digest of the last string object hashed: a widget rebuilt
/// around the same data does not scan its content again. It keeps at most
/// that one string, which the caller was holding when it asked.
class ContentDigestMemo {
  String? _text;
  ContentDigest? _digest;

  ContentDigest of(String text) {
    if (identical(text, _text)) return _digest!;
    final digest = contentDigestOf(text);
    _text = text;
    _digest = digest;
    return digest;
  }

  void clear() {
    _text = null;
    _digest = null;
  }
}

/// A cache key addressed by what was derived from: the derivation's
/// namespace, the workspace/project scope, the content's digest and any
/// variant that changes the result (theme, parser or layout version, path).
@immutable
class ContentCacheKey {
  const ContentCacheKey({
    required this.namespace,
    required this.scope,
    required this.content,
    this.variant = '',
  });

  final String namespace;
  final String scope;
  final ContentDigest content;
  final String variant;

  @override
  bool operator ==(Object other) =>
      other is ContentCacheKey &&
      other.namespace == namespace &&
      other.scope == scope &&
      other.content == content &&
      other.variant == variant;

  @override
  int get hashCode => Object.hash(namespace, scope, content, variant);

  @override
  String toString() =>
      'ContentCacheKey($namespace, scope: $scope, $content, $variant)';
}

/// A bounded, content-addressed cache with least-recently-used eviction.
///
/// Both the entry count and the accounted bytes are limited; a value that
/// alone is larger than [maxBytes] is not kept. Entries are isolated by the
/// scope in their key, and [invalidateScope] drops one scope's entries
/// without touching another's.
class ContentAddressedCache<V extends Object> {
  ContentAddressedCache({
    required this.namespace,
    required int maxEntries,
    required int maxBytes,
    required this.sizeOf,
  }) : maxEntries = maxEntries < 0 ? 0 : maxEntries,
       maxBytes = maxBytes < 0 ? 0 : maxBytes;

  final String namespace;
  final int Function(V value) sizeOf;

  /// The most entries kept; lowering it evicts the least recently used.
  int maxEntries;

  /// The most accounted bytes kept; lowering it evicts the least recently
  /// used.
  int maxBytes;

  final LinkedHashMap<ContentCacheKey, _CacheEntry<V>> _entries =
      LinkedHashMap();

  int _bytes = 0;
  int _hits = 0;
  int _misses = 0;
  int _evictions = 0;

  int get length => _entries.length;
  int get bytes => _bytes;
  int get hits => _hits;
  int get misses => _misses;
  int get evictions => _evictions;

  /// Called whenever this cache is looked up, so a resource registry can
  /// keep its last activity current.
  void Function()? onAccess;

  /// Called after this cache is mutated (a write or invalidation), so a
  /// resource registry can immediately enforce its shared budget.
  void Function()? onMutated;

  /// The value kept for [key], touched as most recently used; null when
  /// absent.
  V? get(ContentCacheKey key) {
    onAccess?.call();
    final entry = _entries.remove(key);
    if (entry == null) {
      _misses++;
      return null;
    }
    _entries[key] = entry;
    _hits++;
    return entry.value;
  }

  /// Whether [key] is kept, without changing its recency.
  bool contains(ContentCacheKey key) => _entries.containsKey(key);

  /// Keeps [value] for [key]. A value larger than [maxBytes] is not kept;
  /// an existing entry for [key] is replaced either way.
  void put(ContentCacheKey key, V value) {
    onAccess?.call();
    final previous = _entries.remove(key);
    if (previous != null) _bytes -= previous.bytes;
    final bytes = sizeOf(value);
    if (bytes > maxBytes || maxEntries == 0) {
      if (previous != null) _evictions++;
      onMutated?.call();
      return;
    }
    _entries[key] = _CacheEntry(value, bytes);
    _bytes += bytes;
    trim();
    onMutated?.call();
  }

  /// Sets both limits at once, trimming to them afterwards even when the
  /// byte limit grows while the entry limit shrinks.
  void configure({required int maxEntries, required int maxBytes}) {
    this.maxEntries = maxEntries < 0 ? 0 : maxEntries;
    this.maxBytes = maxBytes < 0 ? 0 : maxBytes;
    trim();
  }

  /// Evicts the least recently used entries until both limits hold.
  void trim() {
    while (_entries.isNotEmpty &&
        (_entries.length > maxEntries || _bytes > maxBytes)) {
      final oldest = _entries.keys.first;
      final removed = _entries.remove(oldest)!;
      _bytes -= removed.bytes;
      _evictions++;
    }
  }

  /// Drops every entry derived in [scope]; returns how many went.
  int invalidateScope(String scope) => invalidateScopeWhere((s) => s == scope);

  /// Drops every entry whose scope matches [test]; returns how many went.
  int invalidateScopeWhere(bool Function(String scope) test) {
    onAccess?.call();
    return invalidateWhere((key) => test(key.scope));
  }

  /// Drops the entries whose key matches [test]; returns how many went.
  int invalidateWhere(bool Function(ContentCacheKey key) test) {
    onAccess?.call();
    final keys = [
      for (final key in _entries.keys)
        if (test(key)) key,
    ];
    for (final key in keys) {
      final removed = _entries.remove(key)!;
      _bytes -= removed.bytes;
    }
    return keys.length;
  }

  /// Evicts least recently used entries until at most [targetBytes] are
  /// accounted; returns the bytes freed. Used when a shared budget trims
  /// this cache.
  int evictToBytes(int targetBytes) {
    final before = _bytes;
    var target = targetBytes < 0 ? 0 : targetBytes;
    while (_entries.isNotEmpty && _bytes > target) {
      final oldest = _entries.keys.first;
      final removed = _entries.remove(oldest)!;
      _bytes -= removed.bytes;
      _evictions++;
    }
    return before - _bytes;
  }

  void clear() {
    _entries.clear();
    _bytes = 0;
  }

  void resetStats() {
    _hits = 0;
    _misses = 0;
    _evictions = 0;
  }
}

class _CacheEntry<V> {
  const _CacheEntry(this.value, this.bytes);

  final V value;
  final int bytes;
}

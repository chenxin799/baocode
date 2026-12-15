import 'dart:collection';

import 'package:flutter/foundation.dart';

/// A content digest: the content's UTF-16 length and two independent 32-bit
/// lanes mixed from every code unit. Equal content gives the same digest;
/// the source text itself is not kept in a cache key.
@immutable
class ContentDigest {
  const ContentDigest(this.length, this.lane1, this.lane2);

  final int length;
  final int lane1;
  final int lane2;

  @override
  bool operator ==(Object other) =>
      other is ContentDigest &&
      other.length == length &&
      other.lane1 == lane1 &&
      other.lane2 == lane2;

  @override
  int get hashCode => Object.hash(length, lane1, lane2);

  @override
  String toString() =>
      '$length:${lane1.toRadixString(16).padLeft(8, '0')}'
      '${lane2.toRadixString(16).padLeft(8, '0')}';
}

/// Builds a [ContentDigest] over several values without joining them into
/// one string first.
class ContentHasher {
  ContentHasher();

  static const _mask = 0xFFFFFFFF;
  static const _offset1 = 0x811C9DC5;
  static const _offset2 = 0x9E3779B9;

  int _length = 0;
  int _lane1 = _offset1;
  int _lane2 = _offset2;

  void addInt(int value) {
    // Four bytes, little endian, so values of any Dart int width hash alike.
    final bytes = [
      value & 0xFF,
      (value >> 8) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 24) & 0xFF,
    ];
    for (final byte in bytes) {
      _lane1 = ((_lane1 ^ byte) * 0x01000193) & _mask;
      _lane2 = (((_lane2 + byte) & _mask) * 0x85EBCA6B) & _mask;
      _lane2 = (_lane2 ^ (_lane2 >> 13)) & _mask;
      _length += 1;
    }
  }

  void addString(String value) {
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      _lane1 = ((_lane1 ^ (unit & 0xFF)) * 0x01000193) & _mask;
      _lane1 = ((_lane1 ^ ((unit >> 8) & 0xFF)) * 0x01000193) & _mask;
      _lane2 = (((_lane2 + unit) & _mask) * 0x85EBCA6B) & _mask;
      _lane2 = (_lane2 ^ (_lane2 >> 15)) & _mask;
    }
    _length += value.length;
  }

  ContentDigest get digest => ContentDigest(_length, _lane1, _lane2);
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

  /// The value kept for [key], touched as most recently used; null when
  /// absent.
  V? get(ContentCacheKey key) {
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
    final previous = _entries.remove(key);
    if (previous != null) _bytes -= previous.bytes;
    final bytes = sizeOf(value);
    if (bytes > maxBytes || maxEntries == 0) {
      if (previous != null) _evictions++;
      return;
    }
    _entries[key] = _CacheEntry(value, bytes);
    _bytes += bytes;
    trim();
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
  int invalidateScope(String scope) {
    final keys = [
      for (final key in _entries.keys)
        if (key.scope == scope) key,
    ];
    return invalidateWhere(keys.contains);
  }

  /// Drops the entries whose key matches [test]; returns how many went.
  int invalidateWhere(bool Function(ContentCacheKey key) test) {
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

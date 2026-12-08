import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../platform/data_dir.dart';
import 'preference_store.dart';

/// `state/state.json` in the app's data folder
/// ([DataDirectory.stateFile]).
class FilePreferenceStore implements PreferenceStore {
  /// At [path] instead, e.g. under test.
  FilePreferenceStore([this.path, this.encodeAside = false]);

  final String? path;

  /// Made into JSON on another isolate (see [PreferenceStore.file]).
  final bool encodeAside;

  File get _file => File(path ?? DataDirectory.current.stateFile);

  File get _backupFile => File('${_file.path}.bak');

  /// Writes one after another: the last one written is the last one made.
  Future<void> _writing = Future.value();

  @override
  Future<Map<String, Object?>> read() async {
    final file = _file;
    try {
      if (!await file.exists()) return const {};
      final raw = await file.readAsString();
      // Nothing written yet: not corruption.
      if (raw.trim().isEmpty) return const {};
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return decoded.cast<String, Object?>();
      } on FormatException {
        // Not JSON (a JSON non-map falls through too): set aside below.
      }
      return await _recover(file);
    } on Object {
      return const {};
    }
  }

  /// [file] is there and not empty, but does not hold a map: set aside
  /// (as `<path>.corrupt.<timestamp>`, so the next write does not cover
  /// the evidence), and read the backup instead, where it parses.
  Future<Map<String, Object?>> _recover(File file) async {
    debugPrint('Preferences ${file.path} unreadable; setting aside.');
    var setAside = false;
    try {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      await file.rename('${file.path}.corrupt.$stamp');
      setAside = true;
    } on Object catch (error) {
      debugPrint('Preferences not set aside: $error');
    }
    try {
      final backup = _backupFile;
      if (await backup.exists()) {
        final raw = await backup.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          debugPrint('Preferences read from ${backup.path} instead.');
          if (setAside) {
            // Back where the file was, so the next run (and the next
            // write's backup) starts from it, not from nothing.
            try {
              await writeBytesAtomically(file, utf8.encode(raw));
            } on Object catch (error) {
              debugPrint('Preferences not restored: $error');
            }
          }
          return decoded.cast<String, Object?>();
        }
      }
    } on Object catch (error) {
      debugPrint('Preferences backup unreadable: $error');
    }
    return const {};
  }

  @override
  Future<void> write(Map<String, Object?> preferences) {
    final file = _file;
    // Detached now, as it is now: the encode isolate reads the copy.
    final bytes = encodeAside
        ? _encodeBytesAside(_snapshot(preferences) as Map<String, Object?>)
        : Future.value(_encodeBytes(preferences));
    // Its failure the write's, taken up below.
    unawaited(bytes.then((_) {}, onError: (_) {}));
    final result = _writing.then((_) async {
      await file.parent.create(recursive: true);
      // The last good file kept: a corrupt one never covers it.
      await _backUp(file);
      // Whole or not at all: a crash mid-write leaves the old file.
      await writeBytesAtomically(file, await bytes);
    });
    // The caller learns of a failure; the next write is tried still.
    _writing = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// [file] kept beside itself as `<path>.bak`, where what it holds
  /// parses as a map; never a failure: the write goes on unbacked then.
  Future<void> _backUp(File file) async {
    try {
      if (!await file.exists()) return;
      final raw = await file.readAsBytes();
      if (jsonDecode(utf8.decode(raw)) is! Map) return;
      await writeBytesAtomically(_backupFile, raw);
    } on Object catch (error) {
      debugPrint('Preferences not backed up: $error');
    }
  }

  /// [value] apart from the live maps and lists: the encode isolate
  /// reads the copy, while the app goes on changing the originals.
  static Object? _snapshot(Object? value) => switch (value) {
    final Map<String, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) key: _snapshot(value),
    },
    final Map<Object?, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) key: _snapshot(value),
    },
    final List<Object?> list => [for (final item in list) _snapshot(item)],
    _ => value,
  };

  /// Apart, for the closure sent to hold nothing else of [write]'s.
  static Future<Uint8List> _encodeBytesAside(
    Map<String, Object?> preferences,
  ) => Isolate.run(() => _encodeBytes(preferences));

  static Uint8List _encodeBytes(Map<String, Object?> preferences) =>
      utf8.encode(_encode(preferences));

  static String _encode(Map<String, Object?> preferences) =>
      const JsonEncoder.withIndent('  ').convert(preferences);
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart'
    show DataDirectory, writeBytesAtomically;

String? pastesDirectory() => DataDirectory.current.pastesDir;

String? savePaste(String text) {
  final bytes = utf8.encode(text);
  final hash = sha256.convert(bytes).toString();
  final file = File(
    p.join(DataDirectory.current.pastesDir, '${hash.substring(0, 20)}.txt'),
  );
  try {
    // Pasted again: the one kept. A file of another length under the
    // name is torn (a kill mid-write, before atomic writes): written
    // again, whole or not at all (see below).
    if (_needsWrite(file, bytes.length)) {
      file.parent.createSync(recursive: true);
      _writeBytesAtomicallySync(file, bytes);
    }
    return file.path;
  } on FileSystemException {
    return null;
  }
}

String? saveImage(Uint8List bytes, String extension) {
  final hash = sha256.convert(bytes).toString();
  final file = File(
    p.join(
      DataDirectory.current.pastesDir,
      'images',
      '${hash.substring(0, 20)}.$extension',
    ),
  );
  try {
    // Sent again: the one kept (see [savePaste]).
    if (_needsWrite(file, bytes.length)) {
      file.parent.createSync(recursive: true);
      _writeBytesAtomicallySync(file, bytes);
    }
    return file.path;
  } on FileSystemException {
    return null;
  }
}

/// [file] missing, or not [length] bytes: a torn write is short.
/// Same-length, other-content near never happens; the reads check.
bool _needsWrite(File file, int length) {
  try {
    return !file.existsSync() || file.lengthSync() != length;
  } on FileSystemException {
    return true;
  }
}

/// Like [writeBytesAtomically], at once: aside, then renamed over, so a
/// kill between leaves nothing under [file]'s name, and the next write
/// tries again. Where the rename cannot replace the file (Windows,
/// while another program has it open) it is written in place.
void _writeBytesAtomicallySync(File file, List<int> bytes) {
  final aside = File('${file.path}.$pid.tmp');
  try {
    aside.writeAsBytesSync(bytes, flush: true);
    try {
      aside.renameSync(file.path);
    } on FileSystemException {
      file.writeAsBytesSync(bytes, flush: true);
    }
  } finally {
    try {
      if (aside.existsSync()) aside.deleteSync();
    } on FileSystemException {
      // Gone already, or a later sweep finds it.
    }
  }
}

Future<String?> readPaste(String path) async {
  for (final candidate in _candidates(path)) {
    final file = File(candidate);
    try {
      final bytes = await file.readAsBytes();
      if (_torn(file, bytes)) {
        // Half a file under the name: not read, and not kept.
        await _discard(file);
        continue;
      }
      return utf8.decode(bytes);
    } on Object {
      // Not there, or not text.
    }
  }
  return null;
}

String? readPasteNow(String path) {
  for (final candidate in _candidates(path)) {
    final file = File(candidate);
    try {
      final bytes = file.readAsBytesSync();
      if (_torn(file, bytes)) {
        _discardSync(file);
        continue;
      }
      return utf8.decode(bytes);
    } on Object {
      // Not there, or not text.
    }
  }
  return null;
}

Uint8List? readImageNow(String path) {
  for (final candidate in _imageCandidates(path)) {
    final file = File(candidate);
    try {
      final bytes = file.readAsBytesSync();
      if (_torn(file, bytes)) {
        _discardSync(file);
        continue;
      }
      return bytes;
    } on Object {
      // Not there.
    }
  }
  return null;
}

/// What [file]'s name says: the first 20 characters of its sha256 (see
/// [savePaste]). What another name holds is not ours to judge.
final _pasteName = RegExp(r'^[0-9a-f]{20}\.(txt|jpg|png|gif|webp)$');

/// [file] named for what it holds but holding something else: a write
/// torn by a kill, before atomic writes (see [_writeBytesAtomicallySync]).
bool _torn(File file, List<int> bytes) {
  final base = p.basename(file.path);
  if (!_pasteName.hasMatch(base)) return false;
  return !sha256.convert(bytes).toString().startsWith(
    base.substring(0, base.indexOf('.')),
  );
}

Future<void> _discard(File file) async {
  try {
    await file.delete();
  } on Object {
    // Kept: the next read tries again.
  }
}

void _discardSync(File file) {
  try {
    file.deleteSync();
  } on Object {
    // Kept: the next read tries again.
  }
}

Set<String> _candidates(String path) => {
  path,
  p.join(DataDirectory.current.pastesDir, p.basename(path)),
};

Set<String> _imageCandidates(String path) => {
  path,
  p.join(DataDirectory.current.pastesDir, 'images', p.basename(path)),
};

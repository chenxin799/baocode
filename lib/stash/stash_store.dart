import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/app_platform.dart';
import 'stash_disk.dart';
import 'stash_note.dart';
import 'stash_settings.dart';

/// A [StashDisk] that can serve a stash file's head alone: its front
/// matter (all of it: titles, status, times, links) and the first
/// [bodyBytes] of its text, so [StashStore] in its lazy mode (headless,
/// where no stash panel is shown) need not read every text whole at
/// startup only to let it sit in memory unread. A disk without it reads
/// whole and the store keeps the head of what it read.
abstract interface class StashHeadDisk {
  /// [id]'s file's head; null when there is none.
  Future<String?> readHead(int id, {int bodyBytes = 4096});
}

/// Files up to this size are copied into a stash's folder; a bigger one is
/// only linked to, unless the user asks for it to be copied.
const stashCopyLimit = 200 * 1024 * 1024;

/// The stashes, as their files are: read once, written as they change,
/// read again when another app writes one (see docs/stash.md).
///
/// Headless ([AppPlatform.isHeadless], or [lazyBodies] given) a stash's
/// text is not read whole at startup: only its head (front matter and
/// the first [_headBodyChars] of its text, which carries its first line
/// and a leading issue card) is decoded and kept, and its text is read
/// on demand ([ensureBody], [searchAsync], and the store's own writes:
/// [update], [save], [merge], [delete]). The synchronous readers
/// ([searchText] and what reads `note.body` directly) then see a head,
/// not the text: on the desktop, which shows the panel, texts are read
/// whole as before and none of this applies.
class StashStore extends ChangeNotifier {
  StashStore(this.disk, {DateTime Function()? clock, bool? lazyBodies})
    : _clock = clock ?? DateTime.now,
      _lazyOverride = lazyBodies;

  /// The app's, once main() has made it.
  static StashStore? current;

  final StashDisk disk;
  final DateTime Function() _clock;
  final bool? _lazyOverride;

  /// Whether texts are read whole at load (the desktop) or kept as heads
  /// until read on demand (headless; see the class doc).
  bool get _lazy => _lazyOverride ?? AppPlatform.isHeadless;

  /// How much of a text its head keeps: its first lines (a title is the
  /// first of them, an imported issue's card the first line), for the
  /// list's call of a stash; the rest is read when it is opened.
  static const _headBodyChars = 4096;

  final Map<int, StashNote> _notes = {};

  /// Where merged stashes' numbers lead (see [merge]).
  final Map<int, int> _redirects = {};

  /// The issues not to be stashes again: those whose stash was deleted, or
  /// unlinked from it (in `.stash.json`, as the user's answer).
  Set<String> get ignoredIssues => Set.unmodifiable(_ignored);
  final Set<String> _ignored = {};

  /// Keeps [url]'s issue from being a stash again (see [ignoredIssues]).
  Future<void> ignoreIssue(String url) async {
    if (!_ignored.add(url)) return;
    await disk.locked(() async {
      final meta = await disk.readMeta();
      meta['ignoredIssues'] = {
        ...?(meta['ignoredIssues'] as List?)?.whereType<String>(),
        url,
      }.toList();
      await disk.writeMeta(meta);
    });
  }

  /// [url]'s issue may be a stash again (imported by the user).
  Future<void> unignoreIssue(String url) async {
    if (!_ignored.remove(url)) return;
    await disk.locked(() async {
      final meta = await disk.readMeta();
      meta['ignoredIssues'] = [
        ...?(meta['ignoredIssues'] as List?)?.whereType<String>(),
      ]..remove(url);
      await disk.writeMeta(meta);
    });
  }

  bool _loaded = false;
  bool get loaded => _loaded;
  Future<void>? _loading;
  StreamSubscription<void>? _watching;

  /// All of them, newest first.
  List<StashNote> get notes => _sorted ??= List.unmodifiable(
    _notes.values.toList()..sort((a, b) => b.created.compareTo(a.created)),
  );

  /// [notes], kept until they change: the sidebar asks for them for each
  /// of its rows, each build.
  List<StashNote>? _sorted;

  @override
  void notifyListeners() {
    _sorted = null;
    super.notifyListeners();
  }

  /// [id]'s stash, following a merged one's number to the one it went
  /// into; null when there is none.
  StashNote? byId(int id) {
    var at = id;
    for (var hops = 0; hops < 16; hops++) {
      if (_notes[at] case final note?) return note;
      final next = _redirects[at];
      if (next == null) return null;
      at = next;
    }
    return null;
  }

  /// The order they were dragged in (see [reorder]): their numbers, the
  /// first at the top.
  List<int> get order => List.unmodifiable(_order);
  List<int> _order = const [];

  /// Keeps [ids] as the order they were dragged in, for every window and
  /// app (in `.stash.json`).
  Future<void> reorder(List<int> ids) async {
    _order = [...ids];
    notifyListeners();
    await disk.locked(() async {
      final meta = await disk.readMeta();
      meta['order'] = [..._order.where(_notes.containsKey)];
      await disk.writeMeta(meta);
    });
  }

  /// [notes] in [sort]'s order; those pinned first, but in the order
  /// dragged. Of those never dragged, the newest first, at the top.
  List<StashNote> sorted(Iterable<StashNote> notes, StashSort sort) {
    final list = [...notes];
    final rank = {for (final (i, id) in _order.indexed) id: i};
    int compare(StashNote a, StashNote b) => switch (sort) {
      StashSort.updated => b.updated.compareTo(a.updated),
      StashSort.created => b.created.compareTo(a.created),
      StashSort.number => b.id.compareTo(a.id),
      StashSort.manual => switch ((rank[a.id], rank[b.id])) {
        (final x?, final y?) => x.compareTo(y),
        (null, _?) => -1,
        (_?, null) => 1,
        _ => b.created.compareTo(a.created),
      },
    };
    list.sort((a, b) {
      if (sort != StashSort.manual && a.pinned != b.pinned) {
        return a.pinned ? -1 : 1;
      }
      final by = compare(a, b);
      return by != 0 ? by : b.id.compareTo(a.id);
    });
    return list;
  }

  /// The stash folder (absolute).
  String get root => disk.root;

  /// [path] as a stash's text gives it, absolute.
  String absolute(String path) => stashAbsolute(disk.root, path);

  /// [id]'s stash's file (`<root>/12.md`), if it is kept; where it opens as
  /// the Stash page shows it (see `stashFileView`).
  String? fileOf(int id) =>
      root.isEmpty || _notes[id] == null ? null : p.join(root, '$id.md');

  /// The stash whose file [path] is (`<root>/12.md`), if one is.
  int? idOfFile(String path) {
    if (root.isEmpty || !p.equals(p.dirname(path), root)) return null;
    final id = switch (RegExp(r'^(\d+)\.md$').firstMatch(p.basename(path))) {
      final match? => int.parse(match[1]!),
      null => null,
    };
    return id == null ? null : _notes[id]?.id;
  }

  /// Reads the folder (once; again for [reload]), and follows other apps'
  /// changes to it.
  Future<void> load() => _loading ??= _read();

  Future<void> reload() => _read();

  /// Whether [id]'s stash's text is held whole (always so when texts are
  /// read whole at load; in lazy mode, until it is read on demand).
  bool bodyLoaded(int id) {
    final note = byId(id);
    return note != null && _bodyLoaded.contains(note.id);
  }

  /// [id]'s stash with its text read whole (following a merged one's
  /// number, as [byId]); null when there is none. In lazy mode this is
  /// what opening a stash does before its text is read; a no-op read
  /// when the text is already held.
  Future<StashNote?> ensureBody(int id) async {
    final note = byId(id);
    if (note == null) return null;
    final held = _bodyLoaded.contains(note.id);
    await _loadBodyFor(note);
    if (!held && _bodyLoaded.contains(note.id)) notifyListeners();
    return _notes[note.id];
  }

  /// [ensureBody] for each of [ids] (the ones there are), told once.
  Future<void> ensureBodies(Iterable<int> ids) async {
    var held = true;
    for (final id in ids) {
      final note = byId(id);
      if (note == null) continue;
      held = held && _bodyLoaded.contains(note.id);
      await _loadBodyFor(note);
    }
    if (!held) notifyListeners();
  }

  /// Reads [note]'s text whole into it (in lazy mode, when it is only
  /// its head so far); whether it is held whole now. Other apps' changes
  /// to it are picked up by [reload] as heads again.
  Future<bool> _loadBodyFor(StashNote note) async {
    if (!_lazy || _bodyLoaded.contains(note.id)) {
      return _bodyLoaded.contains(note.id);
    }
    final running = _loadingBodies[note.id];
    if (running != null) return running;
    final reading = _readBodyFor(note);
    _loadingBodies[note.id] = reading;
    try {
      return await reading;
    } finally {
      if (identical(_loadingBodies[note.id], reading)) {
        _loadingBodies.remove(note.id);
      }
    }
  }

  Future<bool> _readBodyFor(StashNote note) async {
    final text = await disk.read(note.id);
    if (text == null) return false;
    note.body = StashNote.decode(note.id, text).body;
    // Gone or replaced while reading: another load owns it now.
    if (!identical(_notes[note.id], note)) return false;
    _bodyLoaded.add(note.id);
    _bodyHash[note.id] = _hashOf(note.body);
    return true;
  }

  /// [id]'s file's head (see [StashHeadDisk]); a disk that serves none is
  /// read whole and its head kept.
  Future<String?> _readHead(int id) async {
    if (disk case final StashHeadDisk headDisk) {
      return headDisk.readHead(id, bodyBytes: _headBodyChars);
    }
    final text = await disk.read(id);
    return text == null ? null : _headOf(text);
  }

  /// [text]'s head: its front matter whole (as [StashNote.decode] reads
  /// it) and the first [_headBodyChars] of its text.
  static String _headOf(String text) {
    final flat = text.replaceAll('\r\n', '\n');
    if (!flat.startsWith('---\n')) {
      return flat.length <= _headBodyChars
          ? flat
          : flat.substring(0, _headBodyChars);
    }
    final end = flat.indexOf('\n---', 4);
    if (end < 0) {
      return flat.length <= _headBodyChars
          ? flat
          : flat.substring(0, _headBodyChars);
    }
    final afterClose = flat.indexOf('\n', end + 4);
    if (afterClose < 0) return flat;
    final cut = afterClose + 1 + _headBodyChars;
    return cut >= flat.length ? flat : flat.substring(0, cut);
  }

  static String _hashOf(String body) => StashNote.syncHash('', body);

  Future<void> _read() async {
    final listed = await disk.list();
    final meta = await disk.readMeta();
    _redirects
      ..clear()
      ..addAll(_parseRedirects(meta['redirects']));
    _ignored
      ..clear()
      ..addAll([
        if (meta['ignoredIssues'] case final List<Object?> urls)
          ...urls.whereType<String>(),
      ]);
    final order = _parseOrder(meta['order']);
    final reordered = !listEquals(order, _order);
    _order = order;
    final read = <int, StashNote>{};
    for (final MapEntry(key: id, value: modified) in listed.entries) {
      final known = _notes[id];
      // Unchanged since it was read (or written here: its file's time comes
      // a little after): kept as it is.
      final seen = _writtenAt[id] ?? _readAt[id];
      if (known != null &&
          seen != null &&
          !modified.isAfter(seen.add(_slack))) {
        read[id] = known;
        continue;
      }
      // In lazy mode only the head is read (its front matter and first
      // lines); the text is read whole on demand (see [ensureBody]).
      final text = _lazy ? await _readHead(id) : await disk.read(id);
      if (text == null) continue;
      final decoded = StashNote.decode(id, text, modified: modified);
      read[id] = decoded;
      _readAt[id] = modified;
      _bodyHash[id] = _hashOf(decoded.body);
      if (_lazy) {
        _bodyLoaded.remove(id);
      } else {
        _bodyLoaded.add(id);
      }
    }
    // Stashes gone from the folder (deleted elsewhere) leave nothing
    // remembered of them behind.
    final gone = [for (final id in _notes.keys) if (!read.containsKey(id)) id];
    for (final id in gone) {
      _forgetPictureText(id, _notes[id]);
    }
    _readAt.removeWhere((id, _) => !read.containsKey(id));
    _writtenAt.removeWhere((id, _) => !read.containsKey(id));
    _bodyLoaded.removeWhere((id) => !read.containsKey(id));
    _bodyHash.removeWhere((id, _) => !read.containsKey(id));
    final changed =
        !_loaded ||
        reordered ||
        read.length != _notes.length ||
        read.entries.any((entry) => !identical(_notes[entry.key], entry.value));
    _notes
      ..clear()
      ..addAll(read);
    _sorted = null;
    _loaded = true;
    _watching ??= disk.changes.listen((_) => unawaited(reload()));
    if (changed) notifyListeners();
  }

  static List<int> _parseOrder(Object? json) => [
    if (json is List)
      for (final id in json)
        if (id is int) id,
  ];

  static Map<int, int> _parseRedirects(Object? json) => {
    if (json is Map)
      for (final MapEntry(:key, :value) in json.entries)
        if (int.tryParse('$key') case final from? when value is int)
          from: value,
  };

  /// When each stash was last written here, and its file's time when it
  /// was last read.
  final Map<int, DateTime> _writtenAt = {};
  final Map<int, DateTime> _readAt = {};

  /// Whose text is held whole, and a hash of the text as last read or
  /// written here (a head, in lazy mode): a write of a note whose text
  /// still hashes so did not touch its text, so the text is read whole
  /// into it before it is written (see [_write]).
  final Set<int> _bodyLoaded = {};
  final Map<int, String> _bodyHash = {};

  /// Texts being read whole right now, by number, so concurrent readers
  /// share the one read.
  final Map<int, Future<bool>> _loadingBodies = {};

  /// The numbers [debugReadAtIds] is kept for (see [_readAt]).
  @visibleForTesting
  Set<int> get debugReadAtIds => Set.unmodifiable(_readAt.keys);

  /// The numbers [_writtenAt] is kept for.
  @visibleForTesting
  Set<int> get debugWrittenAtIds => Set.unmodifiable(_writtenAt.keys);

  /// Forgets [id]'s stash here: its note, when it was read and written,
  /// whether its text is held whole and its hash, and the text read out
  /// of its pictures ([pictureText], by their paths here and in its
  /// folder). Its file is the caller's to delete.
  void _forget(int id, [StashNote? note]) {
    _forgetPictureText(id, note ?? _notes[id]);
    _notes.remove(id);
    _sorted = null;
    _readAt.remove(id);
    _writtenAt.remove(id);
    _bodyLoaded.remove(id);
    _bodyHash.remove(id);
    _loadingBodies.remove(id);
  }

  /// Drops [pictureText] entries at [note]'s pictures and under its
  /// folder (`<root>/<id>/`), whose stash is going.
  void _forgetPictureText(int id, StashNote? note) {
    if (note != null) {
      for (final image in note.images) {
        pictureText.remove(absolute(image));
      }
    }
    final folder = p.join(root, '$id');
    pictureText.removeWhere(
      (path, _) => p.equals(path, folder) || p.isWithin(folder, path),
    );
  }

  /// How long after a write here its file's time may be.
  static const _slack = Duration(seconds: 2);

  /// A new number: one past the highest ever given, never one used before.
  Future<int> _allocate() => disk.locked(() async {
    final meta = await disk.readMeta();
    final listed = await disk.list();
    var next = switch (meta['next']) {
      final int next => next,
      _ => 1,
    };
    for (final id in [...listed.keys, ..._notes.keys, ..._redirects.keys]) {
      if (id >= next) next = id + 1;
    }
    meta['next'] = next + 1;
    await disk.writeMeta(meta);
    return next;
  });

  /// A new stash with [body], from [source], about [project] if it is
  /// known; written at once.
  Future<StashNote> create({
    String body = '',
    StashSource source = StashSource.none,
    String? project,
  }) async {
    await load();
    final id = await _allocate();
    final note = StashNote(
      id: id,
      created: _clock(),
      body: body,
      source: source,
      project: project,
    );
    _notes[id] = note;
    _sorted = null;
    await _write(note);
    notifyListeners();
    return note;
  }

  /// Writes [note] (changed in place) and tells the listeners; [touch]
  /// marks it updated now.
  Future<void> save(StashNote note, {bool touch = true}) async {
    if (touch) note.updated = _clock();
    _notes[note.id] = note;
    notifyListeners();
    await _write(note);
  }

  /// Changes [id]'s stash with [change] and writes it; nothing for none.
  /// [change] sees its text whole (read on demand in lazy mode), as it
  /// did when texts were always held.
  Future<StashNote?> update(
    int id,
    void Function(StashNote note) change, {
    bool touch = true,
  }) async {
    final note = byId(id);
    if (note == null) return null;
    // Only awaited when a head must be read whole first: otherwise
    // [change] runs at once, as it did when texts were always held.
    if (_lazy && !_bodyLoaded.contains(note.id)) {
      await _loadBodyFor(note);
    }
    change(note);
    await save(note, touch: touch);
    return note;
  }

  Future<void> _write(StashNote note) async {
    // In lazy mode a note whose text was not touched since its head was
    // read (its hash is the head's) gets its text whole first, so
    // writing its other changes does not lose what the head left out.
    // A text changed here is written as changed.
    if (_lazy &&
        !_bodyLoaded.contains(note.id) &&
        _bodyHash[note.id] == _hashOf(note.body)) {
      await _loadBodyFor(note);
    }
    // The file's time, not the notes' clock.
    _writtenAt[note.id] = DateTime.now();
    await disk.write(note.id, note.encode());
    _bodyLoaded.add(note.id);
    _bodyHash[note.id] = _hashOf(note.body);
  }

  /// Deletes [id]'s stash, its pictures and files with it. Its number is
  /// never given again; the issue it was, never a stash again. What was
  /// remembered of it here (when it was read and written, whether its
  /// text was held, and its pictures' text) goes with it.
  Future<void> delete(int id) async {
    final note = _notes[id];
    if (note == null) {
      _forget(id);
      return;
    }
    // Its pictures and its issue are read off its text whole.
    if (_lazy && !_bodyLoaded.contains(note.id)) {
      await _loadBodyFor(note);
    }
    _forget(id, note);
    notifyListeners();
    await disk.delete(id);
    if (note.ownIssue case final url?) await ignoreIssue(url);
  }

  /// The stash a stash that is blank was opened for, and closed without
  /// anything written: it goes, as if never made.
  Future<void> discardIfBlank(int id) async {
    final note = _notes[id];
    if (note == null) return;
    // A head can look blank of a text that is not (its words past it).
    if (_lazy && !_bodyLoaded.contains(note.id)) {
      await _loadBodyFor(note);
    }
    if (!note.isBlank) return;
    await delete(id);
    // Its number is the next one's again, if none was given after it.
    await disk.locked(() async {
      final meta = await disk.readMeta();
      if (meta['next'] != id + 1) return;
      final listed = await disk.list();
      final taken = [...listed.keys, ..._notes.keys, ..._redirects.keys];
      if (taken.any((other) => other >= id)) return;
      meta['next'] = id;
      await disk.writeMeta(meta);
    });
  }

  // --- Pictures and files ------------------------------------------------------

  /// Keeps [bytes], a picture pasted or dropped, in [id]'s folder; the
  /// path its text gives it.
  Future<String> addImage(int id, Uint8List bytes, {String? name}) =>
      disk.writeAsset(
        id,
        name ?? 'image-${_clock().millisecondsSinceEpoch}.png',
        bytes,
      );

  /// Puts the file at [path] into [id]'s stash: copied into its folder up
  /// to [stashCopyLimit] (or with [copyAnyway]), else linked to where it
  /// is. Null when there is no file there.
  Future<StashFileAdded?> addFile(
    int id,
    String path, {
    bool copyAnyway = false,
  }) async {
    final size = await disk.sizeOf(path);
    if (size == null) return null;
    if (size > stashCopyLimit && !copyAnyway) {
      return (path: path, copied: false, size: size);
    }
    return (path: await disk.copyAsset(id, path), copied: true, size: size);
  }

  // --- Merging -----------------------------------------------------------------

  /// Puts [ids]' stashes into one: the lowest number's, their texts one
  /// after another, oldest first. The others go, their numbers leading to
  /// it from then on (`#5` in a text finds it); their pictures and files
  /// move into its folder.
  Future<StashNote?> merge(List<int> ids) async {
    final merging = [for (final id in ids.toSet()) ?byId(id)]
      ..sort((a, b) => a.created.compareTo(b.created));
    if (merging.length < 2) return merging.firstOrNull;
    // Their texts whole (read on demand in lazy mode).
    for (final note in merging) {
      if (_lazy && !_bodyLoaded.contains(note.id)) {
        await _loadBodyFor(note);
      }
    }
    final kept = merging.reduce((a, b) => a.id < b.id ? a : b);
    final parts = <String>[];
    for (final note in merging) {
      var body = note.body.trim();
      if (!identical(note, kept)) {
        final moved = await disk.moveAssets(note.id, kept.id);
        body = rewriteAssetPaths(body, moved);
      }
      if (body.isNotEmpty) parts.add(body);
    }
    // Their issues and conversations kept with it: an issue that was one
    // of them, a stash again, would be its double.
    for (final note in merging) {
      if (identical(note, kept)) continue;
      final own = note.ownIssue;
      for (final link in note.issues) {
        if (kept.issueOf(link.url) != null) continue;
        // Its issue the same thing as this one's: closed as its duplicate?
        kept.issues.add(
          link.url == own ? link.copyWith(mergedFrom: note.id) : link,
        );
      }
      for (final link in note.threads) {
        if (kept.threadOf(link.session) == null) kept.threads.add(link);
      }
      // None of its own: theirs, its text changed since (to be pushed).
      if (kept.ownIssue == null && !kept.local && note.ownIssue != null) {
        kept
          ..issue = note.ownIssue
          ..synced = note.synced
          ..syncedRemote = note.syncedRemote;
      }
    }
    kept
      ..body = parts.join('\n\n---\n\n')
      ..pinned = merging.any((note) => note.pinned)
      ..project =
          kept.project ??
          merging.map((note) => note.project).nonNulls.firstOrNull;
    if (kept.title.isNotEmpty &&
        merging.any((n) => !identical(n, kept) && n.title.isNotEmpty)) {
      // The titles were each one's.
      kept.title = '';
    }
    final gone = [
      for (final note in merging)
        if (!identical(note, kept)) note.id,
    ];
    await disk.locked(() async {
      final meta = await disk.readMeta();
      final redirects = {
        ...?(meta['redirects'] as Map?)?.cast<String, Object?>(),
        for (final id in gone) '$id': kept.id,
      };
      meta['redirects'] = redirects;
      await disk.writeMeta(meta);
    });
    for (final id in gone) {
      _redirects[id] = kept.id;
      _forget(id);
      await disk.delete(id);
    }
    await save(kept);
    return kept;
  }

  // --- Search ----------------------------------------------------------------

  /// Text read out of the pictures (see StashController), by their
  /// absolute paths.
  final Map<String, String> pictureText = {};

  /// [text] read out of the picture at [path]: told to the listeners when
  /// there is some, a stash of pictures alone being called by it.
  void pictureRead(String path, String text) {
    pictureText[path] = text;
    if (text.trim().isNotEmpty) notifyListeners();
  }

  /// What a stash is called: its title or first line (see
  /// [StashNote.displayTitle]); with no text, the first line read out of
  /// its pictures. Empty when there is neither.
  String headline(StashNote note) {
    final title = note.displayTitle;
    if (title.isNotEmpty) return title;
    for (final image in note.images) {
      final text = pictureText[absolute(image)];
      if (text == null) continue;
      for (final line in text.split('\n')) {
        if (line.trim().isNotEmpty) return line.trim();
      }
    }
    return '';
  }

  /// The stashes whose words have all of [query]'s (in their title, text,
  /// source, or the text of their pictures), the best first: an empty
  /// query, all of them. In lazy mode this reads each stash as held (its
  /// head, until read whole): for the whole texts use [searchAsync].
  List<StashNote> search(String query, {Iterable<StashNote>? among}) =>
      _search(query, among: among);

  /// [search], with texts read whole where only their heads are held
  /// (lazy mode): the same results as [search] on a store that holds
  /// them, without holding them afterwards.
  Future<List<StashNote>> searchAsync(
    String query, {
    Iterable<StashNote>? among,
  }) async {
    if (!_lazy || _wordsOf(query).isEmpty) {
      return _search(query, among: among);
    }
    final decoded = <int, StashNote>{};
    for (final note in among ?? _notes.values) {
      final stored = _notes[note.id];
      if (stored == null || _bodyLoaded.contains(stored.id)) continue;
      final text = await disk.read(stored.id);
      if (text == null) continue;
      decoded[stored.id] = StashNote.decode(stored.id, text);
    }
    if (decoded.isEmpty) return _search(query, among: among);
    return _search(query, among: among, decoded: decoded);
  }

  static List<String> _wordsOf(String query) => query
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toList();

  List<StashNote> _search(
    String query, {
    Iterable<StashNote>? among,
    Map<int, StashNote>? decoded,
  }) {
    final words = _wordsOf(query);
    final notes = among?.toList() ?? this.notes;
    if (words.isEmpty) return notes;
    final scored = <(StashNote, int)>[];
    for (final note in notes) {
      final whole = decoded?[note.id] ?? note;
      final title = whole.displayTitle.toLowerCase();
      final haystack = searchText(whole).toLowerCase();
      var score = 0;
      var all = true;
      for (final word in words) {
        if (word == note.tag || word == '${note.id}') {
          score += 100;
          continue;
        }
        if (!haystack.contains(word)) {
          all = false;
          break;
        }
        if (title.contains(word)) score += 10;
        score += word.allMatches(haystack).length;
      }
      if (all) scored.add((note, score));
    }
    scored.sort((a, b) {
      final by = b.$2.compareTo(a.$2);
      return by != 0 ? by : b.$1.created.compareTo(a.$1.created);
    });
    return [for (final (note, _) in scored) note];
  }

  /// All a stash says, as search reads it, of the text as held: in lazy
  /// mode a head's, until its text is read whole ([ensureBody], or
  /// [searchAsync] which reads whole without holding).
  String searchText(StashNote note) => [
    note.tag,
    note.title,
    plainText(note.body),
    if (note.project case final project?) p.basename(project),
    for (final image in note.images) ?pictureText[absolute(image)],
  ].join('\n');

  @override
  void dispose() {
    unawaited(_watching?.cancel());
    super.dispose();
  }
}

/// [text] with the paths in [moved] (old to new) replaced.
String rewriteAssetPaths(String text, Map<String, String> moved) {
  var result = text;
  for (final MapEntry(key: from, value: to) in moved.entries) {
    result = result.replaceAll(
      RegExp('(?<![\\w/])${RegExp.escape(from)}(?![\\w.])'),
      to,
    );
  }
  return result;
}

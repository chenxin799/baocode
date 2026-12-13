import 'dart:typed_data';

import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/stash/stash_disk.dart';
import 'package:baocode/stash/stash_note.dart';
import 'package:baocode/stash/stash_settings.dart';
import 'package:baocode/stash/stash_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('StashNote', () {
    test('round-trips through its file', () {
      final note = StashNote(
        id: 12,
        created: DateTime(2026, 10, 12, 18, 35),
        title: 'SSH 主机列表',
        body: '本机和 SSH 主机都显示\n\n- [ ] ALL',
        status: StashStatus.requirement,
        pinned: true,
        project: '/Users/me/monad',
        threads: [
          StashThreadLink(
            session: 'abc',
            project: '/Users/me/monad',
            title: 'Fix',
            said: 'Done: the hosts are listed.',
            at: DateTime(2026, 10, 12, 19),
          ),
        ],
        source: const StashSource(
          project: '/Users/me/monad',
          branch: 'main',
          thread: 'abc',
        ),
      );
      final back = StashNote.decode(12, note.encode());
      expect(back.title, note.title);
      expect(back.body, note.body);
      expect(back.status, StashStatus.requirement);
      expect(back.pinned, isTrue);
      expect(back.project, '/Users/me/monad');
      expect(back.threads, note.threads);
      expect(back.source, note.source);
      expect(back.created, note.created);
    });

    test('one conversation linked, as it was kept before, is read', () {
      final note = StashNote.decode(
        4,
        '---\nthread: {"project":"/p","session":"s1","title":"Fix"}\n---\n\nx\n',
      );
      expect(note.threads, [
        const StashThreadLink(session: 's1', project: '/p', title: 'Fix'),
      ]);
      // Not yet sent, it was no conversation.
      expect(
        StashNote.decode(
          5,
          '---\nthread: {"project":"/p"}\n---\n\nx\n',
        ).threads,
        isEmpty,
      );
    });

    test('a file without front matter is all text', () {
      final note = StashNote.decode(3, '# Hello\n\nworld\n');
      expect(note.body, '# Hello\n\nworld');
      expect(note.status, StashStatus.collected);
      expect(note.displayTitle, 'Hello');
    });

    test('keeps the original apart from its requirement', () {
      final note = StashNote(id: 1, created: DateTime(2026), body: 'idea');
      note.body = note.withRequirement('背景：…');
      expect(note.original, 'idea');
      expect(note.requirement, '背景：…');
      note.body = note.withRequirement('新的');
      expect(note.original, 'idea');
      expect(note.requirement, '新的');
    });

    test('finds its pictures', () {
      final note = StashNote(
        id: 1,
        created: DateTime(2026),
        body: '![](1/a.png)\n<img src="1/b.png" width="200">',
      );
      expect(note.images, ['1/a.png', '1/b.png']);
    });
  });

  group('StashStore', () {
    late MemoryStashDisk disk;
    late StashStore store;

    setUp(() {
      disk = MemoryStashDisk();
      store = StashStore(disk);
    });

    test('numbers stashes one after another, never again', () async {
      final a = await store.create(body: 'a');
      final b = await store.create(body: 'b');
      expect([a.id, b.id], [1, 2]);
      await store.delete(b.id);
      final c = await store.create(body: 'c');
      expect(c.id, 3);
      expect(disk.files.keys, unorderedEquals([1, 3]));
    });

    test('reads what another app wrote', () async {
      await store.load();
      disk.files[7] = '---\nid: 7\n---\n\nfrom elsewhere\n';
      disk.modified[7] = DateTime.now();
      await store.reload();
      expect(store.byId(7)?.body, 'from elsewhere');
      final next = await store.create();
      expect(next.id, 8);
    });

    test('merges into the lowest number, the others leading to it', () async {
      final a = await store.create(body: 'first');
      final b = await store.create(body: 'second ![](2/x.png)');
      disk.assets['2/x.png'] = Uint8List(3);
      final merged = await store.merge([b.id, a.id]);
      expect(merged!.id, 1);
      expect(merged.body, 'first\n\n---\n\nsecond ![](1/x.png)');
      expect(store.byId(2), same(merged));
      expect(disk.assets.keys, ['1/x.png']);
      expect(disk.files.containsKey(2), isFalse);
      // Kept for the next run.
      final again = StashStore(disk);
      await again.load();
      expect(again.byId(2)?.id, 1);
    });

    test('merged, the issues each was are kept with it', () async {
      const one = 'https://github.com/o/r/issues/1';
      const two = 'https://github.com/o/r/issues/2';
      final a = await store.create(body: 'Uploads fail');
      final b = await store.create(body: 'Uploads time out');
      await store.update(a.id, (note) {
        note.issue = one;
        note.issues.add(StashIssueLink(url: one));
      });
      await store.update(b.id, (note) {
        note.issue = two;
        note.issues.add(StashIssueLink(url: two));
      });
      final merged = (await store.merge([a.id, b.id]))!;
      expect(merged.issue, one);
      expect([for (final link in merged.issues) link.url], [one, two]);
    });

    test('copies small files, links big ones', () async {
      final a = await store.create();
      disk.sizes['/tmp/small.pdf'] = 10;
      disk.sizes['/tmp/huge.mov'] = stashCopyLimit + 1;
      final small = await store.addFile(a.id, '/tmp/small.pdf');
      expect(small, (path: '1/small.pdf', copied: true, size: 10));
      final huge = await store.addFile(a.id, '/tmp/huge.mov');
      expect(huge?.copied, isFalse);
      expect(huge?.path, '/tmp/huge.mov');
      final copied = await store.addFile(
        a.id,
        '/tmp/huge.mov',
        copyAnyway: true,
      );
      expect(copied?.copied, isTrue);
    });

    test('searches words, titles first, pictures\' text too', () async {
      final a = await store.create(body: 'ssh hosts in the sidebar');
      final b = await store.create(body: 'nothing here ![](2/s.png)');
      store.pictureText[store.absolute('2/s.png')] = 'SSH 主机';
      await store.update(a.id, (note) => note.title = 'SSH');
      expect(store.search('ssh').map((n) => n.id), [a.id, b.id]);
      expect(store.search('sidebar ssh').map((n) => n.id), [a.id]);
      expect(store.search('#2').map((n) => n.id), [b.id]);
      expect(store.search('主机').map((n) => n.id), [b.id]);
    });

    test(
      'sorts them, pinned first, or as dragged, kept for the next',
      () async {
        final a = await store.create(body: 'a');
        final b = await store.create(body: 'b');
        final c = await store.create(body: 'c');
        await store.update(a.id, (note) => note.pinned = true);
        List<int> ids(StashSort sort) => [
          for (final note in store.sorted(store.notes, sort)) note.id,
        ];
        expect(ids(StashSort.number), [a.id, c.id, b.id]);
        expect(ids(StashSort.updated), [a.id, c.id, b.id]);

        await store.reorder([b.id, a.id]);
        // Never dragged: at the top.
        expect(ids(StashSort.manual), [c.id, b.id, a.id]);
        final again = StashStore(disk);
        await again.load();
        expect(again.order, [b.id, a.id]);
      },
    );

    test(
      'a stash is called by its text, else by its pictures\' text',
      () async {
        final pictures = await store.create(body: '![](1/x.png)');
        expect(store.headline(pictures), '');
        var told = 0;
        store.addListener(() => told++);
        store.pictureRead(store.absolute('1/x.png'), '\n  发布清单  \n第二行');
        expect(told, 1);
        expect(store.headline(pictures), '发布清单');
        await store.update(
          pictures.id,
          (note) => note.body = '记一下\n\n![](1/x.png)',
        );
        expect(store.headline(store.byId(pictures.id)!), '记一下');
      },
    );
  });

  group('StashStore lazy bodies', () {
    // A text whose tail (past any head) carries [marker].
    String bodyWithTail(String first, String marker) =>
        '$first\n\n${'x' * 6000}\n$marker';

    void putFile(
      MemoryStashDisk disk,
      int id,
      String body, {
      String title = '',
      DateTime? created,
    }) {
      final note = StashNote(
        id: id,
        created: created ?? DateTime(2026, 1, id),
        title: title,
        body: body,
      );
      disk.files[id] = note.encode();
      disk.modified[id] = DateTime(2026, 2, 1);
    }

    test('load reads heads only; ensureBody reads whole, once', () async {
      final disk = _CountingDisk();
      putFile(disk, 1, bodyWithTail('first line', 'tailmarker'));
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      expect(disk.heads, 1);
      expect(disk.reads, 0);
      final head = store.byId(1)!;
      expect(head.body, contains('first line'));
      expect(head.body, isNot(contains('tailmarker')));
      expect(store.bodyLoaded(1), isFalse);

      final whole = await store.ensureBody(1);
      expect(disk.reads, 1);
      expect(whole!.body, contains('tailmarker'));
      expect(store.bodyLoaded(1), isTrue);
      await store.ensureBody(1);
      expect(disk.reads, 1);
    });

    test('without a head disk, load keeps only the head', () async {
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('first line', 'tailmarker'));
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      expect(store.byId(1)!.body, isNot(contains('tailmarker')));
      expect(store.bodyLoaded(1), isFalse);
      await store.ensureBody(1);
      expect(store.byId(1)!.body, contains('tailmarker'));
    });

    test('a head keeps metadata, its first line and a leading card',
        () async {
      const url = 'https://github.com/o/r/issues/3';
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('Hello head', 'tailmarker'));
      final card = StashNote(
        id: 2,
        created: DateTime(2026, 1, 2),
        body: '[o/r#3 T]($url "card")\n\n${'x' * 6000}\ntailmarker',
        pinned: true,
        project: '/p/two',
        issues: [const StashIssueLink(url: url)],
      );
      disk.files[2] = card.encode();
      disk.modified[2] = DateTime(2026, 2, 1);
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      expect(store.byId(1)!.displayTitle, 'Hello head');
      expect(store.headline(store.byId(1)!), 'Hello head');
      final second = store.byId(2)!;
      expect(second.pinned, isTrue);
      expect(second.project, '/p/two');
      expect(second.ownIssue, url);
    });

    test('searchAsync finds deep words as a whole store does, '
        'without holding them', () async {
      final disk = _CountingDisk();
      putFile(
        disk,
        1,
        bodyWithTail('alpha head', 'deepword deepword'),
        created: DateTime(2026, 1, 1),
      );
      putFile(
        disk,
        2,
        'deepword',
        title: 'Beta',
        created: DateTime(2026, 1, 2),
      );
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      // Synchronous search reads what is held (heads).
      expect(store.search('deepword').map((n) => n.id), [2]);

      final found = await store.searchAsync('deepword');
      expect(found.map((n) => n.id), [1, 2]);
      expect(store.bodyLoaded(1), isFalse);
      expect(store.byId(1)!.body, isNot(contains('deepword deepword')));
      // An empty query reads nothing.
      final reads = disk.reads;
      expect(
        (await store.searchAsync('')).map((n) => n.id),
        store.notes.map((n) => n.id),
      );
      expect(disk.reads, reads);

      // The whole-text store agrees, order included.
      final eagerDisk = MemoryStashDisk()
        ..files.addAll(disk.files)
        ..modified.addAll(disk.modified);
      final eager = StashStore(eagerDisk);
      await eager.load();
      expect(eager.search('deepword').map((n) => n.id), [1, 2]);
    });

    test('update sees the text whole and keeps its tail', () async {
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('first line', 'tailmarker'));
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      String? seen;
      await store.update(1, (note) {
        seen = note.body;
        note.title = 'New';
      });
      expect(seen, contains('tailmarker'));
      final written = StashNote.decode(1, disk.files[1]!);
      expect(written.title, 'New');
      expect(written.body, contains('tailmarker'));
    });

    test('save of a note whose text was not touched keeps its tail',
        () async {
      const url = 'https://github.com/o/r/issues/9';
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('first line', 'tailmarker'));
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      final note = store.byId(1)!;
      note.issues.add(const StashIssueLink(url: url));
      await store.save(note, touch: false);
      final written = StashNote.decode(1, disk.files[1]!);
      expect(written.body, contains('tailmarker'));
      expect(written.issues.map((link) => link.url), [url]);
    });

    test('save writes a text changed here as changed', () async {
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('first line', 'tailmarker'));
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      await store.ensureBody(1);
      final note = store.byId(1)!..body = 'rewritten';
      await store.save(note, touch: false);
      expect(StashNote.decode(1, disk.files[1]!).body, 'rewritten');
    });

    test('merge joins whole texts and forgets the gone ones', () async {
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('one', 'tailone'));
      putFile(disk, 2, bodyWithTail('two', 'tailtwo'));
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      final merged = await store.merge([2, 1]);
      expect(merged!.body, contains('tailone'));
      expect(merged.body, contains('tailtwo'));
      expect(store.byId(2), same(merged));
      expect(store.debugReadAtIds, isNot(contains(2)));
      expect(store.debugWrittenAtIds, isNot(contains(2)));
    });

    test('delete leaves no remembered keys of the stash', () async {
      const url = 'https://github.com/o/r/issues/7';
      final disk = MemoryStashDisk();
      final one = StashNote(
        id: 1,
        created: DateTime(2026, 1, 1),
        body: bodyWithTail('one ![](1/a.png)', 'tailone'),
        issue: url,
      );
      disk.files[1] = one.encode();
      disk.modified[1] = DateTime(2026, 2, 1);
      putFile(disk, 2, 'two ![](2/b.png)');
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      await store.update(1, (note) => note.pinned = true);
      expect(store.debugReadAtIds, contains(1));
      expect(store.debugWrittenAtIds, contains(1));
      store.pictureText[store.absolute('1/a.png')] = 'one text';
      store.pictureText[store.absolute('2/b.png')] = 'two text';
      store.pictureText['/stash/1/stray.png'] = 'stray';

      await store.delete(1);

      expect(store.byId(1), isNull);
      expect(store.debugReadAtIds, isNot(contains(1)));
      expect(store.debugWrittenAtIds, isNot(contains(1)));
      expect(store.debugReadAtIds, contains(2));
      expect(store.pictureText.containsKey(store.absolute('1/a.png')), isFalse);
      expect(store.pictureText.containsKey('/stash/1/stray.png'), isFalse);
      expect(store.pictureText[store.absolute('2/b.png')], 'two text');
      expect(disk.files.containsKey(1), isFalse);
      expect(store.ignoredIssues, contains(url));
    });

    test('discardIfBlank reads whole before calling it blank', () async {
      final disk = MemoryStashDisk();
      putFile(disk, 1, '${' ' * 6000}real text');
      putFile(disk, 2, '   ');
      final store = StashStore(disk, lazyBodies: true);
      await store.load();
      expect(store.byId(1)!.body, isEmpty);
      await store.discardIfBlank(1);
      expect(store.byId(1), isNotNull);
      await store.discardIfBlank(2);
      expect(store.byId(2), isNull);
    });

    test('headless keeps heads by default; lazyBodies false reads whole',
        () async {
      AppPlatform.debugHeadless = true;
      addTearDown(() => AppPlatform.debugHeadless = null);
      final disk = MemoryStashDisk();
      putFile(disk, 1, bodyWithTail('first line', 'tailmarker'));
      final headless = StashStore(disk);
      await headless.load();
      expect(headless.byId(1)!.body, isNot(contains('tailmarker')));

      final eager = StashStore(disk, lazyBodies: false);
      await eager.load();
      expect(eager.byId(1)!.body, contains('tailmarker'));
      expect(eager.bodyLoaded(1), isTrue);
    });
  });
}

/// A memory disk that serves heads, counting whole reads and head reads.
class _CountingDisk extends MemoryStashDisk implements StashHeadDisk {
  int reads = 0;
  int heads = 0;

  @override
  Future<String?> read(int id) {
    reads++;
    return super.read(id);
  }

  @override
  Future<String?> readHead(int id, {int bodyBytes = 4096}) async {
    heads++;
    final text = files[id];
    if (text == null) return null;
    final flat = text.replaceAll('\r\n', '\n');
    final end = flat.indexOf('\n---', 4);
    if (end < 0 || !flat.startsWith('---\n')) {
      return flat.length <= bodyBytes ? flat : flat.substring(0, bodyBytes);
    }
    final afterClose = flat.indexOf('\n', end + 4);
    final cut = afterClose + 1 + bodyBytes;
    return cut >= flat.length ? flat : flat.substring(0, cut);
  }
}

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  late Harness h;

  tearDown(() => h.dispose());

  group('Edit fuzzy matching', () {
    test('exact match still wins and replaces once', () async {
      h = await Harness.start(files: {'a.txt': 'foo bar\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'foo',
          'new_string': 'baz',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('exact');
      expect(h.file('a.txt'), 'baz bar\n');
    });

    test('em and en dashes match a hyphen', () async {
      h = await Harness.start(files: {'a.txt': 'a \u2014 b\nc \u2013 d\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'a - b',
          'new_string': 'a + b',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('dash');
      expect(h.file('a.txt'), 'a + b\nc \u2013 d\n');
    });

    test('a no-break space matches a plain space', () async {
      h = await Harness.start(files: {'a.txt': 'a\u00A0b\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'a b',
          'new_string': 'a  b',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('nbsp');
      expect(h.file('a.txt'), 'a  b\n');
    });

    test('trailing spaces at line ends are tolerated', () async {
      h = await Harness.start(files: {'a.txt': 'foo   \nbar\t\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'foo\nbar',
          'new_string': 'foo\nbaz',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('trailing');
      expect(h.file('a.txt'), 'foo\nbaz\t\n');
    });

    test('multi-line trailing-space edit ending with newline matches',
        () async {
      h = await Harness.start(files: {'a.txt': 'foo   \nbar\t\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'foo\nbar\n',
          'new_string': 'foo\nbaz\n',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('trailing-nl');
      expect(h.file('a.txt'), 'foo\nbaz\n');
    });

    test('several layout-level hits without replace_all are refused',
        () async {
      h = await Harness.start(files: {'a.txt': '“hi” and “hi”\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': '"hi"',
          'new_string': '"yo"',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('multi');
      expect('${h.toolResults.last['content']}', contains('2 times'));
      expect(h.file('a.txt'), '“hi” and “hi”\n');
    });

    test('several trailing-space hits without replace_all are refused',
        () async {
      h = await Harness.start(
        files: {'a.txt': 'a   \nb\n---\na   \nb\n'},
      );
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'a\nb',
          'new_string': 'a\nc',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('multi');
      expect('${h.toolResults.last['content']}', contains('2 times'));
      expect(h.file('a.txt'), 'a   \nb\n---\na   \nb\n');
    });

    test('replace_all replaces every layout-level hit', () async {
      h = await Harness.start(files: {'a.txt': '“hi” and “hi”\n'});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': '"hi"',
          'new_string': '"yo"',
          'replace_all': true,
        }),
        Reply.text('ok'),
      ]);
      await h.turn('all');
      expect(h.file('a.txt'), '“yo” and “yo”\n');
    });

    test('replace_all replaces every trailing-space hit', () async {
      h = await Harness.start(
        files: {'a.txt': 'a   \nb\n---\na   \nb\n'},
      );
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'a\nb',
          'new_string': 'a\nc',
          'replace_all': true,
        }),
        Reply.text('ok'),
      ]);
      await h.turn('all');
      expect(h.file('a.txt'), 'a\nc\n---\na\nc\n');
    });

    test('curly quotes and CRLF endings survive a fuzzy edit', () async {
      h = await Harness.start(files: {'w.txt': 'say “hi”\r\nbye\r\n'});
      final path = p.join(h.cwd, 'w.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Edit', {
          'file_path': path,
          'old_string': 'say "hi"',
          'new_string': 'say "bye"',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('crlf');
      expect(h.file('w.txt'), 'say “bye”\r\nbye\r\n');
    });
  });
}

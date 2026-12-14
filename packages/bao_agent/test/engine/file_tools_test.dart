import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/src/tools/file_state.dart';
import 'package:bao_agent/src/tools/read_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// A ripgrep on this machine, if there is one (on `PATH`, or the one
/// BaoCode's extension host brings).

void main() {
  late Harness h;

  tearDown(() => h.dispose());

  group('Read', () {
    test('lines, offsets, limits, long lines, empty and short files', () async {
      final long = 'x' * 2500;
      h = await Harness.start(
        files: {
          'many.txt': [for (var i = 1; i <= 2100; i++) 'line $i'].join('\n'),
          'long.txt': '$long\n',
          'empty.txt': '',
          'crlf.txt': 'a\r\nb\r\n',
        },
      );
      String path(String name) => p.join(h.cwd, name);
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path('many.txt')}),
          ('Read', {'file_path': path('many.txt'), 'offset': 2099, 'limit': 5}),
          ('Read', {'file_path': path('long.txt')}),
          ('Read', {'file_path': path('empty.txt')}),
          ('Read', {'file_path': path('many.txt'), 'offset': 5000}),
          ('Read', {'file_path': path('crlf.txt')}),
          ('Read', {'file_path': 'many.txt', 'limit': 1}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [whole, tail, longLine, empty, beyond, crlf, relative] = [
        for (final r in h.toolResults) '${r['content']}',
      ];
      expect(whole, contains('2000\tline 2000'));
      expect(whole, isNot(contains('line 2001')));
      expect(whole, contains('The file has 2100 lines'));
      expect(whole, contains('lines 1-2000 of 2100 are shown'));
      expect(whole, contains('100 lines remain'));
      expect(whole, contains('offset: 2001'));
      expect(tail.split('\n').map((l) => l.trimLeft()), [
        '2099\tline 2099',
        '2100\tline 2100',
      ]);
      expect(longLine, contains('… [line truncated: 2000 of 2500 chars]'));
      expect(empty, contains('but empty'));
      expect(beyond, contains('nothing starts at line'));
      // A final line break leaves an empty line after it, as the CLI shows.
      expect(crlf.split('\n').map((l) => l.trimLeft()), [
        '1\ta',
        '2\tb',
        '3\t',
      ]);
      expect(relative.trimLeft(), startsWith('1\tline 1'));
      expect(relative, contains('lines 1-1 of 2100 are shown'));
      expect(relative, contains('2099 lines remain'));
      expect(relative, contains('offset: 2'));
      final file = (h.toolResults[1]['tool_use_result'] as Map)['file'] as Map;
      expect(
        file,
        allOf(
          containsPair('startLine', 2099),
          containsPair('numLines', 2),
          containsPair('totalLines', 2100),
        ),
      );
    });

    test('images, binaries, folders, files not there, too big', () async {
      // An 8x8 PNG: below 8px the outbound projection would replace it
      // with an unsupported-dimensions note instead of an image block.
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAADElEQVR4nGNgGB4AAADIAAGtQHYiAAAAAElFTkSuQmCC',
      );
      h = await Harness.start(files: {'readme.md': 'x', 'sub/a.txt': 'a'});
      File(p.join(h.cwd, 'dot.png')).writeAsBytesSync(png);
      File(p.join(h.cwd, 'blob.bin')).writeAsBytesSync([0, 1, 2, 0, 255, 0]);
      File(p.join(h.cwd, 'huge.txt')).writeAsStringSync('y' * (300 * 1024));
      String path(String name) => p.join(h.cwd, name);
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path('dot.png')}),
          ('Read', {'file_path': path('blob.bin')}),
          ('Read', {'file_path': path('sub')}),
          ('Read', {'file_path': path('README.txt')}),
          ('Read', {'file_path': path('huge.txt')}),
          ('Read', {'file_path': path('readme.md'), 'limit': 0}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [image, binary, folder, missing, huge, invalid] = h.toolResults;
      expect(jsonEncode(image['content']), contains('"type":"image"'));
      expect((image['tool_use_result'] as Map)['type'], 'image');
      expect(
        jsonEncode(h.model.turns.last.body['messages']),
        contains('image/png'),
      );
      expect('${binary['content']}', contains('binary'));
      expect('${folder['content']}', contains('EISDIR'));
      expect('${missing['content']}', contains('Perhaps'));
      expect('${huge['content']}', contains('can be read at once'));
      expect(invalid['is_error'], isTrue);
    });

    test('a read with limit says what remains and the next offset', () async {
      h = await Harness.start(
        files: {
          'ten.txt': [for (var i = 1; i <= 10; i++) 'line $i'].join('\n'),
        },
      );
      final path = p.join(h.cwd, 'ten.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path, 'offset': 2, 'limit': 3}),
          ('Read', {'file_path': path}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [part, all] = h.toolResults;
      final content = '${part['content']}';
      expect(content, contains('2\tline 2'));
      expect(content, contains('4\tline 4'));
      expect(content, isNot(contains('5\tline 5')));
      expect(content, contains('lines 2-4 of 10 are shown'));
      expect(content, contains('6 lines remain'));
      expect(content, contains('offset: 5'));
      final file = (part['tool_use_result'] as Map)['file'] as Map;
      expect(
        file,
        allOf(
          containsPair('startLine', 2),
          containsPair('numLines', 3),
          containsPair('totalLines', 10),
        ),
      );
      expect('${all['content']}', isNot(contains('remain')));
    });

    test('CJK text is cut by the token budget, not refused', () async {
      final lines = [for (var i = 1; i <= 400; i++) '汉' * 100];
      h = await Harness.start(files: {'zh.txt': lines.join('\n')});
      final path = p.join(h.cwd, 'zh.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final result = h.toolResults.single;
      expect(result['is_error'], isNot(true));
      final content = '${result['content']}';
      expect(content, contains('1\t'));
      expect(content, isNot(contains('400\t')));
      expect(content, contains('of 400 are shown'));
      expect(content, contains('lines remain'));
      expect(content, contains('offset: '));
      final file = (result['tool_use_result'] as Map)['file'] as Map;
      final shown = file['numLines'] as int;
      expect(shown, greaterThan(0));
      expect(shown, lessThan(400));
      expect(content, contains('offset: ${shown + 1}'));
    });

    test('over-budget lines stop at the budget with the next offset', () async {
      final lines = [for (var i = 1; i <= 600; i++) 'a' * 200];
      h = await Harness.start(files: {'wide.txt': lines.join('\n')});
      final path = p.join(h.cwd, 'wide.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Read', {'file_path': path, 'offset': 1}),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [whole, withOffset] = h.toolResults;
      for (final result in [whole, withOffset]) {
        expect(result['is_error'], isNot(true));
        final content = '${result['content']}';
        expect(content, contains('of 600 are shown'));
        expect(content, contains('offset: '));
        final file = (result['tool_use_result'] as Map)['file'] as Map;
        final shown = file['numLines'] as int;
        expect(shown, greaterThan(0));
        expect(shown, lessThan(600));
        expect(content, contains('offset: ${shown + 1}'));
      }
    });

    test('the same image read twice is not repeated', () async {
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAADElEQVR4nGNgGB4AAADIAAGtQHYiAAAAAElFTkSuQmCC',
      );
      h = await Harness.start();
      final path = p.join(h.cwd, 'dot.png');
      File(path).writeAsBytesSync(png);
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tool('Read', {'file_path': path}),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [first, again] = h.toolResults;
      expect(jsonEncode(first['content']), contains('"type":"image"'));
      expect('${again['content']}', ReadTool.unchanged);
      expect((again['tool_use_result'] as Map)['type'], 'file_unchanged');
    });

    test('offset and limit on a large file stream to the lines asked', () async {
      final line = '汉字' * 20;
      final lines = [for (var i = 1; i <= 4000; i++) '$i $line'];
      h = await Harness.start(files: {'big.txt': lines.join('\n')});
      final path = p.join(h.cwd, 'big.txt');
      expect(File(path).lengthSync(), greaterThan(ReadTool.maxBytes));
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path, 'offset': 3999, 'limit': 5}),
          ('Read', {'file_path': path, 'offset': 1, 'limit': 2}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [tail, head] = h.toolResults;
      expect(tail['is_error'], isNot(true));
      final tailContent = '${tail['content']}';
      expect(tailContent, contains('3999\t3999 $line'));
      expect(tailContent, contains('4000\t4000 $line'));
      final tailFile = (tail['tool_use_result'] as Map)['file'] as Map;
      expect(
        tailFile,
        allOf(
          containsPair('startLine', 3999),
          containsPair('numLines', 2),
          containsPair('totalLines', 4000),
        ),
      );
      final headContent = '${head['content']}';
      expect(headContent, contains('1\t1 $line'));
      expect(headContent, contains('2\t2 $line'));
      expect(headContent, contains('lines 1-2 of 4000 are shown'));
      expect(headContent, contains('3998 lines remain'));
    });

    test(
      'a read the same again, the file unchanged, is not repeated',
      () async {
        h = await Harness.start(files: {'a.txt': 'one\ntwo'});
        final path = p.join(h.cwd, 'a.txt');
        h.model.script.addAll([
          Reply.tool('Read', {'file_path': path}),
          Reply.tool('Read', {'file_path': path}),
          Reply.tool('Read', {'file_path': path, 'limit': 1}),
          Reply.text('ok'),
        ]);
        await h.turn('read');
        final [first, again, part] = h.toolResults;
        expect('${first['content']}', contains('1\tone'));
        expect('${again['content']}', ReadTool.unchanged);
        expect((again['tool_use_result'] as Map)['type'], 'file_unchanged');
        expect('${part['content']}', contains('1\tone'));
        // Changed on disk: given again.
        File(path).writeAsStringSync('three');
        File(path).setLastModifiedSync(DateTime(2030));
        h.model.script.addAll([
          Reply.tool('Read', {'file_path': path}),
          Reply.text('ok'),
        ]);
        await h.turn('again');
        expect('${h.toolResults.last['content']}', contains('1\tthree'));
      },
    );

    test('what was shown is forgotten once out of the conversation', () {
      final state = ReadFileState();
      state['/a'] = FileRecord(
        content: 'x',
        modified: DateTime(2020),
        shownBy: 'toolu_1',
      );
      expect(state.copy()['/a']!.shownBy, isNull);
      expect(state['/a']!.shownBy, 'toolu_1');
      state.forgetShown();
      expect(state['/a']!.shownBy, isNull);
      expect(state['/a']!.content, 'x');
    });

    test('images: typed by their bytes, large ones made smaller', () async {
      final wide = img.Image(width: 3000, height: 300)
        ..clear(img.ColorRgb8(200, 30, 30));
      h = await Harness.start();
      File(p.join(h.cwd, 'wide.png')).writeAsBytesSync(img.encodePng(wide));
      File(p.join(h.cwd, 'png.jpg'))
          .writeAsBytesSync(img.encodePng(img.Image(width: 8, height: 8)));
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': p.join(h.cwd, 'wide.png')}),
          ('Read', {'file_path': p.join(h.cwd, 'png.jpg')}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('look');
      final [large, misnamed] = h.toolResults;
      final blocks = large['content'] as List;
      final source = (blocks.first as Map)['source'] as Map;
      final shown = img.decodeImage(base64Decode('${source['data']}'))!;
      expect((shown.width, shown.height), (2000, 200));
      expect(
        (blocks.last as Map)['text'],
        '[Image: original 3000x300, displayed at 2000x200. Multiply '
        'coordinates by 1.50 to map to original image.]',
      );
      expect(
        ((misnamed['content'] as List).first as Map)['source'],
        containsPair('media_type', 'image/png'),
      );
    });

    test('PDFs: past ten pages only by pages, never whole then', () async {
      h = await Harness.start();
      File(p.join(h.cwd, 'long.pdf')).writeAsBytesSync(_pdf(12));
      File(p.join(h.cwd, 'packed.pdf'))
          .writeAsBytesSync(_pdf(30, packed: true));
      File(p.join(h.cwd, 'short.pdf')).writeAsBytesSync(_pdf(3));
      File(p.join(h.cwd, 'fake.pdf')).writeAsStringSync('not a pdf');
      String path(String name) => p.join(h.cwd, name);
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path('long.pdf')}),
          ('Read', {'file_path': path('packed.pdf')}),
          ('Read', {'file_path': path('short.pdf')}),
          ('Read', {'file_path': path('fake.pdf')}),
          ('Read', {'file_path': path('long.pdf'), 'pages': '1-25'}),
          ('Read', {'file_path': path('long.pdf'), 'pages': '2-3'}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      final [long, packed, short, fake, tooMany, some] = h.toolResults;
      expect('${long['content']}', contains('This PDF has 12 pages'));
      expect('${packed['content']}', contains('This PDF has 30 pages'));
      expect(jsonEncode(short['content']), contains('"type":"document"'));
      expect('${fake['content']}', contains('missing %PDF- header'));
      expect('${tooMany['content']}', contains('at most 20'));
      expect(jsonEncode(some['content']), isNot(contains('"document"')));
      if (Process.runSync('which', ['pdftoppm']).exitCode != 0 &&
          Process.runSync('which', ['pdftotext']).exitCode != 0) {
        expect('${some['content']}', contains('pdftoppm is not installed'));
      }
    });

    test(
      "a file's nested CLAUDE.md and the rules for its path come with it",
      () async {
        h = await Harness.start(
          files: {
            'lib/CLAUDE.md': 'Library notes.',
            'lib/a.dart': 'void main() {}',
            '.claude/rules/dart.md':
                '---\npaths: ["lib/**/*.dart"]\n---\nUse four spaces.',
          },
        );
        h.model.script.addAll([
          Reply.tool('Read', {'file_path': p.join(h.cwd, 'lib', 'a.dart')}),
          Reply.text('ok'),
        ]);
        await h.turn('read');
        final content = '${h.toolResults.single['content']}';
        expect(
          content,
          allOf(contains('Library notes.'), contains('Use four spaces.')),
        );
        expect(
          jsonEncode(h.model.turns.first.body['messages']),
          isNot(contains('Use four spaces.')),
        );
      },
    );
  });

  group('Edit and Write', () {
    test(
      'replace_all, matches not unique, nothing to change, curly quotes',
      () async {
        h = await Harness.start(files: {'a.txt': 'foo foo\nsay “hi”\n'});
        final path = p.join(h.cwd, 'a.txt');
        h.model.script.addAll([
          Reply.tool('Read', {'file_path': path}),
          Reply.tools([
            (
              'Edit',
              {'file_path': path, 'old_string': 'foo', 'new_string': 'bar'},
            ),
            ('Edit', {'file_path': path, 'old_string': 'x', 'new_string': 'x'}),
            (
              'Edit',
              {'file_path': path, 'old_string': 'missing', 'new_string': 'y'},
            ),
          ]),
          Reply.tool('Edit', {
            'file_path': path,
            'old_string': 'foo',
            'new_string': 'bar',
            'replace_all': true,
          }),
          Reply.tool('Edit', {
            'file_path': path,
            'old_string': 'say "hi"',
            'new_string': 'say "bye"',
          }),
          Reply.text('ok'),
        ]);
        await h.turn('edit');
        final results = h.toolResults.map((r) => '${r['content']}').toList();
        expect(results[1], contains('in the file 2 times'));
        expect(results[2], contains('Nothing would change'));
        expect(results[3], contains('old_string is not in the file'));
        expect(h.file('a.txt'), 'bar bar\nsay “bye”\n');
      },
    );

    test('Edit failure suggests close lines and lists multiple matches', () async {
      final content = [
        'alpha',
        'beta gamma delta',
        'epsilon zeta eta',
        'theta iota kappa',
        'lambda mu nu',
        'repeat me',
        'repeat me',
        'repeat me',
        'repeat me',
        'repeat me',
        'repeat me',
        'omega',
      ].join('\n');
      h = await Harness.start(files: {'a.txt': content});
      final path = p.join(h.cwd, 'a.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path}),
        Reply.tools([
          (
            'Edit',
            {
              'file_path': path,
              'old_string': 'beta  gamma delta',
              'new_string': 'x',
            },
          ),
          (
            'Edit',
            {
              'file_path': path,
              'old_string': 'lamba mu nu',
              'new_string': 'x',
            },
          ),
          (
            'Edit',
            {
              'file_path': path,
              'old_string': 'theta iota kappa extra',
              'new_string': 'x',
            },
          ),
          (
            'Edit',
            {'file_path': path, 'old_string': 'repeat me', 'new_string': 'x'},
          ),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('edit');
      final results = h.toolResults.map((r) => '${r['content']}').toList();
      // Whitespace-only difference: whole old_string matched line 2.
      expect(results[1], contains('old_string is not in the file'));
      expect(results[1], contains('Lines 2-2 match except'));
      expect(results[1], contains('2\tbeta gamma delta'));
      // A typo: closest similar line is line 5.
      expect(results[2], contains('closest line is line 5'));
      expect(results[2], contains('5\tlambda mu nu'));
      // Partial match: file line 4 is contained in old_string.
      expect(results[3], contains('closest text is at line 4'));
      expect(results[3], contains('4\ttheta iota kappa'));
      // Multiple matches: list the first five line numbers.
      expect(results[4], contains('in the file 6 times'));
      expect(
        results[4],
        contains('at lines 6, 7, 8, 9, 10 (showing the first 5)'),
      );
    });

    test('Edit snippet points at deletion or later change, not the start', () async {
      final content = [
        'dup',
        for (var i = 2; i <= 20; i++) 'line $i',
      ].join('\n');
      h = await Harness.start(
        files: {'replace.txt': content, 'delete.txt': content},
      );
      final replacePath = p.join(h.cwd, 'replace.txt');
      final deletePath = p.join(h.cwd, 'delete.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': replacePath}),
          ('Read', {'file_path': deletePath}),
        ]),
        Reply.tools([
          (
            'Edit',
            {
              'file_path': replacePath,
              'old_string': 'line 17',
              'new_string': 'dup',
            },
          ),
          (
            'Edit',
            {
              'file_path': deletePath,
              'old_string': 'line 17',
              'new_string': '',
            },
          ),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('edit');
      final results = h.toolResults.map((r) => '${r['content']}').toList();
      // Replacement text already at line 1, but the change is line 17.
      expect(results[2], contains('17\tdup'));
      expect(results[2], isNot(contains('1\tdup')));
      // Deletion points at the line it was taken out of, not line 1.
      expect(results[3], contains('16\tline 16'));
      expect(results[3], contains('17\tline 18'));
      expect(results[3], isNot(contains('1\tdup')));
    });

    test('Write keeps line endings; Edit creates with an empty old_string; notebooks refused', () async {
      h = await Harness.start(
        files: {'win.txt': 'a\r\nb\r\n', 'n.ipynb': '{"cells": []}'},
      );
      final win = p.join(h.cwd, 'win.txt');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': win}),
          ('Read', {'file_path': p.join(h.cwd, 'n.ipynb')}),
        ]),
        Reply.tools([
          ('Edit', {'file_path': win, 'old_string': 'b', 'new_string': 'c'}),
          (
            'Edit',
            {
              'file_path': p.join(h.cwd, 'made', 'new.txt'),
              'old_string': '',
              'new_string': 'fresh',
            },
          ),
          (
            'Edit',
            {
              'file_path': p.join(h.cwd, 'n.ipynb'),
              'old_string': 'cells',
              'new_string': 'x',
            },
          ),
          (
            'Write',
            {
              'file_path': p.join(h.cwd, 'nested', 'deep', 'w.txt'),
              'content': 'deep',
            },
          ),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('edit');
      expect(h.file('win.txt'), 'a\r\nc\r\n');
      expect(h.file('made/new.txt'), 'fresh');
      expect('${h.toolResults[4]['content']}', contains('NotebookEdit'));
      expect(h.file('nested/deep/w.txt'), 'deep');
    });
  });
}

/// A PDF of [pages] blank pages; its page tree in a compressed object
/// stream when [packed].
List<int> _pdf(int pages, {bool packed = false}) {
  final kids = [for (var i = 0; i < pages; i++) '${10 + i} 0 R'].join(' ');
  final tree = '<< /Type /Pages /Kids [$kids] /Count $pages >>';
  final out = StringBuffer(
    '%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n',
  );
  if (packed) {
    final body = zlib.encode(latin1.encode('2 0 $tree'));
    out.write(
      '3 0 obj << /Type /ObjStm /N 1 /First 4 /Filter /FlateDecode '
      '/Length ${body.length} >>\nstream\n${latin1.decode(body)}\nendstream\nendobj\n',
    );
  } else {
    out.write('2 0 obj $tree endobj\n');
  }
  for (var i = 0; i < pages; i++) {
    out.write('${10 + i} 0 obj << /Type /Page /Parent 2 0 R >> endobj\n');
  }
  out.write('trailer << /Root 1 0 R >>\n%%EOF\n');
  return latin1.encode(out.toString());
}

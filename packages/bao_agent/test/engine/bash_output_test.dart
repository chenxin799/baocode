import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  late Harness h;

  tearDown(() => h.dispose());

  group('Bash output limits', () {
    test('short output has no log file', () async {
      h = await Harness.start();
      h.model.script.addAll([
        Reply.tool('Bash', {'command': 'echo hello', 'description': 'Hi'}),
        Reply.text('ok'),
      ]);
      await h.turn('short');
      final result = h.toolResults.single;
      expect('${result['content']}', contains('hello'));
      expect(
        (result['tool_use_result'] as Map).containsKey('outputFile'),
        isFalse,
      );
    });

    test('too many lines are cut, kept at both ends, and spilled to a file',
        () async {
      h = await Harness.start();
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'for i in \$(seq 1 3000); do echo "line \$i"; done',
          'description': 'Many lines',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('many');
      final result = h.toolResults.single;
      final text = '${result['content']}';
      // Head and tail stay; the middle goes.
      expect(text, contains('line 1'));
      expect(text, contains('line 3000'));
      expect(text, isNot(contains('line 1500')));
      expect(text, contains('lines truncated'));
      final logged = result['tool_use_result'] as Map;
      final path = logged['outputFile'] as String;
      expect(path, contains('bao-bash-'));
      // The log holds everything, and Read can page through it.
      final full = File(path).readAsStringSync();
      expect(full, contains('line 1'));
      expect(full, contains('line 1500'));
      expect(full, contains('line 3000'));
      // The note points at Read with offset and limit.
      expect(text, contains(path));
      expect(text, contains('offset'));
      h.model.script.addAll([
        Reply.tool('Read', {
          'file_path': path,
          'offset': 1499,
          'limit': 3,
        }),
        Reply.text('ok'),
      ]);
      await h.turn('page');
      expect('${h.toolResults.last['content']}', contains('line 1500'));
    });

    test('character limit spills the whole output to a file', () async {
      h = await Harness.start(
        environment: {'BASH_MAX_OUTPUT_LENGTH': '1000'},
      );
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'seq 1 500',
          'description': 'Many characters',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('chars');
      final result = h.toolResults.single;
      final text = '${result['content']}';
      expect(text, contains('truncated'));
      final logged = result['tool_use_result'] as Map;
      final path = logged['outputFile'] as String;
      final full = File(path).readAsStringSync();
      expect(full, contains('500'));
      expect(full.length, greaterThan(text.length));
    });

    test('one very long line is cut but fully logged', () async {
      h = await Harness.start();
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': "head -c 5000 /dev/zero | tr '\\0' 'z'",
          'description': 'One long line',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('long');
      final result = h.toolResults.single;
      final text = '${result['content']}';
      expect(text, contains('more characters in this line'));
      final logged = result['tool_use_result'] as Map;
      final full = File(logged['outputFile'] as String).readAsStringSync();
      expect(full, 'z' * 5000);
    });

    test('stderr is limited and logged too', () async {
      h = await Harness.start(
        environment: {'BASH_MAX_OUTPUT_LENGTH': '500'},
      );
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'for i in \$(seq 1 200); do echo "err \$i" >&2; done',
          'description': 'Many error lines',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('err');
      final result = h.toolResults.single;
      expect('${result['content']}', contains('truncated'));
      final logged = result['tool_use_result'] as Map;
      expect(logged['outputFile'], isNotNull);
      expect(
        File(logged['outputFile'] as String).readAsStringSync(),
        contains('err 100'),
      );
    });

    test('Read pages a file with offset and limit', () async {
      h = await Harness.start(
        files: {
          'big.txt': [for (var i = 1; i <= 100; i++) 'row $i'].join('\n'),
        },
      );
      final path = p.join(h.cwd, 'big.txt');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': path, 'offset': 90, 'limit': 5}),
        Reply.text('ok'),
      ]);
      await h.turn('page');
      expect('${h.toolResults.single['content']}', contains('row 90'));
    });
  });
}

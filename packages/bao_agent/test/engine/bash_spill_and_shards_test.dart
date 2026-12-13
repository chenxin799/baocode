import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// Stash #16 AC1: a foreground Bash output over the limit is kept whole
/// in a file (head and tail previewed, the path told), and calls that
/// may run together run in shards of at most the concurrent limit.
void main() {
  late Harness h;

  tearDown(() => h.dispose());

  test('Bash: output under the limit is shown whole, with no file', () async {
    h = await Harness.start(environment: {'BASH_MAX_OUTPUT_LENGTH': '200'});
    h.model.script.addAll([
      Reply.tool('Bash', {'command': 'seq 1 10', 'description': 'Count'}),
      Reply.text('done'),
    ]);
    await h.turn('go');
    final result = h.toolResults.single;
    expect(
      '${result['content']}',
      '1\n2\n3\n4\n5\n6\n7\n8\n9\n10',
    );
    expect((result['tool_use_result'] as Map).containsKey('outputFile'), isFalse);
  });

  test('Bash: output over the limit is written whole to a file, head and '
      'tail previewed, the file readable in sections', () async {
    h = await Harness.start(environment: {'BASH_MAX_OUTPUT_LENGTH': '200'});
    // A marker only the middle holds: an error there must not be lost.
    // stdout runs past the limit too, so both previews cut their middles.
    final command =
        "seq 1 100; seq 1 300 >&2; echo MARKER-ERROR-HERE >&2; "
        "seq 301 600 >&2";
    h.model.script.addAll([
      Reply.tool('Bash', {'command': command, 'description': 'Count'}),
      Reply.text('done'),
    ]);
    await h.turn('go');
    final bashed = h.toolResults.single;
    final content = '${bashed['content']}';
    final result = bashed['tool_use_result'] as Map;
    final outputFile = result['outputFile'] as String?;
    expect(outputFile, isNotNull);
    // Head and tail previewed, the cut marked, the totals and the path told.
    expect(content, startsWith('1\n'));
    expect(content, contains('lines truncated'));
    expect(content, contains('600'));
    expect(content, contains(outputFile));
    expect(content, contains('characters'));
    expect(content, contains('lines) written to:'));
    expect(content, contains('offset and limit'));
    // The middle is not in the answer...
    expect(content, isNot(contains('MARKER-ERROR-HERE')));
    // ...but it is in the file, whole: stdout, then stderr, as shown.
    final whole = File(outputFile!).readAsStringSync();
    expect(whole, contains('MARKER-ERROR-HERE'));
    expect(whole.split('\n').first, '1');
    expect(whole.split('\n').last, '600');
    expect(whole.split('\n'), hasLength(701));

    // The model can read the middle back in sections through Read: point
    // the second call at the spilled file and ask again in a fresh turn.
    h.model.script.addAll([
      Reply.tool('Read', {
        'file_path': outputFile,
        'offset': 400,
        'limit': 3,
      }),
      Reply.text('found it'),
    ]);
    await h.turn('show me the middle');
    final middle = h.toolResults.last;
    expect('${middle['content']}', contains('MARKER-ERROR-HERE'));
  });

  test('Bash: stderr alone over the limit also spills', () async {
    h = await Harness.start(environment: {'BASH_MAX_OUTPUT_LENGTH': '200'});
    h.model.script.addAll([
      Reply.tool('Bash', {
        'command': "echo out >&1; seq 1 500 >&2",
        'description': 'Noisy stderr',
      }),
      Reply.text('done'),
    ]);
    await h.turn('go');
    final result = h.toolResults.single;
    final toolResult = result['tool_use_result'] as Map;
    expect(toolResult['outputFile'], isNotNull);
    final whole = File(toolResult['outputFile'] as String).readAsStringSync();
    expect(whole, startsWith('out\n1\n'));
    expect('${result['content']}', contains('written to:'));
  });

  test('concurrent calls run in shards: at most the limit at once, in '
      'call order, all answered', () async {
    h = await Harness.start(
      environment: {'BAOCODE_MAX_CONCURRENT_TOOLS': '3'},
      errands: (request) =>
          jsonEncode(request.body['messages']).contains('Web page content')
          ? Reply.text('ok')
          : null,
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var inFlight = 0;
    var maxInFlight = 0;
    server.listen((request) async {
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      inFlight--;
      request.response.write('ok');
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}/x';
    h.model.script.addAll([
      Reply.tools([
        for (var i = 0; i < 10; i++)
          ('WebFetch', {'url': '$url?i=$i', 'prompt': 'Say ok'}),
      ]),
      Reply.text('done'),
    ]);
    await h.turn('fetch them all');
    expect(maxInFlight, lessThanOrEqualTo(3));
    expect(maxInFlight, greaterThan(1)); // shards do run together
    final results = h.toolResults;
    expect(results, hasLength(10));
    // Answered in the order called, whatever order they finished in:
    // each fetch answers the same 'ok', so order is checked against the
    // call ids the results carry.
    final calls = [
      for (final m in h.of('assistant'))
        for (final b in (m['message'] as Map)['content'] as List)
          if (b is Map && b['type'] == 'tool_use') '${b['id']}',
    ];
    expect([for (final r in results) '${r['tool_use_id']}'], calls);
    for (final r in results) {
      expect('${r['content']}', 'ok');
    }
  });

  test('an illegal shard limit falls back to the default', () async {
    h = await Harness.start(
      environment: {'BAOCODE_MAX_CONCURRENT_TOOLS': 'nonsense'},
      errands: (request) =>
          jsonEncode(request.body['messages']).contains('Web page content')
          ? Reply.text('ok')
          : null,
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var inFlight = 0;
    var maxInFlight = 0;
    server.listen((request) async {
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      inFlight--;
      request.response.write('ok');
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}/x';
    h.model.script.addAll([
      Reply.tools([
        for (var i = 0; i < 10; i++)
          ('WebFetch', {'url': '$url?i=$i', 'prompt': 'Say ok'}),
      ]),
      Reply.text('done'),
    ]);
    await h.turn('fetch');
    // Default 8: ten fetches at limit 8 peak at most 8, and more than the
    // small limits a bogus value might be misread as.
    expect(maxInFlight, lessThanOrEqualTo(8));
    expect(maxInFlight, greaterThan(2));
    expect(h.toolResults, hasLength(10));
  });

  test('interrupting while shards run answers the unstarted calls as '
      'interrupted and starts no further shard', () async {
    h = await Harness.start(environment: {
      'BAOCODE_MAX_CONCURRENT_TOOLS': '2',
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var hits = 0;
    server.listen((request) async {
      hits++;
      await Future<void>.delayed(const Duration(seconds: 5));
      request.response.write('ok');
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}/x';
    h.model.script.addAll([
      Reply.tools([
        for (var i = 0; i < 6; i++)
          ('WebFetch', {'url': '$url?i=$i', 'prompt': 'Say ok'}),
      ]),
      Reply.text('never'),
    ]);
    final idle = h.nextIdle();
    h.send('fetch');
    // Wait until the first shard is in flight, then interrupt.
    while (hits == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await h.request('interrupt');
    await idle.timeout(const Duration(seconds: 15));
    expect(h.lastResult['subtype'], 'error_during_execution');
    // Only the first shard (2) was ever started.
    expect(hits, lessThanOrEqualTo(2));
    // The next turn goes on from there: every call answered.
    h.model.script
      ..clear()
      ..add(Reply.text('resumed'));
    await h.turn('again');
    final asked = jsonEncode(h.model.turns.last.body['messages']);
    expect(asked, contains('interrupted'));
    expect(h.lastResult['result'], 'resumed');
  });

  test('a hook stopping a shard starts no further shard', () async {
    h = await Harness.start(
      files: {'a.txt': 'a\n', 'b.txt': 'b\n', 'c.txt': 'c\n'},
      environment: {'BAOCODE_MAX_CONCURRENT_TOOLS': '1'},
    );
    final seen = <String>[];
    h.onRequest = (request) async {
      if (request['subtype'] != 'hook_callback') return const {};
      final input = (request['input'] as Map).cast<String, Object?>();
      final path = (input['tool_input'] as Map)['file_path'] as String;
      seen.add(path);
      return {
        'continue': false,
        'stopReason': 'no more reads',
      };
    };
    await h.request('initialize', {
      'hooks': {
        'PreToolUse': [
          {
            'matcher': 'Read',
            'hookCallbackIds': ['before'],
          },
        ],
      },
    });
    h.model.script.addAll([
      Reply.tools([
        ('Read', {'file_path': p.join(h.cwd, 'a.txt')}),
        ('Read', {'file_path': p.join(h.cwd, 'b.txt')}),
        ('Read', {'file_path': p.join(h.cwd, 'c.txt')}),
      ]),
      Reply.text('never'),
    ]);
    await h.turn('read them');
    // The hook stopped the first call: the rest were never weighed.
    expect(seen, hasLength(1));
    expect(seen.single, endsWith('a.txt'));
    // And the conversation is still usable: the unstarted calls are
    // answered as interrupted when the model is next asked.
    h.model.script
      ..clear()
      ..add(Reply.text('resumed'));
    await h.turn('again');
    final asked = jsonEncode(h.model.turns.last.body['messages']);
    expect(asked, contains('[Tool call interrupted: no result]'));
    expect(h.lastResult['result'], 'resumed');
  });
}

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  late Harness h;

  tearDown(() => h.dispose());

  List<Map<String, Object?>> reminders() => [
    for (final m in h.sent)
      if (m['type'] == 'user' &&
          m['isMeta'] == true &&
          jsonEncode(m).contains('<system-reminder>') &&
          jsonEncode(m).contains('Runaway check'))
        m,
  ];

  test('identical failing call N times: tool still runs, one reminder, no stop',
      () async {
    h = await Harness.start();
    final path = p.join(h.cwd, 'missing.txt');
    h.model.script.addAll([
      for (var i = 0; i < 4; i++) Reply.tool('Read', {'file_path': path}),
      Reply.text('done'),
    ]);
    await h.turn('go');

    // Every call was actually executed and answered, none refused.
    expect(h.toolResults.length, 4);
    expect(h.permissionRequests, isEmpty);
    expect(h.lastResult['result'], 'done');

    final notes = reminders();
    expect(notes.length, 1, reason: 'at most one reminder per turn');
    final text = jsonEncode(notes.single);
    final lower = text.toLowerCase();
    expect(text, contains('Runaway check'));
    expect(
      lower.contains('temporary') || text.contains('本轮临时'),
      isTrue,
    );
    expect(lower, contains('do not save'));
    expect(lower, contains('memory'));
    expect(lower, contains('skills'));
  });

  test('below the threshold no reminder is injected', () async {
    h = await Harness.start();
    final path = p.join(h.cwd, 'missing.txt');
    h.model.script.addAll([
      Reply.tool('Read', {'file_path': path}),
      Reply.tool('Read', {'file_path': path}),
      Reply.text('ok'),
    ]);
    await h.turn('go');
    expect(h.toolResults.length, 2);
    expect(reminders(), isEmpty);
  });

  test('state clears at turn end: the next turn starts counting fresh',
      () async {
    h = await Harness.start();
    final path = p.join(h.cwd, 'missing.txt');
    // First turn reaches the threshold and reminds.
    h.model.script.addAll([
      for (var i = 0; i < 3; i++) Reply.tool('Read', {'file_path': path}),
      Reply.text('first'),
    ]);
    await h.turn('one');
    expect(reminders().length, 1);

    // Next turn: a single identical call must not remind from residue.
    h.model.script.addAll([
      Reply.tool('Read', {'file_path': path}),
      Reply.text('second'),
    ]);
    await h.turn('two');
    expect(reminders().length, 1, reason: 'no carry-over into the next turn');
    expect(h.lastResult['result'], 'second');
  });
}

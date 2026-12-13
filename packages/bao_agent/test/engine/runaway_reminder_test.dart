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

  test('A/B batches alternating: one reminder, tools still run', () async {
    h = await Harness.start(files: {'a.txt': 'A', 'b.txt': 'B'});
    // Six alternating batches: check a.txt, edit b.txt, check a.txt, ...
    final aPath = p.join(h.cwd, 'a.txt');
    h.model.script.addAll([
      for (var i = 0; i < 3; i++) ...[
        Reply.tool('Read', {'file_path': aPath}),
        Reply.tool('Bash', {
          'command': 'echo ping',
          'description': 'do real work',
        }),
      ],
      Reply.text('done'),
    ]);
    await h.turn('go');
    expect(h.toolResults.length, 6);
    expect(h.lastResult['result'], 'done');
    final notes = reminders();
    expect(notes, isNotEmpty, reason: 'a repeated pattern warns the model');
    expect(notes.length, lessThanOrEqualTo(1), reason: 'one per turn');
    final text = jsonEncode(notes.first);
    expect(text, contains('Runaway check'));
    expect(text.toLowerCase(), contains('do not save'));
  });

  test('polling the same task: reminder, but the tool still runs', () async {
    h = await Harness.start();
    // TaskOutput is not offered by this build, so the call fails — the same
    // way every time. The progress streak is what crosses.
    h.model.script.addAll([
      for (var i = 0; i < 3; i++)
        Reply.tool('TaskOutput', {'task_id': 't1', 'i': i}),
      Reply.text('done'),
    ]);
    await h.turn('go');
    expect(h.toolResults.length, 3);
    expect(h.permissionRequests, isEmpty);
    expect(h.lastResult['result'], 'done');
    final notes = reminders();
    expect(notes.length, 1);
    final text = jsonEncode(notes.single);
    expect(text, contains('Runaway check'));
    expect(
      text.contains('same progress') ||
          text.contains('wait or status check') ||
          text.contains('same kind of error'),
      isTrue,
    );
    expect(text.toLowerCase(), contains('do not save'));
  });

  test('Bash wait commands that pile up remind once', () async {
    h = await Harness.start();
    h.model.script.addAll([
      for (var i = 0; i < 3; i++)
        Reply.tool('Bash', {'command': 'sleep 1', 'description': 'wait'}),
      Reply.text('done'),
    ]);
    await h.turn('go');
    expect(h.toolResults.length, 3);
    expect(h.lastResult['result'], 'done');
    final notes = reminders();
    expect(notes.length, 1);
    final text = jsonEncode(notes.single).toLowerCase();
    expect(text, contains('do not save'));
    expect(
      text.contains('wait or status check') ||
          text.contains('same progress') ||
          text.contains('same tool'),
      isTrue,
    );
  });

  test('unchanged tool output repeats: one reminder, nothing blocked',
      () async {
    h = await Harness.start(files: {'keep.txt': 'same'});
    h.model.script.addAll([
      for (var i = 0; i < 3; i++)
        Reply.tool('Bash', {
          'command': 'wc -c keep.txt',
          'description': 'check file size',
        }),
      Reply.text('done'),
    ]);
    await h.turn('go');
    expect(h.toolResults.length, 3);
    expect(h.lastResult['result'], 'done');
    final notes = reminders();
    expect(notes.length, 1);
    expect(jsonEncode(notes.single), contains('Runaway check'));
    expect(jsonEncode(notes.single).toLowerCase(), contains('do not save'));
  });

}

import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/compaction.dart';
import 'package:bao_agent/src/engine/history_reduction.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// The compaction ladder: on a too-long prompt the summary ask first
/// retries with old tool results placeholdered (`hall`), then with media
/// removed too (`hvideo`), and only then drops the oldest fifth of the
/// history — the persistent messages never touched along the way.
void main() {
  late Harness h;

  tearDown(() => h.dispose());

  const tooLong = ApiError('prompt is too long', status: 400);
  const imageData = 'IMGDATA-LADDER';

  Map<String, Object?> imageBlock(String data) => {
    'type': 'image',
    'source': {'type': 'base64', 'media_type': 'image/png', 'data': data},
  };

  List<ModelRequest> compactionRequests() => h.model.requests
      .where(
        (r) =>
            jsonEncode(r.body['system']).contains('summary of a conversation'),
      )
      .toList();

  String sent(int attempt) => jsonEncode(compactionRequests()[attempt].body);

  Future<void> compact() => Compaction(
    h.engine.session,
  ).compact(h.engine.session.store, trigger: 'manual', cancel: CancelToken());

  /// A tool result worth placeholdering and a picture worth removing.
  Future<void> seedHistory() async {
    h = await Harness.start(
      files: {'big.txt': 'UNIQUEBIGMARKER\n' * 300},
    );
    h.model.script.addAll([
      Reply.tool('Read', {'file_path': p.join(h.cwd, 'big.txt')}),
      Reply.text('read it'),
    ]);
    await h.turn('read the big file');
    h.model.script.add(Reply.text('seen'));
    await h.turn('look at this', blocks: [imageBlock(imageData)]);
  }

  test('hall suffices: the retry placeholders old tool results', () async {
    await seedHistory();
    h.model.script.addAll([
      Reply.failing(tooLong),
      Reply.text('<summary>Work so far.</summary>'),
    ]);

    await compact();

    expect(compactionRequests(), hasLength(2));
    expect(sent(0), contains('UNIQUEBIGMARKER'));
    expect(sent(0), isNot(contains(toolResultRemovedPlaceholder)));
    expect(sent(0), contains(imageData));
    // The retry is isolated, its history reduced rather than shared.
    expect(compactionRequests()[1].body['tools'], isNull);
    expect(sent(1), contains(toolResultRemovedPlaceholder));
    expect(sent(1), isNot(contains('UNIQUEBIGMARKER')));
    // Hall leaves the picture alone: that is hvideo's job.
    expect(sent(1), contains(imageData));
    expect(sent(1), isNot(contains(mediaRemovedPlaceholder)));
    // The persistent history still holds the result and the picture: the
    // session file is untouched by the reduced asks.
    final kept = File(h.sessionFile).readAsStringSync();
    expect(kept, contains('UNIQUEBIGMARKER'));
    expect(kept, contains(imageData));
  });

  test('hvideo next: media goes only after hall was not enough', () async {
    await seedHistory();
    h.model.script.addAll([
      Reply.failing(tooLong),
      Reply.failing(tooLong),
      Reply.text('<summary>Work so far.</summary>'),
    ]);

    await compact();

    expect(compactionRequests(), hasLength(3));
    expect(sent(1), contains(toolResultRemovedPlaceholder));
    expect(sent(1), contains(imageData));
    expect(sent(2), contains(toolResultRemovedPlaceholder));
    expect(sent(2), contains(mediaRemovedPlaceholder));
    expect(sent(2), isNot(contains(imageData)));
    expect(sent(2), isNot(contains('UNIQUEBIGMARKER')));
    // Nothing was truncated to get there: the first user turn is present.
    expect(sent(2), contains('read the big file'));
    expect(sent(2), contains('look at this'));
  });

  /// Ten settled messages in the store, markers at every user turn. The
  /// store only exists once the engine has started, so seed it after a
  /// first turn — whose messages are cleared away again first.
  Future<void> seedStore() async {
    h.model.script.add(Reply.text('warm-up'));
    await h.turn('warm up');
    h.engine.session.store.chain.clear();
    final store = h.engine.session.store;
    void userMsg(List<Map<String, Object?>> blocks) => store.append({
      'type': 'user',
      'message': {'role': 'user', 'content': blocks},
    });
    void assistantMsg(List<Map<String, Object?>> blocks) => store.append({
      'type': 'assistant',
      'message': {'role': 'assistant', 'content': blocks},
    });

    userMsg([
      imageBlock(imageData),
      {'type': 'text', 'text': 'FIRSTONLYMARKER'},
    ]);
    assistantMsg([
      {
        'type': 'tool_use',
        'id': 'call-long',
        'name': 'Read',
        'input': <String, Object?>{},
      },
    ]);
    userMsg([
      {
        'type': 'tool_result',
        'tool_use_id': 'call-long',
        'content': 'LONGRESULTMARKER ${'z' * 1000}',
      },
      {'type': 'text', 'text': 'result-note'},
    ]);
    assistantMsg([
      {'type': 'text', 'text': 'answer-one'},
    ]);
    for (final marker in [
      'SECONDONLYMARKER',
      'THIRDONLYMARKER',
      'FOURTHONLYMARKER',
    ]) {
      userMsg([
        {'type': 'text', 'text': marker},
      ]);
      assistantMsg([
        {'type': 'text', 'text': 'answer-$marker'},
      ]);
    }
  }

  test('still too long: the oldest fifth goes, round by round', () async {
    h = await Harness.start();
    await seedStore();
    h.model.script.addAll([
      Reply.failing(tooLong),
      Reply.failing(tooLong),
      Reply.failing(tooLong),
      Reply.failing(tooLong),
      Reply.failing(tooLong),
      Reply.text('<summary>Later part.</summary>'),
    ]);

    await compact();

    // h0, hall, hvideo, then three truncations before it fits.
    expect(compactionRequests(), hasLength(6));
    expect(sent(2), contains('FIRSTONLYMARKER'));
    expect(sent(2), contains(mediaRemovedPlaceholder));
    expect(sent(2), isNot(contains(imageData)));
    // First truncation starts at the tool result's message; its call is
    // gone, so the result is refused and only its note rides along.
    expect(sent(3), isNot(contains('FIRSTONLYMARKER')));
    expect(sent(3), contains('result-note'));
    expect(sent(3), isNot(contains(toolResultRemovedPlaceholder)));
    expect(sent(3), contains('SECONDONLYMARKER'));
    // Later truncations keep dropping from the head, media already gone.
    expect(sent(4), isNot(contains('result-note')));
    expect(sent(4), contains('SECONDONLYMARKER'));
    expect(sent(5), isNot(contains('SECONDONLYMARKER')));
    expect(sent(5), contains('THIRDONLYMARKER'));
    // The store itself was never reduced or truncated: its file still
    // holds every seeded message (apiMessages now stops at the summary).
    final kept = File(h.sessionFile).readAsStringSync();
    expect(kept, contains('FIRSTONLYMARKER'));
    expect(kept, contains(imageData));
    expect(kept, contains('LONGRESULTMARKER'));
  });

  test('the ladder ends: every stage refused writes no boundary', () async {
    h = await Harness.start();
    await seedStore();
    h.model.script.addAll([
      for (var i = 0; i < 7; i++) Reply.failing(tooLong),
    ]);

    ApiError? thrown;
    try {
      await compact();
    } on ApiError catch (error) {
      thrown = error;
    }

    expect(thrown, same(tooLong));
    // h0 + hall + hvideo + four truncations, then it gives up.
    expect(compactionRequests(), hasLength(7));
    final lines = File(h.sessionFile).readAsLinesSync();
    expect(lines.join('\n'), isNot(contains('compact_boundary')));
    expect(lines.join('\n'), isNot(contains('isCompactSummary')));
  });
}

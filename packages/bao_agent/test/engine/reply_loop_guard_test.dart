import 'dart:convert';
import 'dart:math';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/reply_loop_guard.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

Map<String, Object?> thinkingDelta(String text) => {
  'type': 'content_block_delta',
  'index': 0,
  'delta': {'type': 'thinking_delta', 'thinking': text},
};

Map<String, Object?> textDelta(String text) => {
  'type': 'content_block_delta',
  'index': 0,
  'delta': {'type': 'text_delta', 'text': text},
};

/// Feeds [text] to [guard] in pieces of 37 characters (as [delta] makes
/// them events); the first trip, if any.
ReplyLoopTrip? feed(
  ReplyLoopGuard guard,
  String text, {
  Map<String, Object?> Function(String) delta = textDelta,
}) {
  for (var i = 0; i < text.length; i += 37) {
    final trip = guard.feed(delta(text.substring(i, min(i + 37, text.length))));
    if (trip != null) return trip;
  }
  return null;
}

ReplyLoopTrip? feedText(ReplyLoopGuard guard, String text) => feed(guard, text);

ReplyLoopTrip? feedThinking(ReplyLoopGuard guard, String text) =>
    feed(guard, text, delta: thinkingDelta);

void main() {
  group('the guard', () {
    test('a text that repeats its lines is a loop', () {
      final trip = feedText(ReplyLoopGuard(), 'Now.\n' * 400);
      expect(trip, isNotNull);
      expect(trip!.thinking, isFalse);
      expect(trip.runOn, isFalse);
      expect(trip.window, loopWindow);
      expect(trip.units, ['Now.']);
    });

    test('a few sentences over and over on one line is a loop', () {
      final trip = feedText(
        ReplyLoopGuard(),
        'Let me write. OK. Go. Writing. ' * 200,
      );
      expect(trip, isNotNull);
      expect(trip!.units, containsAll(['Let me write.', 'OK.', 'Go.']));
    });

    test('thinking that repeats is a loop of the thinking', () {
      final trip = feedThinking(ReplyLoopGuard(), 'Writing.\nGo.\n' * 300);
      expect(trip, isNotNull);
      expect(trip!.thinking, isTrue);
      expect(replyLoopMessage(trip), contains('thinking'));
    });

    test('thinking and text are counted apart', () {
      final guard = ReplyLoopGuard();
      // Each channel stays under the window: together they would be over.
      expect(feedThinking(guard, 'Hmm.\n' * 200), isNull);
      expect(feedText(guard, 'Hmm.\n' * 200), isNull);
      // More of the thinking trips it, as thinking.
      expect(feedThinking(guard, 'Hmm.\n' * 100)?.thinking, isTrue);
      expect(feedText(ReplyLoopGuard(), 'Hmm.\n' * 300)?.thinking, isFalse);
    });

    test('an emoji over and over is a loop', () {
      final trip = feedText(ReplyLoopGuard(), '🤯\n' * 400);
      expect(trip, isNotNull);
      expect(trip!.units, ['🤯']);
    });

    test('a loop with no break is read once its unit is long', () {
      final trip = feedText(ReplyLoopGuard(), 'mcp ' * 4000);
      expect(trip, isNotNull);
      expect(trip!.runOn, isTrue);
      expect(trip.window, 3 * 4096);
      expect(trip.units, ['mcp mcp mcp']);
      expect(replyLoopMessage(trip), contains('without a break'));
    });

    test('a run of emoji with no break is a loop', () {
      final trip = feedText(ReplyLoopGuard(), '🤯' * 7000);
      expect(trip, isNotNull);
      expect(trip!.runOn, isTrue);
    });

    test('a run of a few different words with no break is a loop', () {
      // Not a fixed cycle: those are read as one piece repeated.
      final random = Random(3);
      final trip = feedText(
        ReplyLoopGuard(),
        List.generate(
          9000,
          (_) => ['now', 'go', 'ok'][random.nextInt(3)],
        ).join(' '),
      );
      expect(trip, isNotNull);
      expect(trip!.runOn, isTrue);
      expect(trip.units, containsAll(['now', 'go', 'ok']));
    });

    test('marks alone are a loop only when one short piece repeats', () {
      expect(feedText(ReplyLoopGuard(), '>' * 13000)?.runOn, isTrue);
      expect(feedText(ReplyLoopGuard(), '✗ ' * 7000)?.runOn, isTrue);
      // A long line of a few marks that does not repeat (a Brainfuck
      // program, Morse code) is an answer.
      final random = Random(7);
      const marks = '+-<>[].,';
      final program = List.generate(
        14000,
        (_) => marks[random.nextInt(marks.length)],
      ).join();
      expect(feedText(ReplyLoopGuard(), program), isNull);
    });

    test('code, a table and a list do not trip it', () {
      final code = [
        for (var i = 0; i < 1500; i++) 'final value$i = compute($i, $i * 2);',
        for (var i = 0; i < 600; i++) ...['}', '  ', '-----', '0x00ff$i'],
      ].join('\n');
      expect(feedText(ReplyLoopGuard(), code), isNull);

      final table = [
        '| name | size | note |',
        '|------|------|------|',
        for (var i = 0; i < 1500; i++) '| file$i.dart | $i | row number $i |',
      ].join('\n');
      expect(feedText(ReplyLoopGuard(), table), isNull);

      final list = [
        for (var i = 0; i < 1500; i++) '${i + 1}. step $i of the plan',
        for (var i = 0; i < 1500; i++) '- item $i',
      ].join('\n');
      expect(feedText(ReplyLoopGuard(), list), isNull);
    });

    test('lines with no word or emoji in them are not counted', () {
      final structure = [
        for (var i = 0; i < 2000; i++) ...[
          '{',
          '}',
          '=====',
          'deadbeef$i',
          '12',
        ],
      ].join('\n');
      expect(feedText(ReplyLoopGuard(), structure), isNull);
    });

    test('prose, and a short repetition, are not a loop', () {
      final prose = [
        for (var i = 0; i < 600; i++)
          'Sentence number $i says something different about topic${i * 7}.',
      ].join(' ');
      expect(feedText(ReplyLoopGuard(), prose), isNull);
      // Under the window, however much repeats.
      expect(feedText(ReplyLoopGuard(), 'Ok.\n' * 200), isNull);
      // More different lines than the limit, over and over: ordinary
      // repetitive output.
      final rotating = [
        for (var i = 0; i < 600; i++)
          'Line ${String.fromCharCode(97 + i % 20)}.',
      ].join('\n');
      expect(feedText(ReplyLoopGuard(), rotating), isNull);
    });

    test('a long line with many different words is not a run-on loop', () {
      final words = List.generate(
        1500,
        (i) => 'word${String.fromCharCode(97 + i % 26)}${i % 97}',
      );
      expect(feedText(ReplyLoopGuard(), words.join(' ')), isNull);
    });

    test('spoke: text or a tool call, not thinking or blanks', () {
      final guard = ReplyLoopGuard();
      guard.feed(thinkingDelta('hmm'));
      expect(guard.spoke, isFalse);
      guard.feed(textDelta(' \n '));
      expect(guard.spoke, isFalse);
      guard.feed(textDelta('hi'));
      expect(guard.spoke, isTrue);

      final calling = ReplyLoopGuard();
      calling.feed({
        'type': 'content_block_start',
        'index': 1,
        'content_block': {'type': 'tool_use', 'id': 't', 'name': 'Read'},
      });
      expect(calling.spoke, isTrue);

      final thinking = ReplyLoopGuard();
      thinking.feed({
        'type': 'content_block_start',
        'index': 0,
        'content_block': {'type': 'thinking', 'thinking': ''},
      });
      expect(thinking.spoke, isFalse);
    });

    test('its message quotes at most a few short units', () {
      final trip = ReplyLoopTrip(
        thinking: false,
        units: [for (var i = 0; i < 9; i++) 'unit$i'],
        window: loopWindow,
        runOn: false,
      );
      final message = replyLoopMessage(trip);
      expect(message, contains('"unit5"'));
      expect(message, isNot(contains('unit6')));
      expect(message, contains('...'));
    });
  });

  group('a reply in a loop, in a turn', () {
    late Harness h;

    tearDown(() => h.dispose());

    String requestText(ModelRequest request) =>
        jsonEncode(request.body['messages']);

    test(
      'text in a loop ends the turn with an error, not asked again',
      () async {
        h = await Harness.start(
          script: [Reply.text('Now.\n' * 400), Reply.text('never asked')],
        );
        await h.turn('write it');
        expect(h.lastResult['is_error'], isTrue);
        expect(h.lastResult['result'], contains('stuck in a loop'));
        expect(h.lastResult['result'], contains('"Now."'));
        expect(h.model.turns, hasLength(1));
        expect(h.model.script, hasLength(1));
      },
    );

    test('what was kept of the looping answer is gone with it', () async {
      h = await Harness.start(
        files: {'a.txt': 'hello'},
        script: [
          Reply([
            {'type': 'thinking', 'thinking': 'a private plan'},
            {
              'type': 'tool_use',
              'id': 'toolu_orphan',
              'name': 'Read',
              'input': {'file_path': 'a.txt'},
            },
            {'type': 'text', 'text': 'Go.\n' * 400},
          ], stopReason: 'tool_use'),
          Reply.text('fine'),
        ],
      );
      await h.turn('first');
      expect(h.lastResult['is_error'], isTrue);
      expect(h.lastResult['result'], contains('stuck in a loop'));
      // The call it had begun was never run.
      expect(h.toolResults, isEmpty);

      await h.turn('second');
      expect(h.lastResult['is_error'], isFalse);
      expect(h.lastResult['result'], 'fine');
      final sent = requestText(h.model.turns.last);
      expect(sent, isNot(contains('toolu_orphan')));
      expect(sent, isNot(contains('a private plan')));
      expect(sent, isNot(contains('"tool_use"')));
    });

    test('thinking in a loop before anything is said is asked again', () async {
      h = await Harness.start(
        script: [
          Reply([
            {'type': 'thinking', 'thinking': 'Writing.\nGo.\n' * 300},
          ]),
          Reply.text('recovered'),
        ],
      );
      await h.turn('write it');
      expect(h.lastResult['is_error'], isFalse);
      expect(h.lastResult['result'], 'recovered');
      expect(h.model.turns, hasLength(2));
      expect(requestText(h.model.turns.last), isNot(contains('Writing.')));
    });

    test('it is asked again once only', () async {
      h = await Harness.start(
        script: [
          for (var i = 0; i < 3; i++)
            Reply([
              {'type': 'thinking', 'thinking': 'Writing.\nGo.\n' * 300},
            ]),
        ],
      );
      await h.turn('write it');
      expect(h.lastResult['is_error'], isTrue);
      expect(h.lastResult['result'], contains('thinking was stuck in a loop'));
      expect(h.model.turns, hasLength(2));
      expect(h.model.script, hasLength(1));
    });

    test(
      'thinking in a loop after the reply spoke is not asked again',
      () async {
        h = await Harness.start(
          script: [
            Reply([
              {'type': 'text', 'text': 'Starting now.'},
              {'type': 'thinking', 'thinking': 'Writing.\nGo.\n' * 300},
            ]),
            Reply.text('after'),
          ],
        );
        await h.turn('write it');
        expect(h.lastResult['is_error'], isTrue);
        expect(h.lastResult['result'], contains('stuck in a loop'));
        expect(h.model.turns, hasLength(1));
        // The text it said before is void with the rest of that answer.
        await h.turn('again');
        expect(h.lastResult['result'], 'after');
        expect(
          requestText(h.model.turns.last),
          isNot(contains('Starting now.')),
        );
      },
    );
  });
}

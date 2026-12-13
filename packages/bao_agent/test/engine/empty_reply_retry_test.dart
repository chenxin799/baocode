import 'dart:convert';

import 'package:bao_agent/bao_agent.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

/// What a relay that lost the answer reports: no token counted at all.
const _none = {
  'input_tokens': 0,
  'cache_creation_input_tokens': 0,
  'cache_read_input_tokens': 0,
  'output_tokens': 0,
};

Reply lost() => Reply(const [], usage: _none);

Reply thoughtOnly(String thinking, {Map<String, Object?>? usage}) => Reply([
  {'type': 'thinking', 'thinking': thinking},
], usage: usage);

void main() {
  late Harness h;

  tearDown(() => h.dispose());

  String requestText(ModelRequest request) =>
      jsonEncode(request.body['messages']);

  bool warned() => h
      .of('system', 'informational')
      .any((m) => '${m['content']}'.contains('answered with nothing'));

  group('a reply with no tokens counted and nothing in it', () {
    test('is asked again, and the second answer is the turn\'s', () async {
      h = await Harness.start(script: [lost(), Reply.text('back')]);
      await h.turn('hello');
      expect(h.lastResult['is_error'], isFalse);
      expect(h.lastResult['result'], 'back');
      expect(h.model.turns, hasLength(2));
      expect(warned(), isFalse);
    });

    test('is asked again twice, and the third answer is the turn\'s', () async {
      h = await Harness.start(script: [lost(), lost(), Reply.text('back')]);
      await h.turn('hello');
      expect(h.lastResult['result'], 'back');
      expect(h.model.turns, hasLength(3));
      expect(warned(), isFalse);
    });

    test('ends the turn as it is once the retries are spent', () async {
      h = await Harness.start(
        script: [lost(), lost(), lost(), Reply.text('never asked')],
      );
      await h.turn('hello');
      // Two retries, three requests; the empty answer is the turn's, not a
      // crash and not an error.
      expect(h.model.turns, hasLength(3));
      expect(h.model.script, hasLength(1));
      expect(h.lastResult['is_error'], isFalse);
      expect(h.lastResult['subtype'], 'success');
      expect(warned(), isTrue);
      // The conversation is not left broken: the next turn goes on.
      await h.turn('again');
      expect(h.lastResult['result'], 'never asked');
    });
  });

  group('a reply that only thought', () {
    test('is asked again, its thinking gone from the conversation', () async {
      h = await Harness.start(
        script: [thoughtOnly('secret musings'), Reply.text('answer')],
      );
      await h.turn('hello');
      expect(h.lastResult['is_error'], isFalse);
      expect(h.lastResult['result'], 'answer');
      expect(h.model.turns, hasLength(2));
      expect(requestText(h.model.turns.first), isNot(contains('secret')));
      expect(requestText(h.model.turns.last), isNot(contains('secret')));
      // Nor does it come back later.
      await h.turn('and then');
      expect(requestText(h.model.turns.last), isNot(contains('secret')));
    });

    test('with tokens counted is asked again all the same', () async {
      // A thinking block is no answer, whatever the API counted for it.
      h = await Harness.start(
        script: [
          thoughtOnly(
            'musing one',
            usage: {'input_tokens': 5000, 'output_tokens': 300},
          ),
          thoughtOnly('musing two'),
          Reply.text('answer'),
        ],
      );
      await h.turn('hello');
      expect(h.lastResult['result'], 'answer');
      expect(h.model.turns, hasLength(3));
      expect(requestText(h.model.turns.last), isNot(contains('musing')));
    });

    test('redacted thinking only is asked again too', () async {
      h = await Harness.start(
        script: [
          Reply([
            {'type': 'redacted_thinking', 'data': 'opaque-blob'},
          ]),
          Reply.text('answer'),
        ],
      );
      await h.turn('hello');
      expect(h.lastResult['result'], 'answer');
      expect(h.model.turns, hasLength(2));
      expect(requestText(h.model.turns.last), isNot(contains('opaque-blob')));
    });

    test('ends the turn once the retries are spent, nothing lost', () async {
      h = await Harness.start(
        script: [
          thoughtOnly('one'),
          thoughtOnly('two'),
          thoughtOnly('three'),
          Reply.text('never asked'),
        ],
      );
      await h.turn('hello');
      expect(h.model.turns, hasLength(3));
      expect(h.model.script, hasLength(1));
      expect(h.lastResult['is_error'], isFalse);
      expect(warned(), isTrue);
      // The earlier tries were rewound: only the last one's thinking is
      // kept, as it was written.
      await h.turn('again');
      final sent = requestText(h.model.turns.last);
      expect(sent, isNot(contains('"one"')));
      expect(sent, isNot(contains('"two"')));
    });
  });

  group('an empty reply that is the model\'s answer', () {
    test(
      'a turn ended with nothing more to say after a tool is kept',
      () async {
        h = await Harness.start(files: {'a.txt': 'hello'});
        h.model.script.addAll([
          Reply.tool('Read', {'file_path': '${h.cwd}/a.txt'}),
          // The API counted the prompt it read and said nothing more: the
          // default usage of a fake reply, as a real one has.
          Reply(const []),
          Reply.text('never asked'),
        ]);
        await h.turn('read it');
        expect(h.lastResult['is_error'], isFalse);
        expect(h.model.turns, hasLength(2));
        expect(h.model.script, hasLength(1));
        expect(warned(), isFalse);
        expect(h.toolResults, hasLength(1));
      },
    );

    test('with only cached tokens counted it is the answer too', () async {
      h = await Harness.start(
        script: [
          Reply(
            const [],
            usage: {
              'input_tokens': 0,
              'cache_read_input_tokens': 4000,
              'cache_creation_input_tokens': 0,
              'output_tokens': 0,
            },
          ),
          Reply.text('never asked'),
        ],
      );
      await h.turn('hello');
      expect(h.model.turns, hasLength(1));
      expect(h.model.script, hasLength(1));
    });

    test('one that stopped for another reason is not asked again', () async {
      h = await Harness.start(
        script: [
          Reply(const [], usage: _none, stopReason: 'max_tokens'),
          Reply.text('never asked'),
        ],
      );
      await h.turn('hello');
      expect(h.model.turns, hasLength(1));
    });

    test('text, even short, is the answer', () async {
      h = await Harness.start(
        script: [
          Reply([
            {'type': 'thinking', 'thinking': 'hm'},
            {'type': 'text', 'text': 'ok'},
          ], usage: _none),
          Reply.text('never asked'),
        ],
      );
      await h.turn('hello');
      expect(h.lastResult['result'], 'ok');
      expect(h.model.turns, hasLength(1));
    });

    test('blank text with no tokens counted is empty', () async {
      h = await Harness.start(
        script: [
          Reply([
            {'type': 'text', 'text': ' \n '},
          ], usage: _none),
          Reply.text('back'),
        ],
      );
      await h.turn('hello');
      expect(h.lastResult['result'], 'back');
      expect(h.model.turns, hasLength(2));
    });
  });
}

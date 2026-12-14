import 'dart:convert';

import 'package:bao_agent/src/engine/history_reduction.dart';
import 'package:flutter_test/flutter_test.dart';

/// History settling and the hall/hvideo placeholder down-sampling a
/// too-long compaction prompt falls back through before any history is
/// dropped: pairing repaired, old results and media replaced, and the
/// messages given never touched.
void main() {
  Map<String, Object?> textBlock(String text) => {
    'type': 'text',
    'text': text,
  };

  Map<String, Object?> toolUseBlock(String id) => {
    'type': 'tool_use',
    'id': id,
    'name': 'Read',
    'input': <String, Object?>{},
  };

  Map<String, Object?> toolResultBlock(
    String id,
    Object? content, {
    bool? isError,
  }) => {
    'type': 'tool_result',
    'tool_use_id': id,
    'content': content,
    'is_error': ?isError,
  };

  Map<String, Object?> user(List<Map<String, Object?>> blocks) => {
    'role': 'user',
    'content': blocks,
  };

  Map<String, Object?> assistant(List<Map<String, Object?>> blocks) => {
    'role': 'assistant',
    'content': blocks,
  };

  Map<String, Object?> imageBlock(String data) => {
    'type': 'image',
    'source': {'type': 'base64', 'media_type': 'image/png', 'data': data},
  };

  List<Map<String, Object?>> blocksOf(Map<String, Object?> message) =>
      (message['content'] as List).cast<Map<String, Object?>>();

  /// The shape the API takes: from the user, roles alternating, nothing
  /// empty, every call answered first in the next message, in call order.
  void expectSettled(List<Map<String, Object?>> messages) {
    if (messages.isEmpty) return;
    expect(messages.first['role'], 'user');
    for (var i = 0; i < messages.length; i++) {
      final message = messages[i];
      if (i > 0) expect(message['role'], isNot(messages[i - 1]['role']));
      final blocks = blocksOf(message);
      expect(blocks, isNotEmpty);
      final calls = [
        for (final block in blocks)
          if (block['type'] == 'tool_use') '${block['id']}',
      ];
      if (message['role'] == 'assistant' && calls.isNotEmpty) {
        expect(i + 1, lessThan(messages.length));
        expect(messages[i + 1]['role'], 'user');
      }
      if (message['role'] != 'user') continue;
      final before = i > 0 ? messages[i - 1] : null;
      final expected = before == null
          ? const <String>[]
          : [
              for (final block in blocksOf(before))
                if (block['type'] == 'tool_use') '${block['id']}',
            ];
      final results = [
        for (final block in blocks)
          if (block['type'] == 'tool_result') '${block['tool_use_id']}',
      ];
      expect(results, expected);
      final firstOther = blocks.indexWhere((b) => b['type'] != 'tool_result');
      if (firstOther >= 0) {
        expect(
          blocks.skip(firstOther).where((b) => b['type'] == 'tool_result'),
          isEmpty,
        );
      }
    }
  }

  group('repairToolRounds', () {
    test('merges neighbours, drops blanks and leads with the user', () {
      final repaired = repairToolRounds([
        assistant([textBlock('too early')]),
        user([textBlock('   ')]),
        {
          'role': 'user',
          'content': 'first',
        },
        user([textBlock('second')]),
        assistant([textBlock('a1')]),
        {
          'role': 'assistant',
          'content': 'a2',
        },
        user([]),
      ]);

      expectSettled(repaired);
      expect([for (final m in repaired) m['role']], ['user', 'assistant']);
      expect(blocksOf(repaired[0]), [textBlock('first'), textBlock('second')]);
      expect(blocksOf(repaired[1]), [textBlock('a1'), textBlock('a2')]);
    });

    test('drops orphan results and placeholders unanswered calls', () {
      final repaired = repairToolRounds([
        user([textBlock('go')]),
        assistant([toolUseBlock('call1'), toolUseBlock('call2')]),
        user([
          toolResultBlock('nope', 'orphan'),
          textBlock('next'),
          toolResultBlock('call1', 'done'),
        ]),
        assistant([toolUseBlock('call3')]),
      ]);

      expectSettled(repaired);
      // The trailing unanswered call gets its placeholder message too.
      expect(repaired, hasLength(5));
      final answered = blocksOf(repaired[2]);
      expect(answered[0], toolResultBlock('call1', 'done'));
      expect(
        answered[1],
        toolResultBlock(
          'call2',
          interruptedToolResultPlaceholder,
          isError: true,
        ),
      );
      expect(answered[2], textBlock('next'));
      expect(
        blocksOf(repaired[4]),
        [
          toolResultBlock(
            'call3',
            interruptedToolResultPlaceholder,
            isError: true,
          ),
        ],
      );
      expect(jsonEncode(repaired), isNot(contains('orphan')));
    });

    test('keeps one result per call and one call per id', () {
      final repaired = repairToolRounds([
        user([textBlock('go')]),
        assistant([toolUseBlock('call1'), toolUseBlock('call1')]),
        user([
          toolResultBlock('call1', 'first'),
          toolResultBlock('call1', 'second'),
        ]),
      ]);

      expectSettled(repaired);
      expect(blocksOf(repaired[1]), [toolUseBlock('call1')]);
      expect(blocksOf(repaired[2]), [toolResultBlock('call1', 'first')]);
    });

    test('a head holding only orphan results leaves the next user first', () {
      final repaired = repairToolRounds([
        user([toolResultBlock('ghost', 'boo')]),
        assistant([toolUseBlock('call1')]),
        user([toolResultBlock('call1', 'late'), textBlock('real')]),
      ]);

      expectSettled(repaired);
      expect(repaired, [
        user([textBlock('real')]),
      ]);
    });

    test('empty and answer-only histories settle to nothing', () {
      expect(repairToolRounds(const []), isEmpty);
      expect(repairToolRounds([
        assistant([textBlock('nobody asked')]),
      ]), isEmpty);
    });

    test('the messages given are not touched', () {
      final original = [
        user([textBlock('go')]),
        assistant([toolUseBlock('call1')]),
        user([
          toolResultBlock('call1', [
            {'type': 'text', 'text': 'x' * 100},
            imageBlock('DATA'),
          ]),
        ]),
      ];
      final before = jsonEncode(original);

      final repaired = repairToolRounds(original);
      final hall = reduceAllToolResults(original);
      final hvideo = reduceMediaBlocks(original);

      expect(jsonEncode(original), before);
      // And the copies are copies: writing into one leaves the input be.
      blocksOf(hall[2]).first['content'] = 'changed';
      blocksOf(repaired[2]).clear();
      expect(blocksOf(hvideo[2]), isNotEmpty);
      expect(jsonEncode(original), before);
    });
  });

  group('reduceAllToolResults (hall)', () {
    test('replaces old result bodies, keeps ids, flags and short results', () {
      final hall = reduceAllToolResults([
        user([textBlock('go')]),
        assistant([toolUseBlock('call1'), toolUseBlock('call2')]),
        user([
          toolResultBlock('call1', 'x' * 200, isError: true),
          toolResultBlock('call2', 'ok'),
        ]),
        assistant([textBlock('done')]),
      ]);

      expectSettled(hall);
      final results = blocksOf(hall[2]);
      expect(
        results[0],
        toolResultBlock('call1', toolResultRemovedPlaceholder, isError: true),
      );
      expect(results[1], toolResultBlock('call2', 'ok'));
      // Results already at the placeholder stay byte for byte, in either
      // the string or the one-text-block form.
      final again = reduceAllToolResults([
        user([textBlock('go')]),
        assistant([toolUseBlock('call1'), toolUseBlock('call2')]),
        user([
          toolResultBlock('call1', toolResultRemovedPlaceholder),
          toolResultBlock('call2', [
            {'type': 'text', 'text': toolResultRemovedPlaceholder},
          ]),
        ]),
      ]);
      expect(blocksOf(again[2])[0]['content'], toolResultRemovedPlaceholder);
      expect(blocksOf(again[2])[1]['content'], [
        {'type': 'text', 'text': toolResultRemovedPlaceholder},
      ]);
    });

    test('a list-bodied result is replaced whole, and hall is idempotent', () {
      final messages = [
        user([textBlock('go')]),
        assistant([toolUseBlock('call1')]),
        user([
          toolResultBlock('call1', [
            {'type': 'text', 'text': 'y' * 100},
            imageBlock('DATA'),
          ]),
        ]),
      ];

      final hall = reduceAllToolResults(messages);
      expectSettled(hall);
      expect(
        blocksOf(hall[2]).single['content'],
        toolResultRemovedPlaceholder,
      );
      expect(jsonEncode(reduceAllToolResults(hall)), jsonEncode(hall));
    });
  });

  group('reduceMediaBlocks (hvideo)', () {
    test('replaces image and document blocks, at hall as well', () {
      final hvideo = reduceMediaBlocks([
        user([
          imageBlock('IMGDATA'),
          {'type': 'document', 'source': {'type': 'base64', 'data': 'PDFDATA'}},
          textBlock('see'),
        ]),
        assistant([toolUseBlock('call1')]),
        user([
          toolResultBlock('call1', [
            {'type': 'text', 'text': 'short'},
            imageBlock('NESTEDDATA'),
          ]),
        ]),
      ]);

      expectSettled(hvideo);
      expect(blocksOf(hvideo[0]), [
        {'type': 'text', 'text': mediaRemovedPlaceholder},
        {'type': 'text', 'text': mediaRemovedPlaceholder},
        textBlock('see'),
      ]);
      final encoded = jsonEncode(hvideo);
      expect(encoded, isNot(contains('IMGDATA')));
      expect(encoded, isNot(contains('PDFDATA')));
      expect(encoded, isNot(contains('NESTEDDATA')));
      expect(encoded, isNot(contains('"image"')));
      expect(encoded, isNot(contains('"document"')));
      // hvideo stands on hall: a long result body is the placeholder too.
      expect(encoded, contains(toolResultRemovedPlaceholder));
    });

    test('media survives hall but not hvideo, and hvideo is idempotent', () {
      final messages = [
        user([imageBlock('IMGDATA'), textBlock('look')]),
        assistant([textBlock('seen')]),
      ];

      final hall = reduceAllToolResults(messages);
      expect(jsonEncode(hall), contains('IMGDATA'));

      final hvideo = reduceMediaBlocks(messages);
      expectSettled(hvideo);
      expect(jsonEncode(hvideo), isNot(contains('IMGDATA')));
      expect(jsonEncode(reduceMediaBlocks(hvideo)), jsonEncode(hvideo));
      // The placeholders given to hvideo were copies.
      expect(jsonEncode(messages), contains('IMGDATA'));
    });
  });
}

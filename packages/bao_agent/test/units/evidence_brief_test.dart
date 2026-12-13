import 'package:bao_agent/src/engine/evidence_brief.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> user(String text) => {'role': 'user', 'content': text};

Map<String, Object?> said(String text) => {
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': text},
  ],
};

Map<String, Object?> call(String id, String name, Map<String, Object?> input) =>
    {
      'role': 'assistant',
      'content': [
        {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
      ],
    };

Map<String, Object?> result(String id, String text, {bool error = false}) => {
  'role': 'user',
  'content': [
    {
      'type': 'tool_result',
      'tool_use_id': id,
      'content': text,
      if (error) 'is_error': true,
    },
  ],
};

void main() {
  group('EvidenceBrief', () {
    test('names the changed files, the tools\' status and the last claim', () {
      final brief = EvidenceBrief.fromMessages('all tests pass', [
        user('make the tests pass'),
        said('Looking.'),
        call('t1', 'Write', {'file_path': '/p/a.dart', 'content': 'x'}),
        result('t1', 'File written'),
        call('t2', 'Edit', {'file_path': '/p/b.dart'}),
        result('t2', 'String not found', error: true),
        call('t3', 'Bash', {'command': 'dart test'}),
        result('t3', '42 passed'),
        call('t4', 'Read', {'file_path': '/p/a.dart'}),
        said('All done, the tests pass.'),
      ]);

      expect(brief.condition, 'all tests pass');
      expect(brief.claim, 'All done, the tests pass.');
      expect(brief.changes.map((c) => c.path), ['/p/a.dart', '/p/b.dart']);
      expect(brief.changes[0].failedLast, isFalse);
      expect(brief.changes[1].failedLast, isTrue);
      expect(brief.calls.map((c) => c.status), [
        BriefCallStatus.ok,
        BriefCallStatus.error,
        BriefCallStatus.ok,
        BriefCallStatus.noResult,
      ]);
      expect(brief.calls[2].target, 'dart test');
      expect(brief.calls[2].result, '42 passed');

      final text = brief.render();
      expect(text, contains('All done, the tests pass.'));
      expect(text, contains('Files changed by write tools (2)'));
      expect(text, contains('/p/b.dart (Edit x1, last write FAILED)'));
      expect(text, contains('Tool calls (4, 1 failed'));
      expect(text, contains('#3 Bash dart test [ok] -> 42 passed'));
      expect(text, contains('#4 Read /p/a.dart [no result]'));
    });

    test('a file written again is one change, last written last', () {
      final brief = EvidenceBrief.fromMessages('g', [
        call('t1', 'Write', {'file_path': '/p/a'}),
        result('t1', 'ok'),
        call('t2', 'Write', {'file_path': '/p/b'}),
        result('t2', 'ok'),
        call('t3', 'Edit', {'file_path': '/p/a'}),
        result('t3', 'ok'),
      ]);
      expect(brief.changes.map((c) => c.path), ['/p/b', '/p/a']);
      expect(brief.changes.last.writes, 2);
      expect(brief.changes.last.tools, ['Write', 'Edit']);
    });

    test('nothing said and nothing done is empty', () {
      final brief = EvidenceBrief.fromMessages('g', const []);
      expect(brief.isEmpty, isTrue);
      expect(brief.render(), isEmpty);
    });

    test('a long conversation with huge tool output stays within the limit', () {
      final messages = <Map<String, Object?>>[user('start')];
      for (var i = 1; i <= 500; i++) {
        messages
          ..add(call('t$i', 'Bash', {'command': 'echo ${'x' * 400} $i'}))
          ..add(result('t$i', 'out ${'y' * 5000} $i'))
          ..add(call('w$i', 'Write', {'file_path': '/p/file_$i.dart'}))
          ..add(result('w$i', 'ok'));
      }
      messages.add(said('${'z' * 30000}FINAL CLAIM'));

      final brief = EvidenceBrief.fromMessages('g', messages);
      final text = brief.render();
      expect(text.length, lessThanOrEqualTo(EvidenceBrief.defaultMaxChars));
      // The newest evidence is what is kept.
      expect(text, contains('FINAL CLAIM'));
      expect(text, contains('/p/file_500.dart'));
      expect(text, contains('earlier omitted'));
      expect(text, isNot(contains('y' * 1000)));
    });

    test('coverage says nothing was truncated when everything fits', () {
      final brief = EvidenceBrief.fromMessages('g', [
        user('make it so'),
        said('Looking.'),
        call('t1', 'Write', {'file_path': '/p/a.dart', 'content': 'x'}),
        result('t1', 'File written'),
        said('All done.'),
      ]);

      final coverage = brief.coverage;
      expect(coverage.messageCount, 5);
      expect(coverage.tailMessageCount, 5);
      expect(coverage.toolCallCount, 1);
      expect(coverage.changeCount, 1);
      expect(coverage.parentInputCount, 1);
      expect(coverage.attachmentCount, 0);
      expect(coverage.claimTruncated, isFalse);
      expect(coverage.changesTruncated, isFalse);
      expect(coverage.callsTruncated, isFalse);
      expect(coverage.tailTruncated, isFalse);
      expect(coverage.truncated, isFalse);

      expect(brief.parentInputs.map((input) => input.line), [
        '#1 make it so',
      ]);

      final text = brief.render();
      expect(text, contains('## Coverage'));
      expect(
        text,
        contains(
          'Sources: 5 messages, 1 tool calls, 1 changed files, '
          '1 parent inputs, 0 attachments.',
        ),
      );
      expect(text, contains('Truncated: no.'));
      expect(text, isNot(contains('Truncated: yes')));
      expect(
        text,
        contains(
          'Not included in full: tool-result bodies (one-line previews '
          'only) and reasoning/thinking blocks.',
        ),
      );
      expect(brief.toJson()['coverage'], containsPair('truncated', isFalse));
    });

    test('coverage flags truncation when the cap cuts sections', () {
      final messages = <Map<String, Object?>>[];
      for (var i = 1; i <= 80; i++) {
        messages
          ..add(
            call('w$i', 'Write', {
              'file_path': '/p/${'d' * 100}/f$i.dart',
              'content': 'x',
            }),
          )
          ..add(result('w$i', 'ok ${'o' * 1000}'));
      }
      messages.add(said('done ${'w' * 5000}'));

      final brief = EvidenceBrief.fromMessages('g', messages);
      final coverage = brief.coverage;
      expect(coverage.messageCount, 161);
      expect(coverage.tailMessageCount, 6);
      expect(coverage.toolCallCount, 80);
      expect(coverage.changeCount, 80);
      expect(coverage.claimTruncated, isTrue);
      expect(coverage.changesTruncated, isTrue);
      expect(coverage.callsTruncated, isTrue);
      expect(coverage.truncated, isTrue);
      expect(coverage.toJson(), containsPair('truncated', isTrue));

      final text = brief.render();
      expect(text.length, lessThanOrEqualTo(EvidenceBrief.defaultMaxChars));
      expect(text, contains('## Coverage'));
      expect(text, contains('Truncated: yes'));
      expect(text, contains('earlier omitted'));
      expect(
        text,
        contains('the tail quotes only the last 6 of 161 messages'),
      );
    });

    test('parent inputs and attachments are indexed, bodies are not', () {
      final brief = EvidenceBrief.fromMessages('g', [
        user('first instruction'),
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'second instruction'},
            {
              'type': 'image',
              'source': {'data': 'SECRETDATA1'},
            },
            {
              'type': 'document',
              'source': {'data': 'SECRETDATA2'},
            },
          ],
        },
        {
          'role': 'assistant',
          'content': [
            {'type': 'thinking', 'thinking': 'secret reasoning'},
            {'type': 'text', 'text': 'working'},
          ],
        },
        call('t1', 'Read', {'file_path': '/p/a.dart'}),
        {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 't1',
              'content': [
                {'type': 'text', 'text': 'tool output body'},
                {
                  'type': 'image',
                  'source': {'data': 'SECRETDATA3'},
                },
              ],
            },
          ],
        },
        said('done'),
      ]);

      expect(brief.parentInputs.map((input) => input.preview), [
        'first instruction',
        'second instruction',
      ]);
      expect(brief.parentInputs.map((input) => input.index), [1, 2]);
      expect(brief.attachments.map((a) => a.kind), [
        'image',
        'document',
        'image',
      ]);
      expect(brief.attachments.map((a) => a.index), [1, 2, 3]);
      expect(brief.attachments.map((a) => a.line), [
        '#1 image',
        '#2 document',
        '#3 image',
      ]);
      expect(brief.coverage.parentInputCount, 2);
      expect(brief.coverage.attachmentCount, 3);

      final text = brief.render();
      expect(text, contains('## Parent inputs (2; previews only)'));
      expect(text, contains('#1 first instruction'));
      expect(text, contains('#2 second instruction'));
      expect(text, contains('## Attachments (3; bodies not included)'));
      expect(text, contains('#2 document'));
      // Reasoning and attachment bodies never reach the brief.
      expect(text, isNot(contains('secret reasoning')));
      expect(text, isNot(contains('SECRETDATA')));
      expect(text, contains('reasoning/thinking blocks'));
    });

    test('the cap holds with every section full, coverage included', () {
      final messages = <Map<String, Object?>>[
        for (var i = 1; i <= 40; i++) user('instruction $i ${'u' * 500}'),
      ];
      for (var i = 1; i <= 80; i++) {
        messages
          ..add(
            call('t$i', 'Write', {
              'file_path': '/p/${'d' * 100}/f$i.dart',
              'content': 'x' * 2000,
            }),
          )
          ..add(result('t$i', 'out ${'y' * 5000}'));
      }
      messages.add(said('${'z' * 30000}FINAL CLAIM'));

      final brief = EvidenceBrief.fromMessages('g', messages);
      final text = brief.render();
      expect(text.length, lessThanOrEqualTo(EvidenceBrief.defaultMaxChars));
      expect(brief.coverage.truncated, isTrue);
      expect(brief.coverage.parentInputsTruncated, isTrue);
      expect(text, contains('## Coverage'));
      expect(text, contains('Truncated: yes'));
      expect(text, contains('FINAL CLAIM'));

      final small = EvidenceBrief.fromMessages(
        'g',
        messages,
        maxChars: 1000,
      ).render();
      expect(small.length, lessThanOrEqualTo(1000));
      expect(small, isNotEmpty);
    });

    test('a smaller limit is held too', () {
      final messages = <Map<String, Object?>>[
        for (var i = 1; i <= 50; i++) ...[
          call('t$i', 'Write', {'file_path': '/p/${'d' * 100}/f$i'}),
          result('t$i', 'ok ${'o' * 1000}'),
        ],
        said('done ${'w' * 5000}'),
      ];
      final text = EvidenceBrief.fromMessages(
        'g',
        messages,
        maxChars: 1000,
      ).render();
      expect(text.length, lessThanOrEqualTo(1000));
      expect(text, isNotEmpty);
    });
  });
}

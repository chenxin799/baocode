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

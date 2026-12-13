import 'package:bao_agent/src/engine/reply_fingerprint.dart';
import 'package:flutter_test/flutter_test.dart';

ReplyFingerprint _text(String text) => ReplyFingerprint.ofText(text);

Map<String, Object?> _assistantText(String text) => {
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': text},
  ],
};

Map<String, Object?> _userText(String text) => {
  'role': 'user',
  'content': text,
};

List<Map<String, Object?>> _toolTurn({
  required int offset,
  required String result,
}) => [
  {
    'role': 'assistant',
    'content': [
      {
        'type': 'tool_use',
        'id': 't1',
        'name': 'Read',
        'input': {'file_path': 'a.txt', 'offset': offset},
      },
    ],
  },
  {
    'role': 'user',
    'content': [
      {
        'type': 'tool_result',
        'tool_use_id': 't1',
        'content': result,
      },
    ],
  },
];

void main() {
  group('double fingerprint wire form', () {
    test('is <number-insensitive sha256>:<exact sha256>', () {
      final fingerprint = _text('已跑 80 分钟');
      expect(fingerprint.wire, matches(RegExp(r'^[0-9a-f]{64}:[0-9a-f]{64}$')));
      expect(fingerprint.wire.split(':').first, fingerprint.loose);
      expect(fingerprint.wire.split(':').last, fingerprint.exact);
    });

    test('whitespace and case do not change either side', () {
      final a = _text('  Hello\n\tWORLD  ');
      final b = _text('hello world');
      expect(a, b);
      expect(a.relateTo(b), ReplyFingerprintRelation.exact);
    });
  });

  group('three states', () {
    test('exact: the same reply, numbers included', () {
      expect(
        _text('still working on it').relateTo(_text('still working on it')),
        ReplyFingerprintRelation.exact,
      );
    });

    test('numbers_only: only the numbers moved', () {
      final before = _text('已跑 80 分钟，进度 50%');
      final after = _text('已跑 81 分钟，进度 50%');
      expect(after.relateTo(before), ReplyFingerprintRelation.numbersOnly);
      expect(after.loose, before.loose);
      expect(after.exact, isNot(before.exact));

      // Thousands separators and decimals are numbers too.
      expect(
        _text('read 1,234 of 2.5 MB').relateTo(_text('read 9,999 of 3.75 MB')),
        ReplyFingerprintRelation.numbersOnly,
      );
    });

    test('different: the words moved as well', () {
      expect(
        _text('ran 80 minutes').relateTo(_text('ran 81 seconds')),
        ReplyFingerprintRelation.different,
      );
      expect(
        _text('almost done').relateTo(_text('starting now')),
        ReplyFingerprintRelation.different,
      );
    });
  });

  group('tracker streaks', () {
    test('计数器变化不误报: numbers_only replies never break', () {
      final tracker = ReplyFingerprintTracker();
      ReplyFingerprintObservation? last;
      for (final minutes in [80, 81, 82, 83, 84]) {
        last = tracker.observeFingerprint(
          'goal',
          _text('已跑 $minutes 分钟'),
        );
        expect(last.breaks, isFalse, reason: '已跑 $minutes 分钟');
        expect(tracker.streak, 1, reason: '已跑 $minutes 分钟');
      }
      expect(last!.relation, ReplyFingerprintRelation.numbersOnly);
    });

    test('精确复读判 different 时清零: an exact repeat counts, a different '
        'reply resets the streak', () {
      final tracker = ReplyFingerprintTracker();
      tracker.observeFingerprint('goal', _text('same reply'));
      final repeated = tracker.observeFingerprint('goal', _text('same reply'));
      expect(repeated.relation, ReplyFingerprintRelation.exact);
      expect(repeated.streak, 2);
      expect(repeated.breaks, isFalse);

      final different = tracker.observeFingerprint('goal', _text('new reply'));
      expect(different.relation, ReplyFingerprintRelation.different);
      expect(different.streak, 1);
      expect(different.breaks, isFalse);
    });

    test('a numbers_only change after exact repeats restarts the streak', () {
      final tracker = ReplyFingerprintTracker();
      tracker.observeFingerprint('goal', _text('ran 80 min'));
      tracker.observeFingerprint('goal', _text('ran 80 min'));
      final moved = tracker.observeFingerprint('goal', _text('ran 81 min'));
      expect(moved.relation, ReplyFingerprintRelation.numbersOnly);
      expect(moved.streak, 1);
      expect(moved.breaks, isFalse);
    });

    test('达上限断路: the third consecutive exact repeat breaks', () {
      final tracker = ReplyFingerprintTracker();
      expect(tracker.limit, 3);
      final first = tracker.observeFingerprint('goal', _text('looping'));
      final second = tracker.observeFingerprint('goal', _text('looping'));
      final third = tracker.observeFingerprint('goal', _text('looping'));
      expect(first.breaks, isFalse);
      expect(second.breaks, isFalse);
      expect(third.relation, ReplyFingerprintRelation.exact);
      expect(third.streak, 3);
      expect(third.breaks, isTrue);
    });

    test('a custom limit breaks earlier, and a new goal restarts', () {
      final tracker = ReplyFingerprintTracker(limit: 2);
      tracker.observeFingerprint('goal a', _text('looping'));
      expect(
        tracker.observeFingerprint('goal a', _text('looping')).breaks,
        isTrue,
      );

      tracker.reset();
      tracker.observeFingerprint('goal b', _text('looping'));
      final fresh = tracker.observeFingerprint('goal b', _text('looping'));
      expect(fresh.streak, 2);

      // Switching the condition without a reset also restarts.
      final switched = tracker.observeFingerprint('goal c', _text('looping'));
      expect(switched.streak, 1);
      expect(switched.breaks, isFalse);
    });
  });

  group('tool call fingerprints', () {
    test('name + stable args + result: argument order does not matter', () {
      final a = ReplyFingerprint.ofToolCall(
        name: 'Read',
        input: {'offset': 0, 'file_path': 'a.txt'},
        result: 'hello',
      );
      final b = ReplyFingerprint.ofToolCall(
        name: 'Read',
        input: {'file_path': 'a.txt', 'offset': 0},
        result: 'hello',
      );
      expect(a.relateTo(b), ReplyFingerprintRelation.exact);
    });

    test('a moving offset or a changed count is numbers_only, not exact', () {
      final a = ReplyFingerprint.ofToolCall(
        name: 'Read',
        input: {'file_path': 'a.txt', 'offset': 0},
        result: '42 lines',
      );
      final b = ReplyFingerprint.ofToolCall(
        name: 'Read',
        input: {'file_path': 'a.txt', 'offset': 2000},
        result: '43 lines',
      );
      expect(b.relateTo(a), ReplyFingerprintRelation.numbersOnly);
    });

    test('a different tool, path or answer is different', () {
      final base = ReplyFingerprint.ofToolCall(
        name: 'Read',
        input: {'file_path': 'a.txt'},
        result: 'hello',
      );
      expect(
        ReplyFingerprint.ofToolCall(
          name: 'Write',
          input: {'file_path': 'a.txt'},
          result: 'hello',
        ).relateTo(base),
        ReplyFingerprintRelation.different,
      );
      expect(
        ReplyFingerprint.ofToolCall(
          name: 'Read',
          input: {'file_path': 'b.txt'},
          result: 'hello',
        ).relateTo(base),
        ReplyFingerprintRelation.different,
      );
      expect(
        ReplyFingerprint.ofToolCall(
          name: 'Read',
          input: {'file_path': 'a.txt'},
          result: 'goodbye',
        ).relateTo(base),
        ReplyFingerprintRelation.different,
      );
    });
  });

  group('replyFingerprintOfMessages', () {
    test('the same turn segment fingerprints exactly the same', () {
      final a = replyFingerprintOfMessages([
        _userText('go'),
        _assistantText('working on it'),
      ]);
      final b = replyFingerprintOfMessages([
        _userText('go again'),
        _assistantText('working on it'),
      ]);
      expect(a, isNotNull);
      expect(b!.relateTo(a!), ReplyFingerprintRelation.exact);
    });

    test('tool_use folds in its result by id', () {
      final a = replyFingerprintOfMessages(_toolTurn(offset: 0, result: 'x 1'));
      final same = replyFingerprintOfMessages(
        _toolTurn(offset: 0, result: 'x 1'),
      );
      final paged = replyFingerprintOfMessages(
        _toolTurn(offset: 2000, result: 'x 2'),
      );
      expect(same!.relateTo(a!), ReplyFingerprintRelation.exact);
      expect(paged!.relateTo(a), ReplyFingerprintRelation.numbersOnly);
    });

    test('no assistant content fingerprints to null', () {
      expect(replyFingerprintOfMessages([_userText('hi')]), isNull);
      expect(replyFingerprintOfMessages(const []), isNull);
    });
  });

  group('tracker over messages', () {
    test('only new messages count; asking twice observes nothing', () {
      final tracker = ReplyFingerprintTracker();
      final messages = <Map<String, Object?>>[
        _userText('go'),
        _assistantText('first reply'),
      ];

      // First look under the condition only sets the watermark.
      expect(tracker.observeMessages('goal', messages), isNull);
      // Nothing new since: no observation, whatever the reply was.
      expect(tracker.observeMessages('goal', messages), isNull);
      expect(tracker.streak, 0);

      messages.add(_assistantText('still working'));
      final first = tracker.observeMessages('goal', messages);
      expect(first!.streak, 1);
      expect(first.breaks, isFalse);

      messages.add(_assistantText('still working'));
      final second = tracker.observeMessages('goal', messages);
      expect(second!.relation, ReplyFingerprintRelation.exact);
      expect(second.streak, 2);

      messages.add(_assistantText('still working'));
      final third = tracker.observeMessages('goal', messages);
      expect(third!.breaks, isTrue);
    });

    test('a counter ticking across turns never breaks', () {
      final tracker = ReplyFingerprintTracker();
      final messages = <Map<String, Object?>>[_userText('go')];
      tracker.observeMessages('goal', messages);
      for (final minutes in [80, 81, 82, 83]) {
        messages.add(_assistantText('已跑 $minutes 分钟'));
        final observation = tracker.observeMessages('goal', messages);
        expect(observation!.breaks, isFalse, reason: '$minutes 分钟');
      }
    });
  });
}

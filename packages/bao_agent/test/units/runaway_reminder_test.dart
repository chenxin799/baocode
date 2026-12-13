import 'package:bao_agent/src/engine/runaway_reminder.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('actionFingerprint', () {
    test('sorted map keys give the same key regardless of insertion order', () {
      final a = actionFingerprint({'b': 2, 'a': 1});
      final b = actionFingerprint({'a': 1, 'b': 2});
      expect(a, b);
    });

    test('numbers keep their meaning: a port change is a different action', () {
      expect(
        actionFingerprint({'port': 8080}),
        isNot(actionFingerprint({'port': 8081})),
      );
    });

    test('nested maps are canonicalized too', () {
      expect(
        actionFingerprint({'x': {'b': 1, 'a': 2}}),
        actionFingerprint({'x': {'a': 2, 'b': 1}}),
      );
    });
  });

  group('errorFamily', () {
    test('whitespace is collapsed and the prefix is kept', () {
      expect(errorFamily('No file is  there.\nmore'), 'No file is there. more');
    });

    test('different leading text means a different family', () {
      expect(errorFamily('No file is there.'), isNot(errorFamily('Denied.')));
    });
  });

  group('RunawayReminder', () {
    test('same action repeated N times reminds once, then stays quiet', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(actionKey: 'Read\x00{"a":1}'), isNull);
      expect(r.observe(actionKey: 'Read\x00{"a":1}'), isNull);
      final reminder = r.observe(actionKey: 'Read\x00{"a":1}');
      expect(reminder, isNotNull);
      expect(reminder, contains('3 times in a row'));
      // Even further identical repeats produce no second reminder.
      expect(r.observe(actionKey: 'Read\x00{"a":1}'), isNull);
      expect(r.observe(actionKey: 'Read\x00{"a":1}'), isNull);
    });

    test('below the threshold there is no reminder', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(actionKey: 'k'), isNull);
      expect(r.observe(actionKey: 'k'), isNull);
    });

    test('same error family repeated N times reminds', () {
      final r = RunawayReminder(threshold: 3);
      expect(
        r.observe(actionKey: 'k1', errorFamily: 'No file is there.'),
        isNull,
      );
      expect(
        r.observe(actionKey: 'k2', errorFamily: 'No file is there.'),
        isNull,
      );
      // Distinct action keys, so only the error signal can fire.
      final reminder = r.observe(
        actionKey: 'k3',
        errorFamily: 'No file is there.',
      );
      expect(reminder, isNotNull);
      expect(reminder, contains('same kind of error'));
    });

    test('a different action or non-error breaks the streak', () {
      final r = RunawayReminder(threshold: 3);
      r.observe(actionKey: 'k');
      r.observe(actionKey: 'k');
      // Switching resets the k streak to 1; no reminder on the 2nd 'other'.
      expect(r.observe(actionKey: 'other'), isNull);
      expect(r.observe(actionKey: 'other'), isNull);
      // The fresh 'other' streak reaches 3 on its own third call.
      expect(r.observe(actionKey: 'other'), isNotNull);

      final e = RunawayReminder(threshold: 3);
      e.observe(actionKey: 'k1', errorFamily: 'boom');
      e.observe(actionKey: 'k2', errorFamily: 'boom');
      e.observe(actionKey: 'k3'); // non-error resets error streak
      expect(e.observe(actionKey: 'k4', errorFamily: 'boom'), isNull);
      expect(e.observe(actionKey: 'k5', errorFamily: 'boom'), isNull);
    });

    test('reminder carries the temporary / do-not-save declaration', () {
      final r = RunawayReminder(threshold: 3);
      r.observe(actionKey: 'k');
      r.observe(actionKey: 'k');
      final reminder = r.observe(actionKey: 'k')!;
      final lower = reminder.toLowerCase();
      expect(
        lower.contains('do not save') ||
            lower.contains('temporary') ||
            reminder.contains('本轮临时'),
        isTrue,
      );
      expect(lower, contains('memory'));
      expect(lower, contains('skills'));
      expect(reminder, contains('<system-reminder>'));
    });

    test('reset clears the streak and the once-per-turn flag', () {
      final r = RunawayReminder(threshold: 3);
      r.observe(actionKey: 'k');
      r.observe(actionKey: 'k');
      expect(r.observe(actionKey: 'k'), isNotNull);
      r.reset();
      expect(r.observe(actionKey: 'k'), isNull);
      expect(r.observe(actionKey: 'k'), isNull);
      expect(r.observe(actionKey: 'k'), isNotNull);
    });
  });
}

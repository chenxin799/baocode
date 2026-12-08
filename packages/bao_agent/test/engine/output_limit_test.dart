import 'package:bao_agent/src/tools/output_limit.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('OutputLimit', () {
    test('short text passes through untouched', () {
      const limit = OutputLimit(maxChars: 100, maxLines: 10);
      final out = limit.apply('hello\nworld');
      expect(out.text, 'hello\nworld');
      expect(out.truncated, isFalse);
      expect(out.totalLines, 2);
      expect(out.omittedLines, 0);
    });

    test('empty text is not truncated', () {
      const limit = OutputLimit(maxChars: 100);
      final out = limit.apply('');
      expect(out.text, isEmpty);
      expect(out.truncated, isFalse);
    });

    test('too many lines keeps the head and the tail', () {
      const limit = OutputLimit(maxChars: 1000000, maxLines: 2000);
      final text = [
        for (var i = 1; i <= 2500; i++) 'line $i',
      ].join('\n');
      final out = limit.apply(text);
      expect(out.truncated, isTrue);
      expect(out.totalLines, 2500);
      expect(out.omittedLines, 500);
      expect(out.text, contains('line 1'));
      expect(out.text, contains('line 2500'));
      expect(out.text, isNot(contains('line 1500')));
      expect(out.text, contains('[500 lines truncated]'));
    });

    test('too many characters keeps the head and the tail', () {
      const limit = OutputLimit(maxChars: 100, maxLines: 1000000);
      final out = limit.apply('${'a' * 60}\n${'b' * 60}');
      expect(out.truncated, isTrue);
      expect(out.text.length, greaterThan(100));
      expect(out.text, contains('a' * 10));
      expect(out.text, contains('b' * 10));
      expect(out.text, contains('lines truncated'));
    });

    test('one very long line is cut with a note', () {
      const limit = OutputLimit(maxChars: 1000000, maxLineLength: 20);
      final out = limit.apply('short\n${'x' * 100}\nshort');
      expect(out.truncated, isTrue);
      expect(out.text, contains('short'));
      expect(out.text, contains('more characters in this line'));
      expect(out.text, isNot(contains('x' * 100)));
    });

    test('exactly at the limits is not truncated', () {
      const limit = OutputLimit(maxChars: 11, maxLines: 2);
      final out = limit.apply('hello\nworld');
      expect(out.truncated, isFalse);
      expect(out.text, 'hello\nworld');
    });
  });
}

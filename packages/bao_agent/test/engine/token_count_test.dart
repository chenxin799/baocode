import 'package:bao_agent/src/engine/compaction.dart';
import 'package:bao_agent/src/engine/token_budget.dart';
import 'package:bao_agent/src/engine/transcript.dart';
import 'package:bao_agent/src/util/cancel.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

void main() {
  group('estimateTextTokens (BPE approximation)', () {
    test('pure CJK is far above chars/4', () {
      final cjk = '这是一个中文句子。' * 100;
      // About one token per CJK code point, 4x the old chars/4 estimate.
      expect(estimateTextTokens(cjk), greaterThan(cjk.length ~/ 4 * 3));
    });

    test('pure ASCII keeps the estimateTokens result', () {
      final ascii = 'The quick brown fox jumps over the lazy dog. ' * 200;
      expect(estimateTextTokens(ascii), estimateTokens(ascii));
    });

    test('mixed Chinese and English counts both parts', () {
      final mixed = 'hello 世界 world 你好' * 100;
      final asciiOnly = 'hello world' * 100;
      // More than the ASCII-only view alone (which ignores the CJK cost).
      expect(
        estimateTextTokens(mixed),
        greaterThan(estimateTokens(asciiOnly)),
      );
      // Less than counting every character as a full token.
      expect(estimateTextTokens(mixed), lessThan(mixed.length));
    });

    test('emoji and other multibyte symbols count about one each', () {
      final emoji = '🙂' * 100;
      expect(estimateTextTokens(emoji), greaterThanOrEqualTo(100));
    });

    test('images keep the flat 1600 estimate', () {
      final withImage = [
        {'type': 'text', 'text': 'look'},
        {'type': 'image', 'source': {'data': 'x' * 500}},
      ];
      expect(estimateTokens(withImage), greaterThanOrEqualTo(1600));
      expect(
        estimateTokens(withImage) - estimateTokens('look'),
        greaterThanOrEqualTo(1600),
      );
    });
  });

  group('provider budget arithmetic', () {
    test('dynamic max tokens shrinks to the floor for a large input', () {
      final shrunk = resolveDynamicMaxTokens(200000, 128000, 195000);
      expect(shrunk, outputFloor(128000));
      expect(shrunk, 16384);
      final roomy = resolveDynamicMaxTokens(200000, 128000, 1000);
      expect(roomy, 128000);
    });

    test('200K window with 128K output does not collapse the input budget', () {
      final budget = resolveCompactionTokenBudget(200000, 128000);
      // Reserve the floor (16K), not the full 128K output: the input limit
      // stays near the window, not ~70K as with the full-output reserve.
      expect(budget.providerInputLimit, greaterThan(160000));
      expect(
        budget.providerInputLimit,
        greaterThanOrEqualTo(
          200000 - outputFloor(128000) - safetyMarginTokens,
        ),
      );
      expect(budget.automaticTriggerAt, lessThanOrEqualTo(200000));
      expect(budget.automaticTriggerAt, greaterThan(100000));
    });

    test('small window with a huge output is not collapsed', () {
      final budget = resolveCompactionTokenBudget(20000, 128000);
      expect(budget.automaticTriggerAt, greaterThan(0));
      expect(budget.providerInputLimit, greaterThan(0));
      expect(budget.automaticTriggerAt, lessThanOrEqualTo(20000));
    });
  });

  group('remote count with local fallback', () {
    late Harness h;
    tearDown(() => h.dispose());

    test('preciseUsedTokens uses the remote count when it succeeds', () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      await h.turn('hello');
      h.model.countTokensResult = 12345;
      final compaction = Compaction(h.engine.session);
      expect(await compaction.preciseUsedTokens(h.engine.session.store), 12345);
      expect(h.model.counted, isNotEmpty);
    });

    test('preciseUsedTokens falls back locally when the count is null',
        () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      await h.turn('hello');
      // FakeModel's default is null: the endpoint cannot count.
      final compaction = Compaction(h.engine.session);
      final local = compaction.usedTokens(h.engine.session.store);
      expect(await compaction.preciseUsedTokens(h.engine.session.store), local);
    });

    test('countText reports the remote count, null falls back in the fits check',
        () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      await h.turn('hello');
      final compaction = Compaction(h.engine.session);
      h.model.countTokensResult = 7;
      expect(await compaction.countText('anything'), 7);
      h.model.countTokensResult = null;
      expect(await compaction.countText('anything'), isNull);
    });

    test('compaction still writes a summary when counting is unavailable',
        () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      h.model.script.addAll([
        Reply.text('first'),
        Reply.text('<summary>Work so far.</summary>'),
      ]);
      await h.turn('hello');
      await h.turn('/compact');
      expect(h.lastResult['result'], 'Compacted.');
      // No count endpoint (FakeModel default): the local estimate was used.
      expect(h.model.counted, isNotEmpty);
    });
  });

  group('auto compaction counting', () {
    late Harness h;
    tearDown(() => h.dispose());

    Future<void> greeting(Compaction compaction, double fraction) async {
      h.model.script.add(
        Reply(
          [
            {'type': 'text', 'text': 'hello'},
          ],
          usage: {
            'input_tokens': (compaction.threshold * fraction).floor(),
            'output_tokens': 1,
          },
        ),
      );
      await h.turn('hello');
      h.model.counted.clear();
    }

    test('does not ask the API when the local estimate is below 80%',
        () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      final compaction = Compaction(h.engine.session);
      await greeting(compaction, 0.5);
      h.model.countTokensResult = compaction.threshold + 100;
      await compaction.autoCompactIfNeeded(
        h.engine.session.store,
        CancelToken(),
      );
      expect(h.model.counted, isEmpty);
      expect(h.of('system', 'compact_boundary'), isEmpty);
    });

    test('asks the API above 80%, and reuses the count for the same message',
        () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      final compaction = Compaction(h.engine.session);
      await greeting(compaction, 0.9);
      // The API says the context is still under the threshold.
      h.model.countTokensResult = compaction.threshold - 1;
      await compaction.autoCompactIfNeeded(
        h.engine.session.store,
        CancelToken(),
      );
      expect(h.model.counted, hasLength(1));
      expect(h.of('system', 'compact_boundary'), isEmpty);

      // Same last message id: the remote count is reused.
      await compaction.autoCompactIfNeeded(
        h.engine.session.store,
        CancelToken(),
      );
      expect(h.model.counted, hasLength(1));

      // A new message invalidates the cached count.
      h.engine.session.store.append({
        'type': 'user',
        'message': {
          'role': 'user',
          'content': 'one more thing',
        },
      });
      await compaction.autoCompactIfNeeded(
        h.engine.session.store,
        CancelToken(),
      );
      expect(h.model.counted, hasLength(2));
    });
  });
}

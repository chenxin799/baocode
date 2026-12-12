import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/compaction.dart';
import 'package:bao_agent/src/engine/transcript.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// The compaction fits check: nothing is written until the summary fits,
/// carried-over facts survive, and the estimate does not undercount Chinese.
void main() {
  late Harness h;

  tearDown(() => h.dispose());

  String sentIn(ModelRequest request) => jsonEncode(request.body['messages']);

  List<Map<String, Object?>> kept() => [
    for (final line in File(h.sessionFile).readAsLinesSync())
      (jsonDecode(line) as Map).cast<String, Object?>(),
  ];

  /// The compact summary line the engine emitted, if any.
  Map<String, Object?>? emittedSummary() => [
    for (final m in h.of('user'))
      if (m['isCompactSummary'] == true) m,
  ].firstOrNull;

  group('estimateTextTokens', () {
    test(
      'AC3: pure Chinese is far above chars/4, English is unchanged',
      () async {
        h = await Harness.start();
        final chinese = '中文字符' * 500;
        expect(
          estimateTextTokens(chinese),
          greaterThan(chinese.length ~/ 4 * 2),
        );
        final english = 'The quick brown fox jumps over the lazy dog. ' * 200;
        expect(estimateTextTokens(english), estimateTokens(english));
      },
    );
  });

  group('fits and the gradient', () {
    test('AC1: a summary too long even trimmed writes nothing', () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      h.model.script.add(Reply.text('before'));
      await h.turn('remember this');
      final session = h.engine.session;
      session.lastUsage = {'input_tokens': 1000, 'output_tokens': 1};
      final before = session.lastUsage;
      final longChinese = '这是一段无法压缩的极长的中文摘要。' * 3000;
      h.model.script.add(Reply.text('<summary>$longChinese</summary>'));

      ApiError? thrown;
      try {
        await Compaction(session)
            .compact(session.store, trigger: 'manual', cancel: CancelToken());
      } on ApiError catch (error) {
        thrown = error;
      }
      expect(thrown, isNotNull);
      expect(thrown!.status, 400);
      expect(thrown.message, contains('exceeds the context window'));
      expect(kept().where((e) => e['subtype'] == 'compact_boundary'), isEmpty);
      expect(kept().where((e) => e['isCompactSummary'] == true), isEmpty);
      expect(session.lastUsage, same(before));
      expect(emittedSummary(), isNull);
    });

    test(
      'AC1: /compact answers with an error when the summary cannot fit',
      () async {
        h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
        final longChinese = '依旧装不下的中文摘要，非常非常长。' * 3000;
        h.model.script.addAll([
          Reply.text('first'),
          Reply.text('<summary>$longChinese</summary>'),
        ]);
        await h.turn('hello');
        await h.turn('/compact');
        expect(h.lastResult['is_error'], isTrue);
        expect(
          jsonEncode(h.of('assistant').last),
          contains('Error compacting conversation'),
        );
        expect(
          kept().where((e) => e['subtype'] == 'compact_boundary'),
          isEmpty,
        );
        expect(kept().where((e) => e['isCompactSummary'] == true), isEmpty);
      },
    );

    test('AC1: autoCompact fails the turn instead of throwing', () async {
      h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
      final longChinese = '自动压缩依然装不下的中文摘要，非常非常长。' * 3000;
      h.model.script.addAll([
        Reply(
          [
            {'type': 'text', 'text': 'big'},
          ],
          usage: {'input_tokens': 199000, 'output_tokens': 1},
        ),
        Reply.text('<summary>$longChinese</summary>'),
      ]);
      await h.turn('one');
      await h.turn('two');
      expect(h.lastResult['is_error'], isTrue);
      // The error is reported as a failed turn, never an uncaught throw.
      expect(h.lastResult['result'], 'Prompt is too long');
      expect(kept().where((e) => e['subtype'] == 'compact_boundary'), isEmpty);
    });

    test(
      'AC2: carried list and summary tail are trimmed until it fits',
      () async {
        h = await Harness.start(flagSettings: {'autoCompactWindow': 20000});
        // Each Chinese character counts as a token. The head alone fits;
        // the two tail sections take the full set just over 16000, so the
        // gradient must drop them and the failure excerpts to land it.
        final head = '这是任务的核心内容。' * 1100;
        final tail =
            '- Where it stopped: ${'中' * 3000}\n'
            '- Next: ${'中' * 3000}';
        h.model.script.addAll([
          Reply.text('first'),
          Reply.text('<summary>$head\n$tail</summary>'),
          Reply.text('after'),
        ]);
        await h.turn('hello');
        await h.turn('/compact');
        expect(h.lastResult['result'], 'Compacted.');
        final metadata =
            h.of('system', 'compact_boundary').single['compact_metadata']
                as Map;
        expect(metadata, containsPair('trigger', 'manual'));
        expect(metadata['post_tokens'], isA<int>());
        expect(metadata['post_tokens'], lessThanOrEqualTo(16000));
        expect(
          kept().where((e) => e['isCompactSummary'] == true),
          hasLength(1),
        );
        await h.turn('and now?');
        expect(sentIn(h.model.turns.last), contains('这是任务的核心内容'));
      },
    );
  });

  group('carried over', () {
    test('AC4: goal, real words, tool failures and the plan survive', () async {
      h = await Harness.start(permissionMode: 'plan');
      h.model.script.add(Reply.text('looking'));
      await h.turn('plan the fix');
      final plan = RegExp(r'write it to ([^ ]+\.md)')
          .firstMatch(sentIn(h.model.turns.first))![1]!;
      h.model.script.addAll([
        Reply.tool('Write', {'file_path': plan, 'content': '# Plan'}),
        Reply.text('ok'),
      ]);
      await h.turn('write the plan');
      await h.turn('/goal all tests pass');
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': p.join(h.cwd, 'missing.txt')}),
        Reply.text('the read failed'),
      ]);
      await h.turn('try the missing file');
      h.model.script.add(Reply.text('<summary>Work so far.</summary>'));
      await h.turn('/compact');

      final text = jsonEncode(emittedSummary()!);
      expect(text, contains('all tests pass'));
      // The two most recent real prompts, in order; the first one from
      // this segment is dropped to keep the list short.
      expect(text, contains('write the plan'));
      expect(text, contains('try the missing file'));
      expect(text, isNot(contains('"/compact"')));
      expect(text, contains(plan));
      expect(text, contains('exact words'));
      expect(text, contains('failed'));
      expect(text, contains('No file is there'));
    });
  });
}

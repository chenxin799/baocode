import 'package:bao_agent/src/engine/history_reduction.dart';
import 'package:bao_agent/src/prompts/task_prompts.dart';
import 'package:flutter_test/flutter_test.dart';

/// The compaction summary protocol: a Retrieval clues heading for the
/// details too specific or long for the summary body, and the way back to
/// them from the summary the work goes on from.
void main() {
  group('compactPrompt', () {
    test('asks for retrieval clues, message IDs only there', () {
      final prompt = compactPrompt();

      expect(prompt, contains('- Retrieval clues:'));
      expect(
        prompt,
        contains(
          'list one topic per line with 2-4 distinctive keywords '
          "(preferring the user's or code's literal words, file names, "
          'symbols, numbers) and the message UUIDs/indices where they '
          'appeared; put message IDs only in this section.',
        ),
      );
      expect(prompt, contains('for details too specific or long for the body above'));
      // The earlier headings the work goes on from are still asked for.
      for (final heading in [
        '- The task:',
        '- What is known:',
        '- Files:',
        '- Problems:',
        "- The user's words:",
        '- Still to do:',
        '- Where it stopped:',
        '- Next:',
      ]) {
        expect(prompt, contains(heading));
      }
      // Custom instructions still ride along after the headings.
      expect(
        compactPrompt('keep the ports'),
        contains('The user asks this of the summary:\nkeep the ports'),
      );
    });
  });

  group('compactedSummary', () {
    test('points at conversation_search by the retrieval clues', () {
      final summary = compactedSummary(
        '<summary>- The task: ship it.\n'
        '- Retrieval clues: ports\n'
        '  2-4 keywords… uuid-1234</summary>',
        transcriptPath: '/tmp/session.jsonl',
      );

      expect(summary, contains('- The task: ship it.'));
      expect(summary, contains('Retrieval clues'));
      expect(summary, contains('`conversation_search`'));
      expect(summary, contains('message UUIDs or indices'));
      expect(summary, contains('/tmp/session.jsonl'));
      expect(summary, isNot(contains('<summary>')));
      expect(summary, isNot(contains('<analysis>')));
    });

    test('the search hint is there with no transcript to point at', () {
      final summary = compactedSummary('plain summary');

      expect(summary, contains('`conversation_search`'));
      expect(summary, contains('Retrieval clues'));
      expect(summary, isNot(contains('transcript at')));
    });

    test('placeholders do not mention a media file that was not there', () {
      expect(mediaRemovedPlaceholder, '[Media removed by context compaction.]');
      expect(
        toolResultRemovedPlaceholder,
        '[Tool result removed by context compaction.]',
      );
    });
  });
}

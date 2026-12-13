import 'package:bao_agent/src/engine/runaway_reminder.dart';
import 'package:flutter_test/flutter_test.dart';

RunawayObservation obs({
  String? actionKey,
  String toolName = 'Read',
  Map<String, Object?> input = const {},
  String outputText = '',
  bool isError = false,
  String? errorFamily,
  String? batchKey,
}) => RunawayObservation(
  actionKey: actionKey ?? '$toolName\u0000${actionFingerprint(input)}',
  toolName: toolName,
  input: input,
  outputText: outputText,
  isError: isError,
  errorFamily: errorFamily,
  batchKey: batchKey,
);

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

  group('progressFingerprint', () {
    test('transient noise is dropped, so the same wait compares equal', () {
      final a = progressFingerprint(
        'Job running\nElapsed: 1.2s\n[===>    ] 32%\nstill working',
      );
      final b = progressFingerprint(
        'Job running\nElapsed: 47.8s\n[======> ] 88%\nstill working',
      );
      expect(a, b);
    });

    test('a real change in the answer still stands out', () {
      final a = progressFingerprint('Job running\nwaiting on the queue');
      final b = progressFingerprint('Job running\ndownload finished');
      expect(a, isNot(b));
    });

    test('the fingerprint is bounded', () {
      final text = 'x' * 100000;
      expect(
        progressFingerprint(text).length,
        lessThanOrEqualTo(progressFingerprintBudget),
      );
    });

    test('empty answers fingerprint the same', () {
      expect(progressFingerprint(''), progressFingerprint(null));
      expect(progressFingerprint(''), progressFingerprint('   \n  '));
    });
  });

  group('isPollingAction', () {
    test('a task status check is a poll', () {
      expect(
        isPollingAction(
          toolName: 'TaskOutput',
          input: {'task_id': 't1'},
        ),
        isTrue,
      );
    });

    test('wait, sleep, tail and watch commands are polls', () {
      for (final command in [
        'sleep 5',
        'tail -f /tmp/build.log',
        'watch -n 1 ls',
        'curl -s http://localhost:8080/health',
        'ps aux | grep server',
        'while ! test -f done; do sleep 1; done',
      ]) {
        expect(
          isPollingAction(toolName: 'Bash', input: {'command': command}),
          isTrue,
          reason: command,
        );
      }
    });

    test('reading, building and editing are never polls', () {
      for (final tool in ['Read', 'Write', 'Edit', 'Grep']) {
        expect(
          isPollingAction(toolName: tool, input: {'file_path': '/a/b'}),
          isFalse,
          reason: tool,
        );
      }
      for (final command in [
        'dart analyze',
        'git status',
        'grep -rn foo lib',
        'cat notes.txt',
        'npm test',
      ]) {
        expect(
          isPollingAction(toolName: 'Bash', input: {'command': command}),
          isFalse,
          reason: command,
        );
      }
    });
  });

  group('RunawayReminder', () {
    test('same action repeated N times reminds once, then stays quiet', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(obs(input: {'a': 1})), isNull);
      expect(r.observe(obs(input: {'a': 1})), isNull);
      final reminder = r.observe(obs(input: {'a': 1}));
      expect(reminder, isNotNull);
      expect(reminder, contains('3 times in a row'));
      // Even further identical repeats produce no second reminder.
      expect(r.observe(obs(input: {'a': 1})), isNull);
      expect(r.observe(obs(input: {'a': 1})), isNull);
    });

    test('below the threshold there is no reminder', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(obs(input: {'a': 1})), isNull);
      expect(r.observe(obs(input: {'a': 1})), isNull);
    });

    test('same error family repeated N times reminds', () {
      final r = RunawayReminder(threshold: 3);
      expect(
        r.observe(obs(input: {'i': 1}, errorFamily: 'No file is there.')),
        isNull,
      );
      expect(
        r.observe(obs(input: {'i': 2}, errorFamily: 'No file is there.')),
        isNull,
      );
      // Distinct action keys, so only the error signal can fire.
      final reminder = r.observe(
        obs(input: {'i': 3}, errorFamily: 'No file is there.'),
      );
      expect(reminder, isNotNull);
      expect(reminder, contains('same kind of error'));
    });

    test('a different action or non-error breaks the streak', () {
      final r = RunawayReminder(threshold: 3);
      r.observe(obs(input: {'a': 1}));
      r.observe(obs(input: {'a': 1}));
      // Switching resets the streak to 1; no reminder on the 2nd 'other'.
      expect(r.observe(obs(input: {'a': 2})), isNull);
      expect(r.observe(obs(input: {'a': 2})), isNull);
      // The fresh streak reaches 3 on its own third call.
      expect(r.observe(obs(input: {'a': 2})), isNotNull);

      final e = RunawayReminder(threshold: 3);
      e.observe(obs(input: {'i': 1}, errorFamily: 'boom'));
      e.observe(obs(input: {'i': 2}, errorFamily: 'boom'));
      e.observe(obs(input: {'i': 3}, outputText: 'fresh work')); // non-error resets error streak
      expect(e.observe(obs(input: {'i': 4}, errorFamily: 'boom')), isNull);
      expect(e.observe(obs(input: {'i': 5}, errorFamily: 'boom')), isNull);
    });

    test('reminder carries the temporary / do-not-save declaration', () {
      final r = RunawayReminder(threshold: 3);
      r.observe(obs(input: {'a': 1}));
      r.observe(obs(input: {'a': 1}));
      final reminder = r.observe(obs(input: {'a': 1}))!;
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
      r.observe(obs(input: {'a': 1}));
      r.observe(obs(input: {'a': 1}));
      expect(r.observe(obs(input: {'a': 1})), isNotNull);
      r.reset();
      expect(r.observe(obs(input: {'a': 1})), isNull);
      expect(r.observe(obs(input: {'a': 1})), isNull);
      expect(r.observe(obs(input: {'a': 1})), isNotNull);
    });
  });

  group('abab_action_cycle', () {
    RunawayObservation batch(String batchKey, String action) => obs(
      actionKey: action,
      toolName: 'Bash',
      input: {'n': action},
      outputText: '',
      batchKey: batchKey,
    );

    List<String> cycle(RunawayReminder r, List<String> keys) => [
      for (final key in keys) ...[
        r.observe(batch(key, 'one-$key')) ?? '',
        r.observe(batch(key, 'two-$key')) ?? '',
      ],
    ];

    test('A B A B A B reminds once, and the episode does not repeat', () {
      final r = RunawayReminder(threshold: 3);
      final first = cycle(r, ['A', 'B', 'A', 'B', 'A', 'B']);
      final reminder = first.where((s) => s.isNotEmpty).toList();
      expect(reminder, hasLength(1));
      expect(reminder.single, contains('alternating'));
      // The same episode keeps going: no second reminder.
      final more = cycle(r, ['A', 'B', 'A', 'B', 'A', 'B']);
      expect(more.where((s) => s.isNotEmpty), isEmpty);
    });

    test('an interrupting action C resets the episode', () {
      final r = RunawayReminder(threshold: 3);
      expect(
        cycle(r, ['A', 'B', 'A', 'B', 'A']).where((s) => s.isNotEmpty),
        isEmpty,
      );
      expect(r.observe(batch('C', 'real work')), isNull);
      // A fresh A/B pair has to build its cycles again.
      final again = cycle(r, ['A', 'B', 'A', 'B', 'A', 'B']);
      final reminder = again.where((s) => s.isNotEmpty).toList();
      expect(reminder, hasLength(1));
      expect(reminder.single, contains('alternating'));
    });

    test('no reminder before a full A/B pair of cycles', () {
      final r = RunawayReminder(threshold: 3);
      final seen = cycle(r, ['A', 'B', 'A', 'B', 'A']);
      expect(seen.where((s) => s.isNotEmpty), isEmpty);
    });
  });

  group('polling_repeat', () {
    var pollStep = 0;
    RunawayObservation poll(String id, {String output = 'still running'}) => obs(
      actionKey: 'TaskOutput\u0000${actionFingerprint({'task_id': id, 'n': pollStep++})}',
      toolName: 'TaskOutput',
      input: {'task_id': id},
      outputText: output,
    );

    test('the same poll with no progress reminds', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(poll('t1')), isNull);
      expect(r.observe(poll('t1')), isNull);
      final reminder = r.observe(poll('t1'));
      expect(reminder, isNotNull);
      expect(
        reminder,
        anyOf(contains('wait or status check'), contains('same progress')),
      );
    });

    test('new output resets the polling streak', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(poll('t1', output: 'step 1 done')), isNull);
      expect(r.observe(poll('t1', output: 'step 2 done')), isNull);
      expect(r.observe(poll('t1', output: 'step 3 done')), isNull);
      expect(r.observe(poll('t1', output: 'step 4 done')), isNull);
      expect(r.observe(poll('t1', output: 'step 5 done')), isNull);
    });

    test('real work between polls resets the streak', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(poll('t1')), isNull);
      expect(r.observe(poll('t1')), isNull);
      expect(
        r.observe(
          obs(
            toolName: 'Edit',
            input: {'file_path': '/a'},
            outputText: 'changed',
          ),
        ),
        isNull,
      );
      expect(r.observe(poll('t1')), isNull);
      expect(r.observe(poll('t1')), isNull);
      expect(r.observe(poll('t1')), isNotNull);
    });

    test('waiting on different things never piles up', () {
      final r = RunawayReminder(threshold: 3);
      for (final id in ['t1', 't2', 't3', 't4', 't5']) {
        expect(r.observe(poll(id, output: 'state of $id')), isNull);
      }
    });

    test('Bash wait commands count as polls', () {
      final r = RunawayReminder(threshold: 3);
      for (var i = 0; i < 2; i++) {
        expect(
          r.observe(
            obs(
              toolName: 'Bash',
              input: {'command': 'sleep 2'},
              outputText: 'waiting',
            ),
          ),
          isNull,
        );
      }
      final reminder = r.observe(
        obs(
          toolName: 'Bash',
          input: {'command': 'sleep 2'},
          outputText: 'waiting',
        ),
      );
      expect(reminder, isNotNull);
    });

    test('normal consecutive reads of different files are not polling', () {
      final r = RunawayReminder(threshold: 3);
      for (final path in ['a.dart', 'b.dart', 'c.dart', 'd.dart', 'e.dart']) {
        expect(
          r.observe(
            obs(
              toolName: 'Read',
              input: {'file_path': path},
              outputText: 'contents of $path',
            ),
          ),
          isNull,
          reason: path,
        );
      }
    });
  });

  group('unchanged_progress_repeat', () {
    test('the same progress fingerprint reminds', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(obs(input: {'a': 1}, outputText: 'no change')), isNull);
      expect(r.observe(obs(input: {'a': 2}, outputText: 'no change')), isNull);
      final reminder = r.observe(
        obs(input: {'a': 3}, outputText: 'no change'),
      );
      expect(reminder, isNotNull);
      expect(reminder, contains('same progress'));
    });

    test('a report that keeps growing is not "unchanged"', () {
      final r = RunawayReminder(threshold: 3);
      var text = 'log\n';
      for (var i = 0; i < 8; i++) {
        text = '$text${'x' * 2000}\n';
        expect(
          r.observe(obs(input: {'a': i}, outputText: text)),
          isNull,
          reason: 'round $i',
        );
      }
    });

    test('a changed fingerprint resets the streak', () {
      final r = RunawayReminder(threshold: 3);
      expect(r.observe(obs(input: {'a': 1}, outputText: 'phase one')), isNull);
      expect(r.observe(obs(input: {'a': 2}, outputText: 'phase one')), isNull);
      expect(r.observe(obs(input: {'a': 3}, outputText: 'phase two changed')), isNull);
      expect(r.observe(obs(input: {'a': 4}, outputText: 'phase two')), isNull);
      expect(r.observe(obs(input: {'a': 5}, outputText: 'phase two')), isNull);
    });

    test('transient noise alone is not a change', () {
      final r = RunawayReminder(threshold: 3);
      expect(
        r.observe(obs(input: {'a': 1}, outputText: 'waiting\nElapsed: 1s')),
        isNull,
      );
      expect(
        r.observe(obs(input: {'a': 2}, outputText: 'waiting\nElapsed: 2s')),
        isNull,
      );
      final reminder = r.observe(
        obs(input: {'a': 3}, outputText: 'waiting\nElapsed: 3s'),
      );
      expect(reminder, isNotNull);
    });
  });

  group('one observation, one reminder', () {
    test('the first signal to cross wins and the turn goes quiet after', () {
      final r = RunawayReminder(threshold: 2);
      // The same failing poll twice: the error, the poll and the progress
      // streaks cross at once; exactly one reminder comes out.
      for (var i = 0; i < 1; i++) {
        expect(
          r.observe(
            obs(
              toolName: 'TaskOutput',
              input: {'task_id': 't1'},
              outputText: 'busy',
              errorFamily: 'timed out',
            ),
          ),
          isNull,
        );
      }
      final reminder = r.observe(
        obs(
          toolName: 'TaskOutput',
          input: {'task_id': 't1'},
          outputText: 'busy',
          errorFamily: 'timed out',
        ),
      );
      expect(reminder, isNotNull);
      expect(reminder, contains('<system-reminder>'));
      expect(r.observe(obs(input: {'x': 1})), isNull);
    });
  });
}

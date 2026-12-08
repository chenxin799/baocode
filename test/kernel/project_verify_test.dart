// The project check behind the `Stop` gate: `.baocode/verify.json`
// parsing, output truncation, fail-open orchestration, and the real
// file/process behavior those pure units stand in for.

import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/claude_code/project_verify.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ProjectVerifyConfig.parse', () {
    test('reads a full config', () {
      final config = ProjectVerifyConfig.parse(
        '{"command": "npm run check", "timeoutSeconds": 20, '
        '"enabled": true, "when": "always"}',
      );
      expect(config, isNotNull);
      expect(config!.command, 'npm run check');
      expect(config.timeout, const Duration(seconds: 20));
      expect(config.always, isTrue);
    });

    test('defaults to 15s and touched-only', () {
      final config = ProjectVerifyConfig.parse('{"command": "make check"}');
      expect(config, isNotNull);
      expect(config!.timeout, const Duration(seconds: 15));
      expect(config.always, isFalse);
    });

    test('reads comments like the rest of the app config', () {
      final config = ProjectVerifyConfig.parse(
        '{\n'
        '  // Keep the typecheck fast.\n'
        '  "command": "npm run check",\n'
        '  "timeoutSeconds": 5,\n'
        '}',
      );
      expect(config, isNotNull);
      expect(config!.command, 'npm run check');
      expect(config.timeout, const Duration(seconds: 5));
    });

    test('clamps the timeout into 1..60s', () {
      expect(
        ProjectVerifyConfig.parse(
          '{"command": "x", "timeoutSeconds": 0}',
        )!.timeout,
        const Duration(seconds: 1),
      );
      expect(
        ProjectVerifyConfig.parse(
          '{"command": "x", "timeoutSeconds": 999}',
        )!.timeout,
        const Duration(seconds: 60),
      );
    });

    test('missing, empty, disabled, or broken configs read as absent', () {
      expect(ProjectVerifyConfig.parse('{}'), isNull);
      expect(ProjectVerifyConfig.parse('{"command": "  "}'), isNull);
      expect(
        ProjectVerifyConfig.parse(
          '{"command": "x", "enabled": false}',
        ),
        isNull,
      );
      expect(ProjectVerifyConfig.parse('{broken'), isNull);
      expect(ProjectVerifyConfig.parse('[]'), isNull);
    });
  });

  group('truncateVerifyOutput', () {
    test('keeps short output whole', () {
      expect(truncateVerifyOutput('oops'), 'oops');
    });

    test('keeps the head and tail of long output', () {
      final head = List.filled(1500, 'h').join();
      final tail = List.filled(1500, 't').join();
      final output = '$head ${List.filled(5000, 'm').join()} $tail';
      final cut = truncateVerifyOutput(output);
      expect(cut.length, lessThan(output.length));
      expect(cut, contains(head.substring(0, 100)));
      expect(cut, contains(tail.substring(tail.length - 100)));
      expect(cut, contains('truncated'));
    });
  });

  group('runProjectVerify', () {
    test('skips without a config, and on broken JSON', () async {
      var ran = false;
      Future<ProjectVerifyOutcome> runner({
        required String cwd,
        required String command,
        required Duration timeout,
      }) async {
        ran = true;
        return ProjectVerifyOutcome.pass('');
      }

      expect(
        await runProjectVerify(
          cwd: '/p',
          hasEdits: true,
          readFile: (_) async => null,
          runCommand: runner,
        ),
        isNull,
      );
      expect(
        await runProjectVerify(
          cwd: '/p',
          hasEdits: true,
          readFile: (_) async => '{broken',
          runCommand: runner,
        ),
        isNull,
      );
      expect(ran, isFalse);
    });

    test('skips untouched turns unless configured always', () async {
      var runs = 0;
      Future<ProjectVerifyOutcome> runner({
        required String cwd,
        required String command,
        required Duration timeout,
      }) async {
        runs += 1;
        return ProjectVerifyOutcome.pass('');
      }

      expect(
        await runProjectVerify(
          cwd: '/p',
          hasEdits: false,
          readFile: (_) async => '{"command": "x"}',
          runCommand: runner,
        ),
        isNull,
      );
      expect(runs, 0);
      expect(
        await runProjectVerify(
          cwd: '/p',
          hasEdits: false,
          readFile: (_) async => '{"command": "x", "when": "always"}',
          runCommand: runner,
        ),
        isNotNull,
      );
      expect(runs, 1);
    });

    test('a runner that never starts fails open', () async {
      expect(
        await runProjectVerify(
          cwd: '/p',
          hasEdits: true,
          readFile: (_) async => '{"command": "x"}',
          runCommand: ({required cwd, required command, required timeout}) async {
            throw const ProcessException('sh', ['-c']);
          },
        ),
        isNull,
      );
    });
  });

  group('project verify on this machine', () {
    test('reads the config file, missing reads as null', () async {
      final root = await Directory.systemTemp.createTemp('verify-read');
      addTearDown(() => root.delete(recursive: true));
      expect(await defaultVerifyFileReader(root.path), isNull);
      final dir = Directory('${root.path}/.baocode')..createSync();
      File('${dir.path}/verify.json').writeAsStringSync(
        '{// a comment\n"command": "echo hi"\n}',
      );
      expect(
        await defaultVerifyFileReader(root.path),
        contains('echo hi'),
      );
    });

    test('a passing command passes', () async {
      final outcome = await defaultVerifyRunner(
        cwd: Directory.systemTemp.path,
        command: 'echo hello',
        timeout: const Duration(seconds: 10),
      );
      expect(outcome.failed, isFalse);
      expect(outcome.timedOut, isFalse);
      expect(outcome.exitCode, 0);
      expect(outcome.output, contains('hello'));
    });

    test('a failing command fails', () async {
      final outcome = await defaultVerifyRunner(
        cwd: Directory.systemTemp.path,
        command: 'exit 3',
        timeout: const Duration(seconds: 10),
      );
      expect(outcome.failed, isTrue);
      expect(outcome.timedOut, isFalse);
      expect(outcome.exitCode, isNot(0));
    });

    test('a slow command times out', () async {
      final outcome = await defaultVerifyRunner(
        cwd: Directory.systemTemp.path,
        command: Platform.isWindows
            ? 'ping -n 6 127.0.0.1 >NUL'
            : 'sleep 5',
        timeout: const Duration(seconds: 1),
      );
      expect(outcome.timedOut, isTrue);
      expect(outcome.failed, isTrue);
    });
  });
}

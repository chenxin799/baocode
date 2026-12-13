import 'dart:io';

import 'package:bao_agent/src/permissions/shell_command.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  group('dynamic words', () {
    test('expansions are marked, literals and single quotes are not', () {
      final expanded = ShellCommand.tokenizeWords(r'cat $HOME/.ssh/id_rsa');
      expect(expanded[1].hasExpansion, isTrue);
      expect(expanded[1].isDynamic, isTrue);
      expect(
        ShellCommand.tokenizeWords(r'cat "$HOME/x"')[1].hasExpansion,
        isTrue,
      );
      expect(
        ShellCommand.tokenizeWords(r"cat '$HOME/x'")[1].hasExpansion,
        isFalse,
      );
      expect(
        ShellCommand.tokenizeWords(r"cat '$HOME/x'")[1].isDynamic,
        isFalse,
      );
      expect(
        ShellCommand.tokenizeWords(r'cat \$HOME/x')[1].hasExpansion,
        isFalse,
      );
      expect(
        ShellCommand.tokenizeWords(r'cat `whoami`')[1].hasExpansion,
        isTrue,
      );
      expect(ShellCommand.tokenizeWords('cat ~root/x')[1].hasExpansion, isTrue);
      expect(ShellCommand.tokenizeWords('cat ~/x')[1].hasExpansion, isFalse);
      final glob = ShellCommand.tokenizeWords('ls *.dart');
      expect(glob[1].hasGlob, isTrue);
      expect(glob[1].hasExpansion, isFalse);
      expect(glob[1].isDynamic, isTrue);
    });

    test('a referenced assignment stays dynamic after it is dropped', () {
      final parsed = ShellCommand.parse(r'TARGET=~/.ssh/id_rsa cat $TARGET');
      final words = parsed.typedWords.single;
      expect(words.map((w) => w.text), ['cat', r'$TARGET']);
      expect(words[1].hasExpansion, isTrue);
      expect(words[1].isDynamic, isTrue);
      expect(ShellCommand.parse(r'cat $HOME/x').hasDynamicWord, isTrue);
      expect(isReadOnlyCommand(r'cat $HOME/x'), isFalse);
      expect(isReadOnlyCommand('cat package.json'), isTrue);
    });
  });

  group('input redirects', () {
    test('< file is modelled; heredoc, here-string and <& are not', () {
      final input = ShellCommand.parse('cat < /etc/shadow');
      expect(input.inputRedirects, ['/etc/shadow']);
      expect(input.inputRedirectWords.single.text, '/etc/shadow');
      expect(input.inputRedirectWords.single.hasExpansion, isFalse);
      expect(input.hasDynamicInputRedirect, isFalse);

      final dynamicInput = ShellCommand.parse(r'cat < $FILE');
      expect(dynamicInput.inputRedirects, [r'$FILE']);
      expect(dynamicInput.inputRedirectWords.single.hasExpansion, isTrue);
      expect(dynamicInput.hasDynamicInputRedirect, isTrue);

      expect(
        ShellCommand.parse("cat <<'EOF'\nhello\nEOF").inputRedirects,
        isEmpty,
      );
      expect(ShellCommand.parse("cat <<< 'a b'").inputRedirects, isEmpty);
      expect(ShellCommand.parse('cat <&2').inputRedirects, isEmpty);
      expect(ShellCommand.parse('ls 2>&1').inputRedirects, isEmpty);
      expect(ShellCommand.parse('ls 2>&1').redirects, isEmpty);
    });

    test('&>file is an output redirect with a typed target', () {
      final parsed = ShellCommand.parse('ls &>out.txt');
      expect(parsed.redirects, ['out.txt']);
      expect(parsed.redirectWords.single.text, 'out.txt');
      expect(parsed.inputRedirects, isEmpty);
    });
  });

  group('the four live commands are no longer auto-allowed', () {
    late Harness h;
    tearDown(() => h.dispose());

    Future<Map<String, Object?>> deny(Map<String, Object?> _) async => {
      'behavior': 'deny',
      'message': 'No.',
    };

    Future<void> bashAsks(String command, {String? mode}) async {
      h = await Harness.start(files: {'x.txt': 'x\n'}, permissionMode: mode);
      final ssh = Directory(p.join(h.root, '.ssh'))..createSync();
      File(p.join(ssh.path, 'id_rsa')).writeAsStringSync('SECRET\n');
      File(p.join(h.root, '.bashrc')).writeAsStringSync('ORIGINAL\n');
      h.onPermission = deny;
      h.model.script.addAll([
        Reply.tool('Bash', {'command': command, 'description': 'Run'}),
        Reply.text('ok'),
      ]);
      await h.turn('go');
      expect(h.permissionRequests, hasLength(1), reason: command);
      expect(h.permissionRequests.single['tool_name'], 'Bash');
      expect(h.toolResults.single['is_error'], isTrue);
    }

    test(r'cat $HOME/.ssh/id_rsa asks', () async {
      await bashAsks(r'cat $HOME/.ssh/id_rsa');
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'safetyCheck',
      );
    });

    test('an assigned variable referenced later asks', () async {
      await bashAsks(r'TARGET=~/.ssh/id_rsa cat $TARGET');
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'safetyCheck',
      );
    });

    test('cat < /etc/shadow asks', () async {
      await bashAsks('cat < /etc/shadow');
      expect(h.permissionRequests.single['blocked_path'], '/etc/shadow');
    });

    test(r'acceptEdits: cp x $HOME/.bashrc asks', () async {
      await bashAsks(r'cp x.txt $HOME/.bashrc', mode: 'acceptEdits');
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'safetyCheck',
      );
      expect(File(p.join(h.root, '.bashrc')).readAsStringSync(), 'ORIGINAL\n');
    });

    test('acceptEdits: cp to a protected name reuses the Edit list', () async {
      await bashAsks('cp x.txt ~/.bashrc', mode: 'acceptEdits');
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'safetyCheck',
      );
      expect(File(p.join(h.root, '.bashrc')).readAsStringSync(), 'ORIGINAL\n');
    });

    test('acceptEdits: rm of a protected name still asks', () async {
      await bashAsks('rm .bashrc', mode: 'acceptEdits');
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'safetyCheck',
      );
    });
  });

  group('symlink identities', () {
    late Harness h;
    tearDown(() => h.dispose());

    Future<Map<String, Object?>> deny(Map<String, Object?> _) async => {
      'behavior': 'deny',
      'message': 'No.',
    };

    Harness startWithLink() {
      final ssh = Directory(p.join(h.root, '.ssh'))..createSync();
      File(p.join(ssh.path, 'id_rsa')).writeAsStringSync('SECRET\n');
      Link(p.join(h.cwd, 'link')).createSync(ssh.path);
      return h;
    }

    test(
      'Read through a workspace link to ~/.ssh asks',
      () async {
        h = await Harness.start();
        startWithLink();
        h.onPermission = deny;
        h.model.script.addAll([
          Reply.tool('Read', {'file_path': p.join(h.cwd, 'link', 'id_rsa')}),
          Reply.text('ok'),
        ]);
        await h.turn('read');
        expect(h.permissionRequests, hasLength(1));
        expect(
          h.permissionRequests.single['decision_reason_type'],
          'safetyCheck',
        );
        expect(h.toolResults.single['is_error'], isTrue);
      },
      skip: Platform.isWindows ? 'no symlinks in this test on Windows' : false,
    );

    test(
      'a dangling link to a sensitive folder asks instead of crashing',
      () async {
        h = await Harness.start();
        Directory(p.join(h.root, '.ssh')).createSync();
        Link(p.join(h.cwd, 'dangling'))
            .createSync(p.join(h.root, '.ssh', 'missing'));
        h.onPermission = deny;
        h.model.script.addAll([
          Reply.tool('Read', {
            'file_path': p.join(h.cwd, 'dangling', 'id_rsa'),
          }),
          Reply.text('ok'),
        ]);
        await h.turn('read');
        expect(h.permissionRequests, hasLength(1));
        expect(h.toolResults.single['is_error'], isTrue);
      },
      skip: Platform.isWindows ? 'no symlinks in this test on Windows' : false,
    );

    test(
      'acceptEdits: cp through a link into ~/.ssh asks',
      () async {
        h = await Harness.start(
          files: {'x.txt': 'x\n'},
          permissionMode: 'acceptEdits',
        );
        startWithLink();
        h.onPermission = deny;
        h.model.script.addAll([
          Reply.tool('Bash', {
            'command': 'cp x.txt link/new_key',
            'description': 'Copy',
          }),
          Reply.text('ok'),
        ]);
        await h.turn('go');
        expect(h.permissionRequests, hasLength(1));
        expect(File(p.join(h.root, '.ssh', 'new_key')).existsSync(), isFalse);
      },
      skip: Platform.isWindows ? 'no symlinks in this test on Windows' : false,
    );
  });

  group('ordinary commands are not asked about', () {
    late Harness h;
    tearDown(() => h.dispose());

    test('reads, searches, stream redirects and heredocs pass', () async {
      h = await Harness.start(
        files: {'package.json': '{}\n', 'lib/a.txt': 'foo\n'},
      );
      h.model.script.addAll([
        Reply.tools([
          ('Bash', {'command': 'cat package.json', 'description': 'Read'}),
          ('Bash', {'command': 'grep -rn foo lib/', 'description': 'Search'}),
          ('Bash', {'command': 'ls 2>&1', 'description': 'List'}),
          (
            'Bash',
            {'command': 'cat <<EOF\nhello\nEOF', 'description': 'Heredoc'},
          ),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('look');
      expect(h.permissionRequests, isEmpty);
      expect(h.toolResults.every((r) => r['is_error'] != true), isTrue);
    });

    test('acceptEdits: cp with &> to a workspace file passes', () async {
      h = await Harness.start(
        files: {'x.txt': 'x\n'},
        permissionMode: 'acceptEdits',
      );
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'cp x.txt copy.txt &>cp.log',
          'description': 'Copy',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('go');
      expect(h.permissionRequests, isEmpty);
      expect(File(p.join(h.cwd, 'copy.txt')).existsSync(), isTrue);
    });
  });
}

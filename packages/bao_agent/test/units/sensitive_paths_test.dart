import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/src/permissions/sensitive_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  group('isSensitivePath', () {
    test('secrets by name, prefix, suffix, extension and directory', () {
      for (final path in [
        '/work/app/.env',
        '/work/app/.env.local',
        '/work/app/.ENV.PROD',
        '/work/app/id_rsa',
        '/work/app/ID_ED25519',
        '/work/app/server.key',
        '/work/app/cert.PEM',
        '/work/app/bundle.p12',
        '/work/app/creds.pfx',
        '/work/app/credentials',
        '/work/app/.netrc',
        '/work/app/secrets.json',
        '/work/app/db.secret',
        '/home/me/.ssh/id_rsa',
        '/home/me/.aws/credentials',
        '/home/me/.gnupg/private-keys-v1.d/x',
        '/home/me/.config/gcloud/application_default_credentials.json',
        r'C:\work\app\.env',
      ]) {
        expect(isSensitivePath(path), isTrue, reason: path);
      }
    });

    test('ordinary files and public keys are not sensitive', () {
      for (final path in [
        '/work/app/a.txt',
        '/work/app/env-sample.txt',
        '/work/app/id_rsa.pub',
        '/home/me/.config/some-app/settings.json',
        '/work/app/keyboard.dart',
        '',
      ]) {
        expect(isSensitivePath(path), isFalse, reason: path);
      }
    });
  });

  group('sensitive reads and commands', () {
    late Harness h;
    tearDown(() => h.dispose());

    test('a workspace .env read is asked about, not auto-allowed', () async {
      h = await Harness.start(files: {'.env': 'SECRET=1'});
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': p.join(h.cwd, '.env')}),
        Reply.text('ok'),
      ]);
      h.onPermission = (_) async => {
        'behavior': 'deny',
        'message': 'No.',
      };
      await h.turn('read');
      final asked = h.permissionRequests.single;
      expect(asked['decision_reason_type'], 'safetyCheck');
      expect(jsonEncode(asked['permission_suggestions']), contains('addRules'));
      expect(h.toolResults.single['is_error'], isTrue);
    });

    test('an ordinary workspace read is still auto-allowed', () async {
      h = await Harness.start(files: {'a.txt': 'hello\n'});
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': p.join(h.cwd, 'a.txt')}),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      expect(h.permissionRequests, isEmpty);
      expect(h.toolResults.single['content'], contains('hello'));
    });

    test('an outside sensitive file keeps the existing workingDir ask',
        () async {
      final outside = Directory.systemTemp
          .createTempSync('outside_')
          .resolveSymbolicLinksSync();
      addTearDown(() => Directory(outside).deleteSync(recursive: true));
      File(p.join(outside, '.env')).writeAsStringSync('SECRET=2');
      h = await Harness.start();
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': p.join(outside, '.env')}),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'workingDir',
      );
    });

    test('an explicit allow rule wins over the sensitive list', () async {
      h = await Harness.start(
        files: {'.env': 'SECRET=3'},
        settings: {
          'permissions': {
            'allow': ['Read(./.env)'],
          },
        },
      );
      h.model.script.addAll([
        Reply.tool('Read', {'file_path': p.join(h.cwd, '.env')}),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      expect(h.permissionRequests, isEmpty);
      expect(h.toolResults.single['content'], contains('SECRET=3'));
    });

    test('a shell profile stays protected and .claude/worktrees does not',
        () async {
      h = await Harness.start(permissionMode: 'acceptEdits');
      h.model.script.addAll([
        Reply.tool('Write', {
          'file_path': p.join(h.cwd, '.bashrc'),
          'content': 'x',
        }),
        Reply.tool('Write', {
          'file_path': p.join(h.cwd, '.claude', 'worktrees', 'x', 'a.txt'),
          'content': 'x',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('write');
      expect(h.permissionRequests, hasLength(1));
      expect(
        h.permissionRequests.single['decision_reason_type'],
        'safetyCheck',
      );
      expect(
        (h.permissionRequests.single['input'] as Map)['file_path'],
        p.join(h.cwd, '.bashrc'),
      );
    });

    test('a read-only command naming a workspace .env is asked about',
        () async {
      h = await Harness.start(files: {'.env': 'SECRET=4'});
      h.model.script.addAll([
        Reply.tool('Bash', {
          'command': 'cat ${p.join(h.cwd, '.env')}',
          'description': 'Read env',
        }),
        Reply.text('ok'),
      ]);
      await h.turn('read');
      expect(h.permissionRequests, hasLength(1));
      expect(h.permissionRequests.single['tool_name'], 'Bash');
    });
  });
}

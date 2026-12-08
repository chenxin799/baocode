import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show FileIndex;
import 'package:bao_remote/local.dart'
    show ClaudeCli, ClaudeDownloadProgress, ClaudeRuntime, ManagedClaude;
import 'package:baocode/kernel/claude_code/core_ripgrep_io.dart';
import 'package:baocode/kernel/claude_code/local_claude_io.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'rg on the core\'s PATH runs Claude Code\'s build as ripgrep (#883)',
    () async {
      final temp = await Directory.systemTemp.createTemp('core_ripgrep');
      addTearDown(() => temp.delete(recursive: true));
      // Says what it was run as, and with what.
      final build = File(p.join(temp.path, "it's claude"))
        ..writeAsStringSync('#!/bin/sh\necho "\$ARGV0" "\$@"\n');
      await Process.run('chmod', ['755', build.path]);

      final bin = await CoreRipgrep.writeShims(
        p.join(temp.path, 'bin'),
        build.path,
      );
      final result = await Process.run(
        'sh',
        ['-c', 'rg --files "a b"'],
        environment: {'PATH': '$bin:/usr/bin:/bin'},
      );
      expect(result.stdout, 'rg --files a b\n');

      // Written again only where it changed.
      final shim = File(p.join(bin, 'rg'));
      final written = shim.lastModifiedSync();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await CoreRipgrep.writeShims(bin, build.path);
      expect(shim.lastModifiedSync(), written);

      // cmd.exe's too, on Windows.
      await CoreRipgrep.writeShims(bin, r'C:\b\claude.exe', windows: true);
      expect(
        File(p.join(bin, 'rg.cmd')).readAsStringSync(),
        contains(r'"C:\b\claude.exe" %*'),
      );
    },
    skip: Platform.isWindows ? 'POSIX shell scripts' : null,
  );

  test('a missing CLI is located once and logged once', () async {
    final temp = await Directory.systemTemp.createTemp('core_ripgrep');
    addTearDown(() {
      temp.deleteSync(recursive: true);
      LocalClaude.runtime = null;
      CoreRipgrep.resetForTest();
      CoreRipgrep.missingRetryAfter = const Duration(minutes: 10);
    });
    CoreRipgrep.resetForTest();
    final runtime = _MissingRuntime(
      managed: ManagedClaude(p.join(temp.path, 'claude')),
      platform: 'test',
    );
    LocalClaude.runtime = runtime;
    final logged = <String>[];
    final printed = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logged.add(message);
    };
    addTearDown(() => debugPrint = printed);
    // No `rg` of its own: the empty folder masks the machine's PATH.
    final environment = {'PATH': temp.path, 'Path': temp.path};

    await CoreRipgrep.addTo(environment);
    await CoreRipgrep.addTo(environment);

    expect(runtime.locates, 1);
    expect(
      logged.where((line) => line.contains('No ripgrep for the core')),
      hasLength(1),
    );
    expect(environment.containsKey(FileIndex.multicallVariable), isFalse);

    // A CLI installed since is still picked up once the wait passes.
    CoreRipgrep.missingRetryAfter = Duration.zero;
    await CoreRipgrep.addTo(environment);
    expect(runtime.locates, 2);
  });
}

/// A runtime with no CLI: locating it throws, and counts how often.
class _MissingRuntime extends ClaudeRuntime {
  _MissingRuntime({required super.managed, required super.platform});

  int locates = 0;

  @override
  Future<ClaudeCli> locate({ClaudeDownloadProgress? onDownload}) async {
    locates++;
    throw StateError('no CLI here');
  }
}

import 'dart:io';

import 'package:baocode/bots/bot_folders.dart';
import 'package:baocode/bots/bots.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late KernelDescriptor kernel;
  kernel = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    icon: Icons.auto_awesome_rounded,
    description: '',
    create: (context) =>
        ClaudeCodeKernel(kernel, context, start: MockClaudeCodeTransport.start),
  );
  late Workspace workspace;
  late Bots bots;
  late DateTime now;

  setUp(() async {
    final app = Directory.systemTemp.createTempSync('bots-prune-app').path;
    addTearDown(() => Directory(app).deleteSync(recursive: true));
    workspace = Workspace(kernels: [kernel], projects: [Project('app', app)]);
    now = DateTime(2026, 10, 29, 14);
    bots = Bots(
      workspace: workspace,
      folders: MemoryBotFolders(),
      store: MemoryPreferenceStore(),
      clock: () => now,
      computer: () async => 'Test computer',
    );
    await bots.start();
  });

  tearDown(() {
    bots.dispose();
    workspace.dispose();
  });

  test('a bot conversation closed is dropped from the followed', () async {
    final bot = bots.bots.single;
    final thread = bots.threadFor(bot);
    expect(bots.followedCount, 1);

    // Its conversation goes: the session is disposed with the thread.
    workspace.delete(thread);
    await pumpEventQueue();
    expect(
      bots.followedCount,
      0,
      reason: 'closed sessions are not followed on holding their '
          'transcripts',
    );

    final again = bots.threadFor(bot);
    expect(identical(again, thread), isFalse);
    expect(bots.followedCount, 1, reason: 'the new conversation followed');
  });

  test('a group member conversation closed is dropped from the followed',
      () async {
    final bot = bots.bots.single;
    final groups = bots.groups;
    final group = groups.save(name: 'g', members: [bot.id]);
    groups.tell = null;
    groups.send(group.id, text: 'hello');
    await pumpEventQueue();
    expect(groups.followedCount, 1);

    groups.turnEnded(group.id, bot.id, '<bot_say>hi</bot_say>');
    final thread = bots.threadOf(bot)!;
    workspace.delete(thread);
    await pumpEventQueue();
    // Following anew (the bot's new conversation, told of the group)
    // drops the closed session first.
    bots.threadFor(bot);
    groups.send(group.id, text: 'again');
    await pumpEventQueue();
    expect(
      groups.followedCount,
      1,
      reason: 'the closed session dropped, the new one followed',
    );
  });
}

import 'dart:io';

import 'package:baocode/bots/bot.dart';
import 'package:baocode/bots/bot_folders.dart';
import 'package:baocode/bots/bot_groups.dart';
import 'package:baocode/bots/bots.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stash #21 AC4: `bot_receipts`, the read-only, bounded query of a
/// message's delivery to each recipient (AC1's per-recipient states,
/// AC2's queued/missed/expired and times), for one of the bot's own
/// groups only.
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
  late BotGroups groups;
  late MemoryBotFolders folders;
  late DateTime now;
  late Bot mia, leo, ann;
  late List<(String, String)> told;

  setUp(() async {
    final app = Directory.systemTemp.createTempSync('receipts-app').path;
    addTearDown(() => Directory(app).deleteSync(recursive: true));
    workspace = Workspace(kernels: [kernel], projects: [Project('app', app)]);
    folders = MemoryBotFolders();
    now = DateTime(2026, 11, 12, 14);
    bots = Bots(
      workspace: workspace,
      folders: folders,
      store: MemoryPreferenceStore(),
      chinese: true,
      clock: () => now,
      computer: () async => 'Mac',
    );
    await bots.start();
    mia = bots.save(name: 'Mia', identity: '', abilities: {}, chatOnly: true);
    leo = bots.save(name: 'Leo', identity: '', abilities: {});
    ann = bots.save(name: 'Ann', identity: '', abilities: {});
    told = [];
    groups = bots.groups
      ..tell = (group, member, note) => told.add((member, note));
  });

  tearDown(() {
    bots.dispose();
    workspace.dispose();
  });

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  /// The text a tool called from [bot]'s folder gave, and whether it was
  /// an error.
  Future<({String text, bool error})> call(
    Bot bot,
    String tool,
    Map<String, Object?> arguments,
  ) async {
    final result =
        (await ClaudeSdkTools.handle({
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/call',
              'params': {'name': tool, 'arguments': arguments},
            }, ClaudeSdkCall(cwd: bot.folder)))['result']
            as Map;
    return (
      text: [
        for (final part in result['content'] as List) (part as Map)['text'],
      ].join(),
      error: result['isError'] == true,
    );
  }

  test('a sender reads its message receipts by group, seq and member: '
      'each recipient\'s state and when it moved', () async {
    final group = groups.save(name: '江湖', members: [mia.id, leo.id, ann.id]);
    // Mia writes; idle Leo/Ann -> pending at the write time.
    final sent = await call(mia, 'bot_send', {'to': group.id, 'text': '大家好'});
    expect(sent.error, isFalse);
    expect(sent.text, contains('Said in "江湖" (#1)'));
    expect(sent.text, contains('Leo: pending'));
    // Query #1 by seq before any turn: Leo and Ann pending (written).
    final one = await call(mia, 'bot_receipts', {'group': '江湖', 'seq': 1});
    expect(one.error, isFalse);
    expect(one.text, contains('#1'));
    expect(one.text, contains('Leo: pending'));
    expect(one.text, contains('Ann: pending'));
    // Leo is at work in 别处 (busy within _lost): queued for him, pending
    // for idle Ann. What was written for him but not shown (#1) queues
    // too (AC2 _written: unshown pending -> queued for a busy member).
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    now = now.add(const Duration(seconds: 1));
    groups.send(other.id, text: '@Leo 在吗');
    await wait(20);
    expect(groups.answering(leo.id), other.id);
    final second = await call(mia, 'bot_send', {'to': group.id, 'text': '再来'});
    expect(second.text, contains('#2'));
    expect(second.text, contains('Leo: queued'));
    final toldBefore = told.length;
    final oneAgain = await call(mia, 'bot_receipts', {'group': '江湖', 'seq': 1});
    expect(oneAgain.text, contains('Leo: queued'));
    expect(oneAgain.text, contains('Ann: pending'));
    // Query #2: Leo queued, Ann pending, each with the time it moved.
    final two = await call(mia, 'bot_receipts', {'group': group.id, 'seq': 2});
    expect(two.error, isFalse);
    expect(two.text, contains('Leo: queued, '));
    // The moved time is the queued time (now), shown as a date time.
    expect(
      two.text,
      contains(BotGroups.botTimeOf(now.add(const Duration(seconds: 0)))),
    );
    // Only one recipient: by name, and by id, and by a non-member name.
    final onlyLeo = await call(mia, 'bot_receipts', {
      'group': '江湖',
      'seq': 2,
      'member': 'Leo',
    });
    expect(onlyLeo.text, contains('Leo: queued'));
    expect(onlyLeo.text, isNot(contains('Ann:')));
    final byId = await call(mia, 'bot_receipts', {
      'group': '江湖',
      'seq': 2,
      'member': leo.id,
    });
    expect(byId.text, contains('Leo: queued'));
    final nobody = await call(mia, 'bot_receipts', {
      'group': '江湖',
      'member': 'Nobody',
    });
    expect(nobody.error, isTrue);
    expect(nobody.text, contains('No Nobody'));
    // Read-only: looking tells no one (no new telling since before the
    // queries) and changes no state.
    expect(told.length, toldBefore);
    expect(groups.receipt(group.id, 2)[leo.id]!.state.name, 'queued');
  });

  test('bounded and newest first: count caps the messages, seq narrows to '
      'one; the latest are default first', () async {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    for (var i = 0; i < 5; i++) {
      groups.say(group.id, mia.id, 'm$i');
    }
    final all = await call(mia, 'bot_receipts', {'group': group.id});
    expect(all.error, isFalse);
    // Newest first: #5 before #1.
    expect(all.text.indexOf('#5'), lessThan(all.text.indexOf('#1')));
    final capped = await call(mia, 'bot_receipts', {
      'group': group.id,
      'count': 2,
    });
    expect(capped.text, contains('#5'));
    expect(capped.text, contains('#4'));
    expect(capped.text, isNot(contains('#3')));
    // Past the cap it is still bounded at 50: no more than that.
    for (var i = 0; i < 60; i++) {
      groups.say(group.id, mia.id, 'b$i');
    }
    final big = await call(mia, 'bot_receipts', {'group': group.id});
    final rows = big.text.split('\n').where((l) => l.startsWith('#')).length;
    expect(rows, 20);
    final fifty = await call(mia, 'bot_receipts', {
      'group': group.id,
      'count': 999,
    });
    expect(fifty.text.split('\n').where((l) => l.startsWith('#')).length, 50);
  });

  test('only its own groups: not a group it is not in, not another group\'s '
      'chat or the user\'s private chat', () async {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    final other = groups.save(name: '别处', members: [leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你好');
    groups.send(other.id, text: '@Leo 你好');
    // Mia is not in 别处: by name or by id, refused, no leak of its text.
    final byName = await call(mia, 'bot_receipts', {'group': '别处'});
    expect(byName.error, isTrue);
    expect(byName.text, contains('not in the group'));
    expect(byName.text, isNot(contains('你好')));
    expect(byName.text, isNot(contains('#1')));
    final byId = await call(mia, 'bot_receipts', {'group': other.id});
    expect(byId.error, isTrue);
    // A group no one has: an error, not an empty list.
    final none = await call(mia, 'bot_receipts', {'group': '没有这个群'});
    expect(none.error, isTrue);
    // Its own group: readable.
    final own = await call(mia, 'bot_receipts', {'group': group.id});
    expect(own.error, isFalse);
    expect(own.text, contains('#1'));
    expect(own.text, contains('Leo: pending'));
    // A message Mia wrote: Mia is never a recipient of her own message.
    groups.turnEnded(group.id, mia.id, '');
    final mine = groups.say(group.id, mia.id, '我说的');
    final own2 = await call(mia, 'bot_receipts', {
      'group': group.id,
      'seq': mine.seq,
    });
    expect(own2.text, contains('Leo: '));
    expect(own2.text, isNot(contains('Mia:')));
  });

  test('restarted: the same receipts are queried from the files, with no '
      'model call and no new telling', () async {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 一');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>');
    final before = await call(mia, 'bot_receipts', {'group': group.id});
    expect(before.error, isFalse);
    expect(before.text, contains('#1'));
    // The same folders read fresh (as the app starts again): a new Bots
    // reads the bots, the group and its deliveries from the files.
    final again = Bots(
      workspace: workspace,
      folders: folders,
      store: MemoryPreferenceStore(),
      chinese: true,
      clock: () => now,
      computer: () async => 'Mac',
    );
    addTearDown(again.dispose);
    await again.start();
    again.groups.tell = (g, m, n) {};
    final miaAgain = again.byId(mia.id)!;
    final after = await call(miaAgain, 'bot_receipts', {'group': group.id});
    expect(after.error, isFalse);
    // Same states as before the restart (Mia read #1, Leo pending etc.),
    // and nothing was told to anyone by looking.
    for (final line in before.text.split('\n')) {
      if (line.startsWith('#') || line.startsWith('  ')) {
        expect(after.text, contains(line));
      }
    }
    expect(after.text, contains('Mia: read'));
    expect(after.text, contains('Leo: '));
  });
}

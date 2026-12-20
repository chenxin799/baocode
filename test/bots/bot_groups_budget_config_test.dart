import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bao_link/bao_link.dart'
    show
        linkGroupAskedBudget,
        linkGroupAskedGap,
        linkGroupAskedWindow,
        linkGroupMostAskedBudget,
        linkGroupMostAskedSeconds;
import 'package:baocode/bots/bot.dart';
import 'package:baocode/bots/bot_folders.dart';
import 'package:baocode/bots/bot_group_prompt.dart';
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

/// Stash #24 AC2: the three bot @ budget knobs (askedBudget, askedWindow,
/// askedGap) are per group, default 6 / 10 min / 20 s. A group that sets
/// them uses its own; one that does not uses the BotGroups defaults.
/// Changing one group's leaves another's alone; they survive a restart;
/// bot_save_group and the link's saveGroup both set them; 0 (and less)
/// means no bound / no window / no cooldown.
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
    final app = Directory.systemTemp.createTempSync('groups-budget-app').path;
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
      ..random = Random(1)
      ..tell = (group, member, note) => told.add((member, note));
  });

  tearDown(() {
    bots.dispose();
    workspace.dispose();
  });

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  /// What a tool of the app's called from [cwd] with [arguments] gave:
  /// its text, and whether it was an error.
  Future<({String text, bool error})> call(
    String cwd,
    String tool,
    Map<String, Object?> arguments,
  ) async {
    final result =
        (await ClaudeSdkTools.handle({
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/call',
              'params': {'name': tool, 'arguments': arguments},
            }, ClaudeSdkCall(cwd: cwd)))['result']
            as Map;
    return (
      text: [
        for (final part in result['content'] as List) (part as Map)['text'],
      ].join(),
      error: result['isError'] == true,
    );
  }

  /// How many relays bot @s start in [group]'s 10 tries, ending each turn
  /// so the next @ would start a new one.
  int relaysIn(String group, int tries) {
    var started = 0;
    for (var i = 0; i < tries; i++) {
      final before = groups.relay(group).holder;
      groups.say(group, ann.id, i.isEven ? '@Leo 一' : '@Mia 一');
      final holder = groups.relay(group).holder;
      if (holder != null && holder != before) started++;
      if (holder != null) groups.turnEnded(group, holder, '');
    }
    return started;
  }

  test('a group has the defaults: 6 bot @s in 600 s, askedGap 20 s', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // Not set on the group: the BotGroups defaults are what it uses.
    expect(group.askedBudget, isNull);
    expect(group.askedWindow, isNull);
    expect(group.askedGap, isNull);
    expect(groups.askedBudgetOf(group.id), linkGroupAskedBudget);
    expect(groups.askedWindowOf(group.id), linkGroupAskedWindow);
    expect(groups.askedGapOf(group.id), linkGroupAskedGap);
    expect(groups.askedBudgetOf(group.id), 6);
    expect(groups.askedWindowOf(group.id), 600);
    expect(groups.askedGapOf(group.id), 20);
    // Kept as a default: none of the three is written to the file.
    final kept = jsonDecode(
      utf8.decode(folders.files['/bots/groups/groups.json']!),
    );
    expect((kept as List).single as Map, isNot(contains('askedBudget')));
    expect(kept.single, isNot(contains('askedWindow')));
    expect(kept.single, isNot(contains('askedGap')));
  });

  test('per group and independent: one group\'s budget is not another\'s', () {
    // g1 gets 2 in the window, g2 keeps the defaults (6).
    final g1 = groups.save(
      name: 'g1',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 2,
      askedWindow: 600,
      askedGap: 0,
    );
    final g2 = groups.save(
      name: 'g2',
      members: [mia.id, leo.id, ann.id],
      askedGap: 0,
    );
    expect(g1.askedBudget, 2);
    expect(g2.askedBudget, isNull);
    expect(groups.askedBudgetOf(g2.id), linkGroupAskedBudget);
    // g1: 2 relays start, the 3rd and 4th do not.
    expect(relaysIn(g1.id, 4), 2);
    // g2: still 6 (not affected by g1's spent budget).
    expect(relaysIn(g2.id, 10), linkGroupAskedBudget);
    // Changing g1's leaves g2 as it is.
    groups.save(
      id: g1.id,
      name: 'g1',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 8,
    );
    expect(groups.askedBudgetOf(g2.id), linkGroupAskedBudget);
  });

  test('the group\'s own values are kept, read back and survive a restart', () {
    final kept = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 12,
      askedWindow: 900,
      askedGap: 5,
    );
    final json = jsonDecode(
      utf8.decode(folders.files['/bots/groups/groups.json']!),
    );
    expect((json as List).single, containsPair('askedBudget', 12));
    expect(json.single, containsPair('askedWindow', 900));
    expect(json.single, containsPair('askedGap', 5));
    // A fresh BotGroups reads what was kept.
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) => told.add((member, note));
    addTearDown(again.dispose);
    again.start();
    final back = again.byId(kept.id)!;
    expect(back.askedBudget, 12);
    expect(back.askedWindow, 900);
    expect(back.askedGap, 5);
    // And the behaviour follows them: 12 relays may start in 900 s.
    expect(again.relay(kept.id).holder, isNull);
  });

  test('a group with no budget (0) is unbounded', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      askedGap: 0,
      askedBudget: 0,
    );
    expect(relaysIn(group.id, 12), 12);
  });

  test('a negative budget or window is taken as 0 (unbounded)', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      askedBudget: -3,
      askedWindow: -100,
      askedGap: -1,
    );
    expect(group.askedBudget, 0);
    expect(group.askedWindow, 0);
    expect(group.askedGap, 0);
    expect(relaysIn(group.id, 10), 10);
  });

  test(
    'a zero window means nothing counts; a zero gap means no cooldown',
    () async {
      final group = groups.save(
        name: 'g',
        members: [mia.id, leo.id, ann.id],
        askedBudget: 1,
        askedWindow: 0,
        askedGap: 0,
      );
      expect(relaysIn(group.id, 10), 10);
      expect(groups.askedStartsCount(group.id), 0);
      // A gap of 0: a bot @ after one took it goes at once, no await.
      final g2 = groups.save(
        name: 'g2',
        members: [mia.id, leo.id, ann.id],
        askedGap: 0,
      );
      groups.say(g2.id, mia.id, '@Leo 一');
      expect(groups.relay(g2.id).holder, leo.id);
      groups.turnEnded(g2.id, leo.id, '');
      groups.say(g2.id, ann.id, '@Leo 二');
      // No timer to wait out.
      await wait(0);
      expect(groups.relay(g2.id).holder, leo.id);
    },
  );

  test('a zero window: the diagnostics and the event lines stay consistent '
      '(no stale "N in window")', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 1,
      askedWindow: 0,
      askedGap: 0,
    );
    expect(relaysIn(group.id, 3), 3);
    // Nothing counts in a window of none: the count and the starts read 0,
    // and the diagnostics say so.
    expect(groups.askedStartsCount(group.id), 0);
    final diag = groups.askedDiagnostics(group.id);
    expect(diag, contains('0/1 starts in 0s'));
    expect(diag, contains('starts: none'));
    // Each event line's "N in window" is 0 as well (not a stale 1..3).
    for (final line in diag.split('\n')) {
      if (line.contains(' in window')) {
        expect(line, endsWith('0 in window'), reason: line);
      }
    }
  });

  test('over the upper bounds are clamped', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id],
      askedBudget: 1 << 30,
      askedWindow: 1 << 30,
      askedGap: 1 << 30,
    );
    expect(group.askedBudget, linkGroupMostAskedBudget);
    expect(group.askedWindow, linkGroupMostAskedSeconds);
    expect(group.askedGap, linkGroupMostAskedSeconds);
  });

  test(
    'a group not set uses the BotGroups default; a group set uses its own',
    () {
      // The instance default changes what a group with no setting of its own
      // does: the budget may be raised for all unset groups.
      groups.askedBudget = 2;
      groups.askedGap = Duration.zero;
      final unset = groups.save(
        name: 'unset',
        members: [mia.id, leo.id, ann.id],
      );
      expect(unset.askedBudget, isNull);
      expect(groups.askedBudgetOf(unset.id), 2);
      // The unset group follows the instance override (2 in the window).
      expect(relaysIn(unset.id, 5), 2);
      // A group that sets its own is not moved by the instance override.
      final own = groups.save(
        name: 'own',
        members: [mia.id, leo.id, ann.id],
        askedBudget: 4,
        askedGap: 0,
      );
      groups.askedBudget = 1;
      expect(relaysIn(own.id, 6), 4);
      expect(groups.askedStartsCount(own.id), 4);
    },
  );

  test('a group\'s own window and gap take effect (askedDiagnostics shows '
      'them)', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 3,
      askedWindow: 60,
      askedGap: 7,
    );
    expect(
      groups.askedDiagnostics(group.id),
      contains('0/3 starts in 60s (askedGap 7s)'),
    );
    // Past its 60 s window, a start no longer counts.
    groups.say(group.id, mia.id, '@Leo 一');
    expect(groups.askedStartsCount(group.id), 1);
    now = now.add(const Duration(seconds: 61));
    expect(groups.askedStartsCount(group.id), 0);
  });

  test('bot_save_group sets the three, lists them, and clamps out-of-range '
      'values', () async {
    final assistant = bots.bots.firstWhere((b) => b.assistant);
    final made = await call(assistant.folder, 'bot_save_group', {
      'name': '周末',
      'add': ['Mia', 'Leo'],
      'askedBudget': 9,
      'askedWindow': 300,
      'askedGap': 4,
    });
    expect(made.error, isFalse, reason: made.text);
    final group = groups.groups.single;
    expect(group.askedBudget, 9);
    expect(group.askedWindow, 300);
    expect(group.askedGap, 4);
    // bot_list_groups tells the values.
    final listed = await call(assistant.folder, 'bot_list_groups', {});
    expect(listed.text, contains('at most 9 bot @s start relays in 300s'));
    expect(listed.text, contains('(4s cooldown)'));
    // Changed through bot_save_group as well; negatives clamp to 0, over
    // the upper bound clamps to the most.
    final changed = await call(assistant.folder, 'bot_save_group', {
      'group': group.id,
      'askedBudget': -5,
      'askedWindow': 1 << 30,
      'askedGap': -1,
    });
    expect(changed.error, isFalse, reason: changed.text);
    final now2 = groups.byId(group.id)!;
    expect(now2.askedBudget, 0);
    expect(now2.askedWindow, linkGroupMostAskedSeconds);
    expect(now2.askedGap, 0);
  });

  test('copyWith and toJson carry the three only when they differ from the '
      'defaults', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    final own = group
        .copyWith(askedBudget: 2)
        .copyWith(askedWindow: 30)
        .copyWith(askedGap: 3);
    expect((own.askedBudget, own.askedWindow, own.askedGap), (2, 30, 3));
    final json = own.toJson();
    expect(json['askedBudget'], 2);
    expect(json['askedWindow'], 30);
    expect(json['askedGap'], 3);
    // Back as a group (a restart): the same values.
    final back = BotGroup.fromJson(json);
    expect((back.askedBudget, back.askedWindow, back.askedGap), (2, 30, 3));
    // Defaults: none written.
    final plain = group.toJson();
    expect(plain, isNot(contains('askedBudget')));
    expect(plain, isNot(contains('askedWindow')));
    expect(plain, isNot(contains('askedGap')));
  });

  test('the group with the defaults: the budget bounds, the user still gets '
      'through, a bot_next with nothing waited for is not counted', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      askedGap: 0,
    );
    expect(groups.askedBudgetOf(group.id), linkGroupAskedBudget);
    expect(groups.askedWindowOf(group.id), linkGroupAskedWindow);
    // The 6 relays start; the 7th does not.
    expect(relaysIn(group.id, 8), 6);
    // The user's message still starts a relay with the budget spent.
    groups.send(group.id, text: '@Ann 说话');
    expect(groups.relay(group.id).holder, ann.id);
    // A plain bot_next with nothing waited for is not counted.
    final before = groups.askedStartsCount(group.id);
    groups.turnEnded(group.id, ann.id, '', next: 'Mia');
    expect(groups.askedStartsCount(group.id), before);
  });
}

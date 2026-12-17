import 'dart:io';
import 'dart:math';

import 'package:baocode/bots/bot.dart';
import 'package:baocode/bots/bot_delivery.dart';
import 'package:baocode/bots/bot_folders.dart';
import 'package:baocode/bots/bot_groups.dart';
import 'package:baocode/bots/bots.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/platform/event_log.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stash #23 AC1: the bot @ budget is observable, and the wake-related
/// points each leave a distinguishable mark. Only observation: no behavior
/// changed. Covers the replay of Stash #22's finding (4 immediate @s + 2
/// awaited consumptions + the 7th @), the event log the app's real machine
/// reads, and the wake paths that do not count against the budget.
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
    final app = Directory.systemTemp.createTempSync('groups-diag-app').path;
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

  int toldTo(String member) => told.where((t) => t.$1 == member).length;

  test('diagnostics: the window, values in force and kept events read the '
      'same twice and are bounded', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final before = groups.askedDiagnostics(group.id);
    expect(before, contains('0/6 starts in 600s (askedGap 20s)'));
    expect(before, contains('starts: none'));
    expect(before, contains('events (0 of 0, oldest first):'));
    groups.say(group.id, mia.id, '@Leo 一');
    final after = groups.askedDiagnostics(group.id, count: 4);
    expect(after, contains('1/6 starts in 600s (askedGap 20s)'));
    expect(after, contains('2026-11-12 14:00:00'));
    // A look does not change what it looks at.
    expect(groups.askedStartsCount(group.id), 1);
    expect(groups.askedDiagnostics(group.id, count: 4), after);
    // More events than kept: the oldest dropped, the kept bounded.
    groups.askedGap = Duration.zero;
    for (var i = 0; i < 80; i++) {
      groups.turnEnded(group.id, leo.id, '');
      now = now.add(const Duration(seconds: 11));
      groups.say(group.id, mia.id, '@Leo 再说 $i');
    }
    expect(groups.askedEventCount(group.id), BotGroups.askedEventKeep);
    // The kept events are the newest: the last one is the last @ said.
    expect(
      groups.askedDiagnostics(group.id).split('\n').last,
      contains('[asked] bot @ Mia -> Leo'),
    );
  });

  test('the event log gets each budget event (the real machine reads '
      'logs/events.log) and askedLog writes the budget as it stands', () {
    final logs = Directory.systemTemp.createTempSync('groups-diag-logs').path;
    addTearDown(() => Directory(logs).deleteSync(recursive: true));
    final events = EventLog(logs, clock: () => now);
    addTearDown(() {
      events.close();
      EventLog.current = null;
    });
    EventLog.current = events;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    groups.askedLog(group.id);
    final lines = File(events.path).readAsLinesSync();
    expect(
      lines,
      contains(
        '2026-11-12T14:00:00.000 [bots] budget ${group.id} | '
        '2026-11-12 14:00:00 [asked] bot @ Mia -> Leo -> no holder, going '
        'to _ask, not counted, 0 in window',
      ),
    );
    expect(
      lines,
      contains(
        startsWith(
          '2026-11-12T14:00:00.000 [bots] '
          'budget ${group.id} | bot @ budget of "g" at 2026-11-12 14:00:00: '
          '1/6 starts in 600s (askedGap 20s) | starts: 2026-11-12 14:00:00 | '
          'events (3 of 3, oldest first):',
        ),
      ),
    );
  });

  test('each wake-related point leaves a distinguishable mark: asked, ask, '
      'turnEnded-pending, askDue, caughtUp, instead', () async {
    groups.askedGap = const Duration(milliseconds: 60);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // asked + ask: no holder, past the gap: goes at once, counted.
    groups.say(group.id, mia.id, '@Leo 一');
    var diag = groups.askedDiagnostics(group.id, count: 8);
    expect(
      diag,
      contains(
        '[asked] bot @ Mia -> Leo -> no holder, going to '
        '_ask, not counted',
      ),
    );
    expect(diag, contains('[ask] Mia -> Leo (seq #'));
    expect(diag, contains('counted, 1 in window'));
    expect(groups.relay(group.id).holder, leo.id);
    // asked while held: awaited, not counted; turnEnded-pending: counted.
    groups.say(group.id, mia.id, '@Leo 二');
    groups.turnEnded(group.id, leo.id, '');
    diag = groups.askedDiagnostics(group.id, count: 20);
    expect(
      diag,
      contains(
        '[asked] bot @ Mia -> Leo -> held by Leo, awaited, '
        'not counted',
      ),
    );
    expect(diag, contains('[turnEnded-pending]'));
    expect(diag, contains('counted, 2 in window'));
    expect(groups.relay(group.id).holder, leo.id);
    // askDue: an @ within the gap waits; its timer fires and counts.
    groups.turnEnded(group.id, leo.id, '');
    groups.say(group.id, mia.id, '@Leo 三');
    diag = groups.askedDiagnostics(group.id, count: 20);
    expect(diag, contains('no holder, within askedGap'));
    now = now.add(const Duration(milliseconds: 60));
    await wait(140);
    diag = groups.askedDiagnostics(group.id, count: 30);
    expect(diag, contains('[askDue] timer'));
    expect(diag, contains('gap past, going to _ask'));
    expect(groups.relay(group.id).holder, leo.id);
    // instead + caughtUp: Leo is at work in 远处 and Ann in 远处2; a bot
    // @ in g2 (only Leo and Ann) finds nobody free: kept, holder stays
    // Leo. Once Leo finishes in 远处, _caughtUp wakes him in g2 (the
    // budget was taken at _ask; the wake takes none).
    groups.turnEnded(group.id, leo.id, '');
    final g2 = groups.save(name: '第二', members: [leo.id, ann.id]);
    final away2 = groups.save(name: '远处', members: [leo.id, ann.id]);
    final away3 = groups.save(name: '远处2', members: [ann.id, leo.id]);
    groups.send(away2.id, text: '@Leo 忙着');
    expect(groups.answering(leo.id), away2.id);
    groups.send(away3.id, text: '@Ann 忙着');
    expect(groups.answering(ann.id), away3.id);
    groups.say(g2.id, leo.id, '@Ann 一来');
    diag = groups.askedDiagnostics(g2.id, count: 20);
    expect(diag, contains('[instead] Ann'));
    expect(diag, contains('no one free, kept; holder kept, no budget check'));
    expect(groups.relay(g2.id).holder, ann.id);
    groups.turnEnded(away3.id, ann.id, '<bot_say>好</bot_say>');
    diag = groups.askedDiagnostics(g2.id, count: 30);
    expect(diag, contains('[caughtUp] free, Ann'));
    expect(diag, contains('budget not checked'));
  });

  test('replay of Stash #22 (AC2): the bot_next that dropped the awaited @ '
      'counts it, so the 7th @ is refused', () {
    final group = groups.save(name: '大肥鱼↔卢米(协调)', members: [mia.id, leo.id]);
    // Mia = 大肥鱼, Leo = 卢米. Mia is busy in the user's private chat
    // (here: another group) when Leo's turn passes to her.
    final away = groups.save(name: '主人私聊', members: [mia.id, leo.id]);
    final start = DateTime(2026, 11, 12, 12, 57, 35, 123);
    void at(int ms) => now = start.add(Duration(milliseconds: ms));

    // #13 12:57:35.123: immediate @: counted 1.
    at(0);
    groups.say(group.id, mia.id, '@Leo 一');
    expect(groups.askedStartsCount(group.id), 1);
    groups.turnEnded(group.id, leo.id, '');
    // #15 12:58:57.301 (82.2s): immediate @: counted 2.
    at(82200);
    groups.say(group.id, mia.id, '@Leo 二');
    expect(groups.askedStartsCount(group.id), 2);
    // #16 12:59:05.014 (89.9s): arrives while Leo holds the turn: awaited.
    groups.send(away.id, text: '@Mia 忙吗');
    at(89900);
    groups.say(group.id, mia.id, '@Leo 三');
    expect(groups.askedStartsCount(group.id), 2);
    // #17 12:59:11.094 (96.0s): Leo's reply names Mia (<bot_next>): the
    // awaited @ is dropped, but it was a bot @ all the same: counted 3.
    // The turn still passes to Mia, who is busy, so _instead gives it
    // back to Leo (that wake itself still takes no budget).
    at(96000);
    final toldBefore = toldTo(leo.id);
    groups.turnEnded(group.id, leo.id, '<bot_say>在</bot_say>', next: 'Mia');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedStartsCount(group.id), 3);
    expect(toldTo(leo.id), toldBefore + 1);
    var diag = groups.askedDiagnostics(group.id, count: 60);
    expect(
      diag,
      contains(
        '[turnEnded-next] Mia -> Leo (dropped); turn to Mia -> '
        'bot_next took it, awaited @ dropped but counted, counted, '
        '3 in window',
      ),
    );
    expect(
      diag,
      contains(
        '[instead] Mia (is busy in "主人私聊") -> Leo -> '
        'moved to a free member, not counted',
      ),
    );
    expect(diag, contains('[wake] Leo (holder, instead)'));
    groups.turnEnded(group.id, leo.id, '');
    // #19 13:01:24.536 (229.4s): immediate @: counted 4.
    at(229400);
    groups.say(group.id, mia.id, '@Leo 四');
    expect(groups.askedStartsCount(group.id), 4);
    // #20-#26 13:01:24.548–13:01:33.397: arrive while Leo answers #19:
    // awaited; the consumption at Leo's turn end counts once (5).
    at(229425);
    for (var i = 0; i < 7; i++) {
      at(229425 + i * 1400);
      groups.say(group.id, mia.id, '@Leo 再 $i');
    }
    expect(groups.askedStartsCount(group.id), 4);
    // #27 13:01:56.572: Leo's turn ends, awaited @ given: counted 5.
    at(261450);
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.askedStartsCount(group.id), 5);
    // #28 13:02:17.502: Leo's turn ends, nothing awaited.
    at(282400);
    groups.turnEnded(group.id, leo.id, '');
    // #29 13:02:24.714 (289.6s): immediate @: counted 6 — the budget is
    // spent now.
    at(289600);
    groups.say(group.id, mia.id, '@Leo 五');
    expect(groups.askedStartsCount(group.id), 6);
    groups.turnEnded(group.id, leo.id, '');
    // #31 13:03:05.834 (330.7s): the 7th @ is refused: no holder, no
    // told, the message stays pending, the ledger stays 6/6.
    at(330700);
    final toldBefore7th = toldTo(leo.id);
    final said7th = groups.say(group.id, mia.id, '@Leo 六');
    expect(groups.askedStartsCount(group.id), 6);
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), toldBefore7th);
    expect(
      groups.receipt(group.id, said7th.seq)[leo.id]?.state,
      Delivery.pending,
    );
    diag = groups.askedDiagnostics(group.id, count: 80);
    expect(diag, contains('no holder, budget spent'));
    // The window passes (10 min): the budget frees and the @ goes in.
    at(330700 + 600000);
    final saidNext = groups.say(group.id, mia.id, '@Leo 过了窗口');
    expect(groups.askedStartsCount(group.id), 1);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), toldBefore7th + 1);
    expect(
      groups.receipt(group.id, saidNext.seq)[leo.id]?.state,
      Delivery.delivered,
    );
  });

  test('what counts and what does not: user messages, bot_next passes and '
      'the _instead keep-it wake; a bot @ to a busy target does count', () {
    groups.askedGap = Duration.zero;
    // A bot @ to a busy target: _ask takes the budget BEFORE _give, so
    // _instead keeping it (and _caughtUp waking it later) is counted.
    final g = groups.save(name: 'g', members: [leo.id, ann.id]);
    final a1 = groups.save(name: '远处1', members: [leo.id, ann.id]);
    final a2 = groups.save(name: '远处2', members: [ann.id, leo.id]);
    groups.send(a1.id, text: '@Leo 忙');
    groups.send(a2.id, text: '@Ann 忙');
    expect(groups.answering(leo.id), a1.id);
    expect(groups.answering(ann.id), a2.id);
    final before = groups.askedStartsCount(g.id);
    groups.say(g.id, ann.id, '@Leo 你来');
    expect(groups.askedStartsCount(g.id), before + 1);
    expect(groups.relay(g.id).holder, leo.id);
    var diag = groups.askedDiagnostics(g.id, count: 20);
    expect(diag, contains('no one free, kept; holder kept, no budget check'));
    // Leo's turn in 远处1 ends: _caughtUp wakes him in g without a new
    // count (the count was taken at _ask).
    final counts = groups.askedStartsCount(g.id);
    groups.turnEnded(a1.id, leo.id, '<bot_say>好</bot_say>');
    expect(groups.askedStartsCount(g.id), counts);
    diag = groups.askedDiagnostics(g.id, count: 40);
    expect(diag, contains('[caughtUp] free, Leo'));
    // A user message never counts: 8 in a row past the budget.
    expect(groups.askedStartsCount(g.id), counts);
    groups.turnEnded(g.id, leo.id, '');
    groups.turnEnded(a2.id, ann.id, '');
    // bot_next to a busy member passes it without budget, and _instead
    // moving it to a free member wakes without budget: 0 taken for those.
    final g2 = groups.save(name: 'g2', members: [mia.id, leo.id, ann.id]);
    groups.send(g2.id, text: '@Leo 你先');
    expect(groups.askedStartsCount(g2.id), 0, reason: 'user message');
    final toldBefore = toldTo(ann.id);
    // Leo's reply names Ann, who is free: the turn passes to her, told,
    // and the budget is untouched.
    groups.turnEnded(g2.id, leo.id, '<bot_say>好</bot_say>', next: 'Ann');
    expect(groups.relay(g2.id).holder, ann.id);
    expect(toldTo(ann.id), toldBefore + 1);
    expect(groups.askedStartsCount(g2.id), 0);
    diag = groups.askedDiagnostics(g2.id, count: 40);
    expect(diag, contains('[wake] Ann (holder, passed)'));
  });

  test('AC2: a bot_next that drops an awaited @ counts it once; the turn '
      'still goes to whom it named with one pass', () {
    groups.askedGap = Duration.zero;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    // Ann calls on Leo while Mia holds the turn: awaited, not counted yet.
    groups.say(group.id, ann.id, '@Leo 你来');
    expect(groups.askedStartsCount(group.id), 0);
    expect(groups.relay(group.id).left, BotGroups.passes);
    // Mia names Ann in her reply: the awaited @ is dropped and counted
    // once; the turn goes to Ann (passed) with one pass less.
    final leftBefore = groups.relay(group.id).left;
    groups.turnEnded(group.id, mia.id, '', next: 'Ann');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.askedStartsCount(group.id), 1);
    expect(groups.relay(group.id).left, leftBefore - 1);
    var diag = groups.askedDiagnostics(group.id, count: 40);
    expect(diag, contains('[turnEnded-next]'));
    expect(
      diag,
      contains(
        'bot_next took it, awaited @ dropped but counted, counted, '
        '1 in window',
      ),
    );
    expect(diag, contains('[wake] Ann (holder, passed)'));
    expect(groups.relay(group.id).holder, ann.id);
  });

  test('AC2: with the budget spent, bot_next still wins: the turn goes to '
      'whom it named and the ledger does not go past 6', () {
    groups.askedGap = Duration.zero;
    groups.askedBudget = 1;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // One bot @ spends the budget.
    groups.say(group.id, ann.id, '@Leo 一');
    expect(groups.askedStartsCount(group.id), 1);
    groups.turnEnded(group.id, leo.id, '');
    // The user gives Mia the turn (never counted), and Ann awaits Leo.
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    // Spent: the awaited @ is kept (no wanted: _asked returns before it).
    groups.say(group.id, ann.id, '@Leo 二');
    // Mia names Ann: bot_next wins over the spent budget and the turn goes
    // to Ann, counted stays 1 (not 2, not past 1).
    groups.turnEnded(group.id, mia.id, '', next: 'Ann');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.askedStartsCount(group.id), 1);
    expect(groups.relay(group.id).left, BotGroups.passes - 1);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(
      diag,
      contains(
        '[asked] bot @ Ann -> Leo -> held by Mia, '
        'budget spent',
      ),
    );
  });

  test('AC2: bot_next with no awaited @ takes no budget', () {
    groups.askedGap = Duration.zero;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    expect(groups.askedStartsCount(group.id), 0);
    groups.turnEnded(group.id, mia.id, '', next: 'Ann');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.askedStartsCount(group.id), 0);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(diag, isNot(contains('[turnEnded-next]')));
    expect(diag, contains('[wake] Ann (holder, passed)'));
  });

  test('AC2: the user path is not budgeted: send() starts a relay with the '
      'budget spent, and a _start fork through _instead takes none', () {
    groups.askedGap = Duration.zero;
    groups.askedBudget = 1;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, ann.id, '@Leo 一');
    expect(groups.askedStartsCount(group.id), 1);
    groups.turnEnded(group.id, leo.id, '');
    // Budget spent: the user's message still starts a relay.
    groups.send(group.id, text: '@Mia 你来');
    expect(groups.relay(group.id).holder, mia.id);
    expect(groups.askedStartsCount(group.id), 1);
    // The user's message to a busy member: _start → _give → _wake → busy
    // → _instead (a free member takes it); no budget taken.
    final away = groups.save(name: '远处', members: [leo.id, ann.id]);
    groups.send(away.id, text: '@Leo 忙');
    expect(groups.answering(leo.id), away.id);
    groups.turnEnded(group.id, mia.id, '');
    groups.send(group.id, text: '@Leo 忙吗');
    expect(groups.relay(group.id).holder, isNot(leo.id));
    expect(groups.askedStartsCount(group.id), 1);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(diag, contains('moved to a free member, not counted'));
  });

  test('AC2: the three _instead exits still take no budget', () {
    groups.askedGap = Duration.zero;
    // 1) moved to a free member (via the user's _start → _give → busy).
    final g = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final away = groups.save(name: '远处', members: [leo.id, mia.id]);
    groups.send(away.id, text: '@Leo 忙');
    expect(groups.answering(leo.id), away.id);
    groups.send(g.id, text: '@Leo 来');
    expect(groups.relay(g.id).holder, isNot(leo.id));
    expect([mia.id, ann.id], contains(groups.relay(g.id).holder));
    var diag = groups.askedDiagnostics(g.id, count: 40);
    expect(diag, contains('moved to a free member, not counted'));
    expect(groups.askedStartsCount(g.id), 0);
    groups.turnEnded(away.id, leo.id, '');
    groups.turnEnded(g.id, groups.relay(g.id).holder!, '');
    // 2) kept (no one free), then _caughtUp wakes it: no budget.
    final g2 = groups.save(name: 'g2', members: [leo.id, ann.id]);
    final away2 = groups.save(name: '远处2', members: [leo.id, mia.id]);
    final away3 = groups.save(name: '远处3', members: [ann.id, mia.id]);
    groups.send(away2.id, text: '@Leo 忙2');
    groups.send(away3.id, text: '@Ann 忙3');
    expect(groups.answering(leo.id), away2.id);
    expect(groups.answering(ann.id), away3.id);
    groups.send(g2.id, text: '@Leo 来2');
    expect(groups.relay(g2.id).holder, leo.id);
    diag = groups.askedDiagnostics(g2.id, count: 40);
    expect(diag, contains('no one free, kept; holder kept, no budget check'));
    groups.turnEnded(away2.id, leo.id, '<bot_say>好</bot_say>');
    groups.turnEnded(away3.id, ann.id, '<bot_say>好</bot_say>');
    diag = groups.askedDiagnostics(g2.id, count: 60);
    expect(diag, contains('[caughtUp] free, Leo'));
    expect(groups.askedStartsCount(g2.id), 0);
    // 3) no passes left: turn stops, no budget.
    groups.turnEnded(g2.id, leo.id, '');
    final g3 = groups.save(
      name: 'g3',
      members: [mia.id, leo.id, ann.id],
      passes: 2,
    );
    groups.send(g3.id, text: '@Mia 你先');
    expect(groups.relay(g3.id).holder, mia.id);
    groups.say(g3.id, ann.id, '@Leo 你看');
    // Failing turns go on through _instead until no passes are left; the
    // last one stops there (the 'no passes left' exit of _instead).
    for (var i = 0; i < 6 && groups.relay(g3.id).holder != null; i++) {
      final holder = groups.relay(g3.id).holder!;
      groups.turnEnded(g3.id, holder, '', failed: true);
    }
    expect(groups.relay(g3.id).holder, isNull);
    diag = groups.askedDiagnostics(g3.id, count: 60);
    expect(diag, contains('no passes left, turn stops'));
    expect(groups.askedStartsCount(g3.id), 0);
  });

  test('AC2: the turnEnded-next mark is in the event log too', () {
    final logs = Directory.systemTemp.createTempSync('ac2-logs').path;
    addTearDown(() => Directory(logs).deleteSync(recursive: true));
    final events = EventLog(logs, clock: () => now);
    addTearDown(() {
      events.close();
      EventLog.current = null;
    });
    EventLog.current = events;
    groups.askedGap = Duration.zero;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    groups.say(group.id, ann.id, '@Leo 你来');
    groups.turnEnded(group.id, mia.id, '', next: 'Ann');
    expect(
      File(events.path).readAsLinesSync(),
      contains(
        startsWith(
          '2026-11-12T14:00:00.000 [bots] budget ${group.id} | '
          '2026-11-12 14:00:00 [turnEnded-next] Ann -> Leo (dropped); turn '
          'to Ann -> bot_next took it, awaited @ dropped but counted, '
          'counted, 1 in window',
        ),
      ),
    );
  });
}

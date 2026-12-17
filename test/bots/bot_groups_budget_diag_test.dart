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

  test('replay of Stash #22: the 7th @ gets in because a bot_next to a '
      'busy member comes back through _instead, uncounted', () {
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
    // awaited @ is dropped, the turn passes to Mia, who is busy: _instead
    // gives it back to Leo without taking budget.
    at(96000);
    final toldBefore = toldTo(leo.id);
    groups.turnEnded(group.id, leo.id, '<bot_say>在</bot_say>', next: 'Mia');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedStartsCount(group.id), 2);
    expect(toldTo(leo.id), toldBefore + 1);
    var diag = groups.askedDiagnostics(group.id, count: 60);
    expect(
      diag,
      contains(
        '[instead] Mia (is busy in "主人私聊") -> Leo -> '
        'moved to a free member, not counted',
      ),
    );
    expect(diag, contains('[wake] Leo (holder, instead)'));
    groups.turnEnded(group.id, leo.id, '');
    // #19 13:01:24.536 (229.4s): immediate @: counted 3.
    at(229400);
    groups.say(group.id, mia.id, '@Leo 四');
    expect(groups.askedStartsCount(group.id), 3);
    // #20-#26 13:01:24.548–13:01:33.397: arrive while Leo answers #19:
    // awaited; the consumption at Leo's turn end counts once.
    at(229425);
    for (var i = 0; i < 7; i++) {
      at(229425 + i * 1400);
      groups.say(group.id, mia.id, '@Leo 再 $i');
    }
    expect(groups.askedStartsCount(group.id), 3);
    // #27 13:01:56.572: Leo's turn ends, awaited @ given: counted 4.
    at(261450);
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.askedStartsCount(group.id), 4);
    // #28 13:02:17.502: Leo's turn ends, nothing awaited.
    at(282400);
    groups.turnEnded(group.id, leo.id, '');
    // #29 13:02:24.714 (289.6s): immediate @: counted 5.
    at(289600);
    groups.say(group.id, mia.id, '@Leo 五');
    expect(groups.askedStartsCount(group.id), 5);
    groups.turnEnded(group.id, leo.id, '');
    // #31 13:03:05.834 (330.7s): the 7th wake. The budget holds 5 of 6,
    // so it gets through, counts 6, the turn goes to Leo (told, delivered).
    at(330700);
    final toldHowever = toldTo(leo.id);
    final said7th = groups.say(group.id, mia.id, '@Leo 六');
    expect(groups.askedStartsCount(group.id), 6);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), toldHowever + 1);
    expect(
      groups.receipt(group.id, said7th.seq)[leo.id]?.state,
      Delivery.delivered,
    );
    groups.turnEnded(group.id, leo.id, '');
    // A further @ (past the 6) is refused: holder stays none, no told, the
    // message stays pending.
    final toldLast = toldTo(leo.id);
    at(360000);
    final said8th = groups.say(group.id, mia.id, '@Leo 七');
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedStartsCount(group.id), 6);
    expect(toldTo(leo.id), toldLast);
    expect(
      groups.receipt(group.id, said8th.seq)[leo.id]?.state,
      Delivery.pending,
    );
    diag = groups.askedDiagnostics(group.id, count: 80);
    expect(diag, contains('no holder, budget spent'));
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
}

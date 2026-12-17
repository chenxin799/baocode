import 'dart:io';
import 'dart:math';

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

/// Stash #22 AC1: a bot that calls another member on (@) in a group hands
/// that group's conversation to it: at once when no one is speaking
/// there, once the turn ends when one is; with the per-group cooldown
/// ([BotGroups.askedGap]) and the group's passes bounding a back-and-forth.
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
    final app = Directory.systemTemp.createTempSync('groups-ask-app').path;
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

  String of(String group, int seq, String member) =>
      groups.receipt(group, seq)[member]!.state.name;

  int toldTo(String member) => told.where((t) => t.$1 == member).length;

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

  test('no holder: a bot says something calling on another member: the '
      'turn goes to it at once (left == passes), it is told, and the '
      'message is delivered for it', () async {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    expect(groups.relay(group.id).holder, isNull);
    final said = groups.say(group.id, mia.id, '看这里 @Leo');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.relay(group.id).left, BotGroups.passes);
    expect(toldTo(leo.id), 1);
    expect(told.last.$2, contains('Mia called on you (@) in the group'));
    // No one told for it did the user call on it.
    expect(told.last.$2, isNot(contains('用户 called on you')));
    expect(of(group.id, said.seq, leo.id), 'delivered');
    expect(of(group.id, said.seq, ann.id), 'pending');
    // The sender is no recipient of its own message.
    expect(groups.receipt(group.id, said.seq).containsKey(mia.id), isFalse);
  });

  test('calling on itself, on the user, or on someone outside the group '
      'wakes no one: pending as before, holder none', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    for (final text in ['@Mia 自己', '@用户 用户', '@告诉过 群外']) {
      final said = groups.say(group.id, mia.id, text);
      expect(groups.relay(group.id).holder, isNull, reason: text);
      expect(told, isEmpty, reason: text);
      expect(of(group.id, said.seq, leo.id), 'pending', reason: text);
    }
  });

  test('holder answering this group: not interrupted; when its turn ends '
      'the turn goes to whom the bot called on, left one less', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    expect(groups.answering(mia.id), group.id);
    final said = groups.say(group.id, ann.id, 'Leo 你说 @Leo');
    // Mia still has it, Leo was not told (Ann's @ waits).
    expect(groups.relay(group.id).holder, mia.id);
    expect(toldTo(leo.id), 0);
    // Mia's turn ends with no next: the awaited @ goes to Leo.
    final before = groups.relay(group.id).left;
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.relay(group.id).left, before - 1);
    expect(toldTo(leo.id), 1);
    expect(told.last.$2, contains('Ann called on you (@) in the group'));
    expect(of(group.id, said.seq, leo.id), 'delivered');
    // Mia answered: what she was shown is read.
    expect(of(group.id, 1, mia.id), 'read');
  });

  test('holder names the next bot (bot_next): the awaited @ is dropped, '
      'it goes to the one named', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    groups.say(group.id, ann.id, '@Leo 你来');
    groups.turnEnded(group.id, mia.id, '', next: 'Ann');
    expect(groups.relay(group.id).holder, ann.id);
    expect(toldTo(leo.id), 0);
    // Ann's turn ends with no next: nothing is still awaited.
    groups.turnEnded(group.id, ann.id, '');
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), 0);
  });

  test('the user speaks while the holder is busy: the user first, the '
      'awaited @ dropped', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    groups.say(group.id, ann.id, '@Leo 你来');
    groups.send(group.id, text: '@Ann 用户叫你');
    expect(groups.answering(mia.id), group.id);
    groups.turnEnded(group.id, mia.id, '');
    // As when the user spoke: it goes to whom they called on (Ann).
    expect(groups.relay(group.id).holder, ann.id);
    expect(toldTo(leo.id), 0);
    expect(groups.relay(group.id).left, BotGroups.passes);
  });

  test('passes spent (left == 0): a bot @ makes no turn, what was queued '
      'is missed', () {
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      passes: 2,
    );
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo busy in 别处; the user calls on Mia in g (two passes).
    groups.send(other.id, text: '@Leo 忙吗');
    final leoTells = toldTo(leo.id);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).left, 2);
    // Ann writes while Leo is busy in 别处 and Mia is answering g: the
    // message is queued for both.
    final queued = groups.say(group.id, ann.id, '你俩看看');
    expect(of(group.id, queued.seq, leo.id), 'queued');
    // Mia's turn ends with next Leo: Leo is busy in 别处, so _instead
    // goes on to Ann (the only one free), one pass spent for that.
    groups.turnEnded(group.id, mia.id, '', next: 'Leo');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.relay(group.id).left, 0);
    // Ann holds the last pass; a bot @ here records no wanted.
    groups.say(group.id, mia.id, '@Leo 还在吗');
    expect(groups.relay(group.id).holder, ann.id);
    // Ann's turn ends: nothing awaited, no passes left, the turn stops
    // and what was queued is missed.
    groups.turnEnded(group.id, ann.id, '');
    expect(groups.relay(group.id).holder, isNull);
    expect(of(group.id, queued.seq, leo.id), 'missed');
    expect(toldTo(leo.id), leoTells);
  });

  test('called on while busy in another group: _instead hands it to one '
      'free; with no one free it is kept, not missed', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    final alone = groups.save(name: '独处', members: [leo.id, ann.id]);
    // Leo at work in 别处: called on in g, it cannot take it: Ann (free)
    // has it, and Leo's message is queued for it (away within _lost).
    groups.send(other.id, text: '@Leo 忙吗');
    final leoTells = toldTo(leo.id);
    final said = groups.say(group.id, mia.id, '@Leo 你看');
    expect(groups.relay(group.id).holder, ann.id);
    expect(toldTo(ann.id), 1);
    expect(toldTo(leo.id), leoTells);
    expect(of(group.id, said.seq, leo.id), 'queued');
    // Now in 独处 both Leo (busy in 别处) and Ann (answering g) are busy:
    // Ann's @Leo finds no one free, so Leo keeps it (not missed).
    final second = groups.save(name: '第二个', members: [ann.id, mia.id]);
    groups.send(second.id, text: '@Ann 你也忙');
    expect(groups.answering(ann.id), group.id);
    final said2 = groups.say(alone.id, ann.id, '@Leo 就看你了');
    expect(groups.relay(alone.id).holder, leo.id);
    expect(of(alone.id, said2.seq, leo.id), 'queued');
  });

  test('cooldown: a second bot @ within askedGap is not woken at once; '
      'it is woken when the gap is past', () async {
    groups.askedGap = const Duration(milliseconds: 120);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), 1);
    // Leo answers, no next: the group has no holder now.
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.relay(group.id).holder, isNull);
    // Ann calls on Leo again right away (well within the gap).
    now = now.add(const Duration(milliseconds: 20));
    final said = groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), 1);
    expect(of(group.id, said.seq, leo.id), 'pending');
    // Past the gap: timer gives it to Leo.
    now = now.add(const Duration(milliseconds: 120));
    await wait(260);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), 2);
    expect(of(group.id, said.seq, leo.id), 'delivered');
  });

  test('within one relay: a bot @ ping-pong is bounded by the group\'s '
      'passes, not an endless loop', () async {
    groups.askedGap = Duration.zero;
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      passes: 3,
    );
    // Ann (holding nothing) calls on Leo alternating with Mia, while each
    // holder's turn ends with nothing named: the awaited @ goes on to the
    // other, one pass each time, and stops when the passes are spent.
    groups.say(group.id, ann.id, '@Leo 你先');
    expect(groups.relay(group.id).holder, leo.id);
    var turns = 0;
    while (groups.relay(group.id).holder != null && turns < 100) {
      final holder = groups.relay(group.id).holder!;
      final other = holder == leo.id ? 'Mia' : 'Leo';
      groups.say(group.id, ann.id, '@$other 你再说');
      groups.turnEnded(group.id, holder, '');
      turns++;
    }
    // Three passes: the first @ starts the relay (left 3, Leo); Leo's turn
    // ends -> Mia (2); Mia's -> Leo (1); Leo's -> Mia (0); then Mia's @ is
    // ignored and her turn ends it.
    expect(turns, 4);
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.relay(group.id).left, 0);
  });

  test('restarted: pending from before is not woken by start()', () async {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // Ann wrote calling on Leo, and the turn went to Leo: Leo's turn ends
    // without answering (pending/delivered state persists).
    groups.say(group.id, ann.id, '@Leo 在吗');
    expect(groups.relay(group.id).holder, leo.id);
    // Restart: a new BotGroups reads the files; start() must not wake
    // anyone for what was written before.
    final before = told.length;
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) => told.add((member, note));
    addTearDown(again.dispose);
    again.start();
    expect(told.length, before);
    expect(again.relay(group.id).holder, isNull);
    expect(of(group.id, 1, leo.id), 'delivered');
  });

  test('dispose/delete/member out: a cooldown timer does not leak', () async {
    // A short gap, so a leaked timer would fire well within the wait.
    const gap = Duration(milliseconds: 120);
    var tells = 0;
    BotGroups fresh() => BotGroups(bots)
      ..random = Random(1)
      ..askedGap = gap
      ..tell = (group, member, note) => tells++;
    Future<String> arm(BotGroups g, String name) async {
      g.start();
      final grp = g.save(name: name, members: [mia.id, leo.id, ann.id]);
      // Mia @ Leo: Leo has it; Leo's turn ends; Ann @ Leo within the gap:
      // awaited with a timer for the rest of the gap.
      g.say(grp.id, mia.id, '@Leo 一');
      g.turnEnded(grp.id, leo.id, '');
      now = now.add(const Duration(milliseconds: 30));
      g.say(grp.id, ann.id, '@Leo 二');
      expect(g.relay(grp.id).holder, isNull);
      return grp.id;
    }

    // 1) dispose: the timer is cancelled, the clock passing wakes no one.
    final g = fresh();
    final grp = await arm(g, 'g');
    final before = tells;
    g.dispose();
    await wait(400);
    expect(tells, before);
    expect(g.relay(grp).holder, isNull);
    // 2) delete: the same.
    final g2 = fresh();
    final grp2 = await arm(g2, 'h');
    final before2 = tells;
    g2.delete(grp2);
    await wait(400);
    expect(tells, before2);
    // 3) a member moved out cancels the timer awaiting it.
    final g3 = fresh();
    final grp3 = await arm(g3, 'k');
    final before3 = tells;
    g3.save(id: grp3, name: 'k', members: [mia.id, ann.id]);
    await wait(400);
    expect(tells, before3);
    // 4) a timer that is not cancelled does fire: the control.
    final g4 = fresh();
    final grp4 = await arm(g4, 'l');
    final before4 = tells;
    now = now.add(gap);
    await wait(400);
    expect(tells, before4 + 1);
    expect(g4.relay(grp4).holder, leo.id);
    g4.dispose();
    g3.dispose();
    g2.dispose();
  });

  test('bot_send to a group calling on a member: the result says the '
      'turn went to them, and they are told', () async {
    final group = groups.save(name: '江湖', members: [mia.id, leo.id, ann.id]);
    final sent = await call(mia.folder, 'bot_send', {
      'to': '江湖',
      'text': '看这里 @Leo',
    });
    expect(sent.error, isFalse);
    expect(sent.text, contains('Said in "江湖" (#1)'));
    expect(sent.text, contains('The conversation went to Leo.'));
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), 1);
    expect(told.last.$2, contains('Mia called on you (@) in the group'));
    // Not calling on anyone: no extra sentence.
    final plain = await call(mia.folder, 'bot_send', {
      'to': '江湖',
      'text': '大家好',
    });
    expect(plain.text, isNot(contains('turn ends')));
    expect(plain.text, isNot(contains('Not called')));
  });

  // --- Rework (verdict M1/M2/M3/L1/L5): reply @, budget, cleanup, re-arm --

  test('M1/R1-a: a @ in a bot\'s group reply hands the turn to whom it '
      'called on', () async {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你说');
    expect(groups.relay(group.id).holder, mia.id);
    final before = toldTo(leo.id);
    groups.turnEnded(group.id, mia.id, '<bot_say>@Leo 你来回答</bot_say>');
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), before + 1);
    expect(told.last.$2, contains('Mia called on you (@) in the group'));
    // Mia's reply is the last message; it is delivered for Leo.
    final reply = groups.messages(group.id).last;
    expect(reply.from, mia.id);
    expect(of(group.id, reply.seq, leo.id), 'delivered');
  });

  test('M1/R1-b: bot_next wins over a @ in the reply: the one named gets '
      'it', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你说');
    final before = toldTo(leo.id);
    groups.turnEnded(
      group.id,
      mia.id,
      '<bot_say>@Leo 你来</bot_say><bot_next>Ann</bot_next>',
      next: 'Ann',
    );
    expect(groups.relay(group.id).holder, ann.id);
    expect(toldTo(leo.id), before);
  });

  test('M1/R1-c: the user speaking first (again) wins over a @ in the '
      'reply', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    groups.send(group.id, text: '@Ann 用户叫你');
    final before = toldTo(leo.id);
    groups.turnEnded(group.id, mia.id, '<bot_say>@Leo 你来说</bot_say>');
    expect(groups.relay(group.id).holder, ann.id);
    expect(toldTo(leo.id), before);
  });

  test('M1/R1-d: a failed turn\'s reply @ calls on no one', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    final before = told.length;
    groups.turnEnded(
      group.id,
      mia.id,
      '<bot_say>@Leo 来看看</bot_say>',
      failed: true,
    );
    // The failed turn goes by _instead (one free member has it, told as
    // "so it is yours"); it is not the reply's @ that calls Leo.
    expect(told.last.$2, isNot(contains('called on you (@) in the group')));
    expect([
      for (final t in told.skip(before)) t.$2,
    ], everyElement(isNot(contains('called on you (@) in the group'))));
  });

  test('M1/R1-e: a name inside <bot_next> is not a @ in the reply', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    final before = toldTo(leo.id);
    // The reply names someone not in the group in <bot_next>, with a
    // member's @ name inside that tag: it is a handoff, not a @; the turn
    // stays (missed: back to Mia), and Leo is no more called than before.
    groups.turnEnded(
      group.id,
      mia.id,
      '<bot_say>算了</bot_say><bot_next>@Leo</bot_next>',
      next: '不是成员',
    );
    expect(toldTo(leo.id), before);
    expect(groups.relay(group.id).holder, mia.id);
  });

  test('M1/R1-f: a @ in the reply within askedGap is awaited (not woken '
      'at once), woken when the gap is past', () async {
    groups.askedGap = const Duration(milliseconds: 120);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // Ann @Leo starts a relay to Leo (the last bot @ here).
    groups.say(group.id, ann.id, '@Leo 一');
    expect(groups.relay(group.id).holder, leo.id);
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.relay(group.id).holder, isNull);
    // Mia's turn (by the user), reply @Leo within the gap: awaited.
    groups.send(group.id, text: '@Mia 你说');
    now = now.add(const Duration(milliseconds: 20));
    final before = toldTo(leo.id);
    groups.turnEnded(group.id, mia.id, '<bot_say>@Leo 你说</bot_say>');
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), before);
    now = now.add(const Duration(milliseconds: 120));
    await wait(260);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), before + 1);
  });

  test('M2/R2-a: across relays the bot @ budget bounds how many relays '
      'bot @s start in the window', () {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 3;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    var started = 0;
    for (var i = 0; i < 10; i++) {
      final before = groups.relay(group.id).holder;
      groups.say(group.id, ann.id, i.isEven ? '@Leo 一' : '@Mia 一');
      final holder = groups.relay(group.id).holder;
      if (holder != null && holder != before) started++;
      // End the turn, so the next @ would start a new relay.
      if (holder != null) groups.turnEnded(group.id, holder, '');
    }
    expect(started, 3);
    expect(groups.relay(group.id).holder, isNull);
  });

  test('M2/R2-b: past askedWindow the budget is back', () {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(minutes: 10);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, ann.id, '@Leo 一');
    expect(groups.relay(group.id).holder, leo.id);
    groups.turnEnded(group.id, leo.id, '');
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    now = now.add(const Duration(minutes: 11));
    groups.say(group.id, ann.id, '@Leo 三');
    expect(groups.relay(group.id).holder, leo.id);
  });

  test('M2/R2-c: the user\'s message starts a relay even with the bot @ '
      'budget spent', () {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, ann.id, '@Leo 一');
    groups.turnEnded(group.id, leo.id, '');
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    groups.send(group.id, text: '@Ann 用户说话');
    expect(groups.relay(group.id).holder, ann.id);
  });

  test('M2/R2-d: a wanted @ taken at turn end counts against the budget', () {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 2;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // First bot @ relay uses 1 of 2; Leo holds it.
    groups.say(group.id, mia.id, '@Leo 一');
    expect(groups.relay(group.id).holder, leo.id);
    // While Leo holds it, Ann @Mia is awaited (the last @ wanted).
    groups.say(group.id, ann.id, '@Mia 二');
    groups.turnEnded(group.id, leo.id, '');
    // Taken at turn end: the second of the budget; Mia has it.
    expect(groups.relay(group.id).holder, mia.id);
    // Now the budget is spent: another bot @ does nothing.
    groups.turnEnded(group.id, mia.id, '');
    final before = toldTo(leo.id);
    groups.say(group.id, ann.id, '@Leo 三');
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), before);
  });

  test('M2/R2-e: bot_send says the budget is spent (not called now), and '
      'the turn did not go', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1;
    final group = groups.save(name: '江湖', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, ann.id, '@Leo 一');
    groups.turnEnded(group.id, leo.id, '');
    final sent = await call(ann.folder, 'bot_send', {
      'to': '江湖',
      'text': '再 @Leo 一次',
    });
    expect(sent.error, isFalse);
    expect(sent.text, contains('Not called now: Leo (too many bot @'));
    expect(groups.relay(group.id).holder, isNull);
  });

  test('M3/R3-a: the holder removed from the group takes an awaited @ '
      'with it', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    // Ann calls on Leo while Mia holds it: awaited.
    groups.say(group.id, ann.id, '@Leo 你看');
    final leoTells = toldTo(leo.id);
    // Mia (the holder) is removed from the group.
    groups.save(id: group.id, name: 'g', members: [leo.id, ann.id]);
    expect(groups.relay(group.id).holder, isNull);
    // Leo says something calling on Ann: that goes to Ann, not the old @.
    groups.say(group.id, leo.id, '@Ann 你好');
    expect(groups.relay(group.id).holder, ann.id);
    groups.turnEnded(group.id, ann.id, '');
    // The old @Leo must not be taken at the end of Ann's turn.
    expect(toldTo(leo.id), leoTells);
    expect(groups.relay(group.id).holder, isNull);
  });

  test('M3/R3-b: the holder bot deleted: the awaited @ goes with it', () {
    final extra = bots.save(name: 'Bo', identity: '', abilities: {});
    final group = groups.save(name: 'g', members: [mia.id, leo.id, extra.id]);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    groups.say(group.id, leo.id, '@${extra.name} 你看');
    final boTells = toldTo(extra.id);
    bots.delete(mia.id);
    expect(groups.relay(group.id).holder, isNull);
    groups.say(group.id, leo.id, '@Leo');
    // Leo calling on itself does nothing; no old @ to Bo is taken either.
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(extra.id), boTells);
  });

  test('M3/R3-c: _instead stopping with no passes left drops an awaited @', () {
    groups.askedGap = Duration.zero;
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      passes: 2,
    );
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    groups.say(group.id, ann.id, '@Leo 你看');
    // Failing turns go on through _instead until no passes are left; the
    // last one stops there, and the awaited @ is dropped with the turn.
    for (var i = 0; i < 6 && groups.relay(group.id).holder != null; i++) {
      final holder = groups.relay(group.id).holder!;
      groups.turnEnded(group.id, holder, '', failed: true);
    }
    expect(groups.relay(group.id).holder, isNull);
    final leoTells = toldTo(leo.id);
    // A fresh @ to Ann goes to Ann; the old @Leo is not taken after it.
    groups.say(group.id, leo.id, '@Ann 你好');
    expect(groups.relay(group.id).holder, ann.id);
    groups.turnEnded(group.id, ann.id, '');
    expect(toldTo(leo.id), leoTells);
  });

  test('M3/R3-d: a wanted @ within the gap is superseded by a new bot @ '
      'relay, not taken later', () async {
    groups.askedGap = const Duration(milliseconds: 120);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    groups.turnEnded(group.id, leo.id, '');
    now = now.add(const Duration(milliseconds: 20));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    // Gap past: a new @ to Mia goes to Mia now; the old awaited Leo is
    // dropped (and its timer cancelled).
    now = now.add(const Duration(milliseconds: 200));
    final before = toldTo(leo.id);
    groups.say(group.id, ann.id, '@Mia 三');
    expect(groups.relay(group.id).holder, mia.id);
    expect(toldTo(leo.id), before);
    groups.turnEnded(group.id, mia.id, '');
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), before);
    await wait(200);
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), before);
  });

  test('L1/R4-a: a timer fired while the clock is still within the gap '
      'waits the rest of it, then wakes', () async {
    groups.askedGap = const Duration(milliseconds: 150);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    expect(groups.relay(group.id).holder, leo.id);
    groups.turnEnded(group.id, leo.id, '');
    // Ann @Leo 30ms into the gap: wanted + a timer for the rest (120ms).
    now = now.add(const Duration(milliseconds: 30));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    // Let the timer fire with the clock still frozen inside the gap.
    await wait(200);
    expect(groups.relay(group.id).holder, isNull);
    final before = toldTo(leo.id);
    // Now the clock goes past the gap: it must be woken (re-armed timer).
    now = now.add(const Duration(milliseconds: 150));
    await wait(200);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), before + 1);
  });

  test('L5: handover() never says a member is no longer in the group for '
      '@ to a non-member (nothing is called on)', () async {
    groups.save(name: '江湖', members: [mia.id, leo.id]);
    // A bot outside the group cannot send there at all (error, unchanged).
    final out = await call(ann.folder, 'bot_send', {
      'to': '江湖',
      'text': '@Leo 你好',
    });
    expect(out.error, isTrue);
    // @ to a name not in the group: no handover sentence.
    final sent = await call(mia.folder, 'bot_send', {
      'to': '江湖',
      'text': '@不存在 你好',
    });
    expect(sent.error, isFalse);
    expect(sent.text, isNot(contains('no longer in the group')));
    expect(sent.text, isNot(contains('went to')));
  });
}

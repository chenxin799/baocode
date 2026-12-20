import 'dart:io';
import 'dart:math';

import 'package:baocode/bots/bot.dart';
import 'package:baocode/bots/bot_delivery.dart';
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

/// Stash #24 AC1: a bot @ refused while the bot @ budget is spent is kept
/// and given once the window has moved on, so bot_send's "it will go
/// through later" is true. R1-R8 of the ruling, with the #23 regression.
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
  var disposed = false;
  var disposed2 = false;

  setUp(() async {
    final app = Directory.systemTemp.createTempSync('groups-due-app').path;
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
    disposed = false;
    // Disposed last, after each test's own awaits: a kept timer must be
    // cancelled by dispose, never left pending.
    addTearDown(() {
      if (!disposed) bots.dispose();
    });
    addTearDown(workspace.dispose);
  });

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  String of(String group, int seq, String member) =>
      groups.receipt(group, seq)[member]!.state.name;

  int toldTo(String member) => told.where((t) => t.$1 == member).length;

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

  /// Spends [groups.askedBudget] with immediate bot @s from [mia] to
  /// [leo], leaving no holder.
  BotGroup spent({required int budget}) {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = budget
      ..askedWindow = const Duration(minutes: 10);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    for (var i = 0; i < budget; i++) {
      groups.say(group.id, mia.id, '@Leo 一 $i');
      expect(groups.relay(group.id).holder, leo.id);
      groups.turnEnded(group.id, leo.id, '');
      expect(groups.relay(group.id).holder, isNull);
    }
    expect(groups.askedStartsCount(group.id), budget);
    return group;
  }

  // --- R1 ---------------------------------------------------------------

  test('R1: budget spent keeps the bot @; past the window it is given, '
      'delivered, and counted once', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    expect(groups.relay(group.id).holder, leo.id);
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.askedStartsCount(group.id), 1);
    // 50ms into the window: budget spent. Kept, not given, not counted.
    now = started.add(const Duration(milliseconds: 50));
    final toldBefore = toldTo(leo.id);
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedStartsCount(group.id), 1);
    expect(toldTo(leo.id), toldBefore);
    expect(of(group.id, 2, leo.id), Delivery.pending.name);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(
      diag,
      contains('no holder, budget spent, kept for the window to free'),
    );
    // Still nothing while the window holds (real timer has not fired).
    await wait(100);
    expect(groups.relay(group.id).holder, isNull);
    expect(of(group.id, 2, leo.id), Delivery.pending.name);
    // The clock moves past the window before the timer fires: the timer
    // (armed for the ~200ms left) fires, finds room, and gives it to Leo.
    now = started.add(const Duration(milliseconds: 300));
    await wait(300);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), toldBefore + 1);
    expect(
      groups.askedStartsCount(group.id),
      1,
      reason: 'the 2nd start still in the window (started 0ms, now 250ms)',
    );
    expect(of(group.id, 2, leo.id), Delivery.delivered.name);
    final after = groups.askedDiagnostics(group.id, count: 40);
    expect(after, contains('gap past, going to _ask'));
    expect(after, contains('new relay, counted, 1 in window'));
  });

  // --- R2 ---------------------------------------------------------------

  test('R2: while waiting the holder is taken by someone else: the timer '
      'does not take it from them', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    // The user takes the turn meanwhile: Ann holds it.
    groups.send(group.id, text: '@Ann 你先');
    expect(groups.relay(group.id).holder, ann.id);
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    // Still Ann's: the timer did not take it.
    expect(groups.relay(group.id).holder, ann.id);
    expect(of(group.id, 2, leo.id), Delivery.pending.name);
  });

  test('R2b: while waiting the holder is taken by a bot_next: not taken '
      'back; the clock alone leaves it', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    groups.send(group.id, text: '@Ann 你先');
    expect(groups.relay(group.id).holder, ann.id);
    // Ann names Mia: the turn passes to Mia.
    groups.turnEnded(group.id, ann.id, '', next: 'Mia');
    expect(groups.relay(group.id).holder, mia.id);
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    expect(groups.relay(group.id).holder, mia.id);
  });

  // --- R3 ---------------------------------------------------------------

  test('R3: the user speaks while the budget-spent @ is awaited: the '
      'user goes first, the awaited @ is dropped, and no budget is spent '
      'by the user', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    // The user speaks, calling on Ann: the user's relay wins (never
    // budgeted), and the awaited @Leo is dropped with its timer.
    groups.send(group.id, text: '@Ann 你来说');
    expect(groups.relay(group.id).holder, ann.id);
    expect(
      groups.askedStartsCount(group.id),
      1,
      reason: 'the user\'s relay takes no budget',
    );
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    // Ann still has it: the old @Leo timer was cancelled by _start.
    expect(groups.relay(group.id).holder, ann.id);
    expect(of(group.id, 2, leo.id), Delivery.pending.name);
  });

  test('R3b: the user speaks without @: the bot who spoke last takes it, '
      'the awaited @ is gone with its timer', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    groups.turnEnded(group.id, leo.id, '');
    final started = now;
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    // Ann said last: the user's plain message gives it to Ann.
    groups.send(group.id, text: '你们继续');
    expect(groups.relay(group.id).holder, ann.id);
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    // Still Ann: the old @Leo timer never fired.
    expect(groups.relay(group.id).holder, ann.id);
  });

  // --- R4 ---------------------------------------------------------------

  test('R4: a second budget-spent bot @ supersedes the first: one slot, '
      'the latest only, nothing piled up', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 30));
    groups.say(group.id, ann.id, '@Leo 二');
    now = started.add(const Duration(milliseconds: 80));
    groups.say(group.id, leo.id, '@Mia 三'); // @ Mia supersedes @ Leo
    expect(groups.relay(group.id).holder, isNull);
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    // Only the latest (Mia) got it; Leo's #2 stays pending.
    expect(groups.relay(group.id).holder, mia.id);
    expect(of(group.id, 2, leo.id), Delivery.pending.name);
    expect(of(group.id, 3, mia.id), Delivery.delivered.name);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(diag, contains('[askDue] timer, Leo -> Mia (seq #3)'));
    // One timer: the first was cancelled when the second _wanted it.
    expect(RegExp('gap past, going to _ask').allMatches(diag).length, 1);
  });

  // --- R5 ---------------------------------------------------------------

  /// A group with the budget spent, the last @ (to Leo) kept with a timer
  /// for the ~left ms of the window. Returns the group and its start.
  (BotGroup, DateTime) keptShort(String name, {int left = 200}) {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = Duration(milliseconds: left + 50);
    final group = groups.save(name: name, members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    return (group, started);
  }

  /// As keptShort, from [started] (not overwriting it).
  (BotGroup, DateTime) keptShortAt(String name, DateTime started) {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    final group = groups.save(name: name, members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    return (group, started);
  }

  test('R5 control: the probe is real — a kept timer fires after the '
      'window and leaves its mark', () async {
    final (group, started) = keptShort('control');
    final before = groups.askedEventCount(group.id);
    now = started.add(const Duration(milliseconds: 400));
    await wait(300);
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedEventCount(group.id), greaterThan(before));
  });

  test('R5: dispose cancels the kept timer — with a live control in the '
      'same run delivering', () async {
    // Control on a bots of its own (disposing one does not cancel the
    // other's timers): proves the probe (the timer delivers when kept).
    final app2 = Directory.systemTemp.createTempSync('groups-due-ctl').path;
    addTearDown(() => Directory(app2).deleteSync(recursive: true));
    final ws2 = Workspace(kernels: [kernel], projects: [Project('app', app2)]);
    final bots2 = Bots(
      workspace: ws2,
      folders: MemoryBotFolders(),
      store: MemoryPreferenceStore(),
      chinese: true,
      clock: () => now,
      computer: () async => 'Mac',
    );
    addTearDown(() {
      if (!disposed2) bots2.dispose();
    });
    addTearDown(ws2.dispose);
    await bots2.start();
    final m2 = bots2.save(
      name: 'Mia',
      identity: '',
      abilities: {},
      chatOnly: true,
    );
    final l2 = bots2.save(name: 'Leo', identity: '', abilities: {});
    final a2 = bots2.save(name: 'Ann', identity: '', abilities: {});
    final told2 = <(String, String)>[];
    final g2 = bots2.groups
      ..random = Random(1)
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    g2.tell = (group, member, note) => told2.add((member, note));
    final control = g2.save(name: 'control', members: [m2.id, l2.id, a2.id]);
    g2.say(control.id, m2.id, '@Leo 一');
    final started = now;
    g2.turnEnded(control.id, l2.id, '');
    now = started.add(const Duration(milliseconds: 50));
    g2.say(control.id, a2.id, '@Leo 二');
    expect(g2.relay(control.id).holder, isNull);
    // The disposed one: same setup on the main bots, then dispose. Its
    // own start is the same `started` (keptShort uses now = started+50).
    final (group, _) = keptShortAt('disposed', started);
    final before = groups.askedEventCount(group.id);
    bots.dispose();
    disposed = true;
    now = started.add(const Duration(milliseconds: 400));
    await wait(300);
    // Control delivers (probe is real); the disposed one never fires.
    expect(g2.relay(control.id).holder, l2.id);
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedEventCount(group.id), before);
    // The bots then disposed: not disposed twice.
    bots2.dispose();
    disposed2 = true;
  });

  test('R5: delete cancels the kept timer — control delivers, the '
      'deleted group gets nothing', () async {
    final (control, started) = keptShort('control');
    final (group, _) = keptShort('deleted');
    groups.delete(group.id);
    final before = groups.askedEventCount(group.id);
    expect(groups.byId(group.id), isNull);
    now = started.add(const Duration(milliseconds: 400));
    await wait(300);
    expect(groups.relay(control.id).holder, leo.id);
    expect(groups.byId(group.id), isNull);
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedEventCount(group.id), before);
  });

  test('R5: the waited member moved out of the group: the timer is '
      'cancelled; moved back, the old @ does not come due', () async {
    final (control, started) = keptShort('control');
    final (group, _) = keptShort('moved');
    final before = groups.askedEventCount(group.id);
    groups.save(id: group.id, name: 'moved', members: [mia.id, ann.id]);
    groups.save(id: group.id, name: 'moved', members: [mia.id, leo.id, ann.id]);
    now = started.add(const Duration(milliseconds: 400));
    await wait(300);
    expect(groups.relay(control.id).holder, leo.id);
    expect(groups.relay(group.id).holder, isNull);
    // No asked/@ event from the old timer after it was cancelled.
    expect(groups.askedEventCount(group.id), before);
  });

  test('R5: the waited bot deleted: the timer is cancelled and fires '
      'nothing — no exception, no delivery', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 50));
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    bots.delete(leo.id);
    // The deleted member is gone from the group; the kept @ with it.
    final before = groups.askedEventCount(group.id);
    now = started.add(const Duration(milliseconds: 400));
    await wait(300);
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedEventCount(group.id), before);
  });

  // --- R6 ---------------------------------------------------------------

  test('R6: with the clock frozen the timer re-arms for the time the '
      'window has left; it does not spin nor drop it', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    groups.turnEnded(group.id, leo.id, '');
    // Clock frozen at the moment the window opened: the timer is armed
    // for 250ms; when it fires the clock still says 0ms elapsed.
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    await wait(400);
    // Fired once, re-armed for the rest (250ms): still not given, and
    // not dropped — one re-arm, not a spin.
    expect(groups.relay(group.id).holder, isNull);
    final diag = groups.askedDiagnostics(group.id, count: 64);
    expect(
      diag,
      contains('budget spent, waiting for the window (250ms), re-armed'),
    );
    expect(diag, isNot(contains('dropped')));
    final rearmed = RegExp('waiting for the window').allMatches(diag).length;
    expect(rearmed, 1, reason: 'one timer fire -> one re-arm in 400ms');
    // The clock moves past the window: the re-armed timer delivers.
    now = now.add(const Duration(milliseconds: 300));
    await wait(400);
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedStartsCount(group.id), 1);
  });

  // --- R7 ---------------------------------------------------------------

  test('R7: the #23 replay — the bot_next dropped awaited @ is counted '
      'once; the 7th @ is refused at once (member NOT woken now), kept, '
      'and delivered when the window has moved on', () async {
    groups.askedGap = const Duration(seconds: 20);
    groups.askedWindow = const Duration(minutes: 10);
    final group = groups.save(name: '大肥鱼↔卢米(协调)', members: [mia.id, leo.id]);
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
    at(96000);
    final toldBefore = toldTo(leo.id);
    groups.turnEnded(group.id, leo.id, '<bot_say>在</bot_say>', next: 'Mia');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedStartsCount(group.id), 3, reason: 'turnEnded-next +1');
    expect(toldTo(leo.id), toldBefore + 1);
    var diag = groups.askedDiagnostics(group.id, count: 60);
    expect(diag, contains('[turnEnded-next]'));
    expect(
      diag,
      contains(
        'bot_next took it, awaited @ dropped but counted, counted, 3 in window',
      ),
    );
    expect(diag, contains('moved to a free member, not counted'));
    expect(diag, contains('waking, told (no budget step), not counted'));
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
    // #29 13:02:24.714 (289.6s): immediate @: counted 6 — budget spent.
    at(289600);
    groups.say(group.id, mia.id, '@Leo 五');
    expect(groups.askedStartsCount(group.id), 6);
    groups.turnEnded(group.id, leo.id, '');
    // #31 13:03:05.834 (330.7s): the 7th @ is refused at once — no holder
    // now, not counted, Leo not woken now — and kept till the window
    // frees. The rejection is NOW; it is not "never".
    at(330700);
    final told7 = toldTo(leo.id);
    final said7 = groups.say(group.id, mia.id, '@Leo 六');
    expect(groups.relay(group.id).holder, isNull, reason: 'refused now');
    expect(groups.askedStartsCount(group.id), 6);
    expect(toldTo(leo.id), told7, reason: 'the member is not woken now');
    expect(
      groups.receipt(group.id, said7.seq)[leo.id]?.state,
      Delivery.pending,
    );
    diag = groups.askedDiagnostics(group.id, count: 60);
    expect(
      diag,
      contains('no holder, budget spent, kept for the window to free'),
    );
    // The #23 mark started at 12:57:35.123 (96s) leaves the window at
    // 13:07:35.123 (696s). Clock before it: still refused (kept, not
    // dropped), the member still not woken.
    at(690000);
    await wait(100);
    expect(groups.relay(group.id).holder, isNull);
    // #13 (0ms) and #15 (82.2s) have slid out (690s − 82.2s = 607.8s >
    // 600s): 4 remain. The kept @ is still held, not delivered: the clock
    // alone delivers nothing.
    expect(groups.askedStartsCount(group.id), 4);
    expect(
      groups.receipt(group.id, said7.seq)[leo.id]?.state,
      Delivery.pending,
    );
    diag = groups.askedDiagnostics(group.id, count: 60);
    expect(diag.split('\n').last, contains('kept for the window to free'));
    expect(
      diag.split('\n').where((l) => l.contains('[askDue]')).isEmpty,
      isTrue,
      reason: 'the kept timer has not fired; nothing dropped it',
    );
    // The timer armed for ~365.3s of real time is too long here: the same
    // delivery is proved in R1b. On this replay, the clock moves past the
    // window and the leg is checked by the kept (not dropped) state above.
  });

  test('R7b: refused at once, then delivered: with the window shortened '
      'the kept @ comes due after it, still a single count', () async {
    // The same shape as the 7th @ with a 300ms window: immediate refusal
    // at the 7th, then a delivery after the window, counted once.
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 300);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 100));
    final toldBefore = toldTo(leo.id);
    final said = groups.say(group.id, mia.id, '@Leo 二');
    expect(groups.relay(group.id).holder, isNull);
    expect(toldTo(leo.id), toldBefore);
    expect(groups.receipt(group.id, said.seq)[leo.id]?.state, Delivery.pending);
    now = started.add(const Duration(milliseconds: 400));
    await wait(400);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), toldBefore + 1);
    expect(
      groups.receipt(group.id, said.seq)[leo.id]?.state,
      Delivery.delivered,
    );
    expect(groups.askedStartsCount(group.id), 1, reason: 'counted once');
  });

  // --- R8 ---------------------------------------------------------------

  test('R8: no awaited @, a plain bot_next takes no budget', () {
    groups.askedGap = Duration.zero;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    expect(groups.askedStartsCount(group.id), 0);
    groups.turnEnded(group.id, mia.id, '', next: 'Ann');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.askedStartsCount(group.id), 0);
  });

  test('R8: the user\'s send() still starts a relay with the budget spent', () {
    final group = spent(budget: 1);
    groups.send(group.id, text: '@Ann 用户说话');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.askedStartsCount(group.id), 1);
  });

  test('R8: the user @ a busy member via _start -> _instead takes no '
      'budget', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(minutes: 10);
    final group = spent(budget: 1);
    // Ann is busy in another chat.
    final other = groups.save(name: '别的群', members: [ann.id, leo.id]);
    groups.send(other.id, text: '@Ann 你在吗');
    await wait(60);
    expect(groups.answering(ann.id), other.id);
    groups.send(group.id, text: '@Ann 你说');
    // Ann is busy: it went to another free member (not counted).
    expect(groups.relay(group.id).holder, isNot(ann.id));
    expect(groups.askedStartsCount(group.id), 1);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(diag, contains('moved to a free member, not counted'));
  });

  test('R8: _instead stops with no passes and takes no budget', () {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1;
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    expect(groups.askedStartsCount(group.id), 1);
    // Leo has it; passes left at group.passes. Ann @ Leo while held with
    // the budget spent is kept for the window to free — not refused.
    // Updated from the recorded "held by Leo, budget spent" ("not
    // awaited") per Stash #24 AC3 ruling task 1 and AC1 verdict M1:
    // bot_send's promise ("it will go through later, when the window
    // frees") is the same on the held path, so it must be kept (_wanted
    // + a window timer), as the no-holder path already is.
    groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedStartsCount(group.id), 1);
    final diag = groups.askedDiagnostics(group.id, count: 40);
    expect(
      diag,
      contains('held by Leo, budget spent, kept for the window to free'),
    );
  });

  // --- M1 symmetry: held + budget spent -------------------------------

  test('M1: held + budget spent keeps the bot @, is not missed when the '
      'turn ends, and is given when the window frees (symmetry with no '
      'holder)', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    expect(groups.relay(group.id).holder, leo.id);
    final toldBefore = toldTo(leo.id);
    // 50ms into the window: Leo still holds it, budget spent. Kept, not
    // counted, wanted and a window timer armed — as with no holder.
    now = started.add(const Duration(milliseconds: 50));
    final second = groups.say(group.id, ann.id, '@Leo 二');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.askedStartsCount(group.id), 1);
    expect(toldTo(leo.id), toldBefore);
    expect(of(group.id, second.seq, leo.id), Delivery.queued.name);
    expect(
      groups.handover(group.id, ann.id, second)?.why,
      'budget spent',
      reason:
          'bot_send says "later, when the window frees" — the @ is '
          'kept, not refused',
    );
    var diag = groups.askedDiagnostics(group.id, count: 40);
    expect(
      diag,
      contains('held by Leo, budget spent, kept for the window to free'),
    );
    // The turn ends while the budget is still spent: kept, not missed
    // ([_stopQueued] is not reached; the delivery stays queued).
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedStartsCount(group.id), 1);
    expect(toldTo(leo.id), toldBefore);
    expect(of(group.id, second.seq, leo.id), Delivery.queued.name);
    diag = groups.askedDiagnostics(group.id, count: 40);
    expect(
      diag,
      contains('turn ended, budget spent, kept for the window to free'),
    );
    // Still nothing while the window holds.
    await wait(100);
    expect(groups.relay(group.id).holder, isNull);
    expect(of(group.id, second.seq, leo.id), Delivery.queued.name);
    // The clock moves past the window: the armed timer fires, gives it
    // to Leo, counted once.
    now = started.add(const Duration(milliseconds: 300));
    await wait(300);
    expect(groups.relay(group.id).holder, leo.id);
    expect(toldTo(leo.id), toldBefore + 1);
    expect(groups.askedStartsCount(group.id), 1);
    expect(of(group.id, second.seq, leo.id), Delivery.delivered.name);
    final after = groups.askedDiagnostics(group.id, count: 50);
    expect(after, contains('gap past, going to _ask'));
    expect(after, contains('new relay, counted, 1 in window'));
  });

  test('M1: the user speaking cancels the held+spent kept timer', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    now = started.add(const Duration(milliseconds: 50));
    final second = groups.say(group.id, ann.id, '@Leo 二');
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.relay(group.id).holder, isNull);
    expect(of(group.id, second.seq, leo.id), Delivery.queued.name);
    // The user speaks, calling on Ann: the kept @ is dropped with its
    // timer, and the user's relay takes no budget.
    groups.send(group.id, text: '@Ann 你来说');
    expect(groups.relay(group.id).holder, ann.id);
    expect(groups.askedStartsCount(group.id), 1);
    final before = groups.askedEventCount(group.id);
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    expect(groups.relay(group.id).holder, ann.id);
    expect(of(group.id, second.seq, leo.id), Delivery.queued.name);
    expect(groups.askedEventCount(group.id), before);
  });

  test('M1: a second held+spent @ supersedes the first: one slot, one '
      'timer, the latest only', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 200);
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.say(group.id, mia.id, '@Leo 一');
    final started = now;
    now = started.add(const Duration(milliseconds: 30));
    groups.say(group.id, ann.id, '@Leo 二');
    groups.turnEnded(group.id, leo.id, '');
    now = started.add(const Duration(milliseconds: 80));
    // Leo is free now and @Mia: the kept @Leo is superseded.
    groups.say(group.id, leo.id, '@Mia 三');
    expect(groups.relay(group.id).holder, isNull);
    now = started.add(const Duration(milliseconds: 300));
    await wait(250);
    // Only the latest (#3, Mia) got it; Leo's superseded #2 stays queued.
    expect(groups.relay(group.id).holder, mia.id);
    expect(of(group.id, 2, leo.id), Delivery.queued.name);
    expect(of(group.id, 3, mia.id), Delivery.delivered.name);
    final diag = groups.askedDiagnostics(group.id, count: 60);
    expect(diag, contains('[askDue] timer, Leo -> Mia (seq #3)'));
    // One timer: the earlier ones were cancelled when superseded.
    expect(RegExp('gap past, going to _ask').allMatches(diag).length, 1);
  });

  test('M1: held with no passes left is still refused and stops the '
      'turn — not confused with the budget spent', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 10
      ..askedWindow = const Duration(milliseconds: 250);
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      passes: 2,
    );
    groups.say(group.id, mia.id, '@Leo 一');
    // Held by Leo: Ann @Mia is awaited and counted at Leo's turn end
    // (one pass spent; Mia holds it).
    groups.say(group.id, ann.id, '@Mia 二');
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.relay(group.id).holder, mia.id);
    expect(groups.relay(group.id).left, 1);
    // Again: awaited and counted at Mia's turn end (last pass spent).
    groups.say(group.id, ann.id, '@Leo 三');
    groups.turnEnded(group.id, mia.id, '');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.relay(group.id).left, 0);
    // Held by Leo with no passes left: nothing is kept, no timer armed.
    final fourth = groups.say(group.id, ann.id, '@Leo 四');
    expect(groups.relay(group.id).holder, leo.id);
    expect(
      groups.askedDiagnostics(group.id, count: 60),
      contains('held by Leo, no passes'),
    );
    final before = groups.askedEventCount(group.id);
    groups.turnEnded(group.id, leo.id, '');
    expect(groups.relay(group.id).holder, isNull);
    // The turn stops and what was queued is missed ([_stopQueued]).
    expect(of(group.id, fourth.seq, leo.id), Delivery.missed.name);
    now = now.add(const Duration(milliseconds: 300));
    await wait(300);
    expect(groups.relay(group.id).holder, isNull);
    expect(groups.askedEventCount(group.id), before);
  });

  // --- AC2 merged: per-group budget and window in _askedFrees -----------

  test('M2: _askedFrees reads each group\'s own window and budget', () async {
    groups
      ..askedGap = Duration.zero
      ..askedBudget = 1
      ..askedWindow = const Duration(milliseconds: 250);
    final plain = groups.save(name: 'plain', members: [mia.id, leo.id, ann.id]);
    final slow = groups.save(
      name: 'slow',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 1,
      askedWindow: 2,
    );
    final two = groups.save(
      name: 'two',
      members: [mia.id, leo.id, ann.id],
      askedBudget: 2,
      askedWindow: 2,
    );
    final started = now;
    for (final group in [plain, slow, two]) {
      groups.say(group.id, mia.id, '@Leo 一');
      groups.turnEnded(group.id, leo.id, '');
    }
    now = started.add(const Duration(milliseconds: 50));
    final freesPlain = groups.askedFreesFor(plain.id);
    expect(freesPlain, greaterThan(const Duration(milliseconds: 150)));
    expect(freesPlain, lessThanOrEqualTo(const Duration(milliseconds: 250)));
    final freesSlow = groups.askedFreesFor(slow.id);
    expect(freesSlow, greaterThan(const Duration(milliseconds: 1900)));
    expect(freesSlow, lessThanOrEqualTo(const Duration(seconds: 2)));
    // Two starts allowed: one in the window is not spent.
    expect(groups.askedFreesFor(two.id), Duration.zero);
    // A kept @ in each group waits its own window: the plain group's
    // 250ms timer gives it; the slow group's 2s timer has not fired.
    groups.say(plain.id, ann.id, '@Leo 二');
    groups.say(slow.id, ann.id, '@Leo 二');
    now = started.add(const Duration(milliseconds: 300));
    await wait(300);
    expect(groups.relay(plain.id).holder, leo.id);
    expect(groups.relay(slow.id).holder, isNull);
    expect(groups.askedStartsCount(slow.id), 1);
  });

  test(
    'M2: budget 0 and window 0: _askedFrees is zero and nothing throws',
    () async {
      groups
        ..askedGap = Duration.zero
        ..askedBudget = 1
        ..askedWindow = const Duration(milliseconds: 250);
      final unbounded = groups.save(
        name: 'unbounded',
        members: [mia.id, leo.id, ann.id],
        askedBudget: 0,
        askedWindow: 0,
      );
      final bounded = groups.save(
        name: 'bounded',
        members: [mia.id, leo.id, ann.id],
      );
      final started = now;
      // One start each while the budget still bounds them.
      groups.say(bounded.id, mia.id, '@Leo 一');
      groups.turnEnded(bounded.id, leo.id, '');
      groups.say(unbounded.id, mia.id, '@Leo 一');
      groups.turnEnded(unbounded.id, leo.id, '');
      expect(groups.askedFreesFor(unbounded.id), Duration.zero);
      expect(groups.askedFreesFor(bounded.id), greaterThan(Duration.zero));
      // Make the bounded group unbounded, then move past the window: its
      // start is now past the window, so live is empty. Without the
      // budget==0 guard, reduce would throw StateError on the empty list.
      groups.save(
        id: bounded.id,
        name: 'bounded',
        members: [mia.id, leo.id, ann.id],
        askedBudget: 0,
      );
      now = started.add(const Duration(minutes: 11));
      expect(groups.askedFreesFor(bounded.id), Duration.zero);
      expect(groups.askedFreesFor(unbounded.id), Duration.zero);
      // window == 0 is zero too, and a windowless group delivers at once
      // (its budget never fills); unbounded stays immediate as well.
      final windowless = groups.save(
        name: 'windowless',
        members: [mia.id, leo.id, ann.id],
        askedBudget: 1,
        askedWindow: 0,
      );
      expect(groups.askedFreesFor(windowless.id), Duration.zero);
      groups.say(windowless.id, mia.id, '@Leo 一');
      expect(groups.relay(windowless.id).holder, leo.id);
      groups.turnEnded(windowless.id, leo.id, '');
      groups.say(windowless.id, mia.id, '@Leo 二');
      expect(groups.relay(windowless.id).holder, leo.id);
      expect(groups.askedStartsCount(windowless.id), 0);
      // Leo is free again (it held windowless): the unbounded group's next
      // @ goes to it at once too.
      groups.turnEnded(windowless.id, leo.id, '');
      groups.say(unbounded.id, mia.id, '@Leo 二');
      expect(groups.relay(unbounded.id).holder, leo.id);
      expect(groups.askedStartsCount(unbounded.id), 0);
    },
  );

  // --- bot_send text ----------------------------------------------------

  test('bot_send, budget spent: says not called now, and when it will go '
      'through — the message is pending meanwhile', () async {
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
    expect(sent.text, contains('later, when the window frees'));
    expect(groups.relay(group.id).holder, isNull);
    expect(of(group.id, 2, leo.id), Delivery.pending.name);
  });
}

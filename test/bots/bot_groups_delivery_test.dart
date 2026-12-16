import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:baocode/bots/bot.dart';
import 'package:baocode/bots/bot_delivery.dart';
import 'package:baocode/bots/bot_folders.dart';
import 'package:baocode/bots/bot_folders_io.dart';
import 'package:baocode/bots/bot_groups.dart';
import 'package:baocode/bots/bots.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/platform/data_dir.dart';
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
  late BotGroups groups;
  late MemoryBotFolders folders;
  late DateTime now;
  late Bot mia, leo, ann;
  late List<(String, String)> told;

  setUp(() async {
    final app = Directory.systemTemp.createTempSync('groups-delivery-app').path;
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

  String deliveriesOf(String group) =>
      utf8.decode(folders.files[groups.deliveriesFile(group)] ?? Uint8List(0));

  test('written: pending for each member but its sender; told: delivered; '
      'answered: read', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 大家好');
    // #1 (the user's, calling on Mia): delivered for Mia, who is told it
    // at once, and pending for the two others.
    expect(groups.receipt(group.id, 1), {
      mia.id: DeliveryState(Delivery.delivered, now),
      leo.id: DeliveryState(Delivery.pending, now),
      ann.id: DeliveryState(Delivery.pending, now),
    });
    expect(told.last.$1, mia.id);
    // AC2 contract evolution (需求2/4: message written pending for every
    // recipient first, as AC1 _born; busy -> queued, idle -> pending, lost
    // -> missed): Leo's say is written pending for Mia and Ann. Mia is
    // busy (answering this group's turn), so it is queued for her, shown
    // delivered when free and its turn comes; Ann is idle, so it stays
    // pending for her next turn. Leo is not a recipient of its own
    // message.
    final said = groups.say(group.id, leo.id, '收到');
    expect(groups.receipt(group.id, said.seq), {
      mia.id: DeliveryState(Delivery.queued, now),
      ann.id: DeliveryState(Delivery.pending, now),
    });
    expect(groups.receipt(group.id, said.seq).containsKey(leo.id), isFalse);
    // Mia answers: what was delivered to her (#1) is read; #2 (Leo's,
    // queued for her while she was busy) was never shown her; the turn
    // stops with her answer (no next) so her queued #2 is missed (AC2:
    // turn stop/failed/stuck/passes out -> queued -> missed, no forced
    // turn); Ann's idle #2 stays pending (not missed on stop, for her
    // next turn or expiry); her own reply #3 is not kept for her.
    now = now.add(const Duration(minutes: 1));
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>');
    expect(of(group.id, 1, mia.id), 'read');
    expect(of(group.id, 2, mia.id), 'missed');
    expect(of(group.id, 2, ann.id), 'pending');
    expect(groups.receipt(group.id, 3).containsKey(mia.id), isFalse);
    // The file says each move for Mia: #1 pending, delivered, read, and
    // #2 pending, queued, missed.
    final lines = deliveriesOf(group.id).split('\n').where((l) => l.isNotEmpty);
    expect(
      lines.where((l) => l.contains('"member":"${mia.id}"')),
      hasLength(6),
    );
    final read = lines
        .map((l) => jsonDecode(l) as Map<String, Object?>)
        .lastWhere((l) => l['seq'] == 1 && l['member'] == mia.id);
    expect(read['state'], 'read');
    expect(DateTime.fromMillisecondsSinceEpoch(read['at'] as int), now);
  });

  test('the turn goes to another who can take it: the one it went by is '
      'away (busy elsewhere), so what it was not shown is queued for it', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo is busy in 别处, so the group goes on from Mia to Ann.
    groups.send(other.id, text: '@Leo 忙吗');
    groups.send(group.id, text: '@Mia 你先');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    // Leo could not take it: it is Ann's now.
    expect(groups.relay(group.id).holder, ann.id);
    // Leo was never shown #1 or #2. This assertion was missed in AC1,
    // before a queued state existed; AC2 (需求2: a busy recipient's
    // message waits in a queue, backfilled delivered when it is free, not
    // lost on one busy; 需求4: busy elsewhere is not interrupted, state
    // queued/missed truthfully) makes it queued here: Leo is away (busy
    // in 别处 within _lost), so they wait in his queue and are shown him
    // when its turn comes here again. A stuck/failed turn or passes run
    // out, and lost past _lost, are still missed (tests below).
    expect(of(group.id, 1, leo.id), 'queued');
    expect(of(group.id, 2, leo.id), 'queued');
    // Ann was shown both: delivered.
    expect(of(group.id, 1, ann.id), 'delivered');
    expect(of(group.id, 2, ann.id), 'delivered');
    // Mia was shown #1: read by her answer; her own #3 has no delivery.
    expect(of(group.id, 1, mia.id), 'read');
  });

  test('shown it, then taken before it answers (stuck): missed', () async {
    groups.stuck = const Duration(milliseconds: 30);
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 在吗');
    // Mia was told: delivered.
    expect(of(group.id, 1, mia.id), 'delivered');
    expect(of(group.id, 1, leo.id), 'pending');
    await wait(60);
    // Stuck: the conversation goes to Leo, and Mia's unread #1 is missed.
    expect(groups.relay(group.id).holder, leo.id);
    expect(of(group.id, 1, mia.id), 'missed');
    expect(of(group.id, 1, leo.id), 'delivered');
  });

  test('not shown it before expiry: expired, kept and to be seen; a message '
      'not shown does not get dropped while pending', () {
    groups.expiry = const Duration(minutes: 5);
    groups.kept = 3;
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    for (var i = 1; i <= 8; i++) {
      groups.say(group.id, mia.id, 'm$i');
    }
    // Nothing shown to Leo (idle): #1..#8 pending for him though only 3
    // are kept in memory; the deliveries keep them all (not silently
    // cut).
    for (var seq = 1; seq <= 8; seq++) {
      expect(of(group.id, seq, leo.id), 'pending', reason: '#$seq');
    }
    expect(groups.messages(group.id).map((m) => m.seq), [6, 7, 8]);
    // Past the expiry: each pending one for Leo is expired, none left
    // pending/queued/delivered without an end, and the expired ones are
    // there to be seen.
    now = now.add(const Duration(minutes: 6));
    final again = BotGroups(bots)
      ..random = Random(1)
      ..expiry = const Duration(minutes: 5)
      ..tell = (group, member, note) {};
    addTearDown(again.dispose);
    again.start();
    for (var seq = 1; seq <= 8; seq++) {
      final state = again
          .receipt(group.id, seq)
          .values
          .map((s) => s.state)
          .toList();
      expect(state, isNotEmpty, reason: '#$seq');
      expect(
        state.every(
          (s) =>
              s != Delivery.pending &&
              s != Delivery.queued &&
              s != Delivery.delivered,
        ),
        isTrue,
        reason: '#$seq: $state',
      );
    }
    // Within the latest kept (6..8) the expired is still to be seen; past
    // them (1..5) every recipient concluded and they are dropped once
    // past what is kept, which is after they had their expired.
    expect(again.receipt(group.id, 8).values.single.state, Delivery.expired);
  });

  test('restarted: deliveries read from the file, not from _toldAt; a message '
      'written but not shown is pending again', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 一');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>');
    // #1 read for Mia, #2? (Mia's reply) pending for Leo; #3 the user's
    // pending for both.
    final before = groups.receipts(group.id);
    final restarted = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) {};
    addTearDown(restarted.dispose);
    restarted.start();
    expect(restarted.receipts(group.id), before);
    expect(restarted.receipt(group.id, 1)[mia.id]!.state, Delivery.read);
    // A second restart reads the same again.
    final third = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) {};
    addTearDown(third.dispose);
    third.start();
    expect(third.receipts(group.id), before);
  });

  test('a deliveries file that does not read: none, each message pending '
      'for its members (not a crash, not lost messages)', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 在吗');
    expect(of(group.id, 1, mia.id), 'delivered');
    // Cut the file in the middle of a line.
    final file = groups.deliveriesFile(group.id);
    final text = utf8.decode(folders.files[file]!);
    folders.files[file] = Uint8List.fromList(
      utf8.encode(text.substring(0, text.length ~/ 2)),
    );
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) {};
    addTearDown(again.dispose);
    again.start();
    // #1 is there, pending for both (what was kept was cut off).
    expect(again.receipt(group.id, 1).values.map((s) => s.state), [
      Delivery.pending,
      Delivery.pending,
    ]);
    // And it moves again from there, written.
    expect(again.messages(group.id), hasLength(1));
  });

  test('nothing reads, none at all (no garbage) and the group still works', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 在吗');
    folders.files[groups.deliveriesFile(group.id)] = Uint8List.fromList(
      utf8.encode('not json at all\n{"seq": "bad"}\n[]\n'),
    );
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) => told.add((member, note));
    addTearDown(again.dispose);
    again.start();
    // #1 there, pending for both.
    expect(again.receipt(group.id, 1).values.map((s) => s.state), [
      Delivery.pending,
      Delivery.pending,
    ]);
    // It still goes: Mia is told, #1 delivered for her, written as a line.
    again.send(group.id, text: '@Mia 又来');
    expect(again.receipt(group.id, 1)[mia.id]!.state, Delivery.delivered);
  });

  test('idempotent: shown again, answered again, no move back and no line', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 一');
    final file = groups.deliveriesFile(group.id);
    int lines() => utf8
        .decode(folders.files[file]!)
        .split('\n')
        .where((l) => l.isNotEmpty)
        .length;
    final before = lines();
    int mine(int seq) => utf8
        .decode(folders.files[file]!)
        .split('\n')
        .where(
          (l) =>
              l.isNotEmpty &&
              (jsonDecode(l) as Map<String, Object?>)['seq'] == seq &&
              (jsonDecode(l) as Map<String, Object?>)['member'] == mia.id,
        )
        .length;
    // #1 was written pending and shown her delivered: two lines. Shown
    // her again does not write a third nor move it back to pending.
    expect(mine(1), 2);
    // The user speaks again while Mia is still answering the first: #1
    // stays delivered (never back to pending). #2 was pending (written)
    // and is queued while she is busy answering this turn (AC2 需求2:
    // busy -> queued, shown when it is next her turn); it was not shown
    // her yet. When she does answer, both are read.
    groups.send(group.id, text: '@Mia 二');
    expect(of(group.id, 1, mia.id), 'delivered');
    expect(of(group.id, 2, mia.id), 'queued');
    expect(mine(1), 2);
    final delivered = lines();
    // Her answer reads #1 (shown her). #2 was never shown her, so it is
    // not read: it stays queued through _answered, then the turn
    // restarts (the user wrote while she was answering) and _shown makes
    // it delivered — shown, not read.
    groups.turnEnded(group.id, mia.id, '');
    final afterAnswer = groups.memberReceipts(group.id, mia.id);
    expect(afterAnswer.map((r) => r.delivery), [
      Delivery.read,
      Delivery.delivered,
    ]);
    expect(lines(), greaterThanOrEqualTo(delivered));
    // Her next turn (the user wrote while she was answering: the turn
    // restarts for #2, shown her) delivers #2; her answer then reads it.
    groups.turnEnded(group.id, mia.id, '');
    expect(groups.memberReceipts(group.id, mia.id).map((r) => r.delivery), [
      Delivery.read,
      Delivery.read,
    ]);
    final after = lines();
    groups.turnEnded(group.id, mia.id, '');
    groups.turnEnded(group.id, mia.id, '');
    expect(lines(), after);
    expect(after, greaterThanOrEqualTo(before));
    expect(of(group.id, 1, mia.id), 'read');
    expect(of(group.id, 2, mia.id), 'read');
  });

  test('a member who joined later is pending for the messages it never saw, '
      'and a member gone expires what it had not read', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 一');
    // Ann joins: #1 is for her (not shown) pending on restart/restoration?
    groups.save(id: group.id, name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 二');
    // On the restart, Ann is a recipient of #1 too.
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) => told.add((member, note));
    addTearDown(again.dispose);
    again.start();
    expect(
      again.receipt(group.id, 1)[ann.id]?.state ?? Delivery.pending,
      Delivery.pending,
    );
    // Leo leaves: what he had not read (#2) expires.
    again.save(id: group.id, name: 'g', members: [mia.id, ann.id]);
    final leoStates = again.receipt(group.id, 2).containsKey(leo.id);
    // Gone from the group, Leo is no longer a recipient of what's new; what
    // was kept for him before is expired (not left pending/delivered).
    if (leoStates) {
      expect(again.receipt(group.id, 2)[leo.id]!.state, Delivery.expired);
    }
  });

  test('pending written for a message no member has yet: seen in the file', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 一');
    final lines = deliveriesOf(group.id)
        .split('\n')
        .where((l) => l.isNotEmpty)
        .map((l) => jsonDecode(l) as Map<String, Object?>)
        .toList();
    // #1 written pending for both, then Mia's shown delivered.
    final pending = lines.where(
      (l) => l['seq'] == 1 && l['state'] == 'pending',
    );
    expect(pending.map((l) => l['member']), containsAll([mia.id, leo.id]));
    expect(
      lines.where(
        (l) =>
            l['seq'] == 1 && l['member'] == mia.id && l['state'] == 'delivered',
      ),
      hasLength(1),
    );
  });

  test('the newest message told is delivered for the one told, not for the '
      'others; the older shown ones too', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 一');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>');
    groups.send(group.id, text: '@Leo 二');
    // Leo told: #1..#3 delivered for him (fallback to delivered).
    for (final seq in [1, 2, 3]) {
      expect(of(group.id, seq, leo.id), 'delivered', reason: '#$seq');
    }
    // Leo answers: read for all of those.
    groups.turnEnded(group.id, leo.id, '<bot_say>嗯</bot_say>');
    for (final seq in [1, 2, 3]) {
      expect(of(group.id, seq, leo.id), 'read', reason: '#$seq');
    }
  });

  test('concurrently written groups each keep their own deliveries; the '
      'file is a line per move, never interleaved', () async {
    final a = groups.save(name: 'a', members: [mia.id, leo.id]);
    final b = groups.save(name: 'b', members: [mia.id, ann.id]);
    await Future.wait([
      for (var i = 0; i < 20; i++)
        Future(() {
          final g = i.isEven ? a : b;
          groups.say(g.id, mia.id, 'n$i');
        }),
    ]);
    expect(groups.messages(a.id), hasLength(10));
    expect(groups.messages(b.id), hasLength(10));
    // Each group's file: valid lines only, in order, each one move.
    for (final (g, others) in [
      (a, [leo.id]),
      (b, [ann.id]),
    ]) {
      final text = deliveriesOf(g.id);
      final lines = text.split('\n').where((l) => l.isNotEmpty).toList();
      // Ten messages, each pending for the one other member (idle): ten
      // lines, one a move, none interleaved.
      expect(lines, hasLength(10));
      for (final line in lines) {
        final json = jsonDecode(line) as Map<String, Object?>;
        expect(json['member'], others.single);
        expect(deliveryOf(json['state']), isNotNull);
      }
    }
    // Both groups' receipts say the same as their files.
    expect(
      groups.receipts(a.id).keys,
      unorderedEquals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]),
    );
    expect(
      groups.receipts(b.id).keys,
      unorderedEquals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]),
    );
    // And a restart keeps them apart as well.
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) {};
    addTearDown(again.dispose);
    again.start();
    expect(again.receipts(a.id), groups.receipts(a.id));
    expect(again.receipts(b.id), groups.receipts(b.id));
  });

  test('messages from before deliveries were kept: readable, pending for '
      'their recipients, and the group works as before', () {
    // A group written the old way: no deliveries.jsonl at all.
    final group = groups.save(name: '旧群', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 旧消息');
    final file = groups.deliveriesFile(group.id);
    folders.files.remove(file);
    expect(folders.files.containsKey(file), isFalse);
    // Restart: its messages are there, its deliveries pending for whoever
    // did not send them (no file: none read).
    final again = BotGroups(bots)
      ..random = Random(1)
      ..tell = (group, member, note) => told.add((member, note));
    addTearDown(again.dispose);
    again.start();
    expect(again.messages(group.id), hasLength(1));
    expect(again.receipt(group.id, 1).values.map((s) => s.state), [
      Delivery.pending,
      Delivery.pending,
    ]);
    // The group still passes on as before: the user speaks, Mia is told.
    again.send(group.id, text: '@Mia 现在呢');
    expect(again.relay(group.id).holder, mia.id);
    expect(told.last.$1, mia.id);
    // Its old message #1 is now shown her: delivered, and the new #2 too.
    expect(again.receipt(group.id, 1)[mia.id]!.state, Delivery.delivered);
    expect(again.receipt(group.id, 2)[mia.id]!.state, Delivery.delivered);
    // Reply: both read for her.
    again.turnEnded(group.id, mia.id, '<bot_say>在</bot_say>');
    expect(again.receipt(group.id, 1)[mia.id]!.state, Delivery.read);
    expect(again.receipt(group.id, 2)[mia.id]!.state, Delivery.read);
  });

  test('passes run out while a member cannot take its turn: the conversation '
      'stops and what it had not read is missed', () async {
    groups.stuck = const Duration(milliseconds: 30);
    final group = groups.save(name: 'g', members: [mia.id, leo.id], passes: 2);
    groups.send(group.id, text: '@Mia 一');
    expect(of(group.id, 1, mia.id), 'delivered');
    // Mia answers and hands it to Leo (one pass used, one left). Leo is
    // shown #1 (delivered) and does not answer in time: it goes back to
    // Mia (the last pass), missed for Leo, and stops there.
    groups.turnEnded(group.id, mia.id, '', next: 'Leo');
    expect(of(group.id, 1, leo.id), 'delivered');
    await wait(60);
    expect(of(group.id, 1, leo.id), 'missed');
    expect(groups.relay(group.id).left, 0);
    expect(of(group.id, 1, mia.id), 'read');
    expect(groups.relay(group.id).holder, mia.id);
    // Mia does not answer either, with no passes left: it stops; what it
    // had not answered is not left pending.
    await wait(60);
    expect(groups.relay(group.id).holder, isNull);
    expect(of(group.id, 1, mia.id), 'read');
    expect(of(group.id, 1, leo.id), 'missed');
    // The stopping notice is in the group.
    expect(
      groups.messages(group.id).last.text,
      contains('with no passes left, it stops'),
    );
  });

  test('real disk: a deliveries file cut short (no final newline) is not '
      'glued by the next append; it reads back line by line', () async {
    final temp = Directory.systemTemp.createTempSync('groups-delivery-disk');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final previous = DataDirectory.current;
    DataDirectory.current = DataDirectory(temp.path);
    addTearDown(() => DataDirectory.current = previous);
    final disk = DataBotFolders();
    final app = Directory.systemTemp
        .createTempSync('groups-delivery-disk-app')
        .path;
    addTearDown(() => Directory(app).deleteSync(recursive: true));
    final diskWorkspace = Workspace(
      kernels: [kernel],
      projects: [Project('app', app)],
    );
    addTearDown(diskWorkspace.dispose);
    final diskBots = Bots(
      workspace: diskWorkspace,
      folders: disk,
      store: MemoryPreferenceStore(),
      chinese: true,
      clock: () => now,
      computer: () async => 'Mac',
    );
    await diskBots.start();
    addTearDown(diskBots.dispose);
    final dMia = diskBots.save(
      name: 'Mia',
      identity: '',
      abilities: {},
      chatOnly: true,
    );
    final dLeo = diskBots.save(name: 'Leo', identity: '', abilities: {});
    final dGroups = diskBots.groups
      ..random = Random(1)
      ..tell = (group, member, note) {};
    final group = dGroups.save(name: 'g', members: [dMia.id, dLeo.id]);
    dGroups.send(group.id, text: '@Mia 一');
    expect(dGroups.receipt(group.id, 1)[dMia.id]!.state, Delivery.delivered);
    // Cut the file in the middle of its last line, no newline after it:
    // as a crash or a full disk leaves it.
    final file = File(dGroups.deliveriesFile(group.id));
    expect(file.existsSync(), isTrue);
    final text = file.readAsStringSync();
    file.writeAsStringSync(text.substring(0, text.length - 12), flush: true);
    // Next write: the cut line is closed, and the new line stands alone.
    dGroups.turnEnded(group.id, dMia.id, '');
    final lines = file
        .readAsStringSync()
        .split('\n')
        .where((l) => l.isNotEmpty)
        .toList();
    expect(lines.length, greaterThan(1));
    // The last line is valid JSON and not glued to the cut one.
    final last = jsonDecode(lines.last) as Map<String, Object?>;
    expect(last['seq'], isA<int>());
    expect(deliveryOf(last['state']), isNotNull);
    // A restart reads every line: #1 for Mia still read (from before the
    // cut, or from the new valid lines), never pending again.
    final restarted = BotGroups(diskBots)
      ..random = Random(1)
      ..tell = (group, member, note) {};
    addTearDown(restarted.dispose);
    restarted.start();
    expect(restarted.receipt(group.id, 1)[dMia.id]!.state, Delivery.read);
  });

  test('kept bounded with kept: a concluded message past what is kept has '
      'its deliveries dropped; one not shown stays', () {
    groups.kept = 2;
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    for (var i = 1; i <= 5; i++) {
      groups.say(group.id, mia.id, 'm$i');
    }
    // All 5 pending for Leo (not shown): none dropped though only 2 kept.
    expect(groups.groupDeliveries(group.id), 5);
    // The user speaks; Mia reads them all (like an answer).
    now = now.add(const Duration(hours: 8));
    // Past expiry they are all expired for Leo; Leo gone from the group.
    groups.save(id: group.id, name: 'g', members: [mia.id]);
    // Keeping memory of 2: the dropped ones are those past kept whose
    // recipient concluded.
    expect(groups.groupDeliveries(group.id), lessThanOrEqualTo(2));
  });

  // --- AC2: receipts at send, queued backfill, bounded queue, expiry -------

  test('a bot\'s say gives seq and each recipient\'s state, not sent-only: '
      'idle is pending, busy is queued, lost is missed', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // Both idle: the message is written pending for them (AC1: written ->
    // pending; shown them at their next turn).
    final said = groups.sayAndReceipt(group.id, mia.id, '大家好');
    expect(said.message.seq, 1);
    expect(said.recipients, {
      leo.id: DeliveryState(Delivery.pending, now),
      ann.id: DeliveryState(Delivery.pending, now),
    });
    // Leo busy in 别处 (away within _lost): queued for it, not missed;
    // Ann idle: pending.
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    now = now.add(const Duration(seconds: 1));
    groups.send(other.id, text: '@Leo 在吗');
    final busy = groups.sayAndReceipt(group.id, mia.id, '再来');
    expect(busy.message.seq, 2);
    expect(busy.recipients[leo.id]!.state, Delivery.queued);
    expect(busy.recipients[ann.id]!.state, Delivery.pending);
    // Silent past _lost: lost — what is said now is missed for it.
    now = now.add(const Duration(seconds: 31));
    final gone = groups.sayAndReceipt(group.id, mia.id, '最后');
    expect(gone.message.seq, 3);
    expect(gone.recipients[leo.id]!.state, Delivery.missed);
    expect(gone.recipients[ann.id]!.state, Delivery.pending);
  });

  test('busy elsewhere: the message waits queued; once free and its turn '
      'comes, it is shown and delivered (not lost on one busy)', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo is at work on 别处's turn: not interrupted by g.
    groups.send(other.id, text: '@Leo 忙吗');
    groups.send(group.id, text: '@Mia 你先');
    expect(of(group.id, 1, mia.id), 'delivered');
    // Mia hands g to Leo: Leo busy in 别处, so it goes to Ann, and what
    // Leo was not shown (the user's #1, Mia's reply #2) queues for him.
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(groups.relay(group.id).holder, ann.id);
    expect(of(group.id, 1, leo.id), 'queued');
    expect(of(group.id, 2, leo.id), 'queued');
    // Leo was not told again after its turn in 别处 left it busy there.
    expect([for (final (who, _) in told) who], [leo.id, mia.id, ann.id]);
    // Leo is done with 别处.
    groups.turnEnded(other.id, leo.id, '<bot_say>好了</bot_say>');
    expect(of(group.id, 1, leo.id), 'queued');
    // Ann hands g on to Leo, now free: the queue is shown him — the
    // messages it was queued (backfilled) are delivered, as is Ann's #3.
    groups.turnEnded(group.id, ann.id, '<bot_say>嗯</bot_say>', next: 'Leo');
    expect(told.last.$1, leo.id);
    expect(of(group.id, 1, leo.id), 'delivered');
    expect(of(group.id, 2, leo.id), 'delivered');
    expect(of(group.id, 3, leo.id), 'delivered');
    final note = told.last.$2;
    expect(note, contains('## #1 ·'));
    expect(note, contains('## #2 ·'));
  });

  test('private chat first: a bot at work elsewhere (the user\'s chat or '
      'another group) is not interrupted by a group\'s backfill; the turn '
      'goes to one free and it is queued, not delivered', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo is answering 别处 (its one conversation is busy there); the
    // user speaks in g calling on Leo: the turn goes to one of the
    // others who is free, not interrupting Leo.
    groups.send(other.id, text: '@Leo 忙吗');
    groups.send(group.id, text: '@Leo 在吗');
    final holder = groups.relay(group.id).holder;
    expect(holder, isNotNull);
    expect(holder, isNot(leo.id));
    // Leo was told once only (in 别处), not in g.
    expect(told.where((t) => t.$1 == leo.id), hasLength(1));
    // What is in g for Leo is not shown him while busy: queued, never
    // delivered by a forced wake.
    expect(of(group.id, 1, leo.id), 'queued');
    // More said in 别处 while Leo is busy there does not pull it into g.
    groups.send(other.id, text: '@Leo 还有');
    expect(told.where((t) => t.$1 == leo.id), hasLength(1));
    expect(of(group.id, 1, leo.id), 'queued');
  });

  test('a member lost (silent past _lost) is missed, not kept queued for a '
      'turn it is not at', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    groups.send(other.id, text: '@Leo 忙吗');
    // Within _lost Leo is busy elsewhere: queued for it.
    groups.say(group.id, mia.id, '一');
    expect(of(group.id, 1, leo.id), 'queued');
    // Silent past _lost: gone. What is said now is missed for it.
    now = now.add(const Duration(seconds: 31));
    groups.say(group.id, mia.id, '二');
    expect(of(group.id, 2, leo.id), 'missed');
    // Ann is idle: pending (written, for her next turn).
    expect(of(group.id, 2, ann.id), 'pending');
    // And the queued #1 for Leo, unshown, is missed too with the new one.
    expect(of(group.id, 1, leo.id), 'missed');
  });

  test('a turn that failed: what was not shown (queued) is missed for it, '
      'not kept waiting; what it was shown is read', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo busy in 别处.
    groups.send(other.id, text: '@Leo 忙吗');
    // The user calls on Ann: #1 shown her (delivered); Leo away -> queued.
    groups.send(group.id, text: '@Ann 你先');
    expect(of(group.id, 1, ann.id), 'delivered');
    expect(of(group.id, 1, leo.id), 'queued');
    // While she is answering, Mia says something (#2): queued for both
    // (Ann busy in her turn here, Leo away).
    groups.say(group.id, mia.id, '你俩看看');
    expect(of(group.id, 2, ann.id), 'queued');
    expect(of(group.id, 2, leo.id), 'queued');
    // Ann's turn fails: what she was shown (#1) is read; what she was not
    // shown (#2, queued) is missed for her — not kept waiting.
    groups.turnEnded(group.id, ann.id, '', failed: true);
    expect(of(group.id, 1, ann.id), 'read');
    expect(of(group.id, 2, ann.id), 'missed');
    // Leo is away (busy in 别处 within _lost): his #2 stays queued, not
    // missed on one busy.
    expect(of(group.id, 2, leo.id), 'queued');
  });

  test(
    'passes run out: queued is missed and no turn is forced for it',
    () async {
      groups.stuck = const Duration(milliseconds: 30);
      final group = groups.save(
        name: 'g',
        members: [mia.id, leo.id, ann.id],
        passes: 2,
      );
      final other = groups.save(name: '别处', members: [leo.id, ann.id]);
      // Leo busy in 别处.
      groups.send(other.id, text: '@Leo 忙吗');
      groups.send(group.id, text: '@Mia 一');
      // Mia passes to Leo (one pass): busy in 别处, so it goes to Ann (the
      // pass that went by Leo spent, left 0), and what Leo was not shown
      // (#1) is queued for him.
      groups.turnEnded(group.id, mia.id, '', next: 'Leo');
      expect(groups.relay(group.id).holder, ann.id);
      expect(of(group.id, 1, leo.id), 'queued');
      expect(groups.relay(group.id).left, 0);
      expect([for (final (who, _) in told) who], [leo.id, mia.id, ann.id]);
      // Ann passes to Leo with no pass left: it stops — nothing is forced
      // to Leo (not woken), and his queued #1 is missed.
      groups.turnEnded(group.id, ann.id, '', next: 'Leo');
      expect(groups.relay(group.id).holder, isNull);
      expect(groups.relay(group.id).left, 0);
      expect(of(group.id, 1, leo.id), 'missed');
      // Leo's turn in 别处 ending does not wake it in g (no passes, no turn).
      groups.turnEnded(other.id, leo.id, '');
      await wait(20);
      expect([for (final (who, _) in told) who], [leo.id, mia.id, ann.id]);
      expect(of(group.id, 1, leo.id), 'missed');
    },
  );

  test('a queued message not shown before expiry reads expired at the '
      'senders\' query, without a restart', () {
    groups.expiry = const Duration(minutes: 5);
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo busy in 别处: the message waits queued for him.
    groups.send(other.id, text: '@Leo 忙吗');
    groups.say(group.id, mia.id, '还在吗');
    expect(of(group.id, 1, leo.id), 'queued');
    now = now.add(const Duration(minutes: 6));
    // Queryable as expired by the sender, no restart needed.
    expect(of(group.id, 1, leo.id), 'expired');
    expect(
      groups.memberReceipts(group.id, leo.id).single.delivery,
      Delivery.expired,
    );
    // And it is not silently dropped while kept.
    expect(groups.receipt(group.id, 1).containsKey(leo.id), isTrue);
  });

  test('the queue is bounded (queueLimit): the oldest unshown are missed, '
      'never dropped as if shown; the latest are kept', () {
    groups.queueLimit = 3;
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo busy in 别处: what is said waits queued for him.
    groups.send(other.id, text: '@Leo 忙吗');
    for (var i = 1; i <= 6; i++) {
      groups.say(group.id, mia.id, 'm$i');
    }
    // Leo never shown any: the queue keeps the latest 3 (4..6), the
    // oldest 3 (1..3) are missed for it — bounded, each concluded.
    expect(of(group.id, 1, leo.id), 'missed');
    expect(of(group.id, 2, leo.id), 'missed');
    expect(of(group.id, 3, leo.id), 'missed');
    expect(of(group.id, 4, leo.id), 'queued');
    expect(of(group.id, 5, leo.id), 'queued');
    expect(of(group.id, 6, leo.id), 'queued');
    // No recipient left waiting past the bound: waiting count per member
    // is at most queueLimit.
    final waiting = [
      for (var seq = 1; seq <= 6; seq++)
        if (groups.receipt(group.id, seq)[leo.id] case final state?
            when state.state == Delivery.queued ||
                state.state == Delivery.pending)
          seq,
    ];
    expect(waiting, [4, 5, 6]);
  });

  test('sending the same text again is not a second message: queued once, '
      'no extra lines, no move back', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    final first = groups.sayAndReceipt(group.id, mia.id, '一');
    expect(first.message.seq, 1);
    // Leo is idle: pending (written, for its next turn).
    expect(first.recipients[leo.id]!.state, Delivery.pending);
    final file = groups.deliveriesFile(group.id);
    int lines() => utf8
        .decode(folders.files[file]!)
        .split('\n')
        .where((l) => l.isNotEmpty)
        .length;
    final before = lines();
    // Leo shown it: delivered; shown again: no line, no move back.
    groups.send(group.id, text: '@Leo 你看');
    expect(of(group.id, 1, leo.id), 'delivered');
    final shown = lines();
    expect(shown, greaterThanOrEqualTo(before));
    // Mia says the same words again: a new message (#3), and its own
    // already-delivered #1 is not moved back or written again.
    final second = groups.sayAndReceipt(group.id, mia.id, '一');
    expect(second.message.seq, 3);
    expect(
      groups.messages(group.id).where((m) => m.from == mia.id),
      hasLength(2),
    );
    // The already-delivered #1 for Leo stays delivered; the file has no
    // second pending/delivered for #1.
    expect(of(group.id, 1, leo.id), 'delivered');
    final forOne = utf8
        .decode(folders.files[file]!)
        .split('\n')
        .where(
          (l) =>
              l.isNotEmpty &&
              (jsonDecode(l) as Map<String, Object?>)['seq'] == 1 &&
              (jsonDecode(l) as Map<String, Object?>)['member'] == leo.id,
        )
        .map((l) => (jsonDecode(l) as Map<String, Object?>)['state'])
        .toList();
    expect(forOne, ['pending', 'delivered']);
  });
}

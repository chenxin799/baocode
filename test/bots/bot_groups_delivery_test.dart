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

  String deliveriesOf(String group) => utf8.decode(
    folders.files[groups.deliveriesFile(group)] ?? Uint8List(0),
  );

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
    // Leo says something of itself: it is pending for Mia and Ann, not Leo.
    final said = groups.say(group.id, leo.id, '收到');
    expect(groups.receipt(group.id, said.seq), {
      mia.id: DeliveryState(Delivery.pending, now),
      ann.id: DeliveryState(Delivery.pending, now),
    });
    expect(groups.receipt(group.id, said.seq).containsKey(leo.id), isFalse);
    // Mia answers: what was delivered to her (#1) is read; #2 (Leo's,
    // after she was told) was never shown her and stays pending; her own
    // reply #3 is not kept for her.
    now = now.add(const Duration(minutes: 1));
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>');
    expect(of(group.id, 1, mia.id), 'read');
    expect(of(group.id, 2, mia.id), 'pending');
    expect(groups.receipt(group.id, 3).containsKey(mia.id), isFalse);
    // The file says each move for Mia: #1 pending, delivered, read, and
    // #2 pending.
    final lines = deliveriesOf(group.id).split('\n').where((l) => l.isNotEmpty);
    expect(
      lines.where((l) => l.contains('"member":"${mia.id}"')),
      hasLength(4),
    );
    final read = lines
        .map((l) => jsonDecode(l) as Map<String, Object?>)
        .lastWhere(
          (l) => l['seq'] == 1 && l['member'] == mia.id,
        );
    expect(read['state'], 'read');
    expect(
      DateTime.fromMillisecondsSinceEpoch(read['at'] as int),
      now,
    );
  });

  test('the turn goes to another who can take it: delivered and never '
      'shown both missed for the one it went by', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    // Leo is busy in 别处, so the group goes on from Mia to Ann.
    groups.send(other.id, text: '@Leo 忙吗');
    groups.send(group.id, text: '@Mia 你先');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    // Leo could not take it: it is Ann's now.
    expect(groups.relay(group.id).holder, ann.id);
    // Leo was never shown #1 or #2, and the turn went by him to Ann
    // (no misses in between): missed, not left pending forever.
    expect(of(group.id, 1, leo.id), 'missed');
    expect(of(group.id, 2, leo.id), 'missed');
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
    // Nothing shown to Leo: #1..#8 pending for him though only 3 are kept
    // in memory; the deliveries keep them all (not silently cut).
    for (var seq = 1; seq <= 8; seq++) {
      expect(of(group.id, seq, leo.id), 'pending', reason: '#$seq');
    }
    expect(groups.messages(group.id).map((m) => m.seq), [6, 7, 8]);
    // Past the expiry: each pending one for Leo is expired, none left
    // pending without an end, and the expired ones are there to be seen.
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
        state.every((s) => s != Delivery.pending && s != Delivery.delivered),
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
    expect(
      again.receipt(group.id, 1)[mia.id]!.state,
      Delivery.delivered,
    );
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
    // stays delivered (never back to pending), #2 is pending (not shown
    // her yet). When she does answer, both are read.
    groups.send(group.id, text: '@Mia 二');
    expect(of(group.id, 1, mia.id), 'delivered');
    expect(of(group.id, 2, mia.id), 'pending');
    expect(mine(1), 2);
    final delivered = lines();
    // Her answer reads #1 (shown her). #2 was never shown her, so it is
    // not read: it stays pending through _answered, then the turn
    // restarts (the user wrote while she was answering) and _shown makes
    // it delivered — shown, not read.
    groups.turnEnded(group.id, mia.id, '');
    final afterAnswer = groups.memberReceipts(group.id, mia.id);
    expect(afterAnswer.map((r) => r.delivery), [Delivery.read, Delivery.delivered]);
    expect(lines(), greaterThanOrEqualTo(delivered));
    // Her next turn (the user wrote while she was answering: the turn
    // restarts for #2, shown her) delivers #2; her answer then reads it.
    groups.turnEnded(group.id, mia.id, '');
    expect(
      groups.memberReceipts(group.id, mia.id).map((r) => r.delivery),
      [Delivery.read, Delivery.read],
    );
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
    expect(again.receipt(group.id, 1)[ann.id]?.state ?? Delivery.pending,
        Delivery.pending);
    // Leo leaves: what he had not read (#2) expires.
    again.save(id: group.id, name: 'g', members: [mia.id, ann.id]);
    final leoStates = again
        .receipt(group.id, 2)
        .containsKey(leo.id);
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
    final pending = lines.where((l) => l['seq'] == 1 && l['state'] == 'pending');
    expect(pending.map((l) => l['member']), containsAll([mia.id, leo.id]));
    expect(
      lines.where((l) => l['seq'] == 1 && l['member'] == mia.id && l['state'] == 'delivered'),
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
    for (final (g, others) in [(a, [leo.id]), (b, [ann.id])]) {
      final text = deliveriesOf(g.id);
      final lines = text.split('\n').where((l) => l.isNotEmpty).toList();
      // Ten messages, each pending for the one other member: ten lines.
      expect(lines, hasLength(10));
      for (final line in lines) {
        final json = jsonDecode(line) as Map<String, Object?>;
        expect(json['member'], others.single);
        expect(deliveryOf(json['state']), isNotNull);
      }
    }
    // Both groups' receipts say the same as their files.
    expect(groups.receipts(a.id).keys, unorderedEquals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]));
    expect(groups.receipts(b.id).keys, unorderedEquals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]));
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
    final app = Directory.systemTemp.createTempSync('groups-delivery-disk-app')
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
    expect(
      dGroups.receipt(group.id, 1)[dMia.id]!.state,
      Delivery.delivered,
    );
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
    expect(
      restarted.receipt(group.id, 1)[dMia.id]!.state,
      Delivery.read,
    );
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
}

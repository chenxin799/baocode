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
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stash #21 AC3: a handover that does not go to whom it was meant for
/// (bot_next to one that cannot take it) is told to the one that passed it,
/// on its next turn in the group, and the message's delivery to the one it
/// named is theirs to look up (AC1's receipts).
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
    final app = Directory.systemTemp.createTempSync('groups-handover-app').path;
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

  String lastNote() => told.last.$2;
  String of(String group, int seq, String member) =>
      groups.receipt(group, seq)[member]!.state.name;

  /// Whether the note with [text] mentions [who] among those told it.
  int notesTo(String who, String text) =>
      told.where((t) => t.$1 == who && t.$2.contains(text)).length;

  /// Leo is at work in 别处, called on there by the user: it cannot take
  /// another group's conversation.
  void leoBusy(Object other) {
    groups.send(other as String, text: '@Leo 忙吗');
  }

  /// Mia's turn in [group] ends; the holder (whoever it is now) also ends
  /// its turn, so the user can speak again and start a new relay.
  void finish(String group) {
    for (final member in [mia, leo, ann]) {
      if (groups.relay(group).holder == member.id) {
        groups.turnEnded(group, member.id, '');
      }
    }
  }

  test('busy: passed to Leo busy elsewhere, goes to Ann; Mia (who passed '
      'it) is told on her next turn, and Leo is queued (away within _lost), '
      'Ann delivered', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    leoBusy(other.id);
    groups.send(group.id, text: '@Mia 你先');
    expect(of(group.id, 1, mia.id), 'delivered');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    // Leo could not take it: Ann has it.
    expect(groups.relay(group.id).holder, ann.id);
    expect(lastNote(), contains('Mia passed it to Leo, but Leo is busy in "别处"'));
    // Mia is not told in the same beat (she is not woken with it): the
    // note of the handover waits on her next turn here.
    expect(notesTo(mia.id, 'did not take it'), 0);
    // Leo did not take it. AC2 semantics ruling (需求2/4: busy away within
    // _lost -> queued, shown when free and its turn comes; only gone past
    // _lost / stuck / failed / passes out -> missed): Leo was at work in
    // 别处 within _lost, so it is queued for him (not missed as AC3 on
    // AC1 assumed), and Ann has them delivered. Under AC1 alone this was
    // 'missed'; the AC2 ruling is the later contract (see AC2 verdict §2/§3).
    expect(of(group.id, 1, leo.id), 'queued');
    expect(of(group.id, 1, ann.id), 'delivered');
    // The holder ends its turn; the user speaks again, calling on Mia: her
    // next turn tells her Leo did not take it and it went to Ann.
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Mia 后来呢');
    final toMia = lastNote();
    expect(toMia, contains('You handed the conversation to Leo'));
    expect(toMia, contains('did not take it'));
    expect(toMia, contains('busy in "别处"'));
    expect(toMia, contains('it went to Ann instead'));
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 1);
    // Next turn of hers: not told again (said once).
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Mia 还有');
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 1);
  });

  test('offline (at work elsewhere past _lost): the lost one is free again '
      '(_busy, AC2): the pass reaches Leo and delivers; the message written '
      'while it was lost was missed first', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    // Leo's turn in 别处 never answered: silent past _lost (30s).
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    leoBusy(other.id);
    // Past _lost: AC2's _written counts a member told of a turn and silent
    // past _lost as lost: the user's message written now is missed for
    // Leo (and pending for idle Ann).
    now = now.add(const Duration(seconds: 31));
    groups.send(group.id, text: '@Mia 你先');
    expect(of(group.id, 1, leo.id), 'missed');
    // AC2's _busy gives a stale answering as free again (verdict §2 Low:
    // "lost is not an immediate state"): Mia's pass reaches Leo, who is
    // woken and shown it (missed -> delivered), not handed on nor told
    // about. No "did not take it" line for Mia.
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(groups.relay(group.id).holder, leo.id);
    expect(of(group.id, 1, leo.id), 'delivered');
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 0);
  });

  test('no one can take it: with no passes left it stops, and the one '
      'who passed it is told it stopped (no one took it)', () {
    // passes 2: the user's, then one pass (left 2); Leo takes it and
    // spends the last pass on Ann, who is busy elsewhere: no passes left,
    // it stops.
    final group = groups.save(
      name: 'g',
      members: [mia.id, leo.id, ann.id],
      passes: 2,
    );
    final other = groups.save(name: '别处', members: [ann.id, leo.id]);
    // Ann is busy in 别处 (called on there).
    groups.send(other.id, text: '@Ann 忙吗');
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).left, 2);
    // Mia spends one pass: Leo takes it.
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(groups.relay(group.id).holder, leo.id);
    expect(groups.relay(group.id).left, 1);
    // Leo spends the last pass on Ann, busy elsewhere: no passes left,
    // it stops.
    groups.turnEnded(group.id, leo.id, '<bot_say>嗯</bot_say>', next: 'Ann');
    expect(groups.relay(group.id).holder, isNull);
    expect(
      groups.messages(group.id).last.text,
      contains('with no passes left'),
    );
    // Ann was meant for it: missed for her.
    expect(of(group.id, 1, ann.id), 'missed');
    // Leo is told, on his next turn here, that Ann did not take it and it
    // stopped (no one took it).
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Leo 然后呢');
    expect(lastNote(), contains('You handed the conversation to Ann'));
    expect(lastNote(), contains('with no passes left, it stopped'));
    expect(lastNote(), contains('no one took it'));
    expect(notesTo(leo.id, 'with no passes left, it stopped'), 1);
  });

  test('no one can take it while passes remain: it comes back to Mia who '
      'passed it (not Leo, busy, nor Ann), told the target did not take it',
      () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    final third = groups.save(name: '别处2', members: [ann.id, mia.id]);
    // Leo is at work in 别处 and Ann in 别处2 (each called on by the user
    // there): neither can take another group's conversation.
    groups.send(other.id, text: '@Leo 一');
    groups.send(third.id, text: '@Ann 二');
    groups.send(group.id, text: '@Mia 你先');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    // Nobody else free: it comes back to Mia who passed it (not to Leo, who
    // is busy), and Leo's unshown waits in his queue.
    expect(groups.relay(group.id).holder, mia.id);
    // Mia is told at once why it is hers, and (the handed-out line) that
    // Leo did not take it and it came back to her.
    expect(
      lastNote(),
      contains('Mia passed it to Leo, but Leo is busy in "别处"; so it is yours'),
    );
    expect(
      lastNote(),
      contains('You handed the conversation to Leo, but they did not take it'),
    );
    expect(lastNote(), contains('it came back to you'));
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 1);
    // Leo was meant for it, did not take it: busy within _lost away in 别处
    // -> queued for him (AC2 ruling: busy/away -> queued, shown when free
    // and its turn comes; only gone past _lost or stuck/failed/passes out
    // -> missed). Under AC1 alone it was 'missed'; AC2 is the later contract.
    expect(of(group.id, 1, leo.id), 'queued');
  });

  test('told once per turn: a failed handover is told once, and her next '
      'turn does not repeat it', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    leoBusy(other.id);
    groups.send(group.id, text: '@Mia 一');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(notesTo(mia.id, 'You handed the conversation'), 0);
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Mia 二');
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 1);
    // Another turn of Mia's: nothing repeated.
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Mia 三');
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 1);
  });

  test('the original sender looks the message up: Leo (the target) is '
      'queued (away within _lost), Ann (who took it) delivered — in AC1\'s '
      'receipts', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    leoBusy(other.id);
    groups.send(group.id, text: '@Mia 你先');
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    // AC1's per-recipient states for the user's message #1: queued for
    // Leo (the target: busy in 别处 within _lost, AC2 ruling), delivered to
    // Ann (it went to another who has it).
    final states = groups.receipt(group.id, 1);
    expect(states[leo.id]!.state, Delivery.queued);
    expect(states[ann.id]!.state, Delivery.delivered);
    // Mia's own message #2 (her reply) has no delivery for Mia herself.
    expect(groups.receipt(group.id, 2).containsKey(mia.id), isFalse);
  });

  test('offline (gone from the group before it took it): the pass goes to '
      'another who is free, and the one who passed it is told', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    // Mia passes it to Leo; Leo is gone (deleted) before it takes it.
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(groups.relay(group.id).holder, leo.id);
    bots.delete(leo.id);
    // The group's conversation goes to Ann, who is free.
    expect(groups.relay(group.id).holder, ann.id);
    // Ann is told why it is hers, that Leo was gone.
    expect(
      lastNote(),
      contains('Mia passed it to Leo, but Leo is no longer in the group'),
    );
    // Mia is told on her next turn: Leo did not take it and it went to Ann.
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Mia 后来呢');
    expect(
      lastNote(),
      contains('You handed the conversation to Leo, but they did not take it'),
    );
    expect(lastNote(), contains('it went to Ann instead'));
    expect(lastNote(), contains('no longer in the group'));
  });

  test('removed from the group by save(members:): the holder loses it, '
      'goes to another who is free, and the one who passed it is told — as '
      'when a bot is deleted', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    groups.send(group.id, text: '@Mia 你先');
    // Mia passes it to Leo; Leo holds it (not yet answered).
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(groups.relay(group.id).holder, leo.id);
    // The user (or the assistant, by the user's word) takes Leo out.
    groups.save(id: group.id, name: 'g', members: [mia.id, ann.id]);
    // The group's conversation goes to Ann, who is free; Leo's delivery is
    // expired (gone), not missed or queued.
    expect(groups.relay(group.id).holder, ann.id);
    expect(of(group.id, 1, leo.id), 'expired');
    expect(of(group.id, 1, ann.id), 'delivered');
    expect(
      lastNote(),
      contains('Mia passed it to Leo, but Leo is no longer in the group'),
    );
    // Mia is told on her next turn: Leo did not take it and it went to Ann.
    finish(group.id);
    now = now.add(const Duration(minutes: 1));
    groups.send(group.id, text: '@Mia 后来呢');
    expect(
      lastNote(),
      contains('You handed the conversation to Leo, but they did not take it'),
    );
    expect(lastNote(), contains('it went to Ann instead'));
    expect(lastNote(), contains('no longer in the group'));
  });

  test('kept waiting (no one free): told the target could not take it when '
      'woken later; a plain pass after clears it', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id, ann.id]);
    final other = groups.save(name: '别处', members: [leo.id, mia.id]);
    final third = groups.save(name: '别处2', members: [ann.id, mia.id]);
    final fourth = groups.save(name: '别处3', members: [mia.id, leo.id]);
    // Each at work elsewhere: Leo in 别处, Ann in 别处2, Mia in 别处3.
    groups.send(other.id, text: '@Leo 一');
    groups.send(third.id, text: '@Ann 二');
    groups.send(fourth.id, text: '@Mia 三');
    // The user calls on Mia here, who is busy in 别处3: nobody free, so Mia
    // keeps it (the keep-it branch, waitingFor set).
    groups.send(group.id, text: '@Mia 你先');
    expect(groups.relay(group.id).holder, mia.id);
    // Mia answers and hands it to Leo (busy in 别处): nobody else free (Ann
    // in 别处2, Mia in 别处3), so Leo keeps it, waiting.
    groups.turnEnded(group.id, mia.id, '<bot_say>好</bot_say>', next: 'Leo');
    expect(groups.relay(group.id).holder, leo.id);
    expect(notesTo(mia.id, 'You handed the conversation to Leo'), 0);
    // Ann finishes in 别处2 (free); then Leo finishes in 别处: _caughtUp
    // wakes Leo here, and his "handed to you" says it was kept because he
    // could not take it then, and why.
    groups.turnEnded(third.id, ann.id, '<bot_say>好</bot_say>');
    groups.turnEnded(other.id, leo.id, '<bot_say>好</bot_say>');
    expect(groups.relay(group.id).holder, leo.id);
    expect(
      lastNote(),
      contains(
        'Mia handed the conversation to you (it could not take it: it is '
        'busy in "别处")',
      ),
    );
    // Leo answers and hands it on to Ann (free, a plain pass): Ann's line
    // for it has no stale "could not take it".
    groups.turnEnded(group.id, leo.id, '<bot_say>嗯</bot_say>', next: 'Ann');
    expect(groups.relay(group.id).holder, ann.id);
    expect(lastNote(), contains('Leo handed the conversation to you'));
    expect(lastNote(), isNot(contains('it could not take it')));
  });

  test('a name not in the group: back to Mia, told who is — unchanged', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 嗯');
    groups.turnEnded(group.id, mia.id, '', next: 'Nobody');
    expect(told.last.$1, mia.id);
    expect(lastNote(), contains('there is no Nobody in this group'));
  });

  test('no handover: a plain turn has no handed-out line', () {
    final group = groups.save(name: 'g', members: [mia.id, leo.id]);
    groups.send(group.id, text: '@Mia 在吗');
    expect(lastNote(), isNot(contains('handed the conversation to')));
    expect(lastNote(), isNot(contains('did not take it')));
    groups.turnEnded(group.id, mia.id, '<bot_say>在</bot_say>', next: 'Leo');
    // Plain pass to a free Leo: no handed-out line for him.
    expect(lastNote(), isNot(contains('did not take it')));
    expect(lastNote(), contains('Mia handed the conversation to you'));
    // The user's later message: delivered or read as before.
    expect(of(group.id, 1, leo.id), 'delivered');
  });
}

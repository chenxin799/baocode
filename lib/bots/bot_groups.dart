import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:bao_link/bao_link.dart'
    show
        LinkGroupMessage,
        linkGroupApp,
        linkGroupLeastPasses,
        linkGroupMostAskedBudget,
        linkGroupMostAskedSeconds,
        linkGroupPasses,
        linkGroupUser;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../link/chat_codec.dart';
import '../platform/event_log.dart' show appEvent;
import '../workspace/workspace.dart';
import 'bot.dart';
import 'bot_deliveries.dart';
import 'bot_delivery.dart';
import 'bot_folders_io.dart' show DataBotFolders;
import 'bot_group_prompt.dart';
import 'bot_life.dart';
import 'bot_prompt.dart' show botEventMessage;
import 'bots.dart';

/// The user's group chats with their bots: each its messages, kept on the
/// computer as they are said (`groups/<id>/messages.jsonl`), and as the
/// bots read them (`chat.md`). A bot has one conversation, its chat with
/// the user's: it is told there of what is new in a group, with the new
/// messages, and reads the chat as it needs; what it says after, till the
/// user writes to it, is the group's ([ChatCodec.botPlaces]). What it
/// hears and says in each, its timeline keeps ([BotLife]); and the world
/// they share is the bots' WORLD.md.
///
/// Who speaks when, as a relay: one at a time holds the group's
/// conversation, and passes it on as it sees fit.
/// - The user speaks: it goes to whom they called on (@), else to the bot
///   that spoke there last, else to one picked at random.
/// - A bot says something in a group, calling on (@) another member, and
///   the group has no holder: it goes to that member (one who is busy
///   cannot take it: [_instead]). While one speaks, it waits ([_wanted])
///   till the turn ends; within [askedGap] of the last bot @ here, it
///   waits till it is past.
/// - The one who has it is told the latest messages ([recent], each cut at
///   [longest]) and says what it will, if anything; then passes it on
///   (`<bot_next>`), or keeps it, and it stops. It goes [passes] times at
///   most after the user spoke.
/// - One it goes to that cannot take it (at work elsewhere, its turn
///   failed, or not done in [stuck]) has it go to another who is free,
///   told why. The user speaking while one is at work on it here: once it
///   is done, it goes as when they spoke.
class BotGroups extends ChangeNotifier {
  BotGroups(this.bots, {Random? random}) : random = random ?? Random();

  final Bots bots;

  /// What picks who starts, with no one to start; other under test.
  Random random;

  /// How many times the conversation may be passed after the user spoke.
  static const passes = linkGroupPasses;

  /// What a group of no bound may be passed on: more than any will.
  static const unbounded = 1 << 30;

  /// How many of the latest messages the one who has it is told; how long
  /// each may be, past it cut.
  static const recent = 20;
  static const longest = 500;

  /// How many of each group's latest messages stay in memory: more than
  /// the [recent] the holder is told and the fifty a page of its chat is
  /// read by, so what is normally read of it is at hand. Its earlier
  /// messages stay only in its file, read from there when one is needed
  /// (quoted, its chat rewritten).
  int kept = 100;

  /// How long one may take over its turn before it goes to another.
  Duration stuck = const Duration(minutes: 3);

  /// How long a message a member has not been shown, nor received, waits
  /// in its deliveries before it is [Delivery.expired]: none, it never is.
  Duration expiry = const Duration(days: 7);

  /// How many messages of [group]'s at most wait in each member's queue
  /// ([Delivery.pending] or [Delivery.queued]) for it to be shown: past
  /// it, the oldest are [Delivery.missed] for that member (never dropped
  /// as if shown). None or less, no bound.
  int? queueLimit = 100;

  /// How long after a bot @ here gave the group's conversation to whom
  /// it called on, another bot @ here does not do so at once: it waits
  /// ([_wanted]) till this is past. The default for a group that sets
  /// none of its own ([BotGroup.askedGap]).
  Duration askedGap = const Duration(seconds: 20);

  /// How many times within [askedWindow] bot @s in a group may start a
  /// relay there ([_askedTaken]); past it they do nothing until the
  /// window has moved on. The user's own messages never count against it.
  /// The default for a group that sets none of its own
  /// ([BotGroup.askedBudget]).
  int askedBudget = 6;
  Duration askedWindow = const Duration(minutes: 10);

  /// Each group's last bot @ that gave its conversation to whom it called
  /// on, while that may still keep another from doing so.
  final Map<String, DateTime> _askedAt = {};

  /// Each group's times a bot @ there started a relay in [askedWindow].
  final Map<String, List<DateTime>> _askedStarts = {};

  /// How many of each group's latest budget events are kept for
  /// [askedDiagnostics]: the oldest dropped past it. Bounded, so a group
  /// long-lived does not grow this without end.
  static const askedEventKeep = 64;

  /// Each group's latest budget events, oldest first, at most
  /// [askedEventKeep] of them: what [askedDiagnostics] gives. Every one
  /// is also written to the app's event log ([appEvent]: `logs/events.log`,
  /// rolled by [EventLog] at 1 MB), one line each, so what the budget did
  /// can be read on the machine it ran on.
  final Map<String, List<_AskedEvent>> _askedEvents = {};

  /// Records one budget event for [group], keeping at most
  /// [askedEventKeep] in memory. Each event is put in the app's event
  /// log too ([appEvent]); under test there is no event log and nothing
  /// is written.
  void _askedEvent(String group, _AskedEvent event) {
    final events = _askedEvents[group] ??= [];
    events.add(event);
    if (events.length > askedEventKeep) {
      events.removeRange(0, events.length - askedEventKeep);
    }
    appEvent('bots', 'budget $group | ${event.line(botTimeOf)}');
  }

  /// Writes [group]'s budget as it stands now to the app's event log: a
  /// look at can be asked for while the app runs (an operator's call),
  /// where [askedDiagnostics] gives the same text.
  void askedLog(String group) => appEvent(
    'bots',
    'budget $group | ${askedDiagnostics(group).replaceAll('\n', ' | ')}',
  );

  /// A read-only look at [group]'s bot @ budget: the starts [askedWindow]
  /// holds now and when each, the values in force ([askedBudget],
  /// [askedWindow], [askedGap]), and the latest [count] (at most
  /// [askedEventKeep]) recorded events, oldest first. No text of the
  /// user's; nothing changed by it.
  String askedDiagnostics(String group, {int count = 16}) {
    final found = byId(group);
    final name = found?.name ?? group;
    final starts = _askedStarts[group] ?? const <DateTime>[];
    final events = _askedEvents[group] ?? const <_AskedEvent>[];
    final take = count < 1
        ? 1
        : (count > askedEventKeep ? askedEventKeep : count);
    final latest = events.length <= take
        ? events
        : events.sublist(events.length - take);
    final counts = _askedCount(group);
    final window = _askedWindowOf(group);
    final liveStarts = [
      for (final at in starts)
        if (window > Duration.zero && bots.now.difference(at) < window) at,
    ];
    return [
      'bot @ budget of "$name" at ${botTimeOf(bots.now)}: '
          '$counts/${_askedBudgetOf(group)} starts in '
          '${window.inSeconds}s '
          '(askedGap ${_askedGapOf(group).inSeconds}s)',
      'starts: '
          '${liveStarts.isEmpty ? 'none' : liveStarts.map(botTimeOf).join(', ')}',
      'events (${latest.length} of ${events.length}, oldest first):',
      for (final event in latest) event.line(botTimeOf),
    ].join('\n');
  }

  /// [group]'s bot @ budget as it stands (0, no bound): its own if set
  /// ([BotGroup.askedBudget]), else [BotGroups.askedBudget].
  int _askedBudgetOf(String group) => byId(group)?.askedBudget ?? askedBudget;

  /// [group]'s bot @ budget, for showing it.
  int askedBudgetOf(String group) => _askedBudgetOf(group);

  /// [group]'s bot @ window as it stands: its own if set
  /// ([BotGroup.askedWindow], in seconds), else [BotGroups.askedWindow]
  /// (a Duration, so a test may set it under a second).
  Duration _askedWindowOf(String group) {
    final own = byId(group)?.askedWindow;
    return own == null ? askedWindow : Duration(seconds: own);
  }

  /// [group]'s bot @ window, in seconds, for showing it.
  int askedWindowOf(String group) => _askedWindowOf(group).inSeconds;

  /// [group]'s bot @ cooldown as it stands: its own if set
  /// ([BotGroup.askedGap], in seconds), else [BotGroups.askedGap] (a
  /// Duration, so a test may set it under a second).
  Duration _askedGapOf(String group) {
    final own = byId(group)?.askedGap;
    return own == null ? askedGap : Duration(seconds: own);
  }

  /// [group]'s bot @ cooldown, in seconds, for showing it.
  int askedGapOf(String group) => _askedGapOf(group).inSeconds;

  /// Whether [event] was recorded for [group]: under test.
  @visibleForTesting
  int askedEventCount(String group) => _askedEvents[group]?.length ?? 0;

  /// How many starts [group] has in [askedWindow] now: under test.
  @visibleForTesting
  int askedStartsCount(String group) => _askedCount(group);

  /// How long till [group]'s bot @ budget has room again: under test.
  @visibleForTesting
  Duration askedFreesFor(String group) => _askedFrees(group);

  Workspace get _workspace => bots.workspace;

  /// The folder of the groups', in the bots'.
  static const folder = 'groups';

  List<BotGroup> _groups = [];
  List<BotGroup> get groups => List.unmodifiable(_groups);

  final Map<String, List<LinkGroupMessage>> _messages = {};

  /// The latest number of each group's messages, kept though its earlier
  /// ones are not in memory: the next message's number comes from it.
  final Map<String, int> _lastSeq = {};

  /// Each group's messages not mine since the user last read it, counted
  /// as they come: past what memory holds, they are still counted.
  final Map<String, int> _unreadCount = {};

  /// Where each group's messages are in its chat, for those in memory:
  /// taken again when its chat is rewritten whole.
  final Map<String, _ChatIndex> _chatIndex = {};

  final Map<String, _Room> _rooms = {};

  /// The last of each group's messages the user has seen, by its id.
  final Map<String, int> _seen = {};

  /// The members' conversations followed.
  final Map<ChatSession, VoidCallback> _followed = {};

  /// Each group's deliveries, read from its [deliveriesFile] when it is
  /// started or first asked, kept in it as they move ([Deliveries]).
  final Map<String, Deliveries> _deliveries = {};

  /// How many of [group]'s messages have a delivery kept (any member's).
  @visibleForTesting
  int groupDeliveries(String group) => _deliveries[group]?.length ?? 0;

  /// How many conversations are followed now: under test, for the
  /// closed ones [_follow] drops.
  @visibleForTesting
  int get followedCount => _followed.length;

  /// The (member, group) each bot was told of last, while it has not
  /// answered it, and since when: keyed by both, so one bot in two groups
  /// keeps the two turns apart, neither covering the other.
  final Map<(String, String), DateTime> _answering = {};

  /// How long a bot told of a group, but not at work on it, is waited for
  /// before it is told of another: its turn never came (not sent).
  static const _lost = Duration(seconds: 30);

  /// WORLD.md as last written.
  String? _world;

  /// What the user says to everyone in a group: each of them called on.
  static final rollCall = RegExp(
    r'每个人|每一个人|所有人|你们每|everyone|every one of you|all of you',
    caseSensitive: false,
  );

  bool _started = false;
  bool _disposed = false;

  String? get _root => switch (bots.folders.root) {
    final root? => p.join(root, folder),
    null => null,
  };

  String _folderOf(String group) => p.join(_root!, group);

  /// Where [group]'s chat is, as its bots read it.
  String chatFile(String group) => p.join(_folderOf(group), 'chat.md');

  /// Where [group]'s deliveries are kept, a line each: {"seq": its
  /// message's number, "member": whose it is, "state": its [Delivery.name],
  /// "at": when it moved, in ms}, for each delivery written or moved.
  String deliveriesFile(String group) =>
      p.join(_folderOf(group), 'deliveries.jsonl');

  /// Where [bot] had a conversation of [group]'s, before its groups came
  /// to its one conversation: gone as the app starts.
  static String memberFolder(Bot bot, String group) =>
      p.join(bot.folder, folder, group);

  /// The group whose conversation, a bot's of before, is in [cwd].
  static String? groupAt(String cwd) =>
      p.basename(p.dirname(cwd)) == folder ? p.basename(cwd) : null;

  void start() {
    final root = _root;
    if (root == null || _started) return;
    _started = true;
    _groups = [
      for (final json in _readJson(p.join(root, 'groups.json')))
        if (json case final Map<String, Object?> map) BotGroup.fromJson(map),
    ];
    for (final group in _groups) {
      final all = _diskMessages(group.id);
      // Whole while its chat's index is taken, then down to the latest
      // [kept]: the rest are only in its file.
      _messages[group.id] = all;
      final lastSeq = all.lastOrNull?.seq ?? 0;
      _lastSeq[group.id] = lastSeq;
      if (_indexOf(group, all) case final index?) {
        _chatIndex[group.id] = index;
      }
      _trim(group.id);
      // What came before this run, theirs to read: not told again. Its
      // deliveries as they are, not the numbers it was told: those kept
      // are read from the file, and its messages not yet expired looked
      // at once it is started.
      _seen[group.id] = lastSeq;
      _unreadCount[group.id] = 0;
      _restoreDeliveries(group, all);
    }
    // The conversations each bot had of its groups, before: its one now.
    for (final group in _groups) {
      for (final member in group.members) {
        if (bots.byId(member) case final bot?) _dropOld(bot, group.id);
      }
    }
    bots.addListener(_botsChanged);
    _writeWorld();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_started) bots.removeListener(_botsChanged);
    for (final MapEntry(key: session, value: listener) in _followed.entries) {
      session.removeListener(listener);
    }
    _followed.clear();
    for (final room in _rooms.values) {
      room.stuck?.cancel();
      room.waiting?.cancel();
      room.asked?.cancel();
    }
    super.dispose();
  }

  // --- Its files --------------------------------------------------------

  String _readText(String path) => switch (bots.folders.readFile(path)) {
    final bytes? => utf8.decode(bytes, allowMalformed: true),
    null => '',
  };

  List<Object?> _readJson(String path) {
    final text = _readText(path);
    if (text.trim().isEmpty) return const [];
    try {
      return jsonDecode(text) as List<Object?>;
    } on FormatException {
      return const [];
    }
  }

  void _write(String path, String text) =>
      bots.folders.writeFile(path, Uint8List.fromList(utf8.encode(text)));

  void _saveGroups() => _write(
    p.join(_root!, 'groups.json'),
    '${const JsonEncoder.withIndent('  ').convert([for (final group in _groups) group.toJson()])}\n',
  );

  /// [group]'s messages on disk, all of them: read when one is needed
  /// that memory no longer holds, and when its chat is rewritten whole.
  List<LinkGroupMessage> _diskMessages(String group) => [
    for (final line in _readText(
      p.join(_folderOf(group), 'messages.jsonl'),
    ).split('\n'))
      if (line.trim().isNotEmpty)
        LinkGroupMessage.fromJson(jsonDecode(line) as Map<String, Object?>),
  ];

  /// [bytes] added at [path]'s end, its folder made if needed: appended
  /// where the folders can append, else written after what is there.
  ///
  /// A file not ending in a newline (a last line cut short, by a crash or
  /// a full disk) is not added to as it is: what is there gets its
  /// newline first, so the next line is a line of its own, not glued to
  /// the cut one — whether the file is read whole and written back, or
  /// appended to in place ([DataBotFolders.appendLine]).
  void _append(String path, Uint8List bytes) {
    final folders = bots.folders;
    if (folders is DataBotFolders) {
      folders.appendLine(path, bytes);
    } else {
      final there = folders.readFile(path);
      if (there == null || there.isEmpty) {
        folders.writeFile(path, bytes);
      } else if (there.last == _newline) {
        folders.writeFile(path, Uint8List.fromList([...there, ...bytes]));
      } else {
        folders.writeFile(
          path,
          Uint8List.fromList([...there, _newline, ...bytes]),
        );
      }
    }
  }

  static const _newline = 0x0a;

  /// [message] kept: appended to [group]'s file, and after what is in
  /// its chat; the chat rewritten whole if it is not as its messages
  /// have it.
  void _appendMessage(BotGroup group, LinkGroupMessage message) {
    _append(
      p.join(_folderOf(group.id), 'messages.jsonl'),
      Uint8List.fromList(utf8.encode('${jsonEncode(message.toJson())}\n')),
    );
    final index = _chatIndex[group.id];
    if (index == null) {
      _rewriteChat(group);
    } else {
      _append(
        chatFile(group.id),
        Uint8List.fromList(utf8.encode(_chatChunk(group, message, index))),
      );
    }
  }

  /// [group]'s messages in memory down to the latest [kept], with their
  /// places in its chat: the rest are only in its file. Its deliveries
  /// follow them ([_pruneDeliveries]).
  void _trim(String group) {
    final messages = _messages[group];
    final keep = kept < 0 ? 0 : kept;
    if (messages == null) return;
    if (messages.length > keep) {
      final gone = messages.sublist(0, messages.length - keep);
      messages.removeRange(0, gone.length);
      final lines = _chatIndex[group]?.lines;
      if (lines != null) {
        for (final message in gone) {
          lines.remove(message.seq);
        }
      }
    }
    _pruneDeliveries(group);
  }

  /// [group]'s index against [all] its messages: it, if its chat on disk
  /// is the chat of them; else none, and its chat is rewritten whole
  /// when next needed ([_rewriteChat]).
  _ChatIndex? _indexOf(BotGroup group, List<LinkGroupMessage> all) {
    final index = _ChatIndex(group.name);
    final expected = StringBuffer('# ${group.name}\n');
    for (final message in all) {
      expected.write(_chatChunk(group, message, index));
    }
    return _readText(chatFile(group.id)) == expected.toString() ? index : null;
  }

  /// [message] after what is in [group]'s chat, as [_chatFrom] writes
  /// the whole of it: [index] moved past it.
  String _chatChunk(
    BotGroup group,
    LinkGroupMessage message,
    _ChatIndex index,
  ) {
    final lines = _lines(group, message);
    index.lines[message.seq] = index.elements + 1;
    final chunk =
        '\n## #${message.seq} · ${_nameOf(message.from, group)} · '
        '${botTimeOf(message.at)}\n'
        '${[for (final line in lines) '$line\n'].join()}';
    index.elements += lines.length + 2;
    index.split += chunk.split('\n').length - 1;
    return chunk;
  }

  /// [group]'s chat written whole from its messages on disk, its index
  /// taken: after it was renamed, and when its chat is not as its
  /// messages have it.
  _ChatIndex _rewriteChat(BotGroup group) {
    final all = _diskMessages(group.id);
    final bySeq = {for (final message in all) message.seq: message};
    final (:text, :lines, :elements, :split) = _chatFrom(group, all, bySeq);
    _write(chatFile(group.id), text);
    final index = _ChatIndex(group.name)
      ..lines.addAll(lines)
      ..elements = elements
      ..split = split;
    _chatIndex[group.id] = index;
    _trim(group.id);
    return index;
  }

  /// [group]'s messages kept, and its chat as its bots read it: both
  /// appended to as they come ([_appendMessage]); only its name may
  /// have changed since, and then its chat is written whole again.
  void _saveMessages(BotGroup group) {
    final index = _chatIndex[group.id];
    if (index == null || index.name != group.name) _rewriteChat(group);
  }

  /// [group]'s chat as its bots read it, from [all] its messages: the
  /// text, the line each message starts at by its number, and where
  /// its end is.
  ({String text, Map<int, int> lines, int elements, int split}) _chatFrom(
    BotGroup group,
    List<LinkGroupMessage> all,
    Map<int, LinkGroupMessage> bySeq,
  ) {
    final out = <String>['# ${group.name}', ''];
    final lines = <int, int>{};
    for (final message in all) {
      lines[message.seq] = out.length + 1;
      out
        ..add(
          '## #${message.seq} · ${_nameOf(message.from, group)} · ${botTimeOf(message.at)}',
        )
        ..addAll(_lines(group, message, lookup: (seq) => bySeq[seq]))
        ..add('');
    }
    final text = out.join('\n');
    return (
      text: text,
      lines: lines,
      elements: out.length,
      split: text.split('\n').length,
    );
  }

  /// [message] as the bots read it: what the user wrote and the pictures
  /// they sent; a bot's messages, its narration in italics; the app's
  /// line in brackets. What a message quotes, a line before it.
  List<String> _lines(
    BotGroup group,
    LinkGroupMessage message, {
    LinkGroupMessage? Function(int seq)? lookup,
  }) => [
    if (message.mine) ...[
      if (message.ref case final ref?) _quote(group, ref, lookup),
      ...message.text.split('\n'),
    ] else if (message.notice)
      '(${message.text})'
    else
      for (final (:tag, :text, :ref) in ChatCodec.botPartsOf(message.text))
        if (tag == ChatCodec.botNarrateTag)
          '*${ChatCodec.withoutVoiceCues(text).trim()}*'
        else if (tag == ChatCodec.botSayTag) ...[
          if (ref != null) _quote(group, ref, lookup),
          ChatCodec.withoutVoiceCues(text).trim(),
        ],
    for (final image in message.images)
      '![picture](${p.join(_folderOf(group.id), 'images', image)})',
  ];

  /// The line before a message quoting [group]'s message [seq]: whose it
  /// is and how it starts.
  String _quote(
    BotGroup group,
    int seq, [
    LinkGroupMessage? Function(int seq)? lookup,
  ]) {
    final quoted = lookup?.call(seq) ?? _message(group.id, seq);
    if (quoted == null) return '> re #$seq';
    final text = quotedText(
      quoted,
      picture: bots.chinese ? '[图片]' : '[picture]',
    );
    final cut = text.length > 40 ? '${text.substring(0, 40)}…' : text;
    return '> re #$seq · ${_nameOf(quoted.from, group)}: $cut';
  }

  /// What of [message] shows quoted: its words (a bot's messages, else its
  /// narration), on one line; else that it is a [picture].
  static String quotedText(LinkGroupMessage message, {String picture = ''}) {
    final words = message.mine || message.notice
        ? message.text
        : [
            for (final (tag, text) in ChatCodec.botParts(message.text))
              if (tag == ChatCodec.botSayTag) ChatCodec.withoutVoiceCues(text),
          ].join(' ');
    final line = words.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.isNotEmpty) return line;
    return message.images.isNotEmpty ? picture : '';
  }

  /// [group]'s [seq]th message, if it has it: in memory if it is there,
  /// else read from its file.
  LinkGroupMessage? _message(String group, int seq) =>
      (_messages[group] ?? const <LinkGroupMessage>[])
          .where((m) => m.seq == seq)
          .firstOrNull ??
      _diskMessages(group).where((m) => m.seq == seq).firstOrNull;

  static String botTimeOf(DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }

  /// Who [from] is, by name: the user, a bot, or one gone from the group,
  /// by the name it had there.
  String _nameOf(String from, [BotGroup? group]) => switch (from) {
    linkGroupUser =>
      bots.me.name.isEmpty ? (bots.chinese ? '用户' : 'User') : bots.me.name,
    linkGroupApp => bots.chinese ? '群通知' : 'Notice',
    _ => bots.byId(from)?.name ?? group?.names[from] ?? from,
  };

  // --- The groups -------------------------------------------------------

  BotGroup? byId(String id) => _groups.where((g) => g.id == id).firstOrNull;

  /// [group]'s latest [kept] messages, in order: its earlier ones are
  /// on disk, read from there when one is needed.
  List<LinkGroupMessage> messages(String group) =>
      List.unmodifiable(_messages[group] ?? const <LinkGroupMessage>[]);

  /// The latest [count] of [group]'s messages before [before] (its
  /// latest when it is none), in order, and whether earlier ones
  /// remain: from what memory kept when that reaches the page, else
  /// read from its file (its kept tail joined in by number, in case
  /// one is not there yet), so a page older than the kept tail is
  /// still to be had and the boundary is not a false end.
  ({List<LinkGroupMessage> page, bool more}) messagesPage(
    String group, {
    int? before,
    int count = 50,
  }) {
    final want = count < 0 ? 0 : count;
    final tail = _messages[group] ?? const <LinkGroupMessage>[];
    final inTail = [
      for (final message in tail)
        if (before == null || message.seq < before) message,
    ];
    final List<LinkGroupMessage> all;
    if (inTail.length > want || _root == null) {
      all = inTail;
    } else {
      final bySeq = <int, LinkGroupMessage>{
        for (final message in _diskMessages(group)) message.seq: message,
        for (final message in tail) message.seq: message,
      };
      all = [
        for (final seq in bySeq.keys.toList()..sort())
          if (before == null || seq < before) bySeq[seq]!,
      ];
    }
    final from = all.length > want ? all.length - want : 0;
    return (page: List.unmodifiable(all.skip(from)), more: from > 0);
  }

  /// [id]'s group changed as given, or a new one (no [id]): of the bots
  /// [members] names, those there are; its conversation passed on at most
  /// [passes] times (0, unbounded; none, as it was), each bot handed it
  /// waiting [gap] seconds before it answers; its bot @ budget
  /// [askedBudget] times within [askedWindow] seconds (0, unbounded) and
  /// [askedGap] seconds between one bot @ giving it and another doing so
  /// (each none, as it was; a new group's none, the BotGroups defaults).
  /// Who joined or left, and a new name, said in it, as done [by] (a bot's
  /// id; none, the user).
  BotGroup save({
    String? id,
    required String name,
    required List<String> members,
    int? passes,
    String? rules,
    int? gap,
    int? askedBudget,
    int? askedWindow,
    int? askedGap,
    String by = linkGroupUser,
  }) {
    if (_root == null) throw StateError('No bots here');
    final kept = [
      for (final member in {...members})
        if (bots.byId(member) != null) member,
    ];
    name = name.trim();
    if (name.isEmpty) {
      name = [for (final m in kept) bots.byId(m)!.name].join('、');
    }
    final names = {for (final member in kept) member: bots.byId(member)!.name};
    if (passes != null && passes != 0) {
      passes = passes.clamp(linkGroupLeastPasses, 1 << 20);
    }
    if (gap != null && gap < 0) gap = 0;
    if (askedBudget != null) {
      askedBudget = askedBudget.clamp(0, linkGroupMostAskedBudget);
    }
    if (askedWindow != null) {
      askedWindow = askedWindow.clamp(0, linkGroupMostAskedSeconds);
    }
    if (askedGap != null) {
      askedGap = askedGap.clamp(0, linkGroupMostAskedSeconds);
    }
    final BotGroup group;
    final List<String> joined;
    final List<String> left;
    String? renamed;
    var rulesChanged = false;
    if (id == null) {
      group = BotGroup(
        id: _newId(),
        name: name,
        members: kept,
        created: bots.now,
        names: names,
        passes: passes ?? linkGroupPasses,
        rules: rules?.trim() ?? '',
        gap: gap ?? 0,
        askedBudget: askedBudget,
        askedWindow: askedWindow,
        askedGap: askedGap,
      );
      _groups.add(group);
      _messages[group.id] = [];
      // The user knows whom they asked in; whom a bot did, said.
      (joined, left) = (
        by == linkGroupUser ? const <String>[] : kept,
        const [],
      );
    } else {
      final at = _groups.indexWhere((g) => g.id == id);
      if (at < 0) throw StateError('No group $id');
      final had = _groups[at];
      group = _groups[at] = had.copyWith(
        name: name,
        members: kept,
        names: {...had.names, ...names},
        passes: passes,
        rules: rules?.trim(),
        gap: gap,
        askedBudget: askedBudget,
        askedWindow: askedWindow,
        askedGap: askedGap,
      );
      if (rules != null && rules.trim() != had.rules) rulesChanged = true;
      joined = [
        for (final m in kept)
          if (!had.members.contains(m)) m,
      ];
      left = [
        for (final m in had.members)
          if (!kept.contains(m)) m,
      ];
      if (had.name != name) renamed = name;
      // Who is gone from the group has no turn waiting there.
      if (left.isNotEmpty) {
        final room = _rooms[id];
        if (room != null && left.contains(room.wanted)) _dropWanted(room);
      }
      for (final gone in left) {
        // It had the group's conversation passed to it, and is taken out
        // before it took it: the one who passed it is told, and it goes
        // to another who is free ([_instead]) — as when a bot is deleted
        // ([_botsChanged]). The group as it is now (without it) is what
        // _instead hands it on in; its deliveries are expired below
        // ([_leave]), not marked missed or queued (missed: false).
        final room = _rooms[group.id];
        final holderGone =
            room != null &&
            room.holder == gone &&
            (room.by == _By.passed || room.by == _By.instead);
        if (holderGone) {
          _instead(group, gone, 'is no longer in the group', missed: false);
        }
        _leave(group.id, gone);
      }
      if (joined.isNotEmpty) {
        // What was said before they joined, they are recipients of too:
        // pending for them, as restored on a later start.
        final deliveries = _deliveriesOf(group.id);
        for (final message in _allMessages(group.id)) {
          for (final member in joined) {
            if (member == message.from) continue;
            if (deliveries.state(message.seq, member) != null) continue;
            deliveries.set(
              message.seq,
              member,
              DeliveryState(Delivery.pending, message.at),
            );
          }
        }
        _pruneDeliveries(group.id);
      }
    }
    for (final notice in _notices(
      group,
      by,
      joined,
      left,
      renamed,
      rulesChanged: rulesChanged,
    )) {
      _add(
        group,
        LinkGroupMessage(
          seq: _nextSeq(group.id),
          at: bots.now,
          from: linkGroupApp,
          text: notice,
        ),
      );
    }
    final room = _room(group.id);
    final last = _lastSeq[group.id] ?? 0;
    for (final member in kept) {
      room.told.putIfAbsent(member, () => last);
    }
    _saveGroups();
    _saveMessages(group);
    _writeWorld();
    notifyListeners();
    return group;
  }

  /// What is said in [group] of who [by] had join it ([joined]) or leave
  /// it ([left]), and of its new name ([renamed]): in the user's language.
  List<String> _notices(
    BotGroup group,
    String by,
    List<String> joined,
    List<String> left,
    String? renamed, {
    bool rulesChanged = false,
  }) {
    final who = _nameOf(by, group);
    String list(List<String> ids) =>
        [for (final id in ids) _nameOf(id, group)]
            .join(bots.chinese ? '、' : ', ');
    final zh = bots.chinese;
    return [
      if (joined.isNotEmpty)
        zh
            ? '$who 邀请 ${list(joined)} 加入了群聊'
            : '$who added ${list(joined)} to the group',
      if (left.isNotEmpty)
        zh
            ? '$who 将 ${list(left)} 移出了群聊'
            : '$who removed ${list(left)} from the group',
      if (renamed != null)
        zh ? '$who 修改群名为「$renamed」' : '$who renamed the group "$renamed"',
      if (rulesChanged) zh ? '$who 修改了群规' : '$who changed the group rules',
    ];
  }

  String _newId() {
    final now = bots.now.microsecondsSinceEpoch.toRadixString(36);
    var id = 'g$now';
    for (var n = 2; byId(id) != null; n++) {
      id = 'g$now-$n';
    }
    return id;
  }

  /// Deletes [id]'s group: its messages, and its bots' conversations of it.
  void delete(String id) {
    final group = byId(id);
    if (group == null) return;
    for (final member in group.members) {
      _leave(id, member);
    }
    _rooms.remove(id)?.asked?.cancel();
    _askedAt.remove(id);
    _askedStarts.remove(id);
    _groups.removeWhere((g) => g.id == id);
    _messages.remove(id);
    _seen.remove(id);
    _lastSeq.remove(id);
    _unreadCount.remove(id);
    _chatIndex.remove(id);
    _deliveries.remove(id);
    bots.folders.delete(_folderOf(id));
    _saveGroups();
    _writeWorld();
    notifyListeners();
  }

  /// [member] out of [group]: not told of it any more; what it was not
  /// shown yet of it expires with it ([Delivery.expired]).
  void _leave(String group, String member) {
    // Its turn here will not end as one: its pictures for it go with it.
    if (_answering.containsKey((member, group))) _webPictures.remove(member);
    _rooms[group]?.forget(member);
    _answering.remove((member, group));
    if (byId(group) != null) {
      final deliveries = _deliveriesOf(group);
      for (final seq in deliveries.seqs.toList()) {
        deliveries.move(seq, member, Delivery.expired, bots.now);
      }
      _pruneDeliveries(group);
    }
    final bot = bots.byId(member);
    if (bot != null) _dropOld(bot, group);
  }

  /// [bot]'s conversation of [group] from before, gone, if it had one.
  void _dropOld(Bot bot, String group) {
    final path = memberFolder(bot, group);
    final threads = [
      for (final thread in _workspace.threads)
        if (thread.project.path == path) thread,
    ];
    for (final thread in threads) {
      if (thread.isOpen) {
        final session = thread.session;
        if (_followed.remove(session) case final listener?) {
          session.removeListener(listener);
        }
      }
    }
    if (threads.isNotEmpty) _workspace.deleteAll(threads);
    bots.folders.delete(path);
    unawaited(bots.forgetSessions(path));
  }

  /// The bots gone: out of their groups, their names kept for what they
  /// said there. The world as it is now.
  void _botsChanged() {
    _writeWorld();
    var changed = false;
    for (final (at, group) in _groups.indexed.toList()) {
      final names = {
        ...group.names,
        for (final member in group.members)
          if (bots.byId(member) case final bot?) member: bot.name,
      };
      if (!mapEquals(names, group.names)) {
        _groups[at] = group.copyWith(names: names);
        changed = true;
      }
    }
    for (final (at, group) in _groups.indexed.toList()) {
      final kept = [
        for (final member in group.members)
          if (bots.byId(member) != null) member,
      ];
      if (kept.length == group.members.length) continue;
      _groups[at] = group.copyWith(members: kept);
      _answering.removeWhere(
        (key, _) => key.$2 == group.id && !kept.contains(key.$1),
      );
      for (final gone in group.members.where((m) => !kept.contains(m))) {
        // It had the group's conversation passed to it, and is gone before
        // it took it (offline): the one who passed it is told, and it goes
        // to another who is free ([_instead]). The group as it is now
        // (without it) is what _instead hands it on in.
        final room = _rooms[group.id];
        final holderGone =
            room != null &&
            room.holder == gone &&
            (room.by == _By.passed || room.by == _By.instead);
        if (holderGone) {
          _instead(
            _groups[at],
            gone,
            'is no longer in the group',
            missed: false,
          );
        }
        _rooms[group.id]?.forget(gone);
        // Gone altogether: its pictures for a turn here go with it, and
        // what it was not shown of the group it is no longer told.
        _webPictures.remove(gone);
        final deliveries = _deliveriesOf(group.id);
        for (final seq in deliveries.seqs.toList()) {
          deliveries.move(seq, gone, Delivery.expired, bots.now);
        }
      }
      _pruneDeliveries(group.id);
      changed = true;
    }
    if (!changed) return;
    _saveGroups();
    notifyListeners();
  }

  /// The user's messages of [group] since they last read it.
  int unread(String group) => _unreadCount[group] ?? 0;

  /// The user has read all [group] said.
  void seen(String group) {
    final last = _lastSeq[group] ?? 0;
    if (_seen[group] == last) return;
    _seen[group] = last;
    _unreadCount[group] = 0;
    notifyListeners();
  }

  /// Those of [group]'s bots at work on it now: whatever comes of it, as
  /// it is.
  List<String> typing(String group) {
    final found = byId(group);
    if (found == null) return const [];
    return [
      for (final member in found.members)
        if (bots.byId(member) case final bot?)
          if (_answering.containsKey((member, group)))
            if (bots.threadOf(bot) case final thread?)
              if (thread.isOpen && thread.session.isStreaming) member,
    ];
  }

  // --- Its bots' conversations -----------------------------------------

  /// [bot]'s conversation, followed: the one it has.
  ChatSession _sessionOf(Bot bot) {
    final session = bots.threadFor(bot).session;
    _follow(bot.id, session);
    return session;
  }

  /// [member]'s conversation followed: the end of a turn it was told of a
  /// group in is its reply there, or its keeping quiet; what came while it
  /// was at work, told it after; and while it is at work on a group, it
  /// is typing there.
  void _follow(String member, ChatSession session) {
    // A conversation closed since (read anew, deleted, or closed idle):
    // its session is no longer any thread's, and following it would
    // hold the closed session, and its transcript with it, for good.
    _followed.removeWhere((closed, listener) {
      final open = _workspace.threads.any(
        (thread) => thread.isOpen && identical(thread.session, closed),
      );
      if (open) return false;
      closed.removeListener(listener);
      return true;
    });
    if (_followed.containsKey(session)) return;
    var streaming = session.isStreaming;
    var typing = false;
    void listener() {
      if (streaming && !session.isStreaming) {
        scheduleMicrotask(() => _turnEnded(member, session));
      }
      streaming = session.isStreaming;
      final now = streaming && answering(member) != null;
      if (now != typing) {
        typing = now;
        notifyListeners();
      }
    }

    _followed[session] = listener;
    session.addListener(listener);
  }

  /// What a bot's conversation's [items] said to [group] last: its
  /// messages and narration after the group's last note to it, till the
  /// user wrote to it, in their tags; empty for nothing.
  @visibleForTesting
  static String replyTo(List<ChatItem> items, String group) {
    final places = ChatCodec.botPlaces(items);
    final from = items.lastIndexWhere(
      (item) => item is UserMessageItem && ChatCodec.botGroupOf(item) == group,
    );
    if (from < 0) return '';
    // Till what it heard next; what it sent the user meanwhile, not.
    final texts = [
      for (
        var i = from + 1;
        i < items.length && items[i] is! UserMessageItem;
        i++
      )
        if (places[i] == group)
          if (items[i] case AssistantTextItem(:final text)) text,
    ];
    return [
      for (final (:tag, :text, :ref) in ChatCodec.botPartsOf(texts.join('\n')))
        if ((tag == ChatCodec.botSayTag || tag == ChatCodec.botNarrateTag) &&
            text.trim().isNotEmpty)
          '<$tag${ref != null && tag == ChatCodec.botSayTag ? ' ${ChatCodec.botRefAttribute}="$ref"' : ''}>'
              '${text.trim()}</$tag>',
    ].join();
  }

  /// Whether a bot's turn at [group] in its conversation's [items] failed:
  /// an error, or the API's.
  @visibleForTesting
  static bool failedIn(List<ChatItem> items, String group) {
    final from = items.lastIndexWhere(
      (item) => item is UserMessageItem && ChatCodec.botGroupOf(item) == group,
    );
    if (from < 0) return false;
    for (
      var i = from + 1;
      i < items.length && items[i] is! UserMessageItem;
      i++
    ) {
      switch (items[i]) {
        case NoticeItem(kind: NoticeKind.error):
          return true;
        case AssistantTextItem(:final text)
            when text.trimLeft().startsWith('API Error'):
          return true;
        default:
      }
    }
    return false;
  }

  /// Whom a bot's conversation's [items] passed [group]'s conversation to
  /// in its turn there ([replyTo]'s), by name: the last it named.
  @visibleForTesting
  static String? nextTo(List<ChatItem> items, String group) {
    final places = ChatCodec.botPlaces(items);
    final from = items.lastIndexWhere(
      (item) => item is UserMessageItem && ChatCodec.botGroupOf(item) == group,
    );
    if (from < 0) return null;
    String? next;
    for (
      var i = from + 1;
      i < items.length && items[i] is! UserMessageItem;
      i++
    ) {
      if (places[i] != group) continue;
      if (items[i] case AssistantTextItem(:final text)) {
        next = ChatCodec.botNext(text) ?? next;
      }
    }
    return next;
  }

  /// The pictures a bot's conversation's [items] made for [group] in its
  /// turn there ([replyTo]'s): an image model's, as they came.
  @visibleForTesting
  static List<ImageAttachment> picturesTo(List<ChatItem> items, String group) {
    final places = ChatCodec.botPlaces(items);
    final from = items.lastIndexWhere(
      (item) => item is UserMessageItem && ChatCodec.botGroupOf(item) == group,
    );
    if (from < 0) return const [];
    return [
      for (
        var i = from + 1;
        i < items.length && items[i] is! UserMessageItem;
        i++
      )
        if (places[i] == group)
          if (items[i]
              case ToolCallItem(
                kind: ToolKind.image,
                :final images,
                :final status,
              )
              when status != ToolStatus.failed)
            ...images,
    ];
  }

  // --- The world ----------------------------------------------------------

  /// The bots' WORLD.md, written if it changed: who the user is, everyone,
  /// the groups.
  void _writeWorld() {
    final root = bots.folders.root;
    if (root == null || !_started) return;
    final text = botWorld(
      user: _nameOf(linkGroupUser),
      bots: bots.bots,
      groups: [
        for (final group in _groups) (group: group, chat: chatFile(group.id)),
      ],
    );
    if (text == _world) return;
    _world = text;
    _write(p.join(root, BotLife.world), text);
  }

  // --- What is said ------------------------------------------------------

  _Room _room(String group) => _rooms[group] ??= _Room();

  /// The user's [text] (and [images], as files' bytes) to [group]: its
  /// number.
  int send(
    String group, {
    required String text,
    List<ImageAttachment> images = const [],
    int? ref,
  }) {
    final found = byId(group);
    if (found == null) throw StateError('No group $group');
    final seq = _nextSeq(group);
    final names = _keepImages(group, seq, images);
    final message = LinkGroupMessage(
      seq: seq,
      at: bots.now,
      from: linkGroupUser,
      text: text.trim(),
      images: names,
      ref: ref != null && ref < seq ? ref : null,
    );
    _add(found, message);
    _written(found, linkGroupUser, seq);
    _seen[group] = seq;
    _unreadCount[group] = 0;
    bots.heardUser();
    _heard(found, message);
    return seq;
  }

  /// The turn awaited (an [Ask]) taken off the room.
  void _dropWanted(_Room room) {
    room
      ..wanted = null
      ..wantedFrom = null
      ..wantedSeq = null;
    room.asked?.cancel();
    room.asked = null;
  }

  /// [group]'s message [seq] as each of its recipients has it now: what
  /// the one who sent it is told ([sayAndReceipt], [bot_send]), and what
  /// [recipient] is in while it waits ([_written]). [recipient] left out
  /// (its own message).
  ({int seq, Map<String, DeliveryState> recipients}) _handed(
    String groupId,
    int seq, {
    String? recipient,
  }) => (
    seq: seq,
    recipients: _view(
      groupId,
      _deliveriesOf(groupId).of(seq) ?? const {},
      recipient,
    ),
  );

  Map<String, DeliveryState> _view(
    String group,
    Map<String, DeliveryState> states,
    String? without,
  ) => {
    for (final member in byId(group)?.members ?? const <String>[])
      if (member != without) member: ?states[member],
  };

  /// The user's [message] to [group]: the conversation theirs again,
  /// given on to whom it goes ([_start]); once the one at work on it now
  /// is done, if one is.
  void _heard(BotGroup group, LinkGroupMessage message) {
    final room = _room(group.id);
    // The user speaking comes before a bot's @ there.
    if (room.wanted != null) _dropWanted(room);
    if (room.holder case final holder?
        when _answering.containsKey((holder, group.id))) {
      room.again = true;
      return;
    }
    _start(group, message);
  }

  /// [member] [message]'s sender in [group], calling on (@) another of its
  /// members ([called] there, the earliest): [Ask], the match for the
  /// result ([handover]): none when no one of the others is called on.
  Ask? _hold(BotGroup group, String member, LinkGroupMessage message) {
    final called = _called(message.text, [
      for (final id in group.members)
        if (id != member && bots.byId(id) != null) id,
    ]);
    if (called == null) return null;
    final room = _room(group.id);
    final went =
        room.by == _By.asked && room.from == member && room.seq == message.seq;
    final diverted =
        room.by == _By.instead &&
        room.from == member &&
        room.seq == message.seq;
    final wanted = room.wanted == called && room.wantedSeq == message.seq;
    return (
      group: group.id,
      member: called,
      from: member,
      seq: message.seq,
      why: went
          ? 'called now'
          : diverted
          ? 'busy, went to another'
          : wanted
          ? !_askedLeft(group.id)
                ? 'budget spent'
                : room.holder != null
                ? 'now held'
                : 'within ${_askedGapOf(group.id).inSeconds}s of the last bot @ here'
          : !_askedLeft(group.id)
          ? 'budget spent'
          : room.holder != null && room.left <= 0
          ? 'no passes left'
          : 'not called',
    );
  }

  /// Whether more bot @s may still have a relay in [group]
  /// ([BotGroup.askedBudget], else [BotGroups.askedBudget]): the starts
  /// older than its window no longer count; a budget of 0 is no bound.
  bool _askedLeft(String group) {
    final left = _askedBudgetOf(group);
    if (left == 0) return true;
    final starts = _askedStarts[group];
    if (starts == null) return true;
    final window = _askedWindowOf(group);
    final now = bots.now;
    if (window > Duration.zero) {
      starts.removeWhere((at) => now.difference(at) >= window);
    } else {
      starts.clear();
    }
    return starts.length < left;
  }

  /// A bot @ here starts a relay in [group]: counted against its budget
  /// ([BotGroup.askedBudget], else [BotGroups.askedBudget]) in its window
  /// ([BotGroup.askedWindow], else [BotGroups.askedWindow]) at [bots.now].
  /// False when the budget is spent: the turn is not given ([_ask] and
  /// [turnEnded] both ask before it). No budget (0) is always true.
  bool _askedTaken(String group) {
    final left = _askedBudgetOf(group);
    if (left == 0) return true;
    final starts = _askedStarts[group] ??= [];
    final window = _askedWindowOf(group);
    final now = bots.now;
    if (window > Duration.zero) {
      starts.removeWhere((at) => now.difference(at) >= window);
    } else {
      starts.clear();
      starts.add(now);
      _askedAt[group] = now;
      return true;
    }
    if (starts.length >= left) return false;
    starts.add(now);
    _askedAt[group] = now;
    return true;
  }

  /// How many starts [group] has in its window now, the ones past it
  /// counted out (not dropped); 0 when its window is none.
  int _askedCount(String group) {
    final starts = _askedStarts[group];
    if (starts == null) return 0;
    final window = _askedWindowOf(group);
    if (window <= Duration.zero) return 0;
    final now = bots.now;
    return starts.where((at) => now.difference(at) < window).length;
  }

  /// [message] [member] said to [group], calling on (@) another of its
  /// members ([asked]): the group has no holder and it may still be
  /// passed, the turn goes to whom it called on ([_give]); one speaks
  /// there ([_wanted]), or it is within [askedGap] of the last bot @ here,
  /// it is kept ([_wanted]) with a timer to give it then ([_askDue]); no
  /// passes left, nothing is forced. With the bot @ budget spent
  /// ([askedBudget]) it is kept too, held or not, with a timer for when
  /// the window frees ([_askedFrees], [_askDue]).
  void _asked(
    BotGroup group,
    String member,
    String asked,
    LinkGroupMessage message,
  ) {
    final who = 'bot @ ${_nameOf(member, group)} -> ${_nameOf(asked, group)}';
    // R1: only a member still in the group, with its bot there, is called.
    if (!group.members.contains(asked) || bots.byId(asked) == null) return;
    final room = _room(group.id);
    if (room.holder != null) {
      // Not interrupting: taken when the turn ends ([turnEnded]); with no
      // passes left the turn stops instead (nothing is forced). With the
      // bot @ budget spent it is kept as with no holder: the turn ending
      // does not lose it while the budget is full ([turnEnded]), and a
      // timer waits for the window to free ([_askDue]).
      if (room.left <= 0) {
        _askedEvent(
          group.id,
          _AskedEvent(
            at: bots.now,
            point: 'asked',
            who: who,
            by: 'held by ${_nameOf(room.holder!, group)}, no passes',
            taken: false,
            count: _askedCount(group.id),
          ),
        );
        return;
      }
      if (!_askedLeft(group.id)) {
        _askedEvent(
          group.id,
          _AskedEvent(
            at: bots.now,
            point: 'asked',
            who: who,
            by:
                'held by ${_nameOf(room.holder!, group)}, budget spent, '
                'kept for the window to free',
            taken: false,
            count: _askedCount(group.id),
          ),
        );
        final frees = _askedFrees(group.id);
        _wanted(room, asked, member, message.seq);
        // A window that frees nothing is not armed: it would only spin.
        if (frees > Duration.zero) {
          room.asked = Timer(frees, () {
            room.asked = null;
            _askDue(group.id);
          });
        }
        return;
      }
      _askedEvent(
        group.id,
        _AskedEvent(
          at: bots.now,
          point: 'asked',
          who: who,
          by: 'held by ${_nameOf(room.holder!, group)}, awaited',
          taken: false,
          count: _askedCount(group.id),
        ),
      );
      _wanted(room, asked, member, message.seq);
      return;
    }
    if (!_askedLeft(group.id)) {
      // No budget now: the bot @ is kept, and given when the window has
      // moved on ([_askedFrees], [_askDue]) — not dropped.
      _askedEvent(
        group.id,
        _AskedEvent(
          at: bots.now,
          point: 'asked',
          who: who,
          by: 'no holder, budget spent, kept for the window to free',
          taken: false,
          count: _askedCount(group.id),
        ),
      );
      final frees = _askedFrees(group.id);
      _wanted(room, asked, member, message.seq);
      // A window that frees nothing is not armed: it would only spin.
      if (frees > Duration.zero) {
        room.asked = Timer(frees, () {
          room.asked = null;
          _askDue(group.id);
        });
      }
      return;
    }
    final wait = _askedFor(group.id);
    if (wait > Duration.zero) {
      _askedEvent(
        group.id,
        _AskedEvent(
          at: bots.now,
          point: 'asked',
          who: who,
          by: 'no holder, within askedGap (${wait.inMilliseconds}ms)',
          taken: false,
          count: _askedCount(group.id),
        ),
      );
      _wanted(room, asked, member, message.seq);
      // One already waiting does so by its own time, which ends sooner.
      room.asked ??= Timer(wait, () {
        room.asked = null;
        _askDue(group.id);
      });
      return;
    }
    _askedEvent(
      group.id,
      _AskedEvent(
        at: bots.now,
        point: 'asked',
        who: who,
        by: 'no holder, going to _ask',
        taken: false,
        count: _askedCount(group.id),
      ),
    );
    _ask(group, asked, member, message.seq);
  }

  /// The turn [group]'s conversation goes to: a bot @ there, from
  /// [member]'s message [seq] ([asked]); a new relay, as after the user
  /// spoke (left at the group's passes, seq its message), counted against
  /// [askedBudget]; spent, nothing changes. One that cannot take it goes
  /// to another who is free ([_instead]).
  void _ask(BotGroup group, String asked, String member, int seq) {
    final room = _room(group.id);
    if (room.holder != null) return;
    if (!group.members.contains(asked) || bots.byId(asked) == null) return;
    final counted = _askedTaken(group.id);
    _askedEvent(
      group.id,
      _AskedEvent(
        at: bots.now,
        point: 'ask',
        who:
            '${_nameOf(member, group)} -> ${_nameOf(asked, group)} '
            '(seq #$seq)',
        by: counted ? 'new relay' : 'budget spent, refused',
        taken: counted,
        count: _askedCount(group.id),
      ),
    );
    if (!counted) return;
    // A new relay: nothing awaited before it carries over.
    _dropWanted(room);
    room
      ..left = group.passes == 0 ? unbounded : group.passes
      ..seq = seq;
    _give(group, asked, by: _By.asked, from: member);
  }

  /// How long till a bot @ may give [group]'s conversation again at once.
  Duration _askedFor(String group) {
    final at = _askedAt[group];
    if (at == null) return Duration.zero;
    final gap = _askedGapOf(group);
    if (gap <= Duration.zero) return Duration.zero;
    final past = bots.now.difference(at);
    return past < gap ? gap - past : Duration.zero;
  }

  /// How long till [group]'s bot @ budget has room again: when the oldest
  /// start still in its window drops past it. None when the budget is
  /// not spent (a start may go at once), when the budget is unbounded (0)
  /// or there is no window (0). Reads [bots.now] only; the same cut as
  /// [_askedLeft] (`>= window`).
  Duration _askedFrees(String group) {
    final left = _askedBudgetOf(group);
    final window = _askedWindowOf(group);
    if (left <= 0 || window <= Duration.zero) return Duration.zero;
    final starts = _askedStarts[group];
    if (starts == null) return Duration.zero;
    final now = bots.now;
    final live = [
      for (final at in starts)
        if (now.difference(at) < window) at,
    ];
    if (live.length < left) return Duration.zero;
    final oldest = live.reduce((a, b) => a.isBefore(b) ? a : b);
    final frees = oldest.add(window).difference(now);
    return frees.isNegative ? Duration.zero : frees;
  }

  /// [group] no holder now: [room]'s turn awaited goes to whom it is for,
  /// if that may still be ([_ask] does the rest: [_instead] for one busy);
  /// one no longer in the group is dropped, and within the gap another
  /// timer waits the rest of it.
  void _askDue(String group) {
    final found = byId(group);
    final room = _rooms[group];
    if (found == null || room == null || room.holder != null) return;
    final wanted = room.wanted;
    if (wanted == null) return;
    if (!found.members.contains(wanted) || bots.byId(wanted) == null) {
      _askedEvent(
        group,
        _AskedEvent(
          at: bots.now,
          point: 'askDue',
          who: 'timer -> ${_nameOf(wanted, found)}',
          by: 'awaited member gone, dropped',
          taken: false,
          count: _askedCount(group),
        ),
      );
      return _dropWanted(room);
    }
    if (!_askedLeft(group)) {
      final frees = _askedFrees(group);
      if (frees > Duration.zero) {
        // Still spent: its turn comes when the oldest start in the window
        // drops past it. Every re-arm has time left to wait for it.
        _askedEvent(
          group,
          _AskedEvent(
            at: bots.now,
            point: 'askDue',
            who: 'timer -> ${_nameOf(wanted, found)}',
            by:
                'still budget spent, waiting for the window '
                '(${frees.inMilliseconds}ms), re-armed',
            taken: false,
            count: _askedCount(group),
          ),
        );
        room.asked = Timer(frees, () {
          room.asked = null;
          _askDue(group);
        });
        return;
      }
      _askedEvent(
        group,
        _AskedEvent(
          at: bots.now,
          point: 'askDue',
          who: 'timer -> ${_nameOf(wanted, found)}',
          by: 'budget spent, no time left, dropped',
          taken: false,
          count: _askedCount(group),
        ),
      );
      return _dropWanted(room);
    }
    final rest = _askedFor(group);
    if (rest > Duration.zero) {
      // The clock was still within the gap when the timer fired (a frozen
      // clock): wait the rest of it.
      _askedEvent(
        group,
        _AskedEvent(
          at: bots.now,
          point: 'askDue',
          who: 'timer -> ${_nameOf(wanted, found)}',
          by: 'still within askedGap (${rest.inMilliseconds}ms), re-armed',
          taken: false,
          count: _askedCount(group),
        ),
      );
      room.asked = Timer(rest, () {
        room.asked = null;
        _askDue(group);
      });
      return;
    }
    final (from, seq) = (room.wantedFrom!, room.wantedSeq!);
    _askedEvent(
      group,
      _AskedEvent(
        at: bots.now,
        point: 'askDue',
        who:
            'timer, ${_nameOf(from, found)} -> ${_nameOf(wanted, found)} '
            '(seq #$seq)',
        by: 'gap past, going to _ask',
        taken: false,
        count: _askedCount(group),
      ),
    );
    _dropWanted(room);
    _ask(found, wanted, from, seq);
  }

  /// [room]'s turn awaited: the last one only, for [member] (from [from]'s
  /// message [seq]); a timer waiting on an earlier one is cancelled.
  void _wanted(_Room room, String member, String from, int seq) {
    room
      ..wanted = member
      ..wantedFrom = from
      ..wantedSeq = seq
      ..asked?.cancel()
      ..asked = null;
  }

  /// [message], the user's, starts the relay again: given to whom it calls
  /// on, else the bot that spoke last, else one at random.
  void _start(BotGroup group, LinkGroupMessage message) {
    final room = _room(group.id);
    // A new relay: nothing awaited before it carries over.
    if (room.wanted != null) _dropWanted(room);
    final members = [
      for (final id in group.members)
        if (bots.byId(id) != null) id,
    ];
    if (members.isEmpty) return;
    final called = _called(message.text, members);
    final quoted = switch (message.ref) {
      final ref? => _message(group.id, ref)?.from,
      null => null,
    };
    final last = _lastMemberFrom(group, members);
    final (first, by) = switch ((called, last)) {
      (final called?, _) => (called, _By.called),
      _ when quoted != null && members.contains(quoted) => (quoted, _By.quoted),
      (null, final last) when last != linkGroupUser => (last, _By.last),
      _ => (members[random.nextInt(members.length)], _By.picked),
    };
    room
      ..left = group.passes == 0 ? unbounded : group.passes
      ..seq = message.seq;
    _give(group, first, by: by);
  }

  /// The last of [members] to have said something in [group], or the
  /// user if none has: in memory if it is there, else in its file.
  String _lastMemberFrom(BotGroup group, List<String> members) {
    final tail = _messages[group.id] ?? const <LinkGroupMessage>[];
    final found = tail.lastWhere(
      (m) => members.contains(m.from),
      orElse: () => _none,
    );
    if (found.seq > 0 || (tail.firstOrNull?.seq ?? 1) <= 1) return found.from;
    return _diskMessages(group.id)
        .lastWhere((m) => members.contains(m.from), orElse: () => _none)
        .from;
  }

  /// The user's latest message in [group], if it has one: in memory if
  /// it is there, else in its file.
  LinkGroupMessage _lastMine(String group) {
    final tail = _messages[group] ?? const <LinkGroupMessage>[];
    final found = tail.lastWhere((m) => m.mine, orElse: () => _none);
    if (found.seq > 0 || (tail.firstOrNull?.seq ?? 1) <= 1) return found;
    return _diskMessages(group).lastWhere((m) => m.mine, orElse: () => _none);
  }

  /// The first of [members] [text] calls on (@its name), if it does.
  String? _called(String text, List<String> members) {
    String? first;
    var at = -1;
    for (final id in members) {
      final name = bots.byId(id)?.name;
      if (name == null) continue;
      final found = text.indexOf('@$name');
      if (found >= 0 && (at < 0 || found < at)) {
        (first, at) = (id, found);
      }
    }
    return first;
  }

  static const _extensions = {
    'image/png': '.png',
    'image/jpeg': '.jpg',
    'image/webp': '.webp',
    'image/gif': '.gif',
  };

  /// [group]'s picture [name]: its bytes and media type.
  ({Uint8List bytes, String type})? image(String group, String name) {
    if (name.contains('/') || name.contains(r'\') || name.startsWith('.')) {
      return null;
    }
    final bytes = bots.folders.readFile(
      p.join(_folderOf(group), 'images', name),
    );
    if (bytes == null) return null;
    final type =
        _extensions.entries
            .where((e) => name.endsWith(e.value))
            .firstOrNull
            ?.key ??
        'image/png';
    return (bytes: bytes, type: type);
  }

  int _nextSeq(String group) =>
      (_lastSeq[group] ?? _messages[group]?.lastOrNull?.seq ?? 0) + 1;

  /// [images], of message [seq] of [group], kept in its folder: their
  /// names there.
  List<String> _keepImages(
    String group,
    int seq,
    List<ImageAttachment> images,
  ) => [
    for (final (n, image) in images.indexed)
      () {
        final name = '$seq-${n + 1}${_extensions[image.mediaType] ?? '.png'}';
        bots.folders.writeFile(
          p.join(_folderOf(group), 'images', name),
          image.bytes,
        );
        return name;
      }(),
  ];

  /// Pictures a bot sent in its turn at a group, from the web
  /// ([ChatCodec.botImageTool]) or its files: to go with its reply, by its
  /// id.
  final Map<String, List<ImageAttachment>> _webPictures = {};

  /// [member] sent [picture] in its turn at the group it is answering: it
  /// goes with its reply.
  void sentPicture(String member, ImageAttachment picture) =>
      (_webPictures[member] ??= []).add(picture);

  void _add(BotGroup group, LinkGroupMessage message) {
    (_messages[group.id] ??= []).add(message);
    _lastSeq[group.id] = message.seq;
    if (!message.mine && message.seq > (_seen[group.id] ?? 0)) {
      _unreadCount[group.id] = (_unreadCount[group.id] ?? 0) + 1;
    }
    _appendMessage(group, message);
    _born(group, message);
    _trim(group.id);
    _live(group, message);
    notifyListeners();
  }

  /// [message] in the timeline of each of [group]'s bots: heard, or said.
  void _live(BotGroup group, LinkGroupMessage message) {
    final text = message.mine
        ? [
            message.text,
            if (message.images.isNotEmpty) bots.chinese ? '[图片]' : '[picture]',
          ].where((t) => t.trim().isNotEmpty).join(' ')
        : BotLife.saysOf(message.text);
    for (final member in group.members) {
      final bot = bots.byId(member);
      if (bot == null) continue;
      bots.live(
        bot,
        place: '${bots.chinese ? '群' : 'group'}·${group.name} #${message.seq}',
        who: _nameOf(message.from, group),
        text: text,
        mine: message.from == member,
      );
    }
  }

  // --- The relay ------------------------------------------------------------

  /// Who has [group]'s conversation now, if anyone, and how many times it
  /// may still be passed; whether it waits for them to be done elsewhere.
  ({String? holder, int left, bool waiting}) relay(String group) {
    final room = _rooms[group];
    final holder = room?.holder;
    return (
      holder: holder,
      left: room?.left ?? 0,
      waiting: holder != null && !_answering.containsKey((holder, group)),
    );
  }

  /// [member] has [group]'s conversation, as [by] has it: told now, or
  /// once it is done elsewhere.
  /// Handed it by another, [member] is told after the group's
  /// [BotGroup.gap]: the user speaking meanwhile, it goes as they say.
  void _give(BotGroup group, String member, {required _By by, String? from}) {
    final room = _room(group.id)
      ..holder = member
      ..by = by
      ..from = from
      // A new holder's "handed to you" is not of the handover kept waiting
      // before (a fresh pass after one that could not go through).
      ..waitingFor = '';
    room.waiting?.cancel();
    room.waiting = null;
    if (by == _By.asked) {
      // The bot @ is past for one it was given to: the next here does not
      // wait on it.
      room.asked?.cancel();
      room.asked = null;
    }
    notifyListeners();
    if (by == _By.passed && group.gap > 0) {
      room.waiting = Timer(Duration(seconds: group.gap), () {
        room.waiting = null;
        _wake(group.id, member);
      });
      return;
    }
    _wake(group.id, member);
  }

  // --- Its deliveries ------------------------------------------------------

  /// [group]'s messages as far as each of its members has them: each
  /// message's number, its [DeliveryState] for every member it is not the
  /// sender of, by the member's id ([receipts]); for one member alone,
  /// [memberReceipts].
  ///
  /// Every member of the group but a message's sender is a recipient of
  /// it: its [Delivery] for it starts [Delivery.pending] when the message
  /// is written ([_born]), and moves only as [DeliveryState.canMoveTo]
  /// says, never back:
  /// - [Delivery.delivered]: a turn of the member's is shown the message
  ///   in its context ([_shown]);
  /// - [Delivery.read]: the member answers in a turn told of it, for what
  ///   was shown it ([Delivery.delivered]) or whose conversation was
  ///   taken from it ([Delivery.missed]); never for a message it was only
  ///   told of, not shown (that stays [Delivery.pending] or
  ///   [Delivery.queued]) ([_answered]);
  /// - [Delivery.missed]: the turn goes to another (or stops with no
  ///   passes left) before the member answers it, whether it was shown
  ///   or only pending/queued ([_missed]), or the member is lost (told
  ///   of a turn and silent past `_lost`, or over [queueLimit]); a later
  ///   turn shown it makes it [Delivery.delivered] again;
  /// - [Delivery.queued]: the member was busy (answering a turn, here or
  ///   elsewhere within `_lost`) when it was written or the turn went to
  ///   another: it waits in its queue, shown delivered when free and its
  ///   turn comes ([_wake]), never interrupting it where it is;
  /// - [Delivery.expired]: no turn of the member's was shown it in time
  ///   ([expiry] past its writing, or the member gone from the group), a
  ///   waiting one ([_sweepExpired], run at start, on each move, and as
  ///   the deliveries are read; querying one of [receipts], [receipt],
  ///   [memberReceipts] sweeps it too).
  ///
  /// Kept in [deliveriesFile] as each move is taken, and read again when
  /// the app starts ([_restoreDeliveries]): not what was only in memory.
  /// A file that does not read (none there, or no line that does) is
  /// taken as none, and each message starts [Delivery.pending] for its
  /// recipients, written as it moves; a line that does not read is
  /// skipped, and what it would have said stays as it was.
  ///
  /// Bounded with [kept] and [queueLimit]: a message's deliveries are
  /// dropped once its number is past the latest [kept] messages kept (its
  /// file's) and no recipient's is still [waiting] (pending, queued or
  /// delivered): a message not yet shown keeps its [Delivery.pending] or
  /// [Delivery.queued], one past its time its [Delivery.expired], never
  /// dropped as pending without an end. What is still unshown it is
  /// bounded too: past [queueLimit] unshown messages for a member, the
  /// oldest are [Delivery.missed] for it (so an idle [Delivery.pending]
  /// is bounded like [Delivery.queued]); past [expiry] the rest is
  /// [Delivery.expired].
  Map<int, Map<String, DeliveryState>> receipts(String group) {
    _sweepId(group);
    return _deliveriesOf(group).view;
  }

  /// [group]'s [seq], for each member it has a [DeliveryState] for: none
  /// for one it has none.
  Map<String, DeliveryState> receipt(String group, int seq) {
    _sweepId(group);
    return Map.unmodifiable(_deliveriesOf(group).of(seq) ?? const {});
  }

  /// [group]'s messages as far as [member], one of its members, has them:
  /// each message's number ([seq]), its [Delivery] ([delivery]) and when
  /// it last moved ([at]), for those from [since]'s number on and up to
  /// [before]'s (all, none given).
  List<({int seq, Delivery delivery, DateTime? at})> memberReceipts(
    String group,
    String member, {
    int? since,
    int? before,
  }) {
    _sweepId(group);
    final out = <({int seq, Delivery delivery, DateTime? at})>[];
    for (final MapEntry(key: seq, value: states) in _deliveriesOf(
      group,
    ).view.entries) {
      if (since != null && seq < since) continue;
      if (before != null && seq > before) continue;
      if (states[member] case final state?) {
        out.add((seq: seq, delivery: state.state, at: state.at));
      }
    }
    return out..sort((a, b) => a.seq.compareTo(b.seq));
  }

  /// [group]'s deliveries, as kept this run, or read from its file.
  Deliveries _deliveriesOf(String group) =>
      _deliveries.putIfAbsent(group, () => _readDeliveries(group));

  /// [group]'s deliveries as its [deliveriesFile] has them, a line each,
  /// a later line for the same one moving it on; each move taken after is
  /// appended.
  Deliveries _readDeliveries(String group) {
    final deliveries = Deliveries(
      (line) => _append(
        deliveriesFile(group),
        Uint8List.fromList(utf8.encode('${jsonEncode(line)}\n')),
      ),
    );
    for (final line in _readText(deliveriesFile(group)).split('\n')) {
      if (line.trim().isEmpty) continue;
      final Object? json;
      try {
        json = jsonDecode(line);
      } on FormatException {
        continue;
      }
      if (json is! Map<String, Object?>) continue;
      final seq = switch (json['seq']) {
        final num n => n.toInt(),
        _ => null,
      };
      final member = json['member'];
      final state = deliveryOf(json['state']);
      if (seq == null || seq < 1 || member is! String || member.isEmpty) {
        continue;
      }
      if (state == null) continue;
      final at = switch (json['at']) {
        final num ms => DateTime.fromMillisecondsSinceEpoch(ms.toInt()),
        _ => null,
      };
      deliveries.set(seq, member, DeliveryState(state, at));
    }
    return deliveries;
  }

  /// [group]'s deliveries when it starts: for each of its messages, in
  /// memory and in its file, each member it is not the sender of has its
  /// kept [DeliveryState] if it has one, else [Delivery.pending] at the
  /// message's time (a message before deliveries were kept too); its
  /// expired ones found, its past ones dropped.
  void _restoreDeliveries(BotGroup group, List<LinkGroupMessage> all) {
    final deliveries = _deliveriesOf(group.id);
    for (final message in all) {
      for (final member in group.members) {
        if (member == message.from) continue;
        if (deliveries.state(message.seq, member) != null) continue;
        deliveries.set(
          message.seq,
          member,
          DeliveryState(Delivery.pending, message.at),
        );
      }
    }
    _sweepExpired(group);
    _pruneDeliveries(group.id);
  }

  /// [message] kept in [group]: each member it is not the sender of has it
  /// [Delivery.pending] at its time, kept, and the oldest of that member's
  /// queue gone past [queueLimit] [Delivery.missed] for it (bounded: never
  /// dropped as if shown).
  void _born(BotGroup group, LinkGroupMessage message) {
    final deliveries = _deliveriesOf(group.id);
    for (final member in group.members) {
      if (member == message.from) continue;
      deliveries.open(message.seq, member, message.at);
      _boundQueue(group.id, member);
    }
  }

  /// [member]'s queue of [group]'s messages, down to [queueLimit] of them:
  /// the oldest still [unshown] it are [Delivery.missed], kept.
  void _boundQueue(String group, String member) {
    final limit = queueLimit;
    final deliveries = _deliveries[group];
    if (limit == null || limit < 0 || deliveries == null) return;
    final queue = deliveries.unshownSeqs(member);
    for (final seq in queue.take(
      queue.length > limit ? queue.length - limit : 0,
    )) {
      deliveries.move(seq, member, Delivery.missed, bots.now);
    }
  }

  /// [group]'s message [seq], written by [sender], as each of its
  /// recipients is with it now ([_born] opened it [Delivery.pending] for
  /// each of them): one busy — answering a turn, here or in another
  /// group, within [_lost] — has [seq] and what it was not shown before
  /// it [Delivery.queued], the queue bounded ([queueLimit]): it is shown
  /// them when free and its turn here comes ([_wake] marks them
  /// [Delivery.delivered]), not interrupted where it is. One lost (told
  /// of a turn and silent past [_lost]) is not there to be shown it: what
  /// was not shown it is [Delivery.missed]. One idle stays
  /// [Delivery.pending] until a turn of its own shows it.
  void _written(BotGroup group, String sender, int seq) {
    final deliveries = _deliveriesOf(group.id);
    for (final to in group.members) {
      if (to == sender) continue;
      final other = answering(to);
      final since = other == null ? null : _answering[(to, other)];
      final fresh = since != null && bots.now.difference(since) < _lost;
      if (other != null && !fresh) {
        // Lost: not there to be shown it.
        for (final s in [...deliveries.unshownSeqs(to), seq]) {
          deliveries.move(s, to, Delivery.missed, bots.now);
        }
        continue;
      }
      if (!fresh) continue;
      // Busy: [seq] and what was not shown it before wait in its queue.
      final states = <int>[];
      for (final s in deliveries.seqs) {
        if (s == seq || s > seq) continue;
        final state = deliveries.state(s, to);
        if (state != null && unshown(state.state)) states.add(s);
      }
      states.add(seq);
      states.sort();
      for (final s in states) {
        deliveries.move(s, to, Delivery.queued, bots.now);
      }
      _boundQueue(group.id, to);
    }
  }

  /// Whether [member] is away: at work on another group's turn, not
  /// gone past [_lost] (where [_busy] gives it free again). One who is
  /// away has what a group keeps for it wait [Delivery.queued] — shown it
  /// when it is free and its turn comes ([_wake]), not interrupted there.
  bool _away(String member, String group) {
    final other = answering(member);
    if (other == null || other == group) return false;
    final since = _answering[(member, other)];
    return since != null && bots.now.difference(since) < _lost;
  }

  /// [member], shown [group]'s [seqs] in a turn of it (its own left out):
  /// each of its [Delivery.pending] among them is [Delivery.delivered]
  /// now, kept.
  void _shown(BotGroup group, String member, Iterable<int> seqs) {
    final deliveries = _deliveriesOf(group.id);
    for (final seq in seqs) {
      deliveries.move(seq, member, Delivery.delivered, bots.now);
    }
  }

  /// [member] answered in a turn told of [group]: each message of it
  /// that was shown it ([Delivery.delivered]) or whose conversation was
  /// taken from it ([Delivery.missed]) is [Delivery.read] now, kept.
  /// One it was never shown (still [Delivery.pending]) stays pending:
  /// its answer does not say it read what it never saw — the next turn
  /// shown it ([_shown]) does that. One [Delivery.read] or
  /// [Delivery.expired] stays as it is.
  void _answered(BotGroup group, String member) {
    final deliveries = _deliveriesOf(group.id);
    for (final seq in deliveries.seqs.toList()) {
      final state = deliveries.state(seq, member)?.state;
      if (state != Delivery.delivered && state != Delivery.missed) continue;
      deliveries.move(seq, member, Delivery.read, bots.now);
    }
  }

  /// [member], whose turn at [group] it was and went to another (or
  /// stopped) before it answered: every message it has not read is
  /// [Delivery.missed] for it, kept — one it was shown ([Delivery.delivered]),
  /// one still [Delivery.pending] or [Delivery.queued] for it (the turn it
  /// was written for went by it), and one [Delivery.missed] it already was
  /// (kept so, the move to itself not written). [Delivery.read] and
  /// [Delivery.expired] stay as they are; its own messages are not its
  /// recipients.
  void _missed(String group, String member) {
    final deliveries = _deliveriesOf(group);
    for (final seq in deliveries.seqs.toList()) {
      deliveries.move(seq, member, Delivery.missed, bots.now);
    }
  }

  /// [group]'s messages in its file and memory (its later in memory
  /// winning), by number.
  List<LinkGroupMessage> _allMessages(String group) {
    final bySeq = <int, LinkGroupMessage>{
      for (final message in _diskMessages(group)) message.seq: message,
      for (final message in _messages[group] ?? const <LinkGroupMessage>[])
        message.seq: message,
    };
    return bySeq.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
  }

  /// Finds [group]'s messages expired, when it starts, after its
  /// deliveries change, and as they are read: for each message it has,
  /// past [expiry] from its writing ([bots.now] more than [expiry] after
  /// its time), or for a recipient the group no longer has, each
  /// recipient still [Delivery.pending] or [Delivery.delivered] is
  /// [Delivery.expired] now, kept. Read stays read; missed stays missed.
  void _sweepId(String group) {
    final found = byId(group);
    if (found != null) _sweepExpired(found);
  }

  void _sweepExpired(BotGroup group) {
    final deliveries = _deliveriesOf(group.id);
    if (deliveries.length == 0) return;
    // Nothing waits on a turn, nothing to expire: the disk is not read.
    final anyWaiting = deliveries.seqs.any(
      (seq) => deliveries.of(seq)!.values.any((s) => waiting(s.state)),
    );
    if (!anyWaiting) return;
    final members = {for (final member in group.members) member};
    final bySeq = <int, LinkGroupMessage>{
      for (final message in _diskMessages(group.id)) message.seq: message,
      for (final message in _messages[group.id] ?? const <LinkGroupMessage>[])
        message.seq: message,
    };
    for (final seq in deliveries.seqs.toList()) {
      final message = bySeq[seq];
      if (message == null) continue;
      final past =
          expiry > Duration.zero && bots.now.difference(message.at) > expiry;
      for (final member in (deliveries.of(seq) ?? const {}).keys.toList()) {
        final state = deliveries.state(seq, member)!.state;
        if (!waiting(state)) continue;
        if (!past && members.contains(member)) continue;
        deliveries.move(seq, member, Delivery.expired, bots.now);
      }
    }
  }

  /// [group]'s deliveries down to what is bounded ([kept]): a message
  /// keeps its deliveries while its number is among the latest [kept]
  /// messages (its file's) or while any recipient's is still [waiting]
  /// (pending or delivered). Once both are past (every recipient
  /// concluded read, missed or expired, and its number past what is
  /// kept), its deliveries are dropped.
  void _pruneDeliveries(String group) {
    final deliveries = _deliveries[group];
    if (deliveries == null || deliveries.length == 0) return;
    final keep = kept < 0 ? 0 : kept;
    final bySeq = <int, LinkGroupMessage>{
      for (final message in _diskMessages(group)) message.seq: message,
      for (final message in _messages[group] ?? const <LinkGroupMessage>[])
        message.seq: message,
    };
    final numbers = bySeq.keys.toList()..sort();
    final within = keep == 0
        ? const <int>{}
        : numbers
              .skip(numbers.length > keep ? numbers.length - keep : 0)
              .toSet();
    for (final seq in deliveries.seqs.toList()) {
      if (within.contains(seq)) continue;
      final states = deliveries.of(seq)!;
      if (states.values.any((s) => waiting(s.state))) continue;
      deliveries.drop(seq);
    }
  }

  /// [member], who has [group]'s conversation, told of it: the latest
  /// messages, whose turn it is. Later, if it is at work.
  void _wake(String group, String member) {
    final found = byId(group);
    final bot = bots.byId(member);
    final room = _rooms[group];
    if (found == null ||
        bot == null ||
        room == null ||
        room.holder != member ||
        !found.members.contains(member)) {
      return;
    }
    final session = tell == null ? _sessionOf(bot) : null;
    // At work, here or elsewhere, or about to be: another has it.
    if (_busy(member, session) case final busy?) {
      return _instead(found, member, 'is $busy');
    }
    _askedEvent(
      group,
      _AskedEvent(
        at: bots.now,
        point: 'wake',
        who: '${_nameOf(member, found)} (holder, ${room.by.name})',
        by: 'waking, told (no budget step)',
        taken: false,
        count: _askedCount(group),
      ),
    );
    final messages = _messages[group] ?? const <LinkGroupMessage>[];
    final told = room.told[member] ?? 0;
    final chat = _chatIndex[group] ?? _rewriteChat(found);
    final total = chat.split;
    // What it is shown, [recent] messages at most: its queue first — the
    // messages still [Delivery.pending] or [Delivery.queued] for it
    // (backfill: [_written], [_boundQueue]; the oldest of the queue as
    // fits, the rest missed by [_boundQueue]) — then the latest in memory
    // as fit after them: with nothing queued, the latest [recent], as
    // before.
    final deliveries = _deliveriesOf(found.id);
    final queue = [
      for (final seq in deliveries.unshownSeqs(member))
        ?_message(found.id, seq),
    ];
    final picked = queue.take(recent).toList();
    final pickedSeqs = {for (final message in picked) message.seq};
    final rest = recent - picked.length;
    final latest = <LinkGroupMessage>[];
    for (var i = messages.length - 1; i >= 0 && latest.length < rest; i--) {
      final message = messages[i];
      if (pickedSeqs.contains(message.seq)) continue;
      latest.add(message);
    }
    final shown = [...picked, ...latest.reversed]
      ..sort((a, b) => a.seq.compareTo(b.seq));
    final looked = room.looked[member];
    room.told[member] = _lastSeq[group] ?? 0;
    room.looked[member] = bots.now;
    // Shown it: each of the messages it is shown, not its own, is
    // [Delivery.delivered] for it if it was [Delivery.pending] or
    // [Delivery.queued].
    _shown(found, member, [
      for (final message in shown)
        if (message.from != member) message.seq,
    ]);
    // Handovers from this one that did not go to whom it named are told
    // now, once each ([_Told]).
    final toldOut = room.take(member);
    _answering[(member, group)] = bots.now;
    room.stuck?.cancel();
    room.stuck = Timer(stuck, () {
      room.stuck = null;
      if (room.holder == member && _answering.containsKey((member, group))) {
        _instead(
          found,
          member,
          'did not answer in ${stuck.inMinutes > 0 ? '${stuck.inMinutes} minutes' : '${stuck.inSeconds} seconds'}',
        );
      }
    });
    notifyListeners();
    final user = _nameOf(linkGroupUser);
    final note = botGroupTurn(
      group: found,
      chat: chatFile(group),
      me: bot.name,
      members: [
        for (final id in found.members)
          if (id != member) ?bots.byId(id)?.name,
      ],
      user: user,
      now: botTimeOf(bots.now),
      looked: looked == null ? null : botTimeOf(looked),
      messages: [
        for (final message in shown)
          () {
            final from = chat.lines[message.seq] ?? 1;
            final to = (chat.lines[message.seq + 1] ?? total) - 1;
            return (
              heading:
                  '#${message.seq} · ${_nameOf(message.from, found)} · '
                  '${botTimeOf(message.at)}',
              lines: _lines(found, message),
              lineRange: (from, to),
              fresh: message.seq > told,
            );
          }(),
      ],
      longest: longest,
      by: switch (room.by) {
        _By.called => '$user called on you (@)',
        _By.quoted => '$user answered your message (quoted it)',
        _By.last => '$user spoke, and you were the last to speak here',
        _By.picked => '$user spoke, and no one here has yet: you start',
        _By.passed =>
          '${_nameOf(room.from ?? '', found)} handed the conversation to you'
              '${room.waitingFor.isEmpty ? '' : ' (it could not take it: it ${room.waitingFor})'}',
        _By.instead => '${room.instead}; so it is yours',
        _By.missed => room.instead,
        _By.asked =>
          '${_nameOf(room.from ?? '', found)} called on you (@) in the group',
      },
      handedOut: [for (final told in toldOut) _toldLine(told, bot.name)],
      left: room.left,
      chinese: bots.chinese,
    );
    if (tell case final tell?) return tell(group, member, note);
    session!.send(ComposerMessage(text: botEventMessage(note)));
  }

  /// What [member] who passed it on is told, in its next turn at the group,
  /// of a handover that did not go to whom it named ([_Told]): that the one
  /// it named did not take it, and why; and where it went.
  String _toldLine(_Told told, String me) {
    final went = told.where.isNotEmpty
        ? told.where
        : told.to == me
        ? 'it came back to you'
        : 'it went to ${told.to} instead';
    return 'You handed the conversation to ${told.meant}, but they did not '
        'take it (they ${told.why}); $went.';
  }

  /// The group [member] is answering now, if it is: the latest told,
  /// if more than one.
  String? answering(String member) {
    String? found;
    for (final key in _answering.keys) {
      if (key.$1 == member) found = key.$2;
    }
    return found;
  }

  /// Where [member] is at work, if it is, or about to be: none if free.
  String? _busy(String member, [ChatSession? session]) {
    final other = answering(member);
    final since = other == null ? null : _answering[(member, other)];
    final where = other == null
        ? 'busy in their chat with ${_nameOf(linkGroupUser)}'
        : 'busy in "${byId(other)?.name ?? other}"';
    if (session != null && (session.isStreaming || !session.canSend)) {
      return where;
    }
    if (other != null && since != null && bots.now.difference(since) < _lost) {
      return where;
    }
    return null;
  }

  /// [member] cannot take [group]'s conversation ([why]): it goes to one
  /// of the others who is free, not the one who passed it if another is,
  /// told why. With none free, it stays with the one who has it, tried
  /// again once one of them is done ([_caughtUp]); with no passes left,
  /// it stops, said why. One gone from the group is not missed for it
  /// ([missed] false: its [Delivery.expired] already says it).
  void _instead(
    BotGroup group,
    String member,
    String why, {
    bool missed = true,
  }) {
    final room = _room(group.id);
    if (room.holder != member) return;
    final who = _nameOf(member, group);
    final meant = switch (room.by) {
      _By.called => '${_nameOf(linkGroupUser)} called on $who',
      _By.passed => '${_nameOf(room.from ?? '', group)} passed it to $who',
      _By.asked => '${_nameOf(room.from ?? '', group)} called on $who (@)',
      _ => 'it was $who\'s turn',
    };
    final free = [
      for (final id in group.members)
        if (id != member && bots.byId(id) != null)
          if (_busy(id, tell == null ? _sessionOf(bots.byId(id)!) : null) ==
              null)
            id,
    ];
    final others = [
      for (final id in free)
        if (id != room.from) id,
    ];
    final pick = others.isNotEmpty ? others : free;
    final away = _away(member, group.id);
    if (pick.isEmpty || room.left <= 0) {
      if (room.left <= 0) {
        _askedEvent(
          group.id,
          _AskedEvent(
            at: bots.now,
            point: 'instead',
            who: '${_nameOf(member, group)} ($why)',
            by: 'no passes left, turn stops',
            taken: false,
            count: _askedCount(group.id),
          ),
        );
        room
          ..holder = null
          ..stuck?.cancel()
          ..stuck = null
          ..instead = '$meant, but $who $why; with no passes left, it stops';
        // The turn stopped with it: what was to be awaited by a bot @ is
        // gone with it.
        _dropWanted(room);
        // The turn stopped with it: what it was to be told is missed for
        // it (nothing more comes to it), as is what was queued for anyone
        // here (no passes left: no turn is forced for it).
        if (missed) _missed(group.id, member);
        _stopQueued(group);
        // Its pass did not reach whom it passed it to, and stops: the one
        // who passed it is told.
        _tellPassed(
          group,
          room,
          member,
          why: why,
          to: null,
          where: 'with no passes left, it stopped (no one took it)',
          key: room.awaiting ?? '${room.seq ?? 0}|$member',
        );
        room.awaiting = null;
        // Said in the group, for the user to see: no one is told after.
        _add(
          group,
          LinkGroupMessage(
            seq: _nextSeq(group.id),
            at: bots.now,
            from: linkGroupApp,
            text: room.instead,
          ),
        );
        return notifyListeners();
      }
      room
        ..stuck?.cancel()
        ..stuck = null
        ..instead =
            '$meant, but $who $why; no one else is free, so $who keeps it';
      _askedEvent(
        group.id,
        _AskedEvent(
          at: bots.now,
          point: 'instead',
          who: '${_nameOf(member, group)} ($why)',
          by: 'no one free, kept; holder kept, no budget check',
          taken: false,
          count: _askedCount(group.id),
        ),
      );
      // It keeps it: the turn is waited on, not missed (it is told once
      // free, [_caughtUp]); the one who passed it is told why when it is
      // told again ([room.waitingFor]), and told of it once it is here
      // again ([_Told]). What it has not been shown waits in its queue
      // while it is away (at work on another group) and is not gone from
      // the group (missed:false, [_botsChanged]: gone is expired, not
      // queued); nothing is missed here.
      if (missed && away) _queuedOrMissed(group, member, away);
      room.waitingFor = why;
      _tellPassed(
        group,
        room,
        member,
        why: why,
        to: null,
        where: 'no one else is free, so ${_nameOf(member, group)} keeps it',
        key: room.awaiting ?? '${room.seq ?? 0}|$member',
      );
      return notifyListeners();
    }
    // The conversation gone to another, before it answered: what it was
    // told and has not read is [Delivery.missed] for it — unless it is
    // away (at work on another group: the turn it is in comes first),
    // then it waits in its queue for when it is free, missed only if it
    // is not (gone past [_lost], [_queuedOrMissed]).
    room
      ..holder = null
      ..stuck?.cancel()
      ..stuck = null
      ..waitingFor = '';
    room
      ..left -= 1
      ..instead = '$meant, but $who $why';
    // Gone from the group (missed false, [_botsChanged]): its deliveries
    // are expired already, not missed nor queued.
    if (missed) _queuedOrMissed(group, member, away);
    final to = pick[random.nextInt(pick.length)];
    _askedEvent(
      group.id,
      _AskedEvent(
        at: bots.now,
        point: 'instead',
        who: '${_nameOf(member, group)} ($why) -> ${_nameOf(to, group)}',
        by: 'moved to a free member',
        taken: false,
        count: _askedCount(group.id),
      ),
    );
    // It was passed to whom it could not go to, and goes to another: the
    // one who passed it is told of it on its next turn here, once for that
    // member in the handover; and of what becomes of the handover after
    // ([room.awaiting]).
    room.awaiting ??= '${room.seq ?? 0}|$member';
    _tellPassed(
      group,
      room,
      member,
      why: why,
      to: to,
      key: '${room.seq ?? 0}|$member',
    );
    _give(group, to, by: _By.instead, from: room.from);
  }

  /// [member] named by the one who passed it [room] ([room.by] [_By.passed]
  /// or [_By.instead], from someone) to take it, which could not ([why]): the
  /// one who passed it is told, on its next turn in the group, that [member]
  /// did not take it and it went to [to], or (none, [where] says what became
  /// of it). Told once for [member] in the handover ([key]).
  void _tellPassed(
    BotGroup group,
    _Room room,
    String member, {
    required String why,
    required String? to,
    String where = '',
    required String key,
  }) {
    if (room.by != _By.passed && room.by != _By.instead) return;
    final from = room.from;
    if (from == null) return;
    room.tell(from, key, (
      meant: _nameOf(member, group),
      why: why,
      to: to == null ? null : _nameOf(to, group),
      where: where,
    ));
  }

  /// [member]'s unshown messages of [group]: [Delivery.missed], or
  /// [Delivery.queued] when it is [away] (at work on another group, not
  /// gone past [_lost]) — it is given another go when free; bounded by
  /// [queueLimit]. Missed, not dropped as if shown.
  void _queuedOrMissed(BotGroup group, String member, bool away) {
    final deliveries = _deliveriesOf(group.id);
    if (!away) {
      _missed(group.id, member);
      return;
    }
    for (final seq in deliveries.seqs.toList()) {
      final state = deliveries.state(seq, member)?.state;
      if (state != null && unshown(state)) {
        deliveries.move(seq, member, Delivery.queued, bots.now);
      }
    }
    _boundQueue(group.id, member);
  }

  /// [member] says [text] to [group], of itself (not answering it): a bot's
  /// message, there for whoever has the conversation next. Not the group
  /// it is answering: that is its reply's, in its turn.
  ///
  /// Its recipients' deliveries are written for it ([_written]): each
  /// member it is not the sender of has it [Delivery.pending] while idle
  /// (shown in its next turn here, [_wake]), [Delivery.queued] while busy
  /// (answering a turn, here or elsewhere within [_lost] — not
  /// interrupted there, shown when free and its turn comes), or
  /// [Delivery.missed] if lost (silent past [_lost]).
  LinkGroupMessage say(
    String group,
    String member,
    String text, {
    List<ImageAttachment> images = const [],
  }) {
    final found = byId(group);
    if (found == null || !found.members.contains(member)) {
      throw StateError('Not in the group $group');
    }
    if (_answering.containsKey((member, group))) {
      throw StateError(
        'You are answering this group now: say it in your reply, in '
        '<bot_say>, not with this tool.',
      );
    }
    // Its words as plain words: no bot tag, nor a placeholder for keeping
    // quiet, is a message.
    final said = ChatCodec.stripBotTags(text);
    if (said.isEmpty && images.isEmpty && text.trim().isNotEmpty) {
      throw StateError(
        'Nothing to send: write nothing instead of a placeholder for '
        'keeping quiet.',
      );
    }
    final seq = _nextSeq(group);
    final message = LinkGroupMessage(
      seq: seq,
      at: bots.now,
      from: member,
      text: said.isEmpty
          ? ''
          : '<${ChatCodec.botSayTag}>$said</${ChatCodec.botSayTag}>',
      images: _keepImages(group, seq, images),
    );
    _add(found, message);
    _written(found, member, seq);
    // Calling on (@) another of the group's members hands the
    // conversation to it ([_asked]).
    final others = [
      for (final id in found.members)
        if (id != member) id,
    ];
    final called = _called(said, others);
    if (called != null) _asked(found, member, called, message);
    return message;
  }

  /// [member] says [text] to [group], as [say], and its [seq] is given
  /// with each recipient's delivery as it is now — the receipt the sender
  /// is told: [Delivery.pending] for one idle, [Delivery.queued] for one
  /// busy (answering a turn, here or elsewhere within [_lost]),
  /// [Delivery.missed] for one lost (silent past [_lost]) or over
  /// [queueLimit]; none for the sender itself.
  ({LinkGroupMessage message, Map<String, DeliveryState> recipients})
  sayAndReceipt(
    String groupId,
    String member,
    String text, {
    List<ImageAttachment> images = const [],
  }) {
    final message = say(groupId, member, text, images: images);
    return (
      message: message,
      recipients: _handed(groupId, message.seq, recipient: member).recipients,
    );
  }

  /// What became of [message]'s calling on (@) another member of [group]
  /// (its sender [member]'s): none, none of the others is called on
  /// there; else whom it called on and [why] the turn went or did not
  /// ([Ask.why]: called now, waits for the turn to end, no passes left,
  /// no longer in the group...).
  ({String member, String why})? handover(
    String group,
    String member,
    LinkGroupMessage message,
  ) {
    final found = byId(group);
    if (found == null || !found.members.contains(member)) return null;
    final ask = _hold(found, member, message);
    return ask == null ? null : (member: ask.member, why: ask.why);
  }

  /// Under test: where what a bot is told goes, in place of its
  /// conversation.
  @visibleForTesting
  void Function(String group, String member, String note)? tell;

  /// [member]'s turn in [group] done: what it said sent to the group, if
  /// anything; the conversation passed to [next] (a name), if it named one
  /// of the others and it may still go; else it stops. The user having
  /// spoken meanwhile, it goes as when they spoke.
  @visibleForTesting
  void turnEnded(
    String group,
    String member,
    String reply, {
    List<ImageAttachment> images = const [],
    String? next,
    bool failed = false,
  }) {
    final found = byId(group);
    if (found == null || !found.members.contains(member)) {
      // No turn of its here is ending: its pictures for it do not linger.
      if (_answering.containsKey((member, group))) {
        _webPictures.remove(member);
      }
      return;
    }
    final room = _room(group);
    if (room.holder == member) {
      room.stuck?.cancel();
      room.stuck = null;
    }
    _answering.remove((member, group));
    // It answered the group: what it was told of it, and had not read,
    // is [Delivery.read] for it, as is anything new since it was told.
    _answered(found, member);
    // With those it sent from files or the web meanwhile.
    images = [...images, ...?_webPictures.remove(member)];
    reply = ChatCodec.sanitizeBotReply(reply, finalReply: true);
    // The reply's message in the group (when there is one): a bot @ in it
    // calls on another member, as in [say].
    LinkGroupMessage? posted;
    if (reply.isNotEmpty || images.isNotEmpty) {
      final seq = _nextSeq(group);
      posted = LinkGroupMessage(
        seq: seq,
        at: bots.now,
        from: member,
        text: reply,
        images: _keepImages(group, seq, images),
      );
      _add(found, posted);
    }
    // Whether this turn's end went to someone else (without a bot @).
    var handed = false;
    if (room.holder == member && failed && !room.again) {
      _instead(found, member, 'ran into an error');
      handed = true;
    } else if (room.holder == member) {
      room.holder = null;
      final named = next?.trim().replaceFirst(RegExp('^@'), '') ?? '';
      final to = named.isEmpty ? null : _memberNamed(found, member, named);
      // Whom it named not there (not the user, nor itself): it picks
      // again, told who is.
      final missed =
          to == null &&
          named.isNotEmpty &&
          !_sameName(named, _nameOf(linkGroupUser)) &&
          !_sameName(named, _nameOf(member, found));
      if (room.again) {
        room.again = false;
        final said = _lastMine(group);
        if (said != _none) _start(found, said);
        handed = true;
      } else if (to != null && room.left > 0) {
        // Its own bot_next first: a bot @ waited for it is dropped, but it
        // was a bot @ all the same: counted once against the budget
        // ([_askedTaken]), and the turn still goes where the bot_next
        // named ([_By.passed], one pass). Spent, it is not counted and
        // the bot_next still wins.
        final dropped = room.wanted;
        final droppedFrom = room.wantedFrom;
        _dropWanted(room);
        var counted = false;
        if (dropped != null) {
          counted = _askedTaken(group);
          _askedEvent(
            group,
            _AskedEvent(
              at: bots.now,
              point: 'turnEnded-next',
              who:
                  '${_nameOf(droppedFrom ?? '', found)} -> '
                  '${_nameOf(dropped, found)} (dropped); turn to '
                  '${_nameOf(to, found)}',
              by: counted
                  ? 'bot_next took it, awaited @ dropped but counted'
                  : 'bot_next took it, awaited @ dropped, budget spent',
              taken: counted,
              count: _askedCount(group),
            ),
          );
        }
        room.left -= 1;
        _give(found, to, by: _By.passed, from: member);
        handed = true;
      } else if (missed && room.left > 0) {
        room.left -= 1;
        final others = [
          for (final id in found.members)
            if (id != member) _nameOf(id, found),
        ];
        room.instead =
            'you wrote <${ChatCodec.botNextTag}>$named</${ChatCodec.botNextTag}>, '
            'but there is no $named in this group, so it reached no one. '
            'You have spoken already: say nothing more unless you want to. '
            'Hand it to one of ${others.join(', ')} if they should answer '
            'now, or to no one';
        _give(found, member, by: _By.missed, from: member);
        handed = true;
      } else if (room.holder == null &&
          !room.again &&
          room.wanted != null &&
          room.left > 0) {
        // A bot @ here while it was taken: it goes to whom it called on,
        // against the budget as any bot @ relay ([_askedTaken]). With the
        // budget spent it is not refused: it stays awaited and the window
        // timer goes on waiting ([_askedFrees], [_askDue]), as with no
        // holder.
        final wanted = room.wanted!;
        final from = room.wantedFrom!;
        final gone =
            !found.members.contains(wanted) || bots.byId(wanted) == null;
        final counted = !gone && _askedTaken(group);
        if (gone || counted) {
          _dropWanted(room);
          _askedEvent(
            group,
            _AskedEvent(
              at: bots.now,
              point: 'turnEnded-pending',
              who: '${_nameOf(from, found)} -> ${_nameOf(wanted, found)}',
              by: counted
                  ? 'turn ended, awaited @ given'
                  : 'turn ended, awaited @ refused or gone',
              taken: counted,
              count: _askedCount(group),
            ),
          );
          if (counted) {
            room.left -= 1;
            _give(found, wanted, by: _By.asked, from: from);
          } else {
            _stopQueued(found);
          }
        } else {
          // Budget spent: kept, and given when the window has moved on.
          final frees = _askedFrees(group);
          _askedEvent(
            group,
            _AskedEvent(
              at: bots.now,
              point: 'turnEnded-pending',
              who: '${_nameOf(from, found)} -> ${_nameOf(wanted, found)}',
              by: 'turn ended, budget spent, kept for the window to free',
              taken: false,
              count: _askedCount(group),
            ),
          );
          // A window that frees nothing is not armed: it would only spin.
          if (frees > Duration.zero) {
            room.asked?.cancel();
            room.asked = Timer(frees, () {
              room.asked = null;
              _askDue(group);
            });
          }
        }
        handed = true;
      } else if (room.holder == null && !room.again) {
        // No next, or passes spent: the turn stops, and what was queued
        // for anyone in it is not shown by forcing a turn ([_stopQueued]).
        _dropWanted(room);
        _stopQueued(found);
      }
    }
    // A bot @ in its reply (what it said in the group): the turn goes to
    // whom it called on ([_asked]) — unless the user came first, or the
    // turn ended by a pass to another, or it failed, or it is the answer
    // to a bot @ (that turn handed on already).
    if (!failed &&
        !handed &&
        room.holder == null &&
        posted != null &&
        !room.again &&
        room.wanted == null) {
      // What it said in the group (its own tags' words only: a name in a
      // <bot_next> is a handoff, not a @).
      final words = [
        for (final (:tag, :text, ref: _) in ChatCodec.botPartsOf(posted.text))
          if (tag == ChatCodec.botSayTag || tag == ChatCodec.botNarrateTag)
            text,
      ].join('\n');
      final called = _called(words, [
        for (final id in found.members)
          if (id != member && bots.byId(id) != null) id,
      ]);
      if (called != null) _asked(found, member, called, posted);
    }
    notifyListeners();
    _caughtUp(member);
  }

  /// [group]'s turn stopped (no holder): what is [Delivery.queued] for
  /// any of its members is [Delivery.missed] — kept, not shown by a turn
  /// forced for it. A later turn shown it makes it [Delivery.delivered]
  /// again ([DeliveryState.canMoveTo]).
  void _stopQueued(BotGroup group) {
    final room = _rooms[group.id];
    if (room != null && room.holder != null) return;
    final deliveries = _deliveries[group.id];
    if (deliveries == null) return;
    for (final seq in deliveries.seqs.toList()) {
      final states = (deliveries.of(seq) ?? const <String, DeliveryState>{})
          .entries
          .toList();
      for (final MapEntry(key: member, value: state) in states) {
        if (state.state != Delivery.queued) continue;
        deliveries.move(seq, member, Delivery.missed, bots.now);
      }
    }
  }

  /// The member of [group] other than [member] that [name] names: by its
  /// name; else by it without what is in brackets ("小包" for "小包（私人
  /// 助理）"), or as the start of one name only.
  String? _memberNamed(BotGroup group, String member, String name) {
    final others = [
      for (final id in group.members)
        if (id != member) (id: id, name: _nameOf(id, group)),
    ];
    for (final other in others) {
      if (other.name == name) return other.id;
    }
    final bare = [
      for (final other in others)
        if (_sameName(other.name, name)) other.id,
    ];
    if (bare.length == 1) return bare.single;
    final starting = [
      for (final other in others)
        if (other.name.startsWith(name) || name.startsWith(other.name))
          other.id,
    ];
    return starting.length == 1 ? starting.single : null;
  }

  /// Whether [a] and [b] are one name, what is in brackets aside.
  static bool _sameName(String a, String b) => _bare(a) == _bare(b);

  static String _bare(String name) =>
      name.replaceAll(RegExp(r'[（(][^）)]*[）)]'), '').trim();

  static final _none = LinkGroupMessage(
    seq: 0,
    at: DateTime(0),
    from: linkGroupUser,
  );

  /// [member]'s turn done: its reply to the group it was told of, if it
  /// was, and whom it passed the conversation to; then a group's it has
  /// that waited for it, told it.
  void _turnEnded(String member, ChatSession session) {
    if (_disposed || session.isStreaming) return;
    if (answering(member) case final group?) {
      final items = [
        for (var i = 0; i < session.itemCount; i++) session.itemAt(i),
      ];
      turnEnded(
        group,
        member,
        replyTo(items, group),
        images: picturesTo(items, group),
        next: nextTo(items, group),
        failed: failedIn(items, group),
      );
    } else {
      // A turn of a group's is not ending as one: its pictures do not
      // linger for the next.
      _webPictures.remove(member);
    }
    _caughtUp(member);
  }

  /// [member] free: told of a group's conversation it has, that waited;
  /// not before its time ([_Room.waiting]). What is [Delivery.queued] for
  /// it there is shown it then ([_wake] marks it [Delivery.delivered]).
  /// A group whose turn went to another (or stopped) does not wake it:
  /// nothing here gives it the conversation again (the passes [`passes`]
  /// hold), so what was queued for it is [Delivery.missed] ([_stopQueued]
  /// at the stop), never a turn forced for it.
  void _caughtUp(String member) {
    for (final group in [..._groups]) {
      if (answering(member) != null) return;
      final room = _rooms[group.id];
      if (room?.holder == member && room?.waiting == null) {
        _askedEvent(
          group.id,
          _AskedEvent(
            at: bots.now,
            point: 'caughtUp',
            who: 'free, ${_nameOf(member, group)}',
            by: 'holder waiting, waking (budget not checked)',
            taken: false,
            count: _askedCount(group.id),
          ),
        );
        _wake(group.id, member);
      }
    }
  }
}

/// How one came to have a group's conversation.
enum _By {
  called,
  quoted,
  last,
  picked,
  passed,
  instead,

  /// Its own again: whom it named is not in the group ([_Room.instead]).
  missed,

  /// A bot in the group called on (@) it: a bot @ ([_asked]).
  asked,
}

/// A handover from one member to another that did not go to whom it named
/// (that one could not take it, [BotGroups._instead]): [meant], which did
/// not take it and why; where it went ([to], by name; when [where] is not
/// empty it says what became of it instead). The one who passed it is told
/// of it once, on its next turn in the group ([BotGroups._wake]).
typedef _Told = ({String meant, String why, String? to, String where});

/// Where a group's conversation is: who has it, and what each was told.
class _Room {
  /// Who has it, how it came to them ([from]: who passed it), and how many
  /// times it may still be passed.
  String? holder;
  _By by = _By.picked;
  String? from;
  int left = 0;

  /// The message of the user's the passes of this relay count from ([seq]):
  /// what the one who was handed it was shown, and its handover, are of
  /// that message.
  int? seq;

  /// Whom the one who has it named that could not take it, and why.
  String waitingFor = '';

  /// The handover ([_Room.awaiting]) still to be given to whom it went to
  /// (none till it is): its key 'seq|to', so what becomes of it is told of
  /// the one who passed it once, whatever becomes of it.
  String? awaiting;

  /// The user spoke while the one who has it was at work on it.
  bool again = false;

  /// Who a bot in the group called on (@) while the turn could not go to
  /// it (another holds it, or it is within [BotGroups.askedGap] of the
  /// last bot @): the latest only. Taken when the turn ends ([turnEnded])
  /// or the gap is past ([_askDue]).
  String? wanted;
  String? wantedFrom;
  int? wantedSeq;

  /// Till [wanted] may go at once: past the gap of a bot @ here.
  Timer? asked;

  /// Why it went to whom it did, not to whom it was meant for.
  String instead = '';

  /// Handovers from a member that did not go to whom it named ([_Told]),
  /// each told once, on its next turn in the group ([BotGroups._wake]),
  /// then gone: by member, and which handovers ([key]) were told.
  final Map<String, Map<String, _Told>> toldOut = {};

  /// Tells [from] of a handover ([told]) the member it named ([key]) did not
  /// take, once for that member: false for one already told of it. What
  /// becomes of the handover after is told too (the member it went to
  /// cannot take it either, or no passes are left), each one among them
  /// once.
  bool tell(String from, String key, _Told told) {
    final seen = toldOut[from] ??= {};
    if (seen.containsKey(key)) return false;
    seen[key] = told;
    return true;
  }

  /// The handovers [member] was to be told of, gone.
  List<_Told> take(String member) {
    final seen = toldOut.remove(member);
    return seen == null ? const [] : seen.values.toList();
  }

  /// Past it, the one who has it took too long: another has it.
  Timer? stuck;

  /// Till it, the one who has it waits ([BotGroup.gap]) before it is told.
  Timer? waiting;

  /// The number of the latest message each was shown as new.
  final Map<String, int> told = {};

  /// When each last looked at the group, this run.
  final Map<String, DateTime> looked = {};

  void forget(String member) {
    told.remove(member);
    looked.remove(member);
    if (wanted == member) {
      wanted = null;
      wantedFrom = null;
      wantedSeq = null;
      asked?.cancel();
      asked = null;
    }
    if (holder == member) {
      holder = null;
      stuck?.cancel();
      waiting?.cancel();
      if (wanted != null) {
        wanted = null;
        wantedFrom = null;
        wantedSeq = null;
        asked?.cancel();
        asked = null;
      }
    }
  }
}

/// A bot @ [group]'s conversation: whom it was called on ([member]), by
/// [from], in the message [seq]; whether it [why] may go to it now.
typedef Ask = ({String group, String member, String from, int seq, String why});

/// One recorded event of a group's bot @ budget, for
/// [BotGroups.askedDiagnostics]: [point] is the wake-related place it
/// happened at, [who] triggered it (a bot's message, the user, a timer or
/// a turn ending), [by] the path or branch taken, [taken] whether the
/// budget counted it, and [count] how many starts were in the window
/// just after (or, for a look, at the time).
class _AskedEvent {
  const _AskedEvent({
    required this.at,
    required this.point,
    required this.who,
    required this.by,
    required this.taken,
    required this.count,
  });

  final DateTime at;
  final String point;
  final String who;
  final String by;
  final bool taken;
  final int count;

  /// One line of the event as [BotGroups.askedDiagnostics] and the event
  /// log show it: the time ([time]), the point, who, the branch, whether
  /// it was counted and how many starts the window held.
  String line(String Function(DateTime) time) =>
      '${time(at)} [$point] $who -> $by, '
      '${taken ? 'counted' : 'not counted'}, $count in window';
}

/// Where a group's messages are in its chat, for those kept in memory:
/// the line each starts at by its number, where its next is added, and
/// where its end is ([split]: the chat split at its newlines). Taken
/// when the chat is written whole, moved past each message appended
/// to it.
class _ChatIndex {
  _ChatIndex(this.name) : split = '# $name\n'.split('\n').length;

  /// The name its chat's first line has: another, and the chat is
  /// written whole again.
  final String name;

  /// The line each kept message's heading starts at, by its number,
  /// counted as when the chat is written whole.
  final Map<int, int> lines = {};

  /// What its chat is made of so far, in entries: its name line and the
  /// blank after it, then each message, its lines and a blank.
  int elements = 2;

  /// Its chat split at its newlines, so far.
  int split;
}

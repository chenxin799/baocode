import 'dart:convert';
import 'dart:io';

import 'package:bao_link/bao_link.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_translator.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/link/chat_codec.dart';
import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show FakeCli;

/// Offline replay of sanitized control-plane sessions.
///
/// The fixtures below stand in for recorded `stream_event` / `assistant`
/// / `user` / `result` JSONL (paths and account details already washed
/// out). They drive [ClaudeTranslator] directly, and — for the plain
/// reply — [FakeCli] with [WorkspaceBridge] and [LinkSessionMirror] end
/// to end, with zero API calls.
void main() {
  test('a plain reply replays to the same final item', () {
    final first = replayControl(controlEntries(replayFixture('plain')));
    final second = replayControl(controlEntries(replayFixture('plain')));
    final texts = [
      for (final item in first.items.values)
        if (item is AssistantTextItem) item,
    ];
    final reply = texts.singleWhere((t) => t.raw == 'Hello there.');
    expect(reply.finalReply, isTrue);
    expect(
      [for (final item in first.items.values) item]
          .whereType<UserMessageItem>()
          .single
          .text,
      'Say hello',
    );
    expect(shown(first.items), shown(second.items));
  });

  test('a tool call replays to a read card and a final reply', () {
    final replayed = replayControl(controlEntries(replayFixture('tool')));
    final calls = [
      for (final item in replayed.items.values)
        if (item is ToolCallItem) item,
    ];
    final read = calls.singleWhere((c) => c.kind == ToolKind.read);
    expect(read.kind, ToolKind.read);
    expect(read.target, 'main.dart');
    expect(read.status, ToolStatus.succeeded);
    final reply = [
      for (final item in replayed.items.values)
        if (item is AssistantTextItem) item,
    ].singleWhere((t) => t.raw == 'Here it is.');
    expect(reply.finalReply, isTrue);
    // What the phone mirrors is stable: the same digest twice.
    final again = replayControl(controlEntries(replayFixture('tool')));
    expect(shown(replayed.items), shown(again.items));
    for (final item in replayed.items.values) {
      final wire = ChatCodec.encode(item);
      expect(linkDigest(wire), linkDigest(shownOne(again, item)));
      expect(
        ChatCodec.decode(wire).runtimeType,
        item.runtimeType,
      );
    }
  });

  test('an interrupted turn replays on to the next prompt', () {
    final replayed = replayControl(
      controlEntries(replayFixture('interrupt')),
    );
    final prompts = [
      for (final item in replayed.items.values)
        if (item is UserMessageItem) item.text,
    ];
    expect(prompts, containsAll(['Do it', 'Go on']));
    final reply = [
      for (final item in replayed.items.values)
        if (item is AssistantTextItem) item,
    ].singleWhere((t) => t.raw == 'Done.');
    expect(reply.finalReply, isTrue);
    final again = replayControl(
      controlEntries(replayFixture('interrupt')),
    );
    expect(shown(replayed.items), shown(again.items));
  });

  test('streamed replay reaches the phone mirror whole', () async {
    late FakeCli cli;
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      icon: Icons.auto_awesome_rounded,
      description: '',
      create: (context) => ClaudeCodeKernel(
        descriptor,
        context,
        start: (_) async => cli = FakeCli(),
      ),
    );
    final workspace = Workspace(
      projects: const [Project('p', '/p')],
      kernels: [descriptor],
    );
    addTearDown(workspace.dispose);
    final thread = workspace.startAgent(workspace.projects.first);
    thread.session.attach();
    await pumpEventQueue();
    final id = WorkspaceBridge.idOf(thread);
    final (phone, desktop) = await peers();
    final bridge = WorkspaceBridge(
      workspace: workspace,
      peer: desktop,
      device: () =>
          const DeviceInfo(name: 'Mac', kind: 'mac', system: 'macOS'),
      throttle: const Duration(milliseconds: 10),
    )..start();
    addTearDown(bridge.dispose);
    final mirror = LinkSessionMirror()
      ..opened(
        jsonDecode(
          jsonEncode(await bridge.handle(LinkMethods.open, {
                'session': id,
              })),
        ) as Map<String, Object?>,
      );
    final wire = <Map<String, Object?>>[];
    final sub = phone.events
        .where((e) => e.name == LinkEvents.session)
        .listen((e) => wire.add(e.data! as Map<String, Object?>));
    addTearDown(sub.cancel);
    await bridge.handle(LinkMethods.send, {
      'session': id,
      'text': 'Say hello',
    });
    await settle();
    for (final entry in controlEntries(replayFixture('plain'))) {
      if (entry['type'] != 'stream_event') continue;
      cli.push({
        'type': 'stream_event',
        'event': entry['event'],
      });
      await settle();
    }
    cli.push({'type': 'result', 'is_error': false});
    await settle();

    final whole = [for (final update in wire) mirror.apply(update)];
    expect(whole, everyElement(isNotNull));
    expect(wire.where((w) => w['append'] != null), isNotEmpty);
    final fresh =
        (await bridge.handle(LinkMethods.open, {'session': id}))!
            as Map<String, Object?>;
    final last = whole.last!;
    expect(last['count'], fresh['count']);
    final items = last['items']! as List;
    expect(
      jsonEncode(items),
      jsonEncode(
        (fresh['items'] as List).sublist(
          (fresh['count'] as int) - items.length,
        ),
      ),
    );
    expect(jsonEncode(fresh['items']), contains('Hello there.'));
  });
}

/// One JSON object a line of recorded control-plane JSONL.
List<Map<String, Object?>> controlEntries(String jsonl) => [
  for (final line in jsonl.split('\n'))
    if (line.trim().isNotEmpty)
      (jsonDecode(line) as Map).cast<String, Object?>(),
];

/// [entries] fed to a translator as a kept session: the events it
/// told and the items they leave, keyed by id.
({List<KernelEvent> events, Map<String, ChatItem> items}) replayControl(
  List<Map<String, Object?>> entries,
) {
  final events = <KernelEvent>[];
  var seq = 0;
  final translator = ClaudeTranslator(
    emit: events.add,
    nextSeq: () => ++seq,
  )..replaying = true;
  for (final entry in entries) {
    translator.translate(entry);
  }
  translator.endReplay();
  final items = <String, ChatItem>{};
  for (final event in events) {
    switch (event) {
      case ItemUpserted(:final id, :final item):
        items[id] = item;
      case ItemCompleted(:final id, :final item):
        if (item != null) items[id] = item;
      case ItemRemoved(:final id):
        items.remove(id);
      default:
    }
  }
  return (events: events, items: items);
}

/// [items] as the phone would see them, keyed by id.
String shown(Map<String, ChatItem> items) => jsonEncode({
  for (final entry in items.entries) entry.key: ChatCodec.encode(
    entry.value,
  ),
});

/// [item]'s wire form in [replayed], by matching runtime type and text.
Map<String, Object?> shownOne(
  ({List<KernelEvent> events, Map<String, ChatItem> items}) replayed,
  ChatItem item,
) {
  final match = replayed.items.values.firstWhere(
    (other) =>
        other.runtimeType == item.runtimeType &&
        jsonEncode(ChatCodec.encode(other)) ==
            jsonEncode(ChatCodec.encode(item)),
  );
  return ChatCodec.encode(match);
}

Future<void> settle() async {
  await Future<void>.delayed(const Duration(milliseconds: 60));
  await pumpEventQueue();
}

/// A phone's end and a desktop's, connected.
Future<(LinkPeer, LinkPeer)> peers() async {
  final (a, b) = MemoryLinkConnection.pair(
    a: LinkIdentity.generate().id,
    b: LinkIdentity.generate().id,
  );
  final accepted = LinkPeer.accept(b);
  final connected = await LinkPeer.connect(a);
  return (connected, await accepted);
}

/// A recorded control-plane session, washed of secrets: `plain` is a
/// text turn, `tool` a read call with its result, `interrupt` a turn
/// the user stopped and the prompt after it.
String replayFixture(String name) => File(
  'test/fixtures/claude_code/replay_$name.jsonl',
).readAsStringSync();

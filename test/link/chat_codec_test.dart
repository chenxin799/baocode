import 'dart:convert';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/todo_board.dart';
import 'package:baocode/link/chat_codec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ToolCallItem roundTrip(ToolCallItem item) =>
      ChatCodec.decode(jsonDecode(jsonEncode(ChatCodec.encode(item))))!
          as ToolCallItem;

  final picture = ImageAttachment(
    bytes: Uint8List.fromList([1, 2, 3]),
    mediaType: 'image/png',
    name: 'cat.png',
  );

  test('a plan reaches the phone as the desktop reads it', () {
    final sent = <ToolCallItem>[
      const ToolCallItem(
        kind: ToolKind.todo,
        tool: 'TaskCreate',
        target: 'Ship it',
        input: {'subject': 'Ship it', 'description': 'not sent'},
        output: 'Task #1 created successfully: Ship it',
      ),
      const ToolCallItem(
        kind: ToolKind.todo,
        tool: 'TaskCreate',
        target: 'Tag it',
        input: {'subject': 'Tag it'},
        output: 'Task #2 created successfully: Tag it',
      ),
      const ToolCallItem(
        kind: ToolKind.todo,
        tool: 'TaskUpdate',
        target: 'Ship it',
        input: {'taskId': '1', 'status': 'completed'},
        output: 'Updated task #1 status',
      ),
    ];
    final received = [for (final item in sent) roundTrip(item)];
    expect(received.last.input, {'taskId': '1', 'status': 'completed'});
    for (final items in [sent, received]) {
      final board = todoBoardOf(items.length, (i) => items[i], running: true)!;
      expect(board.items, [
        (content: 'Ship it', status: 'completed'),
        (content: 'Tag it', status: 'pending'),
      ]);
    }
  });

  test('a tool\'s pictures go to the phone', () {
    final made = roundTrip(
      ToolCallItem(kind: ToolKind.image, target: 'a cat', images: [picture]),
    );
    expect(made.kind, ToolKind.image);
    expect(made.images.single.bytes, [1, 2, 3]);
    expect(made.images.single.name, 'cat.png');
    // A failed call's do not.
    expect(
      roundTrip(
        ToolCallItem(
          kind: ToolKind.image,
          target: 'a cat',
          status: ToolStatus.failed,
          images: [picture],
        ),
      ).images,
      isEmpty,
    );
  });

  test('pictures under way go with how many and of what shape', () {
    final making = ToolCallItem(
      kind: ToolKind.image,
      target: 'a cat',
      status: ToolStatus.running,
      input: const {
        'prompt': 'a cat on a mat',
        'count': 9,
        'size': '1536x1024',
        'model': '@openai/gpt-image-2',
      },
    );
    expect(ChatCodec.encode(making)['making'], {
      'count': 4,
      'size': '1536x1024',
    });
    // Not the prompt: the step's line says it.
    expect(roundTrip(making).input, {
      'prompt': '',
      'count': 4,
      'size': '1536x1024',
    });
    // Before its input has come: nothing yet.
    expect(
      ChatCodec.encode(
        const ToolCallItem(
          kind: ToolKind.image,
          target: '',
          status: ToolStatus.running,
        ),
      ),
      isNot(contains('making')),
    );
  });

  test('a browser\'s action and a turn\'s spending go too', () {
    final step =
        ChatCodec.decode(
              jsonDecode(
                jsonEncode(
                  ChatCodec.encode(
                    const ToolCallItem(
                      kind: ToolKind.browser,
                      target: 'example.com',
                      tool: 'browser_navigate',
                      input: {
                        'tabId': 3,
                        'url': 'https://example.com/a?token=x',
                      },
                    ),
                  ),
                ),
              ),
            )!
            as ToolCallItem;
    expect(step.tool, 'browser_navigate');
    // What it does, not where: the address is the step's target already.
    expect(step.input, {'url': ''});

    final prompt =
        ChatCodec.decode(
              ChatCodec.encode(
                const UserMessageItem(
                  text: 'go',
                  usage: TurnUsage(
                    inputTokens: 10,
                    outputTokens: 5,
                    costUsd: 0.5,
                  ),
                ),
              ),
            )!
            as UserMessageItem;
    expect(prompt.usage?.totalTokens, 15);
    expect(prompt.usage?.costUsd, 0.5);
    final sent = DateTime(2026, 10, 29, 14, 5);
    expect(
      (ChatCodec.decode(
                jsonDecode(
                  jsonEncode(
                    ChatCodec.encode(UserMessageItem(text: 'hi', sentAt: sent)),
                  ),
                ),
              )!
              as UserMessageItem)
          .sentAt,
      sent,
    );
  });

  test('why a conversation was compacted goes with its line', () {
    final item =
        ChatCodec.decode(
              jsonDecode(
                jsonEncode(
                  ChatCodec.encode(
                    const NoticeItem(
                      NoticeKind.compaction,
                      'Conversation compacted early',
                      compaction: CompactionNote(
                        auto: true,
                        tooLong: true,
                        before: 253000,
                        window: 500000,
                      ),
                    ),
                  ),
                ),
              ),
            )!
            as NoticeItem;
    expect(item.text, 'Conversation compacted early');
    final note = item.compaction!;
    expect((note.auto, note.tooLong), (true, true));
    expect((note.before, note.after, note.window), (253000, null, 500000));
  });

  test('kernel switch items round-trip through codec', () {
    final item =
        ChatCodec.decode(
              jsonDecode(
                jsonEncode(
                  ChatCodec.encode(
                    const KernelSwitchItem(
                      fromKernel: 'claude-code',
                      toKernel: 'antigravity-acp',
                      fromName: 'Claude Code',
                      toName: 'Antigravity ACP',
                    ),
                  ),
                ),
              ),
            )!
            as KernelSwitchItem;
    expect(item.fromKernel, 'claude-code');
    expect(item.toKernel, 'antigravity-acp');
    expect(item.fromName, 'Claude Code');
    expect(item.toName, 'Antigravity ACP');
    expect(item.account, isNull);

    final acct =
        ChatCodec.decode(
              jsonDecode(
                jsonEncode(
                  ChatCodec.encode(
                    const KernelSwitchItem(
                      fromKernel: 'antigravity-acp',
                      toKernel: 'antigravity-acp',
                      account: 'al***th@gmail.com',
                    ),
                  ),
                ),
              ),
            )!
            as KernelSwitchItem;
    expect(acct.isAccountSwitch, isTrue);
    expect(acct.account, 'al***th@gmail.com');
  });

  test('conversations handed work go by the ids the phone knows', () {
    String phone(String id) => 'phone-$id';
    final step = ChatCodec.encode(
      const ToolCallItem(
        kind: ToolKind.other,
        target: 's1',
        tool: 'session_send',
        input: {'session': 's1', 'text': ' fix the login '},
      ),
      session: phone,
    );
    expect(step['sessions'], ['phone-s1']);
    expect(step['handed'], 'fix the login');
    expect(
      ChatCodec.encode(
        const ToolCallItem(
          kind: ToolKind.other,
          target: 'Login',
          tool: 'session_new',
          output: 'Started: s2 in app, on Sonnet 5.',
        ),
        session: phone,
      )['sessions'],
      ['phone-s2'],
    );
    expect(
      ChatCodec.encode(
        const UserMessageItem(
          text: 'done',
          fromAgent: 'Login',
          fromSession: 's2',
        ),
        session: phone,
      ),
      allOf(
        containsPair('agent', 'Login'),
        containsPair('agentSession', 'phone-s2'),
      ),
    );
    // Not another tool's.
    expect(
      ChatCodec.encode(
        const ToolCallItem(
          kind: ToolKind.read,
          target: 'a',
          input: {'text': 'x'},
        ),
      ),
      isNot(contains('sessions')),
    );
  });

  group('a bot\'s', () {
    test('pictures from the web go as they were sent', () {
      final url = roundTrip(
        const ToolCallItem(
          kind: ToolKind.other,
          tool: ChatCodec.botImageTool,
          target: 'x',
          input: {'url': 'https://example.com/a.png'},
        ),
      );
      expect(ChatCodec.botImageUrl(url), 'https://example.com/a.png');
      // Not one that failed, nor what is no web address.
      for (final item in [
        const ToolCallItem(
          kind: ToolKind.other,
          tool: ChatCodec.botImageTool,
          target: 'x',
          status: ToolStatus.failed,
          input: {'url': 'https://example.com/a.png'},
        ),
        const ToolCallItem(
          kind: ToolKind.other,
          tool: ChatCodec.botImageTool,
          target: 'x',
          input: {'url': 'file:///etc/passwd'},
        ),
      ]) {
        expect(ChatCodec.botImageUrl(roundTrip(item)), isNull);
      }
    });

    test('empty bot_say tags fall back to words outside and are cleaned', () {
      // A reply with only an empty bot_say (and a spaced one): the words
      // outside are the message, not an empty bubble or raw tags.
      const outside = '先说个状态变化…<bot_say></bot_say>'
          '<bot_say> </bot_say>后面好了'
          '<bot_suggest>晚安</bot_suggest>';
      expect(ChatCodec.botParts(outside), isEmpty);
      expect(ChatCodec.botSays(outside), isEmpty);
      expect(ChatCodec.botFallbackSay(outside), '先说个状态变化…后面好了');
      expect(
        ChatCodec.botSaysOf(outside, fallback: true),
        ['先说个状态变化…后面好了'],
      );
      final cleaned = ChatCodec.sanitizeBotReply(outside, finalReply: true);
      expect(
        cleaned,
        '<bot_say>先说个状态变化…后面好了</bot_say>'
        '<bot_suggest>晚安</bot_suggest>',
      );
      expect(ChatCodec.botSuggestions(cleaned), ['晚安']);
      // Streaming keeps plain words held back until the final reply.
      expect(ChatCodec.sanitizeBotReply(outside), isEmpty);
      // An empty tag alone is nothing.
      expect(ChatCodec.botFallbackSay('<bot_say></bot_say>'), isNull);
      expect(ChatCodec.sanitizeBotReply('<bot_say> </bot_say>'), isEmpty);
      expect(
        ChatCodec.sanitizeBotReply('<bot_say></bot_say>', finalReply: true),
        isEmpty,
      );
      // The phone gets the wrapped fallback, not the empty shell.
      expect(
        ChatCodec.encode(
          const AssistantTextItem(outside, finalReply: true),
          botFallback: true,
        )['text'],
        '<bot_say>先说个状态变化…后面好了</bot_say>'
        '<bot_suggest>晚安</bot_suggest>',
      );

      // Normal multiple tags keep their order and segmentation.
      const normal = '<bot_say>第一段</bot_say><bot_say>第二段</bot_say>';
      expect(ChatCodec.botSays(normal), ['第一段', '第二段']);
      expect(ChatCodec.botSaysOf(normal, fallback: true), ['第一段', '第二段']);
      expect(ChatCodec.sanitizeBotReply(normal, finalReply: true), normal);

      // No tags at all: plain text still falls back as before.
      expect(ChatCodec.botSays('纯文本'), isEmpty);
      expect(ChatCodec.botSaysOf('纯文本', fallback: true), ['纯文本']);
      expect(
        ChatCodec.sanitizeBotReply('纯文本', finalReply: true),
        '<bot_say>纯文本</bot_say>',
      );

      // A spaced empty tag mixed among normal tags is dropped; the real
      // messages keep their own bubbles.
      const mixed = '<bot_say>第一段</bot_say><bot_say> </bot_say>'
          '<bot_say>第二段</bot_say>';
      expect(ChatCodec.botSays(mixed), ['第一段', '第二段']);
      expect(ChatCodec.botSaysOf(mixed, fallback: true), ['第一段', '第二段']);
      expect(
        ChatCodec.sanitizeBotReply(mixed, finalReply: true),
        '<bot_say>第一段</bot_say><bot_say>第二段</bot_say>',
      );
    });

    test('its messages are its reply\'s bot_say tags, once closed', () {
      final said = ChatCodec.decode(
        ChatCodec.encode(
          const AssistantTextItem(
            'notes <bot_say>哇 终于</bot_say>\n<bot_say> </bot_say>'
            '<bot_say>是 relay\n断线那个吗</bot_say> more <bot_say>还在',
          ),
        ),
      );
      expect(ChatCodec.botSays((said as AssistantTextItem).text), [
        '哇 终于',
        '是 relay\n断线那个吗',
      ]);
      expect(ChatCodec.botSays('Notes to itself.'), isEmpty);
      expect(ChatCodec.botSent(said), isFalse);
    });

    test('a plain reply without tags falls back only when asked', () {
      // Strict by default: a tagless reply says nothing.
      expect(ChatCodec.botParts('晚上好呀'), isEmpty);
      expect(ChatCodec.botSays('晚上好呀'), isEmpty);
      expect(ChatCodec.botSaysOf('晚上好呀'), isEmpty);
      // As a fallback: the stripped reply as one message.
      expect(ChatCodec.botFallbackSay('晚上好呀'), '晚上好呀');
      expect(
        ChatCodec.botSaysOf('晚上好呀', fallback: true),
        ['晚上好呀'],
      );
      expect(
        ChatCodec.wrapBotSayFallback('晚上好呀'),
        '<bot_say>晚上好呀</bot_say>',
      );
      // A trailing handoff rides after the wrapped block.
      expect(
        ChatCodec.botFallbackSay(
          '早点睡<bot_suggest>晚安</bot_suggest>',
        ),
        '早点睡',
      );
      expect(
        ChatCodec.botSaysOf(
          '早点睡<bot_suggest>晚安</bot_suggest>',
          fallback: true,
        ),
        ['早点睡'],
      );
      expect(
        ChatCodec.wrapBotSayFallback(
          '早点睡<bot_suggest>晚安</bot_suggest>',
        ),
        '<bot_say>早点睡</bot_say><bot_suggest>晚安</bot_suggest>',
      );
      expect(
        ChatCodec.wrapBotSayFallback(
          '走<bot_next>mia</bot_next>',
        ),
        '<bot_say>走</bot_say><bot_next>mia</bot_next>',
      );
      // How it sounds still does not show.
      expect(
        ChatCodec.botSaysOf(
          '[laughs] 好',
          fallback: true,
        ),
        ['好'],
      );
      // Nothing to fall back to: tags, narration, noise, failures.
      expect(
        ChatCodec.botFallbackSay('<bot_say>在呢</bot_say>'),
        isNull,
      );
      expect(
        ChatCodec.botFallbackSay('<bot_narrate>笑</bot_narrate>'),
        isNull,
      );
      expect(ChatCodec.botFallbackSay('   '), isNull);
      expect(
        ChatCodec.botFallbackSay('API Error: timeout'),
        isNull,
      );
      expect(
        ChatCodec.botSaysOf(
          '<bot_narrate>笑</bot_narrate>',
          fallback: true,
        ),
        isEmpty,
      );
      expect(
        ChatCodec.botSaysOf('API Error: timeout', fallback: true),
        isEmpty,
      );
      expect(
        ChatCodec.wrapBotSayFallback('<bot_say>在呢</bot_say>'),
        '<bot_say>在呢</bot_say>',
      );
      expect(
        ChatCodec.wrapBotSayFallback('API Error: timeout'),
        'API Error: timeout',
      );
      // Tagged replies read as before, even with fallback on.
      expect(
        ChatCodec.botSaysOf(
          '<bot_say>在呢</bot_say>备注',
          fallback: true,
        ),
        ['在呢'],
      );
    });

    test('a bot fallback wraps a plain final reply for the phone', () {
      Map<String, Object?> sent(String text, {bool finalReply = true}) =>
          ChatCodec.encode(
            AssistantTextItem(text, finalReply: finalReply),
            botFallback: true,
          );
      // A plain final reply goes wrapped.
      expect(sent('晚上好呀')['text'], '<bot_say>晚上好呀</bot_say>');
      expect(
        sent('早点睡<bot_suggest>晚安</bot_suggest>')['text'],
        '<bot_say>早点睡</bot_say><bot_suggest>晚安</bot_suggest>',
      );
      // Still streaming: bare text is monologue until a tag shows up, so
      // it is held back (behavior change: no tag, nothing sent yet).
      expect(
        sent('晚上好', finalReply: false)['text'],
        isEmpty,
      );
      // Tagged, or a failure: left alone.
      expect(
        sent('<bot_say>在呢</bot_say>')['text'],
        '<bot_say>在呢</bot_say>',
      );
      expect(
        sent('API Error: timeout')['text'],
        'API Error: timeout',
      );
      // Without the fallback: left alone.
      final plain = ChatCodec.encode(
        const AssistantTextItem('晚上好呀', finalReply: true),
      );
      expect(plain['text'], '晚上好呀');
    });

    test('an agent child is sanitized only when its bot fallback is on', () {
      const child = AssistantTextItem(
        '<BOT_SAY>hi</BOT_SAY>',
        finalReply: true,
      );
      final agent = AgentItem(description: 'a subagent', children: [child]);

      final sanitized = ChatCodec.encode(agent, botFallback: true);
      expect(
        (sanitized['children'] as List).single,
        containsPair('text', '<bot_say>hi</bot_say>'),
      );

      final plain = ChatCodec.encode(agent);
      expect(
        (plain['children'] as List).single,
        containsPair('text', '<BOT_SAY>hi</BOT_SAY>'),
      );
    });

    test('its narration, in order among its messages; not one of them', () {
      const text =
          '<bot_narrate>她揉了揉眼睛</bot_narrate>\n<bot_say>在呢</bot_say>'
          '<bot_narrate>把手机凑近了些</bot_say><bot_say>怎么啦</bot_say>'
          '<bot_narrate>还';
      expect(ChatCodec.botParts(text), [
        (ChatCodec.botNarrateTag, '她揉了揉眼睛'),
        (ChatCodec.botSayTag, '在呢'),
        (ChatCodec.botSayTag, '怎么啦'),
      ]);
      expect(ChatCodec.botSays(text), ['在呢', '怎么啦']);
    });

    test('how its words sound, cued for them read aloud, not shown', () {
      const text =
          '<bot_narrate>[softly] 她笑了</bot_narrate>'
          '<bot_say>[laughs] 真的假的 [whispers]别告诉别人</bot_say>'
          '<bot_say>[sighs]</bot_say><bot_say>[Image #3]</bot_say>';
      expect(ChatCodec.botParts(text).first.$2, '[softly] 她笑了');
      expect(ChatCodec.botSays(text), ['真的假的 别告诉别人', '[Image #3]']);
      expect(ChatCodec.withoutVoiceCues('[softly] 她笑了'), '她笑了');
    });

    test('what it suggests the user say next: not among what it shows', () {
      const text =
          '<bot_say>早点睡</bot_say><bot_suggest>嗯晚安</bot_suggest>'
          '<bot_suggest> 再聊会 </bot_suggest><bot_suggest>你也';
      expect(ChatCodec.botParts(text), [(ChatCodec.botSayTag, '早点睡')]);
      expect(ChatCodec.botSuggestions(text), ['嗯晚安', '再聊会']);
    });

    test('the agents it shows, by their ids, among its messages', () {
      const text =
          '<bot_say>就一个在跑</bot_say>\n<bot_show_chat> s-1 </bot_show_chat>'
          '<bot_say>好了叫你</bot_say><bot_show_chat>s-2';
      expect(ChatCodec.botParts(text), [
        (ChatCodec.botSayTag, '就一个在跑'),
        (ChatCodec.botCardTag, 's-1'),
        (ChatCodec.botSayTag, '好了叫你'),
      ]);
      expect(ChatCodec.botSays(text), ['就一个在跑', '好了叫你']);
    });

    test('tag names are read without regard to case or extra space', () {
      expect(
        ChatCodec.botPartsOf('<BOT_SAY>hi</BOT_SAY>'),
        [(tag: ChatCodec.botSayTag, text: 'hi', ref: null)],
      );
      expect(
        ChatCodec.botParts('<Bot_Narrate>softly</Bot_Narrate>'),
        [(ChatCodec.botNarrateTag, 'softly')],
      );
      expect(
        ChatCodec.botParts('< bot_show_chat > s-1 </ bot_show_chat >'),
        [(ChatCodec.botCardTag, 's-1')],
      );
      expect(ChatCodec.botSuggestions('<BOT_SUGGEST>ok</BOT_SUGGEST>'), ['ok']);
      expect(ChatCodec.botNext('<Bot_Next>mia</Bot_Next>'), 'mia');
      // A comparison is not a bot tag.
      expect(ChatCodec.botParts('x < 5 and y > 2'), isEmpty);
      expect(ChatCodec.stripBotTags('x < 5'), 'x < 5');
    });

    test('attribute variants are read, including single quotes and ref', () {
      for (final open in [
        "<bot_say ref='2'>",
        '<bot_say ref = "2">',
        '<BOT_SAY REF="2">',
        '<bot_say ref=2>',
        '<bot_say class="x" ref="#2" other=y>',
      ]) {
        expect(
          ChatCodec.botPartsOf('$open hi </bot_say>'),
          [(tag: ChatCodec.botSayTag, text: 'hi', ref: 2)],
          reason: open,
        );
      }
      expect(
        ChatCodec.botPartsOf('<bot_say ref="bad">hi</bot_say>').single.ref,
        isNull,
      );
    });

    test('a plain fallback sheds leftover tag shells and escapes', () {
      // An unclosed `bot_say` keeps only its body, never nests twice.
      expect(ChatCodec.botFallbackSay('<bot_say>还在'), '还在');
      expect(
        ChatCodec.wrapBotSayFallback('<bot_say>还在'),
        '<bot_say>还在</bot_say>',
      );
      expect(ChatCodec.botFallbackSay('<bot_say>'), isNull);
      // Tails, half prefixes, self-closes and escapes are all shells.
      expect(ChatCodec.botFallbackSay('睡了<bot_suggest'), '睡了');
      expect(ChatCodec.botFallbackSay('睡了<bot_next'), '睡了');
      expect(ChatCodec.botFallbackSay('睡了<bao-event'), '睡了');
      expect(ChatCodec.botFallbackSay('睡了<bot_'), '睡了');
      expect(ChatCodec.botFallbackSay('睡了<bot_say/>'), '睡了');
      expect(ChatCodec.botFallbackSay('睡了&lt;bot_say&gt;'), '睡了');
      // A stray or a mismatched close is a shell, not a message.
      expect(ChatCodec.botFallbackSay('睡了</bot_say>'), '睡了');
      expect(
        ChatCodec.botFallbackSay('<bot_narrate>笑</bot_say>'),
        isNull,
      );
      // Unclosed narration and cards go with their content.
      expect(ChatCodec.botFallbackSay('<bot_narrate>她笑了'), isNull);
      expect(ChatCodec.botFallbackSay('<bot_show_chat>s-1'), isNull);
      expect(ChatCodec.botSaysOf('<bot_say>还在', fallback: true), ['还在']);
    });

    test('a send boundary normalizes tags and keeps streams appendable', () {
      // A parseable variant is written the way the phone's app reads it.
      expect(
        ChatCodec.sanitizeBotReply('<BOT_SAY ref=2>hi</BOT_SAY>'),
        '<bot_say ref="2">hi</bot_say>',
      );
      expect(
        ChatCodec.sanitizeBotReply('<bot_narrate>softly</bot_narrate>'),
        '<bot_narrate>softly</bot_narrate>',
      );
      // Stray markup is gone; text outside a tag is monologue, held back
      // while streaming and dropped on a final reply that has a tag.
      expect(ChatCodec.sanitizeBotReply('hi</bot_say>'), isEmpty);
      expect(ChatCodec.sanitizeBotReply('hi&lt;bot_say&gt;'), isEmpty);
      expect(
        ChatCodec.sanitizeBotReply('hi<bot_say/>'),
        isEmpty,
      );
      expect(
        ChatCodec.sanitizeBotReply('hi<bot_s', finalReply: true),
        '<bot_say>hi</bot_say>',
      );
      // While streaming a bare `<bot_` never goes over the wire; a
      // finished chunk ends with the whole tag as the next chunk's start.
      expect(ChatCodec.sanitizeBotReply('hi<bot_s'), isEmpty);
      // A lone `<b` is plain text, not the start of a bot tag; with no
      // showable tag it is held back too (streaming behavior change).
      expect(ChatCodec.sanitizeBotReply('x < b'), isEmpty);
      expect(
        ChatCodec.sanitizeBotReply('hi<bot_say>还在'),
        '<bot_say>还在',
      );
      // An unclosed say becomes its body on the final reply; plain
      // replies get a standard wrapper and a trailing handoff.
      expect(
        ChatCodec.sanitizeBotReply('<bot_say>还在', finalReply: true),
        '<bot_say>还在</bot_say>',
      );
      expect(
        ChatCodec.sanitizeBotReply('早<bot_suggest>晚安</bot_suggest>',
            finalReply: true),
        '<bot_say>早</bot_say><bot_suggest>晚安</bot_suggest>',
      );
      // Comparisons are not tags: with no showable tag they are held back
      // while streaming, and the final reply still falls back to a say.
      expect(ChatCodec.sanitizeBotReply('x < 5'), isEmpty);
      expect(
        ChatCodec.sanitizeBotReply('x < 5', finalReply: true),
        '<bot_say>x < 5</bot_say>',
      );
      // A tag's name in its words is not a mismatched close.
      expect(
        ChatCodec.botParts('<bot_say>请用 bot_narrate 说明</bot_say>'),
        [(ChatCodec.botSayTag, '请用 bot_narrate 说明')],
      );
      // Other attributes: lowercase names, double-quoted values; an
      // unquoted value may hold the letter s.
      expect(
        ChatCodec.sanitizeBotReply("<bot_say WHO='n'>hi</bot_say>"),
        '<bot_say who="n">hi</bot_say>',
      );
      expect(
        ChatCodec.sanitizeBotReply('<bot_say attr=value_with_s>hi</bot_say>'),
        '<bot_say attr="value_with_s">hi</bot_say>',
      );
      // Shells inside an unclosed say and a half tag at its end stay off;
      // the monologue before the say is gone from the stream.
      expect(ChatCodec.sanitizeBotReply('hi<bot_say>还<bot_'), '<bot_say>还');
      expect(
        ChatCodec.sanitizeBotReply('hi<bot_say>a</bot_narrate>b'),
        '<bot_say>ab',
      );
      expect(ChatCodec.stripBotTags('<bot_say>a</bot_narrate>b'), 'ab');
      // The final reply closes an unclosed say, keeping its attributes.
      expect(
        ChatCodec.sanitizeBotReply('<bot_say ref=2>还在', finalReply: true),
        '<bot_say ref="2">还在</bot_say>',
      );
      expect(
        ChatCodec.sanitizeBotReply('<bot_say>', finalReply: true),
        isEmpty,
      );
      // A handoff first: the words after it are still wrapped.
      expect(
        ChatCodec.sanitizeBotReply(
          '<bot_suggest>ok</bot_suggest>早',
          finalReply: true,
        ),
        '<bot_say>早</bot_say><bot_suggest>ok</bot_suggest>',
      );
      expect(ChatCodec.stripBotTags('hi<bot_say>还在'), 'hi还在');
      expect(
        ChatCodec.stripBotTags(
          '<bot_say>hi</bot_say><bot_suggest>ok</bot_suggest>',
        ),
        'hiok',
      );
    });

    test('a placeholder for keeping quiet is no message', () {
      Map<String, Object?> sent(String text, {bool finalReply = true}) =>
          ChatCodec.encode(
            AssistantTextItem(text, finalReply: finalReply),
            botFallback: true,
          );
      const quiet = [
        '(silent)',
        '（silent）',
        '[silent]',
        '[silence]',
        '(silence)',
        '  (Silent)\n',
        '(SILENCE)',
        '( silent )',
        '[laughs] (silent)',
        '(silent) [sighs]',
        '<bot_say>(silent)</bot_say>',
        '<bot_say>（silent）</bot_say>',
        '<bot_say>[silent]</bot_say>',
        '<bot_narrate>(silent)</bot_narrate>',
        '<bot_say>(silent)',
      ];
      // A handoff beside it goes with it.
      const handoff = [
        '(silent)<bot_suggest>好</bot_suggest>',
        '<bot_say>(silent)</bot_say><bot_suggest>好</bot_suggest>',
        '<bot_say>(silent)</bot_say><bot_next>Leo</bot_next>',
      ];
      for (final text in [...quiet, ...handoff]) {
        // Said by nobody: not a message, not a fallback, nothing to show.
        expect(ChatCodec.botParts(text), isEmpty, reason: text);
        expect(ChatCodec.botSays(text), isEmpty, reason: text);
        expect(ChatCodec.botFallbackSay(text), isNull, reason: text);
        expect(
          ChatCodec.botSaysOf(text, fallback: true),
          isEmpty,
          reason: text,
        );
        // Nothing goes over the wire, whole or still streaming.
        expect(ChatCodec.sanitizeBotReply(text), isEmpty, reason: text);
        expect(
          ChatCodec.sanitizeBotReply(text, finalReply: true),
          isEmpty,
          reason: text,
        );
        expect(sent(text)['text'], isEmpty, reason: text);
        expect(sent(text, finalReply: false)['text'], isEmpty, reason: text);
      }
      for (final text in quiet) {
        expect(ChatCodec.stripBotTags(text), isEmpty, reason: text);
      }
      for (final text in quiet.take(10)) {
        expect(ChatCodec.isSilentPlaceholder(text), isTrue, reason: text);
      }
      // Words that merely use the word are words.
      const spoken = [
        'The room went silent',
        'silent mode',
        '(silent) mode',
        '(silent mode)',
        'Be silent (really)',
        '(silence is golden)',
      ];
      for (final text in spoken) {
        expect(ChatCodec.isSilentPlaceholder(text), isFalse, reason: text);
        expect(ChatCodec.botFallbackSay(text), text, reason: text);
        expect(
          ChatCodec.botSaysOf(text, fallback: true),
          [text],
          reason: text,
        );
        expect(ChatCodec.stripBotTags(text), text, reason: text);
        // Streaming plain words wait for a tag; on the final reply the
        // plain fallback still wraps them (streaming behavior change).
        expect(ChatCodec.sanitizeBotReply(text), isEmpty, reason: text);
        expect(
          ChatCodec.sanitizeBotReply(text, finalReply: true),
          '<bot_say>$text</bot_say>',
          reason: text,
        );
        expect(
          ChatCodec.botSays('<bot_say>$text</bot_say>'),
          [text],
          reason: text,
        );
      }
      // Beside a real message, the placeholder alone goes.
      const mixed = '<bot_say>(silent)</bot_say><bot_say>在呢</bot_say>';
      expect(ChatCodec.botSays(mixed), ['在呢']);
      expect(
        ChatCodec.sanitizeBotReply(mixed, finalReply: true),
        '<bot_say>在呢</bot_say>',
      );
      // A conversation that is no bot's is sent as it is.
      final plain = ChatCodec.encode(
        const AssistantTextItem('(silent)', finalReply: true),
      );
      expect(plain['text'], '(silent)');
    });

    test('a bot fallback sanitizes streamed text, not only the final one', () {
      String streamed(String text, {bool finalReply = false}) =>
          ChatCodec.encode(
                AssistantTextItem(text, finalReply: finalReply),
                botFallback: true,
              )['text']
              as String;
      // Plain words stream only once a tag appears: until then nothing
      // goes out (behavior change, per the prompt's promise that words
      // outside a tag go nowhere).
      expect(streamed('晚上好'), isEmpty);
      expect(streamed('x < 5'), isEmpty);
      // A lone `<` is plain text, and with no tag it is held back too (a
      // trailing `<` through AssistantTextItem is ReplySuggestions'
      // streaming prefix handling, before encode is reached).
      expect(ChatCodec.sanitizeBotReply('在呢<'), isEmpty);
      expect(streamed('在呢<5'), isEmpty);
      // A half-written tag never goes bare; its next chunk completes it.
      expect(streamed('在呢<bot_s'), isEmpty);
      expect(streamed('在呢</bot_'), isEmpty);
      expect(streamed('在呢&lt;bot_s'), isEmpty);
      expect(streamed('&lt;bot_sa'), isEmpty);
      expect(streamed('<bot_say>在呢</bot_'), '<bot_say>在呢');
      // Variants are written the way the phone reads them.
      expect(streamed('<BOT_SAY ref=2>在呢'), '<bot_say ref="2">在呢');
      expect(streamed('< bot_say >在呢'), '<bot_say>在呢');
      expect(streamed('&lt;bot_say&gt;在呢'), '<bot_say>在呢');
      expect(streamed('<bot_say>在呢</bot_say>'), '<bot_say>在呢</bot_say>');
      // Stray, mismatched and self-closed shells are gone; the words
      // before them are monologue and go nowhere.
      expect(streamed('在呢</bot_say>'), isEmpty);
      expect(streamed('在呢<bot_say/>'), isEmpty);
      expect(
        streamed('<bot_narrate>笑</bot_say>', finalReply: true),
        isEmpty,
      );
      // No tag nests in another on the way out; words after a tag are
      // monologue too, and are dropped from the stream.
      expect(
        streamed('<bot_say>在<bot_narrate>笑</bot_say>呢'),
        '<bot_say>在笑</bot_say>',
      );
      expect(
        streamed('<bot_say>在<bot_say>呢</bot_say>', finalReply: true),
        '<bot_say>在呢</bot_say>',
      );
      // The same text, finished: wrapped, with the handoff kept.
      expect(
        streamed('早点睡<bot_suggest>晚安</bot_suggest>', finalReply: true),
        '<bot_say>早点睡</bot_say><bot_suggest>晚安</bot_suggest>',
      );
      // A conversation that is no bot's is sent as it is.
      final plain = ChatCodec.encode(const AssistantTextItem('在呢<bot_s'));
      expect(plain['text'], '在呢<bot_s');
    });

    test('monologue outside a tag never reaches the phone', () {
      String sent(String text, {bool finalReply = false}) => ChatCodec.encode(
            AssistantTextItem(text, finalReply: finalReply),
            botFallback: true,
          )['text'] as String;
      const mixed = '（独白）<bot_say>在呢</bot_say>';
      // While streaming the frame before the tag is empty; the tag's frame
      // starts at the tag. The finished reply drops the monologue too.
      expect(sent('（独白）'), isEmpty);
      expect(sent('（独白）<bot_say>在'), '<bot_say>在');
      expect(sent(mixed), '<bot_say>在呢</bot_say>');
      expect(sent(mixed, finalReply: true), '<bot_say>在呢</bot_say>');
      // Monologue between two messages is no message either.
      const between = '<bot_say>等我看看</bot_say>（独白）<bot_say>查完了</bot_say>';
      expect(sent(between), '<bot_say>等我看看</bot_say><bot_say>查完了</bot_say>');
      expect(
        sent(between, finalReply: true),
        '<bot_say>等我看看</bot_say><bot_say>查完了</bot_say>',
      );
      // A plain monologue-only final reply keeps its old fallback: no tag
      // means there is no tag-outside text to judge (conservative rule b).
      expect(sent('（先查一下源码再回答）', finalReply: true),
          '<bot_say>（先查一下源码再回答）</bot_say>');
    });

    test('dropping monologue keeps streamed append patches forward-only', () {
      String frame(String text) => ChatCodec.encode(
            AssistantTextItem(text),
            botFallback: true,
          )['text'] as String;
      // A chunk-by-chunk reply: the first frames are empty while the model
      // writes its monologue, then the say grows one append at a time.
      const chunks = [
        '（独白',
        '）<bot_s',
        'ay>在',
        '呢</bot_say>',
      ];
      var raw = '';
      var before = '';
      for (final chunk in chunks) {
        raw += chunk;
        final now = frame(raw);
        // The new frame extends the old one; the slimmer can send only
        // its added tail, never a corrected prefix.
        expect(now.startsWith(before), isTrue, reason: 'before=$before now=$now');
        final added = now.substring(before.length);
        expect(jsonAppendPatch(before, now)?.$2 ?? (added.isEmpty ? '' : null),
            added);
        before = now;
      }
      expect(before, '<bot_say>在呢</bot_say>');
    });

    test('what a bot sends the user in private has no bot tags left', () {
      ToolCallItem sends(
        Object? text, {
        List<ImageAttachment> images = const [],
      }) => ToolCallItem(
        kind: ToolKind.other,
        target: '',
        tool: ChatCodec.botSendTool,
        input: {'to': ChatCodec.botToUser, 'text': text},
        images: images,
      );
      expect(ChatCodec.botSentToUser(sends(' 私下说 ')), '私下说');
      expect(ChatCodec.botSentToUser(sends('x < 5')), 'x < 5');
      expect(
        ChatCodec.botSentToUser(sends('<bot_say>私下说</bot_say>')),
        '私下说',
      );
      expect(ChatCodec.botSentToUser(sends('私下说</bot_say>')), '私下说');
      expect(ChatCodec.botSentToUser(sends('私下说<bot_')), '私下说');
      expect(
        ChatCodec.botSentToUser(sends('&lt;bot_say&gt;私下说')),
        '私下说',
      );
      // Nothing but a placeholder: nothing, unless a picture goes along.
      expect(ChatCodec.botSentToUser(sends('(silent)')), isNull);
      expect(
        ChatCodec.botSentToUser(sends('<bot_say>[silent]</bot_say>')),
        isNull,
      );
      expect(ChatCodec.botSentToUser(sends('</bot_say>')), isNull);
      expect(ChatCodec.botSentToUser(sends('  ')), isNull);
      expect(ChatCodec.botSentToUser(sends(null)), isNull);
      expect(ChatCodec.botSent(sends('(silent)')), isFalse);
      expect(
        ChatCodec.botSentToUser(sends('(silent)', images: [picture])),
        '',
      );
      expect(ChatCodec.botSentToUser(sends('', images: [picture])), '');
      // As the phone is told it.
      expect(
        ChatCodec.encode(sends('<bot_say>私下说</bot_say>'))['sent'],
        '私下说',
      );
      expect(ChatCodec.encode(sends('(silent)')).containsKey('sent'), isFalse);
    });

    test('the user\'s sticker is told by its text', () {
      expect(ChatCodec.sticker(ChatCodec.stickerText('love')), 'love');
      expect(ChatCodec.sticker('[Sticker: love]\n[Image #3]'), 'love');
      expect(ChatCodec.sticker('I [Sticker: love] it'), isNull);
      expect(ChatCodec.sticker('hi'), isNull);
    });

    test('notes from the app are told from the user\'s words', () {
      UserMessageItem user(String text) =>
          ChatCodec.decode(
                jsonDecode(
                  jsonEncode(ChatCodec.encode(UserMessageItem(text: text))),
                ),
              )!
              as UserMessageItem;
      final note = user(
        '<${ChatCodec.botEventTag}>\n- failed: "Build" in monad\n'
        '</${ChatCodec.botEventTag}>',
      );
      expect(ChatCodec.botEvent(note), '- failed: "Build" in monad');
      // With a picture, referred to after it.
      expect(
        ChatCodec.botEvent(
          user(
            '<${ChatCodec.botEventTag}>\nnew picture\n</${ChatCodec.botEventTag}>\n[Image #2]',
          ),
        ),
        'new picture',
      );
      // Taken up with the user's: theirs, without it.
      expect(
        ChatCodec.withoutBotEvents(
          '<${ChatCodec.botEventTag}>\nx\n</${ChatCodec.botEventTag}>\n你好',
        ),
        '你好',
      );
      expect(ChatCodec.botEvent(user('hi <${ChatCodec.botEventTag}>')), isNull);
    });
  });
}

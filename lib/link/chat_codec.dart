import 'dart:convert';

import '../chat/chat_models.dart';
import '../chat/reply_suggestions.dart';
import '../chat/session_links.dart' show isSessionTool, sessionIdsOf;

/// The history's items as JSON, for the phones paired with the desktop
/// (see `package:bao_link`). The phone has this file as it is (its
/// lib/link/chat_codec.dart), over its copy of chat_models.dart.
abstract final class ChatCodec {
  /// What a tool's or a command's output keeps, at most: the phone shows it
  /// on demand, and a build's log would weigh on every update.
  static const maxOutput = 64 * 1024;

  // --- Bots ------------------------------------------------------------------

  /// The tag the app's messages to a bot are wrapped in: what happened to
  /// the user's agents, for it to tell of. Not the user's words: shown as
  /// a note.
  static const botEventTag = 'bao-event';

  /// The bot's tool that sends a picture: a file's, which it answers with
  /// (the item's images), or one on the web (its input's `url`).
  static const botImageTool = 'bot_send_image';

  /// The bots' tool to send a message where they are not answering: to
  /// the user in private ([botToUser]), or to a group.
  static const botSendTool = 'bot_send';
  static const botToUser = 'private';

  /// What [item] sent the user in private, if it is a bot's message so
  /// ([botSendTool]), sent: its words, without any bot tag left in them
  /// ([stripBotTags]); empty for pictures alone (in its images), also when
  /// its words were only a placeholder for keeping quiet.
  static String? botSentToUser(ChatItem item) => switch (item) {
    ToolCallItem(
      tool: botSendTool,
      :final input,
      :final images,
      status: ToolStatus.succeeded,
    )
        when input['to'] == botToUser =>
      switch (input['text']) {
        final String text => switch (stripBotTags(text)) {
          final stripped when stripped.isNotEmpty => stripped,
          // Pictures alone.
          _ when images.isNotEmpty => '',
          _ => null,
        },
        // Pictures alone.
        _ when images.isNotEmpty => '',
        _ => null,
      },
    _ => null,
  };

  /// The tag a bot wraps each message of its reply in: what it says to the
  /// user. What it writes outside them is not for the user.
  static const botSayTag = 'bot_say';

  /// The tag a bot wraps narration in: what it does or what goes on, told
  /// beside its messages, not said to the user.
  static const botNarrateTag = 'bot_narrate';

  /// The tag a bot wraps one of the user's agents' ids in, to show it in
  /// its chat as a card that opens it.
  static const botCardTag = 'bot_show_chat';

  /// The tag a bot that has a group's conversation wraps the name of the
  /// one it passes it to in.
  static const botNextTag = 'bot_next';

  /// Whom a bot's reply [text] passes a group's conversation to
  /// ([botNextTag]): the last it names, if it does. Tag names are read
  /// without regard to case, with optional space after `<`.
  static String? botNext(String text) => switch (
    _botNexts.allMatches(_normalizeBotTags(text)).lastOrNull?[1]?.trim()
  ) {
    final name? when name.isNotEmpty => name,
    _ => null,
  };

  /// The tag a bot wraps each of what the user might say next in, at the
  /// end of its reply, when they turned that on: a tap away from sent.
  static const botSuggestTag = 'bot_suggest';

  /// What the app told a bot in [item], if it is such a note.
  static String? botEvent(UserMessageItem item) {
    // The pictures that came with it referred to after it, if they are.
    final text = item.text.replaceAll(imageReferencePattern, '').trim();
    const open = '<$botEventTag>', close = '</$botEventTag>';
    if (!text.startsWith(open) || !text.endsWith(close)) return null;
    return text.substring(open.length, text.length - close.length).trim();
  }

  /// The group chat a note of the app's to a bot ([botEvent]) is from: its
  /// first line `[group <id>] …`. None for one of its own chat's.
  static String? botGroupOf(UserMessageItem item) => switch (botEvent(item)) {
    final event? => _botGroup.firstMatch(event)?.group(1),
    null => null,
  };

  static final _botGroup = RegExp(r'^\[group ([\w-]+)\]');

  /// The first line of a note of the app's to a bot from [group]'s chat.
  static String botGroupLine(String group) => '[group $group]';

  /// Where each of a bot's conversation's [items] is: its group chats' ids
  /// for those of a turn of theirs (from a note of a group's, till a
  /// message of the user's or a note of its own chat's), null for its own
  /// chat's. One bot, one conversation: what it says goes where the last
  /// it heard came from.
  static List<String?> botPlaces(Iterable<ChatItem> items) {
    String? place;
    return [
      for (final item in items)
        if (item is UserMessageItem)
          place = botGroupOf(item)
        // Sent the user from a group's turn: theirs.
        else if (botSentToUser(item) != null)
          null
        else
          place,
    ];
  }

  /// [text] (a message of the user's to a bot) without the app's notes
  /// in it: taken up with one, the two are one message.
  static String withoutBotEvents(String text) =>
      text.replaceAll(_botEvents, '').trim();

  static final _botEvents = RegExp(
    '<$botEventTag>.*?</$botEventTag>',
    dotAll: true,
  );

  /// The messages a bot's reply [text] has, in order: each `<bot_say>`'s,
  /// once closed (one still being written shows when it is whole), as
  /// they show ([withoutVoiceCues]).
  static List<String> botSays(String text) => [
    for (final (tag, said) in botParts(text))
      if (tag == botSayTag)
        if (withoutVoiceCues(said) case final shown when shown.isNotEmpty)
          shown,
  ];

  /// [text] (a bot's reply without any closed non-empty showable tag) as
  /// its message, if it reads as one: [text] with the handoff
  /// ([botSuggestTag], [botNextTag]) and any leftover bot tag shell taken
  /// off, trimmed. Null when it has a showable tag ([botParts]), when
  /// nothing is left, or when it is a transport failure (`API Error…`)
  /// rather than something said.
  static String? botFallbackSay(String text) {
    final tokens = _botTokens(_normalizeBotTags(text));
    if (tokens.any(
      (t) =>
          t.kind == 'tag' &&
          _showable.contains(t.tag) &&
          t.body.trim().isNotEmpty,
    )) {
      return null;
    }
    final plain = tokens
        .where((t) => t.kind == 'text' || t.kind == 'open')
        .map((t) => t.body)
        .join()
        .trim();
    if (plain.isEmpty || plain.startsWith('API Error')) return null;
    if (isSilentPlaceholder(plain)) return null;
    return plain;
  }

  /// Whether [text] is only a placeholder for keeping quiet: `(silent)`,
  /// `（silent）`, `[silent]` or `(silence)`, in any case, alone or beside
  /// [voiceCue]s. Words that merely use the word ("The room went silent",
  /// "silent mode") are not one.
  static bool isSilentPlaceholder(String text) =>
      _silentMark.hasMatch(text) &&
      text
          .replaceAll(_silentMark, '')
          .replaceAll(_voiceCueAnyCase, '')
          .trim()
          .isEmpty;

  static final _silentMark = RegExp(
    r'\(\s*silen(?:t|ce)\s*\)|'
    r'（\s*silen(?:t|ce)\s*）|'
    r'\[\s*silen(?:t|ce)\s*\]',
    caseSensitive: false,
  );

  static final _voiceCueAnyCase = RegExp(
    voiceCue.pattern,
    caseSensitive: false,
  );

  static final _botTails = RegExp(
    '<($botSuggestTag|$botNextTag)>.*?</\\1>',
    dotAll: true,
  );

  /// [botSays], with a fallback for a bot that answered in plain text:
  /// when [fallback] is true and [text] has no closed non-empty showable
  /// tag ([botParts]), the stripped plain reply ([botFallbackSay]) as one
  /// message ([withoutVoiceCues]). False by default: strict tag parsing.
  static List<String> botSaysOf(String text, {bool fallback = false}) {
    if (!fallback) return botSays(text);
    if (botParts(text).isNotEmpty) return botSays(text);
    final plain = botFallbackSay(text);
    if (plain == null) return const [];
    final shown = withoutVoiceCues(plain);
    return shown.isEmpty ? const [] : [shown];
  }

  /// [text] with a plain-text final reply wrapped so the tags hold:
  /// `<bot_say>…</bot_say>`, keeping any trailing ([botSuggestTag],
  /// [botNextTag]) handoff after the wrapped block, in order. [text]
  /// itself when it needs no fallback ([botFallbackSay] is null).
  static String wrapBotSayFallback(String text) {
    final normalized = _normalizeBotTags(text);
    final plain = botFallbackSay(text);
    if (plain == null) return normalized;
    final kept = [
      for (final match in _botTails.allMatches(normalized)) match[0]!,
    ].join();
    return '<$botSayTag>$plain</$botSayTag>$kept';
  }

  /// [text] as safe to send at a send boundary: parseable bot tags are
  /// rewritten to their standard lowercase form, so the phone's strict
  /// parser ([botPartsOf]) splits the bubbles as before; malformed markup
  /// (escaped tags, stray or mismatched closes, self-closes) is taken off,
  /// and an unclosed `<bot_say …>` keeps only its shell and body.
  ///
  /// Only what is inside a showable tag goes out: text outside one is
  /// monologue the prompt promises goes nowhere. While streaming that
  /// means nothing goes over the wire until the first showable tag, so a
  /// frame never sends words a later chunk would have to take back —
  /// [LinkSessionSlimmer]'s append patch keeps the sent prefix as it was.
  /// A tag still being written is held back too, so no frame exposes a
  /// bare `<bot_`. Empty showable tags are stray markup and are dropped.
  /// On the final reply an untagged plain reply — or one whose showable
  /// tags are all empty — still gets its `<bot_say>` fallback, and a
  /// transport failure still passes through as it is.
  static String sanitizeBotReply(String text, {bool finalReply = false}) {
    final tokens = _botTokens(_normalizeBotTags(text));
    // Only tags go out: every word outside one is monologue. Plain words
    // are still collected for an untagged final reply's fallback (kept
    // as it always was).
    final written = StringBuffer();
    final words = StringBuffer();
    final kept = StringBuffer();
    var showable = false;
    var silenced = false;
    for (final (:kind, :tag, :attrs, :body) in tokens) {
      final open = attrs.isEmpty ? '<$tag>' : '<$tag $attrs>';
      switch (kind) {
        case 'text':
          // Anything outside a tag is monologue: it never goes out. Its
          // words are still counted for an untagged final reply's fallback.
          words.write(body);
        case 'tag':
          // An empty showable tag is stray markup, not a message: skip it
          // so the text outside can fall back instead of being dropped.
          if (_showable.contains(tag) && body.trim().isEmpty) continue;
          // A placeholder for keeping quiet is no message.
          if (_showable.contains(tag) && isSilentPlaceholder(body)) {
            silenced = true;
            continue;
          }
          final whole = '$open$body</$tag>';
          if (_showable.contains(tag)) {
            showable = true;
            written.write(whole);
          } else {
            kept.write(whole);
            written.write(whole);
          }
        case 'open':
          // An empty shell is stray markup, not a message.
          if (body.trim().isEmpty) continue;
          if (isSilentPlaceholder(body)) {
            silenced = true;
            continue;
          }
          showable = true;
          written.write(
            finalReply ? '$open${body.trim()}</$tag>' : '$open$body',
          );
        // 'partial': held back until the tag is whole.
      }
    }
    final said = words.toString().trim();
    // Nothing but a placeholder for keeping quiet: nothing to send, a
    // handoff beside it included.
    if (!showable &&
        (isSilentPlaceholder(said) || (silenced && said.isEmpty))) {
      return '';
    }
    if (showable) return written.toString().trim();
    // No tag: a stream sends nothing yet; a final reply keeps its plain
    // fallback, including the transport-failure passthrough.
    if (!finalReply) return '';
    if (said.startsWith('API Error')) return said;
    return said.isEmpty ? kept.toString() : '<$botSayTag>$said</$botSayTag>$kept';
  }

  /// [text] for a place that only shows plain words (a chat list's last
  /// line, a notification, a tool's `sent` line): every known bot tag,
  /// opened or closed, whole or half-written, is taken off; other text
  /// such as `x < 5` is left alone.
  static String stripBotTags(String text) {
    final plain = _botTokens(_normalizeBotTags(text))
        .where((t) => t.kind != 'partial')
        .map((t) => t.body)
        .join()
        .trim();
    return isSilentPlaceholder(plain) ? '' : plain;
  }

  /// What a bot's words sound, where it said: `[whispers]`, `[laughs]`, in
  /// its messages and narration. For them read aloud; not shown.
  static final voiceCue = RegExp(r"\[[a-z][a-z ,'-]{0,30}\]");

  /// [text] (a bot's message, its narration) as it shows: without its
  /// [voiceCue]s.
  static String withoutVoiceCues(String text) => text
      .replaceAll(voiceCue, '')
      .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
      .trim();

  /// What a bot's reply [text] shows, in order, each once closed: its
  /// messages ([botSayTag]), its narration ([botNarrateTag]) and the
  /// agents it shows ([botCardTag], their ids). Its [voiceCue]s kept.
  static List<(String tag, String text)> botParts(String text) => [
    for (final (:tag, :text, ref: _) in botPartsOf(text)) (tag, text),
  ];

  /// [botParts], each with the message of its group's it answers, if it
  /// says: `<bot_say ref="74">` ([botRefAttribute]), its number.
  static List<({String tag, String text, int? ref})> botPartsOf(
    String text,
  ) => [
    for (final match in _botParts.allMatches(_normalizeBotTags(text)))
      if (match[3]!.trim() case final part
          when part.isNotEmpty && !isSilentPlaceholder(part))
        (
          tag: match[1]!,
          text: part,
          ref: int.tryParse(
            _botRef.firstMatch(match[2] ?? '')?.group(1) ?? '',
          ),
        ),
  ];

  /// What a bot's message in a group answers, its number there:
  /// `<bot_say ref="74">`.
  static const botRefAttribute = 'ref';

  /// The tags that show something to the user, not just a handoff.
  static const _showable = [botSayTag, botNarrateTag, botCardTag];

  static final _botParts = RegExp(
    '<($botSayTag|$botNarrateTag|$botCardTag)'
    '((?:\\s+[\\w-]+\\s*=\\s*(?:"[^"]*"|\'[^\']*\'|[^\\s>]+))*)'
    '\\s*>(.*?)</\\1>',
    dotAll: true,
    caseSensitive: false,
  );

  static final _botRef = RegExp(
    '$botRefAttribute\\s*=\\s*["\']?\\s*#?(\\d+)\\s*["\']?',
    caseSensitive: false,
  );

  /// The attributes of a whole bot tag: `ref = "2"` as well as `ref=2`.
  static final _botAttributes = RegExp(
    '[\\w-]+\\s*=\\s*(?:"[^"]*"|\'[^\']*\'|[^\\s>]+)',
  );

  /// What a bot's reply [text] suggests the user say next
  /// ([botSuggestTag]), each once closed: not among what it shows.
  static List<String> botSuggestions(String text) => [
    for (final match in _botSuggestions.allMatches(_normalizeBotTags(text)))
      if (match[1]!.trim() case final said when said.isNotEmpty) said,
  ];

  static final _botSuggestions = RegExp(
    '<$botSuggestTag>(.*?)</$botSuggestTag>',
    dotAll: true,
    caseSensitive: false,
  );

  static final _botNexts = RegExp(
    '<$botNextTag>(.*?)</$botNextTag>',
    dotAll: true,
    caseSensitive: false,
  );

  /// Every bot tag name: the only names a tag-shaped prefix may name,
  /// so ordinary comparisons such as `x < 5` are left alone.
  static const _botTagNames = [
    botSayTag,
    botNarrateTag,
    botCardTag,
    botSuggestTag,
    botNextTag,
    botEventTag,
  ];

  /// A whole known bot tag's shell: optional space after `<`, an optional
  /// `/` to close it, attributes in either quote or none, self-closing.
  static final _botTagShell = RegExp(
    '<\\s*(/?)\\s*(${_botTagNames.join('|')})'
    '(?:\\s+[\\w-]+\\s*=\\s*(?:"[^"]*"|\'[^\']*\'|[^\\s>]+))*'
    '\\s*(/)?\\s*>',
    caseSensitive: false,
  );

  /// A known bot tag written with HTML escapes instead of `<` and `>`,
  /// including a half-written one with no closing `&gt;` yet.
  static final _escapedBotTags = RegExp(
    '&lt;\\s*(/?)\\s*(${_botTagNames.join('|')})'
    '(?:\\s+[\\w-]+\\s*=\\s*(?:"[^"]*"|\'[^\']*\'|[^\\s&>]+))*'
    '\\s*(/)?(?:&gt;|&|\$)',
    caseSensitive: false,
  );

  /// A known bot tag's shell still being written at the end of a streamed
  /// chunk: `<` (or its HTML escape), optional space or `/`, then at least
  /// the first three letters of a known name (`bot` or `bao`). A lone `<b`
  /// or `<5` is ordinary text and is left alone. Held back from a frame,
  /// then sent whole with the next chunk.
  static final _botTagPrefix = RegExp(
    '(?:<|&lt;)\\s*/?\\s*(?:bot|bao)[\\w-]*\$',
    caseSensitive: false,
  );

  /// [text] as tokens in order: `text` for words, `tag` for a closed bot
  /// tag and its body, `open` for an unclosed `bot_say` and its body,
  /// `partial` for a half-written tag at the end. Stray closes,
  /// self-closes, mismatched closes and other unclosed tags are shells
  /// only and go nowhere. The slash of a close is in the shell, not in
  /// [tag], so a close is never written as a separate token.
  static List<({String kind, String tag, String attrs, String body})>
  _botTokens(String text) {
    final tokens = <({String kind, String tag, String attrs, String body})>[];
    var at = 0;
    while (at < text.length) {
      final rest = text.substring(at);
      final match = _botTagShell.firstMatch(rest);
      final prefix = _botTagPrefix.firstMatch(rest);
      if (match == null || prefix != null && prefix.start < match.start) {
        if (prefix != null && prefix.start > 0) {
          tokens.add(
            (kind: 'text', tag: '', attrs: '', body: rest.substring(0, prefix.start)),
          );
        }
        if (prefix != null) {
          tokens.add(
            (kind: 'partial', tag: prefix[0]!, attrs: '', body: ''),
          );
        } else {
          tokens.add((kind: 'text', tag: '', attrs: '', body: rest));
        }
        break;
      }
      final start = at + match.start;
      final end = at + match.end;
      if (start > at) {
        tokens.add(
          (kind: 'text', tag: '', attrs: '', body: text.substring(at, start)),
        );
      }
      final name = match[2]!.toLowerCase();
      if (match[1] == '/' || match[3] != null) {
        at = end;
        continue;
      }
      final close = _botTagEnd(text, end, name);
      if (close != null) {
        final attrs = _normalizeAttributes(match[0]!);
        tokens.add(
          (
            kind: 'tag',
            tag: name,
            attrs: attrs,
            // No other known shell nests in it: an opening one with no
            // close of its own before this tag's is a shell only.
            body: text.substring(end, close.start).replaceAll(_botTagShell, ''),
          ),
        );
        at = close.end;
        continue;
      }
      // Unclosed: only a `bot_say`'s body is kept, with its shell so a
      // stream can show the words as they arrive. Known shells inside it
      // and a half-written tag at its end are taken off.
      if (name == botSayTag) {
        tokens.add(
          (
            kind: 'open',
            tag: name,
            attrs: _normalizeAttributes(match[0]!),
            body: text
                .substring(end)
                .replaceAll(_botTagShell, '')
                .replaceFirst(_botTagPrefix, ''),
          ),
        );
      }
      break;
    }
    return tokens;
  }

  /// Where the body of an opened [name] tag ends: its own close, provided
  /// no other known bot tag closes before it (a mismatch is not a tag).
  static ({int start, int end})? _botTagEnd(
    String text,
    int from,
    String name,
  ) {
    final close = RegExp(
      '</\\s*$name\\s*>',
      caseSensitive: false,
    ).allMatches(text, from).firstOrNull;
    if (close == null) return null;
    final other = RegExp(
      '</\\s*(?:${_botTagNames.join('|')})\\s*>',
      caseSensitive: false,
    ).allMatches(text, from).firstOrNull;
    if (other != null && other.start < close.start) return null;
    return (start: close.start, end: close.end);
  }

  /// Normalizes known bot tags only: case, space after `<` or `</`,
  /// attribute quotes/spacing, `\u003c`-style escapes, and HTML escapes of
  /// a known tag are rewritten to their standard lowercase form. Unknown
  /// markup and ordinary text (`x < 5`) are unchanged.
  static String _normalizeBotTags(String text) {
    var out = text.replaceAllMapped(_escapedBotTags, (m) {
      final close = m[1] ?? '';
      final selfClosing = m[3] ?? '';
      final attributes = _normalizeAttributes(m[0]!);
      return '<$close${m[2]!.toLowerCase()}'
          '${attributes.isEmpty ? '' : ' $attributes'}$selfClosing>';
    });
    out = out.replaceAllMapped(RegExp(r'\\u003[cC]'), (_) => '<');
    out = out.replaceAllMapped(RegExp(r'\\u003[eE]'), (_) => '>');
    return out.replaceAllMapped(_botTagShell, (m) {
      final name = m[2]!.toLowerCase();
      final close = m[1] ?? '';
      final selfClosing = m[3] ?? '';
      final attrs = _normalizeAttributes(m[0]!);
      return '<$close$name${attrs.isEmpty ? '' : ' $attrs'}$selfClosing>';
    });
  }

  /// The attributes of a tag shell in the one form the phone's strict
  /// parser reads: lowercase letters-only names, double-quoted values, `ref`
  /// as its bare number. Others (hyphenated names, say) are dropped.
  static String _normalizeAttributes(String shell) => [
    for (final match in _botAttributes.allMatches(shell))
      ?_normalizeAttribute(match[0]!),
  ].join(' ');

  static String? _normalizeAttribute(String attribute) {
    final at = attribute.indexOf('=');
    final key = attribute.substring(0, at).trim().toLowerCase();
    if (!RegExp(r'^[a-z]+$').hasMatch(key)) return null;
    var value = attribute.substring(at + 1).trim();
    if (value.length >= 2 &&
        (value.startsWith('"') && value.endsWith('"') ||
            value.startsWith("'") && value.endsWith("'"))) {
      value = value.substring(1, value.length - 1);
    }
    if (key == botRefAttribute) {
      value = RegExp(r'^\s*#?(\d+)\s*$').firstMatch(value)?[1] ?? value;
    }
    return '$key="${value.replaceAll('"', "'")}"';
  }

  /// Whether [item] is something a bot sent into its chat with its tools:
  /// a picture (one being made too). Its messages and cards are in its
  /// texts (see [botParts]).
  static bool botSent(ChatItem item) =>
      botSentToUser(item) != null ||
      item is ToolCallItem &&
          item.status != ToolStatus.failed &&
          (botImageUrl(item) != null ||
              item.kind == ToolKind.image ||
              item.images.isNotEmpty);

  /// The picture on the web [item] sent, if it is the bot's tool that did.
  static String? botImageUrl(ToolCallItem item) =>
      switch (_botInput(item, botImageTool, 'url')) {
        final String url
            when item.status != ToolStatus.failed &&
                (url.startsWith('https://') || url.startsWith('http://')) =>
          url,
        _ => null,
      };

  static String? _botInput(ToolCallItem item, String tool, String key) =>
      switch (item) {
        ToolCallItem(tool: final named, :final input) when named == tool =>
          switch (input[key]) {
            final String value when value.isNotEmpty => value,
            _ => null,
          },
        _ => null,
      };

  /// What the user's message says when it is a sticker: [id]'s (its
  /// picture goes with it).
  static String stickerText(String id) => '[Sticker: $id]';

  /// The sticker a message of the user's ([text], its pictures' references
  /// aside) is, if it is one.
  static String? sticker(String text) => _stickerText.firstMatch(
    text.replaceAll(imageReferencePattern, '').trim(),
  )?[1];

  static final _stickerText = RegExp(r'^\[Sticker: ([\w-]+)\]$');

  /// [item] for a phone; [session] gives a conversation's id as the phone
  /// knows it, for one that sent or was handed work ([SessionTools] ids).
  /// With [botFallback], a bot's text goes through [sanitizeBotReply], as
  /// streamed or as final, so a phone from before reads it too and no
  /// frame shows a bare bot tag; the item itself is left alone.
  static Map<String, Object?> encode(
    ChatItem item, {
    String Function(String id) session = _same,
    bool botFallback = false,
  }) => switch (item) {
    UserMessageItem() => {
      't': 'user',
      'text': item.text,
      if (item.queued) 'queued': true,
      if (item.images.isNotEmpty) 'images': _images(item.images),
      'worked': ?item.worked?.inMilliseconds,
      if (item.stopped) 'stopped': true,
      'at': ?item.sentAt?.millisecondsSinceEpoch,
      'finishedAt': ?item.finishedAt?.millisecondsSinceEpoch,
      'agent': ?item.fromAgent,
      'agentSession': ?switch (item.fromSession) {
        final id? => session(id),
        null => null,
      },
      if (item.usage case final usage?) 'usage': _encodeUsage(usage),
    },
    // Without the suggestions in it: a phone's app before them would show
    // their tags.
    AssistantTextItem(
      :final text,
      :final suggestions,
      :final at,
      :final finalReply,
      :final worked,
      :final usage,
    ) =>
      {
        't': 'text',
        'text': botFallback
            ? sanitizeBotReply(text, finalReply: finalReply)
            : text,
        'at': ?at?.millisecondsSinceEpoch,
        if (suggestions.isNotEmpty) 'suggest': suggestions,
        if (finalReply) 'final': true,
        'worked': ?worked?.inMilliseconds,
        if (usage != null) 'usage': _encodeUsage(usage),
      },
    ThinkingItem() => {
      't': 'thinking',
      'text': item.text,
      // While streaming, tokens ticks alongside text and would defeat
      // LinkSessionSlimmer's single-string append patch on every chunk.
      'tokens': item.streaming ? 0 : item.tokens,
      'seconds': ?item.seconds,
      'startedAt': ?item.startedAt?.millisecondsSinceEpoch,
    },
    ToolCallItem() => {
      't': 'tool',
      'kind': item.kind.name,
      'target': item.target,
      'detail': ?item.detail,
      'path': ?item.path,
      if (item.results.isNotEmpty) 'results': item.results,
      'label': ?item.label,
      'status': item.status.name,
      'output': ?_head(item.output),
      'tool': ?item.tool,
      // The conversations a step of coordinating is about, and what was
      // handed them, for its line to name and open them.
      if (isSessionTool(item.tool)) ...{
        'sessions': [for (final id in sessionIdsOf(item)) session(id)],
        'handed': ?switch (item.input['text']) {
          final String text when text.trim().isNotEmpty => _head(text.trim()),
          _ => null,
        },
      },
      'url': ?botImageUrl(item),
      'sent': ?botSentToUser(item),
      // What a browser's call does, for its line to say.
      if (item.kind == ToolKind.browser)
        'browse': {
          'action': ?(item.input['action'] as String?),
          if (item.input['url'] != null) 'url': true,
        },
      // Todo items written by TodoWrite, for the phone's badges and list.
      if (item.kind == ToolKind.todo && item.input['todos'] is List)
        'todos': [
          for (final todo in item.input['todos'] as List)
            if (todo is Map)
              {
                'content': '${todo['content'] ?? ''}',
                'status': '${todo['status'] ?? 'pending'}',
              },
        ],
      // What a task tool did to the plan (see todoBoardOf), for the phone to
      // keep it as the desktop does.
      if (item.kind == ToolKind.todo &&
          (item.tool == 'TaskCreate' || item.tool == 'TaskUpdate'))
        'task': {
          for (final key in const ['taskId', 'status', 'subject'])
            if (item.input[key] case final value? when '$value'.isNotEmpty)
              key: '$value',
        },
      // The pictures it returned (an image model's, a file read), but for
      // a failed call's.
      if (item.images.isNotEmpty && item.status != ToolStatus.failed)
        'images': _images(item.images),
      // Pictures under way: how many, and of what shape, for their places
      // to show as big as they will be; once its input has come.
      if (item.kind == ToolKind.image && item.input.containsKey('prompt'))
        'making': {
          'count': switch (item.input['count']) {
            final num count => count.toInt().clamp(1, 4),
            _ => 1,
          },
          'size': ?(item.input['size'] as String?),
          'aspect': ?(item.input['aspect_ratio'] as String?),
        },
    },
    AgentItem() => {
      't': 'agent',
      'description': item.description,
      'id': ?item.id,
      'agentType': ?item.agentType,
      'prompt': ?item.prompt,
      'status': item.status.name,
      'tokens': ?item.tokens,
      'toolUses': ?item.toolUses,
      'lastTool': ?item.lastTool,
      'activity': ?item.activity,
      'startedAt': ?item.startedAt?.millisecondsSinceEpoch,
      'duration': ?item.duration?.inMilliseconds,
      'ranBefore': ?item.ranBefore?.inMilliseconds,
      'model': ?item.model,
      if (item.children.isNotEmpty)
        'children': [
          for (final child in item.children)
          encode(
            child,
            session: session,
            botFallback: botFallback,
          ),
        ],
      'result': ?item.result,
      if (item.background) 'background': true,
    },
    NoticeItem(:final compaction) => {
      't': 'notice',
      'kind': item.kind.name,
      'text': item.text,
      if (compaction != null)
        'compaction': {
          if (compaction.auto) 'auto': true,
          if (compaction.tooLong) 'tooLong': true,
          'before': ?compaction.before,
          'after': ?compaction.after,
          'window': ?compaction.window,
        },
    },
    KernelSwitchItem() => {
      't': 'kernel_switch',
      'from': item.fromKernel,
      'to': item.toKernel,
      'fromName': ?item.fromName,
      'toName': ?item.toName,
      'account': ?item.account,
    },
    PlanItem() => {
      't': 'plan',
      'path': item.path,
      'round': item.round,
      'title': ?item.title,
      'text': ?item.text,
      'status': item.status.name,
      'writes': item.writes,
      'feedback': ?item.feedback,
    },
    TerminalItem() => {
      't': 'terminal',
      'command': item.command,
      'output': _tail(item.output),
      'description': ?item.description,
      'status': item.status.name,
      if (item.background) 'background': true,
      'startedAt': ?item.startedAt?.millisecondsSinceEpoch,
    },
    CodeDiffItem() => {
      't': 'diff',
      'fileName': item.fileName,
      'directory': item.directory,
      'lines': [
        for (final line in item.lines)
          [line.type.index, line.lineNumber, line.text],
      ],
      'added': item.added,
      'removed': item.removed,
    },
    LiveStatusItem() => {
      't': 'live',
      'label': item.label,
      if (item.whimsical) 'whimsical': true,
      if (!item.visible) 'visible': false,
      // For the phone's line of figures under it, as the footer's here.
      'startedAt': ?item.startedAt?.millisecondsSinceEpoch,
      'tokens': ?item.output?.tokens,
      'speed': ?item.output?.tokensPerSecond,
      'estimatedSpeed': ?item.output?.estimatedTokensPerSecond,
    },
  };

  /// The item [json] is; null for one of a kind this side does not know
  /// (a newer desktop's).
  static ChatItem? decode(Object? json) {
    if (json is! Map<String, Object?>) return null;
    String text(String key) => json[key] as String? ?? '';
    String? optional(String key) => json[key] as String?;
    int? number(String key) => (json[key] as num?)?.toInt();
    DateTime? time(String key) => switch (number(key)) {
      final ms? => DateTime.fromMillisecondsSinceEpoch(ms),
      null => null,
    };
    Duration? duration(String key) => switch (number(key)) {
      final ms? => Duration(milliseconds: ms),
      null => null,
    };
    T named<T extends Enum>(List<T> values, String key, T fallback) =>
        values.asNameMap()[json[key]] ?? fallback;
    return switch (json['t']) {
      'user' => UserMessageItem(
        text: text('text'),
        queued: json['queued'] == true,
        images: _decodeImages(json['images']),
        worked: duration('worked'),
        stopped: json['stopped'] == true,
        sentAt: time('at'),
        finishedAt: time('finishedAt'),
        fromAgent: json['agent'] as String?,
        fromSession: json['agentSession'] as String?,
        usage: _decodeUsage(json['usage']),
      ),
      'text' => AssistantTextItem(
        ReplySuggestions.write(text('text'), [
          for (final said in json['suggest'] as List? ?? const [])
            if (said is String) said,
        ]),
        at: time('at'),
        finalReply: json['final'] == true,
        worked: duration('worked'),
        usage: _decodeUsage(json['usage']),
      ),
      'thinking' => ThinkingItem(
        text: text('text'),
        tokens: number('tokens') ?? 0,
        seconds: number('seconds'),
        startedAt: time('startedAt'),
      ),
      'tool' => ToolCallItem(
        kind: named(ToolKind.values, 'kind', ToolKind.other),
        target: text('target'),
        detail: optional('detail'),
        path: optional('path'),
        results: [...?(json['results'] as List?)?.whereType<String>()],
        label: optional('label'),
        status: named(ToolStatus.values, 'status', ToolStatus.succeeded),
        output: optional('output'),
        tool: optional('tool'),
        images: _decodeImages(json['images']),
        input: switch ((json['making'], json['browse'])) {
          _ when json['todos'] is List => {
            'todos': [
              for (final todo in json['todos'] as List)
                if (todo is Map)
                  {
                    'content': '${todo['content'] ?? ''}',
                    'status': '${todo['status'] ?? 'pending'}',
                  },
            ],
          },
          _ when json['task'] is Map => {
            for (final key in const ['taskId', 'status', 'subject'])
              if ((json['task'] as Map)[key] case final String value)
                key: value,
          },
          _ when json['sticker'] is String => {'sticker': json['sticker']},
          _ when json['url'] is String => {'url': json['url']},
          _ when json['sent'] is String => {
            'to': botToUser,
            'text': json['sent'],
          },
          (final Map<String, Object?> making, _) => {
            'prompt': '',
            'count': ?making['count'],
            'size': ?making['size'],
            'aspect_ratio': ?making['aspect'],
          },
          (_, final Map<String, Object?> browse) => {
            'action': ?browse['action'],
            if (browse['url'] == true) 'url': '',
          },
          _ => const {},
        },
      ),
      'agent' => AgentItem(
        description: text('description'),
        id: optional('id'),
        agentType: optional('agentType'),
        prompt: optional('prompt'),
        status: named(CommandStatus.values, 'status', CommandStatus.running),
        tokens: number('tokens'),
        toolUses: number('toolUses'),
        lastTool: optional('lastTool'),
        activity: optional('activity'),
        startedAt: time('startedAt'),
        duration: duration('duration'),
        model: optional('model'),
        children: [
          for (final child in (json['children'] as List?) ?? const [])
            ?decode(child),
        ],
        result: optional('result'),
        background: json['background'] == true,
        ranBefore: duration('ranBefore'),
      ),
      'notice' => NoticeItem(
        named(NoticeKind.values, 'kind', NoticeKind.info),
        text('text'),
        compaction: switch (json['compaction']) {
          final Map<String, Object?> note => CompactionNote(
            auto: note['auto'] == true,
            tooLong: note['tooLong'] == true,
            before: (note['before'] as num?)?.toInt(),
            after: (note['after'] as num?)?.toInt(),
            window: (note['window'] as num?)?.toInt(),
          ),
          _ => null,
        },
      ),
      'kernel_switch' => KernelSwitchItem(
        fromKernel: text('from'),
        toKernel: text('to'),
        fromName: optional('fromName'),
        toName: optional('toName'),
        account: optional('account'),
      ),
      'plan' => PlanItem(
        path: text('path'),
        round: number('round') ?? 1,
        title: optional('title'),
        text: optional('text'),
        status: named(PlanStatus.values, 'status', PlanStatus.drafting),
        writes: number('writes') ?? 0,
        feedback: optional('feedback'),
      ),
      'terminal' => TerminalItem(
        command: text('command'),
        output: text('output'),
        description: optional('description'),
        status: named(CommandStatus.values, 'status', CommandStatus.succeeded),
        background: json['background'] == true,
        startedAt: time('startedAt'),
      ),
      'diff' => CodeDiffItem(
        fileName: text('fileName'),
        directory: text('directory'),
        lines: [
          for (final line in (json['lines'] as List?) ?? const [])
            if (line case [final int type, final int number, final String text]
                when type >= 0 && type < DiffLineType.values.length)
              DiffLine(DiffLineType.values[type], number, text),
        ],
        added: number('added'),
        removed: number('removed'),
      ),
      'live' => LiveStatusItem(
        text('label'),
        whimsical: json['whimsical'] == true,
        visible: json['visible'] != false,
        startedAt: time('startedAt'),
        output: switch (json['tokens']) {
          final num tokens => TurnOutput(
            tokens: tokens.toInt(),
            tokensPerSecond: (json['speed'] as num?)?.toDouble(),
            estimatedTokensPerSecond: (json['estimatedSpeed'] as num?)
                ?.toDouble(),
          ),
          _ => null,
        },
      ),
      _ => null,
    };
  }

  static List<Map<String, Object?>> _images(List<ImageAttachment> images) => [
    for (final image in images)
      {
        'data': base64.encode(image.bytes),
        'type': image.mediaType,
        'name': ?image.name,
        'n': ?image.number,
      },
  ];

  static List<ImageAttachment> _decodeImages(Object? json) => [
    for (final image in (json as List?) ?? const [])
      if (image case {'data': final String data, 'type': final String type})
        ImageAttachment(
          bytes: base64.decode(data),
          mediaType: type,
          name: image['name'] as String?,
          number: (image['n'] as num?)?.toInt(),
        ),
  ];

  static Map<String, Object?> _encodeUsage(TurnUsage usage) => {
    'in': ?usage.inputTokens,
    'out': ?usage.outputTokens,
    'speed': ?usage.tokensPerSecond,
    'cost': ?usage.costUsd,
  };

  static TurnUsage? _decodeUsage(Object? raw) => switch (raw) {
    final Map<String, Object?> usage => TurnUsage(
      inputTokens: (usage['in'] as num?)?.toInt(),
      outputTokens: (usage['out'] as num?)?.toInt(),
      tokensPerSecond: (usage['speed'] as num?)?.toDouble(),
      costUsd: (usage['cost'] as num?)?.toDouble(),
    ),
    _ => null,
  };

  static String _same(String id) => id;

  static String? _head(String? text) => text == null || text.length <= maxOutput
      ? text
      : '${text.substring(0, maxOutput)}\n…';

  static String _tail(String text) => text.length <= maxOutput
      ? text
      : '…\n${text.substring(text.length - maxOutput)}';
}

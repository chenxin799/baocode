// The agent-facing conversation search (`conversation_search`): find what
// was said in the user's other conversations without reading them whole.
//
// Two modes share one tool. With a query, a rare-word precheck runs over
// the other conversations' messages first: only a query carrying a rare
// word (in at most a few messages) may hand back pointers, and at most a
// few short ones, never to what this conversation already says. With a
// message_id from such a pointer, the message itself is read with its
// neighbours, a long one in pages by character offset. The snippet around
// a match reuses the search palette's (lib/search/conversation_search.dart).

import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../search/conversation_search.dart' show snippetAt;

/// One user or assistant message of a conversation, as the search sees it.
class SearchableMessage {
  const SearchableMessage({
    required this.sessionId,
    required this.sessionTitle,
    required this.index,
    required this.role,
    required this.text,
  });

  /// The conversation's id, as `session_list` gives it.
  final String sessionId;

  /// The conversation's title, for the pointer's line.
  final String sessionTitle;

  /// The message's item index in its conversation: what [messageId] names.
  final int index;

  /// `user` or `assistant`.
  final String role;

  /// The message whole.
  final String text;

  /// The id a pointer gives and a read takes: `<sessionId>:m<index>`.
  String get messageId => '$sessionId:m$index';

  /// [text] lowercased, for term matching.
  String get lower => text.toLowerCase();
}

/// The searchable messages of [session]: its user and assistant texts, in
/// order, [index] each one's item index (so [SearchableMessage.messageId]
/// finds it again by counting the same way).
List<SearchableMessage> messagesOf(
  String sessionId,
  String sessionTitle,
  ChatSession session,
) {
  final messages = <SearchableMessage>[];
  for (var i = 0; i < session.itemCount; i++) {
    final message = switch (session.itemAt(i)) {
      UserMessageItem(:final text) when text.trim().isNotEmpty =>
        SearchableMessage(
          sessionId: sessionId,
          sessionTitle: sessionTitle,
          index: i,
          role: 'user',
          text: text,
        ),
      AssistantTextItem(:final text) when text.trim().isNotEmpty =>
        SearchableMessage(
          sessionId: sessionId,
          sessionTitle: sessionTitle,
          index: i,
          role: 'assistant',
          text: text,
        ),
      _ => null,
    };
    if (message != null) messages.add(message);
  }
  return messages;
}

/// The thresholds of the precheck and the caps of what it hands back.
///
/// A term is rare in at most [rareMaxMessages] messages, very rare in at
/// most [veryRareMaxMessages]. For Chinese the terms are two-character
/// bigrams of a run of ideographs (Chinese has no word spaces to split
/// on): a common bigram (之前, 我们, …) quickly passes the message cap,
/// which keeps the defaults conservative there without a separate
/// threshold. Pointer text is capped at [maxPointerTokens] by
/// [estimateTokens], the reading of one message at [readPageChars]
/// characters a page.
class ConversationSearchConfig {
  const ConversationSearchConfig({
    this.rareMaxMessages = 5,
    this.veryRareMaxMessages = 1,
    this.maxPointers = 3,
    this.maxPointerTokens = 400,
    this.contextRadius = 3,
    this.readPageChars = 2000,
    this.neighborClipChars = 800,
  });

  /// At most this many messages carry a term for it to count as rare.
  final int rareMaxMessages;

  /// At most this many for it to count as very rare: one such term alone
  /// passes the precheck.
  final int veryRareMaxMessages;

  /// The most pointers a search hands back.
  final int maxPointers;

  /// The most tokens all the pointers together may take.
  final int maxPointerTokens;

  /// How many messages before and after a read one are read with it.
  final int contextRadius;

  /// How many characters of the read message one read hands back.
  final int readPageChars;

  /// How far a neighbour is clipped in a read, with the rest named.
  final int neighborClipChars;
}

/// How rare a term is in the corpus.
enum TermRarity { absent, common, rare, veryRare }

/// The rarity of a term in [messageCount] messages, under [config].
TermRarity rarityOf(int messageCount, ConversationSearchConfig config) =>
    messageCount <= 0
    ? TermRarity.absent
    : messageCount <= config.veryRareMaxMessages
    ? TermRarity.veryRare
    : messageCount <= config.rareMaxMessages
    ? TermRarity.rare
    : TermRarity.common;

/// Roughly how many tokens [text] takes: an ideograph a token, other
/// characters four to a token. Enough to hold a cap honestly, not to
/// price a call.
int estimateTokens(String text) {
  var ideographs = 0;
  var other = 0;
  for (final rune in text.runes) {
    if (_isIdeograph(rune)) {
      ideographs++;
    } else {
      other++;
    }
  }
  return ideographs + (other + 3) ~/ 4;
}

bool _isIdeograph(int rune) =>
    (rune >= 0x3400 && rune <= 0x4DBF) ||
    (rune >= 0x4E00 && rune <= 0x9FFF) ||
    (rune >= 0x3040 && rune <= 0x30FF) ||
    (rune >= 0xAC00 && rune <= 0xD7AF) ||
    (rune >= 0xF900 && rune <= 0xFAFF);

final _wordTerm = RegExp(r'[a-z0-9_][a-z0-9_-]*');
final _ideographRun = RegExp(
  r'[\u3400-\u4dbf\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]+',
);

/// The terms [query] is prechecked by: its words (two or more letters,
/// digits or `_`, lowercased), and for a run of ideographs its
/// two-character bigrams (a one-character run its character). Chinese
/// words have no spaces: a bigram a common pairing is counted common
/// soon, which is the conservative default the thresholds want.
List<String> extractTerms(String query) {
  final lower = query.toLowerCase();
  final terms = <String>{};
  for (final match in _wordTerm.allMatches(lower)) {
    final term = match.group(0)!.replaceAll(RegExp(r'[-_]+$'), '');
    if (term.length >= 2) terms.add(term);
  }
  for (final match in _ideographRun.allMatches(lower)) {
    final run = match.group(0)!;
    if (run.length == 1) {
      terms.add(run);
    } else {
      for (var i = 0; i + 2 <= run.length; i++) {
        terms.add(run.substring(i, i + 2));
      }
    }
  }
  return terms.toList();
}

/// Whether [query] asks after an earlier say-so in so many words: the
/// precheck then passes on the asking alone.
bool hasTemporalCue(String query) =>
    query.contains('之前') || query.contains('上次');

/// How many of [corpus]'s messages each of [terms] is in.
Map<String, int> termFrequencies(
  Iterable<String> terms,
  List<SearchableMessage> corpus,
) {
  final lowers = [for (final message in corpus) message.lower];
  return {
    for (final term in terms)
      term: lowers.where((lower) => lower.contains(term)).length,
  };
}

/// The precheck's verdict on [query] over [corpus]: its terms and how
/// rare each is, and whether pointers may be given at all. Passing takes
/// a very rare term, or two rare ones, or the temporal cue (之前 / 上次).
class SearchPrecheck {
  const SearchPrecheck({
    required this.query,
    required this.terms,
    required this.frequencies,
    required this.hasCue,
    required this.passes,
    this.config = const ConversationSearchConfig(),
  });

  final String query;
  final List<String> terms;

  /// Messages carrying each term.
  final Map<String, int> frequencies;

  /// Whether the query carries the temporal cue.
  final bool hasCue;

  /// Whether pointers may be given.
  final bool passes;

  /// The thresholds the verdict was by.
  final ConversationSearchConfig config;

  /// The terms rare in sentences, each with its message count.
  List<String> get rareTerms => [
    for (final term in terms)
      if (rarityOf(frequencies[term] ?? 0, config)
          case TermRarity.rare || TermRarity.veryRare)
        term,
  ];

  /// The terms very rare in sentences.
  List<String> get veryRareTerms => [
    for (final term in terms)
      if (rarityOf(frequencies[term] ?? 0, config) == TermRarity.veryRare)
        term,
  ];

  /// Why no pointer is given, with the counts that refused it: what a
  /// common query is told instead of a snippet of everywhere.
  String get refusal {
    final counts = terms.isEmpty
        ? 'it has no searchable term'
        : terms
              .map((term) => '"$term" in ${frequencies[term] ?? 0} messages')
              .join(', ');
    final rare = config.rareMaxMessages;
    final veryRare = config.veryRareMaxMessages;
    return 'No pointer for "$query": $counts. A pointer takes a term in '
        'at most $veryRare message, two terms in at most $rare each, or '
        '之前/上次 in the query. Name the rarer word or phrase from what '
        'was said, and search again.';
  }
}

/// Runs the precheck of [query] over [corpus].
SearchPrecheck precheckQuery(
  String query,
  List<SearchableMessage> corpus, {
  ConversationSearchConfig config = const ConversationSearchConfig(),
}) {
  final terms = extractTerms(query);
  final frequencies = termFrequencies(terms, corpus);
  var rare = 0;
  var veryRare = 0;
  for (final term in terms) {
    switch (rarityOf(frequencies[term] ?? 0, config)) {
      case TermRarity.veryRare:
        veryRare++;
      case TermRarity.rare:
        rare++;
      case TermRarity.absent || TermRarity.common:
    }
  }
  final cue = hasTemporalCue(query);
  return SearchPrecheck(
    query: query,
    terms: terms,
    frequencies: frequencies,
    hasCue: cue,
    passes: veryRare > 0 || rare >= 2 || cue,
    config: config,
  );
}

/// One hit: [message] with the terms it matched, and a snippet of it
/// around the rarest of them (the palette's [snippetAt]).
class SearchPointer {
  const SearchPointer({
    required this.message,
    required this.matchedTerms,
    required this.snippet,
  });

  final SearchableMessage message;
  final List<String> matchedTerms;
  final String snippet;

  /// This pointer as one line, [number] of the pointers given.
  String format(int number) =>
      '$number. ${message.messageId} (${message.sessionTitle}, '
      '${message.role}) matched: ${matchedTerms.join(', ')} '
      '"${snippet.replaceAll('"', "'")}"';
}

/// Whether [message]'s text is already in the asking conversation, in
/// [inContextTexts]: an exact say-so, or a long one inside the other's
/// text or the other's inside it. A pointer there would say again what
/// is already in the asker's context.
bool _alreadyInContext(SearchableMessage message, List<String> inContextTexts) {
  final text = message.text.trim();
  for (final said in inContextTexts) {
    final saidTrimmed = said.trim();
    if (saidTrimmed.isEmpty) continue;
    if (text == saidTrimmed) return true;
    if (saidTrimmed.length >= 20 && text.contains(saidTrimmed)) return true;
    if (text.length >= 20 && saidTrimmed.contains(text)) return true;
  }
  return false;
}

/// The hits of [query] in [corpus] the precheck lets through: empty
/// where it refuses, or where every hit is already in the asking
/// conversation ([inContextTexts], its messages' texts). A hit carries a
/// rare (or very rare) term, or — the cue alone having passed it — at
/// least two of the query's terms (or the query whole). Best matches
/// first: most very-rare terms matched, then most rare, then earliest
/// in [corpus] (its newest conversation first, as the caller passes
/// it), then latest in its conversation.
List<SearchPointer> findPointers(
  String query,
  List<SearchableMessage> corpus, {
  List<String> inContextTexts = const [],
  ConversationSearchConfig config = const ConversationSearchConfig(),
}) {
  final precheck = precheckQuery(query, corpus, config: config);
  if (!precheck.passes) return const [];

  bool isRare(String term) =>
      rarityOf(precheck.frequencies[term] ?? 0, config) ==
          TermRarity.rare ||
      rarityOf(precheck.frequencies[term] ?? 0, config) ==
          TermRarity.veryRare;

  final scored = <({SearchPointer pointer, int score, int position})>[];
  final lowerQuery = query.toLowerCase();
  for (var position = 0; position < corpus.length; position++) {
    final message = corpus[position];
    if (_alreadyInContext(message, inContextTexts)) continue;
    final matched = [
      for (final term in precheck.terms)
        if (message.lower.contains(term)) term,
    ];
    if (matched.isEmpty) continue;
    final rareMatched = [for (final term in matched) if (isRare(term)) term];
    // A hit carries a rare term; the temporal cue alone instead takes
    // a hit carrying at least two of the query's terms, or it whole.
    final eligible =
        rareMatched.isNotEmpty ||
        (precheck.hasCue &&
            (matched.length >= 2 || message.lower.contains(lowerQuery)));
    if (!eligible) continue;
    // The snippet is around the rarest matched term, earliest where
    // several tie, as the palette cuts it.
    matched.sort((a, b) {
      final byRarity = (precheck.frequencies[b] ?? 0).compareTo(
        precheck.frequencies[a] ?? 0,
      );
      if (byRarity != 0) return byRarity;
      return message.lower.indexOf(a).compareTo(message.lower.indexOf(b));
    });
    final best = matched.first;
    final at = message.lower.indexOf(best);
    final snippet = snippetAt(
      message.sessionId,
      message.text,
      at,
      best.length,
    ).snippet;
    final veryRareMatched = matched
        .where(
          (term) =>
              rarityOf(precheck.frequencies[term] ?? 0, config) ==
              TermRarity.veryRare,
        )
        .length;
    scored.add((
      pointer: SearchPointer(
        message: message,
        matchedTerms: matched,
        snippet: snippet,
      ),
      score: veryRareMatched * 100 + rareMatched.length,
      position: position,
    ));
  }
  scored.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byPosition = a.position.compareTo(b.position);
    if (byPosition != 0) return byPosition;
    return b.pointer.message.index.compareTo(a.pointer.message.index);
  });
  return [for (final hit in scored) hit.pointer];
}

/// [pointers] as the agent reads them, capped: at most
/// [ConversationSearchConfig.maxPointers] of them and
/// [ConversationSearchConfig.maxPointerTokens] tokens together under
/// [estimateTokens]. A pointer that would pass the token cap alone is
/// cut to fit what is left of it; past that, no more are given.
String formatPointers(
  List<SearchPointer> pointers, {
  ConversationSearchConfig config = const ConversationSearchConfig(),
}) {
  final lines = <String>[];
  var tokens = 0;
  for (var i = 0; i < pointers.length && lines.length < config.maxPointers; i++) {
    final pointer = pointers[i];
    var line = pointer.format(lines.length + 1);
    var cost = estimateTokens(line);
    if (tokens + cost > config.maxPointerTokens) {
      // Cut the snippet to what the budget left has room for.
      final room = config.maxPointerTokens - tokens;
      if (room <= 0) break;
      final skeleton = SearchPointer(
        message: pointer.message,
        matchedTerms: pointer.matchedTerms,
        snippet: '',
      ).format(lines.length + 1);
      final budget = room - estimateTokens(skeleton) - 1;
      if (budget < 8) break;
      var snippet = pointer.snippet;
      while (snippet.isNotEmpty && estimateTokens(snippet) > budget) {
        snippet = snippet.substring(0, snippet.length - 1);
      }
      line = SearchPointer(
        message: pointer.message,
        matchedTerms: pointer.matchedTerms,
        snippet: '$snippet…',
      ).format(lines.length + 1);
      cost = estimateTokens(line);
      if (tokens + cost > config.maxPointerTokens) break;
    }
    lines.add(line);
    tokens += cost;
  }
  return lines.join('\n');
}

/// Searches [corpus] for [query] as the tool answers: the precheck's
/// refusal where it refuses, no match where it passes but nothing
/// outside the asking conversation matches, else the pointers.
String searchConversations(
  String query,
  List<SearchableMessage> corpus, {
  List<String> inContextTexts = const [],
  ConversationSearchConfig config = const ConversationSearchConfig(),
}) {
  final precheck = precheckQuery(query, corpus, config: config);
  if (!precheck.passes) return precheck.refusal;
  final pointers = findPointers(
    query,
    corpus,
    inContextTexts: inContextTexts,
    config: config,
  );
  if (pointers.isEmpty) {
    return 'No match outside this conversation for "$query": the rare-word '
        'precheck passed, but no other conversation says it, or what says '
        'it is already in this conversation.';
  }
  final shown = formatPointers(pointers, config: config);
  final count = shown.isEmpty ? 0 : shown.split('\n').length;
  return [
    'Matches for "$query" (read one whole with its neighbours: '
        'conversation_search(message_id: "<id>"), a long one on with '
        'offset):',
    shown,
    if (count < pointers.length)
      '(${pointers.length - count} more match(es) not shown: at most '
          '${config.maxPointers} pointers and ${config.maxPointerTokens} '
          'tokens are given.)',
  ].join('\n');
}

/// [messageId]'s session and item index, as [SearchableMessage.messageId]
/// writes it; null where [messageId] is not one.
({String sessionId, int index})? parseMessageId(String messageId) {
  final at = messageId.lastIndexOf(':m');
  if (at < 0) return null;
  final index = int.tryParse(messageId.substring(at + 2));
  if (index == null || index < 0) return null;
  return (sessionId: messageId.substring(0, at), index: index);
}

/// The message [messageId] names in [sessionMessages]; null for none.
SearchableMessage? messageById(
  List<SearchableMessage> sessionMessages,
  String messageId,
) {
  final parsed = parseMessageId(messageId);
  if (parsed == null) return null;
  for (final message in sessionMessages) {
    if (message.sessionId == parsed.sessionId &&
        message.index == parsed.index) {
      return message;
    }
  }
  return null;
}

/// [messageId] read whole with [ConversationSearchConfig.contextRadius]
/// searchable messages before and after it in [sessionMessages], the
/// message itself in pages of [ConversationSearchConfig.readPageChars]
/// characters from [offset]: a long one is continued by calling again
/// with the offset given at its end. Neighbours are clipped at
/// [ConversationSearchConfig.neighborClipChars]. Throws [ArgumentError]
/// where the id names no message here, or the offset is past its text.
String formatMessageContext(
  List<SearchableMessage> sessionMessages,
  String messageId, {
  int offset = 0,
  bool loaded = true,
  ConversationSearchConfig config = const ConversationSearchConfig(),
}) {
  final target = messageById(sessionMessages, messageId);
  if (target == null) {
    throw ArgumentError(
      'No message "$messageId" in this conversation. A pointer gives '
      'the id as <session>:m<index>.',
    );
  }
  final text = target.text;
  if (offset < 0 || offset > text.length) {
    throw ArgumentError(
      'offset $offset is past "${target.messageId}" (${text.length} '
      'characters).',
    );
  }
  final at = sessionMessages.indexOf(target);
  final from = (at - config.contextRadius).clamp(0, at);
  final to = (at + config.contextRadius + 1).clamp(at + 1, sessionMessages.length);

  String clipped(SearchableMessage message) {
    final body = message.text;
    if (body.length <= config.neighborClipChars) return body;
    return '${body.substring(0, config.neighborClipChars)}… '
        '(${body.length - config.neighborClipChars} more characters in '
        '${message.messageId})';
  }

  final end = (offset + config.readPageChars).clamp(offset, text.length);
  final chunk = text.substring(offset, end);
  final more = end < text.length;
  return [
    '"${target.sessionTitle}" ${target.messageId} (${target.role}), '
        'characters $offset–$end of ${text.length}'
        '${loaded ? '' : '. Its history was still loading: this may be incomplete.'}',
    chunk,
    if (more)
      'More: conversation_search(message_id: "${target.messageId}", '
          'offset: $end)',
    if (from < at) ...[
      'Before:',
      for (var i = from; i < at; i++)
        '[${sessionMessages[i].messageId}] ${sessionMessages[i].role}: '
            '${clipped(sessionMessages[i])}',
    ],
    if (at + 1 < to) ...[
      'After:',
      for (var i = at + 1; i < to; i++)
        '[${sessionMessages[i].messageId}] ${sessionMessages[i].role}: '
            '${clipped(sessionMessages[i])}',
    ],
  ].join('\n');
}

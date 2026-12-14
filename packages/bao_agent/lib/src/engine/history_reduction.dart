import '../util/json.dart';

/// History repairs and placeholder down-sampling for a conversation that
/// does not fit the model's context.
///
/// [repairToolRounds] settles a message list into the only shape the
/// Messages API accepts: it starts with a user message, no two messages in
/// a row share a role, no message is empty, and every `tool_use` is answered
/// by a `tool_result` first in the user message after it — a result for no
/// call is left out, a call with no result gets the `[Tool call
/// interrupted: no result]` placeholder [SessionStore] itself writes (see
/// `toApiMessages`). Nothing here touches the messages it is given: every
/// function works on deep copies and returns a new list.
///
/// On top of that sit two cheaper ways to make a too-long prompt fit before
/// any history is dropped outright, the ladder [Compaction] walks when the
/// API refuses a prompt as too long: `hall` replaces the body of every old
/// `tool_result` with the [toolResultRemovedPlaceholder] placeholder, and
/// `hvideo` does that and also replaces `image`/`document` media blocks
/// with the [mediaRemovedPlaceholder] placeholder. A result already at (or
/// below) placeholder size is left alone: swapping it would grow the
/// prompt, not shrink it.

/// What an old `tool_result` becomes under `hall` down-sampling.
const toolResultRemovedPlaceholder =
    '[Tool result removed by context compaction.]';

/// What an `image`/`document` block becomes under `hvideo` down-sampling.
const mediaRemovedPlaceholder = '[Media removed by context compaction.]';

/// The result written for a call nobody answered, as in `toApiMessages`.
const interruptedToolResultPlaceholder = '[Tool call interrupted: no result]';

/// [messages] settled so the API takes them: see the library comment.
List<Map<String, Object?>> repairToolRounds(
  List<Map<String, Object?>> messages,
) {
  // Normalize and copy each message, merging neighbours of one role the
  // way `toApiMessages` does, and drop whatever cannot be sent: a block
  // without a type, empty text, a call without its id, a result without
  // the id it answers.
  final merged = <Map<String, Object?>>[];
  for (final message in messages) {
    final role = message['role'];
    if (role != 'user' && role != 'assistant') continue;
    final blocks = _normalizedBlocks(message['content']);
    if (blocks.isEmpty) continue;
    if (merged.isNotEmpty && merged.last['role'] == role) {
      (merged.last['content'] as List<Map<String, Object?>>).addAll(blocks);
    } else {
      merged.add({'role': role, 'content': blocks});
    }
  }
  // The conversation starts with the user. An answer before the first user
  // turn goes, and with it any claim its results below made on pairing.
  while (merged.isNotEmpty && merged.first['role'] != 'user') {
    merged.removeAt(0);
  }

  // Each call answered, its result first in the message after it, in the
  // order of the calls; a result for a call of no answer before it, and a
  // second result for one call, are left out.
  final settled = <Map<String, Object?>>[];
  for (var i = 0; i < merged.length; i++) {
    final message = merged[i];
    final blocks = message['content'] as List<Map<String, Object?>>;
    if (message['role'] == 'assistant') {
      _dedupeToolUses(blocks);
      settled.add(message);
      final calls = _toolUseIds(blocks);
      if (calls.isEmpty) continue;
      final answered = <String, Map<String, Object?>>{};
      final others = <Map<String, Object?>>[];
      if (i + 1 < merged.length && merged[i + 1]['role'] == 'user') {
        for (final block
            in merged[i + 1]['content'] as List<Map<String, Object?>>) {
          final id = block['tool_use_id'];
          if (block['type'] == 'tool_result' &&
              id is String &&
              calls.contains(id) &&
              !answered.containsKey(id)) {
            answered[id] = block;
          } else if (block['type'] != 'tool_result') {
            others.add(block);
          }
          // An orphan or duplicate result is dropped.
        }
        merged[i + 1]['content'] = [
          for (final call in calls)
            answered[call] ??
                {
                  'type': 'tool_result',
                  'tool_use_id': call,
                  'content': interruptedToolResultPlaceholder,
                  'is_error': true,
                },
          ...others,
        ];
      } else {
        settled.add({
          'role': 'user',
          'content': [
            for (final call in calls)
              {
                'type': 'tool_result',
                'tool_use_id': call,
                'content': interruptedToolResultPlaceholder,
                'is_error': true,
              },
          ],
        });
      }
      continue;
    }
    settled.add(message);
  }

  // Results whose answer was cut away above (the first message, say) are
  // refused, and a message left with nothing goes. Dropping an emptied
  // first user message can expose an assistant at the head, whose results
  // the next user message then answers to nobody: sweep until the head
  // is a user message holding no orphan results.
  _dropOrphanResults(settled);
  settled.removeWhere(
    (m) => (m['content'] as List<Map<String, Object?>>).isEmpty,
  );
  while (settled.isNotEmpty && settled.first['role'] != 'user') {
    settled.removeAt(0);
    _dropOrphanResults(settled);
    settled.removeWhere(
      (m) => (m['content'] as List<Map<String, Object?>>).isEmpty,
    );
  }
  return settled;
}

/// [repairToolRounds], under the name the pairing step usually goes by.
List<Map<String, Object?>> settleToolRounds(
  List<Map<String, Object?>> messages,
) => repairToolRounds(messages);

/// `hall`: [messages] repaired, with the body of every `tool_result`
/// replaced by the [toolResultRemovedPlaceholder] placeholder — the ids
/// and error flags kept, so the pairing is untouched. A result already the
/// placeholder, or no larger than it, is left as it is.
List<Map<String, Object?>> reduceAllToolResults(
  List<Map<String, Object?>> messages,
) {
  final repaired = repairToolRounds(messages);
  for (final message in repaired) {
    for (final block in message['content'] as List<Map<String, Object?>>) {
      if (block['type'] != 'tool_result') continue;
      if (_isPlaceholder(block['content'], toolResultRemovedPlaceholder)) {
        continue;
      }
      if (_contentSize(block['content']) <= toolResultRemovedPlaceholder.length) {
        continue;
      }
      block['content'] = toolResultRemovedPlaceholder;
    }
  }
  return repaired;
}

/// `hvideo`: [messages] at `hall`, with every `image`/`document` block —
/// at the top of a message or nested in a `tool_result`'s content —
/// replaced by a text block carrying the [mediaRemovedPlaceholder]
/// placeholder.
List<Map<String, Object?>> reduceMediaBlocks(
  List<Map<String, Object?>> messages,
) {
  final reduced = reduceAllToolResults(messages);
  for (final message in reduced) {
    final blocks = message['content'] as List<Map<String, Object?>>;
    for (var i = 0; i < blocks.length; i++) {
      blocks[i] = _reduceMediaBlock(blocks[i]);
    }
  }
  return repairToolRounds(reduced);
}

/// Blocks of one message as fresh copies the API takes: a string is one
/// text block, and empty text, a call with no id and a result answering
/// nothing named are left out.
List<Map<String, Object?>> _normalizedBlocks(Object? content) {
  if (content is String) {
    return content.trim().isEmpty
        ? const []
        : [
            {'type': 'text', 'text': content},
          ];
  }
  final blocks = <Map<String, Object?>>[];
  for (final raw in asList(content)) {
    if (raw is! Map) continue;
    final block = (deepCopy(raw) as Map).cast<String, Object?>();
    final type = block['type'];
    if (type is! String || type.isEmpty) continue;
    if (type == 'text' && '${block['text'] ?? ''}'.trim().isEmpty) continue;
    if (type == 'tool_use' &&
        (block['id'] is! String || (block['id'] as String).isEmpty)) {
      continue;
    }
    if (type == 'tool_result' &&
        (block['tool_use_id'] is! String ||
            (block['tool_use_id'] as String).isEmpty)) {
      continue;
    }
    blocks.add(block);
  }
  return blocks;
}

/// The ids of [blocks]' calls, in order, a repeated id counted once.
List<String> _toolUseIds(List<Map<String, Object?>> blocks) => [
  for (final block in blocks)
    if (block['type'] == 'tool_use' && block['id'] is String)
      block['id'] as String,
];

/// One call per id in an answer: a second `tool_use` with an id already
/// there would leave the API with two calls it cannot tell apart.
void _dedupeToolUses(List<Map<String, Object?>> blocks) {
  final seen = <String>{};
  blocks.removeWhere(
    (block) =>
        block['type'] == 'tool_use' &&
        block['id'] is String &&
        !seen.add(block['id'] as String),
  );
}

/// Results in a user message that do not answer the answer right before
/// them are left out (the pairing pass already handled every user message
/// that follows an answer with calls).
void _dropOrphanResults(List<Map<String, Object?>> messages) {
  for (var i = 0; i < messages.length; i++) {
    if (messages[i]['role'] != 'user') continue;
    final before = i > 0 ? messages[i - 1] : null;
    final calls = {
      if (before != null && before['role'] == 'assistant')
        for (final block in before['content'] as List<Map<String, Object?>>)
          if (block['type'] == 'tool_use') block['id'],
    };
    (messages[i]['content'] as List<Map<String, Object?>>).removeWhere(
      (block) =>
          block['type'] == 'tool_result' &&
          !calls.contains(block['tool_use_id']),
    );
  }
}

/// Whether [content] already is exactly [placeholder]: the string itself,
/// or a single text block carrying it.
bool _isPlaceholder(Object? content, String placeholder) {
  if (content is String) return content == placeholder;
  if (content is List && content.length == 1 && content.first is Map) {
    final part = (content.first as Map).cast<String, Object?>();
    return part['type'] == 'text' && part['text'] == placeholder;
  }
  return false;
}

/// How much room [content] takes, counting the strings in it and the shape
/// around them (a media block's base64 counts in full).
int _contentSize(Object? content) {
  if (content == null) return 0;
  if (content is String) return content.length;
  var size = 0;
  void walk(Object? value) {
    if (value is String) {
      size += value.length;
    } else if (value is Map) {
      value.forEach((key, element) {
        size += '$key'.length;
        walk(element);
      });
    } else if (value is List) {
      for (final element in value) {
        walk(element);
      }
    } else if (value != null) {
      size += '$value'.length;
    }
  }

  walk(content);
  return size;
}

/// [block] with its media gone: an `image`/`document` block becomes the
/// placeholder text, and media nested in a block's content list (a
/// `tool_result` carrying a picture) likewise.
Map<String, Object?> _reduceMediaBlock(Map<String, Object?> block) {
  if (block['type'] == 'image' || block['type'] == 'document') {
    return {'type': 'text', 'text': mediaRemovedPlaceholder};
  }
  final content = block['content'];
  if (content is List) {
    block['content'] = [
      for (final raw in content)
        raw is Map
            ? _reduceMediaBlock(raw.cast<String, Object?>())
            : raw,
    ];
  }
  return block;
}

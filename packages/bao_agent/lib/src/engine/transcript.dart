import 'dart:convert';
import 'dart:math' as math;

import '../util/json.dart';

/// [messages] (as the API takes them) told as plain text, for the small
/// model's errands: what was said, and briefly what tools did. The most
/// recent [maxChars] at most.
String transcriptText(
  List<Map<String, Object?>> messages, {
  int maxChars = 30000,
  bool withTools = true,
}) {
  List<String> partsOf(Map<String, Object?> message) {
    final parts = <String>[];
    final role = message['role'] == 'assistant' ? 'Assistant' : 'User';
    final content = message['content'];
    if (content is String) {
      if (!_note(content)) parts.add('$role: ${content.trim()}');
      return parts;
    }
    for (final raw in asList(content)) {
      final block = asMap(raw);
      switch (block['type']) {
        case 'text':
          final text = '${block['text'] ?? ''}'.trim();
          if (text.isNotEmpty && !_note(text)) parts.add('$role: $text');
        case 'tool_use' when withTools:
          final input = jsonEncode(block['input']);
          parts.add(
            'Assistant called ${block['name']}: '
            '${input.length > 300 ? '${input.substring(0, 300)}…' : input}',
          );
        case 'tool_result' when withTools:
          final text = _resultText(block['content']).trim();
          parts.add(
            'Tool result${block['is_error'] == true ? ' (error)' : ''}: '
            '${text.length > 400 ? '${text.substring(0, 400)}…' : text}',
          );
      }
    }
    return parts;
  }

  // Built from the end: only as many messages as fill maxChars are read.
  final chunks = <String>[];
  var length = 0;
  var i = messages.length - 1;
  for (; i >= 0 && length < maxChars; i--) {
    final parts = partsOf(messages[i]);
    if (parts.isEmpty) continue;
    final chunk = parts.join('\n\n');
    if (chunks.isNotEmpty) length += 2;
    length += chunk.length;
    chunks.add(chunk);
  }
  final text = chunks.reversed.join('\n\n');
  var truncated = length > maxChars;
  if (!truncated && length == maxChars && i >= 0) {
    for (; i >= 0; i--) {
      if (partsOf(messages[i]).isNotEmpty) {
        truncated = true;
        break;
      }
    }
  }
  return truncated ? '…${text.substring(text.length - maxChars)}' : text;
}

bool _note(String text) =>
    text.trimLeft().startsWith('<system-reminder>') ||
    text.trimLeft().startsWith('[Request interrupted');

String _resultText(Object? content) => switch (content) {
  final String text => text,
  final List<Object?> blocks => [
    for (final block in blocks)
      if (asMap(block)['type'] == 'text')
        '${asMap(block)['text']}'
      else if (asMap(block)['type'] == 'image')
        '[image]',
  ].join('\n'),
  _ => '',
};

/// About how many tokens [value] (a message, a list of them, a schema)
/// takes: four characters each, an image about 1,600.
int estimateTokens(Object? value) {
  var images = 0;
  void count(Object? v) {
    if (v is Map) {
      if (v['type'] == 'image' || v['type'] == 'document') images++;
      v.values.forEach(count);
    } else if (v is List) {
      v.forEach(count);
    }
  }

  count(value);
  final text = jsonEncode(_withoutData(value));
  return text.length ~/ 4 + images * 1600;
}

/// A conservative BPE-ish estimate of the tokens [text] takes, for the
/// compaction fits check. `estimateTokens` counts four characters a token,
/// which undercounts scripts written in one code point a character (Chinese,
/// Japanese, …) several times over. This is an approximation, not an exact
/// BPE count: CJK/fullwidth code points cost about one token each (as the
/// Claude tokenizer and MiniMax's CJK-aware fallback do), emoji and other
/// multibyte symbols about two, and ASCII about a quarter. The larger of
/// that and `estimateTokens` (which includes JSON escaping) wins.
int estimateTextTokens(String text) {
  var ascii = 0;
  var cjk = 0;
  var symbol = 0;
  for (final rune in text.runes) {
    if (rune < 128) {
      ascii++;
    } else if (_isCjk(rune)) {
      cjk++;
    } else {
      symbol++;
    }
  }
  final estimate = ascii ~/ 4 + cjk + symbol * 2;
  return math.max(estimateTokens(text), estimate);
}

/// CJK and fullwidth ranges that cost roughly one BPE token per character:
/// CJK symbols/punctuation, kana, CJK Ext-A, unified ideographs,
/// compatibility ideographs, halfwidth/fullwidth forms, Hangul and Ext-B+.
bool _isCjk(int rune) =>
    (rune >= 0x3000 && rune <= 0x303F) ||
    (rune >= 0x3040 && rune <= 0x30FF) ||
    (rune >= 0x3400 && rune <= 0x4DBF) ||
    (rune >= 0x4E00 && rune <= 0x9FFF) ||
    (rune >= 0xF900 && rune <= 0xFAFF) ||
    (rune >= 0xFF00 && rune <= 0xFFEF) ||
    (rune >= 0xAC00 && rune <= 0xD7AF) ||
    (rune >= 0x20000 && rune <= 0x2FA1F);

Object? _withoutData(Object? value) => switch (value) {
  final Map<Object?, Object?> map => {
    for (final MapEntry(:key, :value) in map.entries)
      '$key': key == 'data' && value is String && value.length > 200
          ? ''
          : _withoutData(value),
  },
  final List<Object?> list => [for (final item in list) _withoutData(item)],
  _ => value,
};

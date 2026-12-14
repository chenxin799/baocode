import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../api/model_catalog.dart';
import '../util/json.dart';
import 'transcript.dart';

/// The request-copy projection: what is sent to the model is a copy of
/// the stored conversation, shaped for the model it is sent to. The
/// stored chain is never touched here, and when nothing needs shaping
/// the input list goes out as it came in — byte for byte, so a prompt
/// cache prefix built on it still holds.

/// The most images one request carries when neither the model nor the
/// environment (`BAOCODE_MAX_IMAGES_PER_REQUEST`) says otherwise.
const defaultMaxImagesPerRequest = 20;

/// Where a signed thinking block from an incompatible model lands: as
/// plain text between these marks, its words kept, its signature gone.
const priorThinkingOmitted = '[Prior redacted thinking omitted.]';

/// How much of an old tool result a model switch leaves behind, in
/// characters, before the note that the rest was omitted.
const trimmedToolResultChars = 512;
const trimmedToolResultNote =
    '...[Earlier tool output omitted after model switch; '
    're-read if needed.]';

const earlierImageAfterSwitch = '[Earlier image omitted after model switch.]';
const earlierDocumentAfterSwitch =
    '[Earlier document omitted after model switch.]';

/// Shapes [messages] for [target] and returns what to send.
///
/// [messageSourceModelIds], when given, is parallel to [messages]: the
/// model that made each one (see `toApiMessagesWithSources`). Without
/// it, [sourceModelId]/[source] speak for every message, and with
/// neither, a thinking block is kept only when [target] carries the
/// native signature binding itself.
///
/// Three things can change the copy, and nothing else does:
///
/// - a native `thinking`/`redacted_thinking` block whose maker is not
///   [target] or a compatible sibling becomes portable text (the API
///   would refuse the other's signature);
/// - an image whose header says it is under 8px on a side, or wider
///   than 200:1, becomes a note saying its dimensions; an image whose
///   size cannot be read is sent as it came;
/// - with more images than the per-request limit (see
///   [ModelInfo.maxImagesPerRequest] and the environment), the earliest
///   over the limit become a note. A model with
///   [ModelInfo.thinkingPrefixBinding] is exempt: editing its prefix
///   on the request side would forfeit the cache, so compaction owns
///   its history instead.
///
/// On top of those, a cross-model switch ([modelSwitched], or a source
/// model other than [target]) onto a model without the binding, with
/// the conversation over 65% of its window, folds what precedes the
/// last five user turns: media to notes, long tool results to a
/// preview. The stored history keeps everything.
List<Map<String, Object?>> projectOutboundMessages(
  List<Map<String, Object?>> messages, {
  required ModelInfo target,
  ModelCatalog? catalog,
  List<String?>? messageSourceModelIds,
  String? sourceModelId,
  ModelInfo? source,
  Map<String, String> environment = const {},
  bool modelSwitched = false,
}) {
  final limit = _imageLimit(target, environment);
  final sources = [
    for (var i = 0; i < messages.length; i++)
      _sourceIdAt(i, messageSourceModelIds, sourceModelId),
  ];
  ModelInfo infoFor(String id) =>
      catalog?.info(id) ??
      (source != null && source.id == id ? source : ModelInfo.unknown(id));
  bool sameModel(String a, String b) =>
      catalog != null ? catalog.resolve(a) == catalog.resolve(b) : a == b;

  bool thinkingKept(int at) {
    final madeBy = sources[at];
    if (madeBy == null) return target.thinkingPrefixBinding;
    return target.thinkingCompatibleWith(infoFor(madeBy));
  }

  final switched =
      modelSwitched ||
      sources.any((id) => id != null && !sameModel(id, target.id)) ||
      (source != null && !sameModel(source.id, target.id));
  final overWaterline =
      target.contextWindow > 0 &&
      estimateTokens(messages) > target.contextWindow * 0.65;
  final trim = !target.thinkingPrefixBinding && switched && overWaterline;

  var dirty = false;
  for (var i = 0; i < messages.length && !dirty; i++) {
    if (messages[i]['role'] != 'assistant' || thinkingKept(i)) continue;
    for (final raw in asList(messages[i]['content'])) {
      final type = asMap(raw)['type'];
      if (type == 'thinking' || type == 'redacted_thinking') {
        dirty = true;
        break;
      }
    }
  }
  if (!dirty && _malformedAt(messages) != null) dirty = true;
  if (!dirty && trim && _hasTrimtable(messages)) dirty = true;
  if (!dirty &&
      !target.thinkingPrefixBinding &&
      _imageCount(messages) > limit) {
    dirty = true;
  }
  if (!dirty) return messages;

  final projected = [for (final m in messages) _deepCopyMap(m)];
  _projectThinking(projected, thinkingKept);
  _projectMalformed(projected);
  if (trim) _trimAfterSwitch(projected);
  if (!target.thinkingPrefixBinding) {
    _projectImageLimit(projected, limit);
  }
  return projected;
}

/// How many images one request may carry for [target]: the environment's
/// `BAOCODE_MAX_IMAGES_PER_REQUEST` when it parses positive, else the
/// model's own, else [defaultMaxImagesPerRequest].
int imageLimitFor(ModelInfo target, [Map<String, String> environment = const {}]) =>
    _imageLimit(target, environment);

int _imageLimit(ModelInfo target, Map<String, String> environment) {
  final fromEnv = int.tryParse(
    environment['BAOCODE_MAX_IMAGES_PER_REQUEST']?.trim() ?? '',
  );
  if (fromEnv != null && fromEnv > 0) return fromEnv;
  final fromModel = target.maxImagesPerRequest;
  if (fromModel != null && fromModel > 0) return fromModel;
  return defaultMaxImagesPerRequest;
}

String? _sourceIdAt(
  int at,
  List<String?>? perMessage,
  String? overall,
) => at < (perMessage?.length ?? 0) ? perMessage![at] : overall;

void _projectThinking(
  List<Map<String, Object?>> messages,
  bool Function(int) kept,
) {
  for (var i = 0; i < messages.length; i++) {
    if (messages[i]['role'] != 'assistant' || kept(i)) continue;
    final content = messages[i]['content'];
    if (content is! List) continue;
    final blocks = content.cast<Map<String, Object?>>();
    final projected = <Map<String, Object?>>[];
    for (final block in blocks) {
      switch (block['type']) {
        case 'thinking':
          projected.add({
            'type': 'text',
            'text':
                '<|prior-thinking|>\n${block['thinking'] ?? ''}\n'
                '<|/prior-thinking|>',
          });
        case 'redacted_thinking':
          projected.add({'type': 'text', 'text': priorThinkingOmitted});
        default:
          projected.add(block);
      }
    }
    content
      ..clear()
      ..addAll(projected);
  }
}

/// Every image block, top-level or inside a tool result, as a note when
/// its header dimensions are unusable. What cannot be read goes as it
/// came: a guard that guesses wrong costs more than one that spares.
void _projectMalformed(List<Map<String, Object?>> messages) {
  _eachImageLocation(messages, (list, at) {
    final size = imageDimensionsOf(
      (list[at] as Map).cast<String, Object?>(),
    );
    if (size == null || !_unusable(size)) return;
    list[at] = {
      'type': 'text',
      'text': '[Image omitted: unsupported dimensions ${size.$1}x${size.$2}]',
    };
  });
}

bool _unusable((int, int) size) {
  final (w, h) = size;
  if (w < 8 || h < 8) return true;
  return math.max(w / h, h / w) > 200;
}

/// Whether any image in [messages] has unusable dimensions.
({List<dynamic> list, int at})? _malformedAt(
  List<Map<String, Object?>> messages,
) {
  ({List<dynamic> list, int at})? found;
  _eachImageLocation(messages, (list, at) {
    if (found != null) return;
    final size = imageDimensionsOf(
      (list[at] as Map).cast<String, Object?>(),
    );
    if (size != null && _unusable(size)) found = (list: list, at: at);
  });
  return found;
}

void _projectImageLimit(List<Map<String, Object?>> messages, int limit) {
  final excess = _imageCount(messages) - limit;
  if (excess <= 0) return;
  var replaced = 0;
  _eachImageLocation(messages, (list, at) {
    if (replaced >= excess) return;
    list[at] = {
      'type': 'text',
      'text':
            '[Earlier image omitted: per-request image limit '
            '($limit) reached]',
    };
    replaced++;
  });
}

/// The model-switch trim: everything before the last five user turns
/// loses its media and the bulk of its tool results.
void _trimAfterSwitch(List<Map<String, Object?>> messages) {
  final userTurns = [
    for (var i = 0; i < messages.length; i++)
      if (messages[i]['role'] == 'user') i,
  ];
  if (userTurns.length <= 5) return;
  final cutoff = userTurns[userTurns.length - 5];
  for (var i = 0; i < cutoff; i++) {
    final content = messages[i]['content'];
    if (content is! List) continue;
    for (var j = 0; j < content.length; j++) {
      final block = content[j];
      if (block is! Map) continue;
      final map = block.cast<String, Object?>();
      switch (map['type']) {
        case 'image':
          content[j] = {'type': 'text', 'text': earlierImageAfterSwitch};
        case 'document':
          content[j] = {'type': 'text', 'text': earlierDocumentAfterSwitch};
        case 'tool_result':
          map['content'] = _trimmedResult(map['content']);
      }
    }
  }
}

Object? _trimmedResult(Object? content) => switch (content) {
  final String text =>
    text.length > trimmedToolResultChars
        ? '${text.substring(0, trimmedToolResultChars)}$trimmedToolResultNote'
        : text,
  final List list => [for (final raw in list) _trimmedPart(raw)],
  _ => content,
};

Object? _trimmedPart(Object? raw) {
  if (raw is! Map) return raw;
  final block = raw.cast<String, Object?>();
  return switch (block['type']) {
    'image' => {'type': 'text', 'text': earlierImageAfterSwitch},
    'document' => {'type': 'text', 'text': earlierDocumentAfterSwitch},
    'text' => _trimmedTextBlock(block),
    _ => raw,
  };
}

Map<String, Object?> _trimmedTextBlock(Map<String, Object?> block) {
  final text = '${block['text'] ?? ''}';
  if (text.length <= trimmedToolResultChars) return block;
  return {
    ...block,
    'text':
        '${text.substring(0, trimmedToolResultChars)}$trimmedToolResultNote',
  };
}

bool _hasTrimtable(List<Map<String, Object?>> messages) {
  final userTurns = [
    for (var i = 0; i < messages.length; i++)
      if (messages[i]['role'] == 'user') i,
  ];
  if (userTurns.length <= 5) return false;
  final cutoff = userTurns[userTurns.length - 5];
  for (var i = 0; i < cutoff; i++) {
    for (final raw in asList(messages[i]['content'])) {
      final block = asMap(raw);
      switch (block['type']) {
        case 'image' || 'document':
          return true;
        case 'tool_result':
          if (_resultOverflows(block['content'])) return true;
      }
    }
  }
  return false;
}

bool _resultOverflows(Object? content) => switch (content) {
  final String text => text.length > trimmedToolResultChars,
  final List list => list.any((raw) {
    final block = asMap(raw);
    return block['type'] == 'image' ||
        block['type'] == 'document' ||
        (block['type'] == 'text' &&
            '${block['text'] ?? ''}'.length > trimmedToolResultChars);
  }),
  _ => false,
};

int _imageCount(List<Map<String, Object?>> messages) {
  var count = 0;
  _eachImageLocation(messages, (list, at) => count++);
  return count;
}

/// Calls [visit] for every image block in [messages]: in a message's
/// content, and nested in a tool result's. [visit] may replace the
/// block at its place.
void _eachImageLocation(
  List<Map<String, Object?>> messages,
  void Function(List<dynamic> list, int at) visit,
) {
  for (final message in messages) {
    final content = message['content'];
    if (content is! List) continue;
    for (var i = 0; i < content.length; i++) {
      final block = content[i];
      if (block is! Map) continue;
      if (block['type'] == 'image') {
        visit(content, i);
      } else if (block['type'] == 'tool_result' &&
          block['content'] is List) {
        final nested = block['content'] as List;
        for (var j = 0; j < nested.length; j++) {
          final inner = nested[j];
          if (inner is Map && inner['type'] == 'image') {
            visit(nested, j);
          }
        }
      }
    }
  }
}

Map<String, Object?> _deepCopyMap(Map<String, Object?> map) =>
    _deepCopy(map) as Map<String, Object?>;

Object? _deepCopy(Object? value) => switch (value) {
  final Map map => {
    for (final entry in map.entries) '${entry.key}': _deepCopy(entry.value),
  },
  final List list => [for (final item in list) _deepCopy(item)],
  _ => value,
};

/// The size an image block declares in its first bytes, or null when
/// they do not say. Only base64 (and `data:` URL) images are read; a
/// remote one is left alone.
(int, int)? imageDimensionsOf(Map<String, Object?> block) {
  final data = _base64Data(block);
  if (data == null) return null;
  return sniffImageDimensions(_decodeHead(data));
}

String? _base64Data(Map<String, Object?> block) {
  String? from(Object? source) {
    if (source is! Map || source['type'] != 'base64') return null;
    final data = source['data'];
    return data is String && data.isNotEmpty ? data : null;
  }

  final direct = from(block['source']);
  if (direct != null) return direct;
  for (final key in ['url', 'image_url', 'data']) {
    final value = block[key];
    final text = value is Map ? value['url'] : value;
    if (text is String && text.startsWith('data:')) {
      final comma = text.indexOf(',');
      if (comma >= 0) return text.substring(comma + 1);
    }
  }
  return null;
}

/// The first bytes of a base64 payload, enough for every header below.
Uint8List? _decodeHead(String data) {
  var text = data.replaceAll(RegExp(r'\s'), '');
  if (text.length > 16384) text = text.substring(0, 16384);
  text = text.substring(0, text.length - text.length % 4);
  try {
    return base64Decode(text);
  } on FormatException {
    final padded = switch (text.length % 4) {
      2 => '$text==',
      3 => '$text=',
      _ => text,
    };
    try {
      return base64Decode(padded);
    } on FormatException {
      return null;
    }
  }
}

/// The (width, height) a PNG, JPEG, GIF or WebP header declares, from
/// its first bytes; null when they are not one, or stop too soon.
(int, int)? sniffImageDimensions(Uint8List? bytes) {
  if (bytes == null || bytes.length < 10) return null;
  if (_isPng(bytes)) return _pngSize(bytes);
  if (_isGif(bytes)) return _gifSize(bytes);
  if (_isJpeg(bytes)) return _jpegSize(bytes);
  if (_isWebp(bytes)) return _webpSize(bytes);
  return null;
}

bool _isPng(Uint8List b) =>
    b.length >= 24 &&
    b[0] == 0x89 &&
    b[1] == 0x50 &&
    b[2] == 0x4E &&
    b[3] == 0x47 &&
    b[4] == 0x0D &&
    b[5] == 0x0A &&
    b[6] == 0x1A &&
    b[7] == 0x0A;

(int, int)? _pngSize(Uint8List b) {
  final w = _u32be(b, 16);
  final h = _u32be(b, 20);
  return w != null && h != null && w > 0 && h > 0 ? (w, h) : null;
}

bool _isGif(Uint8List b) =>
    b[0] == 0x47 && // G
    b[1] == 0x49 && // I
    b[2] == 0x46 && // F
    b[3] == 0x38; // 8

(int, int)? _gifSize(Uint8List b) {
  final w = _u16le(b, 6);
  final h = _u16le(b, 8);
  return w != null && h != null && w > 0 && h > 0 ? (w, h) : null;
}

bool _isJpeg(Uint8List b) => b[0] == 0xFF && b[1] == 0xD8;

/// Start-of-frame markers: their payload opens with precision, height,
/// width. (C4 DHT, C8 JPG and CC DAC are not frames.)
const _sofMarkers = {
  0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE,
  0xCF,
};

(int, int)? _jpegSize(Uint8List b) {
  var at = 2;
  while (at + 4 <= b.length) {
    if (b[at] != 0xFF) return null;
    var markerAt = at + 1;
    while (markerAt < b.length && b[markerAt] == 0xFF) {
      markerAt++;
    }
    if (markerAt >= b.length) return null;
    final marker = b[markerAt];
    // Standalone markers carry no segment: SOI, EOI, TEM, RSTn.
    if (marker == 0xD8 ||
        marker == 0xD9 ||
        marker == 0x01 ||
        (marker >= 0xD0 && marker <= 0xD7)) {
      at = markerAt + 1;
      continue;
    }
    final length = _u16be(b, markerAt + 1);
    if (length == null || length < 2) return null;
    if (_sofMarkers.contains(marker)) {
      final h = _u16be(b, markerAt + 4);
      final w = _u16be(b, markerAt + 6);
      return w != null && h != null && w > 0 && h > 0 ? (w, h) : null;
    }
    at = markerAt + 1 + length;
  }
  return null;
}

bool _isWebp(Uint8List b) =>
    b.length >= 30 &&
    b[0] == 0x52 && // R
    b[1] == 0x49 && // I
    b[2] == 0x46 && // F
    b[8] == 0x57 && // W
    b[9] == 0x45 && // E
    b[10] == 0x42 && // B
    b[11] == 0x50; // P

(int, int)? _webpSize(Uint8List b) {
  final chunk = String.fromCharCodes(b.sublist(12, 16));
  switch (chunk) {
    case 'VP8X':
      final w = _le24(b, 24);
      final h = _le24(b, 27);
      return w != null && h != null ? (w + 1, h + 1) : null;
    case 'VP8L':
      if (b.length < 25 || b[20] != 0x2F) return null;
      final bits = _u32le(b, 21);
      if (bits == null) return null;
      return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1);
    case 'VP8 ':
      if (b.length < 30 || b[23] != 0x9D || b[24] != 0x01 || b[25] != 0x2A) {
        return null;
      }
      final w = _u16le(b, 26);
      final h = _u16le(b, 28);
      if (w == null || h == null) return null;
      final width = w & 0x3FFF;
      final height = h & 0x3FFF;
      return width > 0 && height > 0 ? (width, height) : null;
    default:
      return null;
  }
}

int? _u16le(Uint8List b, int at) =>
    at + 1 < b.length ? b[at] | (b[at + 1] << 8) : null;

int? _u16be(Uint8List b, int at) =>
    at + 1 < b.length ? (b[at] << 8) | b[at + 1] : null;

int? _u32le(Uint8List b, int at) =>
    at + 3 < b.length
    ? b[at] |
          (b[at + 1] << 8) |
          (b[at + 2] << 16) |
          (b[at + 3] << 24)
    : null;

int? _u32be(Uint8List b, int at) =>
    at + 3 < b.length
    ? (b[at] << 24) | (b[at + 1] << 16) | (b[at + 2] << 8) | b[at + 3]
    : null;

int? _le24(Uint8List b, int at) =>
    at + 2 < b.length ? b[at] | (b[at + 1] << 8) | (b[at + 2] << 16) : null;

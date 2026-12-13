import 'dart:convert';
import 'dart:typed_data';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/outbound_projection.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

void main() {
  final catalog = ModelCatalog();
  final opus = catalog.info('claude-opus-5-5');
  final sonnet = catalog.info('claude-sonnet-5-5');
  final thirdParty = ModelInfo(
    id: 'some-third-party-model',
    name: 'some-third-party-model',
    contextWindow: 100000,
  );

  Map<String, Object?> user(Object? content) => {
    'role': 'user',
    'content': content,
  };

  Map<String, Object?> assistant(Object? content) => {
    'role': 'assistant',
    'content': content,
  };

  Map<String, Object?> imageBlock(String data) => {
    'type': 'image',
    'source': {'type': 'base64', 'media_type': 'image/png', 'data': data},
  };

  String png(int w, int h) {
    final bytes = <int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
      0, 0, 0, 13, // IHDR length
      0x49, 0x48, 0x44, 0x52, // IHDR
      (w >> 24) & 0xFF, (w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF,
      (h >> 24) & 0xFF, (h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF,
      8, 2, 0, 0, 0, 0, 0, 0, 0,
    ];
    return base64Encode(bytes);
  }

  List<Object?> blocks(Map<String, Object?> message) =>
      message['content'] as List<Object?>;

  group('ModelInfo.thinkingPrefixBinding', () {
    test('the known Claude models carry it, an unknown stranger does not', () {
      expect(opus.thinkingPrefixBinding, isTrue);
      expect(sonnet.thinkingPrefixBinding, isTrue);
      expect(thirdParty.thinkingPrefixBinding, isFalse);
      expect(
        ModelInfo.unknown('claude-opus-9-custom').thinkingPrefixBinding,
        isTrue,
      );
      expect(ModelInfo.unknown('gpt-x').thinkingPrefixBinding, isFalse);
    });

    test('compatibility: same model or same-family sibling only', () {
      expect(opus.thinkingCompatibleWith(opus), isTrue);
      expect(
        opus.thinkingCompatibleWith(catalog.info('claude-opus-4-6')),
        isTrue,
      );
      expect(opus.thinkingCompatibleWith(sonnet), isFalse);
      expect(opus.thinkingCompatibleWith(thirdParty), isFalse);
      expect(thirdParty.thinkingCompatibleWith(opus), isFalse);
    });
  });

  group('same-model pass-through', () {
    test('nothing to shape: the very list comes back, bytes unchanged', () {
      final messages = [
        user('hi'),
        assistant([
          {'type': 'thinking', 'thinking': 'pondering', 'signature': 'sig'},
          {'type': 'text', 'text': 'answer'},
        ]),
        user([
          imageBlock(png(100, 100)),
          {'type': 'text', 'text': 'look'},
        ]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: opus,
        catalog: catalog,
        sourceModelId: 'claude-opus-5-5',
      );
      expect(identical(out, messages), isTrue);
      expect(jsonEncode(out), jsonEncode(messages));
    });

    test('a same-family sibling keeps native thinking', () {
      final messages = [
        user('hi'),
        assistant([
          {'type': 'thinking', 'thinking': 'pondering', 'signature': 'sig'},
        ]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: opus,
        catalog: catalog,
        sourceModelId: 'claude-opus-4-6',
      );
      expect(identical(out, messages), isTrue);
    });
  });

  group('cross-model thinking', () {
    test('incompatible maker: thinking becomes portable text, '
        'the stored copy untouched', () {
      final messages = [
        user('hi'),
        assistant([
          {'type': 'thinking', 'thinking': 'secret plan', 'signature': 's'},
          {'type': 'redacted_thinking', 'data': 'xyz'},
          {'type': 'text', 'text': 'answer'},
        ]),
      ];
      final before = jsonEncode(messages);
      final out = projectOutboundMessages(
        messages,
        target: thirdParty,
        catalog: catalog,
        sourceModelId: 'claude-opus-5-5',
      );
      final projected = blocks(out[1]);
      expect(projected[0], {
        'type': 'text',
        'text': '<|prior-thinking|>\nsecret plan\n<|/prior-thinking|>',
      });
      expect(projected[1], {
        'type': 'text',
        'text': '[Prior redacted thinking omitted.]',
      });
      expect(projected[2], {'type': 'text', 'text': 'answer'});
      expect(jsonEncode(messages), before);
    });

    test('opus to sonnet is a different family: converted', () {
      final messages = [
        user('hi'),
        assistant([
          {'type': 'thinking', 'thinking': 'plan', 'signature': 's'},
        ]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: sonnet,
        catalog: catalog,
        sourceModelId: 'claude-opus-5-5',
      );
      expect(blocks(out[1]).single, {
        'type': 'text',
        'text': '<|prior-thinking|>\nplan\n<|/prior-thinking|>',
      });
    });

    test('per-message makers: only the stranger\'s thinking converts', () {
      final messages = [
        user('hi'),
        assistant([
          {'type': 'thinking', 'thinking': 'old', 'signature': 's1'},
        ]),
        user('again'),
        assistant([
          {'type': 'thinking', 'thinking': 'new', 'signature': 's2'},
        ]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: opus,
        catalog: catalog,
        messageSourceModelIds: [null, 'some-third-party-model', null, 'claude-opus-5-5'],
      );
      expect((blocks(out[1]).single as Map)['type'], 'text');
      expect(blocks(out[3]).single, {
        'type': 'thinking',
        'thinking': 'new',
        'signature': 's2',
      });
    });

    test('no maker known: kept for a binding target, '
        'converted for one without', () {
      List<Map<String, Object?>> history() => [
        user('hi'),
        assistant([
          {'type': 'thinking', 'thinking': 'plan', 'signature': 's'},
        ]),
      ];
      final kept = history();
      expect(
        identical(projectOutboundMessages(kept, target: opus), kept),
        isTrue,
      );
      final converted = projectOutboundMessages(
        history(),
        target: thirdParty,
      );
      expect((blocks(converted[1]).single as Map)['type'], 'text');
    });
  });

  group('image limits', () {
    test('earliest images over the default limit become a note', () {
      final content = <Object?>[
        for (var i = 0; i < 23; i++) imageBlock(png(16, 16)),
      ];
      final messages = [user(content)];
      final out = projectOutboundMessages(
        messages,
        target: thirdParty,
        catalog: catalog,
      );
      final projected = blocks(out[0]);
      expect(projected.take(3).every((b) => (b as Map)['type'] == 'text'), isTrue);
      expect(
        (projected.first as Map)['text'],
        '[Earlier image omitted: per-request image limit (20) reached]',
      );
      expect(projected.whereType<Map>().where((b) => b['type'] == 'image').length, 20);
      // The stored copy keeps all twenty-three.
      expect(blocks(messages[0]).length, 23);
    });

    test('a binding model is exempt from the count trim', () {
      final messages = [
        user([for (var i = 0; i < 25; i++) imageBlock(png(16, 16))]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: opus,
        catalog: catalog,
      );
      expect(identical(out, messages), isTrue);
    });

    test('the limit comes from the environment, then the model', () {
      final messages = [
        user([for (var i = 0; i < 3; i++) imageBlock(png(16, 16))]),
      ];
      final fromEnv = projectOutboundMessages(
        messages,
        target: thirdParty,
        environment: {'BAOCODE_MAX_IMAGES_PER_REQUEST': '2'},
      );
      expect(
        blocks(fromEnv[0]).whereType<Map>().where((b) => b['type'] == 'image').length,
        2,
      );
      final badEnv = projectOutboundMessages(
        messages,
        target: thirdParty,
        environment: {'BAOCODE_MAX_IMAGES_PER_REQUEST': 'nope'},
      );
      expect(identical(badEnv, messages), isTrue);
      expect(
        imageLimitFor(
          ModelInfo(id: 'x', name: 'x', maxImagesPerRequest: 5),
        ),
        5,
      );
      expect(
        imageLimitFor(
          ModelInfo(id: 'x', name: 'x', maxImagesPerRequest: 5),
          {'BAOCODE_MAX_IMAGES_PER_REQUEST': '7'},
        ),
        7,
      );
      expect(imageLimitFor(thirdParty), 20);
    });
  });

  group('malformed images', () {
    test('under 8px on a side, or past 200:1, becomes a dimensions note', () {
      final messages = [
        user([imageBlock(png(4, 100)), imageBlock(png(4000, 10))]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: opus,
        catalog: catalog,
      );
      final projected = blocks(out[0]);
      expect(projected[0], {
        'type': 'text',
        'text': '[Image omitted: unsupported dimensions 4x100]',
      });
      expect(projected[1], {
        'type': 'text',
        'text': '[Image omitted: unsupported dimensions 4000x10]',
      });
    });

    test('a healthy image passes; unreadable ones fail open', () {
      final messages = [
        user([
          imageBlock(png(800, 600)),
          imageBlock('not-base64-!!!'),
          {
            'type': 'image',
            'source': {'type': 'url', 'url': 'https://example.com/a.png'},
          },
          imageBlock(base64Encode([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])),
        ]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: thirdParty,
        catalog: catalog,
      );
      expect(identical(out, messages), isTrue);
    });

    test('an image nested in a tool result is guarded too', () {
      final messages = [
        user('hi'),
        assistant([
          {'type': 'tool_use', 'id': 't1', 'name': 'read', 'input': {}},
        ]),
        user([
          {
            'type': 'tool_result',
            'tool_use_id': 't1',
            'content': [imageBlock(png(2, 2))],
          },
        ]),
      ];
      final out = projectOutboundMessages(
        messages,
        target: thirdParty,
        catalog: catalog,
      );
      final nested =
          (blocks(out[2]).single as Map)['content'] as List<Object?>;
      expect(nested.single, {
        'type': 'text',
        'text': '[Image omitted: unsupported dimensions 2x2]',
      });
    });

    test('sniffing reads PNG, GIF, JPEG and WebP headers', () {
      // GIF89a, 320x200 little-endian.
      final gif = base64Encode([
        0x47, 0x49, 0x46, 0x38, 0x39, 0x61, //
        0x40, 0x01, 0xC8, 0x00, 0xF0, 0x00, 0x00,
      ]);
      expect(sniffImageDimensions(base64Decode(gif)), (320, 200));
      // JPEG: SOI, APP0 segment, then SOF0 with height 48, width 64.
      final jpeg = <int>[
        0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, //
        ...List.filled(14, 0),
        0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x30, 0x00, 0x40,
      ];
      expect(sniffImageDimensions(Uint8List.fromList(jpeg)), (64, 48));
      // WebP VP8X, 100x50 (stored minus one).
      final webp = <int>[
        0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, //
        0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x58, //
        10, 0, 0, 0, 0, 0, 0, 0,
        99, 0, 0, 49, 0, 0,
      ];
      expect(sniffImageDimensions(Uint8List.fromList(webp)), (100, 50));
      expect(sniffImageDimensions(Uint8List.fromList([1, 2, 3])), null);
    });
  });

  group('model-switch trim', () {
    List<Map<String, Object?>> longHistory() {
      // Seven user turns; the early ones carry an image and a long
      // tool result. Padded past the small window's 65% waterline.
      final filler = 'x' * 4000;
      final messages = <Map<String, Object?>>[
        user([
          imageBlock(png(100, 100)),
          {'type': 'text', 'text': filler},
        ]),
        assistant([
          {
            'type': 'tool_use',
            'id': 't1',
            'name': 'bash',
            'input': {},
          },
        ]),
        user([
          {
            'type': 'tool_result',
            'tool_use_id': 't1',
            'content': 'y' * 900,
          },
        ]),
      ];
      for (var turn = 2; turn <= 7; turn++) {
        messages.add(user('turn $turn $filler'));
        messages.add(assistant([{'type': 'text', 'text': 'ok $turn'}]));
      }
      return messages;
    }

    test('over the waterline after a switch: early media folds, '
        'long results preview, the recent five turns stay whole', () {
      const small = ModelInfo(
        id: 'small-model',
        name: 'small-model',
        contextWindow: 8000,
      );
      final messages = longHistory();
      final out = projectOutboundMessages(
        messages,
        target: small,
        catalog: catalog,
        sourceModelId: 'claude-opus-5-5',
        modelSwitched: true,
      );
      expect(
        (blocks(out[0]).first as Map)['text'],
        '[Earlier image omitted after model switch.]',
      );
      final result =
          (blocks(out[2]).single as Map)['content'] as String;
      expect(result.length, 512 + trimmedToolResultNote.length);
      expect(result, endsWith(trimmedToolResultNote));
      // The stored copy is untouched.
      expect((blocks(messages[0]).first as Map)['type'], 'image');
      expect(((blocks(messages[2]).single as Map)['content'] as String).length, 900);
    });

    test('a binding target skips the trim even over its waterline', () {
      final bindingSmall = ModelInfo(
        id: 'claude-small-custom',
        name: 'claude-small-custom',
        contextWindow: 8000,
        thinkingPrefixBinding: true,
      );
      final messages = longHistory();
      final out = projectOutboundMessages(
        messages,
        target: bindingSmall,
        catalog: catalog,
        sourceModelId: 'claude-opus-5-5',
        modelSwitched: true,
      );
      expect((blocks(out[0]).first as Map)['type'], 'image');
    });

    test('no switch, no trim: a long same-model history passes through', () {
      const small = ModelInfo(
        id: 'small-model',
        name: 'small-model',
        contextWindow: 8000,
      );
      final messages = longHistory();
      final out = projectOutboundMessages(
        messages,
        target: small,
        catalog: catalog,
        sourceModelId: 'small-model',
      );
      expect(identical(out, messages), isTrue);
    });
  });

  group('command echoes', () {
    late Harness h;
    tearDown(() => h.dispose());

    List<String> said() => [
      for (final m in h.of('assistant'))
        for (final block in (m['message'] as Map)['content'] as List)
          if ((block as Map)['type'] == 'text') '${block['text']}',
    ];

    test('an effort change that changes the level carries the cache '
        'note; the same level again does not', () async {
      h = await Harness.start(script: [Reply.text('ok')]);
      await h.turn('hi');
      await h.turn('/effort low');
      expect(said().last, contains('Effort set to low'));
      expect(said().last, contains('prompt cache will be recomputed'));
      await h.turn('/effort low');
      expect(said().last, contains('Effort set to low'));
      expect(said().last, isNot(contains('recomputed')));
      await h.turn('/effort auto');
      expect(said().last, contains('Effort set to auto'));
      expect(said().last, contains('recomputed'));
    });

    test('a cross-model switch carries the recompute note', () async {
      h = await Harness.start(script: [Reply.text('ok')]);
      await h.turn('hi');
      await h.turn('/model sonnet');
      expect(said().last, contains('Model set to'));
      expect(said().last, contains('prompt cache will be recomputed'));
    });
  });
}

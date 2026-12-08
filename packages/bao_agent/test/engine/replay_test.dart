import 'dart:convert';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

/// Offline replay of sanitized sessions (see `replay_store.dart`).
void main() {
  test('sanitizer redacts secrets, headers, paths and images', () {
    final sanitizer = SessionSanitizer(
      home: '/Users/alice',
      workspace: '/Users/alice/work/proj',
    );
    final line = jsonEncode({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': 'key sk-ant-secret-1234567890 here',
      },
      'headers': {'authorization': 'Bearer token-abcdef123456'},
      'file': '/Users/alice/work/proj/lib/main.dart',
      'image': {
        'type': 'base64',
        'data': 'a' * 600,
      },
    });
    final clean = sanitizer.sanitizeLine(line);
    expect(clean, isNot(contains('sk-ant-secret')));
    expect(clean, isNot(contains('token-abcdef')));
    expect(clean, isNot(contains('/Users/alice')));
    expect(clean, contains('/workspace/lib/main.dart'));
    expect(clean, contains('[REDACTED'));
    expect(clean, contains('<base64 600 chars>'));
    // Still one JSON object a line.
    expect(jsonDecode(clean), isA<Map>());
  });

  test('plain lines lose bearer tokens and google keys', () {
    final lines = sanitizeTranscriptLines(
      const [
        'Authorization: Bearer abcdef1234567890',
        'key=AIzaSyD-12345678901234567890',
        '{"x-api-key": "secret-1234567890"}',
      ],
      home: '/home/alice',
    );
    expect(lines[0], isNot(contains('abcdef1234567890')));
    expect(lines[1], isNot(contains('AIzaSyD')));
    expect(lines[2], isNot(contains('secret-1234567890')));
    for (final line in lines) {
      expect(line, contains('[REDACTED'));
    }
  });

  test('requests match recordings by fingerprint', () {
    final seen = fingerprintOfRequest({
      'model': 'm',
      'messages': [
        {'role': 'user', 'content': 'hello'},
      ],
    });
    expect(seen.messageCount, 1);
    expect(seen.lastKind, 'text');
    expect(seen.lastExcerpt, 'hello');
    const entry = ReplayEntry(
      messageCount: 1,
      lastKind: 'text',
      lastExcerpt: 'hello',
    );
    expect(
      entry.matches(seen.messageCount, seen.lastKind, seen.lastExcerpt),
      isTrue,
    );
    // Blank fields fit anything.
    expect(
      const ReplayEntry().matches(9, 'tool_result', 'some output'),
      isTrue,
    );
    expect(
      const ReplayEntry(messageCount: 2).matches(1, 'text', 'x'),
      isFalse,
    );
    expect(
      const ReplayEntry(lastKind: 'text').matches(1, 'tool_result', 'x'),
      isFalse,
    );
  });

  test('recorded turns replay through the harness, offline', () async {
    final jsonl = encodeReplayJsonl([
      const ReplayEntry(
        blocks: [
          {'type': 'text', 'text': 'Hello there.'},
        ],
      ),
      const ReplayEntry(
        blocks: [
          {
            'type': 'tool_use',
            'id': 'toolu_1',
            'name': 'Bash',
            'input': {'command': 'echo hi', 'description': 'Say hi'},
          },
        ],
        stopReason: 'tool_use',
      ),
      const ReplayEntry(
        blocks: [
          {'type': 'text', 'text': 'said it'},
        ],
      ),
    ]);
    // The harness runs on the replayed model in this isolate: no
    // sockets, only the recording.
    Future<String> play() async {
      final harness = await Harness.start(script: const []);
      try {
        harness.model.loadJsonl(jsonl);
        await harness.turn('Say hello');
        final first = harness.lastResult['result'];
        await harness.turn('Say it with a tool');
        expect(harness.toolResults.single['is_error'], isNot(true));
        return '$first|${harness.lastResult['result']}';
      } finally {
        await harness.dispose();
      }
    }

    // The same recording played twice answers twice the same.
    expect(await play(), await play());
    expect(await play(), 'Hello there.|said it');
  });

  test('the same recording streams the same events twice', () async {
    final jsonl = encodeReplayJsonl([
      const ReplayEntry(
        blocks: [
          {'type': 'thinking', 'thinking': 'Let me think.'},
          {'type': 'text', 'text': 'Thought about it.'},
        ],
      ),
    ]);
    const request = ModelRequest({
      'model': 'm',
      'tools': <Object>[],
      'messages': [
        {'role': 'user', 'content': 'hi'},
      ],
    });
    Future<String> events() async {
      final model = FakeModel.fromJsonl(jsonl);
      final seen = await model.stream(request).toList();
      return jsonEncode(seen);
    }

    final first = await events();
    expect(first, await events());
    expect(first, contains('Thought about it.'));
  });

  test('an error entry fails once, then the replay goes on', () async {
    final jsonl = encodeReplayJsonl([
      const ReplayEntry(
        error: {
          'message': 'Bad request',
          'status': 400,
          'type': 'invalid_request_error',
        },
      ),
      const ReplayEntry(
        blocks: [
          {'type': 'text', 'text': 'recovered'},
        ],
      ),
    ]);
    const request = ModelRequest({
      'model': 'm',
      'tools': <Object>[],
      'messages': [
        {'role': 'user', 'content': 'hi'},
      ],
    });
    // Straight from the model: one throw, then the answer.
    final model = FakeModel.fromJsonl(jsonl);
    await expectLater(
      model.stream(request).toList(),
      throwsA(isA<ApiError>()),
    );
    final text = await model
        .stream(request)
        .where((e) => e['type'] == 'content_block_delta')
        .map((e) => '${(e['delta'] as Map)['text']}')
        .join();
    expect(text, 'recovered');

    // Over HTTP: the same, as full server-sent events.
    final api = await FakeApi.replay(jsonl);
    try {
      final client = AnthropicClient(
        ApiConfig(baseUrl: api.baseUrl, apiKey: 'sk-test'),
      );
      await expectLater(
        client.stream(request).toList(),
        throwsA(isA<ApiError>()),
      );
      final events = await client.stream(request).toList();
      expect(events.first['type'], 'message_start');
      expect(events.last['type'], 'message_stop');
      expect(
        events
            .where((e) => e['type'] == 'content_block_delta')
            .map((e) => (e['delta'] as Map)['text'])
            .join(),
        'recovered',
      );
    } finally {
      await api.close();
    }
  });
}

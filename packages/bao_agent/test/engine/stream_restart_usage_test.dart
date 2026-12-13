import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

/// Streams one answer cut off mid-way (a `stream_restart`, as
/// [AnthropicClient] sends after a retry), then the whole answer again.
/// Each attempt carries its own usage.
class RestartingModel implements ModelClient {
  @override
  bool get firstParty => true;

  @override
  Future<List<Map<String, Object?>>?> models() async => null;

  @override
  Future<int?> countTokens(ModelRequest request, {CancelToken? cancel}) async =>
      null;

  @override
  Stream<Map<String, Object?>> stream(
    ModelRequest request, {
    CancelToken? cancel,
    void Function(RetryInfo info)? onRetry,
  }) async* {
    if (FakeModel.isErrand(request)) {
      yield* Stream.fromIterable(
        replyEvents(Reply.text(''), id: 'msg_errand', model: request.model),
      );
      return;
    }
    yield* _attempt(
      request.model,
      'partial',
      inputTokens: 1000,
      outputTokens: 10,
      restart: true,
    );
    yield* _attempt(
      request.model,
      'whole',
      inputTokens: 2000,
      outputTokens: 25,
    );
  }

  Stream<Map<String, Object?>> _attempt(
    String model,
    String text, {
    required int inputTokens,
    required int outputTokens,
    bool restart = false,
  }) async* {
    yield {
      'type': 'message_start',
      'message': {
        'id': 'msg_$text',
        'type': 'message',
        'role': 'assistant',
        'model': model,
        'content': const [],
        'usage': {
          'input_tokens': inputTokens,
          'cache_creation_input_tokens': 0,
          'cache_read_input_tokens': 0,
          'output_tokens': restart ? outputTokens : 5,
        },
      },
    };
    yield {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': ''},
    };
    yield {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': text},
    };
    yield {'type': 'content_block_stop', 'index': 0};
    if (restart) {
      yield {'type': 'stream_restart'};
      return;
    }
    yield {
      'type': 'message_delta',
      'delta': {'stop_reason': 'end_turn'},
      'usage': {'output_tokens': outputTokens},
    };
    yield {'type': 'message_stop'};
  }
}

void main() {
  test('usage cut off by a stream_restart is counted, once', () async {
    final root = Directory.systemTemp
        .createTempSync('bao_agent_')
        .resolveSymbolicLinksSync();
    final cwd = p.join(root, 'project');
    final config = p.join(root, 'config');
    Directory(cwd).createSync(recursive: true);
    Directory(config).createSync(recursive: true);
    addTearDown(() {
      try {
        Directory(root).deleteSync(recursive: true);
      } on FileSystemException {
        // Left for the system to clean.
      }
    });

    final sent = <Map<String, Object?>>[];
    final engine = AgentEngine(
      EngineOptions(
        cwd: cwd,
        environment: {
          'HOME': root,
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
          'ANTHROPIC_API_KEY': 'test-key',
          'CLAUDE_CONFIG_DIR': config,
        },
        configDir: config,
      ),
      send: sent.add,
      clientFactory: (_) => RestartingModel(),
    );
    addTearDown(engine.close);

    engine.receive({
      'type': 'user',
      'uuid': 'user-1',
      'session_id': '',
      'parent_tool_use_id': null,
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'hi'},
        ],
      },
    });
    for (
      var i = 0;
      i < 750 && !sent.any((m) => m['type'] == 'result');
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    final result = sent.lastWhere((m) => m['type'] == 'result');
    expect(result['is_error'], isFalse, reason: '$result');
    expect(result['result'], 'whole');
    // Both attempts were billed (1000 + 2000 in, 10 + 25 out) and neither
    // was counted twice: losing the first would read 2000/25, counting
    // the cut-off attempt again at the end would read more than 3000/35.
    final usage = (result['usage'] as Map).cast<String, Object?>();
    expect(usage['input_tokens'], 3000);
    expect(usage['output_tokens'], 35);
    expect(result['num_turns'], 2);
    // The session's per-model tally (errands on their own model aside)
    // carries the same two attempts.
    final modelUsage = (result['modelUsage'] as Map).values.cast<Map>();
    expect(
      modelUsage.any(
        (u) => u['inputTokens'] == 3000 && u['outputTokens'] == 35,
      ),
      isTrue,
      reason: '$modelUsage',
    );
  });
}

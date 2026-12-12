import 'dart:convert';
import 'dart:math' as math;

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/agent_loop.dart';
import 'package:bao_agent/src/engine/compaction.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

/// A compaction request repeats the main request's prefix byte for byte,
/// then appends its control message. The retry after a too-long prompt is
/// isolated: its truncated history cannot repeat that prefix.
void main() {
  late Harness h;

  tearDown(() => h.dispose());

  AgentLoop mainLoop() {
    final session = h.engine.session;
    final tools = session.toolbox.main();
    return AgentLoop(
      session: session,
      run: session.mainRun,
      store: session.store,
      tools: tools,
      prompt: session.context.main(tools: tools),
      model: session.resolvedModel,
    );
  }

  List<ModelRequest> compactionRequests() => h.model.requests
      .where(
        (r) =>
            jsonEncode(r.body['system']).contains('summary of a conversation'),
      )
      .toList();

  test('AC5: projection is deterministic and shared with the main request',
      () async {
    h = await Harness.start();
    h.model.script.add(Reply.text('first answer'));
    await h.turn('remember this one');

    final loop = mainLoop();
    final main = loop.buildRequest();
    // The same history projected twice gives the same bytes.
    final a = jsonEncode(loop.projectPrefix().messages);
    final b = jsonEncode(loop.projectPrefix().messages);
    expect(a, b);

    h.model.script.add(Reply.text('<summary>Work so far.</summary>'));
    await Compaction(
      h.engine.session,
      mainLoop: loop,
    ).compact(
      h.engine.session.store,
      trigger: 'manual',
      cancel: CancelToken(),
    );
    final compacted = compactionRequests().single;

    // The prefix the main request wrote is the compaction request's prefix,
    // byte for byte: system blocks, tools and every earlier message.
    final mainSystem = main.body['system'] as List;
    final compactSystem = compacted.body['system'] as List;
    expect(compactSystem.length, greaterThan(mainSystem.length));
    for (var i = 0; i < mainSystem.length; i++) {
      expect(jsonEncode(compactSystem[i]), jsonEncode(mainSystem[i]));
    }
    expect(jsonEncode(compacted.body['tools']), jsonEncode(main.body['tools']));
    final mainMessages = main.body['messages'] as List;
    final compactMessages = compacted.body['messages'] as List;
    expect(compactMessages.length, greaterThan(mainMessages.length));
    for (var i = 0; i < mainMessages.length; i++) {
      expect(jsonEncode(compactMessages[i]), jsonEncode(mainMessages[i]));
    }
  });

  test('AC5: the shared request carries the main cache marks', () async {
    h = await Harness.start();
    h.model.script.add(Reply.text('first answer'));
    await h.turn('remember this');

    final loop = mainLoop();
    final main = loop.buildRequest();
    h.model.script.add(Reply.text('<summary>Work so far.</summary>'));
    await Compaction(
      h.engine.session,
      mainLoop: loop,
    ).compact(
      h.engine.session.store,
      trigger: 'manual',
      cancel: CancelToken(),
    );
    final compacted = compactionRequests().single;

    // The system and conversation carry the same cache_control marks as
    // the main request: the provider can read what it already cached.
    expect(
      jsonEncode(compacted.body['system']),
      contains('"cache_control":{"type":"ephemeral"}'),
    );
    expect(
      jsonEncode(compacted.body['messages']),
      contains('"cache_control":{"type":"ephemeral"}'),
    );
    expect(
      jsonEncode(main.body['messages']),
      contains('"cache_control":{"type":"ephemeral"}'),
    );
  });

  test('AC5: the shared request keeps its own budget and thinking', () async {
    // A model whose main request has thinking and effort of its own.
    h = await Harness.start(model: 'claude-sonnet-5');
    h.model.script.add(Reply.text('first answer'));
    await h.turn('remember this');

    final loop = mainLoop();
    final main = loop.buildRequest();
    h.model.script.add(Reply.text('<summary>Work so far.</summary>'));
    await Compaction(
      h.engine.session,
      mainLoop: loop,
    ).compact(
      h.engine.session.store,
      trigger: 'manual',
      cancel: CancelToken(),
    );
    final compacted = compactionRequests().single;
    final info = h.engine.session.catalog.info(compacted.model);

    // Only system, tools and messages are shared: the summary keeps its
    // own thinking setting and output cap, not the main request's.
    expect(compacted.body['thinking'], {'type': 'disabled'});
    expect(compacted.body['max_tokens'], math.min(20000, info.maxOutput));
    expect(compacted.body['max_tokens'], isNot(main.body['max_tokens']));
    expect(compacted.body['output_config'], isNull);
    expect(compacted.body['context_management'], isNull);

    final mainSystem = main.body['system'] as List;
    final compactSystem = compacted.body['system'] as List;
    final mainMessages = main.body['messages'] as List;
    final compactMessages = compacted.body['messages'] as List;
    for (var i = 0; i < mainSystem.length; i++) {
      expect(jsonEncode(compactSystem[i]), jsonEncode(mainSystem[i]));
    }
    for (var i = 0; i < mainMessages.length; i++) {
      expect(jsonEncode(compactMessages[i]), jsonEncode(mainMessages[i]));
    }
    expect(jsonEncode(compacted.body['tools']), jsonEncode(main.body['tools']));
  });

  test('AC5: the too-long retry falls back to an isolated request', () async {
    h = await Harness.start();
    h.model.script.addAll([Reply.text('answer 0'), Reply.text('answer 1')]);
    await h.turn('question 0');
    await h.turn('question 1');

    final loop = mainLoop();
    h.model.script.addAll([
      Reply.failing(const ApiError('prompt is too long', status: 400)),
      Reply.text('<summary>Later part.</summary>'),
    ]);
    await Compaction(
      h.engine.session,
      mainLoop: loop,
    ).compact(
      h.engine.session.store,
      trigger: 'manual',
      cancel: CancelToken(),
    );

    final attempts = compactionRequests();
    expect(attempts, hasLength(2));
    // First ask shares the main prefix; the retry does not.
    expect(attempts.first.body['tools'], isNotNull);
    expect(
      jsonEncode(attempts.first.body['system']).contains('You are'),
      isTrue,
    );
    expect(attempts.last.body['tools'], isNull);
    expect((attempts.last.body['system'] as List).length, 1);
    expect(
      jsonEncode(attempts.last.body['system']).contains('You are'),
      isFalse,
    );
  });
}

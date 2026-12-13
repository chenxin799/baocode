import 'dart:convert';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/agent_loop.dart';
import 'package:bao_agent/src/engine/context.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

/// The volatile layers (the repository's state, the host's notes) sit
/// after the cache mark, at the tail: changed between two requests of a
/// session, every byte up to the mark stays the same, so what the
/// provider cached of the history is still read.
void main() {
  late Harness h;

  tearDown(() => h.dispose());

  GitSnapshot git(String status) => GitSnapshot(
    branch: 'main',
    mainBranch: 'main',
    status: status,
    recentCommits: 'abc1234 start',
  );

  /// A main loop on the session as it stands, its prompt carrying
  /// [note] among the host's notes.
  AgentLoop loopWith(String note) {
    final session = h.engine.session;
    final tools = session.toolbox.main();
    return AgentLoop(
      session: session,
      run: session.mainRun,
      store: session.store,
      tools: tools,
      prompt: session.context.main(tools: tools, notes: [note]),
      model: session.resolvedModel,
    );
  }

  /// The request as the provider's cache sees it: the system blocks, the
  /// tools, and the messages up to and including the last cache-marked
  /// block.
  String cachedPrefix(ModelRequest request) {
    final messages = (request.body['messages'] as List).cast<Map>();
    var endMessage = -1;
    var endBlock = -1;
    for (var i = 0; i < messages.length; i++) {
      final blocks = (messages[i]['content'] as List).cast<Map>();
      for (var j = 0; j < blocks.length; j++) {
        if (blocks[j].containsKey('cache_control')) {
          endMessage = i;
          endBlock = j;
        }
      }
    }
    expect(endMessage, greaterThanOrEqualTo(0), reason: 'a cache mark');
    return [
      jsonEncode(request.body['system']),
      jsonEncode(request.body['tools']),
      jsonEncode([
        for (var i = 0; i < endMessage; i++) messages[i],
        {
          ...messages[endMessage],
          'content': (messages[endMessage]['content'] as List).sublist(
            0,
            endBlock + 1,
          ),
        },
      ]),
    ].join('\n');
  }

  /// [marker] is in the last message, after its cache-marked block.
  void expectAtTail(ModelRequest request, String marker) {
    final messages = (request.body['messages'] as List).cast<Map>();
    final blocks = (messages.last['content'] as List).cast<Map>();
    final at = blocks.indexWhere((b) => '${b['text'] ?? ''}'.contains(marker));
    expect(at, greaterThanOrEqualTo(0), reason: '$marker at the tail');
    expect(
      blocks[at].containsKey('cache_control'),
      isFalse,
      reason: '$marker after the mark',
    );
    expect(
      blocks.sublist(0, at).any((b) => b.containsKey('cache_control')),
      isTrue,
      reason: 'the mark precedes $marker',
    );
  }

  /// Two requests of one session, the repository's state and the host's
  /// note changed between them.
  Future<(ModelRequest, ModelRequest)> askedTwice(bool firstParty) async {
    h = await Harness.start(
      firstParty: firstParty,
      files: {'CLAUDE.md': 'Be brief.'},
      script: [Reply.text('first answer')],
    );
    await h.turn('remember this');
    // The history as a request is made of it: ending with the user.
    h.engine.session.store.append({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'next question'},
        ],
      },
    });
    final session = h.engine.session;
    session.context.git = git('STATUS-AAA');
    final first = loopWith('NOTE-AAA').buildRequest();
    session.context.git = git('STATUS-BBB');
    final second = loopWith('NOTE-BBB').buildRequest();
    return (first, second);
  }

  void expectStable((ModelRequest, ModelRequest) asked) {
    final (first, second) = asked;
    // The cached prefix is byte for byte the same: the changed layers
    // sit after its last mark.
    expect(
      cachedPrefix(second),
      cachedPrefix(first),
      reason: 'the cached prefix survives a changed git status and note',
    );
    expectAtTail(second, 'STATUS-BBB');
    expectAtTail(second, 'NOTE-BBB');
    final sent = jsonEncode(second.body['messages']);
    expect(sent, contains('STATUS-BBB'));
    expect(sent, contains('NOTE-BBB'));
    expect(sent, isNot(contains('STATUS-AAA')));
    expect(sent, isNot(contains('NOTE-AAA')));
    // Their text is unchanged, only its place in the request.
    expect(sent, contains('# Git'));
    expect(sent, contains('Branch: main'));
    expect(sent, contains('git status --short:'));
    expect(sent, contains('abc1234 start'));
    // The stable layers stay in the prefix, with the first message.
    final messages = (second.body['messages'] as List).cast<Map>();
    final firstMessage = jsonEncode(messages.first);
    expect(firstMessage, contains('Be brief.'));
    expect(firstMessage, isNot(contains('STATUS-BBB')));
    expect(firstMessage, isNot(contains('NOTE-BBB')));
  }

  test('volatile layers after the cache mark (system messages)', () async {
    expectStable(await askedTwice(true));
  });

  test('volatile layers after the cache mark (a provider)', () async {
    expectStable(await askedTwice(false));
  });
}

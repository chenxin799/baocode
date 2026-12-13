import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/workspace/conversation_search_tool.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

SearchableMessage message(
  String session,
  int index,
  String text, {
  String role = 'user',
  String title = 'Tests',
}) => SearchableMessage(
  sessionId: session,
  sessionTitle: title,
  index: index,
  role: role,
  text: text,
);

void main() {
  group('rare-word precheck', () {
    test('one very rare term passes and points at its only message', () {
      final corpus = [
        message('ses-a', 0, 'the deploywindow opens on fridays'),
        message('ses-a', 1, 'and the gates close at noon'),
        message('ses-b', 0, 'nothing about windows here'),
      ];
      final precheck = precheckQuery('deploywindow', corpus);
      expect(precheck.passes, isTrue);
      expect(precheck.veryRareTerms, ['deploywindow']);

      final pointers = findPointers('deploywindow', corpus);
      expect(pointers, hasLength(1));
      expect(pointers.single.message.messageId, 'ses-a:m0');
      expect(pointers.single.matchedTerms, ['deploywindow']);
      expect(pointers.single.snippet, contains('deploywindow'));
    });

    test('two rare terms pass, one rare term alone does not', () {
      // alpha and beta each in three messages: rare, not very rare.
      final corpus = [
        for (var i = 0; i < 3; i++) message('ses-a', i, 'alpha note $i'),
        for (var i = 0; i < 3; i++) message('ses-b', i, 'beta note $i'),
        message('ses-b', 3, 'alpha and beta together'),
      ];
      // alpha now in 4, beta in 4: still rare (at most 5).
      expect(precheckQuery('alpha', corpus).passes, isFalse);
      final both = precheckQuery('alpha beta', corpus);
      expect(both.passes, isTrue);
      expect(both.veryRareTerms, isEmpty);
      expect(both.rareTerms, containsAll(['alpha', 'beta']));

      final pointers = findPointers('alpha beta', corpus);
      expect(pointers, isNotEmpty);
      expect(
        pointers.first.message.text,
        contains('alpha and beta'),
      );
    });

    test('common words are refused without any pointer', () {
      final corpus = [
        for (var i = 0; i < 10; i++) message('ses-a', i, 'hello world $i'),
      ];
      final precheck = precheckQuery('hello', corpus);
      expect(precheck.passes, isFalse);
      expect(precheck.frequencies['hello'], 10);

      final answer = searchConversations('hello', corpus);
      expect(answer, startsWith('No pointer for "hello"'));
      expect(answer, contains('"hello" in 10 messages'));
      expect(answer, isNot(contains(':m0')));
      expect(findPointers('hello', corpus), isEmpty);
    });

    test('the temporal cue passes on common words alone', () {
      // Every bigram of the query in every message: nothing rare, but
      // the query asks after 之前/上次 in so many words.
      final corpus = [
        for (var i = 0; i < 8; i++)
          message('ses-a', i, '上次约定是什么我们之前说的'),
      ];
      final precheck = precheckQuery('上次约定是什么', corpus);
      expect(precheck.hasCue, isTrue);
      expect(precheck.rareTerms, isEmpty);
      expect(precheck.passes, isTrue);
      expect(findPointers('上次约定是什么', corpus), isNotEmpty);
    });

    test('a hit already in the asking conversation is not pointed at', () {
      const said = 'the deploywindow opens on fridays';
      final corpus = [message('ses-a', 0, said)];
      expect(
        findPointers(
          'deploywindow',
          corpus,
          inContextTexts: const [said],
        ),
        isEmpty,
      );
      expect(
        searchConversations(
          'deploywindow',
          corpus,
          inContextTexts: const [said],
        ),
        startsWith('No match outside this conversation'),
      );
    });
  });

  group('terms and Chinese rarity', () {
    test('words are lowercased and deduped; Chinese runs become bigrams', () {
      expect(extractTerms('Alpha alpha BETA-2 x'), [
        'alpha',
        'beta-2',
      ]);
      final terms = extractTerms('上次定的那个约定是什么');
      expect(terms, containsAll(['上次', '约定', '什么']));
      // No whole-run term: a long run as one term would look very rare
      // everywhere it merely occurs once.
      expect(terms, isNot(contains('上次定的那个约定是什么')));
    });

    test('a common Chinese bigram is common, so it alone is refused', () {
      final corpus = [
        for (var i = 0; i < 10; i++) message('ses-a', i, '我们先看第 $i 点'),
      ];
      final precheck = precheckQuery('我们', corpus);
      expect(precheck.frequencies['我们'], 10);
      expect(
        rarityOf(10, const ConversationSearchConfig()),
        TermRarity.common,
      );
      expect(precheck.passes, isFalse);
    });

    test('token estimate counts an ideograph as one, others four to one', () {
      expect(estimateTokens('约定部署'), 4);
      expect(estimateTokens('abcd'), 1);
      expect(estimateTokens('abcde'), 2);
      expect(estimateTokens(''), 0);
    });
  });

  group('pointer caps', () {
    test('at most three pointers are given', () {
      final corpus = [
        for (var i = 0; i < 5; i++)
          message('ses-a', i, 'alpha beta in message $i'),
      ];
      final answer = searchConversations('alpha beta', corpus);
      final numbered = [
        for (final line in answer.split('\n'))
          if (RegExp(r'^\d+\. ').hasMatch(line)) line,
      ];
      expect(numbered, hasLength(3));
      expect(answer, contains('more match(es) not shown'));
    });

    test('pointers together stay within the token cap', () {
      // Each hit's snippet is ~130 ideographs (130 tokens by the
      // estimate); three whole would pass 400 with their lines' words.
      final corpus = [
        for (var i = 0; i < 5; i++)
          message('ses-a', i, '${'甲' * 50}约定部署${'乙' * 100}'),
      ];
      final pointers = findPointers('约定部署', corpus);
      expect(pointers.length, greaterThan(3));
      final shown = formatPointers(pointers);
      expect(shown.split('\n'), hasLength(3));
      expect(estimateTokens(shown), lessThanOrEqualTo(400));
    });
  });

  group('reading by message_id', () {
    final session = [
      for (var i = 0; i < 10; i++) message('ses-a', i, 'message number $i'),
    ];

    test('reads the message with three neighbours each side', () {
      final read = formatMessageContext(session, 'ses-a:m5');
      expect(read, contains('message number 5'));
      expect(read, contains('[ses-a:m2]'));
      expect(read, contains('[ses-a:m4]'));
      expect(read, contains('[ses-a:m6]'));
      expect(read, contains('[ses-a:m8]'));
      expect(read, isNot(contains('[ses-a:m1]')));
      expect(read, isNot(contains('[ses-a:m9]')));
      expect(parseMessageId('ses-a:m5'), (sessionId: 'ses-a', index: 5));
      expect(parseMessageId('ses-a'), isNull);
      expect(messageById(session, 'ses-a:m5')?.text, 'message number 5');
    });

    test('a long message continues by the offset it ends with', () {
      final long = [
        message('ses-a', 0, 'before'),
        message('ses-a', 1, 'a' * 2000 + 'b' * 1500),
        message('ses-a', 2, 'after'),
      ];
      final first = formatMessageContext(long, 'ses-a:m1');
      expect(first, contains('characters 0–2000 of 3500'));
      expect(first, contains('a' * 100));
      final next = RegExp(r'offset: (\d+)').firstMatch(first);
      expect(next, isNotNull);
      final second = formatMessageContext(
        long,
        'ses-a:m1',
        offset: int.parse(next!.group(1)!),
      );
      expect(second, contains('characters 2000–3500 of 3500'));
      expect(second, contains('b' * 100));
      expect(second, isNot(contains('More:')));
      expect(second, contains('[ses-a:m0]'));
      expect(second, contains('[ses-a:m2]'));
    });

    test('an unknown id or a past-the-end offset is refused', () {
      expect(
        () => formatMessageContext(session, 'ses-a:m99'),
        throwsArgumentError,
      );
      expect(
        () => formatMessageContext(session, 'nonsense'),
        throwsArgumentError,
      );
      expect(
        () => formatMessageContext(session, 'ses-a:m0', offset: 9999),
        throwsArgumentError,
      );
    });
  });

  group('as a tool', () {
    final launches = <ClaudeLaunch>[];
    late KernelDescriptor kernel;
    late Workspace workspace;
    late String app;

    setUp(() {
      launches.clear();
      kernel = KernelDescriptor(
        id: 'claude-code',
        label: 'Claude Code',
        icon: Icons.auto_awesome_rounded,
        description: '',
        create: (context) => ClaudeCodeKernel(
          kernel,
          context,
          start: (launch) async {
            launches.add(launch);
            return _OwnSession(
              await MockClaudeCodeTransport.start(launch),
              launch.resume ?? 'session-${launches.length}',
            );
          },
        ),
      );
      app = Directory.systemTemp
          .createTempSync('conversation-search')
          .resolveSymbolicLinksSync();
      workspace = Workspace(kernels: [kernel], projects: [Project('app', app)]);
      SessionToolsSetting.current = () => true;
      SessionTools.register(workspace);
    });

    tearDown(() {
      SessionTools.unregister();
      SessionToolsSetting.current = () => false;
      workspace.dispose();
      Directory(app).deleteSync(recursive: true);
    });

    Future<void> settle(AgentThread thread) async {
      for (var i = 0; i < 500 && thread.session.sessionId == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      thread.session.stop();
      for (var i = 0; i < 500 && thread.session.isStreaming; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Future<String> call(
      String tool,
      Map<String, Object?> arguments, {
      String? from,
    }) async {
      final answer = await ClaudeSdkTools.handle({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {'name': tool, 'arguments': arguments},
      }, ClaudeSdkCall(cwd: app, sessionId: from));
      final result = answer['result'] as Map;
      return ((result['content'] as List).single as Map)['text'] as String;
    }

    test('is offered, points by rare words, and reads by that id', () async {
      final lead = workspace.startAgent(workspace.projectAt(app));
      lead.session.send(const ComposerMessage(text: 'coordinate'));
      await settle(lead);
      final tests = workspace.startAgent(workspace.projectAt(app));
      workspace.rename(tests, 'Tests');
      tests.session.send(
        const ComposerMessage(text: 'the deploywindow is blueridge42'),
      );
      await settle(tests);

      expect(SessionTools.names, contains('conversation_search'));
      final answer = await call('conversation_search', {
        'query': 'deploywindow blueridge42',
      }, from: lead.id);
      expect(answer, contains(SessionTools.idOf(tests)));
      final id = RegExp(r'(\S+:m\d+)').firstMatch(answer);
      expect(id, isNotNull);

      final read = await call('conversation_search', {
        'message_id': id!.group(1),
      }, from: lead.id);
      expect(read, contains('the deploywindow is blueridge42'));

      // A query nothing says refuses quietly, with no pointer. (In so
      // small a corpus even "the" is very rare; the common-word refusal
      // itself is covered above over a larger corpus.)
      final absent = await call('conversation_search', {
        'query': 'nonexistentwordzz',
      }, from: lead.id);
      expect(absent, startsWith('No pointer'));
    });
  });
}

/// The mock transport as this kernel's own session: every session it
/// plays reports the one id `mock-claude-session`, which would make the
/// two conversations here one to the tools. Forwarding, with the id
/// rewritten to this launch's.
class _OwnSession implements ClaudeCodeTransport {
  _OwnSession(this._inner, this._id);

  final ClaudeCodeTransport _inner;
  final String _id;

  @override
  Stream<Map<String, Object?>> get messages => _inner.messages.map(
    (message) => message.containsKey('session_id')
        ? {...message, 'session_id': _id}
        : message,
  );

  @override
  void write(Map<String, Object?> message) => _inner.write(message);

  @override
  void close() => _inner.close();

  @override
  Future<void> get exited => _inner.exited;
}

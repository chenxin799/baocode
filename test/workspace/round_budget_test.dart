// 协调者轮次预算：轮次计数（同一步并行一轮、派工与写入不计）、第 3 轮提醒、
// 第 6 轮默认不拒（开关打开才在等待落点拒）、首查派工检查只拒一次，
// 以及全路径 fail-open（历史读不出、没有调用方时绝不挡正常对话）。

import 'package:baocode/chat/chat_feed.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/workspace/round_budget.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// 本轮历史：用户一句话起头，其后是 [turn] 里的项。
List<ChatItem> userTurn(List<ChatItem> turn) => [
  const UserMessageItem(text: '查一下最近的合并情况'),
  ...turn,
];

/// 任务报告唤醒的轮（不是用户本人写的）：首查检查不适用。
List<ChatItem> reportTurn(List<ChatItem> turn) => [
  const UserMessageItem(text: '报告正文', fromSession: 'someone-else'),
  ...turn,
];

TerminalItem bash(String command) =>
    TerminalItem(command: command, output: '');

ToolCallItem read(String path) =>
    ToolCallItem(kind: ToolKind.read, target: path, path: path);

ToolCallItem grep(String pattern) =>
    ToolCallItem(kind: ToolKind.grep, target: pattern);

ToolCallItem edit(String path) =>
    ToolCallItem(kind: ToolKind.edit, target: path, path: path);

ToolCallItem sessionCall(String name) =>
    ToolCallItem(kind: ToolKind.other, tool: name, target: '');

ToolCallItem skillCall(String name) => ToolCallItem(
  kind: ToolKind.other,
  label: 'Used skill',
  target: name,
);

/// 步与步之间的隔断（模型的一句文本/思考）。
const stepBreak = AssistantTextItem('再看下一步');

/// [rounds] 步各自计数的历史：每步一条 Bash，步间以文本隔开。
List<ChatItem> countingTurn(int rounds) => userTurn([
  for (var i = 0; i < rounds; i++) ...[
    if (i > 0) stepBreak,
    bash('ls $i'),
  ],
]);

/// `agent_work_path_test` 同型的最小历史源。
class _Feed extends ChangeNotifier implements ChatFeed {
  _Feed(this.items);
  final List<ChatItem> items;

  @override
  int get itemCount => items.length;

  @override
  ChatItem itemAt(int index) => items[index];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 读历史就抛的源：consult 必须 fail-open。
class _ThrowingFeed extends ChangeNotifier implements ChatFeed {
  @override
  int get itemCount => throw StateError('history unreadable');

  @override
  ChatItem itemAt(int index) => throw StateError('history unreadable');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUp(RoundBudget.resetForTesting);
  tearDown(RoundBudget.resetForTesting);

  ({String? refuse, String? reminder}) consult(
    List<ChatItem> history, {
    String caller = 'caller:lead',
    RoundBudgetPoint point = RoundBudgetPoint.dispatch,
  }) => RoundBudget.consult(
    callerKey: caller,
    history: _Feed(history),
    point: point,
  );

  group('轮次计数', () {
    test('同一步并行算一轮，步与步分开算', () {
      final analysis = RoundBudget.analyze(
        userTurn([
          bash('ls'), read('a.dart'), grep('x'), // 第一步：三个并行调用
          stepBreak,
          bash('pwd'), // 第二步
        ]),
      );
      expect(analysis.rounds, 2);
    });

    test('派任务与写入不计，协调调用不计', () {
      final analysis = RoundBudget.analyze(
        userTurn([
          sessionCall('session_new'),
          stepBreak,
          edit('a.dart'),
          stepBreak,
          sessionCall('session_wait'),
          stepBreak,
          sessionCall('session_read'),
          stepBreak,
          bash('ls'),
        ]),
      );
      expect(analysis.rounds, 1);
      expect(analysis.dispatched, isTrue);
    });

    test('被拒的调用没执行，不计轮', () {
      final analysis = RoundBudget.analyze(
        userTurn([
          const ToolCallItem(
            kind: ToolKind.read,
            target: 'a.dart',
            status: ToolStatus.denied,
          ),
        ]),
      );
      expect(analysis.rounds, 0);
    });

    test('只数当前轮：上一轮的用户消息之前不算', () {
      final analysis = RoundBudget.analyze([
        ...countingTurn(3),
        const UserMessageItem(text: '新问题'),
        bash('ls'),
      ]);
      expect(analysis.rounds, 1);
      expect(analysis.userAuthored, isTrue);
    });

    test('没有用户消息的历史：轮数照数，首查不适用', () {
      final analysis = RoundBudget.analyze([bash('ls'), bash('pwd')]);
      // 无文本隔断的两个调用在同一步里，算一轮。
      expect(analysis.rounds, 1);
      expect(analysis.userAuthored, isFalse);
    });
  });

  group('提醒时点', () {
    test('第 3 轮提醒，第 2 轮不提醒', () {
      expect(consult(countingTurn(2)).reminder, isNull);
      final at3 = consult(countingTurn(3));
      expect(at3.refuse, isNull);
      expect(at3.reminder, contains('已用 3 轮'));
      expect(at3.reminder, contains('session_new'));
    });

    test('同一轮只提醒一次', () {
      expect(consult(countingTurn(4)).reminder, isNotNull);
      expect(consult(countingTurn(4)).reminder, isNull);
      // 新一轮（起点下标变了）再提醒。
      expect(
        consult([
          ...countingTurn(4),
          const UserMessageItem(text: '继续'),
          ...[for (var i = 0; i < 3; i++) ...[bash('ls $i'), if (i < 2) stepBreak]],
        ]).reminder,
        isNotNull,
      );
    });

    test('默认第 6 轮不硬拦：提醒照旧，等待落点也放行', () {
      final at6 = consult(countingTurn(6), point: RoundBudgetPoint.wait);
      expect(at6.refuse, isNull);
      expect(at6.reminder, contains('已用 6 轮'));
      expect(at6.reminder, isNot(contains('会被拒绝')));
    });

    test('开关打开时第 6 轮在等待落点可拒，派工落点永远放行', () {
      RoundBudget.blockEnabled = true;
      final waiting = consult(countingTurn(6), point: RoundBudgetPoint.wait);
      expect(waiting.refuse, contains('session_new'));
      expect(waiting.reminder, isNull);
      final dispatch = consult(
        countingTurn(6),
        caller: 'caller:dispatch',
      );
      expect(dispatch.refuse, isNull);
      // 已派工的轮在等待落点也不拒。
      final sent = consult(
        userTurn([
          sessionCall('session_new'),
          stepBreak,
          for (var i = 0; i < 6; i++) ...[
            if (i > 0) stepBreak,
            bash('ls $i'),
          ],
        ]),
        caller: 'caller:sent',
        point: RoundBudgetPoint.wait,
      );
      expect(sent.refuse, isNull);
    });
  });

  group('首查派工检查', () {
    const survey =
        'gh pr list --state merged --since 2026-01-01 && git log --after=2026-01-01';

    test('首个计数调用是跨时间窗多源核对：拒一次并要求先派任务', () {
      final history = userTurn([bash(survey)]);
      final first = consult(history);
      expect(first.refuse, contains('跨时间窗'));
      expect(first.refuse, contains('session_new'));
      // 只拒一次：紧接着的派工放行。
      expect(consult(history).refuse, isNull);
    });

    test('同一步多条命令并行也算多源核对', () {
      final analysis = RoundBudget.analyze(
        userTurn([
          bash('curl -s https://x.test/api?since=2026-01-01'),
          bash('gh release list --after 2026-01-01'),
        ]),
      );
      expect(analysis.firstKind, FirstLookupKind.survey);
    });

    test('普通首查不拦：单条命令、没有派工前的一次读取', () {
      expect(consult(userTurn([bash('git status')])).refuse, isNull);
      expect(consult(userTurn([read('a.dart')])).refuse, isNull);
      // 一条查询命令带时间窗也不算多源（要 ≥2 条）。
      expect(
        consult(
          userTurn([bash('git log --since 2026-01-01')]),
        ).refuse,
        isNull,
      );
    });

    test('派工在首查之前：此后不再判定', () {
      final history = userTurn([
        sessionCall('session_new'),
        stepBreak,
        bash(survey),
      ]);
      final analysis = RoundBudget.analyze(history);
      expect(analysis.firstKind, FirstLookupKind.none);
      expect(consult(history).refuse, isNull);
    });

    test('已经派过工的轮不补拒', () {
      final history = userTurn([
        bash(survey),
        stepBreak,
        sessionCall('session_new'),
      ]);
      expect(RoundBudget.analyze(history).dispatched, isTrue);
      expect(consult(history, point: RoundBudgetPoint.wait).refuse, isNull);
    });

    test('不是用户写的轮（报告唤醒）不拦首查', () {
      expect(consult(reportTurn([bash(survey)])).refuse, isNull);
    });

    test('制作类 skill 加载拦一次并点名；文档类 skill 不拦', () {
      final history = userTurn([skillCall('image-generator')]);
      final first = consult(history);
      expect(first.refuse, contains('image-generator'));
      expect(consult(history).refuse, isNull);
      expect(
        consult(userTurn([skillCall('pptx-generator')]), caller: 'caller:doc')
            .refuse,
        isNull,
      );
      expect(
        RoundBudget.classifySkillName('plugin:video-creator'),
        FirstLookupKind.deliverable,
      );
      expect(
        RoundBudget.classifySkillName('tts'),
        FirstLookupKind.deliverable,
      );
      expect(
        RoundBudget.classifySkillName('code-review'),
        FirstLookupKind.none,
      );
    });

    test('中文命令特征：中文时间窗与中文制作类 skill 同样命中', () {
      expect(
        RoundBudget.isSurveyCommand(
          'gh pr list --state merged && git log --since 过去30天',
        ),
        isTrue,
      );
      expect(
        RoundBudget.isSurveyCommand('curl -s https://x.test/a && ssh host "git tag"'),
        isTrue,
      );
      expect(RoundBudget.isSurveyCommand('git log --since 过去30天'), isFalse);
      expect(
        RoundBudget.classifySkillName('视频制作生成器'),
        FirstLookupKind.deliverable,
      );
      expect(
        RoundBudget.classifySkillName('图片生成'),
        FirstLookupKind.deliverable,
      );
      expect(
        RoundBudget.classifySkillName('文字转语音'),
        FirstLookupKind.deliverable,
      );
      expect(RoundBudget.classifySkillName('文档总结'), FirstLookupKind.none);
    });
  });

  group('fail-open 与正常对话', () {
    test('没有调用方历史（bot 按文件夹）时不拒不提醒', () {
      final result = RoundBudget.consult(
        callerKey: 'bot:/work/app',
        history: null,
        point: RoundBudgetPoint.dispatch,
      );
      expect(result.refuse, isNull);
      expect(result.reminder, isNull);
    });

    test('历史读不出时放行，绝不抛', () {
      final feed = _ThrowingFeed();
      addTearDown(feed.dispose);
      final result = RoundBudget.consult(
        callerKey: 'caller:broken',
        history: feed,
        point: RoundBudgetPoint.dispatch,
      );
      expect(result.refuse, isNull);
      expect(result.reminder, isNull);
    });

    test('空历史、普通一两步调查：不拒不提醒', () {
      final empty = consult(const []);
      expect(empty.refuse, isNull);
      expect(empty.reminder, isNull);
      final ordinary = consult(
        userTurn([read('a.dart'), stepBreak, grep('TODO')]),
      );
      expect(ordinary.refuse, isNull);
      expect(ordinary.reminder, isNull);
    });

    test('历史项异常形状照常推导，不会抛', () {
      final analysis = RoundBudget.analyze(
        userTurn([
          const ToolCallItem(kind: ToolKind.other, target: ''),
          const ThinkingItem(text: '想', tokens: 3),
          bash('ls'),
        ]),
      );
      // 空目标的 other 调用也是一次计数调用，思考项把它与 Bash 分成两步。
      expect(analysis.rounds, 2);
    });
  });
}

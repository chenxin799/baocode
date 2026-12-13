// 协调者轮次预算（提醒版）+ 首查派工检查。
//
// 协调者本该尽早派任务，却常先自己查上好几轮。MiniMax 的做法是数「自己查了
// 几轮」：第 3 轮提醒、第 6 轮起（仅当开关打开）拒绝计数的调用，默认
// `bunnyRoundBudgetBlock=false`，主体是提醒加遥测，全路径 fail-open。这里照抄
// 这个尺度，不做硬拦。
//
// 「轮」的口径（本项目）：同一 assistant 步里的并行调用算一轮；派任务
// （session_new/session_send、Agent 子代理、给子代理发消息）与写入（edit、todo）
// 不计。协调调用本身（session_list/read/wait/models/changes/stop/rename）也不计：
// 等报告、读别人的会话不是「自己查」。被拒的调用没有执行，不计。
//
// 计数不靠引擎钩子：本文件只在 session_new/session_send/session_wait 的落点被
// 调用，从调用方自己的会话历史里回放本轮（最后一个 UserMessageItem 之后）的
// 调用推导出轮数、是否已派工、首个计数调用是什么。历史里同一步的调用连续出现，
// 中间隔着文本/思考等项即是下一步——这是近似：一步里既无文本又接着下一步
// 调用时会被并成一轮。提醒版可接受这个近似，何况全程 fail-open：推导或状态
// 任何一步出错，都当作没用过轮次，正常对话照走。

import 'package:flutter/foundation.dart';

import '../chat/chat_feed.dart';
import '../chat/chat_models.dart';

/// 咨询的落点：派工（session_new/session_send）或等待（session_wait）。
/// 轮次硬拦（[RoundBudget.blockEnabled] 打开时）只落在等待上：派工是预算
/// 想要的出路，永远不拦；等待时还没派工，才是「先自己查」的现场。
enum RoundBudgetPoint { dispatch, wait }

/// 本轮首个计数调用的类别：跨时间窗多源核对、制作类 skill 加载，或都不是。
enum FirstLookupKind { none, survey, deliverable }

/// 一次历史回放的结果：本轮（Turn）的轮数与首查判定。
class RoundTurnAnalysis {
  const RoundTurnAnalysis({
    required this.turnStart,
    required this.userAuthored,
    required this.rounds,
    required this.dispatched,
    required this.firstKind,
    this.firstSkillName,
  });

  /// 本轮起点在历史里的下标（最后一个 UserMessageItem；无则 -1）。
  /// 同一轮对话内不变，作「每轮只提醒/只拒一次」的键。
  final int turnStart;

  /// 本轮是否由用户本人写下（不是任务报告唤醒的轮）。
  /// 首查派工检查只对这一种轮生效。
  final bool userAuthored;

  /// 本轮已用计数的轮数（见文件头口径）。
  final int rounds;

  /// 本轮是否已经派过任务（session_new/session_send/Agent/发消息）。
  final bool dispatched;

  /// 首个计数调用所在步的类别；派工在首个计数调用之前则为 none，且此后
  /// 不再判定，如 MiniMax。
  final FirstLookupKind firstKind;

  /// 首查是制作类 skill 时的 skill 名，给拒信点名。
  final String? firstSkillName;
}

/// 一次调用在轮次账里的分类：计数与否、是否派工，及首查判定要看的原文。
typedef _RoundCall = ({bool counted, bool dispatch, String? command, String? skill});

/// 派任务的工具名（app 自己的）：出现即记派工，不计轮。
const _dispatchTools = {'session_new', 'session_send'};

/// 协调类工具：不计轮（数「自己查」不数协调）。
const _freeSessionTools = {
  ..._dispatchTools,
  'session_list',
  'session_read',
  'session_wait',
  'session_models',
  'session_stop',
  'session_rename',
  'session_changes',
};

const _freeText =
    '派任务（session_new/session_send）、等待与协调读取、以及写入本身不计轮次';

const _turnOnly =
    '这条提醒只适用于本轮对话，不要保存或泛化为长期规则。';

abstract final class RoundBudget {
  /// 累计到第几轮开始提醒。
  static const remindAt = 3;

  /// 累计到第几轮起可拒（仅 [blockEnabled] 时）。
  static const blockAt = 6;

  /// 第 [blockAt] 轮起拒绝计数的调用。照 MiniMax 默认只提醒不硬拦，
  /// 默认关闭；打开后也只在未派工的等待落点拒绝（见 [RoundBudgetPoint]）。
  static bool blockEnabled = false;

  static final Set<String> _reminded = {};
  static final Set<String> _firstRefused = {};

  /// 测试用：清掉「每轮只一次」的状态并恢复默认开关。
  @visibleForTesting
  static void resetForTesting() {
    _reminded.clear();
    _firstRefused.clear();
    blockEnabled = false;
  }

  /// 从 [history] 推导当前轮：轮数、是否已派工、首查类别。全程不抛
  /// （调用方在 [consult] 里兜底，这里出错也只会把轮数算低，绝不误拦）。
  static RoundTurnAnalysis analyze(List<ChatItem> history) {
    var turnStart = -1;
    for (var i = history.length - 1; i >= 0; i--) {
      if (history[i] is UserMessageItem) {
        turnStart = i;
        break;
      }
    }
    final userAuthored = turnStart >= 0 &&
        switch (history[turnStart]) {
          UserMessageItem(:final fromSession, :final fromAgent) =>
            fromSession == null && fromAgent == null,
          _ => false,
        };

    // 切步：连续的调用算一步，中间隔着任何非调用项即下一步。
    final steps = <List<_RoundCall>>[];
    var step = <_RoundCall>[];
    void flush() {
      if (step.isNotEmpty) steps.add(step);
      step = <_RoundCall>[];
    }

    for (var i = turnStart + 1; i < history.length; i++) {
      final call = _callOf(history[i]);
      if (call == null) {
        flush();
      } else {
        step.add(call);
      }
    }
    flush();

    var rounds = 0;
    var dispatched = false;
    var decidedByDispatch = false;
    var decided = false;
    var firstKind = FirstLookupKind.none;
    String? firstSkillName;
    for (final calls in steps) {
      if (calls.any((c) => c.counted)) rounds++;
      if (calls.any((c) => c.dispatch)) dispatched = true;
      if (decided) continue;
      // 首查在本轮第一次「派工或计数」时定案，先到为准（同一步内按出现顺序）：
      // 派工先到则此后不再判定；计数先到则定性结果（哪怕是 none）即定案。
      for (final call in calls) {
        if (call.dispatch) {
          decidedByDispatch = true;
          decided = true;
          break;
        }
        if (!call.counted) continue;
        final (kind, skill) = _classifyCounted(calls);
        firstKind = kind;
        firstSkillName = skill;
        decided = true;
        break;
      }
    }
    return RoundTurnAnalysis(
      turnStart: turnStart,
      userAuthored: userAuthored,
      rounds: rounds,
      dispatched: dispatched,
      firstKind: decidedByDispatch ? FirstLookupKind.none : firstKind,
      firstSkillName: decidedByDispatch ? null : firstSkillName,
    );
  }

  /// [item] 若是一次工具调用，它在轮次账里的分类；不是调用则 null（切步）。
  static _RoundCall? _callOf(ChatItem item) => switch (item) {
    // Bash（各内核都记成 TerminalItem）：计数，命令原文供首查判定。
    TerminalItem(:final command) => (
      counted: true,
      dispatch: false,
      command: command,
      skill: null,
    ),
    // Agent 子代理就是派任务。
    AgentItem() => (counted: false, dispatch: true, command: null, skill: null),
    ToolCallItem(:final tool, :final kind, :final status, :final label, :final target, :final input) =>
      status == ToolStatus.denied
          // 被拒的调用没执行：不计轮、不派工，留个占位不切断同一步。
          ? (counted: false, dispatch: false, command: null, skill: null)
          : _toolCallOf(tool, kind, label, target, input),
    _ => null,
  };

  static _RoundCall _toolCallOf(
    String? tool,
    ToolKind kind,
    String? label,
    String target,
    Map<String, Object?> input,
  ) {
    _RoundCall free(bool dispatch) =>
        (counted: false, dispatch: dispatch, command: null, skill: null);
    if (tool != null && _dispatchTools.contains(tool)) return free(true);
    if (tool != null && _freeSessionTools.contains(tool)) return free(false);
    // 给子代理发消息（SendMessage）是续派；写入（edit/todo）不计。
    if (kind == ToolKind.message) return free(true);
    if (kind == ToolKind.edit || kind == ToolKind.todo) return free(false);
    // 技能加载：翻译层记成 label「Used/Using skill」+ target 为 skill 名；
    // 工具名兜底（个别内核路径）。
    final skill = (label == 'Used skill' || label == 'Using skill')
        ? target
        : tool == 'Skill'
        ? _string(input['skill']) ?? _string(input['command']) ?? target
        : null;
    if (skill != null) {
      return (counted: true, dispatch: false, command: null, skill: skill);
    }
    // Bash 在个别内核路径记成带工具名的 ToolCallItem。
    final command = tool == 'Bash' ? _string(input['command']) ?? target : null;
    return (counted: true, dispatch: false, command: command, skill: null);
  }

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  /// 首个计数步的判定：步内按出现顺序找第一个能定性的调用——多条 Bash
  /// 并行时命令合并看（≥2 命令可以跨调用），制作类 skill 命中即定性；
  /// 步内都只是普通查询/读取则为 none。
  static (FirstLookupKind, String?) _classifyCounted(List<_RoundCall> calls) {
    final joined = [for (final c in calls) ?c.command].join('\n');
    for (final call in calls) {
      if (call.skill case final skill?) {
        if (classifySkillName(skill) == FirstLookupKind.deliverable) {
          return (FirstLookupKind.deliverable, skill);
        }
      } else if (call.command != null && isSurveyCommand(joined)) {
        return (FirstLookupKind.survey, null);
      }
    }
    return (FirstLookupKind.none, null);
  }

  /// 一段命令文本是否是「跨时间窗/历史状态的多来源核对」：
  /// ≥2 条查询命令（git/gh/glab/lark-cli/curl/ssh，或 run_code 里的多次
  /// tools.* 调用），且带时间窗或历史状态。中文时间窗（过去N天、本周、
  /// 自…以来、截至…）与中文历史状态词同样算。
  @visibleForTesting
  static bool isSurveyCommand(String script) {
    final several =
        _surveyCommand.allMatches(script).length >= 2 ||
        _surveyToolCall.allMatches(script).length >= 2;
    return several &&
        (_timeWindow.hasMatch(script) || _historyState.hasMatch(script));
  }

  static final _surveyCommand = RegExp(r'\b(?:git|glab|gh|lark-cli|curl|ssh)\s+[a-z-]');
  static final _surveyToolCall =
      RegExp(r'\btools\.(?:bash|read|grep|glob|web_fetch|web_search)\s*\(');
  static final _timeWindow = RegExp(
    r'--(?:since|after|until|before)\b'
    r'|\b(?:since|until|after|before)='
    r'|\b(?:updated|merged|created)_(?:after|before)\b'
    r'|\b20\d{2}-\d{2}(?:-\d{2})?\b'
    r'|\b20\d{2}年'
    r'|(?:过去|最近|近)\s*(?:[0-9]+|[一二三四五六七八九十百]+)\s*(?:天|周|星期|月|年|小时|个月)'
    r'|本周|这周|上周|下周|本月|这个月|上个月|下个月|今年|去年|本季度|上季度|近一个月|近一周|近一年'
    r'|自[^\n。;]{0,12}以来|截至|时间窗|时间范围',
  );
  static final _historyState = RegExp(
    r'--state[= ]merged\b|--merged\b|state=merged'
    r'|\bgit tag\b|\btag list\b|\brelease list\b|refs/tags|--tags\b'
    r'|已合并|合并记录|合并过的|标签列表|版本列表|发布记录|历史版本',
  );

  /// skill 名（去掉 `plugin:` 前缀）是否是「只制作交付物」的制作类 skill：
  /// 媒体种类词 + 制作词，或文字转语音直名。文档格式类
  /// （ppt/docx/pdf/xlsx…）永不算——它们也要读原文，「总结这份 deck」
  /// 开场必须能跑。中文种类/制作词同样适用。
  @visibleForTesting
  static FirstLookupKind classifySkillName(String name) {
    final own = name.sliceAfterLast(':');
    if (_documentFormat.hasMatch(name)) return FirstLookupKind.none;
    final makes =
        _directMaking.hasMatch(own) ||
        (_mediaKind.hasMatch(own) && _making.hasMatch(own));
    return makes ? FirstLookupKind.deliverable : FirstLookupKind.none;
  }

  static final _documentFormat = RegExp(
    r'ppt|slide|deck|docx|\bword\b|pdf|xlsx|excel|sheet|幻灯片|演示文稿|电子表格',
    caseSensitive: false,
  );
  static final _mediaKind = RegExp(
    r'image|video|music|audio|speech|voice|poster|presentation|sticker|podcast'
    r'|图片|图像|视频|音乐|音频|语音|声音|海报|贴纸|播客|短片|动画',
    caseSensitive: false,
  );
  static final _making = RegExp(
    r'generat|creator|creater|maker|制作|生成|创作',
    caseSensitive: false,
  );
  static final _directMaking = RegExp(
    r'^(?:tts|text-to-speech)\b|文字转语音|文本转语音|语音合成',
    caseSensitive: false,
  );

  /// 第 [rounds] 轮的提醒文案（MiniMax 原文的 BaoCode 版）。
  static String reminderText(int rounds) {
    final limit = blockEnabled ? '从第 $blockAt 轮起，计数调用会被拒绝。' : '';
    return '<system-reminder>协调轮次提醒：'
        '本轮对话已用 $rounds 轮计数的工具调用（同一步并行算一轮，计法同派工纪律）。'
        '下一步应派任务（session_new），不再自己查；“再查一步就清楚了”也按超过算。'
        '$_freeText。$limit$_turnOnly</system-reminder>';
  }

  /// 轮次硬拦时的拒信（仅 [blockEnabled] 时）。
  static String roundBlockRefusal(int rounds) =>
      '本轮对话已用 $rounds 轮计数的工具调用，从第 $blockAt 轮起不再自己查。'
      '请派任务（session_new）、续派（session_send），或告诉用户现状。'
      '$_freeText，不受这条限制。';

  /// 首查派工检查的拒信：只拦第一次，写清该怎么继续。
  static String firstLookupRefusal(FirstLookupKind kind, {String? skillName}) {
    if (kind == FirstLookupKind.deliverable) {
      return [
        '这次调用没有执行：本轮第一步是加载制作交付物的 skill'
            '${skillName == null ? '' : '（$skillName）'}。',
        '制作交付物直接派任务（session_new）：把用户的要求、约束和验收写进简报，'
            '由任务去加载这个 skill 并完成制作。',
        '如果用户只是问这个 skill 能做什么、并不需要真的制作，可以直接继续：'
            '本轮首查只拦这一次，之后的调用都会放行。',
      ].join('\n');
    }
    return [
      '这次调用没有执行：本轮第一步就是跨时间窗或历史状态的多来源核对'
          '（按日期、已合并记录、tag 或版本去查）。',
      '这类核对直接派任务（session_new）：把要核对的范围、来源、时间窗和交付形式'
          '写进简报，不要先自己摸底。',
      '如果用户其实只要一条现成事实、一两次读取就能答完，可以直接继续：'
          '本轮首查只拦这一次，之后的调用都会放行。',
    ].join('\n');
  }

  /// 落点咨询：从 [history] 回放本轮，给出该拒的拒信、该提醒的提醒。
  ///
  /// 顺序：首查拒一次（未派工、用户轮、首个计数步定性命中）→ 轮次硬拦
  /// （仅 [blockEnabled] 且在等待落点）→ 第 [remindAt] 轮提醒一次。
  /// 派工落点永不因轮数被拒。任何一步出错都返回无拒无提醒（fail-open）：
  /// 预算是提醒，不是门禁，回放坏了也不许挡住正常对话。
  static ({String? refuse, String? reminder}) consult({
    required String callerKey,
    required ChatFeed? history,
    required RoundBudgetPoint point,
  }) {
    try {
      if (history == null) return (refuse: null, reminder: null);
      final items = [
        for (var i = 0; i < history.itemCount; i++) history.itemAt(i),
      ];
      final analysis = analyze(items);
      final key = '$callerKey\u0000${analysis.turnStart}';
      _pruneTurns(callerKey, key);

      final firstCheckRefusal =
          analysis.userAuthored &&
          !analysis.dispatched &&
          analysis.firstKind != FirstLookupKind.none &&
          !_firstRefused.contains(key);
      if (firstCheckRefusal) {
        _firstRefused.add(key);
        _tell(
          'refuse-first-${analysis.firstKind.name}',
          callerKey,
          analysis,
        );
        return (
          refuse: firstLookupRefusal(
            analysis.firstKind,
            skillName: analysis.firstSkillName,
          ),
          reminder: null,
        );
      }

      if (blockEnabled &&
          point == RoundBudgetPoint.wait &&
          !analysis.dispatched &&
          analysis.rounds >= blockAt) {
        _tell('refuse-rounds', callerKey, analysis);
        return (refuse: roundBlockRefusal(analysis.rounds), reminder: null);
      }

      if (analysis.rounds >= remindAt && !_reminded.contains(key)) {
        _reminded.add(key);
        _tell('remind', callerKey, analysis);
        return (refuse: null, reminder: reminderText(analysis.rounds));
      }
      return (refuse: null, reminder: null);
    } catch (error) {
      debugPrint('Round budget not consulted: $error');
      return (refuse: null, reminder: null);
    }
  }

  /// 同一调用方只留当前轮的「只一次」记录：旧轮的键清掉，免得长跑攒内存，
  /// 也免得重启后下标撞键把新一轮的提醒误吞。
  static void _pruneTurns(String callerKey, String currentKey) {
    bool stale(String key) =>
        key.startsWith('$callerKey\u0000') && key != currentKey;
    _reminded.removeWhere(stale);
    _firstRefused.removeWhere(stale);
  }

  /// 遥测一行：提醒与拒信都经这里，线名与轮次可检索。
  static void _tell(String what, String callerKey, RoundTurnAnalysis a) {
    debugPrint(
      '[round-budget] $what rounds=${a.rounds} dispatched=${a.dispatched} '
      'first=${a.firstKind.name} caller=$callerKey',
    );
  }
}

extension _SliceAfterLast on String {
  String sliceAfterLast(String separator) {
    final at = lastIndexOf(separator);
    return at < 0 ? this : substring(at + separator.length);
  }
}

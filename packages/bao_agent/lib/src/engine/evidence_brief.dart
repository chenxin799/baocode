/// The evidence a goal's verifier is given: a bounded brief of the work, in
/// place of the conversation cut off at some length. It names what the
/// agent claims, the files it changed, an index of its tool calls with how
/// each ended, and the tail of the conversation: enough to check the claim
/// against, small enough that a long session or a huge tool output cannot
/// crowd the verdict out.
library;

import '../util/json.dart';
import 'transcript.dart';

/// How a tool call ended.
enum BriefCallStatus {
  ok('ok'),
  error('error'),
  noResult('no result');

  const BriefCallStatus(this.label);

  final String label;
}

/// One call of a tool, as the brief indexes it.
class BriefCall {
  const BriefCall({
    required this.index,
    required this.name,
    required this.target,
    required this.status,
    required this.result,
  });

  /// Its place among the conversation's calls, from 1.
  final int index;
  final String name;

  /// What it was on: a path, a command, a pattern; empty when none shows.
  final String target;
  final BriefCallStatus status;

  /// The start of what it answered, on one line.
  final String result;

  String get line {
    final on = target.isEmpty ? '' : ' $target';
    final said = result.isEmpty ? '' : ' -> $result';
    return '#$index $name$on [${status.label}]$said';
  }
}

/// A file a write tool was used on.
class BriefChange {
  const BriefChange({
    required this.path,
    required this.tools,
    required this.writes,
    required this.failedLast,
  });

  final String path;

  /// The write tools used on it, in the order first used.
  final List<String> tools;
  final int writes;

  /// Whether its last write failed: the file may be as it was.
  final bool failedLast;

  String get line =>
      '$path (${tools.join(', ')} x$writes'
      '${failedLast ? ', last write FAILED' : ''})';
}

class EvidenceBrief {
  const EvidenceBrief({
    required this.condition,
    required this.claim,
    required this.changes,
    required this.calls,
    required this.tail,
    this.maxChars = defaultMaxChars,
  });

  /// What a brief takes, rendered, at most.
  static const defaultMaxChars = 14000;

  /// The tools that write files, and the input key that names the file.
  static const _writeTools = {'Write', 'Edit', 'MultiEdit', 'NotebookEdit'};
  static const _pathKeys = ['file_path', 'notebook_path', 'path'];
  static const _targetKeys = [
    'file_path',
    'notebook_path',
    'path',
    'command',
    'pattern',
    'url',
    'query',
    'description',
  ];

  /// The messages of the conversation's tail the brief quotes.
  static const _tailMessages = 6;

  /// The goal, cut to fit.
  final String condition;

  /// What the agent last said, as its claim of being done: its last text.
  final String? claim;

  /// The files the write tools were used on, in the order last written.
  final List<BriefChange> changes;

  /// Every tool call, oldest first.
  final List<BriefCall> calls;

  /// The last messages, as plain text.
  final String tail;

  final int maxChars;

  /// Whether there is nothing to check against.
  bool get isEmpty =>
      (claim == null || claim!.trim().isEmpty) &&
      calls.isEmpty &&
      tail.trim().isEmpty;

  /// Builds the brief of [messages] (as the API takes them) for [condition].
  factory EvidenceBrief.fromMessages(
    String condition,
    List<Map<String, Object?>> messages, {
    int maxChars = defaultMaxChars,
  }) {
    String? claim;
    final calls = <_Pending>[];
    final byId = <String, _Pending>{};
    for (final message in messages) {
      final assistant = message['role'] == 'assistant';
      final content = message['content'];
      if (content is String) {
        if (assistant && content.trim().isNotEmpty) claim = content.trim();
        continue;
      }
      for (final raw in asList(content)) {
        final block = asMap(raw);
        switch (block['type']) {
          case 'text' when assistant:
            final text = '${block['text'] ?? ''}'.trim();
            if (text.isNotEmpty) claim = text;
          case 'tool_use' when assistant:
            final call = _Pending(
              calls.length + 1,
              '${block['name']}',
              asMap(block['input']),
            );
            calls.add(call);
            final id = asString(block['id']);
            if (id != null) byId[id] = call;
          case 'tool_result':
            final call = byId[asString(block['tool_use_id'])];
            if (call != null) {
              call.failed = block['is_error'] == true;
              call.result = _oneLine(_resultText(block['content']), 200);
            }
        }
      }
    }

    final changes = <String, _Change>{};
    for (final call in calls) {
      if (!_writeTools.contains(call.name)) continue;
      final path = call.path;
      if (path == null) continue;
      // Last written last.
      final change = changes.remove(path) ?? _Change(path);
      changes[path] = change..add(call);
    }

    final tailStart = messages.length > _tailMessages
        ? messages.length - _tailMessages
        : 0;
    return EvidenceBrief(
      condition: _clip(condition.trim(), 800),
      claim: claim,
      changes: [for (final change in changes.values) change.toChange()],
      calls: [for (final call in calls) call.toCall()],
      tail: transcriptText(
        messages.sublist(tailStart),
        maxChars: (maxChars * _tailShare).floor(),
      ),
      maxChars: maxChars,
    );
  }

  // How the budget is shared; the rest is for the headings.
  static const _claimShare = 0.18;
  static const _changesShare = 0.18;
  static const _callsShare = 0.29;
  static const _tailShare = 0.21;

  /// The brief as text, never longer than [maxChars]; empty when there is
  /// nothing to check against.
  String render() {
    if (isEmpty) return '';
    int share(double part) => (maxChars * part).floor();
    final sections = <String>[];

    final claimText = claim;
    if (claimText != null && claimText.isNotEmpty) {
      sections.add(
        '## The agent\'s last claim\n'
        '${_clip(claimText, share(_claimShare), keepEnd: true)}',
      );
    }

    if (changes.isNotEmpty) {
      sections.add(
        '## Files changed by write tools (${changes.length})\n'
        '${_lines([for (final c in changes) c.line], share(_changesShare))}',
      );
    }

    if (calls.isNotEmpty) {
      final failed = calls
          .where((c) => c.status == BriefCallStatus.error)
          .length;
      sections.add(
        '## Tool calls (${calls.length}, $failed failed; newest last)\n'
        '${_lines([for (final c in calls) c.line], share(_callsShare))}',
      );
    }

    if (tail.trim().isNotEmpty) {
      sections.add('## The end of the conversation\n$tail');
    }

    return _clip(sections.join('\n\n'), maxChars, keepEnd: true);
  }

  Map<String, Object?> toJson() => {
    'condition': condition,
    'claim': claim,
    'changes': [for (final c in changes) c.line],
    'calls': [for (final c in calls) c.line],
    'tail': tail,
  };

  /// As many of the newest [lines] as fit in [budget] characters, oldest
  /// first, with a note of those left out.
  static String _lines(List<String> lines, int budget) {
    final kept = <String>[];
    var used = 0;
    for (final line in lines.reversed) {
      final clipped = _clip(line, 300);
      // The newline, and room for the note of what is left out.
      if (used + clipped.length + 1 > budget - 40 && kept.isNotEmpty) break;
      kept.add(clipped);
      used += clipped.length + 1;
    }
    final omitted = lines.length - kept.length;
    return [
      if (omitted > 0) '… $omitted earlier omitted',
      ...kept.reversed,
    ].join('\n');
  }

  static String _clip(String text, int max, {bool keepEnd = false}) {
    if (text.length <= max) return text;
    if (max <= 1) return '…'.substring(0, max);
    return keepEnd
        ? '…${text.substring(text.length - (max - 1))}'
        : '${text.substring(0, max - 1)}…';
  }

  static String _oneLine(String text, int max) =>
      _clip(text.replaceAll(RegExp(r'\s+'), ' ').trim(), max);

  static String _resultText(Object? content) => switch (content) {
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
}

/// A call while the messages are read: its result comes later.
class _Pending {
  _Pending(this.index, this.name, this.input);

  final int index;
  final String name;
  final Map<String, Object?> input;
  bool? failed;
  String result = '';

  String? get path {
    for (final key in EvidenceBrief._pathKeys) {
      if (asString(input[key]) case final path? when path.isNotEmpty) {
        return path;
      }
    }
    return null;
  }

  BriefCall toCall() {
    var target = '';
    for (final key in EvidenceBrief._targetKeys) {
      if (asString(input[key]) case final value? when value.isNotEmpty) {
        target = EvidenceBrief._oneLine(value, 160);
        break;
      }
    }
    return BriefCall(
      index: index,
      name: name,
      target: target,
      status: switch (failed) {
        null => BriefCallStatus.noResult,
        true => BriefCallStatus.error,
        false => BriefCallStatus.ok,
      },
      result: result,
    );
  }
}

class _Change {
  _Change(this.path);

  final String path;
  final tools = <String>[];
  var writes = 0;
  var failedLast = false;

  void add(_Pending call) {
    if (!tools.contains(call.name)) tools.add(call.name);
    writes++;
    failedLast = call.failed == true;
  }

  BriefChange toChange() => BriefChange(
    path: path,
    tools: tools,
    writes: writes,
    failedLast: failedLast,
  );
}

/// The evidence a goal's verifier is given: a bounded brief of the work, in
/// place of the conversation cut off at some length. It names what the
/// agent claims, the files it changed, an index of its tool calls with how
/// each ended, and the tail of the conversation: enough to check the claim
/// against, small enough that a long session or a huge tool output cannot
/// crowd the verdict out.
///
/// The brief ends with its coverage: how much of the source conversation
/// there was, what was cut to fit the cap, and an index of the parent inputs
/// and attachments it names without quoting. Tool-result bodies are not
/// included in full (one-line previews only) and reasoning is never
/// included, so the verifier can tell "this did not happen" apart from
/// "this was omitted by the cap".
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

/// One parent input or attachment the brief indexes without quoting it in
/// full: a preview for an input, nothing but its kind for an attachment.
class BriefRef {
  const BriefRef({
    required this.index,
    required this.kind,
    required this.preview,
  });

  /// Its place among the refs of its own list, from 1.
  final int index;

  /// `parent input` for an input; the block type (`image`, `document`) for
  /// an attachment.
  final String kind;

  /// The start of the input, on one line; empty for an attachment, whose
  /// body the brief never carries.
  final String preview;

  String get line =>
      preview.isEmpty ? '#$index $kind' : '#$index $preview';
}

/// What of the source conversation the brief covers, and what the cap cut
/// from it: the totals behind every section, with a flag on each section
/// that lost anything. [truncated] is the one flag the verifier reads
/// first: when it is set, an item missing from the brief may have been
/// omitted by the cap rather than absent from the work; when it is not,
/// absence means it did not happen.
class BriefCoverage {
  const BriefCoverage({
    required this.messageCount,
    required this.tailMessageCount,
    required this.parentInputCount,
    required this.attachmentCount,
    required this.toolCallCount,
    required this.changeCount,
    required this.claimTruncated,
    required this.changesTruncated,
    required this.callsTruncated,
    required this.parentInputsTruncated,
    required this.attachmentsTruncated,
    required this.tailClipped,
  });

  /// Every source message the brief was built from.
  final int messageCount;

  /// The messages at its end that the tail section quotes.
  final int tailMessageCount;
  final int parentInputCount;
  final int attachmentCount;
  final int toolCallCount;
  final int changeCount;

  final bool claimTruncated;
  final bool changesTruncated;
  final bool callsTruncated;
  final bool parentInputsTruncated;
  final bool attachmentsTruncated;

  /// Whether the quoted tail text itself was clipped to its share, as
  /// opposed to earlier messages merely lying outside the tail window.
  final bool tailClipped;

  /// Whether the tail section leaves anything out: earlier messages
  /// outside its window, or its text clipped to fit.
  bool get tailTruncated => tailClipped || messageCount > tailMessageCount;

  /// Whether any section omitted or clipped anything to fit the cap.
  bool get truncated =>
      claimTruncated ||
      changesTruncated ||
      callsTruncated ||
      parentInputsTruncated ||
      attachmentsTruncated ||
      tailTruncated;

  Map<String, Object?> toJson() => {
    'messages': messageCount,
    'tailMessages': tailMessageCount,
    'parentInputs': parentInputCount,
    'attachments': attachmentCount,
    'toolCalls': toolCallCount,
    'changedFiles': changeCount,
    'truncated': truncated,
    'claimTruncated': claimTruncated,
    'changesTruncated': changesTruncated,
    'callsTruncated': callsTruncated,
    'parentInputsTruncated': parentInputsTruncated,
    'attachmentsTruncated': attachmentsTruncated,
    'tailTruncated': tailTruncated,
    'tailClipped': tailClipped,
  };
}

class EvidenceBrief {
  const EvidenceBrief({
    required this.condition,
    required this.claim,
    required this.changes,
    required this.calls,
    required this.tail,
    this.maxChars = defaultMaxChars,
    this.sourceMessageCount = 0,
    this.tailMessageCount = 0,
    this.tailClipped = false,
    this.parentInputs = const [],
    this.attachments = const [],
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

  /// Every source message the brief was built from; 0 when built by hand.
  final int sourceMessageCount;

  /// The messages in the tail window, when [fromMessages] set them.
  final int tailMessageCount;

  /// Whether [tail] was clipped to its share of [maxChars].
  final bool tailClipped;

  /// The user inputs of the source conversation, previewed only: what was
  /// handed to the agent, not tool results and not reasoning.
  final List<BriefRef> parentInputs;

  /// The image and document blocks of the source conversation, by kind
  /// only: their bodies are never in the brief.
  final List<BriefRef> attachments;

  final int maxChars;

  /// The source totals and per-section truncation flags for this brief,
  /// at its own [maxChars]: what was left out to fit the cap.
  BriefCoverage get coverage {
    int share(double part) => (maxChars * part).floor();
    final messages = sourceMessageCount > 0
        ? sourceMessageCount
        : tailMessageCount;
    final inTail = tailMessageCount > 0 ? tailMessageCount : messages;
    final (:parentBudget, :attachmentBudget) = _indexBudgets(share);
    final changeFit = _fitLines([
      for (final change in changes) change.line,
    ], share(_changesShare));
    final callFit = _fitLines([
      for (final call in calls) call.line,
    ], share(_callsShare));
    final parentFit = _fitLines([
      for (final input in parentInputs) input.line,
    ], parentBudget);
    final attachmentFit = _fitLines([
      for (final attachment in attachments) attachment.line,
    ], attachmentBudget);
    return BriefCoverage(
      messageCount: messages,
      tailMessageCount: inTail,
      parentInputCount: parentInputs.length,
      attachmentCount: attachments.length,
      toolCallCount: calls.length,
      changeCount: changes.length,
      claimTruncated:
          claim != null &&
          claim!.isNotEmpty &&
          claim!.length > share(_claimShare),
      changesTruncated:
          changes.isNotEmpty &&
          (changeFit.kept.length < changes.length || changeFit.clipped),
      callsTruncated:
          calls.isNotEmpty &&
          (callFit.kept.length < calls.length || callFit.clipped),
      parentInputsTruncated:
          parentInputs.isNotEmpty &&
          (parentFit.kept.length < parentInputs.length ||
              parentFit.clipped),
      attachmentsTruncated:
          attachments.isNotEmpty &&
          (attachmentFit.kept.length < attachments.length ||
              attachmentFit.clipped),
      tailClipped: tailClipped,
    );
  }

  /// How the inputs/attachments index share splits between its two lists.
  ({int parentBudget, int attachmentBudget}) _indexBudgets(
    int Function(double) share,
  ) {
    final total = share(_indexShare);
    return (
      parentBudget: attachments.isEmpty ? total : total ~/ 2,
      attachmentBudget: parentInputs.isEmpty ? total : total ~/ 2,
    );
  }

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
    final parentInputs = <BriefRef>[];
    final attachments = <BriefRef>[];
    // An attachment is indexed by kind only, wherever it sits: a block of
    // its own, or one inside a tool result.
    void indexAttachment(Object? raw) {
      final kind = asString(asMap(raw)['type']);
      if (kind == null || (kind != 'image' && kind != 'document')) return;
      attachments.add(
        BriefRef(
          index: attachments.length + 1,
          kind: kind,
          preview: '',
        ),
      );
    }

    for (final message in messages) {
      final assistant = message['role'] == 'assistant';
      final content = message['content'];
      if (content is String) {
        if (assistant && content.trim().isNotEmpty) claim = content.trim();
        if (!assistant && content.trim().isNotEmpty) {
          parentInputs.add(
            BriefRef(
              index: parentInputs.length + 1,
              kind: 'parent input',
              preview: _oneLine(content, 160),
            ),
          );
        }
        continue;
      }
      for (final raw in asList(content)) {
        final block = asMap(raw);
        switch (block['type']) {
          case 'text' when assistant:
            final text = '${block['text'] ?? ''}'.trim();
            if (text.isNotEmpty) claim = text;
          case 'text' when !assistant:
            final text = '${block['text'] ?? ''}'.trim();
            if (text.isNotEmpty) {
              parentInputs.add(
                BriefRef(
                  index: parentInputs.length + 1,
                  kind: 'parent input',
                  preview: _oneLine(text, 160),
                ),
              );
            }
          case 'image' || 'document':
            indexAttachment(block);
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
            // A result's text is never a parent input; an image or
            // document inside it is an attachment.
            for (final part in asList(block['content'])) {
              indexAttachment(part);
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
    final tailWindow = messages.sublist(tailStart);
    final tailBudget = (maxChars * _tailShare).floor();
    final fullTail = transcriptText(tailWindow, maxChars: 1 << 30);
    return EvidenceBrief(
      condition: _clip(condition.trim(), 800),
      claim: claim,
      changes: [for (final change in changes.values) change.toChange()],
      calls: [for (final call in calls) call.toCall()],
      tail: transcriptText(tailWindow, maxChars: tailBudget),
      maxChars: maxChars,
      sourceMessageCount: messages.length,
      tailMessageCount: tailWindow.length,
      tailClipped: fullTail.length > tailBudget,
      parentInputs: parentInputs,
      attachments: attachments,
    );
  }

  // How the budget is shared; the rest is for the headings and the
  // coverage section that closes the brief.
  static const _claimShare = 0.16;
  static const _changesShare = 0.16;
  static const _callsShare = 0.26;
  static const _indexShare = 0.08;
  static const _tailShare = 0.19;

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

    final (:parentBudget, :attachmentBudget) = _indexBudgets(share);
    if (parentInputs.isNotEmpty) {
      sections.add(
        '## Parent inputs (${parentInputs.length}; previews only)\n'
        '${_lines([for (final input in parentInputs) input.line], parentBudget)}',
      );
    }

    if (attachments.isNotEmpty) {
      sections.add(
        '## Attachments (${attachments.length}; bodies not included)\n'
        '${_lines([for (final a in attachments) a.line], attachmentBudget)}',
      );
    }

    if (tail.trim().isNotEmpty) {
      sections.add('## The end of the conversation\n$tail');
    }

    // Last, so the final clip below (which keeps the end) can never cut
    // the coverage flag away: it is what tells the verifier whether an
    // absence above is a fact or an omission.
    sections.add(_coverageSection());

    return _clip(sections.join('\n\n'), maxChars, keepEnd: true);
  }

  /// The closing coverage section: the source totals, whether anything
  /// was truncated to fit, and what this brief never contains.
  String _coverageSection() {
    final flags = coverage;
    final omitted = <String>[
      if (flags.claimTruncated) 'the last claim was clipped',
      if (flags.changesTruncated) 'some changed files were omitted',
      if (flags.callsTruncated) 'some tool calls were omitted',
      if (flags.parentInputsTruncated) 'some parent inputs were omitted',
      if (flags.attachmentsTruncated) 'some attachments were omitted',
      if (flags.messageCount > flags.tailMessageCount)
        'the tail quotes only the last ${flags.tailMessageCount} of '
            '${flags.messageCount} messages',
      if (flags.tailClipped) 'the tail text was clipped',
    ];
    final verdict = flags.truncated
        ? 'Truncated: yes — ${omitted.join('; ')}. Something missing '
              'above may have been omitted by the $maxChars-character cap, '
              'not absent from the work; the indexes above still cover '
              'every source named in the counts.'
        : 'Truncated: no. Nothing was omitted by the cap: an item absent '
              'above did not happen in the sources counted here.';
    return '## Coverage\n'
        'Sources: ${flags.messageCount} messages, '
        '${flags.toolCallCount} tool calls, '
        '${flags.changeCount} changed files, '
        '${flags.parentInputCount} parent inputs, '
        '${flags.attachmentCount} attachments.\n'
        '$verdict\n'
        'Not included in full: tool-result bodies (one-line previews '
        'only) and reasoning/thinking blocks.';
  }

  Map<String, Object?> toJson() => {
    'condition': condition,
    'claim': claim,
    'changes': [for (final c in changes) c.line],
    'calls': [for (final c in calls) c.line],
    'parentInputs': [for (final input in parentInputs) input.line],
    'attachments': [for (final a in attachments) a.line],
    'coverage': coverage.toJson(),
    'tail': tail,
  };

  /// As many of the newest [lines] as fit in [budget] characters, oldest
  /// first, with a note of those left out.
  static String _lines(List<String> lines, int budget) {
    final fit = _fitLines(lines, budget);
    final omitted = lines.length - fit.kept.length;
    return [
      if (omitted > 0) '… $omitted earlier omitted',
      ...fit.kept,
    ].join('\n');
  }

  /// The newest [lines] that fit [budget] (each clipped to 300 characters,
  /// in their original order), and whether any line was clipped.
  static ({List<String> kept, bool clipped}) _fitLines(
    List<String> lines,
    int budget,
  ) {
    final kept = <String>[];
    var used = 0;
    var clipped = false;
    for (final line in lines.reversed) {
      final fitted = _clip(line, 300);
      if (fitted.length != line.length) clipped = true;
      // The newline, and room for the note of what is left out.
      if (used + fitted.length + 1 > budget - 40 && kept.isNotEmpty) break;
      kept.add(fitted);
      used += fitted.length + 1;
    }
    return (kept: kept.reversed.toList(), clipped: clipped);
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

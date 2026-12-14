import 'dart:math' as math;

import '../api/message_accumulator.dart';
import '../api/model_catalog.dart';
import '../api/model_client.dart';
import '../hooks/hooks.dart';
import '../prompts/task_prompts.dart';
import '../util/cancel.dart';
import '../util/json.dart';
import 'agent_loop.dart';
import 'history_reduction.dart';
import 'session.dart';
import 'session_store.dart';
import 'tasks.dart';
import 'token_budget.dart';
import 'transcript.dart';

/// Sums the conversation up when it fills the model's context, and goes on
/// from the summary: a boundary in the session's file, then the summary as
/// the conversation's first message.
class Compaction {
  Compaction(this.session, {this.mainLoop});

  final AgentSession session;

  /// The main agent's loop, when compaction is asked from it. Its request
  /// prefix is reused so this request reads the provider's cache; without
  /// one the summary is an isolated request of its own.
  final AgentLoop? mainLoop;

  static const _system =
      'You write the summary of a conversation between a user and a coding '
      'agent, for the work to go on from.';

  /// Whether the conversation is compacted when full.
  bool get autoEnabled {
    bool on(String key) {
      final value = session.environment[key];
      return value != null &&
          value.isNotEmpty &&
          value != '0' &&
          value != 'false';
    }

    return session.settings['autoCompactEnabled'] != false &&
        !on('DISABLE_AUTO_COMPACT') &&
        !on('DISABLE_COMPACT');
  }

  /// How full the context is: the last request's, and what was added since.
  int usedTokens(SessionStore store) {
    final messages = store.apiMessages();
    final usage = session.lastUsage;
    if (usage == null) return estimateTokens(messages);
    int count(String key) => asInt(usage[key]) ?? 0;
    final reported =
        count('input_tokens') +
        count('cache_read_input_tokens') +
        count('cache_creation_input_tokens') +
        count('output_tokens');
    final lastAnswer = messages.lastIndexWhere((m) => m['role'] == 'assistant');
    final since = lastAnswer < 0 ? messages : messages.sublist(lastAnswer + 1);
    return reported + estimateTokens(since);
  }

  /// The last precise count, by the store it was for and the id of its last
  /// message: the same conversation is not counted again on every step.
  static final Expando<({String id, int? tokens})> _preciseCounts = Expando(
    'compaction.preciseCounts',
  );

  /// How full the context is, counted precisely when the API can do it and
  /// falling back to [usedTokens] when it cannot.
  Future<int> preciseUsedTokens(SessionStore store) async {
    final id = store.leaf;
    if (id != null) {
      final cached = _preciseCounts[store];
      if (cached != null && cached.id == id) {
        return cached.tokens ?? usedTokens(store);
      }
    }
    final messages = store.apiMessages();
    final remote = await _remoteCount(messages);
    if (id != null) _preciseCounts[store] = (id: id, tokens: remote);
    return remote ?? usedTokens(store);
  }

  /// The exact count of a candidate summary, or null when the API cannot
  /// count (the caller then uses its local estimate).
  Future<int?> countText(String text) => _remoteCount([
    {'role': 'user', 'content': text},
  ]);

  /// Asks the API to count [messages], returning null on any failure. The
  /// request has the same model and system as a compaction turn so the count
  /// reflects what the model will actually be sent.
  Future<int?> _remoteCount(List<Map<String, Object?>> messages) async {
    final model = session.resolvedModel;
    try {
      return await session.client.countTokens(
        ModelRequest({
          'model': model,
          'system': [
            {'type': 'text', 'text': _system},
          ],
          'messages': messages,
          'max_tokens': 1,
        }),
      );
    } on Object {
      return null;
    }
  }

  /// The tokens the context holds before it is compacted.
  int get threshold => session.contextWindow - session.compactBuffer;

  /// Compacts if the conversation has filled the context.
  Future<void> autoCompactIfNeeded(
    SessionStore store,
    CancelToken cancel,
  ) async {
    if (!autoEnabled) return;
    final limit = threshold;
    // The local estimate is cheap but can undercount (CJK), so the API is
    // asked to count only when the estimate is near the threshold (>80%).
    if (usedTokens(store) * 5 <= limit * 4) return;
    if (await preciseUsedTokens(store) < limit) return;
    await compact(store, trigger: 'auto', cancel: cancel);
  }

  /// Sums up the conversation and goes on from the summary. Returns
  /// whether it did ([instructions] say what to keep; [tooLong], that the
  /// API refused the conversation as longer than the model takes).
  ///
  /// Nothing is written to the session until the summary is known to fit
  /// the context left after compaction. [compact] trims what it carries in
  /// stages before giving up with an [ApiError].
  Future<bool> compact(
    SessionStore store, {
    required String trigger,
    String? instructions,
    bool tooLong = false,
    required CancelToken cancel,
  }) async {
    final messages = store.apiMessages();
    if (messages.isEmpty) return false;
    final before = await preciseUsedTokens(store);
    var custom = instructions;
    if (session.hooks.has(HookEvent.preCompact)) {
      final hook = await session.hooks.run(
        HookEvent.preCompact,
        {'trigger': trigger, 'custom_instructions': instructions},
        query: trigger,
        cancel: cancel,
      );
      final added = [...hook.additionalContext, ...hook.outputs];
      if (added.isNotEmpty) {
        custom = [?instructions, ...added].join('\n\n');
      }
    }
    session.emitSystem('status', {'status': 'compacting'});
    final String summary;
    try {
      summary = await _summarize(messages, custom, cancel);
    } on Object {
      session.emitSystem('status', {'status': null});
      rethrow;
    }
    if (summary.trim().isEmpty) {
      session.emitSystem('status', {'status': null});
      return false;
    }
    // The session starts over from the summary: its SessionStart hooks
    // run again, what they add kept with it. Hook output is never trimmed.
    var started = const <String>[];
    if (session.hooks.has(HookEvent.sessionStart)) {
      final hook = await session.hooks.run(
        HookEvent.sessionStart,
        {'source': 'compact', 'model': session.resolvedModel},
        query: 'compact',
        cancel: cancel,
      );
      started = [...hook.additionalContext, ...hook.outputs];
    }
    final startedBlock = started.isEmpty
        ? ''
        : '<system-reminder>\nA SessionStart hook adds: '
              '${started.join('\n\n')}\n</system-reminder>';

    final carried = _carriedOver(store);
    final base = compactedSummary(summary, transcriptPath: store.file);
    final limit = threshold;
    String? fitted;
    var fittedLevel = 0;
    var fittedTokens = 0;
    var lastTokens = 0;
    for (var level = 0; level < 3 && fitted == null; level++) {
      final candidate = [
        if (level == 2) _trimmedSummary(base) else base,
        ...switch (level) {
          0 => carried.full,
          1 => carried.trimmed,
          _ => carried.minimal,
        },
        if (startedBlock.isNotEmpty) startedBlock,
      ].join('\n\n');
      final tokens =
          await countText(candidate) ?? estimateTextTokens(candidate);
      lastTokens = tokens;
      if (tokens <= limit) {
        fitted = candidate;
        fittedLevel = level;
        fittedTokens = tokens;
      }
    }
    if (fitted == null) {
      session.emitSystem('status', {'status': null});
      throw ApiError(
        'The compacted summary still exceeds the context window '
        '($lastTokens > $limit tokens); the summary was not written.',
        status: 400,
      );
    }
    final text = fitted;

    // Only now, with a summary that fits, touch the session: no boundary
    // or summary line is left behind by a rejected compaction.
    final boundary = store.append({
      'type': 'system',
      'subtype': 'compact_boundary',
      'content': 'Conversation compacted',
      'isMeta': false,
      'level': 'info',
      'parentUuid': null,
      'logicalParentUuid': store.leaf,
      'compactMetadata': {
        'trigger': trigger,
        'preTokens': before,
        if (tooLong) 'reason': 'prompt_too_long',
        if (tooLong) 'contextWindow': session.contextWindow,
      },
    });
    session.emit({
      'type': 'system',
      'subtype': 'compact_boundary',
      'compact_metadata': {
        'trigger': trigger,
        'pre_tokens': before,
        'post_tokens': fittedTokens,
        if (tooLong) 'reason': 'prompt_too_long',
        if (tooLong) 'context_window': session.contextWindow,
      },
      'uuid': boundary['uuid'],
    });
    final entry = store.append({
      'type': 'user',
      'message': {'role': 'user', 'content': text},
      'isCompactSummary': true,
      'isVisibleInTranscriptOnly': true,
    });
    session.emit({
      'type': 'user',
      'message': entry['message'],
      'parent_tool_use_id': null,
      'uuid': entry['uuid'],
      'isSynthetic': true,
      'isCompactSummary': true,
    });
    // Background tasks the fitted set actually carried are read now, so
    // the next compaction does not remind again; ones a tighter stage
    // dropped (or a compaction that never fit) stay unread for it.
    for (final task in switch (fittedLevel) {
      0 => carried.fullTasks,
      1 => carried.trimmedTasks,
      _ => const <BackgroundTask>[],
    }) {
      task.read = true;
    }
    // What the next request reports is the context now.
    session.lastUsage = null;
    // The files read are no longer in it: read again, they are given.
    session.mainRun.readFiles.forgetShown();
    session.emitSystem('status', {'status': null});
    session.hooks.notify(HookEvent.postCompact, {
      'trigger': trigger,
      'compact_summary': summary,
    }, query: trigger);
    return true;
  }

  /// The model's own summary, with the tail sections dropped when the
  /// context is tight. The opening is kept: the task and what is known
  /// are what the next request most needs.
  String _trimmedSummary(String base) {
    var text = base;
    for (final heading in ['- Next:', '- Where it stopped:']) {
      final at = text.indexOf(heading);
      if (at < 0) continue;
      text = text.substring(0, at).trimRight();
    }
    return text.isEmpty ? base : text;
  }

  /// What the model is to keep in view after the summary: what it was
  /// doing, beyond what the summary itself can say. [full] is the
  /// faithful set; [trimmed] and [minimal] are its shorter forms for the
  /// later stages of the fits check. [fullTasks]/[trimmedTasks] are the
  /// background tasks each set carries, for [compact] to mark read once
  /// that set is the one written.
  ({
    List<String> full,
    List<String> trimmed,
    List<String> minimal,
    List<BackgroundTask> fullTasks,
    List<BackgroundTask> trimmedTasks,
  })
  _carriedOver(SessionStore store) {
    final plan = <String>[];
    if (session.planSlug != null && session.planExists) {
      plan.add(
        '<system-reminder>\nThe plan of this session is in '
        '${session.planFilePath}.\n</system-reminder>',
      );
    }
    final goal = <String>[];
    if (session.goal != null && session.goal!.trim().isNotEmpty) {
      goal.add(
        '<system-reminder>\nThe active /goal is: '
        '${session.goal}\n</system-reminder>',
      );
    }

    // Only what followed the last boundary belongs to this segment.
    var start = 0;
    for (var i = store.chain.length - 1; i >= 0; i--) {
      final entry = store.chain[i];
      if (entry['type'] == 'system' && entry['subtype'] == 'compact_boundary') {
        start = i + 1;
        break;
      }
    }
    final segment = store.chain.skip(start).toList();

    final latest = <String>[];
    for (final entry in segment.reversed) {
      if (latest.length >= 2) break;
      if (!SessionStore.isPrompt(entry)) continue;
      final content = asMap(entry['message'])['content'];
      final text = switch (content) {
        final String s => s,
        _ => [
          for (final block in asList(content))
            if (asMap(block)['type'] == 'text') '${asMap(block)['text']}',
        ].join('\n'),
      };
      final trimmed = text.trim();
      // The /compact that triggered this very compaction is not a
      // request for the work that goes on from the summary.
      if (trimmed.isEmpty ||
          trimmed.startsWith('/compact') ||
          trimmed.contains('<command-name>/compact')) {
        continue;
      }
      latest.add(
        trimmed.length > 500 ? '${trimmed.substring(0, 500)}…' : trimmed,
      );
    }
    final words = latest.reversed.toList();
    final wordsBlock = words.isEmpty
        ? <String>[]
        : [
            '<system-reminder>\nThese are the user\'s exact words from '
                'this segment (not a model summary):\n'
                '${words.map((w) => '- $w').join('\n')}\n</system-reminder>',
          ];

    final latestFailures = <String>[];
    for (final entry in segment.reversed) {
      if (latestFailures.length >= 3) break;
      if (entry['type'] != 'user') continue;
      for (final block in asList(asMap(entry['message'])['content']).reversed) {
        final b = asMap(block);
        if (b['type'] != 'tool_result' || b['is_error'] != true) continue;
        final raw = switch (b['content']) {
          final String s => s,
          _ => [
            for (final part in asList(b['content']))
              if (asMap(part)['type'] == 'text') '${asMap(part)['text']}',
          ].join('\n'),
        };
        final text = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
        if (text.isEmpty) continue;
        latestFailures.add(
          text.length > 200 ? '${text.substring(0, 200)}…' : text,
        );
        if (latestFailures.length >= 3) break;
      }
    }
    final failures = latestFailures.reversed.toList();
    final failuresBlock = failures.isEmpty
        ? <String>[]
        : [
            '<system-reminder>\nThese tool calls failed in this segment '
                '(avoid repeating them):\n'
                '${failures.map((f) => '- $f').join('\n')}\n</system-reminder>',
          ];

    // Finished background tasks, read from the task table rather than
    // the history being summarized away: what ended beside the
    // conversation and no earlier compaction has carried over yet.
    // Three at a time, oldest first, each line within the same limits
    // as the failures above; the rest stay unread for the next round.
    // Nothing here when no task is waiting, so an empty table adds no
    // noise.
    final unread = session.tasks.unreadDone.take(3).toList();
    String taskLine(BackgroundTask task, int maxChars) {
      String collapsed(String? text) =>
          (text ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
      final detail = task.isShell
          ? 'output: ${task.outputFile}'
          : collapsed(
              task.status == TaskStatus.failed ? task.error : task.result,
            );
      final line = [
        '${task.isShell ? 'Background command' : 'Background agent'} '
            '${task.id} (${task.status.name}'
            '${task.exitCode != null ? ', exit ${task.exitCode}' : ''}): '
            '${task.description}',
        if (detail.isNotEmpty) detail,
      ].join(' — ');
      final oneLine = collapsed(line);
      return oneLine.length > maxChars
          ? '${oneLine.substring(0, maxChars)}…'
          : oneLine;
    }

    List<String> tasksBlock(int maxChars) => unread.isEmpty
        ? const []
        : [
            '<system-reminder>\nThese background tasks have finished '
                'but were not carried over by an earlier compaction:\n'
                '${unread.map((t) => '- ${taskLine(t, maxChars)}').join('\n')}'
                '\n</system-reminder>',
          ];

    return (
      full: [
        ...plan,
        ...goal,
        ...wordsBlock,
        ...failuresBlock,
        ...tasksBlock(200),
      ],
      // Keep the user's words, drop the failure excerpts, shorten the
      // quotes so the next stage has room to work with.
      trimmed: [
        ...plan,
        ...goal,
        if (wordsBlock.isNotEmpty)
          '<system-reminder>\nThe user said (exact words):\n'
              '${words.map((w) => '- ${w.length > 120 ? '${w.substring(0, 120)}…' : w}').join('\n')}\n</system-reminder>',
        ...tasksBlock(120),
      ],
      minimal: [...plan, ...goal],
      fullTasks: unread,
      trimmedTasks: unread,
    );
  }

  /// The model's summary of [messages], down-sampled in stages for as
  /// long as they do not fit. The first ask repeats the main request's
  /// prefix; a retry after a too-long prompt is isolated, as its reduced
  /// or truncated history would not repeat that prefix byte for byte.
  ///
  /// The ladder on `promptTooLong` is `h0` (the messages as they are),
  /// then `hall` (old tool results replaced by a placeholder), then
  /// `hvideo` (media removed too) — the cheapest room to give back first,
  /// before any history is lost — and only then the oldest fifth left out,
  /// up to four times. Every retry is isolated (`shared` stays false), and
  /// the stage counters only ever climb, so the loop always ends.
  Future<String> _summarize(
    List<Map<String, Object?>> messages,
    String? instructions,
    CancelToken cancel,
  ) async {
    var kept = messages;
    var shared = mainLoop != null;
    // 0: the messages as they are; 1: hall; 2: hvideo. Truncations below
    // are counted on their own, capped at four.
    var reduced = 0;
    var truncations = 0;
    while (true) {
      try {
        return await _ask(kept, instructions, cancel, shared: shared);
      } on ApiError catch (error) {
        if (!error.promptTooLong) rethrow;
        if (reduced == 0) {
          kept = reduceAllToolResults(messages);
          shared = false;
          reduced = 1;
          continue;
        }
        if (reduced == 1) {
          kept = reduceMediaBlocks(kept);
          shared = false;
          reduced = 2;
          continue;
        }
        if (truncations >= 4 || kept.length < 4) rethrow;
        shared = false;
        // A fifth of it left out, from the start: still from the user.
        var from = math.max(1, kept.length ~/ 5);
        while (from < kept.length && kept[from]['role'] != 'user') {
          from++;
        }
        if (from >= kept.length - 1) rethrow;
        truncations++;
        kept = kept.sublist(from);
        // Results whose calls were left out are refused.
        kept = toApiMessages([
          for (final m in kept) {'type': m['role'], 'message': m},
        ]);
      }
    }
  }

  Future<String> _ask(
    List<Map<String, Object?>> messages,
    String? instructions,
    CancelToken cancel, {
    required bool shared,
  }) async {
    final prefix = shared ? mainLoop!.projectPrefix() : null;
    final model = prefix?.model ?? session.resolvedModel;
    final info = session.catalog.info(model);
    final ask = {'type': 'text', 'text': compactPrompt(instructions)};
    final List<Map<String, Object?>> conversation;
    final List<Map<String, Object?>> system;
    if (prefix != null) {
      // The main request's system, tools, history and cache marks, then
      // the control as a message of its own: nothing before it changes.
      system = [
        ...prefix.system,
        {'type': 'text', 'text': _system},
      ];
      conversation = [
        ...prefix.messages,
        {
          'role': 'user',
          'content': [ask],
        },
      ];
    } else {
      system = [
        {'type': 'text', 'text': _system},
      ];
      conversation = [...messages];
      if (conversation.isNotEmpty && conversation.last['role'] == 'user') {
        final last = conversation.removeLast();
        conversation.add({
          'role': 'user',
          'content': [...asList(last['content']), ask],
        });
      } else {
        conversation.add({
          'role': 'user',
          'content': [ask],
        });
      }
    }
    // The summary keeps its own output budget and thinking setting: only
    // system, tools and messages are shared with the main request, so the
    // prefix stays byte-identical without inheriting its effort settings.
    // Its own budget still shrinks when the input is large (AC4), so a
    // big window spent on input never crowds the summary's output out.
    final configured = info.known ? math.min(20000, info.maxOutput) : 16000;
    final maxTokens = resolveDynamicMaxTokens(
      session.contextWindow,
      configured,
      estimateTokens({'system': system, 'messages': conversation}),
    );
    final settings = <String, Object?>{
      if (info.known &&
          info.canDisableThinking &&
          info.thinking != ThinkingStyle.none)
        'thinking': {'type': 'disabled'},
    };
    var accumulator = MessageAccumulator();
    await for (final event in session.client.stream(
      ModelRequest(
        prefix?.bodyWith(
              system: system,
              messages: conversation,
              maxTokens: maxTokens,
              settings: settings,
            ) ??
            {
              'model': model,
              'max_tokens': maxTokens,
              'system': system,
              'messages': conversation,
              ...settings,
            },
        betas: prefix?.betas ?? const [],
        headers: requestHints(
          session.environment,
          requestClass: 'compaction',
          agentId: mainLoop?.run.agentId,
          agentType: mainLoop?.run.agentType,
        ),
      ),
      cancel: cancel,
    )) {
      if (event['type'] == 'stream_restart') {
        accumulator = MessageAccumulator();
        continue;
      }
      accumulator.add(event);
    }
    session.addUsage(accumulator.model ?? model, accumulator.usage);
    return [
      for (final block in accumulator.content)
        if (block['type'] == 'text') '${block['text']}',
    ].join().trim();
  }
}

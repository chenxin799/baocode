/// Timing, token, rework, rollback, tool-class and session facts derived from
/// a run's raw JSONL. It returns only numeric timings, counts and tool names,
/// never prompts, tool inputs or file text.
class ToolCallTiming {
  ToolCallTiming({
    required this.id,
    required this.name,
    required this.startedAtMs,
    this.finishedAtMs,
    this.isError = false,
  });

  final String id;
  final String name;
  final int startedAtMs;
  int? finishedAtMs;
  bool isError;

  int? get durationMs =>
      finishedAtMs == null ? null : finishedAtMs! - startedAtMs;

  Map<String, Object?> toMetricJson() => {
    'name': name,
    'duration_ms': durationMs,
    'ok': finishedAtMs != null && !isError,
    'has_result': finishedAtMs != null,
  };
}

class RunAnalysis {
  RunAnalysis({
    required this.finalTurnIndex,
    required this.finalFirstTokenMs,
    required this.firstTokenByTurnMs,
    required this.finalTurnE2eMs,
    required this.sessionE2eMs,
    required this.toolCalls,
    required this.permissionRequests,
    required this.reworkCount,
    required this.rollbackCount,
    required this.mutationCount,
    required this.failedToolCount,
    required this.resultCount,
    required this.inputTokens,
    required this.outputTokens,
    required this.cacheCreationInputTokens,
    required this.cacheReadInputTokens,
    required this.sessionInputTokens,
    required this.sessionOutputTokens,
    required this.sessionCacheCreationInputTokens,
    required this.sessionCacheReadInputTokens,
    required this.costUsd,
    required this.sessionModelUsage,
    required this.lastResultSubtype,
    required this.lastResultIsError,
    required this.agentClaimedSuccess,
    required this.compactionCount,
    required this.restartCount,
    required this.subagentCalls,
    required this.bashCalls,
    required this.deliveryStateSnapshotCount,
    required this.toolUseCounts,
  });

  final int? finalTurnIndex;
  final int? finalFirstTokenMs;
  final Map<int, int> firstTokenByTurnMs;
  final int? finalTurnE2eMs;
  final int? sessionE2eMs;
  final List<ToolCallTiming> toolCalls;
  final int permissionRequests;
  final int reworkCount;
  final int rollbackCount;
  final int mutationCount;
  final int failedToolCount;
  final int resultCount;
  final int inputTokens;
  final int outputTokens;
  final int cacheCreationInputTokens;
  final int cacheReadInputTokens;
  final int sessionInputTokens;
  final int sessionOutputTokens;
  final int sessionCacheCreationInputTokens;
  final int sessionCacheReadInputTokens;
  final double costUsd;
  final Map<String, Object?> sessionModelUsage;
  final String? lastResultSubtype;
  final bool lastResultIsError;
  final bool agentClaimedSuccess;
  final int compactionCount;
  final int restartCount;
  final int subagentCalls;
  final int bashCalls;
  final int deliveryStateSnapshotCount;
  final Map<String, int> toolUseCounts;

  Map<String, Object?> toMetricJson() => {
    'first_token_ms': finalFirstTokenMs,
    'e2e_ms': finalTurnE2eMs,
    'session_e2e_ms': sessionE2eMs,
    'tool_calls': [for (final call in toolCalls) call.toMetricJson()],
    'tool_call_count': toolCalls.length,
    'tool_error_count': toolCalls.where((call) => call.isError).length,
    'tool_use_counts': toolUseCounts,
    'permission_requests': permissionRequests,
    'rework_count': reworkCount,
    'rollback_count': rollbackCount,
    'mutation_count': mutationCount,
    'failed_tool_count': failedToolCount,
    'result_count': resultCount,
    'tokens': {
      'input_tokens': inputTokens,
      'output_tokens': outputTokens,
      'cache_creation_input_tokens': cacheCreationInputTokens,
      'cache_read_input_tokens': cacheReadInputTokens,
    },
    'session_tokens': {
      'input_tokens': sessionInputTokens,
      'output_tokens': sessionOutputTokens,
      'cache_creation_input_tokens': sessionCacheCreationInputTokens,
      'cache_read_input_tokens': sessionCacheReadInputTokens,
    },
    'session_model_usage': sessionModelUsage,
    'cost_usd': costUsd,
    'last_result_subtype': lastResultSubtype,
    'last_result_is_error': lastResultIsError,
    'agent_claimed_success': agentClaimedSuccess,
    'compaction_boundaries': compactionCount,
    'restart_count': restartCount,
    'subagent_calls': subagentCalls,
    'bash_calls': bashCalls,
    'delivery_state_snapshot_count': deliveryStateSnapshotCount,
  };
}

const mutatingToolNames = {'Edit', 'Write', 'NotebookEdit'};

int? _intOf(Object? value) => value is num ? value.toInt() : null;
double? _doubleOf(Object? value) => value is num ? value.toDouble() : null;

RunAnalysis analyzeRawEvents(List<Map<String, Object?>> events) {
  final turnStarts = <int, int>{};
  int? finalTurnIndex;
  final firstTokenByTurn = <int, int>{};
  final turnResults = <int, int>{};
  final calls = <String, ToolCallTiming>{};
  final callOrder = <ToolCallTiming>[];
  var permissionRequests = 0;
  var reworkCount = 0;
  var mutationCount = 0;
  var failedToolCount = 0;
  var pendingFailedResults = 0;

  final seenFileHashes = <String, Set<String>>{};
  final previousFileHash = <String, String>{};
  var rollbackCount = 0;

  var resultCount = 0;
  var inputTokens = 0;
  var outputTokens = 0;
  var cacheCreation = 0;
  var cacheRead = 0;
  var accumulatedSessionInput = 0;
  var accumulatedSessionOutput = 0;
  var accumulatedSessionCacheCreation = 0;
  var accumulatedSessionCacheRead = 0;
  var accumulatedCostUsd = 0.0;
  final accumulatedModelUsage = <String, Map<String, Object?>>{};
  var instanceInput = 0;
  var instanceOutput = 0;
  var instanceCacheCreation = 0;
  var instanceCacheRead = 0;
  var instanceHasUsage = false;
  var instanceModelUsageCost = 0.0;
  var instanceReportedCost = 0.0;
  var instanceHasReportedCost = false;
  var instanceModelUsage = <String, Map<String, Object?>>{};

  void mergeModelUsage(Map<String, Map<String, Object?>> snapshot) {
    for (final entry in snapshot.entries) {
      final raw = entry.value;
      final current =
          accumulatedModelUsage[entry.key] ?? <String, Object?>{};
      final input = (_intOf(current['input_tokens']) ?? 0) +
          (_intOf(raw['input_tokens']) ?? 0);
      final output = (_intOf(current['output_tokens']) ?? 0) +
          (_intOf(raw['output_tokens']) ?? 0);
      final cacheWrite =
          (_intOf(current['cache_creation_input_tokens']) ?? 0) +
          (_intOf(raw['cache_creation_input_tokens']) ?? 0);
      final cacheReadTokens =
          (_intOf(current['cache_read_input_tokens']) ?? 0) +
          (_intOf(raw['cache_read_input_tokens']) ?? 0);
      final cost = (_doubleOf(current['cost_usd']) ?? 0.0) +
          (_doubleOf(raw['cost_usd']) ?? 0.0);
      accumulatedModelUsage[entry.key] = {
        'input_tokens': input,
        'output_tokens': output,
        'cache_creation_input_tokens': cacheWrite,
        'cache_read_input_tokens': cacheReadTokens,
        'cost_usd': double.parse(cost.toStringAsFixed(8)),
      };
    }
  }

  void finalizeInstance() {
    accumulatedSessionInput += instanceInput;
    accumulatedSessionOutput += instanceOutput;
    accumulatedSessionCacheCreation += instanceCacheCreation;
    accumulatedSessionCacheRead += instanceCacheRead;
    accumulatedCostUsd +=
        instanceHasReportedCost ? instanceReportedCost : instanceModelUsageCost;
    if (instanceModelUsage.isNotEmpty) mergeModelUsage(instanceModelUsage);
    instanceInput = 0;
    instanceOutput = 0;
    instanceCacheCreation = 0;
    instanceCacheRead = 0;
    instanceHasUsage = false;
    instanceModelUsageCost = 0.0;
    instanceReportedCost = 0.0;
    instanceHasReportedCost = false;
    instanceModelUsage = <String, Map<String, Object?>>{};
  }

  String? lastResultSubtype;
  var lastResultIsError = false;
  var compactionCount = 0;
  var restartCount = 0;
  var deliveryStateSnapshotCount = 0;
  final toolUseCounts = <String, int>{};

  for (final event in events) {
    final ts = _intOf(event['ts_ms']) ?? 0;
    final kind = event['kind'];
    if (kind == 'turn_start') {
      final index = _intOf(event['turn_index']);
      if (index != null) {
        turnStarts[index] = ts;
        if (event['is_final'] == true) finalTurnIndex = index;
      }
      continue;
    }
    if (kind == 'permission_request') {
      permissionRequests++;
      continue;
    }
    if (kind == 'delivery_state') {
      deliveryStateSnapshotCount++;
      continue;
    }
    if (kind == 'restart') {
      if (event['action'] == 'resumed' || event['action'] == null) {
        restartCount++;
      }
      // A new AgentEngine instance starts its session usage/cost from zero.
      // Roll the finished instance into the run totals before its successor
      // reports its own cumulative numbers.
      finalizeInstance();
      continue;
    }
    if (kind == 'file_state') {
      final files = event['files'];
      if (files is Map) {
        for (final entry in files.entries) {
          final path = '${entry.key}';
          final hash = '${entry.value}';
          final previous = previousFileHash[path];
          if (previous == hash) continue;
          final seen = seenFileHashes.putIfAbsent(path, () => <String>{});
          if (previous != null && seen.contains(hash)) rollbackCount++;
          seen.add(hash);
          previousFileHash[path] = hash;
        }
      }
      continue;
    }
    if (kind != 'engine_message') continue;
    final messageRaw = event['message'];
    if (messageRaw is! Map) continue;
    final message = messageRaw.cast<String, Object?>();
    final turnIndex = _intOf(event['turn_index']);
    final type = message['type'];
    if (type == 'system' &&
        message['subtype'] == 'compact_boundary') {
      compactionCount++;
      continue;
    }
    if (type == 'stream_event') {
      final streamed = message['event'];
      if (streamed is Map &&
          turnIndex != null &&
          !firstTokenByTurn.containsKey(turnIndex)) {
        final eventType = streamed['type'];
        if (eventType == 'content_block_start' ||
            eventType == 'content_block_delta') {
          firstTokenByTurn[turnIndex] = ts;
        }
      }
      continue;
    }
    if (type == 'assistant') {
      final nested = message['message'];
      if (nested is Map) {
        final content = nested['content'];
        if (content is List) {
          for (final block in content) {
            if (block is! Map) continue;
            if (block['type'] != 'tool_use') continue;
            final id = '${block['id']}';
            final name = '${block['name']}';
            toolUseCounts[name] = (toolUseCounts[name] ?? 0) + 1;
            final call = ToolCallTiming(id: id, name: name, startedAtMs: ts);
            calls[id] = call;
            callOrder.add(call);
            if (mutatingToolNames.contains(name)) {
              mutationCount++;
              // A failed tool result arms at most one rework; the next
              // mutating tool call consumes it.
              if (pendingFailedResults > 0) {
                reworkCount++;
                pendingFailedResults--;
              }
            }
          }
        }
      }
      continue;
    }
    if (type == 'user') {
      final nested = message['message'];
      if (nested is Map && nested['content'] is List) {
        for (final block in nested['content'] as List) {
          if (block is! Map || block['type'] != 'tool_result') continue;
          final id = '${block['tool_use_id']}';
          final call = calls[id];
          final isError = block['is_error'] == true;
          if (call != null) {
            call.finishedAtMs = ts;
            call.isError = isError;
          }
          if (isError) {
            failedToolCount++;
            pendingFailedResults++;
          }
        }
      }
      continue;
    }
    if (type == 'result') {
      resultCount++;
      if (turnIndex != null) turnResults[turnIndex] = ts;
      final usage = message['usage'];
      if (usage is Map) {
        inputTokens += _intOf(usage['input_tokens']) ?? 0;
        outputTokens += _intOf(usage['output_tokens']) ?? 0;
        cacheCreation += _intOf(usage['cache_creation_input_tokens']) ?? 0;
        cacheRead += _intOf(usage['cache_read_input_tokens']) ?? 0;
      }
      final cost = message['total_cost_usd'];
      final costNum = cost is num ? cost.toDouble() : null;
      final modelUsage = message['modelUsage'];
      var hasModelUsage = false;
      var si = 0;
      var so = 0;
      var scw = 0;
      var scr = 0;
      var scost = 0.0;
      final sanitized = <String, Map<String, Object?>>{};
      if (modelUsage is Map) {
        for (final entry in modelUsage.entries) {
          final raw = entry.value;
          if (raw is! Map) continue;
          final i = _intOf(raw['inputTokens']) ?? 0;
          final o = _intOf(raw['outputTokens']) ?? 0;
          final cw = _intOf(raw['cacheCreationInputTokens']) ?? 0;
          final cr = _intOf(raw['cacheReadInputTokens']) ?? 0;
          final c = _doubleOf(raw['costUSD']) ?? 0.0;
          si += i;
          so += o;
          scw += cw;
          scr += cr;
          scost += c;
          sanitized['${entry.key}'] = {
            'input_tokens': i,
            'output_tokens': o,
            'cache_creation_input_tokens': cw,
            'cache_read_input_tokens': cr,
            'cost_usd': double.parse(c.toStringAsFixed(8)),
          };
        }
      }
      if (sanitized.isNotEmpty) hasModelUsage = true;
      // A resumed AgentEngine resets its session usage/cost to zero. Also
      // treat any decrease as an instance boundary so a missing restart event
      // cannot silently drop accumulated cost/tokens.
      final usageRegressed =
          hasModelUsage &&
          instanceHasUsage &&
          (si < instanceInput ||
              so < instanceOutput ||
              scw < instanceCacheCreation ||
              scr < instanceCacheRead);
      final costRegressed =
          costNum != null &&
          instanceHasReportedCost &&
          costNum < instanceReportedCost;
      if (usageRegressed || costRegressed) finalizeInstance();
      if (hasModelUsage) {
        instanceInput = si;
        instanceOutput = so;
        instanceCacheCreation = scw;
        instanceCacheRead = scr;
        instanceModelUsageCost = scost;
        instanceModelUsage = sanitized;
        instanceHasUsage = true;
      }
      if (costNum != null) {
        instanceReportedCost = costNum;
        instanceHasReportedCost = true;
      }
      lastResultSubtype = message['subtype']?.toString();
      lastResultIsError = message['is_error'] == true;
    }
  }

  int? finalFirstToken;
  int? finalE2e;
  int? sessionE2e;
  if (finalTurnIndex != null) {
    final start = turnStarts[finalTurnIndex];
    final result = turnResults[finalTurnIndex];
    final first = firstTokenByTurn[finalTurnIndex];
    if (first != null && start != null) finalFirstToken = first - start;
    if (result != null && start != null) finalE2e = result - start;
  }
  if (turnStarts.isNotEmpty && turnResults.isNotEmpty) {
    final firstStart = turnStarts.values.reduce((a, b) => a < b ? a : b);
    final lastResult = turnResults.values.reduce((a, b) => a > b ? a : b);
    if (lastResult >= firstStart) sessionE2e = lastResult - firstStart;
  }
  finalizeInstance();
  var sessionInputTokens = accumulatedSessionInput;
  var sessionOutputTokens = accumulatedSessionOutput;
  var sessionCacheCreation = accumulatedSessionCacheCreation;
  var sessionCacheRead = accumulatedSessionCacheRead;
  var costUsd = accumulatedCostUsd;
  final sessionModelUsage = <String, Object?>{
    for (final entry in accumulatedModelUsage.entries)
      entry.key: Map<String, Object?>.of(entry.value),
  };
  if (sessionInputTokens == 0 &&
      sessionOutputTokens == 0 &&
      sessionCacheCreation == 0 &&
      sessionCacheRead == 0 &&
      sessionModelUsage.isEmpty) {
    sessionInputTokens = inputTokens;
    sessionOutputTokens = outputTokens;
    sessionCacheCreation = cacheCreation;
    sessionCacheRead = cacheRead;
  } else if (costUsd == 0.0 && sessionModelUsage.isNotEmpty) {
    var modelCost = 0.0;
    for (final entry in sessionModelUsage.values) {
      if (entry is Map) modelCost += _doubleOf(entry['cost_usd']) ?? 0.0;
    }
    costUsd = modelCost;
  }

  return RunAnalysis(
    finalTurnIndex: finalTurnIndex,
    finalFirstTokenMs: finalFirstToken,
    firstTokenByTurnMs: firstTokenByTurn,
    finalTurnE2eMs: finalE2e,
    sessionE2eMs: sessionE2e,
    toolCalls: callOrder,
    permissionRequests: permissionRequests,
    reworkCount: reworkCount,
    rollbackCount: rollbackCount,
    mutationCount: mutationCount,
    failedToolCount: failedToolCount,
    resultCount: resultCount,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    cacheCreationInputTokens: cacheCreation,
    cacheReadInputTokens: cacheRead,
    sessionInputTokens: sessionInputTokens,
    sessionOutputTokens: sessionOutputTokens,
    sessionCacheCreationInputTokens: sessionCacheCreation,
    sessionCacheReadInputTokens: sessionCacheRead,
    costUsd: costUsd,
    sessionModelUsage: sessionModelUsage,
    lastResultSubtype: lastResultSubtype,
    lastResultIsError: lastResultIsError,
    agentClaimedSuccess:
        resultCount > 0 && lastResultSubtype == 'success' && !lastResultIsError,
    compactionCount: compactionCount,
    restartCount: restartCount,
    subagentCalls: toolUseCounts['Agent'] ?? 0,
    bashCalls: toolUseCounts['Bash'] ?? 0,
    deliveryStateSnapshotCount: deliveryStateSnapshotCount,
    toolUseCounts: toolUseCounts,
  );
}

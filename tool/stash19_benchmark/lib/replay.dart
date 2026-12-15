import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/testing.dart';

/// Loads a deterministic model replay fixture. The fixture lives in the
/// hidden task directory, outside the agent's workspace; only its scripted
/// replies drive the offline FakeModel, never the repository or prompt.
List<Reply> loadReplayScript(String path, String workspace) {
  final decoded = jsonDecode(File(path).readAsStringSync());
  if (decoded is! Map) throw FormatException('$path: not an object');
  final replies = decoded['replies'];
  if (replies is! List || replies.isEmpty) {
    throw FormatException('$path: replies must be a non-empty list');
  }
  return [
    for (final raw in replies)
      if (raw is Map)
        _replyFromJson(raw, workspace, path)
      else
        throw FormatException('$path: reply is not an object'),
  ];
}

Reply _replyFromJson(Map<Object?, Object?> raw, String workspace, String path) {
  final blocksRaw = raw['blocks'];
  if (blocksRaw is! List) {
    throw FormatException('$path: reply blocks must be a list');
  }
  final blocks = <Map<String, Object?>>[
    for (final block in blocksRaw)
      if (block is Map)
        (_replaceTokens(block, workspace) as Map).cast<String, Object?>()
      else
        throw FormatException('$path: block is not an object'),
  ];
  final stopReason = raw['stop_reason'] as String?;
  final usageRaw = raw['usage'];
  final usage = usageRaw is Map
      ? (_replaceTokens(usageRaw, workspace) as Map).map(
          (key, value) => MapEntry('$key', value is num ? value : '$value'),
        )
      : null;
  return Reply(blocks, stopReason: stopReason, usage: usage);
}

Object? _replaceTokens(Object? value, String workspace) {
  if (value is String) return value.replaceAll('{{workspace}}', workspace);
  if (value is List) {
    return [for (final item in value) _replaceTokens(item, workspace)];
  }
  if (value is Map) {
    return {
      for (final entry in value.entries)
        '${entry.key}': _replaceTokens(entry.value, workspace),
    };
  }
  return value;
}

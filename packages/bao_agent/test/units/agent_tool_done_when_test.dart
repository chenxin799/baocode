import 'package:bao_agent/src/tools/agent_tool.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Agent tool exposes done_when and user_words in its schema', () {
    const tool = AgentTool();
    final properties = (tool.inputSchema['properties'] as Map).cast<String, Object?>();
    expect(properties, containsPair('done_when', anything));
    expect(properties, containsPair('user_words', anything));

    // A check-bearing item carries the four kinds and rejects unknown keys.
    final doneWhen = properties['done_when'] as Map;
    final variants = (doneWhen['items'] as Map)['oneOf'] as List;
    expect(variants, hasLength(2));
    final object = variants[1] as Map;
    expect(object['additionalProperties'], isFalse);
    final check = (object['properties'] as Map)['check'] as Map;
    expect(check['additionalProperties'], isFalse);
    final kind = (check['properties'] as Map)['kind'] as Map;
    expect(
      kind['enum'],
      orderedEquals(['file_exists', 'contains', 'not_contains', 'heading']),
    );
  });
}

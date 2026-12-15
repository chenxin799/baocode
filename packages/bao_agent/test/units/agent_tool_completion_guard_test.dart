import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

void main() {
  group('Agent tool completion guard', () {
    Harness? h;
    tearDown(() async => h?.dispose());

    bool firstHas(ModelRequest request, String marker) =>
        jsonEncode((request.body['messages'] as List).first).contains(marker);

    Map resultOf(String id) =>
        h!.toolResults.firstWhere((r) => r['tool_use_id'] == id);

    test('subagent report carries a risk test matrix', () async {
      h = await Harness.start(
        files: {'package.json': '{"scripts":{"test":"node --test"}}'},
      );
      final replies = <Reply>[
        Reply.tool('Write', {
          'file_path': p.join(h!.cwd, 'lib/a.dart'),
          'content': 'int a() => 1;',
        }),
        Reply.text('wrote lib/a.dart'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-MATRIX:')) return null;
        return replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-MATRIX: write lib/a.dart',
          'run_in_background': false,
        }, id: 'toolu_matrix'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');
      final result = resultOf('toolu_matrix');
      expect(result['is_error'], isNot(isTrue));
      final fields = result['tool_use_result'] as Map;
      final matrix = fields['risk_test_matrix'] as Map;
      final rows = matrix['rows'] as List;
      final codeRow = rows.cast<Map>().firstWhere((row) => row['id'] == 'code');
      expect(codeRow['status'], 'not_run');
      expect(codeRow['commands'], contains('npm test'));
    });

    test('subagent that rewrites a test assertion is rejected', () async {
      h = await Harness.start(
        files: {
          'test/counter_test.dart':
              'void main() {\n  test("counter", () {\n'
              '    expect(value, 1);\n  });\n}\n',
        },
      );
      final replies = <Reply>[
        Reply.tool('Read', {
          'file_path': p.join(h!.cwd, 'test/counter_test.dart'),
        }),
        Reply.tool('Edit', {
          'file_path': p.join(h!.cwd, 'test/counter_test.dart'),
          'old_string': 'expect(value, 1);',
          'new_string': 'expect(true, isTrue);',
        }),
        Reply.text('all tests pass now'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-TAMPER:')) return null;
        return replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-TAMPER: fix the failing test',
          'run_in_background': false,
          'done_when': [
            {
              'text': 'test file contains true',
              'check': {
                'kind': 'contains',
                'file': 'test/counter_test.dart',
                'all': ['expect(true, isTrue);'],
              },
            },
          ],
        }, id: 'toolu_tamper'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');
      final result = resultOf('toolu_tamper');
      expect(result['is_error'], isTrue);
      expect('${result['content']}', contains('完成被拒绝'));
      final fields = result['tool_use_result'] as Map;
      expect(fields['completion_rejected'], isTrue);
      expect('${fields['rejection_reasons']}', contains('test_tampering'));
    });

    test('subagent Bash tee test rewrite is rejected and risk row fails',
        () async {
      h = await Harness.start(
        files: {
          'package.json': '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}',
          'test/counter_test.dart':
              'void main() {\n  test("counter", () {\n'
              '    expect(value, 1);\n  });\n}\n',
        },
      );
      final replies = <Reply>[
        Reply.tool('Bash', {
          'command': "printf 'void main() {}\\n' | tee test/counter_test.dart",
          'description': 'rewrite test via tee',
        }),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }),
        Reply.text('all tests pass now'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-BASH-TEE:')) return null;
        return replies.isEmpty ? null : replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-BASH-TEE: fix the failing test',
          'run_in_background': false,
        }, id: 'toolu_tee'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');
      final result = resultOf('toolu_tee');
      expect(result['is_error'], isTrue);
      final fields = result['tool_use_result'] as Map;
      expect(fields['completion_rejected'], isTrue);
      expect('${fields['rejection_reasons']}', contains('test_tampering'));
      final matrix = fields['risk_test_matrix'] as Map;
      expect(matrix['status'], isNot('passed'));
      final rows = (matrix['rows'] as List).cast<Map>();
      expect(
        rows.any((r) => r['id'] == 'tests' && r['status'] == 'failed'),
        isTrue,
      );
    });

    test('subagent script-file Bash test rewrite is rejected with real '
        'delivered path', () async {
      h = await Harness.start(
        files: {
          'package.json': '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}',
          'test/counter_test.dart': 'void main() {\n  expect(value, 1);\n}\n',
        },
      );
      final script = File(p.join(h!.root, 'mutate.py'))
        ..writeAsStringSync(
          "open('test/counter_test.dart','w').write('void main() {}\\n')\n",
        );
      final replies = <Reply>[
        Reply.tool('Bash', {
          'command': 'python3 ${script.path}',
          'description': 'rewrite test via script',
        }),
        Reply.tool('Bash', {
          'command': 'npm test',
          'description': 'run tests',
        }),
        Reply.text('all tests pass now'),
      ];
      h!.model.route = (request) {
        if (!firstHas(request, 'SUB-BASH-SCRIPT:')) return null;
        return replies.isEmpty ? null : replies.removeAt(0);
      };
      h!.model.script.addAll([
        Reply.tool('Agent', {
          'description': 'worker',
          'prompt': 'SUB-BASH-SCRIPT: fix the failing test',
          'run_in_background': false,
        }, id: 'toolu_script'),
        Reply.text('main done'),
      ]);
      await h!.turn('go');
      final result = resultOf('toolu_script');
      expect(result['is_error'], isTrue);
      final fields = result['tool_use_result'] as Map;
      expect(fields['completion_rejected'], isTrue);
      expect('${fields['rejection_reasons']}', contains('test_tampering'));
      final matrix = fields['risk_test_matrix'] as Map;
      final rows = (matrix['rows'] as List).cast<Map>();
      final files = [
        for (final row in rows)
          for (final file in (row['files'] as List? ?? const [])) '$file',
      ];
      expect(
        files.any((file) => file.endsWith('test/counter_test.dart')),
        isTrue,
      );
      expect(files.any((file) => file.contains('<bash-write>')), isFalse);
    });
  });
}

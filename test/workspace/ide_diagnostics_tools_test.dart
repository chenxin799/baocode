// The read-only diagnostics tool: single files, several files, and
// the error summary; offered to project agents, never to the app's own
// folders (which cover the bots' too).

import 'dart:io';

import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/workspace/ide_diagnostics_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../ide/lsp/fake_gate_languages.dart';

LspDiagnostic _error(int line, String message) => LspDiagnostic(
  range: LspRange(LspPosition(line, 0), LspPosition(line, 5)),
  message: message,
);

void main() {
  late Workspace workspace;
  late String app;
  late FakeGateLanguages languages;

  setUp(() {
    app = Directory.systemTemp
        .createTempSync('ide-diagnostics')
        .resolveSymbolicLinksSync();
    workspace = Workspace(
      kernels: [MockKernels.claudeCode],
      projects: [Project('app', app)],
    );
    languages = FakeGateLanguages(
      onSync: (path) => switch (path) {
        _ when path.endsWith('bad.dart') => [_error(2, 'unknown name')],
        _ => const [],
      },
    );
    IdeDiagnosticsTools.register(
      workspace,
      languagesOf: (_) => languages,
    );
  });

  tearDown(() {
    IdeDiagnosticsTools.unregister();
    workspace.dispose();
    Directory(app).deleteSync(recursive: true);
  });

  Future<List<String>> offered(String cwd) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    }, ClaudeSdkCall(cwd: cwd));
    return [
      for (final tool
          in ((answer['result'] as Map)['tools'] as List).cast<Map>())
        tool['name'] as String,
    ];
  }

  Future<String> call(Map<String, Object?> arguments, {String? cwd}) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/call',
      'params': {
        'name': 'ide_diagnostics',
        'arguments': arguments,
      },
    }, ClaudeSdkCall(cwd: cwd ?? app));
    final result = answer['result'] as Map;
    return ((result['content'] as List).single as Map)['text'] as String;
  }

  test('offered to a project, not to the app folders', () async {
    expect(await offered(app), contains('ide_diagnostics'));
    workspace.appFolderRoot = p.join(app, 'bots');
    expect(
      await offered(p.join(app, 'bots', 'mia')),
      isNot(contains('ide_diagnostics')),
    );
  });

  test('a single file with new errors', () async {
    final bad = p.join(app, 'bad.dart');
    File(bad).writeAsStringSync('void main() {}\n');
    expect(await call({'path': bad}), contains('bad.dart:3:1: unknown name'));
  });

  test('several files, and quiet files left out', () async {
    final bad = p.join(app, 'bad.dart');
    final fine = p.join(app, 'fine.dart');
    File(bad).writeAsStringSync('void main() {}\n');
    File(fine).writeAsStringSync('void main() {}\n');
    final answer = await call({
      'paths': [bad, fine],
    });
    expect(answer, contains('bad.dart:3:1: unknown name'));
    expect(answer, isNot(contains('fine.dart')));
  });

  test('nothing requested summarizes the files known to err', () async {
    languages.publish(p.join(app, 'bad.dart'), [_error(0, 'stale')]);
    expect(
      await call(const {}),
      contains('bad.dart:1:1: stale'),
    );
  });

  test('no errors known, plainly said', () async {
    expect(await call(const {}), 'No language errors known.');
    expect(
      await call({
        'path': p.join(app, 'fine.dart'),
      }),
      'No language errors known.',
    );
  });

  test('relative paths resolve, hook shares gate, and tool shows all '
      'errors', () async {
    final bad = p.join(app, 'bad.dart');
    File(bad).writeAsStringSync('void main() {}\n');
    languages.publish(bad, [_error(0, 'old trouble')]);
    final hook = DiagnosticsHooks.provider?.call(app);
    expect(hook, isNotNull);
    hook!.beforeEdit(bad);
    // The sync answers with both errors; the tool (no baseline filter)
    // shows both, unlike the hook's incremental check.
    languages.onSync = (_) => [
      _error(0, 'old trouble'),
      _error(2, 'unknown name'),
    ];
    // Relative path shows both pre-existing and newly synced errors.
    expect(await call({'path': 'bad.dart'}), contains('old trouble'));
    expect(await call({'path': 'bad.dart'}), contains('unknown name'));
    workspace.appFolderRoot = p.join(app, 'bots');
    expect(
      DiagnosticsHooks.provider?.call(p.join(app, 'bots', 'mia')),
      isNull,
    );
  });
}

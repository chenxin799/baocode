// The incremental LSP error gate: baseline snapshots, new-error diffs,
// and headless degrade (no server, no wait, no hang).

import 'dart:async';

import 'package:baocode/ide/lsp/diagnostics_gate.dart';
import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_gate_languages.dart';

LspDiagnostic _error(int line, String message) => LspDiagnostic(
  range: LspRange(LspPosition(line, 0), LspPosition(line, 5)),
  message: message,
);

LspDiagnostic _warning(int line, String message) => LspDiagnostic(
  range: LspRange(LspPosition(line, 0), LspPosition(line, 5)),
  message: message,
  severity: LspDiagnosticSeverity.warning,
);

void main() {
  group('newErrors', () {
    test('keeps only the errors added since the snapshot', () {
      final old = _error(1, 'missing semicolon');
      final added = _error(2, 'unknown name');
      expect(newErrors([old], [old, added]), [added]);
    });

    test('ignores warnings and hints, old and new', () {
      expect(
        newErrors(const [], [
          _warning(0, 'unused import'),
          LspDiagnostic(
            range: LspRange(
              const LspPosition(1, 0),
              const LspPosition(1, 3),
            ),
            message: 'a hint',
            severity: LspDiagnosticSeverity.hint,
          ),
        ]),
        isEmpty,
      );
      expect(
        newErrors([_warning(0, 'unused import')], [
          _warning(0, 'unused import'),
        ]),
        isEmpty,
      );
    });

    test('the same text at another line is a new error', () {
      expect(
        newErrors([_error(1, 'bad type')], [_error(2, 'bad type')]),
        hasLength(1),
      );
    });
  });

  group('LspDiagnosticsGate', () {
    test('reports the errors an edit added, not the old ones', () async {
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => 'text',
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      languages.publish('/p/a.dart', [_error(0, 'old trouble')]);
      gate.beforeEdit('/p/a.dart');
      languages.onSync = (_) => [
        _error(0, 'old trouble'),
        _error(3, 'new trouble'),
        _warning(4, 'a warning'),
      ];
      final errors = await gate.checkFile('/p/a.dart');
      expect(errors.map((e) => e.message), ['new trouble']);
    });

    test('with no snapshot, reports the current errors', () async {
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => 'text',
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      languages.onSync = (_) => [_error(0, 'fresh')];
      expect(
        (await gate.checkFile('/p/a.dart')).map((e) => e.message),
        ['fresh'],
      );
    });

    test('versions increase with every sync of a file', () async {
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => 'text',
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      await gate.checkFile('/p/a.dart');
      await gate.checkFile('/p/a.dart');
      expect(languages.versions['/p/a.dart'], 2);
    });

    test('a silent server degrades within the timeout', () async {
      final languages = FakeGateLanguages(onSync: (_) => null);
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => 'text',
        diagnosticTimeout: const Duration(milliseconds: 50),
        coldStartTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(gate.dispose);
      gate.beforeEdit('/p/a.dart');
      expect(await gate.checkFile('/p/a.dart'), isEmpty);
    });

    test('a deleted file closes the document and reports nothing', () async {
      String? text = 'text';
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => text,
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      languages.publish('/p/a.dart', [_error(0, 'stale trouble')]);
      gate.beforeEdit('/p/a.dart');
      expect(gate.hasBaseline('/p/a.dart'), isTrue);
      // The file is gone (Write then `rm`): the next read misses.
      text = null;
      expect(await gate.checkFile('/p/a.dart'), isEmpty);
      expect(languages.closedPaths, ['/p/a.dart']);
      expect(gate.hasBaseline('/p/a.dart'), isFalse);
      // And nothing stale lingers for the turn after.
      expect(await gate.checkFile('/p/a.dart'), isEmpty);
    });

    test('a cold first sync waits longer than a warm one', () async {
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => 'text',
        diagnosticTimeout: const Duration(milliseconds: 50),
        coldStartTimeout: const Duration(milliseconds: 1000),
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      // The server answers 200ms after each sync: inside the cold
      // window, outside the warm one.
      languages.onSync = (path) {
        Future.delayed(const Duration(milliseconds: 200), () {
          languages.publish(path, [_error(1, 'slow index')]);
        });
        return null;
      };
      gate.beforeEdit('/p/a.dart');
      // Even when prewarm already opened the document before checkFile,
      // the first checkFile still gets the cold-start window.
      await pumpEventQueue();
      expect(
        (await gate.checkFile('/p/a.dart')).map((e) => e.message),
        ['slow index'],
      );
      // The slow error stands and is now baselined; a second slow
      // answer arrives too late for the warm window to count.
      gate.beforeEdit('/p/a.dart');
      languages.onSync = (path) {
        Future.delayed(const Duration(milliseconds: 200), () {
          languages.publish(path, [
            _error(1, 'slow index'),
            _error(2, 'latecomer'),
          ]);
        });
        return null;
      };
      expect(await gate.checkFile('/p/a.dart'), isEmpty);
    });

    test('beforeEdit warms an unsynced document without waiting', () async {
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => 'text',
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      gate.beforeEdit('/p/a.dart');
      // Sync, but prewarm already opened the document ahead of it.
      await pumpEventQueue();
      expect(languages.versions['/p/a.dart'], 1);
      // A second snapshot does not open it again.
      gate.beforeEdit('/p/a.dart');
      await pumpEventQueue();
      expect(languages.versions['/p/a.dart'], 1);
    });

    test('beforeEdit prewarm stays fail-open on unreadable files', () async {
      final languages = FakeGateLanguages();
      final gate = LspDiagnosticsGate(
        cwd: '/p',
        languagesOf: (_) => languages,
        readText: (_) async => null,
        settleDelay: Duration.zero,
      );
      addTearDown(gate.dispose);
      gate.beforeEdit('/p/a.dart');
      await pumpEventQueue();
      expect(languages.versions, isEmpty);
      expect(gate.hasBaseline('/p/a.dart'), isTrue);
    });
  });
}

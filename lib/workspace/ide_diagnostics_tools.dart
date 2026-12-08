// The read-only diagnostics tool an agent calls itself
// (`mcp__baocode__ide_diagnostics`): the language servers' latest errors
// for the project it works in, without opening the IDE's problems panel.
//
// Offered to project agents only: never in the app's own folders (which
// cover the bots' too, through [Workspace.isAppFolder]).

import 'dart:async';

import '../ide/lsp/diagnostics_gate.dart';
import '../ide/lsp/lsp_protocol.dart';
import '../kernel/claude_code/claude_sdk_tools.dart';
import 'workspace.dart';

/// The diagnostics tool, and the gates it reads through: one per project
/// root, reused across calls so the servers stay warm, shut down with
/// [unregister].
abstract final class IdeDiagnosticsTools {
  static const names = ['ide_diagnostics'];

  /// What the instructions are kept as ([ClaudeSdkTools.instructFor]).
  static const feature = 'diagnostics';

  /// What files are listed at most, and diagnostics each, when the agent
  /// asks for everything: enough to act on, too little to flood on.
  static const maxFiles = 20;
  static const maxPerFile = 10;
  static const maxLength = 4000;

  static const _instructions =
      'To see whether the project compiles: mcp__baocode__ide_diagnostics '
      'reads the language servers\' latest errors for its files (pass '
      '`path` or `paths`, or nothing for every file known to have errors). '
      'It only reads: it never fixes anything itself. After editing code, '
      'prefer fixing what the edit hooks already told you before asking it.';

  static LanguagesOf? _languagesOf;
  static DiagnosticTextReader? _readText;
  static final _gates = <String, LspDiagnosticsGate>{};

  /// Registers the tool for [workspace]'s projects; [languagesOf] and
  /// [readText] inject the language services and file reads (fakes in
  /// tests, a host's files on SSH later).
  static void register(
    Workspace workspace, {
    LanguagesOf? languagesOf,
    DiagnosticTextReader? readText,
  }) {
    _languagesOf = languagesOf;
    _readText = readText;
    ClaudeSdkTools.register(_tool(workspace));
    ClaudeSdkTools.instructFor(
      feature,
      (cwd) => _offered(workspace, cwd) ? _instructions : null,
    );
  }

  static void unregister() {
    for (final name in names) {
      ClaudeSdkTools.unregister(name);
    }
    ClaudeSdkTools.instruct(feature, null);
    for (final gate in _gates.values) {
      unawaited(gate.dispose());
    }
    _gates.clear();
    _languagesOf = null;
    _readText = null;
  }

  /// A project's agent's, never the app's own (nor a bot's: those live
  /// in the app's folders too).
  static bool _offered(Workspace workspace, String cwd) =>
      !workspace.isAppFolder(cwd);

  static LspDiagnosticsGate _gateFor(String cwd) =>
      _gates[cwd] ??= LspDiagnosticsGate(
        cwd: cwd,
        languagesOf: _languagesOf,
        readText: _readText,
      );

  static ClaudeSdkTool _tool(Workspace workspace) => ClaudeSdkTool(
    name: names.single,
    description:
        'Reads the language servers\' latest error diagnostics for files '
        'in this project (pass `path` or `paths`; nothing for every file '
        'known to have errors). Read-only: it never edits files.',
    inputSchema: const {
      'type': 'object',
      'properties': {
        'path': {
          'type': 'string',
          'description': 'A project file to read the errors of.',
        },
        'paths': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Several project files to read the errors of.',
        },
      },
    },
    offeredIn: (cwd) => _offered(workspace, cwd),
    run: (input, call) async {
      final paths = [
        if (input['path'] case final String path
            when path.trim().isNotEmpty)
          path.trim(),
        if (input['paths'] case final List<Object?> listed)
          for (final path in listed)
            if (path is String && path.trim().isNotEmpty) path.trim(),
      ].toSet().toList();
      final gate = _gateFor(call.cwd);
      if (paths.isEmpty) return _summarize(gate.currentErrors);
      try {
        return _summarize(await gate.checkFiles(paths));
      } on Object {
        return 'No diagnostics known.';
      }
    },
  );

  /// [found]'s errors as `path:line:column: message` lines, truncated.
  static String _summarize(Map<String, List<LspDiagnostic>> found) {
    final errors = {
      for (final entry in found.entries)
        if (entry.value.any(
          (diagnostic) =>
              diagnostic.severity == LspDiagnosticSeverity.error,
        ))
          entry.key: [
            for (final diagnostic in entry.value)
              if (diagnostic.severity == LspDiagnosticSeverity.error)
                diagnostic,
          ],
    };
    if (errors.isEmpty) return 'No language errors known.';
    final lines = <String>[];
    for (final entry in errors.entries.take(maxFiles)) {
      for (final line in formatNewErrors(
        entry.key,
        entry.value,
        maxLines: maxPerFile,
      ).split('\n')) {
        lines.add(line);
        if (lines.join('\n').length > maxLength) {
          return '${lines.join('\n')}\n…truncated.';
        }
      }
    }
    if (errors.length > maxFiles) {
      lines.add('…and ${errors.length - maxFiles} more files.');
    }
    return lines.join('\n');
  }
}

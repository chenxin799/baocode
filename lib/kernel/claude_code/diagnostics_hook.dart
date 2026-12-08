// The incremental LSP error gate on a Claude Code turn: the CLI's
// `PostToolUse` hook hears of new errors with the edit, and its `Stop`
// hook holds the turn while the turn's own new errors stand.
//
// Fail-open throughout: with no language support, no answer in time,
// or any failure, every hook answers `{}` and the turn goes on. At most
// [maxStopBlocks] stops are blocked a turn, so the agent can never be
// talked into a loop.

import '../../ide/lsp/diagnostics_gate.dart';
import '../../ide/lsp/lsp_protocol.dart';
import '../agent_kernel.dart';
import 'project_verify.dart';

/// One turn's error gate for [ClaudeCodeKernel]: [beforeEdit] snapshots
/// a file's errors ahead of an edit, [afterEdit] reports the edit's new
/// errors as `PostToolUse` context, and [stopRequested] blocks the end
/// of the turn while the turn's new errors stand.
///
/// [_touched] holds every file edited this turn ([afterEdit] saw it);
/// only baselined ones count at [stopRequested], since only those can
/// be shown to be the turn's own. [resetTurn] starts a turn over: after
/// a stop goes through, or when the next user turn begins.
class DiagnosticsHook implements TurnDiagnosticsHook {
  DiagnosticsHook({
    required LspDiagnosticsGate Function(String cwd) gateOf,
    required this.cwd,
    this.maxStopBlocks = 1,
    ProjectVerifyFileReader? readVerify,
    ProjectVerifyRunner? runVerify,
  }) : _gateOf = gateOf,
       _readVerify = readVerify ?? defaultVerifyFileReader,
       _runVerify = runVerify ?? defaultVerifyRunner;

  /// The project root the agent works in.
  final String cwd;

  /// How many stops are blocked a turn before letting it through (1:
  /// one repair round, then the turn ends whatever stands).
  final int maxStopBlocks;

  final LspDiagnosticsGate Function(String cwd) _gateOf;
  LspDiagnosticsGate? _gate;

  /// Reads `.baocode/verify.json` (injected in tests).
  final ProjectVerifyFileReader _readVerify;

  /// Runs the verify command (injected in tests).
  final ProjectVerifyRunner _runVerify;

  /// The gate, made on the first edit (nothing runs before that).
  LspDiagnosticsGate get gate => _gate ??= _gateOf(cwd);

  final _touched = <String>{};
  final _pending = <String, List<LspDiagnostic>>{};
  int _blocks = 0;

  /// Whether the turn's new errors still stand.
  bool get hasPending => _pending.isNotEmpty;

  /// Snapshots [path]'s errors ahead of the edit about to land.
  @override
  void beforeEdit(String path) {
    try {
      gate.beforeEdit(path);
    } on Object {
      // The edit goes on all the same.
    }
  }

  /// The edit's new errors as `PostToolUse` context, so the model
  /// repairs them in passing; `{}` where it added none.
  @override
  Future<Map<String, Object?>> afterEdit(String path) async {
    List<LspDiagnostic> errors;
    try {
      _touched.add(path);
      errors = await gate.checkFile(path);
    } on Object {
      return const {};
    }
    if (errors.isEmpty) {
      _pending.remove(path);
      return const {};
    }
    _pending[path] = errors;
    return {
      'hookSpecificOutput': {
        'hookEventName': 'PostToolUse',
        'additionalContext': _formatPending(),
      },
    };
  }

  /// Whether the turn may end: blocked while the turn's own new errors
  /// stand (up to [maxStopBlocks] times a turn), free otherwise. A stop
  /// already continued ([stopHookActive]) is always let through, and
  /// letting one through starts the next turn over.
  @override
  Future<Map<String, Object?>> stopRequested({
    required bool stopHookActive,
  }) async {
    if (stopHookActive || _blocks >= maxStopBlocks) {
      _reset();
      return const {};
    }
    Map<String, List<LspDiagnostic>> remaining;
    try {
      final baselined = [
        for (final path in _touched)
          if (gate.hasBaseline(path)) path,
      ];
      // Without baselines there is nothing the language servers can
      // attribute to this turn; the project check below still sees the
      // touched files.
      remaining = baselined.isEmpty
          ? const <String, List<LspDiagnostic>>{}
          : await gate.checkFiles(baselined);
    } on Object {
      _reset();
      return const {};
    }
    _pending
      ..clear()
      ..addAll(remaining);
    if (_pending.isNotEmpty) {
      _blocks += 1;
      return {
        'decision': 'block',
        'reason': _formatBlock(),
      };
    }
    // The language servers are quiet: run the project's own check
    // (`.baocode/verify.json`) where one is configured and this turn
    // touched files. A failing check blocks like new errors do; a
    // missing, broken, or unstartable one lets the turn through.
    final ProjectVerifyOutcome? verify;
    try {
      verify = await runProjectVerify(
        cwd: cwd,
        hasEdits: _touched.isNotEmpty,
        readFile: _readVerify,
        runCommand: _runVerify,
      );
    } on Object {
      _reset();
      return const {};
    }
    if (verify == null || !verify.failed) {
      _reset();
      return const {};
    }
    _blocks += 1;
    return {
      'decision': 'block',
      'reason': _formatVerifyBlock(verify),
    };
  }

  /// The next user turn begins: forget this one's files and blocks.
  @override
  void resetTurn() => _reset();

  void _reset() {
    _touched.clear();
    _pending.clear();
    _blocks = 0;
  }

  String _formatPending() => [
    'New errors from your latest edits (from the language server): '
        'fix them before continuing.',
    for (final entry in _pending.entries)
      formatNewErrors(entry.key, entry.value),
  ].join('\n');

  String _formatBlock() => [
    'This turn added errors (from the language server) that still '
        'stand: fix them before finishing.',
    for (final entry in _pending.entries)
      formatNewErrors(entry.key, entry.value),
  ].join('\n');

  String _formatVerifyBlock(ProjectVerifyOutcome verify) {
    final head = verify.timedOut
        ? 'Project verification timed out after repair: '
            'fix the failure below before finishing.'
        : 'Project verification failed (exit ${verify.exitCode}): '
            'fix the failure below before finishing.';
    if (verify.output.trim().isEmpty) return head;
    return '$head\n${truncateVerifyOutput(verify.output)}';
  }
}

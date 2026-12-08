// The project-level check behind the `Stop` gate: `<cwd>/.baocode/`
// `verify.json` names one command (a typecheck, a lint, a fast test)
// to run at the end of a turn that touched files. Missing config,
// broken JSON, or a command that never starts all fail open; a command
// that runs and fails (or times out) blocks the stop instead.
//
// Pure (no `dart:io`): file reads and process runs come in as
// [ProjectVerifyFileReader] and [ProjectVerifyRunner], so tests stay
// in memory. [defaultVerifyFileReader] and [defaultVerifyRunner] are
// the machine's own, null on the web (see `project_verify_io.dart` and
// `project_verify_stub.dart`).

import 'dart:async';

import '../../settings/jsonc.dart';
import 'project_verify_stub.dart'
    if (dart.library.io) 'project_verify_io.dart'
    as platform;

/// Reads `.baocode/verify.json`'s text for [cwd]; null where missing.
typedef ProjectVerifyFileReader = Future<String?> Function(String cwd);

/// Runs [command] in [cwd], killing it past [timeout].
typedef ProjectVerifyRunner =
    Future<ProjectVerifyOutcome> Function({
      required String cwd,
      required String command,
      required Duration timeout,
    });

/// What a verification run did: its exit code, its combined output
/// (already truncated), and whether it hit the timeout.
class ProjectVerifyOutcome {
  const ProjectVerifyOutcome({
    required this.exitCode,
    required this.output,
    required this.timedOut,
  });

  /// Zero without timing out.
  factory ProjectVerifyOutcome.pass(String output) =>
      ProjectVerifyOutcome(exitCode: 0, output: output, timedOut: false);

  final int exitCode;
  final String output;
  final bool timedOut;

  /// It ran and did not pass: failed, or never finished in time.
  bool get failed => timedOut || exitCode != 0;
}

/// `.baocode/verify.json`, parsed: which command, how long it may run,
/// and whether it needs edits to bother.
class ProjectVerifyConfig {
  const ProjectVerifyConfig({
    required this.command,
    required this.timeout,
    required this.always,
  });

  /// `{"command": "...", "timeoutSeconds": 15, "enabled": true,
  /// "when": "touched"}`. `when` is `"touched"` (the default: only run
  /// after edits) or `"always"`; `enabled: false` parses to null
  /// (disabled reads as missing).
  static ProjectVerifyConfig? parse(String text) {
    final Object? decoded;
    try {
      final errors = <JsoncParseError>[];
      decoded = parseJsonc(text, errors: errors);
      if (errors.isNotEmpty) return null;
    } on Object {
      return null;
    }
    if (decoded is! Map) return null;
    final json = decoded.cast<String, Object?>();
    if (json['enabled'] == false) return null;
    final command = json['command'];
    if (command is! String || command.trim().isEmpty) return null;
    var seconds = 15;
    final rawTimeout = json['timeoutSeconds'];
    if (rawTimeout is num) seconds = rawTimeout.toInt();
    if (rawTimeout is String) seconds = int.tryParse(rawTimeout) ?? seconds;
    seconds = seconds.clamp(1, 60);
    final when = json['when'];
    return ProjectVerifyConfig(
      command: command,
      timeout: Duration(seconds: seconds),
      always: when == 'always',
    );
  }

  /// The shell command to run.
  final String command;

  /// How long it may run (1..60s, default 15s).
  final Duration timeout;

  /// Run even when the turn touched nothing.
  final bool always;
}

/// The machine's own file reader (null text on the web: no files there).
ProjectVerifyFileReader get defaultVerifyFileReader =>
    platform.readVerifyFile;

/// The machine's own runner (unavailable on the web).
ProjectVerifyRunner get defaultVerifyRunner => platform.runVerifyCommand;

/// Long process output kept short: its head and tail with what was cut
/// in the middle, so a failing check cannot flood the model's context.
String truncateVerifyOutput(String output, {int maxLength = 2000}) {
  if (output.length <= maxLength) return output;
  final tailLength = maxLength ~/ 2;
  final headLength = maxLength - tailLength;
  return '${output.substring(0, headLength)}\n'
      '…[truncated ${output.length - maxLength} chars]…\n'
      '${output.substring(output.length - tailLength)}';
}

/// Runs the project's check where one is configured: null where there
/// is nothing to run (no config, disabled, unparsable, no edits under
/// the default `when`, or a failure before the command started), the
/// outcome where the command ran. Callers fail open on null and block
/// on a [ProjectVerifyOutcome.failed] one.
Future<ProjectVerifyOutcome?> runProjectVerify({
  required String cwd,
  required bool hasEdits,
  required ProjectVerifyFileReader readFile,
  required ProjectVerifyRunner runCommand,
}) async {
  final String? text;
  try {
    text = await readFile(cwd);
  } on Object {
    return null;
  }
  if (text == null) return null;
  final config = ProjectVerifyConfig.parse(text);
  if (config == null) return null;
  if (!hasEdits && !config.always) return null;
  try {
    return await runCommand(
      cwd: cwd,
      command: config.command,
      timeout: config.timeout,
    );
  } on Object {
    // Never starts (no executable, no folder): the turn goes on.
    return null;
  }
}

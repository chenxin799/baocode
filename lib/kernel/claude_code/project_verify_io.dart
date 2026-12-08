// The machine's half of `project_verify.dart`: reading
// `.baocode/verify.json` and running its command. Web builds use
// `project_verify_stub.dart` instead (no files, no processes).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'project_verify.dart';

/// Reads `<cwd>/.baocode/verify.json`; null where missing/unreadable.
Future<String?> readVerifyFile(String cwd) async {
  try {
    final file = File(p.join(cwd, '.baocode', 'verify.json'));
    if (!await file.exists()) return null;
    return await file.readAsString();
  } on Object {
    return null;
  }
}

/// Runs [command] in [cwd] through the system shell, killing it past
/// [timeout]. Throws where the command never starts (fail-open above).
Future<ProjectVerifyOutcome> runVerifyCommand({
  required String cwd,
  required String command,
  required Duration timeout,
}) async {
  final executable = Platform.isWindows ? 'cmd' : '/bin/sh';
  final args = Platform.isWindows ? ['/C', command] : ['-c', command];
  final process = await Process.start(
    executable,
    args,
    workingDirectory: cwd,
  );
  final stdoutFuture = process.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .join();
  final stderrFuture = process.stderr
      .transform(const Utf8Decoder(allowMalformed: true))
      .join();
  var timedOut = false;
  final exitCode = await process.exitCode.timeout(timeout, onTimeout: () {
    timedOut = true;
    try {
      process.kill(ProcessSignal.sigkill);
    } on Object {
      // Already gone: the code below still reports the timeout.
    }
    return -1;
  });
  // The pipes close once the (killed) process is reaped.
  final stdoutText = await stdoutFuture;
  final stderrText = await stderrFuture;
  final combined = [
    if (stdoutText.isNotEmpty) stdoutText,
    if (stderrText.isNotEmpty) stderrText,
  ].join('\n');
  return ProjectVerifyOutcome(
    exitCode: exitCode,
    output: truncateVerifyOutput(combined),
    timedOut: timedOut,
  );
}

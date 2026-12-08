// The web half of `project_verify.dart`: no files, no processes, so
// there is never a check to run (every read misses, every run throws
// and the hook fails open).

import 'dart:async';

import 'project_verify.dart';

/// No files on the web: always missing.
Future<String?> readVerifyFile(String cwd) async => null;

/// No processes on the web: never starts (the hook fails open).
Future<ProjectVerifyOutcome> runVerifyCommand({
  required String cwd,
  required String command,
  required Duration timeout,
}) async {
  throw StateError('Project verification is unavailable on the web.');
}

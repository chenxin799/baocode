import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart' show visibleForTesting;

import 'acp_connection.dart';

/// An `agy acp` process, its stdio as an [AcpTransport].
class AcpProcessTransport implements AcpTransport {
  AcpProcessTransport(this._process, {void Function(int code)? onExit}) {
    _stdout = _process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_line, onDone: _stdoutDone);
    _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_stderrLine);
    unawaited(
      _process.exitCode.then((code) {
        _code = code;
        onExit?.call(code);
        _finish();
        if (!_stdoutClosed) _drainAfterExit();
      }),
    );
  }

  /// How long [close] waits after SIGTERM before sending SIGKILL, so a
  /// lingering `agy acp` is not left behind on a model switch or
  /// restart. Shortened by tests.
  @visibleForTesting
  static Duration killGrace = const Duration(seconds: 3);

  /// How long [exited] waits for stdout after the process is gone: its
  /// pipe may be inherited by a child it left behind, whose closing
  /// never comes. Shortened by tests.
  @visibleForTesting
  static Duration stdoutDrainGrace = const Duration(milliseconds: 300);

  final Process _process;
  final StreamController<Map<String, Object?>> _messages =
      StreamController.broadcast();
  final List<String> _stderr = [];
  final Completer<AcpExit> _exit = Completer();
  StreamSubscription<String>? _stdout;
  int? _code;
  bool _stdoutClosed = false;

  int get pid => _process.pid;

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<AcpExit> get exited => _exit.future;

  void _line(String line) {
    if (line.trim().isEmpty) return;
    try {
      if (jsonDecode(line) case final Map<String, Object?> message) {
        _messages.add(message);
        return;
      }
    } on FormatException {
      // Not protocol: kept to say why it failed.
    }
    _stderrLine(line);
  }

  void _stderrLine(String line) {
    _stderr.add(line);
    if (_stderr.length > 30) _stderr.removeAt(0);
  }

  void _stdoutDone() {
    _stdoutClosed = true;
    _finish();
  }

  /// Whether it is gone, or going.
  bool get ended => _code != null || _closing;
  bool _closing = false;

  void _finish() {
    final code = _code;
    if (code == null || !_stdoutClosed || _exit.isCompleted) return;
    _exit.complete(AcpExit(code, _stderr.join('\n')));
    unawaited(_messages.close());
  }

  /// The process is gone but its stdout is not: a child it left behind
  /// inherited the pipe, so `onDone` never comes and [exited] would hang
  /// forever. Given a moment for the last lines, then ended without it.
  Future<void> _drainAfterExit() async {
    await Future<void>.delayed(stdoutDrainGrace);
    if (_exit.isCompleted) return;
    _stdoutClosed = true;
    unawaited(_stdout?.cancel());
    _finish();
  }

  @override
  void write(Map<String, Object?> message) {
    if (_code != null) return;
    try {
      _process.stdin.writeln(jsonEncode(message));
    } on StateError {
      // Closed under us: the exit follows.
    }
  }

  @override
  void close() {
    if (_code != null || _closing) return;
    _closing = true;
    unawaited(_process.stdin.close().catchError((_) {}));
    if (Platform.isWindows) {
      unawaited(
        Process.run('taskkill', [
          '/pid',
          '${_process.pid}',
          '/T',
          '/F',
        ]).then<void>((_) {}, onError: (Object _) => _process.kill()),
      );
    } else {
      try {
        _process.kill();
      } on Object {
        // Gone under us, or a stand-in that cannot be signalled.
        return;
      }
      // A process that ignores SIGTERM is not left behind: SIGKILL
      // once [killGrace] passes without it going.
      unawaited(_escalate());
    }
  }

  /// Sends SIGKILL where SIGTERM did not end the process within
  /// [killGrace]. A stand-in under test that never ends only records
  /// the signal; a real one is gone with it.
  Future<void> _escalate() async {
    try {
      await _process.exitCode.timeout(killGrace);
    } on TimeoutException {
      if (_code != null) return;
      try {
        _process.kill(ProcessSignal.sigkill);
      } on Object {
        // Gone under us, or a stand-in that cannot be signalled.
      }
    } on Object {
      // Its exit failed: nothing to wait on.
    }
  }
}

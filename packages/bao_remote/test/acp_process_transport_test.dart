@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:test/test.dart';

/// A process under test: its exit and stdout told apart, the signals it
/// is sent recorded.
class _FakeProcess implements Process {
  _FakeProcess() {
    // Drain stdin so IOSink.close() completes without a child reading it.
    unawaited(_in.stream.drain<void>());
  }

  final _exit = Completer<int>();
  final _out = StreamController<List<int>>();
  final _err = StreamController<List<int>>();
  final signals = <ProcessSignal>[];
  final _in = StreamController<List<int>>(sync: true);
  @override
  late final IOSink stdin = IOSink(_in.sink);

  @override
  Stream<List<int>> get stdout => _out.stream;

  @override
  Stream<List<int>> get stderr => _err.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  int get pid => 4242;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    return true;
  }

  void exit(int code) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  Future<void> close() async {
    await _out.close();
    await _err.close();
    await stdin.close();
  }
}

void main() {
  late Duration killGrace;
  late Duration drainGrace;

  setUp(() {
    killGrace = AcpProcessTransport.killGrace;
    drainGrace = AcpProcessTransport.stdoutDrainGrace;
    AcpProcessTransport.killGrace = const Duration(milliseconds: 50);
    AcpProcessTransport.stdoutDrainGrace = const Duration(milliseconds: 50);
  });

  tearDown(() {
    AcpProcessTransport.killGrace = killGrace;
    AcpProcessTransport.stdoutDrainGrace = drainGrace;
  });

  test(
    'exited completes when stdout is inherited past the process exit',
    () async {
      final process = _FakeProcess();
      addTearDown(process.close);
      final transport = AcpProcessTransport(process);
      // The process is gone, but a child it left behind holds stdout
      // open: its closing never comes, yet exited still completes.
      process.exit(0);
      final exit = await transport.exited.timeout(
        const Duration(seconds: 5),
      );
      expect(exit.code, 0);
    },
  );

  test('close escalates a lingering process to SIGKILL', () async {
    final process = _FakeProcess();
    addTearDown(process.close);
    final transport = AcpProcessTransport(process);
    transport.close();
    expect(process.signals, [ProcessSignal.sigterm]);
    // Still there past the grace: killed for good.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(process.signals, contains(ProcessSignal.sigkill));
    // Closing again sends nothing more.
    transport.close();
    process.exit(0);
    await process.close();
    expect(
      process.signals.where((s) => s == ProcessSignal.sigterm),
      hasLength(1),
    );
  });

  test('close on a process that goes needs no SIGKILL', () async {
    final process = _FakeProcess();
    addTearDown(process.close);
    final transport = AcpProcessTransport(process);
    transport.close();
    process.exit(0);
    await process.close();
    final exit = await transport.exited.timeout(const Duration(seconds: 5));
    expect(exit.code, 0);
    expect(process.signals, [ProcessSignal.sigterm]);
  });
}

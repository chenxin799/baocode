// A separate OS process used by the cross-process ticket lock test.
// Usage: dart run test/support/ledger_writer_child.dart \
//   <configDir> <cwd> <sessionId> <acceptanceCriteria> <prefix> <count>
import 'dart:io';

import 'package:bao_agent/src/engine/delivery_ledger.dart';
import 'package:bao_agent/src/engine/session.dart';

Future<void> main(List<String> args) async {
  final configDir = args[0];
  final cwd = args[1];
  final sessionId = args[2];
  final ac = args[3];
  final prefix = args[4];
  final count = int.parse(args[5]);
  final home = Directory(configDir).parent.path;
  final session = AgentSession(
    options: EngineOptions(
      cwd: cwd,
      resume: sessionId,
      configDir: configDir,
      environment: {
        'HOME': home,
        'CLAUDE_CONFIG_DIR': configDir,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'ANTHROPIC_API_KEY': 'test-key',
      },
    ),
    emit: (_) {},
    hostRequest: (_, _) async => const {},
  );
  for (var i = 0; i < count; i++) {
    final ledger = await DeliveryLedger.open(
      session: session,
      run: session.mainRun,
      cwd: cwd,
      acceptanceCriteria: ac,
      fresh: true,
    );
    await ledger.recordRisk('$prefix risk $i');
    await ledger.recordDecision('$prefix decision $i');
  }
}

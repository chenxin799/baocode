// A separate OS process used by the cross-process delivery state lock tests.
// Usage: dart run test/support/delivery_state_writer_child.dart \
//   <stateFile> <taskId> <mode> <prefix> <count>
import 'dart:io';

import 'package:bao_agent/src/engine/delivery_state.dart';
import 'package:bao_agent/src/engine/delivery_task_store.dart';

Future<void> main(List<String> args) async {
  final file = args[0];
  final taskId = args[1];
  final mode = args[2];
  final prefix = args[3];
  final count = int.parse(args[4]);
  final store = DeliveryTaskStore.openFile(file);
  if (mode == 'evidence') {
    for (var i = 0; i < count; i++) {
      store.addEvidenceRefs(
        taskId: taskId,
        refs: [
          DeliveryEvidenceRef(
            id: 'ref_${prefix}_$i',
            kind: 'note',
            ref: '$prefix ref $i',
            actor: DeliveryActor.mainAgent,
            recordedAt: '',
          ),
        ],
        actor: DeliveryActor.mainAgent,
        idempotencyKey: '$prefix:evidence:$i',
      );
    }
    stdout.writeln('ok evidence $count');
    return;
  }
  if (mode == 'ready_to_running') {
    try {
      store.transition(
        taskId: taskId,
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: prefix,
      );
      stdout.writeln('ok');
    } on DeliveryTaskError catch (error) {
      stdout.writeln('failed:${error.code}');
    }
    return;
  }
  stderr.writeln('unknown mode $mode');
  exit(64);
}

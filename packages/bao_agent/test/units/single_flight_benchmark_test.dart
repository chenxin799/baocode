import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/single_flight.dart';
import 'package:flutter_test/flutter_test.dart';

double _percentile(List<double> values, double fraction) {
  final sorted = [...values]..sort();
  final index = ((sorted.length - 1) * fraction).round();
  return sorted[index];
}

String _ms(double micros) => '${(micros / 1000).toStringAsFixed(2)}ms';

void main() {
  test('microbenchmark: duplicate in-flight read-like calls before/after '
      'single-flight', () async {
    const rounds = 25;
    const callsPerBatch = 4;
    // The work is synchronous CPU-bound, like Read's file read, decode and
    // line numbering on this isolate: concurrent duplicates cannot overlap
    // on one isolate, so executing once removes the repeated work.
    String readLike() {
      var sum = 0;
      for (var i = 0; i < 2000000; i++) {
        sum = (sum + i * 31) & 0x7fffffff;
      }
      return 'lines:$sum';
    }

    final expectedLine = readLike();
    Future<String> runOne() async => readLike();

    // Before: each duplicate call executes on its own.
    final before = <double>[];
    var beforeExecutions = 0;
    for (var round = 0; round < rounds; round++) {
      final sw = Stopwatch()..start();
      await Future.wait([
        for (var i = 0; i < callsPerBatch; i++)
          () {
            beforeExecutions++;
            return runOne();
          }(),
      ]);
      sw.stop();
      before.add(sw.elapsedMicroseconds.toDouble());
    }

    // After: identical keyed calls share one execution per batch.
    final after = <double>[];
    var afterExecutions = 0;
    for (var round = 0; round < rounds; round++) {
      final group = SingleFlightGroup<String>();
      final turn = CancelToken();
      final tickets = [
        for (var i = 0; i < callsPerBatch; i++)
          group.join(
            key: 'Read:/fixture.txt:$round',
            waiterId: '$round-$i',
            turnCancel: turn,
            waiterCancel: CancelToken(turn),
          ),
      ];
      final sw = Stopwatch()..start();
      final values = await Future.wait([
        for (final ticket in tickets)
          ticket
              .run((cancel) {
                afterExecutions++;
                return runOne();
              })
              .then((result) => result.value),
      ]);
      sw.stop();
      after.add(sw.elapsedMicroseconds.toDouble());
      expect(values, everyElement(expectedLine));
      expect(group.inFlight, 0);
    }

    final beforeP50 = _percentile(before, 0.50);
    final beforeP95 = _percentile(before, 0.95);
    final afterP50 = _percentile(after, 0.50);
    final afterP95 = _percentile(after, 0.95);
    // ignore: avoid_print
    print(
      'single-flight microbenchmark: rounds=$rounds '
      'calls_per_batch=$callsPerBatch '
      'before_executions=$beforeExecutions '
      'after_executions=$afterExecutions '
      'before_p50=${_ms(beforeP50)} before_p95=${_ms(beforeP95)} '
      'after_p50=${_ms(afterP50)} after_p95=${_ms(afterP95)}',
    );
    expect(beforeExecutions, rounds * callsPerBatch);
    expect(afterExecutions, rounds);
    expect(afterP50, lessThan(beforeP50));
    expect(afterP95, lessThan(beforeP95));
  });
}

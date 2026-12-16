import 'proc_sampler.dart';

/// Nearest-rank percentile: p95 of [n] samples is the ceil(0.95*n)-th
/// smallest. With small samples it is deliberately the observed maximum.
num? percentile(List<num> values, num percent) {
  if (values.isEmpty) return null;
  final sorted = [...values]..sort();
  final rank = (percent / 100 * sorted.length).ceil();
  final index = (rank - 1).clamp(0, sorted.length - 1);
  return sorted[index];
}

Map<String, Object?> statsOf(List<num> values) {
  if (values.isEmpty) {
    return {
      'n': 0,
      'min': null,
      'p50': null,
      'p95': null,
      'max': null,
      'mean': null,
    };
  }
  final sorted = [...values]..sort();
  final sum = sorted.fold<num>(0, (total, value) => total + value);
  return {
    'n': sorted.length,
    'min': sorted.first,
    'p50': percentile(sorted, 50),
    'p95': percentile(sorted, 95),
    'max': sorted.last,
    'mean': double.parse((sum / sorted.length).toStringAsFixed(2)),
  };
}

/// Per-run resource facts for one phase, from samples already filtered to
/// that phase. No sample text is carried into the summary.
Map<String, Object?> summarizePhaseSamples(
  List<ResourceSample> samples, {
  required String phase,
}) {
  final matching = [
    for (final sample in samples)
      if (sample.phase == phase) sample,
  ];
  if (matching.isEmpty) {
    return {
      'phase': phase,
      'sample_count': 0,
      'window_ms': null,
      'peak_rss_kb': null,
      'peak_pss_kb': null,
      'pss_complete': false,
      'peak_threads': null,
      'peak_fd_count': null,
      'peak_process_count': null,
      'peak_child_process_count': null,
      'cpu_ticks_delta': null,
      'loaded_sessions_max': null,
    };
  }
  final rss = [for (final s in matching) s.rssKb];
  final pss = [for (final s in matching) ?s.pssKb];
  final threads = [for (final s in matching) s.threads];
  final fds = [
    for (final s in matching)
      if (s.fdComplete) s.fdCount,
  ];
  final procs = [for (final s in matching) s.processCount];
  final children = [for (final s in matching) s.childProcessCount];
  final cpu = [for (final s in matching) s.cpuTicks];
  final loaded = [for (final s in matching) ?s.loadedSessions];
  final firstTs = matching.map((s) => s.tsMs).reduce((a, b) => a < b ? a : b);
  final lastTs = matching.map((s) => s.tsMs).reduce((a, b) => a > b ? a : b);
  return {
    'phase': phase,
    'sample_count': matching.length,
    'window_ms': lastTs - firstTs,
    'peak_rss_kb': rss.reduce((a, b) => a > b ? a : b),
    'peak_pss_kb': pss.isEmpty ? null : pss.reduce((a, b) => a > b ? a : b),
    'pss_complete': matching.every((s) => s.pssComplete),
    'peak_threads': threads.reduce((a, b) => a > b ? a : b),
    'peak_fd_count': fds.isEmpty ? null : fds.reduce((a, b) => a > b ? a : b),
    'peak_process_count': procs.reduce((a, b) => a > b ? a : b),
    'peak_child_process_count': children.reduce((a, b) => a > b ? a : b),
    'cpu_ticks_delta':
        cpu.reduce((a, b) => a > b ? a : b) -
        cpu.reduce((a, b) => a < b ? a : b),
    'loaded_sessions_max': loaded.isEmpty
        ? null
        : loaded.reduce((a, b) => a > b ? a : b),
  };
}

List<int?> _optionalInts(Iterable<Object?> values) => [
  for (final value in values)
    if (value is num) value.toInt(),
];

Map<String, Object?> nullableStats(Iterable<Object?> values) =>
    statsOf(_optionalInts(values).whereType<num>().toList());

import 'dart:async';
import 'dart:io';

/// One cross-process resource sample of a process tree, from Linux /proc.
/// It holds only numeric readings and run labels: never command lines,
/// environment variables or file contents.
class ResourceSample {
  ResourceSample({
    required this.tsMs,
    required this.session,
    required this.taskId,
    required this.scenario,
    required this.round,
    required this.mode,
    required this.phase,
    required this.pidTree,
    required this.rssKb,
    required this.pssKb,
    required this.pssComplete,
    required this.threads,
    required this.fdCount,
    required this.fdComplete,
    required this.cpuTicks,
    required this.loadedSessions,
  });

  final int tsMs;
  final String session;
  final String taskId;
  final String scenario;
  final int round;
  final String mode;
  final String phase;
  final List<int> pidTree;
  final int rssKb;
  final int? pssKb;
  final bool pssComplete;
  final int threads;
  final int fdCount;
  final bool fdComplete;
  final int cpuTicks;
  final int? loadedSessions;

  int get processCount => pidTree.length;
  int get childProcessCount => pidTree.isEmpty ? 0 : pidTree.length - 1;

  Map<String, Object?> toJson() => {
    'type': 'resource_sample',
    'ts_ms': tsMs,
    'session': session,
    'task_id': taskId,
    'scenario': scenario,
    'round': round,
    'mode': mode,
    'phase': phase,
    'pid_tree': pidTree,
    'process_count': processCount,
    'child_process_count': childProcessCount,
    'rss_kb': rssKb,
    'pss_kb': pssKb,
    'pss_complete': pssComplete,
    'threads': threads,
    'fd_count': fdCount,
    'fd_complete': fdComplete,
    'cpu_ticks': cpuTicks,
    'loaded_sessions': loadedSessions,
    // Dart's timer count is not exposed; Linux /proc has no timer count.
    'timers': null,
  };
}

class _ProcEntry {
  _ProcEntry({
    required this.pid,
    required this.ppid,
    required this.utime,
    required this.stime,
    required this.threads,
  });

  final int pid;
  final int ppid;
  final int utime;
  final int stime;
  final int threads;
}

class ProcSampler {
  ProcSampler({
    required this.session,
    required this.taskId,
    required this.scenario,
    required this.round,
    required this.mode,
    required this.interval,
    this.phase = 'setup',
    this.loadedSessions,
    this.onSample,
  });

  final String session;
  final String taskId;
  final String scenario;
  final int round;
  final String mode;
  final Duration interval;
  String phase;
  int? loadedSessions;
  final void Function(ResourceSample sample)? onSample;

  int? _rootPid;
  Timer? _timer;
  final List<ResourceSample> samples = [];
  bool _stopped = false;

  static bool get isSupported => Platform.isLinux && _procExists;

  static bool get _procExists => File('/proc/self/status').existsSync();

  void start(int rootPid) {
    _rootPid = rootPid;
    sampleNow();
    _timer = Timer.periodic(interval, (_) => sampleNow());
  }

  void setPhase(String next) {
    if (phase == next) return;
    phase = next;
    if (_rootPid != null) sampleNow();
  }

  void setLoadedSessions(int? count) {
    loadedSessions = count;
  }

  ResourceSample? sampleNow() {
    final root = _rootPid;
    if (root == null || _stopped) return null;
    final sample = sampleProcessTree(
      rootPid: root,
      session: session,
      taskId: taskId,
      scenario: scenario,
      round: round,
      mode: mode,
      phase: phase,
      loadedSessions: loadedSessions,
    );
    if (sample == null) return null;
    samples.add(sample);
    onSample?.call(sample);
    return sample;
  }

  void stop() {
    if (_stopped) return;
    sampleNow();
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }

  /// Reads a live snapshot of [rootPid] and all descendants from /proc.
  static ResourceSample? sampleProcessTree({
    required int rootPid,
    required String session,
    required String taskId,
    required String scenario,
    required int round,
    required String mode,
    required String phase,
    int? loadedSessions,
  }) {
    if (!Platform.isLinux) return null;
    final entries = _scanProcs();
    if (!entries.containsKey(rootPid)) return null;
    final children = <int, List<int>>{};
    for (final entry in entries.values) {
      children.putIfAbsent(entry.ppid, () => []).add(entry.pid);
    }
    final tree = <int>[];
    final stack = <int>[rootPid];
    while (stack.isNotEmpty) {
      final pid = stack.removeLast();
      tree.add(pid);
      final kids = children[pid];
      if (kids != null) stack.addAll(kids);
    }
    tree.sort();
    var rssKb = 0;
    var pssKb = 0;
    var pssSeen = 0;
    var pssComplete = true;
    var threads = 0;
    var fdCount = 0;
    var fdComplete = true;
    var cpuTicks = 0;
    for (final pid in tree) {
      final entry = entries[pid]!;
      threads += entry.threads;
      cpuTicks += entry.utime + entry.stime;
      rssKb += _readRssKb(pid);
      final pss = _readPssKb(pid);
      if (pss == null) {
        pssComplete = false;
      } else {
        pssSeen++;
        pssKb += pss;
      }
      final fd = _countFds(pid);
      if (fd == null) {
        fdComplete = false;
      } else {
        fdCount += fd;
      }
    }
    return ResourceSample(
      tsMs: DateTime.now().millisecondsSinceEpoch,
      session: session,
      taskId: taskId,
      scenario: scenario,
      round: round,
      mode: mode,
      phase: phase,
      pidTree: tree,
      rssKb: rssKb,
      pssKb: pssSeen == 0 ? null : pssKb,
      pssComplete: pssComplete,
      threads: threads,
      fdCount: fdCount,
      fdComplete: fdComplete,
      cpuTicks: cpuTicks,
      loadedSessions: loadedSessions,
    );
  }

  static Map<int, _ProcEntry> _scanProcs() {
    final entries = <int, _ProcEntry>{};
    final proc = Directory('/proc');
    List<FileSystemEntity> listing;
    try {
      listing = proc.listSync(followLinks: false);
    } on FileSystemException {
      return entries;
    }
    for (final entity in listing) {
      final name = entity.path.split('/').last;
      final pid = int.tryParse(name);
      if (pid == null) continue;
      final entry = _readStat(pid);
      if (entry != null) entries[pid] = entry;
    }
    return entries;
  }

  static _ProcEntry? _readStat(int pid) {
    try {
      final text = File('/proc/$pid/stat').readAsStringSync();
      final close = text.lastIndexOf(')');
      if (close < 0 || close + 2 > text.length) return null;
      final fields = text.substring(close + 2).trim().split(RegExp(r'\s+'));
      if (fields.length < 18) return null;
      // After comm: state(3), ppid(4), ..., utime(14), stime(15), ...,
      // num_threads(20).
      return _ProcEntry(
        pid: pid,
        ppid: int.tryParse(fields[1]) ?? 0,
        utime: int.tryParse(fields[11]) ?? 0,
        stime: int.tryParse(fields[12]) ?? 0,
        threads: int.tryParse(fields[17]) ?? 1,
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static int _readRssKb(int pid) {
    var rssKb = 0;
    try {
      for (final line in File('/proc/$pid/status').readAsLinesSync()) {
        if (line.startsWith('VmRSS:')) {
          rssKb = _leadingInt(line.substring(6));
          break;
        }
      }
    } on FileSystemException {
      // Process ended between scans.
    }
    return rssKb;
  }

  static int? _readPssKb(int pid) {
    try {
      for (final line in File('/proc/$pid/smaps_rollup').readAsLinesSync()) {
        if (line.startsWith('Pss:')) return _leadingInt(line.substring(4));
      }
    } on FileSystemException {
      return null;
    }
    return null;
  }

  static int? _countFds(int pid) {
    try {
      return Directory('/proc/$pid/fd').listSync(followLinks: false).length;
    } on FileSystemException {
      return null;
    }
  }

  static int _leadingInt(String text) {
    final match = RegExp(r'\d+').firstMatch(text);
    return match == null ? 0 : int.parse(match.group(0)!);
  }
}

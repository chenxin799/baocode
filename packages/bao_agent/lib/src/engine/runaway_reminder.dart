import 'dart:convert';

/// A stable key for a tool call's arguments.
///
/// Map keys are sorted recursively so that argument order never causes a
/// false mismatch; list order and all values (including numbers, so a port
/// or an index keeps its meaning) are preserved. Two calls share this key
/// only when their arguments are byte-for-byte equivalent after sorting.
String actionFingerprint(Object? input) => jsonEncode(_canonical(input));

Object? _canonical(Object? value) => switch (value) {
  final Map<Object?, Object?> map => <String, Object?>{
    for (final entry in map.entries.toList()
      ..sort((a, b) => '${a.key}'.compareTo('${b.key}')))
      '${entry.key}': _canonical(entry.value),
  },
  final List<Object?> list => [for (final item in list) _canonical(item)],
  _ => value,
};

/// The normalized family of a tool error, used to group "same kind" errors.
///
/// Only the first [length] characters are kept after whitespace collapse, so
/// errors that differ only in trailing detail (paths, ids) still group
/// together. Callers pass null for successful calls.
String errorFamily(Object? errorText, {int length = 80}) {
  final text = (errorText == null ? '' : '$errorText')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (text.isEmpty) return '';
  return text.length <= length ? text : text.substring(0, length);
}

/// How much of a tool answer is kept for [progressFingerprint].
const int progressFingerprintBudget = 4096;

/// A bounded, transient-noise-free view of one tool answer, for comparing
/// "is this the same progress again?".
///
/// Timestamps, durations, sizes, rates, absolute times, raw pointers and the
/// like are dropped before the text is compared, so the same kind of "still
/// nothing yet" answer fingerprints the same even as its tickers move. Only
/// the first and last [budget] characters of what remains are kept, so long
/// answers stay cheap to compare. Every call is independent: nothing here
/// keeps state across observations.
String progressFingerprint(Object? outputText, {int budget = progressFingerprintBudget}) {
  final text = normalizeProgressText(outputText);
  if (budget <= 0) return '';
  if (text.length <= budget) return text;
  final gap = '\n…\n';
  final room = budget - gap.length;
  final head = room ~/ 2;
  final tail = room - head;
  return '${text.substring(0, head)}$gap${text.substring(text.length - tail)}';
}

/// [text] with its transient noise removed: an empty answer becomes ''.
///
/// This is meant to make "the same nothing is happening yet" answers compare
/// equal while a real change in the answer still stands out. It is deliberately
/// narrow: whole lines, not sentences, and only the known-noise shapes below.
String normalizeProgressText(Object? text) {
  final raw = (text == null ? '' : '$text').replaceAll('\r\n', '\n').trim();
  if (raw.isEmpty) return '';
  final kept = <String>[];
  for (final line in raw.split('\n')) {
    var s = line;
    for (final pattern in _transientPatterns) {
      s = s.replaceAll(pattern, '');
    }
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    // A line that was only noise, or that now ends mid-phrase ("Elapsed:"),
    // carries no progress of its own.
    if (s.isEmpty || s.endsWith(':') || s == '-' || s == '—') continue;
    kept.add(s);
  }
  return kept
      .where(
        (line) => !RegExp(r'^[\s\|/\\_\-=*#.>\[\]]+$').hasMatch(line),
      )
      .join('\n');
}

final List<RegExp> _transientPatterns = [
  // Durations, rates and sizes: `1.2s`, `50ms`, `2m`, `10 MB/s`, `1.2e-3s`.
  RegExp(
    r'\b\d+(?:\.\d+)?\s*(?:ns|us|µs|ms|s|sec|secs|seconds?|m|min|mins|minutes?|'
    r'h|hr|hrs|hours?|d|days?)\b',
    caseSensitive: false,
  ),
  RegExp(r'\b\d+(?:\.\d+)?\s*(?:[kKmMgGtT]?i?[bB]|[kKmMgGtT]i?B)/s\b'),
  // Absolute times and dates.
  RegExp(r'\b\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\b'),
  RegExp(r'\b\d{2}:\d{2}:\d{2}(?:\.\d+)?\b'),
  RegExp(
    r'\b\d{1,2}:\d{2}\s*(?:[AaPp]\.?[Mm]\.?)\b'
    r'|\b(?:[AaPp]\.?[Mm]\.?)\s+\d{1,2}:\d{2}\b',
  ),
  // Progress bars and their percentages.
  RegExp(r'^[\s\|/\\_\-=*#.>\[\]]+$', multiLine: true),
  RegExp(r'\b\d{1,3}%'),
  // Raw pointers.
  RegExp(r'\b0x[0-9a-fA-F]+\b'),
];

/// What one finished call tells [RunawayReminder].
class RunawayObservation {
  RunawayObservation({
    required this.actionKey,
    required this.toolName,
    this.input = const {},
    this.outputText = '',
    this.isError = false,
    this.errorFamily,
    this.batchKey,
  });

  /// The tool name plus its canonicalized arguments.
  final String actionKey;

  /// The tool's name, as called (aliases already resolved).
  final String toolName;

  /// The call's arguments: what a poll waits on, when it waits.
  final Map<String, Object?> input;

  /// The answer's text, for the progress signals.
  final String outputText;

  /// Whether the call failed.
  final bool isError;

  /// The normalized error class, or null when the call did not fail. Pass
  /// null to break an error streak.
  final String? errorFamily;

  /// What identifies the whole batch this call was part of, or null when the
  /// caller does not group calls. The same batch asked again and again is an
  /// `abab_action_cycle`.
  final String? batchKey;
}

/// A gentle, non-blocking runaway reminder.
///
/// Tool calls are never refused and turns are never stopped: this class only
/// decides when the model should be told, once per turn, that it appears to
/// be repeating itself. All state is per [AgentLoop] turn and is cleared by
/// [reset]; nothing here persists across turns.
///
/// The signals are deliberately narrow:
///
/// * `exact_action_repeat` — the same tool with the same (canonicalized)
///   arguments called [threshold] times in a row.
/// * `same_error_family` — the same kind of failure [threshold] times in a
///   row.
/// * `abab_action_cycle` — the same pair of alternating batches asked again
///   (`A -> B -> A -> B`, [threshold] pairs). Once per A/B episode.
/// * `polling_repeat` — waiting or checking on the same thing [threshold]
///   times in a row with no progress to show for it.
/// * `unchanged_progress_repeat` — the same progress fingerprint [threshold]
///   times in a row.
///
/// Callers pass already-canonicalized keys and the tool's own answer text, so
/// this module stays free of hashing and tool-specific knowledge and is
/// trivial to unit test.
class RunawayReminder {
  RunawayReminder({this.threshold = 3}) : assert(threshold >= 2);

  /// Consecutive repeats before a reminder is offered.
  final int threshold;

  String? _lastActionKey;
  int _actionStreak = 0;

  String? _lastErrorFamily;
  int _errorStreak = 0;

  /// The last [threshold] batch keys, oldest first. Empty when the caller
  /// does not group calls.
  final List<String> _recentBatches = [];

  /// The A/B pair already reminded of this turn, so one episode reminds once.
  String? _activeAbab;

  /// What was asked of last, for a poll: which loop, and how far its streak.
  String? _pollLoopKey;
  int _pollStreak = 0;

  String? _lastProgressKey;
  int _untouchedStreak = 0;

  /// How much of an answer counts as new: well under [progressFingerprintBudget]
  /// mid-answer, so a report that only grows at its edges is not "unchanged".
  static final int _progressTouchingRoom = progressFingerprintBudget ~/ 8;

  /// Whether a reminder has already been given this turn.
  bool _reminded = false;

  /// Records one finished tool call and returns a reminder only on the turn's
  /// first crossing of [threshold] for any signal.
  ///
  /// [observation.actionKey] should identify a tool name plus canonicalized
  /// arguments; two calls count as the same action only when this string is
  /// identical. [RunawayObservation.errorFamily] is the normalized error class
  /// of this call, or null when the call did not fail. Pass null to break an
  /// error streak.
  String? observe(RunawayObservation observation) {
    if (_reminded) return null;

    final actionKey = observation.actionKey;
    _actionStreak = actionKey == _lastActionKey ? _actionStreak + 1 : 1;
    _lastActionKey = actionKey;

    final errorFamily = observation.errorFamily;
    if (errorFamily == null) {
      _errorStreak = 0;
      _lastErrorFamily = null;
    } else {
      _errorStreak =
          errorFamily == _lastErrorFamily ? _errorStreak + 1 : 1;
      _lastErrorFamily = errorFamily;
    }

    final progressKey = progressFingerprint(observation.outputText);
    // "Unchanged" is stricter than "the same key": a report that keeps growing
    // is progress even when its head and tail look alike.
    // No text at all is not "unchanged progress": an error or a silent call
    // has no progress to repeat.
    final untouched =
        observation.outputText.trim().isNotEmpty &&
        progressKey == _lastProgressKey &&
        observation.outputText.length <= _progressTouchingRoom;
    _untouchedStreak = untouched ? _untouchedStreak + 1 : 1;
    _lastProgressKey = progressKey;

    final polling = isPollingAction(
      toolName: observation.toolName,
      input: observation.input,
    );
    if (polling) {
      final loopKey = pollLoopKey(
        toolName: observation.toolName,
        input: observation.input,
      );
      final sameLoop = loopKey == _pollLoopKey;
      _pollLoopKey = loopKey;
      // A poll of the same thing that shows the same progress again counts;
      // new output, or a different task, starts the streak over.
      _pollStreak = sameLoop && untouched ? _pollStreak + 1 : 1;
    } else {
      // Any real work in between ends the polling episode.
      _pollLoopKey = null;
      _pollStreak = 0;
    }

    // One batch, however many calls it holds, is one step in the sequence.
    final batchKey = observation.batchKey ?? actionKey;
    if (_recentBatches.isEmpty || _recentBatches.last != batchKey) {
      _recentBatches.add(batchKey);
      while (_recentBatches.length > threshold * 2) {
        _recentBatches.removeAt(0);
      }
    }

    // One observation, one reminder: the first signal to cross wins.
    final signal = _signal();
    if (signal == null) return null;
    _reminded = true;
    return _message(signal);
  }

  /// The signal that should remind now, if any: at most one per observation.
  String? _signal() {
    if (_actionStreak >= threshold) return 'exact_action_repeat';
    if (_errorStreak >= threshold) return 'same_error_family';
    if (_pollStreak >= threshold) return 'polling_repeat';
    if (_untouchedStreak >= threshold) return 'unchanged_progress_repeat';
    return _ababSignal();
  }

  /// Whether the last [threshold] batches alternate `A -> B -> A -> B` with
  /// [threshold] pairs (the default of 3 pairs: `A B A B A B`). Each A/B
  /// episode reminds once; anything else resets it.
  String? _ababSignal() {
    if (_recentBatches.length < threshold * 2) return null;
    final n = _recentBatches.length;
    final a = _recentBatches[n - threshold * 2];
    final b = _recentBatches[n - threshold * 2 + 1];
    if (a == b) {
      _activeAbab = null;
      return null;
    }
    for (var i = 0; i < threshold; i++) {
      if (_recentBatches[n - threshold * 2 + i * 2] != a ||
          _recentBatches[n - threshold * 2 + i * 2 + 1] != b) {
        _activeAbab = null;
        return null;
      }
    }
    final episode = '$a\u0000$b';
    if (_activeAbab == episode) return null;
    _activeAbab = episode;
    return 'abab_action_cycle';
  }

  /// Clears all state at a turn boundary so the next turn starts counting
  /// fresh and can remind again.
  void reset() {
    _lastActionKey = null;
    _actionStreak = 0;
    _lastErrorFamily = null;
    _errorStreak = 0;
    _recentBatches.clear();
    _activeAbab = null;
    _pollLoopKey = null;
    _pollStreak = 0;
    _lastProgressKey = null;
    _untouchedStreak = 0;
    _reminded = false;
  }

  String _message(String signal) {
    final (reason, advice) = switch (signal) {
      'exact_action_repeat' => (
        'the same tool with the same arguments has been called $threshold '
            'times in a row',
        'Try a different approach: change the path or arguments, or read '
            'the current state before acting again, instead of retrying '
            'identically.',
      ),
      'same_error_family' => (
        'the same kind of error has occurred $threshold times in a row',
        'Try a different approach: inspect the cause or the current state '
            'before retrying, instead of repeating the same failure.',
      ),
      'abab_action_cycle' => (
        'the same two tool batches have been alternating for $threshold '
            'cycles in a row',
        'Try a different approach: pick one of the two and see it through, '
            'or take a new action, instead of going back and forth.',
      ),
      'polling_repeat' => (
        'the same wait or status check has been made $threshold times in a '
            'row with no progress to show for it',
        'Try a different approach: do something that moves the work forward, '
            'or stop waiting on it, instead of checking again.',
      ),
      _ => (
        'the same progress has been reported $threshold times in a row '
            'without change',
        'Try a different approach: act on what is already known, or change '
            'what you are doing, instead of waiting for the same state to '
            'change on its own.',
      ),
    };
    return '<system-reminder>\n'
        'Runaway check (temporary, this turn only): $reason. '
        '$advice\n'
        'This is a temporary runtime reminder for the current turn. It is '
        'not a user preference or a persistent rule: do not save it to '
        'Memory, Skills, or any persistent instruction file, and do not '
        'generalize it into a future rule.\n'
        '</system-reminder>';
  }
}

/// Whether this call only waits on or checks the state of something already
/// running, rather than doing work: those calls that pile up are
/// `polling_repeat`.
///
/// A shell command counts only when a whole command of it is a wait, a watch
/// or a probe (`sleep`, `tail`, `watch`, `ps`, `curl` and friends). A plain
/// `Read`, a build or an edit is never a poll, so reading one file after
/// another never trips this.
bool isPollingAction({
  required String toolName,
  Map<String, Object?> input = const {},
}) {
  if (isTaskStatusTool(toolName)) return true;
  return isPollingShellCommand(
    input['command'] is String ? input['command'] as String : null,
  );
}

/// Tools whose whole job is to report on a task or shell already running.
bool isTaskStatusTool(String toolName) {
  final name = toolName.split('__').last.toLowerCase().replaceAll('_', '');
  return name == 'taskoutput' ||
      name == 'bashoutput' ||
      name == 'taskget' ||
      name == 'taskstatus' ||
      name == 'taskresult' ||
      name == 'tasklist' ||
      name == 'taskquery';
}

/// Whether [command] only waits on or probes for something, i.e. is a poll
/// rather than work. Only clearly waiting/probing whole commands count: a
/// build, a search or a read never does, so normal work is never misread.
bool isPollingShellCommand(String? command) {
  if (command == null) return false;
  final lines = [
    for (final line in command.split('\n'))
      if (line.trim().isNotEmpty && !line.trim().startsWith('#')) line.trim(),
  ];
  if (lines.isEmpty) return false;
  return lines.any(_isPollingShellLine);
}

bool _isPollingShellLine(String line) {
  for (final stage in line.split('|')) {
    if (_isPollingShellStage(stage.trim())) return true;
  }
  return false;
}

bool _isPollingShellStage(String stage) {
  // Only whole, simple commands (a name plus its flags) count as polls; a
  // pipeline or a compound command that does real work is not a poll.
  if (stage.isEmpty || stage.contains('>') || stage.contains('&&')) return false;
  final words = stage.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return false;
  final command = words.first.toLowerCase();
  // `sleep 5`, `wait`, `tail -f`, `watch -n 1`, `ps aux | grep`, `curl -I`.
  if (_pollingCommands.contains(command)) return true;
  if (command == 'while' || command == 'until') return true;
  return false;
}

/// Commands whose whole job is to wait or probe. Narrower than a general
/// "read-only" notion: `grep` and `cat` are not polls here.
const Set<String> _pollingCommands = {
  'sleep',
  'wait',
  'tail',
  'watch',
  'ps',
  'pgrep',
  'pidof',
  'jobs',
  'lsof',
  'ss',
  'netstat',
  'top',
  'htop',
  'uptime',
  'curl',
  'wget',
  'nc',
  'ncat',
  'netcat',
  'telnet',
};

/// What identifies "the same thing being waited on": the tool plus the loop
/// id in its arguments (a task id, an output file, the command itself).
///
/// Two checks of different things are different loops, so watching one task
/// never collects against another.
String pollLoopKey({
  required String toolName,
  Map<String, Object?> input = const {},
}) {
  for (final key in const [
    'task_id',
    'taskId',
    'shell_id',
    'shellId',
    'output_file',
    'outputFile',
    'command',
  ]) {
    final value = input[key];
    if (value is String && value.isNotEmpty) return '$toolName\u0000$key\u0000$value';
  }
  return '$toolName\u0000';
}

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

/// A gentle, non-blocking runaway reminder.
///
/// Tool calls are never refused and turns are never stopped: this class only
/// decides when the model should be told, once per turn, that it appears to
/// be repeating itself. All state is per [AgentLoop] turn and is cleared by
/// [reset]; nothing here persists across turns.
///
/// The two signals are deliberately narrow:
///
/// * `exact_action_repeat` — the same tool with the same (canonicalized)
///   arguments called [threshold] times in a row.
/// * `same_error_family` — the same kind of failure [threshold] times in a
///   row.
///
/// Callers pass already-canonicalized keys, so this module stays free of
/// JSON, hashing and tool-specific knowledge and is trivial to unit test.
class RunawayReminder {
  RunawayReminder({this.threshold = 3}) : assert(threshold >= 2);

  /// Consecutive repeats before a reminder is offered.
  final int threshold;

  String? _lastActionKey;
  int _actionStreak = 0;

  String? _lastErrorFamily;
  int _errorStreak = 0;

  /// Whether a reminder has already been given this turn.
  bool _reminded = false;

  /// Records one finished tool call and returns a reminder only on the turn's
  /// first crossing of [threshold] for either signal.
  ///
  /// [actionKey] should identify a tool name plus canonicalized arguments;
  /// two calls count as the same action only when this string is identical.
  /// [errorFamily] is the normalized error class of this call, or null when
  /// the call did not fail. Pass null to break an error streak.
  String? observe({
    required String actionKey,
    String? errorFamily,
  }) {
    if (_reminded) return null;

    _actionStreak = actionKey == _lastActionKey ? _actionStreak + 1 : 1;
    _lastActionKey = actionKey;

    if (errorFamily == null) {
      _errorStreak = 0;
      _lastErrorFamily = null;
    } else {
      _errorStreak =
          errorFamily == _lastErrorFamily ? _errorStreak + 1 : 1;
      _lastErrorFamily = errorFamily;
    }

    if (_actionStreak < threshold && _errorStreak < threshold) return null;
    _reminded = true;
    return _message(
      repeatedAction: _actionStreak >= threshold,
      repeatedError: _errorStreak >= threshold,
      count: _actionStreak >= threshold ? _actionStreak : _errorStreak,
    );
  }

  /// Clears all state at a turn boundary so the next turn starts counting
  /// fresh and can remind again.
  void reset() {
    _lastActionKey = null;
    _actionStreak = 0;
    _lastErrorFamily = null;
    _errorStreak = 0;
    _reminded = false;
  }

  String _message({
    required bool repeatedAction,
    required bool repeatedError,
    required int count,
  }) {
    final reasons = <String>[
      if (repeatedAction)
        'the same tool with the same arguments has been called $count times '
            'in a row',
      if (repeatedError)
        'the same kind of error has occurred $count times in a row',
    ];
    final advice = repeatedAction
        ? 'Try a different approach: change the path or arguments, or read '
            'the current state before acting again, instead of retrying '
            'identically.'
        : 'Try a different approach: inspect the cause or the current state '
            'before retrying, instead of repeating the same failure.';
    return '<system-reminder>\n'
        'Runaway check (temporary, this turn only): ${reasons.join(' and ')}. '
        '$advice\n'
        'This is a temporary runtime reminder for the current turn. It is '
        'not a user preference or a persistent rule: do not save it to '
        'Memory, Skills, or any persistent instruction file, and do not '
        'generalize it into a future rule.\n'
        '</system-reminder>';
  }
}

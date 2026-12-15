import 'dart:async';
import 'dart:convert';

import 'package:path/path.dart' as p;

import '../util/cancel.dart';

/// One waiter's share of a single-flight tool call.
class SingleFlightResult<T> {
  const SingleFlightResult(
    this.value, {
    required this.originToolUseId,
    required this.shared,
    required this.participants,
  });

  final T value;

  /// The tool_use_id of the call that started the shared execution.
  final String originToolUseId;

  /// Whether this waiter joined an execution another call started.
  final bool shared;

  /// The calls that shared this execution, in join order.
  final List<String> participants;
}

/// A canonical key for in-flight sharing: the session, the tool's canonical
/// name, the working directory results are resolved from, and the arguments
/// with map keys sorted. Calls whose keys differ never share.
String singleFlightKey({
  required String sessionId,
  required String toolName,
  required Map<String, Object?> input,
  required String cwd,
}) {
  return jsonEncode([sessionId, toolName, p.normalize(cwd), _canonical(input)]);
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final entries = [
      for (final MapEntry(:key, :value) in value.entries)
        MapEntry('$key', _canonical(value)),
    ]..sort((a, b) => a.key.compareTo(b.key));
    return {for (final entry in entries) entry.key: entry.value};
  }
  if (value is List) return [for (final item in value) _canonical(item)];
  if (value is double && value.isFinite && value == value.truncateToDouble()) {
    return value.toInt();
  }
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  return '$value';
}

/// Runs identical in-flight calls of read-only tools once, in one session.
///
/// A call reserves a waiter synchronously ([join]) so every call of a batch
/// is registered before any of them awaits; the first call allowed to run
/// starts the work ([SingleFlightWaiter.run]), the rest wait for the same
/// result. The flight is forgotten as soon as the work finishes or fails:
/// nothing is cached after it ends.
///
/// Cancelling one waiter leaves the others and the work running; when the
/// last waiter leaves the work's own cancel token is cancelled, as it is
/// when the turn is cancelled.
class SingleFlightGroup<T> {
  final Map<String, _Flight<T>> _flights = {};

  /// Flights in flight right now (for tests and diagnostics).
  int get inFlight => _flights.length;

  /// Reserves or joins the flight for [key]. Synchronous on purpose.
  SingleFlightWaiter<T> join({
    required String key,
    required String waiterId,
    required CancelToken turnCancel,
    required CancelToken waiterCancel,
  }) {
    var flight = _flights[key];
    if (flight == null || flight.closed) {
      final cancel = CancelToken(turnCancel);
      if (turnCancel.isCancelled) cancel.cancel(turnCancel.reason);
      flight = _Flight<T>(this, key: key, cancel: cancel);
      _flights[key] = flight;
    }
    final waiter = SingleFlightWaiter<T>._(
      flight,
      waiterId: waiterId,
      waiterCancel: waiterCancel,
    );
    flight.waiters.add(waiter);
    return waiter;
  }

  void _discard(_Flight<T> flight) {
    if (identical(_flights[flight.key], flight)) _flights.remove(flight.key);
  }
}

/// One call's place in a flight; [run] starts the work if no one has, and
/// waits for the shared outcome raced against this waiter's cancellation.
class SingleFlightWaiter<T> {
  SingleFlightWaiter._(
    this._flight, {
    required this.waiterId,
    required this.waiterCancel,
  });

  final _Flight<T> _flight;
  final String waiterId;
  final CancelToken waiterCancel;

  Completer<SingleFlightResult<T>>? _completer;
  bool _settled = false;
  bool _handedToRun = false;

  /// The key this waiter joined.
  String get key => _flight.key;

  /// The tool_use_id of the call that started the flight, once it has.
  String? get originToolUseId => _flight.originWaiter?.waiterId;

  /// Runs [work] once for the whole flight and waits for its outcome. Must
  /// be called at most once per waiter. If this waiter was cancelled, it
  /// gets [Cancelled] without starting the work unless another waiter has.
  ///
  /// A waiter may join before an await (validation, permission) lets it
  /// reach [run]. If the flight already finished or failed by then, the
  /// same outcome is delivered to this waiter instead of hanging or running
  /// the work a second time.
  Future<SingleFlightResult<T>> run(
    Future<T> Function(CancelToken cancel) work,
  ) {
    if (_handedToRun) throw StateError('The waiter already ran');
    _handedToRun = true;
    final completer = _completer = Completer<SingleFlightResult<T>>();
    waiterCancel.whenCancelled.then((_) => _leave(waiterCancel.reason));
    if (waiterCancel.isCancelled) {
      _leave(waiterCancel.reason);
      return completer.future;
    }
    final flight = _flight;
    if (flight.completed) {
      _settled = true;
      flight.waiters.remove(this);
      if (flight.failure case (final error, final stack)) {
        completer.completeError(error, stack);
      } else {
        completer.complete(
          SingleFlightResult<T>(
            flight.value as T,
            originToolUseId: flight.originWaiter!.waiterId,
            shared: !identical(flight.originWaiter, this),
            participants: flight.participants,
          ),
        );
      }
      return completer.future;
    }
    flight.start(work, this);
    return completer.future;
  }

  void _settle() {
    _settled = true;
    _flight.waiters.remove(this);
  }

  void _completeValue(T value, List<String> participants) {
    if (_settled) return;
    _settle();
    final completer = _completer;
    if (completer == null || completer.isCompleted) return;
    completer.complete(
      SingleFlightResult<T>(
        value,
        originToolUseId: _flight.originWaiter!.waiterId,
        shared: !identical(_flight.originWaiter, this),
        participants: participants,
      ),
    );
  }

  void _completeError(Object error, StackTrace stack) {
    if (_settled) return;
    _settle();
    final completer = _completer;
    if (completer == null || completer.isCompleted) return;
    completer.completeError(error, stack);
  }

  /// Gives up this waiter before [run]: it will not receive the shared
  /// result and does not keep the flight alive. When it was the last one
  /// holding a started flight, the underlying work is cancelled too.
  void abandon() {
    if (_handedToRun || _settled) return;
    _settled = true;
    _flight.waiters.remove(this);
    if (_flight.waiters.isEmpty && !_flight.completed) {
      _flight.cancel.cancel('all waiters abandoned');
      _flight.close();
    }
  }

  void _leave(String reason) {
    if (_settled) return;
    _settle();
    if (_flight.waiters.isEmpty && !_flight.completed) {
      _flight.cancel.cancel(reason);
      _flight.close();
    }
    final completer = _completer;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(Cancelled(reason));
    }
  }
}

class _Flight<T> {
  _Flight(this.group, {required this.key, required this.cancel});

  final SingleFlightGroup<T> group;
  final String key;
  final CancelToken cancel;
  final Set<SingleFlightWaiter<T>> waiters = {};

  SingleFlightWaiter<T>? originWaiter;
  bool started = false;
  bool completed = false;

  /// The finished value or failure, kept only for waiters that joined
  /// before the flight ended and have not called [SingleFlightWaiter.run].
  T? value;
  (Object, StackTrace)? failure;
  List<String> participants = const [];

  /// Closed to new joiners (finished, failed, or given up).
  bool closed = false;

  /// Starts [work] if this is the first waiter to run.
  void start(
    Future<T> Function(CancelToken cancel) work,
    SingleFlightWaiter<T> waiter,
  ) {
    if (started) return;
    started = true;
    originWaiter = waiter;
    Future<T> task;
    try {
      task = work(cancel);
    } on Object catch (error, stack) {
      // Deliver after every waiter of the same synchronous batch has
      // called run and attached its completer.
      scheduleMicrotask(() => _fail(error, stack));
      return;
    }
    task.then(_succeed, onError: _fail);
  }

  void _succeed(T value) {
    if (completed) return;
    completed = true;
    closed = true;
    group._discard(this);
    final recipients = [
      for (final waiter in waiters)
        if (waiter._handedToRun && !waiter._settled) waiter,
    ];
    final participants = List<String>.unmodifiable([
      for (final waiter in recipients) waiter.waiterId,
    ]);
    this.value = value;
    this.participants = participants;
    for (final waiter in recipients) {
      waiter._completeValue(value, participants);
    }
  }

  void _fail(Object error, StackTrace stack) {
    if (completed) return;
    completed = true;
    closed = true;
    group._discard(this);
    failure = (error, stack);
    final recipients = [
      for (final waiter in waiters)
        if (waiter._handedToRun && !waiter._settled) waiter,
    ];
    participants = List<String>.unmodifiable([
      for (final waiter in recipients) waiter.waiterId,
    ]);
    for (final waiter in recipients) {
      waiter._completeError(error, stack);
    }
  }

  void close() {
    closed = true;
    group._discard(this);
  }
}

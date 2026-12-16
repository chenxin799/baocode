import 'bot_delivery.dart';

/// One group's messages as far as each member has them: for each message's
/// number ([seq]), its [DeliveryState] for each member it is not the
/// sender of, by the member's id.
///
/// A delivery is opened when its message is written ([open]), moved only
/// through [move] where [DeliveryState.canMoveTo] allows, and dropped
/// when its message is past what is kept ([drop]). Every state kept by
/// [open] or [move] is given to [onWrite] as a line, so its file says the
/// same, in order; what is read from a file is kept by [set] without one.
class Deliveries {
  Deliveries(this.onWrite);

  /// What is written to keep a change: {"seq", "member", "state", "at"}
  /// ([at] in ms; none for a message from before deliveries were kept).
  final void Function(Map<String, Object?> line) onWrite;

  final Map<int, Map<String, DeliveryState>> _marks = {};

  Map<int, Map<String, DeliveryState>> get view => {
    for (final MapEntry(key: seq, value: marks) in _marks.entries)
      seq: Map.unmodifiable(marks),
  };

  /// How many messages have any delivery.
  int get length => _marks.length;

  /// The numbers of the messages that have any delivery.
  Iterable<int> get seqs => _marks.keys;

  /// [seq]'s state for [member]: none if it has none for it.
  DeliveryState? state(int seq, String member) => _marks[seq]?[member];

  /// [seq]'s states, by member: none if it has none.
  Map<String, DeliveryState>? of(int seq) => _marks[seq];

  /// The numbers, ascending, of the messages [member] has a delivery of
  /// that is still [unshown] it (pending or queued): its queue.
  List<int> unshownSeqs(String member) => [
    for (final MapEntry(key: seq, value: marks) in _marks.entries)
      if (marks[member] case final state? when unshown(state.state)) seq,
  ]..sort();

  void _write(int seq, String member, DeliveryState state) => onWrite({
    'seq': seq,
    'member': member,
    'state': state.state.name,
    'at': ?state.at?.millisecondsSinceEpoch,
  });

  /// [member] as a recipient of [seq] written at [at] (its message's
  /// time): [Delivery.pending] at [at], unless it has one (kept); opened.
  void open(int seq, String member, DateTime at) {
    final marks = _marks[seq] ??= {};
    if (marks.containsKey(member)) return;
    final state = DeliveryState(Delivery.pending, at);
    marks[member] = state;
    _write(seq, member, state);
  }

  /// [member] moved on [seq] to [next] at [at]: where [state] allows, and
  /// not where it is; true if it moved, kept. None it may not move to (or
  /// is already at) is not taken, and no line.
  bool move(int seq, String member, Delivery next, DateTime at) {
    final here = _marks[seq]?[member];
    if (here == null) return false;
    if (here.state == next || !here.canMoveTo(next)) return false;
    final state = DeliveryState(next, at);
    _marks[seq]![member] = state;
    _write(seq, member, state);
    return true;
  }

  /// [seq] and [member] as its file has them ([state]), kept without a
  /// line: what reads it says where it stands.
  void set(int seq, String member, DeliveryState state) {
    (_marks[seq] ??= {})[member] = state;
  }

  /// [seq]'s deliveries dropped: none of its members has any kept of it.
  void drop(int seq) => _marks.remove(seq);
}

/// How far one member of a group chat has one of its messages: whether it
/// was only written, was shown to the member, the member answered it, or
/// the member never got it.
///
/// A delivery is one member's of one message, bound to the group (whose
/// files hold it) and to the message's number ([seq]) and to the member
/// (by its id): no number of another group is any of theirs, and a
/// message is never any member's but its own recipient's.
enum Delivery {
  /// Written in the group, not yet shown to the member: no turn of the
  /// member's has had the message in its context.
  pending,

  /// Shown to the member in a turn of its own: its context had the message.
  delivered,

  /// Waiting for the member in its queue: it was busy (elsewhere, or in
  /// a turn of this group's) or off, so it was not shown it yet, and it
  /// is shown it when it is next free and the group's conversation is
  /// its turn again (or the member is told in a turn that comes) — up to
  /// the turn's [passes] and the message's expiry.
  queued,

  /// The member answered in a turn told of it, or had that conversation in
  /// hand past it (a later turn of it there was told).
  read,

  /// The conversation was taken from the member before it answered what
  /// it was shown, so it was not to be told there, or its turn failed.
  missed,

  /// Not reached the member before the group's expiry, or the member was
  /// gone from the group before it was: it will not be. Kept till its
  /// message is past what is kept, so it is seen to be so, not silence.
  expired,
}

/// Where a member has a message ([seq], in its group's chat): as far as it
/// got ([state]), and when it last moved ([at]; none for a message from
/// before deliveries were kept, and while it is still only
/// [Delivery.pending] as written).
class DeliveryState {
  const DeliveryState(this.state, [this.at]);

  final Delivery state;

  /// When the state last moved, if it did after the message was written.
  final DateTime? at;

  /// Whether [next] is a move [state] may make, and so the only ways a
  /// delivery goes:
  /// - [Delivery.pending] to [Delivery.delivered] (shown), [Delivery.missed]
  ///   (the turn it was written for went to another before it was shown
  ///   it, and it was not given to the member again) or [Delivery.expired]
  ///   (never shown it in time);
  /// - [Delivery.pending] to [Delivery.queued] (the member was busy or
  ///   off when it was to be told: it waits in its queue);
  /// - [Delivery.delivered] to [Delivery.read] (answered), [Delivery.missed]
  ///   (the conversation taken before it answered) or [Delivery.expired]
  ///   (in time no answer, or gone);
  /// - [Delivery.queued] to [Delivery.delivered] (shown in a later turn),
  ///   [Delivery.missed] (the passes ran out, or the member was at work
  ///   elsewhere when the turn went to another, or its turn failed) or
  ///   [Delivery.expired] (past its time, or gone);
  /// - [Delivery.missed] to [Delivery.read] (said so after all) or
  ///   [Delivery.delivered] (a later turn shown it: it was given it after
  ///   all);
  /// - [Delivery.read] and [Delivery.expired] nowhere else: read is the
  ///   end, and what expired is not brought back.
  ///
  /// To the state it is in is no move (idempotent): the state is kept, and
  /// its time with it. Any other is not taken: the state stays as it was.
  bool canMoveTo(Delivery next) => switch ((state, next)) {
    (_, final to) when to == state => true,
    (Delivery.pending, Delivery.queued) => true,
    (Delivery.pending, Delivery.delivered) => true,
    (Delivery.pending, Delivery.missed) => true,
    (Delivery.pending, Delivery.expired) => true,
    (Delivery.delivered, Delivery.read) => true,
    (Delivery.delivered, Delivery.missed) => true,
    (Delivery.delivered, Delivery.expired) => true,
    (Delivery.queued, Delivery.delivered) => true,
    (Delivery.queued, Delivery.missed) => true,
    (Delivery.queued, Delivery.expired) => true,
    (Delivery.missed, Delivery.delivered) => true,
    (Delivery.missed, Delivery.read) => true,
    _ => false,
  };

  @override
  bool operator ==(Object other) =>
      other is DeliveryState && other.state == state && other.at == at;

  @override
  int get hashCode => Object.hash(state, at);

  @override
  String toString() => at == null ? state.name : '${state.name}@$at';
}

/// Whether a delivery [state] is one still waiting on a turn of the
/// member's: [Delivery.pending], [Delivery.queued] or [Delivery.delivered],
/// not concluded. A message is dropped from the deliveries only once none
/// of its recipients' deliveries is such, its [Delivery.expired] standing
/// till it is past what is kept.
bool waiting(Delivery state) =>
    state == Delivery.pending ||
    state == Delivery.queued ||
    state == Delivery.delivered;

/// Whether a delivery [state] still has to be shown to the member: one
/// not shown it yet ([Delivery.pending] or [Delivery.queued]).
bool unshown(Delivery state) =>
    state == Delivery.pending || state == Delivery.queued;

/// [Delivery] by [name], as a deliveries file has it: none for a name it
/// does not have (and for one that is not a string at all).
Delivery? deliveryOf(Object? name) => switch (name) {
  'pending' => Delivery.pending,
  'delivered' => Delivery.delivered,
  'queued' => Delivery.queued,
  'read' => Delivery.read,
  'missed' => Delivery.missed,
  'expired' => Delivery.expired,
  _ => null,
};

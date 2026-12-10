import 'dart:async';

import 'package:flutter/foundation.dart';

import 'preference_store.dart';

/// Where a handed-off result stands, between being queued and being
/// delivered (AC4): pending when queued, held while the conversation it
/// goes to is busy, delivered once its send succeeded, dead when it could
/// not be delivered within the attempts allowed.
enum DeliveryStatus { pending, held, delivered, dead }

/// What one delivery attempt came to, as its sender found it: delivered,
/// held (the receiver is busy: try again soon, no attempt spent), or
/// failed (tried and could not: an attempt is spent).
enum DeliveryOutcome { delivered, held, failed }

/// One assignment (session_new/session_send) and what it produced, as
/// kept: who asked ([requester], a conversation's id or a bot's folder),
/// and the conversation it went to ([targetSessionId]).
class DeliveryAssignment {
  const DeliveryAssignment({
    required this.requestId,
    required this.requester,
    required this.targetSessionId,
    required this.createdAt,
  });

  final String requestId;
  final String requester;
  final String targetSessionId;
  final DateTime createdAt;

  Map<String, Object?> toJson() => {
    'requestId': requestId,
    'requester': requester,
    'target': targetSessionId,
    'createdAt': createdAt.millisecondsSinceEpoch,
  };

  static DeliveryAssignment? fromJson(Object? json) => switch (json) {
    {
      'requestId': final String requestId,
      'requester': final String requester,
      'target': final String target,
      'createdAt': final int createdAt,
    } =>
      DeliveryAssignment(
        requestId: requestId,
        requester: requester,
        targetSessionId: target,
        createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      ),
    _ => null,
  };
}

/// One delivery queued in the ledger: a report back to the conversation
/// that handed work out ([kind] `report`), an agent event for a bot
/// (`botEvent`), a notice for a phone (`notice`), or a note of the app's
/// to a bot (`note`). Kept until delivered (see [DeliveryLedger]).
class DeliveryRecord {
  DeliveryRecord({
    required this.deliveryKey,
    required this.kind,
    required this.createdAt,
    this.status = DeliveryStatus.pending,
    this.attempts = 0,
    DateTime? nextRetryAt,
    this.lastError,
    this.targetSessionId,
    this.botId,
    this.fromSessionId,
    this.state,
    this.text,
    this.note,
    this.chat,
    this.title,
    this.project,
    this.projectPath,
    this.detail,
    this.noticeId,
    this.revision = 0,
  }) : nextRetryAt = nextRetryAt ?? createdAt;

  /// Dedupes this delivery: the same key queued again is this record.
  final String deliveryKey;
  final String kind;

  /// Who it goes to, for the delivered watermark ([DeliveryLedger]):
  /// the conversation for a report, the bot for its own.
  String get scope =>
      kind == 'report' ? (targetSessionId ?? '') : (botId ?? '');

  DeliveryStatus status;

  /// Failed attempts so far; held ones are not spent.
  int attempts;
  final DateTime createdAt;
  DateTime nextRetryAt;
  String? lastError;

  /// The conversation it goes to (a report's), as its id.
  final String? targetSessionId;

  /// The bot it is for (a bot event's, a notice's, a note's).
  final String? botId;

  /// The conversation it reports on (a report's).
  final String? fromSessionId;

  /// What it reports: a report's state, a bot event's kind.
  final String? state;

  /// A report's card text and its note for the agent; a note's text.
  final String? text;
  final String? note;

  /// A bot event's or notice's agent, as shown.
  final String? chat;
  final String? title;
  final String? project;
  final String? projectPath;
  final String? detail;

  /// A notice's id, rising with [revision]: set by
  /// [DeliveryLedger.enqueue] when the record is queued.
  int? noticeId;

  /// Monotonic, rising across runs: the order queued.
  int revision;

  bool get isPending =>
      status == DeliveryStatus.pending || status == DeliveryStatus.held;

  Map<String, Object?> toJson() => {
    'key': deliveryKey,
    'kind': kind,
    'status': status.name,
    'attempts': attempts,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'nextRetryAt': nextRetryAt.millisecondsSinceEpoch,
    'revision': revision,
    'lastError': ?lastError,
    'target': ?targetSessionId,
    'botId': ?botId,
    'from': ?fromSessionId,
    'state': ?state,
    'text': ?text,
    'note': ?note,
    'chat': ?chat,
    'title': ?title,
    'project': ?project,
    'projectPath': ?projectPath,
    'detail': ?detail,
    'noticeId': ?noticeId,
  };

  static DeliveryRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final key = json['key'];
    final kind = json['kind'];
    final createdAt = json['createdAt'];
    if (key is! String || kind is! String || createdAt is! int) return null;
    String? textOf(String name) =>
        json[name] is String ? json[name] as String : null;
    final nextRetry = json['nextRetryAt'];
    return DeliveryRecord(
      deliveryKey: key,
      kind: kind,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      status: DeliveryStatus.values.firstWhere(
        (s) => s.name == json['status'],
        orElse: () => DeliveryStatus.pending,
      ),
      attempts: json['attempts'] is int ? json['attempts'] as int : 0,
      nextRetryAt: nextRetry is int
          ? DateTime.fromMillisecondsSinceEpoch(nextRetry)
          : null,
      lastError: textOf('lastError'),
      targetSessionId: textOf('target'),
      botId: textOf('botId'),
      fromSessionId: textOf('from'),
      state: textOf('state'),
      text: textOf('text'),
      note: textOf('note'),
      chat: textOf('chat'),
      title: textOf('title'),
      project: textOf('project'),
      projectPath: textOf('projectPath'),
      detail: textOf('detail'),
      noticeId: json['noticeId'] is int ? json['noticeId'] as int : null,
      revision: json['revision'] is int ? json['revision'] as int : 0,
    );
  }
}

/// The persistent delivery ledger (AC4): every assignment and delivery
/// queued on it, kept in one JSON document through a [PreferenceStore]
/// (state/delivery_ledger.json in the app: written atomically aside and
/// renamed over, the last good file backed up — see FilePreferenceStore),
/// so what was queued survives the process and is delivered once, on
/// restart. Queued first, written, and only a send that succeeded marks
/// its record delivered and advances the [lastReportedKey] watermark;
/// a busy receiver holds it, a failing one retries with backoff up to
/// [maxAttempts], then it is dead and [onUndeliverable] is told (logged
/// by the caller), never dropped silently.
///
/// Records are keyed by their deliveryKey: the same report, event or
/// notice queued again — in this run or after a restart, by whichever of
/// the three paths reports back — is the one record, delivered once.
class DeliveryLedger {
  DeliveryLedger(
    this._store, {
    DateTime Function()? clock,
    this.maxAttempts = 5,
    this.baseBackoff = const Duration(seconds: 5),
    this.maxBackoff = const Duration(minutes: 5),
    this.heldRetry = const Duration(seconds: 30),
    this.onUndeliverable,
  }) : _clock = clock ?? DateTime.now;

  final PreferenceStore? _store;
  final DateTime Function() _clock;

  /// Failed attempts allowed before a delivery is dead.
  final int maxAttempts;

  /// Backoff after the first failure, doubling per attempt to [maxBackoff].
  final Duration baseBackoff;
  final Duration maxBackoff;

  /// How soon a held delivery (its receiver busy) is tried again.
  final Duration heldRetry;

  /// A delivery that could not be delivered within [maxAttempts].
  final void Function(DeliveryRecord record)? onUndeliverable;

  /// Where the app keeps it, in its state folder.
  static const fileName = 'delivery_ledger.json';

  final Map<String, DeliveryRecord> _records = {};
  final Map<String, String> _lastReported = {};
  final Map<String, DeliveryAssignment> _assignments = {};
  int _revision = 0;
  Future<void>? _loading;
  Future<void>? _saving;
  bool _loaded = false;

  bool get loaded => _loaded;

  /// The last deliveryKey reported successfully, for [scope].
  String? lastReportedKey(String scope) => _lastReported[scope];

  /// Whether [deliveryKey] was already delivered (its watermark passed).
  bool isReported(String deliveryKey) =>
      _records[deliveryKey]?.status == DeliveryStatus.delivered;

  DeliveryRecord? operator [](String deliveryKey) => _records[deliveryKey];

  DeliveryAssignment? assignment(String requestId) => _assignments[requestId];

  List<DeliveryAssignment> get assignments =>
      _assignments.values.toList()..sort(_byCreated);

  /// All records kept, oldest queued first.
  List<DeliveryRecord> get records =>
      _records.values.toList()
        ..sort((a, b) => a.revision.compareTo(b.revision));

  /// Records not delivered yet, of [kind] (and [botId]'s), oldest first.
  List<DeliveryRecord> pending({String? kind, String? botId}) => [
    for (final record in records)
      if (record.isPending &&
          (kind == null || record.kind == kind) &&
          (botId == null || record.botId == botId))
        record,
  ];

  /// Pending records whose retry time has come. With [includeHeld] a
  /// held record is due at once whatever its retry time: an event (its
  /// receiver settled) asks for it now, rather than the timed fallback
  /// at [heldRetry]. A failed (pending) record keeps its backoff either
  /// way.
  List<DeliveryRecord> due({
    String? kind,
    String? botId,
    bool includeHeld = false,
  }) => [
    for (final record in pending(kind: kind, botId: botId))
      if (!record.nextRetryAt.isAfter(_clock()) ||
          (includeHeld && record.status == DeliveryStatus.held))
        record,
  ];

  bool get hasPending => _records.values.any((r) => r.isPending);

  /// When the next pending delivery is due again; null for none.
  DateTime? nextDueAt() {
    DateTime? next;
    for (final record in _records.values) {
      if (!record.isPending) continue;
      if (next == null || record.nextRetryAt.isBefore(next)) {
        next = record.nextRetryAt;
      }
    }
    return next;
  }

  /// Reads what was kept; undelivered records are pending again however
  /// the last run left them (killed mid-send included: re-sent, the
  /// receiver's card keeping the same text — see the deliveryKey in a
  /// report's note).
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    final kept = await _store?.read() ?? const {};
    if (kept['records'] case final List<Object?> list) {
      for (final json in list) {
        final record = DeliveryRecord.fromJson(json);
        if (record == null || _records.containsKey(record.deliveryKey)) {
          continue;
        }
        if (record.revision > _revision) _revision = record.revision;
        // A restart is a fresh chance to deliver: anything still pending
        // is due now, however far its last retry was scheduled.
        if (record.isPending) record.nextRetryAt = _clock();
        _records[record.deliveryKey] = record;
      }
    }
    if (kept['lastReported'] case final Map<Object?, Object?> reported) {
      for (final MapEntry(:key, :value) in reported.entries) {
        if (key is String && value is String) _lastReported[key] = value;
      }
    }
    if (kept['assignments'] case final List<Object?> list) {
      for (final json in list) {
        final assignment = DeliveryAssignment.fromJson(json);
        if (assignment != null) {
          _assignments[assignment.requestId] = assignment;
        }
      }
    }
    _loaded = true;
  }

  /// [record] queued, written before it is sent: an existing record with
  /// the same deliveryKey (pending, delivered or dead) stands, so the
  /// same report is never queued twice.
  DeliveryRecord enqueue(DeliveryRecord record) {
    final had = _records[record.deliveryKey];
    if (had != null) return had;
    record.revision = ++_revision;
    if (record.kind == 'notice') record.noticeId ??= record.revision;
    _records[record.deliveryKey] = record;
    _save();
    return record;
  }

  /// [assignment] kept: the same requestId again is the same assignment
  /// (a retried session_new/session_send starts nothing new).
  DeliveryAssignment putAssignment(DeliveryAssignment assignment) {
    final had = _assignments[assignment.requestId];
    if (had != null) return had;
    _assignments[assignment.requestId] = assignment;
    _save();
    return assignment;
  }

  /// The write last queued, done: deliveries wait for it, so what is
  /// queued is on disk before it is sent.
  Future<void> ensureSaved() => _saving ?? Future.value();

  /// [outcome] of an attempt on [deliveryKey]: delivered advances its
  /// scope's watermark only now; held reschedules without spending an
  /// attempt; failed spends one, reschedules with backoff, and at
  /// [maxAttempts] is dead — [onUndeliverable] told, the record kept.
  DeliveryRecord? applyOutcome(
    String deliveryKey,
    DeliveryOutcome outcome, {
    String? error,
  }) {
    final record = _records[deliveryKey];
    if (record == null || !record.isPending) return record;
    final now = _clock();
    switch (outcome) {
      case DeliveryOutcome.delivered:
        record.status = DeliveryStatus.delivered;
        if (record.scope.isNotEmpty) {
          _lastReported[record.scope] = record.deliveryKey;
        }
      case DeliveryOutcome.held:
        record.status = DeliveryStatus.held;
        record.nextRetryAt = now.add(heldRetry);
      case DeliveryOutcome.failed:
        record.attempts += 1;
        record.lastError = error;
        if (record.attempts >= maxAttempts) {
          record.status = DeliveryStatus.dead;
          _save();
          onUndeliverable?.call(record);
          return record;
        }
        record.status = DeliveryStatus.pending;
        record.nextRetryAt = now.add(_backoff(record.attempts));
    }
    _save();
    return record;
  }

  Duration _backoff(int attempts) {
    final grown = baseBackoff * (1 << (attempts - 1));
    return grown > maxBackoff ? maxBackoff : grown;
  }

  /// [deliveryKey] cancelled before delivery (stopped by the one who
  /// would be told of it): dead, and never sent.
  DeliveryRecord? cancel(String deliveryKey, {String error = 'cancelled'}) {
    final record = _records[deliveryKey];
    if (record == null || !record.isPending) return record;
    record.status = DeliveryStatus.dead;
    record.lastError = error;
    _save();
    onUndeliverable?.call(record);
    return record;
  }

  /// Delivers what is due, of [kind], by [send] one at a time in queued
  /// order: each outcome applied (and kept) before the next is tried.
  /// [includeHeld] tries held records now (see [due]); event-driven
  /// callers pass it, the timed fallback does not.
  Future<void> deliverDue(
    Future<DeliveryOutcome> Function(DeliveryRecord record) send, {
    String? kind,
    bool includeHeld = false,
  }) async {
    await ensureSaved();
    for (final record in due(kind: kind, includeHeld: includeHeld)) {
      if (!record.isPending) continue;
      DeliveryOutcome outcome;
      String? error;
      try {
        outcome = await send(record);
      } on Object catch (e) {
        outcome = DeliveryOutcome.failed;
        error = '$e';
      }
      applyOutcome(record.deliveryKey, outcome, error: error);
      await ensureSaved();
    }
  }

  /// [botId]'s deliveries forgotten (its chat cleared, the bot deleted):
  /// nothing of its is delivered after.
  void purgeBot(String botId) {
    final gone = [
      for (final record in _records.values)
        if (record.botId == botId) record.deliveryKey,
    ];
    if (gone.isEmpty) return;
    for (final key in gone) {
      _records.remove(key);
    }
    _lastReported.remove(botId);
    _save();
  }

  static int _byCreated(DeliveryAssignment a, DeliveryAssignment b) =>
      a.createdAt.compareTo(b.createdAt);

  void _save() {
    final store = _store;
    if (store == null) return;
    _prune();
    final write = store.write(_toJson()).catchError((Object error) {
      debugPrint('Delivery ledger not kept: $error');
    });
    _saving = write;
  }

  Map<String, Object?> _toJson() => {
    'version': 1,
    'revision': _revision,
    'lastReported': {..._lastReported},
    'assignments': [for (final a in assignments) a.toJson()],
    'records': [for (final r in records) r.toJson()],
  };

  /// Delivered and dead records kept for dedup, bounded: the oldest go
  /// once past the cap (their scopes' watermarks remain).
  void _prune() {
    const cap = 1000;
    if (_records.length <= cap) return;
    final settled = [
      for (final record in records)
        if (!record.isPending) record,
    ];
    final excess = _records.length - cap;
    for (final record in settled.take(excess)) {
      _records.remove(record.deliveryKey);
    }
  }
}

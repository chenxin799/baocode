/// Unified concurrency budget shared by orchestrated delivery tasks,
/// subagent dispatches, background tasks and single-flight tool execution
/// (Stash #20 AC4).
///
/// One slot is taken per unit of work. A unit that is shared under the same
/// [resourceKey] (a single-flight tool call, a tool running inside its task,
/// or a subagent/background task working on a task whose lease the
/// orchestrator already took) holds the same slot instead of taking another,
/// but every participant keeps a typed reference so the slot lives until the
/// last one releases it. Per-kind caps are enforced on every acquisition,
/// including joins to an existing slot: a `subagent` or `background` lease
/// cannot smuggle work past a `task` cap by sharing a `task:<id>` slot, and
/// vice versa. The per-owner limit callback lets the app keep its per-caller
/// handed-work cap on the same budget.
///
/// The budget is in-memory for the running session; durable task state lives
/// in [DeliveryTaskStore] and the orchestration sidecar, and crash recovery
/// clears in-flight leases.
library;

import 'dart:async';

import '../util/json.dart';

/// A snapshot of the budget: how much is in use, by kind and in total.
class ResourceBudgetSnapshot {
  const ResourceBudgetSnapshot({
    required this.totalLimit,
    required this.active,
    required this.sharedParticipants,
    required this.byKind,
    required this.kindLimits,
  });

  final int totalLimit;
  final int active;
  final int sharedParticipants;
  final Map<String, int> byKind;
  final Map<String, int> kindLimits;

  int get remaining => totalLimit - active;

  Map<String, Object?> toJson() => {
    'totalLimit': totalLimit,
    'active': active,
    'remaining': remaining,
    'sharedParticipants': sharedParticipants,
    'byKind': byKind,
    'kindLimits': kindLimits,
  };
}

/// One holder's reference to a budget slot. [release] is idempotent.
class ResourceLease {
  ResourceLease._(
    this._budget,
    this._slot, {
    required this.kind,
    required this.ownerId,
    required this.shared,
  });

  final ResourceBudget _budget;
  final _BudgetSlot _slot;

  /// The kind this lease was acquired as. A slot can carry several kinds
  /// (for example `task` and `subagent` sharing one task unit), and each
  /// kind's cap counts the leases of that kind.
  final String kind;

  /// Who owns this lease (per-owner limits use it).
  final String ownerId;

  /// Whether this lease joined a slot another holder already took.
  final bool shared;

  bool _released = false;

  String get id => _slot.id;
  String? get resourceKey => _slot.resourceKey;
  bool get active => !_released;
  int get refCount => _slot.refCount;

  void release() {
    if (_released) return;
    _released = true;
    _budget._release(this);
  }
}

class _BudgetSlot {
  _BudgetSlot({
    required this.id,
    required this.ownerId,
    required this.resourceKey,
  });

  final String id;

  /// The owner that first took the slot.
  final String ownerId;
  final String? resourceKey;

  /// Total leases holding this slot.
  int refCount = 1;

  /// Leases of each kind holding this slot (per-kind caps count these).
  final Map<String, int> kindRefs = {};

  /// Leases of each owner holding this slot (per-owner caps count these).
  final Map<String, int> ownerRefs = {};
}

/// The session's unified concurrent-work budget.
///
/// [totalLimit] caps all slots together. [kindLimits] may cap individual
/// kinds lower (subagents usually use `subagentMaxConcurrent`, background
/// tasks `backgroundMaxConcurrent`, delivery tasks `taskMaxConcurrent`).
/// [ownerLimit] may impose a per-owner cap (the app's handed-work limit).
/// Callers that need to wait for a free slot poll [tryAcquire] or use
/// [ResourceBudgetExceeded]; orchestration queues ready tasks instead of
/// bypassing the limit.
class ResourceBudget {
  ResourceBudget({
    this.totalLimit = defaultTotalLimit,
    Map<String, int> kindLimits = const {},
    this.ownerLimit,
    this.clock,
  }) : kindLimits = {...kindLimits};

  /// Built from the session settings. `resourceMaxConcurrent` sets the
  /// shared total; `subagentMaxConcurrent` caps the `subagent` kind;
  /// `backgroundMaxConcurrent` caps `background`; `taskMaxConcurrent` caps
  /// orchestrated delivery tasks. Missing or non-positive values fall back
  /// to the defaults.
  factory ResourceBudget.fromSettings(
    Map<String, Object?> settings, {
    DateTime Function()? clock,
  }) {
    int? positive(Object? raw) {
      final value = switch (raw) {
        final int n => n,
        final num n => n.toInt(),
        final String text => int.tryParse(text.trim()),
        _ => null,
      };
      return value != null && value > 0 ? value : null;
    }

    final subagent = positive(settings['subagentMaxConcurrent']);
    final background = positive(settings['backgroundMaxConcurrent']);
    final task = positive(settings['taskMaxConcurrent']);
    final total = positive(settings['resourceMaxConcurrent']);
    final kindLimits = <String, int>{};
    if (subagent != null) kindLimits['subagent'] = subagent;
    if (background != null) kindLimits['background'] = background;
    if (task != null) kindLimits['task'] = task;
    return ResourceBudget(
      totalLimit: total ?? defaultTotalLimit,
      kindLimits: kindLimits,
      clock: clock,
    );
  }

  static const defaultTotalLimit = 16;

  final DateTime Function()? clock;

  /// Total concurrent slots across all kinds.
  int totalLimit;

  /// Per-kind caps (a kind without an entry is bounded only by [totalLimit]).
  final Map<String, int> kindLimits;

  /// Optional per-owner cap on active leases. Null means no owner cap.
  int? Function(String ownerId)? ownerLimit;

  final List<_BudgetSlot> _slots = [];
  final Map<String, _BudgetSlot> _byResourceKey = {};
  final Map<String, Future<Object?>> _flights = {};
  int _nextId = 0;

  int get active => _slots.length;

  /// Active leases of [kind] (a slot shared by a task and a subagent counts
  /// one lease of each kind).
  int countOfKind(String kind) {
    var total = 0;
    for (final slot in _slots) {
      total += slot.kindRefs[kind] ?? 0;
    }
    return total;
  }

  int countOfOwner(String ownerId) {
    var total = 0;
    for (final slot in _slots) {
      total += slot.ownerRefs[ownerId] ?? 0;
    }
    return total;
  }

  ResourceBudgetSnapshot snapshot() => ResourceBudgetSnapshot(
    totalLimit: totalLimit,
    active: _slots.length,
    sharedParticipants: _slots.fold(0, (sum, slot) => sum + slot.refCount),
    byKind: {
      for (final slot in _slots)
        for (final kind in slot.kindRefs.keys) kind: countOfKind(kind),
    },
    kindLimits: Map.unmodifiable(kindLimits),
  );

  /// Takes a slot, or joins the live slot for [resourceKey] without taking
  /// another. The requested [kind]'s cap and [ownerLimit] are checked even
  /// when joining: sharing a slot does not let a new kind/owner bypass its
  /// own cap. Returns null when total, kind or owner capacity is exceeded.
  ResourceLease? tryAcquire({
    required String kind,
    required String ownerId,
    String? resourceKey,
  }) {
    final key = resourceKey?.trim();
    final hasKey = key != null && key.isNotEmpty;
    final kindCap = kindLimits[kind];
    final ownerCap = ownerLimit?.call(ownerId);

    if (hasKey) {
      final existing = _byResourceKey[key];
      if (existing != null) {
        if (kindCap != null && countOfKind(kind) >= kindCap) return null;
        if (ownerCap != null && countOfOwner(ownerId) >= ownerCap) return null;
        existing.refCount++;
        existing.kindRefs[kind] = (existing.kindRefs[kind] ?? 0) + 1;
        existing.ownerRefs[ownerId] = (existing.ownerRefs[ownerId] ?? 0) + 1;
        return ResourceLease._(
          this,
          existing,
          kind: kind,
          ownerId: ownerId,
          shared: true,
        );
      }
    }
    if (_slots.length >= totalLimit) return null;
    if (kindCap != null && countOfKind(kind) >= kindCap) return null;
    if (ownerCap != null && countOfOwner(ownerId) >= ownerCap) return null;
    final slot =
        _BudgetSlot(
            id: 'budget_${++_nextId}',
            ownerId: ownerId,
            resourceKey: hasKey ? key : null,
          )
          ..kindRefs[kind] = 1
          ..ownerRefs[ownerId] = 1;
    _slots.add(slot);
    if (slot.resourceKey != null) _byResourceKey[slot.resourceKey!] = slot;
    return ResourceLease._(
      this,
      slot,
      kind: kind,
      ownerId: ownerId,
      shared: false,
    );
  }

  void _release(ResourceLease lease) {
    final slot = lease._slot;
    if (slot.refCount <= 0) return;
    final kindLeft = (slot.kindRefs[lease.kind] ?? 1) - 1;
    if (kindLeft <= 0) {
      slot.kindRefs.remove(lease.kind);
    } else {
      slot.kindRefs[lease.kind] = kindLeft;
    }
    final ownerLeft = (slot.ownerRefs[lease.ownerId] ?? 1) - 1;
    if (ownerLeft <= 0) {
      slot.ownerRefs.remove(lease.ownerId);
    } else {
      slot.ownerRefs[lease.ownerId] = ownerLeft;
    }
    slot.refCount--;
    if (slot.refCount > 0) return;
    _slots.remove(slot);
    final key = slot.resourceKey;
    if (key != null && identical(_byResourceKey[key], slot)) {
      _byResourceKey.remove(key);
    }
  }

  /// Runs [work] once for [resourceKey] while this caller holds one shared
  /// lease of [kind]; concurrent callers of the same key join the same
  /// execution and the same single slot. A caller that cannot get a slot
  /// gets [ResourceBudgetExceeded] instead of bypassing the cap.
  Future<T> runSingleFlight<T>({
    required String kind,
    required String ownerId,
    required String resourceKey,
    required Future<T> Function() work,
  }) async {
    final lease = tryAcquire(
      kind: kind,
      ownerId: ownerId,
      resourceKey: resourceKey,
    );
    if (lease == null) {
      throw ResourceBudgetExceeded(
        kind: kind,
        ownerId: ownerId,
        snapshot: snapshot(),
      );
    }
    final existing = _flights[resourceKey];
    if (existing != null) {
      // Another caller's execution is in flight under the same key: join
      // its result and hold only a shared reference to the one slot.
      try {
        return await existing as T;
      } finally {
        lease.release();
      }
    }
    final flight = Future<T>.sync(work);
    _flights[resourceKey] = flight;
    try {
      return await flight;
    } finally {
      if (identical(_flights[resourceKey], flight)) {
        _flights.remove(resourceKey);
      }
      lease.release();
    }
  }
}

/// Work was refused because the unified budget has no free slot.
class ResourceBudgetExceeded implements Exception {
  ResourceBudgetExceeded({
    required this.kind,
    required this.ownerId,
    required this.snapshot,
  });

  final String kind;
  final String ownerId;
  final ResourceBudgetSnapshot snapshot;

  @override
  String toString() =>
      'Resource budget exhausted ($kind for $ownerId): '
      '${snapshot.active}/${snapshot.totalLimit} in use';
}

/// Evaluates a failure text from a model/tool/agent run into a stable
/// orchestration failure code, or null when it is not a context/quota
/// failure. Kept here so orchestrator/dispatch share one classifier.
String? classifyResourceFailure(String? text) {
  if (text == null || text.trim().isEmpty) return null;
  final lower = text.toLowerCase();
  bool has(List<String> needles) => needles.any(lower.contains);

  if (has(const [
    'context window',
    'context_window',
    'context length',
    'context limit',
    'prompt is too long',
    'prompt too long',
    'prompttoolong',
    'too many tokens',
    'maximum context',
    'model_context_window_exceeded',
    'input is too long',
    'token limit',
  ])) {
    return 'context_overflow';
  }
  if (has(const [
    'quota',
    'rate limit',
    'rate_limit',
    'ratelimit',
    'insufficient_quota',
    'usage limit',
    'billing',
    'credit balance',
    'too many requests',
    '429',
    'resource_exhausted',
    'budget exhausted',
  ])) {
    return 'quota_exhausted';
  }
  return null;
}

/// Normalizes optional booleans from persisted JSON.
bool? asOptionalBool(Object? raw) => raw is bool ? raw : null;

/// Small helper to read a positive duration in milliseconds from JSON.
int? asPositiveMillis(Object? raw) {
  final value = asInt(raw);
  return value != null && value > 0 ? value : null;
}

import 'dart:async';

/// What kind of resource an owner holds.
enum ResourceKind {
  cache,
  subscription,
  timer,
  backgroundTask,
  client,
  process,
  derived,
}

/// A session, workspace or app-level owner of resources. Resources are
/// registered on it and released together when it is disposed, closed idle
/// or evicted.
class ResourceOwner {
  ResourceOwner._(
    this._registry, {
    required this.id,
    required this.kind,
    this.sessionId,
    this.taskId,
    this.worktree,
    this.label,
    required DateTime now,
  }) : _lastActivity = now;

  final ResourceRegistry _registry;

  /// Unique in its registry.
  final String id;

  /// `session`, `workspace`, `ui` or another app-level owner kind.
  final String kind;

  /// The conversation the owner belongs to, once known.
  String? sessionId;

  /// The AC1/AC4 delivery task currently bound to this owner's session, when
  /// the session is running orchestrated work.
  String? taskId;

  /// The worktree / project folder the owner belongs to.
  String? worktree;

  final String? label;

  DateTime _lastActivity;
  bool _released = false;

  /// Last time anything of the owner changed or was used.
  DateTime get lastActivity => _lastActivity;

  bool get isReleased => _released;

  void touch([DateTime? at]) {
    if (_released) return;
    _lastActivity = at ?? _registry.now();
  }

  /// What the owner holds now.
  ResourceUsage get usage => _registry._usageOf(this);

  /// Closes every resource held by this owner and removes the owner.
  Future<void> release({String? reason}) => _registry.releaseOwner(this);

  /// Registers a resource on this owner.
  ResourceHandle track({
    required ResourceKind kind,
    required String name,
    int bytes = 0,
    int entries = 1,
    int? maxBytes,
    int? maxEntries,
    int Function()? readBytes,
    int Function()? readEntries,
    int Function()? readMaxBytes,
    int Function()? readMaxEntries,
    bool Function()? isActive,
    FutureOr<void> Function()? onDispose,
  }) => _registry.track(
    owner: this,
    kind: kind,
    name: name,
    bytes: bytes,
    entries: entries,
    maxBytes: maxBytes,
    maxEntries: maxEntries,
    readBytes: readBytes,
    readEntries: readEntries,
    readMaxBytes: readMaxBytes,
    readMaxEntries: readMaxEntries,
    isActive: isActive,
    onDispose: onDispose,
  );

  /// Registers a cache whose bytes/entries and limits are read from the
  /// cache itself; closing the owner clears and releases it.
  ResourceHandle trackCache({
    required String name,
    required int Function() readBytes,
    required int Function() readEntries,
    int Function()? readMaxBytes,
    int Function()? readMaxEntries,
    required void Function() clear,
    int Function(String scope)? invalidateScope,
    int Function(bool Function(String scope))? invalidateScopeWhere,
    int Function(int targetBytes)? trimToBytes,
  }) => _registry._trackCache(
    owner: this,
    name: name,
    readBytes: readBytes,
    readEntries: readEntries,
    readMaxBytes: readMaxBytes,
    readMaxEntries: readMaxEntries,
    clear: clear,
    invalidateScope: invalidateScope,
    invalidateScopeWhere: invalidateScopeWhere,
    trimToBytes: trimToBytes,
  );

  /// A one-shot timer owned by this owner. Scheduling replaces the previous
  /// one; cancelling or firing releases its registry entry.
  ResourceTimer timer(String name) => ResourceTimer._(_registry, this, name);
}

/// A handle to one registered resource. Closing it releases only that
/// resource; its owner stays.
class ResourceHandle {
  ResourceHandle._(this._registry, this._entry);

  final ResourceRegistry _registry;
  final _ResourceEntry _entry;

  ResourceOwner get owner => _entry.owner;
  ResourceKind get kind => _entry.kind;
  String get name => _entry.name;

  int get bytes => _entry.bytes;
  int get entries => _entry.entries;
  int? get maxBytes => _entry.maxBytes;
  int? get maxEntries => _entry.maxEntries;
  DateTime get lastActivity => _entry.lastActivity;
  bool get isClosed => _entry.closed;
  bool get isActive =>
      !_entry.closed && (_entry.isActive?.call() ?? true);

  void touch([DateTime? at]) {
    if (_entry.closed) return;
    _entry.touch(at ?? _registry.now());
  }

  /// Updates a non-dynamic resource's accounted size and enforces the shared
  /// cache budget immediately when this is a cache.
  void update({int? bytes, int? entries}) {
    if (_entry.closed) return;
    if (bytes != null) _entry.bytes = bytes < 0 ? 0 : bytes;
    if (entries != null) _entry.entries = entries < 0 ? 0 : entries;
    changed();
  }

  /// Reports that the resource's contents changed (e.g. a cache write or an
  /// async load completed): updates its last activity and, for a cache,
  /// immediately enforces the registry's shared cache budget.
  void changed() {
    if (_entry.closed) return;
    touch();
    if (_entry.kind == ResourceKind.cache) {
      _registry.enforceCacheBudget();
    }
  }

  Future<void> close() => _registry._closeEntry(_entry);
}

/// A one-shot timer registered on an owner. Only active timers appear in
/// the owner's timer count; firing or cancelling releases the entry.
class ResourceTimer {
  ResourceTimer._(this._registry, this._owner, this._name);

  final ResourceRegistry _registry;
  final ResourceOwner _owner;
  final String _name;
  Timer? _timer;
  ResourceHandle? _handle;

  bool get isActive => _timer?.isActive ?? false;
  bool get isClosed => _timer == null;

  /// Cancels any timer running and starts one for [duration].
  void schedule(Duration duration, void Function() onFire) {
    cancel();
    if (_owner.isReleased) {
      throw StateError('Resource owner ${_owner.id} was released');
    }
    late final Timer timer;
    late final ResourceHandle handle;
    timer = Timer(duration, () {
      if (!identical(_timer, timer)) return;
      _timer = null;
      final fired = _handle;
      _handle = null;
      if (fired != null) unawaited(fired.close());
      onFire();
    });
    _timer = timer;
    handle = _registry.track(
      owner: _owner,
      kind: ResourceKind.timer,
      name: _name,
      onDispose: _cancelTimer,
    );
    _handle = handle;
  }

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
    _handle = null;
  }

  /// Stops the timer, if running, and releases its registry entry.
  void cancel() {
    final handle = _handle;
    _handle = null;
    _timer?.cancel();
    _timer = null;
    if (handle != null) unawaited(handle.close());
  }
}

class _ResourceEntry {
  _ResourceEntry({
    required this.id,
    required this.owner,
    required this.kind,
    required this.name,
    required this.createdAt,
    required this.lastActivity,
    required this.bytes,
    required this.entries,
    this.maxBytes,
    this.maxEntries,
    this.readBytes,
    this.readEntries,
    this.readMaxBytes,
    this.readMaxEntries,
    this.isActive,
    this.onDispose,
  });

  final String id;
  final ResourceOwner owner;
  final ResourceKind kind;
  final String name;
  final DateTime createdAt;
  DateTime lastActivity;

  int bytes;
  int entries;
  int? maxBytes;
  int? maxEntries;

  final int Function()? readBytes;
  final int Function()? readEntries;
  final int Function()? readMaxBytes;
  final int Function()? readMaxEntries;
  final bool Function()? isActive;
  FutureOr<void> Function()? onDispose;

  int Function(String scope)? invalidateScope;
  int Function(bool Function(String scope))? invalidateScopeWhere;
  int Function(int targetBytes)? trimToBytes;
  void Function()? clearCache;

  bool closed = false;

  int get currentBytes => readBytes?.call() ?? bytes;
  int get currentEntries => readEntries?.call() ?? entries;
  int? get currentMaxBytes => readMaxBytes?.call() ?? maxBytes;
  int? get currentMaxEntries => readMaxEntries?.call() ?? maxEntries;

  void touch(DateTime at) {
    lastActivity = at;
    owner.touch(at);
  }
}

/// What an owner holds, as counts and accounted bytes.
class ResourceUsage {
  const ResourceUsage({
    required this.cacheBytes,
    required this.cacheMaxBytes,
    required this.cacheEntries,
    required this.cacheMaxEntries,
    required this.subscriptions,
    required this.timers,
    required this.backgroundTasks,
    required this.clients,
    required this.processes,
    required this.derived,
    required this.derivedBytes,
    required this.total,
    required this.lastActivity,
  });

  final int cacheBytes;
  final int cacheMaxBytes;
  final int cacheEntries;
  final int cacheMaxEntries;
  final int subscriptions;
  final int timers;
  final int backgroundTasks;
  final int clients;
  final int processes;
  final int derived;
  final int derivedBytes;
  final int total;
  final DateTime lastActivity;

  Map<String, Object?> toJson() => {
    'cache_bytes': cacheBytes,
    'cache_max_bytes': cacheMaxBytes,
    'cache_entries': cacheEntries,
    'cache_max_entries': cacheMaxEntries,
    'subscriptions': subscriptions,
    'timers': timers,
    'background_tasks': backgroundTasks,
    'clients': clients,
    'processes': processes,
    'derived': derived,
    'derived_bytes': derivedBytes,
    'total_resources': total,
    'last_activity': lastActivity.millisecondsSinceEpoch,
  };
}

/// One resource's current state.
class ResourceStat {
  const ResourceStat({
    required this.kind,
    required this.name,
    required this.bytes,
    required this.entries,
    required this.maxBytes,
    required this.maxEntries,
    required this.lastActivity,
    required this.active,
  });

  final ResourceKind kind;
  final String name;
  final int bytes;
  final int entries;
  final int? maxBytes;
  final int? maxEntries;
  final DateTime lastActivity;
  final bool active;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'name': name,
    'bytes': bytes,
    'entries': entries,
    'max_bytes': maxBytes,
    'max_entries': maxEntries,
    'last_activity': lastActivity.millisecondsSinceEpoch,
    'active': active,
  };
}

/// An owner's identity, usage and its resources at one moment.
class OwnerSnapshot {
  const OwnerSnapshot({
    required this.id,
    required this.kind,
    required this.sessionId,
    required this.taskId,
    required this.worktree,
    required this.label,
    required this.usage,
    required this.resources,
  });

  final String id;
  final String kind;
  final String? sessionId;
  final String? taskId;
  final String? worktree;
  final String? label;
  final ResourceUsage usage;
  final List<ResourceStat> resources;

  Map<String, Object?> toJson({bool includeResources = true}) => {
    'owner_id': id,
    'kind': kind,
    'session_id': sessionId,
    if (taskId != null) 'task_id': taskId,
    'worktree': worktree,
    if (label != null) 'label': label,
    ...usage.toJson(),
    if (includeResources)
      'resources': [for (final resource in resources) resource.toJson()],
  };
}

/// Process-wide resource registry: every session, workspace and global UI
/// cache registers its caches, subscriptions, timers, background tasks,
/// clients/processes and derived objects under an owner. Queries show
/// ownership, capacity and last activity; releasing an owner really
/// releases what it holds.
class ResourceRegistry {
  ResourceRegistry({
    DateTime Function()? clock,
    this.maxCacheBytes = defaultMaxCacheBytes,
  }) : _clock = clock ?? DateTime.now;

  /// The app's registry.
  static final ResourceRegistry instance = ResourceRegistry();

  /// The total accounted bytes all registered caches may hold together.
  /// Individual caches also keep their own entry and byte limits.
  static const int defaultMaxCacheBytes = 64 << 20;

  final DateTime Function() _clock;
  int maxCacheBytes;

  final Map<String, ResourceOwner> _owners = {};
  final Map<String, List<_ResourceEntry>> _byOwner = {};
  final Map<String, _ResourceEntry> _byId = {};
  int _nextOwnerId = 0;
  int _nextResourceId = 0;
  int _enforcingBudget = 0;

  DateTime now() => _clock();

  /// Creates an owner of [kind], optionally identified by [id]; an existing
  /// owner with that id is returned and updated.
  ResourceOwner owner({
    String? id,
    required String kind,
    String? sessionId,
    String? taskId,
    String? worktree,
    String? label,
  }) {
    final ownerId = id ?? '$kind#${++_nextOwnerId}';
    final existing = _owners[ownerId];
    if (existing != null) {
      if (sessionId != null) existing.sessionId = sessionId;
      if (taskId != null) existing.taskId = taskId;
      if (worktree != null) existing.worktree = worktree;
      existing.touch();
      return existing;
    }
    final owner = ResourceOwner._(
      this,
      id: ownerId,
      kind: kind,
      sessionId: sessionId,
      taskId: taskId,
      worktree: worktree,
      label: label,
      now: now(),
    );
    _owners[ownerId] = owner;
    _byOwner[ownerId] = [];
    return owner;
  }

  ResourceOwner? ownerById(String id) => _owners[id];

  List<ResourceOwner> get owners => List.unmodifiable(_owners.values);

  /// Owners for [sessionId], [taskId], [worktree] and/or [kind], in creation
  /// order.
  List<ResourceOwner> ownersFor({
    String? sessionId,
    String? taskId,
    String? worktree,
    String? kind,
  }) => [
    for (final owner in _owners.values)
      if ((sessionId == null || owner.sessionId == sessionId) &&
          (taskId == null || owner.taskId == taskId) &&
          (worktree == null || owner.worktree == worktree) &&
          (kind == null || owner.kind == kind))
        owner,
  ];

  /// Whether [owner] holds a resource of [kind] named [name].
  bool holds(ResourceOwner owner, ResourceKind kind, String name) =>
      (_byOwner[owner.id] ?? const <_ResourceEntry>[]).any(
        (entry) => !entry.closed && entry.kind == kind && entry.name == name,
      );

  ResourceHandle track({
    required ResourceOwner owner,
    required ResourceKind kind,
    required String name,
    int bytes = 0,
    int entries = 1,
    int? maxBytes,
    int? maxEntries,
    int Function()? readBytes,
    int Function()? readEntries,
    int Function()? readMaxBytes,
    int Function()? readMaxEntries,
    bool Function()? isActive,
    FutureOr<void> Function()? onDispose,
  }) {
    if (owner._registry != this) {
      throw ArgumentError('Owner ${owner.id} belongs to another registry');
    }
    final owned = _byOwner[owner.id];
    if (owner._released || owned == null) {
      throw StateError('Resource owner ${owner.id} was released');
    }
    final at = now();
    final entry = _ResourceEntry(
      id: 'r${++_nextResourceId}',
      owner: owner,
      kind: kind,
      name: name,
      createdAt: at,
      lastActivity: at,
      bytes: bytes < 0 ? 0 : bytes,
      entries: entries < 0 ? 0 : entries,
      maxBytes: maxBytes,
      maxEntries: maxEntries,
      readBytes: readBytes,
      readEntries: readEntries,
      readMaxBytes: readMaxBytes,
      readMaxEntries: readMaxEntries,
      isActive: isActive,
      onDispose: onDispose,
    );
    _byId[entry.id] = entry;
    owned.add(entry);
    owner.touch(at);
    if (kind == ResourceKind.cache) enforceCacheBudget();
    return ResourceHandle._(this, entry);
  }

  ResourceHandle _trackCache({
    required ResourceOwner owner,
    required String name,
    required int Function() readBytes,
    required int Function() readEntries,
    int Function()? readMaxBytes,
    int Function()? readMaxEntries,
    required void Function() clear,
    int Function(String scope)? invalidateScope,
    int Function(bool Function(String scope))? invalidateScopeWhere,
    int Function(int targetBytes)? trimToBytes,
  }) {
    final handle = track(
      owner: owner,
      kind: ResourceKind.cache,
      name: name,
      readBytes: readBytes,
      readEntries: readEntries,
      readMaxBytes: readMaxBytes,
      readMaxEntries: readMaxEntries,
      onDispose: clear,
    );
    handle._entry
      ..clearCache = clear
      ..invalidateScope = invalidateScope
      ..invalidateScopeWhere = invalidateScopeWhere
      ..trimToBytes = trimToBytes;
    // A cache registered with existing content must already fit the shared
    // budget; do not wait for a later access or idle prune.
    enforceCacheBudget();
    return handle;
  }

  Iterable<_ResourceEntry> get _entries sync* {
    for (final list in _byOwner.values) {
      for (final entry in list) {
        if (!entry.closed) yield entry;
      }
    }
  }

  Future<void> _closeEntry(_ResourceEntry entry) async {
    if (entry.closed) return;
    entry.closed = true;
    _byId.remove(entry.id);
    _byOwner[entry.owner.id]?.remove(entry);
    final dispose = entry.onDispose;
    if (dispose != null) {
      try {
        await dispose();
      } on Object {
        // One resource failing to close must not leave the rest held.
      }
    }
  }

  /// Releases every resource of [owner] and removes the owner. Subscriptions,
  /// timers, caches, background tasks and clients/processes are told to
  /// close immediately, even though their returned futures may complete
  /// asynchronously.
  Future<void> releaseOwner(ResourceOwner owner, {String? reason}) {
    final id = owner.id;
    final current = _owners[id];
    if (current == null) return Future.value();
    current._released = true;
    _owners.remove(id);
    final entries = _byOwner.remove(id) ?? const <_ResourceEntry>[];
    final futures = <Future<void>>[];
    for (final entry in entries.reversed) {
      if (entry.closed) continue;
      entry.closed = true;
      _byId.remove(entry.id);
      final dispose = entry.onDispose;
      if (dispose == null) continue;
      try {
        final result = dispose();
        if (result is Future) {
          futures.add(
            result.then<void>(
              (_) {},
              onError: (Object _) {},
            ),
          );
        }
      } on Object {
        // Keep closing the rest.
      }
    }
    return futures.isEmpty
        ? Future.value()
        : Future.wait(futures).then<void>((_) {});
  }

  /// Releases every owner in this registry.
  Future<void> releaseAll() async {
    await Future.wait([
      for (final id in [..._owners.keys])
        if (_owners[id] case final owner?) releaseOwner(owner),
    ]);
  }

  ResourceUsage _usageOfOwner(ResourceOwner owner) {
    final entries = _byOwner[owner.id] ?? const <_ResourceEntry>[];
    var cacheBytes = 0;
    var cacheMaxBytes = 0;
    var cacheEntries = 0;
    var cacheMaxEntries = 0;
    var subscriptions = 0;
    var timers = 0;
    var backgroundTasks = 0;
    var clients = 0;
    var processes = 0;
    var derived = 0;
    var derivedBytes = 0;
    var total = 0;
    var last = owner.lastActivity;
    for (final entry in entries) {
      if (entry.closed) continue;
      total++;
      if (entry.lastActivity.isAfter(last)) last = entry.lastActivity;
      switch (entry.kind) {
        case ResourceKind.cache:
          cacheBytes += entry.currentBytes;
          cacheMaxBytes += entry.currentMaxBytes ?? entry.currentBytes;
          cacheEntries += entry.currentEntries;
          cacheMaxEntries += entry.currentMaxEntries ?? entry.currentEntries;
          break;
        case ResourceKind.subscription:
          subscriptions++;
          break;
        case ResourceKind.timer:
          if (entry.isActive?.call() ?? true) timers++;
          break;
        case ResourceKind.backgroundTask:
          backgroundTasks++;
          break;
        case ResourceKind.client:
          clients++;
          break;
        case ResourceKind.process:
          processes++;
          break;
        case ResourceKind.derived:
          derived++;
          derivedBytes += entry.currentBytes;
          break;
      }
    }
    return ResourceUsage(
      cacheBytes: cacheBytes,
      cacheMaxBytes: cacheMaxBytes,
      cacheEntries: cacheEntries,
      cacheMaxEntries: cacheMaxEntries,
      subscriptions: subscriptions,
      timers: timers,
      backgroundTasks: backgroundTasks,
      clients: clients,
      processes: processes,
      derived: derived,
      derivedBytes: derivedBytes,
      total: total,
      lastActivity: last,
    );
  }

  ResourceUsage _usageOf(ResourceOwner owner) {
    if (_owners[owner.id] != owner) {
      return ResourceUsage(
        cacheBytes: 0,
        cacheMaxBytes: 0,
        cacheEntries: 0,
        cacheMaxEntries: 0,
        subscriptions: 0,
        timers: 0,
        backgroundTasks: 0,
        clients: 0,
        processes: 0,
        derived: 0,
        derivedBytes: 0,
        total: 0,
        lastActivity: owner.lastActivity,
      );
    }
    return _usageOfOwner(owner);
  }

  ResourceUsage get usage => _usageOfOwners(_owners.values);

  ResourceUsage _usageOfOwners(Iterable<ResourceOwner> owners) {
    var cacheBytes = 0;
    var cacheMaxBytes = 0;
    var cacheEntries = 0;
    var cacheMaxEntries = 0;
    var subscriptions = 0;
    var timers = 0;
    var backgroundTasks = 0;
    var clients = 0;
    var processes = 0;
    var derived = 0;
    var derivedBytes = 0;
    var total = 0;
    var last = DateTime.fromMillisecondsSinceEpoch(0);
    for (final owner in owners) {
      final usage = _usageOfOwner(owner);
      cacheBytes += usage.cacheBytes;
      cacheMaxBytes += usage.cacheMaxBytes;
      cacheEntries += usage.cacheEntries;
      cacheMaxEntries += usage.cacheMaxEntries;
      subscriptions += usage.subscriptions;
      timers += usage.timers;
      backgroundTasks += usage.backgroundTasks;
      clients += usage.clients;
      processes += usage.processes;
      derived += usage.derived;
      derivedBytes += usage.derivedBytes;
      total += usage.total;
      if (usage.lastActivity.isAfter(last)) last = usage.lastActivity;
    }
    return ResourceUsage(
      cacheBytes: cacheBytes,
      cacheMaxBytes: cacheMaxBytes,
      cacheEntries: cacheEntries,
      cacheMaxEntries: cacheMaxEntries,
      subscriptions: subscriptions,
      timers: timers,
      backgroundTasks: backgroundTasks,
      clients: clients,
      processes: processes,
      derived: derived,
      derivedBytes: derivedBytes,
      total: total,
      lastActivity: last,
    );
  }

  OwnerSnapshot _snapshotOf(ResourceOwner owner) {
    final entries = [
      for (final entry in _byOwner[owner.id] ?? const <_ResourceEntry>[])
        if (!entry.closed) entry,
    ];
    return OwnerSnapshot(
      id: owner.id,
      kind: owner.kind,
      sessionId: owner.sessionId,
      taskId: owner.taskId,
      worktree: owner.worktree,
      label: owner.label,
      usage: _usageOfOwner(owner),
      resources: [
        for (final entry in entries)
          ResourceStat(
            kind: entry.kind,
            name: entry.name,
            bytes: entry.currentBytes,
            entries: entry.currentEntries,
            maxBytes: entry.currentMaxBytes,
            maxEntries: entry.currentMaxEntries,
            lastActivity: entry.lastActivity,
            active: entry.isActive?.call() ?? true,
          ),
      ],
    );
  }

  List<OwnerSnapshot> snapshots({
    String? sessionId,
    String? taskId,
    String? worktree,
    String? kind,
  }) => [
    for (final owner in _owners.values)
      if ((sessionId == null || owner.sessionId == sessionId) &&
          (taskId == null || owner.taskId == taskId) &&
          (worktree == null || owner.worktree == worktree) &&
          (kind == null || owner.kind == kind))
        _snapshotOf(owner),
  ];

  OwnerSnapshot? snapshotOf(ResourceOwner owner) =>
      _owners[owner.id] == owner ? _snapshotOf(owner) : null;

  /// A machine-readable summary of the whole registry or one selection.
  Map<String, Object?> summary({
    String? sessionId,
    String? taskId,
    String? worktree,
    String? kind,
    bool includeResources = false,
  }) {
    final selected = [
      for (final owner in _owners.values)
        if ((sessionId == null || owner.sessionId == sessionId) &&
            (taskId == null || owner.taskId == taskId) &&
            (worktree == null || owner.worktree == worktree) &&
            (kind == null || owner.kind == kind))
          owner,
    ];
    final totals = _usageOfOwners(selected);
    return {
      'ts_ms': now().millisecondsSinceEpoch,
      'max_cache_bytes': maxCacheBytes,
      ...totals.toJson(),
      'owners': [
        for (final owner in selected)
          _snapshotOf(owner).toJson(includeResources: includeResources),
      ],
    };
  }

  /// Every registered cache's accounted bytes.
  int get cacheBytes {
    var total = 0;
    for (final entry in _entries) {
      if (entry.kind == ResourceKind.cache) total += entry.currentBytes;
    }
    return total;
  }

  /// Drops cached entries in [scope] across every registered cache.
  int invalidateCacheScope(String scope) {
    var removed = 0;
    for (final entry in [..._entries]) {
      if (entry.kind != ResourceKind.cache) continue;
      final invalidate = entry.invalidateScope;
      if (invalidate == null) continue;
      final count = invalidate(scope);
      if (count > 0) {
        removed += count;
        entry.touch(now());
      }
    }
    return removed;
  }

  /// Drops cached entries whose scope matches [test] across every cache.
  int invalidateCacheScopeWhere(bool Function(String scope) test) {
    var removed = 0;
    for (final entry in [..._entries]) {
      if (entry.kind != ResourceKind.cache) continue;
      final invalidate = entry.invalidateScopeWhere;
      if (invalidate == null) continue;
      final count = invalidate(test);
      if (count > 0) {
        removed += count;
        entry.touch(now());
      }
    }
    return removed;
  }

  /// Drops cached entries in any workspace rooted at [path].
  int invalidateCachePath(String path) => invalidateCacheScopeWhere((scope) {
    if (scope.isEmpty) return false;
    for (final part in scope.split(RegExp(r'[|\u0000]'))) {
      if (part == path || part.startsWith('$path/')) return true;
    }
    return false;
  });

  /// Evicts least recently active cache entries until all registered caches
  /// together hold at most [maxBytes] (the registry's [maxCacheBytes] when
  /// omitted). Returns the bytes freed.
  int enforceCacheBudget({int? maxBytes}) {
    if (_enforcingBudget > 0) return 0;
    final limit = maxBytes ?? maxCacheBytes;
    if (limit < 0) return 0;
    var total = cacheBytes;
    if (total <= limit) return 0;
    final before = total;
    _enforcingBudget++;
    try {
      final caches = [
        for (final entry in _entries)
          if (entry.kind == ResourceKind.cache) entry,
      ]..sort((a, b) {
          final byAge = a.lastActivity.compareTo(b.lastActivity);
          return byAge != 0 ? byAge : a.id.compareTo(b.id);
        });
      for (final entry in caches) {
        if (total <= limit) break;
        final current = entry.currentBytes;
        if (current <= 0) continue;
        final need = total - limit;
        final target = current > need ? current - need : 0;
        var after = current;
        final trim = entry.trimToBytes;
        if (trim != null) {
          trim(target);
          after = entry.currentBytes;
        }
        if (after > target) {
          entry.clearCache?.call();
          after = entry.currentBytes;
        }
        total -= current - after;
      }
    } finally {
      _enforcingBudget--;
    }
    return before - total;
  }
}

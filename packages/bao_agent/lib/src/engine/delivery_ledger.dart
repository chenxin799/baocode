/// The pre-edit evidence pack and the persistent delivery ticket.
///
/// A task with an explicit delivery acceptance criterion (the session's
/// user-set goal, or one declared by the host) may not be changed by a
/// mutating Edit/Write until the model has recorded who said what: user
/// facts, observations actually backed by tool records, model assumptions
/// and explicit unknowns. Trivial edits or edits the user explicitly
/// authorized as mechanical may instead carry a bounded, auditable
/// exemption.
///
/// The ticket is an append-only event log of evidence packs, decisions,
/// assumptions, changed files, verification commands with their raw result
/// references, exemptions and unresolved risks. It is kept beside the
/// session's conversation, bound to the current worktree path and git
/// version, written atomically under a file lock and recovered by session
/// id after a restart, compaction or a corrupted write. An old ticket for
/// another version, path or task is never accepted as current evidence.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../util/ids.dart';
import '../util/json.dart';
import 'agent_run.dart';
import 'delivery_task_store.dart';
import 'risk_test_matrix.dart';
import 'session.dart';

/// Where and at what git version the current ticket is bound.
class DeliveryWorktree {
  const DeliveryWorktree({required this.root, required this.version});

  /// The canonical worktree root (the git top level when there is one).
  final String root;

  /// The git HEAD version (`git:<sha>` or `git:ref:<ref>`), or `nogit`.
  final String version;

  static DeliveryWorktree resolve(String cwd) {
    final canonical = _canonicalPath(cwd);
    final git = _findGit(canonical);
    if (git == null) {
      return DeliveryWorktree(root: canonical, version: 'nogit');
    }
    return DeliveryWorktree(
      root: git.top,
      version: 'git:${_readHead(git.dir)}',
    );
  }

  bool sameAs(DeliveryWorktree other) =>
      root == other.root && version == other.version;

  Map<String, Object?> toJson() => {'root': root, 'version': version};

  @override
  String toString() => '$root@$version';
}

/// What the ticket covers: the user's acceptance criterion for the task.
class _TaskScope {
  const _TaskScope({
    required this.acceptanceCriteria,
    required this.source,
    this.taskId,
  });

  final String acceptanceCriteria;
  final String source;

  /// The AC1 delivery task this ticket is bound to, when known.
  final String? taskId;

  String get key => DeliveryLedger._digest(acceptanceCriteria.trim());
}

/// One validated pre-edit evidence pack, normalized for persistence.
class DeliveryEvidencePack {
  DeliveryEvidencePack._(this.json, this.id);

  /// The persisted form: every item names its provenance.
  final Map<String, Object?> json;
  final String id;

  String get acceptanceCriteria => asText(json['acceptanceCriteria']) ?? '';

  Map<String, Object?>? get baseline {
    final value = json['baseline'];
    return value is Map ? value.cast<String, Object?>() : null;
  }

  Map<String, Object?> toJson() => json;
}

/// The result of the gate before one mutating edit/write.
class DeliveryGateResult {
  const DeliveryGateResult._({this.error, this.mutation});

  const DeliveryGateResult.allowed(DeliveryMutation? mutation)
    : this._(mutation: mutation);

  const DeliveryGateResult.rejected(String message) : this._(error: message);

  final String? error;
  final DeliveryMutation? mutation;
}

/// The handle a permitted mutation uses to record what it changed.
class DeliveryMutation {
  DeliveryMutation._(
    this._ledger,
    this._tool,
    this._toolUseId, {
    this.evidenceId,
    this.exemptionId,
  });

  final DeliveryLedger _ledger;
  final String _tool;
  final String _toolUseId;
  final String? evidenceId;
  final String? exemptionId;

  bool get exempt => exemptionId != null;

  /// Records a successful write. [beforeContent] is null when the file was
  /// made; only its digest is kept, never the file's content.
  Future<void> recordChange({
    required String path,
    required String? beforeContent,
    required String afterContent,
  }) => _ledger._recordChange(
    this,
    path: path,
    beforeContent: beforeContent,
    afterContent: afterContent,
  );
}

/// The persistent ticket of one session, bounded in memory and on disk.
class DeliveryLedger {
  DeliveryLedger._(this.session, this.file, this.binding, this._scope);

  final AgentSession session;

  /// `<config>/projects/<project>/<session>.delivery-ledger.jsonl`, beside
  /// the session's own conversation.
  final String file;
  DeliveryWorktree binding;
  _TaskScope _scope;

  /// Most events kept in memory and on disk for one ticket.
  static const maxEvents = 120;

  /// Most bytes kept in one ledger file.
  static const maxFileBytes = 256 * 1024;

  /// Most exemptions a ticket accepts before an evidence pack is required.
  static const maxExemptions = 5;

  static const maxPackItems = 40;
  static const maxFieldChars = 1200;
  static const maxTextChars = 600;

  static final Expando<Future<DeliveryLedger>> _ledgers =
      Expando<Future<DeliveryLedger>>('deliveryLedger');
  static final Expando<_TaskScope> _declared = Expando<_TaskScope>(
    'deliveryTask',
  );
  static final Expando<bool> _declaredLoaded = Expando<bool>(
    'deliveryTaskLoaded',
  );
  static final Expando<String> _boundTaskId = Expando<String>(
    'deliveryBoundTaskId',
  );

  List<Map<String, Object?>> _events = [];
  int _exemptionCount = 0;
  List<String> _changedFileIndex = [];
  Map<String, Object?>? _activeEvidence;
  String? _activeEvidenceId;
  DateTime? _createdAt;
  String _stamp = '';
  bool _loaded = false;

  /// Safe-degradation flags and what went wrong loading the file.
  bool degraded = false;
  bool invalidated = false;
  String? invalidatedReason;
  final List<String> issues = [];

  String get ticketId => session.sessionId;
  String get taskAcceptanceCriteria => _scope.acceptanceCriteria;
  String get taskSource => _scope.source;
  String get taskKey => _scope.key;
  String? get taskId => _scope.taskId;

  bool get hasValidEvidence =>
      _activeEvidence != null && !invalidated && !_evidenceInvalid;

  bool _evidenceInvalid = false;

  /// The events kept for this ticket, oldest first (a copy).
  List<Map<String, Object?>> get events => [
    for (final event in _events) Map<String, Object?>.of(event),
  ];

  /// The active evidence pack, if one stands for the current worktree,
  /// version and task.
  DeliveryEvidencePack? get evidencePack {
    final pack = _activeEvidence;
    if (pack == null || invalidated || _evidenceInvalid) return null;
    return DeliveryEvidencePack._(
      Map<String, Object?>.of(pack),
      _activeEvidenceId ?? '',
    );
  }

  List<String> get changedFiles {
    final seen = <String>{..._changedFileIndex};
    for (final event in _events) {
      if (event['kind'] != 'change') continue;
      final path = asText(asMap(event['data'])['path']);
      if (path != null) seen.add(path);
    }
    return [...seen];
  }

  List<Map<String, Object?>> _ofKind(String kind) => [
    for (final event in _events)
      if (event['kind'] == kind)
        {'id': event['id'], 'at': event['at'], ...asMap(event['data'])},
  ];

  List<Map<String, Object?>> get decisions => _ofKind('decision');
  List<Map<String, Object?>> get exemptions => _ofKind('exemption');
  List<Map<String, Object?>> get changes => _ofKind('change');
  List<Map<String, Object?>> get verifications => _ofKind('verification');
  List<Map<String, Object?>> get risks => _ofKind('risk');

  /// Declares an explicit delivery AC for [session] when it is not a
  /// session goal (`/goal`): the host calls this when the user's request
  /// states a delivery acceptance criterion. The declaration is kept atomically
  /// beside the session conversation so a process restart resumes the same
  /// task; old evidence stays bound to its own worktree version and is
  /// invalidated by the normal ticket binding when HEAD or path changes.
  static void declareTask(
    AgentSession session,
    String acceptanceCriteria, {
    String source = 'declared',
    String? taskId,
  }) {
    final trimmed = acceptanceCriteria.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(
        acceptanceCriteria,
        'acceptanceCriteria',
        'must not be empty',
      );
    }
    final scope = _TaskScope(
      acceptanceCriteria: trimmed,
      source: source,
      taskId: taskId?.trim().isEmpty == false ? taskId!.trim() : null,
    );
    _declared[session] = scope;
    _declaredLoaded[session] = true;
    final file = _taskFileFor(session);
    final payload = jsonEncode({
      'format': 1,
      'sessionId': session.sessionId,
      'acceptanceCriteria': _clip(_redact(trimmed), maxFieldChars),
      'source': source,
      if (scope.taskId != null) 'taskId': scope.taskId,
      'worktree': DeliveryWorktree.resolve(session.cwd).toJson(),
      'declaredAt': _now(),
    });
    _writeAtomicText(file, '$payload\n');
  }

  /// Clears a declaration made by [declareTask]; the goal, if any, remains.
  static void clearDeclaredTask(AgentSession session) {
    _declared[session] = null;
    _declaredLoaded[session] = true;
    try {
      final file = File(_taskFileFor(session));
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // A missing declaration is the same as a cleared one.
    }
  }

  static String _taskFileFor(AgentSession session) => p.join(
    session.paths.projectDir(session.cwd),
    '${session.sessionId}.delivery-task.json',
  );

  static _TaskScope? _loadDeclared(AgentSession session) {
    if (_declaredLoaded[session] == true) return _declared[session];
    _declaredLoaded[session] = true;
    try {
      final file = File(_taskFileFor(session));
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      final map = decoded.cast<String, Object?>();
      if (map['format'] != 1 ||
          asText(map['sessionId']) != session.sessionId) {
        return null;
      }
      final ac = asText(map['acceptanceCriteria'])?.trim();
      if (ac == null || ac.isEmpty) return null;
      final scope = _TaskScope(
        acceptanceCriteria: ac,
        source: asText(map['source']) ?? 'declared',
        taskId: asText(map['taskId']),
      );
      _declared[session] = scope;
      return scope;
    } on Object {
      // A corrupt declaration degrades to no declared task; the edit gate
      // then treats the task as ordinary rather than trusting stale text.
      return null;
    }
  }

  /// The explicit delivery AC of [session], if the task has one.
  ///
  /// A host-declared task always counts and survives restarts. A `/goal`
  /// counts when it states a concrete delivery/acceptance outcome (tests
  /// passing, a returned value, a must/acceptance condition), not for simple
  /// progress goals or vague one-liners: those ordinary tasks must not grow a
  /// ticket or force extra evidence work.
  static _TaskScope? _activeScope(AgentSession session) {
    final declared = _declared[session] ?? _loadDeclared(session);
    if (declared != null && declared.acceptanceCriteria.trim().isNotEmpty) {
      final bound = _boundTaskId[session];
      if (declared.taskId == null &&
          bound != null &&
          bound.isNotEmpty) {
        return _TaskScope(
          acceptanceCriteria: declared.acceptanceCriteria,
          source: declared.source,
          taskId: bound,
        );
      }
      return declared;
    }
    final goal = session.goal?.trim();
    if (goal != null && goal.isNotEmpty && _isDeliveryAc(goal)) {
      final bound = _boundTaskId[session];
      return _TaskScope(
        acceptanceCriteria: goal,
        source: 'user-goal',
        taskId: bound == null || bound.isEmpty ? null : bound,
      );
    }
    return null;
  }

  static bool _isDeliveryAc(String text) => RegExp(
    r'\b(acceptance|criteria|AC|must|should|tests?|passing|passes?|fail(?:s|ed|ing)?|build|compiles?|returns?|contains?|equals?|verify|verified|verification|fix|fixes|bug|issue|feature|implement|refactor|add|change|update|improve|better|support)\b|验收|必须|通过|测试|返回|包含|等于|报错|失败|断言|修复|实现|添加|增加|修改|重构|优化|改进|缺陷|功能',
    caseSensitive: false,
  ).hasMatch(text);

  static bool hasActiveTask(AgentSession session) =>
      _activeScope(session) != null;

  /// Binds the session's goal ticket to its AC1 delivery task id so events
  /// and evidence references can be checked against the task rather than
  /// deciding a phase on their own.
  static void bindTaskId(AgentSession session, String? taskId) {
    final trimmed = taskId?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _boundTaskId[session] = '';
    } else {
      _boundTaskId[session] = trimmed;
    }
  }

  /// Opens (or returns the cached) ticket for [session] at the current
  /// worktree binding. Returns null when the task has no explicit AC.
  static Future<DeliveryLedger?> forSession(
    AgentSession session, {
    String? cwd,
    bool fresh = false,
  }) async {
    final scope = _activeScope(session);
    if (scope == null) return null;
    final binding = DeliveryWorktree.resolve(cwd ?? session.mainRun.cwd);
    final cached = _ledgers[session];
    if (!fresh && cached != null) {
      final ledger = await cached;
      ledger._ensureCurrent(binding, scope);
      ledger._refreshIfChanged();
      return ledger;
    }
    final future = _open(session, binding, scope);
    _ledgers[session] = future;
    return future;
  }

  /// Opens the ticket under an explicit binding/AC (used by tests and by
  /// host integrations that already resolved them).
  static Future<DeliveryLedger> open({
    required AgentSession session,
    required AgentRun run,
    String? cwd,
    String? acceptanceCriteria,
    String taskSource = 'declared',
    bool fresh = false,
  }) async {
    final scope = acceptanceCriteria == null
        ? (_activeScope(session) ??
              (throw StateError('No delivery acceptance criterion is active.')))
        : _TaskScope(
            acceptanceCriteria: acceptanceCriteria.trim(),
            source: taskSource,
          );
    final binding = DeliveryWorktree.resolve(cwd ?? run.cwd);
    final cached = _ledgers[session];
    if (!fresh && cached != null) {
      final ledger = await cached;
      ledger._ensureCurrent(binding, scope);
      ledger._refreshIfChanged();
      return ledger;
    }
    final future = _open(session, binding, scope);
    _ledgers[session] = future;
    return future;
  }

  static Future<DeliveryLedger> _open(
    AgentSession session,
    DeliveryWorktree binding,
    _TaskScope scope,
  ) async {
    final file = _fileFor(session);
    final ledger = DeliveryLedger._(session, file, binding, scope);
    ledger._loadFromDisk();
    return ledger;
  }

  static String _fileFor(AgentSession session) => p.join(
    session.paths.projectDir(session.cwd),
    '${session.sessionId}.delivery-ledger.jsonl',
  );

  /// The file a session's ticket is kept in.
  static String fileFor(AgentSession session) => _fileFor(session);

  /// The file a host-declared task (`declareTask`) is kept in.
  static String taskFileFor(AgentSession session) => _taskFileFor(session);

  /// The atomic text write shared with host declarations.
  static void _writeAtomicText(String path, String text) {
    final target = File(path);
    target.parent.createSync(recursive: true);
    final tmp = File('$path.tmp.$pid.${_tmpCounter++}');
    tmp.writeAsStringSync(text, flush: true);
    try {
      tmp.renameSync(path);
    } on FileSystemException {
      if (target.existsSync()) target.deleteSync();
      tmp.renameSync(path);
    }
  }

  void _ensureCurrent(DeliveryWorktree now, _TaskScope scope) {
    if (!binding.sameAs(now)) {
      invalidated = true;
      invalidatedReason =
          'worktree or version changed: ticket was ${binding.root}@${binding.version}, '
          'now ${now.root}@${now.version}';
      _events = [];
      _exemptionCount = 0;
      _changedFileIndex = [];
      _activeEvidence = null;
      _activeEvidenceId = null;
      _evidenceInvalid = true;
      binding = now;
    }
    if (_scope.key != scope.key) {
      invalidated = true;
      invalidatedReason =
          invalidatedReason ?? 'the task acceptance criterion changed';
      _events = [];
      _exemptionCount = 0;
      _changedFileIndex = [];
      _activeEvidence = null;
      _activeEvidenceId = null;
      _evidenceInvalid = true;
      _scope = scope;
    }
  }

  // --- Loading, corruption recovery and atomic writes --------------------------

  void _refreshIfChanged() {
    final stat = File(file).statSync();
    final stamp = stat.type == FileSystemEntityType.notFound
        ? ''
        : '${stat.modified.microsecondsSinceEpoch}:${stat.size}';
    if (!_loaded || stamp != _stamp) _loadFromDisk();
  }

  void _loadFromDisk() {
    _loaded = true;
    degraded = false;
    issues.clear();
    _events = [];
    _exemptionCount = 0;
    _changedFileIndex = [];
    _activeEvidence = null;
    _activeEvidenceId = null;
    _createdAt = null;
    _evidenceInvalid = false;
    final main = File(file);
    final stat = main.statSync();
    _stamp = stat.type == FileSystemEntityType.notFound
        ? ''
        : '${stat.modified.microsecondsSinceEpoch}:${stat.size}';
    if (stat.type == FileSystemEntityType.notFound) return;

    final mainParsed = _parseFile(main);
    _Parsed? chosen;
    if (mainParsed.meta != null && mainParsed.corruptLines == 0) {
      chosen = mainParsed;
    } else if (mainParsed.meta != null) {
      // Salvage the valid lines of the main file; it is only degraded if
      // any line could not be read.
      chosen = mainParsed;
      degraded = true;
      issues.add(
        '${mainParsed.corruptLines} corrupted line(s) skipped in main ledger',
      );
    } else {
      // Main unreadable: fall back to the last complete backup.
      final backup = File('$file.bak');
      if (backup.existsSync()) {
        final backupParsed = _parseFile(backup);
        if (backupParsed.meta != null) {
          chosen = backupParsed;
          degraded = true;
          issues.add('main ledger was unreadable; recovered from backup');
          if (mainParsed.corruptLines > 0 || mainParsed.meta == null) {
            issues.add(
              'main ledger had ${mainParsed.corruptLines} corrupt line(s)',
            );
          }
        }
      }
      if (chosen == null) {
        degraded = true;
        issues.add(
          mainParsed.corruptLines > 0
              ? 'ledger file was corrupted (${mainParsed.corruptLines} corrupt '
                    'line(s)); started with no evidence'
              : 'ledger file had no readable metadata; started with no evidence',
        );
        return;
      }
    }

    final meta = asMap(chosen.meta);
    if (meta['format'] != 1 || asText(meta['sessionId']) != session.sessionId) {
      degraded = true;
      issues.add('ledger metadata does not match this session; ignored');
      return;
    }
    final storedWorktree = asMap(meta['worktree']);
    final storedBinding = DeliveryWorktree(
      root: '${storedWorktree['root'] ?? ''}',
      version: '${storedWorktree['version'] ?? ''}',
    );
    if (!storedBinding.sameAs(binding)) {
      invalidated = true;
      invalidatedReason =
          'old ticket bound to ${storedBinding.root}@${storedBinding.version} '
          'cannot be evidence for ${binding.root}@${binding.version}';
      issues.add(invalidatedReason!);
      _evidenceInvalid = true;
      return;
    }
    final storedTask = asMap(meta['task']);
    final storedKey = asText(storedTask['taskKey']);
    if (storedKey != _scope.key) {
      invalidated = true;
      invalidatedReason =
          'old ticket for another acceptance criterion cannot be evidence '
          'for this task';
      issues.add(invalidatedReason!);
      _evidenceInvalid = true;
      return;
    }
    _createdAt = DateTime.tryParse('${meta['createdAt'] ?? ''}');
    _events = _sanitizeEvents(chosen.events);
    final countedExemptions = _events
        .where((event) => event['kind'] == 'exemption')
        .length;
    final metaExemptions = asInt(meta['exemptionCount']) ?? 0;
    _exemptionCount = metaExemptions > countedExemptions
        ? metaExemptions
        : countedExemptions;
    _changedFileIndex = [
      for (final path in asList(meta['changedFiles']))
        if (path is String && path.isNotEmpty) path,
    ];
    for (final event in _events) {
      if (event['kind'] != 'change') continue;
      final path = asText(asMap(event['data'])['path']);
      if (path != null && !_changedFileIndex.contains(path)) {
        _changedFileIndex.add(path);
      }
    }
    final fromMeta = meta['activeEvidence'];
    if (fromMeta is Map) {
      _activeEvidence = asMap(fromMeta);
      _activeEvidenceId = asText(meta['activeEvidenceId']);
    }
    for (final event in _events) {
      if (event['kind'] == 'evidence') {
        final data = asMap(event['data']);
        if (data['pack'] is Map) {
          _activeEvidence = asMap(data['pack']);
          _activeEvidenceId = asText(event['id']);
        }
      }
    }
  }

  _Parsed _parseFile(File source) {
    String text;
    try {
      text = utf8.decode(source.readAsBytesSync(), allowMalformed: true);
    } on FileSystemException {
      return const _Parsed();
    }
    Map<String, Object?>? meta;
    final events = <Map<String, Object?>>[];
    var corrupt = 0;
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is! Map) {
          corrupt++;
          continue;
        }
        final map = decoded.cast<String, Object?>();
        switch (map['type']) {
          case 'meta':
            if (meta == null && map['format'] == 1) {
              meta = map;
            } else if (meta == null) {
              corrupt++;
            }
          case 'event':
            if (map['kind'] is String && map['id'] is String) {
              events.add(map);
            } else {
              corrupt++;
            }
          default:
            corrupt++;
        }
      } on Object {
        corrupt++;
      }
    }
    return _Parsed(meta: meta, events: events, corruptLines: corrupt);
  }

  List<Map<String, Object?>> _sanitizeEvents(List<Map<String, Object?>> raw) {
    final out = <Map<String, Object?>>[];
    for (final event in raw) {
      final kind = asText(event['kind']);
      final id = asText(event['id']);
      if (kind == null || id == null) continue;
      out.add({
        'type': 'event',
        'id': id,
        'kind': kind,
        'at': asText(event['at']) ?? _now(),
        'data': _boundData(asMap(event['data'])),
      });
    }
    return _trimEvents(out);
  }

  Map<String, Object?> _boundData(Map<String, Object?> data) {
    Object? bound(Object? value, [int depth = 0]) {
      if (value is String) {
        return _clip(_redact(value), maxFieldChars);
      }
      if (value is num || value is bool || value == null) return value;
      if (depth > 4) return _clip(_redact('$value'), maxTextChars);
      if (value is List) {
        return [
          for (final item in value.take(maxPackItems)) bound(item, depth + 1),
        ];
      }
      if (value is Map) {
        return {
          for (final MapEntry(:key, :value) in value.entries)
            key: bound(value, depth + 1),
        };
      }
      return _clip(_redact('$value'), maxTextChars);
    }

    return {
      for (final MapEntry(:key, :value) in data.entries) key: bound(value),
    };
  }

  /// Keeps the ticket bounded without dropping its essential delivery
  /// records first: low-value events (decisions, risks) are evicted before
  /// verifications/changes/exemptions/evidence. The changed-file index is
  /// also persisted in metadata, so it never depends on surviving events.
  List<Map<String, Object?>> _trimToLimits(
    List<Map<String, Object?>> events, {
    required int maxCount,
    required int maxBytesLimit,
  }) {
    final list = [...events];
    int byteSize() => utf8.encode(list.map(jsonEncode).join('\n')).length;
    while (list.length > maxCount ||
        (list.length > 1 && byteSize() > maxBytesLimit)) {
      // Keep the newest event of every kind (so a fresh verification /
      // decision / risk / evidence / change is never evicted by an older
      // pile of another kind), and keep all exemptions; evict the oldest
      // remaining event instead.
      final latestByKind = <String, int>{};
      for (var i = 0; i < list.length; i++) {
        final kind = asText(list[i]['kind']) ?? '';
        latestByKind[kind] = i;
      }
      final protected = <int>{
        for (final index in latestByKind.values) index,
        for (var i = 0; i < list.length; i++)
          if (list[i]['kind'] == 'exemption') i,
      };
      int? drop;
      for (var i = 0; i < list.length; i++) {
        if (!protected.contains(i)) {
          drop = i;
          break;
        }
      }
      if (drop == null) {
        if (list.length <= 1) break;
        drop = 0;
      }
      list.removeAt(drop);
    }
    return list;
  }

  List<Map<String, Object?>> _trimEvents(List<Map<String, Object?>> events) =>
      _trimToLimits(
        events,
        maxCount: maxEvents,
        maxBytesLimit: maxFileBytes - 16384,
      );

  /// Appends [newEvents] atomically: lock the sidecar, read the latest file
  /// (so concurrent tickets never lose one another's events), merge, bound,
  /// write a temp file and rename it over the ledger.
  Future<void> _appendEvents(
    List<Map<String, Object?>> newEvents, {
    bool persistEvidence = false,
  }) async {
    final incoming = _sanitizeEvents(newEvents);
    _withLock(() {
      final main = File(file);
      final parsed = main.existsSync() ? _parseFile(main) : const _Parsed();
      var existing = <Map<String, Object?>>[];
      var keepMeta = false;
      var active = _activeEvidence;
      var activeId = _activeEvidenceId;
      var created = _createdAt;
      var exemptionCount = 0;
      var changedIndex = <String>[];
      if (parsed.meta != null && parsed.corruptLines == 0) {
        final meta = asMap(parsed.meta);
        final storedWorktree = asMap(meta['worktree']);
        final storedTask = asMap(meta['task']);
        final sameBinding = DeliveryWorktree(
          root: '${storedWorktree['root'] ?? ''}',
          version: '${storedWorktree['version'] ?? ''}',
        ).sameAs(binding);
        final sameTask = asText(storedTask['taskKey']) == _scope.key;
        final sameSession =
            meta['format'] == 1 &&
            asText(meta['sessionId']) == session.sessionId;
        if (sameBinding && sameTask && sameSession && !invalidated) {
          existing = _sanitizeEvents(parsed.events);
          keepMeta = true;
          created = DateTime.tryParse('${meta['createdAt'] ?? ''}') ?? created;
          final fromMeta = asInt(meta['exemptionCount']) ?? 0;
          final fromEvents = existing
              .where((event) => event['kind'] == 'exemption')
              .length;
          exemptionCount = fromMeta > fromEvents ? fromMeta : fromEvents;
          changedIndex = [
            for (final path in asList(meta['changedFiles']))
              if (path is String && path.isNotEmpty) path,
          ];
          for (final event in existing) {
            if (event['kind'] != 'change') continue;
            final path = asText(asMap(event['data'])['path']);
            if (path != null && !changedIndex.contains(path)) {
              changedIndex.add(path);
            }
          }
          final metaPack = meta['activeEvidence'];
          if (metaPack is Map) {
            active = asMap(metaPack);
            activeId = asText(meta['activeEvidenceId']);
          }
        }
      }
      exemptionCount += incoming
          .where((event) => event['kind'] == 'exemption')
          .length;
      for (final event in incoming) {
        if (event['kind'] != 'change') continue;
        final path = asText(asMap(event['data'])['path']);
        if (path != null && !changedIndex.contains(path)) {
          changedIndex.add(path);
        }
      }
      if (changedIndex.length > 200) {
        changedIndex = changedIndex.sublist(changedIndex.length - 200);
      }
      final all = _trimEvents([...existing, ...incoming]);
      for (final event in incoming) {
        if (event['kind'] == 'evidence') {
          final pack = asMap(asMap(event['data'])['pack']);
          if (pack.isNotEmpty) {
            active = _boundedPack(pack);
            activeId = asText(event['id']);
            persistEvidence = true;
          }
        }
      }
      if (!keepMeta && !persistEvidence && existing.isEmpty) {
        // Writes into a ticket whose old metadata was invalidated still
        // start a fresh current ticket below.
      }
      created ??= DateTime.now().toUtc();
      final meta = <String, Object?>{
        'type': 'meta',
        'format': 1,
        'sessionId': session.sessionId,
        'ticketId': ticketId,
        'task': {
          'acceptanceCriteria': _clip(
            _redact(_scope.acceptanceCriteria),
            maxFieldChars,
          ),
          'source': _scope.source,
          'taskKey': _scope.key,
          if (_scope.taskId != null) 'taskId': _scope.taskId,
        },
        'worktree': binding.toJson(),
        'exemptionCount': exemptionCount,
        'changedFiles': changedIndex,
        'createdAt': created.toUtc().toIso8601String(),
        'updatedAt': _now(),
        if (active != null) ...{
          'activeEvidence': _boundedPack(active),
          'activeEvidenceId': ?activeId,
        },
      };
      final lines = [
        jsonEncode(meta),
        for (final event in all) jsonEncode(event),
      ];
      final content = '${lines.join('\n')}\n';
      final bytes = utf8.encode(content);
      final bounded = bytes.length <= maxFileBytes
          ? content
          : _fitBounded(meta, all);
      if (main.existsSync() &&
          parsed.meta != null &&
          parsed.corruptLines == 0) {
        _atomicWriteBytes('$file.bak', main.readAsBytesSync());
      }
      _atomicWriteBytes(file, utf8.encode(bounded));
      _events = all;
      _activeEvidence ??= active;
      _activeEvidence = active;
      _activeEvidenceId = activeId;
      _createdAt = created;
      _exemptionCount = exemptionCount;
      _changedFileIndex = changedIndex;
      if (persistEvidence) _evidenceInvalid = false;
      invalidated = false;
      invalidatedReason = null;
      final stat = File(file).statSync();
      _stamp = stat.type == FileSystemEntityType.notFound
          ? ''
          : '${stat.modified.microsecondsSinceEpoch}:${stat.size}';
    });
  }

  String _fitBounded(
    Map<String, Object?> meta,
    List<Map<String, Object?>> events,
  ) {
    final metaLine = jsonEncode(meta);
    final metaBytes = utf8.encode('$metaLine\n').length;
    final budget = maxFileBytes - metaBytes - 1;
    var list = _trimToLimits(
      events,
      maxCount: maxEvents,
      maxBytesLimit: budget < 0 ? 0 : budget,
    );
    var out = '${[
      metaLine,
      for (final event in list) jsonEncode(event),
    ].join('\n')}\n';
    if (utf8.encode(out).length > maxFileBytes) {
      // The pack itself is bounded so this is only a defensive last resort:
      // keep a valid metadata line alone rather than writing broken JSON.
      out = '$metaLine\n';
      list = const [];
    }
    _events = list;
    return out;
  }

  Map<String, Object?> _boundedPack(Map<String, Object?> pack) {
    Object? bound(Object? value, int depth) {
      if (value is String) return _clip(_redact(value), maxFieldChars);
      if (value is num || value is bool || value == null) return value;
      if (depth >= 4) return _clip(_redact('$value'), maxTextChars);
      if (value is List) {
        return [
          for (final item in value.take(maxPackItems)) bound(item, depth + 1),
        ];
      }
      if (value is Map) {
        return {
          for (final MapEntry(:key, :value) in value.entries)
            key: bound(value, depth + 1),
        };
      }
      return _clip(_redact('$value'), maxTextChars);
    }

    final out = <String, Object?>{
      for (final MapEntry(:key, :value) in pack.entries) key: bound(value, 0),
    };
    // Keep one pack bounded well under the ledger file cap: shorten long
    // string items and drop trailing list items until it fits.
    const maxPackBytes = 96 * 1024;
    var guard = 0;
    while (utf8.encode(jsonEncode(out)).length > maxPackBytes &&
        guard++ < 200) {
      var changed = false;
      for (final key in out.keys.toList()) {
        final value = out[key];
        if (value is List) {
          if (value.isNotEmpty) {
            final last = value.last;
            if (last is String && last.length > 80) {
              value[value.length - 1] = _clip(last, (last.length * 3) ~/ 4);
              changed = true;
            } else if (value.length > 1) {
              value.removeLast();
              changed = true;
            }
          }
        } else if (value is String && value.length > 120) {
          out[key] = _clip(value, (value.length * 3) ~/ 4);
          changed = true;
        }
      }
      if (!changed) break;
    }
    return out;
  }

  T _withLock<T>(T Function() body) {
    File lockFile() => File('$file.lock');
    lockFile().parent.createSync(recursive: true);
    final raf = lockFile().openSync(mode: FileMode.append);
    try {
      // Blocking exclusive lock: a non-blocking FileLock.exclusive throws,
      // and swallowing that let concurrent processes overwrite each other's
      // appended events. Failing to lock must fail the append, not proceed
      // unlocked.
      raf.lockSync(FileLock.blockingExclusive);
      return body();
    } finally {
      try {
        raf.unlockSync();
      } on Object {
        // Ignore unlock failures; closing the handle releases the lock.
      }
      raf.closeSync();
    }
  }

  static int _tmpCounter = 0;

  void _atomicWriteBytes(String path, List<int> bytes) {
    final target = File(path);
    target.parent.createSync(recursive: true);
    final tmp = File('$path.tmp.$pid.${_tmpCounter++}');
    tmp.writeAsBytesSync(bytes, flush: true);
    try {
      tmp.renameSync(path);
    } on FileSystemException {
      if (target.existsSync()) target.deleteSync();
      tmp.renameSync(path);
    }
  }

  // --- Gate --------------------------------------------------------------------

  /// Evaluates whether one mutating Edit/Write may proceed. Inactive when
  /// the task has no explicit delivery AC. When active, accepts a valid
  /// evidence pack, reuses an existing current pack, or accepts a bounded
  /// auditable exemption; otherwise returns a concrete gap.
  static Future<DeliveryGateResult> beforeMutation({
    required AgentSession session,
    required AgentRun run,
    required String toolUseId,
    required String toolName,
    required String path,
    required Map<String, Object?> input,
    String? cwd,
  }) async {
    final ledger = await forSession(session, cwd: cwd);
    if (ledger == null) {
      return const DeliveryGateResult.allowed(null);
    }
    final stateProblem = DeliveryTaskStore.forSession(
      session,
    ).legacyGateProblem(session, ledger.taskAcceptanceCriteria);
    if (stateProblem != null) {
      return DeliveryGateResult.rejected(
        'Delivery state gate closed: $stateProblem. Re-declare, migrate or '
        'clear the task consistently before mutating files.',
      );
    }
    return ledger._beforeMutation(
      run: run,
      toolUseId: toolUseId,
      toolName: toolName,
      path: path,
      input: input,
      cwd: cwd ?? run.cwd,
    );
  }

  Future<DeliveryGateResult> _beforeMutation({
    required AgentRun run,
    required String toolUseId,
    required String toolName,
    required String path,
    required Map<String, Object?> input,
    required String cwd,
  }) async {
    // A new worktree/version or AC invalidates old evidence at once.
    final now = DeliveryWorktree.resolve(cwd);
    _ensureCurrent(now, _scope);
    _refreshIfChanged();

    if (input['exemption'] != null) {
      final parsed = _parseExemption(input['exemption']);
      if (parsed.error != null) {
        return DeliveryGateResult.rejected(
          'Delivery evidence exemption rejected: ${parsed.error!}\n'
          'Use a bounded exemption (`kind`: "trivial" or '
          '"userAuthorizedMechanical", a specific `reason`, and '
          '`authorization` for the latter), or include a structured '
          '`evidence` pack in this Edit/Write call.',
        );
      }
      if (parsed.kind == 'trivial' &&
          !_trivialChangeScale(toolName, input, path)) {
        return DeliveryGateResult.rejected(
          'Delivery evidence exemption rejected: a trivial exemption only '
          'covers a small concrete edit (at most 6 changed lines / 600 '
          'characters); include a structured evidence pack instead.',
        );
      }
      if (parsed.kind == 'userAuthorizedMechanical' &&
          !_authorizationFromUser(
            parsed.authorization ?? '',
          )) {
        return DeliveryGateResult.rejected(
          'Delivery evidence exemption rejected: userAuthorizedMechanical '
          'authorization must quote the user\'s actual words from this '
          'conversation; a model-authored authorization is not user '
          'authority. Include a structured evidence pack instead.',
        );
      }
      final used = _exemptionCount;
      if (used >= maxExemptions) {
        return DeliveryGateResult.rejected(
          'Delivery evidence exemption limit reached ($maxExemptions per '
          'task): include a structured `evidence` pack in this call instead.',
        );
      }
      final id = _newEventId();
      final event = _event('exemption', id, {
        'tool': toolName,
        'toolUseId': toolUseId,
        'path': _relativePath(path),
        'kind': parsed.kind,
        'reason': parsed.reason,
        if (parsed.authorization != null) 'authorization': parsed.authorization,
        'inputDigest': _canonicalDigest(input),
        'boundedCount': used + 1,
        'limit': maxExemptions,
      });
      await _appendEvents([event]);
      return DeliveryGateResult.allowed(
        DeliveryMutation._(this, toolName, toolUseId, exemptionId: id),
      );
    }

    final rawEvidence = input['evidence'];
    if (rawEvidence != null) {
      if (rawEvidence is! Map) {
        return DeliveryGateResult.rejected(
          'Delivery evidence pack rejected: `evidence` must be an object with '
          'userFacts, toolObservations, modelAssumptions, unknowns, '
          'codeLocations, baseline, impact and plan. Include it in the same '
          'Edit/Write call, or use an exemption for a trivial/authorized '
          'mechanical edit.',
        );
      }
      final checked = _validatePack(
        rawEvidence.cast<String, Object?>(),
        run: run,
        cwd: cwd,
      );
      if (checked.gaps.isNotEmpty) {
        return DeliveryGateResult.rejected(
          'Delivery evidence pack has gaps:\n'
          '- ${checked.gaps.join('\n- ')}\n'
          'Fix these and include the structured `evidence` object in this '
          'Edit/Write call. Genuinely unavailable items can be recorded as '
          '`unknowns` with a reason, and model inferences belong in '
          '`modelAssumptions`, not `toolObservations`. For a trivial or '
          'user-authorized mechanical edit, give a bounded `exemption`.',
        );
      }
      final id = _newEventId();
      final pack = checked.pack!;
      final events = <Map<String, Object?>>[
        _event('evidence', id, {'taskKey': _scope.key, 'pack': pack.json}),
        _event('decision', _newEventId(), {
          'summary': _decisionSummary(pack),
          'plan': pack.json['plan'],
          'evidenceId': id,
          'tool': toolName,
          'path': _relativePath(path),
        }),
      ];
      await _appendEvents(events, persistEvidence: true);
      return DeliveryGateResult.allowed(
        DeliveryMutation._(this, toolName, toolUseId, evidenceId: id),
      );
    }

    if (hasValidEvidence) {
      return DeliveryGateResult.allowed(
        DeliveryMutation._(this, toolName, toolUseId),
      );
    }
    final stale = invalidatedReason;
    return DeliveryGateResult.rejected(
      'This task has an explicit delivery AC, but there is no valid evidence '
      'pack for the current worktree/task'
      '${stale == null ? '' : ' ($stale)'}.\n'
      'Before the first Edit/Write, include an `evidence` object in this '
      'same call with: userFacts, toolObservations (each backed by a Read '
      'call in this run), modelAssumptions, unknowns, codeLocations, '
      'baseline, impact and plan. No extra API call is needed. If this is '
      'a trivial edit or a mechanical edit the user explicitly authorized, '
      'include a bounded `exemption` object with kind, a specific reason, '
      'and authorization for mechanical edits.',
    );
  }

  Future<void> _recordChange(
    DeliveryMutation mutation, {
    required String path,
    required String? beforeContent,
    required String afterContent,
  }) async {
    final now = DeliveryWorktree.resolve(binding.root);
    _ensureCurrent(now, _scope);
    final relative = _relativePath(path);
    final abs = p.normalize(p.absolute(path));
    final rel = p.relative(abs, from: binding.root);
    final outside = rel.startsWith('..') || p.isAbsolute(rel);
    final id = _newEventId();
    final change = _event('change', id, {
      'path': relative,
      'absolutePath': path,
      'tool': mutation._tool,
      'toolUseId': mutation._toolUseId,
      if (mutation.evidenceId != null) 'evidenceId': mutation.evidenceId,
      if (mutation.exemptionId != null) 'exemptionId': mutation.exemptionId,
      'beforeDigest': _digestOrAbsent(beforeContent),
      'afterDigest': _digest(afterContent),
      'beforeBytes': beforeContent == null
          ? null
          : utf8.encode(beforeContent).length,
      'afterBytes': utf8.encode(afterContent).length,
      if (outside) 'outsideWorktree': true,
    });
    final events = <Map<String, Object?>>[change];
    if (outside) {
      events.add(
        _event('risk', _newEventId(), {
          'unresolved': true,
          'text': 'changed file outside the bound worktree: ${_redact(path)}',
          'changeId': id,
        }),
      );
    }
    await _appendEvents(events);
  }

  /// Records a verification command and a reference to its raw result.
  /// Only the reference, command, exit code and a bounded summary are
  /// stored; result bodies stay in the session's own tool records.
  Future<void> recordVerification({
    required String command,
    required int exitCode,
    required String resultRef,
    bool baseline = false,
    String? summary,
  }) async {
    final cmd = command.trim();
    final ref = resultRef.trim();
    if (cmd.isEmpty) {
      throw ArgumentError.value(command, 'command', 'must not be empty');
    }
    if (ref.isEmpty) {
      throw ArgumentError.value(resultRef, 'resultRef', 'must not be empty');
    }
    _refreshIfChanged();
    final id = _newEventId();
    await _appendEvents([
      _event('verification', id, {
        'command': cmd,
        'exitCode': exitCode,
        'resultRef': ref,
        'baseline': baseline,
        if (summary != null && summary.trim().isNotEmpty)
          'summary': summary.trim(),
      }),
    ]);
  }

  /// Appends a decision to the ticket.
  Future<void> recordDecision(String summary) async {
    final text = summary.trim();
    if (text.isEmpty) return;
    _refreshIfChanged();
    await _appendEvents([
      _event('decision', _newEventId(), {'summary': text}),
    ]);
  }

  /// Appends an unresolved (or resolved) risk.
  Future<void> recordRisk(
    String risk, {
    bool unresolved = true,
    String? ref,
  }) async {
    final text = risk.trim();
    if (text.isEmpty) return;
    _refreshIfChanged();
    await _appendEvents([
      _event('risk', _newEventId(), {
        'unresolved': unresolved,
        'text': text,
        if (ref != null && ref.trim().isNotEmpty) 'ref': ref.trim(),
      }),
    ]);
  }

  /// Host helper: records verification against the session's active task,
  /// doing nothing (and creating no file) when there is no explicit AC.
  static Future<bool> recordVerificationFor(
    AgentSession session, {
    required String command,
    required int exitCode,
    required String resultRef,
    bool baseline = false,
    String? summary,
    String? cwd,
  }) async {
    final ledger = await forSession(session, cwd: cwd);
    if (ledger == null) return false;
    await ledger.recordVerification(
      command: command,
      exitCode: exitCode,
      resultRef: resultRef,
      baseline: baseline,
      summary: summary,
    );
    return true;
  }

  /// Host helper: records a risk against the active task.
  static Future<bool> recordRiskFor(
    AgentSession session,
    String risk, {
    bool unresolved = true,
    String? ref,
    String? cwd,
  }) async {
    final ledger = await forSession(session, cwd: cwd);
    if (ledger == null) return false;
    await ledger.recordRisk(risk, unresolved: unresolved, ref: ref);
    return true;
  }

  // --- Evidence validation -----------------------------------------------------

  _PackCheck _validatePack(
    Map<String, Object?> raw, {
    required AgentRun run,
    required String cwd,
  }) {
    final gaps = <String>[];
    const requiredKeys = [
      'userFacts',
      'toolObservations',
      'modelAssumptions',
      'unknowns',
      'codeLocations',
      'baseline',
      'impact',
      'plan',
    ];
    for (final key in requiredKeys) {
      if (!raw.containsKey(key) || raw[key] == null) {
        gaps.add(
          '$key is required (use an empty list only where genuinely none; '
          'unknowns must still be stated explicitly)',
        );
      }
    }
    if (raw.containsKey('acceptanceCriteria')) {
      final ac = raw['acceptanceCriteria'];
      if (ac is! String || ac.trim().isEmpty) {
        gaps.add('acceptanceCriteria must be a non-empty string when given');
      } else {
        final normTask = _normalizeAc(_scope.acceptanceCriteria);
        final normPack = _normalizeAc(ac);
        if (!normPack.contains(normTask)) {
          gaps.add(
            'acceptanceCriteria in the evidence pack does not match the '
            'user-set AC: keep the user\'s AC verbatim (you may add detail '
            'after it, but cannot rewrite or narrow it)',
          );
        }
      }
    }

    final userFacts = _readList(raw['userFacts'], 'userFacts', gaps);
    if (userFacts.isEmpty && !gaps.any((g) => g.startsWith('userFacts'))) {
      gaps.add('userFacts must state at least one fact the user gave');
    }

    final unknowns = _readList(raw['unknowns'], 'unknowns', gaps);
    final assumptions = _readList(
      raw['modelAssumptions'],
      'modelAssumptions',
      gaps,
    );

    final observations = _readObservations(
      raw['toolObservations'],
      run: run,
      cwd: cwd,
      gaps: gaps,
    );

    final codeLocations = _readCodeLocations(
      raw['codeLocations'],
      run: run,
      cwd: cwd,
      gaps: gaps,
    );
    if (codeLocations.isEmpty &&
        !gaps.any((g) => g.startsWith('codeLocations'))) {
      gaps.add(
        'codeLocations must name at least one relevant file/location (or the '
        'target path of a new file)',
      );
    }

    final baseline = _readBaseline(
      raw['baseline'],
      run: run,
      cwd: cwd,
      gaps: gaps,
    );

    final impact = _readList(raw['impact'], 'impact', gaps);
    if (impact.isEmpty && !gaps.any((g) => g.startsWith('impact'))) {
      gaps.add('impact must state the affected files/areas');
    }
    final plan = _readList(raw['plan'], 'plan', gaps);
    if (plan.isEmpty && !gaps.any((g) => g.startsWith('plan'))) {
      gaps.add('plan must state the intended changes');
    }

    if (observations.isEmpty &&
        !gaps.any((g) => g.startsWith('toolObservations')) &&
        unknowns.isEmpty) {
      gaps.add(
        'toolObservations is empty and no unknown explains why: call Read '
        'first and cite it, or record why no tool observation is possible as '
        'an unknown',
      );
    }

    final vague = _vagueAcReason(_scope.acceptanceCriteria);
    if (vague != null) {
      final acknowledged = unknowns.any(
        (text) => RegExp(
          r'acceptance|验收|\bAC\b|ambigu|含糊|歧义|interpret|assum|假设',
          caseSensitive: false,
        ).hasMatch(text),
      );
      if (!acknowledged) {
        gaps.add(
          'the user acceptance criterion is vague ($vague): record the '
          'ambiguity and the interpretation/assumption you are proceeding '
          'with in unknowns (start it with "AC ambiguity: ..."), or ask the '
          'user; do not silently assume a concrete outcome',
        );
      }
    }

    if (gaps.isNotEmpty) return _PackCheck(gaps: gaps, pack: null);

    final pack = <String, Object?>{
      'acceptanceCriteria': _scope.acceptanceCriteria,
      'userFacts': userFacts,
      'toolObservations': observations,
      'modelAssumptions': assumptions,
      'unknowns': unknowns,
      'codeLocations': codeLocations,
      'baseline': baseline,
      'impact': impact,
      'plan': plan,
      'recordedAt': _now(),
    };
    final normalized = _boundedPack(pack);
    final id = _newEventId();
    final bound = _boundedPack(normalized);
    return _PackCheck(gaps: const [], pack: DeliveryEvidencePack._(bound, id));
  }

  List<String> _readList(Object? value, String field, List<String> gaps) {
    if (value == null) return const [];
    final items = <String>[];
    if (value is String) {
      final text = value.trim();
      if (text.isNotEmpty) items.add(_clip(text, maxFieldChars));
    } else if (value is List) {
      for (final (i, raw) in value.indexed) {
        if (raw is! String || raw.trim().isEmpty) {
          gaps.add('$field[$i] must be a non-empty string');
          continue;
        }
        if (i >= maxPackItems) {
          gaps.add('$field has more than $maxPackItems items; keep it bounded');
          break;
        }
        items.add(_clip(raw.trim(), maxFieldChars));
      }
    } else {
      gaps.add('$field must be a list of strings');
      return const [];
    }
    return items;
  }

  List<Map<String, Object?>> _readObservations(
    Object? raw, {
    required AgentRun run,
    required String cwd,
    required List<String> gaps,
  }) {
    if (raw == null) return const [];
    if (raw is! List) {
      gaps.add('toolObservations must be a list of objects');
      return const [];
    }
    final out = <Map<String, Object?>>[];
    for (final (i, item) in raw.indexed) {
      if (i >= maxPackItems) {
        gaps.add(
          'toolObservations has more than $maxPackItems items; keep it bounded',
        );
        break;
      }
      if (item is! Map) {
        gaps.add(
          'toolObservations[$i] must be an object with path and optional '
          'toolUseId/lines/summary (a bare claim is an assumption, not a '
          'tool observation)',
        );
        continue;
      }
      final map = item.cast<String, Object?>();
      final rawPath = asText(map['path']) ?? asText(map['file_path']);
      if (rawPath == null) {
        gaps.add('toolObservations[$i] needs a non-empty path');
        continue;
      }
      final abs = session.permissions.absolute(rawPath, cwd);
      final record = run.readFiles[abs];
      if (record == null || record.shownBy == null) {
        gaps.add(
          'toolObservations[$i] cites $rawPath, but no Read tool observation '
          'backs it in this run; call Read first, or record this as a '
          'modelAssumption/unknown',
        );
        continue;
      }
      final citedId = asText(map['toolUseId']) ?? asText(map['tool_use_id']);
      if (citedId != null && !record.wasShownBy(citedId)) {
        gaps.add(
          'toolObservations[$i] cites toolUseId $citedId for $rawPath, but '
          'the Read observation there has toolUseId ${record.shownBy}'
          '${record.shownByAliases.isEmpty ? '' : ' (shared with ${record.shownByAliases.join(', ')})'}',
        );
        continue;
      }
      out.add({
        'source': 'toolObservation',
        'path': _relativePath(abs),
        'toolUseId': citedId ?? record.shownBy,
        if (citedId != null && citedId != record.shownBy)
          'originToolUseId': record.shownBy,
        'digest': record.contentDigest,
        if (record.observedAt != null)
          'observedAt': record.observedAt!.toUtc().toIso8601String(),
        if (record.offset != null) 'offset': record.offset,
        if (record.limit != null) 'limit': record.limit,
        if (map['lines'] != null) 'lines': map['lines'],
        if (map['summary'] != null) 'summary': map['summary'],
      });
    }
    return out;
  }

  List<Map<String, Object?>> _readCodeLocations(
    Object? raw, {
    required AgentRun run,
    required String cwd,
    required List<String> gaps,
  }) {
    if (raw == null) return const [];
    if (raw is! List) {
      gaps.add('codeLocations must be a list of objects with path');
      return const [];
    }
    const sources = {
      'userFact',
      'toolObservation',
      'modelAssumption',
      'unknown',
    };
    final out = <Map<String, Object?>>[];
    for (final (i, item) in raw.indexed) {
      if (i >= maxPackItems) {
        gaps.add(
          'codeLocations has more than $maxPackItems items; keep it bounded',
        );
        break;
      }
      if (item is! Map) {
        gaps.add(
          'codeLocations[$i] must be an object with path and source '
          '(userFact/toolObservation/modelAssumption/unknown)',
        );
        continue;
      }
      final map = item.cast<String, Object?>();
      final rawPath = asText(map['path']) ?? asText(map['file_path']);
      if (rawPath == null) {
        gaps.add('codeLocations[$i] needs a non-empty path');
        continue;
      }
      final source = asText(map['source']) ?? 'modelAssumption';
      if (!sources.contains(source)) {
        gaps.add(
          'codeLocations[$i].source must be one of '
          '${sources.join(', ')}',
        );
        continue;
      }
      final abs = session.permissions.absolute(rawPath, cwd);
      Map<String, Object?> normalized = {
        'source': source,
        'path': _relativePath(abs),
        if (map['line'] != null) 'line': map['line'],
        if (map['note'] != null) 'note': map['note'],
      };
      if (source == 'toolObservation') {
        final record = run.readFiles[abs];
        if (record == null || record.shownBy == null) {
          gaps.add(
            'codeLocations[$i] claims $rawPath as a toolObservation, but no '
            'Read observation backs it; read the file or label it '
            'modelAssumption/unknown',
          );
          continue;
        }
        final citedId =
            asText(map['toolUseId']) ?? asText(map['tool_use_id']);
        if (citedId != null && !record.wasShownBy(citedId)) {
          gaps.add(
            'codeLocations[$i] cites toolUseId $citedId for $rawPath, but '
            'the Read observation there has toolUseId ${record.shownBy}',
          );
          continue;
        }
        normalized = {
          ...normalized,
          'toolUseId': citedId ?? record.shownBy,
          if (citedId != null && citedId != record.shownBy)
            'originToolUseId': record.shownBy,
          'digest': record.contentDigest,
        };
      }
      out.add(normalized);
    }
    return out;
  }

  Map<String, Object?>? _readBaseline(
    Object? raw, {
    required AgentRun run,
    required String cwd,
    required List<String> gaps,
  }) {
    if (raw == null) {
      if (!gaps.any((g) => g.startsWith('baseline'))) {
        gaps.add(
          'baseline must be an object with status '
          '(failing/passing/unknown/none) and evidence; null is not a baseline',
        );
      }
      return null;
    }
    if (raw is! Map) {
      gaps.add(
        'baseline must be an object with status '
        '(failing/passing/unknown/none) and evidence',
      );
      return null;
    }
    final map = raw.cast<String, Object?>();
    final status = (asText(map['status']) ?? '').toLowerCase();
    const statuses = {'failing', 'passing', 'unknown', 'none'};
    if (!statuses.contains(status)) {
      gaps.add(
        'baseline.status must be one of failing, passing, unknown, none',
      );
      return null;
    }
    final summary =
        asText(map['summary']) ?? asText(map['reason']) ?? asText(map['note']);
    if (status == 'failing' || status == 'passing') {
      final command = asText(map['command'])?.trim();
      final resultRef = asText(map['resultRef']) ?? asText(map['result_ref']);
      String? refProblem;
      if (command == null || command.isEmpty) {
        gaps.add(
          'baseline.status $status needs the command that reproduced it',
        );
      }
      if (resultRef == null || resultRef.trim().isEmpty) {
        gaps.add(
          'baseline.status $status needs a raw result reference (resultRef) '
          'from a tool result or recorded verification',
        );
      } else if (command != null && command.isNotEmpty) {
        refProblem = _baselineRefProblem(
          resultRef.trim(),
          command,
          status,
        );
        if (refProblem != null) {
          gaps.add(
            'baseline.resultRef "$resultRef" $refProblem; cite a recorded '
            'Bash result or ledger verification with the same command and '
            'status, or mark the baseline unknown with a reason',
          );
        }
      }
      if (gaps.any((g) => g.startsWith('baseline'))) return null;
      return {
        'status': status,
        'command': command,
        'resultRef': resultRef,
        'summary': ?summary,
      };
    }
    if (summary == null) {
      gaps.add(
        'baseline.status $status needs a summary/reason saying why it is not '
        'established',
      );
      return null;
    }
    return {'status': status, 'summary': summary};
  }

  /// Why [ref] cannot back a baseline of [status] for [command], or null
  /// when it is a matching recorded Bash result (or ledger verification).
  String? _baselineRefProblem(String ref, String command, String status) {
    if (ref.length < 3) {
      return 'is too short to be a tool result reference';
    }
    final calls = recordedToolCalls(session.store.chain);
    final matchingCalls = [
      for (final call in calls)
        if (call.id == ref) call,
    ];
    if (matchingCalls.isNotEmpty) {
      final call = matchingCalls.last;
      if (call.name != 'Bash') {
        return 'is a ${call.name} result, not a recorded Bash test run';
      }
      if (call.command.trim() != command.trim()) {
        return 'is a Bash result for "${call.command.trim()}", not "$command"';
      }
      if (status == 'failing' &&
          (call.exitCode == 0 ||
              (call.exitCode == null && !call.isError && !call.result.containsKey('timedOut')))) {
        return 'does not record a failing exit code/result';
      }
      if (status == 'passing' && call.exitCode != 0) {
        return 'does not record a passing exit code';
      }
      return null;
    }
    for (final event in _events) {
      if (event['kind'] != 'verification') continue;
      final data = asMap(event['data']);
      if (asText(data['resultRef']) != ref) continue;
      final recordedCommand = asText(data['command'])?.trim() ?? '';
      if (recordedCommand != command.trim()) {
        return 'is a recorded verification for "$recordedCommand", not '
            '"$command"';
      }
      final exitCode = asInt(data['exitCode']);
      if (status == 'failing' && (exitCode == null || exitCode == 0)) {
        return 'does not record a failing exit code';
      }
      if (status == 'passing' && exitCode != 0) {
        return 'does not record a passing exit code';
      }
      return null;
    }
    return 'is not in this session\'s recorded Bash results or ledger '
        'verifications';
  }

  static String? _vagueAcReason(String ac) {
    final text = ac.trim();
    if (text.isEmpty) return 'empty';
    if (text.length < 5) return 'too short to be verifiable';
    if (RegExp(
      r'\b(tbd|todo|n/?a|fix it|make it better|asap|whatever)\b',
      caseSensitive: false,
    ).hasMatch(text)) {
      return 'placeholder or vague phrase';
    }
    if (RegExp(
      r'^(tbd|todo|n/a|待定|随便|看着办|尽快|优化|修复|改进|处理一下|改一下|弄一下)[\s.!。]*$',
      caseSensitive: false,
    ).hasMatch(text)) {
      return 'no observable outcome';
    }
    final concrete = RegExp(
      r'(test|tests|pass|passes|fail|fails|fail(?:ed|ing)?|return|returns|'
      r'exit|build|compile|contains?|equals?|match|新增|测试|通过|失败|返回|'
      r'包含|等于|支持|输出|显示|报错|至少|最多|不应|不再|必须|\d|`|/[\w.-]+|'
      r'\b[\w-]+\.(dart|ts|js|py|md|json|ya?ml|sh)\b)',
      caseSensitive: false,
    );
    if (!concrete.hasMatch(text)) {
      return 'no concrete, checkable outcome';
    }
    return null;
  }

  static String _normalizeAc(String text) =>
      text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  // --- Exemption parsing -------------------------------------------------------

  /// Whether [authorization] appears in the user's own prompt text (not a
  /// model-authored paraphrase or internal system reminder).
  bool _authorizationFromUser(String authorization) {
    final quote = _normalizeAc(authorization);
    if (quote.length < 4) return false;
    try {
      for (final entry in session.store.prompts) {
        final content = asMap(entry['message'])['content'];
        final parts = <String>[];
        if (content is String) {
          parts.add(content);
        } else {
          for (final raw in asList(content)) {
            final block = asMap(raw);
            if (block['type'] == 'text') parts.add('${block['text'] ?? ''}');
          }
        }
        if (_normalizeAc(parts.join(' ')).contains(quote)) return true;
      }
    } on Object {
      return false;
    }
    return false;
  }

  bool _trivialChangeScale(
    String toolName,
    Map<String, Object?> input,
    String path,
  ) {
    String before;
    String after;
    switch (toolName) {
      case 'Edit':
        before = asString(input['old_string']) ?? '';
        after = asString(input['new_string']) ?? '';
      case 'Write':
        final file = File(path);
        before = file.existsSync() ? file.readAsStringSync() : '';
        after = asString(input['content']) ?? '';
      default:
        return false;
    }
    int nonemptyLines(String text) => text
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .length;
    final lines = nonemptyLines(before) > nonemptyLines(after)
        ? nonemptyLines(before)
        : nonemptyLines(after);
    final chars = before.length > after.length ? before.length : after.length;
    if (lines == 0 && chars == 0) return false;
    return lines <= 6 && chars <= 600;
  }

  bool _auditableExemptionText(String text, {int minLength = 12}) {
    final cleaned = text.replaceAll(RegExp(r'[\s.!。;；,，]+'), ' ').trim();
    if (cleaned.length < minLength) return false;
    if (!RegExp(r'[A-Za-z\u4e00-\u9fff]').hasMatch(cleaned)) return false;
    final lower = cleaned.toLowerCase();
    const generic = {
      'trivial',
      'mechanical',
      'ok',
      'yes',
      'small',
      'simple',
      'user authorized',
      'user said so',
      'user asked',
      'because it is',
      'just because',
      'as is',
      'make it better',
      'make it work',
      'make it nicer',
      'please make it better',
      'whatever',
      'anything',
      'misc',
      '做得更好',
      '改得更好',
      '琐碎',
      '机械',
      '小修改',
      '简单',
      '用户授权',
      '用户要求',
      '授权',
    };
    if (generic.contains(lower)) return false;
    if (RegExp(
      r'^(because|since|just|it\s+is|it\s+was|as\s+is|whatever|anything|misc)\b',
      caseSensitive: false,
    ).hasMatch(lower)) {
      return false;
    }
    const stop = {
      'because',
      'since',
      'just',
      'it',
      'is',
      'was',
      'are',
      'the',
      'a',
      'an',
      'as',
      'so',
      'and',
      'or',
      'to',
      'in',
      'on',
      'for',
      'of',
      'with',
      'this',
      'that',
      'some',
      'thing',
      'stuff',
      'reason',
      'why',
      'change',
      'edit',
      'fix',
      'update',
      'modify',
      'small',
      'simple',
      'trivial',
      'mechanical',
      'ok',
      'yes',
      'user',
      'authorized',
      'asked',
      'said',
      'please',
      'do',
      'here',
      'there',
      'only',
      'one',
      'make',
      'made',
      'better',
      'more',
      'good',
      'nice',
      'improve',
      'improved',
      'quick',
      'easy',
      'properly',
    };
    final tokens = [
      for (final match
          in RegExp(r'[A-Za-z]{2,}|[\u4e00-\u9fff]+').allMatches(cleaned))
        match.group(0)!.toLowerCase(),
    ].where((token) => !stop.contains(token)).toList();
    if (tokens.isEmpty) return false;
    final ascii = tokens
        .where((token) => RegExp(r'^[a-z]').hasMatch(token))
        .toList();
    final cjk = tokens
        .where((token) => !RegExp(r'^[a-z]').hasMatch(token))
        .join();
    if (ascii.length >= 2) return true;
    if (cjk.length >= 4) return true;
    return tokens.length >= 2 && tokens.join().length >= 8;
  }

  _ExemptionCheck _parseExemption(Object? raw) {
    if (raw is! Map) {
      return const _ExemptionCheck(error: 'exemption must be an object');
    }
    final map = raw.cast<String, Object?>();
    final kind = asText(map['kind']);
    if (kind != 'trivial' && kind != 'userAuthorizedMechanical') {
      return const _ExemptionCheck(
        error: 'kind must be "trivial" or "userAuthorizedMechanical"',
      );
    }
    final reason = asText(map['reason']);
    if (reason == null) {
      return const _ExemptionCheck(
        error: 'reason is required; an empty exemption is not auditable',
      );
    }
    if (!_auditableExemptionText(reason)) {
      return const _ExemptionCheck(
        error:
            'reason is too short, generic or filler; state the concrete '
            'trivial change or the exact mechanical edit authorized',
      );
    }
    String? authorization;
    if (kind == 'userAuthorizedMechanical') {
      authorization = asText(map['authorization']);
      if (authorization == null || !_auditableExemptionText(authorization)) {
        return const _ExemptionCheck(
          error:
              'userAuthorizedMechanical needs a specific authorization '
              'stating what the user explicitly authorized',
        );
      }
    }
    // The path of the edit is recorded in the exemption event too, so the
    // waiver stays tied to the concrete change it was granted for.
    return _ExemptionCheck(
      kind: kind,
      reason: _clip(reason, maxTextChars),
      authorization: authorization == null
          ? null
          : _clip(authorization, maxTextChars),
    );
  }

  // --- Small helpers -----------------------------------------------------------

  String _decisionSummary(DeliveryEvidencePack pack) {
    final plan = pack.json['plan'];
    final text = plan is List
        ? plan.whereType<Object?>().map((e) => '$e').join('; ')
        : '$plan';
    return _clip(text, maxTextChars);
  }

  String _relativePath(String rawPath) {
    final abs = p.normalize(p.absolute(rawPath));
    final rel = p.relative(abs, from: binding.root);
    if (rel.startsWith('..') || p.isAbsolute(rel)) return abs;
    return rel;
  }

  Map<String, Object?> _event(
    String kind,
    String id,
    Map<String, Object?> data,
  ) => {
    'type': 'event',
    'id': id,
    'kind': kind,
    'at': _now(),
    'data': {
      if (_scope.taskId != null) 'taskId': _scope.taskId,
      ...data,
    },
  };

  static String _newEventId() => 'evt_${randomId(12)}';

  static String _now() => DateTime.now().toUtc().toIso8601String();

  static String _digest(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  static String _canonicalDigest(Object? value) {
    Object? normalize(Object? item) {
      if (item is Map) {
        final keys = [for (final key in item.keys) '$key']..sort();
        return {for (final key in keys) key: normalize(item[key])};
      }
      if (item is List) return [for (final entry in item) normalize(entry)];
      return item;
    }

    return _digest(jsonEncode(normalize(value)));
  }

  static String _digestOrAbsent(String? content) =>
      content == null ? 'absent' : _digest(content);
}

class DeliveryEvidenceGap implements Exception {
  const DeliveryEvidenceGap(this.gaps);

  final List<String> gaps;

  @override
  String toString() => gaps.join('; ');
}

class _Parsed {
  const _Parsed({this.meta, this.events = const [], this.corruptLines = 0});

  final Map<String, Object?>? meta;
  final List<Map<String, Object?>> events;
  final int corruptLines;
}

class _PackCheck {
  const _PackCheck({required this.gaps, required this.pack});

  final List<String> gaps;
  final DeliveryEvidencePack? pack;
}

class _ExemptionCheck {
  const _ExemptionCheck({
    this.kind,
    this.reason,
    this.authorization,
    this.error,
  });

  final String? kind;
  final String? reason;
  final String? authorization;
  final String? error;
}

// --- Text utilities ------------------------------------------------------------

String _clip(String text, int max) {
  if (text.length <= max) return text;
  if (max <= 1) return '…';
  return '${text.substring(0, max - 1)}…';
}

/// Secrets never enter the ledger: known key shapes and `key=value` forms
/// are redacted before anything is persisted or kept in memory.
String _redact(String text) {
  var out = text.replaceAllMapped(
    RegExp(
      r'-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----',
    ),
    (_) => '[redacted-private-key]',
  );
  out = out.replaceAll(
    RegExp(r'\b(?:AKIA|ASIA)[0-9A-Z]{16}\b'),
    '[redacted-secret]',
  );
  out = out.replaceAll(
    RegExp(r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{10,})\b'),
    '[redacted-secret]',
  );
  out = out.replaceAll(
    RegExp(r'\bAIza[0-9A-Za-z_-]{20,}\b'),
    '[redacted-secret]',
  );
  out = out.replaceAll(
    RegExp(r'\bsk-[A-Za-z0-9_-]{8,}\b'),
    '[redacted-secret]',
  );
  out = out.replaceAllMapped(
    RegExp(r'\bBearer\s+[A-Za-z0-9._~+/=-]{8,}', caseSensitive: false),
    (_) => 'Bearer [redacted]',
  );
  out = out.replaceAllMapped(
    RegExp(
      r'\b(api[_-]?key|auth[_-]?token|access[_-]?token|password|secret|token)\b(\s*[:=]\s*)([\x22\x27]?)([^\s\x22\x27,;]{4,})',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}${match.group(2)}${match.group(3)}[redacted]',
  );
  return out;
}

// --- Worktree version helpers --------------------------------------------------

String _canonicalPath(String path) {
  final absolute = p.normalize(p.absolute(path));
  try {
    final dir = Directory(absolute);
    if (dir.existsSync()) return dir.resolveSymbolicLinksSync();
  } on FileSystemException {
    // Use the normalized path.
  }
  return absolute;
}

({String top, String dir})? _findGit(String start) {
  var current = Directory(start);
  // If given a file path, start at its folder.
  if (FileSystemEntity.isFileSync(current.path)) {
    current = current.parent;
  }
  while (true) {
    final dotGit = p.join(current.path, '.git');
    final type = FileSystemEntity.typeSync(dotGit);
    if (type == FileSystemEntityType.directory) {
      return (top: current.path, dir: dotGit);
    }
    if (type == FileSystemEntityType.file) {
      try {
        final text = File(dotGit).readAsStringSync();
        final match = RegExp(
          r'^\s*gitdir:\s*(.+?)\s*$',
          multiLine: true,
        ).firstMatch(text);
        if (match != null) {
          final raw = match.group(1)!;
          final resolved = p.isAbsolute(raw)
              ? raw
              : p.normalize(p.join(current.path, raw));
          return (top: current.path, dir: resolved);
        }
      } on FileSystemException {
        // Ignore and treat as no git.
      }
    }
    final parent = current.parent;
    if (parent.path == current.path) return null;
    current = parent;
  }
}

String _readHead(String gitDir) {
  final headFile = File(p.join(gitDir, 'HEAD'));
  if (!headFile.existsSync()) return 'unknown';
  final head = headFile.readAsStringSync().trim();
  if (!head.startsWith('ref: ')) {
    return head.isEmpty ? 'unknown' : head;
  }
  final ref = head.substring(5).trim();
  final refFile = File(p.join(gitDir, ref));
  if (refFile.existsSync()) {
    final sha = refFile.readAsStringSync().trim();
    if (sha.isNotEmpty) return sha;
  }
  final packed = File(p.join(gitDir, 'packed-refs'));
  if (packed.existsSync()) {
    for (final line in packed.readAsLinesSync()) {
      if (line.startsWith('#') || line.trim().isEmpty) continue;
      final parts = line.split(' ');
      if (parts.length >= 2 && parts[1].trim() == ref) {
        return parts[0].trim();
      }
    }
  }
  return 'ref:$ref';
}

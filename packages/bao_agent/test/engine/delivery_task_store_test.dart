import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:bao_agent/src/engine/delivery_ledger.dart';
import 'package:bao_agent/src/engine/delivery_state.dart';
import 'package:bao_agent/src/engine/goal_state_store.dart';
import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/hooks/hooks.dart' show HookEvent, HookResult;
import 'package:bao_agent/src/util/json.dart' show asMap;
import 'package:bao_agent/src/tools/edit_tools.dart';
import 'package:bao_agent/src/tools/read_tool.dart';
import 'package:bao_agent/src/tools/tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

const _ac = 'a.txt must contain world and tests pass';
const _goalAc = 'Fix greeting so it returns the value 2 and tests pass';
const _packageJson = '{"scripts":{"test":"node -e \\"process.exit(0)\\""}}';

DeliveryWorktree _wt([String version = 'git:abc']) =>
    DeliveryWorktree(root: '/tmp/worktree', version: version);

DeliveryBaseline _baseline({
  DeliveryBaselineStatus status = DeliveryBaselineStatus.established,
  List<String> issues = const [],
  bool truncated = false,
  Map<String, String> files = const {'a.txt': 'digest-a'},
}) => DeliveryBaseline(
  status: status,
  source: 'test',
  capturedAt: '2026-12-16T00:00:00.000Z',
  worktree: _wt(),
  files: files,
  manifestDigest: manifestDigestFor(files),
  truncated: truncated,
  issues: issues,
);

DeliveryEvidenceRef _ref(
  String id, {
  String kind = 'note',
  String ref = 'value',
  DeliveryActor actor = DeliveryActor.mainAgent,
}) => DeliveryEvidenceRef(
  id: id,
  kind: kind,
  ref: ref,
  actor: actor,
  recordedAt: '2026-12-16T00:00:00.000Z',
);

Matcher _throwsTask(String code) => throwsA(
  isA<DeliveryTaskError>().having((error) => error.code, 'code', code),
);

DeliveryTaskWriteResult _create(
  DeliveryTaskStore store, {
  String ac = _ac,
  String key = 'create-1',
  String? taskId = 'task-1',
  DeliveryActor actor = DeliveryActor.host,
  DeliveryBaseline? baseline,
  String userWords = 'please implement the delivery task',
  List<String> dependencies = const [],
  List<DeliveryEvidenceRef> evidenceRefs = const [],
  DeliveryBudget? repair,
  DeliveryBudget? deploy,
}) => store.createTask(
  acceptanceCriteria: ac,
  userWords: userWords,
  idempotencyKey: key,
  actor: actor,
  taskId: taskId,
  dependencies: dependencies,
  baseline: baseline ?? _baseline(),
  repairBudget: repair,
  deployBudget: deploy,
  evidenceRefs: evidenceRefs,
  origin: 'host_declared',
);

DeliveryTask _toVerify(DeliveryTaskStore store, String taskId) {
  store.transition(
    taskId: taskId,
    to: DeliveryPhase.running,
    actor: DeliveryActor.mainAgent,
  );
  return store
      .transition(
        taskId: taskId,
        to: DeliveryPhase.verify,
        actor: DeliveryActor.mainAgent,
      )
      .task;
}

void _compactToSnapshot(DeliveryTaskStore store) {
  _create(store, taskId: 'task-main');
  store.transition(
    taskId: 'task-main',
    to: DeliveryPhase.running,
    actor: DeliveryActor.host,
    idempotencyKey: 'before-snapshot',
  );
  for (var i = 0; i < maxDeliveryStateEvents + 10; i++) {
    _create(
      store,
      key: 'bulk-$i',
      taskId: 'bulk-$i',
      ac: 'bulk acceptance criterion $i must pass',
    );
  }
}

String _rewriteSnapshotLine(
  String file,
  String Function(Map<String, Object?> snapshot) edit,
) {
  final raw = File(file).readAsStringSync();
  final lines = raw
      .split('\n')
      .where((line) => line.trim().isNotEmpty)
      .map((line) => (jsonDecode(line) as Map).cast<String, Object?>())
      .toList();
  final rewritten = <String>[
    for (final line in lines)
      line['type'] == 'snapshot' ? edit(line) : jsonEncode(line),
  ];
  final out = '${rewritten.join('\n')}\n';
  File(file).writeAsStringSync(out, flush: true);
  return out;
}

String _corruptSnapshotJson(String file, String garbage) {
  final raw = File(file).readAsStringSync();
  final lines = raw
      .split('\n')
      .where((line) => line.trim().isNotEmpty)
      .map((line) => (jsonDecode(line) as Map).cast<String, Object?>())
      .toList();
  final out = '${[
    for (final line in lines)
      line['type'] == 'snapshot' ? garbage : jsonEncode(line),
  ].join('\n')}\n';
  File(file).writeAsStringSync(out, flush: true);
  return out;
}

class _MetVerifier implements GoalVerifierPort {
  @override
  Future<VerifierVerdict> verify(
    String condition,
    String evidence, {
    CancelToken? cancel,
  }) async => const VerifierVerdict(VerdictKind.met, reason: 'checked files');
}

Future<ProcessResult> _runChild(List<String> args) => Process.run(
  'dart',
  [
    'run',
    p.join(
      Directory.current.path,
      'test',
      'support',
      'delivery_state_writer_child.dart',
    ),
    ...args,
  ],
  workingDirectory: Directory.current.path,
  environment: {
    ...Platform.environment,
    'PUB_CACHE': Platform.environment['PUB_CACHE'] ?? '',
  },
).timeout(const Duration(seconds: 120));

ToolContext _ctx(Harness h, String id) => ToolContext(
  session: h.engine.session,
  run: h.engine.session.mainRun,
  toolUseId: id,
  cancel: CancelToken(),
);

Future<HookResult> _checkGoal(AgentEngine engine) {
  final hook = engine.session.hooks.sessionHooks.firstWhere(
    (h) => h.source == 'sessionHook' && h.event == HookEvent.stop,
  );
  return hook.evaluate!(const {}, CancelToken());
}

Map<String, Object?> _pack(String path, String ac) => {
  'acceptanceCriteria': ac,
  'userFacts': ['The user asked: $ac'],
  'toolObservations': [
    {'path': path, 'toolUseId': 'toolu_read', 'summary': 'Read the file'},
  ],
  'modelAssumptions': ['Changing the file satisfies the goal'],
  'unknowns': <String>[],
  'codeLocations': [
    {'path': path, 'line': 1, 'source': 'modelAssumption'},
  ],
  'baseline': {'status': 'none', 'summary': 'no baseline failure reported'},
  'impact': [path],
  'plan': ['make the intended change'],
};

void _appendEdit(
  Harness h,
  String path,
  String oldText,
  String newText, {
  String id = 'toolu_edit',
}) {
  h.engine.session.store.append({
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Edit',
          'input': {
            'file_path': path,
            'old_string': oldText,
            'new_string': newText,
          },
        },
      ],
    },
  });
  h.engine.session.store.append({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': 'Changed'},
      ],
    },
    'toolUseResult': {
      'filePath': path,
      'oldString': oldText,
      'newString': newText,
      'originalFile': oldText,
    },
  });
}

void _appendBash(
  Harness h,
  String command,
  int exitCode,
  String output, {
  String id = 'toolu_bash',
}) {
  h.engine.session.store.append({
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Bash',
          'input': {'command': command},
        },
      ],
    },
  });
  h.engine.session.store.append({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': output},
      ],
    },
    'toolUseResult': {
      'stdout': output,
      'stderr': '',
      'exitCode': exitCode,
      'interrupted': false,
    },
  });
}

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('delivery_state_test_');
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } on Object {
      // Left for the system to clean.
    }
  });

  DeliveryTaskStore newStore([String name = 'state.jsonl']) =>
      DeliveryTaskStore.openFile(p.join(tmp.path, name), sessionId: 'session-1');

  group('delivery task persistence and fields', () {
    test('creates a host task with every first-class field and validates the '
        'event schema', () {
      final store = newStore();
      final created = _create(
        store,
        taskId: 'task-alpha',
        userWords: '用户原话：把 a.txt 改成 world 并让测试通过',
        dependencies: const ['task-dep'],
        evidenceRefs: [
          _ref('ref-1', kind: 'verification', ref: 'toolu_verify_1'),
        ],
        repair: const DeliveryBudget(limit: 3),
        deploy: const DeliveryBudget(limit: 2),
      );
      expect(created.duplicate, isFalse);
      final task = created.task;
      expect(task.taskId, 'task-alpha');
      expect(task.sessionId, 'session-1');
      expect(task.userWords, contains('用户原话'));
      expect(task.acceptanceCriteria, _ac);
      expect(task.dependencies, ['task-dep']);
      expect(task.worktree.root, '/tmp/worktree');
      expect(task.worktree.version, 'git:abc');
      expect(task.baseline.status, DeliveryBaselineStatus.established);
      expect(task.baseline.usable, isTrue);
      expect(task.phase, DeliveryPhase.ready);
      expect(
        DeliveryStateMachine.isLegal(
          DeliveryPhase.running,
          DeliveryPhase.verify,
        ),
        isTrue,
      );
      expect(
        DeliveryStateMachine.isLegal(DeliveryPhase.running, DeliveryPhase.done),
        isFalse,
      );
      expect(
        DeliveryStateMachine.actorAllowed(
          DeliveryActor.mainAgent,
          DeliveryPhase.running,
          DeliveryPhase.verify,
        ),
        isTrue,
      );
      expect(
        DeliveryStateMachine.actorAllowed(
          DeliveryActor.mainAgent,
          DeliveryPhase.verify,
          DeliveryPhase.accepted,
        ),
        isFalse,
      );
      expect(task.evidenceRefs.single.id, 'ref-1');
      expect(task.repairBudget.limit, 3);
      expect(task.deployBudget.limit, 2);
      expect(task.idempotencyKey, 'create-1');
      expect(task.cancelReason, isNull);
      expect(task.finalState, isNull);
      expect(task.lastSeq, 1);

      final reloaded = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).task('task-alpha');
      expect(reloaded, isNotNull);
      expect(reloaded!.acceptanceCriteria, _ac);
      expect(reloaded.userWords, contains('用户原话'));
      expect(reloaded.evidenceRefs.single.ref, 'toolu_verify_1');

      final lines = File(store.file)
          .readAsLinesSync()
          .where((line) => line.trim().isNotEmpty)
          .map((line) => jsonDecode(line) as Map<String, Object?>)
          .toList();
      expect(lines.first['type'], 'meta');
      expect(lines.first['schemaVersion'], deliveryTaskSchemaVersion);
      expect(lines.first['sessionId'], 'session-1');
      final event = lines[1];
      expect(event['type'], 'event');
      expect(event['schemaVersion'], deliveryTaskSchemaVersion);
      expect(event['seq'], 1);
      expect(event['kind'], 'created');
      expect(event['taskId'], 'task-alpha');
      expect(event['actor'], 'host');
      expect(event['id'], isA<String>());
      expect(event['data'], isA<Map>());
    });

    test('only host/system create; invalid phase, empty AC or bad id fail', () {
      final store = newStore();
      expect(
        () => _create(
          store,
          actor: DeliveryActor.mainAgent,
          taskId: null,
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
      expect(
        () => _create(store, taskId: 'bad id with spaces'),
        _throwsTask(DeliveryTaskErrorCode.invalidInput),
      );
      expect(
        () => _create(store, taskId: null, ac: '   '),
        _throwsTask(DeliveryTaskErrorCode.invalidInput),
      );
      expect(
        () => store.createTask(
          acceptanceCriteria: _ac,
          userWords: 'words',
          idempotencyKey: 'k',
          actor: DeliveryActor.host,
          baseline: _baseline(),
          initialPhase: DeliveryPhase.running,
        ),
        _throwsTask(DeliveryTaskErrorCode.invalidInput),
      );
    });
  });

  group('state machine transitions', () {
    test('legal path reaches done; illegal jumps and model self-completion '
        'are rejected', () {
      final store = newStore();
      _create(store);
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.done,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.illegalTransition),
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.done,
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.illegalTransition),
      );
      final running = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.mainAgent,
      );
      expect(running.task.phase, DeliveryPhase.running);
      // Model saying it is done is only allowed to reach verify, never
      // accepted/done directly.
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.illegalTransition),
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.done,
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.illegalTransition),
      );
      expect(
        store
            .transition(
              taskId: 'task-1',
              to: DeliveryPhase.waitingInput,
              actor: DeliveryActor.subAgent,
            )
            .task
            .phase,
        DeliveryPhase.waitingInput,
      );
      expect(
        store
            .transition(
              taskId: 'task-1',
              to: DeliveryPhase.running,
              actor: DeliveryActor.mainAgent,
            )
            .task
            .phase,
        DeliveryPhase.running,
      );
      expect(
        store
            .transition(
              taskId: 'task-1',
              to: DeliveryPhase.verify,
              actor: DeliveryActor.mainAgent,
            )
            .task
            .phase,
        DeliveryPhase.verify,
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.done,
          actor: DeliveryActor.verifier,
        ),
        _throwsTask(DeliveryTaskErrorCode.illegalTransition),
      );
      final accepted = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.accepted,
        actor: DeliveryActor.verifier,
        reason: 'independent verifier met',
        idempotencyKey: 'accept-1',
      );
      expect(accepted.task.phase, DeliveryPhase.accepted);
      expect(accepted.task.finalState, isNull);
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.done,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.illegalTransition),
      );
      expect(
        store
            .transition(
              taskId: 'task-1',
              to: DeliveryPhase.releaseReady,
              actor: DeliveryActor.host,
            )
            .task
            .phase,
        DeliveryPhase.releaseReady,
      );
      expect(
        store
            .transition(
              taskId: 'task-1',
              to: DeliveryPhase.deploying,
              actor: DeliveryActor.host,
            )
            .task
            .phase,
        DeliveryPhase.deploying,
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.done,
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
      final done = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.done,
        actor: DeliveryActor.host,
        reason: 'deployment verified',
      );
      expect(done.task.phase, DeliveryPhase.done);
      expect(done.task.finalState, 'done');
      expect(done.task.finalReason, 'deployment verified');
      expect(done.task.finalizedAt, isNotNull);
      for (final next in [
        DeliveryPhase.running,
        DeliveryPhase.failed,
        DeliveryPhase.cancelled,
      ]) {
        expect(
          () => store.transition(
            taskId: 'task-1',
            to: next,
            actor: DeliveryActor.host,
            reason: 'late transition after terminal',
            cancelReason: next == DeliveryPhase.cancelled
                ? 'late transition after terminal'
                : null,
          ),
          _throwsTask(DeliveryTaskErrorCode.taskTerminal),
        );
      }
      // A failed transition from any active phase is terminal too.
      _create(store, key: 'create-2', taskId: 'task-2');
      final failed = store.transition(
        taskId: 'task-2',
        to: DeliveryPhase.failed,
        actor: DeliveryActor.host,
        reason: 'repair budget exhausted',
      );
      expect(failed.task.phase, DeliveryPhase.failed);
      expect(failed.task.finalState, 'failed');
      expect(failed.task.finalReason, 'repair budget exhausted');
      expect(
        () => store.transition(
          taskId: 'task-2',
          to: DeliveryPhase.running,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.taskTerminal),
      );
    });

    test('missing baseline blocks acceptance fail-closed, while cancel still '
        'terminates', () {
      final store = newStore();
      _create(
        store,
        baseline: DeliveryBaseline.unavailable(
          source: 'legacy_declaration',
          issues: const ['legacy_baseline_unavailable'],
          worktreeRoot: '/tmp/worktree',
          worktreeVersion: 'git:abc',
        ),
      );
      _toVerify(store, 'task-1');
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.verifier,
        ),
        _throwsTask(DeliveryTaskErrorCode.baselineUnavailable),
      );
      expect(store.task('task-1')!.phase, DeliveryPhase.verify);
      expect(
        store.task('task-1')!.completionBlocker,
        'legacy_baseline_unavailable',
      );
      final cancelled = store.cancelTask(
        taskId: 'task-1',
        reason: 'host took over',
        actor: DeliveryActor.host,
      );
      expect(cancelled.task.phase, DeliveryPhase.cancelled);
    });
  });

  group('cancellation', () {
    test('records reason and final state; repeats idempotently; terminal '
        'rejects new transitions', () {
      final store = newStore();
      _create(store);
      expect(
        () => store.cancelTask(
          taskId: 'task-1',
          reason: '   ',
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.invalidInput),
      );
      expect(
        () => store.cancelTask(
          taskId: 'task-1',
          reason: 'model stopped',
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
      final cancelled = store.cancelTask(
        taskId: 'task-1',
        reason: 'user cancelled the task',
        actor: DeliveryActor.host,
        idempotencyKey: 'cancel-1',
      );
      expect(cancelled.duplicate, isFalse);
      expect(cancelled.task.phase, DeliveryPhase.cancelled);
      expect(cancelled.task.cancelReason, 'user cancelled the task');
      expect(cancelled.task.finalReason, 'user cancelled the task');
      expect(cancelled.task.finalState, 'cancelled');
      expect(cancelled.task.finalizedAt, isNotNull);
      final replay = store.cancelTask(
        taskId: 'task-1',
        reason: 'user cancelled the task',
        actor: DeliveryActor.host,
        idempotencyKey: 'cancel-1',
      );
      expect(replay.duplicate, isTrue);
      expect(replay.task.phase, DeliveryPhase.cancelled);
      expect(
        () => store.cancelTask(
          taskId: 'task-1',
          reason: 'a different reason',
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.taskTerminal),
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.running,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.taskTerminal),
      );
      final reloaded = DeliveryTaskStore.openFile(store.file).task('task-1')!;
      expect(reloaded.cancelReason, 'user cancelled the task');
      expect(reloaded.finalState, 'cancelled');
    });
  });

  group('idempotency and duplicate events', () {
    test('creation and transition idempotency keys replay without double '
        'writes; conflicting reuse is rejected', () {
      final store = newStore();
      final first = _create(store, taskId: 'task-1');
      final second = _create(store, taskId: null);
      expect(second.duplicate, isTrue);
      expect(second.task.taskId, first.task.taskId);
      expect(store.tasks, hasLength(1));
      expect(
        () => _create(
          store,
          ac: 'a different acceptance criterion must pass',
        ),
        _throwsTask(DeliveryTaskErrorCode.idempotencyConflict),
      );
      final eventCountAfterCreate = store.load().events.length;
      final moved = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'transition-1',
        eventId: 'evt-fixed-1',
      );
      expect(moved.duplicate, isFalse);
      expect(moved.task.phase, DeliveryPhase.running);
      final eventCount = store.load().events.length;
      expect(eventCount, eventCountAfterCreate + 1);
      final replay = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'transition-1',
        eventId: 'evt-fixed-1',
      );
      expect(replay.duplicate, isTrue);
      expect(replay.eventId, 'evt-fixed-1');
      expect(store.load().events.length, eventCount);
      final replayNoEventId = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'transition-1',
      );
      expect(replayNoEventId.duplicate, isTrue);
      expect(store.load().events.length, eventCount);
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.verify,
          actor: DeliveryActor.host,
          idempotencyKey: 'transition-1',
        ),
        _throwsTask(DeliveryTaskErrorCode.idempotencyConflict),
      );
      final byEvent = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.verify,
        actor: DeliveryActor.host,
        eventId: 'evt-fixed-2',
      );
      expect(byEvent.duplicate, isFalse);
      final eventReplay = store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.verify,
        actor: DeliveryActor.host,
        eventId: 'evt-fixed-2',
      );
      expect(eventReplay.duplicate, isTrue);
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.verifier,
          eventId: 'evt-fixed-2',
        ),
        _throwsTask(DeliveryTaskErrorCode.duplicateConflict),
      );
      // Survives a fresh store instance / restart.
      final reopened = DeliveryTaskStore.openFile(store.file);
      final afterRestart = reopened.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'transition-1',
      );
      expect(afterRestart.duplicate, isTrue);
      expect(afterRestart.task.phase, DeliveryPhase.verify);
    });

    test('evidence references dedupe by id and budget consumption is idempotent',
        () {
      final store = newStore();
      _create(
        store,
        repair: const DeliveryBudget(limit: 1),
        deploy: const DeliveryBudget(limit: 1),
      );
      final ref = _ref('ref-1', ref: 'first value');
      final added = store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [ref],
        actor: DeliveryActor.mainAgent,
        idempotencyKey: 'evidence-1',
      );
      expect(added.duplicate, isFalse);
      expect(added.task.evidenceRefs, hasLength(1));
      final replay = store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [ref],
        actor: DeliveryActor.mainAgent,
        idempotencyKey: 'evidence-1',
      );
      expect(replay.duplicate, isTrue);
      expect(replay.task.evidenceRefs, hasLength(1));
      final sameRef = store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [_ref('ref-1', ref: 'first value')],
        actor: DeliveryActor.mainAgent,
      );
      expect(sameRef.duplicate, isTrue);
      expect(sameRef.task.evidenceRefs, hasLength(1));
      expect(
        () => store.addEvidenceRefs(
          taskId: 'task-1',
          refs: [_ref('ref-1', ref: 'different value')],
          actor: DeliveryActor.mainAgent,
        ),
        _throwsTask(DeliveryTaskErrorCode.duplicateConflict),
      );
      final consumed = store.consumeBudget(
        taskId: 'task-1',
        kind: 'repair',
        actor: DeliveryActor.verifier,
        idempotencyKey: 'budget-1',
        reason: 'verifier requested rework',
      );
      expect(consumed.duplicate, isFalse);
      expect(consumed.task.repairBudget.used, 1);
      final budgetReplay = store.consumeBudget(
        taskId: 'task-1',
        kind: 'repair',
        actor: DeliveryActor.verifier,
        idempotencyKey: 'budget-1',
        reason: 'verifier requested rework',
      );
      expect(budgetReplay.duplicate, isTrue);
      expect(budgetReplay.task.repairBudget.used, 1);
      expect(
        () => store.consumeBudget(
          taskId: 'task-1',
          kind: 'repair',
          actor: DeliveryActor.verifier,
          idempotencyKey: 'budget-2',
        ),
        _throwsTask(DeliveryTaskErrorCode.budgetExhausted),
      );
      expect(
        () => store.consumeBudget(
          taskId: 'task-1',
          kind: 'repair',
          actor: DeliveryActor.mainAgent,
          idempotencyKey: 'budget-3',
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
      final deploy = store.consumeBudget(
        taskId: 'task-1',
        kind: 'deploy',
        actor: DeliveryActor.host,
        idempotencyKey: 'deploy-1',
      );
      expect(deploy.task.deployBudget.used, 1);
      expect(
        () => store.consumeBudget(
          taskId: 'task-1',
          kind: 'deploy',
          actor: DeliveryActor.host,
          idempotencyKey: 'deploy-2',
        ),
        _throwsTask(DeliveryTaskErrorCode.budgetExhausted),
      );
      expect(
        () => store.consumeBudget(
          taskId: 'task-1',
          kind: 'deploy',
          actor: DeliveryActor.verifier,
          idempotencyKey: 'deploy-3',
        ),
        _throwsTask(DeliveryTaskErrorCode.actorNotAllowed),
      );
    });

    test('no-op evidence calls still occupy supplied eventId and '
        'idempotencyKey and reject later conflicting reuse', () {
      final store = newStore();
      _create(store);
      final r1 = _ref('r1');
      store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [r1],
        actor: DeliveryActor.mainAgent,
      );
      final noop = store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [r1],
        actor: DeliveryActor.mainAgent,
        idempotencyKey: 'evkey',
        eventId: 'evtid',
      );
      expect(noop.duplicate, isTrue);
      expect(noop.eventId, 'evtid');
      expect(noop.task.evidenceRefs, hasLength(1));
      final repeat = store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [r1],
        actor: DeliveryActor.mainAgent,
        idempotencyKey: 'evkey',
        eventId: 'evtid',
      );
      expect(repeat.duplicate, isTrue);
      expect(repeat.task.evidenceRefs, hasLength(1));
      expect(
        () => store.addEvidenceRefs(
          taskId: 'task-1',
          refs: [_ref('r2')],
          actor: DeliveryActor.mainAgent,
          idempotencyKey: 'evkey',
        ),
        _throwsTask(DeliveryTaskErrorCode.idempotencyConflict),
      );
      expect(
        () => store.addEvidenceRefs(
          taskId: 'task-1',
          refs: [_ref('r3')],
          actor: DeliveryActor.mainAgent,
          eventId: 'evtid',
        ),
        _throwsTask(DeliveryTaskErrorCode.duplicateConflict),
      );
      final reopened = DeliveryTaskStore.openFile(store.file);
      expect(
        () => reopened.addEvidenceRefs(
          taskId: 'task-1',
          refs: [_ref('r2')],
          actor: DeliveryActor.mainAgent,
          idempotencyKey: 'evkey',
        ),
        _throwsTask(DeliveryTaskErrorCode.idempotencyConflict),
      );
      expect(
        () => reopened.addEvidenceRefs(
          taskId: 'task-1',
          refs: [_ref('r3')],
          actor: DeliveryActor.mainAgent,
          eventId: 'evtid',
        ),
        _throwsTask(DeliveryTaskErrorCode.duplicateConflict),
      );
      final added = reopened.addEvidenceRefs(
        taskId: 'task-1',
        refs: [_ref('r2')],
        actor: DeliveryActor.mainAgent,
      );
      expect(added.duplicate, isFalse);
      expect(added.task.evidenceRefs, hasLength(2));
    });
  });

  group('corruption, recovery and version compatibility', () {
    test('corrupt main falls back to backup, stays degraded, and blocks '
        'completion until the host replaces the sidecar', () {
      final store = newStore();
      _create(store);
      store.addEvidenceRefs(
        taskId: 'task-1',
        refs: [_ref('ref-1')],
        actor: DeliveryActor.host,
      );
      // Second write created .bak with the previously valid state.
      expect(File(store.backupFile).existsSync(), isTrue);
      File(
        store.file,
      ).writeAsStringSync('this is not json\nmore garbage\n', flush: true);
      final recovered = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      );
      final view = recovered.load();
      expect(view.degraded, isTrue);
      expect(view.untrusted, isFalse);
      expect(view.issues.join('\n'), contains('recovered from backup'));
      expect(view.tasks, contains('task-1'));
      // Drive from the recovered state to verify; acceptance must still fail
      // closed because the store is degraded.
      if (view.tasks['task-1']!.phase == DeliveryPhase.ready) {
        recovered.transition(
          taskId: 'task-1',
          to: DeliveryPhase.running,
          actor: DeliveryActor.host,
        );
      }
      recovered.transition(
        taskId: 'task-1',
        to: DeliveryPhase.verify,
        actor: DeliveryActor.host,
      );
      expect(recovered.task('task-1')!.phase, DeliveryPhase.verify);
      expect(
        () => recovered.transition(
          taskId: 'task-1',
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.verifier,
        ),
        _throwsTask(DeliveryTaskErrorCode.storeDegraded),
      );
      // Degraded survives a rewrite/load rather than being cleared silently.
      final reloaded = recovered.load();
      expect(reloaded.degraded, isTrue);
      expect(reloaded.tasks['task-1']!.phase, DeliveryPhase.verify);
    });

    test('salvages valid lines, dedupes identical repeated events and rejects '
        'conflicting duplicates', () {
      final store = newStore();
      _create(store);
      store.consumeBudget(
        taskId: 'task-1',
        kind: 'repair',
        actor: DeliveryActor.host,
        idempotencyKey: 'budget-1',
      );
      final rawLines = File(store.file)
          .readAsLinesSync()
          .where((line) => line.trim().isNotEmpty)
          .toList();
      // Append an identical duplicate budget event line.
      File(
        store.file,
      ).writeAsStringSync('${rawLines.join('\n')}\n${rawLines.last}\n');
      final deduped = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).load();
      expect(deduped.degraded, isFalse);
      expect(deduped.duplicateEvents, 1);
      expect(deduped.tasks['task-1']!.repairBudget.used, 1);

      // Add a corrupt line: valid events are salvaged, degraded is set.
      File(store.file).writeAsStringSync(
        '${rawLines.join('\n')}\nnot-json-line\n${rawLines.last}\n',
      );
      final salvaged = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).load();
      expect(salvaged.degraded, isTrue);
      expect(salvaged.tasks['task-1']!.repairBudget.used, 1);
      expect(salvaged.issues.join('\n'), contains('corrupt line'));

      // A conflicting duplicate event id is rejected and degrades the store.
      final event = jsonDecode(rawLines.last) as Map<String, Object?>;
      final conflicting = <String, Object?>{...event};
      conflicting['data'] = {'kind': 'repair', 'reason': 'tampered'};
      File(store.file).writeAsStringSync(
        '${rawLines.join('\n')}\n${jsonEncode(conflicting)}\n',
      );
      final conflictView = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).load();
      expect(conflictView.degraded, isTrue);
      expect(conflictView.issues.join('\n'), contains('conflicting duplicate'));
      expect(conflictView.tasks['task-1']!.repairBudget.used, 1);
      expect(event['kind'], 'budget');
    });

    test('crash leftovers: an atomic temp file is ignored and a truncated '
        'tail is salvaged as degraded', () {
      final store = newStore();
      _create(store);
      final temp = File('${store.file}.tmp.99999.0')
        ..writeAsStringSync(
          '{"type":"meta","schemaVersion":1,"sessionId":"session-1"}\n'
          '{"type":"event","bad":true}\n',
        );
      final clean = store.load();
      expect(clean.degraded, isFalse);
      expect(clean.untrusted, isFalse);
      expect(clean.tasks['task-1']!.phase, DeliveryPhase.ready);
      expect(temp.existsSync(), isTrue);
      final raw = File(store.file).readAsStringSync();
      File(store.file).writeAsStringSync('$raw{"type":"event","seq":2', flush: true);
      final salvaged = store.load();
      expect(salvaged.degraded, isTrue);
      expect(salvaged.issues.join('\n'), contains('corrupt line'));
      expect(salvaged.tasks['task-1']!.phase, DeliveryPhase.ready);
    });

    test('corrupt snapshot line or snapshot structure recovers from valid '
        'backup without losing compacted tasks', () {
      for (final mode in ['invalid_json', 'bad_structure']) {
        final store = newStore('snapshot-$mode.jsonl');
        _compactToSnapshot(store);
        if (mode == 'invalid_json') {
          _corruptSnapshotJson(store.file, '{not-valid-snapshot-json');
        } else {
          _rewriteSnapshotLine(
            store.file,
            (snapshot) => jsonEncode({
              ...snapshot,
              'tasks': {
                ...asMap(snapshot['tasks']),
                'task-main': 'not-a-task',
              },
            }),
          );
        }
        final recovered = DeliveryTaskStore.openFile(
          store.file,
          sessionId: 'session-1',
        );
        final view = recovered.load();
        expect(view.degraded, isTrue, reason: mode);
        expect(view.writeBlocked, isFalse, reason: mode);
        expect(view.tasks, hasLength(maxDeliveryStateEvents + 11), reason: mode);
        expect(view.tasks, contains('task-main'), reason: mode);
        expect(view.tasks['task-main']!.phase, DeliveryPhase.running, reason: mode);
        // A subsequent write after recovery keeps every compacted task and
        // preserves the degraded completion block.
        final after = recovered.createTask(
          acceptanceCriteria: 'after recovery must pass',
          userWords: 'after recovery',
          idempotencyKey: 'after-$mode',
          taskId: 'after-$mode',
          actor: DeliveryActor.host,
          baseline: _baseline(),
        );
        expect(after.task.taskId, 'after-$mode');
        final reloaded = DeliveryTaskStore.openFile(
          store.file,
          sessionId: 'session-1',
        );
        final afterView = reloaded.load();
        expect(afterView.degraded, isTrue, reason: mode);
        expect(afterView.tasks, contains('task-main'), reason: mode);
        expect(afterView.tasks, contains('after-$mode'), reason: mode);
        expect(
          afterView.tasks,
          hasLength(maxDeliveryStateEvents + 12),
          reason: mode,
        );
        reloaded.transition(
          taskId: 'task-main',
          to: DeliveryPhase.verify,
          actor: DeliveryActor.host,
        );
        expect(
          () => reloaded.transition(
            taskId: 'task-main',
            to: DeliveryPhase.accepted,
            actor: DeliveryActor.verifier,
          ),
          _throwsTask(DeliveryTaskErrorCode.storeDegraded),
          reason: mode,
        );
      }
    });

    test('corrupt snapshot with invalid or missing backup blocks writes and '
        'does not overwrite the damaged main file', () {
      for (final undoBackup in ['garbage', 'missing']) {
        final store = newStore('no-backup-$undoBackup.jsonl');
        _compactToSnapshot(store);
        final corrupted = _corruptSnapshotJson(
          store.file,
          '{not-valid-snapshot-json',
        );
        if (undoBackup == 'garbage') {
          File(store.backupFile).writeAsStringSync('garbage backup\n');
        } else {
          final backup = File(store.backupFile);
          if (backup.existsSync()) backup.deleteSync();
        }
        final damaged = DeliveryTaskStore.openFile(
          store.file,
          sessionId: 'session-1',
        );
        final view = damaged.load();
        expect(view.degraded, isTrue, reason: undoBackup);
        expect(view.writeBlocked, isTrue, reason: undoBackup);
        expect(
          () => damaged.createTask(
            acceptanceCriteria: 'should not write',
            userWords: 'should not write',
            idempotencyKey: 'blocked-$undoBackup',
            taskId: 'blocked-$undoBackup',
            actor: DeliveryActor.host,
            baseline: _baseline(),
          ),
          _throwsTask(DeliveryTaskErrorCode.storeCorrupt),
        );
        expect(File(store.file).readAsStringSync(), corrupted);
      }
    });

    test('missing main with a valid backup recovers the backup as degraded, '
        'not as an empty store', () {
      final store = newStore('missing-main.jsonl');
      _create(store);
      store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'run-before-missing',
      );
      expect(File(store.backupFile).existsSync(), isTrue);
      File(store.file).deleteSync();
      final recovered = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      );
      final view = recovered.load();
      expect(view.degraded, isTrue);
      expect(view.writeBlocked, isFalse);
      expect(view.tasks, contains('task-1'));
      expect(view.tasks['task-1']!.phase, DeliveryPhase.running);
      expect(view.issues.join('\n'), contains('recovered from backup'));
      recovered.createTask(
        acceptanceCriteria: 'after missing main must pass',
        userWords: 'after missing main',
        idempotencyKey: 'after-missing',
        taskId: 'after-missing',
        actor: DeliveryActor.host,
        baseline: _baseline(),
      );
      final reloaded = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).load();
      expect(reloaded.degraded, isTrue);
      expect(reloaded.tasks, contains('task-1'));
      expect(reloaded.tasks, contains('after-missing'));
      // A genuinely fresh session (no main, no backup) stays clean.
      final fresh = newStore('fresh-no-files.jsonl').load();
      expect(fresh.degraded, isFalse);
      expect(fresh.writeBlocked, isFalse);
      expect(fresh.tasks, isEmpty);
    });

    test('newer/unknown schema version is untrusted: no tasks and writes are '
        'refused without overwriting the file', () {
      final store = newStore();
      final content =
          '${jsonEncode({
            'type': 'meta',
            'schemaVersion': 99,
            'sessionId': 'session-1',
            'createdAt': '2026-12-16T00:00:00.000Z',
          })}\n';
      File(store.file).writeAsStringSync(content);
      final view = store.load();
      expect(view.untrusted, isTrue);
      expect(view.degraded, isTrue);
      expect(view.schemaVersion, 99);
      expect(view.tasks, isEmpty);
      expect(view.issues.join('\n'), contains('unsupported_schema_version'));
      expect(
        () => _create(store),
        _throwsTask(DeliveryTaskErrorCode.storeUntrusted),
      );
      expect(
        () => store.transition(
          taskId: 'task-1',
          to: DeliveryPhase.running,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.storeUntrusted),
      );
      expect(File(store.file).readAsStringSync(), content);
      // Missing record: no auto creation, no file created.
      final emptyStore = newStore('empty.jsonl');
      expect(emptyStore.tasks, isEmpty);
      expect(
        () => emptyStore.transition(
          taskId: 'task-missing',
          to: DeliveryPhase.running,
          actor: DeliveryActor.host,
        ),
        _throwsTask(DeliveryTaskErrorCode.notFound),
      );
      expect(File(emptyStore.file).existsSync(), isFalse);
    });
  });

  group('concurrency and snapshots', () {
    test('independent store instances read the latest state under lock', () {
      final a = newStore();
      final b = DeliveryTaskStore.openFile(a.file, sessionId: 'session-1');
      _create(a);
      b.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'run-b',
      );
      a.addEvidenceRefs(
        taskId: 'task-1',
        refs: [_ref('ref-a')],
        actor: DeliveryActor.host,
      );
      b.addEvidenceRefs(
        taskId: 'task-1',
        refs: [_ref('ref-b')],
        actor: DeliveryActor.host,
      );
      final reloaded = DeliveryTaskStore.openFile(
        a.file,
        sessionId: 'session-1',
      ).task('task-1')!;
      expect(reloaded.phase, DeliveryPhase.running);
      expect(
        reloaded.evidenceRefs.map((ref) => ref.id),
        containsAll(['ref-a', 'ref-b']),
      );
    });

    test('separate OS processes append evidence without losing events', () async {
      final check = Process.runSync('dart', ['--version']);
      expect(check.exitCode, 0, reason: 'dart executable is required');
      final store = newStore();
      _create(store);
      final results = await Future.wait([
        for (var worker = 0; worker < 4; worker++)
          _runChild([
            store.file,
            'task-1',
            'evidence',
            'worker$worker',
            '10',
          ]),
      ]);
      for (final result in results) {
        expect(
          result.exitCode,
          0,
          reason: 'child failed: ${result.stderr} ${result.stdout}',
        );
      }
      final raw = File(store.file).readAsStringSync();
      final lines = raw
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      for (final line in lines) {
        expect(() => jsonDecode(line), returnsNormally);
      }
      final reloaded = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).load();
      expect(reloaded.degraded, isFalse);
      final refs = reloaded.tasks['task-1']!.evidenceRefs;
      expect(refs, hasLength(40));
      for (var worker = 0; worker < 4; worker++) {
        for (var i = 0; i < 10; i++) {
          expect(
            refs.map((ref) => ref.id),
            contains('ref_worker${worker}_$i'),
          );
        }
      }
    });

    test('two OS processes racing ready->running: one wins, one is rejected '
        'as illegal', () async {
      final check = Process.runSync('dart', ['--version']);
      expect(check.exitCode, 0, reason: 'dart executable is required');
      final store = newStore();
      _create(store);
      final results = await Future.wait([
        _runChild([store.file, 'task-1', 'ready_to_running', 'p1', '1']),
        _runChild([store.file, 'task-1', 'ready_to_running', 'p2', '1']),
      ]);
      for (final result in results) {
        expect(
          result.exitCode,
          0,
          reason: 'child failed: ${result.stderr} ${result.stdout}',
        );
      }
      String outcome(ProcessResult result) => '${result.stdout}'
          .split('\n')
          .map((line) => line.trim())
          .firstWhere(
            (line) => line == 'ok' || line.startsWith('failed:'),
            orElse: () => 'unexpected:${result.stdout}',
          );
      final outputs = [for (final result in results) outcome(result)]..sort();
      expect(outputs, ['failed:illegal_transition', 'ok']);
      final raw = File(store.file).readAsStringSync();
      final transitions = [
        for (final line in raw.split('\n'))
          if (line.trim().isNotEmpty)
            if (jsonDecode(line) case final Map decoded
                when decoded['type'] == 'event' &&
                    decoded['kind'] == 'transition')
              decoded,
      ];
      expect(transitions, hasLength(1));
      expect(
        DeliveryTaskStore.openFile(store.file).task('task-1')!.phase,
        DeliveryPhase.running,
      );
    });

    test('bounded log compacts into a snapshot and keeps tasks and '
        'idempotency after reload', () {
      final store = newStore();
      _create(store, taskId: 'task-1');
      store.transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'before-snapshot',
      );
      for (var i = 0; i < maxDeliveryStateEvents + 10; i++) {
        _create(
          store,
          key: 'bulk-$i',
          taskId: 'bulk-$i',
          ac: 'bulk acceptance criterion $i must pass',
        );
      }
      final raw = File(store.file).readAsStringSync();
      final parsed = [
        for (final line in raw.split('\n'))
          if (line.trim().isNotEmpty)
            (jsonDecode(line) as Map).cast<String, Object?>(),
      ];
      expect(parsed.any((line) => line['type'] == 'snapshot'), isTrue);
      expect(raw.length, lessThanOrEqualTo(maxDeliveryStateFileBytes));
      final view = DeliveryTaskStore.openFile(
        store.file,
        sessionId: 'session-1',
      ).load();
      expect(view.degraded, isFalse);
      expect(view.tasks, hasLength(maxDeliveryStateEvents + 11));
      expect(view.events.length, lessThanOrEqualTo(maxDeliveryStateEvents));
      expect(view.tasks['task-1']!.phase, DeliveryPhase.running);
      final replay = DeliveryTaskStore.openFile(
        store.file,
      ).transition(
        taskId: 'task-1',
        to: DeliveryPhase.running,
        actor: DeliveryActor.host,
        idempotencyKey: 'before-snapshot',
      );
      expect(replay.duplicate, isTrue);
    });
  });

  group('engine and session wiring', () {
    test('ordinary Q&A creates no delivery task before or after restart', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('hello');
        final store = DeliveryTaskStore.forSession(first.engine.session);
        expect(store.tasks, isEmpty);
        expect(File(store.file).existsSync(), isFalse);
        expect(first.engine.currentDeliveryTask, isNull);
        final report = store.inspectLegacy(first.engine.session);
        expect(report.consistent, isTrue);
        expect(report.legacyAcceptanceCriteria, isNull);
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = DeliveryTaskStore.forSession(second.engine.session);
        expect(store.tasks, isEmpty);
        expect(File(store.file).existsSync(), isFalse);
        expect(second.engine.currentDeliveryTask, isNull);
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('host declared task survives compaction and restart; bridge stays '
        'consistent and idempotent', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      late String taskId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        final task = first.engine.declareTask(
          _ac,
          source: 'host',
          userWords: '用户原话：$_ac',
        );
        taskId = task.taskId;
        expect(task.phase, DeliveryPhase.ready);
        expect(task.origin, 'declared');
        expect(task.userWords, contains('用户原话'));
        expect(task.baseline.usable, isTrue);
        final store = first.engine.deliveryTaskStore;
        final report = store.inspectLegacy(first.engine.session);
        expect(report.consistent, isTrue, reason: report.issues.join('; '));
        expect(report.legacyAcceptanceCriteria, _ac);
        store.transition(
          taskId: taskId,
          to: DeliveryPhase.running,
          actor: DeliveryActor.mainAgent,
          idempotencyKey: 'run-1',
        );
        store.addEvidenceRefs(
          taskId: taskId,
          refs: [_ref('ref-run')],
          actor: DeliveryActor.mainAgent,
        );
        first.engine.session.store.append({
          'type': 'system',
          'subtype': 'compact_boundary',
          'compact_metadata': {'trigger': 'auto', 'preTokens': 10},
        });
        expect(store.task(taskId)!.phase, DeliveryPhase.running);
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = second.engine.deliveryTaskStore;
        final restored = store.task(taskId)!;
        expect(restored.phase, DeliveryPhase.running);
        expect(restored.acceptanceCriteria, _ac);
        expect(restored.baseline.usable, isTrue);
        expect(
          restored.evidenceRefs.map((ref) => ref.id),
          contains('ref-run'),
        );
        final replay = store.transition(
          taskId: taskId,
          to: DeliveryPhase.running,
          actor: DeliveryActor.mainAgent,
          idempotencyKey: 'run-1',
        );
        expect(replay.duplicate, isTrue);
        final report = store.inspectLegacy(second.engine.session);
        expect(report.consistent, isTrue, reason: report.issues.join('; '));
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('clearDeclaredTask cancels the active declared task', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac, source: 'host');
      expect(h.engine.currentDeliveryTask, isNotNull);
      h.engine.clearDeclaredTask();
      final cancelled = h.engine.deliveryTaskStore.task(task.taskId)!;
      expect(cancelled.phase, DeliveryPhase.cancelled);
      expect(cancelled.cancelReason, contains('cleared'));
      expect(cancelled.finalState, 'cancelled');
      expect(h.engine.currentDeliveryTask, isNull);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isFalse);
    });

    test('delivery goal creates a task, mirrors goal met to accepted (not '
        'done), and allows host release settlement', () async {
      final h = await Harness.start(
        files: {'package.json': _packageJson, 'lib/foo.dart': 'a'},
        goalVerifier: _MetVerifier(),
      );
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_goalAc);
      final created = h.engine.currentDeliveryTask;
      expect(created, isNotNull);
      expect(created!.origin, 'goal');
      expect(created.phase, DeliveryPhase.ready);
      expect(created.baseline.usable, isTrue);
      final path = p.join(h.cwd, 'lib/foo.dart');
      await const ReadTool().call({'file_path': path}, _ctx(h, 'toolu_read'));
      final edit = await EditTool().call({
        'file_path': path,
        'old_string': 'a',
        'new_string': 'b',
        'evidence': _pack(path, _goalAc),
      }, _ctx(h, 'toolu_edit'));
      expect(edit.isError, isFalse, reason: edit.text);
      _appendEdit(h, path, 'a', 'b');
      _appendBash(h, 'npm test', 0, 'All tests passed', id: 'toolu_test');
      await DeliveryLedger.recordRiskFor(
        h.engine.session,
        'independent verifier may miss a path case',
        cwd: h.cwd,
      );
      await DeliveryLedger.recordVerificationFor(
        h.engine.session,
        command: 'npm test',
        exitCode: 0,
        resultRef: 'toolu_test',
        cwd: h.cwd,
      );
      final result = await _checkGoal(h.engine);
      expect(result.blocked, isFalse);
      final store = h.engine.deliveryTaskStore;
      final accepted = store.task(created.taskId)!;
      expect(accepted.phase, DeliveryPhase.accepted);
      expect(accepted.finalState, isNull);
      store.transition(
        taskId: created.taskId,
        to: DeliveryPhase.releaseReady,
        actor: DeliveryActor.host,
      );
      store.transition(
        taskId: created.taskId,
        to: DeliveryPhase.deploying,
        actor: DeliveryActor.host,
      );
      store.transition(
        taskId: created.taskId,
        to: DeliveryPhase.done,
        actor: DeliveryActor.host,
        reason: 'deployment verified',
      );
      expect(store.task(created.taskId)!.phase, DeliveryPhase.done);
    });

    test('goal clear cancels its task; a vague progress goal creates none',
        () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      expect(task.origin, 'goal');
      await h.turn('/goal clear');
      final cancelled = h.engine.deliveryTaskStore.task(task.taskId)!;
      expect(cancelled.phase, DeliveryPhase.cancelled);
      expect(cancelled.cancelReason, 'goal_cleared');
      expect(cancelled.finalState, 'cancelled');
      expect(h.engine.currentDeliveryTask, isNull);
      h.engine.setGoal('继续推进这个项目');
      expect(h.engine.currentDeliveryTask, isNull);
      expect(
        h.engine.deliveryTaskStore.tasks.where((t) => t.origin == 'goal'),
        hasLength(1),
      );
    });

    test('replacing a goal directly cancels the previous goal task and '
        'creates a fresh one', () async {
      final h = await Harness.start(files: {'a.txt': 'hello', 'b.txt': '2'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final first = h.engine.currentDeliveryTask!;
      const secondAc = 'b.txt must contain 3 and tests pass';
      h.engine.setGoal(secondAc);
      final oldTask = h.engine.deliveryTaskStore.task(first.taskId)!;
      expect(oldTask.phase, DeliveryPhase.cancelled);
      expect(oldTask.cancelReason, contains('superseded'));
      final current = h.engine.currentDeliveryTask!;
      expect(current.taskId, isNot(first.taskId));
      expect(current.acceptanceCriteria, secondAc);
      expect(current.phase, DeliveryPhase.ready);
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
    });

    test('legacy declared session migrates on resume with unavailable '
        'baseline; completion fails closed', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        DeliveryLedger.declareTask(first.engine.session, _ac, source: 'host');
        await DeliveryLedger.recordRiskFor(
          first.engine.session,
          'legacy risk in the old ticket',
          cwd: first.cwd,
        );
        expect(DeliveryTaskStore.forSession(first.engine.session).tasks, isEmpty);
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = second.engine.deliveryTaskStore;
        final tasks = store.tasks;
        expect(tasks, hasLength(1));
        final task = tasks.single;
        expect(task.origin, 'declared');
        expect(task.migratedFrom, 'legacy_declaration');
        expect(task.acceptanceCriteria, _ac);
        expect(task.baseline.status, DeliveryBaselineStatus.unavailable);
        expect(task.baseline.issues, contains('legacy_baseline_unavailable'));
        expect(
          task.evidenceRefs.any((ref) => ref.kind == 'delivery_ledger'),
          isTrue,
        );
        final report = store.inspectLegacy(second.engine.session);
        expect(report.consistent, isTrue, reason: report.issues.join('; '));
        final again = store.migrateLegacy(second.engine.session);
        expect(again.migrated, isFalse);
        expect(store.tasks, hasLength(1));
        store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.running,
          actor: DeliveryActor.mainAgent,
        );
        store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.verify,
          actor: DeliveryActor.mainAgent,
        );
        expect(
          () => store.transition(
            taskId: task.taskId,
            to: DeliveryPhase.accepted,
            actor: DeliveryActor.verifier,
          ),
          _throwsTask(DeliveryTaskErrorCode.baselineUnavailable),
        );
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('legacy goal migrates with the GoalStateStore original baseline, '
        'not the current worktree', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      late Map<String, String> originalFiles;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        first.engine.setGoal(_ac);
        final created = first.engine.currentDeliveryTask!;
        originalFiles = Map.of(created.baseline.files);
        expect(originalFiles['a.txt'], isNotNull);
        File(p.join(first.cwd, 'a.txt')).writeAsStringSync('changed after goal');
        final state = File(
          DeliveryTaskStore.fileForSession(first.engine.session),
        );
        for (final suffix in ['', '.bak', '.lock']) {
          final file = File('${state.path}$suffix');
          if (file.existsSync()) file.deleteSync();
        }
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = second.engine.deliveryTaskStore;
        final task = store.tasks.single;
        expect(task.origin, 'goal');
        expect(task.migratedFrom, 'legacy_goal_state');
        expect(task.baseline.status, DeliveryBaselineStatus.established);
        expect(task.baseline.usable, isTrue);
        expect(task.baseline.source, 'goal_state');
        expect(task.baseline.files, originalFiles);
        expect(
          task.baseline.files['a.txt'],
          isNot(deliveryDigest('changed after goal')),
        );
        expect(task.baseline.startIndex, isNotNull);
        expect(task.baseline.goalRecordUuid, isNotNull);
        store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.running,
          actor: DeliveryActor.mainAgent,
        );
        store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.verify,
          actor: DeliveryActor.mainAgent,
        );
        final accepted = store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.accepted,
          actor: DeliveryActor.verifier,
        );
        expect(accepted.task.phase, DeliveryPhase.accepted);
        final again = store.migrateLegacy(second.engine.session);
        expect(again.migrated, isFalse);
        expect(store.tasks, hasLength(1));
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('legacy goal with missing GoalStateStore migrates with unavailable '
        'baseline and cannot auto-complete', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        first.engine.setGoal(_ac);
        final state = File(
          DeliveryTaskStore.fileForSession(first.engine.session),
        );
        for (final suffix in ['', '.bak', '.lock']) {
          final file = File('${state.path}$suffix');
          if (file.existsSync()) file.deleteSync();
        }
        final goalState = File(GoalStateStore.fileFor(first.engine.session));
        if (goalState.existsSync()) goalState.deleteSync();
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = second.engine.deliveryTaskStore;
        final task = store.tasks.single;
        expect(task.origin, 'goal');
        expect(task.migratedFrom, 'legacy_goal_state');
        expect(task.baseline.status, DeliveryBaselineStatus.unavailable);
        expect(task.baseline.files, isEmpty);
        expect(task.baseline.issues, contains('legacy_baseline_unavailable'));
        store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.running,
          actor: DeliveryActor.mainAgent,
        );
        store.transition(
          taskId: task.taskId,
          to: DeliveryPhase.verify,
          actor: DeliveryActor.mainAgent,
        );
        expect(
          () => store.transition(
            taskId: task.taskId,
            to: DeliveryPhase.accepted,
            actor: DeliveryActor.verifier,
          ),
          _throwsTask(DeliveryTaskErrorCode.baselineUnavailable),
        );
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('bridge reports contradictory legacy declaration instead of '
        'double-writing it', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(_ac, source: 'host');
      final store = h.engine.deliveryTaskStore;
      expect(store.inspectLegacy(h.engine.session).consistent, isTrue);
      final declarationFile = File(DeliveryLedger.taskFileFor(h.engine.session));
      final decoded =
          jsonDecode(declarationFile.readAsStringSync()) as Map<String, Object?>;
      decoded['acceptanceCriteria'] =
          'a different acceptance criterion must pass';
      declarationFile.writeAsStringSync(jsonEncode(decoded));
      final mismatch = store.inspectLegacy(h.engine.session);
      expect(mismatch.consistent, isFalse);
      expect(
        mismatch.issues,
        contains('legacy_acceptance_criteria_mismatch'),
      );
      expect(store.task(task.taskId)!.acceptanceCriteria, _ac);
      expect(store.tasks, hasLength(1));
    });

    test('long declared AC stays bridge-consistent with the clipped ledger '
        'declaration', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final longAc = '${'requirement detail ' * 90}must pass the tests';
      expect(longAc.length, greaterThan(1200));
      h.engine.declareTask(longAc, source: 'host');
      final report = h.engine.deliveryTaskStore.inspectLegacy(
        h.engine.session,
      );
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
    });

    test('clear then same-key declare returns the cancelled task and writes '
        'no legacy declaration', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final first = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'fixed-key',
      );
      h.engine.clearDeclaredTask();
      expect(
        h.engine.deliveryTaskStore.task(first.taskId)!.phase,
        DeliveryPhase.cancelled,
      );
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isFalse);
      final replay = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'fixed-key',
      );
      expect(replay.taskId, first.taskId);
      expect(replay.phase, DeliveryPhase.cancelled);
      expect(h.engine.currentDeliveryTask, isNull);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isFalse);
      expect(
        File(DeliveryLedger.taskFileFor(h.engine.session)).existsSync(),
        isFalse,
      );
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
      final direct = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'direct-key',
      );
      h.engine.deliveryTaskStore.cancelTask(
        taskId: direct.taskId,
        reason: 'direct store cancel',
        actor: DeliveryActor.host,
      );
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isTrue);
      final directReplay = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'direct-key',
      );
      expect(directReplay.phase, DeliveryPhase.cancelled);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isFalse);
      expect(
        h.engine.deliveryTaskStore
            .inspectLegacy(h.engine.session)
            .consistent,
        isTrue,
      );
      final fresh = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'new-key',
      );
      expect(fresh.phase, DeliveryPhase.ready);
      expect(fresh.taskId, isNot(first.taskId));
      expect(h.engine.currentDeliveryTask?.taskId, fresh.taskId);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isTrue);
      expect(
        h.engine.deliveryTaskStore
            .inspectLegacy(h.engine.session)
            .consistent,
        isTrue,
      );
    });

    test('clearDeclaredTask keeps the legacy declaration when the state lock '
        'fails', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'lock-test',
      );
      final lock = File('${h.engine.deliveryTaskStore.file}.lock');
      if (lock.existsSync()) lock.deleteSync();
      Directory(lock.path).createSync(recursive: true);
      h.engine.clearDeclaredTask();
      expect(
        h.engine.deliveryTaskStore.task(task.taskId)!.phase,
        DeliveryPhase.ready,
      );
      expect(h.engine.currentDeliveryTask?.taskId, task.taskId);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isTrue);
      expect(
        File(DeliveryLedger.taskFileFor(h.engine.session)).existsSync(),
        isTrue,
      );
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
    });

    test('unified cancel clears the legacy declaration consistently', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'cancel-entry',
      );
      final cancelled = h.engine.cancelDeliveryTask(
        taskId: task.taskId,
        reason: 'host takeover',
      );
      expect(cancelled.phase, DeliveryPhase.cancelled);
      expect(cancelled.cancelReason, 'host takeover');
      expect(h.engine.currentDeliveryTask, isNull);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isFalse);
      expect(
        File(DeliveryLedger.taskFileFor(h.engine.session)).existsSync(),
        isFalse,
      );
      expect(
        h.engine.deliveryTaskStore
            .inspectLegacy(h.engine.session)
            .consistent,
        isTrue,
      );
    });

    test('direct store cancel fails the edit gate closed while the legacy '
        'declaration remains active', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final task = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'direct-cancel',
      );
      h.engine.deliveryTaskStore.cancelTask(
        taskId: task.taskId,
        reason: 'direct store cancel',
        actor: DeliveryActor.host,
      );
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isTrue);
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isFalse);
      expect(report.issues, contains('state_terminal_with_active_legacy'));
      final path = p.join(h.cwd, 'a.txt');
      final edit = await EditTool().call(
        {
          'file_path': path,
          'old_string': 'hello',
          'new_string': 'world',
        },
        _ctx(h, 'toolu_gate_direct'),
      );
      expect(edit.isError, isTrue);
      expect(edit.text, contains('Delivery state gate closed'));
      expect(h.file('a.txt'), 'hello');
    });

    test('migration tracks current legacy declaration with terminal history '
        'and after a direct cancel re-migrates consistently', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      const legacyAc = 'legacy.txt must contain legacy value and tests pass';
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        final old = first.engine.declareTask(_ac, source: 'host');
        first.engine.clearDeclaredTask();
        expect(
          first.engine.deliveryTaskStore.task(old.taskId)!.phase,
          DeliveryPhase.cancelled,
        );
        DeliveryLedger.declareTask(
          first.engine.session,
          legacyAc,
          source: 'host',
        );
        expect(DeliveryLedger.hasActiveTask(first.engine.session), isTrue);
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = second.engine.deliveryTaskStore;
        expect(store.tasks, hasLength(2));
        final active = store.activeTask!;
        expect(active.acceptanceCriteria, legacyAc);
        expect(active.origin, 'declared');
        expect(active.migratedFrom, 'legacy_declaration');
        final report = store.inspectLegacy(second.engine.session);
        expect(report.consistent, isTrue, reason: report.issues.join('; '));
        store.cancelTask(
          taskId: active.taskId,
          reason: 'direct cancel',
          actor: DeliveryActor.host,
        );
        expect(
          store.inspectLegacy(second.engine.session).issues,
          contains('state_terminal_with_active_legacy'),
        );
        final migrated = store.migrateLegacy(second.engine.session);
        expect(migrated.migrated, isTrue);
        expect(migrated.task!.isTerminal, isFalse);
        expect(store.activeTask!.acceptanceCriteria, legacyAc);
        expect(store.tasks, hasLength(3));
        expect(
          store.inspectLegacy(second.engine.session).consistent,
          isTrue,
        );
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('migration recreates an active goal task when only terminal task '
        'history remains', () async {
      final first = await Harness.start(files: {'a.txt': 'hello'});
      final sessionId = first.engine.session.sessionId;
      try {
        first.model.script.add(Reply.text('ready'));
        await first.turn('boot');
        first.engine.setGoal(_ac);
        final old = first.engine.currentDeliveryTask!;
        first.engine.deliveryTaskStore.cancelTask(
          taskId: old.taskId,
          reason: 'direct cancel',
          actor: DeliveryActor.host,
        );
        expect(
          first.engine.deliveryTaskStore.task(old.taskId)!.isTerminal,
          isTrue,
        );
      } finally {
        await first.engine.close();
      }
      final second = await Harness.start(from: first, resume: sessionId);
      try {
        await second.request('initialize');
        final store = second.engine.deliveryTaskStore;
        expect(store.tasks, hasLength(2));
        final active = store.activeTask!;
        expect(active.acceptanceCriteria, _ac);
        expect(active.origin, 'goal');
        expect(active.migratedFrom, 'legacy_goal_state');
        expect(active.baseline.usable, isTrue);
        expect(
          store.inspectLegacy(second.engine.session).consistent,
          isTrue,
          reason: store.inspectLegacy(second.engine.session).issues.join('; '),
        );
      } finally {
        await second.engine.close();
        await first.dispose();
      }
    });

    test('repeated setGoal for the same condition is idempotent and keeps '
        'GoalStateStore and task baseline aligned', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      final goalStateFile = File(GoalStateStore.fileFor(h.engine.session));
      final goalStateBefore = goalStateFile.readAsStringSync();
      final baselineBefore = Map<String, String>.of(task.baseline.files);
      final recordUuid = task.baseline.goalRecordUuid;
      int goalRecords() => h.engine.session.store.chain
          .where(
            (entry) =>
                entry['type'] == 'attachment' &&
                asMap(entry['attachment'])['type'] == 'goal_status',
          )
          .length;
      final recordsBefore = goalRecords();
      File(p.join(h.cwd, 'a.txt')).writeAsStringSync('changed after first goal');
      h.engine.setGoal(_ac);
      final again = h.engine.currentDeliveryTask!;
      expect(again.taskId, task.taskId);
      expect(again.baseline.goalRecordUuid, recordUuid);
      expect(again.baseline.files, baselineBefore);
      expect(goalStateFile.readAsStringSync(), goalStateBefore);
      expect(goalRecords(), recordsBefore);
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
    });

    test('replaying a terminal declareTask idempotency key does not cancel '
        'another active task', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      final old = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'shared-key',
      );
      h.engine.clearDeclaredTask();
      const otherAc = 'b.txt must contain 3 and tests pass';
      final active = h.engine.declareTask(
        otherAc,
        source: 'host',
        idempotencyKey: 'active-key',
      );
      expect(active.phase, DeliveryPhase.ready);
      final replay = h.engine.declareTask(
        _ac,
        source: 'host',
        idempotencyKey: 'shared-key',
      );
      expect(replay.taskId, old.taskId);
      expect(replay.phase, DeliveryPhase.cancelled);
      final current = h.engine.currentDeliveryTask!;
      expect(current.taskId, active.taskId);
      expect(current.phase, DeliveryPhase.ready);
      expect(current.acceptanceCriteria, otherAc);
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isTrue);
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
    });

    test('unified cancel clears a matching legacy declaration written for a '
        'goal task', () async {
      final h = await Harness.start(files: {'a.txt': 'hello'});
      addTearDown(h.dispose);
      h.model.script.add(Reply.text('ready'));
      await h.turn('boot');
      h.engine.setGoal(_ac);
      final task = h.engine.currentDeliveryTask!;
      final declared = h.engine.declareTask(_ac, source: 'host');
      expect(declared.taskId, task.taskId);
      expect(declared.origin, 'goal');
      final declarationPath = DeliveryLedger.taskFileFor(h.engine.session);
      expect(File(declarationPath).existsSync(), isTrue);
      final cancelled = h.engine.cancelDeliveryTask(
        taskId: task.taskId,
        reason: 'host takeover',
      );
      expect(cancelled.phase, DeliveryPhase.cancelled);
      expect(File(declarationPath).existsSync(), isFalse);
      expect(
        h.engine.deliveryTaskStore
            .legacyDeclarationMatches(h.engine.session, _ac),
        isFalse,
      );
      expect(DeliveryLedger.hasActiveTask(h.engine.session), isFalse);
      final report = h.engine.deliveryTaskStore.inspectLegacy(h.engine.session);
      expect(report.consistent, isTrue, reason: report.issues.join('; '));
    });
  });
}

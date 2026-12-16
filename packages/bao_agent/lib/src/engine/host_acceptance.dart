/// Unified host acceptance for the main agent and subagents (Stash #20 AC2).
///
/// It does not replace the existing #19 acceptance guard, risk test matrix,
/// machine precheck or repair budget: it wraps [assessCompletion] and
/// [evaluateCompletionGate] and adds the host-trusted bindings:
///
/// - a model's evidence references must resolve to host execution records
///   bound to this task id, worktree, baseline and expiry;
/// - authorization proposals must resolve to a host user permission event
///   (headed host flow) or the user's actual words (real-quote boundary);
/// - a `verify -> accepted` settlement needs a host-recorded verifier run id
///   whose read-only clean-context report matches; production rejects test
///   fixtures and fails closed when the run is missing;
/// - the legacy DeliveryLedger ticket and GoalStateStore baseline are linked
///   by task id/baseline and can only supply evidence, never decide a phase.
library;

import 'dart:convert';
import 'dart:io';

import '../util/json.dart';
import 'acceptance_guard.dart';
import 'delivery_ledger.dart';
import 'delivery_state.dart';
import 'delivery_task_store.dart';
import 'done_checks.dart';
import 'goal_state_store.dart';
import 'goal_verifier.dart';
import 'host_authorization.dart';
import 'host_evidence.dart';
import 'host_execution_observation.dart';
import 'risk_test_matrix.dart';
import 'session.dart';

class HostAcceptanceOutcome {
  const HostAcceptanceOutcome({
    required this.assessment,
    required this.decision,
    required this.hostViolations,
    this.verifierRecord,
    this.authorization,
    this.evidence,
  });

  final CompletionAssessment assessment;
  final CompletionDecision decision;
  final List<HostEvidenceViolation> hostViolations;
  final HostEvidenceRecord? verifierRecord;
  final HostAuthorizationResult? authorization;
  final HostEvidenceAdjudication? evidence;

  bool get settleMet => decision.settleMet;

  Map<String, Object?> toJson() => {
    'decision': decision.toJson(),
    if (hostViolations.isNotEmpty)
      'hostViolations': [for (final violation in hostViolations) violation.toJson()],
    if (verifierRecord != null) 'verifierRunId': verifierRecord!.id,
    if (authorization != null) 'authorization': authorization!.toJson(),
    if (evidence != null)
      'acceptedEvidence': [for (final record in evidence!.accepted) record.id],
  };
}

class HostAcceptanceGate {
  HostAcceptanceGate({
    DateTime? now,
    this.allowFixtures = false,
  }) : _now = now?.toUtc();

  final DateTime? _now;
  final bool allowFixtures;

  DateTime _at(DateTime? now) => (now ?? _now ?? DateTime.now()).toUtc();

  /// Builds the shared #19 completion assessment (delivery integrity, risk
  /// matrix, machine precheck, AC integrity, tamper guards) for the main
  /// agent or a subagent. [extraCriteria] lets a dispatched subagent reuse
  /// its `done_when` criteria through the exact same machine precheck path.
  CompletionAssessment assess({
    required AcceptanceSnapshot snapshot,
    required List<Map<String, Object?>> entries,
    int sinceIndex = 0,
    String cwd = '',
    String? currentCondition,
    List<TestFailureRecord> baselineFailures = const [],
    List<DoneCriterion> extraCriteria = const [],
    String? expectedTaskId,
    List<TestEvidence>? claimedEvidence,
    DeliveryLedger? deliveryLedger,
    List<String>? claimedDelivered,
    List<String> worktreeChangedPaths = const [],
    List<String> transientWorktreePaths = const [],
    List<String> unknownWorktreePaths = const [],
    bool executionTrackingIncomplete = false,
    List<String> executionTrackingIssues = const [],
    bool worktreeSnapshotTruncated = false,
    bool worktreeSnapshotVerified = false,
    bool worktreeSnapshotUnavailable = false,
  }) => assessCompletion(
    snapshot: snapshot,
    entries: entries,
    sinceIndex: sinceIndex,
    cwd: cwd,
    currentCondition: currentCondition,
    baselineFailures: baselineFailures,
    extraCriteria: extraCriteria,
    expectedTaskId: expectedTaskId,
    claimedEvidence: claimedEvidence,
    deliveryLedger: deliveryLedger,
    claimedDelivered: claimedDelivered,
    worktreeChangedPaths: worktreeChangedPaths,
    transientWorktreePaths: transientWorktreePaths,
    unknownWorktreePaths: unknownWorktreePaths,
    executionTrackingIncomplete: executionTrackingIncomplete,
    executionTrackingIssues: executionTrackingIssues,
    worktreeSnapshotTruncated: worktreeSnapshotTruncated,
    worktreeSnapshotVerified: worktreeSnapshotVerified,
    worktreeSnapshotUnavailable: worktreeSnapshotUnavailable,
  );

  List<HostEvidenceViolation> validateTaskBinding({
    required AgentSession session,
    required DeliveryTask task,
    required String cwd,
  }) {
    final violations = <HostEvidenceViolation>[];
    if (task.isTerminal) {
      violations.add(
        HostEvidenceViolation(
          'acceptance_task_terminal',
          'task ${task.taskId} is terminal (${task.phase.wire}) and cannot '
              'settle again',
        ),
      );
    }
    final deliveryView = DeliveryTaskStore.forSession(session).load();
    if (deliveryView.untrusted) {
      violations.add(
        HostEvidenceViolation(
          'delivery_state_untrusted',
          'delivery task state is untrusted: '
              '${deliveryView.issues.join('; ')}',
        ),
      );
    }
    if (deliveryView.degraded) {
      violations.add(
        HostEvidenceViolation(
          'delivery_state_degraded',
          'delivery task state is degraded: '
              '${deliveryView.issues.join('; ')}',
        ),
      );
    }
    if (deliveryView.writeBlocked) {
      violations.add(
        const HostEvidenceViolation(
          'delivery_state_write_blocked',
          'delivery task state is damaged with no usable backup; writes are '
              'refused',
        ),
      );
    }
    if (deliveryView.tasks[task.taskId] == null) {
      violations.add(
        HostEvidenceViolation(
          'acceptance_task_missing',
          'delivery task ${task.taskId} is not present in the current state '
              'store',
        ),
      );
    }
    if (!task.baseline.usable || task.baseline.manifestDigest == null) {
      violations.add(
        const HostEvidenceViolation(
          'acceptance_baseline_unusable',
          'the task original baseline is unavailable or incomplete; the '
              'current worktree cannot substitute for it',
        ),
      );
    }
    try {
      final current = DeliveryWorktree.resolve(cwd);
      if (!current.sameAs(task.worktree)) {
        violations.add(
          HostEvidenceViolation(
            'acceptance_head_changed',
            'the worktree/HEAD is now $current but task ${task.taskId} was '
                'bound to ${task.worktree}',
          ),
        );
      }
    } on Object {
      violations.add(
        const HostEvidenceViolation(
          'acceptance_head_changed',
          'the current worktree/HEAD could not be resolved',
        ),
      );
    }
    if ((task.origin == 'goal' ||
            task.migratedFrom == 'legacy_goal_state') &&
        task.baseline.usable &&
        task.baseline.source == 'goal_state' &&
        task.baseline.goalRecordUuid != null) {
      final restored = GoalStateStore.load(
        session: session,
        condition: task.acceptanceCriteria,
        goalRecordUuid: task.baseline.goalRecordUuid!,
        chain: session.store.chain,
        expectedTaskId: task.taskId,
      );
      if (restored == null) {
        violations.add(
          const HostEvidenceViolation(
            'goal_state_unavailable',
            'the GoalStateStore baseline bound to the goal task is missing, '
                'corrupt or stale',
          ),
        );
      } else if (manifestDigestFor(restored.baseline.files) !=
          task.baseline.manifestDigest) {
        violations.add(
          const HostEvidenceViolation(
            'goal_state_baseline_mismatch',
            'the GoalStateStore baseline does not match the task baseline',
          ),
        );
      }
    }
    return violations;
  }

  /// Host evidence proposals from a task's stored refs. Legacy file refs
  /// (`delivery_ledger`, `goal_state`) are not host-fact claims and are
  /// handled by their own binding checks; every other ref is treated as an
  /// untrusted claim that must resolve to a real host fact.
  static List<HostEvidenceProposal> proposalsFromTask(DeliveryTask task) => [
    for (final ref in hostDeclarativeEvidenceRefs(task.evidenceRefs))
      if (ref.kind != 'delivery_ledger' && ref.kind != 'goal_state')
        HostEvidenceProposal.fromDeliveryRef(ref),
  ];

  List<HostEvidenceViolation> _validateVerifierRun({
    required AgentSession session,
    required DeliveryTask task,
    required String? verifierRunId,
    required String cwd,
    required bool independent,
    required bool requireMet,
    required DateTime at,
    String? expectedEvidenceDigest,
  }) {
    if (verifierRunId == null || verifierRunId.trim().isEmpty) {
      return const [
        HostEvidenceViolation(
          'verifier_run_missing',
          'acceptance needs a host-recorded verifier run id; a model claim '
              'of verification is not proof',
        ),
      ];
    }
    final journal = HostEvidenceJournal.forSession(session);
    final view = journal.load();
    if (view.untrusted) {
      return [
        HostEvidenceViolation(
          'verifier_run_missing',
          'host facts journal is untrusted: ${view.issues.join('; ')}',
        ),
      ];
    }
    HostEvidenceRecord? record = view.byId[verifierRunId.trim()];
    if (record == null) {
      for (final candidate in view.records) {
        if (candidate.kind == HostEvidenceKind.verifierRun &&
            asText(candidate.facts['runId']) == verifierRunId.trim()) {
          record = candidate;
          break;
        }
      }
    }
    if (record == null) {
      return [
        HostEvidenceViolation(
          'verifier_run_missing',
          'verifier run $verifierRunId was not recorded by the host',
        ),
      ];
    }
    if (record.kind != HostEvidenceKind.verifierRun) {
      return [
        HostEvidenceViolation(
          'verifier_run_forged',
          'reference $verifierRunId is ${record.kind.wire}, not a verifier '
              'run',
        ),
      ];
    }
    final violations = <HostEvidenceViolation>[
      ...HostEvidenceValidator(now: at, allowFixtures: allowFixtures)
          .validateRecord(
            record,
            task: task,
            cwd: cwd,
            allowFixturesOverride: allowFixtures,
            at: at,
          ),
    ];
    if (asText(record.facts['actor']) != DeliveryActor.verifier.wire) {
      violations.add(
        const HostEvidenceViolation(
          'verifier_run_forged',
          'the verifier run was not produced by the verifier actor',
        ),
      );
    }
    if (requireMet && asText(record.facts['verdict']) != VerdictKind.met.wire) {
      violations.add(
        HostEvidenceViolation(
          'verifier_not_met',
          'the host-recorded verifier run answered '
              '${asText(record.facts['verdict']) ?? 'unknown'}, not met',
        ),
      );
    }
    if (record.facts['independent'] != true) {
      violations.add(
        const HostEvidenceViolation(
          'verifier_not_independent',
          'a delivery task acceptance needs an independent read-only verifier '
              'run; quick non-independent verdicts cannot promote accepted',
        ),
      );
    }
    final digest = expectedEvidenceDigest?.trim() ?? '';
    if (digest.isNotEmpty &&
        asText(record.facts['evidenceDigest']) != digest) {
      violations.add(
        const HostEvidenceViolation(
          'verifier_run_evidence_mismatch',
          'the verifier run checked different evidence than the current '
              'completion bundle',
        ),
      );
    }
    final rawReport = record.facts['report'];
    final report = rawReport == null
        ? null
        : VerifierRunReport.fromJson(rawReport);
    if (rawReport == null) {
      violations.add(
        const HostEvidenceViolation(
          'verifier_run_missing_report',
          'the verifier run has no executed read-only clean report; a quick '
              'non-independent verdict or bare model claim cannot accept a '
              'delivery task',
        ),
      );
    } else if (report == null) {
      violations.add(
        const HostEvidenceViolation(
          'verifier_run_forged',
          'the recorded verifier run report is malformed',
        ),
      );
    }
    for (final violation in checkReadOnlyVerifier(
      report,
      required: independent,
    )) {
      violations.add(
        HostEvidenceViolation(violation.code, violation.detail),
      );
    }
    return violations;
  }

  /// Verifies a host verifier run record and returns its id when valid.
  String? verifiedVerifierRunId({
    required AgentSession session,
    required DeliveryTask task,
    required String? verifierRunId,
    String? cwd,
    required bool independent,
    bool requireMet = true,
    DateTime? now,
    String? expectedEvidenceDigest,
  }) {
    final record = verifiedVerifierRunRecord(
      session: session,
      task: task,
      verifierRunId: verifierRunId,
      cwd: cwd,
      independent: independent,
      requireMet: requireMet,
      now: now,
      expectedEvidenceDigest: expectedEvidenceDigest,
    );
    return record?.id;
  }

  /// Like [verifiedVerifierRunId] but returns the validated host record so a
  /// settlement can attach its evidence reference to the task.
  HostEvidenceRecord? verifiedVerifierRunRecord({
    required AgentSession session,
    required DeliveryTask task,
    required String? verifierRunId,
    String? cwd,
    required bool independent,
    bool requireMet = true,
    DateTime? now,
    String? expectedEvidenceDigest,
  }) {
    if (verifierRunId == null || verifierRunId.trim().isEmpty) return null;
    final at = _at(now);
    final violations = _validateVerifierRun(
      session: session,
      task: task,
      verifierRunId: verifierRunId,
      cwd: cwd ?? session.cwd,
      independent: independent,
      requireMet: requireMet,
      at: at,
      expectedEvidenceDigest: expectedEvidenceDigest,
    );
    if (violations.isNotEmpty) return null;
    final view = HostEvidenceJournal.forSession(session).load();
    if (view.untrusted) return null;
    final id = verifierRunId.trim();
    final direct = view.byId[id];
    if (direct != null) return direct;
    for (final candidate in view.records) {
      if (candidate.kind == HostEvidenceKind.verifierRun &&
          asText(candidate.facts['runId']) == id) {
        return candidate;
      }
    }
    return null;
  }

  HostAcceptanceOutcome evaluate({
    required AgentSession session,
    required String cwd,
    required CompletionAssessment assessment,
    required VerifierVerdict verdict,
    bool verifierIndependent = false,
    VerifierRunReport? verifierRun,
    DeliveryTask? task,
    String? verifierRunId,
    bool requireVerifierRun = false,
    List<HostEvidenceProposal>? evidenceProposals,
    HostAuthorizationProposal? authorizationProposal,
    List<HostAuthorizationProposal> authorizationProposals = const [],
    bool subagentReport = false,
    String? expectedEvidenceDigest,
    List<HostEvidenceViolation> extraViolations = const [],
    DateTime? now,
  }) {
    final at = _at(now);
    final hostViolations = <HostEvidenceViolation>[...extraViolations];
    HostEvidenceRecord? verifierRecord;
    HostEvidenceAdjudication? adjudication;
    HostAuthorizationResult? authorization;

    final relevantIssues = session.hostEvidenceIssueRecords.where(
      (issue) => task == null
          ? issue.taskId == null
          : issue.taskId == task.taskId,
    );
    for (final issue in relevantIssues) {
      hostViolations.add(
        HostEvidenceViolation(
          'host_evidence_write_failed',
          'host fact/evidence persistence failed: ${issue.text}',
        ),
      );
    }
    if (task == null) {
      final deliveryView = DeliveryTaskStore.forSession(session).load();
      if (deliveryView.untrusted) {
        hostViolations.add(
          HostEvidenceViolation(
            'delivery_state_untrusted',
            'delivery task state is untrusted: '
                '${deliveryView.issues.join('; ')}',
          ),
        );
      }
      if (deliveryView.degraded) {
        hostViolations.add(
          HostEvidenceViolation(
            'delivery_state_degraded',
            'delivery task state is degraded: '
                '${deliveryView.issues.join('; ')}',
          ),
        );
      }
      if (deliveryView.writeBlocked) {
        hostViolations.add(
          const HostEvidenceViolation(
            'delivery_state_write_blocked',
            'delivery task state is damaged with no usable backup; writes '
                'are refused',
          ),
        );
      }
      if (session.deliveryTaskExpected) {
        hostViolations.add(
          const HostEvidenceViolation(
            'acceptance_task_missing',
            'an active delivery task is required for acceptance but no task '
                'record is available (missing/corrupt sidecar)',
          ),
        );
      }
    }

    if (task != null) {
      final taskCwd = subagentReport ? task.worktree.root : cwd;
      hostViolations.addAll(
        validateTaskBinding(session: session, task: task, cwd: taskCwd),
      );
      final proposals =
          evidenceProposals ?? proposalsFromTask(task);
      adjudication = HostEvidenceAdjudicator(
        now: at,
        allowFixtures: allowFixtures,
      ).adjudicate(
        journal: HostEvidenceJournal.forSession(session),
        task: task,
        proposals: proposals,
        cwd: taskCwd,
        now: at,
      );
      hostViolations.addAll(adjudication.violations);
      final observationAudit = hostAuditExecutionObservations(
        task: task,
        refs: task.evidenceRefs,
        now: at,
        cwd: taskCwd,
        checkExpiry: false,
      );
      hostViolations.addAll(observationAudit.violations);
      final authorizations = [
        ?authorizationProposal,
        ...authorizationProposals,
      ];
      for (final proposal in authorizations) {
        final result = HostAuthorizationGate(
          now: at,
          allowFixtures: allowFixtures,
        ).authorize(
          session: session,
          task: task,
          proposal: proposal,
          cwd: taskCwd,
          now: at,
        );
        authorization = result;
        if (!result.allowed) {
          hostViolations.addAll(result.violations);
        }
      }
      final needsRun = subagentReport
          ? requireVerifierRun
          : (requireVerifierRun || verdict.kind == VerdictKind.met);
      if (needsRun || verifierRunId != null) {
        final runViolations = _validateVerifierRun(
          session: session,
          task: task,
          verifierRunId: verifierRunId,
          cwd: taskCwd,
          independent: verifierIndependent,
          requireMet: verdict.kind == VerdictKind.met,
          at: at,
          expectedEvidenceDigest: expectedEvidenceDigest,
        );
        hostViolations.addAll(runViolations);
        if (runViolations.isEmpty && verifierRunId != null) {
          final view = HostEvidenceJournal.forSession(session).load();
          verifierRecord = view.byId[verifierRunId.trim()];
        }
      }
    }

    final mapped = <IntegrityViolation>[
      for (final violation in hostViolations)
        IntegrityViolation(violation.code, violation.detail),
    ];
    final combined = CompletionAssessment(
      snapshot: assessment.snapshot,
      delivered: assessment.delivered,
      fileChanges: assessment.fileChanges,
      config: assessment.config,
      matrix: assessment.matrix,
      violations: [...assessment.violations, ...mapped],
      testEvidence: assessment.testEvidence,
      delivery: assessment.delivery,
      testAssertionRewrites: assessment.testAssertionRewrites,
      machinePrecheck: assessment.machinePrecheck,
    );
    final decision = evaluateCompletionGate(
      assessment: combined,
      verdict: verdict,
      verifierIndependent: verifierIndependent,
      verifierRun: verifierRun,
    );
    return HostAcceptanceOutcome(
      assessment: combined,
      decision: decision,
      hostViolations: List.unmodifiable(hostViolations),
      verifierRecord: verifierRecord,
      authorization: authorization,
      evidence: adjudication,
    );
  }

  /// Whether the legacy ticket/ledger files are linked to [task] rather than
  /// deciding a phase on their own. Returns concrete violations when stale or
  /// belonging to another task/worktree.
  List<HostEvidenceViolation> validateLegacyBridge({
    required AgentSession session,
    required DeliveryTask task,
    required String cwd,
    DeliveryLedger? ledger,
  }) {
    final violations = <HostEvidenceViolation>[];
    if (ledger != null) {
      if (ledger.taskId != null &&
          ledger.taskId!.isNotEmpty &&
          ledger.taskId != task.taskId) {
        violations.add(
          HostEvidenceViolation(
            'legacy_ticket_task_mismatch',
            'the delivery ledger ticket belongs to task ${ledger.taskId}, '
                'not ${task.taskId}',
          ),
        );
      }
      if (!ledger.binding.sameAs(task.worktree)) {
        violations.add(
          HostEvidenceViolation(
            'legacy_ticket_worktree_mismatch',
            'the delivery ledger ticket is bound to ${ledger.binding}, not '
                '${task.worktree}',
          ),
        );
      }
    }
    final declaration = File(DeliveryLedger.taskFileFor(session));
    if (declaration.existsSync()) {
      try {
        final decoded = jsonDecode(declaration.readAsStringSync());
        if (decoded is Map) {
          final declaredTask = asText(decoded['taskId']);
          if (declaredTask != null &&
              declaredTask.isNotEmpty &&
              declaredTask != task.taskId) {
            violations.add(
              HostEvidenceViolation(
                'legacy_declaration_task_mismatch',
                'the legacy delivery declaration belongs to task '
                    '$declaredTask, not ${task.taskId}',
              ),
            );
          }
        }
      } on Object {
        violations.add(
          const HostEvidenceViolation(
            'legacy_declaration_unreadable',
            'the legacy delivery declaration could not be read',
          ),
        );
      }
    }
    return violations;
  }

  /// Rejects a model evidence proposal set before any verdict is reached;
  /// used by hosts/tools that want to answer a proposal immediately.
  HostEvidenceAdjudication adjudicateProposals({
    required AgentSession session,
    required DeliveryTask task,
    required List<HostEvidenceProposal> proposals,
    String? cwd,
    DateTime? now,
  }) => HostEvidenceAdjudicator(
    now: _at(now),
    allowFixtures: allowFixtures,
  ).adjudicate(
    journal: HostEvidenceJournal.forSession(session),
    task: task,
    proposals: proposals,
    cwd: cwd,
    now: _at(now),
  );
}

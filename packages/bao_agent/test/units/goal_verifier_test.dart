import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/util/cancel.dart';
import 'package:flutter_test/flutter_test.dart';

/// A verifier query that answers [answer] (slowly, if [delay] is set).
VerifierQuery answering(String answer, {Duration? delay}) =>
    ({
      required String system,
      required String prompt,
      CancelToken? cancel,
      int maxTokens = 600,
    }) async {
      if (delay != null) await Future<void>.delayed(delay);
      cancel?.check();
      return answer;
    };

const _condition = 'all tests pass';
const _goalId = 'goal-1';

/// A proposal bound to [_goalId]/[_condition] on `turn-1` at epoch 0.
GoalProposal boundProposal({
  List<String> evidenceRefs = const ['runs/42'],
  GoalProposalType proposalType = GoalProposalType.claimMet,
  String? note,
}) => GoalProposal(
  goalId: _goalId,
  turnId: 'turn-1',
  epoch: 0,
  objectiveDigest: objectiveDigestOf(_condition),
  proposalType: proposalType,
  evidenceRefs: evidenceRefs,
  note: note,
);

/// Resolves `runs/42` and nothing else.
String? resolve42(String ref) => ref == 'runs/42' ? '42 passed' : null;

GoalVerificationRequest request({
  List<String> evidence = const ['tests pass: 42 passed'],
  GoalProposal? proposal,
  String? workerSelfReport,
}) => GoalVerificationRequest(
  condition: _condition,
  evidence: evidence,
  proposal: proposal,
  goalId: _goalId,
  activeTurnId: 'turn-1',
  workerSelfReport: workerSelfReport,
);

void main() {
  group('settlement gate', () {
    test('only met allows settlement', () {
      expect(
        settlementAllowed(const VerifierVerdict(VerdictKind.met, reason: 'e')),
        isTrue,
      );
      expect(
        settlementAllowed(
          const VerifierVerdict(VerdictKind.notMet, reason: 'r'),
        ),
        isFalse,
      );
      expect(
        settlementAllowed(const VerifierVerdict.inconclusive('r')),
        isFalse,
      );
    });
  });

  group('parseVerifierVerdict', () {
    test('the strict shapes', () {
      expect(
        parseVerifierVerdict('{"verdict": "met", "reason": "tests pass"}').kind,
        VerdictKind.met,
      );
      final notMet = parseVerifierVerdict(
        '{"verdict": "not_met", "reason": "x fails", "gaps": ["x"]}',
      );
      expect(notMet.kind, VerdictKind.notMet);
      expect(notMet.gaps, ['x']);
      expect(
        parseVerifierVerdict(
          '{"verdict": "inconclusive", "reason": "no evidence"}',
        ).kind,
        VerdictKind.inconclusive,
      );
    });

    test('the legacy ok shape, strictly boolean', () {
      expect(
        parseVerifierVerdict('{"ok": true, "reason": "done"}').kind,
        VerdictKind.met,
      );
      expect(
        parseVerifierVerdict('{"ok": false, "reason": "no"}').kind,
        VerdictKind.notMet,
      );
      expect(
        parseVerifierVerdict('{"ok": "true", "reason": "done"}').kind,
        VerdictKind.inconclusive,
      );
    });

    test('empty, garbage, unknown and mistyped are inconclusive', () {
      for (final raw in [
        '',
        '   ',
        'no json here',
        '{"verdict": "probably", "reason": "x"}',
        '{"verdict": 1, "reason": "x"}',
        '{"reason": "x"}',
        '{"verdict": "met"}',
        '{"verdict": "met", "reason": "x", "ok": false}',
        '{"met": true, "reason": "x"}',
      ]) {
        final verdict = parseVerifierVerdict(raw);
        expect(verdict.kind, VerdictKind.inconclusive, reason: raw);
        expect(verdict.allowsSettlement, isFalse, reason: raw);
      }
    });

    test('not_met carries its gap back', () {
      final verdict = parseVerifierVerdict(
        '{"verdict": "not_met", "reason": "tests still fail"}',
      );
      expect(verdict.gaps, ['tests still fail']);
    });
  });

  group('QuickQueryGoalVerifier', () {
    test('met reaches the query and settles', () async {
      String? seenPrompt;
      final verifier = QuickQueryGoalVerifier(({
        required String system,
        required String prompt,
        CancelToken? cancel,
        int maxTokens = 600,
      }) async {
        seenPrompt = prompt;
        return '{"verdict": "met", "reason": "42 passed"}';
      });
      final verdict = await verifier.verify(request());
      expect(verdict.allowsSettlement, isTrue);
      expect(seenPrompt, contains('all tests pass'));
      expect(seenPrompt, contains('42 passed'));
    });

    test('an illegal answer is inconclusive, never met', () async {
      final verifier = QuickQueryGoalVerifier(answering('sure, done!'));
      final verdict = await verifier.verify(request());
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(settlementAllowed(verdict), isFalse);
    });

    test('a timeout is inconclusive', () async {
      final verifier = QuickQueryGoalVerifier(
        answering(
          '{"verdict": "met", "reason": "x"}',
          delay: const Duration(seconds: 30),
        ),
        timeout: const Duration(milliseconds: 10),
      );
      final verdict = await verifier.verify(request());
      expect(verdict.kind, VerdictKind.inconclusive);
    });

    test('a throwing query is inconclusive', () async {
      final verifier = QuickQueryGoalVerifier(
        ({
          required String system,
          required String prompt,
          CancelToken? cancel,
          int maxTokens = 600,
        }) async => throw StateError('boom'),
      );
      final verdict = await verifier.verify(request());
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(settlementAllowed(verdict), isFalse);
    });

    test('cancellation propagates instead of settling', () async {
      final verifier = QuickQueryGoalVerifier(
        answering(
          '{"verdict": "met", "reason": "x"}',
          delay: const Duration(seconds: 30),
        ),
      );
      final cancel = CancelToken()..cancel('test');
      await expectLater(
        verifier.verify(request(), cancel: cancel),
        throwsA(isA<Cancelled>()),
      );
    });

    test('no evidence is inconclusive, and the query is never spent', () async {
      var spent = 0;
      final verifier = QuickQueryGoalVerifier(({
        required String system,
        required String prompt,
        CancelToken? cancel,
        int maxTokens = 600,
      }) async {
        spent++;
        return '{"verdict": "met", "reason": "x"}';
      });
      final verdict = await verifier.verify(request(evidence: const []));
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(spent, 0);
    });

    test('a worker self-report is no evidence', () async {
      final verifier = QuickQueryGoalVerifier(
        answering('{"verdict": "met", "reason": "x"}'),
      );
      final verdict = await verifier.verify(
        request(evidence: const [], workerSelfReport: 'I did it, trust me'),
      );
      expect(verdict.kind, VerdictKind.inconclusive);
    });

    test('a proposal for another goal settles nothing', () async {
      final verifier = QuickQueryGoalVerifier(
        answering('{"verdict": "met", "reason": "x"}'),
        resolveEvidence: (ref) => 'released $ref',
      );
      final verdict = await verifier.verify(
        request(
          evidence: const [],
          proposal: GoalProposal(
            goalId: 'goal-2',
            turnId: 'turn-1',
            epoch: 0,
            objectiveDigest: objectiveDigestOf('ship it'),
            proposalType: GoalProposalType.claimMet,
            evidenceRefs: const ['rel/1'],
          ),
        ),
      );
      expect(verdict.kind, VerdictKind.inconclusive);
    });

    test('stale epoch, digest or turn settles nothing', () async {
      final verifier = QuickQueryGoalVerifier(
        answering('{"verdict": "met", "reason": "x"}'),
        resolveEvidence: resolve42,
      );
      for (final proposal in [
        GoalProposal(
          goalId: _goalId,
          turnId: 'turn-1',
          epoch: 99,
          objectiveDigest: objectiveDigestOf(_condition),
          proposalType: GoalProposalType.claimMet,
          evidenceRefs: const ['runs/42'],
        ),
        GoalProposal(
          goalId: _goalId,
          turnId: 'turn-1',
          epoch: 0,
          objectiveDigest: objectiveDigestOf('other'),
          proposalType: GoalProposalType.claimMet,
          evidenceRefs: const ['runs/42'],
        ),
        GoalProposal(
          goalId: _goalId,
          turnId: 'turn-0',
          epoch: 0,
          objectiveDigest: objectiveDigestOf(_condition),
          proposalType: GoalProposalType.claimMet,
          evidenceRefs: const ['runs/42'],
        ),
      ]) {
        final verdict = await verifier.verify(
          request(evidence: const [], proposal: proposal),
        );
        expect(verdict.kind, VerdictKind.inconclusive);
        expect(verdict.allowsSettlement, isFalse);
      }
    });

    test(
      'a bound proposal supplies resolved evidence, its note does not',
      () async {
        String? seenPrompt;
        final verifier = QuickQueryGoalVerifier(({
          required String system,
          required String prompt,
          CancelToken? cancel,
          int maxTokens = 600,
        }) async {
          seenPrompt = prompt;
          return '{"verdict": "met", "reason": "42 passed"}';
        }, resolveEvidence: resolve42);
        final verdict = await verifier.verify(
          request(
            evidence: const [],
            proposal: boundProposal(note: 'trust me, done'),
          ),
        );
        expect(verdict.allowsSettlement, isTrue);
        expect(seenPrompt, contains('42 passed'));
        expect(seenPrompt, isNot(contains('trust me')));
      },
    );

    test('unresolved refs are missing evidence, not invented', () async {
      final verifier = QuickQueryGoalVerifier(
        answering('{"verdict": "met", "reason": "x"}'),
        resolveEvidence: resolve42,
      );
      final verdict = await verifier.verify(
        request(
          evidence: const [],
          proposal: boundProposal(evidenceRefs: const ['runs/404']),
        ),
      );
      expect(verdict.kind, VerdictKind.inconclusive);
    });

    test('claimFailed is judged on evidence like any other', () async {
      final verifier = QuickQueryGoalVerifier(
        answering('{"verdict": "not_met", "reason": "cannot prove failed"}'),
        resolveEvidence: resolve42,
      );
      final verdict = await verifier.verify(
        request(
          evidence: const [],
          proposal: boundProposal(proposalType: GoalProposalType.claimFailed),
        ),
      );
      expect(verdict.kind, VerdictKind.notMet);
      expect(settlementAllowed(verdict), isFalse);
    });
  });

  group('evidence restriction', () {
    test('blanks dropped, capped, and self-report excluded', () {
      final from = request(
        evidence: const [' ', ' a ', ''],
        proposal: boundProposal(),
        workerSelfReport: 'trust me',
      );
      expect(from.effectiveEvidence(resolve42), ['a', '42 passed']);
      expect(restrictEvidence(const ['x', 'y'], maxItems: 1, maxChars: 1), [
        'x',
      ]);
    });

    test('a proposal bound to another goal contributes nothing', () {
      final from = request(
        evidence: const [],
        proposal: GoalProposal(
          goalId: 'goal-2',
          turnId: 'turn-1',
          epoch: 0,
          objectiveDigest: objectiveDigestOf(_condition),
          proposalType: GoalProposalType.claimMet,
          evidenceRefs: const ['runs/42'],
        ),
      );
      expect(from.effectiveEvidence(resolve42), isEmpty);
      expect(from.proposalBinds, isFalse);
    });

    test('tryFromJson mirrors AC1: malformed is null, never throws', () {
      final proposal = boundProposal(note: 'n');
      expect(GoalProposal.tryFromJson(proposal.toJson()), isNotNull);
      expect(
        GoalProposal.tryFromJson({...proposal.toJson(), 'epoch': 'x'}),
        isNull,
      );
      expect(
        GoalProposal.tryFromJson({...proposal.toJson(), 'proposalType': 'x'}),
        isNull,
      );
      expect(GoalProposal.tryFromJson(const {}), isNull);
    });
  });

  group('VerifierToolPolicy', () {
    test('only reading tools, never a writing or dispatching one', () {
      for (final name in VerifierToolPolicy.allowedTools) {
        expect(VerifierToolPolicy.allows(name), isTrue, reason: name);
      }
      for (final name in [
        'Write',
        'Edit',
        'NotebookEdit',
        'Bash',
        'Agent',
        'SendMessage',
        'EnterWorktree',
        'ExitPlanMode',
        'WebFetch',
        'mcp__x__delete',
      ]) {
        expect(VerifierToolPolicy.allows(name), isFalse, reason: name);
      }
      expect(VerifierToolPolicy.filter(['Read', 'Bash', 'Grep', 'Write']), [
        'Read',
        'Grep',
      ]);
    });
  });
}

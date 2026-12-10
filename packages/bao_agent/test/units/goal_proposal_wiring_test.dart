import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/util/cancel.dart';
import 'package:flutter_test/flutter_test.dart';

// AC1 -> AC2 wiring contract (see AgentEngine.proposeGoal and the
// `propose_goal_completion` control subtype): the kernel gate's accepted
// `GoalCompletionProposal`, as JSON, converts field-for-field into this
// package's `GoalProposal`, binds only to the current goal, and yields
// fail-closed verdicts when there is no proposal or no resolvable
// evidence. The engine-level write (session.goalProposal) is exercised
// in CI through the engine harness; these are the conversion/binding
// units it stands on.

const _condition = 'all tests pass';
const _goalId = 'goal-1';

/// The JSON `GoalCompletionProposal.toJson()` (kernel side) produces:
/// `kind`/`version`/`proposedAt` ride along and are ignored here.
Map<String, Object?> kernelProposalJson({
  int epoch = 0,
  String? digest,
  String turnId = 'turn-1',
  List<String> evidenceRefs = const ['runs/42'],
}) => {
  'kind': 'goal_completion_proposal',
  'version': 1,
  'goalId': _goalId,
  'turnId': turnId,
  'epoch': epoch,
  'objectiveDigest': digest ?? objectiveDigestOf(_condition),
  'proposalType': 'claimMet',
  'evidenceRefs': evidenceRefs,
  'proposedAt': '2026-10-05T10:00:00.000Z',
  'note': 'worker says done',
};

Future<String> _sayingMet({
  required String system,
  required String prompt,
  CancelToken? cancel,
  int maxTokens = 600,
}) => Future.value('{"verdict": "met", "reason": "evidence shows it"}');

void main() {
  group('kernel proposal conversion', () {
    test('a bound kernel proposal parses and binds', () {
      final proposal = GoalProposal.tryFromJson(kernelProposalJson());
      expect(proposal, isNotNull);
      expect(
        proposal!.bindsTo(
          goalId: _goalId,
          condition: _condition,
          epoch: 0,
          activeTurnId: 'turn-1',
        ),
        isTrue,
      );
      expect(proposal.evidenceRefs, ['runs/42']);
      expect(proposal.note, 'worker says done');
    });

    test('a stale epoch or digest does not bind', () {
      final oldEpoch = GoalProposal.tryFromJson(kernelProposalJson(epoch: 0))!;
      expect(
        oldEpoch.bindsTo(
          goalId: _goalId,
          condition: _condition,
          epoch: 1,
          activeTurnId: 'turn-1',
        ),
        isFalse,
      );
      final otherGoal = GoalProposal.tryFromJson(
        kernelProposalJson(digest: objectiveDigestOf('ship it')),
      )!;
      expect(
        otherGoal.bindsTo(
          goalId: _goalId,
          condition: _condition,
          epoch: 0,
          activeTurnId: 'turn-1',
        ),
        isFalse,
      );
    });

    test('toJson round-trips back to the same proposal', () {
      final proposal = GoalProposal.tryFromJson(kernelProposalJson())!;
      final again = GoalProposal.tryFromJson(proposal.toJson());
      expect(again?.toJson(), proposal.toJson());
    });

    test('a legacy-shaped record without a proposal parses to null', () {
      expect(
        GoalProposal.tryFromJson({
          'type': 'goal_status',
          'condition': _condition,
          'met': false,
          'sentinel': true,
        }),
        isNull,
      );
    });
  });

  group('fail-closed without proposal or evidence', () {
    test(
      'no proposal settles nothing, even if the query would say met',
      () async {
        final verifier = QuickQueryGoalVerifier(_sayingMet);
        final verdict = await verifier.verify(
          GoalVerificationRequest(condition: _condition),
        );
        expect(verdict.kind, VerdictKind.inconclusive);
        expect(settlementAllowed(verdict), isFalse);
      },
    );

    test(
      'unresolvable refs are missing evidence, not invented evidence',
      () async {
        final proposal = GoalProposal.tryFromJson(
          kernelProposalJson(evidenceRefs: const ['no/such/ref']),
        )!;
        final verifier = QuickQueryGoalVerifier(
          _sayingMet,
          resolveEvidence: (_) => null,
        );
        final verdict = await verifier.verify(
          GoalVerificationRequest(
            condition: _condition,
            proposal: proposal,
            goalId: _goalId,
            epoch: 0,
            activeTurnId: 'turn-1',
            workerSelfReport: 'trust me, it passes',
          ),
        );
        expect(verdict.kind, VerdictKind.inconclusive);
      },
    );

    test('only resolved refs reach the verifier as evidence', () async {
      final proposal = GoalProposal.tryFromJson(kernelProposalJson())!;
      final request = GoalVerificationRequest(
        condition: _condition,
        proposal: proposal,
        goalId: _goalId,
        epoch: 0,
        activeTurnId: 'turn-1',
        workerSelfReport: 'trust me, it passes',
      );
      expect(
        request.effectiveEvidence(
          (ref) => ref == 'runs/42' ? '42 passed' : null,
        ),
        ['42 passed'],
      );
    });
  });
}

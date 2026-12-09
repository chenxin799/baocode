import 'dart:convert';

import 'package:baocode/kernel/goal_settlement.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter_test/flutter_test.dart';

GoalVerdict verdict(
  GoalSettlement s,
  String proposalId,
  String turnId, {
  String verdictId = 'v1',
  GoalBinding? binding,
  bool met = true,
}) => (
  verdictId: verdictId,
  proposalId: proposalId,
  turnId: turnId,
  binding: binding ?? s.binding,
  met: met,
  reason: 'checked',
);

GoalCompletionProposal proposalFor(GoalSettlement s, String turnId) =>
    s.goal!.proposalFor(
      turnId: turnId,
      proposalType: GoalProposalType.claimMet,
      evidenceRefs: const ['test:kernel'],
    );

void main() {
  final t0 = DateTime.utc(2026, 10, 5, 10);
  final t1 = DateTime.utc(2026, 10, 5, 11);

  group('goal settlement CAS', () {
    test('objective change rejects the old conclusion', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      s.setObjective('tests pass', setAt: t0);
      final p = proposalFor(s, 't1');
      expect(s.propose('p1', p), isTrue);

      s.setObjective('tests pass and lint clean', setAt: t1);

      final outcome = s.settleMet(
        'p1',
        verdict(s, 'p1', 't1', binding: bindingOfProposal(p)),
      );
      expect(outcome, GoalSettlementOutcome.stale);
      expect(s.state, GoalState.active);
      expect(s.condition, 'tests pass and lint clean');
      expect(appended.last.kind, 'stale');
      expect(appended.last.staleReason, 'stale-epoch');
    });

    test('digest mismatch alone is stale even at the current epoch', () {
      final s = GoalSettlement();
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      final forged = (
        goalId: s.goalId,
        epoch: s.epoch,
        objectiveDigest: KernelGoal.objectiveDigestOf('other condition'),
      );
      expect(
        s.settleMet('p1', verdict(s, 'p1', 't1', binding: forged)),
        GoalSettlementOutcome.stale,
      );
      expect(s.state, GoalState.active);
    });

    test('same epoch and same digest settles exactly once', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);

      expect(
        s.settleMet('p1', verdict(s, 'p1', 't1')),
        GoalSettlementOutcome.settled,
      );
      expect(s.state, GoalState.met);
      expect(appended.where((e) => e.kind == 'settled'), hasLength(1));
    });

    test('duplicate verdict is idempotent', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      final v = verdict(s, 'p1', 't1');
      expect(s.settleMet('p1', v), GoalSettlementOutcome.settled);
      expect(s.settleMet('p1', v), GoalSettlementOutcome.duplicate);
      expect(s.state, GoalState.met);
      expect(appended.where((e) => e.kind == 'settled'), hasLength(1));
      expect(appended.last.kind, 'duplicate');
    });

    test('a fresh verdict after settlement is stale (not active)', () {
      final s = GoalSettlement();
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      expect(s.propose('p2', proposalFor(s, 't1')), isTrue);
      expect(
        s.settleMet('p1', verdict(s, 'p1', 't1')),
        GoalSettlementOutcome.settled,
      );
      final outcome = s.settleMet(
        'p2',
        verdict(s, 'p2', 't1', verdictId: 'v2'),
      );
      expect(outcome, GoalSettlementOutcome.stale);
      expect(s.history.last.staleReason, 'not-active');
      expect(s.state, GoalState.met);
    });

    test(
      'reopen and resume bump the epoch; proposals against either go stale',
      () {
        final s = GoalSettlement();
        s.setObjective('tests pass', setAt: t0);
        final admitted = s.binding;
        expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
        expect(
          s.settleMet('p1', verdict(s, 'p1', 't1', binding: admitted)),
          GoalSettlementOutcome.settled,
        );

        // Reopen (same condition, terminal -> active) at a new set time:
        // the settled goal's new epoch rejects pre-reopen verdicts.
        s.setObjective('tests pass', setAt: t1);
        expect(s.epoch, admitted.epoch + 1);
        expect(s.state, GoalState.active);
        expect(s.propose('p2', proposalFor(s, 't2')), isTrue);
        expect(
          s.settleMet(
            'p2',
            verdict(s, 'p2', 't2', verdictId: 'v2', binding: admitted),
          ),
          GoalSettlementOutcome.stale,
        );

        // Resume is a new execution generation for the same objective.
        final beforeResume = s.binding;
        s.resume();
        expect(s.epoch, beforeResume.epoch + 1);
        expect(s.condition, 'tests pass');
        expect(s.propose('p3', proposalFor(s, 't3')), isTrue);
        expect(
          s.settleMet(
            'p3',
            verdict(s, 'p3', 't3', verdictId: 'v3', binding: beforeResume),
          ),
          GoalSettlementOutcome.stale,
        );
        expect(s.state, GoalState.active);
      },
    );

    test('a late packet leaves a stale trace and never overwrites', () {
      final s = GoalSettlement();
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('old', proposalFor(s, 't0')), isTrue);
      final first = s.binding;
      s.setObjective('ship it', setAt: t1);
      expect(s.propose('new', proposalFor(s, 't1')), isTrue);
      expect(
        s.settleMet('new', verdict(s, 'new', 't1', verdictId: 'v-new')),
        GoalSettlementOutcome.settled,
      );

      final entries = s.history.length;
      final outcome = s.settleMet(
        'old',
        verdict(s, 'old', 't0', verdictId: 'v-old', binding: first),
      );
      expect(outcome, GoalSettlementOutcome.stale);
      expect(s.condition, 'ship it');
      expect(s.state, GoalState.met);
      // The late arrival is still in the ledger as its own line.
      expect(s.history.length, entries + 1);
      expect(s.history.last.kind, 'stale');
      expect(s.history.last.verdictId, 'v-old');
    });

    test('waiting projections never advance the epoch', () {
      final s = GoalSettlement();
      s.setObjective('tests pass', setAt: t0);
      final before = s.epoch;
      s.noteWaiting(); // permission / questionnaire / background projection
      s.noteWaiting();
      expect(s.epoch, before);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      expect(
        s.settleMet('p1', verdict(s, 'p1', 't1')),
        GoalSettlementOutcome.settled,
      );
    });

    test('settlement against a missing goal or unknown proposal is stale', () {
      final s = GoalSettlement();
      expect(
        s.settleMet('p1', (
          verdictId: 'v1',
          proposalId: 'p1',
          turnId: 't1',
          binding: (goalId: 'g1', epoch: 1, objectiveDigest: 'x'),
          met: true,
          reason: null,
        )),
        GoalSettlementOutcome.stale,
      );
      s.setObjective('tests pass', setAt: t0);
      expect(
        s.settleMet('nope', verdict(s, 'nope', 't1')),
        GoalSettlementOutcome.stale,
      );
      expect(s.history.last.staleReason, 'unknown-proposal');
      expect(s.state, GoalState.active);
    });

    test('a verdict for another turn than its proposal is stale', () {
      final s = GoalSettlement();
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      expect(
        s.settleMet('p1', verdict(s, 'p1', 't2')),
        GoalSettlementOutcome.stale,
      );
      expect(s.state, GoalState.active);
    });

    test('a proposal minted against an old binding is not admitted', () {
      final s = GoalSettlement();
      s.setObjective('tests pass', setAt: t0);
      final stale = proposalFor(s, 't1');
      s.setObjective('ship it', setAt: t1);
      expect(s.propose('p1', stale), isFalse);
      expect(s.history.last.kind, 'stale');
      expect(s.history.last.staleReason, 'stale-epoch');
    });

    test('whitespace around the condition does not change its digest', () {
      final s = GoalSettlement();
      final a = s.setObjective('  tests pass  ', setAt: t0);
      expect(a.objectiveDigest, KernelGoal.objectiveDigestOf('tests pass'));
    });
  });

  group('legacy migration and replay', () {
    test('a pre-AC1 goal admits at epoch 0; first mutation promotes it', () {
      final s = GoalSettlement();
      final kept = KernelGoal('lint clean', checks: 1, lastReason: '3 left');
      final admitted = s.admitLegacy(kept);
      expect(admitted.epoch, 0);
      expect(admitted.goalId, isNull);
      expect(
        admitted.objectiveDigest,
        KernelGoal.objectiveDigestOf('lint clean'),
      );
      expect(s.binding, admitted);

      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      expect(
        s.settleMet('p1', verdict(s, 'p1', 't1', binding: admitted)),
        GoalSettlementOutcome.settled,
      );

      final s2 = GoalSettlement();
      s2.admitLegacy(kept);
      final promoted = s2.setObjective('lint clean', setAt: t0);
      expect(promoted.epoch, 1);
    });

    test('ledger entries round-trip through JSON and replay to same state', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      s.setObjective('tests pass', setAt: t0);
      expect(s.propose('p1', proposalFor(s, 't1')), isTrue);
      s.settleMet('p1', verdict(s, 'p1', 't1'));
      s.setObjective('ship it', setAt: t1); // reopen under a new condition
      s.resume();

      final lines = [
        for (final e in appended) jsonEncode(ledgerEntryToJson(e)),
      ];
      final entries = [
        for (final line in lines)
          ledgerEntryFromJson(jsonDecode(line) as Map<String, Object?>),
      ];
      final replayed = GoalSettlement.replay(entries);
      expect(replayed.goalId, s.goalId);
      expect(replayed.condition, s.condition);
      expect(replayed.epoch, s.epoch);
      expect(replayed.state, s.state);
      expect(replayed.binding, s.binding);
    });

    test('replay of a legacy line restores its kept state', () {
      final s = GoalSettlement();
      s.admitLegacy(KernelGoal('tests pass', state: GoalState.met));
      final replayed = GoalSettlement.replay(s.history);
      expect(replayed.state, GoalState.met);
      expect(replayed.epoch, 0);
      expect(replayed.condition, 'tests pass');
    });
  });
}

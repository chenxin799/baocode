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

void main() {
  group('goal settlement CAS', () {
    test('objective change rejects the old conclusion', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      final admitted = s.setObjective('g1', 'tests pass');
      s.propose('p1', 't1', admitted);

      s.setObjective('g1', 'tests pass and lint clean');

      final outcome = s.settle('p1', verdict(s, 'p1', 't1', binding: admitted));
      expect(outcome, GoalSettlementOutcome.stale);
      expect(s.state, GoalState.active);
      expect(s.condition, 'tests pass and lint clean');
      expect(appended.last.kind, 'stale');
      expect(appended.last.staleReason, 'stale-epoch');
    });

    test('digest mismatch alone is stale even at the current epoch', () {
      final s = GoalSettlement();
      s.setObjective('g1', 'tests pass');
      final forged = (
        goalId: 'g1',
        epoch: s.epoch,
        objectiveDigest: objectiveDigest('other condition'),
      );
      s.propose('p1', 't1', s.binding);
      expect(
        s.settle('p1', verdict(s, 'p1', 't1', binding: forged)),
        GoalSettlementOutcome.stale,
      );
      expect(s.state, GoalState.active);
    });

    test('same epoch and same digest settles exactly once', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      final admitted = s.setObjective('g1', 'tests pass');
      s.propose('p1', 't1', admitted);

      expect(
        s.settle('p1', verdict(s, 'p1', 't1', binding: admitted)),
        GoalSettlementOutcome.settled,
      );
      expect(s.state, GoalState.met);
      expect(s.epoch, admitted.epoch);
      expect(appended.where((e) => e.kind == 'settled'), hasLength(1));
    });

    test('duplicate verdict is idempotent', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      s.setObjective('g1', 'tests pass');
      s.propose('p1', 't1', s.binding);
      final v = verdict(s, 'p1', 't1');
      expect(s.settle('p1', v), GoalSettlementOutcome.settled);
      expect(s.settle('p1', v), GoalSettlementOutcome.duplicate);
      expect(s.state, GoalState.met);
      expect(appended.where((e) => e.kind == 'settled'), hasLength(1));
      expect(appended.last.kind, 'duplicate');
    });

    test('a fresh verdict after settlement is stale (not active)', () {
      final s = GoalSettlement();
      s.setObjective('g1', 'tests pass');
      s.propose('p1', 't1', s.binding);
      s.propose('p2', 't1', s.binding);
      expect(
        s.settle('p1', verdict(s, 'p1', 't1')),
        GoalSettlementOutcome.settled,
      );
      final outcome = s.settle('p2', verdict(s, 'p2', 't1', verdictId: 'v2'));
      expect(outcome, GoalSettlementOutcome.stale);
      expect(s.history.last.staleReason, 'not-active');
      expect(s.state, GoalState.met);
    });

    test(
      'reopen and resume bump the epoch; proposals against either go stale',
      () {
        final s = GoalSettlement();
        final admitted = s.setObjective('g1', 'tests pass');
        s.propose('p1', 't1', admitted);
        expect(
          s.settle('p1', verdict(s, 'p1', 't1', binding: admitted)),
          GoalSettlementOutcome.settled,
        );

        // Reopen (same condition, terminal -> active): the settled goal's
        // new epoch rejects verdicts admitted for the pre-reopen epoch.
        s.setObjective('g1', 'tests pass');
        expect(s.epoch, admitted.epoch + 1);
        expect(s.state, GoalState.active);
        s.propose('p2', 't2', s.binding);
        expect(
          s.settle(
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
        s.propose('p3', 't3', s.binding);
        expect(
          s.settle(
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
      final first = s.setObjective('g1', 'tests pass');
      s.propose('old', 't0', first);
      s.setObjective('g1', 'ship it');
      s.propose('new', 't1', s.binding);
      expect(
        s.settle('new', verdict(s, 'new', 't1', verdictId: 'v-new')),
        GoalSettlementOutcome.settled,
      );

      final entries = s.history.length;
      final outcome = s.settle(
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
      final admitted = s.setObjective('g1', 'tests pass');
      s.noteWaiting(); // permission / questionnaire / background projection
      s.noteWaiting();
      expect(s.epoch, admitted.epoch);
      s.propose('p1', 't1', admitted);
      expect(
        s.settle('p1', verdict(s, 'p1', 't1', binding: admitted)),
        GoalSettlementOutcome.settled,
      );
    });

    test('settlement against a missing goal or unknown proposal is stale', () {
      final s = GoalSettlement();
      expect(
        s.settle('p1', (
          verdictId: 'v1',
          proposalId: 'p1',
          turnId: 't1',
          binding: (goalId: 'g1', epoch: 1, objectiveDigest: 'x'),
          met: true,
          reason: null,
        )),
        GoalSettlementOutcome.stale,
      );
      s.setObjective('g1', 'tests pass');
      expect(
        s.settle('nope', verdict(s, 'nope', 't1')),
        GoalSettlementOutcome.stale,
      );
      expect(s.history.last.staleReason, 'unknown-proposal');
      expect(s.state, GoalState.active);
    });

    test('a verdict for another turn than its proposal is stale', () {
      final s = GoalSettlement();
      s.setObjective('g1', 'tests pass');
      s.propose('p1', 't1', s.binding);
      expect(
        s.settle('p1', verdict(s, 'p1', 't2')),
        GoalSettlementOutcome.stale,
      );
      expect(s.state, GoalState.active);
    });
  });

  group('legacy migration and replay', () {
    test('a pre-AC3 goal admits at epoch 0; first mutation promotes it', () {
      final s = GoalSettlement();
      final kept = KernelGoal('lint clean', checks: 1, lastReason: '3 left');
      final admitted = s.admitLegacy('g1', kept);
      expect(admitted.epoch, 0);
      expect(admitted.objectiveDigest, objectiveDigest('lint clean'));
      expect(s.binding, admitted);

      s.propose('p1', 't1', admitted);
      expect(
        s.settle('p1', verdict(s, 'p1', 't1', binding: admitted)),
        GoalSettlementOutcome.settled,
      );

      final s2 = GoalSettlement();
      s2.admitLegacy('g1', kept);
      final promoted = s2.setObjective('g1', 'lint clean');
      expect(promoted.epoch, 1);
    });

    test('ledger entries round-trip through JSON and replay to same state', () {
      final appended = <GoalLedgerEntry>[];
      final s = GoalSettlement(append: appended.add);
      s.setObjective('g1', 'tests pass');
      final admitted = s.binding;
      s.propose('p1', 't1', admitted);
      s.settle('p1', verdict(s, 'p1', 't1', binding: admitted));
      s.setObjective('g1', 'ship it'); // reopen under a new condition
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
      s.admitLegacy('g1', KernelGoal('tests pass', state: GoalState.met));
      final replayed = GoalSettlement.replay(s.history);
      expect(replayed.state, GoalState.met);
      expect(replayed.epoch, 0);
      expect(replayed.condition, 'tests pass');
    });
  });
}

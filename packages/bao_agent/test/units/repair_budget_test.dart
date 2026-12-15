import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/engine/repair_budget.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('default budget allows at most two automatic rework rounds', () {
    final budget = RepairBudget();
    expect(budget.maxRounds, 2);
    expect(budget.canRework, isTrue);
    expect(budget.consume(), isTrue);
    expect(budget.used, 1);
    expect(budget.consume(), isTrue);
    expect(budget.used, 2);
    expect(budget.exhausted, isTrue);
    expect(budget.consume(), isFalse);
    expect(budget.used, 2);
    expect(budget.remaining, 0);
    expect(budget.toJson()['exhausted'], isTrue);
    budget.reset();
    expect(budget.used, 0);
    expect(budget.canRework, isTrue);
  });

  test('a stricter existing limit is kept', () {
    final budget = RepairBudget(maxRounds: 1);
    expect(budget.consume(), isTrue);
    expect(budget.consume(), isFalse);
    expect(RepairBudget(maxRounds: 0).canRework, isFalse);
  });

  test('only not_met with explicit gaps is repairable', () {
    expect(
      RepairBudget.isRepairable(
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['  x fails ', 'y fails', 'x fails'],
        ),
      ),
      isTrue,
    );
    expect(
      RepairBudget.gapsFor(
        const VerifierVerdict(
          VerdictKind.notMet,
          reason: 'r',
          gaps: ['  x fails ', 'y fails', 'x fails'],
        ),
      ),
      ['x fails', 'y fails'],
    );
    expect(
      RepairBudget.isRepairable(
        const VerifierVerdict(VerdictKind.notMet, reason: 'something wrong'),
      ),
      isFalse,
    );
    expect(
      RepairBudget.isRepairable(
        const VerifierVerdict.inconclusive('timeout', code: 'timeout'),
      ),
      isFalse,
    );
    expect(
      RepairBudget.isRepairable(
        const VerifierVerdict(VerdictKind.met, reason: 'ok'),
      ),
      isFalse,
    );
  });
}

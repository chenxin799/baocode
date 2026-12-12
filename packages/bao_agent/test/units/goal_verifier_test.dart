import 'package:bao_agent/src/engine/goal_verifier.dart';
import 'package:bao_agent/src/util/cancel.dart';
import 'package:flutter_test/flutter_test.dart';

/// A verifier query answering [answer], slowly when [delay] is set.
VerifierQuery answering(String answer, {Duration? delay}) =>
    ({
      required String system,
      required String prompt,
      CancelToken? cancel,
      int maxTokens = 600,
    }) async {
      if (delay != null) {
        final waiting = Future<void>.delayed(delay);
        if (cancel case final token?) {
          await token.guard(waiting);
        } else {
          await waiting;
        }
      }
      cancel?.check();
      return answer;
    };

const _condition = 'all tests pass';
const _evidence = '42 passed';

void main() {
  group('parseVerifierVerdict (AC2: strict, fail-closed)', () {
    test('legal met and the legacy ok shape settle', () {
      final met = parseVerifierVerdict(
        '{"verdict": "met", "reason": "tests pass"}',
      );
      expect(met.kind, VerdictKind.met);
      expect(met.reason, 'tests pass');
      expect(met.allowsSettlement, isTrue);
      expect(met.code, isNull);

      final legacy = parseVerifierVerdict('{"ok": true, "reason": "done"}');
      expect(legacy.kind, VerdictKind.met);
      expect(legacy.allowsSettlement, isTrue);

      final notMet = parseVerifierVerdict(
        '{"verdict": "not_met", "reason": "tests fail", "gaps": ["x"]}',
      );
      expect(notMet.kind, VerdictKind.notMet);
      expect(notMet.gaps, ['x']);
    });

    test('inconclusive verdict is preserved with a code when given', () {
      final v = VerifierVerdict.inconclusive('no signal', code: 'timeout');
      expect(v.kind, VerdictKind.inconclusive);
      expect(v.toJson(), {
        'verdict': 'inconclusive',
        'reason': 'no signal',
        'code': 'timeout',
      });
    });

    test('empty, non-json, unknown, mistyped, contradictory and met-without-'
        'reason are all schema_error', () {
      for (final raw in [
        '',
        '   ',
        'no json here',
        '{"verdict": "probably", "reason": "x"}',
        '{"verdict": 1, "reason": "x"}',
        '{"reason": "x"}',
        '{"verdict": "met"}',
        '{"verdict": "met", "reason": "x", "ok": false}',
        '{"ok": "true", "reason": "x"}',
        '{"ok": 1, "reason": "x"}',
        '{"verdict": "not_met", "reason": "x", "ok": true}',
      ]) {
        final verdict = parseVerifierVerdict(raw);
        expect(verdict.kind, VerdictKind.inconclusive, reason: raw);
        expect(verdict.code, 'schema_error', reason: raw);
        expect(verdict.allowsSettlement, isFalse, reason: raw);
      }
    });

    test('not_met with no gaps falls back to its normalized reason', () {
      final verdict = parseVerifierVerdict(
        '{"verdict": "not_met", "reason": "tests still fail"}',
      );
      expect(verdict.gaps, ['tests still fail']);
    });
  });

  group('gap fingerprint', () {
    test('whitespace, order and duplicates do not change it', () {
      final a = gapFingerprint(const ['x fails', 'y fails']);
      final b = gapFingerprint(const ['  y   fails  ', 'x fails', 'y fails']);
      expect(a, b);
    });

    test('a different gap gives a different fingerprint', () {
      expect(
        gapFingerprint(const ['x fails']),
        isNot(gapFingerprint(const ['z fails'])),
      );
    });
  });

  group('QuickQueryGoalVerifier (AC1: fail-closed at the port)', () {
    test('timeout is inconclusive with code timeout', () async {
      final verifier = QuickQueryGoalVerifier(
        answering(
          '{"verdict": "met", "reason": "x"}',
          delay: const Duration(seconds: 30),
        ),
        timeout: const Duration(milliseconds: 10),
      );
      final verdict = await verifier.verify(_condition, _evidence);
      expect(verdict.kind, VerdictKind.inconclusive);
      expect(verdict.code, 'timeout');
    });

    test(
      'a non-Cancelled exception is inconclusive with code verifier_error',
      () async {
        final verifier = QuickQueryGoalVerifier(({
          required String system,
          required String prompt,
          CancelToken? cancel,
          int maxTokens = 600,
        }) async {
          throw StateError('boom');
        });
        final verdict = await verifier.verify(_condition, _evidence);
        expect(verdict.kind, VerdictKind.inconclusive);
        expect(verdict.code, 'verifier_error');
      },
    );

    test('empty evidence is inconclusive without spending a query', () async {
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
      final verdict = await verifier.verify(_condition, '  ');
      expect(verdict.code, 'empty_evidence');
      expect(spent, 0);
    });

    test('Cancelled is rethrown, never turned into a verdict', () async {
      final verifier = QuickQueryGoalVerifier(
        answering(
          '{"verdict": "met", "reason": "x"}',
          delay: const Duration(seconds: 30),
        ),
      );
      final cancel = CancelToken()..cancel('test');
      await expectLater(
        verifier.verify(_condition, _evidence, cancel: cancel),
        throwsA(isA<Cancelled>()),
      );
    });
  });
}

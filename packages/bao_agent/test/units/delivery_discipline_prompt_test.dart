import 'package:bao_agent/src/prompts/system_prompt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final core = coreInstructions(productName: 'BaoCode');
  final lower = core.toLowerCase();
  final assembled = defaultCoreSystemPrompt();

  test('skill-first: load a fitting skill before the work', () {
    expect(lower, contains('skills first'));
    expect(lower, contains('a listed skill fits it'));
    // Same order the Skill tool's own prompt gives: load it first.
    expect(core, contains('load it with the Skill tool before anything else'));
    expect(lower, contains('do not name a skill you did not load'));
  });

  test('time-awareness: check what changes with time against today', () {
    expect(lower, contains("today's date"));
    for (final word in ['versions', 'apis', 'recent changes']) {
      expect(lower, contains(word));
    }
    expect(lower, contains('check the current state'));
    expect(lower, contains('never guess it from memory'));
  });

  test('self-contained: the final reply stands alone', () {
    expect(lower, contains('stand alone'));
    expect(lower, contains('without going back through your earlier turns'));
    expect(lower, contains('how you checked it'));
    expect(lower, contains('could not check'));
  });

  test('phase updates: at turning points, not every small step', () {
    expect(lower, contains('turning points'));
    expect(lower, contains('not at every small step'));
  });

  test('silent trial and error never overrides honesty', () {
    expect(lower, contains('keep the trial and error to yourself'));
    expect(lower, contains('what truly blocks you'));
    expect(lower, contains('this never overrides honesty'));
    expect(lower, contains('never say a check passed that you did not run'));
  });

  test('the honesty section is intact', () {
    expect(core, contains('# Honesty over agreement'));
    expect(
      core,
      contains(
        'What is true matters more than what the user hopes to hear. Give '
        'plain technical facts without flattery or needless praise, and say '
        'so when the evidence goes against what the user thinks, politely. '
        'When you are not sure, find out before you agree. Say how things '
        'went as they went: a test that failed failed, a step skipped was '
        'skipped.',
      ),
    );
  });

  test('the artifact completion contract is intact', () {
    expect(core, contains('# Artifact Completion Contract'));
    for (final part in [
      'write a brief acceptance checklist',
      'Commit to one coherent design direction up front',
      'preserve any supplied template',
      'before any collateral improvements',
      'Validate functionality first, then visual acceptability',
      'at most two render-and-inspect rounds in total',
    ]) {
      expect(core, contains(part));
    }
  });

  test('the discipline comes before the artifact contract, in the default', () {
    expect(
      core.indexOf('# Getting it right the first time'),
      lessThan(core.indexOf('# Artifact Completion Contract')),
    );
    expect(
      assembled,
      startsWith('You are the coding agent built into BaoCode.'),
    );
    expect(assembled, contains(core));
  });
}

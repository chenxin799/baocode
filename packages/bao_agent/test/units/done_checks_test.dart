import 'dart:io';

import 'package:bao_agent/src/engine/done_checks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('done-checks-test-');
  });

  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  String write(String name, String contents) {
    final file = File(p.join(temp.path, name))
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);
    return file.path;
  }

  List<DoneCriterion> criteria(Object check, {String text = 'a criterion'}) =>
      parseDoneWhen([
        {'text': text, 'check': check},
      ]);

  DoneCheckResult only(List<DoneCheckResult> results) {
    expect(results, hasLength(1));
    return results.single;
  }

  test('file_exists passes when the file exists, fails when it is gone', () {
    write('ok.txt', '');
    final exists = only(runDoneChecks(
      criteria({'kind': 'file_exists', 'file': 'ok.txt'}),
      temp.path,
    ));
    expect(exists.passed, isTrue);
    expect(exists.unchecked, isFalse);

    final gone = only(runDoneChecks(
      criteria({'kind': 'file_exists', 'file': 'missing.txt'}),
      temp.path,
    ));
    expect(gone.passed, isFalse);
    expect(gone.unchecked, isTrue);
    expect(gone.detail, contains('missing.txt'));
  });

  test('contains passes for all needles and fails when one is missing', () {
    write('note.txt', 'alpha beta gamma');
    final check = {'kind': 'contains', 'file': 'note.txt', 'all': ['alpha', 'gamma']};
    final pass = only(runDoneChecks(criteria(check), temp.path));
    expect(pass.passed, isTrue);
    expect(pass.detail, isEmpty);

    final fail = only(runDoneChecks(
      criteria({'kind': 'contains', 'file': 'note.txt', 'all': ['alpha', 'delta']}),
      temp.path,
    ));
    expect(fail.passed, isFalse);
    expect(fail.unchecked, isFalse);
    expect(fail.detail, contains('delta'));
  });

  test('not_contains passes when absent and fails when present', () {
    write('note.txt', 'alpha TODO beta');
    final pass = only(runDoneChecks(
      criteria({'kind': 'not_contains', 'file': 'note.txt', 'any': ['FIXME']}),
      temp.path,
    ));
    expect(pass.passed, isTrue);

    final fail = only(runDoneChecks(
      criteria({'kind': 'not_contains', 'file': 'note.txt', 'any': ['TODO']}),
      temp.path,
    ));
    expect(fail.passed, isFalse);
    expect(fail.detail, contains('TODO'));
  });

  test('heading passes and fails on Markdown headings', () {
    write('doc.md', '# Intro\n## Details\nSome body text\n### Notes ##\n');
    final pass = only(runDoneChecks(
      criteria({'kind': 'heading', 'file': 'doc.md', 'all': ['Intro', 'Notes']}),
      temp.path,
    ));
    expect(pass.passed, isTrue);

    final fail = only(runDoneChecks(
      criteria({'kind': 'heading', 'file': 'doc.md', 'all': ['Body']}),
      temp.path,
    ));
    expect(fail.passed, isFalse);
    expect(fail.detail, contains('Body'));
  });

  test('relative paths resolve against the given cwd', () {
    write(p.join('sub', 'file.txt'), 'hello');
    final result = only(runDoneChecks(
      criteria({'kind': 'contains', 'file': p.join('sub', 'file.txt'), 'all': ['hello']}),
      temp.path,
    ));
    expect(result.passed, isTrue);
  });

  test('a file over 32MiB is unchecked, not failed', () {
    write('big.txt', 'x' * (maxDoneCheckBytes + 1));
    final result = only(runDoneChecks(
      criteria({'kind': 'contains', 'file': 'big.txt', 'all': ['x']}),
      temp.path,
    ));
    expect(result.passed, isFalse);
    expect(result.unchecked, isTrue);
    expect(result.detail, contains('32.0 MB'));
  });

  test('a directory is unchecked rather than failed', () {
    Directory(p.join(temp.path, 'adir')).createSync();
    final result = only(runDoneChecks(
      criteria({'kind': 'contains', 'file': 'adir', 'all': ['x']}),
      temp.path,
    ));
    expect(result.unchecked, isTrue);
  });

  test('matchDeliverable supports exact, suffix and unique same-name paths', () {
    final files = [
      'repo/docs/readme.md',
      'repo/src/main.dart',
    ];
    expect(matchDeliverable('repo/src/main.dart', files), 'repo/src/main.dart');
    expect(matchDeliverable('src/main.dart', files), 'repo/src/main.dart');
    expect(matchDeliverable('main.dart', files), 'repo/src/main.dart');
    expect(matchDeliverable('other.dart', files), isNull);
    expect(matchDeliverable('readme.md', [...files, 'other/readme.md']), isNull);
  });

  test('schema validation rejects incomplete checks with what is missing', () {
    expect(
      checkProblem({'text': 'x', 'check': {'kind': 'contains', 'file': 'f'}}),
      contains('all'),
    );
    expect(
      checkProblem({'text': 'x', 'check': {'kind': 'heading', 'file': 'f'}}),
      contains('all'),
    );
    expect(
      checkProblem({'text': 'x', 'check': {'kind': 'not_contains', 'file': 'f'}}),
      contains('any'),
    );
    expect(
      checkProblem({'text': 'x', 'check': {'kind': 'file_exists', 'file': ''}}),
      contains('file'),
    );
    expect(
      checkProblem({'text': 'x', 'check': {'kind': 'contains', 'file': 'f', 'all': []}}),
      contains('all'),
    );
    expect(
      () => parseDoneWhen([
        {'text': 'x', 'check': {'kind': 'contains', 'file': 'f'}},
      ]),
      throwsArgumentError,
    );
  });

  test('criteria without checks parse and produce no precheck', () {
    final parsed = parseDoneWhen(['plain text', {'text': 'no check'}]);
    expect(parsed, hasLength(2));
    expect(runDoneChecks(parsed, temp.path), isEmpty);
    expect(precheckSection(const []), isNull);
  });

  test('delivery tiers follow the heavy rule and its boundaries', () {
    DeliveryTier tier(int files, int bytes) =>
        deliveryTierFor(fileCount: files, totalBytes: bytes);

    // Light: below both the many-files count and the byte floor.
    expect(tier(0, 0), DeliveryTier.light);
    expect(tier(1, 1), DeliveryTier.light);
    expect(tier(19, heavyDeliveryManyFilesBytes - 1), DeliveryTier.light);
    expect(tier(1, heavyDeliveryManyFilesBytes - 1), DeliveryTier.light);

    // Standard: at the byte floor without the file count, many small
    // files, or just under the heavy byte total.
    expect(tier(1, heavyDeliveryManyFilesBytes), DeliveryTier.standard);
    expect(tier(19, heavyDeliveryManyFilesBytes), DeliveryTier.standard);
    expect(tier(20, heavyDeliveryManyFilesBytes - 1), DeliveryTier.standard);
    expect(tier(20, 50 * 1024), DeliveryTier.standard);
    expect(tier(1, heavyDeliveryBytes - 1), DeliveryTier.standard);

    // Heavy: at least 200KB however few files, or at least 20 files
    // totalling at least 100KB.
    expect(tier(1, heavyDeliveryBytes), DeliveryTier.heavy);
    expect(tier(3, 300 * 1024), DeliveryTier.heavy);
    expect(tier(20, heavyDeliveryManyFilesBytes), DeliveryTier.heavy);
    expect(tier(21, heavyDeliveryManyFilesBytes), DeliveryTier.heavy);
    expect(tier(100, 150 * 1024), DeliveryTier.heavy);

    expect(heavyDeliveryBytes, 200 * 1024);
    expect(heavyDeliveryManyFilesBytes, 100 * 1024);
    expect(heavyDeliveryFileCount, 20);
  });

  test('a scope counts and sizes the delivered files that exist', () {
    final a = write('a.txt', 'hello');
    write(p.join('sub', 'b.txt'), '1234567');
    final scope = DeliveryScope.ofDeliveredFiles([
      a,
      p.join('sub', 'b.txt'),
      'missing.txt',
    ], temp.path);
    expect(scope.fileCount, 2);
    expect(scope.totalBytes, 12);
    expect(scope.tier, DeliveryTier.light);
    expect(scope.describe(), contains('2 file(s)'));

    write('big.txt', 'x' * heavyDeliveryBytes);
    final heavy = DeliveryScope.ofDeliveredFiles([
      p.join(temp.path, 'big.txt'),
    ], temp.path);
    expect(heavy.fileCount, 1);
    expect(heavy.totalBytes, heavyDeliveryBytes);
    expect(heavy.tier, DeliveryTier.heavy);
  });

  test('precheck marks checked items settled and states scope and tier', () {
    write('note.txt', 'alpha beta');
    final results = runDoneChecks(
      parseDoneWhen([
        {
          'text': 'has alpha',
          'check': {
            'kind': 'contains',
            'file': 'note.txt',
            'all': ['alpha'],
          },
        },
        {
          'text': 'has delta',
          'check': {
            'kind': 'contains',
            'file': 'note.txt',
            'all': ['delta'],
          },
        },
        {
          'text': 'gone exists',
          'check': {'kind': 'file_exists', 'file': 'gone.txt'},
        },
      ]),
      temp.path,
    );
    final section = precheckSection(
      results,
      scope: const DeliveryScope(fileCount: 2, totalBytes: 12),
    )!;

    // Light: scope and machine conclusions only.
    expect(section, contains('light delivery: 2 file(s)'));
    expect(section, contains('scope and machine conclusions only'));
    expect(section, contains('- has alpha: passed (machine-checked; do not re-judge)'));
    expect(
      section,
      contains('- has delta: failed（缺少：delta） (machine-checked; do not re-judge)'),
    );
    expect(
      section,
      contains('Machine conclusion: 2 checked (1 passed, 1 failed), 1 unchecked.'),
    );
    // The unchecked item is not marked settled: it is the reader's to judge.
    final uncheckedLine = section
        .split('\n')
        .singleWhere((line) => line.startsWith('- gone exists:'));
    expect(uncheckedLine, contains(': unchecked（'));
    expect(uncheckedLine, isNot(contains('do not re-judge')));

    final heavy = precheckSection(
      results,
      scope: const DeliveryScope(fileCount: 1, totalBytes: heavyDeliveryBytes),
    )!;
    expect(heavy, contains('heavy delivery: 1 file(s), 200.0 KB'));

    final standard = precheckSection(
      results,
      scope: const DeliveryScope(
        fileCount: 20,
        totalBytes: heavyDeliveryManyFilesBytes - 1,
      ),
    )!;
    expect(standard, contains('standard delivery: 20 file(s)'));
  });

  test('precheck without a scope still marks checked items settled', () {
    write('note.txt', 'alpha');
    final results = runDoneChecks(
      criteria({
        'kind': 'contains',
        'file': 'note.txt',
        'all': ['alpha'],
      }),
      temp.path,
    );
    final section = precheckSection(results)!;
    expect(section, startsWith('Machine precheck (unchecked means'));
    expect(section, contains('passed (machine-checked; do not re-judge)'));
    expect(section, isNot(contains('Machine conclusion')));
    expect(section, isNot(contains('delivery:')));
  });

  test('plain malformed check JSON degrades to plain text, no precheck', () {
    final parsed = parseCriterion('plain ⟦check:{bad}⟧');
    expect(parsed.check, isNull);
    expect(parsed.text, contains('plain'));
  });

  test('async checks read bounded chunks and decode as Read does', () async {
    write('crlf.txt', 'alpha\r\nbeta');
    final pass = only(await runDoneChecksAsync(
      criteria({
        'kind': 'contains',
        'file': 'crlf.txt',
        'all': ['alpha\nbeta'],
      }),
      temp.path,
    ));
    expect(pass.passed, isTrue);
    expect(pass.unchecked, isFalse);

    write('big.txt', 'x' * (maxDoneCheckBytes + 1));
    final big = only(await runDoneChecksAsync(
      criteria({'kind': 'contains', 'file': 'big.txt', 'all': ['x']}),
      temp.path,
    ));
    expect(big.passed, isFalse);
    expect(big.unchecked, isTrue);
    expect(big.detail, contains('32.0 MB'));
  });
}

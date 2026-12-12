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

  test('plain malformed check JSON degrades to plain text, no precheck', () {
    final parsed = parseCriterion('plain ⟦check:{bad}⟧');
    expect(parsed.check, isNull);
    expect(parsed.text, contains('plain'));
  });
}

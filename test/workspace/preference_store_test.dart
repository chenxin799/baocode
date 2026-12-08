import 'dart:convert';
import 'dart:io';

import 'package:baocode/workspace/preference_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory folder;
  late String path;
  setUp(() {
    folder = Directory.systemTemp.createTempSync('preference_store');
    path = '${folder.path}${Platform.pathSeparator}state.json';
  });
  tearDown(() {
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  PreferenceStore store({bool aside = false}) =>
      PreferenceStore.file(path, aside);

  List<String> files() => [
    for (final entry in folder.listSync()) entry.path,
  ];

  test('reads back what was written, the last write winning', () async {
    final kept = store();
    await kept.write({'a': 1, 'nested': {'b': [true]}});
    expect(await kept.read(), {'a': 1, 'nested': {'b': [true]}});
    // Nothing beside the file yet.
    expect(files(), [path]);
    await kept.write({'a': 2});
    expect(await kept.read(), {'a': 2});
    // The second write kept the first beside it.
    expect(files(), unorderedEquals([path, '$path.bak']));
  });

  test('writes queue: the last one made is the last one written', () async {
    final kept = store();
    await Future.wait([
      kept.write({'a': 1}),
      kept.write({'a': 2}),
    ]);
    expect(await kept.read(), {'a': 2});
  });

  test('writes made on another isolate read back', () async {
    final kept = store(aside: true);
    await kept.write({'a': 1});
    expect(await kept.read(), {'a': 1});
  });

  test('a corrupt file is set aside, the backup read instead', () async {
    final kept = store();
    await kept.write({'a': 1});
    await kept.write({'a': 2});
    expect(jsonDecode(File('$path.bak').readAsStringSync()), {'a': 1});

    File(path).writeAsStringSync('not json{{{');
    expect(await kept.read(), {'a': 1});
    // The evidence kept, the file back from the backup.
    final corrupt = files().where((file) => file.contains('.corrupt.'));
    expect(corrupt, hasLength(1));
    expect(jsonDecode(File(path).readAsStringSync()), {'a': 1});
    expect(await kept.read(), {'a': 1});
  });

  test('a corrupt file without a backup reads empty, and a later '
      'write does not cover the evidence', () async {
    File(path).writeAsStringSync('not json{{{');
    expect(await store().read(), isEmpty);
    final corrupt = files().where((file) => file.contains('.corrupt.'));
    expect(corrupt, hasLength(1));

    final kept = store();
    await kept.write({'b': 2});
    expect(await kept.read(), {'b': 2});
    expect(
      files().where((file) => file.contains('.corrupt.')),
      hasLength(1),
    );
  });

  test('a corrupt backup reads empty', () async {
    File(path).writeAsStringSync('not json{{{');
    File('$path.bak').writeAsStringSync('also not json');
    expect(await store().read(), isEmpty);
  });

  test('a file that is valid JSON but not a map is set aside', () async {
    File(path).writeAsStringSync('[1, 2]');
    expect(await store().read(), isEmpty);
    expect(
      files().where((file) => file.contains('.corrupt.')),
      hasLength(1),
    );
  });

  test('a corrupt file never covers a good backup', () async {
    final kept = store();
    await kept.write({'a': 1});
    await kept.write({'a': 2});
    File(path).writeAsStringSync('not json{{{');
    // Written without reading first: the backup still holds the good
    // file, not the corrupt one.
    await kept.write({'a': 3});
    expect(jsonDecode(File('$path.bak').readAsStringSync()), {'a': 1});
    expect(await kept.read(), {'a': 3});
  });
}

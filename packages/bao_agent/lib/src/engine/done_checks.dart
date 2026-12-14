import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../tools/file_state.dart';

/// Typed completion criteria: a criterion a machine can decide from a file's
/// text alone, checked when a dispatched agent reports back.
///
/// Mirrors MiniMax `done-checks.ts`: a check rides in the criterion's text as
/// a trailing `⟦check:{json}⟧` mark so criteria stay plain strings. Checks run
/// before a model reads the report; an unreadable or unmatched file is left
/// `unchecked` for the model to judge, never counted as a failure.

/// The largest file a check reads, 32 MiB. Bigger files are not read and
/// their check is reported as not run, so a huge file cannot stall dispatch.
const int maxDoneCheckBytes = 32 * 1024 * 1024;

final RegExp _checkMark = RegExp(r'\s*⟦check:(\{.*\})⟧\s*$', unicode: true);

/// A check the runtime runs on one delivered file, without a model.
sealed class DoneCheck {
  const DoneCheck(this.kind, this.file);

  final String kind;
  final String file;
}

class FileExistsCheck extends DoneCheck {
  const FileExistsCheck(String file) : super('file_exists', file);
}

class ContainsCheck extends DoneCheck {
  const ContainsCheck(String file, this.all) : super('contains', file);

  /// Text that must all appear in the file.
  final List<String> all;
}

class NotContainsCheck extends DoneCheck {
  const NotContainsCheck(String file, this.any) : super('not_contains', file);

  /// None of this text may appear in the file.
  final List<String> any;
}

class HeadingCheck extends DoneCheck {
  const HeadingCheck(String file, this.all) : super('heading', file);

  /// Substrings that must each appear in some Markdown heading.
  final List<String> all;
}

/// One criterion as written, with its check when it has one.
class DoneCriterion {
  const DoneCriterion(this.text, {this.check});

  final String text;
  final DoneCheck? check;
}

/// What running one check found.
class DoneCheckResult {
  const DoneCheckResult({
    required this.criterion,
    required this.passed,
    this.unchecked = false,
    this.detail = '',
  });

  final String criterion;
  final bool passed;

  /// The check could not run: no file matched, or the file could not be read.
  /// Not a failure — the criterion is left for the model to judge.
  final bool unchecked;

  /// Why it failed or could not run; '' when it passed.
  final String detail;

  Map<String, Object?> toJson() => {
    'criterion': criterion,
    'passed': passed,
    if (unchecked) 'unchecked': true,
    'detail': detail,
  };
}

bool _allTexts(Object? value) =>
    value is List && value.isNotEmpty && value.every(_isText);

bool _isText(Object? value) => value is String && value.trim().isNotEmpty;

DoneCheck? _parseCheck(Object? value) {
  if (value is! Map) return null;
  final file = value['file'];
  if (!_isText(file)) return null;
  switch (value['kind']) {
    case 'file_exists':
      return FileExistsCheck(file as String);
    case 'contains':
      return _allTexts(value['all'])
          ? ContainsCheck(file as String, (value['all'] as List).cast<String>())
          : null;
    case 'heading':
      return _allTexts(value['all'])
          ? HeadingCheck(file as String, (value['all'] as List).cast<String>())
          : null;
    case 'not_contains':
      return _allTexts(value['any'])
          ? NotContainsCheck(file as String, (value['any'] as List).cast<String>())
          : null;
    default:
      return null;
  }
}

/// Why a `done_when` item cannot be used as written, or null when it can.
/// Incomplete checks are refused at dispatch rather than stored and silently
/// read back as plain text. Mirrors MiniMax `checkProblem`.
String? checkProblem(Object? item) {
  if (item is String) {
    return item.trim().isEmpty ? 'done_when criterion is empty' : null;
  }
  if (item is! Map) return 'done_when criterion must be text or an object';
  final text = item['text'];
  if (!_isText(text)) return 'done_when criterion needs a non-empty "text"';
  final raw = item['check'];
  if (raw == null) return null;
  if (raw is! Map) return 'done_when check must be an object';
  final kind = raw['kind'];
  final file = raw['file'];
  if (!_isText(file)) return 'done_when check "$kind" needs a file';
  switch (kind) {
    case 'file_exists':
      return null;
    case 'contains':
    case 'heading':
      return _allTexts(raw['all'])
          ? null
          : 'done_when check "$kind" needs a non-empty "all" list';
    case 'not_contains':
      return _allTexts(raw['any'])
          ? null
          : 'done_when check "not_contains" needs a non-empty "any" list';
    default:
      return 'done_when check kind "$kind" is not one of file_exists, '
          'contains, not_contains, heading';
  }
}

/// A criterion in its stored form: plain text, or text followed by its
/// check mark. Mirrors MiniMax `storedCriterion`.
String storeCriterion(Object? item) {
  if (item is String) return item.trim();
  final map = item as Map;
  final text = (map['text'] as String).trim();
  final check = map['check'];
  if (check == null) return text;
  return '$text ⟦check:${jsonEncode(check)}⟧';
}

/// A stored criterion read back; a malformed mark leaves the whole string as
/// plain text. Mirrors MiniMax `parseCriterion`.
DoneCriterion parseCriterion(String raw) {
  final match = _checkMark.firstMatch(raw);
  if (match != null) {
    try {
      final check = _parseCheck(jsonDecode(match.group(1)!));
      if (check != null) {
        return DoneCriterion(raw.substring(0, match.start).trim(), check: check);
      }
    } on FormatException {
      // Not a mark this runtime wrote: keep the text as the agent's own words.
    }
  }
  return DoneCriterion(raw.trim());
}

/// Parse and validate a `done_when` list from a dispatch call. Throws
/// [ArgumentError] naming what is missing when any item is incomplete.
List<DoneCriterion> parseDoneWhen(Object? value) {
  if (value == null) return const [];
  if (value is! List) throw ArgumentError('done_when must be a list');
  final parsed = <DoneCriterion>[];
  for (final item in value) {
    final problem = checkProblem(item);
    if (problem != null) throw ArgumentError(problem);
    parsed.add(parseCriterion(storeCriterion(item)));
  }
  return parsed;
}

/// The path a check's `file` names among [delivered]: the same path, a path
/// ending in it, or the only file with that base name. Null when none or more
/// than one matches. Mirrors MiniMax `matchDeliverable`.
String? matchDeliverable(String file, List<String> delivered) {
  final name = file.trim().replaceAll(r'\', '/');
  for (final path in delivered) {
    if (path.replaceAll(r'\', '/') == name) return path;
  }
  final suffix = delivered
      .where((path) => path.replaceAll(r'\', '/').endsWith('/$name'))
      .toList();
  if (suffix.length == 1) return suffix.first;
  final base = p.basename(name);
  final named = delivered
      .where((path) => p.basename(path.replaceAll(r'\', '/')) == base)
      .toList();
  return named.length == 1 ? named.first : null;
}

String _megabytes(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

String _size(int bytes) => bytes >= 1024 * 1024
    ? _megabytes(bytes)
    : '${(bytes / 1024).toStringAsFixed(1)} KB';

/// How much delivery a report carries, by its file count and total bytes:
/// a light delivery is settled by its scope and the machine conclusions
/// alone, a heavy one is where a reader samples instead of trusting.
enum DeliveryTier {
  light('light'),
  standard('standard'),
  heavy('heavy');

  const DeliveryTier(this.label);

  final String label;
}

/// A delivery at or over this many bytes is heavy, however few files it has.
const int heavyDeliveryBytes = 200 * 1024;

/// At or over this many files, a delivery totalling at least
/// [heavyDeliveryManyFilesBytes] is likewise heavy.
const int heavyDeliveryFileCount = 20;

/// The byte floor of the many-files heavy rule; below it (and below
/// [heavyDeliveryFileCount] files) a delivery is light.
const int heavyDeliveryManyFilesBytes = 100 * 1024;

/// The tier of a delivery of [fileCount] files totalling [totalBytes]:
/// heavy at [heavyDeliveryBytes] or more, or at least
/// [heavyDeliveryFileCount] files totalling at least
/// [heavyDeliveryManyFilesBytes]; light below both the many-files count
/// and that byte floor; standard in between.
DeliveryTier deliveryTierFor({
  required int fileCount,
  required int totalBytes,
}) {
  if (totalBytes >= heavyDeliveryBytes ||
      (fileCount >= heavyDeliveryFileCount &&
          totalBytes >= heavyDeliveryManyFilesBytes)) {
    return DeliveryTier.heavy;
  }
  if (fileCount < heavyDeliveryFileCount &&
      totalBytes < heavyDeliveryManyFilesBytes) {
    return DeliveryTier.light;
  }
  return DeliveryTier.standard;
}

/// The size of a delivery: how many files, how many bytes, and the tier
/// that puts it in. Callers that know what was delivered (the files a
/// check resolved against, the files an agent edited) pass one to
/// [precheckSection] so the report states its scope and tier.
class DeliveryScope {
  const DeliveryScope({required this.fileCount, required this.totalBytes});

  final int fileCount;
  final int totalBytes;

  DeliveryTier get tier =>
      deliveryTierFor(fileCount: fileCount, totalBytes: totalBytes);

  /// The files at [paths] that exist under [cwd] (relative paths resolve
  /// against it), counted and sized; missing paths count for nothing.
  factory DeliveryScope.ofDeliveredFiles(List<String> paths, String cwd) {
    var files = 0;
    var bytes = 0;
    for (final path in paths) {
      final name = p.isAbsolute(path)
          ? path
          : p.normalize(p.join(cwd, path));
      if (FileSystemEntity.typeSync(name) != FileSystemEntityType.file) {
        continue;
      }
      files++;
      bytes += File(name).statSync().size;
    }
    return DeliveryScope(fileCount: files, totalBytes: bytes);
  }

  String describe() => '$fileCount file(s), ${_size(totalBytes)}';
}

class _Large {
  const _Large(this.bytes);
  final int bytes;
}

class _Unreadable {
  const _Unreadable(this.error);
  final String error;
}

/// Why a check could not run, naming its file.
String _uncheckedDetail(String file, String? path, Object? problem) {
  if (path == null) return '交付文件里没有 $file，无法机器检查';
  if (problem == null) return '交付文件 $path 已不在磁盘上，无法机器检查';
  if (problem is _Large) {
    return '交付文件 $path 有 ${_megabytes(problem.bytes)}，'
        '超过机器检查上限 ${_megabytes(maxDoneCheckBytes)}，未做机器检查';
  }
  return '读取交付文件 $path 失败（${(problem as _Unreadable).error}），无法机器检查';
}

/// The most a check reads at once: files are read in chunks up to the
/// overall [maxDoneCheckBytes] cap, so a big file does not land in memory
/// whole and a file that grew while reading is still bounded.
const int _readChunkBytes = 64 * 1024;

String _resolvePath(String path, String cwd) =>
    p.isAbsolute(path) ? path : p.normalize(p.join(cwd, path));

/// Read one file relative to [cwd]: its text, null when it is gone, or why
/// it could not be read. Relative paths resolve against [cwd].
Object? _readFileSync(String path, String cwd) {
  final name = _resolvePath(path, cwd);
  final entity = FileSystemEntity.typeSync(name);
  if (entity == FileSystemEntityType.notFound) return null;
  if (entity != FileSystemEntityType.file) {
    return const _Unreadable('not a regular file');
  }
  RandomAccessFile? raf;
  try {
    final stat = File(name).statSync();
    if (stat.size > maxDoneCheckBytes) return _Large(stat.size);
    final file = File(name).openSync();
    raf = file;
    final builder = BytesBuilder(copy: false);
    while (true) {
      final chunk = file.readSync(_readChunkBytes);
      if (chunk.isEmpty) break;
      if (builder.length + chunk.length > maxDoneCheckBytes) {
        return _Large(maxDoneCheckBytes + 1);
      }
      builder.add(chunk);
    }
    // Decode as the Read tool does: detect the encoding and normalize CRLF.
    return decodeText(builder.takeBytes()).text;
  } on FileSystemException catch (error) {
    return _Unreadable(error.toString());
  } finally {
    raf?.closeSync();
  }
}

/// Read one file relative to [cwd], asynchronously: its text, null when it
/// is gone, or why it could not be read.
Future<Object?> _readFile(String path, String cwd) async {
  final name = _resolvePath(path, cwd);
  final entity = await FileSystemEntity.type(name);
  if (entity == FileSystemEntityType.notFound) return null;
  if (entity != FileSystemEntityType.file) {
    return const _Unreadable('not a regular file');
  }
  RandomAccessFile? raf;
  try {
    final stat = await File(name).stat();
    if (stat.size > maxDoneCheckBytes) return _Large(stat.size);
    final file = await File(name).open();
    raf = file;
    final builder = BytesBuilder(copy: false);
    while (true) {
      final chunk = await file.read(_readChunkBytes);
      if (chunk.isEmpty) break;
      if (builder.length + chunk.length > maxDoneCheckBytes) {
        return _Large(maxDoneCheckBytes + 1);
      }
      builder.add(chunk);
    }
    // Decode as the Read tool does: detect the encoding and normalize CRLF.
    return decodeText(builder.takeBytes()).text;
  } on FileSystemException catch (error) {
    return _Unreadable(error.toString());
  } finally {
    final file = raf;
    if (file != null) await file.close();
  }
}

final RegExp _headingLine = RegExp(r'^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$');

List<String> _headings(String text) => [
  for (final match in text.split(RegExp(r'\r?\n')).map(_headingLine.firstMatch))
    if (match != null) match.group(1)!,
];

/// Why [check] found the file short of the criterion; '' when it passed.
String _outcome(DoneCheck check, String content) {
  switch (check) {
    case FileExistsCheck():
      return '';
    case ContainsCheck(:final all):
      final missing = all.where((needle) => !content.contains(needle)).toList();
      return missing.isEmpty ? '' : '缺少：${missing.join('、')}';
    case NotContainsCheck(:final any):
      final found = any.where((needle) => content.contains(needle)).toList();
      return found.isEmpty ? '' : '不应出现：${found.join('、')}';
    case HeadingCheck(:final all):
      final titles = _headings(content);
      final missing = all
          .where((needle) => !titles.any((title) => title.contains(needle)))
          .toList();
      return missing.isEmpty ? '' : '缺少标题：${missing.join('、')}';
  }
}

/// The result of [check] on the file at [path], read into [resolved]: its
/// text, null when gone, or why it could not be read.
DoneCheckResult _checkOutcome(
  String criterionText,
  DoneCheck check,
  String? path,
  Object? resolved,
) {
  // A file too large to read still exists: that is all file_exists asks.
  if (check is FileExistsCheck && resolved != null) {
    return DoneCheckResult(criterion: criterionText, passed: true);
  }
  if (resolved is! String) {
    return DoneCheckResult(
      criterion: criterionText,
      passed: false,
      unchecked: true,
      detail: _uncheckedDetail(check.file, path, resolved),
    );
  }
  final detail = _outcome(check, resolved);
  return DoneCheckResult(
    criterion: criterionText,
    passed: detail.isEmpty,
    detail: detail,
  );
}

/// Run every typed criterion in [criteria] against the files named by their
/// checks, resolving relative paths against [cwd]. Plain criteria are skipped.
/// Unreadable or unmatched files come back `unchecked`, never failed.
List<DoneCheckResult> runDoneChecks(
  List<DoneCriterion> criteria,
  String cwd, {
  List<String>? delivered,
}) {
  final results = <DoneCheckResult>[];
  for (final criterion in criteria) {
    final check = criterion.check;
    if (check == null) continue;
    final candidates = delivered ?? [check.file];
    final path = matchDeliverable(check.file, candidates);
    final resolved = path == null ? null : _readFileSync(path, cwd);
    results.add(_checkOutcome(criterion.text, check, path, resolved));
  }
  return results;
}

/// [runDoneChecks] with asynchronous, bounded chunk reads, for callers who
/// cannot block on a file read.
Future<List<DoneCheckResult>> runDoneChecksAsync(
  List<DoneCriterion> criteria,
  String cwd, {
  List<String>? delivered,
}) async {
  final results = <DoneCheckResult>[];
  for (final criterion in criteria) {
    final check = criterion.check;
    if (check == null) continue;
    final candidates = delivered ?? [check.file];
    final path = matchDeliverable(check.file, candidates);
    final resolved = path == null ? null : await _readFile(path, cwd);
    results.add(_checkOutcome(criterion.text, check, path, resolved));
  }
  return results;
}

/// The machine-precheck section appended to a dispatch report. Null when
/// there are no machine-checkable criteria, so calls without `done_when` keep
/// their old report unchanged.
///
/// A criterion the machine actually checked (passed or failed, not
/// unchecked) is marked machine-checked: it is settled and needs no further
/// judgement. Unchecked criteria are left to the reader, as before. When
/// [scope] is given, the header states the delivery's scope and tier — a
/// light delivery gets its scope and these machine conclusions only — and
/// the section closes with the machine conclusion counts.
String? precheckSection(
  List<DoneCheckResult> results, {
  DeliveryScope? scope,
}) {
  if (results.isEmpty) return null;
  final lines = [
    for (final result in results)
      '- ${result.criterion}: ${switch (result.unchecked) {
        true => 'unchecked（${result.detail}）',
        false when result.passed =>
          'passed (machine-checked; do not re-judge)',
        false =>
          'failed（${result.detail}） (machine-checked; do not re-judge)',
      }}',
  ];
  final header = scope == null
      ? 'Machine precheck (unchecked means the file could not be read; judge '
            'those yourself, they are not failures):'
      : _precheckHeader(scope);
  final checked = results.where((result) => !result.unchecked).length;
  final passed = results
      .where((result) => !result.unchecked && result.passed)
      .length;
  final conclusion = scope == null
      ? ''
      : '\nMachine conclusion: $checked checked ($passed passed, '
            '${checked - passed} failed), ${results.length - checked} unchecked.';
  return '$header\n${lines.join('\n')}$conclusion';
}

/// The precheck header for a known delivery: its tier and scope first, so
/// a light delivery is read as scope plus machine conclusions only.
String _precheckHeader(DeliveryScope scope) {
  final settled =
      'machine-checked items are settled and need no further judgement; '
      'unchecked items are yours to judge, they are not failures';
  return switch (scope.tier) {
    DeliveryTier.light =>
      'Machine precheck (light delivery: ${scope.describe()}; scope and '
          'machine conclusions only — $settled):',
    final tier =>
      'Machine precheck (${tier.label} delivery: ${scope.describe()}; '
          '$settled):',
  };
}

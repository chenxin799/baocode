/// The risk test matrix: what changed, how risky it is, what the project's
/// test configuration says should run, and what evidence of runs actually
/// exists. It never runs a command itself: commands are run by the agent
/// through the permission-gated Bash tool, and only their recorded result
/// (raw command, exit code and result reference) is evidence here.
///
/// Four statuses are kept distinct: `not_run`, `blocked_env`, `failed` and
/// `passed`. Stale evidence (a run before the last delivered edit) is not a
/// pass. Known baseline failures are reported separately from new failures.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../util/cancel.dart';
import '../util/json.dart';

/// How one matrix item (or one test command) stands.
enum TestStatus {
  notRun('not_run'),
  blockedEnv('blocked_env'),
  failed('failed'),
  passed('passed');

  const TestStatus(this.wire);

  final String wire;

  static TestStatus fromWire(Object? value) => switch (value) {
    final String text => TestStatus.values.firstWhere(
      (status) => status.wire == text.trim().toLowerCase(),
      orElse: () => TestStatus.notRun,
    ),
    _ => TestStatus.notRun,
  };
}

/// What kind of file a delivered change touched.
enum ChangeKind {
  code('code'),
  test('test'),
  docs('docs'),
  config('config'),
  other('other');

  const ChangeKind(this.wire);

  final String wire;
}

final _testPath = RegExp(
  r'(^|/)(test|tests|__tests__|spec|specs)(/|$)'
  r'|(_test\.dart$|_test\.go$|_test\.py$|^test_.*\.py$|\.(test|spec)\.[^/]+$)'
  r'|(Test|Tests)\.(java|kt|swift|cs)$',
  caseSensitive: false,
);
final _docsPath = RegExp(
  r'\.(md|markdown|rst|adoc|txt)$|(^|/)(docs?|readme|changelog)(/|$|\.)',
  caseSensitive: false,
);
final _configName = RegExp(
  r'(^|/)(pubspec\.yaml|pubspec\.lock|package\.json|package-lock\.json|'
  r'pyproject\.toml|pytest\.ini|tox\.ini|setup\.cfg|setup\.py|Cargo\.toml|'
  r'Cargo\.lock|go\.mod|go\.sum|Makefile|Dockerfile|\.github/.*|'
  r'.*\.(ya?ml|toml|ini|json|lock|gradle|kts))$',
  caseSensitive: false,
);
final _codeExt = RegExp(
  r'\.(dart|py|js|jsx|ts|tsx|mjs|cjs|go|rs|java|kt|kts|swift|c|cc|cpp|h|hpp|'
  r'cs|rb|php|sh|bash|lua|scala|ex|exs|erl|hs|ml|ipynb)$',
  caseSensitive: false,
);

/// What kind of change [path] is, from its path alone.
ChangeKind changeKindOf(String path) {
  final normalized = path.replaceAll(r'\', '/');
  if (_testPath.hasMatch(normalized)) return ChangeKind.test;
  if (_configName.hasMatch(normalized)) return ChangeKind.config;
  if (_docsPath.hasMatch(normalized)) return ChangeKind.docs;
  if (_codeExt.hasMatch(normalized)) return ChangeKind.code;
  return ChangeKind.other;
}

/// A file edited by the agent while the delivery was being made.
class DeliveredFile {
  const DeliveredFile({
    required this.path,
    required this.kind,
    this.addedLines = 0,
    this.removedLines = 0,
    this.edits = 0,
    this.lastEditIndex = 0,
  });

  final String path;
  final ChangeKind kind;
  final int addedLines;
  final int removedLines;
  final int edits;
  final int lastEditIndex;

  Map<String, Object?> toJson() => {
    'path': path,
    'kind': kind.wire,
    'addedLines': addedLines,
    'removedLines': removedLines,
    'edits': edits,
  };
}

/// One recorded edit call, with the text it removed and added, for diffs and
/// for the test/assertion tampering guard.
class FileChangeRecord {
  const FileChangeRecord({
    required this.path,
    required this.tool,
    required this.removedText,
    required this.addedText,
    required this.entryIndex,
    required this.toolUseId,
    required this.isTest,
    this.justification = '',
  });

  final String path;
  final String tool;
  final String removedText;
  final String addedText;
  final int entryIndex;
  final String toolUseId;
  final bool isTest;

  /// Why a test assertion was rewritten (recorded in the Edit/Write call
  /// itself and audited by the completion gate and verifier).
  final String justification;

  ChangeKind get kind => changeKindOf(path);

  Map<String, Object?> toJson() => {
    'path': path,
    'tool': tool,
    'entryIndex': entryIndex,
    'toolUseId': toolUseId,
    'removedLines': _linesOf(removedText),
    'addedLines': _linesOf(addedText),
    if (justification.isNotEmpty) 'justification': justification,
  };
}

int _linesOf(String text) => text.isEmpty
    ? 0
    : text.split('\n').where((line) => line.trim().isNotEmpty).length;

/// A recorded tool call of the session, joined with its tool result.
class RecordedToolCall {
  const RecordedToolCall({
    required this.id,
    required this.name,
    required this.input,
    required this.callEntryIndex,
    required this.resultEntryIndex,
    required this.result,
    required this.output,
    required this.isError,
    required this.resultEntryUuid,
  });

  final String id;
  final String name;
  final Map<String, Object?> input;
  final int callEntryIndex;
  final int resultEntryIndex;
  final Map<String, Object?> result;
  final String output;
  final bool isError;
  final String? resultEntryUuid;

  String get command => asString(input['command']) ?? '';

  int? get exitCode => asInt(result['exitCode']);
}

String _contentText(Object? content) {
  if (content is String) return content;
  final parts = <String>[];
  for (final raw in asList(content)) {
    final block = asMap(raw);
    if (block['type'] == 'text') {
      parts.add('${block['text'] ?? ''}');
    } else if (block['type'] == 'tool_result') {
      parts.add(_contentText(block['content']));
    }
  }
  return parts.join('\n');
}

/// All recorded tool calls in [entries], oldest first, joined with their
/// results by tool_use_id.
List<RecordedToolCall> recordedToolCalls(List<Map<String, Object?>> entries) {
  final pending = <String, Map<String, Object?>>{};
  final calls = <RecordedToolCall>[];
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    final message = asMap(entry['message']);
    final content = message['content'];
    if (entry['type'] == 'assistant' || message['role'] == 'assistant') {
      for (final raw in asList(content)) {
        final block = asMap(raw);
        if (block['type'] != 'tool_use') continue;
        final id = asString(block['id']);
        if (id == null) continue;
        pending[id] = {
          'id': id,
          'name': '${block['name'] ?? ''}',
          'input': asMap(block['input']),
          'index': i,
        };
      }
      continue;
    }
    for (final raw in asList(content)) {
      final block = asMap(raw);
      if (block['type'] != 'tool_result') continue;
      final id = asString(block['tool_use_id']);
      if (id == null) continue;
      final call = pending.remove(id);
      if (call == null) continue;
      final result = asMap(entry['toolUseResult']);
      final contentText = _contentText(block['content']);
      final output = contentText.isNotEmpty
          ? contentText
          : [
              if (result['stdout'] is String) '${result['stdout']}',
              if (result['stderr'] is String) '${result['stderr']}',
            ].where((s) => s.isNotEmpty).join('\n');
      calls.add(
        RecordedToolCall(
          id: id,
          name: '${call['name']}',
          input: asMap(call['input']),
          callEntryIndex: call['index'] as int,
          resultEntryIndex: i,
          result: result,
          output: output,
          isError: block['is_error'] == true || result['interrupted'] == true,
          resultEntryUuid: asString(entry['uuid']),
        ),
      );
    }
  }
  return calls;
}

String _resolvePath(String path, String cwd) {
  if (path.isEmpty) return path;
  if (p.isAbsolute(path) || cwd.isEmpty) return p.normalize(path);
  return p.normalize(p.join(cwd, path));
}

/// The successful file edits of [entries] between [fromIndex] and
/// [beforeIndex] (the entry indices). Failed edits are left out.
List<FileChangeRecord> extractFileChanges(
  List<Map<String, Object?>> entries, {
  int fromIndex = 0,
  int? beforeIndex,
  String cwd = '',
}) {
  final changes = <FileChangeRecord>[];
  for (final call in recordedToolCalls(entries)) {
    if (call.resultEntryIndex < fromIndex) continue;
    if (beforeIndex != null && call.resultEntryIndex >= beforeIndex) continue;
    if (call.isError) continue;
    switch (call.name) {
      case 'Edit':
      case 'Write':
      case 'NotebookEdit':
        break;
      default:
        continue;
    }
    final path = _resolvePath(
      asString(call.input['file_path']) ??
          asString(call.input['notebook_path']) ??
          '',
      cwd,
    );
    if (path.isEmpty) continue;
    String removed;
    String added;
    switch (call.name) {
      case 'Edit':
        removed = asString(call.input['old_string']) ?? '';
        added = asString(call.input['new_string']) ?? '';
      case 'Write':
        removed = asString(call.result['originalFile']) ?? '';
        added = asString(call.input['content']) ?? '';
      case 'NotebookEdit':
      default:
        removed = asString(call.result['originalFile']) ?? '';
        added =
            asString(call.input['new_source']) ??
            asString(call.result['newSource']) ??
            '';
    }
    changes.add(
      FileChangeRecord(
        path: path,
        tool: call.name,
        removedText: removed,
        addedText: added,
        entryIndex: call.resultEntryIndex,
        toolUseId: call.id,
        isTest: changeKindOf(path) == ChangeKind.test,
        justification:
            asString(call.input['testChangeJustification'])?.trim() ?? '',
      ),
    );
  }
  return changes;
}

/// A file a successful Bash command appears to have written or modified in
/// the workspace, so workspace changes made through Bash are not invisible
/// to delivery/risk/independence checks.
class BashWorkspaceMutation {
  const BashWorkspaceMutation({
    required this.path,
    required this.command,
    required this.toolUseId,
    required this.entryIndex,
    this.opaque = false,
  });

  final String path;
  final String command;
  final String toolUseId;
  final int entryIndex;

  /// A write command whose target paths could not be determined: completion
  /// fails closed requiring an independent verifier and explicit evidence.
  final bool opaque;
}

List<String> _shellTokens(String segment) {
  final tokens = <String>[];
  for (final match in RegExp(
    r'"([^"]*)"|\x27([^\x27]*)\x27|(\S+)',
  ).allMatches(segment)) {
    tokens.add(match.group(1) ?? match.group(2) ?? match.group(3) ?? '');
  }
  return [for (final token in tokens) if (token.isNotEmpty) token];
}

bool _pathLikeToken(String token) {
  if (token.isEmpty ||
      token.startsWith('-') ||
      token.contains('://') ||
      token.contains('=') ||
      RegExp(r'[\s(){};`$]').hasMatch(token) ||
      RegExp(r'^[sgy]/.*/$').hasMatch(token)) {
    return false;
  }
  if (token == '/dev/null' || token.startsWith('/dev/')) return false;
  return token.contains('/') || token.contains('.') || token.contains(r'\');
}

Iterable<String> _quotedScriptPaths(String command) sync* {
  for (final pattern in const [
    r"'([^'\n]*)'",
    r'"([^"\n]*)"',
  ]) {
    for (final match in RegExp(pattern).allMatches(command)) {
      final value = match.group(1)!;
      if (_pathLikeToken(value)) yield value;
    }
  }
}

bool _looksLikeScriptWrite(String text) => RegExp(
  r'write_text|write_bytes|writeFile|writeFileSync|'
  r'File\([^)]*\)\.writeAsString|open\([^)]*[\x27\x22][wa]|'
  r'fs\.write|\.write\(|unlink|os\.remove|shutil|os\.rename|'
  r'subprocess|os\.system|os\.popen|child_process|execSync|spawnSync|'
  r'exec\(|eval\(|Runtime\.getRuntime|apply_patch|patch -p',
  caseSensitive: false,
).hasMatch(text);

List<String> _commandSegments(String command) => [
  for (final segment in command.split(
    RegExp(r'\s*(?:&&|\|\||\||;|\n)\s*'),
  ))
    if (segment.trim().isNotEmpty) segment.trim(),
];

bool _isInterpreterHead(String head) => const {
  'python',
  'python3',
  'node',
  'perl',
  'ruby',
  'lua',
  'php',
  'dart',
  'sh',
  'bash',
}.contains(head);

/// Whether one shell segment is provably non-mutating (a read-only utility
/// or a recognized test/analyze command). Anything else can write files and
/// must fail closed unless its write targets were parsed.
bool _provablyReadOnlySegment(String segment) {
  final tokens = _shellTokens(segment);
  if (tokens.isEmpty) return true;
  final head = tokens.first.split('/').last;
  final args = tokens.skip(1).toList();
  if (_isInterpreterHead(head)) {
    if (args.isNotEmpty &&
        args.every(
          (arg) =>
              arg == '--version' || arg == '-V' || arg == '--help' || arg == '-h',
        )) {
      return true;
    }
    if ((head == 'python' || head == 'python3') &&
        args.length >= 2 &&
        args[0] == '-m' &&
        const {'unittest', 'pytest'}.contains(args[1])) {
      return true;
    }
    if (head == 'node' && args.contains('--test')) return true;
    if (head == 'dart' && args.isNotEmpty && const {'test', 'analyze'}.contains(args.first)) {
      return true;
    }
    return false;
  }
  switch (head) {
    case 'ls':
    case 'cat':
    case 'head':
    case 'tail':
    case 'grep':
    case 'rg':
    case 'ag':
    case 'pwd':
    case 'echo':
    case 'printf':
    case 'wc':
    case 'sort':
    case 'uniq':
    case 'diff':
    case 'stat':
    case 'file':
    case 'which':
    case 'basename':
    case 'dirname':
    case 'realpath':
    case 'readlink':
    case 'sleep':
    case 'true':
    case 'false':
    case 'test':
    case '[':
    case 'seq':
    case 'date':
    case 'env':
    case 'printenv':
    case 'cd':
    case 'export':
    case 'set':
      return true;
    case 'find':
      return !args.any(
        (arg) =>
            arg == '-exec' ||
            arg == '-execdir' ||
            arg == '-delete' ||
            arg == '-ok' ||
            arg == '-fprint' ||
            arg == '-fprintf' ||
            arg == '-fls',
      );
    case 'sed':
      return !args.any(
        (arg) => arg == '-i' || arg.startsWith('-i') || arg == '--in-place',
      );
    case 'awk':
    case 'gawk':
    case 'mawk':
      // awk can run system()/pipes and write files with print > file; it is
      // never provably read-only from its command line.
      return false;
    case 'git':
      final sub = args.isEmpty ? '' : args.first;
      return const {
        'status',
        'log',
        'diff',
        'show',
        'rev-parse',
        'ls-files',
        'blame',
        'describe',
        'remote',
        'branch',
      }.contains(sub) &&
          !args.any((arg) => arg == '-D' || arg == '-d' || arg == '-m');
    case 'npm':
      if (args.isEmpty) return false;
      if (args.first == 'test') return true;
      if (args.first == 'run' && args.length >= 2 && args[1] == 'test') {
        return true;
      }
      return const {
        'ls',
        'list',
        'view',
        'outdated',
        '--version',
      }.contains(args.first);
    case 'flutter':
      return args.isNotEmpty &&
          const {
            'test',
            'analyze',
            'doctor',
            'devices',
            '--version',
          }.contains(args.first);
    case 'pytest':
      return true;
    case 'cargo':
      return args.isNotEmpty && args.first == 'test';
    case 'go':
      return args.isNotEmpty && args.first == 'test';
    case 'make':
      return args.isNotEmpty && args.first == 'test';
    case 'perl':
    case 'ruby':
    case 'lua':
    case 'php':
      return false;
    case 'dart':
      return false;
    default:
      return false;
  }
}

/// Whether every simple segment of a Bash [command] is provably
/// non-mutating by syntax. Opaque writers (interpreters, find -exec, awk)
/// are not read-only.
bool bashCommandProvablyReadOnly(String command) =>
    _commandSegments(command).every(_provablyReadOnlySegment);

/// Whether a Bash command appears to write files through an interpreter or
/// construct whose exact target paths could not be parsed. Such writes must
/// fail closed instead of being treated as read-only.
bool bashHasOpaqueWrite(String command) {
  for (final segment in _commandSegments(command)) {
    final tokens = _shellTokens(segment);
    if (tokens.isEmpty) continue;
    final head = tokens.first.split('/').last;
    if (head == 'awk' || head == 'gawk' || head == 'mawk') {
      // awk/gawk/mawk can run system() and redirect output to files.
      return true;
    }
    if (_isInterpreterHead(head)) {
      if (!_provablyReadOnlySegment(segment) ||
          _looksLikeScriptWrite(command)) {
        return true;
      }
      continue;
    }
    if (head == 'find' &&
        tokens.any(
          (arg) =>
              arg == '-exec' ||
              arg == '-execdir' ||
              arg == '-delete' ||
              arg == '-ok' ||
              arg == '-fprint' ||
              arg == '-fprintf' ||
              arg == '-fls',
        )) {
      return true;
    }
    if (head == 'xargs') return true;
    if ((head == 'perl' || head == 'ruby') &&
        tokens.any((arg) => RegExp(r'^-[a-z]*i').hasMatch(arg))) {
      return true;
    }
  }
  return false;
}

/// Directories never descended into by worktree snapshots or watchers:
/// generated/dependency folders whose churn is not a deliverable source change.
const worktreeSnapshotSkippedDirs = {
  '.git',
  '.dart_tool',
  'build',
  'node_modules',
  '.venv',
  '__pycache__',
  '.idea',
  '.gradle',
  '.pytest_cache',
  'coverage',
  'dist',
  'target',
};

/// A bounded content snapshot of a worktree: relative path to digest. Used
/// by the goal lifecycle to detect real workspace changes (including Bash
/// writes) independently of command-text heuristics.
class WorktreeFileSnapshot {
  const WorktreeFileSnapshot(
    this.files, {
    this.truncated = false,
    this.issues = const [],
    this.directories = const [],
  });

  final Map<String, String> files;
  final bool truncated;

  /// Coverage problems seen while scanning (missing root, failed listing,
  /// unreadable or vanished files, limits, cancellation). Any issue makes the
  /// snapshot incomplete.
  final List<String> issues;

  /// Absolute directories visited by the scan (so a bounded watcher can
  /// reuse them without a second tree walk).
  final List<String> directories;

  bool get complete => !truncated && issues.isEmpty;
}

bool _skipWorktreeRelativeDir(String rel) {
  if (rel.isEmpty) return false;
  final normalized = rel.replaceAll(r'\', '/');
  if (normalized == '.claude/worktrees' ||
      normalized.startsWith('.claude/worktrees/')) {
    return true;
  }
  return normalized.split('/').any(worktreeSnapshotSkippedDirs.contains);
}

/// Whether a worktree-relative [path] is inside a skipped directory
/// (generated/dependency folders or a nested `.claude/worktrees` worktree).
bool isSkippedWorktreeRelativePath(String path) {
  final normalized = path.replaceAll(r'\', '/');
  if (normalized.isEmpty) return false;
  return _skipWorktreeRelativeDir(normalized);
}

/// Reusable stat-keyed digest cache for repeated snapshots of one worktree:
/// unchanged files (same size, mode, modified and changed timestamps) keep
/// their digest without re-reading/hashing their contents. Content changes
/// (including same-size writes and chmod/ctime changes) change the key.
class WorktreeSnapshotCache {
  final Map<String, _SnapshotCacheEntry> _entries = {};

  int get length => _entries.length;

  void clear() => _entries.clear();
}

class _SnapshotCacheEntry {
  const _SnapshotCacheEntry(this.fingerprint, this.digest);

  final String fingerprint;
  final String digest;
}

String _statFingerprint(FileStat stat) =>
    '${stat.size}:${stat.mode & 0xFFF}:'
    '${stat.modified.microsecondsSinceEpoch}:'
    '${stat.changed.microsecondsSinceEpoch}';

/// Test-only seam to simulate filesystem failures that cannot be triggered
/// reliably on every account (for example as root, where mode 000 is still
/// readable). Production callers never pass it.
typedef WorktreeSnapshotFault = void Function(String operation, String path);

const _maxSnapshotIssues = 32;
const _maxSnapshotFileBytes = 8 * 1024 * 1024;

String _relativeSnapshotPath(String root, String path) =>
    p.relative(path, from: root).replaceAll(r'\', '/');

String _snapshotDigest(int size, int mode, String hash) =>
    '$size:$mode:$hash';

void _addSnapshotIssue(List<String> issues, String issue) {
  if (issues.length < _maxSnapshotIssues) issues.add(issue);
}

WorktreeFileSnapshot snapshotWorktreeFiles(
  String cwd, {
  int maxFiles = 20000,
  int maxTotalBytes = 256 * 1024 * 1024,
  Duration maxDuration = const Duration(seconds: 30),
  WorktreeSnapshotFault? injectFault,
}) {
  final root = Directory(p.normalize(p.absolute(cwd)));
  final files = <String, String>{};
  FileSystemEntityType rootType;
  try {
    injectFault?.call('root', root.path);
    rootType = FileSystemEntity.typeSync(root.path);
  } on FileSystemException {
    return WorktreeFileSnapshot(
      const {},
      truncated: true,
      issues: const ['root_stat_failed'],
    );
  }
  if (rootType == FileSystemEntityType.notFound) {
    return WorktreeFileSnapshot(
      const {},
      truncated: true,
      issues: const ['root_missing'],
    );
  }
  if (rootType != FileSystemEntityType.directory) {
    return WorktreeFileSnapshot(
      const {},
      truncated: true,
      issues: const ['root_not_directory'],
    );
  }
  var truncated = false;
  var hashedBytes = 0;
  final stopwatch = Stopwatch()..start();
  final issues = <String>[];
  final directories = <String>[];
  void addIssue(String issue) {
    truncated = true;
    _addSnapshotIssue(issues, issue);
  }

  bool limitsHit() {
    if (files.length >= maxFiles) {
      addIssue('file_limit_exceeded');
      return true;
    }
    if (stopwatch.elapsed > maxDuration) {
      addIssue('time_limit_exceeded');
      return true;
    }
    return false;
  }

  void walk(Directory dir) {
    if (limitsHit()) return;
    directories.add(dir.path);
    List<FileSystemEntity> entries;
    try {
      injectFault?.call('list', dir.path);
      entries = dir.listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));
    } on FileSystemException {
      addIssue('list_failed:${_relativeSnapshotPath(root.path, dir.path)}');
      return;
    }
    for (final entity in entries) {
      if (limitsHit()) return;
      final name = p.basename(entity.path);
      if (entity is Directory) {
        final relDir = _relativeSnapshotPath(root.path, entity.path);
        if (worktreeSnapshotSkippedDirs.contains(name) ||
            _skipWorktreeRelativeDir(relDir)) {
          continue;
        }
        walk(entity);
        continue;
      }
      final rel = _relativeSnapshotPath(root.path, entity.path);
      if (entity is Link) {
        // Do not follow links: a link could escape the worktree, loop or
        // read unbounded data. The link itself (its target) is tracked so
        // adding, changing or removing it is a real change.
        try {
          injectFault?.call('link', entity.path);
          final target = entity.targetSync();
          files[rel] = 'link:${target.length}:$target';
        } on FileSystemException {
          addIssue(
            '${entity.existsSync() ? 'link_read_failed' : 'link_vanished'}:$rel',
          );
        } catch (_) {
          addIssue('link_read_failed:$rel');
        }
        continue;
      }
      if (entity is! File) continue;
      try {
        injectFault?.call('stat', entity.path);
        final stat = entity.statSync();
        final size = stat.size;
        final mode = stat.mode & 0xFFF;
        String digest;
        if (size > _maxSnapshotFileBytes || hashedBytes + size > maxTotalBytes) {
          if (hashedBytes + size > maxTotalBytes) addIssue('size_limit_exceeded');
          digest =
              'stat:$size:$mode:${stat.modified.microsecondsSinceEpoch}';
          truncated = true;
        } else {
          injectFault?.call('read', entity.path);
          final bytes = entity.readAsBytesSync();
          hashedBytes += bytes.length;
          digest = _snapshotDigest(
            bytes.length,
            mode,
            crypto.sha256.convert(bytes).toString(),
          );
        }
        files[rel] = digest;
      } on FileSystemException {
        // A vanished or unreadable file leaves the snapshot incomplete; it
        // must never look like an unchanged workspace.
        final stillThere = entity.existsSync();
        addIssue('${stillThere ? 'stat_or_read_failed' : 'file_vanished'}:$rel');
      }
    }
  }

  walk(root);
  return WorktreeFileSnapshot(
    files,
    truncated: truncated,
    issues: issues,
    directories: directories,
  );
}

/// The async, bounded and cancellable form of [snapshotWorktreeFiles] used
/// by execution-level change tracking. It never follows links and stops at
/// [maxFiles], [maxTotalBytes], [maxDuration] or [cancel]; limits and
/// filesystem failures produce an incomplete snapshot (fail closed).
Future<WorktreeFileSnapshot> snapshotWorktreeFilesAsync(
  String cwd, {
  int maxFiles = 20000,
  int maxTotalBytes = 256 * 1024 * 1024,
  Duration maxDuration = const Duration(seconds: 30),
  CancelToken? cancel,
  WorktreeSnapshotFault? injectFault,
  WorktreeSnapshotCache? cache,
}) async {
  final root = Directory(p.normalize(p.absolute(cwd)));
  final rootPath = root.path;
  final files = <String, String>{};
  cancel?.check();
  FileSystemEntityType rootType;
  try {
    injectFault?.call('root', rootPath);
    rootType = await FileSystemEntity.type(rootPath);
  } on FileSystemException {
    return WorktreeFileSnapshot(
      const {},
      truncated: true,
      issues: const ['root_stat_failed'],
    );
  }
  if (rootType == FileSystemEntityType.notFound) {
    return WorktreeFileSnapshot(
      const {},
      truncated: true,
      issues: const ['root_missing'],
    );
  }
  if (rootType != FileSystemEntityType.directory) {
    return WorktreeFileSnapshot(
      const {},
      truncated: true,
      issues: const ['root_not_directory'],
    );
  }
  var truncated = false;
  var hashedBytes = 0;
  final stopwatch = Stopwatch()..start();
  final issues = <String>[];
  final directories = <String>[];
  final nextCache = <String, _SnapshotCacheEntry>{};
  void addIssue(String issue) {
    truncated = true;
    _addSnapshotIssue(issues, issue);
  }

  bool limitsHit() {
    cancel?.check();
    if (files.length >= maxFiles) {
      addIssue('file_limit_exceeded');
      return true;
    }
    if (stopwatch.elapsed > maxDuration) {
      addIssue('time_limit_exceeded');
      return true;
    }
    return false;
  }

  // Cooperative non-blocking IO: async list/stat/read per entry keeps the
  // event loop free on large directories; yielding every few dozen entries
  // keeps the snapshot cancellable/responsive. Files larger than
  // [_maxSnapshotFileBytes] are streamed into SHA-256 rather than truncated.
  var sinceYield = 0;
  Future<void> maybeYield() async {
    if (++sinceYield < 48) return;
    sinceYield = 0;
    cancel?.check();
    await Future<void>.delayed(Duration.zero);
    cancel?.check();
  }

  Future<void> walk(Directory dir) async {
    cancel?.check();
    if (limitsHit()) return;
    directories.add(dir.path);
    List<FileSystemEntity> entries;
    try {
      injectFault?.call('list', dir.path);
      entries = await dir.list(followLinks: false).toList();
      entries.sort((a, b) => a.path.compareTo(b.path));
    } on FileSystemException {
      addIssue('list_failed:${_relativeSnapshotPath(rootPath, dir.path)}');
      return;
    }
    for (final entity in entries) {
      cancel?.check();
      if (limitsHit()) return;
      await maybeYield();
      final name = p.basename(entity.path);
      if (entity is Directory) {
        final relDir = _relativeSnapshotPath(rootPath, entity.path);
        if (worktreeSnapshotSkippedDirs.contains(name) ||
            _skipWorktreeRelativeDir(relDir)) {
          continue;
        }
        await walk(entity);
        continue;
      }
      final rel = _relativeSnapshotPath(rootPath, entity.path);
      if (entity is Link) {
        try {
          injectFault?.call('link', entity.path);
          final target = await entity.target();
          files[rel] = 'link:${target.length}:$target';
        } on FileSystemException {
          addIssue(
            '${await entity.exists() ? 'link_read_failed' : 'link_vanished'}:$rel',
          );
        } catch (_) {
          addIssue('link_read_failed:$rel');
        }
        continue;
      }
      if (entity is! File) continue;
      try {
        injectFault?.call('stat', entity.path);
        final stat = await entity.stat();
        final size = stat.size;
        final mode = stat.mode & 0xFFF;
        String digest;
        if (size < 0 || hashedBytes + size > maxTotalBytes) {
          addIssue('size_limit_exceeded');
          digest = 'stat:$size:$mode:${stat.modified.microsecondsSinceEpoch}';
          truncated = true;
        } else {
          final fingerprint = _statFingerprint(stat);
          final cached = cache?._entries[rel];
          if (cached != null && cached.fingerprint == fingerprint) {
            hashedBytes += size;
            files[rel] = cached.digest;
            nextCache[rel] = cached;
            continue;
          }
          injectFault?.call('read', entity.path);
          String hash;
          int length;
          if (size > _maxSnapshotFileBytes) {
            // Large files are hashed as a bounded stream (chunked), never
            // truncated at 8MB and never loaded whole into memory.
            hash = (await crypto.sha256.bind(entity.openRead()).first)
                .toString();
            length = size;
          } else {
            final bytes = await entity.readAsBytes();
            length = bytes.length;
            hash = crypto.sha256.convert(bytes).toString();
          }
          hashedBytes += length;
          digest = _snapshotDigest(length, mode, hash);
          nextCache[rel] = _SnapshotCacheEntry(fingerprint, digest);
        }
        files[rel] = digest;
      } on FileSystemException {
        final stillThere = await entity.exists();
        addIssue('${stillThere ? 'stat_or_read_failed' : 'file_vanished'}:$rel');
      }
    }
  }

  await walk(root);
  if (cache != null) {
    cache._entries.clear();
    if (!truncated && issues.isEmpty) {
      cache._entries.addAll(nextCache);
    }
  }
  return WorktreeFileSnapshot(
    files,
    truncated: truncated,
    issues: issues,
    directories: directories,
  );
}

/// The absolute paths that were created, changed or removed between two
/// worktree snapshots.
List<String> changedWorktreePaths(
  String cwd,
  WorktreeFileSnapshot before,
  WorktreeFileSnapshot after,
) {
  final root = p.normalize(p.absolute(cwd));
  final paths = <String>{};
  for (final entry in after.files.entries) {
    if (before.files[entry.key] != entry.value) {
      paths.add(p.normalize(p.join(root, entry.key)));
    }
  }
  for (final key in before.files.keys) {
    if (!after.files.containsKey(key)) {
      paths.add(p.normalize(p.join(root, key)));
    }
  }
  final sorted = paths.toList()..sort();
  return sorted;
}

/// The workspace paths a Bash [command] likely writes, from its syntax
/// (redirections, sed -i, tee, mv/cp/rm/touch/truncate, script writes).
List<String> bashWriteTargets(String command) {
  final targets = <String>{};
  void add(String raw) {
    var path = raw.trim();
    if (path.length >= 2 &&
        ((path.startsWith('"') && path.endsWith('"')) ||
            (path.startsWith("'") && path.endsWith("'")))) {
      path = path.substring(1, path.length - 1);
    }
    if (path.isEmpty ||
        path.startsWith('&') ||
        path.startsWith('-') ||
        path == '/dev/null' ||
        path.startsWith('/dev/')) {
      return;
    }
    if (_pathLikeToken(path)) targets.add(path);
  }

  for (final match in RegExp(
    r'(?:^|[^0-9>])>>?\s*([^\s;&|]+)',
  ).allMatches(command)) {
    add(match.group(1)!);
  }
  for (final match in RegExp(
    r'\bdd\b[^;&|\n]*\bof=([^\s;&|]+)',
  ).allMatches(command)) {
    add(match.group(1)!);
  }
  final segments = _commandSegments(command);
  for (final segment in segments) {
    final tokens = _shellTokens(segment);
    if (tokens.isEmpty) continue;
    final head = tokens.first.split('/').last;
    final args = tokens.skip(1).toList();
    if (head == 'tee') {
      for (final arg in args) {
        if (!arg.startsWith('-')) add(arg);
      }
      continue;
    }
    switch (head) {
      case 'sed':
        final inPlace = args.any(
          (arg) => arg == '-i' || arg.startsWith('-i') || arg == '--in-place',
        );
        if (!inPlace) break;
        final positional = [
          for (final arg in args)
            if (!arg.startsWith('-')) arg,
        ];
        if (positional.length >= 2) {
          for (final path in positional.skip(1)) {
            add(path);
          }
        }
        break;
      case 'tee':
        for (final arg in args) {
          if (!arg.startsWith('-')) add(arg);
        }
        break;
      case 'mv':
        // A rename removes every source path and creates the destination.
        for (final arg in args) {
          if (!arg.startsWith('-')) add(arg);
        }
        break;
      case 'cp':
      case 'install':
        final positional = [
          for (final arg in args)
            if (!arg.startsWith('-')) arg,
        ];
        if (positional.length >= 2) add(positional.last);
        break;
      case 'rm':
      case 'touch':
      case 'truncate':
      case 'chmod':
      case 'chown':
        for (final arg in args) {
          if (!arg.startsWith('-')) add(arg);
        }
        break;
      case 'python':
      case 'python3':
      case 'node':
      case 'perl':
      case 'ruby':
      case 'dart':
      case 'sh':
      case 'bash':
        final inline = command.contains('<<') ||
            args.any((arg) => arg == '-c' || arg == '-e' || arg == '-') ||
            RegExp(r'\s-\s').hasMatch(segment);
        if (!inline) break;
        if (_looksLikeScriptWrite(command)) {
          for (final path in _quotedScriptPaths(command)) {
            add(path);
          }
        }
        break;
    }
  }
  return targets.toList();
}

/// Resolves the paths a Bash [command] may write under [root], tracking
/// `cd`/subshell working directories, rename sources and `mkdir` parents.
/// Used for AC3 scope attribution (not for trusting the command string).
List<String> bashCommandWriteTargets(
  String command, {
  required String root,
}) {
  final baseRoot = p.normalize(p.absolute(root));
  var current = baseRoot;
  final stack = <String>[];
  final targets = <String>{};

  void addResolved(String raw) {
    var path = raw.trim();
    if (path.length >= 2 &&
        ((path.startsWith('"') && path.endsWith('"')) ||
            (path.startsWith("'") && path.endsWith("'")))) {
      path = path.substring(1, path.length - 1);
    }
    if (path.isEmpty ||
        path.startsWith('-') ||
        path == '/dev/null' ||
        path.startsWith('/dev/')) {
      return;
    }
    targets.add(
      p.normalize(p.isAbsolute(path) ? path : p.join(current, path)),
    );
  }

  if (command.contains('<<')) {
    // Heredoc scripts span multiple lines; resolve their quoted targets as a
    // whole command rather than per newline segment.
    for (final raw in bashWriteTargets(command)) {
      addResolved(raw);
    }
    final sorted = targets.toList()..sort();
    return sorted;
  }
  for (final rawSegment in _commandSegments(command)) {
    var segment = rawSegment.trim();
    if (segment.isEmpty) continue;
    var leadingOpen = 0;
    while (segment.startsWith('(')) {
      leadingOpen++;
      segment = segment.substring(1).trimLeft();
    }
    for (var i = 0; i < leadingOpen; i++) {
      stack.add(current);
    }
    var trailingClose = 0;
    while (segment.endsWith(')')) {
      trailingClose++;
      segment = segment.substring(0, segment.length - 1).trimRight();
    }
    final tokens = _shellTokens(segment);
    if (tokens.isNotEmpty) {
      final head = tokens.first.split('/').last;
      final args = tokens.skip(1).toList();
      if (head == 'cd' || head == 'pushd') {
        final positional = [
          for (final arg in args)
            if (!arg.startsWith('-')) arg,
        ];
        if (positional.isNotEmpty && positional.first != '-') {
          final next = positional.first;
          if (!next.contains(r'$')) {
            current = p.normalize(
              p.isAbsolute(next) ? next : p.join(current, next),
            );
          }
        }
      } else {
        for (final raw in bashWriteTargets(segment)) {
          addResolved(raw);
        }
        if (head == 'mkdir') {
          for (final arg in args) {
            if (!arg.startsWith('-')) addResolved(arg);
          }
        }
        if (head == 'mv') {
          for (final arg in args) {
            if (!arg.startsWith('-')) addResolved(arg);
          }
        }
      }
    }
    for (var i = 0; i < trailingClose; i++) {
      if (stack.isNotEmpty) {
        current = stack.removeLast();
      }
    }
  }
  final sorted = targets.toList()..sort();
  return sorted;
}

/// Successful Bash calls that appear to modify files under [cwd].
List<BashWorkspaceMutation> extractBashWorkspaceMutations(
  List<Map<String, Object?>> entries, {
  int fromIndex = 0,
  int? beforeIndex,
  String cwd = '',
}) {
  final out = <BashWorkspaceMutation>[];
  final root = p.normalize(p.absolute(cwd.isEmpty ? '.' : cwd));
  final seen = <String>{};
  for (final call in recordedToolCalls(entries)) {
    if (call.name != 'Bash' || call.isError) continue;
    if (call.resultEntryIndex < fromIndex) continue;
    if (beforeIndex != null && call.resultEntryIndex >= beforeIndex) continue;
    final command = call.command.trim();
    if (command.isEmpty) continue;
    final targets = bashCommandWriteTargets(command, root: root);
    final provablyReadOnly =
        _commandSegments(command).every(_provablyReadOnlySegment);
    final awkTargetsUntrusted = _commandSegments(command).any((segment) {
      final tokens = _shellTokens(segment);
      if (tokens.isEmpty) return false;
      final head = tokens.first.split('/').last;
      return head == 'awk' || head == 'gawk' || head == 'mawk';
    });
    if (awkTargetsUntrusted ||
        (targets.isEmpty && (bashHasOpaqueWrite(command) || !provablyReadOnly))) {
      final synthetic = p.join(root, '<bash-write>.dart');
      if (seen.add(synthetic)) {
        out.add(
          BashWorkspaceMutation(
            path: synthetic,
            command: command,
            toolUseId: call.id,
            entryIndex: call.resultEntryIndex,
            opaque: true,
          ),
        );
      }
      continue;
    }
    for (final raw in targets) {
      final resolved = p.normalize(raw);
      if (cwd.isNotEmpty &&
          !p.equals(resolved, root) &&
          !p.isWithin(root, resolved)) {
        continue;
      }
      if (!seen.add(resolved)) continue;
      out.add(
        BashWorkspaceMutation(
          path: resolved,
          command: command,
          toolUseId: call.id,
          entryIndex: call.resultEntryIndex,
        ),
      );
    }
  }
  return out;
}

/// The files delivered by [entries] between [fromIndex] and [beforeIndex],
/// one per path, newest edit index last. Successful Bash commands that
/// write workspace files are counted too.
List<DeliveredFile> extractDeliveredFiles(
  List<Map<String, Object?>> entries, {
  int fromIndex = 0,
  int? beforeIndex,
  String cwd = '',
}) {
  final changes = extractFileChanges(
    entries,
    fromIndex: fromIndex,
    beforeIndex: beforeIndex,
    cwd: cwd,
  );
  final byPath = <String, List<FileChangeRecord>>{};
  for (final change in changes) {
    byPath.putIfAbsent(change.path, () => []).add(change);
  }
  final delivered = [
    for (final MapEntry(:key, :value) in byPath.entries)
      DeliveredFile(
        path: key,
        kind: changeKindOf(key),
        addedLines: value.fold(0, (sum, c) => sum + _linesOf(c.addedText)),
        removedLines: value.fold(0, (sum, c) => sum + _linesOf(c.removedText)),
        edits: value.length,
        lastEditIndex: value
            .map((c) => c.entryIndex)
            .reduce((a, b) => a > b ? a : b),
      ),
  ];
  final known = {for (final file in delivered) file.path};
  for (final mutation in extractBashWorkspaceMutations(
    entries,
    fromIndex: fromIndex,
    beforeIndex: beforeIndex,
    cwd: cwd,
  )) {
    if (mutation.opaque) continue;
    if (!known.add(mutation.path)) continue;
    delivered.add(
      DeliveredFile(
        path: mutation.path,
        kind: changeKindOf(mutation.path),
        edits: 1,
        lastEditIndex: mutation.entryIndex,
      ),
    );
  }
  return delivered..sort((a, b) => a.path.compareTo(b.path));
}

final _ansi = RegExp(r'\x1B\[[0-9;]*[A-Za-z]');
final _envBlockedPattern = RegExp(
  r'(command not found|is not recognized as an internal or external command|'
  r'cannot find (?:module|dart|flutter|node|python)|is not installed|'
  r'no such file or directory[^\n]*(?:dart|flutter|npm|node|pytest|python|cargo|go-)|'
  r'requires? (?:the )?.*sdk|environment .* not (?:available|found)|'
  r'could not find (?:dart|flutter|npm|node|pytest|python))',
  caseSensitive: false,
);
final _failureLinePattern = RegExp(
  r'(^|\s)(FAILED|FAIL|not ok|✗|×|Expected:|Actual:|AssertionError|'
  r'Some tests failed|Test failed|tests? failed|[1-9]\d* failing|'
  r'error:|Exception|exit status [1-9])',
  caseSensitive: false,
);

/// The raw output with ANSI escapes removed.
String stripAnsi(String text) => text.replaceAll(_ansi, '');

/// Whether [output] names a missing toolchain/environment rather than a
/// failing assertion.
bool looksLikeBlockedEnvironment(String output) =>
    _envBlockedPattern.hasMatch(stripAnsi(output));

/// The lines of [output] that name failures, normalized.
List<String> failureLines(String output) {
  final lines = <String>[];
  for (final raw in stripAnsi(output).split(RegExp(r'\r?\n'))) {
    final line = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (line.isEmpty) continue;
    if (RegExp(
      r'\b0 (?:tests? )?failed\b',
      caseSensitive: false,
    ).hasMatch(line)) {
      continue;
    }
    if (_failureLinePattern.hasMatch(line)) lines.add(line);
  }
  return lines;
}

/// A stable fingerprint of how a failed run failed, so a known baseline
/// failure can be told apart from a new one. It hashes the whole normalized
/// output (test names, failure details and generic lines alike), so a new
/// failure sharing only a generic summary line is not mistaken for baseline.
String failureSignature(String output) {
  final normalized = stripAnsi(output)
      .split(RegExp(r'\r?\n'))
      .map((line) => line.trim().replaceAll(RegExp(r'\s+'), ' '))
      .where((line) => line.isNotEmpty)
      .toList();
  return crypto.sha256.convert(utf8.encode(normalized.join('\n'))).toString();
}

/// The first few failure lines, for showing beside the fingerprint.
String failureSummary(String output) {
  final lines = failureLines(output);
  if (lines.isNotEmpty) {
    return lines.take(3).join(' | ');
  }
  final trimmed = stripAnsi(output).trim();
  if (trimmed.isEmpty) return '(no output)';
  return trimmed.length <= 240 ? trimmed : '${trimmed.substring(0, 240)}…';
}

/// One recorded test command result.
class TestEvidence {
  const TestEvidence({
    required this.rawCommand,
    required this.exitCode,
    required this.status,
    required this.resultRef,
    this.entryUuid,
    this.output = '',
    this.resultEntryIndex = 0,
    this.stale = false,
    this.timedOut = false,
  });

  final String rawCommand;
  final int? exitCode;
  final TestStatus status;

  /// The tool_use_id of the recorded Bash call (its result reference).
  final String resultRef;
  final String? entryUuid;
  final String output;
  final int resultEntryIndex;
  final bool stale;
  final bool timedOut;

  /// The status a real recorded result implies, from its exit code and
  /// output. A failing assertion is [TestStatus.failed]; a missing tool or
  /// unreadable environment is [TestStatus.blockedEnv]. An exit code of 0
  /// with failure lines in the output (a masked shell exit) is still failed.
  static TestStatus statusFor({int? exitCode, String output = ''}) {
    if (exitCode == 0) {
      if (failureLines(output).isNotEmpty) return TestStatus.failed;
      return TestStatus.passed;
    }
    if (exitCode == 127 || looksLikeBlockedEnvironment(output)) {
      return TestStatus.blockedEnv;
    }
    if (exitCode != null) return TestStatus.failed;
    return TestStatus.notRun;
  }

  TestEvidence copyWith({bool? stale}) => TestEvidence(
    rawCommand: rawCommand,
    exitCode: exitCode,
    status: status,
    resultRef: resultRef,
    entryUuid: entryUuid,
    output: output,
    resultEntryIndex: resultEntryIndex,
    stale: stale ?? this.stale,
    timedOut: timedOut,
  );

  Map<String, Object?> toJson() => {
    'rawCommand': rawCommand,
    'exitCode': exitCode,
    'status': status.wire,
    'resultRef': resultRef,
    if (entryUuid != null) 'entryUuid': entryUuid,
    if (stale) 'stale': true,
    if (timedOut) 'timedOut': true,
  };
}

/// A failure seen in a fresh run, marked baseline or not.
class TestFailureRecord {
  const TestFailureRecord({
    required this.command,
    required this.signature,
    required this.summary,
    required this.resultRef,
    required this.baseline,
  });

  final String command;
  final String signature;
  final String summary;
  final String resultRef;
  final bool baseline;

  Map<String, Object?> toJson() => {
    'command': command,
    'summary': summary,
    'resultRef': resultRef,
    'baseline': baseline,
  };
}

/// Test evidence from the recorded Bash calls in [entries] whose result is
/// between [fromIndex] and [beforeIndex]. Commands are not re-run.
List<TestEvidence> extractTestEvidence(
  List<Map<String, Object?>> entries, {
  int fromIndex = 0,
  int? beforeIndex,
}) {
  final evidence = <TestEvidence>[];
  for (final call in recordedToolCalls(entries)) {
    if (call.name != 'Bash') continue;
    if (call.resultEntryIndex < fromIndex) continue;
    if (beforeIndex != null && call.resultEntryIndex >= beforeIndex) continue;
    final result = call.result;
    if (result['backgroundTaskId'] != null) continue;
    final timedOut = result['timedOut'] == true;
    final exitCode = call.exitCode;
    if (exitCode == null && !timedOut) continue;
    final command = call.command.trim();
    if (command.isEmpty) continue;
    final output = call.output;
    final status = timedOut && exitCode == null
        ? TestStatus.failed
        : TestEvidence.statusFor(exitCode: exitCode, output: output);
    evidence.add(
      TestEvidence(
        rawCommand: command,
        exitCode: exitCode,
        status: status,
        resultRef: call.id,
        entryUuid: call.resultEntryUuid,
        output: output,
        resultEntryIndex: call.resultEntryIndex,
        timedOut: timedOut,
      ),
    );
  }
  return evidence;
}

/// The baseline failure records from runs recorded before [beforeIndex].
List<TestFailureRecord> extractBaselineFailures(
  List<Map<String, Object?>> entries, {
  int beforeIndex = 0,
}) {
  final failures = <TestFailureRecord>[];
  for (final evidence in extractTestEvidence(
    entries,
    beforeIndex: beforeIndex,
  )) {
    if (evidence.status != TestStatus.failed) continue;
    failures.add(
      TestFailureRecord(
        command: evidence.rawCommand,
        signature: failureSignature(evidence.output),
        summary: failureSummary(evidence.output),
        resultRef: evidence.resultRef,
        baseline: true,
      ),
    );
  }
  return failures;
}

/// Marks evidence whose result came before the newest delivered edit as
/// stale: it no longer proves the current files pass.
List<TestEvidence> markStaleEvidence(
  List<TestEvidence> evidence,
  int lastEditEntryIndex,
) => [
  for (final run in evidence)
    if (run.resultEntryIndex < lastEditEntryIndex)
      run.copyWith(stale: true)
    else
      run,
];

/// A project's detected test commands and where they were found.
class ProjectTestConfig {
  const ProjectTestConfig({this.commands = const [], this.sources = const []});

  final List<String> commands;
  final List<String> sources;

  bool get isEmpty => commands.isEmpty;

  Map<String, Object?> toJson() => {'commands': commands, 'sources': sources};

  /// Detects the project's test command(s) from its config files under
  /// [cwd]. No command is run here. When [deliveredPaths] is given, the
  /// nearest package configuration for each delivered file (monorepo aware)
  /// determines which commands must run.
  static ProjectTestConfig detect(
    String cwd, {
    List<String> deliveredPaths = const [],
  }) {
    final commands = <String>[];
    final sources = <String>[];
    void add(String command, String source) {
      if (!commands.contains(command)) commands.add(command);
      if (!sources.contains(source)) sources.add(source);
    }

    void scanDir(String dir, String sourcePrefix) {
      bool exists(String name) => File(p.join(dir, name)).existsSync();
      String source(String name) =>
          sourcePrefix.isEmpty ? name : '$sourcePrefix/$name';
      if (exists('pubspec.yaml')) {
        final text = _read(p.join(dir, 'pubspec.yaml'));
        final flutter = RegExp(
          r'^\s*flutter\s*:|\bsdk:\s*flutter\b',
          multiLine: true,
        ).hasMatch(text);
        add(flutter ? 'flutter test' : 'dart test', source('pubspec.yaml'));
      }
      if (exists('package.json')) {
        final text = _read(p.join(dir, 'package.json'));
        try {
          final json = asMap(jsonDecode(text));
          final scripts = asMap(json['scripts']);
          if (asString(scripts['test'])?.trim().isNotEmpty ?? false) {
            add('npm test', source('package.json'));
          }
        } on FormatException {
          // An unreadable package.json names no command.
        }
      }
      for (final name in const ['pytest.ini', 'tox.ini', 'setup.cfg']) {
        if (exists(name)) add('pytest', source(name));
      }
      if (exists('pyproject.toml')) {
        final text = _read(p.join(dir, 'pyproject.toml'));
        if (text.contains('pytest') || text.contains('[tool.pytest')) {
          add('pytest', source('pyproject.toml'));
        }
      }
      if (exists('Cargo.toml')) add('cargo test', source('Cargo.toml'));
      if (exists('go.mod')) add('go test ./...', source('go.mod'));
      if (exists('Makefile')) {
        final text = _read(p.join(dir, 'Makefile'));
        if (RegExp(r'^test\s*:', multiLine: true).hasMatch(text)) {
          add('make test', source('Makefile'));
        }
      }
    }

    bool hasConfig(String dir) {
      for (final name in const [
        'pubspec.yaml',
        'package.json',
        'pytest.ini',
        'tox.ini',
        'setup.cfg',
        'pyproject.toml',
        'Cargo.toml',
        'go.mod',
        'Makefile',
      ]) {
        if (File(p.join(dir, name)).existsSync()) return true;
      }
      return false;
    }

    final root = p.normalize(p.absolute(cwd));
    final scanned = <String>{};
    if (deliveredPaths.isNotEmpty) {
      for (final path in deliveredPaths) {
        final abs = p.normalize(
          p.isAbsolute(path) ? path : p.join(root, path),
        );
        if (!p.isWithin(root, abs) && !p.equals(root, abs)) continue;
        var dir = p.dirname(abs);
        String? found;
        while (true) {
          if (hasConfig(dir)) {
            found = dir;
            break;
          }
          if (p.equals(dir, root)) break;
          final parent = p.dirname(dir);
          if (parent == dir) break;
          dir = parent;
        }
        final target = found ?? root;
        if (!scanned.add(target)) continue;
        final rel = p.relative(target, from: root);
        scanDir(target, rel == '.' ? '' : rel.replaceAll(r'\', '/'));
      }
      if (!scanned.contains(root) && scanned.isEmpty) {
        scanDir(root, '');
      }
    } else {
      scanDir(root, '');
    }
    return ProjectTestConfig(commands: commands, sources: sources);
  }

  static String _read(String path) {
    try {
      return File(path).readAsStringSync();
    } on FileSystemException {
      return '';
    }
  }
}

/// Whether [evidenceCommand] ran [configured] as the command whose exit
/// code the recorded result carries: as a segment of a `&&`/`;` chain that
/// is the last segment, or with arguments added, normalized for whitespace.
///
/// Commands that mask or transform the test's exit code (`||`, pipes,
/// negation, command substitution, newlines, or trailing commands after
/// the test) never match: their success does not prove the test passed.
bool commandMatches(String evidenceCommand, String configured) {
  String norm(String value) => value.trim().replaceAll(RegExp(r'\s+'), ' ');
  final expected = norm(configured);
  if (expected.isEmpty) return false;
  final raw = evidenceCommand.replaceAll('\r', '').trim();
  if (raw.isEmpty) return false;
  final actual = norm(raw);
  if (actual == expected) return true;
  if (raw.contains('\n') ||
      raw.contains('|') ||
      raw.contains('&') && !raw.contains('&&') ||
      RegExp(r'(?<!&)&(?!&)').hasMatch(raw) ||
      raw.contains('`') ||
      raw.contains(r'$(') ||
      raw.startsWith('!') ||
      RegExp(r'^\s*(?:time\s+|env\s+)?!').hasMatch(raw)) {
    return false;
  }
  final parts = [
    for (final part in actual.split(RegExp(r'\s*(?:&&|;)\s*')))
      if (part.isNotEmpty) norm(part),
  ];
  if (parts.isEmpty) return false;
  // The configured command must be the last command whose exit status is
  // the result's AND must match exactly: extra filters/files are a partial
  // test run, not proof the whole configured suite passed.
  final last = parts.last;
  return last == expected;
}

/// One risk row of the matrix.
class RiskMatrixRow {
  const RiskMatrixRow({
    required this.id,
    required this.area,
    required this.risk,
    required this.files,
    required this.commands,
    required this.requiresTests,
    this.status = TestStatus.notRun,
    this.rawCommand,
    this.exitCode,
    this.resultRef,
    this.detail = '',
    this.commandResults = const [],
  });

  final String id;
  final String area;
  final String risk;
  final List<String> files;
  final List<String> commands;
  final bool requiresTests;
  final TestStatus status;
  final String? rawCommand;
  final int? exitCode;
  final String? resultRef;
  final String detail;
  final List<Map<String, Object?>> commandResults;

  Map<String, Object?> toJson() => {
    'id': id,
    'area': area,
    'risk': risk,
    'files': files,
    'commands': commands,
    'requiresTests': requiresTests,
    'status': status.wire,
    if (rawCommand != null) 'rawCommand': rawCommand,
    if (exitCode != null) 'exitCode': exitCode,
    if (resultRef != null) 'resultRef': resultRef,
    if (detail.isNotEmpty) 'detail': detail,
    if (commandResults.isNotEmpty) 'commandResults': commandResults,
  };
}

/// The matrix of risks and recorded test evidence for one delivery.
class RiskTestMatrix {
  const RiskTestMatrix({
    required this.rows,
    required this.evidence,
    required this.staleEvidence,
    required this.baselineFailures,
    required this.newFailures,
    this.integrityRejected = false,
  });

  final List<RiskMatrixRow> rows;
  final List<TestEvidence> evidence;
  final List<TestEvidence> staleEvidence;
  final List<TestFailureRecord> baselineFailures;
  final List<TestFailureRecord> newFailures;
  final bool integrityRejected;

  bool get requiresTests => rows.any((row) => row.requiresTests);

  /// Rows that need tests and did not pass.
  List<RiskMatrixRow> get incompleteRows => [
    for (final row in rows)
      if (row.requiresTests && row.status != TestStatus.passed) row,
  ];

  bool get allRequiredPassed => incompleteRows.isEmpty && !integrityRejected;

  Map<String, int> get counts => {
    for (final status in TestStatus.values)
      status.wire: rows.where((row) => row.status == status).length,
  };

  Map<String, Object?> toJson() => {
    'status': allRequiredPassed ? 'passed' : 'incomplete',
    if (integrityRejected) 'integrityRejected': true,
    'rows': [for (final row in rows) row.toJson()],
    'counts': counts,
    'evidence': [for (final run in evidence) run.toJson()],
    'staleEvidence': [for (final run in staleEvidence) run.toJson()],
    'baselineFailures': [for (final f in baselineFailures) f.toJson()],
    'newFailures': [for (final f in newFailures) f.toJson()],
  };

  /// Builds the matrix from the delivered files, the project's test
  /// configuration, all recorded test evidence (fresh or stale) and the
  /// baseline failures known before this delivery.
  factory RiskTestMatrix.build({
    required List<DeliveredFile> delivered,
    required ProjectTestConfig config,
    List<TestEvidence> evidence = const [],
    List<TestFailureRecord> baselineKnown = const [],
  }) {
    final fresh = [
      for (final run in evidence)
        if (!run.stale) run,
    ];
    final stale = [
      for (final run in evidence)
        if (run.stale) run,
    ];
    final baselineSignatures = {
      for (final failure in baselineKnown) failure.signature,
    };
    final baselineCommandKeys = {
      for (final failure in baselineKnown)
        '${failure.signature}\u0000${failure.command.trim().replaceAll(RegExp(r'\s+'), ' ')}',
    };

    final baselineFailures = <TestFailureRecord>[];
    final newFailures = <TestFailureRecord>[];
    for (final run in fresh) {
      if (run.status != TestStatus.failed) continue;
      final signature = failureSignature(run.output);
      final commandKey = run.rawCommand.trim().replaceAll(
        RegExp(r'\s+'),
        ' ',
      );
      final record = TestFailureRecord(
        command: run.rawCommand,
        signature: signature,
        summary: failureSummary(run.output),
        resultRef: run.resultRef,
        // A baseline failure only covers the same failure from the same
        // command: another command's failure with a similar output is new.
        baseline:
            baselineSignatures.contains(signature) &&
            baselineCommandKeys.contains('$signature\u0000$commandKey'),
      );
      if (record.baseline) {
        baselineFailures.add(record);
      } else {
        newFailures.add(record);
      }
    }

    final byKind = <ChangeKind, List<DeliveredFile>>{};
    for (final file in delivered) {
      byKind.putIfAbsent(file.kind, () => []).add(file);
    }

    RiskMatrixRow rowFor(
      String id,
      String area,
      String risk,
      List<DeliveredFile> files, {
      required bool requiresTests,
    }) {
      final paths = [for (final file in files) file.path];
      final commands = requiresTests ? config.commands : const <String>[];
      if (!requiresTests) {
        return RiskMatrixRow(
          id: id,
          area: area,
          risk: risk,
          files: paths,
          commands: const [],
          requiresTests: false,
          status: TestStatus.notRun,
          detail: 'no test command required for this change type',
        );
      }
      if (commands.isEmpty) {
        return RiskMatrixRow(
          id: id,
          area: area,
          risk: risk,
          files: paths,
          commands: const [],
          requiresTests: true,
          status: TestStatus.notRun,
          detail: 'no project test command detected',
        );
      }

      final commandResults = <Map<String, Object?>>[];
      TestStatus combined = TestStatus.passed;
      String? rawCommand;
      int? exitCode;
      String? resultRef;
      String detail = '';
      var anyFailed = false;
      var anyBlocked = false;
      var anyMissing = false;
      var anyPassed = false;
      for (final command in commands) {
        final matching = [
          for (final run in fresh)
            if (commandMatches(run.rawCommand, command)) run,
        ];
        final staleMatching = [
          for (final run in stale)
            if (commandMatches(run.rawCommand, command)) run,
        ];
        if (matching.isEmpty) {
          anyMissing = true;
          final staleNote = staleMatching.isEmpty
              ? ''
              : ' (stale evidence: ${staleMatching.last.resultRef})';
          commandResults.add({
            'command': command,
            'status': TestStatus.notRun.wire,
            if (staleNote.isNotEmpty)
              'detail': 'stale evidence exists$staleNote',
          });
          continue;
        }
        final latest = matching.last;
        rawCommand = latest.rawCommand;
        exitCode = latest.exitCode;
        resultRef = latest.resultRef;
        commandResults.add({
          'command': command,
          'status': latest.status.wire,
          'rawCommand': latest.rawCommand,
          'exitCode': latest.exitCode,
          'resultRef': latest.resultRef,
        });
        switch (latest.status) {
          case TestStatus.failed:
            anyFailed = true;
          case TestStatus.blockedEnv:
            anyBlocked = true;
          case TestStatus.passed:
            anyPassed = true;
          case TestStatus.notRun:
            anyMissing = true;
        }
      }
      if (anyFailed) {
        combined = TestStatus.failed;
        detail = 'a recorded test command failed';
      } else if (anyMissing) {
        combined = TestStatus.notRun;
        detail = 'no fresh recorded run for every configured test command';
      } else if (anyBlocked) {
        combined = TestStatus.blockedEnv;
        detail = 'a test command could not run in this environment';
      } else if (anyPassed) {
        combined = TestStatus.passed;
      }
      return RiskMatrixRow(
        id: id,
        area: area,
        risk: risk,
        files: paths,
        commands: commands,
        requiresTests: true,
        status: combined,
        rawCommand: rawCommand,
        exitCode: exitCode,
        resultRef: resultRef,
        detail: detail,
        commandResults: commandResults,
      );
    }

    final rows = <RiskMatrixRow>[
      if (byKind[ChangeKind.code] case final files?)
        rowFor(
          'code',
          'changed code',
          'Behavior regressions in changed source files',
          files,
          requiresTests: true,
        ),
      if (byKind[ChangeKind.test] case final files?)
        rowFor(
          'tests',
          'tests',
          'Changed tests or assertions may hide regressions',
          files,
          requiresTests: true,
        ),
      if (byKind[ChangeKind.config] case final files?)
        rowFor(
          'config',
          'config',
          'Project/build configuration change may affect test execution',
          files,
          requiresTests: true,
        ),
      if (byKind[ChangeKind.docs] case final files?)
        rowFor(
          'docs',
          'docs',
          'Documentation change carries low code regression risk',
          files,
          requiresTests: false,
        ),
      if (byKind[ChangeKind.other] case final files?)
        rowFor(
          'other',
          'other',
          'Non-code deliverable checked against the acceptance criteria',
          files,
          requiresTests: false,
        ),
    ];

    return RiskTestMatrix(
      rows: rows,
      evidence: evidence,
      staleEvidence: stale,
      baselineFailures: baselineFailures,
      newFailures: newFailures,
    );
  }
}

/// Why claimed evidence does not match the recorded tool results.
class EvidenceProblem {
  const EvidenceProblem(this.code, this.detail, {this.resultRef});

  /// `fake_evidence` or `stale_evidence`.
  final String code;
  final String detail;
  final String? resultRef;

  Map<String, Object?> toJson() => {
    'code': code,
    'detail': detail,
    if (resultRef != null) 'resultRef': resultRef,
  };
}

/// Checks claimed [evidence] against the recorded Bash calls in [entries]:
/// the result reference must exist, the command and exit code must match
/// what was actually recorded, and the claimed status must follow from the
/// recorded result. Runs before [lastEditEntryIndex] are stale. Anything
/// that does not match is refused as fake evidence, fail closed.
List<EvidenceProblem> validateClaimedEvidence(
  List<Map<String, Object?>> entries,
  List<TestEvidence> claimed, {
  int lastEditEntryIndex = 0,
}) {
  final recorded = {
    for (final call in recordedToolCalls(entries))
      if (call.name == 'Bash') call.id: call,
  };
  final problems = <EvidenceProblem>[];
  for (final run in claimed) {
    final call = recorded[run.resultRef];
    if (call == null) {
      problems.add(
        EvidenceProblem(
          'fake_evidence',
          'No recorded Bash result with reference ${run.resultRef}.',
          resultRef: run.resultRef,
        ),
      );
      continue;
    }
    if (call.command.trim() != run.rawCommand.trim()) {
      problems.add(
        EvidenceProblem(
          'fake_evidence',
          'Claimed command "${run.rawCommand}" does not match recorded '
              'command "${call.command.trim()}".',
          resultRef: run.resultRef,
        ),
      );
      continue;
    }
    final actualExit = call.exitCode;
    if (actualExit != run.exitCode) {
      problems.add(
        EvidenceProblem(
          'fake_evidence',
          'Claimed exit code ${run.exitCode} does not match recorded '
              'exit code $actualExit for ${run.resultRef}.',
          resultRef: run.resultRef,
        ),
      );
      continue;
    }
    final actualStatus = TestEvidence.statusFor(
      exitCode: actualExit,
      output: call.output,
    );
    if (actualStatus != run.status) {
      problems.add(
        EvidenceProblem(
          'fake_evidence',
          'Claimed status ${run.status.wire} does not match recorded '
              'status ${actualStatus.wire} for ${run.resultRef}.',
          resultRef: run.resultRef,
        ),
      );
      continue;
    }
    if (run.resultEntryIndex != 0
        ? run.resultEntryIndex < lastEditEntryIndex
        : call.resultEntryIndex < lastEditEntryIndex) {
      problems.add(
        EvidenceProblem(
          'stale_evidence',
          'Evidence ${run.resultRef} was recorded before the last edit.',
          resultRef: run.resultRef,
        ),
      );
    }
  }
  return problems;
}

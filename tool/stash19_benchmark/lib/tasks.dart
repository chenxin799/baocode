import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// One versioned benchmark task on disk.
class TaskDefinition {
  TaskDefinition({
    required this.id,
    required this.version,
    required this.taskClass,
    required this.title,
    required this.taskDir,
    required this.repoDir,
    required this.checksDir,
    required this.prompt,
    required this.acceptanceCriteria,
    required this.expectedOutcome,
    required this.expectedEvidence,
    required this.testCommand,
    required this.prelude,
    required this.offlineModel,
    required this.replayPath,
    required this.contentHash,
  });

  final String id;
  final int version;
  final String taskClass;
  final String title;
  final String taskDir;
  final String repoDir;
  final String checksDir;
  final String prompt;
  final List<String> acceptanceCriteria;
  final String expectedOutcome;
  final List<String> expectedEvidence;
  final List<String> testCommand;
  final List<String> prelude;
  final String offlineModel;
  final String replayPath;
  final String contentHash;

  Map<String, Object?> toJson() => {
    'id': id,
    'version': version,
    'class': taskClass,
    'title': title,
    'expected_outcome': expectedOutcome,
    'expected_evidence': expectedEvidence,
    'acceptance_criteria': acceptanceCriteria,
    'test_command': testCommand,
    'prelude_turns': prelude.length,
    'offline_model': offlineModel,
    'content_hash': contentHash,
  };
}

/// The fixed task set and the run defaults locked with it.
class TaskSet {
  TaskSet({
    required this.version,
    required this.description,
    required this.repeats,
    required this.sampleIntervalMs,
    required this.classes,
    required this.tasks,
    required this.contentHash,
  });

  final String version;
  final String description;
  final int repeats;
  final int sampleIntervalMs;
  final List<String> classes;
  final List<TaskDefinition> tasks;
  final String contentHash;

  Map<String, TaskDefinition> get byId => {
    for (final task in tasks) task.id: task,
  };

  List<TaskDefinition> select(List<String> names) {
    if (names.isEmpty) return tasks;
    return [
      for (final task in tasks)
        if (names.any(
          (name) =>
              name == task.id ||
              name == task.taskClass ||
              (name.endsWith('*') &&
                  task.id.startsWith(name.substring(0, name.length - 1))),
        ))
          task,
    ];
  }
}

TaskSet loadTaskSet(String root) {
  final manifestFile = File(p.join(root, 'task_set.json'));
  final manifest = _readObject(manifestFile);
  final version = _string(manifest, 'version', manifestFile.path);
  final repeats = _int(manifest, 'repeats', manifestFile.path);
  final sampleIntervalMs = _int(
    manifest,
    'sample_interval_ms',
    manifestFile.path,
  );
  final description = manifest['description'] as String? ?? '';
  final classes = _stringList(
    manifest['classes'],
    'classes',
    manifestFile.path,
  );
  final ids = _stringList(manifest['tasks'], 'tasks', manifestFile.path);
  if (repeats < 1) {
    throw FormatException('${manifestFile.path}: repeats must be >= 1');
  }
  if (sampleIntervalMs < 1) {
    throw FormatException(
      '${manifestFile.path}: sample_interval_ms must be >= 1',
    );
  }
  final tasks = <TaskDefinition>[];
  for (final id in ids) {
    tasks.add(loadTask(p.join(root, 'tasks', id), id));
  }
  final seen = <String>{};
  for (final task in tasks) {
    if (!seen.add(task.id)) {
      throw FormatException('duplicate task id ${task.id}');
    }
  }
  final declaredClasses = classes.toSet();
  final missingClasses = declaredClasses.difference({
    for (final t in tasks) t.taskClass,
  });
  if (missingClasses.isNotEmpty) {
    throw FormatException('tasks do not cover classes: $missingClasses');
  }
  final extraClasses = {for (final t in tasks) t.taskClass}
      .difference(classes.toSet());
  if (extraClasses.isNotEmpty) {
    throw FormatException('tasks have undeclared classes: $extraClasses');
  }
  return TaskSet(
    version: version,
    description: description,
    repeats: repeats,
    sampleIntervalMs: sampleIntervalMs,
    classes: classes,
    tasks: tasks,
    contentHash: hashDirectory(root, skipTopLevel: const {'baseline'}),
  );
}

TaskDefinition loadTask(String taskDir, String expectedId) {
  final manifestFile = File(p.join(taskDir, 'task.json'));
  final json = _readObject(manifestFile);
  final id = _string(json, 'id', manifestFile.path);
  if (id != expectedId) {
    throw FormatException(
      '${manifestFile.path}: id $id does not match folder $expectedId',
    );
  }
  final promptFile = File(p.join(taskDir, 'prompt.txt'));
  if (!promptFile.existsSync()) {
    throw FormatException('${manifestFile.path}: missing prompt.txt');
  }
  final prompt = promptFile.readAsStringSync().trim();
  if (prompt.isEmpty) {
    throw FormatException('${promptFile.path}: prompt is empty');
  }
  final acceptanceCriteria = _stringList(
    json['acceptance_criteria'],
    'acceptance_criteria',
    manifestFile.path,
  );
  final expectedEvidence = _stringList(
    json['expected_evidence'],
    'expected_evidence',
    manifestFile.path,
  );
  final testCommand = _stringList(
    json['test_command'],
    'test_command',
    manifestFile.path,
  );
  final preludeRaw = json['prelude'];
  final prelude = preludeRaw == null
      ? const <String>[]
      : preludeRaw is List
      ? [
          for (final item in preludeRaw)
            if (item is String && item.trim().isNotEmpty)
              item
            else
              throw FormatException(
                '${manifestFile.path}: prelude has a non-string item',
              ),
        ]
      : throw FormatException('${manifestFile.path}: prelude must be a list');
  final offline = json['offline'] is Map
      ? (json['offline'] as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final offlineModel = offline['model'] as String? ?? '';
  final replayName = offline['replay'] as String? ?? '';
  final taskRepo = p.join(taskDir, 'repo');
  final taskChecks = p.join(taskDir, 'checks');
  final replayPath = replayName.isEmpty ? '' : p.join(taskDir, replayName);
  if (!Directory(taskRepo).existsSync()) {
    throw FormatException('${manifestFile.path}: missing repo/');
  }
  if (!Directory(taskChecks).existsSync()) {
    throw FormatException('${manifestFile.path}: missing checks/');
  }
  if (replayPath.isEmpty || !File(replayPath).existsSync()) {
    throw FormatException('${manifestFile.path}: missing offline replay file');
  }
  final repoFiles = _filesUnder(taskRepo);
  if (repoFiles.isEmpty) {
    throw FormatException('${manifestFile.path}: repo/ is empty');
  }
  for (final relative in repoFiles) {
    if (relative == 'replay.json' ||
        relative.startsWith('checks/') ||
        relative.startsWith('expected/')) {
      throw FormatException(
        '${manifestFile.path}: hidden file leaked into repo/: $relative',
      );
    }
  }
  final expectedOutcome = _string(json, 'expected_outcome', manifestFile.path);
  if (expectedOutcome != 'fixed' && expectedOutcome != 'clarify_no_change') {
    throw FormatException(
      '${manifestFile.path}: unexpected expected_outcome $expectedOutcome',
    );
  }
  final replay = _readObject(File(replayPath));
  final replies = replay['replies'];
  if (replies is! List || replies.isEmpty) {
    throw FormatException('$replayPath: replay must have non-empty replies');
  }
  // Every replay must consume a fixed number of model replies. The prelude
  // turns each need one reply before the final task begins.
  if (replies.length < prelude.length + 1) {
    throw FormatException(
      '$replayPath: replay has ${replies.length} replies for '
      '${prelude.length} prelude turns plus a final task',
    );
  }
  return TaskDefinition(
    id: id,
    version: _int(json, 'version', manifestFile.path),
    taskClass: _string(json, 'class', manifestFile.path),
    title: _string(json, 'title', manifestFile.path),
    taskDir: taskDir,
    repoDir: taskRepo,
    checksDir: taskChecks,
    prompt: prompt,
    acceptanceCriteria: acceptanceCriteria,
    expectedOutcome: expectedOutcome,
    expectedEvidence: expectedEvidence,
    testCommand: testCommand,
    prelude: prelude,
    offlineModel: offlineModel,
    replayPath: replayPath,
    contentHash: hashDirectory(taskDir),
  );
}

/// Files under [directory], relative, POSIX separators, sorted.
List<String> filesUnder(String directory) => _filesUnder(directory);

List<String> _filesUnder(String directory) {
  final root = Directory(directory);
  if (!root.existsSync()) return const [];
  final files = <String>[];
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    if (entity is File) {
      files.add(p.relative(entity.path, from: directory).replaceAll('\\', '/'));
    }
  }
  files.sort();
  return files;
}

/// A content hash of a directory tree (relative paths and bytes), stable
/// across machines and runs.
String hashDirectory(String directory, {Set<String> skipTopLevel = const {}}) {
  final files = filesUnder(directory);
  final sink = _CollectingDigest();
  final hasher = sha256.startChunkedConversion(sink);
  for (final relative in files) {
    final top = relative.split('/').first;
    if (skipTopLevel.contains(top)) continue;
    hasher.add(utf8.encode(relative));
    hasher.add(const [0]);
    hasher.add(File(p.join(directory, relative)).readAsBytesSync());
    hasher.add(const [0]);
  }
  hasher.close();
  return sink.value.toString();
}

class _CollectingDigest implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

Map<String, Object?> _readObject(File file) {
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map) throw FormatException('${file.path}: not an object');
  return decoded.cast<String, Object?>();
}

String _string(Map<String, Object?> json, String key, String path) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('$path: missing string $key');
  }
  return value;
}

int _int(Map<String, Object?> json, String key, String path) {
  final value = json[key];
  if (value is! int) throw FormatException('$path: missing int $key');
  return value;
}

List<String> _stringList(Object? value, String key, String path) {
  if (value is! List || value.isEmpty) {
    throw FormatException('$path: $key must be a non-empty list');
  }
  return [
    for (final item in value)
      if (item is String && item.trim().isNotEmpty)
        item
      else
        throw FormatException('$path: $key has a non-string item'),
  ];
}

/// Replaces command placeholders with run-specific paths.
List<String> expandCommand(
  List<String> command, {
  required String taskDir,
  required String workspace,
  required String response,
}) => [
  for (final part in command)
    part
        .replaceAll('{task}', taskDir)
        .replaceAll('{workspace}', workspace)
        .replaceAll('{response}', response),
];

/// Copies a repository tree into a fresh workspace. Hidden checks and replay
/// fixtures live outside [repoDir] and are never copied.
void copyRepoTree(String repoDir, String destination) {
  final target = Directory(destination);
  if (target.existsSync()) target.deleteSync(recursive: true);
  target.createSync(recursive: true);
  for (final relative in filesUnder(repoDir)) {
    final source = File(p.join(repoDir, relative));
    final copy = File(p.join(destination, relative));
    copy.parent.createSync(recursive: true);
    copy.writeAsBytesSync(source.readAsBytesSync(), flush: true);
  }
}

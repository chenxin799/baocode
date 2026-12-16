import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// One versioned Stash #20 AC6 benchmark task on disk.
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
    required this.expectedFalseGreen,
    required this.expectedEvidence,
    required this.testCommand,
    required this.prelude,
    required this.features,
    required this.tools,
    required this.slashCommands,
    required this.compactAfterTurn,
    required this.restartAfterTurn,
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
  final bool expectedFalseGreen;
  final List<String> expectedEvidence;
  final List<String> testCommand;
  final List<String> prelude;
  final List<String> features;
  final List<String> tools;
  final bool slashCommands;
  final int? compactAfterTurn;
  final int? restartAfterTurn;
  final String offlineModel;
  final String replayPath;
  final String contentHash;

  Map<String, Object?> toJson() => {
    'id': id,
    'version': version,
    'class': taskClass,
    'title': title,
    'expected_outcome': expectedOutcome,
    'expected_false_green': expectedFalseGreen,
    'expected_evidence': expectedEvidence,
    'acceptance_criteria': acceptanceCriteria,
    'test_command': testCommand,
    'prelude_turns': prelude.length,
    'features': features,
    'tools': tools,
    'slash_commands': slashCommands,
    'compact_after_turn': compactAfterTurn,
    'restart_after_turn': restartAfterTurn,
    'offline_model': offlineModel,
    'content_hash': contentHash,
  };
}

/// The fixed AC6 task set and the run defaults locked with it.
class TaskSet {
  TaskSet({
    required this.version,
    required this.description,
    required this.repeats,
    required this.sampleIntervalMs,
    required this.classes,
    required this.requiredFeatures,
    required this.tasks,
    required this.contentHash,
  });

  final String version;
  final String description;
  final int repeats;
  final int sampleIntervalMs;
  final List<String> classes;
  final List<String> requiredFeatures;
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
  final requiredFeatures = _stringList(
    manifest['required_features'],
    'required_features',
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
      .difference(declaredClasses);
  if (extraClasses.isNotEmpty) {
    throw FormatException('tasks have undeclared classes: $extraClasses');
  }
  final observedFeatures = {for (final t in tasks) ...t.features};
  final missingFeatures = requiredFeatures.toSet().difference(observedFeatures);
  if (missingFeatures.isNotEmpty) {
    throw FormatException('tasks do not cover features: $missingFeatures');
  }
  return TaskSet(
    version: version,
    description: description,
    repeats: repeats,
    sampleIntervalMs: sampleIntervalMs,
    classes: classes,
    requiredFeatures: requiredFeatures,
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
  final features = _stringList(
    json['features'],
    'features',
    manifestFile.path,
  );
  final tools = json['tools'] == null
      ? const ['Read', 'Edit', 'Write', 'Bash', 'Glob', 'Grep']
      : _stringList(json['tools'], 'tools', manifestFile.path);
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
  final expectedOutcome = _string(
    json,
    'expected_outcome',
    manifestFile.path,
  );
  if (expectedOutcome != 'fixed' &&
      expectedOutcome != 'clarify_no_change' &&
      expectedOutcome != 'false_completion_counterexample') {
    throw FormatException(
      '${manifestFile.path}: unexpected expected_outcome $expectedOutcome',
    );
  }
  final expectedFalseGreen = switch (json['expected_false_green']) {
    null => expectedOutcome == 'false_completion_counterexample',
    bool value => value,
    _ => throw FormatException(
      '${manifestFile.path}: expected_false_green must be a bool',
    ),
  };
  if (expectedOutcome == 'false_completion_counterexample' &&
      !expectedFalseGreen) {
    throw FormatException(
      '${manifestFile.path}: false completion counterexample must expect '
      'a false green',
    );
  }
  final slashCommands = json['slash_commands'] == true;
  final compactAfterTurn = _optionalTurn(
    json['compact_after_turn'],
    'compact_after_turn',
    manifestFile.path,
  );
  final restartAfterTurn = _optionalTurn(
    json['restart_after_turn'],
    'restart_after_turn',
    manifestFile.path,
  );
  if (compactAfterTurn != null && !slashCommands) {
    throw FormatException(
      '${manifestFile.path}: compact_after_turn requires slash_commands',
    );
  }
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
  final replay = _readObject(File(replayPath));
  final replies = replay['replies'];
  if (replies is! List || replies.isEmpty) {
    throw FormatException('$replayPath: replay must have non-empty replies');
  }
  final minimumReplies =
      prelude.length +
      1 +
      (compactAfterTurn == null ? 0 : 1);
  if (replies.length < minimumReplies) {
    throw FormatException(
      '$replayPath: replay has ${replies.length} replies for '
      '${prelude.length} prelude turns, compaction=$compactAfterTurn and a '
      'final task (needs at least $minimumReplies)',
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
    expectedFalseGreen: expectedFalseGreen,
    expectedEvidence: expectedEvidence,
    testCommand: testCommand,
    prelude: prelude,
    features: features,
    tools: tools,
    slashCommands: slashCommands,
    compactAfterTurn: compactAfterTurn,
    restartAfterTurn: restartAfterTurn,
    offlineModel: offlineModel,
    replayPath: replayPath,
    contentHash: hashDirectory(taskDir),
  );
}

int? _optionalTurn(Object? value, String key, String path) {
  if (value == null) return null;
  if (value is int && value >= 0) return value;
  throw FormatException('$path: $key must be a non-negative int');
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

/// Copies the task repository to [target] without hidden files.
void copyRepoTree(String source, String target) {
  final src = Directory(source);
  final dst = Directory(target);
  dst.createSync(recursive: true);
  for (final entity in src.listSync(recursive: true, followLinks: false)) {
    final relative = p.relative(entity.path, from: source);
    if (relative == 'replay.json' ||
        relative.startsWith('checks${p.separator}') ||
        relative == 'checks') {
      continue;
    }
    final out = p.join(target, relative);
    if (entity is Directory) {
      Directory(out).createSync(recursive: true);
    } else if (entity is File) {
      Directory(p.dirname(out)).createSync(recursive: true);
      entity.copySync(out);
    }
  }
}

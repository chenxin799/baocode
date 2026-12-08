// The incremental LSP error gate behind agent edits: what a file's
// errors were before an edit, and which errors the edit added. Headless
// and panel-free: it holds its own language services for a project root,
// syncs file text to them after edits, and degrades to no errors where
// there is no server, no support, or no time.

import 'dart:async';

import '../../remote/project_host.dart';
import 'language_features.dart';
import 'lsp_manager.dart';
import 'lsp_protocol.dart';

/// How [LspDiagnosticsGate] gets its language services for a project
/// root: [ProjectHost]'s, unless a test (or the workspace) injects a
/// fake. The gate owns what the factory makes and shuts it down (where
/// it can) on [LspDiagnosticsGate.dispose].
typedef LanguagesOf = LanguageFeatures Function(String cwd);

/// Reads [path]'s current text for the servers; null where it cannot be
/// read, in which case the gate only reports what is already known.
typedef DiagnosticTextReader = Future<String?> Function(String path);

/// [path]'s text on [cwd]'s host (local or SSH); null when unreadable.
Future<String?> _readHostFile(String cwd, String path) async {
  try {
    final host = ProjectHost.of(cwd);
    return await host.files(host.pathOf(cwd)).read(
      host.pathOf(path),
      force: true,
    );
  } on Object {
    return null;
  }
}

/// What identifies one diagnostic across snapshots: its range and text.
String diagnosticKey(LspDiagnostic diagnostic) {
  final start = diagnostic.range.start;
  final end = diagnostic.range.end;
  return '${start.line}:${start.character}'
      '-${end.line}:${end.character}|${diagnostic.message}';
}

/// [after]'s errors not already in [before]: the edit's own. Anything
/// but [LspDiagnosticSeverity.error] never counts (warnings, hints and
/// the rest are pre-existing noise).
List<LspDiagnostic> newErrors(
  List<LspDiagnostic> before,
  List<LspDiagnostic> after,
) {
  final known = {
    for (final diagnostic in before)
      if (diagnostic.severity == LspDiagnosticSeverity.error)
        diagnosticKey(diagnostic),
  };
  return [
    for (final diagnostic in after)
      if (diagnostic.severity == LspDiagnosticSeverity.error &&
          !known.contains(diagnosticKey(diagnostic)))
        diagnostic,
  ];
}

/// [errors] as `path:line:column: message` lines, newest last, cut to
/// [maxLines] so a broken file cannot flood the model's context.
String formatNewErrors(
  String path,
  List<LspDiagnostic> errors, {
  int maxLines = 20,
}) {
  final lines = errors.take(maxLines).map((diagnostic) {
    final line = diagnostic.range.start.line + 1;
    final column = diagnostic.range.start.character + 1;
    final message = diagnostic.message.trim().replaceAll('\n', ' ');
    return '$path:$line:$column: $message';
  }).toList();
  if (errors.length > lines.length) {
    lines.add('…and ${errors.length - lines.length} more.');
  }
  return lines.join('\n');
}

/// A file's errors before an edit, and which errors the edit added:
/// one per project root ([cwd]), holding its own language services.
///
/// Before an edit [beforeEdit] snapshots the file's current errors;
/// after it [checkFile] syncs the file's text on disk to the servers,
/// waits briefly for them to answer ([diagnosticTimeout], then a short
/// [settleDelay]), and answers the errors new since the snapshot. With
/// no snapshot it reports the current errors; with no server, no
/// support, or no answer in time it answers no errors, never hanging
/// the caller.
class LspDiagnosticsGate {
  LspDiagnosticsGate({
    required this.cwd,
    LanguagesOf? languagesOf,
    DiagnosticTextReader? readText,
    this.diagnosticTimeout = const Duration(milliseconds: 1200),
    this.coldStartTimeout = const Duration(milliseconds: 3000),
    this.settleDelay = const Duration(milliseconds: 150),
  }) : _languagesOf = languagesOf ?? _defaultLanguages,
       _readText = readText ?? ((path) => _readHostFile(cwd, path));

  /// The project root whose files are checked.
  final String cwd;

  /// How long fresh diagnostics are waited for after a sync; longer
  /// than a round trip, shorter than a turn.
  final Duration diagnosticTimeout;

  /// How long the first sync with a language service waits instead:
  /// cold servers (a fresh TypeScript server indexing) answer slower
  /// than warm ones, so the first round gets the wider window while
  /// later syncs stay on [diagnosticTimeout].
  final Duration coldStartTimeout;

  /// How long a burst of publishes settles before the answer is read.
  final Duration settleDelay;

  final LanguagesOf _languagesOf;
  final DiagnosticTextReader _readText;

  LanguageFeatures? _features;

  /// Whether [_features] is the gate's own ([dispose] shuts it down).
  bool _ownsFeatures = false;

  /// Error signatures at each file's last [beforeEdit].
  final _baselines = <String, Set<String>>{};

  /// Versions told with each sync, increasing per file.
  final _versions = <String, int>{};

  /// Files that have completed at least one full [checkFile] sync.
  final _checked = <String>{};
  bool _disposed = false;

  static LanguageFeatures _defaultLanguages(String cwd) {
    final host = ProjectHost.of(cwd);
    return host.languages(host.pathOf(cwd));
  }

  /// Resolves [path] to the host's own path spelling when [cwd] is
  /// remote; local paths stay unchanged.
  String _hostPath(String path) => ProjectHost.of(cwd).pathOf(path);

  LanguageFeatures _services() {
    final existing = _features;
    if (existing != null) return existing;
    final services = _features = _languagesOf(cwd);
    _ownsFeatures = true;
    return services;
  }

  /// Whether [path] has a snapshot to compare against (a stop is
  /// only held for baselined files: only those can be shown to be the
  /// turn's own).
  bool hasBaseline(String path) => _baselines.containsKey(_hostPath(path));

  /// Remembers [path]'s current errors, before the edit about to land,
  /// and warms a not-yet-synced document's server without waiting: the
  /// first open starts a cold server indexing while the edit lands.
  void beforeEdit(String path) {
    if (_disposed) return;
    final key = _hostPath(path);
    final services = _services();
    _baselines[key] = {
      for (final diagnostic in services.diagnosticsFor(key))
        if (diagnostic.severity == LspDiagnosticSeverity.error)
          diagnosticKey(diagnostic),
    };
    if (!_versions.containsKey(key) && services is LanguageDocumentSync) {
      unawaited(_prewarm(path, key, services as LanguageDocumentSync));
    }
  }

  /// Reads [path] and opens it on [sync] ahead of the first [checkFile]:
  /// best effort only, never throwing, never blocking [beforeEdit].
  Future<void> _prewarm(
    String path,
    String key,
    LanguageDocumentSync sync,
  ) async {
    try {
      final text = await _readText(path);
      if (_disposed || text == null) return;
      if (_versions.containsKey(key)) return;
      final version = (_versions[key] ?? 0) + 1;
      _versions[key] = version;
      try {
        sync.openDocument(key, text, version: version);
      } on Object {
        // No server serves it: the later check reports what is known.
      }
    } on Object {
      // The edit goes on all the same (fail-open).
    }
  }

  /// Syncs [path]'s text on disk to the servers and answers its errors:
  /// when [sinceBaseline] is true, only those added since [beforeEdit]
  /// (or all current errors with no snapshot).
  Future<List<LspDiagnostic>> checkFile(
    String path, {
    bool sinceBaseline = true,
  }) async {
    if (_disposed) return const [];
    final key = _hostPath(path);
    final services = _services();
    final text = await _readText(path);
    if (text == null) {
      // Gone (or unreadable): drop the server's document and the local
      // memory of it, so the turn is not blocked by a deleted file's
      // stale errors.
      if (services is LanguageDocumentSync) {
        try {
          (services as LanguageDocumentSync).closeDocument(key);
        } on Object {
          // Fail-open: forgetting locally is what matters.
        }
      }
      _baselines.remove(key);
      _versions.remove(key);
      _checked.remove(key);
      return const [];
    }
    if (services is! LanguageDocumentSync) {
      return _current(key, services, sinceBaseline: sinceBaseline);
    }
    final sync = services as LanguageDocumentSync;
    final cold = !_checked.contains(key);
    final timeout = cold ? coldStartTimeout : diagnosticTimeout;
    final version = (_versions[key] ?? 0) + 1;
    _versions[key] = version;
    final changed = Completer<void>();
    void onChange() {
      if (!changed.isCompleted) changed.complete();
    }

    services.addListener(onChange);
    try {
      try {
        sync.openDocument(key, text, version: version);
      } on Object {
        // Nothing serves it: report what is known.
        return _current(key, services, sinceBaseline: sinceBaseline);
      }
      await changed.future.timeout(timeout, onTimeout: () {});
      if (changed.isCompleted && settleDelay > Duration.zero) {
        await Future<void>.delayed(settleDelay);
      }
    } finally {
      services.removeListener(onChange);
    }
    _checked.add(key);
    return _current(key, services, sinceBaseline: sinceBaseline);
  }

  List<LspDiagnostic> _current(
    String key,
    LanguageFeatures services, {
    required bool sinceBaseline,
  }) {
    final diagnostics = services.diagnosticsFor(key);
    final baseline = sinceBaseline ? _baselines[key] : null;
    if (baseline == null) {
      return [
        for (final diagnostic in diagnostics)
          if (diagnostic.severity == LspDiagnosticSeverity.error) diagnostic,
      ];
    }
    return [
      for (final diagnostic in diagnostics)
        if (diagnostic.severity == LspDiagnosticSeverity.error &&
            !baseline.contains(diagnosticKey(diagnostic)))
          diagnostic,
    ];
  }

  /// [checkFile] each of [paths], in order.
  Future<Map<String, List<LspDiagnostic>>> checkFiles(
    Iterable<String> paths, {
    bool sinceBaseline = true,
  }) async {
    final found = <String, List<LspDiagnostic>>{};
    for (final path in paths) {
      final errors = await checkFile(path, sinceBaseline: sinceBaseline);
      if (errors.isNotEmpty) found[path] = errors;
    }
    return found;
  }

  /// The files known to have errors now, for the read-only tool.
  Map<String, List<LspDiagnostic>> get currentErrors {
    if (_disposed) return const {};
    final known = _services().allDiagnostics;
    return {
      for (final entry in known.entries)
        if (entry.value.any(
          (diagnostic) =>
              diagnostic.severity == LspDiagnosticSeverity.error,
        ))
          entry.key: [
            for (final diagnostic in entry.value)
              if (diagnostic.severity == LspDiagnosticSeverity.error)
                diagnostic,
          ],
    };
  }

  /// Closes what was opened and shuts down the owned services, if any.
  Future<void> dispose() async {
    _disposed = true;
    final services = _features;
    _features = null;
    _baselines.clear();
    _versions.clear();
    _checked.clear();
    if (_ownsFeatures && services is LspManager) {
      await services.shutdown();
      services.dispose();
    }
  }
}

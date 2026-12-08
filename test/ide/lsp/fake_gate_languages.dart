// Scripted language services for diagnostics gate tests: [onSync]
// answers each sync (open/change) by publishing diagnostics, or nothing
// to model a server that never answers.

import 'package:baocode/ide/lsp/language_features.dart';
import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:flutter/foundation.dart';

class FakeGateLanguages extends ChangeNotifier
    implements LanguageFeatures, LanguageDocumentSync {
  FakeGateLanguages({this.onSync});

  List<LspDiagnostic>? Function(String path)? onSync;
  final diagnostics = <String, List<LspDiagnostic>>{};
  final versions = <String, int>{};
  final closedPaths = <String>[];

  void publish(String path, List<LspDiagnostic> list) {
    diagnostics[path] = list;
    notifyListeners();
  }

  @override
  List<LspDiagnostic> diagnosticsFor(String path) =>
      diagnostics[path] ?? const [];

  @override
  Map<String, List<LspDiagnostic>> get allDiagnostics => diagnostics;

  @override
  void openDocument(String path, String text, {int version = 0}) {
    versions[path] = version;
    final answer = onSync?.call(path);
    if (answer != null) {
      publish(path, answer);
    }
  }

  @override
  void changeDocument(
    String path,
    String text, {
    required int version,
    List<LspTextDocumentContentChange>? changes,
  }) => openDocument(path, text, version: version);

  @override
  void saveDocument(String path, String text) {}

  @override
  void closeDocument(String path) {
    closedPaths.add(path);
    diagnostics.remove(path);
    versions.remove(path);
  }

  @override
  Future<void> shutdown() async {}

  @override
  bool supports(String path, LanguageRequest request) => false;

  @override
  Set<String> completionTriggerCharacters(String path) => const {};

  @override
  Set<String> signatureHelpTriggerCharacters(String path) => const {};

  @override
  Set<String> signatureHelpRetriggerCharacters(String path) => const {};

  @override
  Future<LspHover?> hover(String path, LspPosition position) async => null;

  @override
  Future<List<LspLocation>> definition(
    String path,
    LspPosition position,
  ) async => const [];

  @override
  Future<List<LspLocation>> typeDefinition(
    String path,
    LspPosition position,
  ) async => const [];

  @override
  Future<List<LspLocation>> implementation(
    String path,
    LspPosition position,
  ) async => const [];

  @override
  Future<List<LspLocation>> references(
    String path,
    LspPosition position, {
    bool includeDeclaration = true,
  }) async => const [];

  @override
  Future<LspCompletionList> completion(
    String path,
    LspPosition position, {
    String? triggerCharacter,
    bool retrigger = false,
  }) async => LspCompletionList.empty;

  @override
  Future<LspCompletionItem> resolveCompletion(
    String path,
    LspCompletionItem item,
  ) async => item;

  @override
  Future<LspSignatureHelp?> signatureHelp(
    String path,
    LspPosition position, {
    String? triggerCharacter,
    bool retrigger = false,
  }) async => null;

  @override
  Future<({LspRange range, String placeholder})?> prepareRename(
    String path,
    LspPosition position,
  ) async => null;

  @override
  Future<LspWorkspaceEdit?> rename(
    String path,
    LspPosition position,
    String newName,
  ) async => null;

  @override
  Future<List<LspTextEdit>> format(
    String path, {
    LspRange? range,
    required int tabSize,
    required bool insertSpaces,
  }) async => const [];

  @override
  Future<List<LspDocumentSymbol>> documentSymbols(String path) async =>
      const [];

  @override
  Future<List<LspCodeAction>> codeActions(
    String path,
    LspRange range, {
    List<LspDiagnostic> diagnostics = const [],
    List<String>? only,
  }) async => const [];

  @override
  Future<LspCodeAction> resolveCodeAction(
    String path,
    LspCodeAction action,
  ) async => action;

  @override
  Future<void> executeCommand(
    String path,
    LspCommand command, {
    String? serverId,
  }) async {}

  @override
  Future<List<LspSemanticToken>?> semanticTokens(String path) async => null;

  @override
  Stream<LspApplyEditRequest> get workspaceEdits => const Stream.empty();

  @override
  Stream<LspServerMessage> get serverMessages => const Stream.empty();

  @override
  Listenable get progressChanges => this;

  @override
  List<LanguageServerStatus> statusFor(String path) => const [];

  @override
  List<String> logFor(String serverId, {String? path}) => const [];

  @override
  void retry(String serverId, {String? path}) {}

  @override
  Future<void> install(String serverId, {String? path}) async {}
}

import 'dart:io';

import 'package:path/path.dart' as p;

import '../engine/session.dart';
import '../tools/tool.dart';
import '../util/windows_paths.dart';
import 'decision.dart';
import 'rules.dart';
import 'sensitive_paths.dart';
import 'shell_command.dart';

/// Why a shell argument path blocks auto-allowing a command.
enum _PathBlockKind { dynamicPath, sensitive, protectedPath, outside }

/// Decides whether a tool call may run, as Claude Code does: deny rules
/// first, then ask rules, then the tool's own view (paths, commands), then
/// the mode, then allow rules; what is left is asked.
class PermissionEngine {
  PermissionEngine(this.session);

  final AgentSession session;

  List<PermissionRule>? _rules;
  Object? _rulesOf;

  /// Every rule, from every source.
  List<PermissionRule> get rules {
    final sourced = session.settings.rules;
    // Read again only when the settings changed.
    final key = Object.hashAll(
      sourced.map((r) => '${r.source}${r.behavior}${r.rule}'),
    );
    if (_rules != null && _rulesOf == key) return _rules!;
    _rulesOf = key;
    return _rules = [for (final rule in sourced) PermissionRule.parse(rule)];
  }

  PermissionRule? _wholeTool(String toolName, String behavior) => rules
      .where((r) => r.behavior == behavior && r.wholeTool && r.isFor(toolName))
      .firstOrNull;

  Iterable<PermissionRule> _content(String ruleTool, String behavior) =>
      rules.where(
        (r) => r.behavior == behavior && !r.wholeTool && r.tool == ruleTool,
      );

  /// The decision for [input] to [tool], before the mode's say on what
  /// would be asked (see [AgentLoop]).
  Future<PermissionDecision> check(
    Tool tool,
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    final mode = context.run.permissionMode;
    if (_wholeTool(tool.name, 'deny') case final rule?) {
      return PermissionDeny(
        'Permission to use ${tool.name} has been denied by the rule '
        '${rule.text}.',
        reasonType: 'rule',
      );
    }
    final askRule = _wholeTool(tool.name, 'ask');
    final own = await tool.checkPermissions(input, context);
    if (own is PermissionDeny) return own;
    if (askRule != null) {
      return PermissionAsk(
        matchedAskRule: askRule.text,
        reasonType: 'rule',
        suggestions: own is PermissionAsk ? own.suggestions : const [],
      );
    }
    if (own is PermissionAsk &&
        (own.matchedAskRule != null ||
            own.requiresUserInteraction ||
            own.reasonType == 'safetyCheck')) {
      return own;
    }
    if (mode == 'bypassPermissions') {
      return PermissionAllow(updatedInput: _updated(own), reason: 'mode');
    }
    if (own is PermissionAllow) return own;
    if (_wholeTool(tool.name, 'allow') != null) {
      return const PermissionAllow(reason: 'rule');
    }
    if (own is PermissionAsk) return own;
    final suggestions = switch (own) {
      PermissionPassthrough(:final suggestions) when suggestions.isNotEmpty =>
        suggestions,
      _ => [
        addRulesSuggestion([tool.name]),
      ],
    };
    return PermissionAsk(suggestions: suggestions);
  }

  static Map<String, Object?>? _updated(PermissionDecision decision) =>
      decision is PermissionAllow ? decision.updatedInput : null;

  // --- Paths ---------------------------------------------------------------------

  /// [path] made absolute, from [cwd]. On Windows, `/c/x` (as the shell
  /// writes it) is `C:/x`.
  String absolute(String path, String cwd) {
    var expanded = session.paths.expandHome(path);
    if (p.style == p.Style.windows) expanded = windowsDrivePath(expanded);
    return p.normalize(
      p.isAbsolute(expanded) ? expanded : p.join(cwd, expanded),
    );
  }

  /// Whether [path] (absolute) is in one of the folders the agent works in.
  bool inWorkingDirectories(String path) => session.workingDirectories.any(
    (dir) => p.equals(dir, path) || p.isWithin(dir, path),
  );

  PermissionRule? _pathRule(
    Set<String> tools,
    String behavior,
    String path,
    String cwd,
  ) {
    for (final rule in rules) {
      if (rule.behavior != behavior || rule.content == null) continue;
      if (!tools.contains(rule.tool)) continue;
      if (pathRuleMatches(
        rule.content!,
        path: path,
        cwd: session.cwd,
        home: session.paths.home,
        root: rule.root,
      )) {
        return rule;
      }
    }
    return null;
  }

  PermissionRule? _pathRuleAnyIdentity(
    Set<String> tools,
    String behavior,
    List<String> identities,
    String cwd,
  ) {
    for (final identity in identities) {
      final rule = _pathRule(tools, behavior, identity, cwd);
      if (rule != null) return rule;
    }
    return null;
  }

  PermissionRule? _pathRuleFor(
    Set<String> tools,
    String behavior,
    String lexical,
    String cwd,
  ) => _pathRuleAnyIdentity(tools, behavior, _identities(lexical), cwd);

  // --- Path identity ---------------------------------------------------------
  //
  // A path as written is only one of its identities: every symlink hop
  // names the same file another way, and the final realpath names where
  // it lives. Protection is judged on every identity — a workspace
  // `link/id_rsa` whose link points at `~/.ssh` is a read of the real
  // `~/.ssh/id_rsa`, whatever the lexical name says. A dangling link
  // still resolves (lexically, through its target) instead of failing.

  /// [lexical] and every name it resolves to, in hop order, the realpath
  /// (when the file exists) last.
  List<String> _identities(String lexical) {
    final out = <String>[];
    final seen = <String>{};
    void add(String value) {
      final normalized = p.normalize(value);
      if (seen.add(normalized)) out.add(normalized);
    }

    add(lexical);
    var current = p.normalize(lexical);
    final visited = <String>{current};
    for (var hop = 0; hop < 40; hop++) {
      final next = _resolveFirstSymlink(current);
      if (next == null) break;
      add(next);
      current = p.normalize(next);
      if (!visited.add(current)) break; // A symlink loop: stop at the repeat.
    }
    try {
      add(File(current).resolveSymbolicLinksSync());
    } on FileSystemException {
      // Dangling or missing: the hop-resolved name above stands.
    }
    try {
      add(Directory(current).resolveSymbolicLinksSync());
    } on FileSystemException {
      // As above.
    }
    return out;
  }

  String _resolvedIdentity(String lexical) => _identities(lexical).last;

  /// [path] with its first symlinked prefix replaced by the link target,
  /// or null when no prefix of it is a symlink.
  String? _resolveFirstSymlink(String path) {
    final parts = p.split(path);
    for (var i = 1; i <= parts.length; i++) {
      final prefix = p.joinAll(parts.sublist(0, i));
      FileSystemEntityType type;
      try {
        type = FileSystemEntity.typeSync(prefix, followLinks: false);
      } on FileSystemException {
        continue;
      }
      if (type != FileSystemEntityType.link) continue;
      String target;
      try {
        target = Link(prefix).targetSync();
      } on FileSystemException {
        return null;
      }
      final base = p.isAbsolute(target)
          ? target
          : p.join(p.dirname(prefix), target);
      final rest = parts.sublist(i);
      return p.normalize(rest.isEmpty ? base : p.joinAll([base, ...rest]));
    }
    return null;
  }

  bool _lexicallyInside(String lexical) =>
      inWorkingDirectories(lexical) || session.internalReadable(lexical);

  bool _withinAny(String path, Iterable<String> dirs) =>
      dirs.any((dir) => p.equals(dir, path) || p.isWithin(dir, path));

  /// Whether [lexical] is inside the working folders once its symlinks
  /// are followed: a link inside a folder that points out of every
  /// working folder is outside, and a working folder reached through
  /// its real path is inside.
  bool _effectivelyInside(String lexical) {
    final resolved = _resolvedIdentity(lexical);
    final lexicalIn = _lexicallyInside(lexical);
    final resolvedIn =
        _withinAny(resolved, [
          for (final dir in session.workingDirectories) _resolvedIdentity(dir),
        ]) ||
        inWorkingDirectories(resolved) ||
        session.internalReadable(resolved);
    if (lexicalIn && !resolvedIn) return false;
    return lexicalIn || resolvedIn;
  }

  /// The path to name when [lexical] is refused as outside: the place
  /// it actually resolves to, when that is what escapes the folders.
  String _effectivePath(String lexical) =>
      _lexicallyInside(lexical) && !_effectivelyInside(lexical)
      ? _resolvedIdentity(lexical)
      : lexical;

  /// The single write-target protection check: may this path, under any
  /// of its identities, be changed without asking? Edit and Bash both
  /// judge write targets by this, so their protection surface is one.
  bool _writeTargetIsProtected(String lexical) =>
      _identities(lexical).any(isProtectedPath);

  String? _firstIdentity(String lexical, bool Function(String) test) {
    for (final identity in _identities(lexical)) {
      if (test(identity)) return identity;
    }
    return null;
  }

  /// May the file or folder at [path] be read.
  PermissionDecision checkRead(String path, String cwd) {
    final target = absolute(path, cwd);
    final identities = _identities(target);
    if (_pathRuleAnyIdentity(const {'Read', 'Edit'}, 'deny', identities, cwd)
        case final rule?) {
      return PermissionDeny(
        'Permission to read $target has been denied by the rule ${rule.text}.',
        reasonType: 'rule',
      );
    }
    if (_pathRuleAnyIdentity(const {'Read'}, 'ask', identities, cwd)
        case final rule?) {
      return PermissionAsk(matchedAskRule: rule.text, reasonType: 'rule');
    }
    final allowed =
        _pathRuleAnyIdentity(
          const {'Read', 'Edit'},
          'allow',
          identities,
          cwd,
        ) !=
        null;
    // A sensitive file is never silently auto-allowed just because it sits in
    // a working folder — nor because a link in one names it: any identity
    // that is sensitive asks, leaving a way for the user to allow it.
    final sensitive = _firstIdentity(target, isSensitivePath);
    if (!allowed && sensitive != null && _lexicallyInside(target)) {
      final shown = sensitive == target
          ? target
          : '$target (resolving to $sensitive)';
      return PermissionAsk(
        reasonType: 'safetyCheck',
        blockedPath: target,
        message:
            '$shown may hold secrets (a credential or key file): '
            'reading it needs the user\'s yes.',
        suggestions: [
          addRulesSuggestion([folderRule('Read', _folderOf(target))]),
        ],
      );
    }
    if (_effectivelyInside(target)) {
      return PermissionAllow(reason: allowed ? 'rule' : 'workingDir');
    }
    if (allowed) {
      return const PermissionAllow(reason: 'rule');
    }
    final outside = _effectivePath(target);
    final folder = _folderOf(outside);
    return PermissionAsk(
      reasonType: 'workingDir',
      blockedPath: outside,
      message: '$outside is outside the folders this session works in.',
      suggestions: [
        addDirectoriesSuggestion([folder]),
        addRulesSuggestion([
          folderRule('Read', folder),
        ], destination: 'session'),
      ],
    );
  }

  /// May the file at [path] be changed.
  PermissionDecision checkEdit(String path, String cwd, String mode) {
    final target = absolute(path, cwd);
    final identities = _identities(target);
    if (_pathRuleAnyIdentity(const {'Edit'}, 'deny', identities, cwd)
        case final rule?) {
      return PermissionDeny(
        'Permission to edit $target has been denied by the rule ${rule.text}.',
        reasonType: 'rule',
      );
    }
    if (_pathRuleAnyIdentity(const {'Edit'}, 'ask', identities, cwd)
        case final rule?) {
      return PermissionAsk(matchedAskRule: rule.text, reasonType: 'rule');
    }
    if (session.internalWritable(target) ||
        session.internalWritable(identities.last)) {
      return const PermissionAllow(reason: 'internal');
    }
    final inside = _effectivelyInside(target);
    if (_writeTargetIsProtected(target)) {
      return PermissionAsk(
        reasonType: 'safetyCheck',
        message:
            '$target is a sensitive file (it changes how the agent, the '
            'shell or git behave): editing it needs the user\'s yes.',
        suggestions: [if (inside) setModeSuggestion('acceptEdits')],
      );
    }
    if (_pathRuleAnyIdentity(const {'Edit'}, 'allow', identities, cwd) !=
        null) {
      return const PermissionAllow(reason: 'rule');
    }
    if (inside && (mode == 'acceptEdits' || mode == 'bypassPermissions')) {
      return const PermissionAllow(reason: 'mode');
    }
    if (!inside) {
      final outside = _effectivePath(target);
      final folder = _folderOf(outside);
      return PermissionAsk(
        reasonType: 'workingDir',
        blockedPath: outside,
        message: '$outside is outside the folders this session works in.',
        suggestions: [
          addDirectoriesSuggestion([folder]),
          addRulesSuggestion([
            folderRule('Edit', folder),
          ], destination: 'session'),
        ],
      );
    }
    return PermissionAsk(suggestions: [setModeSuggestion('acceptEdits')]);
  }

  String _folderOf(String target) => _folderFor(target);

  /// Whether [path] is one whose change could change how the agent or the
  /// user's tools behave: settings, hooks, git's own files, shell
  /// profiles. Asked about even when edits are accepted.
  bool isProtectedPath(String path) {
    final parts = p.split(p.normalize(path));
    final name = parts.last;
    const protectedNames = {
      '.bashrc',
      '.bash_profile',
      '.zshrc',
      '.zprofile',
      '.zshenv',
      '.profile',
      '.gitconfig',
      '.gitmodules',
      '.mcp.json',
      '.claude.json',
      '.npmrc',
      '.ripgreprc',
    };
    if (protectedNames.contains(name)) return true;
    for (var i = 0; i < parts.length - 1; i++) {
      final part = parts[i];
      if (part == '.git' ||
          part == '.vscode' ||
          part == '.idea' ||
          part == '.husky') {
        return true;
      }
      if (part == '.claude') {
        // What the agent keeps there as a matter of course (worktrees,
        // plans, its own commands and agents) is not.
        final next = i + 1 < parts.length - 1 ? parts[i + 1] : null;
        if (next == 'worktrees' || next == 'plans') return false;
        return name.startsWith('settings') || next == 'hooks' || next == null;
      }
    }
    return false;
  }

  // --- Commands --------------------------------------------------------------------

  /// May [command] run, from [cwd].
  PermissionDecision checkBash(String command, String cwd, String mode) {
    final parsed = ShellCommand.parse(command);
    final parts = parsed.commands.isEmpty ? [command.trim()] : parsed.commands;
    final wordsList = parsed.words;
    final typedWordsList = parsed.typedWords;
    bool matches(PermissionRule rule, String text) =>
        bashRuleMatches(rule.content!, text);
    // A deny or ask rule matching the whole line, or any part of it.
    for (final behavior in const ['deny', 'ask']) {
      for (final rule in _content('Bash', behavior)) {
        if (matches(rule, command) ||
            parts.any((part) => matches(rule, part))) {
          return behavior == 'deny'
              ? PermissionDeny(
                  'Permission to run this command has been denied by the '
                  'rule ${rule.text}.',
                  reasonType: 'rule',
                )
              : PermissionAsk(matchedAskRule: rule.text, reasonType: 'rule');
        }
      }
    }
    final home = session.paths.home;
    if (wordsList.any((words) => isDangerousWords(words, home: home))) {
      return const PermissionAsk(
        reasonType: 'safetyCheck',
        classifierApprovable: false,
        message:
            'This command can destroy data that cannot be recovered, or '
            'runs with elevated rights.',
      );
    }
    // Fail closed before any allow rule can wave the line through: a
    // path the shell expands, a sensitive file under any identity, or
    // a protected write target cannot be verified from its text.
    final safety = _bashSafetyAsk(parsed, typedWordsList, cwd);
    if (safety != null) return safety;
    if (_content('Bash', 'allow').any((rule) => matches(rule, command)) &&
        !parsed.hasSubstitution) {
      return const PermissionAllow(reason: 'rule');
    }
    if (parsed.unbalanced) {
      return PermissionAsk(
        message: 'The command could not be parsed.',
        suggestions: const [],
      );
    }
    // A static input redirect outside the folders is asked about like
    // any other outside read (an allow rule above may still permit it).
    final inputOutside = _inputOutsidePath(parsed, cwd);
    if (inputOutside != null) {
      return PermissionAsk(
        reasonType: 'workingDir',
        blockedPath: inputOutside,
        message: '$inputOutside is outside the folders this session works in.',
        suggestions: [
          addDirectoriesSuggestion([_folderFor(inputOutside)]),
        ],
      );
    }
    final unapproved = <String>[];
    String? outside;
    for (final (i, part) in parts.indexed) {
      final words = i < wordsList.length ? wordsList[i] : const <String>[];
      final typed = i < typedWordsList.length
          ? typedWordsList[i]
          : const <ShellWord>[];
      if (_content('Bash', 'allow').any((rule) => matches(rule, part)) &&
          !parsed.hasSubstitution) {
        continue;
      }
      if (!parsed.hasSubstitution &&
          parsed.redirectsOnlyToNull &&
          isReadOnlyWords(words)) {
        final block = _pathBlock(typed, cwd, protectWrites: false);
        if (block == null) continue;
        if (block.kind == _PathBlockKind.outside) {
          outside = block.path;
          continue;
        }
        return _safetyAsk(block);
      } else if ((mode == 'acceptEdits' || mode == 'bypassPermissions') &&
          !parsed.hasSubstitution &&
          words.isNotEmpty &&
          fileSystemPrograms.contains(words.first) &&
          _pathBlock(typed, cwd, protectWrites: true) == null &&
          parsed.redirectWords.every(
            (target) => _outputRedirectOk(target, cwd),
          )) {
        continue;
      }
      unapproved.add(part);
    }
    if (unapproved.isEmpty && outside == null) {
      return const PermissionAllow(reason: 'readOnly');
    }
    if (unapproved.isEmpty && outside != null) {
      return PermissionAsk(
        reasonType: 'workingDir',
        blockedPath: outside,
        message: '$outside is outside the folders this session works in.',
        suggestions: [
          addDirectoriesSuggestion([_folderFor(outside)]),
        ],
      );
    }
    final prefixes = <String>{
      for (final part in unapproved) ShellCommand.prefix(part),
    }.where((prefix) => prefix.isNotEmpty).take(5).toList();
    return PermissionAsk(
      suggestions: [
        if (prefixes.isNotEmpty)
          addRulesSuggestion([
            for (final prefix in prefixes)
              // A line too odd to make a prefix of: the line itself.
              parsed.hasSubstitution || prefix.contains('\n')
                  ? 'Bash($command)'
                  : 'Bash($prefix:*)',
          ]),
      ],
    );
  }

  String _folderFor(String path) =>
      Directory(path).existsSync() ? path : p.dirname(path);

  /// The safety ask for the first unverifiable path in a read-only or
  /// file-system command of [parsed]: an expanded path, a sensitive
  /// identity, or a protected write target (the same protection
  /// [checkEdit] applies). Outside paths are not here; the caller asks
  /// about those through the working-folder path, where an allow rule
  /// may still permit them.
  PermissionAsk? _bashSafetyAsk(
    ShellCommand parsed,
    List<List<ShellWord>> typedWordsList,
    String cwd,
  ) {
    final wordsList = parsed.words;
    for (final (i, words) in typedWordsList.indexed) {
      if (words.isEmpty) continue;
      final texts = i < wordsList.length ? wordsList[i] : const <String>[];
      final isFs = texts.isNotEmpty && fileSystemPrograms.contains(texts.first);
      if (!isFs && !isReadOnlyWords(texts)) continue;
      final block = _pathBlock(
        words,
        cwd,
        protectWrites: isFs,
        includeOutside: false,
      );
      if (block != null) return _safetyAsk(block);
    }
    for (final word in parsed.inputRedirectWords) {
      final block = _candidateBlock(
        word,
        cwd,
        isWriteTarget: false,
        includeOutside: false,
      );
      if (block != null) return _safetyAsk(block);
    }
    for (final word in parsed.redirectWords) {
      final text = word.text;
      if (text.isEmpty || text == '/dev/null' || text == 'NUL') continue;
      if (word.hasExpansion) {
        return _safetyAsk((path: text, kind: _PathBlockKind.dynamicPath));
      }
      final lexical = absolute(text, cwd);
      if (_writeTargetIsProtected(lexical)) {
        final protectedId = _firstIdentity(lexical, isProtectedPath);
        return _safetyAsk((
          path: protectedId ?? lexical,
          kind: _PathBlockKind.protectedPath,
        ));
      }
    }
    return null;
  }

  PermissionAsk _safetyAsk(({String path, _PathBlockKind kind}) block) {
    return switch (block.kind) {
      _PathBlockKind.dynamicPath => PermissionAsk(
        reasonType: 'safetyCheck',
        classifierApprovable: false,
        message:
            'The path ${block.path} is expanded by the shell, so where '
            'it points cannot be verified here: running it needs the '
            "user's yes.",
      ),
      _PathBlockKind.sensitive => PermissionAsk(
        reasonType: 'safetyCheck',
        blockedPath: block.path,
        message:
            '${block.path} may hold secrets (a credential or key '
            'file): reading it needs the user\'s yes.',
        suggestions: [
          addRulesSuggestion([folderRule('Read', _folderOf(block.path))]),
        ],
      ),
      _PathBlockKind.protectedPath => PermissionAsk(
        reasonType: 'safetyCheck',
        blockedPath: block.path,
        message:
            '${block.path} is a sensitive file (it changes how the '
            'agent, the shell or git behave): changing it needs the '
            "user's yes.",
      ),
      _PathBlockKind.outside => PermissionAsk(
        reasonType: 'workingDir',
        blockedPath: block.path,
        message: '${block.path} is outside the folders this session works in.',
        suggestions: [
          addDirectoriesSuggestion([_folderFor(block.path)]),
        ],
      ),
    };
  }

  /// The first static input-redirect target outside the working
  /// folders, or null. Dynamic and sensitive targets are answered by
  /// [_bashSafetyAsk] before this is reached.
  String? _inputOutsidePath(ShellCommand parsed, String cwd) {
    for (final word in parsed.inputRedirectWords) {
      final block = _candidateBlock(
        word,
        cwd,
        isWriteTarget: false,
        includeOutside: true,
      );
      if (block != null && block.kind == _PathBlockKind.outside) {
        return block.path;
      }
    }
    return null;
  }

  /// Whether output to this redirect target may be auto-allowed with
  /// the file-system commands: a real file inside the working folders,
  /// not expanded by the shell and not a protected write target (the
  /// same [_writeTargetIsProtected] check Edit uses).
  bool _outputRedirectOk(ShellWord word, String cwd) {
    final text = word.text;
    if (text.isEmpty || text == '/dev/null' || text == 'NUL') return true;
    if (word.hasExpansion) return false;
    final lexical = absolute(text, cwd);
    if (_writeTargetIsProtected(lexical)) return false;
    if (_pathRuleFor(const {'Read', 'Edit'}, 'allow', lexical, cwd) != null) {
      return true;
    }
    return _effectivelyInside(lexical);
  }

  /// The first argument path of [words] that blocks auto-allowing the
  /// command: expanded, sensitive, a protected write target, or
  /// outside the working folders — the first that applies, in argument
  /// order. With [includeOutside] false, outside paths do not block
  /// (they are asked about by the working-folder path instead).
  ({String path, _PathBlockKind kind})? _pathBlock(
    List<ShellWord> words,
    String cwd, {
    required bool protectWrites,
    bool includeOutside = true,
  }) {
    if (words.isEmpty) return null;
    final program = words.first.text.split('/').last.split(r'\').last;
    // Collect operands and `--flag=value` values first, so a command's
    // write targets are known (cp's destination is its last operand).
    final records =
        <
          ({
            ShellWord word,
            bool flagValue,
            bool patternFileSeen,
            String previous,
          })
        >[];
    var afterDashDash = false;
    var patternFileSeen = false;
    var previous = '';
    for (var i = 1; i < words.length; i++) {
      final word = words[i];
      final text = word.text;
      if (!afterDashDash && text == '--') {
        afterDashDash = true;
        previous = text;
        continue;
      }
      if (!afterDashDash && text.length > 1 && text.startsWith('-')) {
        if (_isPatternFileFlag(program, text)) patternFileSeen = true;
        final eq = text.indexOf('=');
        if (eq > 0 && eq + 1 < text.length) {
          records.add((
            word: ShellWord(
              text.substring(eq + 1),
              isDynamic: word.isDynamic,
              hasExpansion: word.hasExpansion,
              hasGlob: word.hasGlob,
            ),
            flagValue: true,
            patternFileSeen: patternFileSeen,
            previous: text,
          ));
        }
        previous = text;
        continue;
      }
      records.add((
        word: word,
        flagValue: false,
        patternFileSeen: patternFileSeen,
        previous: previous,
      ));
      previous = text;
    }
    final operandCount = records.where((r) => !r.flagValue).length;
    var operandIndex = 0;
    for (final record in records) {
      var ordinal = -1;
      var writeTarget = false;
      if (!record.flagValue) {
        ordinal = operandIndex;
        writeTarget =
            protectWrites &&
            _isWriteTargetOperand(program, ordinal, operandCount);
        operandIndex++;
      }
      final block = _candidateBlock(
        record.word,
        cwd,
        isWriteTarget: writeTarget,
        includeOutside: includeOutside,
        dynamicExempt: _dynamicExempt(
          program,
          ordinal,
          record.patternFileSeen,
          record.previous,
        ),
      );
      if (block != null) return block;
    }
    return null;
  }

  bool _isWriteTargetOperand(String program, int index, int count) {
    switch (program) {
      case 'cp' || 'ln':
        // Only the destination is changed; the source is read.
        return count > 1 && index == count - 1;
      case 'chmod':
        // The first operand is the mode.
        return index >= 1;
      default:
        // mkdir, touch, mv, rm, rmdir (and any other file program):
        // every operand is made, moved or removed.
        return true;
    }
  }

  /// Whether an expansion in this operand need not fail closed because
  /// the operand is not a path: `echo`/`printf` print their words, the
  /// first operand of grep/sed/awk/jq is a pattern or script, and
  /// `test`'s operands are strings except after a file-test flag.
  bool _dynamicExempt(
    String program,
    int operandOrdinal,
    bool patternFileSeen,
    String previous,
  ) {
    if (program == 'echo' || program == 'printf') return true;
    if (program == 'test' || program == '[') {
      return !_fileTestFlags.contains(previous);
    }
    if (operandOrdinal != 0 || patternFileSeen) return false;
    return _firstOperandNotPath.contains(program);
  }

  static const _firstOperandNotPath = {
    'grep',
    'egrep',
    'fgrep',
    'rg',
    'ag',
    'ack',
    'sed',
    'awk',
    'gawk',
    'mawk',
    'jq',
    'yq',
  };

  static const _fileTestFlags = {
    '-e',
    '-f',
    '-d',
    '-s',
    '-r',
    '-w',
    '-x',
    '-L',
    '-h',
    '-p',
    '-S',
    '-b',
    '-c',
    '-g',
    '-u',
    '-k',
    '-O',
    '-G',
    '-N',
    '-nt',
    '-ot',
    '-ef',
  };

  bool _isPatternFileFlag(String program, String flag) {
    if (!_firstOperandNotPath.contains(program)) return false;
    if (program != 'grep' &&
        program != 'egrep' &&
        program != 'fgrep' &&
        program != 'rg' &&
        program != 'ag' &&
        program != 'ack') {
      return false;
    }
    if (flag.startsWith('--file')) return true;
    return flag.startsWith('-') &&
        !flag.startsWith('--') &&
        flag.length > 1 &&
        flag.contains('f');
  }

  /// Judges one argument word as a path candidate. An expanded word
  /// blocks unless [dynamicExempt]; a bare glob is a pattern, not a
  /// path. Otherwise the word counts as a path when it has a separator
  /// or a `~`, or when any identity is sensitive or protected or
  /// reached through a symlink — and then, in order: a protected
  /// identity blocks a write target (before allow rules, as in
  /// [checkEdit]), an allow rule permits it, a sensitive identity
  /// blocks it, and outside the working folders blocks it when
  /// [includeOutside].
  ({String path, _PathBlockKind kind})? _candidateBlock(
    ShellWord word,
    String cwd, {
    required bool isWriteTarget,
    bool includeOutside = true,
    bool dynamicExempt = false,
  }) {
    final text = word.text;
    if (text.isEmpty || text == '-' || text.contains('://')) return null;
    if (word.hasExpansion && !dynamicExempt) {
      return (path: text, kind: _PathBlockKind.dynamicPath);
    }
    if (word.hasGlob && !word.hasExpansion && !text.contains('/')) {
      return null;
    }
    if (text == '/dev/null' || text == 'NUL') return null;
    final lexical = absolute(text, cwd);
    if (lexical == '/dev/null') return null;
    final identities = _identities(lexical);
    final isCandidate =
        text.contains('/') ||
        text.contains(r'\') ||
        text == '~' ||
        text.startsWith('..') ||
        identities.length > 1 ||
        identities.any(isSensitivePath) ||
        identities.any(isProtectedPath);
    if (!isCandidate) return null;
    if (isWriteTarget) {
      for (final identity in identities) {
        if (isProtectedPath(identity)) {
          return (path: identity, kind: _PathBlockKind.protectedPath);
        }
      }
    }
    if (_pathRuleAnyIdentity(
          const {'Read', 'Edit'},
          'allow',
          identities,
          cwd,
        ) !=
        null) {
      return null;
    }
    for (final identity in identities) {
      if (isSensitivePath(identity)) {
        return (path: identity, kind: _PathBlockKind.sensitive);
      }
    }
    if (!_effectivelyInside(lexical)) {
      if (!includeOutside) return null;
      return (path: _effectivePath(lexical), kind: _PathBlockKind.outside);
    }
    return null;
  }

  // --- Other tools -----------------------------------------------------------------

  /// The decision the content rules for [ruleTool] make about [value]
  /// (a URL's domain, a subagent's type, a skill's name); passthrough when
  /// none matches.
  PermissionDecision checkContent(
    String ruleTool,
    String value, {
    bool Function(String content, String value)? match,
    List<Map<String, Object?>> suggestions = const [],
  }) {
    final test = match ?? plainRuleMatches;
    for (final behavior in const ['deny', 'ask', 'allow']) {
      for (final rule in _content(ruleTool, behavior)) {
        if (!test(rule.content!, value)) continue;
        return switch (behavior) {
          'deny' => PermissionDeny(
            'Permission to use $ruleTool has been denied by the rule '
            '${rule.text}.',
            reasonType: 'rule',
          ),
          'ask' => PermissionAsk(matchedAskRule: rule.text, reasonType: 'rule'),
          _ => const PermissionAllow(reason: 'rule'),
        };
      }
    }
    return PermissionPassthrough(suggestions: suggestions);
  }
}

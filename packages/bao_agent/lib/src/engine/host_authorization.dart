/// Host authorization bridge for delivery tasks (Stash #20 AC2).
///
/// A model's `authorization` text is an untrusted proposal, never authority.
/// The host recognizes only two authorization sources:
///
/// - a user permission event recorded by the host permission flow (the
///   existing headed `can_use_tool` interaction, no new UI), bound to the
///   task id, worktree, baseline and an expiry time; or
/// - the user's actual words from this conversation (the #19 real-quote
///   boundary), matched against the host's own user prompt records.
///
/// Headless sessions default to no interactive authorization: without a host
/// permission flow answer, a permission event cannot exist and a proposal
/// that claims one is rejected. A direct quote of the user's own message is
/// still verified against the host's prompt record. Subagents and the
/// read-only verifier cannot create authority for the main task.
///
/// The local host facts sidecar is not cryptographically authenticated; see
/// host_evidence.dart for the trust boundary.
library;

import '../util/json.dart';
import 'delivery_ledger.dart' show DeliveryWorktree;
import 'delivery_state.dart';
import 'host_evidence.dart';
import 'session.dart';

class HostAuthorizationProposal {
  const HostAuthorizationProposal({
    this.authorizationText,
    this.permissionEventId,
    this.toolName,
    this.toolUseId,
    this.inputDigest,
    this.mechanicalExemptionOnly = false,
  });

  factory HostAuthorizationProposal.fromJson(Object? raw) {
    final map = asMap(raw);
    return HostAuthorizationProposal(
      authorizationText:
          asText(map['authorization']) ?? asText(map['authorizationText']),
      permissionEventId:
          asText(map['permissionEventId']) ?? asText(map['permissionEvent']),
      toolName: asText(map['toolName']) ?? asText(map['action']),
      toolUseId: asText(map['toolUseId']),
      inputDigest: asText(map['inputDigest']),
    );
  }

  /// Model-authored quote or rationale. Untrusted until matched to a host
  /// prompt record.
  final String? authorizationText;

  /// Claimed host user permission event id. Verified against the host facts
  /// journal and the current task binding.
  final String? permissionEventId;
  final String? toolName;
  final String? toolUseId;
  final String? inputDigest;

  /// True only for the #19 Edit/Write userAuthorizedMechanical exemption
  /// path: a real user consent quote may authorize that concrete mechanical
  /// edit while headless, still bound to tool/toolUseId/inputDigest, explicit
  /// consent and a short-lived host fact. General authorization proposals
  /// default to false and are denied headless.
  final bool mechanicalExemptionOnly;
}

class HostAuthorizationResult {
  const HostAuthorizationResult({
    required this.allowed,
    this.origin,
    this.evidenceId,
    this.promptUuid,
    this.eventRecord,
    this.violations = const [],
  });

  final bool allowed;
  final String? origin;
  final String? evidenceId;
  final String? promptUuid;
  final HostEvidenceRecord? eventRecord;
  final List<HostEvidenceViolation> violations;

  Map<String, Object?> toJson() => {
    'allowed': allowed,
    if (origin != null) 'origin': origin,
    if (evidenceId != null) 'evidenceId': evidenceId,
    if (promptUuid != null) 'promptUuid': promptUuid,
    if (violations.isNotEmpty)
      'violations': [for (final violation in violations) violation.toJson()],
  };
}

String normalizeHostAuthorizationText(String text) =>
    text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

const int minHostAuthorizationQuoteChars = 12;
const Duration hostAuthorizationGrantTtl = Duration(minutes: 10);

final RegExp _explicitConsentPattern = RegExp(
  r'\b(?:approve|approved|authorize|authorized|permission|allowed|allow|'
  r'yes|proceed|go ahead|you may|do it|ok to|consent|confirm)\b|'
  r'同意|授权|允许|批准|确认|照做|去做|执行吧|可以修改|可以做',
  caseSensitive: false,
);

/// Whether [quote] is an explicit consent phrase (not just any short phrase
/// from a user message). Still only a proposal component; the host matches it
/// to the actual prompt and binds it to the concrete action scope.
bool hostQuoteHasExplicitConsent(String quote) {
  final normalized = normalizeHostAuthorizationText(quote);
  if (normalized.length < minHostAuthorizationQuoteChars) return false;
  return _explicitConsentPattern.hasMatch(normalized);
}

/// Whether [quote] appears verbatim (modulo whitespace/case) in user prompt
/// records kept by the host AND is an explicit consent phrase. Meta
/// reminders, tool results and model text are not prompts and can never
/// authorize anything. Kept for compatibility; [HostAuthorizationGate]
/// additionally binds the action/toolUseId/inputDigest scope and records a
/// host fact.
bool hostUserQuoteAuthorized(AgentSession session, String quote) {
  if (!hostQuoteHasExplicitConsent(quote)) return false;
  return _matchingUserPrompt(session, quote) != null;
}

String? _matchingUserPrompt(AgentSession session, String quote) {
  final normalized = normalizeHostAuthorizationText(quote);
  if (normalized.length < minHostAuthorizationQuoteChars) return null;
  try {
    for (final entry in session.store.prompts) {
      final content = asMap(entry['message'])['content'];
      final parts = <String>[];
      if (content is String) {
        parts.add(content);
      } else {
        for (final raw in asList(content)) {
          final block = asMap(raw);
          if (block['type'] == 'text') parts.add('${block['text'] ?? ''}');
        }
      }
      final text = parts.join(' ');
      if (normalizeHostAuthorizationText(text).contains(normalized)) {
        return asText(entry['uuid']);
      }
    }
  } on Object {
    return null;
  }
  return null;
}

String claimedToolName(HostAuthorizationProposal proposal) =>
    proposal.toolName?.trim() ?? '';

class HostAuthorizationGate {
  HostAuthorizationGate({
    DateTime? now,
    this.allowFixtures = false,
  }) : _now = now?.toUtc();

  final DateTime? _now;
  final bool allowFixtures;

  HostAuthorizationResult authorize({
    required AgentSession session,
    required DeliveryTask task,
    required HostAuthorizationProposal proposal,
    String? cwd,
    DateTime? now,
  }) {
    final at = (now ?? _now ?? DateTime.now()).toUtc();
    final violations = <HostEvidenceViolation>[];
    if (task.isTerminal) {
      return HostAuthorizationResult(
        allowed: false,
        violations: [
          HostEvidenceViolation(
            'authorization_task_terminal',
            'task ${task.taskId} is terminal (${task.phase.wire}); old task '
                'authorization cannot be reused',
          ),
        ],
      );
    }
    if (!task.baseline.usable || task.baseline.manifestDigest == null) {
      violations.add(
        const HostEvidenceViolation(
          'authorization_baseline_unusable',
          'task baseline is unavailable or incomplete; authorization cannot '
              'be bound to it',
        ),
      );
    }
    if (cwd != null && cwd.trim().isNotEmpty) {
      try {
        final current = DeliveryWorktree.resolve(cwd);
        if (!current.sameAs(task.worktree)) {
          violations.add(
            HostEvidenceViolation(
              'authorization_worktree_changed',
              'the worktree/HEAD is now $current but the task was '
                  '${task.worktree}',
            ),
          );
        }
      } on Object {
        violations.add(
          const HostEvidenceViolation(
            'authorization_worktree_changed',
            'the current worktree/HEAD could not be resolved',
          ),
        );
      }
    }
    // Headless default: no interactive authorization; no model-authored
    // phrase can substitute for a headed host permission answer. The #19
    // mechanical Edit/Write exemption may still use a scoped real user quote.
    final mechanicalEdit =
        proposal.mechanicalExemptionOnly &&
        (claimedToolName(proposal) == 'Edit' ||
            claimedToolName(proposal) == 'Write' ||
            claimedToolName(proposal) == 'NotebookEdit');
    if (!session.options.canAsk && !mechanicalEdit) {
      violations.add(
        const HostEvidenceViolation(
          'authorization_headless_default_deny',
          'headless sessions default to no authorization; interactive '
              'permission events and quote grants are denied',
        ),
      );
      return HostAuthorizationResult(allowed: false, violations: violations);
    }
    if (violations.isNotEmpty) {
      return HostAuthorizationResult(allowed: false, violations: violations);
    }

    final claimedTool = proposal.toolName?.trim() ?? '';
    final claimedUse = proposal.toolUseId?.trim() ?? '';
    final claimedDigest = proposal.inputDigest?.trim() ?? '';
    final scopeMissing =
        claimedTool.isEmpty ||
        claimedUse.isEmpty ||
        claimedDigest.isEmpty;
    final eventId = proposal.permissionEventId?.trim() ?? '';
    if (scopeMissing && eventId.isEmpty) {
      return const HostAuthorizationResult(
        allowed: false,
        violations: [
          HostEvidenceViolation(
            'authorization_scope_missing',
            'authorization must name the concrete toolName, toolUseId and '
                'inputDigest it is scoped to',
          ),
        ],
      );
    }
    if (eventId.isNotEmpty) {
      if (scopeMissing) {
        violations.add(
          const HostEvidenceViolation(
            'authorization_scope_missing',
            'authorization must name the concrete toolName, toolUseId and '
                'inputDigest it is scoped to',
          ),
        );
      }
      final journal = HostEvidenceJournal.forSession(session);
      final view = journal.load();
      if (view.untrusted) {
        return HostAuthorizationResult(
          allowed: false,
          violations: [
            HostEvidenceViolation(
              'authorization_event_missing',
              'host facts journal is untrusted: ${view.issues.join('; ')}',
            ),
          ],
        );
      }
      HostEvidenceRecord? record = view.byId[eventId];
      if (record == null) {
        for (final candidate in view.records) {
          if (candidate.kind == HostEvidenceKind.permissionEvent &&
              asText(candidate.facts['eventId']) == eventId) {
            record = candidate;
            break;
          }
        }
      }
      if (record == null) {
        return HostAuthorizationResult(
          allowed: false,
          violations: [
            HostEvidenceViolation(
              'authorization_event_missing',
              'permission event $eventId was not recorded by the host',
            ),
          ],
        );
      }
      if (record.kind != HostEvidenceKind.permissionEvent) {
        return HostAuthorizationResult(
          allowed: false,
          violations: [
            HostEvidenceViolation(
              'authorization_kind_mismatch',
              'reference $eventId is ${record.kind.wire}, not a permission '
                  'event',
            ),
          ],
        );
      }
      final validator = HostEvidenceValidator(
        now: at,
        allowFixtures: allowFixtures,
      );
      violations.addAll(
        validator.validateRecord(
          record,
          task: task,
          cwd: cwd,
          allowFixturesOverride: allowFixtures,
          at: at,
        ),
      );
      final decision = asText(record.facts['decision']);
      if (decision == 'deny') {
        violations.add(
          HostEvidenceViolation(
            'authorization_denied',
            'the user or permission flow denied this tool call '
                '(${asText(record.facts['reasonType']) ?? 'denied'})',
          ),
        );
      } else if (decision != 'allow') {
        violations.add(
          const HostEvidenceViolation(
            'authorization_forged',
            'the permission event has no valid allow decision',
          ),
        );
      }
      final origin = asText(record.facts['origin']);
      if (origin != 'user' && origin != 'user_words') {
        violations.add(
          HostEvidenceViolation(
            'authorization_not_user_permission',
            'permission event origin is ${origin ?? 'unknown'}; only a user '
                'permission answer authorizes a delivery action',
          ),
        );
      }
      if (record.facts['main'] != true) {
        violations.add(
          const HostEvidenceViolation(
            'authorization_subagent_bypass',
            'a subagent or verifier permission event cannot authorize the '
                'main task',
          ),
        );
      }
      final actualTool = asText(record.facts['toolName']) ?? '';
      final actualUse = asText(record.facts['toolUseId']) ?? '';
      final actualDigest = asText(record.facts['inputDigest']) ?? '';
      if (actualTool.isEmpty || actualUse.isEmpty || actualDigest.isEmpty) {
        violations.add(
          const HostEvidenceViolation(
            'authorization_event_scope_missing',
            'the host permission event does not carry a complete concrete '
                'action scope (toolName/toolUseId/inputDigest)',
          ),
        );
      }
      if (claimedTool != actualTool) {
        violations.add(
          HostEvidenceViolation(
            'authorization_scope_mismatch',
            'permission event tool $actualTool does not match $claimedTool',
          ),
        );
      }
      if (claimedUse != actualUse) {
        violations.add(
          HostEvidenceViolation(
            'authorization_scope_mismatch',
            'permission event tool_use_id $actualUse does not match '
                '$claimedUse',
          ),
        );
      }
      if (claimedDigest != actualDigest) {
        violations.add(
          const HostEvidenceViolation(
            'authorization_scope_mismatch',
            'permission event input digest does not match the proposal',
          ),
        );
      }
      if (violations.isNotEmpty) {
        return HostAuthorizationResult(
          allowed: false,
          eventRecord: record,
          violations: violations,
        );
      }
      return HostAuthorizationResult(
        allowed: true,
        origin: origin == 'user_words' ? 'user_words' : 'user_permission',
        evidenceId: record.id,
        eventRecord: record,
      );
    }

    final quote = proposal.authorizationText?.trim() ?? '';
    if (quote.isEmpty) {
      return const HostAuthorizationResult(
        allowed: false,
        violations: [
          HostEvidenceViolation(
            'authorization_missing',
            'no host permission event id and no scoped user-word consent '
                'quote was given',
          ),
        ],
      );
    }
    final normalizedQuote = normalizeHostAuthorizationText(quote);
    if (normalizedQuote.length < minHostAuthorizationQuoteChars ||
        !_explicitConsentPattern.hasMatch(normalizedQuote)) {
      return const HostAuthorizationResult(
        allowed: false,
        violations: [
          HostEvidenceViolation(
            'authorization_quote_not_explicit_consent',
            'a user-word authorization must be an explicit consent phrase '
                'for the scoped action, not an arbitrary short phrase',
          ),
        ],
      );
    }
    final promptUuid = _matchingUserPrompt(session, quote);
    if (promptUuid == null) {
      return const HostAuthorizationResult(
        allowed: false,
        violations: [
          HostEvidenceViolation(
            'authorization_quote_not_from_user',
            'authorization must quote the user\'s actual words from this '
                'conversation; model-authored authorization is not user '
                'authority',
          ),
        ],
      );
    }
    final digest = deliveryDigest(
      '${task.taskId}\u0000$promptUuid\u0000$claimedTool\u0000'
      '$claimedUse\u0000$claimedDigest\u0000$normalizedQuote',
    );
    final grantEventId = 'authw_${digest.substring(0, 20)}';
    HostEvidenceRecord record;
    try {
      record = HostEvidenceJournal.forSession(session).append(
        kind: HostEvidenceKind.permissionEvent,
        task: task,
        sourceId: 'quote:$grantEventId',
        id: 'hev_$grantEventId',
        facts: {
          'eventId': grantEventId,
          'toolName': claimedTool,
          'toolUseId': claimedUse,
          'inputDigest': claimedDigest,
          'decision': 'allow',
          'origin': 'user_words',
          'reasonType': 'user_words',
          'main': true,
          'promptUuid': promptUuid,
          'quote': normalizedQuote,
          'explicitConsent': true,
        },
        ttl: hostAuthorizationGrantTtl,
        now: at,
      );
    } on Object catch (error) {
      session.noteHostEvidenceIssue(
        'authorization fact: $error',
        taskId: task.taskId,
      );
      return HostAuthorizationResult(
        allowed: false,
        violations: [
          HostEvidenceViolation(
            'authorization_fact_write_failed',
            'could not record the scoped authorization host fact: $error',
          ),
        ],
      );
    }
    if (record.isExpiredAt(at)) {
      return HostAuthorizationResult(
        allowed: false,
        evidenceId: record.id,
        promptUuid: promptUuid,
        eventRecord: record,
        violations: const [
          HostEvidenceViolation(
            'authorization_grant_expired',
            'the short-lived user_words authorization grant has expired; a '
                'fresh explicit consent fact is required',
          ),
        ],
      );
    }
    return HostAuthorizationResult(
      allowed: true,
      origin: 'user_words',
      evidenceId: record.id,
      promptUuid: promptUuid,
      eventRecord: record,
    );
  }
}

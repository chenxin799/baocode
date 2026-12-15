import '../engine/delivery_ledger.dart';
import '../engine/session.dart';
import '../permissions/decision.dart';
import '../util/json.dart';
import 'tool.dart';

/// Bounded tools for the model to record auditable decisions and risks in
/// the session's delivery ticket (AC4) while an explicit delivery task is
/// active. They never create a ticket for ordinary tasks and their text is
/// bounded/redacted by the ledger.
abstract class _DeliveryRecordTool extends Tool {
  const _DeliveryRecordTool();

  static const maxInputChars = 2000;

  @override
  bool isEnabled(AgentSession session) => DeliveryLedger.hasActiveTask(session);

  @override
  bool isReadOnly(Map<String, Object?> input) => false;

  @override
  bool isConcurrencySafe(Map<String, Object?> input) => false;

  @override
  Future<PermissionDecision> checkPermissions(
    Map<String, Object?> input,
    ToolContext context,
  ) async => const PermissionAllow(reason: 'delivery ticket record');
}

class RecordDecisionTool extends _DeliveryRecordTool {
  const RecordDecisionTool();

  @override
  String get name => 'record_decision';

  @override
  String get description =>
      'Records a design or delivery decision in the session delivery '
      'ticket (when a task has an explicit acceptance criterion). Use it '
      'for decisions that should be auditable after compaction or restart; '
      'keep the summary concrete and bounded.';

  @override
  Map<String, Object?> get inputSchema => const {
    'type': 'object',
    'properties': {
      'summary': {
        'type': 'string',
        'description': 'The decision, concisely and concretely',
      },
    },
    'required': ['summary'],
    'additionalProperties': false,
  };

  @override
  Future<ToolOutput> call(
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    final summary = asString(input['summary'])?.trim() ?? '';
    if (summary.isEmpty) {
      return ToolOutput.error('summary must not be empty.');
    }
    if (summary.length > _DeliveryRecordTool.maxInputChars) {
      return ToolOutput.error(
        'summary is too long (at most '
        '${_DeliveryRecordTool.maxInputChars} characters).',
      );
    }
    final ledger = await DeliveryLedger.forSession(
      context.session,
      cwd: context.cwd,
    );
    if (ledger == null) {
      return ToolOutput.error(
        'No explicit delivery task is active for this session.',
      );
    }
    await ledger.recordDecision(summary);
    return ToolOutput(
      'Decision recorded in the delivery ticket.',
      result: {'ok': true, 'kind': 'decision'},
    );
  }
}

class RecordRiskTool extends _DeliveryRecordTool {
  const RecordRiskTool();

  @override
  String get name => 'record_risk';

  @override
  String get description =>
      'Records a resolved or unresolved delivery risk in the session '
      'delivery ticket (when a task has an explicit acceptance criterion). '
      'Unresolved risks are shown to the completion verifier and reported '
      'as residual risks; keep the text concrete and bounded.';

  @override
  Map<String, Object?> get inputSchema => const {
    'type': 'object',
    'properties': {
      'text': {
        'type': 'string',
        'description': 'The risk, concretely stated',
      },
      'unresolved': {
        'type': 'boolean',
        'default': true,
        'description': 'Whether the risk is still unresolved',
      },
      'ref': {
        'type': 'string',
        'description':
            'Optional tool_use_id or path the risk refers to',
      },
    },
    'required': ['text'],
    'additionalProperties': false,
  };

  @override
  Future<ToolOutput> call(
    Map<String, Object?> input,
    ToolContext context,
  ) async {
    final text = asString(input['text'])?.trim() ?? '';
    if (text.isEmpty) {
      return ToolOutput.error('text must not be empty.');
    }
    if (text.length > _DeliveryRecordTool.maxInputChars) {
      return ToolOutput.error(
        'text is too long (at most '
        '${_DeliveryRecordTool.maxInputChars} characters).',
      );
    }
    final ledger = await DeliveryLedger.forSession(
      context.session,
      cwd: context.cwd,
    );
    if (ledger == null) {
      return ToolOutput.error(
        'No explicit delivery task is active for this session.',
      );
    }
    final unresolved = asBool(input['unresolved']) ?? true;
    final ref = asString(input['ref'])?.trim();
    await ledger.recordRisk(
      text,
      unresolved: unresolved,
      ref: ref == null || ref.isEmpty ? null : ref,
    );
    return ToolOutput(
      'Risk recorded in the delivery ticket.',
      result: {
        'ok': true,
        'kind': 'risk',
        'unresolved': unresolved,
      },
    );
  }
}

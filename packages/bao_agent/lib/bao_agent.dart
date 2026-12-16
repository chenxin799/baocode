/// BaoCode's own coding agent: Claude Code's protocol, written in Dart.
///
/// A session is an [AgentEngine] (in the caller's isolate) or an
/// [AgentIsolate] (in one of its own), made with [EngineOptions]; it takes
/// and sends the messages of `claude -p --input-format stream-json
/// --output-format stream-json`.
library;

export 'src/api/anthropic_client.dart' show AnthropicClient, ApiConfig;
export 'src/api/model_catalog.dart' show ModelCatalog, ModelInfo;
export 'src/api/model_client.dart'
    show ApiError, ModelClient, ModelRequest, RetryInfo, requestHints;
export 'src/cli/agent_cli.dart' show AgentCommandLine, runAgentCommandLine;
export 'src/config/foreign_brief.dart' show ForeignBrief, foreignAgentBrief;
export 'src/config/paths.dart' show AgentPaths;
export 'src/engine/done_checks.dart'
    show
        checkProblem,
        DoneCheckResult,
        DoneCriterion,
        maxDoneCheckBytes,
        matchDeliverable,
        parseDoneWhen,
        precheckSection,
        runDoneChecks;
export 'src/engine/engine.dart'
    show AgentEngine, BuiltInCommand, builtInCommands, engineVersion;
export 'src/engine/isolate.dart' show AgentIsolate;
export 'src/engine/session.dart' show EngineOptions, MissingCredentials;
export 'src/engine/delivery_ledger.dart' show DeliveryWorktree;
export 'src/engine/delivery_state.dart'
    show
        DeliveryActor,
        DeliveryBaseline,
        DeliveryBaselineStatus,
        DeliveryBudget,
        DeliveryEvidenceRef,
        DeliveryPhase,
        DeliveryStateMachine,
        DeliveryTask,
        deliveryActorsForTransition,
        deliveryTaskSchemaVersion,
        deliveryTransitionActors,
        isDeliveryActorAllowed,
        isDeliveryTransitionLegal;
export 'src/engine/delivery_task_store.dart'
    show
        DeliveryBridgeReport,
        DeliveryMigrationResult,
        DeliveryTaskError,
        DeliveryTaskErrorCode,
        DeliveryTaskStore,
        DeliveryTaskStoreView,
        DeliveryTaskWriteResult,
        maxDeliveryStateEvents,
        maxDeliveryStateFileBytes;
export 'src/engine/host_evidence.dart'
    show
        HostEvidenceAdjudication,
        HostEvidenceAdjudicator,
        HostEvidenceError,
        HostEvidenceJournal,
        HostEvidenceJournalView,
        HostEvidenceKind,
        HostEvidenceProposal,
        HostEvidenceRecord,
        HostEvidenceValidator,
        HostEvidenceViolation,
        HostFactRecorder,
        defaultHostEvidenceTtl,
        hostEvidenceSchemaVersion,
        maxHostFactSegments,
        maxHostFactsPerSegment,
        maxHostKeyFacts;
export 'src/engine/host_execution_observation.dart'
    show
        HostExecutionObservation,
        HostExecutionObservationAudit,
        hostAuditExecutionObservations,
        hostDeclarativeEvidenceRefs,
        hostExecutionObservationDigest,
        hostExecutionObservationFromRef,
        hostExecutionObservationKind,
        hostExecutionObservationLegacyKinds,
        hostExecutionObservationOverflowKind,
        hostExecutionObservationRefs,
        hostExecutionObservationTtl,
        hostObservationHasLegacyShortTtl,
        hostIsExecutionObservationKind,
        immutableWorktreeVersion,
        hostIsExecutionObservationRef;
export 'src/engine/host_authorization.dart'
    show
        HostAuthorizationGate,
        HostAuthorizationProposal,
        HostAuthorizationResult;
export 'src/engine/host_acceptance.dart'
    show
        HostAcceptanceGate,
        HostAcceptanceOutcome,
        HostAcceptanceTaskVerifier;
export 'src/engine/execution_change_tracker.dart'
    show
        ExecutionChangeReport,
        ExecutionChangeTracker,
        ExecutionOperation,
        ExecutionOperationHandle,
        ExecutionOperationStatus,
        defaultExecutionWatchMaxDirs,
        trackedExecutionTools;
export 'src/engine/execution_observation.dart'
    show
        ExecutionGateParameters,
        ExecutionObservation,
        auditExecutionObservationsForTask,
        declarativeEvidenceRefs,
        executionObservationFromRef,
        executionObservationKind,
        executionObservationOverflowKind,
        executionObservationRefs,
        executionObservationsFromTask,
        executionObservationTtl,
        immutableWorktreeVersion,
        isExecutionObservationKind,
        isExecutionObservationRef;
export 'src/engine/resource_budget.dart'
    show
        ResourceBudget,
        ResourceBudgetExceeded,
        ResourceBudgetSnapshot,
        ResourceLease,
        classifyResourceFailure;
export 'src/engine/task_orchestrator.dart'
    show
        OrchestratedTask,
        OrchestrationDeliveryRejected,
        OrchestrationError,
        OrchestrationErrorCode,
        OrchestrationFailureCode,
        OrchestrationMeta,
        OrchestrationRecoveryReport,
        OrchestrationResult,
        OrchestrationTree,
        TaskOrchestrator,
        TaskVerifier;
export 'src/engine/session_store.dart' show SessionStore, agentVersion;
export 'src/prompts/system_prompt.dart' show defaultCoreSystemPrompt;
export 'src/tools/file_index.dart' show FileIndex;
export 'src/tools/session_tools.dart' show HostSessionTools;
export 'src/util/processes.dart' show Shell, ShellKind;
export 'src/util/cancel.dart' show CancelToken, Cancelled;
export 'src/util/ids.dart' show newUuid;

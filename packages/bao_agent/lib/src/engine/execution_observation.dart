/// AC3 execution observation references and their AC2 integration contract.
///
/// Execution tracking emits AC1 [DeliveryEvidenceRef]s as *observations*
/// (`execution_observation` / `execution_observation_overflow`), never as
/// declarative host facts or authorization claims. They carry a standard
/// observation payload (`id`, `kind`, `taskId`, `worktree`, `version`,
/// `baselineDigest`, `sourceId`, `recordedAt`, `expiresAt`, `facts`, and a
/// canonical `digest`) and are bounded to fit AC1's 800-char ref limit.
///
/// AC2's HostAcceptance must:
/// 1. treat only declarative evidence refs as untrusted evidence proposals
///    (execution observations are not HostEvidenceKind claims and must not
///    become `evidence_missing` violations);
/// 2. consume the tracker's actual execution report through
///    ExecutionGateParameters (`transientWorktreePaths`,
///    `unknownWorktreePaths`, `executionTrackingIncomplete`,
///    `executionTrackingIssues`) forwarded to `assessCompletion` /
///    `evaluateDeliveryIntegrity`;
/// 3. audit execution observations against task/worktree/version/baseline
///    binding without treating the observation as proof of authorization or
///    acceptance.
///
/// The single implementation lives in `host_execution_observation.dart` and
/// exposes both the AC3 (`executionObservation*`, `ExecutionObservation`) and
/// AC2 (`hostExecutionObservation*`, `HostExecutionObservation`) spellings.
library;

export 'host_execution_observation.dart';

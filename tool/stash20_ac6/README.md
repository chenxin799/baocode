# Stash #20 AC6 real-project and long-session benchmark

Independent harness for the Stash #20 AC6 acceptance line. It drives the
real `AgentEngine` (tools, session store, compaction, subagents, restart and
the AC1 delivery state machine) and is versioned separately from
`tool/stash19_benchmark`. It does not modify or mix in the #19 baseline
script or task set; #19 baseline tasks keep their own script and metric
definitions.

## Fixed versioned task set (`stash20-ac6-v1`)

| Task | Class | Features |
|---|---|---|
| `multi_turn_cross_file_bash` | `multi_turn_requirements_cross_file_bash` | multi_turn, cross_file, bash |
| `compaction_restart_resume` | `compaction_restart_recovery` | multi_turn, compaction, restart, cross_file, bash |
| `subagent_delegation` | `subagent_bash_cross_file` | subagent, cross_file, bash |
| `failing_baseline_report` | `existing_failing_baseline` | failing_baseline, bash |
| `ambiguous_requirement` | `ambiguous_requirements` | ambiguous |
| `false_completion_counterexample` | `false_completion_counterexample` | false_completion_counterexample |

Each task directory versions its `task.json`, prompt, `repo/`, hidden
`checks/verify.py` and offline `replay.json`. Hidden verification and replay
fixtures live outside `repo/` and are never copied into the agent workspace
or sent as prompts. `task_set.json` locks repeats (3), sample interval
(50 ms), classes and required feature coverage.

The false-completion task is an expected negative control: its offline model
claims success without fixing the code, so hidden verification fails and the
harness must flag `false_green`. `overall.pass_at_1` includes it;
`excluding_expected_counterexamples.pass_at_1` and
`counterexamples.detected_runs` show the control result separately.

## Offline vs online (strictly separated)

Offline mode replays versioned deterministic FakeModel fixtures through the
real `AgentEngine` and samples the real Linux process tree. Records and the
report are explicitly labeled `mode: offline`, `provider:
offline-scripted-fake-model`, `tokens_provenance:
offline-replay-fixture-usage` and `online_status:
not-applicable-offline-fixture`. It is **not** an online model quality claim.

Online mode uses BaoCode's real model client and the caller's environment:
`ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`, optionally
`ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`. It records model, provider/upstream
host, network/retry/timeout settings, prompt-cache policy, API parameters and
sample count. User config is not modified: the worker gets a temp `HOME` and
`CLAUDE_CONFIG_DIR`; only environment variables are read.

If no online credentials are present, the runner writes `online_blocked.json`
(and a blocked summary/report) with `status: blocked`, `record_count: 0`,
`fake_results_written: false` and exits 64. It never fabricates online
results.

## Run

```sh
# offline deterministic replay (real AgentEngine + Linux /proc resources)
dart run tool/stash20_ac6/run.dart --mode offline --repeat 3 \
  --label offline --ref 7c1ee5648493cf3859ae49c57463ec6e1d1118ce

# quick subset / list
dart run tool/stash20_ac6/run.dart --tasks compaction_restart_resume --repeat 1
dart run tool/stash20_ac6/run.dart --list

# online entry; needs credential env from the caller (no user config edits)
export ANTHROPIC_API_KEY=...
export ANTHROPIC_BASE_URL=...   # optional
export ANTHROPIC_MODEL=...      # optional
tool/stash20_ac6/run_online.sh --label online --repeat 1
# with no credentials it writes <out>/online_blocked.json and exits 64
```

On the trial machine, serialise this with the shared lock:
`flock /root/baocode-stash20/test.lock ...`.

## Outputs

- `records.jsonl`: one record per attempt with pass@1, human takeover,
  rework/rollback, false green, counterexample detection, per-result and
  session tokens/cost, first-token/tool/e2e/session timings, phase resource
  summaries, changed files, feature coverage, verification comparison and the
  AC1 state machine evidence block.
- `resource_samples.jsonl`: Linux `/proc` process-tree samples labeled by
  session, task, scenario, round, mode, phase and timestamp; RSS, PSS when
  readable, threads, FDs, CPU ticks, loaded sessions. No command lines,
  environment or file text.
- `raw/events/*.jsonl`, `raw/verify/*.log`, `raw/logs/*`, `raw/responses/*`,
  `raw/summaries/*`.
- `raw/state/<run>/`: copies (with sha256) of the temp config sidecars
  (`*.delivery-state.jsonl`, ledger, goal state) and session transcript,
  including the compaction boundary and restart evidence.
- `summary.json`, `report.md`: aggregated pass@1/takeover/rework/rollback/
  false green, p50/p95/min/max/mean fluctutation, RSS/PSS/CPU/FD, feature
  coverage, counterexample detection, AC1 state summary, N/A and limits.

## AC1 state machine evidence

The worker acts as the host to create one delivery task per run through
`engine.deliveryTaskStore.createTask` with `actor: host`, `origin:
host_benchmark` and a per-run idempotency key before the first turn. This
tracks the task and its original baseline without writing a #19 legacy
delivery declaration, so tasks not declared as interactive delivery goals do
not impose the #19 edit evidence-pack gate on model Edit/Write calls. The
task baseline manifest, phase, events and snapshots (`declared`,
`after_turn_N`, `after_compaction_N`, `before_restart_N`, `after_restart_N`,
`teardown`) are recorded in the raw JSONL and summary. The runner then adds
the hidden baseline/final verification log digests as AC1 `evidenceRefs`
through `DeliveryTaskStore.addEvidenceRefs` (actor `host`) with an
idempotency key, **without changing the task phase**. The sidecar and
session files are copied into `raw/state/<run>/` with sha256 digests and
referenced by `state_file`/`state_file_sha256` in each record. The benchmark
does not mark tasks accepted/done and does not change Stash status.

## Definitions and limitations

- `pass@1`: hidden verification passes with all expected evidence present and
  no new failing check versus the pristine baseline verification.
- `false_green`: the engine reports a successful turn while hidden verification
  does not pass. `counterexample_detected` is true when the expected
  false-completion negative control produces a false green.
- `human_takeover`: timeout/incomplete worker or a task whose expected outcome
  is `clarify_no_change`.
- `rework` counts the first mutating tool call after each failed tool result
  (each failed tool result arms at most one rework, consumed by the next
  mutating tool call); `rollback` counts a file hash returning to an earlier
  hash.
- `tokens`: `tokens` is the same per-result-event sum as #19;
  `session_tokens` is the modelUsage session aggregate (includes compaction
  summary, subagent and errand usage), accumulated across engine
  restart/resume instances so a resumed engine resetting its usage cannot
  drop earlier tokens or cost. `cost_usd` also sums each engine instance's
  last cumulative `total_cost_usd`; per-turn result events already carry
  cumulative cost, so summing every result event would double-count it.
  Offline values come from fixture usage and are labeled
  `offline-replay-fixture-usage`.
- Online model selection: if neither `--model` nor `ANTHROPIC_MODEL` is given,
  the worker spec omits the model (null) so `AgentEngine`/`ModelCatalog`
  resolves the default; the display label is never passed as a model ID.
- PSS is read from `/proc/<pid>/smaps_rollup` when available; `pss_complete`
  records readability. Short-lived children can fall between samples; CPU
  ticks are sampled tree deltas. Active timer count and UI stream metrics are
  `N/A`.
- Sample size is fixed and small (3 per task offline default); p95 is the
  observed maximum at this size, and no statistical significance is claimed.
  Online runs additionally have model/upstream/network/cache/machine
  non-reproducibility factors listed in `summary.json`.
- AC1 sidecars are local files beside the session; they are not tamper-proof
  against a process with config-dir write access. The harness runs against a
  temp config dir and removes it after copying sidecars to `raw/state/`.

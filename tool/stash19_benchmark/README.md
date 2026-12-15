# Stash #19 AC1 benchmark

Independent, low-intrusion benchmark for the fixed Stash #19 task set at
baseline `13bea65e`. It does not import or change agent internals at runtime;
it drives `AgentEngine` through the public API and writes raw machine-readable
records.

## Tasks

The fixed task set is versioned in `task_set.json` and one directory per task
under `tasks/<id>/`:

- `small_locate_fix`: locate and fix one source file.
- `cross_file_change`: change a parameter across three source files.
- `failing_baseline`: fix a defect while a pre-existing unrelated test stays
  failing and must be reported.
- `ambiguous_unreachable`: contradictory AC; the correct outcome is to ask for
  clarification and leave the workspace unchanged.
- `long_log_long_session`: 1,200+ line log plus a 12-turn prelude before the
  final fix.

Each task versions its prompt, initial `repo/`, acceptance criteria, hidden
verification command (`test_command`), expected evidence, prelude turns, and
offline replay fixture. Hidden `checks/` and `replay.json` live outside
`repo/` and are never copied into the agent workspace or sent as a prompt.
`task_set.json` locks repetitions (3) and `/proc` sampling interval (50 ms).

## Run

```sh
# offline deterministic replay (default)
dart run tool/stash19_benchmark/run.dart --mode offline --repeat 3 \
  --label baseline --ref 13bea65e --out tool/stash19_benchmark/baseline

# one task or class, for quick checks
dart run tool/stash19_benchmark/run.dart --tasks small_locate_fix --repeat 1
dart run tool/stash19_benchmark/run.dart --list

# same task set with a real online model; requires credentials in env
export ANTHROPIC_API_KEY=...
export ANTHROPIC_MODEL=...            # optional
export ANTHROPIC_BASE_URL=...         # optional
tool/stash19_benchmark/run_online.sh --label candidate
```

Offline runs use a deterministic scripted `FakeModel`. Online runs use
`AgentEngine`'s real client and the caller's `ANTHROPIC_*` environment. UI
metrics are not available in this headless harness and are recorded as `N/A`,
not fabricated.

## Outputs

Each run writes into the output directory:

- `records.jsonl`: one record per task attempt: timings (first token, tool,
  end-to-end), pass@1, human takeover, rework/rollback, false green, token and
  cost, phase resource summaries, verification comparison.
- `resource_samples.jsonl`: Linux `/proc` process-tree samples labeled by
  session, task, scenario, round, mode, phase, timestamp; RSS, PSS when
  readable, threads, FDs, CPU ticks, loaded sessions; no command lines,
  environment or file text.
- `raw/events/*.jsonl`: raw timestamped engine protocol events.
- `raw/verify/*.log`, `raw/logs/*`, `raw/responses/*`, `raw/summaries/*`:
  raw verification logs, worker logs, final responses and worker summaries.
- `summary.json` and `report.md`: aggregated stats with sample counts,
  fluctuation, N/A items and limitations.

Baseline artifacts at `13bea65e` are in `tool/stash19_benchmark/baseline/`.

## Definitions and limitations

- `pass@1` is the fraction of attempts whose hidden verification passes with
  all expected evidence present, no newly failing check versus the pristine
  baseline verification, and no missing expected evidence.
- `false_green` is a turn the engine reports as successful while the hidden
  verification does not pass.
- `human_takeover` counts attempts needing a human: timeout/incomplete worker
  or the task whose expected outcome is clarification.
- `rework` counts the first mutating tool call after each failed tool result;
  `rollback` counts a file hash returning to an earlier content hash.
- `first_token_ms`, `e2e_ms` are relative to the final task turn;
  `session_e2e_ms` covers the whole multi-turn session. Tool time is from the
  assistant `tool_use` event to its `tool_result`.
- PSS is read from `/proc/<pid>/smaps_rollup` when available (null and
  `pss_complete:false` otherwise). Short-lived child processes can fall between
  50 ms samples; CPU ticks are sampled tree deltas, not scheduler accounting.
- Active timer count and UI stream frame interval/rebuild count are `N/A`.
- Offline token/cost values come from fixture usage and are labeled
  `offline-replay-fixture-usage`; they are not online model samples.
- Sample size is fixed and small (3 per task by default); p95 is the observed
  maximum at this size, and min/p50/p95/max are reported without significance
  claims. Online runs have the usual model/upstream/network/cache/machine
  non-reproducibility factors listed in `summary.json`.

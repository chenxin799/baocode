# Stash #19 AC1 baseline report

- Label: `baseline`
- Mode: `offline`
- Model: `claude-haiku-5-5`
- Baseline source ref: requested `13bea65e`, resolved `13bea65e`, measured HEAD ``, tracked dirty `false`
- Task set: `stash19-ac1-v1` hash `e174515ca1155b141c54405151c6470f5e2ac3396af227324982407fbaef836e`
- Runs: 15 total; repetitions per task `3`; /proc sample interval `50 ms`
- Machine: `Debian GNU/Linux 13 (trixie)` (Linux 6.12.115+deb13.1-amd64), 2 CPUs, Dart `3.13.4 (stable) (Tue Sep 15 01:01:15 2026 -0700) on "linux_x64"`, /proc sampling supported `true`, CLK_TCK `100`
- Generated: `2026-12-15T17:30:48.667045Z`

## Overall

| Metric | Value | n | min | p50 | p95 | max |
|---|---|---|---|---|---|---|
| first_token_ms | p50/p95 | 15 | 2 | 100 | 105 | 105 |
| tool_ms | p50/p95 | 57 | 9 | 24 | 65 | 68 |
| e2e_ms | p50/p95 | 15 | 133 | 222 | 237 | 237 |
| session_e2e_ms | p50/p95 | 15 | 138 | 232 | 302 | 302 |
| pass@1 | 1.00 | 15 | 0 | N/A | N/A | 1 |
| human_takeover | 3 (0.20) | 15 | 0 | N/A | N/A | 1 |
| false_green | 0 (0.00) | 15 | 0 | N/A | N/A | 1 |
| rework total/mean | 0 / 0.00 | 15 | N/A | N/A | N/A | N/A |
| rollback total/mean | 0 / 0.00 | 15 | N/A | N/A | N/A | N/A |
| agent peak RSS (kB) | 117680 | 15 | 103524 | 117680 | 128472 | 128472 |
| agent peak PSS (kB) | 107644 | 15 | 96692 | 107644 | 117696 | 117696 |
| agent peak threads | 10 | 15 | 8 | 10 | 11 | 11 |
| agent peak FDs | 25 | 15 | 15 | 25 | 25 | 25 |
| agent CPU ticks delta | 19 | 15 | 11 | 19 | 27 | 27 |
| loaded sessions max | 1 | 15 | 1 | 1 | 1 | 1 |
| tokens (input/output, mean) | 9562.00 / 307.80 (offline-replay-fixture-usage) | 15 | N/A | N/A | N/A | N/A |
| cost USD total/mean | 0.02 / 0.00 (offline-replay-fixture-usage) | 15 | N/A | N/A | N/A | N/A |
| UI frame interval / rebuilds | N/A / N/A | 0 | N/A | N/A | N/A | N/A |
| active timers | N/A | 0 | N/A | N/A | N/A | N/A |

## Per task

| Task | Class | Runs | hash | pass@1 | takeover | false green | rework | rollback | first token p50/p95 ms | tool p50/p95 ms | e2e p50/p95 ms | agent RSS/PSS peak kB (p50) | threads/FD peak (p50) | CPU ticks (p50) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| small_locate_fix | small_locate_fix | 3 | `61afd305e461834de4a63f8a2d32823879b3fd3084227ee3526c71173ca96139` | 1.00 | 0 | 0 | 0 | 0 | 100/104 | 21/67 | 222/232 | 119136/108457 | 10/25 | 17 |
| cross_file_change | cross_file_change | 3 | `8642aa47086566330203a110682dddab61dfd94114b46fa3c9c2718f664351b4` | 1.00 | 0 | 0 | 0 | 0 | 100/101 | 26/60 | 232/233 | 118752/108174 | 10/25 | 19 |
| failing_baseline | existing_failing_baseline | 3 | `0378655ec2f7d0cd43a551f311e8c619cc0c057ceb0e8e081e828e7c4d62610c` | 1.00 | 0 | 0 | 0 | 0 | 104/105 | 26/68 | 236/237 | 117680/107046 | 11/25 | 19 |
| ambiguous_unreachable | ambiguous_unreachable_ac | 3 | `942b37387d0e11522a9a42cd910c47dab10ed72105c92f317e5f495eb9ccec4c` | 1.00 | 3 | 0 | 0 | 0 | 102/105 | 22/23 | 144/146 | 104260/97389 | 8/15 | 12 |
| long_log_long_session | long_log_and_long_session | 3 | `214698285e576b92bee62b20ae6a3eb7e13310cbd6ce2244793bcc9b44ac188a` | 1.00 | 0 | 0 | 0 | 0 | 2/4 | 15/57 | 142/148 | 115172/108408 | 10/20 | 25 |

## Fluctuation and sample size

Samples: 15 runs (5 tasks x 3 repetitions, fixed). The table above reports p50/p95, and `summary.json` also carries per-task min/max/mean for every timing and resource stat. With this sample size the p95 is the observed maximum; no statistical significance is claimed.

## N/A and limits

- `stream_ui_frame_interval_ms`: Headless engine replay does not render Flutter UI; not measured.
- `stream_ui_rebuild_count`: Headless engine replay does not render Flutter UI; not measured.
- `timers_count`: Dart active timer count is not exposed; Linux /proc has no timer count metric.
- `online_model_metrics`: Baseline used deterministic offline FakeModel replay. Online model and UI sampling are not claimed; rerun with tool/stash19_benchmark/run_online.sh in a stable online environment.
- Offline deterministic FakeModel replay: model behavior is a fixed replay fixture, not an online model sample; token and cost figures come from fixture usage and are not online estimates.
- UI streaming frame interval and rebuild count are N/A in this headless benchmark.
- Active Dart timer count is N/A; Linux /proc exposes no timer count.
- Resource samples are Linux /proc snapshots of the worker and its descendant process tree at the locked interval; short-lived children may be missed and CPU tick deltas are sampled. PSS is summed from readable smaps_rollup entries; pss_complete records whether every tree process was readable in the sample.
- Other machine load at run time can affect timings and CPU ticks; see machine.loadavg_at_start in summary.json.
- Sample size is locked and small; fluctuations are reported with min/p50/p95/max and are not a significance claim.
- Online model reproducibility factors: online model weights/version and provider-side routing can change between runs; sampling temperature, thinking/effort, max tokens and provider defaults are model-side state; network latency, rate limits, retries, timeouts and upstream load vary; prompt caching and server-side cache hit/miss change token counts and first-token timing; machine load, CPU frequency scaling and background processes change resource samples; tool environment (Python version, shell, filesystem) must stay fixed across baseline and candidate.

## Reproduction

```sh
dart run tool/stash19_benchmark/run.dart --help
dart run tool/stash19_benchmark/run.dart --mode offline --repeat 3 --label baseline --ref 13bea65e
tool/stash19_benchmark/run_online.sh --label candidate
```

Raw records: `records.jsonl`, `resource_samples.jsonl`, and `raw/` (raw engine event JSONL, verification logs, worker logs, responses). Metrics and resource samples contain labels, timings and numbers only; prompt/tool/file text stays in raw logs and is never mixed into the resource metric stream.

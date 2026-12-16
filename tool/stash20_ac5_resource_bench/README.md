# Stash #20 AC5 resource lifecycle benchmark

Runs the AC5 regression tests and resource benchmark on the test machine
`118.89.195.62` inside an isolated checkout copy, capturing raw `BENCH20AC5`
JSONL (registry ownership/capacity/last activity plus Stash #19 `/proc`
RSS/PSS/thread/FD/CPU samples) and test logs.

## What it covers

- `test/resources/resource_registry_test.dart`: ownership, capacity, last
  activity, real release of subscriptions/timers/caches/clients/processes,
  shared cache budget eviction and scope invalidation.
- `test/chat/stash20_ac5_resource_lifecycle_test.dart`: session dispose,
  kernel switch, background tasks, Workspace idle-close exclusions (#15
  preserved), pending permission/active turn/background task protection,
  workspace dispose timers/listeners/sessions.
- `test/chat/stash20_ac5_ui_cache_registry_test.dart`: all chat UI caches
  registered under one owner, path-scope invalidation, shared budget trim,
  owner release clearing.
- `test/chat/stash20_ac5_counterexamples_test.dart`: immediate shared-budget
  enforcement on sync/async writes and registration, desktop image byte
  budget, owner-release races with in-flight image reads/stamp updates, and
  stale-generation rejection after reactivation.
- `test/chat/stash20_ac5_resource_bench_test.dart`: long session, normal Q&A
  overhead, multi-session idle reclamation, 10k-line log/diff first screen
  versus complete expansion, ANSI/copy/tail/follow-end checks.

## Test-machine build-cache disk budget (important)

The shared test machine keeps many isolated copies of this repository, and
Flutter/Dart analysis writes large build caches into each copy. Do not let
that fill the disk and do not delete user files or other agents' checkouts.

Budget for one disposable test copy:

- Source-only copy: ~120 MiB.
- Build/test cache (`.dart_tool`, `build`, generated plugin files): keep
  under **384 MiB** per copy; remove them in the disposable copy after
  collecting evidence, before syncing the next revision.
- Free space before starting: **>= 1 GiB** recommended; the script refuses
  to start below **512 MiB** (`MIN_FREE_MIB`).
- Never clean `$HOME/.pub-cache`, `/opt/flutter`, `/opt/baocode` or another
  task's directory from a product code path. Only clean build caches inside
  this copy (`$AC5_DIR/.dart_tool`, `$AC5_DIR/build`), as a tool/acceptance
  step.

`run.sh` checks free disk and the size of this copy's build cache before
running, and prints the build-cache size afterwards. Product code never
deletes user files.

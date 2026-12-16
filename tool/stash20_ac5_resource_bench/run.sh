#!/usr/bin/env bash
# Runs Stash #20 AC5 tests + benchmark in the test-machine copy, under the
# shared test lock. Build/test caches are budgeted per disposable copy and
# cleaned only inside that copy, never in product code or user directories.
set -euo pipefail

DIR="$(cd "$(dirname "$0")/../.." && pwd)"
EVIDENCE="${AC5_EVIDENCE:-$DIR/../stash20-ac5-evidence}"
LOCK="${AC5_LOCK:-/root/baocode-stash20/test.lock}"
MIN_FREE_MIB="${MIN_FREE_MIB:-512}"
BUILD_CACHE_BUDGET_MIB="${BUILD_CACHE_BUDGET_MIB:-384}"
export PATH="/opt/flutter/bin:$PATH"

free_mib="$(df -Pk "$DIR" | awk 'NR==2 {print int($4 / 1024)}')"
if [ "$free_mib" -lt "$MIN_FREE_MIB" ]; then
  echo "AC5 disk budget: only ${free_mib} MiB free on $DIR; need >= ${MIN_FREE_MIB} MiB." >&2
  echo "Free space by cleaning build caches in disposable copies (never product/user files)." >&2
  exit 2
fi

cache_mib=0
for path in "$DIR/.dart_tool/hooks_runner" "$DIR/.dart_tool/flutter_build" "$DIR/build/test_cache"; do
  [ -d "$path" ] || continue
  size="$(du -sm "$path" | awk '{print $1}')"
  cache_mib=$((cache_mib + size))
done
if [ "$cache_mib" -gt "$BUILD_CACHE_BUDGET_MIB" ]; then
  echo "AC5 disk budget: build cache ${cache_mib} MiB in $DIR exceeds ${BUILD_CACHE_BUDGET_MIB} MiB; cleaning disposable build cache" >&2
  rm -rf "$DIR/.dart_tool/hooks_runner" "$DIR/.dart_tool/flutter_build" "$DIR/build/test_cache"
fi

mkdir -p "$EVIDENCE"
export AC5_DIR="$DIR" AC5_EVIDENCE="$EVIDENCE"
run_commands() {
  set -euo pipefail
  DIR="$AC5_DIR"
  EVIDENCE="$AC5_EVIDENCE"
  export PATH="/opt/flutter/bin:$PATH"
  cd "$DIR"
  echo "AC5 disk before: $(df -Pk "$DIR" | awk 'NR==2 {print int($4 / 1024)}') MiB free"
  flutter test --no-pub \
    test/resources/resource_registry_test.dart \
    test/chat/stash20_ac5_resource_lifecycle_test.dart \
    test/chat/stash20_ac5_ui_cache_registry_test.dart \
    test/chat/stash20_ac5_counterexamples_test.dart \
    --reporter expanded
  echo "--- AC5 benchmark ---"
  flutter test --no-pub \
    test/chat/stash20_ac5_resource_bench_test.dart \
    --reporter expanded
  echo "--- AC5 existing regression ---"
  flutter test --no-pub \
    test/chat/chat_session_idle_close_test.dart \
    test/workspace/idle_close_test.dart \
    test/chat/cache_budgets_test.dart \
    test/chat/derived_cache_test.dart \
    test/chat/stash19_ac3_cache_test.dart \
    test/chat/terminal_output_test.dart \
    test/chat/edit_step_test.dart \
    test/chat/selection_copy_parity_test.dart
  echo "--- AC5 analyze ---"
  flutter analyze .
}
if command -v flock >/dev/null 2>&1 && [ -e "$LOCK" ]; then
  flock "$LOCK" bash -c "$(declare -f run_commands); run_commands" 2>&1 | tee "$EVIDENCE/run.log"
else
  run_commands 2>&1 | tee "$EVIDENCE/run.log"
fi

cache_after=0
for path in "$DIR/.dart_tool/hooks_runner" "$DIR/.dart_tool/flutter_build" "$DIR/build/test_cache"; do
  [ -d "$path" ] || continue
  size="$(du -sm "$path" | awk '{print $1}')"
  cache_after=$((cache_after + size))
done
echo "AC5 build cache after: ${cache_after} MiB (budget ${BUILD_CACHE_BUDGET_MIB} MiB)"

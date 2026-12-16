#!/usr/bin/env bash
# One-command online rerun of the fixed Stash #20 AC6 task set using BaoCode's
# real model client. Credentials are read only from the caller's environment:
#   ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN
#   optional: ANTHROPIC_BASE_URL, ANTHROPIC_MODEL, MODEL, REPEAT, TASKS,
#             LABEL, OUT
# User configuration under HOME/~/.claude is not modified: the harness gives
# the worker a temp HOME and config dir. Without credentials the runner writes
# <out>/online_blocked.json, prints a blocker and exits 64; it never fabricates
# online results.
set -euo pipefail
cd "$(dirname "$0")/../.."

DART_BIN="${DART:-}"
if [ -z "$DART_BIN" ]; then
  if command -v dart >/dev/null 2>&1; then
    DART_BIN="$(command -v dart)"
  elif [ -x /opt/flutter/bin/dart ]; then
    DART_BIN=/opt/flutter/bin/dart
  else
    echo "dart not found; set DART=/path/to/dart" >&2
    exit 127
  fi
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT:-build/stash20_ac6/online-$STAMP}"
ARGS=(--mode online --label "${LABEL:-online}" --out "$OUT")
if [ -n "${REPEAT:-}" ]; then
  ARGS+=(--repeat "$REPEAT")
fi
if [ -n "${TASKS:-}" ]; then
  ARGS+=(--tasks "$TASKS")
fi
if [ -n "${MODEL:-}" ]; then
  ARGS+=(--model "$MODEL")
fi
exec "$DART_BIN" run tool/stash20_ac6/run.dart "${ARGS[@]}" "$@"

#!/usr/bin/env bash
# One-command online rerun of the fixed Stash #19 AC1 task set using BaoCode's
# real model client. Needs credentials in the environment:
#   ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN
#   optional: ANTHROPIC_BASE_URL, ANTHROPIC_MODEL, MODEL, REPEAT, LABEL, OUT,
#             BAOCODE_ONLINE_CONFIG_DIR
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

if [ -z "${ANTHROPIC_API_KEY:-}" ] && [ -z "${ANTHROPIC_AUTH_TOKEN:-}" ] \
  && [ -z "${BAOCODE_ONLINE_CONFIG_DIR:-}" ]; then
  echo "Set ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN (and optionally ANTHROPIC_BASE_URL/ANTHROPIC_MODEL), or BAOCODE_ONLINE_CONFIG_DIR." >&2
  exit 64
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT:-build/stash19_benchmark/online-$STAMP}"
ARGS=(--mode online --label "${LABEL:-candidate}" --out "$OUT")
if [ -n "${BAOCODE_ONLINE_CONFIG_DIR:-}" ]; then
  ARGS+=(--online-config-dir "$BAOCODE_ONLINE_CONFIG_DIR")
fi
if [ -n "${REPEAT:-}" ]; then
  ARGS+=(--repeat "$REPEAT")
fi
if [ -n "${MODEL:-}" ]; then
  ARGS+=(--model "$MODEL")
fi
exec "$DART_BIN" run tool/stash19_benchmark/run.dart "${ARGS[@]}" "$@"

#!/usr/bin/env bash
# Run the deterministic Rust fuzz smoke tests and the Dart performance /
# memory budget tool against the embedded engine library.
#
# Usage:
#   scripts/run_fuzz_perf.sh
#   WEBENGINE_LIB=/path/to/libwebengine.so scripts/run_fuzz_perf.sh
#
# Env overrides:
#   WEBENGINE_LIB      engine library path
#                      (default: engine/target/release/libwebengine.so, falling
#                      back to engine/target/debug/libwebengine.so if present)
#   DART_BIN           dart executable (default: dart on PATH, then known SDKs)
#   SKIP_FUZZ=1 / SKIP_PERF=1  skip one half
#   PERF_*             budgets/knobs consumed by app/tool/perf_budget.dart
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

export CARGO_HOME="${CARGO_HOME:-/root/.cargo}"
export RUSTUP_HOME="${RUSTUP_HOME:-/root/.rustup}"
if [ -d "$CARGO_HOME/bin" ]; then
  export PATH="$CARGO_HOME/bin:$PATH"
fi

find_dart() {
  if [ -n "${DART_BIN:-}" ] && [ -x "${DART_BIN}" ]; then
    printf '%s\n' "$DART_BIN"
    return 0
  fi
  if command -v dart >/dev/null 2>&1; then
    command -v dart
    return 0
  fi
  local candidate
  for candidate in \
    /tmp/opencode/dart-sdk/bin/dart \
    /tmp/opencode/flutter_src/bin/dart \
    /tmp/opencode/fsdk/flutter/bin/dart; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

if [ "${SKIP_FUZZ:-0}" != "1" ]; then
  echo "== [1/2] Rust fuzz smoke tests (engine/tests/fuzz_smoke.rs) =="
  (cd "$ROOT/engine" && cargo test --test fuzz_smoke -- --nocapture)
fi

if [ "${SKIP_PERF:-0}" != "1" ]; then
  DART="$(find_dart)" || {
    echo "ERROR: dart executable not found; set DART_BIN=/path/to/dart" >&2
    exit 2
  }
  if [ -n "${WEBENGINE_LIB:-}" ]; then
    LIB="$WEBENGINE_LIB"
  else
    LIB="$ROOT/engine/target/release/libwebengine.so"
    if [ ! -f "$LIB" ] && [ -f "$ROOT/engine/target/debug/libwebengine.so" ]; then
      LIB="$ROOT/engine/target/debug/libwebengine.so"
    fi
  fi
  if [ ! -f "$LIB" ]; then
    echo "ERROR: engine library not found: $LIB" >&2
    echo "Build it first (e.g. cd engine && cargo build --release) or set WEBENGINE_LIB." >&2
    exit 2
  fi
  echo "== [2/2] Dart performance/memory budgets (app/tool/perf_budget.dart) =="
  echo "   dart=$DART"
  echo "   lib=$LIB"
  (cd "$ROOT/app" && WEBENGINE_LIB="$LIB" "$DART" run tool/perf_budget.dart)
fi

#!/usr/bin/env bash
# Run the deterministic Linux screenshot regression suite across all fixtures.
# Usage: bash scripts/screenshot_suite.sh [output_dir]
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-${OUT_DIR:-/tmp/opencode/screenshot_suite}}"
mkdir -p "$OUT_DIR"
failures=0
run_case() {
  local name="$1" fixture="$2" baseline="$3"
  echo "=== Screenshot fixture: $fixture ==="
  if DISPLAY_NUM= PORT= FIXTURE="$fixture" \
    BASELINE="$ROOT/testdata/screenshots/$baseline" \
    bash "$ROOT/scripts/screenshot_regression.sh" "$OUT_DIR/${name}.png"; then
    echo "PASS screenshot suite: $name"
  else
    echo "FAIL screenshot suite: $name"
    failures=$((failures + 1))
  fi
}
run_case home fixture.html home_baseline.png
run_case fixture_css fixture_css.html fixture_css_baseline.png
run_case fixture_rtl fixture_rtl.html fixture_rtl_baseline.png
if [ "$failures" -ne 0 ]; then
  echo "SCREENSHOT SUITE FAIL failures=$failures"
  exit 1
fi
echo "SCREENSHOT SUITE PASS fixtures=3 outputs=$OUT_DIR"

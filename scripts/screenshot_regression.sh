#!/usr/bin/env bash
# Capture a Linux screenshot of a deterministic fixture and compare with its baseline.
# Environment overrides:
#   FIXTURE=fixture.html   fixture filename under testdata/screenshots/
#   BASELINE=/path.png     baseline image path (defaults to home_baseline.png or
#                          <fixture-stem>_baseline.png for other fixtures)
#   UPDATE_BASELINE=1      overwrite/create baseline from this capture
#   PORT=... DISPLAY_NUM=...  override auto-selected port/display
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/opencode/screenshot_actual.png}"
FIXTURE="${FIXTURE:-fixture.html}"
if [ -n "${BASELINE:-}" ]; then
  BASE="$BASELINE"
elif [ "$FIXTURE" = "fixture.html" ]; then
  BASE="$ROOT/testdata/screenshots/home_baseline.png"
else
  BASE="$ROOT/testdata/screenshots/${FIXTURE%.html}_baseline.png"
fi
if [ ! -f "$ROOT/testdata/screenshots/$FIXTURE" ]; then
  echo "Fixture not found: $ROOT/testdata/screenshots/$FIXTURE"
  exit 2
fi
BUNDLE="${BUNDLE:-$(find "$ROOT/app/build/linux" -path '*release/bundle/rust_browser' -type f 2>/dev/null | head -1 || true)}"
if [ -z "${BUNDLE:-}" ] || [ ! -x "$BUNDLE" ]; then
  echo "Linux release bundle not found; build with: (cd app && flutter build linux --release)"
  exit 2
fi
LIB="${WEBENGINE_LIB:-$ROOT/engine/target/release/libwebengine.so}"
TMP="$(mktemp -d /tmp/rb_shot.XXXXXX)"
mkdir -p "$(dirname "$OUT")"
if [ -z "${DISPLAY_NUM:-}" ]; then
  for n in $(seq 200 290); do
    if [ ! -e "/tmp/.X${n}-lock" ] && [ ! -e "/tmp/.X11-unix/X${n}" ]; then
      DISPLAY_NUM="$n"
      break
    fi
  done
fi
DISPLAY_NUM="${DISPLAY_NUM:-240}"
if [ -z "${PORT:-}" ]; then
  PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
fi
APP_PID=""
SRV_PID=""
XVFB_PID=""
cleanup() {
  set +e
  for pid in "$APP_PID" "$SRV_PID" "$XVFB_PID"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
  done
  sleep 0.2
  for pid in "$APP_PID" "$SRV_PID" "$XVFB_PID"; do
    [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null
    [ -n "$pid" ] && wait "$pid" 2>/dev/null
  done
  rm -f "/tmp/.X${DISPLAY_NUM}-lock" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM
(cd "$ROOT/testdata/screenshots" && exec python3 -m http.server "$PORT" >/dev/null 2>&1) & SRV_PID=$!
Xvfb ":$DISPLAY_NUM" -screen 0 440x900x24 >/dev/null 2>&1 & XVFB_PID=$!
for _ in $(seq 1 50); do
  if [ -e "/tmp/.X11-unix/X${DISPLAY_NUM}" ]; then break; fi
  sleep 0.1
done
sleep 0.5
DISPLAY=":$DISPLAY_NUM" LIBGL_ALWAYS_SOFTWARE=1 \
  WEBENGINE_LIB="$LIB" DEMO_VIDEO="$ROOT/app/demo.mp4" BROWSER_DATA="$TMP/data.json" \
  "$BUNDLE" "http://127.0.0.1:$PORT/$FIXTURE" >/dev/null 2>&1 & APP_PID=$!
sleep 8
if ! kill -0 "$APP_PID" 2>/dev/null; then
  echo "Browser process exited before screenshot capture"
  exit 1
fi
python3 "$ROOT/scripts/x11_capture.py" ":$DISPLAY_NUM" "$TMP/shot.ppm" 440 900
ffmpeg -y -v error -i "$TMP/shot.ppm" "$OUT"
if [ "${UPDATE_BASELINE:-0}" = "1" ] || [ ! -f "$BASE" ]; then
  mkdir -p "$(dirname "$BASE")"
  cp "$OUT" "$BASE"
  echo "Baseline saved: $BASE"
fi
python3 "$ROOT/scripts/compare_screenshots.py" "$OUT" "$BASE"

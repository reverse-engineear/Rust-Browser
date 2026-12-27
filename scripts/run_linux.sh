#!/usr/bin/env bash
# Run the Flutter Linux desktop shell against the embedded Rust engine.
# Usage: scripts/run_linux.sh [path/to/bundle/rust_browser]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export WEBENGINE_LIB="${WEBENGINE_LIB:-$ROOT/engine/target/release/libwebengine.so}"
export DEMO_VIDEO="${DEMO_VIDEO:-$ROOT/app/demo.mp4}"
BIN="${1:-$ROOT/app/build/linux/arm64/release/bundle/rust_browser}"
exec "$BIN" "$@"

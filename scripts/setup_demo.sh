#!/usr/bin/env bash
# Setup helper: generate the demo clip and build the Rust engine (release).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -f "$ROOT/app/demo.mp4" ]; then
  ffmpeg -v error -y -f lavfi -i "testsrc2=size=480x270:rate=15:duration=15" \
    -c:v libx264 -preset veryfast -pix_fmt yuv420p -movflags +faststart \
    "$ROOT/app/demo.mp4"
fi

export PATH="$HOME/.cargo/bin:$PATH"
cargo build --release --manifest-path "$ROOT/engine/Cargo.toml"
echo "Engine built: $ROOT/engine/target/release/libwebengine.so"

#!/bin/sh
# Portable launcher: prepend the bundle's bin/ directory so the embedded engine
# finds the bundled ffmpeg/ffprobe before any system installation.
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
export PATH="$DIR/bin:$PATH"
export LD_LIBRARY_PATH="$DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export WEBENGINE_LIB="${WEBENGINE_LIB:-$DIR/lib/libwebengine.so}"
exec "$DIR/rust_browser" "$@"

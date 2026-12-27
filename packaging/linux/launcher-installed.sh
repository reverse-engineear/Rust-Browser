#!/bin/sh
# Launcher for both the AppDir (/AppDir/usr/bin/rust-browser) and an installed
# Debian package (/usr/bin/rust-browser). Resolves the payload relative to the
# prefix containing this script.
set -eu
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PREFIX=$(CDPATH= cd -- "$SELF_DIR/.." && pwd)
BASE="$PREFIX/lib/rust-browser"
if [ ! -x "$BASE/rust_browser" ]; then
  echo "rust-browser: payload not found at $BASE/rust_browser" >&2
  exit 1
fi
export PATH="$BASE/bin:$PATH"
export LD_LIBRARY_PATH="$BASE/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export WEBENGINE_LIB="${WEBENGINE_LIB:-$BASE/lib/libwebengine.so}"
exec "$BASE/rust_browser" "$@"

#!/usr/bin/env bash
# Local wrapper for the preinstalled Flutter SDK in this environment.
export FLUTTER_ROOT=/tmp/opencode/flutter_src
export FLUTTER_ALREADY_LOCKED=true
export FLUTTER_SUPPRESS_ANALYTICS=true
export CI=true
export PUB_CACHE=/root/.pub-cache
exec /tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart \
  /tmp/opencode/flutter_src/bin/cache/flutter_tools.snapshot "$@"

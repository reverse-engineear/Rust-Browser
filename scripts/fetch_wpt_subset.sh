#!/usr/bin/env bash
# Fetch a small upstream Web Platform Tests (WPT) subset for app/tool/wpt_runner.dart.
#
# Default mode clones a shallow, blob-filtered sparse checkout containing the
# shared testharness resources plus a few small test directories. A curl mode
# is also available for environments without git: it downloads the testharness
# files (and any explicit --files list) from raw.githubusercontent.com.
#
# This script only fetches files. It never runs the Dart runner or tests.
#
# Examples:
#   scripts/fetch_wpt_subset.sh
#   scripts/fetch_wpt_subset.sh --target /tmp/wpt-subset
#   scripts/fetch_wpt_subset.sh --dirs "resources dom/events css/css-syntax"
#   scripts/fetch_wpt_subset.sh --mode curl --files \
#     "dom/events/Event-constructors.html dom/nodes/getElementsByClassName-01.htm"
#   scripts/fetch_wpt_subset.sh --force --ref master
#
# Environment equivalents: WPT_TARGET, WPT_REPO, WPT_REF, WPT_DIRS, WPT_FILES,
# WPT_FORCE=1.
#
# After fetching, run from app/:
#   WEBENGINE_LIB=../engine/target/release/libwebengine.so \
#     dart run tool/wpt_runner.dart --wpt-dir /path/to/target \
#       --subset "dom/events" --timeout 10
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${WPT_TARGET:-$ROOT/testdata/wpt_upstream}"
REPO="${WPT_REPO:-https://github.com/web-platform-tests/wpt.git}"
RAW_BASE="${WPT_RAW_BASE:-https://raw.githubusercontent.com/web-platform-tests/wpt}"
REF="${WPT_REF:-master}"
DIRS="${WPT_DIRS:-resources dom/events css/css-syntax}"
FILES="${WPT_FILES:-}"
MODE="${WPT_FETCH_MODE:-git}"
FORCE="${WPT_FORCE:-0}"

usage() {
  cat <<'EOF'
Usage: scripts/fetch_wpt_subset.sh [options]

Options:
  --target <dir>    Destination directory (default: <repo>/testdata/wpt_upstream)
  --mode <git|curl> Fetch method (default: git)
  --dirs "<dirs>"   Space-separated sparse-checkout directories for git mode
                    (default: "resources dom/events css/css-syntax")
  --files "<files>" Space-separated extra relative file paths for curl mode
  --ref <branch>    Upstream branch/tag (default: master)
  --repo <url>      Upstream git repository URL
  --force           Replace an existing non-empty target directory
  --help            Show this help

Git mode performs a depth-1, blob-filtered sparse checkout, so only the
selected directories are materialized. Curl mode downloads the shared
testharness resources plus any --files paths from raw.githubusercontent.com.

This script does not run the WPT runner or any tests.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      [[ $# -ge 2 ]] || { echo "error: --target requires a value" >&2; exit 2; }
      TARGET="$2"; shift 2 ;;
    --target=*)
      TARGET="${1#*=}"; shift ;;
    --mode)
      [[ $# -ge 2 ]] || { echo "error: --mode requires a value" >&2; exit 2; }
      MODE="$2"; shift 2 ;;
    --mode=*)
      MODE="${1#*=}"; shift ;;
    --dirs)
      [[ $# -ge 2 ]] || { echo "error: --dirs requires a value" >&2; exit 2; }
      DIRS="$2"; shift 2 ;;
    --dirs=*)
      DIRS="${1#*=}"; shift ;;
    --files)
      [[ $# -ge 2 ]] || { echo "error: --files requires a value" >&2; exit 2; }
      FILES="$2"; shift 2 ;;
    --files=*)
      FILES="${1#*=}"; shift ;;
    --ref)
      [[ $# -ge 2 ]] || { echo "error: --ref requires a value" >&2; exit 2; }
      REF="$2"; shift 2 ;;
    --ref=*)
      REF="${1#*=}"; shift ;;
    --repo)
      [[ $# -ge 2 ]] || { echo "error: --repo requires a value" >&2; exit 2; }
      REPO="$2"; shift 2 ;;
    --repo=*)
      REPO="${1#*=}"; shift ;;
    --force)
      FORCE=1; shift ;;
    --help|-h)
      usage; exit 0 ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2 ;;
  esac
done

if [[ "$TARGET" != /* ]]; then
  TARGET="$PWD/$TARGET"
fi
if [[ "$TARGET" == "/" || "$TARGET" == "$HOME" ]]; then
  echo "error: refusing to use unsafe target: $TARGET" >&2
  exit 2
fi

if [[ -e "$TARGET" && -n "$(ls -A "$TARGET" 2>/dev/null || true)" ]]; then
  if [[ "$FORCE" != "1" ]]; then
    echo "error: target is not empty: $TARGET (pass --force to replace)" >&2
    exit 1
  fi
  rm -rf -- "$TARGET"
fi
mkdir -p "$TARGET"

case "$MODE" in
  git)
    if ! command -v git >/dev/null 2>&1; then
      echo "error: git not found; use --mode curl" >&2
      exit 1
    fi
    if [[ -e "$TARGET/.git" ]]; then
      rm -rf -- "$TARGET"
    fi
    mkdir -p "$TARGET"
    git clone --filter=blob:none --no-checkout --depth 1 \
      --branch "$REF" "$REPO" "$TARGET"
    git -C "$TARGET" sparse-checkout init --cone
    # shellcheck disable=SC2086
    git -C "$TARGET" sparse-checkout set $DIRS
    git -C "$TARGET" checkout --detach
    echo "Fetched WPT sparse checkout into $TARGET"
    echo "Dirs: $DIRS"
    ;;
  curl)
    if ! command -v curl >/dev/null 2>&1; then
      echo "error: curl not found; use --mode git" >&2
      exit 1
    fi
    default_files=(
      "resources/testharness.js"
      "resources/testharnessreport.js"
      "resources/testharness.css"
    )
    all_files=("${default_files[@]}")
    if [[ -n "$FILES" ]]; then
      read -r -a extra_files <<< "$FILES"
      all_files+=("${extra_files[@]}")
    fi
    for rel in "${all_files[@]}"; do
      rel="${rel#./}"
      if [[ -z "$rel" || "$rel" == /* || "$rel" == *".."* ]]; then
        echo "error: unsafe relative file path: $rel" >&2
        exit 2
      fi
      dest="$TARGET/$rel"
      mkdir -p "$(dirname "$dest")"
      url="$RAW_BASE/$REF/$rel"
      echo "curl $url"
      curl -fsSL "$url" -o "$dest"
    done
    echo "Fetched ${#all_files[@]} WPT file(s) into $TARGET"
    ;;
  *)
    echo "error: unsupported mode '$MODE' (expected git or curl)" >&2
    exit 2
    ;;
esac

echo "Next (from app/):"
echo "  WEBENGINE_LIB=../engine/target/release/libwebengine.so \\"
echo "    dart run tool/wpt_runner.dart --wpt-dir \"$TARGET\" --subset \"dom/events\""

#!/usr/bin/env bash
# Build/package Android release artifacts (APK and/or AAB) and copy them to
# dist/ with checksums. Does not require a device.
#
# Usage:
#   scripts/package_android.sh [--apk] [--aab] [--skip-build] [--dry-run]
#
# --aab builds the release App Bundle (Flutter `build appbundle` -> Gradle
# `bundleRelease`), default builds the release APK. Pass --apk --aab for both.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${DIST_DIR:-$ROOT/dist}"
DRY_RUN=0
SKIP_BUILD=0
BUILD_APK=0
BUILD_AAB=0
VERSION=""
FULL_VERSION=""

usage() {
  cat <<'EOF'
Usage: scripts/package_android.sh [options]

Options:
  --apk          Build/package the release APK (default if no artifact flag).
  --aab          Build/package the release AAB via bundleRelease
                 (Flutter `flutter build appbundle` invokes Gradle bundleRelease).
  --skip-build   Do not invoke Flutter/Gradle; package existing artifacts under
                 app/build/app/outputs/ if present.
  --dry-run      Print detected tools, FFmpeg check and commands without
                 running Gradle/Flutter or writing files (succeeds even if the
                 Android SDK/Gradle are missing).
  -h, --help     Show this help.

Environment:
  FFMPEG_ANDROID_DIR  Directory containing arm64-v8a FFmpeg libs/binaries
                      (e.g. arm64-v8a/ffmpeg, ffprobe, libavcodec.so,
                      libavformat.so, libavutil.so); absence is reported as an
                      actionable warning, not a hard failure.
  FLUTTER_BIN         Flutter executable to use (default: `flutter` in PATH,
                      then scripts/fl.sh if present).
  DIST_DIR            Output directory (default: <repo>/dist).

Outputs:
  dist/rust-browser-<version>-android-arm64-v8a.apk
  dist/rust-browser-<version>-android-arm64-v8a.aab
  dist/SHA256SUMS-android-arm64-v8a
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

warn() {
  echo "WARNING: $*" >&2
}

log() {
  echo "==> $*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apk)
      BUILD_APK=1
      shift
      ;;
    --aab)
      BUILD_AAB=1
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (use --help)"
      ;;
  esac
done

if [[ "$BUILD_APK" == "0" && "$BUILD_AAB" == "0" ]]; then
  BUILD_APK=1
fi

PUBSPEC="$ROOT/app/pubspec.yaml"
[[ -f "$PUBSPEC" ]] || die "pubspec.yaml not found: $PUBSPEC"
FULL_VERSION="$(sed -n 's/^version:[[:space:]]*\([^[:space:]#"]*\).*/\1/p' "$PUBSPEC" | head -n 1)"
[[ -n "$FULL_VERSION" ]] || die "Could not read version from $PUBSPEC"
VERSION="${FULL_VERSION%%+*}"
[[ -n "$VERSION" ]] || VERSION="$FULL_VERSION"

ABI="arm64-v8a"
APK_NAME="rust-browser-${VERSION}-android-${ABI}.apk"
AAB_NAME="rust-browser-${VERSION}-android-${ABI}.aab"
CHECKSUM_NAME="SHA256SUMS-android-${ABI}"

# ---------------------------------------------------------------------------
# FFmpeg arm64 availability check (always warn only, never fail)
# ---------------------------------------------------------------------------
check_ffmpeg_android() {
  local dir="${FFMPEG_ANDROID_DIR:-}"
  local found=""
  local jni="$ROOT/app/android/app/src/main/jniLibs/arm64-v8a"
  if [[ -n "$dir" ]]; then
    if [[ ! -d "$dir" ]]; then
      warn "FFMPEG_ANDROID_DIR=$dir does not exist. Set it to a directory containing arm64-v8a FFmpeg artifacts (ffmpeg/ffprobe executables and/or libavcodec.so/libavformat.so/libavutil.so/libffmpeg.so). See docs/packaging.md."
      return 0
    fi
    found="$(find "$dir" -maxdepth 5 -type f \
      \( -name 'libffmpeg.so' -o -name 'libavcodec.so' -o -name 'libavformat.so' -o -name 'libavutil.so' -o -name 'ffmpeg' -o -name 'ffprobe' \) \
      2>/dev/null | grep -E 'arm64-v8a|aarch64' | head -n 1 || true)"
    if [[ -n "$found" ]]; then
      log "FFmpeg Android arm64-v8a artifacts detected under FFMPEG_ANDROID_DIR: $found"
      case "$found" in
        */ffmpeg|*/ffprobe)
          log "Found an Android ffmpeg executable; ensure it is staged into the Android app assets/packaging and executable at runtime."
          ;;
        *)
          log "Found arm64-v8a FFmpeg shared libraries; ensure the app's FFmpeg integration loads them (the Rust engine invokes an ffmpeg executable)."
          ;;
      esac
      return 0
    fi
    warn "FFMPEG_ANDROID_DIR=$dir contains no arm64-v8a FFmpeg artifacts (looked for arm64-v8a/{ffmpeg,ffprobe,libffmpeg.so,libavcodec.so,libavformat.so,libavutil.so}). The app will build without bundled Android FFmpeg; supply arm64-v8a binaries/libs and wire them into the app."
    return 0
  fi

  if [[ -d "$jni" && -n "$(find "$jni" -maxdepth 2 -type f \( -name 'libffmpeg.so' -o -name 'libavcodec.so' -o -name 'ffmpeg' \) -print -quit 2>/dev/null || true)" ]]; then
    log "FFmpeg arm64-v8a artifact already present under app/android/app/src/main/jniLibs/arm64-v8a"
    return 0
  fi

  warn "FFmpeg for Android arm64-v8a not configured. Set FFMPEG_ANDROID_DIR=/path/to/ffmpeg-android/arm64-v8a (containing ffmpeg/ffprobe and/or libavcodec.so, libavformat.so, libavutil.so, libffmpeg.so) to bundle/verify it; otherwise the host ffmpeg is not usable on Android and media playback needs an Android FFmpeg build. See docs/packaging.md."
}

check_ffmpeg_android

# ---------------------------------------------------------------------------
# Tool discovery
# ---------------------------------------------------------------------------
FLUTTER_CMD=()
if [[ -n "${FLUTTER_BIN:-}" ]]; then
  [[ -x "$FLUTTER_BIN" ]] || die "FLUTTER_BIN is not executable: $FLUTTER_BIN"
  FLUTTER_CMD=("$FLUTTER_BIN")
elif command -v flutter >/dev/null 2>&1; then
  FLUTTER_CMD=("$(command -v flutter)")
elif [[ -x "$ROOT/scripts/fl.sh" ]]; then
  FLUTTER_CMD=("$ROOT/scripts/fl.sh")
fi

GRADLEW="$ROOT/app/android/gradlew"
HAS_GRADLEW=0
[[ -x "$GRADLEW" ]] && HAS_GRADLEW=1

SDK_CONFIGURED=0
if [[ -n "${ANDROID_HOME:-}" || -n "${ANDROID_SDK_ROOT:-}" ]]; then
  SDK_CONFIGURED=1
elif [[ -f "$ROOT/app/android/local.properties" ]] && grep -q '^sdk\.dir=' "$ROOT/app/android/local.properties"; then
  SDK_CONFIGURED=1
fi

used_tool=""
if [[ ${#FLUTTER_CMD[@]} -gt 0 ]]; then
  used_tool="flutter"
elif [[ "$HAS_GRADLEW" == "1" ]]; then
  used_tool="gradle"
fi

run_in_dir() {
  local dir="$1"
  shift
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[dry-run] (cd %q &&' "$dir"
    printf ' %q' "$@"
    printf ')\n'
    return 0
  fi
  (cd "$dir" && "$@")
}

build_apk() {
  if [[ "$SKIP_BUILD" == "1" ]]; then
    log "Skipping APK build (--skip-build); will package existing artifact"
    return 0
  fi
  if [[ ${#FLUTTER_CMD[@]} -gt 0 ]]; then
    log "Building release APK with Flutter: flutter build apk --release --no-pub"
    run_in_dir "$ROOT/app" "${FLUTTER_CMD[@]}" build apk --release --no-pub
  elif [[ "$HAS_GRADLEW" == "1" ]]; then
    log "Flutter not found; building release APK with Gradle: ./gradlew assembleRelease"
    run_in_dir "$ROOT/app/android" "$GRADLEW" assembleRelease
  else
    die "Cannot build APK: Flutter and app/android/gradlew are unavailable. Install Flutter + Android SDK, or use --skip-build with an existing APK."
  fi
}

build_aab() {
  if [[ "$SKIP_BUILD" == "1" ]]; then
    log "Skipping AAB build (--skip-build); will package existing artifact"
    return 0
  fi
  if [[ ${#FLUTTER_CMD[@]} -gt 0 ]]; then
    log "Building release AAB with Flutter (Gradle task bundleRelease): flutter build appbundle --release --no-pub"
    run_in_dir "$ROOT/app" "${FLUTTER_CMD[@]}" build appbundle --release --no-pub
  elif [[ "$HAS_GRADLEW" == "1" ]]; then
    log "Flutter not found; building release AAB with Gradle: ./gradlew bundleRelease"
    run_in_dir "$ROOT/app/android" "$GRADLEW" bundleRelease
  else
    die "Cannot build AAB: Flutter and app/android/gradlew are unavailable. Install Flutter + Android SDK, or use --skip-build with an existing AAB."
  fi
}

locate_apk() {
  local candidate
  for candidate in \
    "$ROOT/app/build/app/outputs/flutter-apk/app-release.apk" \
    "$ROOT/app/build/app/outputs/apk/release/app-release.apk"; do
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

locate_aab() {
  local candidate="$ROOT/app/build/app/outputs/bundle/release/app-release.aab"
  if [[ -f "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Dry run: print commands even when SDK/Gradle are missing
# ---------------------------------------------------------------------------
if [[ "$DRY_RUN" == "1" ]]; then
  echo "Dry run: no build or artifact staging will be performed."
  echo "Repository:      $ROOT"
  echo "Version:         $VERSION (pubspec: $FULL_VERSION)"
  echo "Target ABI:      $ABI"
  echo "Dist:            $DIST_DIR"
  echo "Flutter command: ${FLUTTER_CMD[*]:-<not found>}"
  echo "Gradle wrapper:  $GRADLEW (executable=$HAS_GRADLEW)"
  echo "Android SDK:     $(if [[ "$SDK_CONFIGURED" == "1" ]]; then echo configured; else echo 'not configured'; fi)"
  echo "FFMPEG_ANDROID_DIR: ${FFMPEG_ANDROID_DIR:-<unset>}"
  echo "Requested:       $(if [[ "$BUILD_APK" == "1" ]]; then printf 'APK '; fi)$(if [[ "$BUILD_AAB" == "1" ]]; then printf 'AAB'; fi)"
  if [[ "$SKIP_BUILD" == "1" ]]; then
    echo "Custom actions: --skip-build (would copy existing artifacts only)"
    echo "  APK source: app/build/app/outputs/flutter-apk/app-release.apk"
    echo "  AAB source: app/build/app/outputs/bundle/release/app-release.aab"
  elif [[ -z "$used_tool" || ("$SDK_CONFIGURED" == "0" && "$used_tool" == "gradle") ]]; then
    echo "Toolchain not fully detected; planned commands:"
    if [[ "$BUILD_APK" == "1" ]]; then
      echo "  (cd app && flutter build apk --release --no-pub)"
      echo "  # fallback: (cd app/android && ./gradlew assembleRelease)"
    fi
    if [[ "$BUILD_AAB" == "1" ]]; then
      echo "  (cd app && flutter build appbundle --release --no-pub)   # Gradle bundleRelease"
      echo "  # fallback: (cd app/android && ./gradlew bundleRelease)"
    fi
  else
    if [[ "$BUILD_APK" == "1" ]]; then
      if [[ ${#FLUTTER_CMD[@]} -gt 0 ]]; then
        echo "Planned APK:"
        run_in_dir "$ROOT/app" "${FLUTTER_CMD[@]}" build apk --release --no-pub
      else
        echo "Planned APK:"
        run_in_dir "$ROOT/app/android" "$GRADLEW" assembleRelease
      fi
    fi
    if [[ "$BUILD_AAB" == "1" ]]; then
      if [[ ${#FLUTTER_CMD[@]} -gt 0 ]]; then
        echo "Planned AAB:"
        run_in_dir "$ROOT/app" "${FLUTTER_CMD[@]}" build appbundle --release --no-pub
        echo "  (Flutter build appbundle invokes Gradle bundleRelease)"
      else
        echo "Planned AAB:"
        run_in_dir "$ROOT/app/android" "$GRADLEW" bundleRelease
      fi
    fi
  fi
  echo "Planned outputs:"
  [[ "$BUILD_APK" == "1" ]] && echo "  $DIST_DIR/$APK_NAME"
  [[ "$BUILD_AAB" == "1" ]] && echo "  $DIST_DIR/$AAB_NAME"
  echo "  $DIST_DIR/$CHECKSUM_NAME"
  exit 0
fi

# ---------------------------------------------------------------------------
# Real run
# ---------------------------------------------------------------------------
if [[ "$SKIP_BUILD" == "0" ]]; then
  if [[ ! -f "$ROOT/app/android/app/src/main/jniLibs/arm64-v8a/libwebengine.so" ]]; then
    warn "app/android/app/src/main/jniLibs/arm64-v8a/libwebengine.so is missing; build/stage the engine first with scripts/build_android.sh (the APK may fail to load the engine)."
  fi
  if [[ "$used_tool" == "gradle" && "$SDK_CONFIGURED" == "0" ]]; then
    die "Gradle fallback selected but no Android SDK is configured (set ANDROID_HOME/ANDROID_SDK_ROOT or app/android/local.properties sdk.dir)."
  fi
  if [[ -z "$used_tool" ]]; then
    die "Neither Flutter nor app/android/gradlew is available. Install Flutter + Android SDK, or use --skip-build with an existing artifact."
  fi
fi

if [[ "$BUILD_APK" == "1" ]]; then
  build_apk
fi
if [[ "$BUILD_AAB" == "1" ]]; then
  build_aab
fi

APK_SRC=""
AAB_SRC=""
if [[ "$BUILD_APK" == "1" ]]; then
  if ! APK_SRC="$(locate_apk)"; then
    die "Release APK not found under app/build/app/outputs/. Expected flutter-apk/app-release.apk or apk/release/app-release.apk. Check the build output above."
  fi
fi
if [[ "$BUILD_AAB" == "1" ]]; then
  if ! AAB_SRC="$(locate_aab)"; then
    die "Release AAB not found at app/build/app/outputs/bundle/release/app-release.aab. Check the build output above."
  fi
fi

mkdir -p "$DIST_DIR"
PRODUCED=()
if [[ -n "$APK_SRC" ]]; then
  cp -f "$APK_SRC" "$DIST_DIR/$APK_NAME"
  PRODUCED+=("$APK_NAME")
  log "APK: $DIST_DIR/$APK_NAME (from $APK_SRC)"
fi
if [[ -n "$AAB_SRC" ]]; then
  cp -f "$AAB_SRC" "$DIST_DIR/$AAB_NAME"
  PRODUCED+=("$AAB_NAME")
  log "AAB: $DIST_DIR/$AAB_NAME (from $AAB_SRC)"
fi

if command -v sha256sum >/dev/null 2>&1; then
  (
    cd "$DIST_DIR"
    shopt -s nullglob
    files=()
    for f in "rust-browser-${VERSION}-android-${ABI}.apk" "rust-browser-${VERSION}-android-${ABI}.aab"; do
      [[ -f "$f" ]] && files+=("$f")
    done
    if [[ ${#files[@]} -gt 0 ]]; then
      sha256sum "${files[@]}" > "$CHECKSUM_NAME"
    fi
  )
  if [[ -f "$DIST_DIR/$CHECKSUM_NAME" ]]; then
    log "Checksums: $DIST_DIR/$CHECKSUM_NAME"
  fi
else
  warn "sha256sum not found; skipping checksum generation"
fi

log "Done. Android artifact(s) are in $DIST_DIR"

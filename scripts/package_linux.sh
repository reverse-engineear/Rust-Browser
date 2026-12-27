#!/usr/bin/env bash
# Package a built Flutter Linux release bundle into portable tar.gz, AppDir
# (optionally AppImage), and Debian .deb artifacts under dist/.
#
# Usage:
#   scripts/package_linux.sh [--dry-run] [--bundle DIR] [BUNDLE_DIR]
#
# Environment:
#   BUNDLE_FFMPEG=0   Skip copying system ffmpeg/ffprobe into bundles.
#   DIST_DIR=...      Override output directory (default: <repo>/dist).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${DIST_DIR:-$ROOT/dist}"
PACKAGING_DIR="$ROOT/packaging/linux"
DRY_RUN=0
BUNDLE_ARG=""
TMP_DIR=""

usage() {
  cat <<'EOF'
Usage: scripts/package_linux.sh [options] [BUNDLE_DIR]

Package a Flutter Linux release bundle into:
  dist/rust-browser-<version>-linux-<arch>-portable.tar.gz
  dist/rust-browser-<version>-linux-<arch>.AppDir/   (ready for appimagetool)
  dist/rust-browser-<version>-linux-<arch>.AppImage   (only if appimagetool exists)
  dist/rust-browser_<version>_<deb-arch>.deb          (if dpkg-deb exists)
  dist/rust-browser_<version>_<deb-arch>.deb-tree/    (only if dpkg-deb is absent)
  dist/SHA256SUMS-linux-<arch>                        (if sha256sum exists)

Options:
  --bundle DIR   Path to bundle directory or its rust_browser executable.
                 Default: first app/build/linux/*/release/bundle/rust_browser.
  --dry-run      Print detected paths/commands without writing artifacts.
  -h, --help     Show this help.

Environment:
  BUNDLE_FFMPEG=0  Do not copy ffmpeg/ffprobe from PATH into the bundles.
  DIST_DIR=DIR     Output directory (default: <repo>/dist).

Architecture (x64 / arm64) is detected from the rust_browser ELF header.
Version is read from app/pubspec.yaml (upstream part before "+build").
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

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --bundle)
      [[ $# -ge 2 ]] || die "--bundle requires a path"
      BUNDLE_ARG="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        [[ -z "$BUNDLE_ARG" ]] || die "Only one bundle path may be specified"
        BUNDLE_ARG="$1"
        shift
      done
      ;;
    -*)
      die "Unknown option: $1 (use --help)"
      ;;
    *)
      [[ -z "$BUNDLE_ARG" ]] || die "Only one bundle path may be specified"
      BUNDLE_ARG="$1"
      shift
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Locate and validate the built bundle
# ---------------------------------------------------------------------------
if [[ -z "$BUNDLE_ARG" ]]; then
  CANDIDATES=()
  if [[ -d "$ROOT/app/build/linux" ]]; then
    CANDIDATE_LIST="$(find "$ROOT/app/build/linux" -path '*/release/bundle/rust_browser' -type f 2>/dev/null | sort || true)"
    while IFS= read -r candidate; do
      [[ -n "$candidate" ]] && CANDIDATES+=("$candidate")
    done <<< "$CANDIDATE_LIST"
  fi
  [[ ${#CANDIDATES[@]} -gt 0 ]] || die "No built Linux bundle found under app/build/linux/*/release/bundle/rust_browser. Build with: cd app && flutter build linux --release"
  BUNDLE_BIN="${CANDIDATES[0]}"
else
  if [[ -d "$BUNDLE_ARG" ]]; then
    BUNDLE_BIN="$BUNDLE_ARG/rust_browser"
  else
    BUNDLE_BIN="$BUNDLE_ARG"
  fi
fi

[[ -f "$BUNDLE_BIN" ]] || die "Bundle binary not found: $BUNDLE_BIN"
BUNDLE_DIR="$(cd "$(dirname "$BUNDLE_BIN")" && pwd)"
BUNDLE_BIN="$BUNDLE_DIR/$(basename "$BUNDLE_BIN")"
[[ -f "$BUNDLE_BIN" ]] || die "Bundle binary not found: $BUNDLE_BIN"
[[ -d "$BUNDLE_DIR/lib" ]] || die "Bundle is missing lib/ directory: $BUNDLE_DIR/lib"
[[ -d "$BUNDLE_DIR/data" ]] || die "Bundle is missing data/ directory: $BUNDLE_DIR/data"

# ---------------------------------------------------------------------------
# Version from app/pubspec.yaml
# ---------------------------------------------------------------------------
PUBSPEC="$ROOT/app/pubspec.yaml"
[[ -f "$PUBSPEC" ]] || die "pubspec.yaml not found: $PUBSPEC"
FULL_VERSION="$(sed -n 's/^version:[[:space:]]*\([^[:space:]#"]*\).*/\1/p' "$PUBSPEC" | head -n 1)"
[[ -n "$FULL_VERSION" ]] || die "Could not read version from $PUBSPEC"
VERSION="${FULL_VERSION%%+*}"
[[ -n "$VERSION" ]] || VERSION="$FULL_VERSION"

# ---------------------------------------------------------------------------
# ELF architecture detection
# ---------------------------------------------------------------------------
elf_machine_hex() {
  od -An -tx1 -j18 -N2 "$1" 2>/dev/null | tr -d ' \n'
}

elf_magic_hex() {
  od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n'
}

PACKAGE_ARCH=""
DEB_ARCH=""
APPIMAGE_ARCH=""
ELF_MACHINE="$(elf_machine_hex "$BUNDLE_BIN")"
if [[ "$(elf_magic_hex "$BUNDLE_BIN")" != "7f454c46" ]]; then
  die "Not an ELF executable: $BUNDLE_BIN"
fi
case "$ELF_MACHINE" in
  3e00)
    PACKAGE_ARCH="x64"
    DEB_ARCH="amd64"
    APPIMAGE_ARCH="x86_64"
    ;;
  b700)
    PACKAGE_ARCH="arm64"
    DEB_ARCH="arm64"
    APPIMAGE_ARCH="aarch64"
    ;;
  *)
    case "$BUNDLE_DIR" in
      *arm64*|*aarch64*)
        PACKAGE_ARCH="arm64"; DEB_ARCH="arm64"; APPIMAGE_ARCH="aarch64"
        ;;
      *x64*|*x86_64*|*amd64*)
        PACKAGE_ARCH="x64"; DEB_ARCH="amd64"; APPIMAGE_ARCH="x86_64"
        ;;
      *)
        die "Unsupported ELF machine '$ELF_MACHINE' (only x86_64/x64 and aarch64/arm64 are supported)"
        ;;
    esac
    ;;
esac

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------
find_engine_lib() {
  local candidate machine bytes
  for candidate in \
    "$BUNDLE_DIR/lib/libwebengine.so" \
    "$ROOT/app/build/linux/${PACKAGE_ARCH}/release/bundle/lib/libwebengine.so" \
    "$ROOT/engine/target/release/libwebengine.so"; do
    [[ -f "$candidate" ]] || continue
    if [[ "$(elf_magic_hex "$candidate")" != "7f454c46" ]]; then
      continue
    fi
    machine="$(elf_machine_hex "$candidate")"
    bytes="$machine"
    if [[ "$bytes" != "$ELF_MACHINE" ]]; then
      warn "Skipping $candidate: ELF machine $bytes does not match rust_browser ($ELF_MACHINE)"
      continue
    fi
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
}

ensure_engine_lib() {
  local dest_dir="$1"
  local existing="$dest_dir/libwebengine.so"
  local source
  if [[ -f "$existing" ]]; then
    if [[ "$(elf_machine_hex "$existing")" != "$ELF_MACHINE" ]]; then
      die "Existing $existing has wrong ELF machine (expected $ELF_MACHINE)"
    fi
    return 0
  fi
  if ! source="$(find_engine_lib)"; then
    die "libwebengine.so is missing from $dest_dir and no matching-architecture copy was found. Stage it with: cp engine/target/release/libwebengine.so <bundle>/lib/ (ensure target matches ${PACKAGE_ARCH})"
  fi
  cp -L "$source" "$existing"
  chmod 755 "$existing"
  log "Staged libwebengine.so from $source"
}

copy_ffmpeg() {
  local target_bin="$1"
  local tool source
  if [[ "${BUNDLE_FFMPEG:-1}" == "0" ]]; then
    log "FFmpeg bundling skipped (BUNDLE_FFMPEG=0)"
    return 0
  fi
  mkdir -p "$target_bin"
  for tool in ffmpeg ffprobe; do
    if source="$(command -v "$tool" 2>/dev/null || true)" && [[ -n "$source" ]]; then
      cp -L "$source" "$target_bin/$tool"
      chmod 755 "$target_bin/$tool"
      log "Bundled $tool from $source"
    else
      warn "$tool not found on PATH; this bundle will rely on a system ffmpeg/ffprobe"
    fi
  done
}

copy_desktop_and_icon() {
  local applications_dir="$1"
  local icons_dir="$2"
  local docs_dir="$3"
  local root_dir="$4"
  mkdir -p "$applications_dir" "$icons_dir" "$docs_dir"
  cp "$PACKAGING_DIR/rust-browser.desktop" "$applications_dir/rust-browser.desktop"
  cp "$PACKAGING_DIR/rust-browser.svg" "$icons_dir/rust-browser.svg"
  cp "$PACKAGING_DIR/FFMPEG_NOTICE.txt" "$docs_dir/FFMPEG_NOTICE.txt"
  if [[ -n "$root_dir" ]]; then
    cp "$PACKAGING_DIR/rust-browser.desktop" "$root_dir/rust-browser.desktop"
    cp "$PACKAGING_DIR/rust-browser.svg" "$root_dir/rust-browser.svg"
    cp "$PACKAGING_DIR/FFMPEG_NOTICE.txt" "$root_dir/FFMPEG_NOTICE.txt"
  fi
}

PORTABLE_NAME="rust-browser-${VERSION}-linux-${PACKAGE_ARCH}"
TAR_NAME="${PORTABLE_NAME}-portable.tar.gz"
APPDIR_NAME="rust-browser-${VERSION}-linux-${PACKAGE_ARCH}.AppDir"
APPIMAGE_NAME="rust-browser-${VERSION}-linux-${PACKAGE_ARCH}.AppImage"
DEB_NAME="rust-browser_${VERSION}_${DEB_ARCH}.deb"
DEB_TREE_NAME="rust-browser_${VERSION}_${DEB_ARCH}.deb-tree"
CHECKSUM_NAME="SHA256SUMS-linux-${PACKAGE_ARCH}"

# ---------------------------------------------------------------------------
# Dry run
# ---------------------------------------------------------------------------
if [[ "$DRY_RUN" == "1" ]]; then
  echo "Dry run: no artifacts will be written."
  echo "Repository:   $ROOT"
  echo "Bundle:       $BUNDLE_DIR"
  echo "Binary:       $BUNDLE_BIN"
  echo "Version:      $VERSION (pubspec: $FULL_VERSION)"
  echo "Arch:         package=$PACKAGE_ARCH deb=$DEB_ARCH appimage=$APPIMAGE_ARCH"
  echo "Dist:         $DIST_DIR"
  if [[ -f "$BUNDLE_DIR/lib/libwebengine.so" ]]; then
    echo "libwebengine: $BUNDLE_DIR/lib/libwebengine.so"
  elif source="$(find_engine_lib 2>/dev/null)"; then
    echo "libwebengine: would stage from $source"
  else
    echo "libwebengine: MISSING (actual run would fail until staged)"
  fi
  if [[ "${BUNDLE_FFMPEG:-1}" == "0" ]]; then
    echo "FFmpeg:       skipped (BUNDLE_FFMPEG=0)"
  else
    for tool in ffmpeg ffprobe; do
      src="$(command -v "$tool" 2>/dev/null || true)"
      echo "FFmpeg $tool:  ${src:-NOT FOUND (would warn and rely on system PATH)}"
    done
  fi
  echo "Plan:"
  echo "  stage portable bundle: $PORTABLE_NAME/"
  echo "  tar -czf $DIST_DIR/$TAR_NAME"
  echo "  stage AppDir: $APPDIR_NAME/{AppRun,rust-browser.desktop,rust-browser.svg,usr/bin,usr/lib,usr/share}"
  if command -v appimagetool >/dev/null 2>&1; then
    echo "  ARCH=$APPIMAGE_ARCH appimagetool <AppDir> $DIST_DIR/$APPIMAGE_NAME"
  else
    echo "  appimagetool not found: skip AppImage, keep $APPDIR_NAME ready-to-package"
  fi
  if command -v dpkg-deb >/dev/null 2>&1; then
    echo "  dpkg-deb --build <deb-root> $DIST_DIR/$DEB_NAME"
  else
    echo "  dpkg-deb not found: skip .deb build, keep $DEB_TREE_NAME/ metadata tree"
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    echo "  sha256sum <artifacts> > $DIST_DIR/$CHECKSUM_NAME"
  else
    echo "  sha256sum not found: skip checksum file"
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# Stage everything in a temporary directory; publish to dist/ at the end.
# ---------------------------------------------------------------------------
mkdir -p "$DIST_DIR"
TMP_ROOT="${TMPDIR:-/tmp}"
mkdir -p "$TMP_ROOT"
TMP_DIR="$(mktemp -d "$TMP_ROOT/rust-browser-linux.XXXXXX")"
ARTIFACTS=()

# 1. Portable tar.gz tree ---------------------------------------------------
log "Staging portable bundle"
STAGE_DIR="$TMP_DIR/stage"
PORTABLE_DIR="$STAGE_DIR/$PORTABLE_NAME"
mkdir -p "$PORTABLE_DIR"
cp -a "$BUNDLE_DIR/." "$PORTABLE_DIR/"
ensure_engine_lib "$PORTABLE_DIR/lib"
mkdir -p "$PORTABLE_DIR/bin"
copy_ffmpeg "$PORTABLE_DIR/bin"
cp "$PACKAGING_DIR/launcher-portable.sh" "$PORTABLE_DIR/rust-browser"
chmod 755 "$PORTABLE_DIR/rust-browser"
copy_desktop_and_icon \
  "$PORTABLE_DIR/share/applications" \
  "$PORTABLE_DIR/share/icons/hicolor/scalable/apps" \
  "$PORTABLE_DIR/share/doc/rust-browser" \
  "$PORTABLE_DIR"
tar -czf "$TMP_DIR/$TAR_NAME" -C "$STAGE_DIR" "$PORTABLE_NAME"
cp "$TMP_DIR/$TAR_NAME" "$DIST_DIR/$TAR_NAME"
ARTIFACTS+=("$TAR_NAME")
log "Portable archive: $DIST_DIR/$TAR_NAME"

# 2. AppDir (+ optional AppImage) ------------------------------------------
log "Staging AppDir"
APPDIR_STAGE="$TMP_DIR/AppDir"
mkdir -p \
  "$APPDIR_STAGE/usr/bin" \
  "$APPDIR_STAGE/usr/lib/rust-browser/lib" \
  "$APPDIR_STAGE/usr/share/applications" \
  "$APPDIR_STAGE/usr/share/icons/hicolor/scalable/apps" \
  "$APPDIR_STAGE/usr/share/doc/rust-browser"
cp -a "$BUNDLE_DIR/." "$APPDIR_STAGE/usr/lib/rust-browser/"
ensure_engine_lib "$APPDIR_STAGE/usr/lib/rust-browser/lib"
mkdir -p "$APPDIR_STAGE/usr/lib/rust-browser/bin"
copy_ffmpeg "$APPDIR_STAGE/usr/lib/rust-browser/bin"
cp "$PACKAGING_DIR/launcher-installed.sh" "$APPDIR_STAGE/usr/bin/rust-browser"
chmod 755 "$APPDIR_STAGE/usr/bin/rust-browser"
cp "$PACKAGING_DIR/AppRun" "$APPDIR_STAGE/AppRun"
chmod 755 "$APPDIR_STAGE/AppRun"
copy_desktop_and_icon \
  "$APPDIR_STAGE/usr/share/applications" \
  "$APPDIR_STAGE/usr/share/icons/hicolor/scalable/apps" \
  "$APPDIR_STAGE/usr/share/doc/rust-browser" \
  "$APPDIR_STAGE"
cp "$PACKAGING_DIR/rust-browser.svg" "$APPDIR_STAGE/.DirIcon"

rm -rf "$DIST_DIR/$APPDIR_NAME"
cp -a "$APPDIR_STAGE" "$DIST_DIR/$APPDIR_NAME"
log "AppDir: $DIST_DIR/$APPDIR_NAME"

if command -v appimagetool >/dev/null 2>&1; then
  log "Building AppImage with appimagetool"
  if ARCH="$APPIMAGE_ARCH" appimagetool "$APPDIR_STAGE" "$TMP_DIR/$APPIMAGE_NAME" >"$TMP_DIR/appimagetool.log" 2>&1; then
    cp "$TMP_DIR/$APPIMAGE_NAME" "$DIST_DIR/$APPIMAGE_NAME"
    ARTIFACTS+=("$APPIMAGE_NAME")
    log "AppImage: $DIST_DIR/$APPIMAGE_NAME"
  else
    warn "appimagetool failed; keeping ready-to-package AppDir only. Log:"
    sed 's/^/  /' "$TMP_DIR/appimagetool.log" >&2 || true
  fi
else
  log "appimagetool not found; skipping AppImage (AppDir left ready-to-package)"
fi

# 3. Debian .deb (or metadata tree when dpkg-deb is missing) ----------------
log "Staging Debian package tree"
DEB_ROOT="$TMP_DIR/debroot"
mkdir -p \
  "$DEB_ROOT/DEBIAN" \
  "$DEB_ROOT/usr/bin" \
  "$DEB_ROOT/usr/lib/rust-browser/lib" \
  "$DEB_ROOT/usr/share/applications" \
  "$DEB_ROOT/usr/share/icons/hicolor/scalable/apps" \
  "$DEB_ROOT/usr/share/doc/rust-browser"
cp -a "$BUNDLE_DIR/." "$DEB_ROOT/usr/lib/rust-browser/"
ensure_engine_lib "$DEB_ROOT/usr/lib/rust-browser/lib"
mkdir -p "$DEB_ROOT/usr/lib/rust-browser/bin"
copy_ffmpeg "$DEB_ROOT/usr/lib/rust-browser/bin"
cp "$PACKAGING_DIR/launcher-installed.sh" "$DEB_ROOT/usr/bin/rust-browser"
chmod 755 "$DEB_ROOT/usr/bin/rust-browser"
copy_desktop_and_icon \
  "$DEB_ROOT/usr/share/applications" \
  "$DEB_ROOT/usr/share/icons/hicolor/scalable/apps" \
  "$DEB_ROOT/usr/share/doc/rust-browser" \
  ""
cp "$PACKAGING_DIR/copyright" "$DEB_ROOT/usr/share/doc/rust-browser/copyright"
chmod 644 "$DEB_ROOT/usr/share/doc/rust-browser/copyright"

INSTALLED_SIZE="$(du -sk "$DEB_ROOT/usr" | awk '{print $1}')"
sed \
  -e "s/@VERSION@/${VERSION}/g" \
  -e "s/@ARCH@/${DEB_ARCH}/g" \
  -e "s/@INSTALLED_SIZE@/${INSTALLED_SIZE}/g" \
  "$PACKAGING_DIR/control.in" > "$DEB_ROOT/DEBIAN/control"
chmod 644 "$DEB_ROOT/DEBIAN/control"
chmod 755 "$DEB_ROOT/DEBIAN"
(
  cd "$DEB_ROOT"
  find usr -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum > DEBIAN/md5sums
)
chmod 644 "$DEB_ROOT/DEBIAN/md5sums"

if command -v dpkg-deb >/dev/null 2>&1; then
  if dpkg-deb --build "$DEB_ROOT" "$TMP_DIR/$DEB_NAME" >"$TMP_DIR/dpkg-deb.log" 2>&1; then
    cp "$TMP_DIR/$DEB_NAME" "$DIST_DIR/$DEB_NAME"
    ARTIFACTS+=("$DEB_NAME")
    log "Debian package: $DIST_DIR/$DEB_NAME"
  else
    warn "dpkg-deb --build failed; keeping metadata/payload tree at $DIST_DIR/$DEB_TREE_NAME"
    sed 's/^/  /' "$TMP_DIR/dpkg-deb.log" >&2 || true
    rm -rf "$DIST_DIR/$DEB_TREE_NAME"
    cp -a "$DEB_ROOT" "$DIST_DIR/$DEB_TREE_NAME"
  fi
else
  log "dpkg-deb not found; skipping .deb build (metadata/payload tree left at $DIST_DIR/$DEB_TREE_NAME)"
  rm -rf "$DIST_DIR/$DEB_TREE_NAME"
  cp -a "$DEB_ROOT" "$DIST_DIR/$DEB_TREE_NAME"
fi

# 4. Checksums --------------------------------------------------------------
if command -v sha256sum >/dev/null 2>&1; then
  (
    cd "$DIST_DIR"
    sha256sum "${ARTIFACTS[@]}" > "$CHECKSUM_NAME"
  )
  log "Checksums: $DIST_DIR/$CHECKSUM_NAME"
else
  warn "sha256sum not found; skipping checksum generation"
fi

log "Done. Artifacts are in $DIST_DIR"

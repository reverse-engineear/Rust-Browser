#!/usr/bin/env bash
# Static consistency checks for the native rust_browser/cdm platform CDM plugins.
# Verifies file presence, channel name/version, method/event coverage,
# registration wiring and key security markers across Dart, Android Kotlin,
# Windows C++ and Linux C++. Exits non-zero on any mismatch.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ERRORS=0
CHECKS=0

fail() {
  echo "FAIL: $*" >&2
  ERRORS=$((ERRORS + 1))
}

ok() {
  CHECKS=$((CHECKS + 1))
}

check_file() {
  local path="$1"
  if [[ ! -s "$path" ]]; then
    fail "missing or empty file: ${path#$ROOT/}"
  else
    ok
  fi
}

check_contains() {
  local path="$1"
  local needle="$2"
  local label="$3"
  if [[ ! -f "$path" ]]; then
    fail "missing file for $label: ${path#$ROOT/}"
    return
  fi
  if grep -qF -- "$needle" "$path"; then
    ok
  else
    fail "$label: '${needle}' not found in ${path#$ROOT/}"
  fi
}

check_absent() {
  local path="$1"
  local needle="$2"
  local label="$3"
  if [[ -f "$path" ]] && grep -qF -- "$needle" "$path"; then
    fail "$label: forbidden '${needle}' found in ${path#$ROOT/}"
  else
    ok
  fi
}

check_token_any() {
  local label="$1"
  local token="$2"
  shift 2
  local found=0
  local path
  for path in "$@"; do
    if [[ -f "$path" ]] && grep -qE "(^|[^A-Za-z0-9_])${token}([^A-Za-z0-9_]|$)" "$path"; then
      found=1
      break
    fi
  done
  if [[ "$found" -eq 1 ]]; then
    ok
  else
    local files=""
    local f
    for f in "$@"; do
      files+=" ${f#$ROOT/}"
    done
    fail "$label: token '$token' not found in:$files"
  fi
}

DART="$ROOT/app/lib/media/native_cdm_channel.dart"
PLATFORM_DART="$ROOT/app/lib/media/platform_cdm.dart"
TEST="$ROOT/app/test/native_cdm_channel_test.dart"

ANDROID_ACTIVITY="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/MainActivity.kt"
ANDROID_PLUGIN="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/CdmPlugin.kt"
ANDROID_CONTROLLER="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/MediaDrmCdmController.kt"

WIN_H="$ROOT/app/windows/runner/cdm_plugin.h"
WIN_CPP="$ROOT/app/windows/runner/cdm_plugin.cpp"
WIN_WINDOW_H="$ROOT/app/windows/runner/flutter_window.h"
WIN_WINDOW_CPP="$ROOT/app/windows/runner/flutter_window.cpp"
WIN_CMAKE="$ROOT/app/windows/runner/CMakeLists.txt"

LINUX_H="$ROOT/app/linux/runner/cdm_plugin.h"
LINUX_CC="$ROOT/app/linux/runner/cdm_plugin.cc"
LINUX_APP="$ROOT/app/linux/runner/my_application.cc"
LINUX_CMAKE="$ROOT/app/linux/runner/CMakeLists.txt"

DOC="$ROOT/docs/native_cdm.md"

for f in \
  "$DART" "$PLATFORM_DART" "$TEST" \
  "$ANDROID_ACTIVITY" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER" \
  "$WIN_H" "$WIN_CPP" "$WIN_WINDOW_H" "$WIN_WINDOW_CPP" "$WIN_CMAKE" \
  "$LINUX_H" "$LINUX_CC" "$LINUX_APP" "$LINUX_CMAKE" \
  "$DOC"; do
  check_file "$f"
done

METHODS=(
  probeCapabilities
  createSession
  openSession
  generateRequest
  updateLicense
  getKeyStatus
  closeSession
  release
)

# Dart contract must mention every method, the channel name, event name and
# normalization/fallback types.
for token in "${METHODS[@]}"; do
  check_token_any "dart contract" "$token" "$DART"
done
check_contains "$DART" "rust_browser/cdm" "dart channel name"
check_contains "$DART" "kNativeCdmProtocolVersion = 1" "dart protocol version"
check_contains "$DART" "cdmEvents" "dart event method"
check_contains "$DART" "MissingPluginException" "dart missing plugin fallback"
check_contains "$DART" "class NativeCdmChannel" "dart channel class"
check_contains "$DART" "class NativeCdmCapabilities" "dart capabilities model"
check_contains "$DART" "class NativeCdmSession" "dart session model"
check_contains "$DART" "class NativeCdmKeyRequest" "dart key request model"
check_contains "$DART" "class NativeCdmLicenseResult" "dart license result model"
check_contains "$DART" "class NativeCdmKeyStatus" "dart key status model"
check_contains "$DART" "class NativeCdmEvent" "dart event model"
check_contains "$DART" "class NativeCdmException" "dart exception model"

# Platform adapter integration and existing fallback adapter preserved.
check_contains "$PLATFORM_DART" "NativeCdmChannel" "platform_cdm native channel import"
check_contains "$PLATFORM_DART" "nativeProbe" "platform_cdm native probe integration"
check_contains "$PLATFORM_DART" "probeNativeCapabilities" "platform_cdm native probe method"
check_contains "$PLATFORM_DART" "describeAllNative" "platform_cdm native describe"
check_contains "$PLATFORM_DART" "selectNative" "platform_cdm native selection"
check_contains "$PLATFORM_DART" "class NativePlatformCdmAdapter" "native adapter class"
check_contains "$PLATFORM_DART" "class ExternalKeyCdmAdapter" "external-key adapter preserved"
check_contains "$PLATFORM_DART" "class NoPlatformCdmAdapter" "no-platform adapter preserved"
for token in createSession openSession generateRequest updateLicense getKeyStatus closeSession release; do
  check_token_any "native adapter session op" "$token" "$PLATFORM_DART"
done

# Android implementation and registration.
for token in "${METHODS[@]}"; do
  check_token_any "android native" "$token" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER"
done
check_contains "$ANDROID_PLUGIN" "rust_browser/cdm" "android channel name"
check_contains "$ANDROID_PLUGIN" "PROTOCOL_VERSION = 1" "android protocol version"
check_contains "$ANDROID_PLUGIN" "cdmEvents" "android event method"
check_contains "$ANDROID_ACTIVITY" "CdmPlugin.register" "android plugin registration"
check_contains "$ANDROID_ACTIVITY" "WebViewPlugin.register" "android existing webview registration kept"
check_contains "$ANDROID_CONTROLLER" "MediaDrm" "android MediaDrm usage"
check_contains "$ANDROID_CONTROLLER" "isCryptoSchemeSupported" "android scheme probe"
check_contains "$ANDROID_CONTROLLER" "getKeyRequest" "android key request"
check_contains "$ANDROID_CONTROLLER" "provideKeyResponse" "android license update"
check_contains "$ANDROID_CONTROLLER" "queryKeyStatus" "android key status"
check_contains "$ANDROID_CONTROLLER" "openSession" "android open session"
check_contains "$ANDROID_CONTROLLER" "closeSession" "android close session"
check_contains "$ANDROID_CONTROLLER" "WIDEVINE_UUID" "android widevine UUID"
check_contains "$ANDROID_CONTROLLER" "PLAYREADY_UUID" "android playready UUID"
check_contains "$ANDROID_CONTROLLER" "CLEARKEY_UUID" "android clearkey UUID"
check_contains "$ANDROID_CONTROLLER" "SecurityException" "android security error mapping"
check_absent "$ANDROID_CONTROLLER" "java.io.File" "android no file access"
check_absent "$ANDROID_CONTROLLER" "FileInputStream" "android no file input stream"
check_absent "$ANDROID_PLUGIN" "java.io.File" "android plugin no file access"

# Windows implementation and registration.
for token in "${METHODS[@]}"; do
  check_token_any "windows native" "$token" "$WIN_CPP"
done
check_contains "$WIN_CPP" "rust_browser/cdm" "windows channel name"
check_contains "$WIN_CPP" "kProtocolVersion = 1" "windows protocol version"
check_contains "$WIN_CPP" "cdmEvents" "windows event method"
check_contains "$WIN_CPP" "__has_include(<mfcontentdecryptionmodule.h>)" "windows SDK header guard"
check_contains "$WIN_CPP" "RUST_BROWSER_HAS_MF_CDM" "windows SDK feature macro"
check_contains "$WIN_CPP" "IMFContentDecryptionModule" "windows MF CDM interface"
check_contains "$WIN_CPP" "IMFContentDecryptionModuleSession" "windows MF CDM session"
check_contains "$WIN_CPP" "RegOpenKeyExW" "windows registry runtime probe"
check_contains "$WIN_CPP" "LoadLibraryW" "windows runtime loader probe"
check_contains "$WIN_CPP" "ffmpeg_external_keys" "windows fallback signal"
check_contains "$WIN_H" "class CdmPlugin" "windows plugin header"
check_contains "$WIN_WINDOW_H" "CdmPlugin" "windows window plugin member"
check_contains "$WIN_WINDOW_CPP" "CdmPlugin" "windows plugin construction"
check_contains "$WIN_WINDOW_CPP" "cdm_plugin_->Initialize" "windows plugin initialize"
check_contains "$WIN_WINDOW_CPP" "cdm_plugin_->Dispose" "windows plugin dispose"
check_contains "$WIN_CMAKE" "cdm_plugin.cpp" "windows CMake source"
check_contains "$WIN_CMAKE" "mfplat.lib" "windows Media Foundation link library"

# Linux implementation and registration.
for token in "${METHODS[@]}"; do
  check_token_any "linux native" "$token" "$LINUX_CC"
done
check_contains "$LINUX_CC" "rust_browser/cdm" "linux channel name"
check_contains "$LINUX_CC" "kProtocolVersion = 1" "linux protocol version"
check_contains "$LINUX_CC" "cdmEvents" "linux event method"
check_contains "$LINUX_CC" "dlopen" "linux dynamic library probing"
check_contains "$LINUX_CC" "libgstreamer-1.0.so.0" "linux GStreamer library name"
check_contains "$LINUX_CC" "libavcodec" "linux FFmpeg libavcodec probe"
check_contains "$LINUX_CC" "gst-launch-1.0" "linux gst-launch probe"
check_contains "$LINUX_CC" "UNSUPPORTED" "linux unsupported session error"
check_contains "$LINUX_CC" "ffmpeg_external_keys" "linux FFmpeg fallback signal"
check_contains "$LINUX_H" "cdm_plugin_new" "linux plugin header"
check_contains "$LINUX_APP" "cdm_plugin_new" "linux plugin registration"
check_contains "$LINUX_APP" "cdm_plugin_dispose" "linux plugin disposal"
check_contains "$LINUX_CMAKE" "cdm_plugin.cc" "linux CMake source"
check_contains "$LINUX_CMAKE" "CMAKE_DL_LIBS" "linux dl link library"

# Tests and documentation coverage.
check_contains "$TEST" "kNativeCdmChannelName" "test channel"
for token in "${METHODS[@]}"; do
  check_contains "$TEST" "$token" "test method coverage"
done
check_contains "$TEST" "MissingPluginException" "test missing plugin fallback"
check_contains "$TEST" "cdmEvents" "test event coverage"
check_contains "$TEST" "ExternalKeyCdmAdapter" "test external-key fallback selection"
check_contains "$TEST" "PlatformCdmRegistry" "test registry integration"

check_contains "$DOC" "rust_browser/cdm" "docs channel name"
for token in "${METHODS[@]}"; do
  check_contains "$DOC" "$token" "docs method coverage"
done
check_contains "$DOC" "cdmEvents" "docs event coverage"
check_contains "$DOC" "Android" "docs Android status"
check_contains "$DOC" "Windows" "docs Windows status"
check_contains "$DOC" "Linux" "docs Linux status"
check_contains "$DOC" "limitation" "docs limitations"
check_contains "$DOC" "MediaDrm" "docs MediaDrm"
check_contains "$DOC" "PlayReady" "docs PlayReady"
check_contains "$DOC" "GStreamer" "docs GStreamer"

if [[ "$ERRORS" -ne 0 ]]; then
  echo "CDM plugin static checks FAILED: $ERRORS error(s), $CHECKS check(s) passed." >&2
  exit 1
fi

echo "CDM plugin static checks PASSED: $CHECKS checks."

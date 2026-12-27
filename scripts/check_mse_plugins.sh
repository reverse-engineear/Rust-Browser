#!/usr/bin/env bash
# Static consistency checks for the native rust_browser/mse platform MSE
# plugins. Verifies file presence, channel name/version, method/event coverage,
# registration wiring, Dart integration and key security markers across Dart,
# Android Kotlin, Windows C++ and documentation. Exits non-zero on mismatch.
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

DART="$ROOT/app/lib/media/native_mse_channel.dart"
MSE_PLAYER="$ROOT/app/lib/media/mse_player.dart"
TEST="$ROOT/app/test/native_mse_channel_test.dart"

ANDROID_ACTIVITY="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/MainActivity.kt"
ANDROID_PLUGIN="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/MsePlugin.kt"
ANDROID_CONTROLLER="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/ExoPlayerMseController.kt"

WIN_H="$ROOT/app/windows/runner/mse_plugin.h"
WIN_CPP="$ROOT/app/windows/runner/mse_plugin.cpp"
WIN_WINDOW_H="$ROOT/app/windows/runner/flutter_window.h"
WIN_WINDOW_CPP="$ROOT/app/windows/runner/flutter_window.cpp"
WIN_CMAKE="$ROOT/app/windows/runner/CMakeLists.txt"

LINUX_H="$ROOT/app/linux/runner/mse_plugin.h"
LINUX_CC="$ROOT/app/linux/runner/mse_plugin.cc"
LINUX_APP="$ROOT/app/linux/runner/my_application.cc"
LINUX_CMAKE="$ROOT/app/linux/runner/CMakeLists.txt"
LINUX_TEST="$ROOT/app/test/linux_mse_backend_test.dart"
LINUX_EVENTS_TEST="$ROOT/app/test/linux_mse_events_test.dart"

DOC="$ROOT/docs/native_mse.md"

for f in \
  "$DART" "$MSE_PLAYER" "$TEST" "$LINUX_TEST" "$LINUX_EVENTS_TEST" \
  "$ANDROID_ACTIVITY" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER" \
  "$WIN_H" "$WIN_CPP" "$WIN_WINDOW_H" "$WIN_WINDOW_CPP" "$WIN_CMAKE" \
  "$LINUX_H" "$LINUX_CC" "$LINUX_APP" "$LINUX_CMAKE" \
  "$DOC"; do
  check_file "$f"
done

METHODS=(
  probeCapabilities
  createSession
  createSourceBuffer
  appendBuffer
  addKey
  removeRange
  setDuration
  endOfStream
  play
  pause
  seek
  getPosition
  getState
  closeSession
  release
)

EVENTS=(
  sourceopen
  updateend
  error
  ended
  stateChanged
  position
  mseEvents
)

# Dart contract: channel, version, method/event coverage, normalization,
# fallback types and controller interface integration.
for token in "${METHODS[@]}"; do
  check_token_any "dart method" "$token" "$DART"
done
for token in "${EVENTS[@]}"; do
  check_token_any "dart event" "$token" "$DART"
done
check_contains "$DART" "rust_browser/mse" "dart channel name"
check_contains "$DART" "kNativeMseProtocolVersion = 1" "dart protocol version"
check_contains "$DART" "kNativeMseEventMethod = 'mseEvents'" "dart event method"
check_contains "$DART" "MissingPluginException" "dart missing plugin fallback"
check_contains "$DART" "class NativeMseCapabilities" "dart capabilities model"
check_contains "$DART" "class NativeMseSession" "dart session model"
check_contains "$DART" "class NativeMseSourceBuffer" "dart source buffer model"
check_contains "$DART" "class NativeMsePosition" "dart position model"
check_contains "$DART" "class NativeMseFrame" "dart frame model"
check_contains "$DART" "takeVideoFrame" "dart frame bridge method"
check_contains "$DART" "frameBridge" "dart frame bridge capability"
check_contains "$DART" "durationChanged" "dart durationChanged event"
check_contains "$DART" "setVolume" "dart volume control"
check_contains "$DART" "class NativeMseEvent" "dart event model"
check_contains "$DART" "class NativeMseException" "dart exception model"
check_contains "$DART" "class NativeMseChannel" "dart channel class"
check_contains "$DART" "class NativeMsePlayerController" "dart native controller"
check_contains "$DART" "implements MseControllerLike" "dart controller interface"
check_contains "$DART" "fallbackFactory" "dart fallback factory"
check_contains "$DART" "PAYLOAD_TOO_LARGE" "dart payload cap"

# Native controller integrated with existing mse_player FFmpeg controller.
check_contains "$MSE_PLAYER" "abstract class MseControllerLike" "mse_player interface preserved"
check_contains "$MSE_PLAYER" "class MsePlayerController extends ChangeNotifier implements MseControllerLike" "mse_player FFmpeg controller preserved"
check_contains "$MSE_PLAYER" "import 'native_mse_channel.dart'" "mse_player native import"
check_contains "$MSE_PLAYER" "createMseController(" "mse_player native sync factory"
check_contains "$MSE_PLAYER" "createMseControllerAsync(" "mse_player native async factory"
check_contains "$MSE_PLAYER" "NativeMsePlayerController(" "mse_player native controller use"
check_contains "$MSE_PLAYER" "fallbackFactory" "mse_player fallback wiring"

# Test coverage markers.
check_contains "$TEST" "MissingPluginException" "test missing plugin fallback"
check_contains "$TEST" "updateend" "test updateend event"
check_contains "$TEST" "addKey" "test addKey protocol"
check_contains "$TEST" "getState" "test getState protocol"
check_contains "$TEST" "closeSession" "test closeSession protocol"
check_contains "$TEST" "NativeMsePlayerController" "test native controller"
check_contains "$TEST" "usingFallback" "test fallback controller"

# Android implementation and registration.
for token in "${METHODS[@]}"; do
  check_token_any "android method" "$token" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER"
done
for token in "${EVENTS[@]}"; do
  check_token_any "android event" "$token" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER"
done
check_contains "$ANDROID_PLUGIN" "rust_browser/mse" "android channel name"
check_contains "$ANDROID_PLUGIN" "PROTOCOL_VERSION = 1" "android protocol version"
check_contains "$ANDROID_PLUGIN" "mseEvents" "android event method"
check_contains "$ANDROID_PLUGIN" "MsePlugin.register" "android plugin register"
check_contains "$ANDROID_ACTIVITY" "MsePlugin.register" "android activity registration"
check_contains "$ANDROID_ACTIVITY" "msePlugin?.dispose()" "android activity cleanup"
check_contains "$ANDROID_ACTIVITY" "WebViewPlugin.register" "android existing webview registration kept"
check_contains "$ANDROID_ACTIVITY" "CdmPlugin.register" "android existing cdm registration kept"
check_contains "$ANDROID_CONTROLLER" "MediaPlayer" "android MediaPlayer playback"
check_contains "$ANDROID_CONTROLLER" "MediaExtractor" "android metadata probing"
check_contains "$ANDROID_CONTROLLER" "MediaCodecList" "android codec probing"
check_contains "$ANDROID_CONTROLLER" "MediaDrm" "android MediaDrm key handling"
check_contains "$ANDROID_CONTROLLER" "isCryptoSchemeSupported" "android scheme probe"
check_contains "$ANDROID_CONTROLLER" "KEY_INJECTION_UNSUPPORTED" "android key fallback code"
check_contains "$ANDROID_CONTROLLER" "ffmpeg_external_keys" "android ffmpeg fallback"
check_contains "$ANDROID_CONTROLLER" "MAX_APPEND_BYTES" "android append cap"
check_contains "$ANDROID_CONTROLLER" "MAX_SESSION_BYTES" "android session cap"
check_contains "$ANDROID_CONTROLLER" "MAX_SOURCE_BUFFERS" "android source buffer cap"
check_contains "$ANDROID_CONTROLLER" "MAX_SESSIONS" "android session cap"
check_contains "$ANDROID_CONTROLLER" "rust_browser_mse" "android temp cache dir"
check_contains "$ANDROID_CONTROLLER" "SESSION_ID_REGEX" "android session id validation"
check_contains "$ANDROID_CONTROLLER" "ALLOWED_CONTAINERS" "android mime allowlist"
check_contains "$ANDROID_CONTROLLER" "ALLOWED_CODEC_PREFIXES" "android codec allowlist"
check_contains "$ANDROID_CONTROLLER" "PAYLOAD_TOO_LARGE" "android payload cap error"
check_contains "$ANDROID_CONTROLLER" "delete()" "android temp file cleanup"
check_absent "$ANDROID_PLUGIN" "java.io.File" "android plugin no direct file access"
check_absent "$ANDROID_CONTROLLER" "Log.d" "android no key/payload logging"
check_absent "$ANDROID_CONTROLLER" "Log.i" "android no key/payload logging"

# Windows implementation and registration.
for token in "${METHODS[@]}"; do
  check_token_any "windows method" "$token" "$WIN_CPP"
done
for token in "${EVENTS[@]}"; do
  check_token_any "windows event" "$token" "$WIN_CPP"
done
check_contains "$WIN_H" "class MsePlugin" "windows plugin header"
check_contains "$WIN_H" "rust_browser/mse" "windows header channel name"
check_contains "$WIN_CPP" "rust_browser/mse" "windows channel name"
check_contains "$WIN_CPP" "kProtocolVersion = 1" "windows protocol version"
check_contains "$WIN_CPP" "mseEvents" "windows event method"
check_contains "$WIN_CPP" "RUST_BROWSER_HAS_MF_MSE" "windows Media Foundation guard"
check_contains "$WIN_CPP" "MFStartup" "windows MFStartup"
check_contains "$WIN_CPP" "MFShutdown" "windows MFShutdown"
check_contains "$WIN_CPP" "MFCreateSourceReaderFromURL" "windows source reader probe"
check_contains "$WIN_CPP" "IMFSourceReader" "windows source reader ownership"
check_contains "$WIN_CPP" "rust_browser_mse" "windows temp dir"
check_contains "$WIN_CPP" "GetTempPathW" "windows temp path"
check_contains "$WIN_CPP" "CreateFileW" "windows temp file create"
check_contains "$WIN_CPP" "DeleteFileW" "windows temp file cleanup"
check_contains "$WIN_CPP" "UNAVAILABLE" "windows unavailable fallback"
check_contains "$WIN_CPP" "KEY_INJECTION_UNSUPPORTED" "windows key fallback code"
check_contains "$WIN_CPP" "ffmpeg_external_keys" "windows ffmpeg fallback signal"
check_contains "$WIN_CPP" "kMaxAppendBytes" "windows append cap"
check_contains "$WIN_CPP" "kMaxSessionBytes" "windows session cap"
check_contains "$WIN_CPP" "kMaxSourceBuffers" "windows source buffer cap"
check_contains "$WIN_CPP" "kMaxSessions" "windows session cap"
check_contains "$WIN_CPP" "ValidSessionId" "windows session id validation"
check_contains "$WIN_CPP" "ValidateMime" "windows mime allowlist"
check_contains "$WIN_CPP" "playbackSurfaceAttached" "windows honest surface capability"
check_contains "$WIN_CPP" "sourceReaderLifecycle" "windows honest source reader capability"
check_contains "$WIN_WINDOW_H" "class MsePlugin;" "windows window forward declaration"
check_contains "$WIN_WINDOW_H" "std::unique_ptr<MsePlugin> mse_plugin_" "windows window member"
check_contains "$WIN_WINDOW_CPP" '#include "mse_plugin.h"' "windows window include"
check_contains "$WIN_WINDOW_CPP" "mse_plugin_ = std::make_unique<MsePlugin>()" "windows window create"
check_contains "$WIN_WINDOW_CPP" "mse_plugin_->Initialize" "windows window initialize"
check_contains "$WIN_WINDOW_CPP" "mse_plugin_->Dispose" "windows window dispose"
check_contains "$WIN_CMAKE" '"mse_plugin.cpp"' "windows CMake source"
check_contains "$WIN_CMAKE" '"cdm_plugin.cpp"' "windows existing cdm source kept"
check_contains "$WIN_CMAKE" '"webview2_plugin.cpp"' "windows existing webview source kept"

# Linux implementation, registration and security markers.
for token in "${METHODS[@]}"; do
  check_token_any "linux method" "$token" "$LINUX_CC"
done
for token in "${EVENTS[@]}"; do
  check_token_any "linux event" "$token" "$LINUX_CC"
done
check_contains "$LINUX_H" "MsePlugin" "linux plugin header"
check_contains "$LINUX_H" "mse_plugin_new" "linux plugin factory"
check_contains "$LINUX_H" "rust_browser/mse" "linux header channel name"
check_contains "$LINUX_CC" "rust_browser/mse" "linux channel name"
check_contains "$LINUX_CC" "kProtocolVersion = 1" "linux protocol version"
check_contains "$LINUX_CC" "mseEvents" "linux event method"
check_contains "$LINUX_CC" "dlopen" "linux dynamic library probing"
check_contains "$LINUX_CC" "libgstreamer-1.0.so.0" "linux GStreamer library name"
check_contains "$LINUX_CC" "libgstapp-1.0.so.0" "linux GStreamer app probe"
check_contains "$LINUX_CC" "libgstpbutils-1.0.so.0" "linux GStreamer pbutils probe"
check_contains "$LINUX_CC" "libavcodec" "linux FFmpeg libavcodec probe"
check_contains "$LINUX_CC" "gst-launch-1.0" "linux gst-launch probe"
check_contains "$LINUX_CC" "gst_parse_launch" "linux GStreamer playbin parse"
check_contains "$LINUX_CC" "playbin" "linux GStreamer playbin pipeline"
check_contains "$LINUX_CC" "gst_element_set_state" "linux GStreamer state control"
check_contains "$LINUX_CC" "gst_element_seek_simple" "linux GStreamer seek"
check_contains "$LINUX_CC" "gst_element_get_bus" "linux GStreamer bus access"
check_contains "$LINUX_CC" "gst_bus_pop_filtered" "linux GStreamer bus polling"
check_contains "$LINUX_CC" "gst_bus_timed_pop_filtered" "linux GStreamer timed bus polling"
check_contains "$LINUX_CC" "gst_message_parse_error" "linux GStreamer bus error event"
check_contains "$LINUX_CC" "gst_message_parse_state_changed" "linux GStreamer state event"
check_contains "$LINUX_CC" "gst_message_parse_duration" "linux GStreamer duration event"
check_contains "$LINUX_CC" "durationChanged" "linux durationChanged event"
check_contains "$LINUX_CC" "gst_app_sink_try_pull_sample" "linux appsink sample pull"
check_contains "$LINUX_CC" "appsink" "linux appsink video sink"
check_contains "$LINUX_CC" "video-sink" "linux playbin video-sink property"
check_contains "$LINUX_CC" "takeVideoFrame" "linux takeVideoFrame method"
check_contains "$LINUX_CC" "frameBridge" "linux honest frame bridge capability"
check_contains "$LINUX_CC" "kMaxVideoFrameBytes" "linux bounded frame payload cap"
check_contains "$LINUX_CC" "setVolume" "linux setVolume method"
check_contains "$LINUX_CC" "HandleMute" "linux mute method"
check_contains "$LINUX_CC" "g_timeout_add" "linux event timer"
check_contains "$LINUX_CC" "g_source_remove" "linux timer cleanup"
check_contains "$LINUX_CC" "std::mutex" "linux thread safety mutex"
check_contains "$LINUX_CC" "linux_gstreamer" "linux backend name"
check_contains "$LINUX_CC" "ffmpeg_external_keys" "linux FFmpeg external-key fallback signal"
check_contains "$LINUX_CC" "ffmpegExternalKeys" "linux FFmpeg fallback capability"
check_contains "$LINUX_CC" "gstreamerDecryptor" "linux honest decryptor capability"
check_contains "$LINUX_CC" "UNAVAILABLE" "linux unavailable playback fallback"
check_contains "$LINUX_CC" "kMaxAppendBytes" "linux append cap"
check_contains "$LINUX_CC" "kMaxSessionBytes" "linux session cap"
check_contains "$LINUX_CC" "kMaxSourceBuffers" "linux source buffer cap"
check_contains "$LINUX_CC" "kMaxSessions" "linux session cap"
check_contains "$LINUX_CC" "ValidSessionId" "linux session id validation"
check_contains "$LINUX_CC" "ValidateMime" "linux mime allowlist"
check_contains "$LINUX_CC" "rust_browser_mse" "linux temp dir"
check_contains "$LINUX_CC" "g_get_tmp_dir" "linux system temp base"
check_contains "$LINUX_CC" "mkdir(" "linux temp dir create"
check_contains "$LINUX_CC" "O_EXCL" "linux exclusive temp file create"
check_contains "$LINUX_CC" "0600" "linux temp file permissions"
check_contains "$LINUX_CC" "unlink(" "linux temp file cleanup"
check_contains "$LINUX_CC" "playbackSurfaceAttached" "linux honest surface capability"
check_contains "$LINUX_CC" "tempFileAccumulation" "linux honest temp storage capability"
check_contains "$LINUX_APP" '#include "mse_plugin.h"' "linux app include"
check_contains "$LINUX_APP" "mse_plugin_new" "linux plugin registration"
check_contains "$LINUX_APP" "mse_plugin_dispose" "linux plugin disposal"
check_contains "$LINUX_APP" "cdm_plugin_new" "linux existing cdm registration kept"
check_contains "$LINUX_APP" "webview_gtk_plugin_new" "linux existing webview registration kept"
check_contains "$LINUX_CMAKE" '"mse_plugin.cc"' "linux CMake source"
check_contains "$LINUX_CMAKE" '"cdm_plugin.cc"' "linux existing cdm source kept"
check_contains "$LINUX_CMAKE" '"webview_gtk_plugin.cc"' "linux existing webview source kept"
check_contains "$LINUX_CMAKE" "CMAKE_DL_LIBS" "linux dl link library"
check_contains "$LINUX_TEST" "linux_gstreamer" "linux test backend normalization"
check_contains "$LINUX_TEST" "NativeMseCapabilities" "linux test capabilities"
check_contains "$LINUX_TEST" "NativeMsePlayerController" "linux test native controller"
check_contains "$LINUX_TEST" "createMseControllerAsync" "linux test factory selection"
check_contains "$LINUX_TEST" "ffmpeg_external_keys" "linux test key fallback"
check_contains "$LINUX_TEST" "MsePlayerController" "linux test FFmpeg fallback"
check_contains "$LINUX_EVENTS_TEST" "NativeMseFrame" "linux events test frame model"
check_contains "$LINUX_EVENTS_TEST" "NativeMseEvent" "linux events test event model"
check_contains "$LINUX_EVENTS_TEST" "takeVideoFrame" "linux events test frame bridge"
check_contains "$LINUX_EVENTS_TEST" "durationChanged" "linux events test duration event"
check_contains "$LINUX_EVENTS_TEST" "eventsFor" "linux events test events map"
check_contains "$LINUX_EVENTS_TEST" "INVALID_FRAME" "linux events test frame validation"
check_contains "$LINUX_EVENTS_TEST" "setVolume" "linux events test volume control"

# Documentation: protocol, capability matrix, security, limitations.
for token in "${METHODS[@]}"; do
  check_token_any "docs method" "$token" "$DOC"
done
for token in "${EVENTS[@]}"; do
  check_token_any "docs event" "$token" "$DOC"
done
check_contains "$DOC" "rust_browser/mse" "docs channel name"
check_contains "$DOC" "protocolVersion" "docs protocol version"
check_contains "$DOC" "## Channel protocol" "docs protocol section"
check_contains "$DOC" "## Capability matrix" "docs capability matrix"
check_contains "$DOC" "## Security considerations" "docs security section"
check_contains "$DOC" "## Limitations / verification" "docs limitations section"
check_contains "$DOC" "android_mediaplayer" "docs android backend"
check_contains "$DOC" "windows_media_foundation" "docs windows backend"
check_contains "$DOC" "linux_gstreamer" "docs linux backend"
check_contains "$DOC" "mse_plugin.cc" "docs linux plugin"
check_contains "$DOC" "playbin" "docs linux GStreamer playback"
check_contains "$DOC" "frameBridge" "docs linux appsink frame bridge"
check_contains "$DOC" "takeVideoFrame" "docs linux frame polling method"
check_contains "$DOC" "durationChanged" "docs GStreamer duration event"
check_contains "$DOC" "bus" "docs GStreamer bus event pump"
check_contains "$DOC" "ffmpeg_external_keys" "docs key fallback signal"
check_contains "$DOC" "MissingPluginException" "docs missing plugin fallback"
check_contains "$DOC" "KEY_INJECTION_UNSUPPORTED" "docs key fallback"
check_contains "$DOC" "MsePlayerController" "docs FFmpeg fallback preserved"
check_contains "$DOC" "createMseControllerAsync" "docs integration factory"
check_contains "$DOC" "IMFSourceReader" "docs windows source reader"
check_contains "$DOC" "RUST_BROWSER_HAS_MF_MSE" "docs windows guard"
check_contains "$DOC" "rust_browser_mse" "docs temp dir"
check_contains "$DOC" "8 MiB" "docs resource caps"
check_contains "$DOC" "No real native playback verification" "docs honest verification limit"
check_contains "$DOC" "supportsVideoSurface" "docs surface limitation"

if [[ "$ERRORS" -gt 0 ]]; then
  echo "check_mse_plugins.sh: $ERRORS failure(s), $CHECKS check(s) passed" >&2
  exit 1
fi
echo "check_mse_plugins.sh: all $CHECKS checks passed"

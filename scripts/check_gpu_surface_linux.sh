#!/usr/bin/env bash
# Static checks for the Linux Flutter texture-based GPU surface presenter
# (rust_browser/gpu_surface). Validates file presence, channel protocol method
# coverage, FlTextureRegistrar/FlPixelBufferTexture registration, thread-safety
# and resource-bound tokens, runner/CMake integration, honest documentation and
# a g++ -fsyntax-only compile check against the local Flutter Linux + GTK3
# headers. Exits non-zero on any mismatch.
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

check_regex() {
  local path="$1"
  local pattern="$2"
  local label="$3"
  if [[ ! -f "$path" ]]; then
    fail "missing file for $label: ${path#$ROOT/}"
    return
  fi
  if grep -qE -- "$pattern" "$path"; then
    ok
  else
    fail "$label: pattern '${pattern}' not found in ${path#$ROOT/}"
  fi
}

LINUX_DIR="$ROOT/app/linux"
RUNNER_DIR="$LINUX_DIR/runner"
LINUX_H="$RUNNER_DIR/gpu_surface_plugin.h"
LINUX_CC="$RUNNER_DIR/gpu_surface_plugin.cc"
LINUX_APP="$RUNNER_DIR/my_application.cc"
LINUX_CMAKE="$RUNNER_DIR/CMakeLists.txt"
LINUX_CMAKE_TOP="$LINUX_DIR/CMakeLists.txt"
DOC="$ROOT/docs/gpu_surface_linux.md"
FLUTTER_INCLUDE="$LINUX_DIR/flutter/ephemeral"

METHODS=(
  capabilities
  createSurface
  resizeSurface
  presentFrame
  setVisible
  recoverDevice
  disposeSurface
)

# Files.
check_file "$LINUX_H"
check_file "$LINUX_CC"
check_file "$LINUX_APP"
check_file "$LINUX_CMAKE"
check_file "$DOC"
check_file "$0"

# Channel / protocol identifiers.
check_contains "$LINUX_H" "GpuSurfacePlugin" "header plugin type"
check_contains "$LINUX_H" "gpu_surface_plugin_new" "header factory"
check_contains "$LINUX_H" "gpu_surface_plugin_dispose" "header dispose"
check_contains "$LINUX_H" "rust_browser/gpu_surface" "header channel name"
check_contains "$LINUX_CC" "rust_browser/gpu_surface" "channel name"
check_contains "$LINUX_CC" "kChannelName" "channel constant"
check_contains "$LINUX_CC" "kProtocolVersion = 1" "protocol version 1"
check_contains "$LINUX_CC" "GpuSurfacePlugin" "C++ plugin type"

# Every protocol method is handled by name and documented.
for method in "${METHODS[@]}"; do
  check_contains "$LINUX_CC" "\"${method}\"" "native method $method"
  check_contains "$DOC" "$method" "docs method $method"
done

# Capabilities map fields and honest Linux backend (no zero-copy claim).
check_contains "$LINUX_CC" "\"available\"" "capabilities available"
check_contains "$LINUX_CC" "\"textureEmbedding\"" "capabilities textureEmbedding"
check_contains "$LINUX_CC" "\"zeroCopy\"" "capabilities zeroCopy"
check_contains "$LINUX_CC" "zeroCopy" "capabilities zeroCopy key"
check_contains "$LINUX_CC" "fl_value_new_bool(FALSE)" "zeroCopy false literal"
check_contains "$LINUX_CC" "\"platform\"" "capabilities platform"
check_contains "$LINUX_CC" "\"linux\"" "linux platform value"
check_contains "$LINUX_CC" "\"backend\"" "capabilities backend"
check_contains "$LINUX_CC" "fl_pixel_buffer_texture" "fl_pixel_buffer_texture backend"
check_contains "$LINUX_CC" "\"reason\"" "capabilities reason"
check_contains "$LINUX_CC" "\"maxDimension\"" "capabilities maxDimension"
check_contains "$LINUX_CC" "BuildCapabilities" "capabilities builder"
check_contains "$LINUX_CC" "fl_engine_get_texture_registrar" "engine texture registrar lookup"

# Flutter Linux texture registration / FlPixelBufferTexture implementation.
check_contains "$LINUX_CC" "FlPixelBufferTexture" "FlPixelBufferTexture subclass"
check_contains "$LINUX_CC" "FlTextureRegistrar" "FlTextureRegistrar usage"
check_contains "$LINUX_CC" "fl_pixel_buffer_texture_get_type" "FlPixelBufferTexture GType"
check_contains "$LINUX_CC" "G_DEFINE_TYPE" "GObject type registration"
check_contains "$LINUX_CC" "copy_pixels" "copy_pixels override"
check_contains "$LINUX_CC" "FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels" "copy_pixels class hook"
check_contains "$LINUX_CC" "fl_texture_registrar_register_texture" "texture register call"
check_contains "$LINUX_CC" "fl_texture_registrar_unregister_texture" "texture unregister call"
check_contains "$LINUX_CC" "fl_texture_registrar_mark_texture_frame_available" "frame available call"
check_contains "$LINUX_CC" "fl_texture_get_id" "texture id lookup"
check_contains "$LINUX_CC" "GpuSurfaceTexture" "GObject texture struct"

# createSurface / presentFrame behavior and validation.
check_contains "$LINUX_CC" "\"surfaceId\"" "create surface id response"
check_contains "$LINUX_CC" "\"textureId\"" "create texture id response"
check_contains "$LINUX_CC" "surfaceId" "surfaceId accepted alias"
check_contains "$LINUX_CC" "width" "width validation token"
check_contains "$LINUX_CC" "height" "height validation token"
check_contains "$LINUX_CC" "scaleFactor" "scaleFactor token"
check_contains "$LINUX_CC" "label" "label token"
check_contains "$LINUX_CC" "mode" "mode token"
check_contains "$LINUX_CC" "bytes" "bytes token"
check_contains "$LINUX_CC" "format" "format token"
check_contains "$LINUX_CC" "sequence" "sequence token"
check_contains "$LINUX_CC" "kBytesPerPixel" "RGBA bytes-per-pixel"
check_contains "$LINUX_CC" "FL_VALUE_TYPE_UINT8_LIST" "Uint8List handling"
check_contains "$LINUX_CC" "fl_value_get_uint8_list" "byte list access"
check_contains "$LINUX_CC" "IsStraightRgbaFormat" "straight RGBA format validation"
check_contains "$LINUX_CC" "rgba8888" "canonical RGBA format"
check_contains "$LINUX_CC" "bytes length" "byte length mismatch error"
check_contains "$LINUX_CC" "ReadDimensionField" "dimension validation helper"
check_contains "$LINUX_CC" "ReadScaleFactor" "scale factor validation helper"
check_contains "$LINUX_CC" "ReadSurfaceId" "surface id validation helper"
check_contains "$LINUX_CC" "ReadIntField" "int field validation helper"
check_contains "$LINUX_CC" "ReadBoolField" "bool field validation helper"
check_contains "$LINUX_CC" "std::isfinite" "finite scale validation"
check_contains "$LINUX_CC" "try {" "allocation exception guard"
check_contains "$LINUX_CC" "std::bad_alloc" "bad_alloc handling"
check_contains "$LINUX_CC" "OUT_OF_MEMORY" "out-of-memory error"
check_contains "$LINUX_CC" "REGISTRATION_FAILED" "registration error"
check_contains "$LINUX_CC" "UNAVAILABLE" "registrar unavailable error"
check_contains "$LINUX_CC" "UNSUPPORTED_FORMAT" "format error"
check_contains "$LINUX_CC" "UNKNOWN_SURFACE" "unknown surface error"
check_contains "$LINUX_CC" "INVALID_ARGS" "invalid args error"
check_contains "$LINUX_CC" "LIMIT_EXCEEDED" "resource limit error"
check_contains "$LINUX_CC" "DISPOSED" "disposed error"

# Resize / visible / recover / dispose / cleanup semantics.
check_contains "$LINUX_CC" "HandleResizeSurface" "resize handler"
check_contains "$LINUX_CC" "HandlePresentFrame" "present handler"
check_contains "$LINUX_CC" "HandleSetVisible" "visible handler"
check_contains "$LINUX_CC" "HandleRecoverDevice" "recover handler"
check_contains "$LINUX_CC" "HandleDisposeSurface" "dispose handler"
check_contains "$LINUX_CC" "HandleMethodCall" "method channel handler"
check_contains "$LINUX_CC" "fl_method_channel_set_method_call_handler" "channel handler wiring"
check_contains "$LINUX_CC" "fl_method_call_respond_success" "success response"
check_contains "$LINUX_CC" "fl_method_call_respond_error" "error response"
check_contains "$LINUX_CC" "fl_method_call_respond_not_implemented" "not implemented response"
check_contains "$LINUX_CC" "disposed" "plugin disposed flag"
check_contains "$LINUX_CC" "UnregisterAndFreeTexture" "texture cleanup helper"
check_contains "$LINUX_CC" "g_object_unref" "GObject reference release"

# Thread safety / lifetime / coalescing stats.
check_contains "$LINUX_CC" "std::mutex" "std::mutex usage"
check_contains "$LINUX_CC" "std::lock_guard" "lock_guard usage"
check_contains "$LINUX_CC" "render_hold" "render-held buffer lifetime"
check_contains "$LINUX_CC" "std::shared_ptr" "shared frame buffer ownership"
check_contains "$LINUX_CC" "frame_pending" "pending frame tracking"
check_contains "$LINUX_CC" "frames_presented" "presented frame stat"
check_contains "$LINUX_CC" "frames_coalesced" "coalesced frame stat"
check_contains "$LINUX_CC" "frames_dropped" "dropped frame stat"
check_contains "$LINUX_CC" "frames_rendered" "rendered frame stat"
check_contains "$LINUX_CC" "frames_hidden" "hidden frame stat"
check_contains "$LINUX_CC" "bytes_presented" "presented bytes stat"
check_contains "$LINUX_CC" "frames_recovered" "recovery stat"
check_contains "$LINUX_CC" "coalesc" "coalescing token"
check_contains "$LINUX_CC" "No GPU surface frame available yet" "initial/no-frame copy_pixels error"
check_contains "$LINUX_CC" "straight RGBA" "straight RGBA docs in source"

# Resource bounds / security caps.
check_contains "$LINUX_CC" "kMaxDimension = 4096" "max dimension 4096"
check_contains "$LINUX_CC" "kMaxSurfaces = 8" "surface count cap"
check_contains "$LINUX_CC" "kMaxSurfaceBytes" "per-surface byte cap"
check_contains "$LINUX_CC" "64ull * 1024ull * 1024ull" "64 MiB surface cap"
check_contains "$LINUX_CC" "kMaxTotalBufferBytes" "total buffer cap"
check_contains "$LINUX_CC" "256ull * 1024ull * 1024ull" "256 MiB total cap"
check_contains "$LINUX_CC" "kMaxLabelBytes = 256" "label byte cap"
check_contains "$LINUX_CC" "kMaxModeBytes = 64" "mode byte cap"
check_contains "$LINUX_CC" "kMaxScaleFactor = 16.0" "scale factor cap"
check_contains "$LINUX_CC" "surfaces.size() >= kMaxSurfaces" "surface limit check"
check_contains "$LINUX_CC" "total_buffer_bytes + bytes > kMaxTotalBufferBytes" "create budget check"
check_contains "$LINUX_CC" "other_bytes + bytes > kMaxTotalBufferBytes" "present/resize budget check"

# Runner integration and existing plugins preserved.
check_contains "$LINUX_APP" '#include "gpu_surface_plugin.h"' "runner plugin include"
check_contains "$LINUX_APP" "gpu_surface_plugin_new" "runner plugin registration"
check_contains "$LINUX_APP" "gpu_surface_plugin_dispose" "runner plugin disposal"
check_contains "$LINUX_APP" "fl_view_get_engine" "runner engine lookup"
check_contains "$LINUX_APP" "fl_engine_get_texture_registrar" "runner registrar lookup"
check_contains "$LINUX_APP" "webview_gtk_plugin_new" "existing webview plugin kept"
check_contains "$LINUX_APP" "webview_gtk_plugin_dispose" "existing webview dispose kept"
check_contains "$LINUX_APP" "cdm_plugin_new" "existing CDM plugin kept"
check_contains "$LINUX_APP" "cdm_plugin_dispose" "existing CDM dispose kept"
check_contains "$LINUX_APP" "mse_plugin_new" "existing MSE plugin kept"
check_contains "$LINUX_APP" "mse_plugin_dispose" "existing MSE dispose kept"
check_contains "$LINUX_APP" "my_application_shutdown" "runner shutdown hook"
check_contains "$LINUX_CMAKE" '"gpu_surface_plugin.cc"' "CMake plugin source"
check_contains "$LINUX_CMAKE" '"webview_gtk_plugin.cc"' "CMake existing webview source kept"
check_contains "$LINUX_CMAKE" '"cdm_plugin.cc"' "CMake existing CDM source kept"
check_contains "$LINUX_CMAKE" '"mse_plugin.cc"' "CMake existing MSE source kept"
check_contains "$LINUX_CMAKE" '"my_application.cc"' "CMake runner source"
check_contains "$LINUX_CMAKE_TOP" "project(runner LANGUAGES CXX)" "top-level C++ project"

# Documentation honesty and protocol coverage.
check_contains "$DOC" "rust_browser/gpu_surface" "docs channel name"
check_contains "$DOC" "protocolVersion = 1" "docs protocol version"
check_contains "$DOC" "## Channel protocol" "docs protocol section"
check_contains "$DOC" "FlPixelBufferTexture" "docs pixel buffer texture"
check_contains "$DOC" "FlTextureRegistrar" "docs texture registrar"
check_contains "$DOC" "fl_texture_registrar_register_texture" "docs registration"
check_contains "$DOC" "fl_texture_registrar_mark_texture_frame_available" "docs mark available"
check_contains "$DOC" "fl_texture_registrar_unregister_texture" "docs unregister"
check_contains "$DOC" "copy_pixels" "docs copy_pixels"
check_contains "$DOC" "straight RGBA" "docs straight RGBA"
check_contains "$DOC" "fl_pixel_buffer_texture" "docs backend"
check_contains "$DOC" "zeroCopy" "docs zeroCopy"
check_contains "$DOC" "readback" "docs readback"
check_contains "$DOC" "zero-copy" "docs no zero-copy"
check_contains "$DOC" "No Vulkan/EGL external memory" "docs no Vulkan/EGL external memory"
check_contains "$DOC" "No live runtime verification here" "docs no live runtime test"
check_contains "$DOC" "X11/Wayland/Xvfb" "docs runtime test targets"
check_contains "$DOC" "g++ -fsyntax-only" "docs static compile method"
check_contains "$DOC" "## Resource bounds and security considerations" "docs security section"
check_contains "$DOC" "## Limitations / verification" "docs limitations section"
check_contains "$DOC" "kMaxDimension" "docs max dimension constant"
check_contains "$DOC" "kMaxSurfaces" "docs surface cap constant"
check_contains "$DOC" "kMaxTotalBufferBytes" "docs total cap constant"
check_contains "$DOC" "4096" "docs maxDimension value"
check_contains "$DOC" "64 MiB" "docs per-surface cap"
check_contains "$DOC" "256 MiB" "docs total cap"
check_contains "$DOC" "recoverDevice" "docs recoverDevice"
check_contains "$DOC" "disposeSurface" "docs disposeSurface"
check_contains "$DOC" "coalesc" "docs frame coalescing"
check_contains "$DOC" "gpu_surface_plugin.cc" "docs plugin source"
check_contains "$DOC" "my_application.cc" "docs runner integration"

# Static compile check against local Flutter Linux + GTK3 headers. No full
# build/link/runtime is needed or performed here.
if ! command -v g++ >/dev/null 2>&1; then
  fail "g++ not found for static syntax check"
else
  if ! command -v pkg-config >/dev/null 2>&1; then
    fail "pkg-config not found for GTK3 include flags"
  else
    GTK_CFLAGS="$(pkg-config --cflags gtk+-3.0 2>/dev/null || true)"
    if [[ -z "$GTK_CFLAGS" ]]; then
      fail "gtk+-3.0 development flags unavailable via pkg-config"
    else
      # shellcheck disable=SC2086
      if g++ -std=c++14 -fsyntax-only -Wall -Wextra -Werror \
          "$LINUX_CC" -I "$FLUTTER_INCLUDE" $GTK_CFLAGS; then
        ok
      else
        fail "g++ -fsyntax-only failed for gpu_surface_plugin.cc"
      fi
      # shellcheck disable=SC2086
      if g++ -std=c++14 -fsyntax-only -Wall -Wextra -Werror \
          -Wno-unused-parameter "$LINUX_APP" \
          -I "$FLUTTER_INCLUDE" -I "$LINUX_DIR" -I "$RUNNER_DIR" \
          -DAPPLICATION_ID='"com.example.rust_browser"' $GTK_CFLAGS; then
        ok
      else
        fail "g++ -fsyntax-only failed for my_application.cc"
      fi
    fi
  fi
fi

# CLAUDE-style check: no accidental Dart/TASKS ownership violations from this
# Linux runner script (the Dart gpu_surface client is owned elsewhere).
check_absent "$LINUX_CC" "TASKS.md" "plugin must not touch task tracking"
check_absent "$LINUX_APP" "TASKS.md" "runner must not touch task tracking"

if [[ "$ERRORS" -ne 0 ]]; then
  echo "GPU surface Linux static checks FAILED: $ERRORS error(s), $CHECKS check(s) passed." >&2
  exit 1
fi

echo "GPU surface Linux static checks PASSED: $CHECKS checks."

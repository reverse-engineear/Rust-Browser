# Rust Browser — Flutter shell + independent Rust engine

An experimental cross-platform browser engine written in Rust with a Flutter
shell. It is **not yet a Chromium/Gecko replacement**; this README reflects the
actual current architecture and links to the evidence-based audit documents.

## Architecture (current)

```
Flutter shell (Dart, zero external pub packages)
  lib/ui/home_page.dart, scene_compositor.dart, canvas_painter.dart
  lib/engine/engine.dart + renderer_bridge.dart (dart:ffi)
  lib/net/page_loader.dart + http2_client.dart + http3/** (HTTP/1.1, HTTP/2,
      opt-in HTTP/3/QUIC/TLS 1.3, cache/cookies/CSP/CORS/SRI/proxy/SOCKS5/
      Service Worker shell interception)
  lib/media/, lib/audio/, lib/drm/, lib/security/, lib/workers/, lib/devtools/
        │ Dart FFI (C ABI, ~100 exports) + additive renderer FFI
        ▼
Rust crate `rust_browser_engine` (cdylib + rlib)
  src/html.rs          html5ever HTML5 parser -> arena DOM (shadow roots,
                       templates, SVG/MathML metadata)
  src/layout.rs        CSS cascade/style/layout (flex/grid/table/position/
                       sticky/containing blocks/clip/overflow, shadow DOM/slots,
                       ARIA metadata, modern CSS values/selectors)
  src/css_compat.rs    CSS syntax/escape/content/counter/value helpers
  src/js/mod.rs        Boa-primary script orchestration/queues/content realms
  src/js/boa_runtime.rs Boa 0.22 DOM/BOM/Web APIs (Fetch/XHR/URL/observers/
                       CSSOM/custom elements/Canvas/WebGL/WebGPU recording/
                       WASM core + v128 SIMD interpreter, OfflineAudio PCM
                       graph, MSE-EME-Worker-SW queues)
  src/scene.rs         Scene JSON + compact versioned binary scene codec
  src/display_list.rs  Phase 1 typed renderer-independent DisplayList
  src/renderer.rs      Renderer lifecycle trait + FlutterSceneBackend adapter
  src/renderer_ffi.rs  Additive renderer info/probe/select/smoke FFI
  src/renderer_wgpu.rs Optional `--features wgpu` offscreen prototype renderer
  src/ffi.rs           Engine state + C ABI
  src/media.rs, drm.rs, ext.rs  FFmpeg/MSE backend, Widevine/CENC helpers,
                       extension rules/content scripts
  src/bin/             sandbox_helper, sandbox_renderer, engine_bench,
                       wgpu_probe, mock_license_server
```

The Flutter shell owns browser UI, gestures/scroll/player/devtools/MCP/CDP and
currently paints the page scene with Flutter `CustomPainter`/`Canvas`. The Rust
engine owns HTML/DOM/JS/CSS/layout and emits typed scene data; the **new wgpu
renderer is an optional offscreen prototype** (feature-gated) and is not yet
the default or wired to a platform GPU surface.

See:
- [`docs/MASTER_ARCHITECTURE.md`](docs/MASTER_ARCHITECTURE.md)
- [`docs/ENGINE_AUDIT.md`](docs/ENGINE_AUDIT.md)
- [`docs/RENDERER_MIGRATION_PLAN.md`](docs/RENDERER_MIGRATION_PLAN.md)
- [`docs/COMPATIBILITY_MATRIX.md`](docs/COMPATIBILITY_MATRIX.md)
- [`docs/PERFORMANCE_BASELINE.md`](docs/PERFORMANCE_BASELINE.md)
- [`docs/SECURITY_ROADMAP.md`](docs/SECURITY_ROADMAP.md)
- [`TASKS.md`](TASKS.md) — historical feature checklist + Phase 0–11 roadmap

## Platforms

- **Linux (runtime verified here):** Flutter Linux release build, screenshots,
  live smoke, sandbox demo, static native plugin checks. ALSA/Pulse hardware
  probes are honest-unavailable in this no-soundcard PRoot environment.
- **Android:** Flutter runner + native WebView/CDM/MSE/keystore Kotlin sources
  and Rust Android build script/CI; no APK/device verification here.
- **Windows:** Flutter runner + WebView2/MSE/CDM/DPAPI C++ sources and
  packaging/CI scripts; no MSVC/Windows runtime verification here.
- **macOS/iOS:** WKWebView/keystore project scaffolding and static checks only;
  no Xcode/Swift build here.

## Build and verification

```bash
export PATH=/root/.cargo/bin:$PATH CARGO_HOME=/root/.cargo RUSTUP_HOME=/root/.rustup

# Rust engine (default production feature set, Flutter renderer)
cd engine
cargo test --lib
cargo test --test fuzz_smoke
cargo build --release

# Optional wgpu offscreen prototype (feature-gated)
cargo test --features wgpu --lib renderer_wgpu::tests
cargo test --features wgpu --test wgpu_proto
cargo build --release --features wgpu --bin wgpu_probe
XDG_RUNTIME_DIR=/tmp ./target/release/wgpu_probe --width 320 --height 240 --frames 15 \
  --out /tmp/opencode/wgpu_probe.ppm

# Flutter shell
cd ../app
../scripts/fl.sh analyze --no-pub
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
DEMO_VIDEO="$PWD/demo.mp4" ../scripts/fl.sh test --no-pub
../scripts/fl.sh build linux --release --no-pub

# Project verification harnesses (from repo root/app as appropriate)
WEBENGINE_LIB=../engine/target/release/libwebengine.so dart run tool/conformance_test.dart
WEBENGINE_LIB=../engine/target/release/libwebengine.so dart run tool/wpt_suite.dart
WEBENGINE_LIB=../engine/target/release/libwebengine.so dart run tool/compat_suite.dart
WEBENGINE_LIB=../engine/target/release/libwebengine.so dart run tool/live_smoke.dart
bash ../scripts/screenshot_suite.sh
bash ../scripts/linux_sandbox_demo.sh
```

Latest verified numbers are maintained in `docs/PERFORMANCE_BASELINE.md` and
`docs/ENGINE_AUDIT.md`; project checklists are **not** upstream WPT/Test262
conformance evidence.

## Current renderer state

- Production default: Flutter `ScenePainter`/`CustomPainter` consuming Rust scene
  data (JSON/binary) with scroll/sticky/clip/canvas/media overlays.
- Phase 1 added a renderer-independent typed `DisplayList`, `Renderer` lifecycle
  trait, `FlutterSceneBackend` adapter and additive FFI/dart bridge
  (`renderer_bridge.dart`) with runtime selection (`flutter`/`wgpu`) and honest
  fallback.
- Phase 2 offscreen graphics pipeline (partial): feature-gated `renderer_wgpu`
  renders SDF rounded rects/borders, gradients, shadows, opacity/blend modes,
  nested clips, transforms, triangle/basic SVG shapes and full SVG `path`
  tessellation (`path_tessellator`), RGBA textures with `image_cache`
  PNG/JPEG/WebP/GIF decoding (`upload_encoded_image`), composable CSS color
  filters (`grayscale`/`sepia`/`saturate`/`invert`/`brightness`/`contrast`/
  `opacity`/`hue-rotate` plus approximated `blur`/`drop-shadow`), multi-stop
  linear/radial and conic gradient masks with `url()` mask images, `clip-path`
  `inset()`/`circle()`/`ellipse()`/`polygon()`, and native glyph-atlas text via
  `text_engine` (`set_font_database`/`load_system_fonts`) with multi-face
  family/weight/style matching, per-glyph fallback chains and CBDT/CBLC color
  bitmap glyphs, batching/caps/resize/device-loss recovery. Verified by 18
  renderer unit tests (including pixel tests for filters/masks/clip-path,
  fallback/color-emoji text, paths/images) + 8 text-engine tests + 4
  integration tests and `--scene integrated` release probe on the lavapipe CPU
  adapter. Remaining: COLR/CPAL color fonts, true offscreen Gaussian blur,
  arbitrary-alpha drop-shadow, masks on text/SVG, isolated group layers/
  backdrop-filter and platform surface presentation.
- Phase 3 Linux readback-to-`FlPixelBufferTexture` plugin passes 178 static
  checks (not live-tested on X11/Wayland, not zero-copy, not wired into
  `HomePage`); Phase 4 `LayoutCache` revision/dirty tracking has 5 passing
  tests but still invalidates whole documents; Phase 5 WPT-style runner passes
  17 Flutter tests and local 7-file/12-test fixtures (11 pass, 1 expected fail,
  1 unsupported), not upstream WPT.
- Keep the Flutter renderer operational until wgpu passes visual regression,
  text shaping integration, platform texture and performance gates.

## Known limitations (honest summary)

- No upstream Web Platform Tests/Test262 integration or Chromium/Firefox
  side-by-side benchmark yet.
- Boa is an interpreter (no JIT); heavy JS sites remain slow and some pages
  render partially (old.reddit custom-element shell blank; BBC/GitHub network
  timeouts).
- Single-process normal browsing; opt-in Secure Mode sandbox renderer is
  read-only for simple pages; real OS sandbox/multi-process architecture is
  Phase 7 roadmap.
- Real platform CDM binaries/certificates (Widevine L1/L3, FairPlay, PlayReady
  sealed), hardware media surfaces, Windows/Android host builds and on-device
  accessibility audit remain external/unverified.
- The wgpu path is offscreen CPU-adapter proof (offscreen readback dominates
  frame time); text/path/image integration includes multi-face matching,
  per-glyph fallback, CBDT/COLOR bitmap emoji, color/blur/drop-shadow/hue-rotate
  filters, gradient/conic/url masks and inset/circle/ellipse/polygon clip-path,
  but lacks COLR vector color fonts, true offscreen Gaussian blur, isolated
  layers/backdrop-filter and live platform surfaces. It is not production GPU
  rendering or a Chromium/Gecko competitor yet.

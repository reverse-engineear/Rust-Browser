# Master Architecture — Independent Rust Browser Engine

Status: **Phase 0 architecture snapshot** (2026-12-27). This document describes
the repository as it actually exists today and the target architecture for
evolving it into an independent browser engine. It is intentionally separate
from aspirational TASKS.md checklists: where something is not implemented or
not runtime-verified here, it is named explicitly.

## 1. Current system in one view

```
┌─────────────────────────────────────────────────────────────────────┐
│ Flutter shell (Dart, zero external pub packages)                    │
│  home_page.dart / home_screen.dart / scene_compositor.dart          │
│  engine.dart (dart:ffi)  PageLoader (net/, security/)              │
│  media/, audio/, drm/, workers/, security/, devtools/               │
└───────────────┬─────────────────────────────────────────────────────┘
                │ Dart FFI (C ABI in engine/src/ffi.rs, ~100 exports)
                │ engine_load_html / engine_scene_json (or binary scene)
                ▼
┌─────────────────────────────────────────────────────────────────────┐
│ Rust crate `rust_browser_engine` (cdylib + rlib)                    │
│  html.rs      html5ever -> arena Document (shadow roots, templates) │
│  layout.rs    CSS cascade + layout (flex/grid/table/position/...)   │
│  css_compat.rs CSS syntax/selector/escape helpers                   │
│  js/mod.rs    page/content script orchestration, JsHost queues      │
│  js/boa_runtime.rs Boa 0.22 realms, DOM/BOM/Web APIs, Canvas/WebGL  │
│  scene.rs     Scene/SceneBox -> JSON (and compact binary v1)        │
│  ffi.rs       C ABI, Engine state, queues for fetch/WS/SSE/Worker/SW│
│               MSE/EME/dynamic assets/scroll/cookies/storage         │
│  media.rs     FFmpeg subprocess player + MSE temp-file backend      │
│  drm.rs       Widevine L3 / CENC / protocol helpers                 │
│  ext.rs       extension rules + content/background scripts          │
│  bin/         sandbox_helper, sandbox_renderer, engine_bench,       │
│               mock_license_server                                   │
└─────────────────────────────────────────────────────────────────────┘
                │ Network / files / subprocesses (Dart shell mostly)
                ▼
     PageLoader HTTP/1.1 + HTTP/2 + optional HTTP/3, cache, cookies,
     CSP/CORS/HSTS/SRI, proxy/SOCKS5, Service Worker shell interception
```

Today there is **one OS process** for the browser UI and page engine in the
normal path. `browser/src/bin/sandbox_renderer` and
`app/lib/security/SandboxEngineRenderer` provide an opt-in, read-only sandboxed
render path for simple pages; this is not yet a full multi-process browser
architecture.

## 2. Repository map and ownership

### Rust engine (`engine/`)

| File | Responsibility | Approx size |
|---|---|---|
| `src/html.rs` | HTML5 tree construction via `html5ever`, arena DOM, shadow-root/slot helpers, template/doctype/SVG metadata | ~77 KB |
| `src/layout.rs` | Style computation, cascade, selectors, flex/grid/table/positioned/sticky/clip metadata, accessibility metadata, scene boxes | ~893 KB |
| `src/css_compat.rs` | CSS Syntax Level 3 helpers, escapes, content/counters, value validation | — |
| `src/js/mod.rs` | Script execution orchestration, content/background realms, request/timer/dynamic-asset queues | ~121 KB |
| `src/js/boa_runtime.rs` | Boa 0.22 prelude and native DOM/BOM/Web APIs (Fetch/XHR, URL, observers, Canvas/WebGL/WebGPU, WASM, MSE/EME, etc.) | ~1.28 MB |
| `src/scene.rs` | `Scene`/`SceneBox`/`BoxKind`/`BoxMeta`, JSON and compact binary serialization | ~53 KB |
| `src/ffi.rs` | Engine state and C ABI exports for the Dart shell | — |
| `src/media.rs` | FFmpeg player subprocess, recording, MSE session + external-key decrypt | — |
| `src/drm.rs` | Widevine L3/WVD, PSSH/CENC/codec matrix, license/crypto logic | — |
| `src/ext.rs` | Extension block rules and injected content/background scripts | — |
| `src/bin/sandbox_helper.rs` | Linux `no_new_privs`, seccomp profiles, namespaces/rlimits/root/cwd, supervisor JSON-lines protocol | — |
| `src/bin/sandbox_renderer.rs` | Real HTML/JS/layout JSON-lines renderer worker | — |
| `src/bin/engine_bench.rs` | Engine benchmark harness (phase performance work) | — |

The crate exposes 99+ `#[no_mangle] pub extern "C"` functions from `ffi.rs`
(engine lifecycle, HTML/stylesheet/JS/scene, cookies/storage, fetch/submission
queues, WebSocket/SSE/MSE/EME/Worker/ServiceWorker queues, dynamic assets,
scroll sync, extension rules). The Dart bridge is
`app/lib/engine/engine.dart` (`BrowserEngine` + 85-field `SceneBox` model).

### Flutter shell (`app/`)

| Area | Files | Current role |
|---|---|---|
| UI/renderer | `lib/ui/home_page.dart`, `scene_compositor.dart`, `canvas_painter.dart`, `home_screen.dart` | Browser chrome, scene planning, painting via Flutter `CustomPainter`/`Canvas`, scroll/sticky/clip, forms/overlays, canvas replay/GPU shader path |
| Engine bridge | `lib/engine/engine.dart` | `dart:ffi` bindings, `EngineScene`/`SceneBox` JSON parsing, FFI helper calls |
| Networking | `lib/net/page_loader.dart`, `http2_client.dart`, `hpack.dart`, `security.dart`, `integrity.dart`, `socks5*.dart`, `realtime_bridge.dart`, `dynamic_asset_loader.dart`, `http3/**` | Page/resource loading, HTTP/2 framing, optional HTTP/3/QUIC/TLS 1.3, CSP/CORS/HSTS/SRI, cache/cookies, proxies, worker/SSE/WS bridges, SW interception |
| Media | `lib/media/**`, `lib/audio/**` | FFmpeg/native MSE/CDM channels, EME bridge, native MSE frame surface, ALSA/Pulse/FFmpeg audio, WebAudio PCM graphs |
| DRM | `lib/drm/**`, `lib/media/*cdm*` | Widevine WVD/CENC helpers, FairPlay/PlayReady codecs, persistent license store, mock license server, license service |
| Security | `lib/security/**` | Site isolation model, sandbox policy/supervisor/protocol, sandbox renderer, download scanner, sanitizer, safe browsing, permissions |
| Workers | `lib/workers/**` | Isolate Workers, Service Worker host/isolate, clone/framing protocol, busy-period scheduler |
| DevTools/agent | `lib/devtools/**`, `lib/ui/engine_mode_sheet.dart` | In-app DevTools sheet, MCP stdio/HTTP server + tools, CDP HTTP/WebSocket subset, headless sessions |
| Platform | `lib/platform/**`, `android/`, `windows/`, `linux/`, `macos/`, `ios/` | Native WebView/CDM/MSE/keystore plugins and Flutter runners; Linux runtime build is verified here, other platform sources are largely static-checked |

### Tests/scripts

- `engine/tests/fuzz_smoke.rs` (300 malformed cases + targeted edges)
- `app/test/` (87 Dart test files; most recent verified run: 1180 tests passed)
- `app/tool/`: `conformance_test.dart` (63 checks), `wpt_suite.dart` (52
  project micro-tests — **not** upstream Web Platform Tests),
  `wpt_runner.dart` (WPT-style HTML/testharness runner; local adapter fixtures
  only), `compat_suite.dart` (21 cases / 84 checks), `live_smoke.dart`,
  `perf_budget.dart`, `a11y_audit.dart`, `browser_mcp_server.dart`,
  `bench_suite.dart` (phase work; incomplete)
- `scripts/`: screenshot regression, sandbox demo, packaging, build scripts,
  static plugin checks (`check_cdm_plugins.sh`, `check_webview_plugins.sh`,
  `check_mse_plugins.sh`, `check_keystore_plugins.sh`,
  `check_gpu_surface_linux.sh`), `fetch_wpt_subset.sh` (downloads WPT subsets
  only; does not run them)
- `.github/workflows/build.yml`: Linux, Windows, Android jobs (Linux build is
  reproducible in this environment; Windows/Android jobs are CI definitions and
  have not been executed on real hosts in this workspace).

## 3. Current rendering pipeline (evidence)

1. `PageLoader.fetch` obtains HTML, CSS, module graph, resources and runs
   security policy/cache/SW logic in Dart.
2. Dart calls `BrowserEngine.loadHtml` → `engine_load_html` in `ffi.rs`.
3. Rust parses HTML (`html5ever` → `Document`), runs page/content scripts in Boa
   (dedicated OS thread), computes styles/layout (`layout_with_css_sized`), and
   stores a `Scene`/`SceneBox` list. Layout output is a **flat scene box list**
   with per-box paint/layout metadata (`clip`, `clipCorners`, stacking context,
   sticky/scroll metadata, ARIA fields, etc.).
4. Dart receives the scene via `engine_scene_json` (or the new compact binary
   path from phase work) and `EngineScene.fromJson` in `engine.dart`.
5. `HomePage`/`_CompositedPage` → `SceneCompositor` computes `ScenePlan`, clip
   transforms, scroll/sticky transforms, tile/dynamic layer partitions; Flutter
   paints boxes with `ScenePainter`/`CustomPainter`, `canvas_painter.dart`, and
   interactive overlays/forms/semantics. `RepaintBoundary`, Flutter Impeller/
   Skia GPU rasterization and image cache do the actual pixels; production page
   rendering still uses Flutter. An optional feature-gated Rust `wgpu` offscreen
   pipeline (`renderer_wgpu.rs`) integrates native `text_engine` glyphs,
   `path_tessellator` SVG paths and `image_cache` decoded images in its probe,
   and a Linux `FlPixelBufferTexture` readback plugin exists, but neither is
   wired into default `HomePage` painting yet.
6. Video/media frames are painted by Flutter overlays/cards (FFmpeg decoded
   RGBA or native MSE frame surface); Canvas 2D/WebGL/WebGPU commands can use
   the software rasterizer or a Flutter FragmentProgram/ImageShader GPU helper.

### Current scene/display representation

`Scene` has `width`, `height`, `background`, `boxes: Vec<SceneBox>`.
`SceneBox` has 29 Rust fields (85 Dart parsed fields, including nested
`BoxMeta`) and `BoxKind` variants: `Text`, `Block`, `Video`, `Frame`, `Canvas`,
`Image`, `Input`, `Button`, `Select`, `Svg`. Paint metadata is encoded as
strings/optional fields (colors, filters, clip-path, background image/gradient,
transforms, animations), and WebGL/Canvas operations are serialized command
strings (`canvasCommands`) replayed in Dart. This JSON/string representation is
the main visual-output boundary and a known performance/interoperability
bottleneck.

## 4. Target layered architecture

```
DOM (arena Document, shadow trees, forms)
  └─ Style engine (computed styles, cascade, custom props, containment)
       └─ Layout tree (box tree, fragments, containing blocks, layers)
            └─ Paint / DisplayList (typed, versioned command stream)
                 ├─ FlutterSceneBackend -> Scene/DisplayList -> CustomPainter
                 └─ WgpuBackend -> wgpu device/queue/pipelines -> texture/surface
                      └─ Platform presentation (Android Surface/Vulkan,
                         Windows D3D12/Vulkan, Linux Vulkan/lavapipe)
```

Rules:
- Only one HTML parser, style system and layout engine. Renderers consume the
  same typed `DisplayList`; no browser logic is duplicated in Dart or wgpu.
- Keep scene JSON/binary FFI operational throughout migration.
- Browser UI (tabs, address bar, sheets, player overlay, DevTools) remains
  Flutter; page rendering becomes independently switchable between
  `FlutterScene` and `Wgpu` via a runtime setting/feature flag.
- Rust renderer module is feature-gated (`wgpu` optional) so existing builds
  remain green without network/GPU setup.

### Renderer abstraction contract (Phase 1 design)

A renderer-independent `Renderer` trait in Rust with lifecycle methods:
`initialize(config) -> Result<RendererInfo>`, `resize(width, height,
scale_factor)`, `render(&DisplayList, FrameInfo) -> RenderStats`, `present()`,
`create_texture/update_texture/destroy_texture`, `recover_device()`,
`poll_device_status()`, `shutdown()`. `DisplayList` is typed, versioned and
serializable for FFI/tests; commands cover rectangles, borders/rounded clips,
text/glyphs, images, SVG paths, gradients/filters/blend/masks, transforms,
layers and canvas command streams. Existing Flutter `CustomPainter` path is
adapted by `FlutterSceneBackend` (initially scene boxes; later consumes the
typed list directly). The wgpu backend is an **offscreen prototype first**
(texture → readback / platform texture; not a surface swapchain) so it can be
verified headlessly on Linux and then grow platform interop.

## 5. Platform target notes

- **Linux (verified environment):** Flutter Linux release build with Impeller
  OpenGLES; Vulkan loader (`libvulkan.so.1`) and Mesa `libvulkan_lvp.so`
  present in this PRoot container, no `/dev/dri`; software Vulkan/lavapipe is
  the likely adapter path for a wgpu prototype. No `vulkaninfo` binary.
- **Android:** Flutter shell + `jniLibs` engine build scripts/CI; native
  WebView/CDM/MSE/keystore Kotlin sources static-checked only; no APK/device
  verification here. Target wgpu backend: Vulkan (with GLES fallback at the
  platform level if needed), Flutter texture/SurfaceTexture bridging.
- **Windows:** Flutter runner with WebView2/MSE/CDM/keystore C++ sources
  static-checked; no MSVC build/runtime available here. Target: D3D12 primary,
  Vulkan fallback, Flutter Windows texture/GPU interop.
- **macOS/iOS:** WKWebView/keystore project scaffolding added; no Xcode/Swift
  build here (out of this task's current target platforms, retained for
  future).

## 6. Build and verification commands

```bash
# Rust
cd engine
export PATH=/root/.cargo/bin:$PATH CARGO_HOME=/root/.cargo RUSTUP_HOME=/root/.rustup
cargo test --lib
cargo test --test fuzz_smoke
cargo build --release

# Flutter
cd app
../scripts/fl.sh analyze --no-pub
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  ../scripts/fl.sh test --no-pub

# Verification harnesses
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  dart run tool/conformance_test.dart
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  dart run tool/wpt_suite.dart
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  dart run tool/compat_suite.dart
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  dart run tool/wpt_runner.dart --wpt-dir ../testdata/wpt_adapter
bash ../scripts/check_gpu_surface_linux.sh
bash ../scripts/screenshot_suite.sh
( cd ../engine && cargo test --features wgpu --lib --test wgpu_proto )
```

## 7. Phased roadmap (summary)

0. Repository audit and evidence documents (this document set).
1. Typed `DisplayList` + `Renderer` trait + Flutter adapter + FFI/runtime
   setting, preserving scene JSON.
2. Optional `wgpu` offscreen renderer prototype: adapter/device detection,
   test scene, resize, device-loss/cleanup, timings; then browser graphics
   pipeline (shapes, images, clips, transforms, text/glyph atlas).
3. Flutter platform GPU texture/surface interop (Linux → Android → Windows),
   frame synchronization and lifecycle.
4. Incremental style/layout/paint invalidation, layer tree, scroll anchoring,
   full CSS modern layout and animations, image/SVG/font caches.
5. Standards compatibility (HTML/CSS/DOM/JS/Web APIs) with upstream WPT/
   Test262 suites and real-site gap tracking.
6. Networking engine hardening (HTTP/2/3, TLS/PKI, DNS/DoH, cache/cookies,
   consistent origin policy across documents/iframes/workers/SW/fetch).
7. Real multi-process model (browser/renderer/GPU/network/media), IPC,
   per-site isolation, crash recovery, platform sandboxes.
8. Web graphics/media/WebRTC/WebAudio/DRM with native backends and honest
   vendor CDM boundaries.
9. Extensions/DevTools/CDP/remote debugging/profiles/accessibility.
10. WPT/Test262/perf benchmarks against Chromium/Firefox on identical hardware.
11. Production packaging, update/diagnostics, Android/Windows/Linux runtime
    verification and dashboard.

## 8. Known risks and non-goals for this phase

- Do not replace Boa without a documented compatibility/performance/security/
  licensing evaluation (Boa current: interpreter, no JIT; fastest path to
  correctness for now, performance work continues in phase tasks).
- Do not claim Chromium/Gecko feature parity from project checklist counts;
  this repository still lacks full standards conformance evidence, a default
  GPU browser renderer/presentation path, real multi-process isolation and
  device-verified platform media/DRM.
- Do not regress the existing Flutter renderer or scene JSON consumers while
  introducing the renderer abstraction/wgpu prototype.

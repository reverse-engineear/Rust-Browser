# Renderer Migration Plan — Flutter CustomPainter → Renderer Abstraction → wgpu

Status: **Phase 1 abstraction complete; Phase 2 offscreen graphics pipeline
(including native text shaping/glyph-atlas text, image decode, and SVG path
tessellation) is integrated in the optional offscreen wgpu probe/renderer;
Phase 3 Linux texture presenter static-checked; Phase 4 incremental layout
cache partial; Phase 5 WPT-style local runner added**. The production default
remains the existing Flutter `CustomPainter` renderer until the wgpu path is
wired into `HomePage`/platform presentation and passes visual regression,
correctness, cleanup and performance gates.

## 1. Hard constraints

- Keep the existing Flutter renderer operational and default.
- One HTML parser, one style/layout engine, one scene/display-list model.
- Do not duplicate HTML/CSS/layout in Dart or wgpu backends.
- Keep `engine_scene_json` and consumers working during migration; add typed
  renderer data alongside it.
- wgpu is optional/feature-gated and selected at runtime/feature flag.
- No false completion: an adapter probe or compiled stub is not a prototype;
  the prototype must render actual pixels and be measured.
- Browser chrome/UI stays Flutter; page rendering becomes independently
  switchable.
- Preserve working Android/Windows/Linux compatibility paths.

## 2. Current renderer path (baseline)

```
PageLoader.fetch() [Dart]
  -> BrowserEngine.loadHtml() [dart:ffi engine_load_html]
      -> html5ever Document
      -> Boa scripts / DOM / Web APIs
      -> layout_with_css_sized() -> Scene { boxes: Vec<SceneBox> }
  -> engine_scene_json() / binary scene FFI
  -> EngineScene / SceneBox [app/lib/engine/engine.dart]
  -> HomePage / _CompositedPage
  -> SceneCompositor.plan(scene) -> ScenePlan
       (clips, sticky/scroll transforms, fixed/dynamic/flow layers)
  -> ScenePainter(CustomPainter) + canvas_painter.dart + overlays
  -> Flutter/Skia/Impeller GPU rasterization
```

Relevant files:
- Rust: `engine/src/scene.rs`, `engine/src/ffi.rs`, `engine/src/layout.rs`
- Dart: `app/lib/engine/engine.dart`, `app/lib/ui/scene_compositor.dart`,
  `app/lib/ui/home_page.dart`, `app/lib/ui/canvas_painter.dart`
- Canvas software/GPU helpers: `app/lib/canvas/**`

Problems with the current boundary:
1. Paint data is serialized as a large JSON string (85 Dart fields per box,
   string-encoded commands), parsed back into Dart objects every layout.
2. Scene boxes are a flat list with paint semantics reconstructed by Dart
   (clips, transforms, layer ordering, canvas command replay).
3. No renderer trait/lifecycle abstraction; pixels are only produced by Flutter
   `CustomPainter`, so a native GPU renderer cannot be swapped in or benchmarked
   independently.
4. No GPU device/surface ownership, device-loss recovery, glyph atlas, render
   command batching or GPU frame metrics.

## 3. Target renderer-independent pipeline

```
DOM (arena) ──> ComputedStyle ──> LayoutTree ──> Paint/FragmentTree
                                                │
                                                ▼
                                    Typed DisplayList (versioned)
                                     │                      │
                          FlutterSceneBackend      WgpuRenderer (Rust)
                                   │                      │
                          EngineScene / Dart       wgpu Texture / Surface
                                   │                      │
                          CustomPainter              platform texture/
                          (existing default)         swapchain presentation
```

### 3.1 Typed rendering data

Introduce `engine/src/display_list.rs` with:
- `DisplayList { version, width, height, background, commands, resources, stats }`
- Typed `PaintCommand` variants, initially covering what the current scene
  emits, then expanding:
  - `Rect`, `RRect`, `Border`, `Shadow`, `BackgroundGradient`
  - `Text` (glyph run/text ref, font metrics, direction/bidi info, selection
    metadata, color/decoration)
  - `Image` (resource id/url rect, fit, clip, filters)
  - `Path` (SVG path primitives/commands, fill/stroke)
  - `ClipRect`, `ClipRRect`, `ClipPath`, `Transform`, `Opacity`, `Layer`
  - `Canvas2D`/`WebGL`/`WebGPU` command stream reference
  - `Video`/`Canvas` placeholder resource commands
- `ResourceTable` (images/fonts/shaders/textures) with stable IDs so backends
  can cache GPU resources across frames.
- Compatibility adapter `Scene::to_display_list()` (and reverse/adapter for
  FlutterSceneBackend initially using `Scene` boxes) so the layout engine and
  existing JSON/binary API remain intact.

### 3.2 Renderer trait (Rust abstraction)

New `engine/src/renderer.rs`:

```rust
pub trait Renderer {
    fn backend_kind(&self) -> RendererKind;
    fn initialize(&mut self, config: RendererConfig) -> Result<RendererInfo, RenderError>;
    fn resize(&mut self, width: u32, height: u32, scale_factor: f32) -> Result<(), RenderError>;
    fn render(&mut self, list: &DisplayList, frame: FrameInfo) -> Result<RenderStats, RenderError>;
    fn present(&mut self) -> Result<PresentStats, RenderError>;
    fn create_texture(&mut self, desc: TextureDesc) -> Result<ResourceId, RenderError>;
    fn update_texture(&mut self, id: ResourceId, data: &[u8]) -> Result<(), RenderError>;
    fn destroy_resource(&mut self, id: ResourceId);
    fn recover_device(&mut self) -> Result<(), RenderError>;
    fn poll_status(&mut self) -> RendererStatus;
    fn shutdown(&mut self);
}
```

Backends:
- `FlutterSceneBackend`: adapter/coordinator exposing the same lifecycle and
  stats; actual painting stays in Flutter `ScenePainter`/`CustomPainter`. In
  Phase 1 the shell consumes `DisplayList`/scene via existing bridge. No Rust
  pixels are drawn by this backend.
- `WgpuRenderer` (feature `wgpu`): actual `wgpu::Instance`/`Adapter`/`Device`/
  `Queue`, offscreen render target texture + readback initially; later platform
  surface/texture registration.

FFI additions (versioned, additive):
- `engine_renderer_info()` → JSON/binary capability/backend info
- `engine_renderer_select(kind)` / `engine_renderer_select_runtime(...)`
- `engine_renderer_render_offscreen(width,height,html,css)` prototype helper or
  explicit display-list render API
- `engine_renderer_readback()` → RGBA/PNG buffer + stats; `engine_renderer_resize`
- All pointer/length/bounds validated like existing FFI; old exports untouched.

### 3.3 Feature flags and runtime selection

- Cargo feature `wgpu` (optional dependency) → builds `WgpuRenderer`; default
  existing build does not require wgpu/Vulkan.
- Runtime setting persisted in `browser_data.json` / dev environment variable
  `RUST_BROWSER_RENDERER=flutterscene|wgpu|wgpu-offscreen`; default
  `flutterscene`.
- Capability probe reports adapter/backend/limits/fallbacks honestly; if wgpu
  is unavailable or fails, fall back to Flutter with a visible/audited reason
  (never silently claim GPU mode).

## 4. Phase 1 deliverables (smallest working increment)

1. `display_list.rs` typed model + `Scene` conversion/validation + serialization
   tests; versioned binary/JSON roundtrip.
2. `renderer.rs` lifecycle trait + `RendererKind`, `RendererConfig`,
   `RenderStats`, `RendererStatus`, `RendererCapabilities`; mock backend tests.
3. `FlutterSceneBackend` adapter implementing lifecycle/stats without changing
   painting output; FFI `engine_renderer_info`/select/info tests.
4. Dart `RendererBridge` (engine.dart) optional FFI bindings + runtime setting
   plumbing; default remains Flutter; no home_page paint path regression.
5. Tests: Rust display-list/lifecycle/validation/fallback; Dart parsing/FFI
   selection fallback; existing scene/screenshot tests unchanged.

## 5. Phase 2 deliverables — wgpu offscreen prototype (gate)

Environment evidence: aarch64 Linux PRoot, 8 CPU, ~11.7 GB RAM, no `/dev/dri`,
`libvulkan.so.1` + Mesa `libvulkan_lvp.so` present, no `vulkaninfo` binary.
First target platform is **Linux offscreen** using Vulkan/lavapipe if available.

Prototype scope:
- Add `wgpu` crate (pinned version; document licensing/feature flags/MSRV).
- Enumerate adapters (`wgpu::Instance::enumerate_adapters(Backends::all())`),
  select high-performance/fallback software adapter; report adapter name,
  backend, type (Discrete/Integrated/Cpu) honestly.
- Request device/queue with downlevel defaults; handle failure; no panic.
- Render a deterministic test scene (solid rects, rounded rect, linear
  gradient, clip rect, image/texture, triangle/path fill, text placeholder or
  shaped glyph path if feasible) into an offscreen `wgpu::Texture` (RGBA8),
  read back pixels; save PPM/PNG; validate non-background pixel coverage and
  hash/screenshot comparison against expected/Flutter reference.
- Resize: recreate surface/texture at new dimensions, render/readback again.
- Device loss: simulate/route device-lost status → `recover_device()` creates
  new device; test no panic/stale resources.
- Cleanup: drop textures/buffers/pipelines/device and verify no leaks/panics;
  repeated render loop timing and memory.
- Measurements: adapter detection ms, device init ms, render CPU/GPU ms over N
  frames (median/p95), readback ms, CPU/memory; compare with Flutter paint stats
  for equivalent scene where possible. Report actual numbers, not claims.
- CLI/example (`engine/src/bin/wgpu_probe.rs`) and Rust integration tests
  (`engine/tests/wgpu_proto.rs`, feature-gated/skip cleanly if no adapter).

Acceptance gate before touching default renderer:
1. Real adapter detection (or explicit honest `NoAdapter` fallback; prototype
   only passes actual rendering if adapter works).
2. Pixel output verified by tests/reference hash.
3. Resize produces correct dimensions/output.
4. Device-loss/recovery test passes.
5. Clean shutdown repeated runs without crash/leak.
6. Timings/RSS recorded in `docs/PERFORMANCE_BASELINE.md`.
7. Existing Flutter tests/screenshots/live still pass with wgpu feature off and
   on.

## 6. Phase 3 — Flutter platform GPU integration

Abstraction `PlatformGpuSurface` (Dart/native channel):
- `initialize(surfaceDescriptor)`, `resize`, `present(frameHandle)`,
  `createTexture`, `updateTexture`, `destroy`, `notifyLifecycle`,
  `recoverDevice`, `shutdown`.
- Platform-specific first, zero-copy only where proven:
  - **Linux:** Flutter Linux embedder texture registrar (`FlTextureRegistrar` /
    `FlPixelBufferTexture`/GL texture) or offscreen readback bridge if direct
    OpenGL/Vulkan sharing isn't available; verify on X11/Wayland/Xvfb.
  - **Android:** Flutter `SurfaceTexture`/`TextureRegistry` + Vulkan/GLES
    external memory/AHardwareBuffer where API/device supports; fallback
    readback; verify lifecycle/rotation/background.
  - **Windows:** Flutter Windows texture interop (D3D11/D3D12 shared handle or
    platform view) with fallback readback; test on real Windows host.
- Frame synchronization (fence/sequence, vsync, present mode), input remains
  Flutter → DOM/JS path; keep Flutter UI on top/below via existing overlay.
- No claim of zero-copy until measured on each platform.

## 7. Phase 4+ rendering engine improvements

- Incremental style recalc/layout/paint invalidation; dirty-region/layer tree.
- Text shaping/rasterization: evaluate mature Rust crates (e.g. `cosmic-text`/
  `swash`/`fontdue`/`harfbuzz` bindings) with licensing/Android/Windows/Linux
  support audit; glyph atlas, bidi/complex scripts (Bengali/Arabic), subpixel
  positioning; compare text quality/timing with Flutter/Skia, not assume GPU
  makes text faster.
- SVG parser/rasterizer, image decode/cache (PNG/JPEG/WebP), gradients,
  shadows, clips, masks, filters, blend modes, transforms, layers, CSS
  animations/transitions, canvas/WebGL/WebGPU backend integration.
- Paint invalidation/scroll anchoring/layer tree via typed display list.

## 8. Rollback and test strategy

- Keep old renderer default until all gates pass; runtime switch can revert
  instantly.
- Screenshot regression: add new fixtures for every new graphics feature with
  per-backend baseline tolerance and pixel-diff reports.
- Tests: Rust unit/display-list/render lifecycle/GPU integration; Dart
  renderer-bridge tests; Flutter widget/screenshot; live pages; fuzz.
- Every phase updates `TASKS.md`, `docs/PERFORMANCE_BASELINE.md` and this plan
  with measured results and honest remaining gaps.

## 9. Phase 1/2 prototype status (implemented in this phase)

Implemented files:
- `engine/src/display_list.rs` — typed `DisplayList`/`PaintCommand`/resources/
  stats, `Scene::to_display_list` adapter, validation, unit tests.
- `engine/src/renderer.rs` — lifecycle trait (`initialize`, `resize`, `render`,
  `present`, texture resource methods, `recover_device`, `poll_status`,
  `shutdown`), capabilities/info/stats/status types, `FlutterSceneBackend`
  adapter, feature-gated fallback selection, unit tests.
- `engine/src/renderer_ffi.rs` — additive FFI: `engine_renderer_info_json`,
  `engine_renderer_probe_wgpu_json`, `engine_renderer_select`,
  `engine_renderer_reset`, `engine_renderer_smoke_json`.
- `engine/src/renderer_wgpu.rs` — optional (`--features wgpu`) real wgpu
  offscreen renderer prototype: adapter enumeration/selection, device/queue,
  WGSL quad pipeline, RGBA8 target, readback, resize, simulated device
  loss/recovery, cleanup, stats, unit tests.
- `engine/src/bin/wgpu_probe.rs` — standalone prototype probe (args
  `--width --height --frames --out --software --json`).
- `engine/tests/wgpu_proto.rs` — feature-gated integration gate (real adapter
  render/resize/device-loss/recovery/cleanup).
- Unit test in `renderer_wgpu.rs` also proves the real chain
  `HTML -> html5ever layout -> Scene -> DisplayList -> wgpu RGBA readback`
  (red/blue positioned boxes pixel-verified).
- `app/lib/engine/renderer_bridge.dart` + `app/test/renderer_bridge_test.dart`
  — Dart FFI capability/selection/smoke bridge with graceful old-library
  fallback.

Prototype proof measured in this workspace (Linux aarch64 PRoot, no `/dev/dri`,
Mesa lavapipe Vulkan CPU adapter; release build `--features wgpu`):
- Adapter: `llvmpipe (LLVM 22.1.2, 128 bits)`, backend `wgpu_vulkan`,
  device type `cpu`, max texture 16384.
- Actual output verified: 320×240 RGBA readback, white background, red/blue
  blocks and clipped green block pixels match expected values; PPM/PNG saved
  (`/tmp/opencode/wgpu_probe_release.ppm` / `.png`), checksum
  `f668ae53b2f928e3`.
- 15-frame timings (release, this CPU adapter): engine init median ~1.8 s
  (first run; includes Vulkan/lavapipe startup), frame median **8.44 ms**,
  p95 18.32 ms; Rust CPU prepare median 8 µs, wgpu render median 418 µs,
  readback median 7.90 ms. Readback dominates offscreen CPU adapter cost;
  this is not hardware GPU or platform-present timing.
- Resize 320×240→640×480: pass; simulated device loss blocks render, recovery
  recreates device/GPU state and renders: pass; repeated shutdown/cleanup:
  pass. `wgpu_proto` integration test passes; existing Flutter renderer/default
  build remains unchanged when feature is off.

## 9b. Phase 2/3/4/5 follow-up status (2026-12-29)

This is incremental progress, not Phase 2/3/4/5 completion. Nothing here is
wired into the production Flutter page renderer by default.

### wgpu offscreen graphics pipeline (Phase 2, partial)
- `engine/src/renderer_wgpu.rs` now implements SDF rounded rectangles/borders
  with per-corner radii, solid fills, two-stop linear/radial gradients, soft
  SDF shadows, opacity, source-over plus multiply/screen/overlay/darken/lighten/
  plus-lighter blending, nested clip stack (including rounded clips), 2D affine
  transforms, alpha triangle/path submission, basic SVG shapes
  (`rect`/`circle`/`line`), RGBA8 texture upload/update/destroy, image boxes
  with `object-fit`/tint/opacity, per-frame batching, bounded vertex/index/
  texture caps, resize, and device-loss recovery preserving CPU texture
  backups within the cap.
- Verified by `cargo test --features wgpu --lib --test wgpu_proto`: renderer
  unit tests (now **12**, including native text/path/decoded-image pixel tests)
  + 3 `wgpu_proto` integration tests pass, and the real chain
  `HTML -> html5ever layout -> Scene -> DisplayList -> wgpu` readback test
  passes on the Linux Mesa lavapipe CPU Vulkan adapter.
- Release probe `demo` scene (`wgpu_probe --width 640 --height 480 --frames 15
  --scene demo --json`, llvmpipe CPU adapter): checksum `70815ca9ba1c1e4b`;
  frame median **8.26 ms**, p95 12.12 ms; CPU prepare 50 µs, wgpu render 543 µs,
  readback 7.36 ms; 6 draw calls / 9 primitives / 36 vertices / 1 texture.
  Readback on the software CPU adapter dominates; these are **not**
  hardware-GPU or platform-present numbers.
- **Integrated scene (this step):** `--scene integrated` (640×480) adds native
  text (`text_engine`: source font + glyph atlas), full SVG path tessellation
  (`path_tessellator`), and PNG decode/upload through `image_cache`
  (`upload_encoded_image`) to the same display list. Pixel checks verify decoded
  image color, SVG path fill/outside pixels and dark glyph coverage; release
  640×480/15-frame probe: checksum `83ab83de8246dc78`, frame median
  **10.88 ms** (CPU prepare 858 µs, render 713 µs, readback 9.33 ms),
  imageDecodeOk/svgPathOk/textOk all true. Full numbers in
  `docs/PERFORMANCE_BASELINE.md` §2c.
- Still missing: font family/bold/italic face selection, subpixel/color
  glyphs, Bengali complex-script verification (no font installed here),
  filters/masks/layers, and platform surface presentation.

### Supporting Rust modules (Phase 2, now wired into offscreen wgpu)
- `engine/src/text_engine.rs`: font database with explicit font bytes/files,
  `fontdue` rasterization, `rustybuzz` shaping, `unicode-bidi` visual runs
  (auto/LTR/RTL), line wrapping, left/right/center/justify alignment, and a
  bounded shelf-packed glyph atlas with dirty rectangles, versioning, LRU
  ordering and full-reset eviction. **6 tests pass** with system DejaVu/FreeSans
  fonts (tests skip cleanly if no font is available). `ShapedGlyph.y` /
  `ShapedLine.baseline` are absolute from text top; the renderer converts
  atlas coverage to an RGBA texture and emits glyph quads from atlas rects. No
  Bengali font is installed in this environment, so Bengali shaping quality is
  not verified here.
- `engine/src/image_cache.rs`: PNG/JPEG/WebP/GIF decode, dimension/byte caps,
  LRU cache, resource table and thread-safety tests; **21 tests pass**.
  `WgpuRenderer::upload_encoded_image` decodes bytes and uploads a URI-bound
  texture; invalid/oversized data fails without allocating a resource.
- `engine/src/path_tessellator.rs`: SVG path command parser plus `lyon`
  fill/stroke tessellation, transforms and basic SVG shapes; **9 tests pass**.
  `paint_svg_shapes` now tessellates `SvgShape::Path` (fill + stroke, viewBox
  mapping, shape transform) and feeds triangles into the renderer pipeline.
- Known limitations: renderer uses one configured font face (no CSS family/
  bold/italic matching), full-screen atlas upload on dirty, 1024² atlas,
  unbounded per-path tessellation capped at 100k vertices/200k indices per
  shape, and no text/image/path caching across frames yet.

### Linux Flutter GPU surface presenter (Phase 3, static-checked only)
- `engine/src/gpu_surface.rs` + `app/lib/platform/gpu_surface.dart` implement
  capability probing, surface/texture lifecycle, backpressure, readback and
  fallback; Rust 13 tests + Flutter 23 tests pass.
- `app/linux/runner/gpu_surface_plugin.cc` registers an
  `FlPixelBufferTexture`/`FlTextureRegistrar` readback presenter on the
  `rust_browser/gpu_surface` channel; `scripts/check_gpu_surface_linux.sh`
  passes **178 static checks** (including g++ syntax checks). This is readback,
  not zero-copy, and it has **not** been exercised live on X11/Wayland or wired
  into `HomePage`; no Android/Windows GPU surface implementation yet.

### Incremental layout cache (Phase 4, partial)
- `engine/src/html.rs` tracks document revision/dirty nodes with a fingerprint
  fallback; `engine/src/layout.rs` adds `LayoutCache`; `engine/src/ffi.rs`
  reuses cached scene JSON/layout freshness and exposes diagnostics.
- `incremental_layout` integration tests **5 pass**; html unit tests cover
  revision/dirty/fingerprint behavior. Whole-document invalidation is still
  used on mutation, and paint/layer invalidation is not implemented.

### WPT-style runner (Phase 5, local fixtures only)
- `app/tool/wpt_runner.dart`, `app/test/wpt_runner_test.dart`,
  `scripts/fetch_wpt_subset.sh`, and `app/docs/wpt.md` add an HTML
  `testharness.js` runner with local HTTP server, async/timer/fetch pumping,
  JSON reporting and baseline comparison. **17 Flutter tests pass**.
- Local `testdata/wpt_adapter` run: 7 files discovered, 5 passed, 1 expected
  failure (`fail-example.html`), 1 unsupported (`testdriver.js`); 12 tests
  total (11 pass, 1 expected fail, 0 timeouts). This is a WPT-compatible runner
  and tiny local fixture set, not upstream WPT coverage; no upstream WPT subset
  was fetched/run in this environment.

## 10. Immediate feasibility risks

- wgpu 27.0.1 dependency tree builds in this workspace (release build minutes,
  not benchmarked); binary size, cross-platform feature parity and MSRV still
  need an audit before enabling by default.
- PRoot/no `/dev/dri` may allow lavapipe CPU Vulkan only; results must label
  adapter type honestly and not be presented as hardware GPU performance.
- Flutter Linux texture registration APIs vary by Flutter version; if direct
  surface sharing is unavailable, fallback offscreen readback is slower and
  must be measured.
- GPU text is now wired for one configured DejaVu/FreeSans face and basic
  Latin/mixed-bidi tests; Bengali complex shaping, font family/bold/italic
  matching, subpixel/color glyphs and quality parity with Flutter/Skia remain
  unverified.

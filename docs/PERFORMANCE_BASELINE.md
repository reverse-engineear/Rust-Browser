# Performance Baseline — Measured Evidence

Date: 2026-12-27. This document records **actual measurements** from this
workspace and the methodology for tracking progress toward Chromium/Gecko-class
performance. It does not claim parity; no Chromium/Firefox side-by-side run on
identical hardware has been executed yet.

## 1. Test environment

- Host: Linux aarch64 container under PRoot (Termux/Android host userland),
  8 logical CPUs, ~11.7 GB RAM reported by `/proc/meminfo`.
- GPU: no `/dev/dri`; `libvulkan.so.1` and Mesa `libvulkan_lvp.so` (software
  Vulkan/lavapipe) present; no `vulkaninfo`/`glxinfo` binaries.
- Rust: `rustc 1.100.1` / `cargo 1.100.1`.
- Flutter Linux release shell uses Impeller OpenGLES software path in Xvfb for
  screenshots.
- FFmpeg/ffprobe available in PATH; no sound card (ALSA/Pulse probe honest
  unavailable).

## 2. Correctness/test timings observed

These are functional verification timings, not browser benchmarks:

| Suite | Latest observed |
|---|---|
| Rust default `cargo test` (debug, Boa single dedicated thread) | 398 s for lib **331 passed**, plus 2 bin + 5 perf + 3 fuzz + 5 incremental_layout passed in full run (2026-12-29) |
| Rust `cargo test --features wgpu` | lib **392 passed**; integration `wgpu_proto` 3 passed, `incremental_layout` 5 passed, `engine_perf` 5 passed |
| Rust `cargo test --test fuzz_smoke` | 3 passed, 14.82 s in full run (budget 35 s overall / 8 s per case) |
| Rust `cargo test --bins` / perf integration | 2 bin passed, 5 perf tests passed |
| Flutter `fl.sh test --no-pub` | **1180 passed**, ~3–5 min wall (includes 17 WPT-runner tests) |
| Flutter `analyze --no-pub` | clean, 16.4 s |
| Project conformance / compat / WPT-micro | 63/63, 84/84, 52/52 |
| WPT-style local runner (`testdata/wpt_adapter`) | 7 files: 5 pass, 1 expected fail, 1 unsupported; 12 tests (11 pass, 1 expected fail, 0 timeouts) |
| Screenshot regression | 3/3 fixtures (mean abs diff 0.0209 / 0.0294 / 0.0068); Linux release build + sandbox demo pass |

## 2b. Performance work measurements (2026-12-27 batch)

These are same-workspace before/after measurements; they are not Chromium/
Firefox comparisons.

| Work item | Measurement |
|---|---|
| Layout selector hot-path indexing (`layout.rs`/`css_compat.rs`/`html.rs`) | Synthetic 2257 DOM nodes / 800 rules / 900 boxes debug layout: **~1715 ms → ~121 ms (~14× faster)**; layout tests 124 pass |
| Network subresource scheduler + HTTP/2 pool (`page_loader.dart` etc.) | 9 delayed subresources (4 scripts, 3 CSS incl `@import`, 2 images, 70 ms server delay): serialized ~1007–1252 ms → parallel ~428–571 ms (**~2.2–2.4× speedup**), peak concurrency 8; larger 20-resource fixture capped at 4 concurrent server handlers and cache-served repeat with requests==1; network tests 166 pass |
| Flutter compositor/BoxLayerCache (`scene_compositor.dart`/`home_page.dart`) | 1000-box repeated plan requests return identical cached `ScenePlan`; scroll-only nested viewport update causes 0 replans; scrolling 2 of 1000 boxes rebuilds exactly 2 layers and reuses 998; 120 sticky overlays × 40 scroll ticks: `boxLayerBuilds == 0`, `semanticsLayerBuilds == 0`, `paintCalls <= 2`; 80 tests pass |
| Native wgpu offscreen prototype (release, lavapipe CPU Vulkan) | 320×240 15 frames: init ~1.8 s (first run includes lavapipe startup), frame median **8.44 ms**, p95 18.32 ms; CPU prepare 8 µs, render 418 µs, readback **7.90 ms**; pixel checksum `f668ae53b2f928e3`; resize/device-loss/recovery/shutdown pass. Readback/CPU adapter dominates; not hardware GPU. |
| Rust bench/other in-flight performance work | `engine/src/bin/engine_bench.rs` exists; run `./target/release/engine_bench --quick` baseline: layout 500/2000/5000 boxes 4.27/32.06/68.13 ms; CSS 500/2000 rules 5.95/9.17 ms; shadow slots 37.08 ms; scene JSON vs binary 5000 boxes 1001751 B/7.54 ms vs 369066 B/1.82 ms encode (decoded 4.74 ms); Boa JS loop20k 191.3 ms, DOM query 182.7 ms, WASM polyfill sum 221.2 ms; RSS ~31 MB now/~43 MB peak. Full table in `docs/rust_performance.md`. Benchmark suite/worker perf subagents were interrupted by server errors and remain to be completed/retried. |

## 2c. Phase 2/3/4/5 follow-up measurements (2026-12-29)

Same-workspace measurements; still no Chromium/Firefox side-by-side run and no
hardware GPU (`/dev/dri` absent). All wgpu timings are on Mesa lavapipe
llvmpipe CPU Vulkan.

| Work item | Measurement |
|---|---|
| Full wgpu offscreen graphics pipeline (`--features wgpu`, release `wgpu_probe --width 640 --height 480 --frames 15 --scene demo --json`) | Adapter `llvmpipe (LLVM 22.1.2, 128 bits)`, `wgpu_vulkan`, CPU; init 1714.77 ms (includes lavapipe startup), frame median **8260.31 µs**, p95 12115.57 µs; CPU prepare 50 µs, render 543 µs, readback **7356 µs**; 6 draw calls, 9 primitives, 36 vertices, 1 texture; checksum `70815ca9ba1c1e4b`; `pathCheckOk`/`resizedOk`/`lostBlocked`/`recoveredOk`/`texturePreservedOk`/`shutdownOk` all true. Readback dominates; not hardware GPU. Final-source rerun: frame median 8459.43 µs, p95 34282.66 µs, CPU 69 µs, render 709 µs, readback 7527 µs; same checksum. |
| Integrated wgpu scene (native text + SVG path + decoded PNG; release `wgpu_probe --width 640 --height 480 --frames 15 --scene integrated --json`) | Adapter llvmpipe CPU Vulkan; init 1598.65 ms; frame median **10880.62 µs**, p95 14441.72 µs; CPU prepare **858 µs**, render 713 µs, readback **9326 µs**; 9 draw calls, 26 primitives, 103 vertices, 3 textures; `fontsLoaded` 2; checksum `83ab83de8246dc78`; `imageDecodeOk`/`svgPathOk`/`textOk`/`pathCheckOk`/resize/loss/recovery/texture-preserved/shutdown all true. Per-frame shaping + SVG tessellation are not cached yet; readback dominates. |
| wgpu graphics pipeline tests | `cargo test --features wgpu --lib` **392 passed**; feature integration `wgpu_proto` 3 passed, `incremental_layout` 5 passed, `engine_perf` 5 passed. Tests cover SDF primitives/gradients/shadows/blends/triangles/texture fit/tint/clip/transforms/recovery/batching caps plus native text glyph pixels/atlas recovery, SVG path fill/stroke pixels, and decoded PNG upload/render. |
| Incremental layout cache (`html.rs` revision + `LayoutCache` + FFI scene cache) | Debug synthetic 451-box document: full layout ~43.6 ms vs 25 cached scene reads ~54.3 ms (~20× faster per read); whole-document invalidation still used on dirty revisions. |
| Rust text engine (`fontdue`/`rustybuzz`/`unicode-bidi` + glyph atlas) | 6 tests pass with system DejaVu/FreeSans; includes shaping, wrap/alignment, RTL/mixed runs, atlas packing/dirty/eviction. Now wired into offscreen `renderer_wgpu` (`set_font_database`/`load_system_fonts` + 1024² RGBA atlas upload); no Bengali font available in this environment; renderer uses one configured face. |
| Image cache / SVG path tessellation | `image_cache::tests` 21 passed (PNG/JPEG/WebP/GIF, caps, LRU, resource table, concurrency); `path_tessellator::tests` 9 passed (SVG parser, fill/stroke, transforms, shapes). Both wired into offscreen wgpu: `upload_encoded_image` decodes before upload; `SvgShape::Path` is tessellated and emitted through the triangle pipeline. |
| Linux Flutter GPU surface | Rust `gpu_surface` 13 tests + Flutter `gpu_surface_test.dart` 23 tests pass; `scripts/check_gpu_surface_linux.sh` **178 static checks** pass (including g++ syntax). Readback-to-`FlPixelBufferTexture`; no live X11 runtime check and no zero-copy claim. |
| WPT-style runner local adapter fixtures | 7 files: 5 passed, 1 expected failure, 1 unsupported; 12 tests (11 pass, 1 expected fail, 0 timeouts); targeted Flutter tests 17 pass. Local fixture results only, not upstream WPT coverage. |

## 3. Live network smoke timings (network-variable, not apples-to-apples)

From latest completed live run before the final perf batch (bash timeout
limited; log `/tmp/opencode/b20_live.log` etc.). Fetch time includes public
Internet latency; layout time is Rust engine script/layout time in Dart process.

| Site | Fetch ms | Layout ms | Boxes | Height px | Notes |
|---|---:|---:|---:|---:|---|
| example.com | 1046 | 248 | 8 | 585 | OK |
| news.ycombinator.com | 5334 | 420 | 452 | 6248 | OK |
| en.wikipedia.org/wiki/Web_browser | 3133 | 409 | 142 | 4403 | OK |
| github.com | 12619 | 2984 | 883 | 11311 | heavy 2.7 MB CSS |
| google.com | 1317 | 774 | 35 | 952 | OK, dynamic assets/pump |
| bing.com | 1634 | 459 | 23 | 882 | OK after JS strict-global fix |
| html.duckduckgo.com | 2633 | 36 | 99 | 3294 | OK |
| python.org | 6658 | 2340 | 205 | 7791 | OK after currentScript URL fix |
| developer.mozilla.org | 7639 | 314 | 137 | 9949 | earlier run |
| nodejs.org | 19152 | 1404 | 69 | 2084 | slow fetch |
| old.reddit.com | 3020 | 384 | 1 | ~38 | CSP fixed; custom elements still blank |
| BBC / GitHub | 25000 timeout | — | — | — | network timeout at 25 s |

Caveats: public network jitter is large; some runs timed out at 25 s; page HTML
varies by locale/AB tests; no parallel Chromium/Firefox measurement on same
hardware. These numbers are only a regression smoke baseline for the custom
engine, not a competitive benchmark.

## 4. Known performance bottlenecks (audit)

1. **JavaScript**: Boa interpreter (no JIT); heavy scripts dominate Python/
   Node/GitHub/DuckDuckGo layout+JS time; full prelude/lazy chunks per realm;
   global dedicated Boa thread serializes engine JS work per process.
2. **Scene transport**: JSON serialization/deserialization of 85-field boxes
   per layout (compact binary encoder/decoder now added by phase work; future
   typed display list will remove string paint metadata).
3. **Layout/style**: full-page style/layout pass per DOM/JS mutation; CSS rule
   scanning/selector matching and ancestor/chains repeated; incremental
   invalidation not yet implemented.
4. **Networking**: subresource loading loops sequential in PageLoader; cache/
   HTTP2 connection reuse/compression opportunities; public Internet fetch
   timeouts.
5. **Compositor/Flutter**: per-frame plan/transform/widget rebuilds for scenes;
   tile/damage caching improvements in progress; software scene painter vs GPU
   renderer.
6. **Workers isolate**: per-worker BrowserEngine/prelude startup and JSON/base64
   message copies; pooling/binary transfer improvements in progress.
7. **FFI**: string JSON crossing boundary; no zero-copy GPU resource path.

## 5. Baseline measurement tooling

Phase performance work adds/uses:

- `app/tool/perf_budget.dart` — existing timing/RSS/scene budget smoke.
- `app/tool/bench_suite.dart` — synthetic DOM/CSS/JS/WASM/Canvas/page-load
  benchmark with baseline JSON/regression comparison (quick/CI and full modes).
- `engine/src/bin/engine_bench.rs` — Rust HTML/CSS/layout/JS/scene benchmark,
  `--quick`, `--json`, RSS.
- `engine/src/bin/wgpu_probe.rs` — implemented wgpu adapter/device init,
  frame render/readback timings, resize/device-loss/cleanup, pixel checksum
  and JSON output (`--scene demo|integrated`; see §2c).

**Run and record actual outputs of these tools after the current performance
batch lands; do not extrapolate numbers.** Update this document with the
measured table and command outputs.

## 6. Benchmark methodology for Chromium/Firefox comparison (Phase 10)

Required before making any performance claims:
- Identical hardware/OS, thermal state, release builds of Chromium/Firefox and
  this engine; fresh profiles; warmed-up and cold-start runs.
- Cold start, navigation/page load (local HTTP fixtures + controlled live
  pages), JS execution (Speedometer 3-like workloads), DOM manipulation,
  layout ms, paint ms, GPU frame time, scroll FPS/jank, RSS/CPU, battery on
  Android device, tab switch, crash recovery.
- Store raw JSON/CSV and screenshots; report median/p95 and variance; never
  invent numbers or compare debug builds to release Chromium.

## 7. Targets (not guarantees)

- Eliminate JSON scene hot path; target >2× scene transport reduction.
- Incremental layout/style for mutations; avoid full-page work on timers.
- JS engine option evaluation with measured Speedometer-like scores; Boa
  optimizations first, V8/QuickJS/SpiderMonkey trade-off document if needed.
- wgpu offscreen prototype frame time and text quality measured separately
  from Flutter; only claim GPU improvement after visual regression passes.
- 60 fps scroll/animation on representative pages on mid-range Android/desktop
  hardware; measure on real devices (not available in this environment).

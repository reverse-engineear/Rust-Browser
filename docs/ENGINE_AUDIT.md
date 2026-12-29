# Engine Audit — Evidence-Based Status (Phase 0)

Audit date: 2026-12-27. Scope: `/root/rust_browser` (Rust crate `engine/`,
Flutter shell `app/`, scripts, tests, CI, docs). Status categories:

- **Implemented + runtime verified** — code + automated tests and/or real
  runtime execution in this workspace.
- **Implemented, insufficiently tested** — code exists and unit tests/static
  checks pass, but real platform/device/runtime verification is missing.
- **Partially implemented** — meaningful working subset with documented gaps.
- **Scaffold only** — protocol/project/native skeleton, not a working feature
  end-to-end.
- **Not implemented** — no meaningful implementation.

## 1. Measured verification baseline (this workspace)

- Rust tests (2026-12-29): default `cargo test` **331 lib + 2 bin + 5 perf +
  3 fuzz + 5 incremental_layout passed**; `--features wgpu` **392 lib + 3
  wgpu_proto + 5 incremental_layout + 5 perf passed** (fuzz smoke 14.82 s).
- Flutter tests: **1180 passed** (includes 17 WPT-runner tests; 1140 before
  next-phase additions; 1105 at initial audit); `flutter analyze --no-pub`
  clean; Linux release build successful.
- Project harnesses: conformance `63/63`; project WPT micro-suite `52/52`;
  compat suite `84/84`; WPT-style local runner 7 files / 12 tests (11 pass, 1
  expected fail, 1 unsupported); screenshot regression `3/3` (mean abs diff
  0.0209/0.0294/0.0068); Linux sandbox demo pass; CDM static checks 155;
  WebView static checks 378; MSE static checks 325; GPU surface Linux static
  checks 178; keystore static checks pass.
- Live smoke (2026-12-29 latest, release engine, network-dependent): 14 of 16
  sites returned HTTP 200 and rendered non-empty scenes (example.com, Hacker
  News, Wikipedia, GitHub, Google, Bing, DuckDuckGo HTML, Python.org, MDN,
  BBC, rust-lang.org, Node.js, Lobsters, httpbin). W3C and old.reddit returned
  HTTP 403 challenge/blocked bodies (rendered error pages, boxes=0..16;
  confirmed with curl under the same proxy/IP, so remote policy rather than
  engine parsing). Google/BBC emitted non-fatal JS errors (`structuredClone`
  missing / callable TypeError).
- Fixes during this run: Unicode-safe `!important` trimming (GitHub CSS
  panic); 32 MiB Boa worker stack for deep real-world bundles; Boa module
  loader cache keyed by resolved URL/kind/source so circular/self imports
  terminate (MDN's 50 KB `index.*.js` self-import now renders 156 boxes in
  ~1.1 s fetch + ~0.3 s layout); Flutter `_tfed` mask-image builder captured
  the inner widget instead of returning its own LayoutBuilder (MDN's mask
  icons previously caused widget-layout stack overflow in the GUI); SVG 2D
  affine transform converted from 6 values to the 4x4 column-major matrix
  required by Canvas.transform. GUI verified with MDN, example.com and
  Wikipedia screenshots; added SVG transform and circular-module regression
  tests.
- Linux desktop GUI (2026-12-29): built the Flutter Linux release bundle
  (`flutter build linux --release`) using a locally extracted toolchain/sysroot
  (cmake/ninja/pkg-config + GTK3 dev headers; g++ clang shim), staged
  `libwebengine.so`, launched the bundle under Xorg `:0.0`, and verified live
  GUI rendering for `https://example.com/` and `https://en.wikipedia.org/wiki/Web_browser`
  via screenshots. Fixed `ScenePainter._paintSvgBox` passing a 6-entry 2D SVG
  affine directly to `Canvas.transform` (requires 4x4/16 entries), which had
  crashed painting pages containing inline SVG transforms; added a regression
  test in `visual_fidelity_test.dart`.
- Important caveat: these are project tests, not upstream WPT/Test262
  conformance or side-by-side Chromium/Firefox benchmarks.

## 2. Subsystem audit

### 2.1 HTML parsing and Document (`engine/src/html.rs`)

- Status: **Implemented + runtime verified** for HTML5 tree construction via
  `html5ever`; **partially implemented** for exact DOM/node fidelity.
- Evidence: `html::tests` 15 passed; shadow-root/slot helpers; templates
  preserved as serialized HTML; doctype/SVG/MathML namespace and original tag
  metadata; `scripting_enabled = true`; raw-text serialization fixes.
- Gaps: comments omitted from arena `NodeKind`; `<template>` content is not a
  live fragment tree in Rust (JS side has template content sync, and Rust
  serialization now includes `template_contents` for outerHTML/innerHTML);
  DOM live collections and some mutation semantics only approximated in JS
  prelude; `Element.children`/`childNodes` now correctly separate elements from
  text nodes.

### 2.2 JavaScript engine (`engine/src/js/`)

- Status: **Implemented + runtime verified** (Boa 0.22 primary; legacy
  interpreter removed); **partially implemented** standards/performance.
- Evidence: only `mod.rs`, `boa_runtime.rs`, `json_mini.rs` remain; Boa runs on
  one dedicated OS thread to avoid GC/thread-handle corruption; dynamic
  assets/scroll/cookies/timers/fetch/XHR/workers/SW/MSE/EME queues via FFI;
  `js::boa_runtime` 89–90 tests; `js::tests` 20; Boa Fetch/Headers/Request/
  Response/URL/URLSearchParams, DOM/CSSOM/custom elements/shadow slots,
  observers, Canvas/WebGL/WebGPU recording, WebAssembly core validator/
  interpreter plus a broad v128 SIMD subset (memory/lane/shuffle/arith/float/
  convert opcodes and JS v128 boundary TypeError handling), real PCM
  OfflineAudioContext graph rendering with WAV export, WebRTC synthetic
  transport surface with buffered RTCDataChannel delivery/ICE restart.
- Gaps: no JIT; heavy pages slow; not full ECMAScript/Web API conformance;
  WebRTC page-side native media transport bridge limited (no real STUN/ICE/
  DTLS/SRTP in page JS); offline audio lacks full convolver/W3C channel mixing
  and real-time device sink; WASM threads/shared-memory/memory64/multi-memory/
  GC/exceptions/tail-calls/relaxed-SIMD missing; full URL/WHATWG and DOM quirks remain;
  adopted stylesheets are synced into a hidden style node consumed by Rust
  layout (set/replace/insert/delete rules), with cascade ordering caveats;
  external/shadow-root adopted stylesheets remain limited.

### 2.3 CSS parsing, cascade, layout (`layout.rs`, `css_compat.rs`)

- Status: **Partially implemented** (broad working subset; not full CSS).
- Evidence: 23k-line layout engine; 122+ layout tests (expected after current
  perf edits); modern selectors (`:is/:where/:not/:has/:nth-child(of)`),
  `var()`, `calc/min/max/clamp`, `@layer`, `@container` style queries,
  `@supports`, `box-sizing`, flex/grid/table/position/sticky/containing blocks/
  clip/overflow metadata, shadow DOM composed layout/slots, `::before/::after`
  text/decorative boxes and counters, ARIA metadata emission.
- Gaps: legacy `border-box` default differs from CSS; no full incremental
  style/layout invalidation; missing/approximate CSS specs (complete table
  formatting, complex text/inline fragmentation, some transforms/animations,
  clip-path/mask/filter execution in shell, `display:contents` table edge
  cases, HTTP-fetched external shadow styles (inline/data-URL shadow styles are
  supported), exact font metrics/shaping in Rust). Nested slot re-projection,
  flattened assigned-node semantics, case-sensitive slot names and
  `::slotted()` scoping fixes are covered by html/layout tests.
  Scroll behavior in the shell now supports CSS `scroll-behavior: smooth` /
  scroll options (eased 280ms animation) and root horizontal scrolling.
- Performance: full-page layout per mutation; known bottlenecks being
  optimized in phase performance work.

### 2.4 Scene / display-list / renderer boundary

- Status: **Partially implemented** — flat Scene JSON + compact binary scene
  encoder/decoder exists (phase performance work) but no typed hierarchical
  DisplayList renderer yet; Flutter renderer is the only production renderer.
- Evidence: `scene.rs` has `SceneBox` (29 Rust fields / 85 Dart fields),
  `BoxMeta` (29 fields), `BoxKind` 10 variants, `to_json`, `to_binary`,
  `from_binary`; Dart `SceneBox.fromJson`; `SceneCompositor`/`ScenePainter`
  `CustomPainter` path; software Canvas/WebGL/WebGPU + optional Flutter
  FragmentProgram helper (`canvas_painter.dart`, `lib/canvas/`), not a
  browser-wide GPU renderer.
- Gaps: no live platform `wgpu` surface (offscreen prototype is feature-gated);
  no incremental paint invalidation across all layers; scene box model encodes
  paint properties often as strings; Flutter shell remains the production
  renderer while the optional wgpu prototype adds filters/masks/clip-path and
  multi-face text.

### 2.5 Networking and web security (`app/lib/net/`, `security/`)

- Status: **Implemented partially, runtime verified locally/live**; **partially
  verified** vs full browser networking.
- Evidence: HTTP/1.1 + pure-Dart HTTP/2 (`hpack.dart`, `http2_client.dart`),
  cookies/partitioning/SameSite, memory+disk cache ETag/304, proxy/SOCKS5,
  redirects/retries/timeouts, CSP (incl. nonces/hashes/`strict-dynamic`),
  CORS/COOP/COEP/CORP/referrer/permissions policy/mixed content/HSTS, SRI
  hashes, Safe Browsing/download scanner, extension blocking, SW shell
  interception, import maps/integrity, dynamic asset loader, CSP dynamic
  module fix, HTTP/3/QUIC/TLS 1.3 pure-Dart stack with X.509 verifier, PTO/key
  update and opt-in PageLoader routing.
- Gaps: HTTP/3 default disabled (`ProtocolCapabilities.http3Supported` false),
  no live external H3 interop/connection pooling evidence; CSP now parses and
  enforces frame/child/worker/manifest/font/media/object-src, base-uri,
  form-action, frame-ancestors and exposes report-uri/report-to (report
  transmission not implemented); HSTS is persisted atomically alongside the
  cache; Content-Encoding decoder handles gzip/x-gzip/zlib-or-raw deflate on
  HTTP/1.1/h2/h3 (Brotli not decoded); CT SCT-list parsing plus SCT v1
  signature verification and RFC 6962 Merkle inclusion/consistency proof
  generation/verification are implemented, but not yet a hard TLS acceptance
  gate; `dns.dart`/`doh.dart` provide pure-Dart DNS wire codecs, TTL cache, RFC
  8484 DoH and RFC 7858 DoT clients with PageLoader resolver hooks but default
  platform HttpClient paths still use system DNS; `pki/ocsp.dart` provides
  OCSP request/response parsing, delegated responder/EKU/freshness checks and
  RSA-PKCS#1/ECDSA signature verification (not yet wired into TLS stapling and
  without RSA-PSS/CRL); TLS stack lacks full X.509 edge cases (DSA, P-521,
  Ed448); no full process boundary enforcing origin policy across renderers;
  live smoke shows site timeouts.

### 2.6 Media, DRM, audio

- Status: **Partially implemented / mixed scaffold**.
- Evidence: FFmpeg subprocess player/recording; MSE temp-file backend and
  JS/EME FFI queues; Dart `EmeMsePlaybackBridge`, native CDM channel,
  Android MediaDrm, Windows MF skeleton, Linux GStreamer/FFmpeg plugin + event
  pump + appsink frame bridge; native MSE frame surface/widget; ALSA dynamic
  FFI + PulseAudio native protocol backend; WebAudio offline PCM graph/FFT/WAV;
  Widevine L3/WVD/CENC code in Rust; FairPlay/PlayReady protocol codecs; local
  mock license server + persistent license store + Android/iOS/Windows keystore
  encryption; tests (DRM/audio/media many).
- Gaps: real platform CDM binaries/device certificates/provisioning not
  present; Widevine L1/L3 native CDM, FairPlay device CDM, PlayReady sealed CDM
  require vendor/device authorization; Linux GStreamer runtime untested here;
  Windows media renderer/surface and real incremental ExoPlayer/Media3 on
  Android not runtime-verified; audio hardware unavailable in PRoot (ALSA/Pulse
  probe honest unavailable); EME native decryption not wired into Rust MSE
  output pipeline; no WebRTC page JS media path; no Picture-in-Picture/
  hardware video surfaces.

### 2.7 Workers / Service Workers / storage / extensions

- Status: **Partially implemented + runtime verified subset**.
- Evidence: isolate Worker with own BrowserEngine, worker protocol, Service
  Worker isolate host + lifecycle/fetch interception/host bridge, busy-period
  scheduler + HomePage EngineEventLoop, localStorage/IndexedDB/Cache API
  persistence, import maps, extension host `chrome.runtime`/`storage.local`/
  `tabs`, permissions UI, bookmarks/history/passwords/downloads/sync.
- Gaps: Worker/ServiceWorker are simulated/isolate-based not browser-process
  service workers; no Push/Background Sync/Payment/streaming/real persistent
  SW process; incomplete WebExtension API compatibility matrix; no Chrome
  extension parity claim.

### 2.8 Security architecture and sandbox

- Status: **Partially implemented**; policy/helper/UI real; kernel isolation
  best-effort under PRoot; not full multi-process.
- Evidence: security modules above; `sandbox_helper` with no_new_privs,
  default/strict/renderer seccomp deny lists, deny-net, root/pivot_root
  attempts, ro/rw binds, hide-path, rlimits, cwd/env sanitization, applied vs
  requested namespace reporting; `sandbox_renderer` real JSON-lines renderer;
  `SandboxEngineRenderer` + `SandboxUiController` Secure Mode UI; site
  isolation/COOP/COEP model; fuzz corpus; FFI catch_unwind.
- Gaps: single process normal path; no browser/GPU/network/media process
  split; Android/Windows sandbox native implementations not done/verified;
  Linux namespaces/mount/GPU hide not verified as kernel-enforced under PRoot;
  no JIT hardening (no JIT), no third-party audit/pen-test; CSP full spec gaps;
  no crash handler/update integrity.

### 2.9 Platform integration (`android/`, `windows/`, `linux/`, `macos/`, `ios/`)

- Status: **Linux runtime verified**; **scaffold/implemented insufficiently
  tested** on Windows/Android/Apple.
- Evidence: Linux Flutter release build + screenshots + live smoke; native
  WebView plugin sources for Android/Windows/Linux (GtkOverlay + optional
  Flutter texture)/macOS/iOS with static checks (378 checks); CDM/MSE plugins
  static/Kotlin-compile checks; keystore plugins Android/iOS/Windows static
  checks; CI workflow defines Linux/Windows/Android jobs; packaging scripts.
- Gaps: no real Windows/Android/macOS/iOS builds/runtime here; Rust cross
  compilation/NDK toolchain not verified in this environment; no GPU surface
  integration for renderer yet (new phase).

### 2.10 DevTools / agent integration / accessibility / i18n

- Status: **Partially implemented + project tests pass**.
- Evidence: MCP stdio/HTTP server with 18 tools + permissions/audit + CLI,
  loopback auth; CDP subset HTTP/WebSocket with Target/Page/Runtime/DOM/
  Network/Log/Emulation/Input + advanced CSS/Debugger/Fetch/Storage; HomePage
  DevTools/MCP toggle; ARIA scene metadata + a11y analyzer/sheet/CLI; RTL/BiDi
  and font fallback; keyboard shortcuts; reader/translation/find/selection/
  zoom/PDF; tests 30/49 etc.
- Gaps: CDP Debugger/CSS synthetic, no full DevTools frontend compatibility;
  accessibility on-device TalkBack/VoiceOver audit not possible here; some
  aria-* state fields not represented; text scaling for page not implemented.

### 2.11 Testing/CI/benchmarks

- Status: **Substantial project tests; standards conformance immature**.
- Existing: unit/integration tests, fuzz smoke (3 tests, 300 corpus), visual
  screenshot regression 3 fixtures, compat 84 checks, conformance 63, project
  WPT micro 52, live smoke 16 sites, sandbox demo, packaging checks, static
  plugin checks, `engine_bench`/bench phase work in progress.
- Missing: upstream WPT/Test262 runner + pass-rate dashboard, Chromium/Firefox
  side-by-side benchmark hardware, crash/fuzz at scale, memory leak/soak tests,
  GPU reference tests, Windows/Android real-device CI, battery/wakelock.

## 3. Known stale docs found during audit

- `docs/security_audit.md` still mentions the removed hand-written interpreter
  and old CSP gaps (`unsafe-inline`/nonces) — refresh needed to match current
  CSP/dynamic strict-dynamic and Boa-only code.
- `docs/site_isolation.md` says policy layer not wired; Secure Mode UI now wires
  simple read-only sandbox rendering, but full process isolation remains absent.
- `README.md` describes early "tiny tokenizer" / interpreter architecture and
  zero external crates; crate now uses html5ever/Boa/etc. and legacy
  interpreter is removed — README needs alignment with current architecture.

## 4. Immediate engineering risks / blockers

1. **Web standards verification gap** — no upstream WPT/Test262 evidence; cannot
   claim Chromium/Gecko compatibility without it.
2. **Renderer bottleneck** — scene JSON/string paint model + Flutter-only
   painter; wgpu offscreen graphics pipeline now includes native text/path/
   decoded-image rendering in the probe, but is not yet wired into platform
   presentation or default `HomePage` painting, and filters/masks/layers/
   typography parity remain incomplete.
3. **JS performance** — Boa interpreter; JIT/engine evaluation needed for
   competitive JS-heavy sites.
4. **Process isolation** — normal browsing is in-process; sandbox is opt-in
   simple-page renderer; platform OS sandbox implementations incomplete.
5. **Device/platform verification** — Android/Windows/Apple builds and real
   CDM/media/GPU surfaces unverified.
6. **Stale docs** — update as part of phase 1 to prevent false confidence.

## 5. Phase 0/1 addendum (post-audit implementation)

- Added renderer-independent typed `DisplayList` and `Renderer` lifecycle trait
  with `FlutterSceneBackend` adapter and additive FFI/Dart runtime selection
  (`renderer_bridge.dart`); default Flutter CustomPainter production path is
  unchanged and screenshots pass 3/3.
- Added optional feature-gated `wgpu` 27.0.1 offscreen prototype; verified
  actual adapter detection (llvmpipe/Vulkan CPU), rendered pixels/readback,
  resize, device-loss recovery, cleanup and timings on Linux PRoot. Results and
  limitations in `docs/RENDERER_MIGRATION_PLAN.md` and
  `docs/PERFORMANCE_BASELINE.md`.
- Performance batch also added selector/style caching (~14x synthetic debug
  speedup), network subresource concurrency/HTTP2 pooling (~2.2–2.4x synthetic
  speedup), compositor plan/layer caches, Boa runtime hot-path caches, and
  engine_bench baseline; full Rust default test run: 329 lib + 2 bin + 5
  perf-test + 3 fuzz passed; Flutter 1140 passed; wgpu feature tests pass.
- Interrupted performance subagents (standalone browser benchmark suite and
  some worker/bench profile work) are explicitly noted as unfinished in
  `docs/PERFORMANCE_BASELINE.md`; no false completion claims.

## 6. Phase 2/3/4/5 follow-up verification (2026-12-29)

- **wgpu offscreen graphics pipeline (partial Phase 2):**
  `renderer_wgpu.rs` renders SDF rounded rects/borders, solid and two-stop
  gradients, shadows, opacity/blend modes, nested clips, transforms, alpha
  triangles/basic SVG shapes plus full SVG `path` tessellation through
  `path_tessellator`, RGBA textures with object-fit/tint and `image_cache`
  decode via `upload_encoded_image`, and native text shaping/rasterization/
  glyph-atlas quads through `text_engine` (`set_font_database`/
  `load_system_fonts`); batching/caps/resize/device-loss recovery. Evidence:
  **18 renderer unit tests** (including native text/path/decoded-image pixel
  tests, CSS filter/mask/clip-path pixels, font-style and color-emoji tests) +
  4 `wgpu_proto` integration tests + real layout-to-wgpu readback test;
  `wgpu_probe --scene integrated` 640×480 passes imageDecodeOk/svgPathOk/
  textOk on llvmpipe **CPU** Vulkan (checksum `83ab83de8246dc78`, frame median
  10.88 ms, CPU prepare 858 µs, render 713 µs, readback 9.33 ms; see
  `docs/PERFORMANCE_BASELINE.md` §2c). Added composable CSS color filters
  (grayscale/sepia/saturate/invert/brightness/contrast/opacity/hue-rotate plus
  approximated blur/drop-shadow), up-to-4-stop linear/radial gradient masks,
  conic masks and url() mask images (rect/image pipelines), and clip-path
  inset/circle/ellipse/polygon handling.
- **Support modules now wired into wgpu:** `text_engine.rs` 8 tests (fontdue +
  rustybuzz + unicode-bidi, wrapping/alignment, bounded dirty/LRU glyph atlas,
  multi-face family/weight/style matching, per-glyph fallback chains and
  CBDT/CBLC color bitmap glyphs tested with NotoColorEmoji; DejaVu/FreeSans; no
  Bengali font available), `image_cache.rs` 21 tests, `path_tessellator.rs` 9
  tests. Limitations: COLR/CPAL vector color fonts are not parsed, intermediate
  font weights are not propagated from layout (bold/italic booleans only),
  blur is an SDF/texture-kernel approximation not true offscreen Gaussian blur,
  drop-shadow uses box silhouette alpha, masks cap at 4 stops/conic has no
  center offset and url() masks skip text/SVG, polygon clip is even-odd/16
  verts, and isolated group layers/backdrop-filter remain unimplemented.
- **Platform GPU surface (partial Phase 3):** Rust `gpu_surface` 13 tests +
  Flutter 23 tests; Linux `FlPixelBufferTexture` readback plugin passes 178
  static checks including g++ syntax. Not runtime-tested on X11/Wayland, not
  zero-copy, not wired into `HomePage`; Android/Windows GPU surface absent.
- **Incremental layout cache (partial Phase 4):** html revision/dirty tracking
  + `LayoutCache` + FFI cached scene JSON; 5 integration tests; whole-document
  invalidation remains on mutation; no paint/layer/scroll invalidation.
- **WPT-style runner (partial Phase 5):** 17 Flutter tests; local adapter 7
  files/12 tests (11 pass, 1 expected fail, 1 unsupported); upstream WPT/Test262
  suites remain unrun. Default Flutter renderer remains unchanged and screenshot
  suite passes 3/3; no false completion of Phase 2–5.

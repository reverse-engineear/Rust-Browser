# Compatibility Matrix — Honest Current Status

This matrix measures the **actual implementation in this repository** against
web standards, not marketing claims. Status values:

- **Good (project tests)** — broad working subset with project tests; not a
  claim of full spec/WPT compliance.
- **Partial** — substantial implementation with documented gaps.
- **Scaffold** — native/protocol skeleton or static-checked code only.
- **None** — not implemented.

Latest verified project numbers (2026-12-29): Flutter 1180 tests; Rust default
331 lib + 2 bin + 5 perf + 3 fuzz + 5 incremental_layout; Rust `--features
wgpu` 392 lib + 3 wgpu_proto + 5 incremental_layout + 5 perf (12 renderer_wgpu
unit tests including native text/path/decoded-image pixels); project
conformance 63 checks; project WPT micro-suite 52 checks; compat suite 84/84;
WPT-style local runner 7 files / 12 tests (11 pass, 1 expected fail, 1
unsupported); screenshot 3/3; Linux release build + sandbox demo pass. **Upstream WPT,
Test262 and Chromium/Firefox side-by-side suites are not yet integrated.**

## A. HTML, DOM, CSS, JavaScript

| Area | Status | Evidence / implementation | Major gaps / next work |
|---|---|---|---|
| HTML5 parsing | Good (project tests) | `html5ever` + arena `Document`; 15 html tests; template/doctype/SVG metadata; shadow/slot helpers; fuzz corpus | Comments omitted; template content not live Rust fragment; serialization edge cases; no upstream html5lib/WPT suite |
| DOM core APIs | Partial | Element/Node/Document/Event/querySelector/closest/insertAdjacent/cloneNode/outerHTML; ShadowRoot/slots/slotchange; customElements lifecycle/adoption/importNode; ElementInternals basics; TreeWalker/NodeIterator/Range rewrite; DOMParser/XMLSerializer; details/dialog/matchMedia; live template content | `Element.children` text-node quirk; full DOM spec/live collections edge cases; form/label/form-associated semantics; selection/IME; upstream IDL conformance absent |
| CSS selectors/cascade | Partial | Modern selectors `:is/:where/:not/:has/:nth-child(of)`; escapes; specificity/important/layers; custom props/var/fallback; container style queries; @supports validation; counters/pseudo content | Legacy default `box-sizing` differs; complex layer/scoping/container edge cases; full CSS Syntax/Selectors spec/WPT absent |
| Layout | Partial | Flex/grid/table/positioned/sticky/containing blocks/clip/overflow; `calc/min/max/clamp`, viewport/container/logical units, aspect-ratio; shadow DOM/slot layout; 122 layout tests; incremental `LayoutCache` with html revision/dirty tracking + cached scene JSON (`incremental_layout` 5 tests) | Whole-document invalidation still used on dirty mutations; no paint/layer invalidation; complex line breaking/text shaping; full CSS grid/subgrid/table; external/adopted shadow styles; CSS `clip-path`/mask/filter metadata not fully painted by shell; no SVG layout integration |
| CSS painting | Partial | Flutter painter handles colors/gradients/borders/radii/shadows/images/transforms/clips; CSS filters/clip-path/mask partly; Canvas software/GPU helper; screenshot 3/3; Rust `image_cache` (21 tests) and `path_tessellator` (9 tests) fed into optional offscreen wgpu pipeline (`upload_encoded_image` + SVG `Path` tessellation) | Wgpu painting remains offscreen/non-default and incomplete (no filters/masks/layers); default string-based paint metadata; no full filters/masks/backdrop/blend/multicol/print in default path |
| Rust text shaping/fonts | Partial | `text_engine.rs` (feature-gated): font DB, `fontdue` rasterization, `rustybuzz` shaping, `unicode-bidi` visual runs, wrapping/alignment, bounded glyph atlas with dirty rects/LRU/eviction; 6 tests with DejaVu/FreeSans; wired into offscreen `renderer_wgpu` (`set_font_database`/`load_system_fonts`) with pixel-tested glyph quads | Renderer uses one configured font face (no family/bold/italic matching); no Bengali font installed to verify complex-script shaping; no full face fallback/missing-glyph chain, subpixel/color glyphs or platform font discovery; atlas dirty uploads full texture |
| JavaScript (ECMAScript) | Partial | Boa 0.22 primary (legacy interpreter removed); ES2023+ runtime via Boa; `js::boa_runtime` ~90 tests; promise/microtask/timers/proxy/etc from Boa | No JIT; Boa compatibility gaps vs V8/SpiderMonkey/Test262; slow heavy sites; no documented JS engine evaluation yet |
| JS DOM/Web APIs | Partial | Fetch/Request/Response/Headers/Abort, XHR lifecycle, URL/URLSearchParams, TextEncoder/Decoder, observers, forms/FormData/validation, Web Animations, events, Canvas/WebGL/WebGPU recording, IndexedDB/Cache/SW registration, Broadcast/Message? etc. | Streams/body streaming incomplete; page-side WebRTC/WebAudio native bridges limited; full Web Platform API surface far from complete; no full WHATWG conformance; page JS bindings for new media/CDR stacks limited |
| Modules/workers/scripts | Good (project subset) | Static/dynamic module graph, import maps + integrity, dynamic script/stylesheet queue, defer/async approximation, isolate Worker + ServiceWorker host/isolate, static script order | Import-map edge/order; module worker nuance; SW simulated env not browser background process; no nested workers/Push/Sync/Payment/streaming |
| WebAssembly | Partial | Core binary decoder/validator + interpreter i32/i64/f32/f64, control/calls/memory/tables/globals/imports/exports/start/traps, bulk memory; Promise APIs; 10+ tests | No SIMD/threads/shared memory/GC/exceptions/tail calls/multi-memory/component model; not full spec interpreter |
| Shadow DOM/custom elements | Partial | DOM-side shadow roots/slots/ElementInternals/adopted sheets; layout composed tree/slots/`:host`/`::slotted`/`::part`; html 15/layout tests | Slot re-projection/name case/fallback edge cases; external/adopted shadow stylesheets; declarative shadow DOM parser/outerHTML; complex framework custom elements (old.reddit still blank) |

## B. Graphics, Canvas, Media, DRM

| Area | Status | Evidence | Gaps |
|---|---|---|---|
| Canvas 2D | Partial | Rust command recording + Dart replay; transforms/gradients/patterns/Path2D/ImageData/drawImage/filters/shadows; CPU software rasterizer; tested | Full Canvas pixel semantics/text metrics; GPU browser integration; performance at scale |
| WebGL 1/2 | Partial | Command recording + software WebGL subset (textures/filters/wrap/sampler2D/GLSL subset/FBO/depth/culling/drawElements/readPixels) | Not real WebGL GPU execution; shader subset/no loops/matrices/depth/FBO in GPU path; no full GLSL ES spec/conformance |
| WebGPU | Partial/early | JS command-recording surface; software WGSL subset/WebGPU render pass prototype; tests | No real WebGPU implementation/spec validation/compute/storage textures/mipmaps; JS API not full |
| GPU browser renderer (wgpu) | Partial/early | Feature-gated offscreen `renderer_wgpu.rs`: SDF rects/borders/gradients/shadows/opacity/blend modes/clips/transforms/triangle paths/basic SVG shapes + full SVG `Path` tessellation, RGBA textures/object-fit/tint, `image_cache` PNG/JPEG/WebP/GIF decode upload, and `text_engine` shaping/BiDi/wrapping/alignment/glyph-atlas text quads, batching/caps/recovery; 12 unit + 3 integration tests; release probe `demo` checksum `70815ca9ba1c1e4b` and `integrated` scene pass on lavapipe CPU. Linux readback-to-`FlPixelBufferTexture` plugin static checks 178 (Rust surface 13 + Flutter 23 tests) | Not wired into default Flutter painting or `HomePage`; single configured font face/no bold/italic/subpixel/Bengali verification; filters/masks/layers missing; no live X11/Wayland runtime surface test, no hardware GPU, no zero-copy; Android/Windows GPU surface absent |
| Video/audio HTML elements + MSE | Partial | FFmpeg subprocess player/MSE backend; custom Flutter player UI; native MSE channel/Linux events/frame surface; MSE/EME bridge; 65 audio tests; native video surface tests | HTMLMediaElement JS fidelity; real incremental ExoPlayer/Media3; Windows/Linux hardware media surfaces; hardware texture zero-copy; device audio unavailable here |
| WebAudio | Partial | Offline PCM graph/FFT/WAV/analyser; ALSA dynamic FFI; PulseAudio native backend; bridge; 84 audio tests | No AudioWorklet/Convolver/IIR/PeriodicWave/setValueCurveAtTime; hardware output not verified without sound card; page JS native bridge limited |
| WebRTC | Partial | STUN/ICE/SDP/SRTP/SRTCP, DTLS 1.2 ECDSA P-256 CBC/GCM handshake, AES-GCM SRTP, SCTP/DCEP/DataChannel, PeerConnection loopback; 65 tests | No full DTLS RSA/AES-256-GCM negotiation, TURN automation, page JS media binding/capture/codecs, SCTP congestion/AUTH, real internet interoperability |
| DRM/EME | Partial + external | Widevine L3/WVD/CENC Rust code; FairPlay/PlayReady protocol codecs/state machines; persistent encrypted license store; mock license server/service; keystore plugins; native CDM channel/MediaDrm/MF skeleton | Real platform CDM binaries/certificates/device provisioning/L1-L3 CDM; FairPlay device CDM/Apple cert; PlayReady sealed CDM/XMR; actual protected playback verification absent |
| Media subtitles/recording | Partial | FFmpeg recording/clip, DRM pipeline, TV/webvtt track code; project tests | Full track/text rendering timing, PiP, hardware encode/decode, real-device tests |

## C. Networking, storage, security

| Area | Status | Evidence | Gaps |
|---|---|---|---|
| URL/Fetch/HTTP/1.1/2 | Good (project subset) | PageLoader HTTP1.1, pure-Dart HTTP/2 (HPACK/Huffman/framing/ALPN/h2c), redirects/timeouts/retries, cache, cookies/partitioning, proxy/SOCKS5, SRI, CSP/CORS/etc. | Full HTTP caching semantics, connection pooling breadth, decompression/streaming; site live timeouts |
| HTTP/3 / QUIC / TLS 1.3 | Implemented, insufficiently tested | Pure-Dart QUIC/HTTP3/QPACK/crypto, TLS1.3 X25519/key schedule/cert verify (RSA/ECDSA/Ed25519), PTO/key update, PageLoader opt-in Alt-Svc routing/pool; 58 tests | No live external H3 interop; default disabled; loss recovery limited/no RTT/pacing; cert gaps; no HTTP/3 browser UI setting |
| TLS / PKI / DNS | Partial | TLS1.3 QUIC stack certificate verifier/system roots; TLS state/Dart `SecurityContext` in network layer; proxy/SOCKS; no DoH | No complete system PKI integration/OCSP/CRL/CT for custom stack; no DNS-over-HTTPS/secure DNS resolver; no full cipher suite/hardening audit |
| Security headers/policies | Good (project subset) | CSP incl. strict-dynamic/nonce/hash; CORS/COOP/COEP/CORP; Referrer/Permissions policy; HSTS; mixed content; safe browsing; download scanner; sanitizer; SRI; extension blocking | Full CSP directives/reporting, persisted HSTS, frame/object/media/font/base-uri/form-action; iframe/worker cross-process enforcement; full origin policy across processes |
| Storage | Good (project subset) | Cookies + partitioning/SameSite/CHIPS; localStorage/sessionStorage; IndexedDB/Cache persistence web_storage.json; quotas/eviction/protect; incognito; site data UI | Full IDB transactional/version semantics, storage partitioning/opaque origins, quota manager persistence/eviction fidelity, cross-process synchronization |
| Service Workers/extensions | Partial | SW shell interception/persistence + isolate host; chrome.runtime/storage.local/tabs messaging; extension UI/permissions; 5+ tests | Real SW process lifecycle/streaming/background; WebExtension compatibility matrix not established; limited APIs |
| Sandbox/site isolation | Partial | Site isolation/COOP/COEP model; policy/supervisor/protocol/IPC broker; helper seccomp/no_new_privs/rlimits/namespaces best-effort; sandbox_renderer real; Secure Mode UI read-only simple pages | Normal path in-process; no full browser/renderer/GPU/network/media processes; Windows/Android sandbox native not implemented/verified; PRoot kernel enforcement best-effort; no formal audit |

## D. Shell, platform, accessibility, agent tooling

| Area | Status | Evidence | Gaps |
|---|---|---|---|
| Browser shell | Good (project subset) | Tabs/session, address bar, search, bookmarks/history/passwords/downloads, reader/translate/find/select/zoom/PDF, settings, sync, permissions, DevTools/MCP/CDP | No profiles/multi-window full UI, autofill/adblock UI, full extension UI; keyboard/screen-reader on-device audit |
| Accessibility | Partial | Semantics layer, ARIA scene metadata + analyzer/sheet/CLI, keyboard/focus/reduced motion, RTL/BiDi/fonts; 16+ a11y tests | On-device TalkBack/VoiceOver not verified; page text scaling not reflow; aria-describedby/expanded/selected/controls/current not fully scene; web platform accessibility tree incomplete |
| MCP/CDP/DevTools | Partial | MCP 30 tests/18 tools/stdio/HTTP/auth/audit; CDP 49 tests HTTP/WS/subset incl advanced domains; HomePage toggle | CDP Debugger/CSS synthetic, not full Chrome DevTools frontend/Playwright compatibility; no remote debugging security audit |
| Android | Scaffold/static | Flutter runner, WebView/CDM/MSE/keystore Kotlin plugins static compiled/checks; CI build script; Rust Android target list | No APK build/install/run verified here; real device GPU/media/DRM/accessibility unverified |
| Windows | Scaffold/static | Flutter runner, WebView2/MF MSE/CDM/DPAPI C++ sources syntax-checked; CI workflow/package scripts | No MSVC/Windows runtime verification here; FFmpeg packaging unverified |
| Linux | Good (runtime verified) | Release build, screenshot suite 3/3, live smoke, sandbox demo, ALSA/Pulse probes, Docker-free Xvfb tests, GPU surface static checks 178 | wgpu offscreen pipeline verified only on lavapipe CPU; Linux GPU surface plugin not runtime-tested on X11/Wayland and not wired into HomePage; no real GPU `/dev/dri`; many sites still partial |
| macOS/iOS | Scaffold | WKWebView/keystore projects/static Swift, plist/pbxproj checks | No Xcode/Swift build/runtime; outside current target platforms |
| QA/benchmarks/CI | Partial | 1180 Flutter tests; Rust default and `--features wgpu` suites (updated wgpu lib count + integration; see snapshot); fuzz smoke, screenshots 3/3, compat 84/84, conformance 63, project WPT micro 52, WPT-style local runner 7 files / 12 tests (11 pass, 1 expected fail, 1 unsupported) + 17 tests; CI Linux/Windows/Android definitions | No upstream WPT/Test262 integration or full browser run; no Chromium/Firefox side-by-side benchmark; no device CI; crash/fuzz coverage not production-grade |

## E. Real-site observed behavior (network-dependent, not benchmark)

- example.com, HN, Wikipedia, GitHub, Google, Bing, DuckDuckGo, Python,
  MDN, rust-lang, Node.js, Lobsters, httpbin usually render; BBC/GitHub/Reddit
  can network-timeout; old.reddit CSP dynamic module fixed but custom-element
  login shell still blank; Python/Bing/Node JS errors fixed in latest live pass.
- These observations are not compatibility guarantees; upstream site test suite
  automation and side-by-side Chromium/Firefox comparisons are phase 10 work.

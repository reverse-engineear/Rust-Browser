# Security Audit (working checklist)

> **Audit note (2026-12-27):** This working checklist predates the Boa-only
> runtime, CSP `strict-dynamic`/nonce work, Secure Mode sandbox renderer and
> phase 0 audit. Some statements below are stale; treat
> [`ENGINE_AUDIT.md`](ENGINE_AUDIT.md), [`SECURITY_ROADMAP.md`](SECURITY_ROADMAP.md)
> and [`COMPATIBILITY_MATRIX.md`](COMPATIBILITY_MATRIX.md) as current status.


Scope: the Flutter shell + Dart `PageLoader` (`app/lib/net/`), and the Rust
engine core (`engine/src/`) as embedded via `libwebengine` on the Dart FFI
boundary. This is a concise, honest checklist of what is implemented today and
what is still missing — not a certification or third-party penetration test.

Verification hooks in this tree:

- `engine/tests/fuzz_smoke.rs` — deterministic malformed HTML/CSS/JS corpus
  through parse → scripts → layout → scene JSON with panic/per-case budgets.
- `app/tool/perf_budget.dart` — timing, box count, scene JSON and RSS budgets.
- `scripts/run_fuzz_perf.sh` — runs both.
- `scripts/screenshot_regression.sh` + `testdata/screenshots/` — deterministic
  render regression fixture.

## Implemented protections

### Parsing, scripting, FFI robustness

- HTML is parsed with `html5ever` (spec-compliant tree construction) into an
  arena DOM; malformed/nested/stray-tag input does not panic on the fuzz corpus.
- FFI entry points (`engine_load_html`, `engine_set_viewport`,
  `engine_add_stylesheet`, `engine_scene_json`, `engine_js_eval`, etc.) wrap
  engine work in `catch_unwind`, returning error codes or safe fallback JSON
  instead of unwinding across the C ABI.
- Scripts run either in the in-tree interpreter or (for modern syntax/errors)
  in the persistent Boa 0.22 realm; script errors surface via
  `engine_js_last_error` instead of crashing the shell.
- Scene JSON escaping (`engine/src/json.rs::escape`) escapes quotes,
  backslashes and control characters; fuzz tests check balanced JSON shape and
  finite geometry.
- PageLoader caps document size (`maxDocumentBytes`, default 25 MiB), script
  fetch size (600 KiB inlined), module depth/recursion, redirects, request
  timeouts, and HTTP cache entry/global size.

### Content Security Policy (CSP)

- `CspPolicy` parses CSP response headers and `<meta
  http-equiv="Content-Security-Policy">`, combines multiple policies
  (intersection of allowed sources), and enforces `default-src`,
  `script-src`, `style-src`, `img-src`, `connect-src`.
- Source matching covers `'none'`, `'self'`, `*`, schemes (`https:`,
  `data:`), host wildcards (`*.example.com`), explicit schemes and ports, with
  same-origin/port normalization.
- Enforced in `PageLoader` for external stylesheets / `@import`, classic
  scripts, ES modules, images/resources (`fetchResource`), and `fetch`/XHR via
  `PageLoader.send` (returns 403 on violation).
- Known CSP gaps: only five directives are supported (no `frame-src`,
  `object-src`, `media-src`, `font-src`, `base-uri`, `form-action`, etc.);
  `'unsafe-inline'` / nonces / hashes are not evaluated — inline `<script>`,
  inline event handlers, `javascript:` URLs and inline styles are **not**
  blocked by CSP; no `frame-ancestors`/reporting.

### Mixed content

- `isMixedContentBlocked` / `mixedContentBlockReason` block `http://`
  subresources (stylesheets, scripts, modules, images, `fetch`/XHR connects)
  on `https://` documents.
- Gaps: passive/active distinction is not modeled; `blob:`/`data:` and
  upgrade-insecure-requests are not handled; iframe/worker subresources are
  not covered.

### HSTS

- `parseHstsHeader` / `HstsStore` parse
  `Strict-Transport-Security: max-age=...; includeSubDomains`, keep an
  in-memory host store (recorded from HTTPS responses + helper API), and
  upgrade `http://` navigation and redirect targets to `https://`.
- Gaps: store is in-memory only (not persisted across restarts) and not
  preloaded; no `preload` handling beyond parsing; no certificate
  transparency/pinning.

### CORS

- `corsBlockReason` / `corsAllows` validate cross-origin `fetch`/XHR responses
  in `PageLoader.send`: same-origin allowed; cross-origin requires
  `Access-Control-Allow-Origin: *` or exact document origin; credentialed
  requests reject `*` and require `Access-Control-Allow-Credentials: true`.
- Gaps: no preflight (`OPTIONS`) generation/validation, no
  `Access-Control-Expose-Headers` / `Max-Age` / `Allow-Methods` / `Allow-Headers`.
  CORS checks apply to `PageLoader.send` (fetch/XHR), not to `<script src>`,
  `<link rel="stylesheet">` or image loads (those use no-cors semantics).

### Cookies and storage

- Rust `JsHost` cookie jar honours `Domain`, `Path`, `Secure`, `Max-Age`,
  `Expires`, host-only default, `HttpOnly` (hidden from `document.cookie` and
  not overwritable from scripts), `SameSite` (`Strict`/`Lax`/`None`, default
  `Lax`, `None` without `Secure` rejected), and CHIPS `Partitioned`/partition
  key matching (partitioned cookies hidden from `document.cookie` and plain
  headers). Secure cookies are only set/sent over https.
- Engine FFI exposes context-aware helpers (`engine_cookie_header_ctx`,
  `engine_cookie_header_partitioned`) for same-site/cross-site and partition
  keys.
- Gap: the Dart `PageLoader` currently calls the legacy `engine.cookieHeader`
  (same-site, top-level context) for requests, so cross-site `SameSite`
  enforcement and partition keys are not yet wired through the shell's request
  path; storage (`localStorage`) and cookies are persisted by the shell in
  plaintext `browser_data.json` (no OS keystore encryption) and have no
  quota/eviction or cross-profile isolation beyond per-host jar semantics.

### TLS and network

- Dart `HttpClient` verifies TLS certificates by default. Untrusted
  certificates are rejected unless a host is explicitly listed in
  `PageLoader.tlsAllowBadCertHosts` or the debug escape hatch
  `PageLoader.tlsStrict = false` is set. Redirect limit and per-request
  timeout are enforced.
- Gap: no certificate pinning/CT enforcement, no custom CA management UI, no
  download malware scanning/Safe Browsing, no HTTP/3.

### Extension blocking and content scripts

- Rust `ExtState` holds URL/kind glob rules and content/background scripts;
  `engine.shouldBlock(url, kind)` is consulted by the shell and `PageLoader`
  for documents, scripts/modules, stylesheets, images/resources, `fetch`/XHR,
  and extension-injected content scripts.
- Extension `chrome.*` APIs run inside page/background JS realms in the same
  process; permissions are UI-managed, but there is no process sandbox or
  per-extension origin isolation.

### DRM / media

- Widevine L3 request/challenge/license/decryption flow and FFmpeg media
  playback live in Rust (`drm.rs`, `media.rs`); errors are returned as values,
  paths are passed through C strings, and FFmpeg is invoked as a subprocess.
- Gaps: keys/device files live in process memory and on disk in user-chosen
  paths; no hardware-backed keystore/L1; not security-audited; DRM license
  server TLS trust relies on Dart/FFmpeg defaults (verify per deployment).

## Known gaps / not implemented

- **Process/site isolation and sandboxing**: all pages, frames, extensions and
  the engine run in one Flutter process; a renderer/RCE bug in the engine or
  Boa is not contained. No seccomp/AppContainer/sandbox profile, no
  site-per-process model.
- **COOP / COEP / CORP**: `Cross-Origin-Opener-Policy`,
  `Cross-Origin-Embedder-Policy`, `Cross-Origin-Resource-Policy` headers are
  not parsed or enforced; `crossOriginIsolated` is not modeled.
- **Permission prompts**: no geolocation/camera/microphone/notifications/
  clipboard/filesystem permission model or prompt UI; JS host APIs are exposed
  as stubs without user consent gates.
- **Sanitization**: no HTML sanitizer for untrusted paste/reader/translation/
  extension content; `innerHTML` and extension-injected markup are parsed
  as-is into the DOM; CSP does not block inline script/event handlers;
  `javascript:` URLs are only filtered in specific paths (e.g. iframe src).
- **Navigation/origin isolation**: URL scheme filtering exists for resources,
  but there is no full same-origin DOM access model across tabs/frames,
  `window.open`/popup protections, or form-action/CSRF protections.
- **Storage/partitioning**: no per-origin storage quota/eviction, incognito
  isolation beyond UI state, or encrypted persistence; saved passwords are
  stored unencrypted locally (documented in README/TASKS).
- **Other**: no Safe Browsing/download scanning, no certificate pinning,
  no CSP reporting, no SRI (`integrity`), no sandboxed iframe enforcement
  (frame content is a scene box; shell may fetch frames separately), no
  `X-Frame-Options` handling, no DNS/DoH controls, no extension signature
  verification.
- **Deep DOM nesting**: layout recursion on very deeply nested elements
  (observed around 60 nested `<div>`s in a debug test thread) can overflow the
  stack and abort the process; `catch_unwind` cannot contain stack overflow.
  The fuzz corpus stays within moderate nesting depth (<= 20).

## Recommended next steps

1. Wire `engine_cookie_header_ctx` / partitioned header through `PageLoader`
   with real top-level-site and partition-key context.
2. Add CSP `script-src` inline enforcement (nonce/hash/`'unsafe-inline'`) and
   expand directives (`object-src`, `frame-src`, `form-action`, `base-uri`).
3. Implement COOP/COEP/CORP parsing and enforce readable cross-origin
   isolation state.
4. Add a real permission gate in the JS bridge and restrict dangerous host
   APIs by default.
5. Add integration tests that exercise every security helper through
   `PageLoader` against `HttpServer` (CSP, mixed content, HSTS, CORS, cookie
   flags) and expand the fuzz corpus with seeded regression inputs from any
   future bug reports.

# Security Audit (working checklist)

> **Updated 2026-12-29:** reflects the Boa-only runtime, expanded CSP,
> persisted HSTS, Secure Mode sandbox renderer, pure-Dart HTTP/3/TLS stack,
> DoH/DoT/OCSP/CT helper modules and the phase-0 audit. Treat
> [`ENGINE_AUDIT.md`](ENGINE_AUDIT.md), [`SECURITY_ROADMAP.md`](SECURITY_ROADMAP.md)
> and [`COMPATIBILITY_MATRIX.md`](COMPATIBILITY_MATRIX.md) as the current
> status documents. This is a concise engineering checklist, not a third-party
> certification or penetration test.

Scope: the Flutter shell + Dart `PageLoader` (`app/lib/net/`), and the Rust
engine core (`engine/src/`) as embedded via `libwebengine` on the Dart FFI
boundary.

Verification hooks in this tree:

- `engine/tests/fuzz_smoke.rs` — deterministic malformed HTML/CSS/JS corpus
  through parse → scripts → layout → scene JSON with panic/per-case budgets.
- `app/tool/perf_budget.dart` — timing, box count, scene JSON and RSS budgets.
- `scripts/run_fuzz_perf.sh` — runs both.
- `scripts/screenshot_regression.sh` + `testdata/screenshots/` — deterministic
  render regression fixture.
- `scripts/linux_sandbox_demo.sh` + `app/test/sandbox_*_test.dart` — helper
  probe/seccomp/supervisor/site-host assertions.

## Implemented protections

### Parsing, scripting, FFI robustness

- HTML is parsed with `html5ever` (spec-compliant tree construction) into an
  arena DOM; malformed/nested/stray-tag input does not panic on the fuzz corpus.
- FFI entry points (`engine_load_html`, `engine_set_viewport`,
  `engine_add_stylesheet`, `engine_scene_json`, `engine_js_eval`, etc.) wrap
  engine work in `catch_unwind`, returning error codes or safe fallback JSON
  instead of unwinding across the C ABI.
- Scripts run in a persistent Boa 0.22 realm on a dedicated OS thread; the
  legacy in-tree interpreter has been removed. Script errors surface via
  `engine_js_last_error` instead of crashing the shell; JS queues are bounded.
- Scene JSON escaping (`engine/src/json.rs::escape`) escapes quotes,
  backslashes and control characters; fuzz tests check balanced JSON shape and
  finite geometry.
- PageLoader caps document size (`maxDocumentBytes`, default 25 MiB), script
  fetch size (600 KiB inlined), module depth/recursion, redirects, request
  timeouts, cached body limits and HTML sanitizer boundaries.

### Content Security Policy (CSP)

- `CspPolicy` parses CSP response headers and `<meta
  http-equiv="Content-Security-Policy">`, combines multiple policies
  (intersection of allowed sources), and supports `default-src`, `script-src`
  (including `-elem`/`-attr`), `style-src`, `img-src`, `connect-src`,
  `frame-src`, `child-src`, `worker-src`, `manifest-src`, `font-src`,
  `media-src`, `object-src`, `base-uri`, `form-action`, `frame-ancestors`,
  `report-uri` and `report-to` parsing/introspection.
- Source matching covers `'none'`, `'self'`, `*`, schemes, host wildcards,
  explicit schemes/ports/paths, nonces and hashes; `strict-dynamic` dynamic
  loading behavior is covered by tests.
- Enforced in `PageLoader` for documents/subresources, stylesheets/`@import`,
  classic scripts, ES modules, images/resources, workers, `fetch`/XHR,
  `<base href>`, frame/media/object prefetch collection and form-action checks;
  violations return 403 on `PageLoader.send`.
- Gaps: `report-uri`/`report-to` are parsed but reports are not transmitted;
  `form-action` enforcement depends on the caller/navigation path; worker/eval
  and iframe coverage is not yet complete across all policy combinations.

### Mixed content, COOP/COEP/CORP, referrer and permissions policy

- `isMixedContentBlocked` / `mixedContentBlockReason` block active/passive
  `http://` subresources on `https://` documents.
- COOP/COEP/CORP parsers and cross-origin isolation context are modeled in
  `site_isolation.dart`; CORP/COEP subresource checks, Referrer-Policy,
  Permissions-Policy, X-Frame-Options/frame-ancestors and HTML sanitizer are
  implemented with tests.
- Gaps: full cross-process origin enforcement and complete frame/worker policy
  propagation remain road-map work.

### HSTS

- `parseHstsHeader` / `HstsStore` parse
  `Strict-Transport-Security: max-age=...; includeSubDomains`; upgrade
  `http://` navigation and redirects to `https://`.
- `PersistentHstsStore` persists entries atomically (temp+rename JSON, 0600
  where supported) with expiry, includeSubDomains, corruption tolerance,
  clear/reload and PageLoader wiring (`hstsStore`/`setHstsStore`).
- Gaps: no HSTS preload list; preload directive is parsed/ignored per spec
  guidance for non-browsers; certificate transparency is not yet a hard
  acceptance gate.

### CORS

- `corsBlockReason` / `corsAllows` validate cross-origin `fetch`/XHR responses
  in `PageLoader.send`: same-origin allowed; cross-origin requires
  `Access-Control-Allow-Origin: *` or exact document origin; credentialed
  requests reject `*` and require `Access-Control-Allow-Credentials: true`.
- Gaps: no preflight (`OPTIONS`) generation/validation; no
  `Access-Control-Expose-Headers`/`Max-Age`/`Allow-Methods`/`Allow-Headers`
  complete handling. CORS checks apply to `PageLoader.send` (fetch/XHR), not
  `<script src>`/stylesheets/images (no-cors semantics).

### TLS, DNS and network

- Dart `HttpClient` verifies TLS by default; untrusted certs are rejected unless
  a host is explicitly allowlisted via `PageLoader.tlsAllowBadCertHosts` or the
  debug escape hatch `tlsStrict = false`. Redirect limits, request timeouts,
  proxy/SOCKS5, cache controls and TLS fingerprint state are enforced.
- Pure-Dart HTTP/2 (HPACK/flow control) and opt-in HTTP/3/QUIC/TLS 1.3 stack
  with built-in X.509 DER chain verification (RSA PKCS#1/PSS, ECDSA P-256/P-384,
  Ed25519) live under `app/lib/net/`.
- `certificate_transparency.dart` parses SCT lists and verifies v1 SCT
  signatures (RSA/ECDSA over log SPKI) plus RFC 6962 Merkle inclusion and
  consistency proofs.
- `dns.dart`/`doh.dart` implement pure-Dart DNS wire encoding/decoding,
  TTL cache, RFC 8484 DoH (GET/POST) and RFC 7858 DoT clients with injectable
  transports; `PageLoader.resolveDns` / `dnsResolver` hooks are available.
- `pki/ocsp.dart` builds/parses OCSP requests and BasicOCSPResponses,
  validates responder delegation/status/freshness and verifies signatures
  (RSA PKCS#1/ECDSA).
- Gaps: DoH/DoT are not yet wired into every platform `HttpClient`/h2/h3
  connection path; OCSP/CRL/CT are not yet mandatory TLS acceptance gates;
  no CRL implementation; no DoH proxy/session resumption/DNSSEC; no custom CA
  management UI or certificate pinning policy UI.

### Cookies, storage and quota

- Rust `JsHost` cookie jar honours `Domain`, `Path`, `Secure`, `Max-Age`,
  `Expires`, host-only default, `HttpOnly`, `SameSite`
  (`Strict`/`Lax`/`None`, default `Lax`, `None` without `Secure` rejected) and
  CHIPS `Partitioned`/partition keys. Context-aware FFI helpers
  (`engine_cookie_header_ctx`, `engine_cookie_header_partitioned`) and shell
  wiring are present, including incognito namespace isolation.
- Storage has UTF-8 byte accounting, 5 MiB quota/LRU eviction/protected keys
  (`StorageQuotaManager`), persistent `web_storage.json` and browser-data
  persistence.
- Gap: saved passwords are still stored unencrypted in `browser_data.json`
  (explicit caveat; platform keystore envelope exists for DRM license files but
  is not yet applied to password storage); cookies/storage files are not
  encrypted at rest.

### Extensions and permission model

- Network block/allow rules, content/background scripts, `chrome.runtime`
  messaging/storage/tabs APIs, extension store/install/permissions UI and
  per-origin permission store/prompt sheet are implemented.
- Gap: extensions and pages share the normal process/realm model; there is no
  full per-extension process isolation or signature verification.

### DRM / media

- Widevine L3 WVD/request/challenge/license protocol, CENC/CBCS decryption,
  FairPlay/PlayReady protocol codecs, external-key pipelines, persistent
  license store with optional platform-keystore envelope, local mock license
  server and FFmpeg media subprocess handling are implemented/tested.
- Gaps: real hardware-backed CDM binaries/certificates (Widevine L1/L3
  device CDM, FairPlay binary exchange/device CDM, PlayReady sealed CDM) remain
  external/unverified; license server TLS trust relies on deployment; keys are
  process memory + local store.

### Sandboxing, site isolation and multi-process foundations

- `site_isolation.dart`: schemeful eTLD+1/IDN/IP/localhost/blob/opaque site
  keys, same-site/origin checks, COOP/COEP cross-origin isolation context and
  `SiteInstanceManager` process-per-site/tab/reuse/limits/eviction model.
- `sandbox_helper` / `sandbox_renderer`: Linux `PR_SET_NO_NEW_PRIVS`,
  hand-built seccomp BPF profiles (default/strict/renderer, deny-net, helper
  supervisor JSON-lines protocol with bounded messages/PDEATHSIG/rlimits),
  namespace/mount/root hide/ro-bind best-effort confinement under PRoot,
  `--require-isolation` fail-closed and applied-vs-requested reporting.
- `SandboxSiteHost`/`SandboxEngineRenderer`/`SandboxUiController`: real worker
  rendering for simple pages, resource broker policy/permission checks,
  opt-in HomePage Secure Mode UI, per-site renderer LRU reuse in
  `SandboxUiController` (bounded pool, stale eviction, dispose cleanup).
- Gaps: normal browsing still runs in one OS process; the sandbox is opt-in and
  read-only for simple pages (pages needing the JS host bridge safely fall
  back); kernel namespace/mount/GPU enforcement is best-effort under PRoot;
  Windows/Android/macOS/iOS OS sandbox implementations are not runtime-verified;
  full JS host bridge inside the sandbox worker remains pending.

## Known gaps / not implemented

- **Default multi-process architecture**: browser/renderer/GPU/network/media
  processes with typed IPC/shared memory and crash recovery are partially
  modeled (site host/helper/supervisor) but normal browsing is still
  single-process.
- **Platform CDM / hardware DRM and hardware media surfaces** remain external.
- **TLS/revocation policy**: no CRL, no mandatory OCSP/CT gate, no cert pinning
  UI; RSA-PSS OCSP signatures and complete responder chain policy beyond issuer
  signature/validity/EKU are not implemented.
- **Secure DNS integration**: DoH/DoT clients exist and are tested, but platform
  HTTP stacks do not automatically use them everywhere yet.
- **CSP reporting** is parsed/exposed only; no report submission/filtering.
- **Password manager encryption**: credentials remain plaintext in
  `browser_data.json` (platform keystore not wired).
- **Extension isolation/signature verification** and **download/Safe Browsing
  heuristics** remain limited; no third-party audit/pen test.
- **Storage/site-data encryption at rest** not implemented.
- **Deep DOM nesting**: layout recursion on extremely deep trees can overflow
  the stack (`catch_unwind` cannot contain stack overflow); fuzz corpus keeps
  moderate nesting depth.

## Recommended next steps

1. Wire DoH/DoT into the default network path and add resolver policy/proxy
   controls; make OCSP/CT results part of TLS acceptance where policy requires.
2. Encrypt saved passwords with the existing platform keystore envelope and
   migrate/keep backward-compatible sync imports.
3. Extend Secure Mode to more pages via a bounded host bridge (fetch/timers)
   and run sandbox verification on real Windows/Android/Linux hosts.
4. Add CSP report delivery and remaining worker/frame policy enforcement.
5. Continue multi-process renderer/GPU/network process separation and
   third-party security review.

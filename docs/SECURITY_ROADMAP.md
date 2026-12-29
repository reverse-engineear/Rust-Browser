# Security Roadmap — Independent Rust Browser Engine

Status: **Phase 0 baseline** (2026-12-27). This is an engineering roadmap, not a
certification. Existing protections are real but not browser-grade hardened;
no third-party security audit has been performed.

## 1. Threat model / assets

Assets: user cookies/session tokens, saved passwords, history/bookmarks,
localStorage/IndexedDB/Cache, downloaded files, DRM license keys/device
identity, browser UI/origin, OS filesystem/network/GPU access, extension
privileges, user privacy (fingerprinting/tracking).

Adversaries: malicious web pages/ads/iframes, compromised renderer content,
malicious or compromised extensions, network attackers/HTTP downgrade,
malicious media/DRM licenses, local unprivileged processes, untrusted downloads,
malicious IPC peers if multi-process.

Current trust boundary: **Flutter shell + Rust engine share one OS process with
the user's privileges**. Page-loader policy and Boa/DOM bounds are not an OS
security boundary. Opt-in Secure Mode (`sandbox_renderer` + helper) narrows
some simple-page rendering but is not yet the default and is not a complete
multi-process renderer.

## 2. Current controls (evidence-based)

- **Parsing/FFI resilience**: html5ever parser; FFI entry points use
  `catch_unwind`/bounds; fuzz_smoke 3 tests/300 corpus; scene JSON escape/finite
  checks; Boa single dedicated OS thread avoids cross-thread GC corruption.
- **Web policy in Dart PageLoader**: CSP (incl. nonces/hashes/`strict-dynamic`),
  CORS, mixed content, HSTS, COOP/COEP/CORP, Referrer-Policy,
  Permissions-Policy, X-Frame-Options/frame-ancestors, SRI (SHA-256/384/512),
  HTML sanitizer, Safe Browsing lookup, download scanner, extension block
  rules, persistent cookies/localStorage/IndexedDB/Cache with quotas.
- **Network**: HTTPS validation via Dart platform TLS / custom TLS1.3 QUIC
  verifier with system root loading; proxy/SOCKS5; redirect/limit/timeouts;
  cache size caps; no raw filesystem shortcuts by page JS.
- **Sandbox/site isolation**: `SiteKey`/`SiteInstanceManager` model, COOP/COEP
  cross-origin isolation; `sandbox_helper` Linux `no_new_privs`, seccomp
  default/strict/renderer profiles, `--deny-net`, root/pivot_root attempts,
  ro/rw binds, hide-path, rlimits, cwd/env sanitization, applied vs requested
  namespace reporting, `--require-isolation` fail-closed; `sandbox_renderer`
  real JSON-lines renderer; `SandboxEngineRenderer` + Secure Mode UI for
  read-only simple pages; supervisor JSON-lines limits/kill/timeouts.
- **DRM/storage**: persistent license store atomic 0600, optional
  AndroidKeyStore/iOS Keychain/Windows DPAPI envelope; keystore missing-plugin
  falls back explicitly; licensed content codecs/DRM protocol tests; no secret
  logging in keystore plugins.
- **Permissions/UI**: per-origin permission store/prompts; incognito tab
  isolation; site data/cookies UI; downloads; password manager (currently
  unencrypted local storage caveat); extension install/permissions UI.

## 3. Known gaps / stale claims to fix

1. Normal browsing runs in one process; a renderer exploit can reach browser
   privileges and user files (only opt-in simple-page sandbox mode exists).
2. Linux sandbox namespaces/mount/GPU hiding are **best-effort** under PRoot;
   kernel enforcement not proven; no full pivot_root/chroot guarantee.
3. Windows/Android/macOS/iOS OS sandbox native implementations are not complete
   or runtime-verified. Windows AppContainer/restricted token/job object,
   Android isolated process/permission boundaries need real code + tests.
4. CSP parses/enforces expanded directives (frame/child/worker/manifest/font/
   media/object-src, base-uri, form-action, frame-ancestors) and exposes
   report-uri/report-to, but report transmission and full worker/eval coverage
   remain incomplete; HSTS is persisted atomically with expiry/subdomains;
   HSTS preload/HPKP obsolete; pure-Dart DoH/DoT clients and DNS wire/cache
   exist but are not wired into every default HTTP connection path; OCSP
   request/response and CT SCT/Merkle verification modules exist but are not
   yet mandatory TLS acceptance gates; CRL is absent and custom TLS lacks full
   X.509 edge cases (DSA, P-521, Ed448).
5. No JIT hardening (Boa interpreter today; if JIT added must use W^X, separate
   process sandbox, no RWX); no native code fuzz/ASAN/TSAN/coverage; fuzz corpus
   limited; no third-party audit/pen test.
6. `docs/security_audit.md` refreshed to match the Boa-only runtime, expanded
   CSP, persistent HSTS, DoH/DoT/OCSP/CT modules and sandbox state; keep it
   updated with future changes.
7. Password manager stores credentials unencrypted in `browser_data.json`
   (explicit caveat) — needs platform keystore-backed encryption.
8. Extension host lacks sandbox/privilege isolation; extension permissions UI
   does not constitute process isolation.
9. Notification/crash reporting/update signing/update integrity not
   implemented; download scanner is heuristic.

## 4. Roadmap

### Phase S0 — audit/baseline (this phase)
- Evidence docs (`ENGINE_AUDIT.md`, this roadmap, updated `security_audit.md`
  eventually), dependency/license inventory, threat model above.
- Add security test inventory/regression gates; mark claims accurately.
- Clean up stale docs (`README.md`, `docs/security_audit.md`,
  `docs/site_isolation.md`).

### Phase S1 — multi-process browser architecture (highest priority)
- Browser process (trusted UI/network/storage), renderer process(es)
  (HTML/CSS/JS/layout/compositor), GPU process, network service, media service.
- Typed IPC protocol with versioning, strict length/type/frame validation,
  capability handles, no raw filesystem/network access from renderer; shared
  memory for frames/textures with lifetime/size validation.
- Per-site/origin process assignment using existing `SiteInstanceManager`;
  cross-site iframe isolation; process crash recovery; browser shutdown cleanup;
  memory/CPU limits; sandboxed utility processes.
- Never claim isolation while renderer can read browser-process memory or bypass
  kernel sandbox.

### Phase S2 — OS-native sandboxing per platform
- **Linux**: real user/mount/pid/net namespaces, pivot_root/chroot, seccomp-BPF
  per role, no_new_privs, cgroup/rlimits, filesystem mount allow-list, GPU/device
  filtering, seccomp user notification where needed; verify with integration
  tests outside PRoot if possible; fail-closed in production profiles.
- **Windows**: restricted token/low integrity/AppContainer, Job Objects,
  handle/process/mitigation policies, win32k/vulnerable driver mitigations where
  available, DPAPI/keystore protection; real Windows host tests in CI.
- **Android**: app sandbox + isolated process/service, SELinux, seccomp, no
  network/file permission for renderer beyond broker; `isolatedProcess` where
  applicable; verified on device.
- Role-specific policies (renderer: no network/file/media direct; GPU: no file;
  network: DNS/proxy/cookie broker; media: media-only device access).

### Phase S3 — renderer/parser/memory hardening
- FFI boundary audit: every pointer/len/enum/string validated; fuzz all exports;
  catch_unwind at every boundary; no panics across C ABI.
- HTML/CSS/JS/layout fuzz + structure-aware corpus, ASAN/TSAN/valgrind CI, OOM/
  stack/depth/cycle limits in all recursive passes (layout/html/JS/boilerplate).
- Boa runtime hardening: realm/timer/queue bounds, memory caps, stable GC
  lifetime, CSP/eval isolation; evaluate JS engine security if replacing.
- Media/DRM parsers (MP4/CENC/PSSH/PlayReady/FairPlay/SOAP) hardened bounds/fuzz.
- WebAssembly validator/interpreter bounds/fuel tested; future JIT needs PID
  separation and W^X.
- GPU backend: shader validation, resource limit caps, device-loss recovery;
  no untrusted shader execution outside sandbox.

### Phase S4 — web platform security correctness
- Complete CSP directives/reporting, nonce/hash/strict-dynamic; enforce in
  iframes/workers/SW/eval; CORS/COEP/COOP/CORP/referrer/permissions/mixed
  content consistently across processes; HSTS persistent store; cookie
  partitioning/CHIPS/SameSite correctness; SRI/integrity; X-Frame-Options.
- Enforce same-origin/CTA/opaque origins in renderer, not only PageLoader;
  cross-origin isolation/SharedArrayBuffer/timer clamping.
- TLS/PKI: full certificate chain validation, revocation/OCSP/CRL/CT policy,
  pinning handling, secure DNS/DoH optional, cipher hardening, key storage.
- Safe Browsing/download scanner improvements; extension permission isolation;
  password manager encryption via platform keystore.
- Permission broker (camera/mic/geolocation/notifications/clipboard) enforced
  via IPC broker + OS sandbox, not just UI.

### Phase S5 — DRM/media trust
- Real vendor-authorized CDM integrations only (Widevine L1/L3 via device OEM,
  PlayReady via license/device cert, FairPlay via Apple cert/device); never
  claim availability without authorization/device tests.
- Key storage: platform keystore/secure enclave; license store encryption and
  rotation; threat model for malicious license responses; media parser fuzz.
- FFmpeg subprocess/device sandboxing; no shell/injection via media filenames/
  URLs; hardware decode surface isolation.

### Phase S6 — verification/release security
- Continuous fuzzing/OSS-Fuzz-style corpus, coverage gates, dependency scanning
  (cargo audit/npm/pub), license compliance, SBOM.
- Third-party penetration test / bug bounty before production claims; security
  response policy; crash reporter with opt-in privacy; signed reproducible
  release artifacts + update signature verification.
- Production compatibility/security dashboard; never mark tasks complete on
  compile/test alone.

## 5. Acceptance criteria for a "secure browser engine" claim

- Default multi-process site isolation with real OS sandbox verified on Linux,
  Windows, Android (device tests).
- Independent security review/pen-test with no unresolved critical findings;
  fuzz/ASAN/TSAN suites green; FFI/parser/media hardening.
- Complete origin/policy enforcement across documents/iframes/workers/SW/fetch;
  complete PKI/cert validation; encrypted credential/license storage.
- No false claims for DRM L1/PlayReady/FairPlay; vendor-authorized binaries and
  device verification only.

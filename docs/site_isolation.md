# Site Isolation and OS Sandbox Policy

> **Audit note (2026-12-27):** The policy/sandbox layers are now partially wired
> via `SandboxUiController` Secure Mode (read-only simple-page scenes), while
> normal browsing is still in-process. See [`ENGINE_AUDIT.md`](ENGINE_AUDIT.md)
> and [`SECURITY_ROADMAP.md`](SECURITY_ROADMAP.md) for current status.


Status: **policy/model layer implemented and unit-tested; not yet wired into
the running Flutter shell or Rust engine.**

This document describes the site-isolation process model and OS sandbox policy
modules added under `app/lib/security/`, how a future multi-process host should
integrate them, and the security properties and gaps that remain.

## Current state (honest summary)

Today the Flutter shell embeds the Rust engine in-process through Dart FFI
(`app/lib/engine/engine.dart` → `libwebengine`). Every page and every iframe
executes in the same OS process, with the same filesystem, network and device
permissions as the shell. The existing `PageLoader` security layer enforces
CSP, CORS, COOP/COEP/CORP, X-Frame-Options/frame-ancestors, Referrer-Policy,
Permissions-Policy, mixed-content blocking and HSTS, and the shell has a
per-origin permission store, HTML sanitizer, Safe Browsing and download
scanner. None of those are OS process boundaries.

What is implemented now:

- `app/lib/security/site_isolation.dart`
  - `SiteKey` / `siteKeyFor()` — schemeful site key derived from
    `scheme + eTLD+1 approximation`, with punycode normalization for IDN hosts,
    lowercase hosts, IPv4/IPv6/localhost handling, port-insensitive site keys,
    blob inner-origin handling and explicit opaque origins for
    `about:`, `data:`, `javascript:`, `file:`, etc.
  - `isSameSite()`, `isCrossOrigin()`, `isSameOrigin()`,
    `canonicalOriginForUrl()`, `isSameOriginValue()`.
  - `CrossOriginIsolationContext` — COOP/COEP evaluation reusing
    `net/security.dart` parsers; cross-origin isolation requires
    `COOP: same-origin` plus `COEP: require-corp` (or `credentialless`, matching
    the loader). Gates `SharedArrayBuffer`, high-resolution timers and
    `performance.measureUserAgentSpecificMemory`.
  - `postMessageBlockReason()` / `postMessageSenderBlockReason()` and
    `decidePostMessage()` — target-origin and receiver-side sender-origin
    checks.
  - `evaluateOpenerPolicy()` / `decideOpenerRelation()` — COOP same-origin
    severs cross-origin openers; `same-origin-allow-popups` preserves popup
    openers; `unsafe-none` shares.
  - `decideFrameEmbedding()` — wraps existing X-Frame-Options/CSP
    frame-ancestors enforcement and reports cross-site/separate-process hints.
  - `decideSitePermission()` — grant-list + Permissions-Policy decision helper
    (deliberately does not import UI/private files).
  - `SiteInstanceManager` — assigns documents to renderer process ids under
    `ProcessModel.processPerSite` or `processPerTab`, reuses same-site
    processes, gives cross-site iframes a separate process, isolates each
    opaque origin, tracks COOP/COEP isolation per document/frame, enforces
    `maxProcesses` with idle LRU eviction, supports `ProcessReusePolicy`
    (`reuseIdle`, `reuseWithinIdleTimeout`, `evictOnClose`), kills/evicts idle
    processes, emits events, maps URLs to process ids and serializes snapshots
    to JSON.
- `app/lib/security/sandbox_policy.dart`
  - `SandboxPlatform` (linux/android/windows/macos/ios), `ProcessRole`
    (browser/renderer/gpu), `SandboxCapability` (network, filesystem
    read/write, clipboard read/write, media, microphone, camera, geolocation,
    notifications, gpu, sharedMemory).
  - `SandboxCapabilities` / `SandboxProfile` — capability flags and read/write
    path lists, Linux/Android namespace/seccomp/`noNewPrivs`/capability-drop
    flags, Windows job-object/low-integrity/AppContainer flags, macOS/iOS app
    sandbox, Android `isolatedProcess`, and permission-grantable capability
    set.
  - `SandboxPolicy` — restrictive default profiles per platform and role,
    `effectiveCapabilities(role, grantedPermissions)`, `allows(...)`,
    validation/normalization, JSON round-trip, and a descriptive Linux
    seccomp/namespace pseudo-profile plus launcher args/script (generated as
    text/data only, never executed).
  - `SandboxBackend` / `InMemorySandboxBackend` — pluggable backend interface
    and in-memory test backend.
  - `SandboxEnforcer` — verifies launch requests against profiles, rejects
    impossible escalation (direct renderer network, filesystem/GPU access,
    non-grantable permission escalation, unsupported platform/role/backend,
    invalid profiles), applies allowed profiles through the backend, supports
    origin-scoped expiring `grantPermission(origin, capability, duration)`,
    revocation (with backend notification) and an in-memory audit log/JSON
    snapshot.
- `app/test/site_isolation_test.dart` — deterministic unit tests for all of the
  above (site keys, isolation context, postMessage/COOP, frame embedding,
  permissions, process manager reuse/isolation/eviction/limits/COOP flags,
  sandbox defaults per platform/role, capability gating/expiry/escalation,
  audit and JSON serialization).

## Architecture

### Site keys and process assignment

A site key is `scheme://registrable-domain` (for example
`https://example.com`). It intentionally excludes ports and paths: ports and
paths are part of an origin, not a site. Two documents on the same site but
different origins (`https://www.example.com` and `https://api.example.com`)
are same-site and may share a renderer process, but remain cross-origin for
DOM/postMessage/CORS checks (DOM access still requires an origin check; site
isolation only bounds the process).

The public-suffix handling is a **small approximation**, not the full Public
Suffix List. It includes common two-label ccTLD suffixes (`co.uk`, `com.au`,
`co.jp`, ...) plus a handful of private suffixes (`github.io`, `appspot.com`,
...); unknown suffixes fall back to the last two labels. `localhost`, IPv4
and IPv6 literals are kept as whole site hosts. IDN labels are decoded and
punycode-encoded (`bücher.example` → `xn--bcher-kva.example`).

`SiteKey.opaque` represents origins with no usable network origin.
`siteKeyFor('about:blank')` / `data:` return opaque keys; two anonymous opaque
keys are never same-site. When `SiteInstanceManager.assign()` receives an
opaque URL without an explicit `opaqueNonce`, it generates a unique opaque site
key per document (`opaque-1`, `opaque-2`, ...), so each opaque/srcdoc/opaque
data document receives its own process. A caller that wants to model a shared
opaque identity (for example a sandboxed frame group) can pass a stable
`opaqueNonce` or explicit `SiteKey`.

`SiteInstanceManager` rules:

1. A same-site frame reuses its parent document's live process.
2. Otherwise an existing live process for the same site key is reused:
   - `ProcessModel.processPerSite`: shared across tabs.
   - `ProcessModel.processPerTab`: only within the same tab id (otherwise a
     new process is created, even for the same site).
3. Cross-site iframes (different site key from the parent) never share the
   parent's process. Under process-per-site they may share with another
   process for their own site; under process-per-tab they share only within
   the same tab and same site.
4. `ProcessReusePolicy.reuseIdle` keeps idle processes warm and reuses them.
   `reuseWithinIdleTimeout` reuses only while idle duration ≤ `idleTimeout`.
   `evictOnClose` kills the process as soon as its last document closes.
5. At `maxProcesses`, the least-recently-used idle process is evicted. If all
   processes are active, `ProcessLimitExceededException` is thrown and a
   `limitReached` event is emitted; optionally `allowActiveEviction: true`
   force-kills the LRU active process (off by default).
6. Navigation of the same `documentId` detaches the old assignment before
   creating the new one, so a cross-site navigation does not leave a stale
   process mapping behind.

Cross-origin isolation in the manager:

- Top-level document: `COOP: same-origin` + `COEP: require-corp` (or
  `credentialless`) → `crossOriginIsolated == true`.
- Nested frame: COOP is ignored for frames (as browsers do); the frame is
  cross-origin isolated only if its parent document is cross-origin isolated
  **and** the frame response has `COEP: require-corp`/`credentialless`.
- Callers can also pass explicit `crossOriginIsolated` booleans when headers
  were already evaluated elsewhere; frames still require an isolated parent.

### Sandbox profiles

Defaults are least-privilege per role:

- **Renderer** (all platforms): direct network denied (`network: false`) with
  `networkViaBroker: true`; filesystem write denied (`filesystemWrite: false`)
  with `filesystemWriteViaBroker: true` (downloads/temp saves go through a
  browser broker); read-only path allowlist; no clipboard/media/camera/
  microphone/geolocation/notifications/GPU/shared memory by default. Camera,
  microphone, geolocation, notifications, clipboard read/write, media/
  autoplay and shared memory are *grantable* through runtime permissions.
  - Linux: user/network/mount/pid/ipc/uts/cgroup namespaces, seccomp,
    `noNewPrivs`, drop all capabilities.
  - Android: `isolatedProcess`, seccomp, `noNewPrivs`, mount/ipc/uts
    namespaces, drop all capabilities.
  - Windows: job object, low-integrity token, AppContainer.
  - macOS/iOS: app sandbox (seatbelt-style).
- **Browser**: broader broker process — network, clipboard, media,
  notifications, GPU, shared memory, read/write to app/temp/download paths;
  device capabilities (camera/microphone/geolocation) still permission-gated.
  Platform isolation is lighter than the renderer (for example Linux browser
  uses seccomp + IPC/UTS namespaces but not a network namespace; Windows uses
  a job object; iOS keeps app sandbox).
- **GPU**: GPU + shared memory only, no network, no write access, no devices
  or clipboard; strong namespace/job-object/app-sandbox flags per platform.

`SandboxProfile.grantableCapabilities` is the boundary between profile and
runtime permission. `effectiveCapabilities(grantedPermissions)` can only
enable a capability that is in that set; granting `network`,
`filesystemRead/Write` or `gpu` via site permissions is impossible and
`SandboxEnforcer.grantPermission()` throws `SandboxEscalationException` (and
records a denied audit entry).

Validation (`SandboxProfile.validate()` / `SandboxPolicy.validate()`) checks:

- absolute paths, no NUL bytes, no `..` traversal;
- sensitive write roots (`/etc`, `/usr`, `/bin`, `/lib`, `/dev`, `/proc`,
  `/sys`, `/System`, `/Library`, `C:\Windows`, `C:\Program Files`, ...);
- `filesystemWrite` requires valid write paths;
- platform-inapplicable flags (Linux namespace/seccomp on Windows/macOS/iOS,
  Windows job-object flags on Linux, etc.);
- renderer requirements (no direct network, Linux seccomp/`noNewPrivs`/drop
  capabilities/mount+pid namespaces, Windows job object, Apple app sandbox,
  Android `isolatedProcess`, no direct GPU);
- grantable set contains only site-delegable capabilities.

`normalized()` canonicalizes/deduplicates/sorts paths, clears disabled path
lists and platform-inapplicable flags, and strips non-delegable grantables. It
never adds permissions.

Linux pseudo-profile generation:

- `SandboxPolicy.linuxSeccompNamespaceConfig(role)` returns data describing
  default action `SCMP_ACT_ERRNO` / `EPERM`, an architecture list, allow-list
  syscalls per role, a deny list (`ptrace`, `mount`, `bpf`, `perf_event_open`,
  module loading, `kexec`, `userfaultfd`, ...; renderer also denies
  socket/connect networking syscalls), namespace list/flags, empty capability
  sets when `dropAllCapabilities`, filesystem allowlists and broker flags.
- `linuxSandboxArgs(role)` returns descriptive bubblewrap-like arguments
  (`--unshare-*`, `--no-new-privs`, `--seccomp-profile=...`, `--ro-bind`,
  `--bind`, `--network-via-broker`, `--filesystem-write-via-broker`).
- `linuxSandboxScript(role)` renders those arguments into a commented shell
  pseudo-script explicitly marked descriptive-only. **Nothing in this module
  executes these args or installs the seccomp config.**

### Enforcer and audit

`SandboxEnforcer.launch(request)`:

1. Validates process id, platform/backend support and role profile existence.
2. Validates the profile; invalid/unsafe profiles are denied with
   `invalidProfile` and validation errors.
3. Computes effective capabilities from active, non-expired grants for
   `request.origin`.
4. Rejects requested capabilities:
   - not in profile's base/grantable capabilities → `escalationRejected`
     (for example renderer `filesystemWrite`, direct `network`, `gpu`);
   - grantable but not granted for this origin → `capabilityNotGranted`;
   - renderer using `usesNetworkBroker` is allowed only when
     `networkViaBroker` is true.
5. Records an audit entry and, if allowed, calls
   `SandboxBackend.applyProfile(request, profile)` and marks the process active.
   Backend failures become `backendFailure` audit/deny decisions.

Permission grants are keyed by normalized origin + capability with an explicit
expiry (`grantedAt`, `expiresAt`). Expired grants are rejected (and audited as
`permissionExpired`) at lookup/launch time; expiry is strict (`expiresAt` must
be after now). `revokePermission` removes the grant, notifies the backend for
active processes belonging to that origin, and is audited. The audit log
records grants, revocations, expirations, verifies, launches and terminations
as JSON-serializable entries.

## Future integration plan (Flutter shell + Rust engine)

The modules are intentionally dependency-light (`dart:convert`, `dart:io` for
platform detection, and read-only reuse of `net/security.dart` parsers) so a
multi-process host can adopt them incrementally.

1. **Process-per-site renderer host**
   - Move engine execution into a renderer process (separate helper binary or
     worker process) keyed by a `SiteInstanceManager` process id.
   - On each top-level navigation/iframe creation, call
     `SiteInstanceManager.assign(...)` with the URL, tab id, parent document
     id (for frames) and response headers. Send the resulting `processId`,
     `siteKey`, `crossOriginIsolated` and any separate-document/opaque
     identity over the launch/IPC channel.
   - Keep same-site navigations in the same renderer process; cross-site
     iframes spawn/reuse a renderer for their own site key. Opaque documents
     (sandboxed/srcdoc/data) get unique isolated processes by default.
2. **IPC broker**
   - The browser process becomes the only process with network sockets,
     download save paths, clipboard and OS permission access.
   - Renderer network fetches (HTTP/HTTPS/WebSocket) are sent as brokered IPC
     requests carrying the requesting site/origin; the browser applies
     `PageLoader` security checks (CSP/CORS/CORP/COEP/mixed content/HSTS/Safe
     Browsing) and returns bytes or responses. Renderer filesystem writes are
     limited to brokered download/temp saves.
   - Flutter UI communicates with the browser process; renderer scenes/frames
     reference process ids. `postMessage`/focus/navigation messages are
     validated with `postMessageBlockReason` / `decidePostMessage` and
     `siteKey`/origin checks on both sides.
3. **Sandbox launch path**
   - On renderer creation, build a `SandboxLaunchRequest` for the role
     (`renderer`, `browser`, `gpu`) and call `SandboxEnforcer.launch()`.
   - The browser process holds the real `SandboxBackend`:
     - Linux: bubblewrap/unshare namespace flags + seccomp filter installed
       from an exported/generated profile; `PR_SET_NO_NEW_PRIVS`; empty
       capability bounding set.
     - Android: `isolatedProcess` (or dedicated service/UID) + seccomp.
     - Windows: job object with UI/process limits, low-integrity token and/or
       AppContainer.
     - macOS/iOS: app sandbox entitlements / XPC service boundary.
   - Map origin permission grants from the existing shell permission store
     (or `SandboxEnforcer.grantPermission`) into launches. Revocation/expiry
     should trigger backend capability revocation and, if needed, renderer
     restart. Keep grants scoped by origin, never by site key only.
4. **Cross-origin isolation**
   - Use `CrossOriginIsolationContext` for each document; expose
     `crossOriginIsolated` to the engine JS environment so
     `SharedArrayBuffer`, high-resolution timers and
     `performance.measureUserAgentSpecificMemory` are gated. Propagate
     isolation down frames only via the manager's frame rules.
   - Use `evaluateOpenerPolicy` when creating/navigating windows to decide
     whether to sever `window.opener` and isolate browsing context groups.
5. **Lifecycle/limits**
   - Hook `SiteInstanceManager` listeners to spawn/kill real renderer
     processes. Use `evictIdle`/`reuseWithinIdleTimeout` to bound memory,
     `maxProcesses` to cap process count, and crash recovery to re-assign
     documents. Persist/serialize `snapshot()` for debugging and diagnostics.

## Security properties (if wired as designed)

- Cross-site iframes cannot share a renderer process with their parent;
  same-site documents may share one.
- Opaque origins (sandboxed frames, srcdoc, data/about documents) are isolated
  per identity and never same-site with network origins.
- Renderers have no direct network or filesystem-write capability; I/O goes
  through a broker that can enforce site policy and user permissions.
- Device/media/clipboard access is denied by default and only enabled by
  origin-scoped, expiring, revocable grants; filesystem/network/GPU cannot be
  escalated via site permissions.
- Invalid/dangerous sandbox profiles (writable system paths, missing renderer
  seccomp/`noNewPrivs`, direct renderer network/GPU) are rejected before launch
  and audited.
- Every launch/grant/revocation/expiry/termination decision is recorded in the
  audit log; backend application is pluggable for testing and real OS wiring.

## Known gaps and limitations

- **No OS process boundary yet**: the shell still runs the Rust engine
  in-process; `SiteInstanceManager` is not called by `home_page`/`page_loader`,
  and `SandboxEnforcer` has no real OS backend. No renderer is spawned,
  sandboxed or seccomp-filtered today.
- **No IPC broker yet**: brokered network/filesystem semantics are only
  modeled as capability flags; the existing `PageLoader` still performs network
  requests in the Dart isolate with the shell's privileges.
- **Public suffix approximation**: `_multiLabelPublicSuffixes` is a small
  manual list, not the full PSL. Unknown multi-label public suffixes can
  over-share a registrable domain (for example an unlisted ccTLD suffix);
  `*.localhost` and unusual IPv4 forms are not fully spec-parsed.
- **Origin parsing**: uses Dart `Uri` plus a light origin normalizer; it is not
  a complete WHATWG URL parser (no full IDNA UTS #46 mapping, no IPv4 weird
  forms, limited blob/filesystem handling).
- **COOP details**: helper models opener retention and browsing-context-group
  isolation heuristically; it does not implement browsing context group
  switching, `Cross-Origin-Opener-Policy-Report-Only`, or full spec popup
  interactions.
- **Cross-origin isolation**: treats `COEP: credentialless` as isolating
  (matching the existing loader); credentialless subresource rules are not
  modeled. Frame propagation is simplified to parent-isolated + frame COEP.
- **SiteInstanceManager is single-threaded in-memory**: no real process
  lifecycle/crash handling, no shared-memory or origin-agent-cluster grouping,
  no per-site process reuse across browser restarts, no persistence. Process
  per-tab isolation is approximate (per `tabId` string).
- **Seccomp/namespace config is descriptive**: syscall allowlists are not
  exhaustive/verified for a specific Rust engine binary or libc, and no BPF
  filter is compiled or installed. The generated script is documentation data
  only and must not be treated as a ready-to-run sandbox.
- **Platform profiles are targets, not verified configurations**: Android
  `isolatedProcess`, Windows AppContainer/low-integrity, and macOS/iOS app
  sandbox entitlements require platform-specific host/package integration
  (manifest/entitlements/helper binaries) that is not present in this repo.
- **Permission integration is not connected**: `decideSitePermission` and
  `SandboxEnforcer` grants are independent of the persisted
  `ui/permissions.dart` store; a real host must bridge them carefully,
  including revocation on site-permission changes and per-tab/incognito scope.
- **Audit log is in-memory only** and unbounded (tests/demos only); a real host
  should rotate/persist it securely.
- **Timing/TOCTOU**: policy checks are point-in-time; a real launcher must
  ensure the profile is applied before handing control to untrusted engine
  code and must not let the renderer modify its own broker policy.

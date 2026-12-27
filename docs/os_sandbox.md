# Linux OS Sandbox Helper & Dart Host Manager

This document describes the Linux OS sandbox wiring added alongside the
existing policy layer:

| Piece | Path | Role |
| --- | --- | --- |
| Rust helper (std only) | `engine/src/bin/sandbox_helper.rs` | Probes kernel support; applies `PR_SET_NO_NEW_PRIVS`, selectable seccomp-BPF profiles (`default`/`strict`/`renderer`, network syscall denial with `--deny-net`/`--unshare-net`), best-effort namespaces/mount binds, optional `--root` chroot/pivot_root confinement, `--hide-path`, rlimits, cwd + env sanitization; runs commands under the filter; reports per-worker `applied_namespaces`/`appliedIsolation` via a status pipe to the supervisor; JSON-lines supervisor (`--supervise`) + sandboxed worker mode (`--worker`) with resource options including `--deny-gpu`; `--supervise --renderer [PATH]` defaults workers to `sandbox_renderer`. |
| Rust engine renderer worker | `engine/src/bin/sandbox_renderer.rs` | Standalone JSON-lines worker using the crate's public `html`/`js`/`layout`/`scene` modules: `hello`, `render {url, html, width?, height?, ops?}` (HTML parse + inline scripts + optional eval/css ops + layout -> scene JSON boxes/height/logs/errors), `ping`, `navigate`, `command`, `resource.fetch` (forwards `net.fetch` to host via broker), `shutdown`. Bounded input/output, malformed-safe, panic-contained. |
| Dart protocol | `app/lib/security/sandbox_protocol.dart` | JSON-line envelope validation, partial-chunk framing (1 MiB cap), message types, request-id correlator. |
| Dart broker | `app/lib/security/ipc_broker.dart` | In-process renderer↔browser router: endpoints/process ids, request/response correlation + timeouts, event broadcast, `SandboxPolicy` capability/permission checks, audit log, limits. |
| Dart supervisor | `app/lib/security/sandbox_supervisor.dart` | Spawns `sandbox_helper --supervise`, manages workers per site/role with `SiteInstanceManager`/`SandboxPolicy`, JSON-line I/O, crash detection + backoff restarts, max procs, direct fallback (`enforced=false`). |
| Dart host manager | `app/lib/security/sandbox_host.dart` | Resolves/builds the helper, probes it, validates profiles through `sandbox_policy.dart`, wraps or falls back on launches, runs processes with timeouts, records a bounded audit log. |
| Dart resources | `app/lib/security/sandbox_resources.dart` | `SandboxResourceLimits` (maxMemoryMb/maxOpenFiles/maxProcesses, ro/rw/hide paths, isolated/host net mode, `denyNet`, `seccompProfile` default/strict/renderer, `requireIsolation`, `root`, cwd), validation (cwd must stay inside `root`), helper/supervisor arg builders, path-containment helpers. |
| Dart renderer | `app/lib/security/sandbox_renderer.dart` | One isolated renderer process/session: launch via `SandboxSupervisor.launchWorker` with renderer profile + resources, `hello` handshake, command/navigate/render/fetch IPC envelopes, renderer→host resource requests, graceful shutdown, crash recovery, echo-worker support. |
| Dart engine renderer | `app/lib/security/sandbox_engine_renderer.dart` | `SandboxEngineRenderer` launches the real `sandbox_renderer` binary through `SandboxSiteHost`/supervisor/helper, resolves binary via explicit path/`SANDBOX_RENDERER_BIN`/sibling/repo build dirs, performs handshake, sends real `render` with HTML/URL/width/ops, parses scene JSON, routes resource fetches through the broker, forces isolated net + `denyGpu`, and exposes honest fallback (`fallback=true`, `enforced=false`) when helper/renderer are missing. |
| Dart site host | `app/lib/security/sandbox_site_host.dart` | Orchestrates renderer processes per site, COOP/COEP isolation decisions, `IpcBroker` resource routing (network fetch, allowed file roots, clipboard/media grants, sharedMemory), process/total-memory limits, audit, honest in-process fallback, `runSelfTest()`. |
| Sandbox UI controller | `app/lib/security/sandbox_ui_controller.dart` | Lazy opt-in Secure Mode wrapper: probes helper/renderer capabilities without throwing into `SandboxUiStatus` (`available`/`enforced`/`fallback`/`reason`/`helperPath`/`rendererPath`/`appliedIsolation`/`capabilities`), renders with strict/denyNet/isolated/denyGpu/`requireIsolation` defaults through `SandboxEngineRenderer`, converts scene JSON with `EngineScene.fromJsonString`, bounded cache (default 4, URL/size/html+css hash), `cancel()`/`dispose()` cleanup, and host-bridge page detection (`fetch`/XHR/timers/WebSocket/storage/cookies/external scripts) so script-heavy pages safely fall back to the in-process renderer. |
| Shell Secure Mode UI | `app/lib/ui/home_page.dart` | Settings + side-menu "Secure renderer sandbox" entry opens `SecureRendererSettingsSheet` (status, helper/renderer paths, applied isolation, enable + require-isolation toggles persisted as `secureRendererEnabled` / `secureRendererRequireIsolation` in `browser_data.json`, off by default). Enabled navigation renders simple pages into a read-only sandbox scene; fallback shows `Sandbox unavailable — using in-process renderer` and keeps the normal `engine.loadHtml` path untouched. Normal mode/off default has no probe/session spawn. |
| Policy engine (existing) | `app/lib/security/sandbox_policy.dart` | Source of truth for `SandboxProfile`, `SandboxPolicy`, `SandboxEnforcer`, process roles, capabilities and descriptive namespace/seccomp profiles. |
| Site isolation (existing) | `app/lib/security/site_isolation.dart` | Process-per-site renderer model; the supervisor/host assign site-scoped documents/process ids and COOP/COEP isolation decisions. |
| Tests | `app/test/sandbox_site_host_test.dart`, `app/test/sandbox_engine_renderer_test.dart`, `app/test/sandbox_ui_test.dart` | Resource validation (including `denyGpu`), renderer lifecycle/handshake/crash recovery, host isolation/limits/resource permission denies/fallback, helper CLI checks + live echo self-test; direct `sandbox_renderer` protocol/malformed/oversize tests, live helper+renderer render/JS/DOM scene, broker resource permission denial, limits, and fallback tests; UI controller probe/status fallback, strict render defaults/scene conversion, opener/render errors, bounded cache, cancel/dispose, host-bridge detection, and settings-sheet toggle/status widget tests. |
| Demo script | `scripts/linux_sandbox_demo.sh` | Builds `sandbox_helper` + `sandbox_renderer` (debug), runs `--check --json` with deny-gpu + seccomp-profile/isolation capability assertions, default and strict `--self-test --json`, strict worker syscall denial (`pidfd_open`/`socket` EPERM via Python ctypes when available; `io_uring_setup` is also in the strict list but some PRoot hosts emulate it to ENOSYS before seccomp), option validation + `--require-isolation` fail-closed checks, a sandboxed `echo`, a restricted worker (`rlimit`/`cwd`/env), best-effort namespace run, a `--supervise` JSON-lines round-trip with echo worker + applied-namespace reporting, and a real sandboxed engine render (`--supervise --renderer ...` with strict/deny-net) verifying DOM mutation/scene JSON. |

The helper enforces **no_new_privs + a selectable seccomp profile always** (default small deny-list, strict extended deny-list, renderer strict+network; network syscalls also denied with `--deny-net`/`--unshare-net`), plus **requested rlimits/cwd/env sanitization** (fails closed if setrlimit/cwd fail) and **best-effort namespaces/mount bind paths/root confinement** (requested operations that the container/PRoot blocks are reported to stderr and skipped, and recorded in per-worker `applied_namespaces`/`appliedIsolation`; `--require-isolation` turns any skip into a fail-closed worker error). Explicit `strict`/`renderer` profiles and `--require-isolation` also fail closed if seccomp cannot be installed. It probes what the kernel/container allows and reports honest booleans in `--check --json` instead of claiming enforcement that did not happen.

## Architecture

```
Flutter shell / Dart host
  SandboxPolicy + SandboxEnforcer      (app/lib/security/sandbox_policy.dart)
        │  validate profile/role/capability request
        ▼
  SandboxHost                          (app/lib/security/sandbox_host.dart)
        │  probe() -> Process.start(helper, ['--check','--json'], 5s)
        │  buildLaunchCommand() -> helper --run -- <cmd...>  OR direct fallback
        │  launch()/runToCompletion() -> Process.start, timeout, audit
        ▼
  sandbox_helper (Rust, std only)      (engine/src/bin/sandbox_helper.rs)
        │  prctl(PR_SET_NO_NEW_PRIVS, 1)
        │  prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &sock_fprog)
        │  spawn/wait command (optional timeout -> exit 124)
        ▼
  child process (inherits no_new_privs + seccomp across fork/exec)
```

### `sandbox_helper` flags

| Flag | Behaviour |
| --- | --- |
| `--check [--json] [--seccomp-profile default\|strict\|renderer]` | Probes arch, kernel release/version, rustc version, whether `PR_SET_NO_NEW_PRIVS` succeeds (in a forked child), whether seccomp is available (`PR_GET_SECCOMP`) and whether the BPF filter can actually be installed (in forked children) for default/strict/renderer profiles (`seccomp_profiles` map), root chroot probe (`root_confinement`), plus forked `unshare` probes for `CLONE_NEWUSER`, `CLONE_NEWNS`, `CLONE_NEWNET` and `CLONE_NEWPID`. JSON includes selected `seccomp_profile`/`seccomp_profile_supported`, `deny_net`, `require_isolation`, `namespaces: {user, mount, net, pid}`, `namespaces_detail`, `rlimits: true`, and `helper_capabilities` (`namespaces`, `rlimits`, `cwd`, `envSanitize`, `rlimitNofile`, `rlimitNproc`, `maxMemory`, `supervisorOptions`, `seccomp`, `seccompProfile`, `seccompProfiles`, `noNewPrivs`, `denyNet`, `rootConfinement`, `requireIsolation`, `hidePath`, `appliedNamespacesReporting`, `workerOptions`). Also advertises `supervisor: true`, `protocol_version: 1`, `supervisor_protocol: 1` and `max_message_bytes: 1048576`. Exits `0` even when features are unavailable; JSON reports honest booleans. |
| `--self-test [--json] [--seccomp-profile default\|strict\|renderer\|--strict]` | In the helper process itself: sets `no_new_privs`, installs the selected seccomp filter, then forks children to check that an allowed syscall (`getpid`) works and a denied syscall (`ptrace`) returns `-1` with `EPERM`; for strict/renderer profiles it also verifies `pidfd_open` returns `EPERM` (`denied_strict_eperm`/`denied_strict_syscall`; `ok` requires it when seccomp installs; `pidfd_open` is used because some PRoot/container hosts stub newer syscalls such as `io_uring_setup` to `ENOSYS` before seccomp). If the kernel/container/PRoot rejects filter installation, reports `seccomp_installed: false` / `seccomp_supported` and exits `0` with honest output. |
| `--run [--timeout SECS] [resource flags] -- <cmd...>` | Applies requested resource options (namespaces/mounts/root/rlimits/cwd), `no_new_privs`, installs the selected seccomp filter (default profile warns to stderr and continues if unavailable unless `SANDBOX_REQUIRE_SECCOMP=1`; explicit `strict`/`renderer` or `--require-isolation` fail closed), sanitizes env, spawns the command with cwd, optionally enforces a timeout (kills child, exits `124`), otherwise exits with the child's exit code (`128+signal` if signaled). |
| `--command [--timeout SECS] <cmd...>` | Alias for `--run` without requiring `--`. |
| `--supervise [--max-procs N] [--json-lines] [--timeout SECS] [--renderer [PATH]] [resource flags] [--run -- <cmd...>]` | JSON-lines IPC supervisor. Reads control requests from stdin, launches sandboxed `--worker` children (default command from `--run`, `--renderer`, or per-launch `command`), relays and validates worker output, enforces `max-procs` (1..64), worker timeouts and protocol violations, emits lifecycle events, cleans up children on stdin EOF / `shutdown` / SIGINT/SIGTERM. `--renderer` sets the default command to `sandbox_renderer` (explicit `PATH` or `--renderer=PATH`, else `SANDBOX_RENDERER_BIN`, else the sibling `sandbox_renderer` next to the helper); per-launch `command` still overrides it. Ready event and `hello` response include `capabilities` (`denyGpu`, `denyNet`, `seccompProfile`, `seccompProfiles`, `rootConfinement`, `requireIsolation`, `gpu`, `workerOptions`); per-launch `options` (or supervisor-level default resource flags) are validated, merged and propagated to each worker. `launch` response and `worker-started` event include `applied_namespaces` and `appliedIsolation` read from the worker's status pipe (actual applied namespaces/root/bind/hide/GPU/seccomp vs requested/skipped). Malformed options return `error` `invalid_options`; explicitly disabling `noNewPrivs` returns `denied_option`. |
| `--worker [resource flags] -- <cmd...>` | Internal worker mode used by the supervisor (also usable directly): applies namespace/mount/root/hide/rlimit/cwd options, writes applied-isolation JSON to `SANDBOX_STATUS_FD` when set by the supervisor, sets `no_new_privs` + selected seccomp filter, sanitizes loader/sandbox env vars (including `SANDBOX_STATUS_FD`/`SANDBOX_SECCOMP_PROFILE`), then `exec`s the command inheriting the supervisor's stdin/stdout pipes (stderr inherited too; warnings go to stderr only). Also accepts a leading `--worker-options <json> --` header used by the Dart supervisor to propagate resource options. |
| Resource flags | `--unshare-net` (`CLONE_NEWNET`, loopback-only when available), `--unshare-mount` (`CLONE_NEWNS` + private mounts + `--ro-path`/`--rw-path`/`--ro-bind`/`--bind` bind mounts), `--unshare-user` (`CLONE_NEWUSER` + uid/gid maps), `--no-new-privs`, `--deny-gpu` (policy flag + best-effort mount hide of `/dev/dri` via empty zero-sized tmpfs when a mount namespace is active; honest stderr warning when skipped), `--deny-net` (deny network syscalls via seccomp; implied by `--unshare-net` and renderer profile), `--seccomp-profile default\|strict\|renderer` (or alias `--strict-seccomp`), `--root DIR` (chroot when permitted, else pivot_root fallback under a mount namespace; warning+skip unless `--require-isolation`), `--require-isolation` (fail closed if any requested namespace/mount/root/hide/GPU/seccomp step is skipped), `--hide-path DIR` (empty tmpfs over sensitive dirs such as `/proc`, `/sys`, `/dev` subdirs when mount namespace active), `--ro-path DIR`/`--ro-bind DIR` (recursive bind + read-only/nosuid/nodev remount), `--rw-path DIR`/`--bind DIR` (recursive bind), `--rlimit-nofile N`, `--rlimit-nproc N`, `--max-memory-mb N` (RLIMIT_AS), `--cwd DIR` (must stay inside `--root` when set). Paths must be absolute without `..`; limits are range-checked. Unsupported namespaces are warned on stderr and skipped unless `--require-isolation`; rlimit/cwd/root-in-isolation failures fail closed (exit 1). |
| `--help` / `-h` | Usage text. |

Environment variables for `--run`:

- `SANDBOX_TIMEOUT_SECS` (or `SANDBOX_TIMEOUT`): default timeout in seconds;
  overridden by `--timeout`.
- `SANDBOX_REQUIRE_SECCOMP=1`: fail instead of warning when the filter cannot
  be installed.
- `SANDBOX_SECCOMP_PROFILE`: default seccomp profile for `--run`/`--check`/
  `--self-test` (`default`, `strict`, `renderer`).

### `--check --json` output fields

```json
{
  "helper": "sandbox_helper",
  "helper_version": "0.1.0",
  "arch": "aarch64",
  "arch_supported": true,
  "kernel": "6.17.0-PRoot-Distro",
  "kernel_version": "Linux version ...",
  "rust_version": "rustc ...",
  "no_new_privs": true,
  "seccomp_available": true,
  "seccomp_filter_installable": true,
  "seccomp": true,
  "seccomp_profiles": {"default": true, "strict": true, "renderer": true},
  "seccomp_profile": "default",
  "seccomp_profile_supported": true,
  "deny_net": true,
  "root_confinement": true,
  "require_isolation": true,
  "deny_gpu": true,
  "gpu_isolation": {"policy": true, "mount_hide": true, "seccomp_path_filter": false},
  "namespaces": {"user": true, "mount": true, "net": true, "pid": true},
  "namespaces_detail": {"user": true, "mount": true, "net": true, "pid": true},
  "namespaces_user": true,
  "rlimits": true,
  "helper_capabilities": {
    "namespaces": {"user": true, "mount": true, "net": true, "pid": true},
    "rlimits": true,
    "cwd": true,
    "envSanitize": true,
    "rlimitNofile": true,
    "rlimitNproc": true,
    "maxMemory": true,
    "supervisorOptions": true,
    "seccomp": true,
    "seccompProfile": "default",
    "seccompProfiles": {"default": true, "strict": true, "renderer": true},
    "noNewPrivs": true,
    "denyGpu": true,
    "gpuDevicePolicy": true,
    "gpuMountHide": true,
    "denyNet": true,
    "rootConfinement": true,
    "requireIsolation": true,
    "hidePath": true,
    "appliedNamespacesReporting": true,
    "workerOptions": ["--unshare-net", "--unshare-mount", "--unshare-user",
      "--ro-path", "--rw-path", "--ro-bind", "--bind", "--no-new-privs",
      "--deny-gpu", "--deny-net", "--seccomp-profile", "--strict-seccomp",
      "--root", "--require-isolation", "--hide-path", "--rlimit-nofile",
      "--rlimit-nproc", "--max-memory-mb", "--cwd"]
  },
  "supervisor": true,
  "protocol_version": 1,
  "supervisor_protocol": 1,
  "max_message_bytes": 1048576,
  "ok": true
}
```

`seccomp` is the conjunction of availability and successful filter
installation in the probe child; `seccomp_profiles` separately probes
default/strict/renderer filter installation (strict/renderer also verify
`pidfd_open` returns `EPERM`). `namespaces` probes each namespace with a
forked `unshare` child (`CLONE_NEWUSER`, `CLONE_NEWNS`, `CLONE_NEWNET`,
`CLONE_NEWPID`); a `true` value means `unshare` succeeded in that probe, not
that every mount path operation is permitted. `root_confinement` probes
`chroot("/")` in a forked child. If `/proc/sys/kernel/osrelease` is hidden (for
example by PRoot), the kernel release is derived from `/proc/version`.

### Namespace, mount, rlimit and environment behaviour (`--worker`)

Worker option processing order (before the seccomp filter is installed, since
the deny-list blocks `unshare`, `mount`, `chroot` and `pivot_root`):

1. If `--unshare-user` is requested, call `unshare(CLONE_NEWUSER)` and
   best-effort write `/proc/self/setgroups` (`deny`), `uid_map` and `gid_map`
   mapping the caller's uid/gid to 0. Record actual `applied_namespaces.user`.
2. If `--unshare-mount` is requested, call `unshare(CLONE_NEWNS)` then
   `mount(NULL, "/", NULL, MS_REC|MS_PRIVATE, NULL)`. With a mount namespace
   active, for each `--ro-path DIR`/`--ro-bind DIR`: recursive bind mount DIR
   onto itself (`MS_BIND|MS_REC`) then recursive read-only remount
   (`MS_BIND|MS_REMOUNT|MS_RDONLY|MS_REC|MS_NOSUID|MS_NODEV`); for each
   `--rw-path DIR`/`--bind DIR`: recursive bind mount only. `--hide-path DIR`
   mounts an empty `size=0,mode=000` tmpfs over each requested directory (for
   example `/proc`, `/sys`, `/dev/shm` when desired). Record each applied
   path; failures/unsupported mounts are appended to `skipped`.
3. If `--deny-gpu` is requested, emit the GPU device policy. When the mount
   namespace is active and `/dev/dri` exists, mount `tmpfs` with
   `size=0,mode=000` over `/dev/dri` so device opens fail in that namespace; if
   `/dev/dri` is absent, record denied reason `absent`; if the mount namespace
   is unavailable or the mount fails, log an honest warning and record
   `denied=false` (the policy flag is still reported in `--check`/supervisor
   capabilities and helper options).
4. If `--root DIR` is requested, validate it is an accessible directory, then
   attempt `chroot(DIR)` + `chdir("/")` (works when the process has
   CAP_SYS_CHROOT/euid 0). If chroot fails and a mount namespace is active, try
   a `pivot_root(".", ".")` fallback (bind-mounting DIR onto itself, detaching
   the old root). `--cwd` is validated to be lexically within `--root`, mapped
   to the path inside the new root, and checked there. If root confinement
   fails, warn and skip unless `--require-isolation`, which fails the worker.
5. If `--unshare-net` is requested, call `unshare(CLONE_NEWNET)` (only loopback
   remains inside the new network namespace); record actual
   `applied_namespaces.net`.
6. Apply `--rlimit-nofile` (RLIMIT_NOFILE), `--rlimit-nproc` (RLIMIT_NPROC)
   and `--max-memory-mb` (RLIMIT_AS = MiB * 1024 * 1024) via `setrlimit`; a
   failure exits `1` (fail closed). Note RLIMIT_NPROC is per real uid on Linux,
   so values below the current process/thread count cause fork failures.
7. Validate `--cwd` is an accessible directory (exit `1` otherwise) and apply
   it as the child's working directory (inside `--root` when confined).
8. If `--require-isolation` is set, fail closed (exit `1`, stderr reason) when
   any requested namespace, bind/hide path, root confinement, `--deny-gpu` or
   seccomp step was skipped.
9. Set `PR_SET_NO_NEW_PRIVS`, install the selected seccomp profile (strict/
   renderer or `--require-isolation` fail closed on install error; default
   profile preserves warn+continue unless `SANDBOX_REQUIRE_SECCOMP=1`), write
   the applied-isolation JSON report to the supervisor's status pipe if
   `SANDBOX_STATUS_FD` is present (closing the fd before exec), remove dangerous
   loader/sandbox environment variables from the child (`LD_PRELOAD`,
   `LD_LIBRARY_PATH`, `LD_AUDIT`, `LD_DEBUG`, `DYLD_INSERT_LIBRARIES`,
   `DYLD_LIBRARY_PATH`, `SANDBOX_TIMEOUT*`, `SANDBOX_REQUIRE_SECCOMP`,
   `SANDBOX_SECCOMP_PROFILE`, `SANDBOX_STATUS_FD`, `SANDBOX_HELPER`), then
   `exec` the command.

If a requested namespace (`user`/`mount`/`net`) or a bind/hide mount is denied
by the kernel/container/PRoot, the helper writes a warning to stderr, records
the operation as skipped in the `appliedIsolation`/`applied_namespaces` status
sent to the supervisor, and continues with the remaining protections unless
`--require-isolation` was requested. Existing `--check`, `--self-test`, `--run`
and `--supervise` behaviour is preserved for default options; the supervisor
itself is not sandboxed, every worker is. Malformed option values
(non-absolute or `..` paths, unknown flags/keys, out-of-range limits,
cwd/ro-rw conflicts, cwd outside `--root`, invalid seccomp profile, wrong JSON
types) exit `2` from the CLI or return `invalid_options` from supervisor
control; attempting to disable `noNewPrivs` returns `denied_option`.

## Seccomp BPF logic

The helper hand-builds `sock_filter` / `sock_fprog` (`#[repr(C)]`) and calls
`prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog)` after setting
`PR_SET_NO_NEW_PRIVS`. No external crates are used. The filter is a small
**deny-list**, not a full allowlist:

1. `BPF_LD | BPF_W | BPF_ABS` offset `4`: load `seccomp_data.arch`.
2. `BPF_JMP | BPF_JEQ | BPF_K` against the native audit arch
   (`AUDIT_ARCH_AARCH64 = 0xC00000B7`, `AUDIT_ARCH_X86_64 = 0xC000003E`).
   A mismatched arch returns `SECCOMP_RET_ERRNO | EPERM` (prevents syscall
   number confusion across ABIs).
3. `BPF_LD | BPF_W | BPF_ABS` offset `0`: load `seccomp_data.nr`.
4. For each denied syscall number: `BPF_JEQ nr, jt=0, jf=1` followed by
   `BPF_RET | BPF_K` returning `SECCOMP_RET_ERRNO | EPERM`. Matching syscalls
   return `EPERM`; non-matching ones skip the return.
5. Default: `SECCOMP_RET_ALLOW`.

Denied syscalls (per-arch numbers, x86_64 and aarch64 tables are hardcoded):
`ptrace`, `mount`, `umount2`, `reboot`, `unshare`, `setns`, `chroot`,
`pivot_root`, `swapon`, `swapoff`, `sethostname`, `setdomainname`,
`init_module`, `finit_module`, `delete_module`, `kexec_load`,
`kexec_file_load`, `bpf`, `perf_event_open`, `userfaultfd`, `keyctl`,
`add_key`, `request_key`, `name_to_handle_at`, `open_by_handle_at`,
`process_vm_readv`, `process_vm_writev`, plus `acct`/`personality` on the
shared tables.

Profiles (`--seccomp-profile` / `--strict-seccomp`):

- `default` — the table above (existing behavior). When `--unshare-mount` or
  `--root` is requested, the new mount API (`open_tree`, `move_mount`,
  `fsopen`, `fsconfig`, `fsmount`, `fspick`, `mount_setattr`) is also denied
  (safe because the filter installs after setup).
- `strict` — adds the mount API syscalls always plus dangerous kernel surfaces:
  `acct`, `settimeofday`, `adjtimex`, `clock_settime`, `clock_adjtime`,
  `personality`, `vhangup`, `syslog`, `fanotify_init`, `fanotify_mark`,
  `quotactl`, `kcmp`, `pidfd_open`, `pidfd_getfd`, `process_madvise`,
  `io_uring_setup`, `io_uring_enter`, `io_uring_register`.
- `renderer` — `strict` plus unconditional network syscall denial.
- Network syscalls denied whenever `--deny-net` or `--unshare-net` is
  requested (and always for `renderer`): `socket`, `socketpair`, `connect`,
  `bind`, `listen`, `accept`, `accept4`, `sendto`, `recvfrom`, `sendmsg`,
  `recvmsg`, `sendmmsg`, `recvmmsg`, `shutdown`, `getsockname`,
  `getpeername`, `setsockopt`, `getsockopt`.

`build_deny_filter` installs the filter after namespace/mount/root setup and
allows everything else, including `read`, `write`, `execve`, `clone`/`fork`,
`mmap`, `openat`, etc., so ordinary engine processes still function. Namespace
isolation, filesystem path restrictions and network brokering remain best-effort
or policy-level where noted; `--require-isolation` converts skipped isolation
steps into a worker failure, and per-worker `applied_namespaces`/
`appliedIsolation` report exactly what was applied.

### `sandbox_renderer` protocol and engine pipeline

`engine/src/bin/sandbox_renderer.rs` is a normal bin target (auto-discovered,
no Cargo.toml entry needed) that depends on the crate library's public
`html`, `js`, `layout` and `scene` modules. It reads one JSON object per line
from stdin (max 1 MiB, same bounded framing as the helper) and writes one
envelope response line per command. Two input shapes are accepted:

- Supervisor/renderer envelopes:
  `{"id":"render-1","type":"request","payload":{"method":"render","url":"https://...","html":"...","width":390,"height":844,"ops":[{"op":"eval","script":"..."}]}}`
- Direct style: `{"id":"1","cmd":"render","url":"...","html":"..."}`.

Commands:

- `hello` -> `{ok:true,renderer:"sandbox_renderer",protocol:1,capabilities:{html,js,layout,scene,ops,resourceBroker,limits},pid}`.
- `ping` -> `{ok:true,pong:true,...}`.
- `render` -> `Document::parse(html)`, run inline `<script>` entries through
  `js::run_scripts_with_content` (subsequent `ops` entries with `op:"eval"` run
  `js::eval_in_realm`; `op:"css"` appends extra CSS), run
  `layout::layout_with_css_sized`, and return
  `{ok:true,method:"render",renderer:"sandbox_renderer",url,width,height,boxCount,scriptCount,scene:{width,height,boxes,...},logs,alerts,errors,renderCount}`.
  Input bounds: `html <= 512 KiB`, `url <= 4096 bytes`, `ops <= 16`, script/css
  <= 64 KiB each; width clamps to `200..4096`, height to `200..8192`; scene
  output > half the 900 KiB output budget returns `scene_too_large`; panics
  are caught and returned as `render_panicked` error envelopes.
- `navigate` acknowledges/records the URL (HTML is supplied with each render);
  `command` supports `ping`/`self-test`/generic acknowledgement; `state`
  returns current URL/render count.
- `resource.fetch` (also `net.fetch`/`fetch`) does not open sockets in the
  renderer: it emits a host-facing `request` envelope `{id:"engine-res-N",
  type:"request", payload:{method:"net.fetch",url,httpMethod,headers,...}}` on
  stdout and waits for the host's correlated `response`/`error`. The helper
  supervisor relays that envelope to `SandboxSiteHost`, which applies
  `IpcBroker` policy/permission checks and replies; the worker then relays the
  result back to the original caller. `resource.request` allows an explicit
  broker method (for example `fs.read`).
- `shutdown` replies `{ok:true,shuttingDown:true}` and exits `0`; stdin EOF
  also exits cleanly. Malformed JSON / non-object / invalid UTF-8 / oversize
  lines produce `error` envelopes (`malformed`, `oversize`) without panicking
  or exiting; stderr carries diagnostics only.

`SandboxEngineRenderer.open(host, url, ...)` resolves the binary
(explicit `rendererPath`, `SANDBOX_RENDERER_BIN`, sibling of
`SANDBOX_HELPER`, or `engine/target/{debug,release}/sandbox_renderer` relative
to cwd/parent), forces `netMode: isolated` and `denyGpu: true` on the effective
`SandboxResourceLimits`, and calls `SandboxSiteHost.openRenderer` with
`command: [rendererBinary]`. The normal `--worker-options` header propagates
ro/rw paths, rlimits, cwd, namespace flags and `denyGpu` to the helper worker.
`renderHtml`/`render` sends a real `render` request and parses the scene JSON;
`fetchResource` exercises the worker->host broker path; `requestHostResource`
routes a resource request directly through the host broker/path checks. If the
renderer binary is missing (or launch fails) and fallback is permitted, `open`
returns an in-process fallback renderer (`fallback=true`, `inProcessFallback=true`,
`enforced=false`, `fallbackReason`), and `renderHtml` returns a failure with
`fallback=true`/`code: in_process_fallback` instead of inventing a scene.
With `allowFallback:false` or `host.allowInProcessFallback:false`, open fails
closed (`renderer_not_found`/`launch_failed`).

## Dart host manager (`app/lib/security/sandbox_host.dart`)

Key types:

- `SandboxHostProbe`: `helperAvailable`, `noNewPrivs`, `seccomp`, `namespaces`,
  `arch`, `kernel`, `rustVersion`, `rawOutput`, `helperPath`, `error`, plus
  hardening fields `namespaceSupport`, `seccompProfiles`, `seccompProfile`,
  `denyNetSupported`, `rootConfinement`, `requireIsolationSupported`,
  `workerOptions`.
- `SandboxCommandPlan`: `command`, `directCommand`, `enforced`,
  `fallbackReason`, `helperPath`, `profile`, `role`, `seccompProfile`,
  `requestedIsolation`.
- `SandboxLaunchResult`: `process`, `pid`, `enforced`, `command`, `plan`,
  `error`, `ok`.
- `SandboxRunResult`: launch result + `exitCode`, `stdout`, `stderr`,
  `timedOut`, `error`, `elapsed`, `ok`.
- `SandboxHostAuditEntry` and bounded `auditLog`; `lastError`; `dispose()`.

### Helper resolution

`SandboxHost.helperPath` resolves in this order:

1. Explicit `helperPath` constructor argument.
2. `SANDBOX_HELPER` environment variable.
3. `engine/target/debug/sandbox_helper` or
   `engine/target/release/sandbox_helper` relative to the current directory
   or its parent (covers running from `app/` or the repository root).

### Probe

`probe({timeout = 5s})` runs `helper --check --json` with a 5-second timeout.
Missing helper, non-zero exit, runner exceptions and invalid JSON are
non-fatal: an unavailable/unparsed probe is returned, `lastError` is set and
the failure is audited. `rawOutput` is preserved.

### Command building and fallback

`buildLaunchCommand(profile, role, executableArgs, {probe, requireEnforcement, ...})`:

- Rejects empty args with `ArgumentError`.
- Validates profile/role/platform with `SandboxProfile.validate()` and
  `SandboxPolicy` (Linux/Android only for this helper).
- Evaluates a `SandboxLaunchRequest` through `SandboxEnforcer.evaluateLaunch`
  (capability requests, broker flags, origin grants), throwing
  `SandboxEscalationException` on denial.
- If the profile requests `seccomp` or `noNewPrivs` (or optional
  [SandboxResourceLimits] resource flags are supplied), a probe is available,
  the helper is available, and the probe reports the required feature(s)
  (including the selected `strict`/`renderer` seccomp profile and, when
  `requireIsolation` is set, the required namespaces/`--require-isolation`/
  root confinement/`--deny-net`), returns `enforced=true` with
  `[helperPath, '--run', ...resources.toHelperArgs(), '--', ...executableArgs]`.
- Otherwise returns the direct command with `enforced=false` and a
  `fallbackReason` (not probed, helper unavailable, seccomp/profile/namespace
  unavailable, no privilege flags requested, ...). With `requireEnforcement:
  true` this throws `SandboxHostException` instead of silently degrading.
  `launch`/`runToCompletion` accept the same optional `resources` parameter.

### Launch, run, audit and disposal

- `launch(...)` builds the plan, starts via `Process.start` (injectable
  `SandboxProcessStarter` for tests), tracks active pids, and returns a
  `SandboxLaunchResult` (with `error` instead of throwing for start failures).
  When a timeout is supplied and the helper is used, it is forwarded as
  `SANDBOX_TIMEOUT_SECS`.
- `runToCompletion(...)` collects stdout/stderr, waits for the exit code,
  kills with `SIGKILL` on timeout, removes the pid from active tracking and
  audits `exit`/`timeout`.
- Audit entries are bounded by `maxAuditEntries` (default 128, oldest dropped).
- `dispose()` marks the host disposed, kills active processes with `SIGKILL`,
  and further probes/builds/launches throw `SandboxHostException`.
- Test injection points: `runner` for probe subprocesses, `starter` for
  process creation, `clock` for deterministic audit timestamps. Unit tests do
  not require real OS enforcement.

### Integration with `sandbox_policy.dart` and `site_isolation.dart`

`SandboxHost` takes a `SandboxPolicy` (defaults to `SandboxPolicy.current()`)
and an optional `SandboxEnforcer` (defaults to an in-memory backend enforcer).
Use the policy's profiles directly:

```dart
final policy = SandboxPolicy.defaults(SandboxPlatform.linux);
final host = SandboxHost(policy: policy);
final probe = await host.probe();
final renderer = policy.profileFor(ProcessRole.renderer);
final result = await host.runToCompletion(
  renderer,
  ProcessRole.renderer,
  ['/path/to/rust_browser_engine', '--type=renderer'],
);
```

`site_isolation.dart`'s `SiteInstanceManager` decides process-per-site
assignment. A future multi-process host can allocate a process id/origin from
the site isolation model, pass `origin` and `requestedCapabilities` (derived
from granted permissions) to `SandboxHost.runToCompletion`/`launch`, and use
the renderer profile for `ProcessRole.renderer`. The helper enforces the
kernel privilege/seccomp layer; policy still governs capability grants and the
broker requirements (`networkViaBroker`, `filesystemWriteViaBroker`), which
remain enforced by the shell/engine broker rather than by seccomp.

Environment variables for `--run` / `--supervise`:

- `SANDBOX_TIMEOUT_SECS` (or `SANDBOX_TIMEOUT`): default timeout in seconds;
  overridden by `--timeout` (and per-worker `timeoutMs` in launch payloads).
- `SANDBOX_REQUIRE_SECCOMP=1`: fail instead of warning when the filter cannot
  be installed.
- `SANDBOX_SECCOMP_PROFILE`: default seccomp profile for `--run`/`--check`/
  `--self-test` (`default`, `strict`, `renderer`).

## Supervisor and JSON-line IPC protocol

The supervisor layer has three parts:

```
Renderer/browser endpoints (Dart)
  IpcBroker                            (app/lib/security/ipc_broker.dart)
        │  allow-list + SandboxPolicy capability checks, timeouts, audit
        ▼
  SandboxSupervisor                    (app/lib/security/sandbox_supervisor.dart)
        │  stdin/stdout JSON lines, protocol framing/validation
        │  helper --supervise --max-procs N --json-lines
        ▼
  sandbox_helper --supervise ...       (Rust, std-only)
        │  per worker: spawn self --worker -- <cmd...>
        │  relay worker lines inside envelopes, validate/kill on violation
        ▼
  sandbox_helper --worker -- <cmd...>
        │  no_new_privs + selected seccomp profile + options, then exec <cmd...>
        ▼
  sandboxed worker process (stdin/stdout pipes to supervisor)
        │  (default with --supervise --renderer, or command from Dart)
        ▼
  sandbox_renderer (engine HTML/js/layout/scene JSON-lines worker)
        │  response {scene:{boxes,height,...},logs,errors}
        ▼
  SandboxEngineRenderer / SandboxSiteHost / IpcBroker (Dart)
```

### Wire format

One compact JSON object per line, UTF-8, **max 1 MiB per line** (excluding the
newline). Every message uses the envelope:

```json
{"id": "req-1", "type": "request", "payload": {"method": "net.fetch"}, "seq": 7, "pid": 1234, "workerId": "worker-1"}
```

- `id`: optional non-empty correlation string (<=256 chars), or `null`.
- `type`: one of `hello`, `request`, `response`, `event`, `error`, `ping`,
  `pong`, `shutdown`, `launch`, `send`, `kill`, `list`.
- `payload`: any JSON value (object for control commands).
- `seq`: non-negative monotonic sender sequence number (supervisor assigns
  its own sequence for emitted envelopes).
- `pid`: sender pid (`null` allowed on host requests; helper control replies
  carry the helper pid; relayed worker lines carry the worker pid).
- `workerId`: optional worker identifier for relayed worker lines/events.

Malformed JSON, non-object lines, invalid/unknown types and oversized lines
are rejected. `SandboxLineFramer` buffers partial chunks and split UTF-8
sequences, discards overlong lines up to the next newline without unbounded
memory growth, and emits structured errors. The Rust helper implements the
same 1 MiB cap with a bounded `read_lines_bounded` reader.

### Helper `--supervise` control protocol

Host -> helper (stdin), helper -> host (stdout):

| Host type | Payload | Helper response / events |
| --- | --- | --- |
| `launch` | `{workerId?, command?: [..], timeoutMs?, options?: {unshareNet?, unshareMount?, unshareUser?, roPaths?, rwPaths?, noNewPrivs?, rlimitNofile?, rlimitNproc?, maxMemoryMb?, cwd?}}` | `response` `{ok, workerId, pid, command, timeoutMs, options}`, `event` `worker-started`; errors `max_procs_exceeded`, `worker_exists`, `missing_command`, `invalid_payload`, `invalid_options`, `denied_option`, `spawn_failed`. Per-launch `options` are validated, merged with supervisor-level default resource flags, and propagated to the worker's `--worker` invocation. A command beginning with `--worker-options <json> --` is also recognized as a helper-internal option header (used by the Dart supervisor to carry per-renderer resource limits). Uses the supervisor `--run -- CMD` default when `command` is omitted. |
| `send` | `{workerId, message: {...}}` (message must be a JSON object and fit 1 MiB) | Writes one JSON line to the worker's stdin; `response` `{ok, workerId, pid, bytes}`; errors `unknown_worker`, `invalid_payload`, `oversize`, `worker_write_failed` (worker is killed). |
| `kill` | `{workerId}` | `response` `{ok, killed, workerId, pid}` then `event` `worker-exited` with reason `killed`. |
| `list` | `{}` | `response` `{ok, workers: [{workerId, pid, command, elapsedMs, startedAtMs, timeoutMs}], count, maxProcs, protocol}`. |
| `ping` / `hello` | `{}` | `pong` / `response` with protocol/supervisor info plus `capabilities` (`namespaces {user,mount,net,pid}`, `rlimits`, `workerOptions`, ...). |
| `shutdown` | `{}` | `response` `{ok, shuttingDown}`, terminates all workers (reason `shutdown`), emits `shutdown` event and exits `0`. |

On startup the helper emits an `event` with payload
`{"event":"ready","supervisor":true,"protocol":1,"maxProcs":N,"pid":..,"maxMessageBytes":1048576,"capabilities":{...}}`.
Worker stdout lines are validated (JSON object, known type, valid id) and
relayed inside envelopes with `pid = worker pid`, `workerId`, and a fresh
supervisor `seq`. Oversized/malformed worker output or unknown worker types
emit `event worker-violation` and kill the worker (reason `violation`).
Worker lifetime expiry emits `event worker-timeout` then `worker-exited`
(reason `timeout`). Child exits are detected by polling `try_wait()` plus a
per-worker stdout reader thread; stdin EOF, `shutdown`, SIGINT/SIGTERM and
channel disconnects clean up all children. The supervisor process itself is
not sandboxed; every worker is.

### Renderer + site host layer (`sandbox_renderer.dart`, `sandbox_site_host.dart`, `sandbox_resources.dart`)

These Dart modules connect the supervisor/broker layer to per-site renderer
traffic:

- **`sandbox_resources.dart`** — `SandboxResourceLimits` models
  `maxMemoryMb`, `maxOpenFiles`, `maxProcesses`, `roPaths`, `rwPaths`,
  `hidePaths`, `netMode` (`isolated`/`host`), `unshareMount`, `unshareUser`,
  `noNewPrivs`, `denyGpu` (default `true`, emits `--deny-gpu` and has
  `denyGpu` in the helper JSON options), `denyNet` (default `true`, emits
  `--deny-net`), `seccompProfile` (`defaultProfile`/`strict`/`renderer`,
  default `strict`, emits `--seccomp-profile <wire>` and `seccompProfile` in
  helper JSON), `requireIsolation` (default `false`, emits
  `--require-isolation`), `root` (emits `--root`) and `cwd`. `validate()`
  rejects relative/`..`/NUL paths, overlapping ro/rw paths, cwd outside
  `root`, out-of-range limits and disabling `noNewPrivs`.
  `toHelperArgs()` / `buildWorkerArgs()` build direct `--worker` flags;
  `buildSupervisedCommand()` builds the `--worker-options <json> --` header
  consumed by the helper supervisor; `canonicalizeResourcePath` /
  `isPathWithinRoots` provide lexical root containment checks.
- **`sandbox_renderer.dart`** — `SandboxRenderer` represents one isolated
  renderer for a URL/SiteKey. `start()` calls `SandboxSupervisor.start()`
  (idempotent) and `launchWorker(role: ProcessRole.renderer, ...)` with the
  resource options (wrapped in the helper option header when enforced), then
  sends a `hello` envelope and waits for a matching `response`/`error` (or an
  echoed `hello`/`request` from an echo-style mock worker). It exposes
  `state`, `workerId`, `pid`, `siteProcessId`, `enforced`, `fallbackReason`,
  `helloPayload`, `appliedNamespaces`/`appliedIsolation` (parsed from the
  helper `worker-started` event's status report), callbacks (`onReady`,
  `onMessage`, `onEvent`, `onCrash`, `onRestart`) and broadcast streams
  (`messages`, `events`). When `resources.requireIsolation` is true and the
  reported `applied_namespaces`/`skipped` show a requested isolation step was
  not applied, the renderer flips `enforced=false` and sets `fallbackReason`
  instead of claiming full isolation. `hello` includes the selected
  `seccompProfile`/`denyNet`/`requireIsolation`/`appliedNamespaces`. Outgoing
  operations: `dispatchCommand`, `navigate`, `render`, `fetchResource`,
  `sendEvent`. Incoming worker `request` envelopes invoke `resourceHandler`
  and send a correlated `response` or `error` back. `shutdown()` sends a
  `shutdown` envelope, waits briefly, then kills via the supervisor; crash
  events fail pending requests and recover either by listening for
  supervisor `worker-restarted` events (re-handshake) or relaunching with
  bounded `maxRecoveryAttempts` backoff. `SandboxRenderer.inProcess(...)`
  provides honest `enforced=false` fallback without spawning a worker.
- **`sandbox_site_host.dart`** — `SandboxSiteHost` owns a `SandboxPolicy`,
  `SandboxSupervisor`, `IpcBroker` and `SiteInstanceManager`. `openRenderer`
  validates resources, enforces `maxRenderers` and optional
  `maxTotalMemoryMb`, computes COOP/COEP isolation with
  `CrossOriginIsolationContext.fromHeaders`, assigns a site/process (through
  the supervisor or directly via `SiteInstanceManager` in fallback), starts
  the renderer, and registers a renderer endpoint with the broker. When the
  helper is unavailable and `allowInProcessFallback` is true, it creates an
  in-process renderer with `enforced=false`, `inProcessFallback=true` and a
  `fallbackReason` instead of claiming enforcement. Renderer resource
  requests (`net.fetch`, `fs.read`/`fs.write`, clipboard, media, camera,
  microphone, geolocation, notifications, sharedMemory) are mapped onto the
  broker method allow-list, prechecked for read/write roots
  (`roPaths` + renderer profile read paths; `rwPaths` for writes) and
  cross-origin isolation for `sharedMemory.create`, then routed through
  `IpcBroker.request` (capability/permission checks, timeouts, audit).
  `grantPermission(origin, token)` updates origin grants and re-registers
  active endpoints so broker capability gates see them. `openRenderer`
  supports optional same-site reuse (`reuseExisting: true`) only when the
  isolation state matches; otherwise separate workers launch. `runSelfTest()`
  spawns a mock echo worker (`/bin/cat`) through the real helper, performs
  the handshake, and exercises command/navigate/render/fetch envelopes,
  returning `skipped: true` honestly when the helper is unavailable or not
  enforced. Audit entries are bounded by `maxAuditEntries`.

### `app/lib/security/sandbox_protocol.dart`

- `SandboxEnvelope` / `SandboxEnvelope.fromJson` / `fromLine` / `toLine`:
  envelope validation (types, id/seq/pid/workerId, JSON-encodable payload).
- `SandboxProtocolException` + `SandboxProtocolErrorKind`: structured errors
  (`invalidJson`, `notObject`, `missingType`, `unknownType`, `invalidId`,
  `invalidSeq`, `invalidPid`, `invalidWorkerId`, `invalidPayload`, `oversize`,
  `invalidUtf8`, ...).
- `SandboxLineFramer`: incremental byte framing with CRLF tolerance, partial
  chunk/UTF-8 support, 1 MiB cap, `decodeStream`.
- `SandboxRequestCorrelator`: maps request ids to futures with per-request
  timeouts, duplicate detection, `complete`, `completeError`, `failAll`,
  `dispose`.

### `app/lib/security/ipc_broker.dart`

Pure-Dart in-process router for renderer↔browser IPC:

- `IpcEndpoint` registers `{id, processId, role, origin, grantedPermissions}`.
- `IpcBroker.request(from, to, method, payload, timeout)` validates the sender
  and recipient endpoints, looks up `method` in a default least-privilege
  allow-list (`IpcMethodRule`, overridable via `rules:`), checks:
  - sender/recipient roles (e.g. renderer -> browser for `net.fetch`,
    `storage.write`, `clipboard.read`, `camera.start`, `postMessage`, ...;
    browser -> renderer for `page.command`);
  - `SandboxPolicy` broker flags (`networkViaBroker`,
    `filesystemWriteViaBroker`);
  - capability grants via `SandboxPolicy.allows(role, capability,
    grantedPermissions: ...)` (permission-gated capabilities such as
    `clipboardRead`, `camera`, `microphone`, `geolocation`, `notifications`,
    `media`, `sharedMemory` require an unexpired grant in the endpoint's
    `grantedPermissions`; renderer `gpu` direct access is rejected);
  - envelope size and pending/endpoint limits.
  Unknown methods are denied. Requests invoke the recipient's handler with the
  request envelope, correlate the response id, enforce a timeout (default
  10s), and audit request/response/timeout/denial entries in a bounded log.
  `submitResponse` allows external correlation by response id.
- `broadcastEvent(from, event, data, recipients)` delivers event envelopes to
  endpoint listeners (all other endpoints by default) and returns delivered
  listener count.
- `registerEndpoint`/`unregisterEndpoint` enforce id/process checks and
  endpoint limits; unregistering fails pending requests. `dispose()` fails
  all in-flight requests, clears handlers/listeners and rejects further calls.

### `app/lib/security/sandbox_supervisor.dart`

- `probe()` runs `sandbox_helper --check --json` (injectable `runner`) and
  parses `SandboxSupervisorProbe` (`helperAvailable`, `supervisorSupported`,
  `protocolVersion`, `seccomp`, `noNewPrivs`, `arch`).
- `start()` launches `helper --supervise --max-procs N --json-lines` through
  an injectable process starter and waits for the `ready` event. Missing
  helper, missing supervisor support, old protocol or failed start degrades to
  `directFallback` with `enforced=false`.
- `launchWorker({siteKey, role, command, timeout, requestedCapabilities,
  grantedPermissions})` validates the role profile through `SandboxPolicy`
  (`profile.validate()`, effective capabilities), assigns a site document /
  process id through `SiteInstanceManager`, enforces `maxProcs`, then either
  sends helper `launch` or spawns the command directly in fallback mode.
  Returns `SandboxWorkerLaunchResult` with the tracked `SandboxWorker`.
- `send(id, message)` validates/normalizes the outgoing message envelope
  (known type, id, size) and writes it to the worker via helper `send` or the
  direct stdin pipe. `onMessage(listener)` / `messages` stream deliver relayed
  worker envelopes and supervisor/worker lifecycle events.
- `killWorker(id)` kills via helper `kill` or direct `SIGKILL`, prevents
  auto-restart and finalizes the worker/site document.
- Crash detection: helper `worker-exited` events (and direct process exit)
  classify clean exit vs crash/timeout/violation; crashes schedule bounded
  exponential-backoff restarts (`maxRestarts`, `restartBackoff`,
  `maxRestartBackoff`) up to the limit, otherwise mark `failed` and audit
  `restartExhausted`. Helper process exit is detected and fails active workers
  and pending control requests.
- `shutdown()`/`dispose()` send helper `shutdown`, wait/kill the helper and
  direct workers, fail pending requests, close the message stream and reject
  further use. Audit entries are bounded by `maxAuditEntries`.

## Threat model and limitations

What this layer **does** enforce:

- Sandboxed workers (helper mode) run with `PR_SET_NO_NEW_PRIVS` and the
  seccomp deny-list; worker mode `exec`s the target so the filter applies to
  the command and descendants.
- The helper validates host/worker JSON lines (object, known types, 1 MiB cap,
  id/seq/pid bounds), enforces `max-procs`, worker timeouts and kills workers
  on protocol violations. Host control requests are correlated by id.
- The Dart broker denies unknown methods, wrong-role traffic and capability
  requests not permitted by `SandboxPolicy`/granted permissions before
  forwarding; all denials/timeouts are audited.
- The supervisor bounds worker count/restarts, validates worker commands and
  profiles, and degrades transparently to `enforced=false` when the helper is
  unavailable instead of claiming enforcement.

What it **does not** enforce / current limitations:

- **Real engine renderer worker is wired at the security layer.**
  `SandboxEngineRenderer` launches `sandbox_renderer` through the real
  helper/supervisor/broker and runs the engine HTML/JS/layout pipeline,
  returning scene JSON; network/resource fetches go through broker policy and
  worker resource options are propagated. `sandbox_renderer` itself is a
  bounded document renderer worker (no direct socket/GPU/media pipeline); the
  Flutter UI/painter still needs to consume this path to replace the embedded
  FFI renderer end-to-end.
- The broker is in-process Dart routing with policy checks; it is not a kernel
  boundary. A compromised process still needs OS sandboxing (helper/seccomp +
  namespaces) for isolation.
- Namespace/mount/rlimit/additional-isolation options are applied best-effort
  by the helper unless `--require-isolation`: `unshare(CLONE_NEWNS/NEWNET/NEWUSER)`,
  bind mounts and tmpfs hides may be denied by PRoot/containers and are then
  skipped with a stderr warning and recorded in `applied_namespaces`/
  `appliedIsolation` (`skipped`). `--root DIR` uses chroot when permitted and
  falls back to `pivot_root` inside a mount namespace, but on an unprivileged
  host/container both may fail (warn+skip unless `--require-isolation`). Under
  PRoot, some mount/remount syscalls may return success without real kernel
  enforcement, so in that environment even reported applied mounts cannot be
  trusted as a strong boundary; verify with the demo/self-test on the target
  host. PID/IPC/UTS/cgroup namespace setup, capability dropping and cgroup
  limits are not implemented for workers. Network isolation is only as strong
  as `CLONE_NEWNET` plus `--deny-net`/renderer seccomp network syscall denial.
  RLIMIT_NPROC/NOFILE/AS are enforced when setrlimit succeeds; otherwise the
  worker fails closed.
- Requested `--ro-path`/`--rw-path`/`--hide-path` mounts only constrain those
  path trees and require a mount namespace; capabilities are not dropped and
  filesystem path restrictions are not a complete chroot unless `--root` works.
  The Dart host performs lexical path checks for `fs.read`/`fs.write` broker
  requests, which is policy routing, not OS-level file confinement.
- The helper supervisor does not auto-restart workers itself; restart policy
  and backoff live in `SandboxSupervisor`. Helper process crash is detected
  and fails active workers, but the helper is not automatically respawned.
  Workers set `PR_SET_PDEATHSIG(SIGKILL)` before applying seccomp so they die
  if the supervisor process disappears; normal shutdown/SIGINT/SIGTERM also
  explicitly kills and waits for all workers.
- RLIMIT_NPROC/NOFILE/AS are applied via `setrlimit` without privilege and
  fail closed if rejected. Because NPROC counts per uid, a low value below the
  current user's existing process/thread count causes fork failures (the demo
  uses 1024; adapt to your environment).
- Direct fallback mode (`enforced=false`) still speaks JSON lines but applies
  no kernel sandboxing; `SandboxSiteHost` defaults to an honest in-process
  fallback (`inProcessFallback=true`, `enforced=false`) when helper is absent,
  or spawns unenforced direct processes when `allowInProcessFallback: false`.
  Broker policy checks for resource routing still run in fallback, but OS
  isolation does not exist.
- Seccomp profiles are denylists, not full allowlists: `default` is the small
  legacy deny-list; `strict` adds dangerous kernel surfaces and can be paired
  with `--deny-net`; `renderer` adds unconditional network syscall denial.
  They do not path-filter file opens or GPU device opens; `--deny-gpu` still
  relies on a mount namespace + tmpfs over `/dev/dri` and is reported honestly
  as skipped/denied=false when unavailable. `--require-isolation` turns skipped
  isolation steps into a worker failure, but cannot make PRoot/container
  emulation enforce operations the host does not actually enforce.
- `--supervise` trusts its own stdin host process (the browser shell) to
  authenticate/stop it; there is no per-message authentication because the
  channel is a private parent/child pipe.


## Enforcement matrix (real renderer path)

| Control | Where implemented | Strength | Notes |
| --- | --- | --- | --- |
| `PR_SET_NO_NEW_PRIVS` | `sandbox_helper --worker` before exec | **Kernel-enforced** (fails closed if prctl fails) | Inherited by `sandbox_renderer` and descendants. |
| Seccomp default deny-list (ptrace, mount, unshare, bpf, modules, keyctl, ...) | `sandbox_helper` BPF filter before exec | **Kernel-enforced** when filter installs; warned/skipped if kernel/container refuses unless `SANDBOX_REQUIRE_SECCOMP=1` | Deny-list, not allow-list. Cannot filter path arguments (GPU device opens). |
| Strict/renderer seccomp profiles + `--deny-net` network syscall denial | `sandbox_helper` BPF filter selection (`--seccomp-profile`) | **Kernel-enforced** when filter installs; strict/renderer fail closed on install error | Adds io_uring, mount API, pidfd, clock/time/personality, fanotify, quotactl; network syscalls (socket/connect/send/...) with `--deny-net`/`--unshare-net`/renderer. |
| RLIMIT_NOFILE / NPROC / AS | `sandbox_helper` `setrlimit` in worker | **Kernel-enforced** when set; fails closed on error | NPROC is per-uid; choose values above current thread/process count. |
| `--cwd` + env sanitization | `sandbox_helper --run/--worker` | **Enforced by helper** (cwd/root-membership failure fails closed; loader/sandbox/status env vars removed) | Applies before exec of `sandbox_renderer`. |
| Mount namespace + `--ro-path`/`--rw-path` binds + `--hide-path` | `sandbox_helper` best-effort `unshare(CLONE_NEWNS)` + bind/ro remount/tmpfs | **Kernel-enforced only when unshare/mount succeeds**; warn+skip (or fail closed with `--require-isolation`) | PRoot may stub mount syscalls; verify on target host. Paths outside binds remain visible unless `--root`. |
| `--root DIR` chroot/pivot_root confinement | `sandbox_helper` chroot when permitted, pivot_root fallback under mount ns; cwd validated inside root | **Kernel-enforced when chroot/pivot_root succeeds**; warn+skip unless `--require-isolation` (fail closed) | Requires privilege for chroot or working mount ns; reports `root.applied`/method in worker status. |
| `--deny-gpu` (/dev/dri hidden) | `sandbox_helper` tmpfs over `/dev/dri` inside mount ns; policy flag/capability report always | **Kernel-enforced only when mount namespace + tmpfs mount succeed**; otherwise **best-effort policy + warning** (`mount_hide=false` in probe; `gpu.denied=false` in worker status) | Seccomp cannot path-filter opens; no GPU ioctl-specific deny. |
| Network namespace (`--unshare-net`, `netMode: isolated`) + `--deny-net` seccomp | `sandbox_helper` best-effort `unshare(CLONE_NEWNET)` plus seccomp denial of socket/connect/bind/send/recv/... | **Seccomp network denial kernel-enforced when installed**; namespace **kernel-enforced only when unshare succeeds**; warn+skip namespace otherwise | Renderer itself performs no sockets; fetches go through host broker. |
| User namespace (`--unshare-user`) | `sandbox_helper` best-effort `unshare(CLONE_NEWUSER)` + uid/gid maps | **Kernel-enforced only when unshare succeeds**; warn+skip unless `--require-isolation` | Often blocked by containers/PRoot. |
| Applied isolation reporting / require-isolation | `sandbox_helper` worker status pipe → supervisor launch response/`worker-started` → `SandboxRenderer.appliedNamespaces`; `SandboxHost` probe-gated fallback | **Honest reporting**; `--require-isolation` fails closed on skipped requested steps; Dart flips `enforced=false` if reported isolation contradicts `requireIsolation` | Distinct from capability probe (`--check`) which describes what the kernel permits. |
| Renderer input/output bounds, malformed safety, timeouts, max-procs | `sandbox_renderer`, `sandbox_helper --supervise`, Dart supervisor | **Helper/process-enforced** | 1 MiB line cap, 512 KiB HTML cap, scene output cap, supervisor worker timeout/kill. |
| Broker resource/capability policy (fs.read/write roots, clipboard/media/camera grants, COI for sharedMemory) | `SandboxSiteHost` + `IpcBroker` (Dart, in-process) | **Policy-enforced in host** (not a kernel boundary) | Worker-initiated `resource.fetch` is relayed to host broker; a compromised worker still relies on OS controls above. |
| Helper/renderer missing fallback | `SandboxEngineRenderer.open` / `SandboxSiteHost` | **Honest degradation** (`fallback=true`, `enforced=false`, no fabricated scene) | Fail closed when fallback disabled. |

## Limitations in PRoot / containers

- `unshare` (user/mount/pid/net/ipc/uts/cgroup namespaces) is frequently
  blocked by seccomp policies in containers, PRoot, or unprivileged sandboxes.
  The helper probes `CLONE_NEWUSER/NEWNS/NEWNET/NEWPID` in children and
  reports honest booleans in `--check --json`; `--worker` attempts requested
  namespace/mount operations and skips unsupported ones with a stderr warning
  rather than failing the worker. In this environment the probe may report
  `true` even when deeper bind/remount operations or PID namespace child
  semantics are limited, so always consult runtime warnings and verify with
  the demo/tests.
- `PR_SET_SECCOMP` may be blocked (EPERM/EINVAL) by the outer container or
  PRoot. In that case `--check` reports `seccomp_filter_installable: false`,
  `seccomp: false` and false entries in `seccomp_profiles`, `--self-test`
  reports `seccomp_installed: false` and still exits `0`, and `--run` with the
  default profile warns and continues with `no_new_privs` only unless
  `SANDBOX_REQUIRE_SECCOMP=1`; explicit `strict`/`renderer` profiles and
  `--require-isolation` fail closed instead.
- `PR_SET_NO_NEW_PRIVS` can also be denied in unusual environments; the
  helper reports `no_new_privs: false` and `--run` fails closed.
- `/proc/sys/kernel/osrelease` may be unreadable under PRoot; the helper falls
  back to `/proc/version`, and `rustc` may be absent from the helper's `PATH`
  (in which case `rust_version` is `"unknown"`).
- Seccomp cannot be uninstalled or relaxed after installation; the helper
  installs the selected deny-list profile, and the filter applies to
  descendants across exec. It does not restrict filesystem paths or GPU device
  paths: seccomp BPF cannot inspect string arguments, so `--deny-gpu` cannot be
  a seccomp path filter. GPU hiding relies on a mount namespace + tmpfs over
  `/dev/dri` and is reported honestly as skipped (`gpu.denied=false`) when that
  is unavailable. `--ro-path`/`--rw-path`/`--hide-path` bind/tmpfs mounts
  likewise require a mount namespace; `--root` requires chroot privilege or a
  working mount namespace/pivot_root. Some PRoot versions emulate newer
  syscalls (for example `io_uring_setup`) to ENOSYS before seccomp sees them,
  which is why the strict self-test probe uses `pidfd_open`.
- `SandboxHost` currently targets Linux (and Android policy profiles share
  Linux-family flags) and falls back to direct execution on other platforms;
  Windows Job Objects, macOS Seatbelt and Android `isolatedProcess` are not
  implemented by this helper.
- `SandboxEnforcer`'s backend in the default `SandboxHost` is the in-memory
  backend: it validates requests and supports grants/revocations in policy,
  but actual OS enforcement is done by the helper wrapper, not by the backend.

## Opt-in Secure Mode UI (Flutter shell)

Secure Mode is **off by default** and never probes or spawns anything at startup.
`SandboxUiController` (`app/lib/security/sandbox_ui_controller.dart`) wraps the
existing `SandboxEngineRenderer`/`SandboxSiteHost` APIs:

- **Lazy probe**: `probe()` runs `sandbox_helper --check --json` and resolves
  the renderer binary without throwing, producing `SandboxUiStatus`
  (`available`, `enforced`, `fallback`, `reason`, `helperPath`,
  `rendererPath`, `appliedIsolation`, `capabilities`). Missing helper/renderer,
  unsupported supervisor protocol, unavailable `no_new_privs`/seccomp, or a
  helper lacking `--require-isolation` (when required) all report honest
  fallback status.
- **Render**: `renderHtml(...)` / `renderToScene(...)` opens a fresh renderer
  per call with strict defaults (seccomp `strict`, `denyNet`, isolated net,
  `unshareMount`/`unshareUser`, `denyGpu`, optional `requireIsolation`) and no
  silent in-process fallback, sends the page HTML/URL/width/height (and
  PageLoader CSS as a `css` op), parses the returned scene JSON into
  `EngineScene` via `EngineScene.fromJsonString`, and returns
  `SandboxUiRenderResult(scene, fallback, error, code, enforced,
  appliedIsolation)`. Successful scenes are cached in a bounded last-N map
  (default 4, keyed by URL, viewport size and HTML/CSS hash).
- **Cancel/dispose**: `cancel()` invalidates in-flight renders (new
  navigation/tab switch) and closes the active worker; `dispose()` releases the
  worker, host/supervisor, and cache. Late results return
  fallback/cancelled/disposed results instead of touching disposed state.
- **Host-bridge guard**: `htmlRequiresHostBridge(html)` detects `fetch(`,
  `XMLHttpRequest`, `WebSocket`, `EventSource`, `setTimeout`/`setInterval`,
  `localStorage`/`sessionStorage`, `document.cookie`, and external
  `<script src=...>`. Those pages are not sent to the sandbox worker; the UI
  falls back safely to the normal in-process engine.

`BrowserHome` (`app/lib/ui/home_page.dart`) adds "Secure renderer sandbox" to
the side menu and Settings. The sheet shows status, helper/renderer paths,
capabilities and applied isolation, with toggles for enabling Secure Mode and
requiring full isolation; both persist in `browser_data.json`
(`secureRendererEnabled`, `secureRendererRequireIsolation`, off by default).
When enabled, navigation still fetches via `PageLoader`, tries the sandbox
scene first, and on success paints the returned scene read-only while clearing
the in-process JS realm and pausing dynamic assets/event-loop timers for that
tab. On unavailable/fallback/error (or host-bridge pages) it shows
`Sandbox unavailable — using in-process renderer` and continues the unchanged
in-process `engine.loadHtml` path. When Secure Mode is off, the navigation and
paint path is identical to before.

Stopping points / honest limitations:

- **Read-only sandbox scene, no JS host bridge yet**: the sandbox worker runs
  the initial HTML/inline-script layout and returns a static scene; it does
  not connect page `fetch`/XHR/timers/storage/cookies/navigation/forms/media
  callbacks back to the Flutter host. Interactive pages use the in-process
  fallback. Sandbox scenes do not load remote scene background/canvas assets
  or web fonts through the host.
- **Heuristic fallback**: host-bridge detection is a conservative HTML pattern
  check; pages without those patterns get the read-only scene, and any
  page that later needs a bridge must be reloaded in-process. This is
  deliberate until a real sandbox renderer host bridge exists.
- **Per-render worker**: each sandbox render opens and closes one worker
  session (no persistent per-site reuse/caching of processes yet); helper
  `appliedIsolation`/`applied_namespaces` from the live worker is surfaced in
  the status sheet when reported.
- **Renderer CSS/output limits**: PageLoader CSS is sent as a single `css` op
  and is subject to the worker's limits; oversized pages/CSS return a render
  error and fall back in-process.
- **Iframes/frames/media/DRM** remain on the in-process path; the UI
  integration does not claim full site compatibility in sandbox mode.
- **Tests**: `test/sandbox_ui_test.dart` covers probe/status fallback,
  strict render defaults + scene conversion, opener/render/invalid-scene
  errors, bounded cache, cancel/dispose, host-bridge detection and the
  settings sheet with injected controller/opener fakes; the live helper
  renderer behavior remains covered by `sandbox_engine_renderer_test.dart`.

## Demo / verification

```bash
export PATH="$HOME/.cargo/bin:$PATH"
(cd engine && cargo build --bin sandbox_helper --bin sandbox_renderer)
./engine/target/debug/sandbox_helper --check --json
./engine/target/debug/sandbox_helper --self-test --json
./scripts/linux_sandbox_demo.sh
cd app && /tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart analyze \
  lib/security/sandbox_host.dart lib/security/sandbox_resources.dart \
  lib/security/sandbox_renderer.dart lib/security/sandbox_site_host.dart \
  lib/security/sandbox_engine_renderer.dart \
  test/sandbox_hardening_test.dart test/sandbox_engine_renderer_test.dart
cd app && ../scripts/fl.sh test test/sandbox_hardening_test.dart \
  test/sandbox_site_host_test.dart test/sandbox_supervisor_test.dart --no-pub
```

The live helper tests in `test/sandbox_hardening_test.dart`,
`test/sandbox_site_host_test.dart`, `test/sandbox_supervisor_test.dart` and
`test/sandbox_engine_renderer_test.dart`
use the real `sandbox_helper`/`sandbox_renderer` binaries when present and
skip/degrade gracefully when they are absent or cannot run.
`SandboxSiteHost.runSelfTest()` spawns `/bin/cat` as a mock echo renderer
through the helper, verifies the hello handshake,
command/navigate/render/resource-fetch envelopes, and reports `skipped` when
the helper is unavailable.

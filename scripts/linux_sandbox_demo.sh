#!/usr/bin/env bash
# Build and exercise the Linux OS sandbox helper.
#
# Usage: scripts/linux_sandbox_demo.sh
#
# Builds engine/target/debug/sandbox_helper and sandbox_renderer (no release
# builds), prints the JSON capability probe (including --deny-gpu policy),
# the self-test (no_new_privs + seccomp filter + fork checks), a short
# sandboxed command smoke test, a JSON-lines supervisor round-trip with a safe
# echo worker, and a real sandboxed engine render through the supervisor's
# --renderer default command.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="${HOME}/.cargo/bin:${PATH}"
export CARGO_HOME="${CARGO_HOME:-${HOME}/.cargo}"
export RUSTUP_HOME="${RUSTUP_HOME:-${HOME}/.rustup}"

HELPER="${ROOT}/engine/target/debug/sandbox_helper"
RENDERER="${ROOT}/engine/target/debug/sandbox_renderer"

echo "== building sandbox_helper + sandbox_renderer (debug) =="
(
  cd "${ROOT}/engine"
  timeout -s KILL 300 cargo build --bin sandbox_helper --bin sandbox_renderer
)
if [ ! -x "${HELPER}" ]; then
  echo "error: helper binary not found at ${HELPER}" >&2
  exit 1
fi
if [ ! -x "${RENDERER}" ]; then
  echo "error: renderer binary not found at ${RENDERER}" >&2
  exit 1
fi

echo
echo "== sandbox_helper --check --json =="
timeout -s KILL 10 "${HELPER}" --check --json

echo
echo "== sandbox_helper capability assertions (deny-gpu + seccomp profiles) =="
python3 - "${HELPER}" <<'PY'
import json
import subprocess
import sys

helper = sys.argv[1]
data = json.loads(subprocess.check_output([helper, "--check", "--json"], text=True))
assert data.get("deny_gpu") is True, data
gpu = data.get("gpu_isolation")
assert isinstance(gpu, dict) and gpu.get("policy") is True, gpu
assert gpu.get("seccomp_path_filter") is False, gpu
caps = data.get("helper_capabilities")
assert isinstance(caps, dict) and caps.get("denyGpu") is True, caps
assert "--deny-gpu" in caps.get("workerOptions", []), caps
assert data.get("supervisor") is True, data

profiles = data.get("seccomp_profiles")
assert isinstance(profiles, dict), profiles
for profile in ("default", "strict", "renderer"):
    assert isinstance(profiles.get(profile), bool), profiles
assert data.get("seccomp_profile") == "default", data.get("seccomp_profile")
assert data.get("seccomp_profile_supported") == profiles.get("default"), data
assert data.get("deny_net") is True, data
assert isinstance(data.get("root_confinement"), bool), data
assert data.get("require_isolation") is True, data
assert caps.get("seccompProfile") == "default", caps
assert caps.get("seccompProfiles") == profiles, caps
assert caps.get("denyNet") is True, caps
assert caps.get("requireIsolation") is True, caps
assert caps.get("appliedNamespacesReporting") is True, caps
for opt in (
    "--seccomp-profile",
    "--strict-seccomp",
    "--deny-net",
    "--root",
    "--require-isolation",
    "--hide-path",
    "--ro-bind",
    "--bind",
):
    assert opt in caps.get("workerOptions", []), (opt, caps.get("workerOptions"))

strict = json.loads(
    subprocess.check_output(
        [helper, "--check", "--json", "--seccomp-profile", "strict"], text=True
    )
)
assert strict.get("seccomp_profile") == "strict", strict
assert strict.get("seccomp_profile_supported") == profiles.get("strict"), strict
print(
    "check-capabilities=ok deny_gpu=True worker_option=--deny-gpu "
    "seccomp_profiles=%s strict_supported=%s root_confinement=%s "
    "gpu_mount_hide=%s"
    % (
        profiles,
        profiles.get("strict"),
        data.get("root_confinement"),
        gpu.get("mount_hide"),
    )
)
PY

echo
echo "== sandbox_helper --self-test --json =="
timeout -s KILL 10 "${HELPER}" --self-test --json

echo
echo "== sandbox_helper --self-test --strict --json =="
timeout -s KILL 10 "${HELPER}" --self-test --strict --json
python3 - "${HELPER}" <<'PY'
import json
import subprocess
import sys

helper = sys.argv[1]
report = json.loads(
    subprocess.check_output([helper, "--self-test", "--strict", "--json"], text=True)
)
assert report.get("seccomp_profile") == "strict", report
if report.get("seccomp_installed"):
    assert report.get("denied_strict_eperm") is True, report
    assert report.get("denied_strict_errno") == 1, report
    assert report.get("ok") is True, report
print(
    "self-test-strict=ok seccomp_installed=%s denied_strict_eperm=%s"
    % (report.get("seccomp_installed"), report.get("denied_strict_eperm"))
)
PY

echo
echo "== sandbox_helper strict seccomp worker denial =="
if command -v python3 >/dev/null 2>&1; then
  python3 - "${HELPER}" <<'PY'
import json
import subprocess
import sys

helper = sys.argv[1]
probe = json.loads(subprocess.check_output([helper, "--check", "--json"], text=True))
if not probe.get("seccomp_profiles", {}).get("strict"):
    print("strict-seccomp-worker=skipped (helper reports strict profile unavailable)")
    sys.exit(0)
script = r'''
import ctypes, errno, sys
libc = ctypes.CDLL(None, use_errno=True)
def expect_eperm(name, fn):
    ctypes.set_errno(0)
    rc = fn()
    err = ctypes.get_errno()
    if rc != -1 or err != errno.EPERM:
        sys.stderr.write("%s: rc=%s errno=%s\n" % (name, rc, err))
        sys.exit(3)
# 434 == pidfd_open on both x86_64 and aarch64 (strict profile).
expect_eperm("pidfd_open", lambda: libc.syscall(434, 0, 0))
# socket(2, SOCK_STREAM, 0) must be denied by --deny-net.
expect_eperm("socket", lambda: libc.socket(2, 1, 0))
print("strict-seccomp-denied=ok")
'''
res = subprocess.run(
    [
        helper,
        "--worker",
        "--no-new-privs",
        "--seccomp-profile",
        "strict",
        "--deny-net",
        "--",
        sys.executable,
        "-c",
        script,
    ],
    capture_output=True,
    text=True,
    timeout=15,
)
if res.returncode != 0:
    sys.stderr.write(res.stdout + res.stderr)
    raise SystemExit("strict worker failed rc=%s" % res.returncode)
assert "strict-seccomp-denied=ok" in res.stdout, res.stdout
print("strict-seccomp-worker=ok pidfd_open=EPERM socket=EPERM")
PY
else
  echo "python3 unavailable; strict seccomp denial covered by --self-test --strict"
fi

echo
echo "== sandbox_helper option validation and require-isolation fail-closed =="
python3 - "${HELPER}" <<'PY'
import subprocess
import sys

helper = sys.argv[1]
invalid_cases = [
    ["--worker", "--seccomp-profile", "bogus", "--", "/bin/true"],
    ["--worker", "--root", "relative", "--", "/bin/true"],
    ["--worker", "--root", "/tmp", "--cwd", "/etc", "--", "/bin/true"],
    ["--worker", "--hide-path", "relative", "--", "/bin/true"],
    ["--supervise", "--max-procs", "1", "--deny-net=true"],
]
for args in invalid_cases:
    res = subprocess.run([helper] + args, capture_output=True, text=True, timeout=10)
    assert res.returncode == 2, (args, res.returncode, res.stderr)
missing_root = "/tmp/sandbox-helper-missing-root-does-not-exist"
warn = subprocess.run(
    [helper, "--worker", "--root", missing_root, "--", "/bin/true"],
    capture_output=True,
    text=True,
    timeout=10,
)
assert warn.returncode == 0, (warn.returncode, warn.stderr)
assert "--root" in warn.stderr and "skipped" in warn.stderr, warn.stderr
required = subprocess.run(
    [
        helper,
        "--worker",
        "--require-isolation",
        "--root",
        missing_root,
        "--",
        "/bin/true",
    ],
    capture_output=True,
    text=True,
    timeout=10,
)
assert required.returncode == 1, (required.returncode, required.stderr)
assert "require-isolation" in required.stderr or "--root" in required.stderr, required.stderr
print(
    "option-validation=ok invalid_cases=%d root_warn_skip=ok "
    "require_isolation_fail_closed=ok" % len(invalid_cases)
)
PY

echo
echo "== sandbox_helper --run -- /bin/sh -c 'echo helper-run-ok' =="
timeout -s KILL 10 "${HELPER}" --run -- /bin/sh -c 'echo helper-run-ok'

echo
echo "== sandbox_helper --worker restricted (rlimits + cwd + env sanitize) =="
timeout -s KILL 10 env LD_LIBRARY_PATH=/nonexistent/preload SANDBOX_TIMEOUT_SECS=99 \
  "${HELPER}" --worker --no-new-privs \
  --rlimit-nofile 64 --rlimit-nproc 1024 --max-memory-mb 512 --cwd /tmp -- \
  /bin/sh -c 'printf "worker-restricted-ok cwd=%s nofile=%s ldpath=[%s] timeout=[%s]\n" "$(pwd)" "$(ulimit -n)" "$LD_LIBRARY_PATH" "$SANDBOX_TIMEOUT_SECS"; test "$(pwd)" = /tmp; test "$(ulimit -n)" -le 64; test -z "$LD_LIBRARY_PATH"; test -z "$SANDBOX_TIMEOUT_SECS"'

echo
echo "== sandbox_helper --worker namespace options (best-effort; skips unsupported) =="
timeout -s KILL 10 "${HELPER}" --worker --unshare-net --unshare-mount --unshare-user \
  --ro-path /tmp -- /bin/sh -c 'echo worker-namespace-options-ok'

echo
echo "== sandbox_helper --supervise (JSON-lines echo worker + options/capabilities) =="
python3 - "${HELPER}" <<'PY'
import json
import select
import subprocess
import sys
import time

helper = sys.argv[1]
proc = subprocess.Popen(
    [
        helper,
        "--supervise",
        "--max-procs",
        "2",
        "--timeout",
        "5",
        "--json-lines",
        "--run",
        "--",
        "/bin/cat",
    ],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
)
messages = []

def send_line(line):
    proc.stdin.write(line + "\n")
    proc.stdin.flush()

def send(obj):
    send_line(json.dumps(obj, separators=(",", ":")))

def recv(timeout=5.0):
    deadline = time.time() + timeout
    while True:
        remaining = deadline - time.time()
        if remaining <= 0:
            raise TimeoutError("timed out waiting for supervisor output")
        ready, _, _ = select.select([proc.stdout], [], [], remaining)
        if not ready:
            raise TimeoutError("timed out waiting for supervisor output")
        line = proc.stdout.readline()
        if line == "":
            err = proc.stderr.read()
            raise RuntimeError(f"supervisor closed stdout early: {err}")
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        for key in ("id", "type", "payload", "seq", "pid"):
            if key not in msg:
                raise AssertionError(f"envelope missing {key}: {msg}")
        messages.append(msg)
        return msg

def recv_until(predicate, timeout=5.0, what="message", search_seen=True):
    if search_seen:
        for msg in messages:
            if predicate(msg):
                return msg
    deadline = time.time() + timeout
    while time.time() < deadline:
        msg = recv(max(0.05, deadline - time.time()))
        if predicate(msg):
            return msg
    raise TimeoutError(f"timed out waiting for {what}")

try:
    ready = recv_until(
        lambda m: m["type"] == "event"
        and isinstance(m.get("payload"), dict)
        and m["payload"].get("event") == "ready",
        what="ready event",
    )
    assert ready["payload"].get("supervisor") is True, ready
    assert ready["payload"].get("protocol") == 1, ready
    ready_caps = ready["payload"].get("capabilities")
    assert isinstance(ready_caps, dict), ready
    assert isinstance(ready_caps.get("namespaces"), dict), ready_caps
    for ns in ("user", "mount", "net", "pid"):
        assert isinstance(ready_caps["namespaces"].get(ns), bool), ready_caps
    assert ready_caps.get("rlimits") is True, ready_caps
    profiles = ready_caps.get("seccompProfiles")
    assert isinstance(profiles, dict), ready_caps
    for profile in ("default", "strict", "renderer"):
        assert isinstance(profiles.get(profile), bool), ready_caps
    assert ready_caps.get("denyNet") is True, ready_caps
    assert ready_caps.get("appliedNamespacesReporting") is True, ready_caps
    assert "--seccomp-profile" in ready_caps.get("workerOptions", []), ready_caps

    send({"id": "demo-hello", "type": "hello", "payload": {}})
    hello = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "demo-hello",
        what="hello response",
    )
    hello_caps = hello["payload"].get("capabilities")
    assert isinstance(hello_caps, dict), hello
    assert hello_caps.get("rlimits") is True, hello_caps
    assert "--max-memory-mb" in hello_caps.get("workerOptions", []), hello_caps
    assert hello_caps.get("seccompProfiles") == profiles, hello_caps
    assert hello_caps.get("denyNet") is True, hello_caps

    # Malformed/denied options must be rejected without launching a worker.
    send({
        "id": "demo-bad-option",
        "type": "launch",
        "payload": {
            "workerId": "bad-option",
            "command": ["/bin/cat"],
            "options": {"unknownOption": True},
        },
    })
    bad_option = recv_until(
        lambda m: m["type"] == "error" and m.get("id") == "demo-bad-option",
        what="bad option error",
    )
    assert bad_option["payload"].get("code") == "invalid_options", bad_option
    send({
        "id": "demo-deny-option",
        "type": "launch",
        "payload": {
            "workerId": "deny-option",
            "command": ["/bin/cat"],
            "options": {"noNewPrivs": False},
        },
    })
    denied_option = recv_until(
        lambda m: m["type"] == "error" and m.get("id") == "demo-deny-option",
        what="denied option error",
    )
    assert denied_option["payload"].get("code") == "denied_option", denied_option
    send({
        "id": "demo-bad-seccomp",
        "type": "launch",
        "payload": {
            "workerId": "bad-seccomp",
            "command": ["/bin/cat"],
            "options": {"seccompProfile": "bogus"},
        },
    })
    bad_seccomp = recv_until(
        lambda m: m["type"] == "error" and m.get("id") == "demo-bad-seccomp",
        what="bad seccomp profile error",
    )
    assert bad_seccomp["payload"].get("code") == "invalid_options", bad_seccomp
    send({
        "id": "demo-bad-require",
        "type": "launch",
        "payload": {
            "workerId": "bad-require",
            "command": ["/bin/cat"],
            "options": {"requireIsolation": "yes"},
        },
    })
    bad_require = recv_until(
        lambda m: m["type"] == "error" and m.get("id") == "demo-bad-require",
        what="bad requireIsolation error",
    )
    assert bad_require["payload"].get("code") == "invalid_options", bad_require

    ns_caps = ready_caps["namespaces"]
    namespaces_supported = all(ns_caps.get(ns) is True for ns in ("user", "mount", "net"))
    launch_options = {
        "unshareNet": True,
        "unshareMount": True,
        "unshareUser": True,
        "seccompProfile": "strict",
        "denyNet": True,
        "roPaths": ["/tmp"],
        "rlimitNofile": 48,
        "maxMemoryMb": 256,
        "cwd": "/tmp",
    }
    if namespaces_supported:
        launch_options["requireIsolation"] = True
    send({
        "id": "demo-launch",
        "type": "launch",
        "payload": {
            "workerId": "demo-worker",
            "options": launch_options,
        },
    })
    launch = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "demo-launch",
        what="launch response",
    )
    assert launch["payload"].get("ok") is True, launch
    worker_pid = launch["payload"].get("pid")
    assert isinstance(worker_pid, int) and worker_pid > 0, launch
    launch_opts = launch["payload"].get("options")
    assert isinstance(launch_opts, dict), launch
    assert launch_opts.get("unshareNet") is True, launch_opts
    assert launch_opts.get("unshareMount") is True, launch_opts
    assert launch_opts.get("unshareUser") is True, launch_opts
    assert launch_opts.get("seccompProfile") == "strict", launch_opts
    assert launch_opts.get("denyNet") is True, launch_opts
    assert launch_opts.get("rlimitNofile") == 48, launch_opts
    assert launch_opts.get("maxMemoryMb") == 256, launch_opts
    assert launch_opts.get("cwd") == "/tmp", launch_opts
    if namespaces_supported:
        assert launch_opts.get("requireIsolation") is True, launch_opts
    applied_ns = launch["payload"].get("applied_namespaces")
    assert isinstance(applied_ns, dict), launch
    for ns in ("user", "mount", "net", "pid"):
        assert isinstance(applied_ns.get(ns), bool), (ns, applied_ns)
    if namespaces_supported:
        assert applied_ns.get("user") is True, applied_ns
        assert applied_ns.get("mount") is True, applied_ns
        assert applied_ns.get("net") is True, applied_ns
    applied = launch["payload"].get("appliedIsolation")
    assert isinstance(applied, dict), launch
    assert applied.get("seccompProfile") == "strict", applied
    assert applied.get("denyNet") is True, applied
    assert applied.get("seccompInstalled") is True or not ready_caps.get("seccomp"), applied
    assert isinstance(applied.get("skipped"), list), applied
    assert isinstance(applied.get("root"), dict), applied

    send(
        {
            "id": "demo-send",
            "type": "send",
            "payload": {
                "workerId": "demo-worker",
                "message": {
                    "id": "demo-msg",
                    "type": "ping",
                    "payload": {"n": 1, "from": "demo"},
                },
            },
        }
    )
    echo = recv_until(
        lambda m: m["type"] == "ping" and m.get("id") == "demo-msg",
        what="echoed worker ping",
    )
    assert echo["payload"].get("n") == 1, echo
    assert echo.get("workerId") == "demo-worker", echo
    assert echo.get("pid") == worker_pid, echo
    send_ack = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "demo-send",
        what="send response",
    )
    assert send_ack["payload"].get("ok") is True, send_ack

    # Malformed and oversized host lines must be rejected without crashing.
    send_line("this is not json")
    malformed = recv_until(
        lambda m: m["type"] == "error"
        and isinstance(m.get("payload"), dict)
        and m["payload"].get("code") == "malformed",
        what="malformed error",
    )
    assert malformed["payload"].get("ok") is False, malformed
    send_line("x" * (1024 * 1024 + 16))
    oversize = recv_until(
        lambda m: m["type"] == "error"
        and isinstance(m.get("payload"), dict)
        and m["payload"].get("code") == "oversize",
        what="oversize error",
    )
    assert oversize["payload"].get("ok") is False, oversize

    send({"id": "demo-list", "type": "list", "payload": {}})
    listed = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "demo-list",
        what="list response",
    )
    assert listed["payload"].get("count") == 1, listed

    send({"id": "demo-shutdown", "type": "shutdown", "payload": {}})
    shutdown_ack = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "demo-shutdown",
        what="shutdown response",
    )
    assert shutdown_ack["payload"].get("ok") is True, shutdown_ack
    code = proc.wait(timeout=5)
    assert code == 0, f"supervisor exit code {code}"
    print(
        "supervisor=ok "
        f"worker_pid={worker_pid} "
        "ping_echo=ok malformed_denied=ok oversize_denied=ok list=ok shutdown=ok "
        f"applied_namespaces={json.dumps(applied_ns, sort_keys=True)} "
        f"strict_seccomp=ok require_isolation={launch_options.get('requireIsolation', False)}"
    )
except Exception:
    try:
        proc.kill()
    except Exception:
        pass
    err = proc.stderr.read() if proc.stderr else ""
    if err:
        sys.stderr.write(err)
    raise
PY

echo
echo "== real engine render through sandbox_helper --supervise --renderer =="
python3 - "${HELPER}" "${RENDERER}" <<'PY'
import json
import select
import subprocess
import sys
import time

helper = sys.argv[1]
renderer = sys.argv[2]
proc = subprocess.Popen(
    [
        helper,
        "--supervise",
        "--max-procs",
        "2",
        "--timeout",
        "20",
        "--json-lines",
        "--renderer",
        renderer,
        "--no-new-privs",
        "--deny-gpu",
        "--deny-net",
        "--seccomp-profile",
        "strict",
        "--unshare-net",
        "--unshare-mount",
        "--cwd",
        "/tmp",
    ],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
)
messages = []

def send(obj):
    proc.stdin.write(json.dumps(obj, separators=(",", ":")) + "\n")
    proc.stdin.flush()

def recv(timeout=10.0):
    deadline = time.time() + timeout
    while True:
        remaining = deadline - time.time()
        if remaining <= 0:
            raise TimeoutError("timed out waiting for renderer supervisor output")
        ready, _, _ = select.select([proc.stdout], [], [], remaining)
        if not ready:
            raise TimeoutError("timed out waiting for renderer supervisor output")
        line = proc.stdout.readline()
        if line == "":
            err = proc.stderr.read()
            raise RuntimeError(f"supervisor closed stdout early: {err}")
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        messages.append(msg)
        return msg

def recv_until(predicate, timeout=15.0, what="message"):
    for msg in messages:
        if predicate(msg):
            return msg
    deadline = time.time() + timeout
    while time.time() < deadline:
        msg = recv(max(0.05, deadline - time.time()))
        if predicate(msg):
            return msg
    raise TimeoutError(f"timed out waiting for {what}")

try:
    ready = recv_until(
        lambda m: m["type"] == "event"
        and isinstance(m.get("payload"), dict)
        and m["payload"].get("event") == "ready",
        what="ready event",
    )
    caps = ready["payload"]["capabilities"]
    assert caps.get("denyGpu") is True, caps
    assert "--deny-gpu" in caps.get("workerOptions", []), caps
    assert caps.get("denyNet") is True, caps
    assert caps.get("seccompProfile") == "strict", caps
    assert isinstance(caps.get("seccompProfiles"), dict), caps

    # No explicit command: the supervisor --renderer default command is used.
    send({"id": "engine-launch", "type": "launch", "payload": {"workerId": "engine"}})
    launch = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "engine-launch",
        what="renderer launch response",
    )
    assert launch["payload"].get("ok") is True, launch
    assert launch["payload"].get("command") == [renderer], launch
    opts = launch["payload"].get("options", {})
    assert opts.get("denyGpu") is True, opts
    assert opts.get("denyNet") is True, opts
    assert opts.get("seccompProfile") == "strict", opts
    assert opts.get("unshareNet") is True, opts
    assert opts.get("cwd") == "/tmp", opts
    applied_ns = launch["payload"].get("applied_namespaces")
    assert isinstance(applied_ns, dict), launch
    for ns in ("user", "mount", "net", "pid"):
        assert isinstance(applied_ns.get(ns), bool), (ns, applied_ns)
    applied = launch["payload"].get("appliedIsolation")
    assert isinstance(applied, dict), launch
    assert applied.get("seccompProfile") == "strict", applied
    assert applied.get("denyNet") is True, applied

    send({
        "id": "engine-hello",
        "type": "send",
        "payload": {
            "workerId": "engine",
            "message": {"id": "hello-1", "type": "hello", "payload": {}},
        },
    })
    hello = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "hello-1",
        what="renderer hello response",
    )
    assert hello["payload"].get("renderer") == "sandbox_renderer", hello

    send({
        "id": "engine-render",
        "type": "send",
        "payload": {
            "workerId": "engine",
            "message": {
                "id": "render-1",
                "type": "request",
                "payload": {
                    "method": "render",
                    "url": "https://demo.example/",
                    "width": 390,
                    "height": 844,
                    "html": (
                        "<html><body><h1 id='t'>Before</h1><p>Linux sandbox demo</p>"
                        "<script>document.getElementById('t').textContent='Rendered in sandbox';</script>"
                        "</body></html>"
                    ),
                },
            },
        },
    })
    rendered = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "render-1",
        timeout=20.0,
        what="renderer render response",
    )
    payload = rendered["payload"]
    assert payload.get("ok") is True, payload
    scene = payload.get("scene")
    assert isinstance(scene, dict), payload
    boxes = scene.get("boxes")
    assert isinstance(boxes, list) and len(boxes) > 0, scene
    assert payload.get("height", 0) > 0, payload
    scene_text = json.dumps(scene)
    assert "Rendered in sandbox" in scene_text, scene_text[:400]
    assert rendered.get("workerId") == "engine", rendered
    render_pid = rendered.get("pid")

    send({
        "id": "engine-shutdown-worker",
        "type": "send",
        "payload": {
            "workerId": "engine",
            "message": {"id": "shutdown-1", "type": "shutdown", "payload": {}},
        },
    })
    recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "shutdown-1",
        what="renderer shutdown response",
    )

    send({"id": "demo-shutdown", "type": "shutdown", "payload": {}})
    shutdown_ack = recv_until(
        lambda m: m["type"] == "response" and m.get("id") == "demo-shutdown",
        what="supervisor shutdown response",
    )
    assert shutdown_ack["payload"].get("ok") is True, shutdown_ack
    code = proc.wait(timeout=5)
    assert code == 0, f"supervisor exit code {code}"
    print(
        "renderer=ok "
        f"worker_pid={render_pid} "
        f"boxes={len(boxes)} height={payload.get('height')} "
        "js_dom_mutation=ok scene_json=ok deny_gpu_option=ok "
        f"strict_seccomp=ok applied_namespaces={json.dumps(applied_ns, sort_keys=True)}"
    )
except Exception:
    try:
        proc.kill()
    except Exception:
        pass
    err = proc.stderr.read() if proc.stderr else ""
    if err:
        sys.stderr.write(err)
    raise
PY

echo
echo "demo complete"

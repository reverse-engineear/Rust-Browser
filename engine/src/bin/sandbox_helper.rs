//! Linux OS sandbox helper binary for the rust_browser shell.
//!
//! Std-only helper that probes kernel sandbox support and can launch a command
//! under `PR_SET_NO_NEW_PRIVS` plus a small deny-list seccomp-BPF filter.
//!
//! Flags:
//!   --check [--json]                probe architecture, kernel, no_new_privs,
//!                                   seccomp filter installability, namespaces,
//!                                   and --deny-gpu policy/mount-hide capability
//!   --self-test [--json]            verify no_new_privs + seccomp filter in
//!                                   this process, then fork-test allowed
//!                                   getpid and denied ptrace (EPERM)
//!   --run [--timeout SECS] -- CMD   apply no_new_privs + seccomp filter and
//!                                   exec/spawn CMD (optional timeout)
//!   --command [--timeout SECS] CMD  alias for --run
//!   --supervise [--max-procs N] [--json-lines] [--timeout SECS]
//!               [--renderer [PATH]] [resource flags] [--run -- CMD]
//!                                   JSON-lines IPC supervisor: launches
//!                                   sandboxed worker children via `--worker`,
//!                                   relays worker JSON lines with an envelope
//!                                   {id,type,payload,seq,pid}, validates
//!                                   messages (1 MiB max, JSON object),
//!                                   enforces max processes/timeouts.
//!                                   `--renderer` sets the default worker to
//!                                   sandbox_renderer (explicit PATH, sibling
//!                                   binary or SANDBOX_RENDERER_BIN).
//!   --worker [--] CMD               internal worker mode: apply sandbox and
//!                                   exec CMD with inherited stdio pipes
//!
//! Workers apply PR_SET_NO_NEW_PRIVS + a seccomp deny-list, requested
//! rlimits/cwd/env sanitization (fail closed), and best-effort
//! user/mount/net namespaces + ro/rw bind mounts (warn+skip where the
//! container/PRoot blocks unshare/mount). `--deny-gpu` adds an explicit GPU
//! device policy flag and, when a mount namespace is active, hides /dev/dri
//! behind an empty zero-sized tmpfs (path-based GPU denial cannot be expressed
//! in seccomp BPF; see docs/os_sandbox.md).

use std::collections::HashMap;
use std::env;
use std::ffi::CString;
use std::fs;
use std::io::{self, Read, Write};
use std::os::raw::{c_char, c_int, c_long, c_ulong, c_void};
#[cfg(unix)]
use std::os::unix::io::AsRawFd;
#[cfg(unix)]
use std::os::unix::net::UnixStream;
use std::process::{self, Child, ChildStdin, Command, Stdio};
use std::ptr;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const SUPERVISOR_PROTOCOL_VERSION: u32 = 1;
const MAX_MESSAGE_BYTES: usize = 1024 * 1024;
const DEFAULT_MAX_PROCS: usize = 4;
const MAX_PROCS_LIMIT: usize = 64;
const MAX_JSON_DEPTH: usize = 64;

const PR_GET_SECCOMP: c_int = 21;
const PR_SET_SECCOMP: c_int = 22;
const PR_SET_NO_NEW_PRIVS: c_int = 38;
const PR_GET_NO_NEW_PRIVS: c_int = 39;
const SECCOMP_MODE_FILTER: c_ulong = 2;

const BPF_LD: u16 = 0x00;
const BPF_W: u16 = 0x00;
const BPF_ABS: u16 = 0x20;
const BPF_JMP: u16 = 0x05;
const BPF_JEQ: u16 = 0x10;
const BPF_K: u16 = 0x00;
const BPF_RET: u16 = 0x06;

const SECCOMP_RET_ALLOW: u32 = 0x7fff_0000;
const SECCOMP_RET_ERRNO: u32 = 0x0005_0000;

#[allow(dead_code)]
const ARCH_X86_64: u32 = 0xC000_003E;
#[allow(dead_code)]
const ARCH_AARCH64: u32 = 0xC000_00B7;

const CLONE_NEWUSER: c_int = 0x1000_0000;
const CLONE_NEWNS: c_int = 0x0002_0000;
const CLONE_NEWPID: c_int = 0x2000_0000;
const CLONE_NEWNET: c_int = 0x4000_0000;

const MS_RDONLY: c_ulong = 1;
const MS_REMOUNT: c_ulong = 32;
const MS_BIND: c_ulong = 4096;
const MS_REC: c_ulong = 16384;
const MS_PRIVATE: c_ulong = 1 << 18;
const MS_NOSUID: c_ulong = 2;
const MS_NODEV: c_ulong = 4;

const MNT_DETACH: c_int = 2;
const F_SETFD: c_int = 2;

const RLIMIT_NPROC: c_int = 6;
const RLIMIT_NOFILE: c_int = 7;
const RLIMIT_AS: c_int = 9;

const MAX_OPTION_PATHS: usize = 64;
const MAX_RLIMIT_VALUE: u64 = 1_048_576;
const MAX_MEMORY_MB: u64 = 1_048_576;

const EPERM: c_int = 1;
const EINTR: c_int = 4;
const PR_SET_PDEATHSIG: c_int = 1;
const SIGINT: c_int = 2;
const SIGTERM: c_int = 15;
const SIGKILL: c_int = 9;

static STOP_SIGNAL: AtomicI32 = AtomicI32::new(0);

extern "C" fn handle_signal(sig: c_int) {
    STOP_SIGNAL.store(sig, Ordering::SeqCst);
}

#[repr(C)]
struct Rlimit {
    rlim_cur: c_ulong,
    rlim_max: c_ulong,
}

extern "C" {
    fn fork() -> c_int;
    fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int;
    fn _exit(status: c_int) -> !;
    fn prctl(option: c_int, ...) -> c_int;
    fn unshare(flags: c_int) -> c_int;
    fn mount(
        source: *const c_char,
        target: *const c_char,
        fstype: *const c_char,
        flags: c_ulong,
        data: *const c_void,
    ) -> c_int;
    fn setrlimit(resource: c_int, rlim: *const Rlimit) -> c_int;
    fn syscall(number: c_long, ...) -> c_long;
    fn signal(signum: c_int, handler: usize) -> usize;
    fn chroot(path: *const c_char) -> c_int;
    fn chdir(path: *const c_char) -> c_int;
    fn pivot_root(new_root: *const c_char, put_old: *const c_char) -> c_int;
    fn umount2(target: *const c_char, flags: c_int) -> c_int;
    fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
}

#[repr(C)]
#[derive(Clone, Copy)]
struct SockFilter {
    code: u16,
    jt: u8,
    jf: u8,
    k: u32,
}

#[repr(C)]
struct SockFprog {
    len: u16,
    filter: *const SockFilter,
}

fn bpf_stmt(code: u16, k: u32) -> SockFilter {
    SockFilter {
        code,
        jt: 0,
        jf: 0,
        k,
    }
}

fn bpf_jump(code: u16, k: u32, jt: u8, jf: u8) -> SockFilter {
    SockFilter { code, jt, jf, k }
}

#[cfg(target_arch = "x86_64")]
const AUDIT_ARCH: u32 = ARCH_X86_64;
#[cfg(target_arch = "aarch64")]
const AUDIT_ARCH: u32 = ARCH_AARCH64;

// Syscall numbers for the two supported Linux architectures.
// (x86_64 uses the standard x86_64 table; aarch64 uses asm-generic/unistd.h.)
#[cfg(target_arch = "x86_64")]
const SYS_GETPID: c_long = 39;
#[cfg(target_arch = "x86_64")]
const SYS_PTRACE: c_long = 101;
#[cfg(target_arch = "x86_64")]
#[allow(dead_code)]
const SYS_IO_URING_SETUP: c_long = 425;
#[cfg(target_arch = "x86_64")]
const SYS_PIDFD_OPEN: c_long = 434;

#[cfg(target_arch = "aarch64")]
const SYS_GETPID: c_long = 172;
#[cfg(target_arch = "aarch64")]
const SYS_PTRACE: c_long = 117;
#[cfg(target_arch = "aarch64")]
#[allow(dead_code)]
const SYS_IO_URING_SETUP: c_long = 425;
#[cfg(target_arch = "aarch64")]
const SYS_PIDFD_OPEN: c_long = 434;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SeccompProfile {
    Default,
    Strict,
    Renderer,
}

impl SeccompProfile {
    fn as_str(self) -> &'static str {
        match self {
            SeccompProfile::Default => "default",
            SeccompProfile::Strict => "strict",
            SeccompProfile::Renderer => "renderer",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "default" => Some(SeccompProfile::Default),
            "strict" => Some(SeccompProfile::Strict),
            "renderer" => Some(SeccompProfile::Renderer),
            _ => None,
        }
    }
}

#[cfg(target_arch = "x86_64")]
const DENIED_SYSCALLS: &[(&str, c_long)] = &[
    ("ptrace", 101),
    ("chroot", 161),
    ("mount", 165),
    ("umount2", 166),
    ("swapon", 167),
    ("swapoff", 168),
    ("reboot", 169),
    ("sethostname", 170),
    ("setdomainname", 171),
    ("init_module", 175),
    ("delete_module", 176),
    ("kexec_load", 246),
    ("add_key", 248),
    ("request_key", 249),
    ("keyctl", 250),
    ("unshare", 272),
    ("perf_event_open", 298),
    ("name_to_handle_at", 303),
    ("open_by_handle_at", 304),
    ("setns", 308),
    ("process_vm_readv", 310),
    ("process_vm_writev", 311),
    ("finit_module", 313),
    ("kexec_file_load", 320),
    ("bpf", 321),
    ("userfaultfd", 323),
    ("pivot_root", 155),
];

#[cfg(target_arch = "aarch64")]
const DENIED_SYSCALLS: &[(&str, c_long)] = &[
    ("pivot_root", 41),
    ("umount2", 39),
    ("mount", 40),
    ("chroot", 51),
    ("acct", 89),
    ("personality", 92),
    ("kexec_load", 104),
    ("init_module", 105),
    ("delete_module", 106),
    ("ptrace", 117),
    ("swapon", 224),
    ("swapoff", 225),
    ("reboot", 142),
    ("sethostname", 161),
    ("setdomainname", 162),
    ("add_key", 217),
    ("request_key", 218),
    ("keyctl", 219),
    ("unshare", 97),
    ("perf_event_open", 241),
    ("name_to_handle_at", 264),
    ("open_by_handle_at", 265),
    ("setns", 268),
    ("process_vm_readv", 270),
    ("process_vm_writev", 271),
    ("finit_module", 273),
    ("kexec_file_load", 294),
    ("bpf", 280),
    ("userfaultfd", 282),
];

#[cfg(target_arch = "x86_64")]
const STRICT_EXTRA_SYSCALLS: &[(&str, c_long)] = &[
    ("acct", 163),
    ("settimeofday", 164),
    ("adjtimex", 159),
    ("clock_settime", 227),
    ("clock_adjtime", 305),
    ("personality", 135),
    ("vhangup", 153),
    ("syslog", 103),
    ("fanotify_init", 300),
    ("fanotify_mark", 301),
    ("quotactl", 179),
    ("kcmp", 312),
    ("pidfd_open", 434),
    ("pidfd_getfd", 438),
    ("process_madvise", 440),
    ("io_uring_setup", 425),
    ("io_uring_enter", 426),
    ("io_uring_register", 427),
    ("open_tree", 428),
    ("move_mount", 429),
    ("fsopen", 430),
    ("fsconfig", 431),
    ("fsmount", 432),
    ("fspick", 433),
    ("mount_setattr", 442),
];

#[cfg(target_arch = "aarch64")]
const STRICT_EXTRA_SYSCALLS: &[(&str, c_long)] = &[
    ("acct", 89),
    ("settimeofday", 170),
    ("adjtimex", 171),
    ("clock_settime", 112),
    ("clock_adjtime", 266),
    ("personality", 92),
    ("vhangup", 58),
    ("syslog", 116),
    ("fanotify_init", 262),
    ("fanotify_mark", 263),
    ("quotactl", 60),
    ("kcmp", 272),
    ("pidfd_open", 434),
    ("pidfd_getfd", 438),
    ("process_madvise", 440),
    ("io_uring_setup", 425),
    ("io_uring_enter", 426),
    ("io_uring_register", 427),
    ("open_tree", 428),
    ("move_mount", 429),
    ("fsopen", 430),
    ("fsconfig", 431),
    ("fsmount", 432),
    ("fspick", 433),
    ("mount_setattr", 442),
];

#[cfg(target_arch = "x86_64")]
const MOUNT_EXTRA_SYSCALLS: &[(&str, c_long)] = &[
    ("open_tree", 428),
    ("move_mount", 429),
    ("fsopen", 430),
    ("fsconfig", 431),
    ("fsmount", 432),
    ("fspick", 433),
    ("mount_setattr", 442),
];

#[cfg(target_arch = "aarch64")]
const MOUNT_EXTRA_SYSCALLS: &[(&str, c_long)] = &[
    ("open_tree", 428),
    ("move_mount", 429),
    ("fsopen", 430),
    ("fsconfig", 431),
    ("fsmount", 432),
    ("fspick", 433),
    ("mount_setattr", 442),
];

#[cfg(target_arch = "x86_64")]
const NETWORK_DENIED_SYSCALLS: &[(&str, c_long)] = &[
    ("socket", 41),
    ("connect", 42),
    ("accept", 43),
    ("sendto", 44),
    ("recvfrom", 45),
    ("sendmsg", 46),
    ("recvmsg", 47),
    ("shutdown", 48),
    ("bind", 49),
    ("listen", 50),
    ("getsockname", 51),
    ("getpeername", 52),
    ("socketpair", 53),
    ("setsockopt", 54),
    ("getsockopt", 55),
    ("accept4", 288),
    ("recvmmsg", 299),
    ("sendmmsg", 307),
];

#[cfg(target_arch = "aarch64")]
const NETWORK_DENIED_SYSCALLS: &[(&str, c_long)] = &[
    ("socket", 198),
    ("socketpair", 199),
    ("bind", 200),
    ("listen", 201),
    ("accept", 202),
    ("connect", 203),
    ("getsockname", 204),
    ("getpeername", 205),
    ("sendto", 206),
    ("recvfrom", 207),
    ("setsockopt", 208),
    ("getsockopt", 209),
    ("shutdown", 210),
    ("sendmsg", 211),
    ("recvmsg", 212),
    ("accept4", 242),
    ("recvmmsg", 243),
    ("sendmmsg", 269),
];

fn target_arch_name() -> &'static str {
    if cfg!(target_arch = "x86_64") {
        "x86_64"
    } else if cfg!(target_arch = "aarch64") {
        "aarch64"
    } else {
        env::consts::ARCH
    }
}

fn arch_supported() -> bool {
    cfg!(any(target_arch = "x86_64", target_arch = "aarch64"))
}

fn json_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 8);
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

fn kernel_release() -> String {
    fs::read_to_string("/proc/sys/kernel/osrelease")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(|| {
            // PRoot/containers may hide /proc/sys/kernel/osrelease; /proc/version
            // still contains "<sysname> release ..." as its third field.
            fs::read_to_string("/proc/version")
                .ok()
                .and_then(|v| v.split_whitespace().nth(2).map(|s| s.to_string()))
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_else(|| "unknown".to_string())
}

fn kernel_version() -> String {
    fs::read_to_string("/proc/version")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".to_string())
}

fn rustc_version() -> String {
    Command::new("rustc")
        .arg("--version")
        .output()
        .ok()
        .filter(|out| out.status.success())
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            option_env!("CARGO_PKG_RUST_VERSION")
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("unknown")
                .to_string()
        })
}

fn last_errno() -> i32 {
    io::Error::last_os_error().raw_os_error().unwrap_or(0)
}

fn set_no_new_privs() -> Result<(), i32> {
    let rc = unsafe { prctl(PR_SET_NO_NEW_PRIVS, 1 as c_ulong, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong) };
    if rc == 0 {
        Ok(())
    } else {
        Err(last_errno())
    }
}

fn get_no_new_privs() -> Result<bool, i32> {
    let rc = unsafe { prctl(PR_GET_NO_NEW_PRIVS, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong) };
    if rc < 0 {
        Err(last_errno())
    } else {
        Ok(rc == 1)
    }
}

/// Builds the deny-list seccomp BPF filter:
///   load arch; if arch != native -> ERRNO(EPERM)
///   load nr; for each denied syscall -> ERRNO(EPERM)
///   default -> ALLOW
/// `default` keeps the original small high-risk deny-list. `strict` adds
/// dangerous kernel surfaces (io_uring, mount API, pidfd, clock, ...).
/// `renderer` is `strict` plus network syscall denial. Network syscalls are
/// also denied whenever `deny_net` is requested (`--deny-net` / `--unshare-net`),
/// and extra mount API syscalls are denied when a mount namespace/root
/// confinement is requested (the filter is installed after setup).
fn build_deny_filter(
    profile: SeccompProfile,
    deny_net: bool,
    deny_mount_extras: bool,
) -> Vec<SockFilter> {
    let mut numbers: Vec<c_long> = Vec::new();
    let mut push = |list: &[(&str, c_long)]| {
        for (_, nr) in list {
            if !numbers.contains(nr) {
                numbers.push(*nr);
            }
        }
    };
    push(DENIED_SYSCALLS);
    if profile != SeccompProfile::Default {
        push(STRICT_EXTRA_SYSCALLS);
    } else if deny_mount_extras {
        push(MOUNT_EXTRA_SYSCALLS);
    }
    let deny_net_effective = deny_net || profile == SeccompProfile::Renderer;
    if deny_net_effective {
        push(NETWORK_DENIED_SYSCALLS);
    }

    let mut filter = Vec::with_capacity(5 + numbers.len() * 2 + 1);
    // Load seccomp_data.arch (offset 4).
    filter.push(bpf_stmt(BPF_LD | BPF_W | BPF_ABS, 4));
    // If arch matches, skip the wrong-arch errno return.
    filter.push(bpf_jump(BPF_JMP | BPF_JEQ | BPF_K, AUDIT_ARCH, 1, 0));
    filter.push(bpf_stmt(
        BPF_RET | BPF_K,
        SECCOMP_RET_ERRNO | (EPERM as u32),
    ));
    // Load seccomp_data.nr (offset 0).
    filter.push(bpf_stmt(BPF_LD | BPF_W | BPF_ABS, 0));
    for nr in numbers {
        // Equal -> execute next instruction (ERRNO); not equal -> skip it.
        filter.push(bpf_jump(BPF_JMP | BPF_JEQ | BPF_K, nr as u32, 0, 1));
        filter.push(bpf_stmt(
            BPF_RET | BPF_K,
            SECCOMP_RET_ERRNO | (EPERM as u32),
        ));
    }
    filter.push(bpf_stmt(BPF_RET | BPF_K, SECCOMP_RET_ALLOW));
    filter
}

fn install_seccomp_filter(
    profile: SeccompProfile,
    deny_net: bool,
    deny_mount_extras: bool,
) -> Result<(), i32> {
    if !arch_supported() {
        return Err(libc_enosys());
    }
    let filter = build_deny_filter(profile, deny_net, deny_mount_extras);
    let prog = SockFprog {
        len: filter.len() as u16,
        filter: filter.as_ptr(),
    };
    let rc = unsafe {
        prctl(
            PR_SET_SECCOMP,
            SECCOMP_MODE_FILTER,
            &prog as *const SockFprog as c_ulong,
            0 as c_ulong,
            0 as c_ulong,
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(last_errno())
    }
}

fn libc_enosys() -> i32 {
    38 // ENOSYS
}

fn seccomp_available() -> bool {
    if !arch_supported() {
        return false;
    }
    let rc = unsafe { prctl(PR_GET_SECCOMP, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong, 0 as c_ulong) };
    rc >= 0
}

/// Runs `f` in a forked child and returns the child's exit code.
fn fork_exit_code<F: FnOnce() -> i32>(f: F) -> Option<i32> {
    let pid = unsafe { fork() };
    if pid < 0 {
        return None;
    }
    if pid == 0 {
        let code = f();
        unsafe { _exit(code & 0xff) };
    }
    let mut status: c_int = 0;
    loop {
        let waited = unsafe { waitpid(pid, &mut status, 0) };
        if waited < 0 {
            if last_errno() == EINTR {
                continue;
            }
            return None;
        }
        break;
    }
    // WIFEXITED -> return WEXITSTATUS; otherwise None.
    if (status & 0x7f) == 0 {
        Some((status >> 8) & 0xff)
    } else {
        None
    }
}

/// Runs `f` in a forked child and returns true when the child exits 0.
fn fork_status<F: FnOnce() -> bool>(f: F) -> bool {
    fork_exit_code(|| if f() { 0 } else { 1 }) == Some(0)
}

fn probe_seccomp_in_child() -> bool {
    fork_status(|| {
        // seccomp filter installation requires no_new_privs (unless CAP_SYS_ADMIN).
        let _ = set_no_new_privs();
        install_seccomp_filter(SeccompProfile::Default, false, false).is_ok()
    })
}

fn probe_seccomp_profile(profile: SeccompProfile) -> bool {
    if !arch_supported() {
        return false;
    }
    fork_status(|| {
        if set_no_new_privs().is_err() {
            return false;
        }
        let deny_net = profile == SeccompProfile::Renderer;
        let deny_mount = profile != SeccompProfile::Default;
        if install_seccomp_filter(profile, deny_net, deny_mount).is_err() {
            return false;
        }
        if profile == SeccompProfile::Default {
            return true;
        }
        // pidfd_open is denied by strict/renderer and supported on both
        // x86_64/aarch64; verify the filter is actually intercepting. (Some
        // PRoot/container environments stub newer syscalls such as
        // io_uring_setup to ENOSYS before they reach the kernel, so pidfd_open
        // is the reliable strict-only probe.)
        let rc = unsafe {
            syscall(
                SYS_PIDFD_OPEN,
                0 as c_long,
                0 as c_long,
            )
        };
        rc == -1 && last_errno() == EPERM
    })
}

fn probe_namespace(flag: c_int) -> bool {
    fork_status(|| {
        let rc = unsafe { unshare(flag) };
        rc == 0
    })
}

fn probe_chroot() -> bool {
    fork_status(|| {
        let root = CString::new("/").unwrap();
        unsafe { chroot(root.as_ptr()) == 0 }
    })
}

struct SelfTestReport {
    seccomp_profile: String,
    no_new_privs: bool,
    no_new_privs_errno: i32,
    seccomp_supported: bool,
    seccomp_installed: bool,
    seccomp_errno: i32,
    allowed_getpid: bool,
    denied_ptrace_eperm: bool,
    denied_errno: i32,
    denied_strict_syscall: String,
    denied_strict_eperm: bool,
    denied_strict_errno: i32,
}

fn run_self_test(profile: SeccompProfile) -> SelfTestReport {
    let mut report = SelfTestReport {
        seccomp_profile: profile.as_str().to_string(),
        no_new_privs: false,
        no_new_privs_errno: 0,
        seccomp_supported: seccomp_available(),
        seccomp_installed: false,
        seccomp_errno: 0,
        allowed_getpid: false,
        denied_ptrace_eperm: false,
        denied_errno: 0,
        denied_strict_syscall: "pidfd_open".to_string(),
        denied_strict_eperm: false,
        denied_strict_errno: 0,
    };

    match set_no_new_privs() {
        Ok(()) => {
            report.no_new_privs = get_no_new_privs().unwrap_or(true);
        }
        Err(errno) => {
            report.no_new_privs_errno = errno;
        }
    }

    if !arch_supported() {
        report.seccomp_errno = libc_enosys();
        return report;
    }

    let deny_net = profile == SeccompProfile::Renderer;
    let deny_mount = profile != SeccompProfile::Default;
    match install_seccomp_filter(profile, deny_net, deny_mount) {
        Ok(()) => {
            report.seccomp_installed = true;
            // Once the filter is installed it is inherited across fork/exec.
            // Fork twice so failures are attributable to one syscall each.
            report.allowed_getpid = fork_status(|| {
                let rc = unsafe { syscall(SYS_GETPID) };
                rc > 0
            });
            // Child returns errno on failure (EPERM == 1) or 0 otherwise.
            let denied_code = fork_exit_code(|| {
                let rc = unsafe {
                    syscall(
                        SYS_PTRACE,
                        0 as c_long,
                        0 as c_long,
                        0 as c_long,
                        0 as c_long,
                    )
                };
                if rc == -1 {
                    last_errno()
                } else {
                    0
                }
            });
            report.denied_errno = denied_code.unwrap_or(0);
            report.denied_ptrace_eperm = denied_code == Some(EPERM);
            if profile != SeccompProfile::Default {
                let strict_code = fork_exit_code(|| {
                    let rc = unsafe {
                        syscall(
                            SYS_PIDFD_OPEN,
                            0 as c_long,
                            0 as c_long,
                        )
                    };
                    if rc == -1 {
                        last_errno()
                    } else {
                        0
                    }
                });
                report.denied_strict_errno = strict_code.unwrap_or(0);
                report.denied_strict_eperm = strict_code == Some(EPERM);
            }
        }
        Err(errno) => {
            report.seccomp_errno = errno;
            // Even without seccomp, verify getpid works for baseline sanity.
            report.allowed_getpid = fork_status(|| unsafe { syscall(SYS_GETPID) > 0 });
        }
    }
    report
}

fn probe() -> ProbeFields {
    let no_new_privs_ok = fork_status(|| {
        let _ = set_no_new_privs();
        get_no_new_privs().unwrap_or(false)
    });
    let seccomp_supported = seccomp_available();
    let seccomp_filter = probe_seccomp_in_child();
    let seccomp_strict = probe_seccomp_profile(SeccompProfile::Strict);
    let seccomp_renderer = probe_seccomp_profile(SeccompProfile::Renderer);
    let root_confinement = probe_chroot();
    let user_ns = probe_namespace(CLONE_NEWUSER);
    let mount_ns = probe_namespace(CLONE_NEWNS);
    let net_ns = probe_namespace(CLONE_NEWNET);
    let pid_ns = probe_namespace(CLONE_NEWPID);
    ProbeFields {
        arch: target_arch_name().to_string(),
        kernel: kernel_release(),
        kernel_version: kernel_version(),
        rust_version: rustc_version(),
        helper_version: env!("CARGO_PKG_VERSION").to_string(),
        no_new_privs: no_new_privs_ok,
        seccomp_supported,
        seccomp_filter,
        seccomp_profile_default: seccomp_filter,
        seccomp_profile_strict: seccomp_strict,
        seccomp_profile_renderer: seccomp_renderer,
        root_confinement,
        namespaces_user: user_ns,
        namespaces_mount: mount_ns,
        namespaces_net: net_ns,
        namespaces_pid: pid_ns,
    }
}

struct ProbeFields {
    arch: String,
    kernel: String,
    kernel_version: String,
    rust_version: String,
    helper_version: String,
    no_new_privs: bool,
    seccomp_supported: bool,
    seccomp_filter: bool,
    seccomp_profile_default: bool,
    seccomp_profile_strict: bool,
    seccomp_profile_renderer: bool,
    root_confinement: bool,
    namespaces_user: bool,
    namespaces_mount: bool,
    namespaces_net: bool,
    namespaces_pid: bool,
}

fn namespaces_json(p: &ProbeFields) -> String {
    format!(
        "{{\"user\": {}, \"mount\": {}, \"net\": {}, \"pid\": {}}}",
        p.namespaces_user, p.namespaces_mount, p.namespaces_net, p.namespaces_pid
    )
}

fn seccomp_profiles_json(p: &ProbeFields) -> String {
    format!(
        "{{\"default\": {}, \"strict\": {}, \"renderer\": {}}}",
        p.seccomp_profile_default, p.seccomp_profile_strict, p.seccomp_profile_renderer
    )
}

fn seccomp_profile_supported(p: &ProbeFields, profile: SeccompProfile) -> bool {
    match profile {
        SeccompProfile::Default => p.seccomp_profile_default,
        SeccompProfile::Strict => p.seccomp_profile_strict,
        SeccompProfile::Renderer => p.seccomp_profile_renderer,
    }
}

fn delimiter_quote(s: &str) -> String {
    format!("\"{}\"", json_escape(s))
}

fn helper_capabilities_json(
    p: &ProbeFields,
    seccomp: bool,
    selected_profile: SeccompProfile,
) -> String {
    format!(
        "{{\"namespaces\": {}, \"rlimits\": true, \"cwd\": true, \"envSanitize\": true, \"rlimitNofile\": true, \"rlimitNproc\": true, \"maxMemory\": true, \"supervisorOptions\": true, \"seccomp\": {}, \"seccompProfile\": {}, \"seccompProfiles\": {}, \"noNewPrivs\": {}, \"denyGpu\": true, \"gpuDevicePolicy\": true, \"gpuMountHide\": {}, \"denyNet\": true, \"rootConfinement\": {}, \"requireIsolation\": true, \"hidePath\": {}, \"appliedNamespacesReporting\": true, \"workerOptions\": [{}]}}",
        namespaces_json(p),
        seccomp,
        delimiter_quote(selected_profile.as_str()),
        seccomp_profiles_json(p),
        p.no_new_privs,
        p.namespaces_mount,
        p.root_confinement,
        p.namespaces_mount,
        [
            "--unshare-net",
            "--unshare-mount",
            "--unshare-user",
            "--ro-path",
            "--rw-path",
            "--ro-bind",
            "--bind",
            "--no-new-privs",
            "--deny-gpu",
            "--deny-net",
            "--seccomp-profile",
            "--strict-seccomp",
            "--root",
            "--require-isolation",
            "--hide-path",
            "--rlimit-nofile",
            "--rlimit-nproc",
            "--max-memory-mb",
            "--cwd",
        ]
        .iter()
        .map(|s| delimiter_quote(s))
        .collect::<Vec<_>>()
        .join(", ")
    )
}

fn probe_json(selected_profile: SeccompProfile) -> String {
    let p = probe();
    let seccomp = p.seccomp_supported && p.seccomp_filter;
    let ok = p.no_new_privs || p.seccomp_filter;
    let ns = namespaces_json(&p);
    let caps = helper_capabilities_json(&p, seccomp, selected_profile);
    let selected_supported = seccomp_profile_supported(&p, selected_profile);
    format!(
        "{{\n  \"helper\": \"sandbox_helper\",\n  \"helper_version\": \"{}\",\n  \"arch\": \"{}\",\n  \"arch_supported\": {},\n  \"kernel\": \"{}\",\n  \"kernel_version\": \"{}\",\n  \"rust_version\": \"{}\",\n  \"no_new_privs\": {},\n  \"seccomp_available\": {},\n  \"seccomp_filter_installable\": {},\n  \"seccomp\": {},\n  \"seccomp_profiles\": {},\n  \"seccomp_profile\": \"{}\",\n  \"seccomp_profile_supported\": {},\n  \"deny_net\": true,\n  \"root_confinement\": {},\n  \"require_isolation\": true,\n  \"deny_gpu\": true,\n  \"gpu_isolation\": {{\"policy\": true, \"mount_hide\": {}, \"seccomp_path_filter\": false}},\n  \"namespaces\": {},\n  \"namespaces_detail\": {},\n  \"namespaces_user\": {},\n  \"rlimits\": true,\n  \"helper_capabilities\": {},\n  \"supervisor\": true,\n  \"protocol_version\": {},\n  \"supervisor_protocol\": {},\n  \"max_message_bytes\": {},\n  \"ok\": {}\n}}",
        json_escape(&p.helper_version),
        json_escape(&p.arch),
        arch_supported(),
        json_escape(&p.kernel),
        json_escape(&p.kernel_version),
        json_escape(&p.rust_version),
        p.no_new_privs,
        p.seccomp_supported,
        p.seccomp_filter,
        seccomp,
        seccomp_profiles_json(&p),
        selected_profile.as_str(),
        selected_supported,
        p.root_confinement,
        p.namespaces_mount,
        ns,
        ns,
        p.namespaces_user,
        caps,
        SUPERVISOR_PROTOCOL_VERSION,
        SUPERVISOR_PROTOCOL_VERSION,
        MAX_MESSAGE_BYTES,
        ok,
    )
}

fn probe_human(selected_profile: SeccompProfile) -> String {
    let p = probe();
    let seccomp = p.seccomp_supported && p.seccomp_filter;
    format!(
        "helper=sandbox_helper version={}\narch={} (supported={})\nkernel={}\nrustc={}\nno_new_privs={}\nseccomp_available={}\nseccomp_filter_installable={}\nseccomp={}\nseccomp_profile={}\nseccomp_profiles=default:{} strict:{} renderer:{}\nroot_confinement={}\nnamespaces_user={}\nnamespaces_mount={}\nnamespaces_net={}\nnamespaces_pid={}\nrlimits=true\nsupervisor=true\ndeny_gpu=true\ngpu_mount_hide={}\nprotocol_version={}",
        p.helper_version,
        p.arch,
        arch_supported(),
        p.kernel,
        p.rust_version,
        p.no_new_privs,
        p.seccomp_supported,
        p.seccomp_filter,
        seccomp,
        selected_profile.as_str(),
        p.seccomp_profile_default,
        p.seccomp_profile_strict,
        p.seccomp_profile_renderer,
        p.root_confinement,
        p.namespaces_user,
        p.namespaces_mount,
        p.namespaces_net,
        p.namespaces_pid,
        p.namespaces_mount,
        SUPERVISOR_PROTOCOL_VERSION,
    )
}

fn self_test_json(report: &SelfTestReport) -> String {
    let strict_ok = report.seccomp_profile == "default"
        || report.denied_strict_eperm;
    let ok = report.no_new_privs
        && (!report.seccomp_installed
            || (report.allowed_getpid && report.denied_ptrace_eperm && strict_ok));
    format!(
        "{{\n  \"helper\": \"sandbox_helper\",\n  \"arch\": \"{}\",\n  \"kernel\": \"{}\",\n  \"seccomp_profile\": \"{}\",\n  \"no_new_privs\": {},\n  \"no_new_privs_errno\": {},\n  \"seccomp_supported\": {},\n  \"seccomp_installed\": {},\n  \"seccomp_errno\": {},\n  \"seccomp\": {},\n  \"allowed_getpid\": {},\n  \"denied_ptrace_eperm\": {},\n  \"denied_errno\": {},\n  \"denied_strict_syscall\": \"{}\",\n  \"denied_strict_eperm\": {},\n  \"denied_strict_errno\": {},\n  \"ok\": {}\n}}",
        json_escape(target_arch_name()),
        json_escape(&kernel_release()),
        json_escape(&report.seccomp_profile),
        report.no_new_privs,
        report.no_new_privs_errno,
        report.seccomp_supported,
        report.seccomp_installed,
        report.seccomp_errno,
        report.seccomp_installed,
        report.allowed_getpid,
        report.denied_ptrace_eperm,
        report.denied_errno,
        json_escape(&report.denied_strict_syscall),
        report.denied_strict_eperm,
        report.denied_strict_errno,
        ok,
    )
}

fn self_test_human(report: &SelfTestReport) -> String {
    let seccomp_line = if report.seccomp_installed {
        format!(
            "seccomp_installed=true allowed_getpid={} denied_ptrace_eperm={} denied_strict_eperm={}",
            report.allowed_getpid, report.denied_ptrace_eperm, report.denied_strict_eperm
        )
    } else {
        format!(
            "seccomp_installed=false (errno={}; kernel/container/PRoot blocked filter install) seccomp_supported={}",
            report.seccomp_errno, report.seccomp_supported
        )
    };
    format!(
        "arch={}\nkernel={}\nseccomp_profile={}\nno_new_privs={} (errno={})\n{}\nallowed_getpid={}",
        target_arch_name(),
        kernel_release(),
        report.seccomp_profile,
        report.no_new_privs,
        report.no_new_privs_errno,
        seccomp_line,
        report.allowed_getpid,
    )
}

struct SandboxApplication {
    no_new_privs: bool,
    seccomp_installed: bool,
    #[allow(dead_code)]
    seccomp_errno: i32,
}

/// Applies `no_new_privs` + the selected seccomp profile in the current
/// process. Warnings go to stderr so stdout remains clean for JSON-line IPC
/// workers. Explicit strict/renderer profiles and `--require-isolation` fail
/// closed if the filter cannot be installed; the default profile preserves the
/// historical warn-and-continue behavior unless `SANDBOX_REQUIRE_SECCOMP=1`.
fn apply_sandbox_or_exit(
    profile: SeccompProfile,
    deny_net: bool,
    deny_mount_extras: bool,
    require_isolation: bool,
) -> SandboxApplication {
    match set_no_new_privs() {
        Ok(()) => {}
        Err(errno) => {
            eprintln!("sandbox_helper: PR_SET_NO_NEW_PRIVS failed: errno={errno}");
            process::exit(1);
        }
    }

    let env_require = env::var("SANDBOX_REQUIRE_SECCOMP")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);
    let require_seccomp =
        env_require || require_isolation || profile != SeccompProfile::Default;
    let mut out = SandboxApplication {
        no_new_privs: true,
        seccomp_installed: false,
        seccomp_errno: 0,
    };
    if !arch_supported() {
        if require_seccomp {
            eprintln!(
                "sandbox_helper: seccomp filter unsupported on arch {}",
                target_arch_name()
            );
            process::exit(1);
        }
        eprintln!(
            "sandbox_helper: warning: seccomp filter unsupported on arch {}; continuing with no_new_privs only",
            target_arch_name()
        );
    } else {
        match install_seccomp_filter(profile, deny_net, deny_mount_extras) {
            Ok(()) => {
                out.seccomp_installed = true;
            }
            Err(errno) => {
                out.seccomp_errno = errno;
                if require_seccomp {
                    eprintln!(
                        "sandbox_helper: PR_SET_SECCOMP (profile={}) failed: errno={errno}",
                        profile.as_str()
                    );
                    process::exit(1);
                }
                eprintln!(
                    "sandbox_helper: warning: seccomp filter not installed (errno={errno}); continuing with no_new_privs only"
                );
            }
        }
    }
    out
}

#[derive(Clone, Debug)]
struct OptionError {
    code: &'static str,
    message: String,
}

impl OptionError {
    fn invalid(message: impl Into<String>) -> Self {
        OptionError {
            code: "invalid_options",
            message: message.into(),
        }
    }
    fn denied(message: impl Into<String>) -> Self {
        OptionError {
            code: "denied_option",
            message: message.into(),
        }
    }
}

#[derive(Clone, Debug)]
struct WorkerOptions {
    unshare_net: bool,
    unshare_mount: bool,
    unshare_user: bool,
    ro_paths: Vec<String>,
    rw_paths: Vec<String>,
    hide_paths: Vec<String>,
    no_new_privs: bool,
    rlimit_nofile: Option<u64>,
    rlimit_nproc: Option<u64>,
    max_memory_mb: Option<u64>,
    cwd: Option<String>,
    deny_gpu: bool,
    deny_net: bool,
    seccomp_profile: Option<SeccompProfile>,
    root: Option<String>,
    require_isolation: bool,
}

impl Default for WorkerOptions {
    fn default() -> Self {
        WorkerOptions {
            unshare_net: false,
            unshare_mount: false,
            unshare_user: false,
            ro_paths: Vec::new(),
            rw_paths: Vec::new(),
            hide_paths: Vec::new(),
            no_new_privs: true,
            rlimit_nofile: None,
            rlimit_nproc: None,
            max_memory_mb: None,
            cwd: None,
            deny_gpu: false,
            deny_net: false,
            seccomp_profile: None,
            root: None,
            require_isolation: false,
        }
    }
}

fn path_is_safe_absolute(value: &str) -> bool {
    if value.is_empty() || !value.starts_with('/') {
        return false;
    }
    if value.chars().any(|c| c.is_control() || c == '\0') {
        return false;
    }
    value
        .split('/')
        .all(|segment| segment != "..")
}

fn normalize_abs_path(value: &str) -> String {
    let segments: Vec<&str> = value
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    if segments.is_empty() {
        "/".to_string()
    } else {
        format!("/{}", segments.join("/"))
    }
}

fn path_within_root(path: &str, root: &str) -> bool {
    let p = normalize_abs_path(path);
    let r = normalize_abs_path(root);
    r == "/" || p == r || p.starts_with(&format!("{r}/"))
}

impl WorkerOptions {
    fn effective_seccomp_profile(&self) -> SeccompProfile {
        self.seccomp_profile.unwrap_or(SeccompProfile::Default)
    }

    fn effective_deny_net(&self) -> bool {
        self.deny_net
            || self.unshare_net
            || self.effective_seccomp_profile() == SeccompProfile::Renderer
    }

    fn deny_mount_extras(&self) -> bool {
        self.effective_seccomp_profile() != SeccompProfile::Default
            || self.unshare_mount
            || self.root.is_some()
    }

    fn validate(&self) -> Result<(), OptionError> {
        if self.ro_paths.len() > MAX_OPTION_PATHS {
            return Err(OptionError::invalid(format!(
                "too many --ro-path entries (max {MAX_OPTION_PATHS})"
            )));
        }
        if self.rw_paths.len() > MAX_OPTION_PATHS {
            return Err(OptionError::invalid(format!(
                "too many --rw-path entries (max {MAX_OPTION_PATHS})"
            )));
        }
        if self.hide_paths.len() > MAX_OPTION_PATHS {
            return Err(OptionError::invalid(format!(
                "too many --hide-path entries (max {MAX_OPTION_PATHS})"
            )));
        }
        for path in self
            .ro_paths
            .iter()
            .chain(self.rw_paths.iter())
            .chain(self.hide_paths.iter())
        {
            if !path_is_safe_absolute(path) {
                return Err(OptionError::invalid(format!(
                    "path must be absolute without '..' or control chars: {path}"
                )));
            }
        }
        for ro in &self.ro_paths {
            let ro_norm = normalize_abs_path(ro);
            if self
                .rw_paths
                .iter()
                .any(|rw| normalize_abs_path(rw) == ro_norm)
            {
                return Err(OptionError::invalid(format!(
                    "path listed as both --ro-path and --rw-path: {ro}"
                )));
            }
        }
        if let Some(nofile) = self.rlimit_nofile {
            if nofile < 1 || nofile > MAX_RLIMIT_VALUE {
                return Err(OptionError::invalid(format!(
                    "rlimit-nofile must be 1..{MAX_RLIMIT_VALUE}"
                )));
            }
        }
        if let Some(nproc) = self.rlimit_nproc {
            if nproc < 1 || nproc > MAX_RLIMIT_VALUE {
                return Err(OptionError::invalid(format!(
                    "rlimit-nproc must be 1..{MAX_RLIMIT_VALUE}"
                )));
            }
        }
        if let Some(mb) = self.max_memory_mb {
            if mb < 1 || mb > MAX_MEMORY_MB {
                return Err(OptionError::invalid(format!(
                    "max-memory-mb must be 1..{MAX_MEMORY_MB}"
                )));
            }
        }
        if let Some(root) = &self.root {
            if !path_is_safe_absolute(root) {
                return Err(OptionError::invalid(format!(
                    "--root must be an absolute path without '..' or control chars: {root}"
                )));
            }
        }
        if let Some(cwd) = &self.cwd {
            if !path_is_safe_absolute(cwd) {
                return Err(OptionError::invalid(format!(
                    "cwd must be an absolute path without '..' or control chars: {cwd}"
                )));
            }
            if let Some(root) = &self.root {
                if !path_within_root(cwd, root) {
                    return Err(OptionError::invalid(format!(
                        "cwd {cwd} must be within --root {root}"
                    )));
                }
            }
        }
        if !self.no_new_privs {
            return Err(OptionError::denied(
                "noNewPrivs cannot be disabled by worker options",
            ));
        }
        Ok(())
    }

    fn merge(&self, over: &WorkerOptions) -> WorkerOptions {
        let mut ro = self.ro_paths.clone();
        ro.extend(over.ro_paths.iter().cloned());
        let mut rw = self.rw_paths.clone();
        rw.extend(over.rw_paths.iter().cloned());
        let mut hide = self.hide_paths.clone();
        hide.extend(over.hide_paths.iter().cloned());
        WorkerOptions {
            unshare_net: self.unshare_net || over.unshare_net,
            unshare_mount: self.unshare_mount || over.unshare_mount,
            unshare_user: self.unshare_user || over.unshare_user,
            ro_paths: ro,
            rw_paths: rw,
            hide_paths: hide,
            no_new_privs: self.no_new_privs && over.no_new_privs,
            rlimit_nofile: over.rlimit_nofile.or(self.rlimit_nofile),
            rlimit_nproc: over.rlimit_nproc.or(self.rlimit_nproc),
            max_memory_mb: over.max_memory_mb.or(self.max_memory_mb),
            cwd: over.cwd.clone().or_else(|| self.cwd.clone()),
            deny_gpu: self.deny_gpu || over.deny_gpu,
            deny_net: self.deny_net || over.deny_net,
            seccomp_profile: over.seccomp_profile.or(self.seccomp_profile),
            root: over.root.clone().or_else(|| self.root.clone()),
            require_isolation: self.require_isolation || over.require_isolation,
        }
    }

    fn to_cli_args(&self) -> Vec<String> {
        let mut args = Vec::new();
        if self.unshare_net {
            args.push("--unshare-net".to_string());
        }
        if self.unshare_mount {
            args.push("--unshare-mount".to_string());
        }
        if self.unshare_user {
            args.push("--unshare-user".to_string());
        }
        if self.no_new_privs {
            args.push("--no-new-privs".to_string());
        }
        if self.deny_gpu {
            args.push("--deny-gpu".to_string());
        }
        if self.deny_net {
            args.push("--deny-net".to_string());
        }
        if let Some(profile) = self.seccomp_profile {
            args.push("--seccomp-profile".to_string());
            args.push(profile.as_str().to_string());
        }
        if let Some(root) = &self.root {
            args.push("--root".to_string());
            args.push(root.clone());
        }
        if self.require_isolation {
            args.push("--require-isolation".to_string());
        }
        for p in &self.ro_paths {
            args.push("--ro-path".to_string());
            args.push(p.clone());
        }
        for p in &self.rw_paths {
            args.push("--rw-path".to_string());
            args.push(p.clone());
        }
        for p in &self.hide_paths {
            args.push("--hide-path".to_string());
            args.push(p.clone());
        }
        if let Some(v) = self.rlimit_nofile {
            args.push("--rlimit-nofile".to_string());
            args.push(v.to_string());
        }
        if let Some(v) = self.rlimit_nproc {
            args.push("--rlimit-nproc".to_string());
            args.push(v.to_string());
        }
        if let Some(v) = self.max_memory_mb {
            args.push("--max-memory-mb".to_string());
            args.push(v.to_string());
        }
        if let Some(cwd) = &self.cwd {
            args.push("--cwd".to_string());
            args.push(cwd.clone());
        }
        args
    }

    fn to_json(&self) -> String {
        let list = |items: &[String]| {
            items
                .iter()
                .map(|s| delimiter_quote(s))
                .collect::<Vec<_>>()
                .join(", ")
        };
        let opt = |v: Option<u64>| match v {
            Some(n) => n.to_string(),
            None => "null".to_string(),
        };
        format!(
            "{{\"unshareNet\": {}, \"unshareMount\": {}, \"unshareUser\": {}, \"roPaths\": [{}], \"rwPaths\": [{}], \"hidePaths\": [{}], \"noNewPrivs\": {}, \"denyGpu\": {}, \"denyNet\": {}, \"seccompProfile\": {}, \"root\": {}, \"requireIsolation\": {}, \"rlimitNofile\": {}, \"rlimitNproc\": {}, \"maxMemoryMb\": {}, \"cwd\": {}}}",
            self.unshare_net,
            self.unshare_mount,
            self.unshare_user,
            list(&self.ro_paths),
            list(&self.rw_paths),
            list(&self.hide_paths),
            self.no_new_privs,
            self.deny_gpu,
            self.deny_net,
            delimiter_quote(self.effective_seccomp_profile().as_str()),
            match &self.root {
                Some(r) => delimiter_quote(r),
                None => "null".to_string(),
            },
            self.require_isolation,
            opt(self.rlimit_nofile),
            opt(self.rlimit_nproc),
            opt(self.max_memory_mb),
            match &self.cwd {
                Some(c) => delimiter_quote(c),
                None => "null".to_string(),
            },
        )
    }
}

fn json_u64_field(value: &JsonValue, field: &str, max: u64) -> Result<u64, OptionError> {
    match value {
        JsonValue::Number(n) if n.is_finite() && *n >= 1.0 && *n <= max as f64 && n.fract() == 0.0 => {
            Ok(*n as u64)
        }
        _ => Err(OptionError::invalid(format!(
            "{field} must be an integer between 1 and {max}"
        ))),
    }
}

fn json_bool_field(value: &JsonValue, field: &str) -> Result<bool, OptionError> {
    match value {
        JsonValue::Bool(b) => Ok(*b),
        _ => Err(OptionError::invalid(format!("{field} must be a boolean"))),
    }
}

fn json_path_array(value: &JsonValue, field: &str) -> Result<Vec<String>, OptionError> {
    let items = match value {
        JsonValue::Array(items) => items,
        _ => {
            return Err(OptionError::invalid(format!(
                "{field} must be an array of absolute paths"
            )))
        }
    };
    if items.len() > MAX_OPTION_PATHS {
        return Err(OptionError::invalid(format!(
            "{field} has too many entries (max {MAX_OPTION_PATHS})"
        )));
    }
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let s = item
            .as_str()
            .ok_or_else(|| OptionError::invalid(format!("{field} entries must be strings")))?;
        if !path_is_safe_absolute(s) {
            return Err(OptionError::invalid(format!(
                "{field} entry must be an absolute path without '..' or control chars: {s}"
            )));
        }
        out.push(s.to_string());
    }
    Ok(out)
}

fn parse_options_json_value(value: &JsonValue) -> Result<WorkerOptions, OptionError> {
    let obj = value
        .as_object()
        .ok_or_else(|| OptionError::invalid("worker options must be a JSON object"))?;
    let mut opts = WorkerOptions::default();
    for (key, val) in obj {
        match key.as_str() {
            "unshareNet" | "unshare_net" => {
                opts.unshare_net = json_bool_field(val, key)?;
            }
            "unshareMount" | "unshare_mount" => {
                opts.unshare_mount = json_bool_field(val, key)?;
            }
            "unshareUser" | "unshare_user" => {
                opts.unshare_user = json_bool_field(val, key)?;
            }
            "roPaths" | "ro_paths" => {
                opts.ro_paths.extend(json_path_array(val, key)?);
            }
            "rwPaths" | "rw_paths" => {
                opts.rw_paths.extend(json_path_array(val, key)?);
            }
            "hidePaths" | "hide_paths" => {
                opts.hide_paths.extend(json_path_array(val, key)?);
            }
            "noNewPrivs" | "no_new_privs" => {
                let enabled = json_bool_field(val, key)?;
                if !enabled {
                    return Err(OptionError::denied(
                        "noNewPrivs cannot be disabled by worker options",
                    ));
                }
                opts.no_new_privs = true;
            }
            "denyGpu" | "deny_gpu" => {
                opts.deny_gpu = json_bool_field(val, key)?;
            }
            "denyNet" | "deny_net" => {
                opts.deny_net = json_bool_field(val, key)?;
            }
            "requireIsolation" | "require_isolation" => {
                opts.require_isolation = json_bool_field(val, key)?;
            }
            "seccompProfile" | "seccomp_profile" => match val {
                JsonValue::Null => {}
                JsonValue::String(s) => {
                    let profile = SeccompProfile::parse(s).ok_or_else(|| {
                        OptionError::invalid(
                            "seccompProfile must be \"default\", \"strict\" or \"renderer\"",
                        )
                    })?;
                    opts.seccomp_profile = Some(profile);
                }
                _ => {
                    return Err(OptionError::invalid(
                        "seccompProfile must be \"default\", \"strict\" or \"renderer\"",
                    ))
                }
            },
            "strictSeccomp" | "strict_seccomp" => {
                if json_bool_field(val, key)? {
                    opts.seccomp_profile = Some(SeccompProfile::Strict);
                }
            }
            "root" => match val {
                JsonValue::Null => {}
                JsonValue::String(s) if path_is_safe_absolute(s) => {
                    opts.root = Some(s.clone());
                }
                _ => {
                    return Err(OptionError::invalid(
                        "root must be an absolute path without '..' or control chars",
                    ))
                }
            },
            "rlimitNofile" | "rlimit_nofile" => {
                if !matches!(val, JsonValue::Null) {
                    opts.rlimit_nofile =
                        Some(json_u64_field(val, key, MAX_RLIMIT_VALUE)?);
                }
            }
            "rlimitNproc" | "rlimit_nproc" => {
                if !matches!(val, JsonValue::Null) {
                    opts.rlimit_nproc =
                        Some(json_u64_field(val, key, MAX_RLIMIT_VALUE)?);
                }
            }
            "maxMemoryMb" | "max_memory_mb" => {
                if !matches!(val, JsonValue::Null) {
                    opts.max_memory_mb =
                        Some(json_u64_field(val, key, MAX_MEMORY_MB)?);
                }
            }
            "cwd" => match val {
                JsonValue::Null => {}
                JsonValue::String(s) if path_is_safe_absolute(s) => {
                    opts.cwd = Some(s.clone());
                }
                _ => {
                    return Err(OptionError::invalid(
                        "cwd must be an absolute path without '..' or control chars",
                    ))
                }
            },
            "netMode" => {
                let mode = val.as_str().ok_or_else(|| {
                    OptionError::invalid("netMode must be \"isolated\" or \"host\"")
                })?;
                match mode {
                    "isolated" => opts.unshare_net = true,
                    "host" => opts.unshare_net = false,
                    _ => {
                        return Err(OptionError::invalid(
                            "netMode must be \"isolated\" or \"host\"",
                        ))
                    }
                }
            }
            other => {
                return Err(OptionError::invalid(format!(
                    "unknown worker option: {other}"
                )))
            }
        }
    }
    opts.validate()?;
    Ok(opts)
}

fn parse_options_json_str(raw: &str) -> Result<WorkerOptions, OptionError> {
    let value = parse_json(raw)
        .map_err(|e| OptionError::invalid(format!("invalid worker options JSON: {e}")))?;
    parse_options_json_value(&value)
}

/// Supervisor-launched workers may carry a helper-internal option header:
/// `["--worker-options", "<json>", "--", ...actualCommand]`. This lets the
/// Dart supervisor propagate resource options without protocol changes.
fn extract_embedded_options(
    command: Vec<String>,
) -> Result<(Vec<String>, WorkerOptions), OptionError> {
    if command.first().map(|s| s.as_str()) != Some("--worker-options") {
        return Ok((command, WorkerOptions::default()));
    }
    if command.len() < 3 {
        return Err(OptionError::invalid(
            "--worker-options requires a JSON string and a command",
        ));
    }
    let opts = parse_options_json_str(&command[1])?;
    let mut rest = command[2..].to_vec();
    if rest.first().map(|s| s.as_str()) == Some("--") {
        rest.remove(0);
    }
    if rest.is_empty() {
        return Err(OptionError::invalid(
            "--worker-options header missing actual command",
        ));
    }
    Ok((rest, opts))
}

/// Parses one optional resource flag at args[*i]. Returns Ok(true) when
/// consumed. Value flags accept both `--flag VALUE` and `--flag=VALUE`.
fn parse_option_flag(
    args: &[String],
    i: &mut usize,
    opts: &mut WorkerOptions,
) -> Result<bool, OptionError> {
    let arg = &args[*i];
    let (name, inline) = match arg.split_once('=') {
        Some((n, v)) => (n, Some(v)),
        None => (arg.as_str(), None),
    };
    let read_value = |flag: &str, index: &mut usize, inline_val: Option<&str>| -> Result<String, OptionError> {
        if let Some(v) = inline_val {
            *index += 1;
            return Ok(v.to_string());
        }
        if *index + 1 >= args.len() {
            return Err(OptionError::invalid(format!(
                "{flag} requires a value"
            )));
        }
        let v = args[*index + 1].clone();
        *index += 2;
        Ok(v)
    };
    match name {
        "--unshare-net" => {
            if inline.is_some() {
                return Err(OptionError::invalid("--unshare-net takes no value"));
            }
            opts.unshare_net = true;
            *i += 1;
        }
        "--unshare-mount" => {
            if inline.is_some() {
                return Err(OptionError::invalid("--unshare-mount takes no value"));
            }
            opts.unshare_mount = true;
            *i += 1;
        }
        "--unshare-user" => {
            if inline.is_some() {
                return Err(OptionError::invalid("--unshare-user takes no value"));
            }
            opts.unshare_user = true;
            *i += 1;
        }
        "--no-new-privs" => {
            if inline.is_some() {
                return Err(OptionError::invalid("--no-new-privs takes no value"));
            }
            opts.no_new_privs = true;
            *i += 1;
        }
        "--deny-gpu" => {
            if inline.is_some() {
                return Err(OptionError::invalid("--deny-gpu takes no value"));
            }
            opts.deny_gpu = true;
            *i += 1;
        }
        "--deny-net" => {
            if inline.is_some() {
                return Err(OptionError::invalid("--deny-net takes no value"));
            }
            opts.deny_net = true;
            *i += 1;
        }
        "--require-isolation" => {
            if inline.is_some() {
                return Err(OptionError::invalid(
                    "--require-isolation takes no value",
                ));
            }
            opts.require_isolation = true;
            *i += 1;
        }
        "--strict-seccomp" => {
            if inline.is_some() {
                return Err(OptionError::invalid(
                    "--strict-seccomp takes no value",
                ));
            }
            opts.seccomp_profile = Some(SeccompProfile::Strict);
            *i += 1;
        }
        "--seccomp-profile" => {
            let v = read_value("--seccomp-profile", i, inline)?;
            let profile = SeccompProfile::parse(&v).ok_or_else(|| {
                OptionError::invalid(format!(
                    "--seccomp-profile must be default|strict|renderer: {v}"
                ))
            })?;
            opts.seccomp_profile = Some(profile);
        }
        "--root" => {
            let v = read_value("--root", i, inline)?;
            if !path_is_safe_absolute(&v) {
                return Err(OptionError::invalid(format!(
                    "--root must be an absolute path without '..': {v}"
                )));
            }
            opts.root = Some(v);
        }
        "--hide-path" => {
            let v = read_value("--hide-path", i, inline)?;
            if !path_is_safe_absolute(&v) {
                return Err(OptionError::invalid(format!(
                    "--hide-path must be an absolute path without '..': {v}"
                )));
            }
            opts.hide_paths.push(v);
        }
        "--ro-path" | "--ro-bind" | "--bind-ro" => {
            let v = read_value(name, i, inline)?;
            if !path_is_safe_absolute(&v) {
                return Err(OptionError::invalid(format!(
                    "{name} must be an absolute path without '..': {v}"
                )));
            }
            opts.ro_paths.push(v);
        }
        "--rw-path" | "--bind" => {
            let v = read_value(name, i, inline)?;
            if !path_is_safe_absolute(&v) {
                return Err(OptionError::invalid(format!(
                    "{name} must be an absolute path without '..': {v}"
                )));
            }
            opts.rw_paths.push(v);
        }
        "--rlimit-nofile" => {
            let v = read_value("--rlimit-nofile", i, inline)?;
            let n = v.parse::<u64>().map_err(|_| {
                OptionError::invalid(format!("invalid --rlimit-nofile value: {v}"))
            })?;
            opts.rlimit_nofile = Some(n);
        }
        "--rlimit-nproc" => {
            let v = read_value("--rlimit-nproc", i, inline)?;
            let n = v
                .parse::<u64>()
                .map_err(|_| OptionError::invalid(format!("invalid --rlimit-nproc value: {v}")))?;
            opts.rlimit_nproc = Some(n);
        }
        "--max-memory-mb" => {
            let v = read_value("--max-memory-mb", i, inline)?;
            let n = v
                .parse::<u64>()
                .map_err(|_| OptionError::invalid(format!("invalid --max-memory-mb value: {v}")))?;
            opts.max_memory_mb = Some(n);
        }
        "--cwd" => {
            let v = read_value("--cwd", i, inline)?;
            if !path_is_safe_absolute(&v) {
                return Err(OptionError::invalid(format!(
                    "--cwd must be an absolute path without '..': {v}"
                )));
            }
            opts.cwd = Some(v);
        }
        _ => return Ok(false),
    }
    Ok(true)
}

fn parse_worker_args(args: &[String]) -> Result<(WorkerOptions, Vec<String>), OptionError> {
    let mut opts = WorkerOptions::default();
    let mut command: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--" {
            command.extend_from_slice(&args[i + 1..]);
            break;
        }
        if arg == "--worker-options" {
            if i + 1 >= args.len() {
                return Err(OptionError::invalid("--worker-options requires JSON"));
            }
            let parsed = parse_options_json_str(&args[i + 1])?;
            opts = opts.merge(&parsed);
            i += 2;
            continue;
        }
        if let Some(rest) = arg.strip_prefix("--worker-options=") {
            let parsed = parse_options_json_str(rest)?;
            opts = opts.merge(&parsed);
            i += 1;
            continue;
        }
        match parse_option_flag(args, &mut i, &mut opts) {
            Ok(true) => continue,
            Ok(false) => {}
            Err(e) => return Err(e),
        }
        if arg.starts_with("--") {
            return Err(OptionError::invalid(format!(
                "unknown worker option: {arg}"
            )));
        }
        command.extend_from_slice(&args[i..]);
        break;
    }
    opts.validate()?;
    if command.is_empty() {
        return Err(OptionError::invalid(
            "--worker requires a command after --",
        ));
    }
    Ok((opts, command))
}

fn write_user_maps() {
    let uid = unsafe { getuid() };
    let gid = unsafe { getgid() };
    let _ = fs::write("/proc/self/setgroups", "deny\n");
    let _ = fs::write("/proc/self/uid_map", format!("0 {uid} 1\n"));
    let _ = fs::write("/proc/self/gid_map", format!("0 {gid} 1\n"));
}

extern "C" {
    fn getuid() -> u32;
    fn getgid() -> u32;
}

fn bind_mount_path(path: &str, read_only: bool) -> Result<(), String> {
    let cpath = CString::new(path).map_err(|_| "path contains NUL".to_string())?;
    let rc = unsafe {
        mount(
            cpath.as_ptr(),
            cpath.as_ptr(),
            ptr::null(),
            MS_BIND | MS_REC,
            ptr::null(),
        )
    };
    if rc != 0 {
        return Err(format!("bind mount failed (errno={})", last_errno()));
    }
    if read_only {
        let rc = unsafe {
            mount(
                ptr::null(),
                cpath.as_ptr(),
                ptr::null(),
                MS_BIND | MS_REMOUNT | MS_RDONLY | MS_REC | MS_NOSUID | MS_NODEV,
                ptr::null(),
            )
        };
        if rc != 0 {
            return Err(format!(
                "read-only remount failed (errno={})",
                last_errno()
            ));
        }
    }
    Ok(())
}

/// Best-effort GPU device hiding for `--deny-gpu`.
///
/// Seccomp BPF can only inspect syscall numbers/arguments, not path strings,
/// so denying open("/dev/dri/...") is not expressible in the deny-list.
/// When a mount namespace is active we mount an empty zero-sized tmpfs over
/// each GPU device directory (kernel-enforced for that mount namespace).
/// Returns (gpu_denied, reason) for honest worker status reporting.
fn apply_deny_gpu(mount_ns_active: bool) -> (bool, String) {
    if !mount_ns_active {
        eprintln!(
            "sandbox_helper: warning: --deny-gpu skipped device hiding (mount namespace unavailable; path-based GPU access cannot be filtered by seccomp; policy flag only)"
        );
        return (false, "mount_namespace_unavailable".to_string());
    }
    let path = "/dev/dri";
    match fs::metadata(path) {
        Ok(meta) => {
            if !meta.is_dir() {
                eprintln!(
                    "sandbox_helper: warning: --deny-gpu skipped {path} (not a directory)"
                );
                return (false, "not_a_directory".to_string());
            }
        }
        Err(_) => {
            eprintln!(
                "sandbox_helper: info: --deny-gpu: {path} not present; nothing to hide"
            );
            return (true, "absent".to_string());
        }
    }
    match mount_empty_tmpfs(path) {
        Ok(()) => (true, "tmpfs".to_string()),
        Err(err) => {
            eprintln!(
                "sandbox_helper: warning: --deny-gpu failed to hide {path}: {err}; policy flag set but device path still visible"
            );
            (false, format!("mount_failed: {err}"))
        }
    }
}

fn mount_empty_tmpfs(path: &str) -> Result<(), String> {
    let cpath = CString::new(path).map_err(|_| "path contains NUL".to_string())?;
    let source = CString::new("tmpfs").map_err(|_| "source contains NUL".to_string())?;
    let fstype = CString::new("tmpfs").map_err(|_| "fstype contains NUL".to_string())?;
    let data = CString::new("size=0,mode=000").map_err(|_| "data contains NUL".to_string())?;
    let rc = unsafe {
        mount(
            source.as_ptr(),
            cpath.as_ptr(),
            fstype.as_ptr(),
            0,
            data.as_ptr() as *const c_void,
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(format!("mount(tmpfs) failed (errno={})", last_errno()))
    }
}

fn apply_rlimit(resource: c_int, label: &str, value: u64) -> Result<(), String> {
    let lim = Rlimit {
        rlim_cur: value as c_ulong,
        rlim_max: value as c_ulong,
    };
    let rc = unsafe { setrlimit(resource, &lim as *const Rlimit) };
    if rc == 0 {
        Ok(())
    } else {
        Err(format!(
            "setrlimit({label}) failed (errno={})",
            last_errno()
        ))
    }
}

fn try_pivot_root_into(root: &str) -> Result<(), String> {
    let croot = CString::new(root).map_err(|_| "root path contains NUL".to_string())?;
    let rc = unsafe {
        mount(
            croot.as_ptr(),
            croot.as_ptr(),
            ptr::null(),
            MS_BIND | MS_REC,
            ptr::null(),
        )
    };
    if rc != 0 {
        return Err(format!(
            "bind mount of new root failed (errno={})",
            last_errno()
        ));
    }
    if unsafe { chdir(croot.as_ptr()) } != 0 {
        return Err(format!("chdir(new root) failed (errno={})", last_errno()));
    }
    let dot = CString::new(".").unwrap();
    if unsafe { pivot_root(dot.as_ptr(), dot.as_ptr()) } != 0 {
        return Err(format!("pivot_root failed (errno={})", last_errno()));
    }
    if unsafe { umount2(dot.as_ptr(), MNT_DETACH) } != 0 {
        return Err(format!(
            "umount2(old root) failed (errno={})",
            last_errno()
        ));
    }
    let slash = CString::new("/").unwrap();
    if unsafe { chdir(slash.as_ptr()) } != 0 {
        return Err(format!("chdir(/) failed (errno={})", last_errno()));
    }
    Ok(())
}

fn apply_root_confinement(root: &str, mount_ns_active: bool) -> Result<String, String> {
    match fs::metadata(root) {
        Ok(meta) if meta.is_dir() => {}
        Ok(_) => return Err(format!("--root is not a directory: {root}")),
        Err(err) => return Err(format!("--root {root} is not accessible: {err}")),
    }
    let croot = CString::new(root).map_err(|_| "root path contains NUL".to_string())?;
    if unsafe { chroot(croot.as_ptr()) } == 0 {
        let slash = CString::new("/").unwrap();
        if unsafe { chdir(slash.as_ptr()) } != 0 {
            return Err(format!(
                "chroot succeeded but chdir(/) failed (errno={})",
                last_errno()
            ));
        }
        return Ok("chroot".to_string());
    }
    let chroot_errno = last_errno();
    if mount_ns_active {
        match try_pivot_root_into(root) {
            Ok(()) => return Ok("pivot_root".to_string()),
            Err(err) => {
                return Err(format!(
                    "chroot failed (errno={chroot_errno}); {err}"
                ))
            }
        }
    }
    Err(format!("chroot {root} failed (errno={chroot_errno})"))
}

fn cwd_inside_root(cwd: &str, root: &str) -> String {
    let c = normalize_abs_path(cwd);
    let r = normalize_abs_path(root);
    if r == "/" {
        return c;
    }
    if c == r {
        return "/".to_string();
    }
    let prefix = format!("{r}/");
    match c.strip_prefix(&prefix) {
        Some(rest) => format!("/{rest}"),
        None => c,
    }
}

#[derive(Clone, Debug)]
struct AppliedIsolation {
    requested_user: bool,
    requested_mount: bool,
    requested_net: bool,
    user_namespace: bool,
    mount_namespace: bool,
    net_namespace: bool,
    ro_paths_applied: Vec<String>,
    rw_paths_applied: Vec<String>,
    hide_paths_applied: Vec<String>,
    root: Option<String>,
    root_applied: bool,
    root_method: Option<String>,
    gpu_policy: bool,
    gpu_denied: bool,
    gpu_hide_reason: String,
    seccomp_profile: String,
    seccomp_installed: bool,
    no_new_privs: bool,
    deny_net: bool,
    require_isolation: bool,
    effective_cwd: Option<String>,
    skipped: Vec<String>,
    error: Option<String>,
}

impl AppliedIsolation {
    fn new(opts: &WorkerOptions) -> Self {
        AppliedIsolation {
            requested_user: opts.unshare_user,
            requested_mount: opts.unshare_mount,
            requested_net: opts.unshare_net,
            user_namespace: false,
            mount_namespace: false,
            net_namespace: false,
            ro_paths_applied: Vec::new(),
            rw_paths_applied: Vec::new(),
            hide_paths_applied: Vec::new(),
            root: opts.root.clone(),
            root_applied: false,
            root_method: None,
            gpu_policy: opts.deny_gpu,
            gpu_denied: false,
            gpu_hide_reason: if opts.deny_gpu {
                "not_applied".to_string()
            } else {
                "not_requested".to_string()
            },
            seccomp_profile: opts.effective_seccomp_profile().as_str().to_string(),
            seccomp_installed: false,
            no_new_privs: false,
            deny_net: opts.effective_deny_net(),
            require_isolation: opts.require_isolation,
            effective_cwd: opts.cwd.clone(),
            skipped: Vec::new(),
            error: None,
        }
    }

    fn to_json(&self) -> JsonValue {
        let ns = jobj(vec![
            ("user", JsonValue::Bool(self.user_namespace)),
            ("mount", JsonValue::Bool(self.mount_namespace)),
            ("net", JsonValue::Bool(self.net_namespace)),
            ("pid", JsonValue::Bool(false)),
        ]);
        let requested_ns = jobj(vec![
            ("user", JsonValue::Bool(self.requested_user)),
            ("mount", JsonValue::Bool(self.requested_mount)),
            ("net", JsonValue::Bool(self.requested_net)),
            ("pid", JsonValue::Bool(false)),
        ]);
        let root_json = jobj(vec![
            ("path", match &self.root {
                Some(r) => json_str(r),
                None => JsonValue::Null,
            }),
            ("applied", JsonValue::Bool(self.root_applied)),
            ("method", match &self.root_method {
                Some(m) => json_str(m),
                None => JsonValue::Null,
            }),
        ]);
        jobj(vec![
            ("applied_namespaces", ns),
            ("requested_namespaces", requested_ns),
            ("roPathsApplied", json_str_array(&self.ro_paths_applied)),
            ("rwPathsApplied", json_str_array(&self.rw_paths_applied)),
            ("hiddenPathsApplied", json_str_array(&self.hide_paths_applied)),
            ("root", root_json),
            (
                "gpu",
                jobj(vec![
                    ("policy", JsonValue::Bool(self.gpu_policy)),
                    ("denied", JsonValue::Bool(self.gpu_denied)),
                    ("reason", json_str(&self.gpu_hide_reason)),
                ]),
            ),
            ("seccompProfile", json_str(&self.seccomp_profile)),
            ("seccompInstalled", JsonValue::Bool(self.seccomp_installed)),
            ("noNewPrivs", JsonValue::Bool(self.no_new_privs)),
            ("denyNet", JsonValue::Bool(self.deny_net)),
            ("requireIsolation", JsonValue::Bool(self.require_isolation)),
            ("effectiveCwd", match &self.effective_cwd {
                Some(c) => json_str(c),
                None => JsonValue::Null,
            }),
            ("skipped", json_str_array(&self.skipped)),
            ("error", match &self.error {
                Some(e) => json_str(e),
                None => JsonValue::Null,
            }),
        ])
    }
}

fn write_worker_status(applied: &AppliedIsolation) {
    if let Ok(fd_str) = env::var("SANDBOX_STATUS_FD") {
        if let Ok(fd) = fd_str.parse::<i32>() {
            use std::os::unix::io::FromRawFd;
            let mut file = unsafe { fs::File::from_raw_fd(fd) };
            let line = json_value_to_string(&applied.to_json());
            let _ = writeln!(file, "{}", line);
            let _ = file.flush();
            // Dropping `file` closes the status fd before exec.
        }
    }
}

/// Applies requested namespace/mount/root resource options before seccomp is
/// installed. Unsupported namespaces (common under PRoot/containers) are
/// reported to stderr and skipped unless `--require-isolation` was requested.
fn apply_worker_options(
    opts: &WorkerOptions,
) -> Result<AppliedIsolation, (AppliedIsolation, String)> {
    let mut applied = AppliedIsolation::new(opts);
    match apply_worker_options_inner(opts, &mut applied) {
        Ok(()) => Ok(applied),
        Err(err) => {
            applied.error = Some(err.clone());
            Err((applied, err))
        }
    }
}

fn apply_worker_options_inner(
    opts: &WorkerOptions,
    applied: &mut AppliedIsolation,
) -> Result<(), String> {
    if opts.unshare_user {
        let rc = unsafe { unshare(CLONE_NEWUSER) };
        if rc == 0 {
            applied.user_namespace = true;
            write_user_maps();
        } else {
            applied.skipped.push("user_namespace".to_string());
            eprintln!(
                "sandbox_helper: warning: --unshare-user unsupported/skipped (errno={})",
                last_errno()
            );
        }
    }

    let mut mount_ns_active = false;
    if opts.unshare_mount {
        let rc = unsafe { unshare(CLONE_NEWNS) };
        if rc == 0 {
            mount_ns_active = true;
            applied.mount_namespace = true;
            let rc = unsafe {
                mount(
                    ptr::null(),
                    b"/\0".as_ptr() as *const c_char,
                    ptr::null(),
                    MS_REC | MS_PRIVATE,
                    ptr::null(),
                )
            };
            if rc != 0 {
                applied.skipped.push("private_mounts".to_string());
                eprintln!(
                    "sandbox_helper: warning: making mounts private failed (errno={})",
                    last_errno()
                );
            }
        } else {
            applied.skipped.push("mount_namespace".to_string());
            eprintln!(
                "sandbox_helper: warning: --unshare-mount unsupported/skipped (errno={})",
                last_errno()
            );
        }
    }

    if !opts.ro_paths.is_empty() || !opts.rw_paths.is_empty() {
        if mount_ns_active {
            for path in &opts.ro_paths {
                match bind_mount_path(path, true) {
                    Ok(()) => applied.ro_paths_applied.push(path.clone()),
                    Err(err) => {
                        applied.skipped.push(format!("ro-path:{path}"));
                        eprintln!(
                            "sandbox_helper: warning: --ro-path {path} skipped: {err}"
                        );
                    }
                }
            }
            for path in &opts.rw_paths {
                match bind_mount_path(path, false) {
                    Ok(()) => applied.rw_paths_applied.push(path.clone()),
                    Err(err) => {
                        applied.skipped.push(format!("rw-path:{path}"));
                        eprintln!(
                            "sandbox_helper: warning: --rw-path {path} skipped: {err}"
                        );
                    }
                }
            }
        } else {
            for path in &opts.ro_paths {
                applied.skipped.push(format!("ro-path:{path}"));
            }
            for path in &opts.rw_paths {
                applied.skipped.push(format!("rw-path:{path}"));
            }
            eprintln!(
                "sandbox_helper: warning: --ro-path/--rw-path skipped (mount namespace unavailable)"
            );
        }
    }

    for path in &opts.hide_paths {
        if !mount_ns_active {
            applied.skipped.push(format!("hide-path:{path}"));
            eprintln!(
                "sandbox_helper: warning: --hide-path {path} skipped (mount namespace unavailable)"
            );
            continue;
        }
        match fs::metadata(path) {
            Ok(meta) if meta.is_dir() => {}
            Ok(_) => {
                applied.skipped.push(format!("hide-path:{path}"));
                eprintln!(
                    "sandbox_helper: warning: --hide-path {path} skipped (not a directory)"
                );
                continue;
            }
            Err(_) => {
                eprintln!(
                    "sandbox_helper: info: --hide-path {path} not present; nothing to hide"
                );
                applied.hide_paths_applied.push(path.clone());
                continue;
            }
        }
        match mount_empty_tmpfs(path) {
            Ok(()) => applied.hide_paths_applied.push(path.clone()),
            Err(err) => {
                applied.skipped.push(format!("hide-path:{path}"));
                eprintln!(
                    "sandbox_helper: warning: --hide-path {path} failed: {err}"
                );
            }
        }
    }

    if opts.deny_gpu {
        let (denied, reason) = apply_deny_gpu(mount_ns_active);
        applied.gpu_denied = denied;
        applied.gpu_hide_reason = reason;
        if !denied {
            applied.skipped.push("deny-gpu".to_string());
        }
    }

    if let Some(cwd) = &opts.cwd {
        match fs::metadata(cwd) {
            Ok(meta) if meta.is_dir() => {}
            Ok(_) => return Err(format!("--cwd is not a directory: {cwd}")),
            Err(err) => return Err(format!("--cwd {cwd} is not accessible: {err}")),
        }
    }

    if let Some(root) = &opts.root {
        match apply_root_confinement(root, mount_ns_active) {
            Ok(method) => {
                applied.root_applied = true;
                applied.root_method = Some(method);
                if let Some(cwd) = &opts.cwd {
                    let inside = cwd_inside_root(cwd, root);
                    match fs::metadata(&inside) {
                        Ok(meta) if meta.is_dir() => {}
                        Ok(_) => {
                            return Err(format!(
                                "--cwd {inside} inside --root is not a directory"
                            ))
                        }
                        Err(err) => {
                            return Err(format!(
                                "--cwd {inside} inside --root is not accessible: {err}"
                            ))
                        }
                    }
                    applied.effective_cwd = Some(inside);
                } else {
                    applied.effective_cwd = Some("/".to_string());
                }
            }
            Err(err) => {
                applied.root_applied = false;
                applied.root_method = None;
                applied.skipped.push("root".to_string());
                if opts.require_isolation {
                    return Err(err);
                }
                eprintln!(
                    "sandbox_helper: warning: --root {root} confinement skipped: {err}"
                );
            }
        }
    }

    if opts.unshare_net {
        let rc = unsafe { unshare(CLONE_NEWNET) };
        if rc == 0 {
            applied.net_namespace = true;
        } else {
            applied.skipped.push("net_namespace".to_string());
            eprintln!(
                "sandbox_helper: warning: --unshare-net unsupported/skipped (errno={})",
                last_errno()
            );
        }
    }

    if let Some(v) = opts.rlimit_nofile {
        apply_rlimit(RLIMIT_NOFILE, "RLIMIT_NOFILE", v)?;
    }
    if let Some(v) = opts.rlimit_nproc {
        apply_rlimit(RLIMIT_NPROC, "RLIMIT_NPROC", v)?;
    }
    if let Some(mb) = opts.max_memory_mb {
        let bytes = mb
            .checked_mul(1024 * 1024)
            .ok_or_else(|| "max-memory-mb overflows bytes".to_string())?;
        apply_rlimit(RLIMIT_AS, "RLIMIT_AS", bytes)?;
    }

    if opts.require_isolation {
        let mut missing: Vec<String> = Vec::new();
        if opts.unshare_user && !applied.user_namespace {
            missing.push("user namespace".to_string());
        }
        if opts.unshare_mount && !applied.mount_namespace {
            missing.push("mount namespace".to_string());
        }
        if opts.unshare_net && !applied.net_namespace {
            missing.push("net namespace".to_string());
        }
        if opts.root.is_some() && !applied.root_applied {
            missing.push("root confinement".to_string());
        }
        for path in &opts.ro_paths {
            if !applied.ro_paths_applied.contains(path) {
                missing.push(format!("ro-path {path}"));
            }
        }
        for path in &opts.rw_paths {
            if !applied.rw_paths_applied.contains(path) {
                missing.push(format!("rw-path {path}"));
            }
        }
        for path in &opts.hide_paths {
            if !applied.hide_paths_applied.contains(path) {
                missing.push(format!("hide-path {path}"));
            }
        }
        if opts.deny_gpu && !applied.gpu_denied {
            missing.push(format!("deny-gpu ({})", applied.gpu_hide_reason));
        }
        if !missing.is_empty() {
            return Err(format!(
                "--require-isolation: requested isolation was skipped: {}",
                missing.join(", ")
            ));
        }
    }
    Ok(())
}

fn sanitize_child_env(command: &mut Command) {
    for var in [
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "LD_AUDIT",
        "LD_DEBUG",
        "DYLD_INSERT_LIBRARIES",
        "DYLD_LIBRARY_PATH",
        "SANDBOX_TIMEOUT",
        "SANDBOX_TIMEOUT_SECS",
        "SANDBOX_REQUIRE_SECCOMP",
        "SANDBOX_SECCOMP_PROFILE",
        "SANDBOX_STATUS_FD",
        "SANDBOX_HELPER",
    ] {
        command.env_remove(var);
    }
}

fn parse_run_args(
    args: &[String],
) -> Result<(WorkerOptions, Option<Duration>, Vec<String>), OptionError> {
    let mut opts = WorkerOptions::default();
    let timeout_secs: Option<f64> = env::var("SANDBOX_TIMEOUT_SECS")
        .ok()
        .or_else(|| env::var("SANDBOX_TIMEOUT").ok())
        .and_then(|s| s.trim().parse::<f64>().ok())
        .filter(|v| *v > 0.0 && v.is_finite());
    let mut timeout = timeout_secs.map(Duration::from_secs_f64);
    if let Ok(profile) = env::var("SANDBOX_SECCOMP_PROFILE") {
        if let Some(parsed) = SeccompProfile::parse(&profile) {
            opts.seccomp_profile = Some(parsed);
        }
    }
    let mut command: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--" {
            command.extend_from_slice(&args[i + 1..]);
            break;
        }
        if arg == "--timeout" {
            if i + 1 >= args.len() {
                return Err(OptionError::invalid("--timeout requires seconds"));
            }
            match args[i + 1].parse::<f64>() {
                Ok(v) if v > 0.0 && v.is_finite() => {
                    timeout = Some(Duration::from_secs_f64(v));
                    i += 2;
                    continue;
                }
                _ => {
                    return Err(OptionError::invalid(format!(
                        "invalid --timeout value: {}",
                        args[i + 1]
                    )))
                }
            }
        }
        if let Some(rest) = arg.strip_prefix("--timeout=") {
            match rest.parse::<f64>() {
                Ok(v) if v > 0.0 && v.is_finite() => {
                    timeout = Some(Duration::from_secs_f64(v));
                    i += 1;
                    continue;
                }
                _ => {
                    return Err(OptionError::invalid(format!(
                        "invalid --timeout value: {rest}"
                    )))
                }
            }
        }
        match parse_option_flag(args, &mut i, &mut opts) {
            Ok(true) => continue,
            Ok(false) => {}
            Err(err) => return Err(err),
        }
        if arg.starts_with("--") {
            return Err(OptionError::invalid(format!(
                "unknown --run option: {arg}"
            )));
        }
        command.extend_from_slice(&args[i..]);
        break;
    }
    opts.validate()?;
    Ok((opts, timeout, command))
}

fn run_command(args: &[String]) -> ! {
    let (opts, timeout, command) = match parse_run_args(args) {
        Ok(v) => v,
        Err(err) => {
            eprintln!("sandbox_helper: {}: {}", err.code, err.message);
            process::exit(2);
        }
    };
    if command.is_empty() {
        eprintln!("sandbox_helper: --run requires a command after --");
        process::exit(2);
    }

    let applied = match apply_worker_options(&opts) {
        Ok(applied) => applied,
        Err((_applied, err)) => {
            eprintln!("sandbox_helper: {err}");
            process::exit(1);
        }
    };
    let profile = opts.effective_seccomp_profile();
    apply_sandbox_or_exit(
        profile,
        opts.effective_deny_net(),
        opts.deny_mount_extras(),
        opts.require_isolation,
    );

    let mut cmd = Command::new(&command[0]);
    cmd.args(&command[1..]);
    if let Some(cwd) = &applied.effective_cwd {
        cmd.current_dir(cwd);
    }
    sanitize_child_env(&mut cmd);
    let mut child = match cmd.spawn() {
        Ok(child) => child,
        Err(err) => {
            eprintln!("sandbox_helper: failed to spawn {}: {err}", command[0]);
            process::exit(127);
        }
    };

    let exit_code = match timeout {
        Some(limit) => {
            let deadline = Instant::now() + limit;
            loop {
                match child.try_wait() {
                    Ok(Some(status)) => break exit_status_code(status),
                    Ok(None) => {
                        if Instant::now() >= deadline {
                            let _ = child.kill();
                            let _ = child.wait();
                            eprintln!(
                                "sandbox_helper: command timed out after {:.3}s",
                                limit.as_secs_f64()
                            );
                            process::exit(124);
                        }
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(err) => {
                        eprintln!("sandbox_helper: wait failed: {err}");
                        process::exit(1);
                    }
                }
            }
        }
        None => match child.wait() {
            Ok(status) => exit_status_code(status),
            Err(err) => {
                eprintln!("sandbox_helper: wait failed: {err}");
                process::exit(1);
            }
        },
    };
    process::exit(exit_code);
}

fn exit_status_code(status: process::ExitStatus) -> i32 {
    if let Some(code) = status.code() {
        return code;
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(sig) = status.signal() {
            return 128 + sig;
        }
    }
    1
}

// ---------------------------------------------------------------------------
// Minimal JSON parser / serializer (std-only, for supervisor IPC validation)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
enum JsonValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(Vec<(String, JsonValue)>),
}

impl JsonValue {
    fn as_str(&self) -> Option<&str> {
        match self {
            JsonValue::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    fn as_object(&self) -> Option<&[(String, JsonValue)]> {
        match self {
            JsonValue::Object(pairs) => Some(pairs.as_slice()),
            _ => None,
        }
    }

    fn get(&self, key: &str) -> Option<&JsonValue> {
        self.as_object().and_then(|obj| obj_get(obj, key))
    }
}

fn obj_get<'a>(obj: &'a [(String, JsonValue)], key: &str) -> Option<&'a JsonValue> {
    obj.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

fn parse_json(input: &str) -> Result<JsonValue, String> {
    let mut parser = JsonParser {
        bytes: input.as_bytes(),
        pos: 0,
    };
    parser.skip_ws();
    let value = parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err("trailing characters after JSON value".to_string());
    }
    Ok(value)
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn next(&mut self) -> Option<u8> {
        let b = self.peek()?;
        self.pos += 1;
        Some(b)
    }

    fn parse_value(&mut self, depth: usize) -> Result<JsonValue, String> {
        if depth > MAX_JSON_DEPTH {
            return Err("JSON nesting depth exceeded".to_string());
        }
        self.skip_ws();
        match self.peek() {
            Some(b'{') => self.parse_object(depth),
            Some(b'[') => self.parse_array(depth),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b't') => {
                self.expect_literal(b"true")?;
                Ok(JsonValue::Bool(true))
            }
            Some(b'f') => {
                self.expect_literal(b"false")?;
                Ok(JsonValue::Bool(false))
            }
            Some(b'n') => {
                self.expect_literal(b"null")?;
                Ok(JsonValue::Null)
            }
            Some(b'-') | Some(b'0'..=b'9') => self.parse_number().map(JsonValue::Number),
            Some(_) => Err("unexpected character in JSON value".to_string()),
            None => Err("unexpected end of JSON input".to_string()),
        }
    }

    fn expect_literal(&mut self, literal: &[u8]) -> Result<(), String> {
        if self.bytes.len() < self.pos + literal.len()
            || &self.bytes[self.pos..self.pos + literal.len()] != literal
        {
            return Err("invalid JSON literal".to_string());
        }
        self.pos += literal.len();
        Ok(())
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.next() != Some(b'"') {
            return Err("expected string".to_string());
        }
        let mut out: Vec<u8> = Vec::new();
        loop {
            let b = self.next().ok_or_else(|| "unterminated string".to_string())?;
            match b {
                b'"' => {
                    return String::from_utf8(out)
                        .map_err(|_| "invalid UTF-8 in JSON string".to_string());
                }
                b'\\' => {
                    let esc = self.next().ok_or_else(|| "unterminated escape".to_string())?;
                    match esc {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'/' => out.push(b'/'),
                        b'b' => out.push(0x08),
                        b'f' => out.push(0x0c),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'u' => {
                            let first = self.parse_hex4()?;
                            let code = if (0xD800..=0xDBFF).contains(&first) {
                                if self.next() != Some(b'\\') || self.next() != Some(b'u') {
                                    return Err("unpaired high surrogate".to_string());
                                }
                                let second = self.parse_hex4()?;
                                if !(0xDC00..=0xDFFF).contains(&second) {
                                    return Err("invalid low surrogate".to_string());
                                }
                                0x10000
                                    + (((first as u32 - 0xD800) << 10)
                                        | (second as u32 - 0xDC00))
                            } else {
                                first as u32
                            };
                            let ch = char::from_u32(code)
                                .ok_or_else(|| "invalid unicode escape".to_string())?;
                            let mut buf = [0u8; 4];
                            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        _ => return Err("invalid escape sequence".to_string()),
                    }
                }
                0x00..=0x1f => return Err("unescaped control character in string".to_string()),
                other => out.push(other),
            }
        }
    }

    fn parse_hex4(&mut self) -> Result<u16, String> {
        let mut value: u16 = 0;
        for _ in 0..4 {
            let b = self.next().ok_or_else(|| "truncated unicode escape".to_string())?;
            let digit = match b {
                b'0'..=b'9' => (b - b'0') as u16,
                b'a'..=b'f' => (b - b'a' + 10) as u16,
                b'A'..=b'F' => (b - b'A' + 10) as u16,
                _ => return Err("invalid hex digit in unicode escape".to_string()),
            };
            value = (value << 4) | digit;
        }
        Ok(value)
    }

    fn parse_number(&mut self) -> Result<f64, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err("invalid JSON number".to_string()),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err("invalid JSON number fraction".to_string());
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e') | Some(b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+') | Some(b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err("invalid JSON number exponent".to_string());
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        let raw = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| "invalid JSON number".to_string())?;
        let value = raw
            .parse::<f64>()
            .map_err(|_| "invalid JSON number".to_string())?;
        if !value.is_finite() {
            return Err("JSON number is not finite".to_string());
        }
        Ok(value)
    }

    fn parse_array(&mut self, depth: usize) -> Result<JsonValue, String> {
        if self.next() != Some(b'[') {
            return Err("expected array".to_string());
        }
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            let value = self.parse_value(depth + 1)?;
            items.push(value);
            self.skip_ws();
            match self.next() {
                Some(b',') => continue,
                Some(b']') => break,
                _ => return Err("expected ',' or ']' in array".to_string()),
            }
        }
        Ok(JsonValue::Array(items))
    }

    fn parse_object(&mut self, depth: usize) -> Result<JsonValue, String> {
        if self.next() != Some(b'{') {
            return Err("expected object".to_string());
        }
        let mut pairs = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(pairs));
        }
        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err("expected string key in object".to_string());
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.next() != Some(b':') {
                return Err("expected ':' after object key".to_string());
            }
            let value = self.parse_value(depth + 1)?;
            pairs.push((key, value));
            self.skip_ws();
            match self.next() {
                Some(b',') => continue,
                Some(b'}') => break,
                _ => return Err("expected ',' or '}' in object".to_string()),
            }
        }
        Ok(JsonValue::Object(pairs))
    }
}

fn write_json_string(value: &str, out: &mut String) {
    out.push('"');
    out.push_str(&json_escape(value));
    out.push('"');
}

fn write_json_value(value: &JsonValue, out: &mut String) {
    match value {
        JsonValue::Null => out.push_str("null"),
        JsonValue::Bool(true) => out.push_str("true"),
        JsonValue::Bool(false) => out.push_str("false"),
        JsonValue::Number(n) => {
            if n.fract() == 0.0
                && *n >= (i64::MIN as f64)
                && *n <= (i64::MAX as f64)
                && n.abs() < 9.0e15
            {
                out.push_str(&format!("{}", *n as i64));
            } else {
                out.push_str(&format!("{}", n));
            }
        }
        JsonValue::String(s) => write_json_string(s, out),
        JsonValue::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_value(item, out);
            }
            out.push(']');
        }
        JsonValue::Object(pairs) => {
            out.push('{');
            for (i, (key, val)) in pairs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_string(key, out);
                out.push(':');
                write_json_value(val, out);
            }
            out.push('}');
        }
    }
}

fn json_value_to_string(value: &JsonValue) -> String {
    let mut out = String::new();
    write_json_value(value, &mut out);
    out
}

fn json_str(s: &str) -> JsonValue {
    JsonValue::String(s.to_string())
}

fn json_num_i(n: i64) -> JsonValue {
    JsonValue::Number(n as f64)
}

fn json_num_u(n: u64) -> JsonValue {
    JsonValue::Number(n as f64)
}

fn json_str_array(values: &[String]) -> JsonValue {
    JsonValue::Array(values.iter().map(|s| json_str(s)).collect())
}

fn jobj(pairs: Vec<(&str, JsonValue)>) -> JsonValue {
    JsonValue::Object(
        pairs
            .into_iter()
            .map(|(k, v)| (k.to_string(), v))
            .collect(),
    )
}

fn event_with(kind: &str, extra: Vec<(&str, JsonValue)>) -> JsonValue {
    let mut pairs: Vec<(String, JsonValue)> =
        vec![("event".to_string(), json_str(kind))];
    for (k, v) in extra {
        pairs.push((k.to_string(), v));
    }
    JsonValue::Object(pairs)
}

fn event_payload_object(pairs: Vec<(String, JsonValue)>) -> JsonValue {
    JsonValue::Object(pairs)
}

fn now_millis() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

// ---------------------------------------------------------------------------
// Supervisor / worker JSON-lines IPC
// ---------------------------------------------------------------------------

enum LineMsg {
    Line(String),
    Oversize,
    InvalidUtf8,
    Eof,
}

fn deliver_line<F: FnMut(LineMsg)>(bytes: &[u8], on_msg: &mut F) {
    if bytes.is_empty() {
        return;
    }
    match String::from_utf8(bytes.to_vec()) {
        Ok(s) => on_msg(LineMsg::Line(s)),
        Err(_) => on_msg(LineMsg::InvalidUtf8),
    }
}

/// Reads newline-delimited UTF-8 lines with a hard per-line byte cap.
/// Oversized lines are discarded up to the next newline and reported as
/// `LineMsg::Oversize` without unbounded buffering.
fn read_lines_bounded<R: Read, F: FnMut(LineMsg)>(mut reader: R, mut on_msg: F) {
    let mut buf: Vec<u8> = Vec::new();
    let mut discarding = false;
    let mut chunk = [0u8; 4096];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => {
                if discarding {
                    on_msg(LineMsg::Oversize);
                } else if !buf.is_empty() {
                    deliver_line(&buf, &mut on_msg);
                }
                on_msg(LineMsg::Eof);
                break;
            }
            Ok(n) => {
                for &b in &chunk[..n] {
                    if discarding {
                        if b == b'\n' {
                            discarding = false;
                            on_msg(LineMsg::Oversize);
                        }
                        continue;
                    }
                    if b == b'\n' {
                        if buf.last() == Some(&b'\r') {
                            buf.pop();
                        }
                        deliver_line(&buf, &mut on_msg);
                        buf.clear();
                    } else {
                        buf.push(b);
                        if buf.len() > MAX_MESSAGE_BYTES {
                            buf.clear();
                            discarding = true;
                        }
                    }
                }
            }
            Err(ref err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => {
                if discarding {
                    on_msg(LineMsg::Oversize);
                } else if !buf.is_empty() {
                    deliver_line(&buf, &mut on_msg);
                }
                on_msg(LineMsg::Eof);
                break;
            }
        }
    }
}

enum SupEvent {
    HostLine(String),
    HostOversize,
    HostInvalid,
    HostEof,
    WorkerLine {
        worker_id: String,
        pid: u32,
        line: String,
    },
    WorkerOversize {
        worker_id: String,
        pid: u32,
    },
    WorkerInvalid {
        worker_id: String,
        pid: u32,
    },
    WorkerEof {
        worker_id: String,
        pid: u32,
    },
}

struct Emitter {
    seq: u64,
}

impl Emitter {
    fn new() -> Self {
        Emitter { seq: 0 }
    }

    fn emit(
        &mut self,
        id: Option<String>,
        msg_type: &str,
        payload: JsonValue,
        pid: u32,
        worker_id: Option<&str>,
    ) {
        self.seq = self.seq.wrapping_add(1);
        let mut pairs: Vec<(String, JsonValue)> = Vec::with_capacity(6);
        pairs.push((
            "id".to_string(),
            match id {
                Some(s) => JsonValue::String(s),
                None => JsonValue::Null,
            },
        ));
        pairs.push(("type".to_string(), json_str(msg_type)));
        pairs.push(("payload".to_string(), payload));
        pairs.push(("seq".to_string(), json_num_u(self.seq)));
        pairs.push(("pid".to_string(), json_num_i(pid as i64)));
        if let Some(w) = worker_id {
            pairs.push(("workerId".to_string(), json_str(w)));
        }
        let line = json_value_to_string(&JsonValue::Object(pairs));
        let stdout = io::stdout();
        let mut lock = stdout.lock();
        let _ = writeln!(lock, "{}", line);
        let _ = lock.flush();
    }
}

struct Worker {
    id: String,
    pid: u32,
    stdin: ChildStdin,
    child: Child,
    command: Vec<String>,
    started: Instant,
    started_ms: u128,
    timeout: Option<Duration>,
    #[allow(dead_code)]
    stdout_closed: bool,
    applied_isolation: JsonValue,
}

struct SuperviseConfig {
    max_procs: usize,
    default_command: Option<Vec<String>>,
    default_timeout: Option<Duration>,
    default_options: WorkerOptions,
    #[allow(dead_code)]
    json_lines: bool,
}

#[derive(Clone)]
struct SupervisorCapabilities {
    namespaces_user: bool,
    namespaces_mount: bool,
    namespaces_net: bool,
    namespaces_pid: bool,
    seccomp_supported: bool,
    seccomp_filter: bool,
    seccomp_strict: bool,
    seccomp_renderer: bool,
    root_confinement: bool,
    configured_seccomp_profile: String,
    no_new_privs: bool,
}

impl SupervisorCapabilities {
    fn probe() -> Self {
        let p = probe();
        SupervisorCapabilities {
            namespaces_user: p.namespaces_user,
            namespaces_mount: p.namespaces_mount,
            namespaces_net: p.namespaces_net,
            namespaces_pid: p.namespaces_pid,
            seccomp_supported: p.seccomp_supported,
            seccomp_filter: p.seccomp_filter,
            seccomp_strict: p.seccomp_profile_strict,
            seccomp_renderer: p.seccomp_profile_renderer,
            root_confinement: p.root_confinement,
            configured_seccomp_profile: SeccompProfile::Default.as_str().to_string(),
            no_new_privs: p.no_new_privs,
        }
    }

    fn to_json(&self) -> JsonValue {
        let ns = jobj(vec![
            ("user", JsonValue::Bool(self.namespaces_user)),
            ("mount", JsonValue::Bool(self.namespaces_mount)),
            ("net", JsonValue::Bool(self.namespaces_net)),
            ("pid", JsonValue::Bool(self.namespaces_pid)),
        ]);
        let seccomp_profiles = jobj(vec![
            ("default", JsonValue::Bool(self.seccomp_filter)),
            ("strict", JsonValue::Bool(self.seccomp_strict)),
            ("renderer", JsonValue::Bool(self.seccomp_renderer)),
        ]);
        let worker_options = JsonValue::Array(
            [
                "--unshare-net",
                "--unshare-mount",
                "--unshare-user",
                "--ro-path",
                "--rw-path",
                "--ro-bind",
                "--bind",
                "--no-new-privs",
                "--deny-gpu",
                "--deny-net",
                "--seccomp-profile",
                "--strict-seccomp",
                "--root",
                "--require-isolation",
                "--hide-path",
                "--rlimit-nofile",
                "--rlimit-nproc",
                "--max-memory-mb",
                "--cwd",
            ]
            .iter()
            .map(|s| json_str(s))
            .collect(),
        );
        jobj(vec![
            ("namespaces", ns),
            ("rlimits", JsonValue::Bool(true)),
            ("cwd", JsonValue::Bool(true)),
            ("envSanitize", JsonValue::Bool(true)),
            ("rlimitNofile", JsonValue::Bool(true)),
            ("rlimitNproc", JsonValue::Bool(true)),
            ("maxMemory", JsonValue::Bool(true)),
            ("supervisorOptions", JsonValue::Bool(true)),
            (
                "seccomp",
                JsonValue::Bool(self.seccomp_supported && self.seccomp_filter),
            ),
            (
                "seccompProfile",
                json_str(&self.configured_seccomp_profile),
            ),
            ("seccompProfiles", seccomp_profiles),
            ("noNewPrivs", JsonValue::Bool(self.no_new_privs)),
            ("denyGpu", JsonValue::Bool(true)),
            ("denyNet", JsonValue::Bool(true)),
            ("rootConfinement", JsonValue::Bool(self.root_confinement)),
            ("requireIsolation", JsonValue::Bool(true)),
            ("hidePath", JsonValue::Bool(self.namespaces_mount)),
            ("appliedNamespacesReporting", JsonValue::Bool(true)),
            (
                "gpu",
                jobj(vec![
                    ("policy", JsonValue::Bool(true)),
                    ("mountHide", JsonValue::Bool(self.namespaces_mount)),
                    ("seccompPathFilter", JsonValue::Bool(false)),
                ]),
            ),
            ("workerOptions", worker_options),
        ])
    }
}

struct Supervisor {
    config: SuperviseConfig,
    workers: HashMap<String, Worker>,
    emitter: Emitter,
    tx: Sender<SupEvent>,
    sup_pid: u32,
    next_worker_seq: u64,
    exit_code: Option<i32>,
    capabilities: SupervisorCapabilities,
}

fn is_known_message_type(t: &str) -> bool {
    matches!(
        t,
        "hello"
            | "request"
            | "response"
            | "event"
            | "error"
            | "ping"
            | "pong"
            | "shutdown"
            | "launch"
            | "send"
            | "kill"
            | "list"
    )
}

fn status_details(status: Option<process::ExitStatus>) -> (Option<i32>, Option<i32>) {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(status) = status {
            if let Some(code) = status.code() {
                return (Some(code), None);
            }
            if let Some(sig) = status.signal() {
                return (None, Some(sig));
            }
        }
    }
    (None, None)
}

fn opt_code_json(value: Option<i32>) -> JsonValue {
    match value {
        Some(v) => json_num_i(v as i64),
        None => JsonValue::Null,
    }
}

fn worker_exit_event_payload(
    worker_id: &str,
    pid: u32,
    exit_code: Option<i32>,
    signal: Option<i32>,
    reason: &str,
) -> JsonValue {
    event_with(
        "worker-exited",
        vec![
            ("workerId", json_str(worker_id)),
            ("pid", json_num_i(pid as i64)),
            ("exitCode", opt_code_json(exit_code)),
            ("signal", opt_code_json(signal)),
            ("reason", json_str(reason)),
        ],
    )
}

fn read_status_report(stream: &mut UnixStream) -> JsonValue {
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let mut out: Vec<u8> = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                out.extend_from_slice(&buf[..n]);
                if out.contains(&b'\n') || out.len() > MAX_MESSAGE_BYTES {
                    break;
                }
            }
            Err(ref err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    let text = String::from_utf8_lossy(&out);
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return JsonValue::Null;
    }
    parse_json(trimmed).unwrap_or(JsonValue::Null)
}

fn spawn_worker(
    id: &str,
    command: &[String],
    timeout: Option<Duration>,
    options: &WorkerOptions,
    tx: &Sender<SupEvent>,
) -> Result<Worker, String> {
    let exe = env::current_exe().map_err(|e| format!("current_exe failed: {e}"))?;
    let mut cmd = Command::new(exe);
    cmd.arg("--worker");
    for arg in options.to_cli_args() {
        cmd.arg(arg);
    }
    cmd.arg("--").args(command);
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    let (mut status_parent, status_child) = UnixStream::pair()
        .map_err(|e| format!("status pipe creation failed: {e}"))?;
    let status_fd = status_child.as_raw_fd();
    cmd.env("SANDBOX_STATUS_FD", status_fd.to_string());
    #[cfg(unix)]
    unsafe {
        use std::os::unix::process::CommandExt;
        cmd.pre_exec(move || {
            if fcntl(status_fd, F_SETFD, 0 as c_int) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = match cmd.spawn() {
        Ok(child) => child,
        Err(err) => return Err(format!("spawn failed: {err}")),
    };
    drop(status_child);
    let applied_isolation = read_status_report(&mut status_parent);
    drop(status_parent);
    let pid = child.id();
    let stdin = match child.stdin.take() {
        Some(stdin) => stdin,
        None => {
            let _ = child.kill();
            let _ = child.wait();
            return Err("failed to capture worker stdin".to_string());
        }
    };
    let stdout = match child.stdout.take() {
        Some(stdout) => stdout,
        None => {
            let _ = child.kill();
            let _ = child.wait();
            return Err("failed to capture worker stdout".to_string());
        }
    };
    let worker_id = id.to_string();
    let tx_clone = tx.clone();
    thread::spawn(move || {
        read_lines_bounded(stdout, |msg| {
            let event = match msg {
                LineMsg::Line(s) => SupEvent::WorkerLine {
                    worker_id: worker_id.clone(),
                    pid,
                    line: s,
                },
                LineMsg::Oversize => SupEvent::WorkerOversize {
                    worker_id: worker_id.clone(),
                    pid,
                },
                LineMsg::InvalidUtf8 => SupEvent::WorkerInvalid {
                    worker_id: worker_id.clone(),
                    pid,
                },
                LineMsg::Eof => SupEvent::WorkerEof {
                    worker_id: worker_id.clone(),
                    pid,
                },
            };
            let _ = tx_clone.send(event);
        });
    });
    Ok(Worker {
        id: id.to_string(),
        pid,
        stdin,
        child,
        command: command.to_vec(),
        started: Instant::now(),
        started_ms: now_millis(),
        timeout,
        stdout_closed: false,
        applied_isolation,
    })
}

impl Supervisor {
    fn new(
        config: SuperviseConfig,
        tx: Sender<SupEvent>,
        sup_pid: u32,
    ) -> Self {
        let mut capabilities = SupervisorCapabilities::probe();
        capabilities.configured_seccomp_profile = config
            .default_options
            .effective_seccomp_profile()
            .as_str()
            .to_string();
        Supervisor {
            config,
            workers: HashMap::new(),
            emitter: Emitter::new(),
            tx,
            sup_pid,
            next_worker_seq: 1,
            exit_code: None,
            capabilities,
        }
    }

    fn emit_error(
        &mut self,
        id: Option<String>,
        code: &str,
        message: &str,
        worker_id: Option<&str>,
    ) {
        let payload = jobj(vec![
            ("ok", JsonValue::Bool(false)),
            ("code", json_str(code)),
            ("message", json_str(message)),
        ]);
        self.emitter
            .emit(id, "error", payload, self.sup_pid, worker_id);
    }

    fn emit_response(
        &mut self,
        id: Option<String>,
        payload: JsonValue,
        worker_id: Option<&str>,
    ) {
        self.emitter
            .emit(id, "response", payload, self.sup_pid, worker_id);
    }

    fn emit_ready(&mut self) {
        let payload = jobj(vec![
            ("event", json_str("ready")),
            ("supervisor", JsonValue::Bool(true)),
            ("protocol", json_num_u(SUPERVISOR_PROTOCOL_VERSION as u64)),
            (
                "maxProcs",
                json_num_u(self.config.max_procs as u64),
            ),
            ("pid", json_num_i(self.sup_pid as i64)),
            ("maxMessageBytes", json_num_u(MAX_MESSAGE_BYTES as u64)),
            ("capabilities", self.capabilities.to_json()),
        ]);
        self.emitter
            .emit(None, "event", payload, self.sup_pid, None);
    }

    fn handle_event(&mut self, event: SupEvent) {
        match event {
            SupEvent::HostLine(line) => self.handle_host_line(&line),
            SupEvent::HostOversize => self.emit_error(
                None,
                "oversize",
                "input line exceeds maximum message size (1048576 bytes)",
                None,
            ),
            SupEvent::HostInvalid => {
                self.emit_error(None, "malformed", "input line is not valid UTF-8", None)
            }
            SupEvent::HostEof => {
                self.terminate_all("host_eof");
                self.emitter.emit(
                    None,
                    "event",
                    event_with("shutdown", vec![("reason", json_str("host_eof"))]),
                    self.sup_pid,
                    None,
                );
                self.exit_code = Some(0);
            }
            SupEvent::WorkerLine {
                worker_id,
                pid,
                line,
            } => self.handle_worker_line(&worker_id, pid, &line),
            SupEvent::WorkerOversize { worker_id, pid } => {
                self.worker_violation(&worker_id, pid, "oversize")
            }
            SupEvent::WorkerInvalid { worker_id, pid } => {
                self.worker_violation(&worker_id, pid, "invalid_utf8")
            }
            SupEvent::WorkerEof { worker_id, pid } => {
                if let Some(worker) = self.workers.get_mut(&worker_id) {
                    if worker.pid == pid {
                        worker.stdout_closed = true;
                    }
                }
            }
        }
    }

    fn handle_host_line(&mut self, line: &str) {
        let value = match parse_json(line) {
            Ok(value) => value,
            Err(err) => {
                self.emit_error(
                    None,
                    "malformed",
                    &format!("invalid JSON: {err}"),
                    None,
                );
                return;
            }
        };
        let obj = match value.as_object() {
            Some(obj) => obj,
            None => {
                self.emit_error(None, "malformed", "message must be a JSON object", None);
                return;
            }
        };
        let id = match obj_get(obj, "id") {
            None | Some(JsonValue::Null) => None,
            Some(JsonValue::String(s)) if !s.is_empty() && s.len() <= 256 => Some(s.clone()),
            _ => {
                self.emit_error(None, "malformed", "id must be a non-empty string", None);
                return;
            }
        };
        let msg_type = match obj_get(obj, "type").and_then(|v| v.as_str()) {
            Some(t) if !t.is_empty() => t.to_string(),
            _ => {
                self.emit_error(id, "malformed", "missing or invalid type field", None);
                return;
            }
        };
        let payload = obj_get(obj, "payload")
            .cloned()
            .unwrap_or(JsonValue::Null);
        match msg_type.as_str() {
            "launch" => self.handle_launch(id, payload),
            "send" => self.handle_send(id, payload),
            "kill" => self.handle_kill(id, payload),
            "list" => self.handle_list(id),
            "ping" => {
                let payload = jobj(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("protocol", json_num_u(SUPERVISOR_PROTOCOL_VERSION as u64)),
                    ("supervisor", JsonValue::Bool(true)),
                ]);
                self.emitter
                    .emit(id, "pong", payload, self.sup_pid, None);
            }
            "hello" => {
                let payload = jobj(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("protocol", json_num_u(SUPERVISOR_PROTOCOL_VERSION as u64)),
                    ("supervisor", JsonValue::Bool(true)),
                    ("maxProcs", json_num_u(self.config.max_procs as u64)),
                    ("pid", json_num_i(self.sup_pid as i64)),
                    ("capabilities", self.capabilities.to_json()),
                ]);
                self.emit_response(id, payload, None);
            }
            "shutdown" => {
                let payload = jobj(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("shuttingDown", JsonValue::Bool(true)),
                ]);
                self.emit_response(id, payload, None);
                self.terminate_all("shutdown");
                self.emitter.emit(
                    None,
                    "event",
                    event_with("shutdown", vec![("reason", json_str("shutdown"))]),
                    self.sup_pid,
                    None,
                );
                self.exit_code = Some(0);
            }
            other => {
                self.emit_error(
                    id,
                    "unknown_type",
                    &format!("unknown supervisor message type: {other}"),
                    None,
                );
            }
        }
    }

    fn handle_launch(&mut self, id: Option<String>, payload: JsonValue) {
        let payload_obj = match payload.as_object() {
            Some(obj) => obj,
            None => {
                self.emit_error(id, "invalid_payload", "launch payload must be an object", None);
                return;
            }
        };
        let worker_id = match obj_get(payload_obj, "workerId") {
            None | Some(JsonValue::Null) => {
                let generated = format!("w-{}", self.next_worker_seq);
                self.next_worker_seq = self.next_worker_seq.wrapping_add(1);
                generated
            }
            Some(JsonValue::String(s))
                if !s.is_empty()
                    && s.len() <= 128
                    && !s.chars().any(|c| c.is_control()) =>
            {
                s.clone()
            }
            _ => {
                self.emit_error(
                    id,
                    "invalid_payload",
                    "workerId must be a non-empty string (<=128 bytes)",
                    None,
                );
                return;
            }
        };
        if self.workers.contains_key(&worker_id) {
            self.emit_error(
                id,
                "worker_exists",
                &format!("worker {worker_id} already exists"),
                Some(&worker_id),
            );
            return;
        }
        if self.workers.len() >= self.config.max_procs {
            self.emit_error(
                id,
                "max_procs_exceeded",
                &format!(
                    "max processes ({}) reached",
                    self.config.max_procs
                ),
                Some(&worker_id),
            );
            return;
        }
        let payload_command = match obj_get(payload_obj, "command") {
            None | Some(JsonValue::Null) => Ok(None),
            Some(JsonValue::Array(items)) => {
                if items.is_empty() {
                    Err("command must not be empty".to_string())
                } else {
                    let mut command = Vec::with_capacity(items.len());
                    let mut valid = true;
                    for item in items {
                        match item.as_str() {
                            Some(s) if !s.is_empty() => command.push(s.to_string()),
                            _ => {
                                valid = false;
                                break;
                            }
                        }
                    }
                    if valid {
                        Ok(Some(command))
                    } else {
                        Err("command must be an array of non-empty strings".to_string())
                    }
                }
            }
            Some(_) => Err("command must be an array of strings".to_string()),
        };
        let (command, embedded_options) = match payload_command {
            Ok(Some(command)) => match extract_embedded_options(command) {
                Ok(v) => v,
                Err(err) => {
                    self.emit_error(id, err.code, &err.message, Some(&worker_id));
                    return;
                }
            },
            Ok(None) => match &self.config.default_command {
                Some(command) => (command.clone(), WorkerOptions::default()),
                None => {
                    self.emit_error(
                        id,
                        "missing_command",
                        "no command supplied and no default --run command configured",
                        Some(&worker_id),
                    );
                    return;
                }
            },
            Err(message) => {
                self.emit_error(id, "invalid_payload", &message, Some(&worker_id));
                return;
            }
        };
        let launch_options = match obj_get(payload_obj, "options") {
            None | Some(JsonValue::Null) => WorkerOptions::default(),
            Some(value) => match parse_options_json_value(value) {
                Ok(opts) => opts,
                Err(err) => {
                    self.emit_error(id, err.code, &err.message, Some(&worker_id));
                    return;
                }
            },
        };
        let merged_options = self
            .config
            .default_options
            .merge(&embedded_options)
            .merge(&launch_options);
        if let Err(err) = merged_options.validate() {
            self.emit_error(id, err.code, &err.message, Some(&worker_id));
            return;
        }
        let timeout = match obj_get(payload_obj, "timeoutMs") {
            None | Some(JsonValue::Null) => self.config.default_timeout,
            Some(JsonValue::Number(ms))
                if ms.is_finite() && *ms >= 1.0 && *ms <= 86_400_000.0 =>
            {
                Some(Duration::from_millis(*ms as u64))
            }
            Some(_) => {
                self.emit_error(
                    id,
                    "invalid_payload",
                    "timeoutMs must be a positive number of milliseconds (<= 24h)",
                    Some(&worker_id),
                );
                return;
            }
        };
        match spawn_worker(&worker_id, &command, timeout, &merged_options, &self.tx) {
            Ok(worker) => {
                let pid = worker.pid;
                let timeout_json = match timeout {
                    Some(limit) => json_num_u(limit.as_millis() as u64),
                    None => JsonValue::Null,
                };
                let options_json = parse_json(&merged_options.to_json())
                    .unwrap_or(JsonValue::Null);
                let applied_isolation = worker.applied_isolation.clone();
                let applied_namespaces = applied_isolation
                    .get("applied_namespaces")
                    .cloned()
                    .unwrap_or(JsonValue::Null);
                self.workers.insert(worker_id.clone(), worker);
                let response = jobj(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("workerId", json_str(&worker_id)),
                    ("pid", json_num_i(pid as i64)),
                    ("command", json_str_array(&command)),
                    ("timeoutMs", timeout_json),
                    ("options", options_json.clone()),
                    ("applied_namespaces", applied_namespaces.clone()),
                    ("appliedIsolation", applied_isolation.clone()),
                ]);
                self.emit_response(id, response, Some(&worker_id));
                let started = event_with(
                    "worker-started",
                    vec![
                        ("workerId", json_str(&worker_id)),
                        ("pid", json_num_i(pid as i64)),
                        ("command", json_str_array(&command)),
                        ("options", options_json),
                        ("applied_namespaces", applied_namespaces),
                        ("appliedIsolation", applied_isolation),
                    ],
                );
                self.emitter
                    .emit(None, "event", started, self.sup_pid, Some(&worker_id));
            }
            Err(message) => {
                self.emit_error(id, "spawn_failed", &message, Some(&worker_id));
            }
        }
    }

    fn handle_send(&mut self, id: Option<String>, payload: JsonValue) {
        let payload_obj = match payload.as_object() {
            Some(obj) => obj,
            None => {
                self.emit_error(id, "invalid_payload", "send payload must be an object", None);
                return;
            }
        };
        let worker_id = match obj_get(payload_obj, "workerId").and_then(|v| v.as_str()) {
            Some(s) if !s.is_empty() => s.to_string(),
            _ => {
                self.emit_error(
                    id,
                    "invalid_payload",
                    "send requires a workerId string",
                    None,
                );
                return;
            }
        };
        let message = match obj_get(payload_obj, "message") {
            Some(m @ JsonValue::Object(_)) => m,
            _ => {
                self.emit_error(
                    id,
                    "invalid_payload",
                    "send message must be a JSON object",
                    Some(&worker_id),
                );
                return;
            }
        };
        let serialized = json_value_to_string(message);
        if serialized.len() > MAX_MESSAGE_BYTES {
            self.emit_error(
                id,
                "oversize",
                "serialized message exceeds maximum message size (1048576 bytes)",
                Some(&worker_id),
            );
            return;
        }
        let write_result = match self.workers.get_mut(&worker_id) {
            Some(worker) => {
                let result = worker
                    .stdin
                    .write_all(serialized.as_bytes())
                    .and_then(|_| worker.stdin.write_all(b"\n"))
                    .and_then(|_| worker.stdin.flush());
                Ok((worker.pid, result))
            }
            None => Err(()),
        };
        match write_result {
            Ok((pid, Ok(()))) => {
                let response = jobj(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("workerId", json_str(&worker_id)),
                    ("pid", json_num_i(pid as i64)),
                    ("bytes", json_num_u((serialized.len() + 1) as u64)),
                ]);
                self.emit_response(id, response, Some(&worker_id));
            }
            Ok((_pid, Err(err))) => {
                self.emit_error(
                    id,
                    "worker_write_failed",
                    &format!("failed to write to worker {worker_id}: {err}"),
                    Some(&worker_id),
                );
                self.terminate_worker(&worker_id, "io-error");
            }
            Err(()) => {
                self.emit_error(
                    id,
                    "unknown_worker",
                    &format!("unknown worker: {worker_id}"),
                    Some(&worker_id),
                );
            }
        }
    }

    fn handle_kill(&mut self, id: Option<String>, payload: JsonValue) {
        let worker_id = payload
            .get("workerId")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string());
        let worker_id = match worker_id {
            Some(w) => w,
            None => {
                self.emit_error(id, "invalid_payload", "kill requires a workerId string", None);
                return;
            }
        };
        let pid = match self.workers.get(&worker_id) {
            Some(worker) => worker.pid,
            None => {
                self.emit_error(
                    id,
                    "unknown_worker",
                    &format!("unknown worker: {worker_id}"),
                    Some(&worker_id),
                );
                return;
            }
        };
        let response = jobj(vec![
            ("ok", JsonValue::Bool(true)),
            ("killed", JsonValue::Bool(true)),
            ("workerId", json_str(&worker_id)),
            ("pid", json_num_i(pid as i64)),
        ]);
        self.emit_response(id, response, Some(&worker_id));
        self.terminate_worker(&worker_id, "killed");
    }

    fn handle_list(&mut self, id: Option<String>) {
        let payload = {
            let mut entries: Vec<&Worker> = self.workers.values().collect();
            entries.sort_by(|a, b| a.id.cmp(&b.id));
            let workers_json = JsonValue::Array(
                entries
                    .iter()
                    .map(|worker| {
                        let timeout_json = match worker.timeout {
                            Some(limit) => json_num_u(limit.as_millis() as u64),
                            None => JsonValue::Null,
                        };
                        jobj(vec![
                            ("workerId", json_str(&worker.id)),
                            ("pid", json_num_i(worker.pid as i64)),
                            ("command", json_str_array(&worker.command)),
                            (
                                "elapsedMs",
                                json_num_u(worker.started.elapsed().as_millis() as u64),
                            ),
                            ("startedAtMs", json_num_u(worker.started_ms as u64)),
                            ("timeoutMs", timeout_json),
                        ])
                    })
                    .collect(),
            );
            let count = self.workers.len();
            jobj(vec![
                ("ok", JsonValue::Bool(true)),
                ("workers", workers_json),
                ("count", json_num_u(count as u64)),
                ("maxProcs", json_num_u(self.config.max_procs as u64)),
                ("protocol", json_num_u(SUPERVISOR_PROTOCOL_VERSION as u64)),
                ("pid", json_num_i(self.sup_pid as i64)),
            ])
        };
        self.emit_response(id, payload, None);
    }

    fn handle_worker_line(&mut self, worker_id: &str, pid: u32, line: &str) {
        let valid_worker = self
            .workers
            .get(worker_id)
            .map(|worker| worker.pid == pid)
            .unwrap_or(false);
        if !valid_worker {
            return;
        }
        let value = match parse_json(line) {
            Ok(value) => value,
            Err(_) => {
                self.worker_violation(worker_id, pid, "invalid_json");
                return;
            }
        };
        let obj = match value.as_object() {
            Some(obj) => obj,
            None => {
                self.worker_violation(worker_id, pid, "not_object");
                return;
            }
        };
        let msg_type = match obj_get(obj, "type").and_then(|v| v.as_str()) {
            Some(t) if is_known_message_type(t) => t.to_string(),
            Some(_) => {
                self.worker_violation(worker_id, pid, "unknown_type");
                return;
            }
            None => {
                self.worker_violation(worker_id, pid, "missing_type");
                return;
            }
        };
        let id = match obj_get(obj, "id") {
            None | Some(JsonValue::Null) => None,
            Some(JsonValue::String(s)) if !s.is_empty() && s.len() <= 256 => Some(s.clone()),
            _ => {
                self.worker_violation(worker_id, pid, "invalid_id");
                return;
            }
        };
        let payload = obj_get(obj, "payload")
            .cloned()
            .unwrap_or(JsonValue::Null);
        self.emitter
            .emit(id, &msg_type, payload, pid, Some(worker_id));
    }

    fn worker_violation(&mut self, worker_id: &str, pid: u32, reason: &str) {
        let matches = self
            .workers
            .get(worker_id)
            .map(|worker| worker.pid == pid)
            .unwrap_or(false);
        if !matches {
            return;
        }
        let payload = event_with(
            "worker-violation",
            vec![
                ("workerId", json_str(worker_id)),
                ("pid", json_num_i(pid as i64)),
                ("reason", json_str(reason)),
            ],
        );
        self.emitter.emit(
            None,
            "event",
            payload,
            self.sup_pid,
            Some(worker_id),
        );
        self.terminate_worker(worker_id, "violation");
    }

    fn terminate_worker(&mut self, worker_id: &str, reason: &str) {
        if let Some(mut worker) = self.workers.remove(worker_id) {
            let _ = worker.child.kill();
            let status = worker.child.wait().ok();
            let (code, sig) = status_details(status);
            let payload =
                worker_exit_event_payload(&worker.id, worker.pid, code, sig, reason);
            self.emitter.emit(
                None,
                "event",
                payload,
                self.sup_pid,
                Some(&worker.id),
            );
        }
    }

    fn terminate_all(&mut self, reason: &str) {
        let ids: Vec<String> = self.workers.keys().cloned().collect();
        for id in ids {
            self.terminate_worker(&id, reason);
        }
    }

    fn check_workers(&mut self) {
        let now = Instant::now();
        let ids: Vec<String> = self.workers.keys().cloned().collect();
        for id in ids {
            let mut timed_out = false;
            let mut exited_status: Option<Option<process::ExitStatus>> = None;
            if let Some(worker) = self.workers.get_mut(&id) {
                if let Some(limit) = worker.timeout {
                    if now.duration_since(worker.started) >= limit {
                        timed_out = true;
                    }
                }
                if !timed_out {
                    match worker.child.try_wait() {
                        Ok(Some(status)) => exited_status = Some(Some(status)),
                        Ok(None) => {}
                        Err(_) => exited_status = Some(None),
                    }
                }
            }
            if timed_out {
                let pid = self
                    .workers
                    .get(&id)
                    .map(|worker| worker.pid)
                    .unwrap_or(0);
                let payload = event_with(
                    "worker-timeout",
                    vec![
                        ("workerId", json_str(&id)),
                        ("pid", json_num_i(pid as i64)),
                    ],
                );
                self.emitter.emit(
                    None,
                    "event",
                    payload,
                    self.sup_pid,
                    Some(&id),
                );
                self.terminate_worker(&id, "timeout");
            } else if let Some(status_opt) = exited_status {
                if let Some(worker) = self.workers.remove(&id) {
                    let (code, sig) = status_details(status_opt);
                    let payload = worker_exit_event_payload(
                        &worker.id, worker.pid, code, sig, "exited",
                    );
                    self.emitter.emit(
                        None,
                        "event",
                        payload,
                        self.sup_pid,
                        Some(&worker.id),
                    );
                }
            }
        }
    }

    #[allow(dead_code)]
    fn snapshot_workers_json(&self) -> JsonValue {
        event_payload_object(
            self.workers
                .values()
                .map(|w| (w.id.clone(), json_num_i(w.pid as i64)))
                .collect(),
        )
    }
}

struct SuperviseArgs {
    config: SuperviseConfig,
}

fn default_timeout_from_env() -> Option<Duration> {
    env::var("SANDBOX_TIMEOUT_SECS")
        .ok()
        .or_else(|| env::var("SANDBOX_TIMEOUT").ok())
        .and_then(|s| s.trim().parse::<f64>().ok())
        .filter(|v| *v > 0.0 && v.is_finite())
        .map(Duration::from_secs_f64)
}

fn default_renderer_path() -> Option<String> {
    if let Ok(env_path) = env::var("SANDBOX_RENDERER_BIN") {
        let trimmed = env_path.trim();
        if !trimmed.is_empty() && fs::metadata(trimmed).map(|m| m.is_file()).unwrap_or(false) {
            return Some(trimmed.to_string());
        }
    }
    let exe = env::current_exe().ok()?;
    let dir = exe.parent()?;
    for name in ["sandbox_renderer", "sandbox_renderer.exe"] {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return Some(candidate.to_string_lossy().to_string());
        }
    }
    None
}

fn parse_supervise_args(args: &[String]) -> SuperviseArgs {
    let mut max_procs = DEFAULT_MAX_PROCS;
    let mut default_timeout = default_timeout_from_env();
    let mut default_command: Option<Vec<String>> = None;
    let mut default_options = WorkerOptions::default();
    let mut json_lines = false;
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--json-lines" {
            json_lines = true;
            i += 1;
        } else if arg == "--max-procs" {
            if i + 1 >= args.len() {
                eprintln!("sandbox_helper: --max-procs requires a number");
                process::exit(2);
            }
            match args[i + 1].parse::<usize>() {
                Ok(v) if (1..=MAX_PROCS_LIMIT).contains(&v) => {
                    max_procs = v;
                    i += 2;
                }
                _ => {
                    eprintln!(
                        "sandbox_helper: --max-procs must be between 1 and {MAX_PROCS_LIMIT}"
                    );
                    process::exit(2);
                }
            }
        } else if let Some(rest) = arg.strip_prefix("--max-procs=") {
            match rest.parse::<usize>() {
                Ok(v) if (1..=MAX_PROCS_LIMIT).contains(&v) => {
                    max_procs = v;
                    i += 1;
                }
                _ => {
                    eprintln!(
                        "sandbox_helper: --max-procs must be between 1 and {MAX_PROCS_LIMIT}"
                    );
                    process::exit(2);
                }
            }
        } else if arg == "--timeout" {
            if i + 1 >= args.len() {
                eprintln!("sandbox_helper: --timeout requires seconds");
                process::exit(2);
            }
            match args[i + 1].parse::<f64>() {
                Ok(v) if v > 0.0 && v.is_finite() => {
                    default_timeout = Some(Duration::from_secs_f64(v));
                    i += 2;
                }
                _ => {
                    eprintln!("sandbox_helper: invalid --timeout value: {}", args[i + 1]);
                    process::exit(2);
                }
            }
        } else if let Some(rest) = arg.strip_prefix("--timeout=") {
            match rest.parse::<f64>() {
                Ok(v) if v > 0.0 && v.is_finite() => {
                    default_timeout = Some(Duration::from_secs_f64(v));
                    i += 1;
                }
                _ => {
                    eprintln!("sandbox_helper: invalid --timeout value: {rest}");
                    process::exit(2);
                }
            }
        } else if arg == "--renderer" {
            let path = if i + 1 < args.len()
                && !args[i + 1].starts_with('-')
                && args[i + 1] != "--"
            {
                let p = args[i + 1].clone();
                i += 2;
                p
            } else {
                i += 1;
                match default_renderer_path() {
                    Some(p) => p,
                    None => {
                        eprintln!(
                            "sandbox_helper: --renderer requires a path (or build sandbox_renderer / set SANDBOX_RENDERER_BIN)"
                        );
                        process::exit(2);
                    }
                }
            };
            if path.trim().is_empty() {
                eprintln!("sandbox_helper: --renderer path must not be empty");
                process::exit(2);
            }
            default_command = Some(vec![path]);
        } else if let Some(rest) = arg.strip_prefix("--renderer=") {
            if rest.trim().is_empty() {
                eprintln!("sandbox_helper: --renderer path must not be empty");
                process::exit(2);
            }
            default_command = Some(vec![rest.to_string()]);
            i += 1;
        } else if arg == "--run" || arg == "--command" {
            if i + 1 >= args.len() {
                eprintln!("sandbox_helper: {arg} requires a command");
                process::exit(2);
            }
            let rest = if args[i + 1] == "--" {
                &args[i + 2..]
            } else {
                &args[i + 1..]
            };
            if rest.is_empty() {
                eprintln!("sandbox_helper: {arg} requires a command");
                process::exit(2);
            }
            default_command = Some(rest.to_vec());
            break;
        } else if arg == "--" {
            let rest = &args[i + 1..];
            if rest.is_empty() {
                eprintln!("sandbox_helper: -- requires a command");
                process::exit(2);
            }
            default_command = Some(rest.to_vec());
            break;
        } else if arg.starts_with("--unshare-")
            || arg.starts_with("--ro-path")
            || arg.starts_with("--ro-bind")
            || arg.starts_with("--rw-path")
            || arg.starts_with("--bind")
            || arg.starts_with("--hide-path")
            || arg.starts_with("--no-new-privs")
            || arg.starts_with("--deny-gpu")
            || arg.starts_with("--deny-net")
            || arg.starts_with("--seccomp-profile")
            || arg.starts_with("--strict-seccomp")
            || arg.starts_with("--root")
            || arg.starts_with("--require-isolation")
            || arg.starts_with("--rlimit-")
            || arg.starts_with("--max-memory-mb")
            || arg.starts_with("--cwd")
        {
            match parse_option_flag(args, &mut i, &mut default_options) {
                Ok(true) => {}
                Ok(false) => {
                    eprintln!("sandbox_helper: unknown --supervise argument: {arg}");
                    process::exit(2);
                }
                Err(err) => {
                    eprintln!("sandbox_helper: {}: {}", err.code, err.message);
                    process::exit(2);
                }
            }
        } else {
            eprintln!("sandbox_helper: unknown --supervise argument: {arg}");
            process::exit(2);
        }
    }
    if let Err(err) = default_options.validate() {
        eprintln!("sandbox_helper: {}: {}", err.code, err.message);
        process::exit(2);
    }
    SuperviseArgs {
        config: SuperviseConfig {
            max_procs,
            default_command,
            default_timeout,
            default_options,
            json_lines,
        },
    }
}

fn run_supervisor(args: &[String]) -> ! {
    let parsed = parse_supervise_args(args);
    let sup_pid = process::id();
    let handler = handle_signal as extern "C" fn(c_int) as *const () as usize;
    unsafe {
        signal(SIGINT, handler);
        signal(SIGTERM, handler);
    }
    let (tx, rx) = mpsc::channel::<SupEvent>();
    {
        let tx = tx.clone();
        thread::spawn(move || {
            let stdin = io::stdin();
            let lock = stdin.lock();
            read_lines_bounded(lock, |msg| {
                let event = match msg {
                    LineMsg::Line(s) => SupEvent::HostLine(s),
                    LineMsg::Oversize => SupEvent::HostOversize,
                    LineMsg::InvalidUtf8 => SupEvent::HostInvalid,
                    LineMsg::Eof => SupEvent::HostEof,
                };
                let _ = tx.send(event);
            });
        });
    }
    let mut supervisor = Supervisor::new(parsed.config, tx, sup_pid);
    supervisor.emit_ready();
    loop {
        if let Some(code) = supervisor.exit_code {
            process::exit(code);
        }
        let sig = STOP_SIGNAL.load(Ordering::SeqCst);
        if sig != 0 {
            supervisor.terminate_all("signal");
            let payload = event_with(
                "shutdown",
                vec![
                    ("reason", json_str("signal")),
                    ("signal", json_num_i(sig as i64)),
                ],
            );
            supervisor
                .emitter
                .emit(None, "event", payload, sup_pid, None);
            process::exit(128 + sig);
        }
        match rx.recv_timeout(Duration::from_millis(25)) {
            Ok(event) => supervisor.handle_event(event),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                supervisor.terminate_all("channel_closed");
                process::exit(0);
            }
        }
        supervisor.check_workers();
        if let Some(code) = supervisor.exit_code {
            process::exit(code);
        }
    }
}

fn run_worker(args: &[String]) -> ! {
    let (options, command) = match parse_worker_args(args) {
        Ok(v) => v,
        Err(err) => {
            eprintln!("sandbox_helper: {}: {}", err.code, err.message);
            process::exit(2);
        }
    };
    unsafe {
        prctl(
            PR_SET_PDEATHSIG,
            SIGKILL as c_ulong,
            0 as c_ulong,
            0 as c_ulong,
            0 as c_ulong,
        );
    }
    let applied = match apply_worker_options(&options) {
        Ok(applied) => applied,
        Err((applied, err)) => {
            write_worker_status(&applied);
            eprintln!("sandbox_helper: {err}");
            process::exit(1);
        }
    };
    let mut applied = applied;
    let profile = options.effective_seccomp_profile();
    let deny_net = options.effective_deny_net();
    let sandbox = apply_sandbox_or_exit(
        profile,
        deny_net,
        options.deny_mount_extras(),
        options.require_isolation,
    );
    applied.seccomp_profile = profile.as_str().to_string();
    applied.seccomp_installed = sandbox.seccomp_installed;
    applied.no_new_privs = sandbox.no_new_privs;
    applied.deny_net = deny_net;
    applied.require_isolation = options.require_isolation;
    let effective_cwd = applied.effective_cwd.clone();
    write_worker_status(&applied);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let mut cmd = Command::new(&command[0]);
        cmd.args(&command[1..]);
        if let Some(cwd) = &effective_cwd {
            cmd.current_dir(cwd);
        }
        sanitize_child_env(&mut cmd);
        let err = cmd.exec();
        eprintln!(
            "sandbox_helper: failed to exec worker command {}: {err}",
            command[0]
        );
        process::exit(127);
    }
    #[cfg(not(unix))]
    {
        eprintln!("sandbox_helper: --worker is only supported on unix");
        process::exit(1);
    }
}

fn usage() {
    println!(
        "sandbox_helper - Linux no_new_privs + seccomp deny-list helper\n\n\
         Usage:\n  \
           sandbox_helper --check [--json] [--seccomp-profile default|strict|renderer]\n  \
           sandbox_helper --self-test [--json] [--seccomp-profile default|strict|renderer]\n  \
           sandbox_helper --run [--timeout SECS] [resource flags] -- <command...>\n  \
           sandbox_helper --command [--timeout SECS] <command...>\n  \
           sandbox_helper --supervise [--max-procs N] [--json-lines] [--timeout SECS] [--renderer [PATH]] [resource flags] [--run -- <command...>]\n  \
           sandbox_helper --worker [resource flags] -- <command...>\n\n\
         Resource flags (--run / --worker / --supervise):\n  \
           --unshare-net  --unshare-mount  --unshare-user\n  \
           --ro-path DIR  --rw-path DIR  --ro-bind DIR  --bind DIR\n  \
           --no-new-privs  --deny-gpu  --deny-net  --cwd DIR\n  \
           --seccomp-profile default|strict|renderer  --strict-seccomp\n  \
           --root DIR  --require-isolation  --hide-path DIR\n  \
           --rlimit-nofile N  --rlimit-nproc N  --max-memory-mb N\n\n\
         Supervise protocol: newline-delimited JSON envelopes {{id,type,payload,seq,pid}}\n\
         on stdin/stdout (max line 1 MiB). Control types: hello, launch, send, kill,\n\
         list, ping, shutdown; worker output is relayed as response/event/etc.\n\n\
         Environment:\n  \
           SANDBOX_TIMEOUT_SECS   default --run/worker timeout in seconds\n  \
           SANDBOX_REQUIRE_SECCOMP=1  fail if seccomp filter cannot be installed\n  \
           SANDBOX_SECCOMP_PROFILE    default seccomp profile for --run\n  \
           SANDBOX_RENDERER_BIN   fallback path used by --supervise --renderer\n"
    );
}

fn parse_profile_flag(args: &[String]) -> SeccompProfile {
    let mut profile = env::var("SANDBOX_SECCOMP_PROFILE")
        .ok()
        .and_then(|v| SeccompProfile::parse(&v))
        .unwrap_or(SeccompProfile::Default);
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--seccomp-profile" {
            match args.get(i + 1) {
                Some(v) => match SeccompProfile::parse(v) {
                    Some(p) => {
                        profile = p;
                        i += 2;
                    }
                    None => {
                        eprintln!(
                            "sandbox_helper: invalid --seccomp-profile value: {v}"
                        );
                        process::exit(2);
                    }
                },
                None => {
                    eprintln!("sandbox_helper: --seccomp-profile requires a value");
                    process::exit(2);
                }
            }
        } else if let Some(rest) = arg.strip_prefix("--seccomp-profile=") {
            match SeccompProfile::parse(rest) {
                Some(p) => {
                    profile = p;
                    i += 1;
                }
                None => {
                    eprintln!(
                        "sandbox_helper: invalid --seccomp-profile value: {rest}"
                    );
                    process::exit(2);
                }
            }
        } else if arg == "--strict-seccomp" || arg == "--strict" {
            profile = SeccompProfile::Strict;
            i += 1;
        } else {
            i += 1;
        }
    }
    profile
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() {
        usage();
        process::exit(2);
    }
    match args[0].as_str() {
        "--check" => {
            let json = args.iter().any(|a| a == "--json");
            let profile = parse_profile_flag(&args[1..]);
            if json {
                println!("{}", probe_json(profile));
            } else {
                println!("{}", probe_human(profile));
            }
            process::exit(0);
        }
        "--self-test" => {
            let json = args.iter().any(|a| a == "--json");
            let profile = parse_profile_flag(&args[1..]);
            let report = run_self_test(profile);
            if json {
                println!("{}", self_test_json(&report));
            } else {
                println!("{}", self_test_human(&report));
            }
            // Honest reporting: exit 0 even when the environment blocks
            // seccomp/PRoot denies filter installation; callers parse JSON.
            process::exit(0);
        }
        "--run" => run_command(&args[1..]),
        "--command" => run_command(&args[1..]),
        "--supervise" => run_supervisor(&args[1..]),
        "--worker" => run_worker(&args[1..]),
        "--help" | "-h" => {
            usage();
            process::exit(0);
        }
        other => {
            eprintln!("sandbox_helper: unknown argument: {other}");
            usage();
            process::exit(2);
        }
    }
}

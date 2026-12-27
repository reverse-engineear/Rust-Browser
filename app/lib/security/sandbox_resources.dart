// Resource limits and helper option model for sandboxed renderer workers.
//
// `SandboxResourceLimits` is the Dart-side source of truth for the per-worker
// OS resource flags understood by `sandbox_helper --worker` and
// `sandbox_helper --supervise`:
//
//   --unshare-net / --unshare-mount / --unshare-user
//   --ro-path DIR / --rw-path DIR / --hide-path DIR
//   --no-new-privs
//   --deny-gpu / --deny-net
//   --seccomp-profile default|strict|renderer
//   --root DIR / --require-isolation
//   --rlimit-nofile N / --rlimit-nproc N / --max-memory-mb N
//   --cwd DIR
//
// The helper applies namespaces best-effort (PRoot/containers may deny
// unshare) unless `requireIsolation` fails closed, enforces the selected
// seccomp profile, and fails closed on requested rlimits/cwd it cannot
// install. The Dart layer validates inputs before they reach the helper.

import 'dart:convert';

/// Seccomp BPF profile selected for a sandboxed worker.
///
/// [defaultProfile] keeps the historical small deny-list, [strict] adds
/// dangerous kernel surfaces (io_uring, mount API, pidfd, clock/reboot, ...),
/// and [renderer] is strict plus unconditional network syscall denial.
enum SandboxSeccompProfile {
  defaultProfile,
  strict,
  renderer;

  String get wireName => this == SandboxSeccompProfile.defaultProfile
      ? 'default'
      : name;

  static SandboxSeccompProfile parse(
    Object? raw, {
    SandboxSeccompProfile fallback = SandboxSeccompProfile.strict,
  }) {
    final value = raw?.toString().trim().toLowerCase();
    switch (value) {
      case 'default':
      case 'defaultprofile':
        return SandboxSeccompProfile.defaultProfile;
      case 'strict':
        return SandboxSeccompProfile.strict;
      case 'renderer':
        return SandboxSeccompProfile.renderer;
      default:
        return fallback;
    }
  }
}

/// Network namespace mode for a sandboxed worker.
enum SandboxNetMode {
  /// Request `unshare(CLONE_NEWNET)` so only loopback remains available.
  isolated,

  /// Keep the host network namespace (helper may still be constrained by
  /// outer container/PRoot policy; broker policy still gates IPC methods).
  host,
}

const int maxResourcePathCount = 64;
const int maxRlimitValue = 1048576;
const int maxMemoryMbLimit = 1048576;

/// Validates and canonicalizes an absolute POSIX path without `..` segments.
/// Returns `null` for relative, empty, NUL/control-containing or escaping paths.
String? canonicalizeResourcePath(String raw) {
  final path = raw.trim();
  if (path.isEmpty) return null;
  if (!path.startsWith('/')) return null;
  if (path.codeUnits.any((c) => c == 0 || c < 0x20 || c == 0x7f)) return null;
  final segments = <String>[];
  for (final segment in path.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') return null;
    segments.add(segment);
  }
  return segments.isEmpty ? '/' : '/${segments.join('/')}';
}

/// Whether [candidate] is equal to or nested under any root in [roots].
bool isPathWithinRoots(String candidate, Iterable<String> roots) {
  final normalized = canonicalizeResourcePath(candidate);
  if (normalized == null) return false;
  for (final rawRoot in roots) {
    final root = canonicalizeResourcePath(rawRoot);
    if (root == null) continue;
    if (root == '/') return true;
    if (normalized == root) return true;
    if (normalized.startsWith('$root/')) return true;
  }
  return false;
}

/// Resource limits/options for one isolated renderer worker.
class SandboxResourceLimits {
  /// RLIMIT_AS in MiB (`--max-memory-mb`).
  final int? maxMemoryMb;

  /// RLIMIT_NOFILE (`--rlimit-nofile`).
  final int? maxOpenFiles;

  /// RLIMIT_NPROC (`--rlimit-nproc`).
  final int? maxProcesses;

  /// Read-only bind paths (`--ro-path`).
  final List<String> roPaths;

  /// Read-write bind paths (`--rw-path`).
  final List<String> rwPaths;

  /// Network namespace mode (`--unshare-net` when [SandboxNetMode.isolated]).
  final SandboxNetMode netMode;

  /// Request `unshare(CLONE_NEWNS)` + private mounts + ro/rw binds.
  final bool unshareMount;

  /// Request `unshare(CLONE_NEWUSER)` before mount/net namespaces.
  final bool unshareUser;

  /// Request `PR_SET_NO_NEW_PRIVS`. The helper always requires this to be true.
  final bool noNewPrivs;

  /// Request the helper's `--deny-gpu` device policy: hides `/dev/dri` behind
  /// an empty tmpfs when a mount namespace is active (best-effort with an
  /// honest warning when unavailable).
  final bool denyGpu;

  /// Deny network syscalls in seccomp (`--deny-net`). Implied by
  /// [SandboxNetMode.isolated] and [SandboxSeccompProfile.renderer] on the
  /// helper side; defaults to true for renderer workers.
  final bool denyNet;

  /// Seccomp BPF profile (`--seccomp-profile`).
  final SandboxSeccompProfile seccompProfile;

  /// Fail closed if any requested isolation step (namespaces, bind/hide paths,
  /// root confinement, deny-gpu) cannot be applied (`--require-isolation`).
  final bool requireIsolation;

  /// Optional filesystem root for chroot/pivot_root confinement (`--root`).
  final String? root;

  /// Directories hidden behind empty tmpfs mounts (`--hide-path`).
  final List<String> hidePaths;

  /// Working directory for the worker command (`--cwd`).
  final String? cwd;

  SandboxResourceLimits({
    this.maxMemoryMb,
    this.maxOpenFiles,
    this.maxProcesses,
    List<String> roPaths = const [],
    List<String> rwPaths = const [],
    List<String> hidePaths = const [],
    this.netMode = SandboxNetMode.isolated,
    this.unshareMount = true,
    this.unshareUser = true,
    this.noNewPrivs = true,
    this.denyGpu = true,
    this.denyNet = true,
    this.seccompProfile = SandboxSeccompProfile.strict,
    this.requireIsolation = false,
    this.root,
    this.cwd,
  })  : roPaths = List.unmodifiable(roPaths),
        rwPaths = List.unmodifiable(rwPaths),
        hidePaths = List.unmodifiable(hidePaths);

  /// Default renderer limits: isolated network/mount/user namespaces, no
  /// explicit rlimits (the host can supply explicit limits).
  factory SandboxResourceLimits.defaults() => SandboxResourceLimits();

  factory SandboxResourceLimits.fromJson(Map<String, dynamic> json) {
    List<String> strings(Object? raw) {
      if (raw is! List) return const [];
      return raw.map((e) => e.toString()).toList();
    }

    int? integer(Object? raw) {
      if (raw == null) return null;
      if (raw is int) return raw;
      if (raw is num && raw.isFinite) return raw.toInt();
      final parsed = int.tryParse(raw.toString());
      return parsed;
    }

    final rawNet = (json['netMode'] ?? json['net_mode'])?.toString();
    final netMode = rawNet == null
        ? (json['unshareNet'] == false || json['unshare_net'] == false
            ? SandboxNetMode.host
            : SandboxNetMode.isolated)
        : (rawNet == 'host' ? SandboxNetMode.host : SandboxNetMode.isolated);
    return SandboxResourceLimits(
      maxMemoryMb: integer(json['maxMemoryMb'] ?? json['max_memory_mb']),
      maxOpenFiles: integer(json['maxOpenFiles'] ??
          json['rlimitNofile'] ??
          json['rlimit_nofile']),
      maxProcesses: integer(json['maxProcesses'] ??
          json['rlimitNproc'] ??
          json['rlimit_nproc']),
      roPaths: strings(json['roPaths'] ?? json['ro_paths']),
      rwPaths: strings(json['rwPaths'] ?? json['rw_paths']),
      hidePaths: strings(json['hidePaths'] ?? json['hide_paths']),
      netMode: netMode,
      unshareMount: json['unshareMount'] != false &&
          json['unshare_mount'] != false,
      unshareUser:
          json['unshareUser'] != false && json['unshare_user'] != false,
      noNewPrivs:
          json['noNewPrivs'] != false && json['no_new_privs'] != false,
      denyGpu: json['denyGpu'] != false && json['deny_gpu'] != false,
      denyNet: json['denyNet'] != false && json['deny_net'] != false,
      seccompProfile: SandboxSeccompProfile.parse(
        json['seccompProfile'] ?? json['seccomp_profile'],
      ),
      requireIsolation: json['requireIsolation'] == true ||
          json['require_isolation'] == true,
      root: json['root'] is String ? json['root'] as String : null,
      cwd: json['cwd']?.toString(),
    );
  }

  bool get unshareNet => netMode == SandboxNetMode.isolated;

  /// Returns validation errors; empty when valid.
  List<String> validate() {
    final errors = <String>[];
    void checkLimit(String label, int? value, int max) {
      if (value == null) return;
      if (value < 1 || value > max) {
        errors.add('$label must be between 1 and $max (got $value)');
      }
    }

    checkLimit('maxMemoryMb', maxMemoryMb, maxMemoryMbLimit);
    checkLimit('maxOpenFiles', maxOpenFiles, maxRlimitValue);
    checkLimit('maxProcesses', maxProcesses, maxRlimitValue);

    if (roPaths.length > maxResourcePathCount) {
      errors.add('roPaths has too many entries (max $maxResourcePathCount)');
    }
    if (rwPaths.length > maxResourcePathCount) {
      errors.add('rwPaths has too many entries (max $maxResourcePathCount)');
    }
    if (hidePaths.length > maxResourcePathCount) {
      errors.add('hidePaths has too many entries (max $maxResourcePathCount)');
    }
    for (final path in roPaths) {
      if (canonicalizeResourcePath(path) == null) {
        errors.add('roPaths entry must be absolute without "..": $path');
      }
    }
    for (final path in rwPaths) {
      if (canonicalizeResourcePath(path) == null) {
        errors.add('rwPaths entry must be absolute without "..": $path');
      }
    }
    for (final path in hidePaths) {
      if (canonicalizeResourcePath(path) == null) {
        errors.add('hidePaths entry must be absolute without "..": $path');
      }
    }
    final roCanonical = roPaths
        .map(canonicalizeResourcePath)
        .whereType<String>()
        .toSet();
    for (final path in rwPaths) {
      final canonical = canonicalizeResourcePath(path);
      if (canonical != null && roCanonical.contains(canonical)) {
        errors.add('path cannot be both read-only and read-write: $path');
      }
    }
    if (root != null && canonicalizeResourcePath(root!) == null) {
      errors.add('root must be an absolute path without "..": $root');
    }
    if (cwd != null && canonicalizeResourcePath(cwd!) == null) {
      errors.add('cwd must be an absolute path without "..": $cwd');
    }
    if (root != null &&
        cwd != null &&
        canonicalizeResourcePath(root!) != null &&
        !isPathWithinRoots(cwd!, [root!])) {
      errors.add('cwd must be within root: $cwd (root=$root)');
    }
    if (!noNewPrivs) {
      errors.add('noNewPrivs cannot be disabled for sandboxed workers');
    }
    return errors;
  }

  bool get isValid => validate().isEmpty;

  void ensureValid() {
    final errors = validate();
    if (errors.isNotEmpty) {
      throw ArgumentError('Invalid SandboxResourceLimits: ${errors.join('; ')}');
    }
  }

  SandboxResourceLimits copyWith({
    int? maxMemoryMb,
    bool clearMaxMemoryMb = false,
    int? maxOpenFiles,
    bool clearMaxOpenFiles = false,
    int? maxProcesses,
    bool clearMaxProcesses = false,
    List<String>? roPaths,
    List<String>? rwPaths,
    List<String>? hidePaths,
    SandboxNetMode? netMode,
    bool? unshareMount,
    bool? unshareUser,
    bool? noNewPrivs,
    bool? denyGpu,
    bool? denyNet,
    SandboxSeccompProfile? seccompProfile,
    bool? requireIsolation,
    String? root,
    bool clearRoot = false,
    String? cwd,
    bool clearCwd = false,
  }) {
    return SandboxResourceLimits(
      maxMemoryMb:
          clearMaxMemoryMb ? null : (maxMemoryMb ?? this.maxMemoryMb),
      maxOpenFiles:
          clearMaxOpenFiles ? null : (maxOpenFiles ?? this.maxOpenFiles),
      maxProcesses:
          clearMaxProcesses ? null : (maxProcesses ?? this.maxProcesses),
      roPaths: roPaths ?? this.roPaths,
      rwPaths: rwPaths ?? this.rwPaths,
      hidePaths: hidePaths ?? this.hidePaths,
      netMode: netMode ?? this.netMode,
      unshareMount: unshareMount ?? this.unshareMount,
      unshareUser: unshareUser ?? this.unshareUser,
      noNewPrivs: noNewPrivs ?? this.noNewPrivs,
      denyGpu: denyGpu ?? this.denyGpu,
      denyNet: denyNet ?? this.denyNet,
      seccompProfile: seccompProfile ?? this.seccompProfile,
      requireIsolation: requireIsolation ?? this.requireIsolation,
      root: clearRoot ? null : (root ?? this.root),
      cwd: clearCwd ? null : (cwd ?? this.cwd),
    );
  }

  /// Dart-facing JSON description.
  Map<String, dynamic> toJson() => {
        'maxMemoryMb': maxMemoryMb,
        'maxOpenFiles': maxOpenFiles,
        'maxProcesses': maxProcesses,
        'roPaths': roPaths,
        'rwPaths': rwPaths,
        'hidePaths': hidePaths,
        'netMode': netMode.name,
        'unshareNet': unshareNet,
        'unshareMount': unshareMount,
        'unshareUser': unshareUser,
        'noNewPrivs': noNewPrivs,
        'denyGpu': denyGpu,
        'denyNet': denyNet,
        'seccompProfile': seccompProfile.wireName,
        'requireIsolation': requireIsolation,
        if (root != null) 'root': root,
        if (cwd != null) 'cwd': cwd,
        'helperArgs': toHelperArgs(),
      };

  /// JSON object accepted by `sandbox_helper` worker/supervisor options.
  /// Only includes keys the Rust helper understands.
  Map<String, dynamic> toHelperOptionsJson() => {
        'unshareNet': unshareNet,
        'unshareMount': unshareMount,
        'unshareUser': unshareUser,
        'roPaths': roPaths,
        'rwPaths': rwPaths,
        if (hidePaths.isNotEmpty) 'hidePaths': hidePaths,
        'noNewPrivs': noNewPrivs,
        'denyGpu': denyGpu,
        'denyNet': denyNet,
        'seccompProfile': seccompProfile.wireName,
        'requireIsolation': requireIsolation,
        if (root != null) 'root': root,
        if (maxOpenFiles != null) 'rlimitNofile': maxOpenFiles,
        if (maxProcesses != null) 'rlimitNproc': maxProcesses,
        if (maxMemoryMb != null) 'maxMemoryMb': maxMemoryMb,
        if (cwd != null) 'cwd': cwd,
      };

  /// Builds the resource flags for direct `sandbox_helper --worker` usage.
  List<String> toHelperArgs() {
    ensureValid();
    return <String>[
      if (unshareNet) '--unshare-net',
      if (unshareMount) '--unshare-mount',
      if (unshareUser) '--unshare-user',
      if (noNewPrivs) '--no-new-privs',
      if (denyGpu) '--deny-gpu',
      if (denyNet) '--deny-net',
      '--seccomp-profile',
      seccompProfile.wireName,
      if (root != null) ...['--root', root!],
      if (requireIsolation) '--require-isolation',
      for (final path in roPaths) ...['--ro-path', path],
      for (final path in rwPaths) ...['--rw-path', path],
      for (final path in hidePaths) ...['--hide-path', path],
      if (maxOpenFiles != null) ...['--rlimit-nofile', '$maxOpenFiles'],
      if (maxProcesses != null) ...['--rlimit-nproc', '$maxProcesses'],
      if (maxMemoryMb != null) ...['--max-memory-mb', '$maxMemoryMb'],
      if (cwd != null) ...['--cwd', cwd!],
    ];
  }

  /// Builds `<resource flags> -- <command...>` for direct helper worker
  /// invocation.
  List<String> buildWorkerArgs(List<String> command) {
    if (command.isEmpty || command.any((a) => a.isEmpty)) {
      throw ArgumentError.value(
        command,
        'command',
        'must be non-empty and contain no empty args',
      );
    }
    return <String>[...toHelperArgs(), '--', ...command];
  }

  /// Builds the command array handed to `SandboxSupervisor.launchWorker`.
  ///
  /// The helper supervisor passes the array to `--worker -- <command...>`.
  /// `sandbox_helper` recognizes the leading `--worker-options` header and
  /// consumes it before spawning the sandboxed worker, which lets the Dart
  /// supervisor propagate per-renderer resource options without changing the
  /// shared control protocol.
  List<String> buildSupervisedCommand(List<String> command) {
    if (command.isEmpty || command.any((a) => a.isEmpty)) {
      throw ArgumentError.value(
        command,
        'command',
        'must be non-empty and contain no empty args',
      );
    }
    ensureValid();
    return <String>[
      '--worker-options',
      jsonEncode(toHelperOptionsJson()),
      '--',
      ...command,
    ];
  }

  @override
  String toString() =>
      'SandboxResourceLimits(memoryMb=$maxMemoryMb, openFiles=$maxOpenFiles, '
      'processes=$maxProcesses, net=${netMode.name}, '
      'seccomp=${seccompProfile.wireName}, denyNet=$denyNet, '
      'requireIsolation=$requireIsolation, ro=${roPaths.length}, '
      'rw=${rwPaths.length})';
}

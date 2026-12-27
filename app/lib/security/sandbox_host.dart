// Host-side OS sandbox manager for the Flutter shell.
//
// Wraps the std-only Rust `sandbox_helper` Linux binary:
//  - [SandboxHost.probe] runs `sandbox_helper --check --json` (5s timeout)
//    and records a [SandboxHostProbe] with honest capability flags.
//  - [SandboxHost.buildLaunchCommand] validates a [SandboxProfile] against the
//    active [SandboxPolicy]/[SandboxEnforcer] and produces either a helper
//    wrapped command (`sandbox_helper --run -- <cmd...>`) or a direct command
//    with `enforced=false` and a fallback reason.
//  - [SandboxHost.launch] / [SandboxHost.runToCompletion] start processes via
//    `Process.start`, track pids, enforce timeouts, and record a bounded audit
//    log. Unit tests can inject a fake runner/process starter.
//
// The helper enforces no_new_privs + a selectable seccomp profile
// (default/strict/renderer) plus optional resource isolation flags passed via
// [SandboxResourceLimits] (`--run` flags: namespaces, mounts/hide paths,
// root confinement, rlimits, cwd, deny-net/deny-gpu, require-isolation).
// Direct [SandboxProfile] launches without resources still wrap with the
// helper's default seccomp profile; capability/isolation gaps fall back
// honestly with `enforced=false` (or throw with `requireEnforcement`). See
// docs/os_sandbox.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'sandbox_policy.dart';
import 'sandbox_resources.dart';

/// Exception thrown for host sandbox configuration or launch failures.
class SandboxHostException implements Exception {
  final String message;
  const SandboxHostException(this.message);

  @override
  String toString() => 'SandboxHostException: $message';
}

/// Result of invoking the helper's `--check --json` probe.
class SandboxHostProbe {
  final bool helperAvailable;
  final bool noNewPrivs;
  final bool seccomp;
  final bool namespaces;
  final String arch;
  final String rawOutput;
  final String? helperPath;
  final String kernel;
  final String rustVersion;
  final String? error;
  final Map<String, bool> namespaceSupport;
  final Map<String, bool> seccompProfiles;
  final String seccompProfile;
  final bool denyNetSupported;
  final bool rootConfinement;
  final bool requireIsolationSupported;
  final List<String> workerOptions;

  const SandboxHostProbe({
    required this.helperAvailable,
    required this.noNewPrivs,
    required this.seccomp,
    required this.namespaces,
    this.arch = '',
    this.rawOutput = '',
    this.helperPath,
    this.kernel = '',
    this.rustVersion = '',
    this.error,
    this.namespaceSupport = const {},
    this.seccompProfiles = const {},
    this.seccompProfile = 'default',
    this.denyNetSupported = false,
    this.rootConfinement = false,
    this.requireIsolationSupported = false,
    this.workerOptions = const [],
  });

  factory SandboxHostProbe.unavailable({
    String? error,
    String? helperPath,
    String rawOutput = '',
  }) {
    return SandboxHostProbe(
      helperAvailable: false,
      noNewPrivs: false,
      seccomp: false,
      namespaces: false,
      rawOutput: rawOutput,
      helperPath: helperPath,
      error: error,
    );
  }

  bool supportsNamespace(String name) {
    if (namespaceSupport.containsKey(name)) {
      return namespaceSupport[name] ?? false;
    }
    return namespaces;
  }

  bool supportsSeccompProfile(SandboxSeccompProfile profile) {
    if (profile == SandboxSeccompProfile.defaultProfile) {
      return seccomp;
    }
    final wire = profile.wireName;
    if (seccompProfiles.containsKey(wire)) {
      return seccompProfiles[wire] ?? false;
    }
    return false;
  }

  /// Parses helper JSON non-fatally; missing/invalid fields become false.
  factory SandboxHostProbe.fromJson(
    Map<String, dynamic> json, {
    String rawOutput = '',
    String? helperPath,
  }) {
    var namespaces = false;
    final support = <String, bool>{};
    final detailRaw = json['namespaces_detail'];
    final nsRaw = json['namespaces'];
    final mapSource = detailRaw is Map
        ? detailRaw
        : (nsRaw is Map ? nsRaw : null);
    if (mapSource != null) {
      for (final entry in mapSource.entries) {
        support[entry.key.toString()] = _asBool(entry.value);
      }
    }
    if (nsRaw is bool) {
      namespaces = nsRaw;
    } else if (nsRaw is Map) {
      namespaces = nsRaw.values.any((v) => _asBool(v));
    }
    if (!namespaces) {
      final detail = json['namespaces_detail'];
      if (detail is Map) {
        namespaces = detail.values.any((v) => _asBool(v));
      }
    }
    if (support.isEmpty && namespaces) {
      for (final name in const ['user', 'mount', 'net', 'pid']) {
        support[name] = true;
      }
    }
    final capsRaw = json['helper_capabilities'];
    final caps = capsRaw is Map ? capsRaw : const <String, dynamic>{};
    final seccomp = json.containsKey('seccomp')
        ? _asBool(json['seccomp'])
        : (_asBool(json['seccomp_available']) &&
            _asBool(json['seccomp_filter_installable']));
    final profiles = <String, bool>{};
    final profilesRaw = json['seccomp_profiles'] ?? caps['seccompProfiles'];
    if (profilesRaw is Map) {
      for (final entry in profilesRaw.entries) {
        profiles[entry.key.toString()] = _asBool(entry.value);
      }
    } else if (seccomp) {
      profiles['default'] = true;
    }
    final workerOptions = <String>[];
    final rawOptions = caps['workerOptions'];
    if (rawOptions is List) {
      for (final item in rawOptions) {
        final text = item?.toString().trim() ?? '';
        if (text.isNotEmpty) workerOptions.add(text);
      }
    }
    final selectedProfile = (json['seccomp_profile'] ??
            caps['seccompProfile'] ??
            'default')
        .toString();
    return SandboxHostProbe(
      helperAvailable: true,
      noNewPrivs:
          _asBool(json['no_new_privs'] ?? json['noNewPrivs']),
      seccomp: seccomp,
      namespaces: namespaces,
      arch: json['arch']?.toString() ?? '',
      rawOutput: rawOutput,
      helperPath: helperPath,
      kernel: json['kernel']?.toString() ?? '',
      rustVersion: (json['rust_version'] ?? json['helper_version'])
              ?.toString() ??
          '',
      namespaceSupport: Map.unmodifiable(support),
      seccompProfiles: Map.unmodifiable(profiles),
      seccompProfile: selectedProfile,
      denyNetSupported:
          _asBool(json['deny_net'] ?? caps['denyNet']),
      rootConfinement:
          _asBool(json['root_confinement'] ?? caps['rootConfinement']),
      requireIsolationSupported:
          _asBool(json['require_isolation'] ?? caps['requireIsolation']),
      workerOptions: List.unmodifiable(workerOptions),
    );
  }

  Map<String, dynamic> toJson() => {
        'helperAvailable': helperAvailable,
        'noNewPrivs': noNewPrivs,
        'seccomp': seccomp,
        'namespaces': namespaces,
        'arch': arch,
        'kernel': kernel,
        'rustVersion': rustVersion,
        if (helperPath != null) 'helperPath': helperPath,
        if (error != null) 'error': error,
        if (namespaceSupport.isNotEmpty) 'namespaceSupport': namespaceSupport,
        if (seccompProfiles.isNotEmpty) 'seccompProfiles': seccompProfiles,
        'seccompProfile': seccompProfile,
        'denyNetSupported': denyNetSupported,
        'rootConfinement': rootConfinement,
        'requireIsolationSupported': requireIsolationSupported,
        if (workerOptions.isNotEmpty) 'workerOptions': workerOptions,
      };

  @override
  String toString() =>
      'SandboxHostProbe(available=$helperAvailable, noNewPrivs=$noNewPrivs, '
      'seccomp=$seccomp, namespaces=$namespaces, arch=$arch'
      '${error != null ? ', error=$error' : ''})';
}

/// Parsed result of a helper probe subprocess.
class SandboxCommandResult {
  final int exitCode;
  final String stdout;
  final String stderr;

  const SandboxCommandResult({
    required this.exitCode,
    this.stdout = '',
    this.stderr = '',
  });
}

/// Injected command runner used by [SandboxHost.probe].
typedef SandboxCommandRunner = Future<SandboxCommandResult> Function(
  String executable,
  List<String> arguments,
  Duration timeout,
);

/// Injected process starter used by [SandboxHost.launch].
typedef SandboxProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment,
  ProcessStartMode mode,
});

/// Planned command line and enforcement metadata.
class SandboxCommandPlan {
  final List<String> command;
  final bool enforced;
  final String? fallbackReason;
  final String? helperPath;
  final SandboxProfile profile;
  final ProcessRole role;
  final List<String> directCommand;
  final String? seccompProfile;
  final Map<String, dynamic>? requestedIsolation;

  SandboxCommandPlan({
    required List<String> command,
    required this.enforced,
    required this.profile,
    required this.role,
    required List<String> directCommand,
    this.fallbackReason,
    this.helperPath,
    this.seccompProfile,
    this.requestedIsolation,
  })  : command = List.unmodifiable(command),
        directCommand = List.unmodifiable(directCommand);

  Map<String, dynamic> toJson() => {
        'command': command,
        'directCommand': directCommand,
        'enforced': enforced,
        if (fallbackReason != null) 'fallbackReason': fallbackReason,
        if (helperPath != null) 'helperPath': helperPath,
        'role': role.name,
        'platform': profile.platform.name,
        if (seccompProfile != null) 'seccompProfile': seccompProfile,
        if (requestedIsolation != null) 'requestedIsolation': requestedIsolation,
      };

  @override
  String toString() =>
      'SandboxCommandPlan(enforced=$enforced, command=${command.join(' ')}'
      '${fallbackReason != null ? ', fallbackReason=$fallbackReason' : ''})';
}

/// Result of [SandboxHost.launch].
class SandboxLaunchResult {
  final Process? process;
  final int? pid;
  final bool enforced;
  final List<String> command;
  final SandboxCommandPlan? plan;
  final String? error;

  SandboxLaunchResult({
    required this.process,
    required this.pid,
    required this.enforced,
    required List<String> command,
    this.plan,
    this.error,
  }) : command = List.unmodifiable(command);

  bool get ok => process != null && error == null;

  Map<String, dynamic> toJson() => {
        'pid': pid,
        'enforced': enforced,
        'command': command,
        'ok': ok,
        if (error != null) 'error': error,
      };

  @override
  String toString() =>
      'SandboxLaunchResult(ok=$ok, pid=$pid, enforced=$enforced'
      '${error != null ? ', error=$error' : ''})';
}

/// Result of [SandboxHost.runToCompletion].
class SandboxRunResult {
  final SandboxLaunchResult launch;
  final int? exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;
  final String? error;
  final Duration elapsed;

  const SandboxRunResult({
    required this.launch,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.timedOut,
    required this.elapsed,
    this.error,
  });

  bool get ok => error == null && !timedOut && exitCode == 0;

  Map<String, dynamic> toJson() => {
        'launch': launch.toJson(),
        'exitCode': exitCode,
        'stdout': stdout,
        'stderr': stderr,
        'timedOut': timedOut,
        'ok': ok,
        'elapsedMs': elapsed.inMilliseconds,
        if (error != null) 'error': error,
      };
}

/// One entry in the host audit log.
class SandboxHostAuditEntry {
  final DateTime timestamp;
  final String action;
  final bool allowed;
  final String detail;
  final int? pid;
  final ProcessRole? role;
  final bool? enforced;

  const SandboxHostAuditEntry({
    required this.timestamp,
    required this.action,
    required this.allowed,
    required this.detail,
    this.pid,
    this.role,
    this.enforced,
  });

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toUtc().toIso8601String(),
        'action': action,
        'allowed': allowed,
        'detail': detail,
        if (pid != null) 'pid': pid,
        if (role != null) 'role': role!.name,
        if (enforced != null) 'enforced': enforced,
      };

  @override
  String toString() =>
      'SandboxHostAuditEntry($action allowed=$allowed'
      '${pid != null ? ' pid=$pid' : ''}'
      '${enforced != null ? ' enforced=$enforced' : ''}: $detail)';
}

/// Host manager that probes and launches commands through `sandbox_helper`.
class SandboxHost {
  final SandboxPolicy policy;
  final SandboxEnforcer enforcer;
  final String? configuredHelperPath;
  final int maxAuditEntries;
  final SandboxCommandRunner _runner;
  final SandboxProcessStarter _starter;
  final DateTime Function() _clock;

  final List<SandboxHostAuditEntry> _audit = [];
  final Map<int, Process> _activeProcesses = {};
  SandboxHostProbe? _lastProbe;
  String? _lastError;
  bool _disposed = false;

  SandboxHost({
    SandboxPolicy? policy,
    SandboxEnforcer? enforcer,
    String? helperPath,
    SandboxCommandRunner? runner,
    SandboxProcessStarter? starter,
    this.maxAuditEntries = 128,
    DateTime Function()? clock,
  })  : policy = policy ?? SandboxPolicy.current(),
        enforcer = enforcer ??
            SandboxEnforcer(
              policy: policy ?? SandboxPolicy.current(),
              backend: InMemorySandboxBackend(),
            ),
        configuredHelperPath = helperPath,
        _runner = runner ?? _defaultRunner,
        _starter = starter ?? _defaultStarter,
        _clock = clock ?? DateTime.now;

  static const Duration defaultProbeTimeout = Duration(seconds: 5);

  bool get isDisposed => _disposed;
  SandboxHostProbe? get lastProbe => _lastProbe;
  String? get lastError => _lastError;
  int get activeProcessCount => _activeProcesses.length;
  List<SandboxHostAuditEntry> get auditLog => List.unmodifiable(_audit);

  /// Resolves the helper binary path from `SANDBOX_HELPER` or
  /// `engine/target/{debug,release}/sandbox_helper` relative to cwd/parent.
  String? get helperPath {
    final configured = configuredHelperPath?.trim();
    if (configured != null && configured.isNotEmpty) return configured;
    final fromEnv = Platform.environment['SANDBOX_HELPER']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
    final cwd = Directory.current.path;
    for (final root in <String>[cwd, '$cwd/..']) {
      for (final config in const ['debug', 'release']) {
        final candidate = '$root/engine/target/$config/sandbox_helper';
        if (File(candidate).existsSync()) return candidate;
      }
    }
    return null;
  }

  /// Runs `sandbox_helper --check --json` with a 5-second timeout and parses
  /// the JSON non-fatally. Never throws for missing helper or bad JSON.
  Future<SandboxHostProbe> probe({Duration timeout = defaultProbeTimeout}) async {
    _ensureNotDisposed();
    final path = helperPath;
    if (path == null) {
      final unavailable = SandboxHostProbe.unavailable(
        error: 'sandbox_helper not found (set SANDBOX_HELPER or build '
            'engine/target/debug/sandbox_helper)',
      );
      _lastProbe = unavailable;
      _record(
        action: 'probe',
        allowed: false,
        detail: unavailable.error!,
      );
      return unavailable;
    }
    try {
      final result = await _runner(path, const ['--check', '--json'], timeout);
      final raw = result.stdout.trim();
      if (result.exitCode != 0) {
        final unavailable = SandboxHostProbe.unavailable(
          error: 'sandbox_helper exited with ${result.exitCode}'
              '${result.stderr.trim().isNotEmpty ? ': ${result.stderr.trim()}' : ''}',
          helperPath: path,
          rawOutput: raw,
        );
        _lastProbe = unavailable;
        _lastError = unavailable.error;
        _record(
          action: 'probe',
          allowed: false,
          detail: unavailable.error!,
        );
        return unavailable;
      }
      Map<String, dynamic>? decodedMap;
      String? parseError;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decodedMap = Map<String, dynamic>.from(decoded);
        } else {
          parseError = 'sandbox_helper --check --json returned non-object JSON';
        }
      } catch (error) {
        parseError = 'invalid JSON from sandbox_helper: $error';
      }
      if (decodedMap == null) {
        final unparsed = SandboxHostProbe(
          helperAvailable: true,
          noNewPrivs: false,
          seccomp: false,
          namespaces: false,
          rawOutput: raw,
          helperPath: path,
          error: parseError,
        );
        _lastProbe = unparsed;
        _lastError = parseError;
        _record(
          action: 'probe',
          allowed: false,
          detail: parseError ?? 'unparseable probe output',
        );
        return unparsed;
      }
      final probe = SandboxHostProbe.fromJson(
        decodedMap,
        rawOutput: raw,
        helperPath: path,
      );
      _lastProbe = probe;
      _record(
        action: 'probe',
        allowed: true,
        detail: 'arch=${probe.arch} noNewPrivs=${probe.noNewPrivs} '
            'seccomp=${probe.seccomp} profile=${probe.seccompProfile} '
            'namespaces=${probe.namespaces}',
      );
      return probe;
    } catch (error) {
      final unavailable = SandboxHostProbe.unavailable(
        error: 'sandbox_helper probe failed: $error',
        helperPath: path,
      );
      _lastProbe = unavailable;
      _lastError = unavailable.error;
      _record(
        action: 'probe',
        allowed: false,
        detail: unavailable.error!,
      );
      return unavailable;
    }
  }

  /// Validates [profile]/[role] via [SandboxPolicy]/[SandboxEnforcer] and
  /// returns a command plan. Uses `helperPath --run -- <executableArgs>` when
  /// the helper is available and the profile requests noNewPrivs/seccomp and
  /// the probe reports those features supported; otherwise falls back to a
  /// direct command with `enforced=false` and a [SandboxCommandPlan.fallbackReason].
  ///
  /// Throws [ArgumentError] for empty [executableArgs], and
  /// [SandboxEscalationException] or [SandboxHostException] for invalid
  /// profiles/roles or when [requireEnforcement] is true and enforcement is
  /// unavailable.
  SandboxCommandPlan buildLaunchCommand(
    SandboxProfile profile,
    ProcessRole role,
    List<String> executableArgs, {
    SandboxHostProbe? probe,
    bool requireEnforcement = false,
    int processId = 1,
    String? origin,
    Set<SandboxCapability> requestedCapabilities = const {},
    bool usesNetworkBroker = false,
    SandboxResourceLimits? resources,
  }) {
    _ensureNotDisposed();
    if (executableArgs.isEmpty || executableArgs.any((a) => a.isEmpty)) {
      throw ArgumentError.value(
        executableArgs,
        'executableArgs',
        'must contain a non-empty executable and no empty arguments',
      );
    }
    final errors = <String>[];
    if (profile.role != role) {
      errors.add('profile role ${profile.role.name} does not match '
          'requested role ${role.name}');
    }
    if (profile.platform != policy.platform) {
      errors.add('profile platform ${profile.platform.name} does not match '
          'policy platform ${policy.platform.name}');
    }
    if (policy.platform != SandboxPlatform.linux &&
        policy.platform != SandboxPlatform.android) {
      errors.add('sandbox_helper supports linux/android, got '
          '${policy.platform.name}');
    }
    errors.addAll(profile.validate());
    if (resources != null) {
      errors.addAll(resources.validate());
    }
    final policyProfile = policy.maybeProfileFor(role);
    if (policyProfile == null) {
      errors.add('policy has no profile for role ${role.name}');
    }
    if (errors.isNotEmpty) {
      final message = errors.join('; ');
      _record(
        action: 'buildCommand',
        allowed: false,
        detail: message,
        role: role,
      );
      throw SandboxEscalationException(message);
    }

    final request = SandboxLaunchRequest(
      processId: processId,
      role: role,
      platform: policy.platform,
      executable: executableArgs.first,
      args: executableArgs.sublist(1),
      origin: origin,
      requestedCapabilities: requestedCapabilities,
      usesNetworkBroker: usesNetworkBroker,
    );
    final decision = enforcer.evaluateLaunch(request);
    if (!decision.allowed) {
      _record(
        action: 'buildCommand',
        allowed: false,
        detail: decision.detail,
        role: role,
      );
      throw SandboxEscalationException(decision.detail);
    }

    final direct = List<String>.from(executableArgs);
    final resourceNeedsHelper = resources != null &&
        (resources.unshareNet ||
            resources.unshareMount ||
            resources.unshareUser ||
            resources.roPaths.isNotEmpty ||
            resources.rwPaths.isNotEmpty ||
            resources.hidePaths.isNotEmpty ||
            resources.denyGpu ||
            resources.denyNet ||
            resources.requireIsolation ||
            resources.root != null);
    final needsHelper =
        profile.seccomp || profile.noNewPrivs || resourceNeedsHelper;
    final activeProbe = probe ?? _lastProbe;
    final probePath = activeProbe?.helperPath;
    final resolvedHelper = (probePath != null && probePath.isNotEmpty)
        ? probePath
        : helperPath;

    String? fallbackReason;
    if (!needsHelper) {
      fallbackReason = 'profile does not request noNewPrivs or seccomp';
    } else if (activeProbe == null) {
      fallbackReason = 'helper probe not run';
    } else if (!activeProbe.helperAvailable) {
      fallbackReason = activeProbe.error ?? 'sandbox helper unavailable';
    } else if (resolvedHelper == null || resolvedHelper.isEmpty) {
      fallbackReason = 'sandbox helper path unknown';
    } else if (profile.seccomp && !activeProbe.seccomp) {
      fallbackReason = 'helper reports seccomp unavailable';
    } else if (profile.noNewPrivs &&
        !profile.seccomp &&
        !activeProbe.noNewPrivs) {
      fallbackReason = 'helper reports no_new_privs unavailable';
    } else if (resources != null &&
        resources.seccompProfile != SandboxSeccompProfile.defaultProfile &&
        !activeProbe.supportsSeccompProfile(resources.seccompProfile)) {
      fallbackReason = 'helper reports seccomp profile '
          '${resources.seccompProfile.wireName} unavailable';
    } else if (resources != null && resources.requireIsolation) {
      fallbackReason = _isolationFallbackReason(activeProbe, resources);
    } else if (resources != null &&
        resources.denyNet &&
        !activeProbe.denyNetSupported) {
      fallbackReason = 'helper reports --deny-net unsupported';
    }

    if (fallbackReason == null) {
      final command = <String>[
        resolvedHelper!,
        '--run',
        if (resources != null) ...resources.toHelperArgs(),
        '--',
        ...executableArgs,
      ];
      final plan = SandboxCommandPlan(
        command: command,
        directCommand: direct,
        enforced: true,
        helperPath: resolvedHelper,
        profile: profile,
        role: role,
        seccompProfile: resources?.seccompProfile.wireName ??
            profile.seccompProfile,
        requestedIsolation: resources == null
            ? null
            : {
                'unshareUser': resources.unshareUser,
                'unshareMount': resources.unshareMount,
                'unshareNet': resources.unshareNet,
                'denyNet': resources.denyNet,
                'denyGpu': resources.denyGpu,
                'requireIsolation': resources.requireIsolation,
                if (resources.root != null) 'root': resources.root,
                if (resources.hidePaths.isNotEmpty)
                  'hidePaths': resources.hidePaths,
              },
      );
      _record(
        action: 'buildCommand',
        allowed: true,
        detail: 'enforced via $resolvedHelper'
            '${resources != null ? ' seccomp=${resources.seccompProfile.wireName} requireIsolation=${resources.requireIsolation}' : ''}',
        role: role,
        enforced: true,
      );
      return plan;
    }

    if (requireEnforcement) {
      final message = 'cannot enforce sandbox for ${role.name}: $fallbackReason';
      _lastError = message;
      _record(
        action: 'buildCommand',
        allowed: false,
        detail: message,
        role: role,
        enforced: false,
      );
      throw SandboxHostException(message);
    }
    final plan = SandboxCommandPlan(
      command: direct,
      directCommand: direct,
      enforced: false,
      fallbackReason: fallbackReason,
      helperPath: resolvedHelper,
      profile: profile,
      role: role,
      seccompProfile: resources?.seccompProfile.wireName ??
          profile.seccompProfile,
      requestedIsolation: resources == null
          ? null
          : {
              'unshareUser': resources.unshareUser,
              'unshareMount': resources.unshareMount,
              'unshareNet': resources.unshareNet,
              'denyNet': resources.denyNet,
              'denyGpu': resources.denyGpu,
              'requireIsolation': resources.requireIsolation,
              if (resources.root != null) 'root': resources.root,
              if (resources.hidePaths.isNotEmpty)
                'hidePaths': resources.hidePaths,
            },
    );
    _record(
      action: 'buildCommand',
      allowed: true,
      detail: 'direct fallback: $fallbackReason',
      role: role,
      enforced: false,
    );
    return plan;
  }

  static String? _isolationFallbackReason(
    SandboxHostProbe probe,
    SandboxResourceLimits resources,
  ) {
    if (!probe.requireIsolationSupported) {
      return 'helper reports --require-isolation unsupported';
    }
    if (resources.unshareUser && !probe.supportsNamespace('user')) {
      return 'helper reports user namespace unavailable';
    }
    if (resources.unshareMount && !probe.supportsNamespace('mount')) {
      return 'helper reports mount namespace unavailable';
    }
    if (resources.unshareNet && !probe.supportsNamespace('net')) {
      return 'helper reports net namespace unavailable';
    }
    if (resources.root != null && !probe.rootConfinement) {
      return 'helper reports root confinement unavailable';
    }
    if ((resources.roPaths.isNotEmpty ||
            resources.rwPaths.isNotEmpty ||
            resources.hidePaths.isNotEmpty) &&
        !probe.supportsNamespace('mount')) {
      return 'helper reports mount namespace unavailable for bind/hide paths';
    }
    if (resources.denyGpu && !probe.supportsNamespace('mount')) {
      return 'helper reports mount namespace unavailable for --deny-gpu';
    }
    if (resources.denyNet && !probe.denyNetSupported) {
      return 'helper reports --deny-net unsupported';
    }
    return null;
  }

  /// Starts [executableArgs] through the helper when possible, otherwise
  /// directly, using [Process.start] (or the injected starter).
  Future<SandboxLaunchResult> launch(
    SandboxProfile profile,
    ProcessRole role,
    List<String> executableArgs, {
    SandboxHostProbe? probe,
    bool requireEnforcement = false,
    int? processId,
    String? origin,
    Set<SandboxCapability> requestedCapabilities = const {},
    bool usesNetworkBroker = false,
    SandboxResourceLimits? resources,
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    ProcessStartMode mode = ProcessStartMode.normal,
    Duration? timeout,
  }) async {
    _ensureNotDisposed();
    SandboxCommandPlan plan;
    try {
      plan = buildLaunchCommand(
        profile,
        role,
        executableArgs,
        probe: probe,
        requireEnforcement: requireEnforcement,
        processId: processId ?? 1,
        origin: origin,
        requestedCapabilities: requestedCapabilities,
        usesNetworkBroker: usesNetworkBroker,
        resources: resources,
      );
    } catch (error) {
      final message = 'launch rejected: $error';
      _lastError = message;
      _record(
        action: 'launch',
        allowed: false,
        detail: message,
        role: role,
        enforced: false,
      );
      return SandboxLaunchResult(
        process: null,
        pid: null,
        enforced: false,
        command: executableArgs,
        error: message,
      );
    }

    Map<String, String>? effectiveEnvironment = environment;
    if (plan.enforced && timeout != null) {
      final merged = <String, String>{...?environment};
      merged['SANDBOX_TIMEOUT_SECS'] =
          (timeout.inMilliseconds / 1000).toStringAsFixed(3);
      effectiveEnvironment = merged;
    }

    try {
      final process = await _starter(
        plan.command.first,
        plan.command.sublist(1),
        workingDirectory: workingDirectory,
        environment: effectiveEnvironment,
        includeParentEnvironment: includeParentEnvironment,
        mode: mode,
      );
      _activeProcesses[process.pid] = process;
      _record(
        action: 'launch',
        allowed: true,
        detail: 'pid=${process.pid} enforced=${plan.enforced}'
            '${plan.fallbackReason != null ? ' fallback=${plan.fallbackReason}' : ''}',
        pid: process.pid,
        role: role,
        enforced: plan.enforced,
      );
      return SandboxLaunchResult(
        process: process,
        pid: process.pid,
        enforced: plan.enforced,
        command: plan.command,
        plan: plan,
      );
    } catch (error) {
      final message = 'failed to start ${plan.command.first}: $error';
      _lastError = message;
      _record(
        action: 'launch',
        allowed: false,
        detail: message,
        role: role,
        enforced: plan.enforced,
      );
      return SandboxLaunchResult(
        process: null,
        pid: null,
        enforced: plan.enforced,
        command: plan.command,
        plan: plan,
        error: message,
      );
    }
  }

  /// Launches and waits for completion, collecting stdout/stderr and killing
  /// the process with SIGKILL on timeout.
  Future<SandboxRunResult> runToCompletion(
    SandboxProfile profile,
    ProcessRole role,
    List<String> executableArgs, {
    Duration timeout = const Duration(seconds: 30),
    SandboxHostProbe? probe,
    bool requireEnforcement = false,
    int? processId,
    String? origin,
    Set<SandboxCapability> requestedCapabilities = const {},
    bool usesNetworkBroker = false,
    SandboxResourceLimits? resources,
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    ProcessStartMode mode = ProcessStartMode.normal,
  }) async {
    _ensureNotDisposed();
    final stopwatch = Stopwatch()..start();
    final launchResult = await launch(
      profile,
      role,
      executableArgs,
      probe: probe,
      requireEnforcement: requireEnforcement,
      processId: processId,
      origin: origin,
      requestedCapabilities: requestedCapabilities,
      usesNetworkBroker: usesNetworkBroker,
      resources: resources,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
      mode: mode,
      timeout: timeout,
    );
    final process = launchResult.process;
    if (process == null) {
      return SandboxRunResult(
        launch: launchResult,
        exitCode: null,
        stdout: '',
        stderr: '',
        timedOut: false,
        error: launchResult.error ?? 'launch failed',
        elapsed: stopwatch.elapsed,
      );
    }

    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();
    final outDone = process.stdout
        .transform(utf8.decoder)
        .listen(stdoutBuffer.write)
        .asFuture<void>();
    final errDone = process.stderr
        .transform(utf8.decoder)
        .listen(stderrBuffer.write)
        .asFuture<void>();

    var timedOut = false;
    int? exitCode;
    String? error;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      timedOut = true;
      process.kill(ProcessSignal.sigkill);
      try {
        exitCode = await process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        exitCode = -9;
      }
    } catch (caught) {
      error = 'wait failed: $caught';
    } finally {
      _activeProcesses.remove(process.pid);
    }
    try {
      await Future.wait<void>([outDone, errDone])
          .timeout(const Duration(milliseconds: 500));
    } catch (_) {
      // Output streams may stay open if the process was killed; keep what we
      // collected so far.
    }
    if (timedOut) {
      error = 'process ${process.pid} timed out after ${timeout.inSeconds}s';
    }
    if (exitCode == null && error == null) {
      error = 'process ${process.pid} exited without a status';
    }
    _record(
      action: timedOut ? 'timeout' : 'exit',
      allowed: !timedOut && error == null && exitCode == 0,
      detail: 'pid=${process.pid} exit=$exitCode',
      pid: process.pid,
      role: role,
      enforced: launchResult.enforced,
    );
    if (error != null) _lastError = error;
    return SandboxRunResult(
      launch: launchResult,
      exitCode: exitCode,
      stdout: stdoutBuffer.toString(),
      stderr: stderrBuffer.toString(),
      timedOut: timedOut,
      error: error,
      elapsed: stopwatch.elapsed,
    );
  }

  /// Kills active processes and marks the host disposed. Further launches/probes
  /// throw [SandboxHostException].
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final processes = _activeProcesses.values.toList();
    _activeProcesses.clear();
    for (final process in processes) {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Best-effort cleanup.
      }
    }
    _record(
      action: 'dispose',
      allowed: true,
      detail: 'killed ${processes.length} active process(es)',
    );
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw const SandboxHostException('SandboxHost has been disposed');
    }
  }

  void _record({
    required String action,
    required bool allowed,
    required String detail,
    int? pid,
    ProcessRole? role,
    bool? enforced,
  }) {
    _audit.add(SandboxHostAuditEntry(
      timestamp: _clock(),
      action: action,
      allowed: allowed,
      detail: detail,
      pid: pid,
      role: role,
      enforced: enforced,
    ));
    final limit = maxAuditEntries < 1 ? 1 : maxAuditEntries;
    while (_audit.length > limit) {
      _audit.removeAt(0);
    }
  }

  static Future<SandboxCommandResult> _defaultRunner(
    String executable,
    List<String> arguments,
    Duration timeout,
  ) async {
    final process = await Process.start(executable, arguments);
    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();
    final outDone = process.stdout
        .transform(utf8.decoder)
        .listen(stdoutBuffer.write)
        .asFuture<void>();
    final errDone = process.stderr
        .transform(utf8.decoder)
        .listen(stderrBuffer.write)
        .asFuture<void>();
    try {
      final code = await process.exitCode.timeout(timeout);
      try {
        await Future.wait<void>([outDone, errDone])
            .timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      return SandboxCommandResult(
        exitCode: code,
        stdout: stdoutBuffer.toString(),
        stderr: stderrBuffer.toString(),
      );
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(
        const Duration(seconds: 1),
        onTimeout: () => -9,
      );
      return SandboxCommandResult(
        exitCode: -9,
        stdout: stdoutBuffer.toString(),
        stderr: '${stderrBuffer.toString()}\nprobe timed out',
      );
    }
  }

  static Future<Process> _defaultStarter(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    ProcessStartMode mode = ProcessStartMode.normal,
  }) {
    return Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
      mode: mode,
    );
  }
}

bool _asBool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final lower = value.trim().toLowerCase();
    return lower == 'true' || lower == '1' || lower == 'yes';
  }
  return false;
}

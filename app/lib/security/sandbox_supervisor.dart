// Multi-process supervisor for sandboxed browser workers.
//
// `SandboxSupervisor` drives `sandbox_helper --supervise` over JSON lines
// (stdin/stdout) and manages worker processes keyed by site/role using
// `SiteInstanceManager` + `SandboxPolicy`. Each worker launched by the helper
// runs under `no_new_privs` + the seccomp deny-list (via helper `--worker`).
//
// When the helper is missing, does not report supervisor support, or fails to
// start, the supervisor degrades to a direct in-process fallback with
// `enforced=false`. The fallback still speaks JSON lines to the worker
// process but applies no kernel sandboxing.
//
// Features: injectable probe runner + process starter for tests, control
// request correlation/timeouts, worker message relay via [onMessage]/[messages],
// worker exit/crash detection with bounded exponential-backoff restarts, max
// process limit, protocol/oversize validation, bounded audit log, clean
// shutdown. There is no renderer-engine IPC wiring yet; see docs/os_sandbox.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'sandbox_host.dart'
    show SandboxCommandResult, SandboxCommandRunner, SandboxProcessStarter;
import 'sandbox_policy.dart';
import 'sandbox_protocol.dart';
import 'site_isolation.dart';

const int defaultSupervisorMaxProcs = 4;

class SandboxSupervisorException implements Exception {
  final String message;
  final String? code;

  const SandboxSupervisorException(this.message, {this.code});

  @override
  String toString() =>
      'SandboxSupervisorException${code != null ? '($code)' : ''}: $message';
}

/// Normalized supervisor mode.
enum SandboxSupervisorMode { helper, directFallback }

/// Result of probing `sandbox_helper --check --json`.
class SandboxSupervisorProbe {
  final bool helperAvailable;
  final bool supervisorSupported;
  final int protocolVersion;
  final bool noNewPrivs;
  final bool seccomp;
  final String arch;
  final String rawOutput;
  final String? helperPath;
  final String? error;

  const SandboxSupervisorProbe({
    required this.helperAvailable,
    required this.supervisorSupported,
    this.protocolVersion = 0,
    this.noNewPrivs = false,
    this.seccomp = false,
    this.arch = '',
    this.rawOutput = '',
    this.helperPath,
    this.error,
  });

  factory SandboxSupervisorProbe.unavailable({
    String? error,
    String? helperPath,
    String rawOutput = '',
  }) =>
      SandboxSupervisorProbe(
        helperAvailable: false,
        supervisorSupported: false,
        rawOutput: rawOutput,
        helperPath: helperPath,
        error: error,
      );

  factory SandboxSupervisorProbe.fromJson(
    Map<String, dynamic> json, {
    String rawOutput = '',
    String? helperPath,
  }) {
    var seccomp = false;
    if (json.containsKey('seccomp')) {
      seccomp = _asBool(json['seccomp']);
    } else {
      seccomp = _asBool(json['seccomp_available']) &&
          _asBool(json['seccomp_filter_installable']);
    }
    return SandboxSupervisorProbe(
      helperAvailable: true,
      supervisorSupported: _asBool(json['supervisor']),
      protocolVersion:
          _intOf(json['protocol_version'] ?? json['supervisor_protocol']) ?? 0,
      noNewPrivs: _asBool(json['no_new_privs'] ?? json['noNewPrivs']),
      seccomp: seccomp,
      arch: json['arch']?.toString() ?? '',
      rawOutput: rawOutput,
      helperPath: helperPath,
    );
  }

  bool get supported =>
      helperAvailable &&
      supervisorSupported &&
      protocolVersion >= sandboxProtocolVersion;

  Map<String, dynamic> toJson() => {
        'helperAvailable': helperAvailable,
        'supervisorSupported': supervisorSupported,
        'protocolVersion': protocolVersion,
        'noNewPrivs': noNewPrivs,
        'seccomp': seccomp,
        'arch': arch,
        if (helperPath != null) 'helperPath': helperPath,
        if (error != null) 'error': error,
      };

  @override
  String toString() =>
      'SandboxSupervisorProbe(available=$helperAvailable, '
      'supervisor=$supervisorSupported, protocol=$protocolVersion, '
      'seccomp=$seccomp${error != null ? ', error=$error' : ''})';
}

enum SandboxWorkerState { starting, running, exited, failed, killed }

/// Tracked supervised worker.
class SandboxWorker {
  final String id;
  final String siteKey;
  final ProcessRole role;
  final List<String> command;
  final Duration? timeout;
  final int? siteProcessId;
  final DateTime createdAt;
  final bool enforced;

  int? pid;
  SandboxWorkerState state;
  int restartCount;
  DateTime startedAt;
  DateTime? exitedAt;
  DateTime lastActivityAt;
  int? exitCode;
  int? signal;
  String? lastError;

  SandboxWorker({
    required this.id,
    required this.siteKey,
    required this.role,
    required List<String> command,
    required this.timeout,
    required this.createdAt,
    required this.startedAt,
    required this.lastActivityAt,
    required this.enforced,
    this.siteProcessId,
    this.pid,
    this.state = SandboxWorkerState.starting,
    this.restartCount = 0,
    this.exitedAt,
    this.exitCode,
    this.signal,
    this.lastError,
  }) : command = List.unmodifiable(command);

  bool get isActive =>
      state == SandboxWorkerState.starting ||
      state == SandboxWorkerState.running;

  Map<String, dynamic> toJson() => {
        'id': id,
        'siteKey': siteKey,
        'role': role.name,
        if (pid != null) 'pid': pid,
        'state': state.name,
        'command': command,
        if (timeout != null) 'timeoutMs': timeout!.inMilliseconds,
        if (siteProcessId != null) 'siteProcessId': siteProcessId,
        'enforced': enforced,
        'restartCount': restartCount,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'startedAt': startedAt.toUtc().toIso8601String(),
        if (exitedAt != null) 'exitedAt': exitedAt!.toUtc().toIso8601String(),
        'lastActivityAt': lastActivityAt.toUtc().toIso8601String(),
        if (exitCode != null) 'exitCode': exitCode,
        if (signal != null) 'signal': signal,
        if (lastError != null) 'lastError': lastError,
      };

  @override
  String toString() =>
      'SandboxWorker($id site=$siteKey role=${role.name} pid=$pid '
      'state=${state.name} enforced=$enforced)';
}

class SandboxSupervisorStartResult {
  final bool ok;
  final bool enforced;
  final SandboxSupervisorMode mode;
  final SandboxSupervisorProbe probe;
  final int? helperPid;
  final String? fallbackReason;
  final String? error;
  final String detail;

  const SandboxSupervisorStartResult({
    required this.ok,
    required this.enforced,
    required this.mode,
    required this.probe,
    this.helperPid,
    this.fallbackReason,
    this.error,
    this.detail = '',
  });

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'enforced': enforced,
        'mode': mode.name,
        if (helperPid != null) 'helperPid': helperPid,
        if (fallbackReason != null) 'fallbackReason': fallbackReason,
        if (error != null) 'error': error,
        'detail': detail,
      };

  @override
  String toString() =>
      'SandboxSupervisorStartResult(ok=$ok, enforced=$enforced, '
      'mode=${mode.name}${fallbackReason != null ? ', fallback=$fallbackReason' : ''})';
}

class SandboxWorkerLaunchResult {
  final bool ok;
  final SandboxWorker? worker;
  final bool enforced;
  final String? fallbackReason;
  final String? error;

  const SandboxWorkerLaunchResult({
    required this.ok,
    required this.enforced,
    this.worker,
    this.fallbackReason,
    this.error,
  });

  String? get workerId => worker?.id;
  int? get pid => worker?.pid;

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'enforced': enforced,
        if (worker != null) 'worker': worker!.toJson(),
        if (fallbackReason != null) 'fallbackReason': fallbackReason,
        if (error != null) 'error': error,
      };

  @override
  String toString() =>
      'SandboxWorkerLaunchResult(ok=$ok, worker=${worker?.id}, '
      'pid=${worker?.pid}, enforced=$enforced'
      '${error != null ? ', error=$error' : ''})';
}

class SandboxSupervisorResult {
  final bool ok;
  final bool enforced;
  final String? error;
  final String? code;
  final String? workerId;
  final int? pid;
  final int? seq;
  final SandboxEnvelope? response;

  const SandboxSupervisorResult({
    required this.ok,
    required this.enforced,
    this.error,
    this.code,
    this.workerId,
    this.pid,
    this.seq,
    this.response,
  });

  factory SandboxSupervisorResult.success({
    required bool enforced,
    String? workerId,
    int? pid,
    int? seq,
    SandboxEnvelope? response,
  }) =>
      SandboxSupervisorResult(
        ok: true,
        enforced: enforced,
        workerId: workerId,
        pid: pid,
        seq: seq,
        response: response,
      );

  factory SandboxSupervisorResult.failure({
    required bool enforced,
    required String error,
    String? code,
    String? workerId,
    int? pid,
    SandboxEnvelope? response,
  }) =>
      SandboxSupervisorResult(
        ok: false,
        enforced: enforced,
        error: error,
        code: code,
        workerId: workerId,
        pid: pid,
        response: response,
      );

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'enforced': enforced,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
        if (workerId != null) 'workerId': workerId,
        if (pid != null) 'pid': pid,
        if (seq != null) 'seq': seq,
        if (response != null) 'response': response!.toJson(),
      };

  @override
  String toString() =>
      'SandboxSupervisorResult(ok=$ok, enforced=$enforced'
      '${error != null ? ', error=$error' : ''})';
}

class SandboxSupervisorAuditEntry {
  final DateTime timestamp;
  final String action;
  final bool allowed;
  final String detail;
  final String? workerId;
  final int? pid;
  final ProcessRole? role;
  final bool? enforced;

  const SandboxSupervisorAuditEntry({
    required this.timestamp,
    required this.action,
    required this.allowed,
    required this.detail,
    this.workerId,
    this.pid,
    this.role,
    this.enforced,
  });

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toUtc().toIso8601String(),
        'action': action,
        'allowed': allowed,
        'detail': detail,
        if (workerId != null) 'workerId': workerId,
        if (pid != null) 'pid': pid,
        if (role != null) 'role': role!.name,
        if (enforced != null) 'enforced': enforced,
      };

  @override
  String toString() =>
      'SandboxSupervisorAuditEntry($action allowed=$allowed'
      '${workerId != null ? ' worker=$workerId' : ''}'
      '${pid != null ? ' pid=$pid' : ''}: $detail)';
}

class _ControlPending {
  final Completer<SandboxEnvelope> completer;
  Timer? timer;

  _ControlPending(this.completer);
}

class _DirectTransport {
  final SandboxLineFramer framer = SandboxLineFramer();
  final Process process;

  _DirectTransport(this.process);
}

/// Supervises sandboxed worker processes via `sandbox_helper --supervise`.
class SandboxSupervisor {
  final SandboxPolicy policy;
  final SiteInstanceManager siteManager;
  final String? configuredHelperPath;
  final SandboxCommandRunner _runner;
  final SandboxProcessStarter _starter;
  final int maxProcs;
  final bool autoRestart;
  final int maxRestarts;
  final Duration restartBackoff;
  final Duration maxRestartBackoff;
  final int maxAuditEntries;
  final Duration requestTimeout;
  final int maxMessageBytes;
  final DateTime Function() _clock;

  final Map<String, SandboxWorker> _workers = {};
  final Map<String, _ControlPending> _controlPending = {};
  final Map<String, _DirectTransport> _directTransports = {};
  final Map<String, IOSink> _directStdin = {};
  final List<SandboxSupervisorAuditEntry> _audit = [];
  final List<void Function(SandboxEnvelope)> _messageListeners = [];
  final StreamController<SandboxEnvelope> _messages =
      StreamController<SandboxEnvelope>.broadcast(sync: true);
  final Set<String> _killRequested = {};
  final Set<String> _restartScheduled = {};

  SandboxSupervisorProbe? _lastProbe;
  String? _lastError;
  Process? _helperProcess;
  int? _helperPid;
  bool _helperRunning = false;
  Completer<void>? _readyCompleter;
  String _helperStderr = '';
  SandboxSupervisorMode _mode = SandboxSupervisorMode.directFallback;
  bool _enforced = false;
  bool _started = false;
  bool _shuttingDown = false;
  bool _disposed = false;
  int _seq = 0;
  int _controlSeq = 0;
  int _workerSeq = 0;
  int _localEventSeq = 0;

  SandboxSupervisor({
    SandboxPolicy? policy,
    SiteInstanceManager? siteManager,
    String? helperPath,
    SandboxCommandRunner? runner,
    SandboxProcessStarter? starter,
    int maxProcs = defaultSupervisorMaxProcs,
    this.autoRestart = true,
    this.maxRestarts = 3,
    this.restartBackoff = const Duration(milliseconds: 100),
    this.maxRestartBackoff = const Duration(seconds: 5),
    this.maxAuditEntries = 256,
    this.requestTimeout = const Duration(seconds: 5),
    this.maxMessageBytes = maxSandboxMessageBytes,
    DateTime Function()? clock,
  })  : policy = policy ?? SandboxPolicy.current(),
        siteManager = siteManager ??
            SiteInstanceManager(maxProcesses: maxProcs < 1 ? 1 : maxProcs),
        configuredHelperPath = helperPath,
        _runner = runner ?? _defaultRunner,
        _starter = starter ?? _defaultStarter,
        maxProcs = maxProcs,
        _clock = clock ?? DateTime.now {
    if (maxProcs < 1 || maxProcs > 64) {
      throw ArgumentError.value(maxProcs, 'maxProcs', 'must be 1..64');
    }
    if (maxRestarts < 0) {
      throw ArgumentError.value(maxRestarts, 'maxRestarts', 'must be >= 0');
    }
    if (maxAuditEntries < 1) {
      throw ArgumentError.value(maxAuditEntries, 'maxAuditEntries', 'must be >= 1');
    }
    if (maxMessageBytes < 1) {
      throw ArgumentError.value(maxMessageBytes, 'maxMessageBytes', 'must be >= 1');
    }
  }

  static const Duration defaultProbeTimeout = Duration(seconds: 5);

  bool get isDisposed => _disposed;
  bool get isStarted => _started;
  bool get isHelperRunning => _helperRunning;
  bool get enforced => _enforced;
  SandboxSupervisorMode get mode => _mode;
  SandboxSupervisorProbe? get lastProbe => _lastProbe;
  String? get lastError => _lastError;
  int? get helperPid => _helperPid;
  String get helperStderr => _helperStderr;
  int get activeWorkerCount => _workers.values.where((w) => w.isActive).length;
  List<SandboxSupervisorAuditEntry> get auditLog => List.unmodifiable(_audit);
  List<SandboxWorker> get workers =>
      List.unmodifiable(_workers.values.toList());
  Stream<SandboxEnvelope> get messages => _messages.stream;
  SandboxWorker? worker(String id) => _workers[id];

  /// Registers a synchronous message listener (relayed worker envelopes and
  /// supervisor events). Also available as [messages] broadcast stream.
  void onMessage(void Function(SandboxEnvelope envelope) listener) {
    _messageListeners.add(listener);
  }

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

  /// Runs `sandbox_helper --check --json` non-fatally and parses supervisor
  /// capability/protocol fields.
  Future<SandboxSupervisorProbe> probe({
    Duration timeout = defaultProbeTimeout,
  }) async {
    _ensureNotDisposed();
    final path = helperPath;
    if (path == null) {
      final unavailable = SandboxSupervisorProbe.unavailable(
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
        final unavailable = SandboxSupervisorProbe.unavailable(
          error: 'sandbox_helper exited with ${result.exitCode}'
              '${result.stderr.trim().isNotEmpty ? ': ${result.stderr.trim()}' : ''}',
          helperPath: path,
          rawOutput: raw,
        );
        _lastProbe = unavailable;
        _lastError = unavailable.error;
        _record(action: 'probe', allowed: false, detail: unavailable.error!);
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
        final unparsed = SandboxSupervisorProbe(
          helperAvailable: true,
          supervisorSupported: false,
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
      final probe = SandboxSupervisorProbe.fromJson(
        decodedMap,
        rawOutput: raw,
        helperPath: path,
      );
      _lastProbe = probe;
      _record(
        action: 'probe',
        allowed: probe.helperAvailable,
        detail: 'arch=${probe.arch} supervisor=${probe.supervisorSupported} '
            'protocol=${probe.protocolVersion} seccomp=${probe.seccomp}',
      );
      return probe;
    } catch (error) {
      final unavailable = SandboxSupervisorProbe.unavailable(
        error: 'sandbox_helper probe failed: $error',
        helperPath: path,
      );
      _lastProbe = unavailable;
      _lastError = unavailable.error;
      _record(action: 'probe', allowed: false, detail: unavailable.error!);
      return unavailable;
    }
  }

  /// Probes the helper and starts `sandbox_helper --supervise --json-lines`.
  /// Falls back to `directFallback` (`enforced=false`) when the helper is
  /// unavailable/unsupported or fails to become ready.
  Future<SandboxSupervisorStartResult> start() async {
    _ensureNotDisposed();
    if (_started) {
      return SandboxSupervisorStartResult(
        ok: true,
        enforced: _enforced,
        mode: _mode,
        probe: _lastProbe ?? SandboxSupervisorProbe.unavailable(),
        helperPid: _helperPid,
        detail: 'already started',
      );
    }
    _started = true;
    final probed = await probe();
    if (_disposed) {
      _started = false;
      throw const SandboxSupervisorException(
        'SandboxSupervisor was disposed during start',
        code: 'disposed',
      );
    }
    String? fallbackReason;
    if (!probed.helperAvailable) {
      fallbackReason = probed.error ?? 'sandbox_helper unavailable';
    } else if (!probed.supervisorSupported) {
      fallbackReason = 'helper does not support --supervise protocol';
    } else if (probed.protocolVersion < sandboxProtocolVersion) {
      fallbackReason =
          'helper protocol ${probed.protocolVersion} is older than '
          '$sandboxProtocolVersion';
    }
    final path = probed.helperPath ?? helperPath;
    if (fallbackReason == null && (path == null || path.isEmpty)) {
      fallbackReason = 'sandbox helper path unknown';
    }
    if (fallbackReason != null) {
      return _fallbackStart(probed, fallbackReason);
    }

    final ready = Completer<void>();
    _readyCompleter = ready;
    try {
      final process = await _starter(
        path!,
        ['--supervise', '--max-procs', '$maxProcs', '--json-lines'],
        workingDirectory: null,
        environment: null,
        includeParentEnvironment: true,
        mode: ProcessStartMode.normal,
      );
      if (_disposed) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
        throw const SandboxSupervisorException(
          'SandboxSupervisor was disposed during start',
          code: 'disposed',
        );
      }
      _helperProcess = process;
      _helperPid = process.pid;
      _helperRunning = true;
      _mode = SandboxSupervisorMode.helper;
      _enforced = true;
      _wireHelper(process);
      await ready.future.timeout(requestTimeout);
      if (_disposed) {
        throw const SandboxSupervisorException(
          'SandboxSupervisor was disposed during start',
          code: 'disposed',
        );
      }
      _record(
        action: 'start',
        allowed: true,
        detail: 'helper supervisor pid=${process.pid} '
            'protocol=${probed.protocolVersion}',
        pid: process.pid,
        enforced: true,
      );
      return SandboxSupervisorStartResult(
        ok: true,
        enforced: true,
        mode: SandboxSupervisorMode.helper,
        probe: probed,
        helperPid: process.pid,
        detail: 'helper supervisor ready',
      );
    } catch (error) {
      final helper = _helperProcess;
      _helperProcess = null;
      _helperPid = null;
      _helperRunning = false;
      _enforced = false;
      _mode = SandboxSupervisorMode.directFallback;
      if (!ready.isCompleted) {
        // Complete normally to avoid an unhandled error on the abandoned
        // ready future after a timeout.
        ready.complete();
      }
      _failControlPending(
        SandboxSupervisorException('helper start failed: $error',
            code: 'helper_start_failed'),
      );
      if (helper != null) {
        try {
          helper.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
      _lastError = 'helper supervisor start failed: $error';
      _record(
        action: 'start',
        allowed: true,
        detail: 'direct fallback: helper start failed: $error',
        enforced: false,
      );
      return SandboxSupervisorStartResult(
        ok: true,
        enforced: false,
        mode: SandboxSupervisorMode.directFallback,
        probe: probed,
        fallbackReason: 'helper start failed: $error',
        error: 'helper supervisor start failed: $error',
        detail: 'direct fallback',
      );
    }
  }

  SandboxSupervisorStartResult _fallbackStart(
    SandboxSupervisorProbe probed,
    String reason,
  ) {
    _mode = SandboxSupervisorMode.directFallback;
    _enforced = false;
    _helperRunning = false;
    _helperProcess = null;
    _helperPid = null;
    _lastError = reason;
    _record(
      action: 'start',
      allowed: true,
      detail: 'direct fallback: $reason',
      enforced: false,
    );
    return SandboxSupervisorStartResult(
      ok: true,
      enforced: false,
      mode: SandboxSupervisorMode.directFallback,
      probe: probed,
      fallbackReason: reason,
      detail: 'direct fallback: $reason',
    );
  }

  /// Launches a sandboxed worker for [siteKey]/[role]. When [timeout] is
  /// supplied it is forwarded to the helper as the worker lifetime limit.
  Future<SandboxWorkerLaunchResult> launchWorker({
    required String siteKey,
    required ProcessRole role,
    List<String>? command,
    Duration? timeout,
    Set<SandboxCapability> requestedCapabilities = const {},
    Set<String> grantedPermissions = const {},
  }) async {
    if (_disposed) {
      return const SandboxWorkerLaunchResult(
        ok: false,
        enforced: false,
        error: 'SandboxSupervisor has been disposed',
      );
    }
    if (!_started) {
      await start();
    }
    final trimmedSite = siteKey.trim();
    if (trimmedSite.isEmpty) {
      _record(action: 'launchWorker', allowed: false,
          detail: 'siteKey must not be empty', enforced: false);
      return const SandboxWorkerLaunchResult(
        ok: false,
        enforced: false,
        error: 'siteKey must not be empty',
      );
    }
    final args = command ?? const <String>[];
    if (args.isEmpty || args.any((a) => a.isEmpty)) {
      _record(action: 'launchWorker', allowed: false,
          detail: 'command must be non-empty and contain no empty args',
          enforced: _enforced);
      return const SandboxWorkerLaunchResult(
        ok: false,
        enforced: false,
        error: 'command must be non-empty and contain no empty args',
      );
    }
    if (timeout != null && timeout <= Duration.zero) {
      _record(action: 'launchWorker', allowed: false,
          detail: 'timeout must be positive', enforced: _enforced);
      return const SandboxWorkerLaunchResult(
        ok: false,
        enforced: false,
        error: 'timeout must be positive',
      );
    }
    if (activeWorkerCount >= maxProcs) {
      final detail = 'max worker processes ($maxProcs) reached';
      _record(action: 'launchWorker', allowed: false, detail: detail,
          role: role, enforced: _enforced);
      return SandboxWorkerLaunchResult(
        ok: false,
        enforced: _enforced,
        error: detail,
      );
    }
    final profile = policy.maybeProfileFor(role);
    if (profile == null) {
      final detail = 'policy has no profile for role ${role.name}';
      _record(action: 'launchWorker', allowed: false, detail: detail,
          role: role, enforced: _enforced);
      return SandboxWorkerLaunchResult(
        ok: false,
        enforced: _enforced,
        error: detail,
      );
    }
    if (profile.platform != policy.platform) {
      final detail = 'profile platform ${profile.platform.name} does not match '
          'policy platform ${policy.platform.name}';
      _record(action: 'launchWorker', allowed: false, detail: detail,
          role: role, enforced: _enforced);
      return SandboxWorkerLaunchResult(
        ok: false,
        enforced: _enforced,
        error: detail,
      );
    }
    final validationErrors = profile.validate();
    if (validationErrors.isNotEmpty) {
      final detail = 'profile validation failed: ${validationErrors.join('; ')}';
      _record(action: 'launchWorker', allowed: false, detail: detail,
          role: role, enforced: _enforced);
      return SandboxWorkerLaunchResult(
        ok: false,
        enforced: _enforced,
        error: detail,
      );
    }
    final effective =
        profile.effectiveCapabilities(grantedPermissions);
    final denied = requestedCapabilities
        .where((capability) => !effective.allows(capability))
        .map((c) => c.name)
        .toList()
      ..sort();
    if (denied.isNotEmpty) {
      final detail = 'requested capabilities not permitted for '
          '${profile.platform.name}/${role.name}: ${denied.join(', ')}';
      _record(action: 'launchWorker', allowed: false, detail: detail,
          role: role, enforced: _enforced);
      return SandboxWorkerLaunchResult(
        ok: false,
        enforced: _enforced,
        error: detail,
      );
    }
    final workerId = 'worker-${++_workerSeq}';
    ProcessAssignment? assignment;
    try {
      final key = siteKeyFor(trimmedSite, opaqueNonce: trimmedSite);
      assignment = siteManager.assign(
        url: trimmedSite,
        documentId: workerId,
        siteKey: key,
        opaqueNonce: trimmedSite,
      );
    } on ProcessLimitExceededException catch (error) {
      final detail = 'site process limit exceeded: $error';
      _record(action: 'launchWorker', allowed: false, detail: detail,
          role: role, enforced: _enforced);
      return SandboxWorkerLaunchResult(
        ok: false,
        enforced: _enforced,
        error: detail,
      );
    }
    final now = _clock();
    final worker = SandboxWorker(
      id: workerId,
      siteKey: assignment.siteKey.serialized,
      role: role,
      command: args,
      timeout: timeout,
      createdAt: now,
      startedAt: now,
      lastActivityAt: now,
      enforced: _mode == SandboxSupervisorMode.helper && _helperRunning,
      siteProcessId: assignment.processId,
    );
    _workers[workerId] = worker;

    if (_mode == SandboxSupervisorMode.helper && _helperRunning && _enforced) {
      try {
        final payload = await _requestHelperPayload('launch', {
          'workerId': workerId,
          'command': args,
          if (timeout != null) 'timeoutMs': timeout.inMilliseconds,
        });
        final pid = _intOf(payload['pid']);
        if (pid == null) {
          throw const SandboxSupervisorException(
            'helper launch response missing pid',
            code: 'invalid_response',
          );
        }
        worker.pid = pid;
        worker.state = SandboxWorkerState.running;
        worker.startedAt = _clock();
        worker.lastActivityAt = worker.startedAt;
        _record(
          action: 'launchWorker',
          allowed: true,
          detail: 'worker=$workerId site=${worker.siteKey} '
              'role=${role.name} pid=$pid',
          workerId: workerId,
          pid: pid,
          role: role,
          enforced: true,
        );
        return SandboxWorkerLaunchResult(
          ok: true,
          worker: worker,
          enforced: true,
        );
      } on TimeoutException catch (error) {
        worker.state = SandboxWorkerState.failed;
        worker.lastError = error.toString();
        worker.exitedAt = _clock();
        siteManager.closeDocument(workerId, now: _clock());
        _record(action: 'launchWorker', allowed: false,
            detail: 'helper launch timed out: $error', workerId: workerId,
            role: role, enforced: true);
        return SandboxWorkerLaunchResult(
          ok: false,
          worker: worker,
          enforced: true,
          error: 'helper launch timed out: $error',
        );
      } catch (error) {
        worker.state = SandboxWorkerState.failed;
        worker.lastError = error.toString();
        worker.exitedAt = _clock();
        siteManager.closeDocument(workerId, now: _clock());
        _record(action: 'launchWorker', allowed: false,
            detail: 'helper launch failed: $error', workerId: workerId,
            role: role, enforced: true);
        return SandboxWorkerLaunchResult(
          ok: false,
          worker: worker,
          enforced: true,
          error: 'helper launch failed: $error',
        );
      }
    }

    // Direct fallback: spawn the command without kernel enforcement.
    try {
      final process = await _starter(
        args.first,
        args.sublist(1),
        workingDirectory: null,
        environment: null,
        includeParentEnvironment: true,
        mode: ProcessStartMode.normal,
      );
      if (_disposed || _shuttingDown) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
        worker.state = SandboxWorkerState.killed;
        worker.exitedAt = _clock();
        siteManager.closeDocument(workerId, now: _clock());
        return const SandboxWorkerLaunchResult(
          ok: false,
          enforced: false,
          error: 'supervisor disposed during launch',
        );
      }
      _directStdin[workerId] = process.stdin;
      worker.pid = process.pid;
      worker.state = SandboxWorkerState.running;
      worker.startedAt = _clock();
      worker.lastActivityAt = worker.startedAt;
      _wireDirectWorker(worker, process);
      final reason = _lastProbe?.error ??
          'sandbox_helper supervisor unavailable';
      _record(
        action: 'launchWorker',
        allowed: true,
        detail: 'worker=$workerId site=${worker.siteKey} role=${role.name} '
            'pid=${process.pid} direct fallback: $reason',
        workerId: workerId,
        pid: process.pid,
        role: role,
        enforced: false,
      );
      return SandboxWorkerLaunchResult(
        ok: true,
        worker: worker,
        enforced: false,
        fallbackReason: reason,
      );
    } catch (error) {
      worker.state = SandboxWorkerState.failed;
      worker.lastError = error.toString();
      worker.exitedAt = _clock();
      siteManager.closeDocument(workerId, now: _clock());
      _record(action: 'launchWorker', allowed: false,
          detail: 'direct spawn failed: $error', workerId: workerId,
          role: role, enforced: false);
      return SandboxWorkerLaunchResult(
        ok: false,
        worker: worker,
        enforced: false,
        error: 'direct spawn failed: $error',
      );
    }
  }

  /// Sends a JSON-line message to worker [id] (worker id, not pid).
  Future<SandboxSupervisorResult> send(
    String id,
    Object message, {
    Duration? timeout,
  }) async {
    if (_disposed) {
      return const SandboxSupervisorResult(
        ok: false,
        enforced: false,
        code: 'disposed',
        error: 'SandboxSupervisor has been disposed',
      );
    }
    if (!_started) {
      return const SandboxSupervisorResult(
        ok: false,
        enforced: false,
        code: 'not_started',
        error: 'SandboxSupervisor has not been started',
      );
    }
    final worker = _workers[id];
    if (worker == null) {
      _record(action: 'send', allowed: false,
          detail: 'unknown worker: $id', workerId: id, enforced: _enforced);
      return SandboxSupervisorResult.failure(
        enforced: _enforced,
        code: 'unknown_worker',
        error: 'unknown worker: $id',
        workerId: id,
      );
    }
    if (worker.state != SandboxWorkerState.running) {
      final detail = 'worker $id is not running (${worker.state.name})';
      _record(action: 'send', allowed: false, detail: detail,
          workerId: id, pid: worker.pid, role: worker.role,
          enforced: worker.enforced);
      return SandboxSupervisorResult.failure(
        enforced: worker.enforced,
        code: 'worker_not_running',
        error: detail,
        workerId: id,
        pid: worker.pid,
      );
    }
    Map<String, dynamic> messageMap;
    try {
      messageMap = _normalizeOutgoingMessage(message);
    } on SandboxSupervisorException catch (error) {
      _record(action: 'send', allowed: false,
          detail: error.message, workerId: id, pid: worker.pid,
          role: worker.role, enforced: worker.enforced);
      return SandboxSupervisorResult.failure(
        enforced: worker.enforced,
        code: error.code ?? 'invalid_message',
        error: error.message,
        workerId: id,
        pid: worker.pid,
      );
    }
    if (_mode == SandboxSupervisorMode.helper && _helperRunning && _enforced) {
      try {
        final payload = await _requestHelperPayload(
          'send',
          {'workerId': id, 'message': messageMap},
          timeout: timeout,
        );
        worker.lastActivityAt = _clock();
        final pid = _intOf(payload['pid']) ?? worker.pid;
        _record(action: 'send', allowed: true,
            detail: 'worker=$id type=${messageMap['type']}',
            workerId: id, pid: pid, role: worker.role, enforced: true);
        return SandboxSupervisorResult.success(
          enforced: true,
          workerId: id,
          pid: pid,
          seq: _seq,
        );
      } on TimeoutException catch (error) {
        _record(action: 'send', allowed: false,
            detail: 'helper send timed out: $error', workerId: id,
            pid: worker.pid, role: worker.role, enforced: true);
        return SandboxSupervisorResult.failure(
          enforced: true,
          code: 'timeout',
          error: 'helper send timed out: $error',
          workerId: id,
          pid: worker.pid,
        );
      } on SandboxSupervisorException catch (error) {
        _record(action: 'send', allowed: false,
            detail: error.message, workerId: id, pid: worker.pid,
            role: worker.role, enforced: true);
        return SandboxSupervisorResult.failure(
          enforced: true,
          code: error.code ?? 'helper_error',
          error: error.message,
          workerId: id,
          pid: worker.pid,
        );
      } catch (error) {
        _record(action: 'send', allowed: false,
            detail: 'helper send failed: $error', workerId: id,
            pid: worker.pid, role: worker.role, enforced: true);
        return SandboxSupervisorResult.failure(
          enforced: true,
          code: 'helper_error',
          error: 'helper send failed: $error',
          workerId: id,
          pid: worker.pid,
        );
      }
    }
    // Direct fallback write.
    final stdin = _directStdin[id];
    if (stdin == null) {
      final detail = 'no direct stdin pipe for worker $id';
      _record(action: 'send', allowed: false, detail: detail,
          workerId: id, pid: worker.pid, role: worker.role, enforced: false);
      return SandboxSupervisorResult.failure(
        enforced: false,
        code: 'no_transport',
        error: detail,
        workerId: id,
        pid: worker.pid,
      );
    }
    try {
      final line = encodeSandboxLine(messageMap, maxBytes: maxMessageBytes);
      stdin.writeln(line);
      await stdin.flush();
      worker.lastActivityAt = _clock();
      _record(action: 'send', allowed: true,
          detail: 'worker=$id type=${messageMap['type']} direct fallback',
          workerId: id, pid: worker.pid, role: worker.role, enforced: false);
      return SandboxSupervisorResult.success(
        enforced: false,
        workerId: id,
        pid: worker.pid,
        seq: ++_seq,
      );
    } catch (error) {
      _record(action: 'send', allowed: false,
          detail: 'direct write failed: $error', workerId: id,
          pid: worker.pid, role: worker.role, enforced: false);
      return SandboxSupervisorResult.failure(
        enforced: false,
        code: error is SandboxProtocolException ? error.kind.name : 'write_failed',
        error: 'direct write failed: $error',
        workerId: id,
        pid: worker.pid,
      );
    }
  }

  /// Kills worker [id] (SIGKILL via helper or direct fallback) and prevents
  /// auto-restart.
  Future<SandboxSupervisorResult> killWorker(String id) async {
    if (_disposed) {
      return const SandboxSupervisorResult(
        ok: false,
        enforced: false,
        code: 'disposed',
        error: 'SandboxSupervisor has been disposed',
      );
    }
    final worker = _workers[id];
    if (worker == null) {
      _record(action: 'killWorker', allowed: false,
          detail: 'unknown worker: $id', workerId: id, enforced: _enforced);
      return SandboxSupervisorResult.failure(
        enforced: _enforced,
        code: 'unknown_worker',
        error: 'unknown worker: $id',
        workerId: id,
      );
    }
    _killRequested.add(id);
    if (_restartScheduled.contains(id) && worker.state != SandboxWorkerState.running) {
      worker.state = SandboxWorkerState.killed;
      worker.exitedAt ??= _clock();
      _record(action: 'killWorker', allowed: true,
          detail: 'cancelled pending restart for $id', workerId: id,
          pid: worker.pid, role: worker.role, enforced: worker.enforced);
      return SandboxSupervisorResult.success(
        enforced: worker.enforced,
        workerId: id,
        pid: worker.pid,
      );
    }
    if (_mode == SandboxSupervisorMode.helper && _helperRunning && _enforced) {
      try {
        await _requestHelperPayload('kill', {'workerId': id});
      } on TimeoutException catch (error) {
        _record(action: 'killWorker', allowed: false,
            detail: 'helper kill timed out: $error', workerId: id,
            pid: worker.pid, role: worker.role, enforced: true);
        return SandboxSupervisorResult.failure(
          enforced: true,
          code: 'timeout',
          error: 'helper kill timed out: $error',
          workerId: id,
          pid: worker.pid,
        );
      } on SandboxSupervisorException catch (error) {
        // If worker already exited, treat as success?
        if (error.code == 'unknown_worker') {
          worker.state = SandboxWorkerState.killed;
          worker.exitedAt ??= _clock();
          _finalizeWorkerResources(id);
          _record(action: 'killWorker', allowed: true,
              detail: 'worker already exited in helper', workerId: id,
              pid: worker.pid, role: worker.role, enforced: true);
          return SandboxSupervisorResult.success(
            enforced: true,
            workerId: id,
            pid: worker.pid,
          );
        }
        _record(action: 'killWorker', allowed: false,
            detail: error.message, workerId: id, pid: worker.pid,
            role: worker.role, enforced: true);
        return SandboxSupervisorResult.failure(
          enforced: true,
          code: error.code ?? 'helper_error',
          error: error.message,
          workerId: id,
          pid: worker.pid,
        );
      } catch (error) {
        _record(action: 'killWorker', allowed: false,
            detail: 'helper kill failed: $error', workerId: id,
            pid: worker.pid, role: worker.role, enforced: true);
        return SandboxSupervisorResult.failure(
          enforced: true,
          code: 'helper_error',
          error: 'helper kill failed: $error',
          workerId: id,
          pid: worker.pid,
        );
      }
      if (worker.state != SandboxWorkerState.killed &&
          worker.state != SandboxWorkerState.exited &&
          worker.state != SandboxWorkerState.failed) {
        worker.state = SandboxWorkerState.killed;
        worker.exitedAt ??= _clock();
        _finalizeWorkerResources(id);
        _record(action: 'workerExit', allowed: true,
            detail: 'worker=$id killed (kill acknowledged)',
            workerId: id, pid: worker.pid, role: worker.role, enforced: true);
      }
      return SandboxSupervisorResult.success(
        enforced: true,
        workerId: id,
        pid: worker.pid,
      );
    }
    // Direct fallback kill.
    final transport = _directTransports[id];
    if (transport != null) {
      try {
        transport.process.kill(ProcessSignal.sigkill);
      } catch (_) {}
      try {
        await transport.process.exitCode.timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    if (worker.state != SandboxWorkerState.killed &&
        worker.state != SandboxWorkerState.exited &&
        worker.state != SandboxWorkerState.failed) {
      _recordWorkerExit(
        worker,
        exitCode: -9,
        reason: 'killed',
      );
    }
    _record(action: 'killWorker', allowed: true,
        detail: 'worker=$id killed (direct fallback)', workerId: id,
        pid: worker.pid, role: worker.role, enforced: false);
    return SandboxSupervisorResult.success(
      enforced: false,
      workerId: id,
      pid: worker.pid,
    );
  }

  /// Terminates the helper/workers, fails pending requests and disposes the
  /// supervisor. Idempotent.
  Future<void> shutdown() async {
    if (_disposed) return;
    _shuttingDown = true;
    _record(action: 'shutdown', allowed: true, detail: 'shutting down supervisor');
    final helper = _helperProcess;
    if (helper != null && _helperRunning) {
      try {
        await _requestHelperPayload(
          'shutdown',
          const {},
          timeout: const Duration(seconds: 2),
        );
      } catch (_) {
        // Best effort; fall through to exit/kill.
      }
      try {
        await helper.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        try {
          helper.kill(ProcessSignal.sigkill);
        } catch (_) {}
        try {
          await helper.exitCode.timeout(const Duration(seconds: 1));
        } catch (_) {}
      } catch (_) {}
    }
    final directProcesses = _directTransports.values.toList();
    for (final transport in directProcesses) {
      try {
        transport.process.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
    for (final transport in directProcesses) {
      try {
        await transport.process.exitCode.timeout(const Duration(milliseconds: 500));
      } catch (_) {}
    }
    _restartScheduled.clear();
    for (final worker in _workers.values.toList()) {
      if (worker.isActive) {
        _killRequested.add(worker.id);
        worker.state = SandboxWorkerState.killed;
        worker.exitedAt ??= _clock();
        _record(action: 'workerExit', allowed: true,
            detail: 'worker=${worker.id} killed during shutdown',
            workerId: worker.id, pid: worker.pid, role: worker.role,
            enforced: worker.enforced);
      }
      siteManager.closeDocument(worker.id, now: _clock());
    }
    for (final sink in _directStdin.values.toList()) {
      try {
        await sink.close();
      } catch (_) {}
    }
    _directStdin.clear();
    _directTransports.clear();
    _failControlPending(const SandboxSupervisorException(
      'supervisor shut down',
      code: 'shutdown',
    ));
    _helperProcess = null;
    _helperPid = null;
    _helperRunning = false;
    _enforced = false;
    _disposed = true;
    _dispatchLocalEvent('shutdown', const {});
    try {
      await _messages.close();
    } catch (_) {}
    _record(action: 'dispose', allowed: true, detail: 'supervisor disposed');
  }

  Future<void> dispose() => shutdown();

  // ---- helper wiring ----

  void _wireHelper(Process process) {
    final framer = SandboxLineFramer(maxLineBytes: maxMessageBytes);
    process.stdout.listen(
      (chunk) {
        for (final event in framer.addBytes(chunk)) {
          _handleFramerEvent(event, helper: true);
        }
      },
      onError: (Object error) {
        _record(action: 'protocolError', allowed: false,
            detail: 'helper stdout error: $error', pid: process.pid);
      },
      onDone: () {
        for (final event in framer.finish()) {
          _handleFramerEvent(event, helper: true);
        }
      },
    );
    process.stderr.transform(utf8.decoder).listen(
      (chunk) {
        _helperStderr += chunk;
        if (_helperStderr.length > 4096) {
          _helperStderr = _helperStderr.substring(_helperStderr.length - 4096);
        }
      },
      onError: (_) {},
    );
    unawaited(process.exitCode.then(
      (code) {
        _onHelperExit(process, code);
      },
      onError: (Object error) {
        _onHelperExit(process, -1, error: '$error');
      },
    ));
  }

  void _handleFramerEvent(SandboxFramerEvent event, {required bool helper}) {
    if (event.isError) {
      final error = event.error!;
      _record(
        action: 'protocolError',
        allowed: false,
        detail: '${helper ? 'helper' : 'worker'} output rejected '
            '(${error.kind.name}): ${error.message}',
        pid: helper ? _helperPid : null,
        enforced: _enforced,
      );
      _dispatchMessage(SandboxEnvelope.error(
        null,
        error.kind.name,
        error.message,
      ));
      return;
    }
    final envelope = event.envelope;
    if (envelope == null) return;
    if (helper) {
      _handleHelperEnvelope(envelope);
    }
  }

  void _handleHelperEnvelope(SandboxEnvelope envelope) {
    final pending = envelope.id == null ? null : _controlPending[envelope.id];
    if (pending != null &&
        envelope.isResponse &&
        (_helperPid == null || envelope.pid == _helperPid)) {
      _controlPending.remove(envelope.id);
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.complete(envelope);
      }
      return;
    }
    if (envelope.type == SandboxMessageType.event) {
      final payload = _payloadMap(envelope);
      final eventName = payload['event']?.toString();
      switch (eventName) {
        case 'ready':
          if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
            _readyCompleter!.complete();
          }
          break;
        case 'worker-started':
          final workerId = payload['workerId']?.toString();
          final worker = workerId == null ? null : _workers[workerId];
          if (worker != null) {
            final pid = _intOf(payload['pid']);
            if (pid != null) worker.pid = pid;
            worker.lastActivityAt = _clock();
            _record(action: 'workerStarted', allowed: true,
                detail: 'worker=$workerId pid=${worker.pid}',
                workerId: workerId, pid: worker.pid, role: worker.role,
                enforced: worker.enforced);
          }
          break;
        case 'worker-exited':
          _handleHelperWorkerExited(payload);
          break;
        case 'worker-timeout':
          _record(action: 'workerTimeout', allowed: false,
              detail: 'worker=${payload['workerId']} timed out',
              workerId: payload['workerId']?.toString(),
              pid: _intOf(payload['pid']),
              enforced: _enforced);
          break;
        case 'worker-violation':
          _record(action: 'workerViolation', allowed: false,
              detail: 'worker=${payload['workerId']} '
                  'violation=${payload['reason']}',
              workerId: payload['workerId']?.toString(),
              pid: _intOf(payload['pid']),
              enforced: _enforced);
          break;
        case 'shutdown':
          _record(action: 'helperShutdown', allowed: true,
              detail: 'helper shutdown reason=${payload['reason']}',
              pid: _helperPid, enforced: _enforced);
          break;
      }
      _dispatchMessage(envelope);
      return;
    }
    if (envelope.type == SandboxMessageType.error && envelope.id == null) {
      _record(action: 'helperError', allowed: false,
          detail: 'helper error: ${envelope.payload}',
          pid: _helperPid, enforced: _enforced);
      _dispatchMessage(envelope);
      return;
    }
    if (envelope.workerId != null) {
      final worker = _workers[envelope.workerId!];
      if (worker != null) {
        worker.lastActivityAt = _clock();
      }
    }
    _dispatchMessage(envelope);
  }

  void _handleHelperWorkerExited(Map<String, dynamic> payload) {
    final workerId = payload['workerId']?.toString();
    if (workerId == null) return;
    final worker = _workers[workerId];
    if (worker == null) return;
    final pid = _intOf(payload['pid']);
    if (pid != null &&
        worker.pid != null &&
        pid != worker.pid &&
        worker.state == SandboxWorkerState.running) {
      return; // Stale exit for an older process generation.
    }
    final exitCode = _intOf(payload['exitCode']);
    final signal = _intOf(payload['signal']);
    final reason = payload['reason']?.toString() ?? 'exited';
    _recordWorkerExit(
      worker,
      exitCode: exitCode,
      signal: signal,
      reason: reason,
    );
  }

  void _onHelperExit(Process process, int code, {String? error}) {
    if (!identical(_helperProcess, process)) return;
    final expected = _shuttingDown;
    _helperRunning = false;
    _helperPid = null;
    _helperProcess = null;
    final ready = _readyCompleter;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(SandboxSupervisorException(
        'helper exited before ready (code=$code)',
        code: 'helper_exit',
      ));
      ready.future.catchError((_) {});
    }
    _failControlPending(SandboxSupervisorException(
      'helper supervisor exited with code $code',
      code: 'helper_exit',
    ));
    _record(
      action: 'helperExit',
      allowed: expected,
      detail: 'helper pid=${process.pid} exit=$code'
          '${error != null ? ' error=$error' : ''}',
      pid: process.pid,
      enforced: false,
    );
    if (!expected) {
      final active = _workers.values
          .where((w) => w.state == SandboxWorkerState.running ||
              w.state == SandboxWorkerState.starting)
          .toList();
      for (final worker in active) {
        if (_restartScheduled.contains(worker.id)) {
          _restartScheduled.remove(worker.id);
        }
        worker.state = SandboxWorkerState.failed;
        worker.exitedAt ??= _clock();
        worker.lastError = 'helper supervisor exited (code=$code)';
        _removeDirectTransport(worker.id);
        _record(
          action: 'workerExit',
          allowed: false,
          detail: 'worker=${worker.id} failed: helper supervisor exited '
              '(code=$code)',
          workerId: worker.id,
          pid: worker.pid,
          role: worker.role,
          enforced: worker.enforced,
        );
        _dispatchLocalEvent('worker-failed', {
          'workerId': worker.id,
          'reason': 'helper_exit',
        });
      }
      _dispatchLocalEvent('helper-exited', {
        'code': code,
        if (error != null) 'error': error,
      });
    }
  }

  void _wireDirectWorker(SandboxWorker worker, Process process) {
    final transport = _DirectTransport(process);
    _directTransports[worker.id] = transport;
    process.stdout.listen(
      (chunk) {
        final current = _directTransports[worker.id];
        if (current == null || !identical(current.process, process)) return;
        for (final event in current.framer.addBytes(chunk)) {
          if (event.isError) {
            _record(action: 'protocolError', allowed: false,
                detail: 'worker=${worker.id} output rejected '
                    '(${event.error!.kind.name}): ${event.error!.message}',
                workerId: worker.id, pid: process.pid, role: worker.role,
                enforced: false);
            _dispatchMessage(SandboxEnvelope.error(
              null,
              event.error!.kind.name,
              event.error!.message,
            ));
          } else if (event.envelope != null) {
            final raw = event.envelope!;
            final normalized = SandboxEnvelope(
              id: raw.id,
              type: raw.type,
              payload: raw.payload,
              seq: ++_seq,
              pid: process.pid,
              workerId: worker.id,
            );
            worker.lastActivityAt = _clock();
            _dispatchMessage(normalized);
          }
        }
      },
      onError: (Object error) {
        _record(action: 'protocolError', allowed: false,
            detail: 'worker=${worker.id} stdout error: $error',
            workerId: worker.id, pid: process.pid, role: worker.role,
            enforced: false);
      },
      onDone: () {
        final current = _directTransports[worker.id];
        if (current == null || !identical(current.process, process)) return;
        for (final event in current.framer.finish()) {
          if (event.isError) {
            _record(action: 'protocolError', allowed: false,
                detail: 'worker=${worker.id} trailing output rejected: '
                    '${event.error!.message}',
                workerId: worker.id, pid: process.pid, role: worker.role,
                enforced: false);
          } else if (event.envelope != null) {
            final raw = event.envelope!;
            _dispatchMessage(SandboxEnvelope(
              id: raw.id,
              type: raw.type,
              payload: raw.payload,
              seq: ++_seq,
              pid: process.pid,
              workerId: worker.id,
            ));
          }
        }
      },
    );
    process.stderr.transform(utf8.decoder).listen((_) {}, onError: (_) {});
    unawaited(process.exitCode.then(
      (code) {
        _handleDirectProcessExit(worker.id, process, code);
      },
      onError: (Object error) {
        _record(action: 'workerError', allowed: false,
            detail: 'worker=${worker.id} exit error: $error',
            workerId: worker.id, pid: process.pid, role: worker.role,
            enforced: false);
        _handleDirectProcessExit(worker.id, process, -1);
      },
    ));
  }

  void _handleDirectProcessExit(String workerId, Process process, int code) {
    final current = _directTransports[workerId];
    if (current != null && identical(current.process, process)) {
      _directTransports.remove(workerId);
      _directStdin.remove(workerId);
    }
    final worker = _workers[workerId];
    if (worker == null) return;
    final reason = _killRequested.contains(workerId) ? 'killed' : 'exited';
    _recordWorkerExit(
      worker,
      exitCode: code,
      reason: reason,
    );
  }

  // ---- worker exit / restart policy ----

  void _recordWorkerExit(
    SandboxWorker worker, {
    int? exitCode,
    int? signal,
    required String reason,
  }) {
    final alreadyTerminal =
        worker.state == SandboxWorkerState.killed ||
        worker.state == SandboxWorkerState.exited ||
        worker.state == SandboxWorkerState.failed;
    worker.exitCode ??= exitCode;
    worker.signal ??= signal;
    worker.exitedAt ??= _clock();
    final wasKillRequested = _killRequested.remove(worker.id);
    final killed = wasKillRequested ||
        _shuttingDown ||
        reason == 'killed' ||
        reason == 'shutdown' ||
        reason == 'host_eof' ||
        reason == 'signal';
    if (killed) {
      final changed = worker.state != SandboxWorkerState.killed;
      worker.state = SandboxWorkerState.killed;
      if (!alreadyTerminal && changed) {
        _record(
          action: 'workerExit',
          allowed: true,
          detail: 'worker=${worker.id} killed ($reason) '
              'exit=${worker.exitCode} signal=${worker.signal}',
          workerId: worker.id,
          pid: worker.pid,
          role: worker.role,
          enforced: worker.enforced,
        );
      }
      _restartScheduled.remove(worker.id);
      _finalizeWorkerResources(worker.id);
      return;
    }
    if (alreadyTerminal) return;
    final cleanExit =
        reason == 'exited' && exitCode == 0 && signal == null;
    if (cleanExit) {
      worker.state = SandboxWorkerState.exited;
      _record(
        action: 'workerExit',
        allowed: true,
        detail: 'worker=${worker.id} exited cleanly (code=0)',
        workerId: worker.id,
        pid: worker.pid,
        role: worker.role,
        enforced: worker.enforced,
      );
      _restartScheduled.remove(worker.id);
      _removeDirectTransport(worker.id);
      _finalizeWorkerResources(worker.id);
      _dispatchLocalEvent('worker-exited', {
        'workerId': worker.id,
        'exitCode': exitCode,
        'reason': reason,
      });
      return;
    }
    // Crash / timeout / protocol violation / signal.
    worker.state = SandboxWorkerState.failed;
    worker.lastError =
        'worker $reason (exit=$exitCode signal=$signal)';
    _record(
      action: 'workerExit',
      allowed: false,
      detail: 'worker=${worker.id} crashed/terminated unexpectedly: '
          'reason=$reason exit=$exitCode signal=$signal',
      workerId: worker.id,
      pid: worker.pid,
      role: worker.role,
      enforced: worker.enforced,
    );
    _removeDirectTransport(worker.id);
    if (autoRestart && worker.restartCount < maxRestarts) {
      _scheduleRestart(worker);
    } else {
      worker.state = SandboxWorkerState.failed;
      _finalizeWorkerResources(worker.id);
      _record(
        action: 'restartExhausted',
        allowed: false,
        detail: 'worker=${worker.id} failed after '
            '${worker.restartCount} restart(s): ${worker.lastError}',
        workerId: worker.id,
        pid: worker.pid,
        role: worker.role,
        enforced: worker.enforced,
      );
      _dispatchLocalEvent('worker-failed', {
        'workerId': worker.id,
        'restarts': worker.restartCount,
        'reason': reason,
      });
      _lastError = worker.lastError;
    }
  }

  Duration _backoffForAttempt(int attempt) {
    if (restartBackoff <= Duration.zero) return Duration.zero;
    var millis = restartBackoff.inMilliseconds;
    final exponent = (attempt - 1).clamp(0, 10);
    for (var i = 0; i < exponent; i++) {
      millis *= 2;
      if (millis >= maxRestartBackoff.inMilliseconds) {
        return maxRestartBackoff;
      }
    }
    final result = Duration(milliseconds: millis);
    return result > maxRestartBackoff ? maxRestartBackoff : result;
  }

  void _scheduleRestart(SandboxWorker worker) {
    if (_disposed || _shuttingDown || _killRequested.contains(worker.id)) return;
    if (_restartScheduled.contains(worker.id)) return;
    if (worker.restartCount >= maxRestarts) {
      worker.state = SandboxWorkerState.failed;
      _finalizeWorkerResources(worker.id);
      _record(
        action: 'restartExhausted',
        allowed: false,
        detail: 'worker=${worker.id} restart limit ($maxRestarts) reached',
        workerId: worker.id,
        pid: worker.pid,
        role: worker.role,
        enforced: worker.enforced,
      );
      _dispatchLocalEvent('worker-failed', {
        'workerId': worker.id,
        'restarts': worker.restartCount,
        'reason': 'restart_exhausted',
      });
      return;
    }
    _restartScheduled.add(worker.id);
    worker.restartCount++;
    final attempt = worker.restartCount;
    final delay = _backoffForAttempt(attempt);
    worker.state = SandboxWorkerState.starting;
    _record(
      action: 'restartScheduled',
      allowed: true,
      detail: 'worker=${worker.id} restart attempt $attempt/$maxRestarts '
          'backoff=${delay.inMilliseconds}ms',
      workerId: worker.id,
      pid: worker.pid,
      role: worker.role,
      enforced: worker.enforced,
    );
    Future<void>.delayed(delay, () async {
      await _performRestart(worker, attempt);
    });
  }

  Future<void> _performRestart(SandboxWorker worker, int attempt) async {
    _restartScheduled.remove(worker.id);
    if (_disposed ||
        _shuttingDown ||
        _killRequested.contains(worker.id) ||
        worker.state != SandboxWorkerState.starting) {
      return;
    }
    _record(
      action: 'restartAttempt',
      allowed: true,
      detail: 'worker=${worker.id} relaunching (attempt $attempt)',
      workerId: worker.id,
      role: worker.role,
      enforced: _mode == SandboxSupervisorMode.helper && _helperRunning,
    );
    try {
      if (_mode == SandboxSupervisorMode.helper &&
          _helperRunning &&
          _enforced) {
        final payload = await _requestHelperPayload('launch', {
          'workerId': worker.id,
          'command': worker.command,
          if (worker.timeout != null)
            'timeoutMs': worker.timeout!.inMilliseconds,
        });
        final pid = _intOf(payload['pid']);
        if (pid == null) {
          throw const SandboxSupervisorException(
            'helper restart response missing pid',
            code: 'invalid_response',
          );
        }
        if (_disposed ||
            _shuttingDown ||
            _killRequested.contains(worker.id) ||
            worker.state != SandboxWorkerState.starting) {
          try {
            await _requestHelperPayload('kill', {'workerId': worker.id});
          } catch (_) {}
          return;
        }
        worker.pid = pid;
        worker.state = SandboxWorkerState.running;
        worker.startedAt = _clock();
        worker.lastActivityAt = worker.startedAt;
        worker.exitedAt = null;
        worker.exitCode = null;
        worker.signal = null;
        worker.lastError = null;
        _record(
          action: 'workerRestart',
          allowed: true,
          detail: 'worker=${worker.id} restarted pid=$pid '
              'attempt=$attempt/$maxRestarts',
          workerId: worker.id,
          pid: pid,
          role: worker.role,
          enforced: true,
        );
        _dispatchLocalEvent('worker-restarted', {
          'workerId': worker.id,
          'pid': pid,
          'attempt': attempt,
        });
        return;
      }
      // Direct fallback relaunch.
      final process = await _starter(
        worker.command.first,
        worker.command.sublist(1),
        workingDirectory: null,
        environment: null,
        includeParentEnvironment: true,
        mode: ProcessStartMode.normal,
      );
      if (_disposed ||
          _shuttingDown ||
          _killRequested.contains(worker.id) ||
          worker.state != SandboxWorkerState.starting) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
        return;
      }
      _directStdin[worker.id] = process.stdin;
      worker.pid = process.pid;
      worker.state = SandboxWorkerState.running;
      worker.startedAt = _clock();
      worker.lastActivityAt = worker.startedAt;
      worker.exitedAt = null;
      worker.exitCode = null;
      worker.signal = null;
      worker.lastError = null;
      _wireDirectWorker(worker, process);
      _record(
        action: 'workerRestart',
        allowed: true,
        detail: 'worker=${worker.id} restarted pid=${process.pid} '
            'attempt=$attempt/$maxRestarts (direct fallback)',
        workerId: worker.id,
        pid: process.pid,
        role: worker.role,
        enforced: false,
      );
      _dispatchLocalEvent('worker-restarted', {
        'workerId': worker.id,
        'pid': process.pid,
        'attempt': attempt,
      });
    } catch (error) {
      worker.lastError = 'restart failed: $error';
      _record(
        action: 'restartFailed',
        allowed: false,
        detail: 'worker=${worker.id} restart attempt $attempt failed: $error',
        workerId: worker.id,
        pid: worker.pid,
        role: worker.role,
        enforced: worker.enforced,
      );
      if (_disposed ||
          _shuttingDown ||
          _killRequested.contains(worker.id)) {
        return;
      }
      if (autoRestart && worker.restartCount < maxRestarts) {
        worker.state = SandboxWorkerState.failed;
        _scheduleRestart(worker);
      } else {
        worker.state = SandboxWorkerState.failed;
        _finalizeWorkerResources(worker.id);
        _record(
          action: 'restartExhausted',
          allowed: false,
          detail: 'worker=${worker.id} failed after $maxRestarts restart '
              'attempt(s): ${worker.lastError}',
          workerId: worker.id,
          pid: worker.pid,
          role: worker.role,
          enforced: worker.enforced,
        );
        _dispatchLocalEvent('worker-failed', {
          'workerId': worker.id,
          'restarts': worker.restartCount,
          'reason': 'restart_failed',
        });
        _lastError = worker.lastError;
      }
    }
  }

  void _removeDirectTransport(String workerId) {
    _directTransports.remove(workerId);
    final sink = _directStdin.remove(workerId);
    if (sink != null) {
      try {
        sink.close();
      } catch (_) {}
    }
  }

  void _finalizeWorkerResources(String workerId) {
    _removeDirectTransport(workerId);
    siteManager.closeDocument(workerId, now: _clock());
  }

  // ---- helper control RPC ----

  Future<Map<String, dynamic>> _requestHelperPayload(
    String type,
    Map<String, dynamic> payload, {
    Duration? timeout,
  }) async {
    final envelope = await _controlRequest(type, payload, timeout: timeout);
    final payloadMap = _payloadMap(envelope);
    if (envelope.type == SandboxMessageType.error ||
        payloadMap['ok'] == false) {
      final code = payloadMap['code']?.toString() ?? 'helper_error';
      final message =
          payloadMap['message']?.toString() ?? 'helper rejected $type';
      throw SandboxSupervisorException(message, code: code);
    }
    return payloadMap;
  }

  Future<SandboxEnvelope> _controlRequest(
    String type,
    Map<String, dynamic> payload, {
    Duration? timeout,
  }) async {
    if (_disposed) {
      throw const SandboxSupervisorException(
        'supervisor is not accepting requests',
        code: 'disposed',
      );
    }
    if (!_helperRunning || _helperProcess == null) {
      throw const SandboxSupervisorException(
        'helper supervisor is not running',
        code: 'helper_unavailable',
      );
    }
    final messageType = SandboxMessageType.tryParse(type);
    if (messageType == null) {
      throw SandboxSupervisorException(
        'unknown control message type: $type',
        code: 'invalid_type',
      );
    }
    final id = 'ctl-${++_controlSeq}';
    final envelope = SandboxEnvelope(
      id: id,
      type: messageType,
      payload: payload,
      seq: ++_seq,
      pid: _helperPid,
    );
    final line = envelope.toLine(maxBytes: maxMessageBytes);
    final pending = _ControlPending(Completer<SandboxEnvelope>());
    _controlPending[id] = pending;
    final effective = timeout ?? requestTimeout;
    pending.timer = Timer(effective, () {
      final current = _controlPending.remove(id);
      if (current == null) return;
      if (!current.completer.isCompleted) {
        current.completer.completeError(
          TimeoutException(
            'supervisor control "$type" timed out after '
            '${effective.inMilliseconds}ms',
            effective,
          ),
        );
      }
    });
    try {
      await _writeHelperLine(line);
    } catch (error) {
      _controlPending.remove(id);
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(SandboxSupervisorException(
          'failed to write to helper: $error',
          code: 'write_failed',
        ));
      }
    }
    try {
      return await pending.completer.future;
    } finally {
      pending.timer?.cancel();
      _controlPending.remove(id);
    }
  }

  Future<void> _writeHelperLine(String line) async {
    final stdin = _helperProcess?.stdin;
    if (stdin == null) {
      throw const SandboxSupervisorException(
        'helper stdin is unavailable',
        code: 'helper_unavailable',
      );
    }
    stdin.writeln(line);
    await stdin.flush();
  }

  void _failControlPending(Object error) {
    final entries = _controlPending.entries.toList();
    _controlPending.clear();
    for (final entry in entries) {
      entry.value.timer?.cancel();
      if (!entry.value.completer.isCompleted) {
        entry.value.completer.completeError(error);
      }
    }
  }

  // ---- message dispatch / audit ----

  void _dispatchMessage(SandboxEnvelope envelope) {
    if (!_messages.isClosed) {
      _messages.add(envelope);
    }
    for (final listener in List<void Function(SandboxEnvelope)>.of(
      _messageListeners,
    )) {
      try {
        listener(envelope);
      } catch (_) {
        // Listener failures must not break the supervisor loop.
      }
    }
  }

  void _dispatchLocalEvent(String event, Map<String, dynamic> data) {
    if (_disposed && event != 'shutdown') return;
    final envelope = SandboxEnvelope(
      id: 'local-${++_localEventSeq}',
      type: SandboxMessageType.event,
      payload: {'event': event, ...data},
      seq: ++_seq,
      pid: _helperPid,
    );
    if (!_messages.isClosed) {
      _messages.add(envelope);
    }
    for (final listener in List<void Function(SandboxEnvelope)>.of(
      _messageListeners,
    )) {
      try {
        listener(envelope);
      } catch (_) {}
    }
  }

  Map<String, dynamic> _normalizeOutgoingMessage(Object message) {
    Map<String, dynamic> map;
    if (message is SandboxEnvelope) {
      map = message.toJson();
    } else if (message is Map) {
      map = Map<String, dynamic>.from(message);
    } else {
      throw const SandboxSupervisorException(
        'message must be a SandboxEnvelope or Map<String,dynamic>',
        code: 'invalid_message',
      );
    }
    final rawType = map['type'];
    if (rawType is! String || SandboxMessageType.tryParse(rawType) == null) {
      throw SandboxSupervisorException(
        'message type must be a known protocol type, got: $rawType',
        code: 'invalid_message',
      );
    }
    if (map.containsKey('id') && map['id'] != null) {
      final id = map['id'];
      if (id is! String || id.isEmpty || id.length > maxRequestIdLength) {
        throw const SandboxSupervisorException(
          'message id must be null or a non-empty string',
          code: 'invalid_message',
        );
      }
    }
    try {
      encodeSandboxLine(map, maxBytes: maxMessageBytes);
    } on SandboxProtocolException catch (error) {
      throw SandboxSupervisorException(
        'invalid message: ${error.message}',
        code: error.kind.name,
      );
    }
    return map;
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw const SandboxSupervisorException(
        'SandboxSupervisor has been disposed',
        code: 'disposed',
      );
    }
  }

  void _record({
    required String action,
    required bool allowed,
    required String detail,
    String? workerId,
    int? pid,
    ProcessRole? role,
    bool? enforced,
  }) {
    _audit.add(SandboxSupervisorAuditEntry(
      timestamp: _clock(),
      action: action,
      allowed: allowed,
      detail: detail,
      workerId: workerId,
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

Map<String, dynamic> _payloadMap(SandboxEnvelope envelope) {
  final payload = envelope.payload;
  if (payload is Map<String, dynamic>) return payload;
  if (payload is Map) return Map<String, dynamic>.from(payload);
  return const {};
}

int? _intOf(Object? value) {
  if (value is int) return value;
  if (value is num && value.isFinite && value == value.roundToDouble()) {
    return value.toInt();
  }
  if (value is String) return int.tryParse(value.trim());
  return null;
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

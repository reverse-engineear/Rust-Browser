// Opt-in UI controller for rendering pages through the OS-sandboxed engine
// renderer.
//
// This is the thin shell-facing wrapper around [SandboxEngineRenderer] /
// [SandboxSiteHost]. Nothing is probed or spawned until [probe] or
// [renderHtml] is called, so the default (Secure Mode off) startup path is
// completely untouched.
//
// The controller is intentionally honest: if the helper/renderer binaries are
// missing, the supervisor protocol is unsupported, seccomp is unavailable, or
// the opened renderer is an in-process fallback, callers get
// `fallback: true` plus a reason and should keep using the normal in-process
// engine. Successful renders return an immutable [EngineScene] parsed from the
// worker's scene JSON. The sandbox scene is read-only; pages that need the
// in-process JS/host bridge (fetch/XHR/timers/external scripts/WebSockets)
// are detected up front via [htmlRequiresHostBridge] and fall back safely.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import '../engine/engine.dart';
import 'sandbox_engine_renderer.dart';
import 'sandbox_resources.dart';
import 'sandbox_site_host.dart';
import 'sandbox_supervisor.dart';

const int defaultSandboxUiCacheCapacity = 4;
const Duration defaultSandboxUiProbeTimeout = Duration(seconds: 5);
const Duration defaultSandboxUiHandshakeTimeout = Duration(seconds: 10);
const Duration defaultSandboxUiRenderTimeout = Duration(seconds: 20);

const Object _keepValue = Object();

/// Observable status of the opt-in sandbox renderer.
class SandboxUiStatus {
  /// Both helper + `sandbox_renderer` binary are usable.
  final bool available;

  /// The last opened renderer session was actually enforced by the OS
  /// sandbox (never true for in-process fallback).
  final bool enforced;

  /// The sandbox cannot currently be used; callers must use the in-process
  /// renderer.
  final bool fallback;

  /// Human-readable reason when unavailable/falling back/failing.
  final String? reason;

  /// Resolved `sandbox_helper` path, if any.
  final String? helperPath;

  /// Resolved `sandbox_renderer` binary path, if any.
  final String? rendererPath;

  /// Isolation report reported by the worker (`appliedIsolation` /
  /// `applied_namespaces`), or an empty map before a session is opened.
  final Map<String, dynamic> appliedIsolation;

  /// Parsed helper capability metadata (best-effort, never throws).
  final Map<String, dynamic> capabilities;

  /// Whether [probe] has completed at least once.
  final bool probed;

  /// Last low-level error, if any.
  final String? error;

  const SandboxUiStatus({
    required this.available,
    required this.enforced,
    required this.fallback,
    this.reason,
    this.helperPath,
    this.rendererPath,
    this.appliedIsolation = const {},
    this.capabilities = const {},
    this.probed = false,
    this.error,
  });

  static const SandboxUiStatus unknown = SandboxUiStatus(
    available: false,
    enforced: false,
    fallback: false,
    probed: false,
  );

  static const SandboxUiStatus unavailable = SandboxUiStatus(
    available: false,
    enforced: false,
    fallback: true,
    reason: 'sandbox renderer unavailable',
    probed: true,
  );

  bool get usable => available && !fallback;

  SandboxUiStatus copyWith({
    bool? available,
    bool? enforced,
    bool? fallback,
    Object? reason = _keepValue,
    Object? helperPath = _keepValue,
    Object? rendererPath = _keepValue,
    Map<String, dynamic>? appliedIsolation,
    Map<String, dynamic>? capabilities,
    bool? probed,
    Object? error = _keepValue,
  }) {
    return SandboxUiStatus(
      available: available ?? this.available,
      enforced: enforced ?? this.enforced,
      fallback: fallback ?? this.fallback,
      reason:
          identical(reason, _keepValue) ? this.reason : reason as String?,
      helperPath: identical(helperPath, _keepValue)
          ? this.helperPath
          : helperPath as String?,
      rendererPath: identical(rendererPath, _keepValue)
          ? this.rendererPath
          : rendererPath as String?,
      appliedIsolation: appliedIsolation ?? this.appliedIsolation,
      capabilities: capabilities ?? this.capabilities,
      probed: probed ?? this.probed,
      error: identical(error, _keepValue) ? this.error : error as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        'available': available,
        'enforced': enforced,
        'fallback': fallback,
        if (reason != null) 'reason': reason,
        if (helperPath != null) 'helperPath': helperPath,
        if (rendererPath != null) 'rendererPath': rendererPath,
        'appliedIsolation': appliedIsolation,
        'capabilities': capabilities,
        'probed': probed,
        if (error != null) 'error': error,
      };

  @override
  String toString() =>
      'SandboxUiStatus(available=$available, enforced=$enforced, '
      'fallback=$fallback${reason != null ? ', reason=$reason' : ''}'
      '${helperPath != null ? ', helper=$helperPath' : ''})';
}

/// Result of one sandbox render attempt.
class SandboxUiRenderResult {
  /// Parsed scene on success; null when the caller must fall back.
  final EngineScene? scene;

  /// True when the caller must use the normal in-process renderer.
  final bool fallback;

  /// Failure/fallback reason (never fabricated when the render succeeded).
  final String? error;

  /// Stable machine-readable code (`unavailable`, `cancelled`, `disposed`,
  /// `host_bridge_required`, `render_failed`, `invalid_scene`, ...).
  final String? code;

  /// Whether the render came from an actually enforced sandbox session.
  final bool enforced;

  /// Whether this result was served from the bounded render cache.
  final bool fromCache;

  /// Isolation report from the renderer session used for this result.
  final Map<String, dynamic> appliedIsolation;

  const SandboxUiRenderResult({
    this.scene,
    required this.fallback,
    this.error,
    this.code,
    this.enforced = false,
    this.fromCache = false,
    this.appliedIsolation = const {},
  });

  bool get ok => scene != null && !fallback;

  SandboxUiRenderResult copyWith({
    EngineScene? scene,
    bool? fallback,
    Object? error = _keepValue,
    Object? code = _keepValue,
    bool? enforced,
    bool? fromCache,
    Map<String, dynamic>? appliedIsolation,
  }) {
    return SandboxUiRenderResult(
      scene: scene ?? this.scene,
      fallback: fallback ?? this.fallback,
      error: identical(error, _keepValue) ? this.error : error as String?,
      code: identical(code, _keepValue) ? this.code : code as String?,
      enforced: enforced ?? this.enforced,
      fromCache: fromCache ?? this.fromCache,
      appliedIsolation: appliedIsolation ?? this.appliedIsolation,
    );
  }

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'fallback': fallback,
        'enforced': enforced,
        'fromCache': fromCache,
        if (code != null) 'code': code,
        if (error != null) 'error': error,
        if (scene != null)
          'scene': {
            'width': scene!.width,
            'height': scene!.height,
            'background': scene!.background,
            'boxCount': scene!.boxes.length,
          },
        'appliedIsolation': appliedIsolation,
      };

  @override
  String toString() =>
      'SandboxUiRenderResult(ok=$ok, fallback=$fallback'
      '${code != null ? ', code=$code' : ''}'
      '${error != null ? ', error=$error' : ''}'
      '${fromCache ? ', fromCache' : ''})';
}

/// Opens a renderer through [SandboxEngineRenderer.open]. Injectable for
/// tests so UI logic can be exercised without helper/renderer binaries.
typedef SandboxUiEngineOpener = Future<SandboxEngineRendererOpenResult>
    Function(
  SandboxSiteHost host, {
  required String url,
  required String? rendererPath,
  required SandboxResourceLimits resources,
  required Duration handshakeTimeout,
  required bool allowFallback,
});

class _EngineLease {
  final SandboxSiteHost host;
  final SandboxEngineRenderer engine;
  bool _closed = false;

  _EngineLease(this.host, this.engine);

  Future<void> close(String reason) async {
    if (_closed) return;
    _closed = true;
    try {
      if (!host.isDisposed && host.rendererById(engine.rendererId) != null) {
        await host.closeRenderer(engine.sandboxRenderer, reason: reason);
      } else {
        await engine.dispose();
      }
    } catch (_) {
      try {
        await engine.dispose();
      } catch (_) {}
    }
  }
}

class SandboxUiController {
  final String? rendererPath;
  final String? helperPath;
  final SandboxResourceLimits? resources;
  final Duration probeTimeout;
  final Duration handshakeTimeout;
  final Duration renderTimeout;
  final int cacheCapacity;
  final SandboxUiEngineOpener? engineOpener;
  final SandboxSupervisor? supervisor;

  /// Keep sandboxed renderer processes alive for reuse by later renders of
  /// the same origin (bounded LRU pool), instead of opening and closing a
  /// worker for every document. Opt-in so callers/tests that expect one-shot
  /// leases keep their behavior unless enabled.
  final bool reuseRenderers;

  /// Maximum number of pooled per-origin renderer leases.
  final int maxReusableRenderers;

  bool _requireIsolation;
  SandboxSupervisor? _ownedSupervisor;
  SandboxSiteHost? _host;
  SandboxUiStatus? _status;
  Future<SandboxUiStatus>? _probeFuture;
  final LinkedHashMap<String, SandboxUiRenderResult> _cache =
      LinkedHashMap<String, SandboxUiRenderResult>();
  _EngineLease? _activeLease;
  final LinkedHashMap<String, _EngineLease> _rendererPool =
      LinkedHashMap<String, _EngineLease>();
  int _epoch = 0;
  bool _disposed = false;

  SandboxUiController({
    this.rendererPath,
    this.helperPath,
    this.resources,
    bool requireIsolation = false,
    this.probeTimeout = defaultSandboxUiProbeTimeout,
    this.handshakeTimeout = defaultSandboxUiHandshakeTimeout,
    this.renderTimeout = defaultSandboxUiRenderTimeout,
    int cacheCapacity = defaultSandboxUiCacheCapacity,
    this.engineOpener,
    this.supervisor,
    this.reuseRenderers = false,
    int maxReusableRenderers = 4,
  })  : _requireIsolation = requireIsolation,
        cacheCapacity = cacheCapacity < 0 ? 0 : cacheCapacity,
        maxReusableRenderers =
            maxReusableRenderers < 1 ? 1 : maxReusableRenderers;

  bool get isDisposed => _disposed;
  bool get requireIsolation => _requireIsolation;
  SandboxUiStatus? get status => _status;
  SandboxUiStatus get currentStatus => _status ?? SandboxUiStatus.unknown;
  int get cacheSize => _cache.length;

  /// Number of live renderer leases currently held for same-origin reuse.
  int get rendererPoolSize => _rendererPool.length;

  static String _reuseKeyFor(String url) {
    try {
      final uri = Uri.parse(url);
      if (uri.hasScheme && uri.host.isNotEmpty) {
        final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
        return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:$port';
      }
    } catch (_) {}
    return url;
  }

  void clearRendererPool() {
    final leases = _rendererPool.values.toList(growable: false);
    _rendererPool.clear();
    for (final lease in leases) {
      unawaited(lease.close('pool-cleared'));
    }
  }

  Future<void> _evictOldestPooled(Set<_EngineLease> protect) async {
    while (_rendererPool.length > maxReusableRenderers) {
      String? victimKey;
      for (final entry in _rendererPool.entries) {
        if (!protect.contains(entry.value)) {
          victimKey = entry.key;
          break;
        }
      }
      if (victimKey == null) break;
      final victim = _rendererPool.remove(victimKey);
      if (victim != null) await victim.close('pool-evicted');
    }
  }

  void setRequireIsolation(bool value) {
    if (_requireIsolation == value) return;
    _requireIsolation = value;
  }

  /// Detects pages whose scripts expect the in-process browser JS host bridge
  /// (network fetch/XHR, timers, WebSockets/SSE, storage/cookies or external
  /// script files). The sandbox worker only performs the initial render, so
  /// these pages should use the normal in-process engine instead.
  static final RegExp _hostBridgePattern = RegExp(
    r'''<\s*script\b[^>]*\bsrc\s*=|'''
    r'''\bfetch\s*\(|'''
    r'''\bXMLHttpRequest\b|'''
    r'''\bWebSocket\b|'''
    r'''\bEventSource\b|'''
    r'''\bsetTimeout\s*\(|'''
    r'''\bsetInterval\s*\(|'''
    r'''\blocalStorage\b|'''
    r'''\bsessionStorage\b|'''
    r'''document\s*\.\s*cookie''',
    caseSensitive: false,
    dotAll: true,
  );

  static bool htmlRequiresHostBridge(String html) =>
      _hostBridgePattern.hasMatch(html);

  SandboxSupervisor _ensureSupervisor() {
    final injected = supervisor;
    if (injected != null) return injected;
    return _ownedSupervisor ??= SandboxSupervisor(
      helperPath: helperPath,
      autoRestart: false,
      maxRestarts: 0,
    );
  }

  SandboxSiteHost _ensureHost() {
    final existing = _host;
    if (existing != null) return existing;
    final sup = _ensureSupervisor();
    return _host = SandboxSiteHost(
      policy: sup.policy,
      supervisor: sup,
      // The UI handles fallback itself; never silently substitute an
      // in-process renderer and pretend it rendered in the sandbox.
      allowInProcessFallback: false,
    );
  }

  /// Probes helper + renderer capabilities without throwing. Results are
  /// cached until [forceRefresh] is true.
  Future<SandboxUiStatus> probe({
    bool forceRefresh = false,
    Duration? timeout,
  }) {
    if (_disposed) return Future.value(_disposedStatus());
    if (!forceRefresh && _status != null && _status!.probed) {
      return Future.value(_status!);
    }
    final pending = _probeFuture;
    if (pending != null) return pending;
    late final Future<SandboxUiStatus> future;
    future = _probeAndStore(timeout ?? probeTimeout).whenComplete(() {
      if (identical(_probeFuture, future)) _probeFuture = null;
    });
    _probeFuture = future;
    return future;
  }

  Future<SandboxUiStatus> _probeAndStore(Duration timeout) async {
    SandboxUiStatus result;
    try {
      result = await _runProbe(timeout);
    } catch (error) {
      result = SandboxUiStatus(
        available: false,
        enforced: false,
        fallback: true,
        reason: 'sandbox probe failed: $error',
        helperPath: _safeHelperPath(),
        rendererPath: _safeRendererPath(),
        probed: true,
        error: '$error',
      );
    }
    if (_disposed) return _disposedStatus();
    _status = result;
    return result;
  }

  String? _safeHelperPath() {
    try {
      return _ensureSupervisor().helperPath;
    } catch (_) {
      return helperPath;
    }
  }

  String? _safeRendererPath() {
    try {
      return SandboxEngineRenderer.resolveRendererBinary(
        explicitPath: rendererPath,
      );
    } catch (_) {
      return null;
    }
  }

  Future<SandboxUiStatus> _runProbe(Duration timeout) async {
    final resolvedRenderer = _safeRendererPath();
    String? resolvedHelper;
    SandboxSupervisor? sup;
    late SandboxSupervisorProbe helperProbe;
    try {
      sup = _ensureSupervisor();
      resolvedHelper = sup.helperPath;
      helperProbe = await sup.probe(timeout: timeout);
    } catch (error) {
      helperProbe = SandboxSupervisorProbe.unavailable(
        error: 'sandbox_helper probe failed: $error',
        helperPath: resolvedHelper,
      );
    }
    final helperPathResolved = helperProbe.helperPath ?? resolvedHelper;
    final caps = _parseCapabilities(helperProbe.rawOutput, helperProbe);

    SandboxUiStatus unavailable(String reason, {String? code}) =>
        SandboxUiStatus(
          available: false,
          enforced: false,
          fallback: true,
          reason: reason,
          helperPath: helperPathResolved,
          rendererPath: resolvedRenderer,
          capabilities: caps,
          appliedIsolation: _status?.appliedIsolation ?? const {},
          probed: true,
          error: code == null ? reason : '$code: $reason',
        );

    if (resolvedRenderer == null) {
      return unavailable(
        'sandbox_renderer binary not found '
        '(set SANDBOX_RENDERER_BIN or build '
        'engine/target/debug/sandbox_renderer)',
        code: 'renderer_not_found',
      );
    }
    if (!helperProbe.helperAvailable) {
      return unavailable(
        helperProbe.error ??
            'sandbox_helper not found '
                '(set SANDBOX_HELPER or build '
                'engine/target/debug/sandbox_helper)',
        code: 'helper_unavailable',
      );
    }
    if (!helperProbe.supervisorSupported) {
      return unavailable(
        'sandbox_helper does not support the --supervise protocol',
        code: 'supervisor_unsupported',
      );
    }
    if (!helperProbe.supported) {
      return unavailable(
        'sandbox_helper supervisor protocol ${helperProbe.protocolVersion} '
        'is not supported',
        code: 'protocol_unsupported',
      );
    }
    if (!helperProbe.noNewPrivs) {
      return unavailable(
        'sandbox_helper could not probe no_new_privs',
        code: 'no_new_privs_unavailable',
      );
    }
    if (!helperProbe.seccomp) {
      return unavailable(
        'seccomp filter is unavailable; strict renderer profile cannot be '
        'enforced',
        code: 'seccomp_unavailable',
      );
    }
    if (_requireIsolation) {
      final rawRequire = caps.containsKey('requireIsolation')
          ? caps['requireIsolation']
          : caps['require_isolation'];
      if (rawRequire == false) {
        return unavailable(
          'sandbox_helper does not support --require-isolation',
          code: 'require_isolation_unsupported',
        );
      }
    }
    return SandboxUiStatus(
      available: true,
      enforced: false,
      fallback: false,
      reason: null,
      helperPath: helperPathResolved,
      rendererPath: resolvedRenderer,
      capabilities: caps,
      appliedIsolation: _status?.appliedIsolation ?? const {},
      probed: true,
    );
  }

  Map<String, dynamic> _parseCapabilities(
    String rawOutput,
    SandboxSupervisorProbe probe,
  ) {
    final caps = <String, dynamic>{};
    final raw = rawOutput.trim();
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final map = Map<String, dynamic>.from(decoded);
          final helperCaps = map['helper_capabilities'];
          if (helperCaps is Map) {
            helperCaps.forEach((key, value) {
              final copied = _copyValue(value);
              if (copied != null) caps['$key'] = copied;
            });
          }
          for (final key in const [
            'helper',
            'helper_version',
            'arch',
            'protocol_version',
            'supervisor_protocol',
            'seccomp_profiles',
            'seccomp_profile',
            'namespaces',
            'root_confinement',
            'deny_gpu',
            'require_isolation',
            'max_message_bytes',
          ]) {
            if (map.containsKey(key) && !caps.containsKey(key)) {
              final copied = _copyValue(map[key]);
              if (copied != null) caps[key] = copied;
            }
          }
        }
      } catch (_) {
        // Capability metadata is best-effort only.
      }
    }
    caps['helperAvailable'] = probe.helperAvailable;
    caps['supervisorSupported'] = probe.supervisorSupported;
    caps['protocolVersion'] = probe.protocolVersion;
    caps['noNewPrivs'] = probe.noNewPrivs;
    caps['seccomp'] = probe.seccomp;
    return Map.unmodifiable(caps);
  }

  static Object? _copyValue(Object? value) {
    if (value == null || value is num || value is bool || value is String) {
      return value;
    }
    if (value is Map) {
      return Map<String, dynamic>.unmodifiable(
        value.map((k, v) => MapEntry('$k', _copyValue(v))),
      );
    }
    if (value is List) {
      return List<dynamic>.unmodifiable(value.map(_copyValue));
    }
    return value.toString();
  }

  static Map<String, dynamic> _mapOf(Object? value) {
    if (value is Map<String, dynamic>) {
      return Map<String, dynamic>.unmodifiable(
        value.map((k, v) => MapEntry(k, _copyValue(v))),
      );
    }
    if (value is Map) {
      return Map<String, dynamic>.unmodifiable(
        value.map((k, v) => MapEntry('$k', _copyValue(v))),
      );
    }
    return const {};
  }

  Map<String, dynamic> _isolationOf(SandboxEngineRenderer engine) {
    final sr = engine.sandboxRenderer;
    final out = <String, dynamic>{};
    final reported = sr.appliedIsolation;
    if (reported != null && reported.isNotEmpty) {
      out.addAll(_mapOf(reported));
    }
    if (sr.appliedNamespaces.isNotEmpty) {
      out.putIfAbsent(
        'applied_namespaces',
        () => Map<String, dynamic>.unmodifiable(
          sr.appliedNamespaces.map((k, v) => MapEntry(k, v)),
        ),
      );
    }
    return Map.unmodifiable(out);
  }

  SandboxResourceLimits _effectiveResources() {
    final base = resources ?? SandboxResourceLimits();
    return base.copyWith(
      seccompProfile: base.seccompProfile,
      denyNet: true,
      netMode: SandboxNetMode.isolated,
      denyGpu: true,
      requireIsolation: base.requireIsolation || _requireIsolation,
    );
  }

  static String _cacheKey({
    required String html,
    required String url,
    required double width,
    required double height,
    required String css,
  }) {
    final htmlHash = _stableHash(html);
    final cssHash = _stableHash(css);
    return '$url|${width.round()}x${height.round()}|'
        '${html.length}:$htmlHash|${css.length}:$cssHash';
  }

  static int _stableHash(String value) {
    var hash = 0x811c9dc5;
    for (final unit in value.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  void _cachePut(String key, SandboxUiRenderResult result) {
    if (cacheCapacity <= 0 || result.scene == null) return;
    _cache.remove(key);
    _cache[key] = result;
    while (_cache.length > cacheCapacity) {
      _cache.remove(_cache.keys.first);
    }
  }

  void clearCache() => _cache.clear();

  /// Invalidates any in-flight render (for example on tab switch/new
  /// navigation). The pending call resolves with `fallback: true` and
  /// `code: 'cancelled'`; the worker session is disposed as soon as possible.
  void cancel() {
    if (_disposed) return;
    _epoch++;
    final lease = _activeLease;
    _activeLease = null;
    if (lease != null) unawaited(lease.close('cancelled'));
  }

  SandboxUiStatus _disposedStatus() => SandboxUiStatus(
        available: false,
        enforced: false,
        fallback: true,
        reason: 'sandbox UI controller disposed',
        helperPath: _status?.helperPath,
        rendererPath: _status?.rendererPath,
        appliedIsolation: _status?.appliedIsolation ?? const {},
        capabilities: _status?.capabilities ?? const {},
        probed: true,
        error: 'disposed',
      );

  SandboxUiRenderResult _cancelledResult() => SandboxUiRenderResult(
        scene: null,
        fallback: true,
        error: _disposed
            ? 'sandbox UI controller disposed'
            : 'sandbox render cancelled',
        code: _disposed ? 'disposed' : 'cancelled',
        enforced: false,
      );

  Future<void> _closeUnleased(
    SandboxSiteHost host,
    SandboxEngineRenderer engine,
  ) async {
    await _EngineLease(host, engine).close('discarded');
  }

  /// Renders [html] through the sandboxed engine worker and returns the
  /// parsed [EngineScene]. The returned result always carries `fallback` and
  /// `error`/`code` so callers can safely continue with the in-process
  /// renderer when [SandboxUiRenderResult.scene] is null.
  Future<SandboxUiRenderResult> renderHtml(
    String html, {
    required String url,
    double width = 800,
    double viewportHeight = 844,
    String? css,
    Duration? timeout,
    bool bypassCache = false,
  }) async {
    if (_disposed) return _cancelledResult();
    final target = url.trim();
    if (target.isEmpty) {
      return const SandboxUiRenderResult(
        fallback: true,
        code: 'invalid_url',
        error: 'url must not be empty',
      );
    }
    if (!width.isFinite || width <= 0) {
      return const SandboxUiRenderResult(
        fallback: true,
        code: 'invalid_width',
        error: 'width must be a positive number',
      );
    }
    if (!viewportHeight.isFinite || viewportHeight <= 0) {
      return const SandboxUiRenderResult(
        fallback: true,
        code: 'invalid_height',
        error: 'height must be a positive number',
      );
    }
    final cssText = css ?? '';
    if (htmlRequiresHostBridge(html)) {
      return const SandboxUiRenderResult(
        fallback: true,
        code: 'host_bridge_required',
        error: 'page scripts need the in-process JS host bridge; '
            'using in-process renderer',
      );
    }
    final cacheKey = _cacheKey(
      html: html,
      url: target,
      width: width,
      height: viewportHeight,
      css: cssText,
    );
    if (!bypassCache) {
      final cached = _cache.remove(cacheKey);
      if (cached != null) {
        _cache[cacheKey] = cached;
        return cached.copyWith(fromCache: true);
      }
    }

    final renderEpoch = _epoch;
    SandboxUiStatus probed;
    try {
      probed = await probe();
    } catch (error) {
      probed = SandboxUiStatus(
        available: false,
        enforced: false,
        fallback: true,
        reason: 'sandbox probe failed: $error',
        probed: true,
        error: '$error',
      );
    }
    if (_disposed || renderEpoch != _epoch) return _cancelledResult();
    if (!probed.available) {
      return SandboxUiRenderResult(
        scene: null,
        fallback: true,
        error: probed.reason ?? 'sandbox renderer unavailable',
        code: 'unavailable',
        enforced: false,
        appliedIsolation: probed.appliedIsolation,
      );
    }

    _EngineLease? lease;
    SandboxSiteHost? host;
    final reuseKey = _reuseKeyFor(target);
    try {
      host = _ensureHost();
      final effectiveResources = _effectiveResources();
      if (reuseRenderers && _rendererPool.containsKey(reuseKey)) {
        final pooled = _rendererPool.remove(reuseKey)!;
        final pooledEngine = pooled.engine;
        if (!pooled._closed &&
            !pooledEngine.inProcess &&
            pooledEngine.enforced &&
            !pooledEngine.sandboxRenderer.isDisposed &&
            (pooledEngine.sandboxRenderer.isReady ||
                pooledEngine.sandboxRenderer.isActive)) {
          lease = pooled;
        } else {
          await pooled.close('pool-stale');
        }
      }
      if (lease == null) {
        final open = engineOpener ?? _defaultOpen;
        final opened = await open(
          host,
          url: target,
          rendererPath: rendererPath,
          resources: effectiveResources,
          handshakeTimeout: handshakeTimeout,
          allowFallback: false,
        );
        if (_disposed || renderEpoch != _epoch) {
          final discarded = opened.renderer;
          if (discarded != null) await _closeUnleased(host, discarded);
          return _cancelledResult();
        }
        if (!opened.ok || opened.renderer == null) {
          final reason = opened.fallbackReason ??
              opened.error ??
              'sandbox renderer failed to open';
          _status = probed.copyWith(
            available: false,
            enforced: false,
            fallback: true,
            reason: reason,
            error: reason,
            appliedIsolation: const {},
            probed: true,
          );
          return SandboxUiRenderResult(
            scene: null,
            fallback: true,
            error: reason,
            code: opened.code ?? 'open_failed',
            enforced: false,
          );
        }
        final engine = opened.renderer!;
        lease = _EngineLease(host, engine);
        _activeLease = lease;
        if (opened.fallback ||
            opened.inProcessFallback ||
            !engine.enforced ||
            engine.inProcess) {
          final reason = engine.fallbackReason ??
              opened.fallbackReason ??
              'sandbox isolation was not enforced; using in-process renderer';
          await lease.close('fallback');
          if (identical(_activeLease, lease)) _activeLease = null;
          _status = probed.copyWith(
            available: false,
            enforced: false,
            fallback: true,
            reason: reason,
            error: reason,
            appliedIsolation: const {},
            probed: true,
          );
          return SandboxUiRenderResult(
            scene: null,
            fallback: true,
            error: reason,
            code: 'fallback',
            enforced: false,
          );
        }
      } else {
        _activeLease = lease;
      }
      final engine = lease.engine;

      final isolation = _isolationOf(engine);
      _status = probed.copyWith(
        available: true,
        enforced: true,
        fallback: false,
        reason: null,
        helperPath: probed.helperPath,
        rendererPath: engine.binaryPath ?? probed.rendererPath,
        appliedIsolation: isolation,
        error: null,
        probed: true,
      );
      final rendered = await engine.renderHtml(
        html,
        url: target,
        width: width,
        height: viewportHeight,
        ops: cssText.trim().isEmpty
            ? null
            : [
                <String, dynamic>{'op': 'css', 'css': cssText},
              ],
        timeout: timeout ?? renderTimeout,
      );
      if (_disposed || renderEpoch != _epoch) return _cancelledResult();
      if (!rendered.ok) {
        final reason = rendered.error ?? 'sandbox render failed';
        _status = _status?.copyWith(
          enforced: false,
          fallback: true,
          reason: reason,
          error: reason,
          probed: true,
        );
        return SandboxUiRenderResult(
          scene: null,
          fallback: true,
          error: reason,
          code: rendered.code ?? 'render_failed',
          enforced: false,
          appliedIsolation: isolation,
        );
      }
      final sceneJson = rendered.sceneJson ??
          (rendered.scene == null ? null : jsonEncode(rendered.scene));
      if (sceneJson == null || sceneJson.trim().isEmpty) {
        const reason = 'render response did not contain scene JSON';
        _status = _status?.copyWith(
          enforced: false,
          fallback: true,
          reason: reason,
          error: reason,
          probed: true,
        );
        return SandboxUiRenderResult(
          scene: null,
          fallback: true,
          error: reason,
          code: 'invalid_scene',
          enforced: false,
          appliedIsolation: isolation,
        );
      }
      EngineScene scene;
      try {
        scene = EngineScene.fromJsonString(sceneJson);
      } catch (error) {
        final reason = 'failed to parse sandbox scene JSON: $error';
        _status = _status?.copyWith(
          enforced: false,
          fallback: true,
          reason: reason,
          error: reason,
          probed: true,
        );
        return SandboxUiRenderResult(
          scene: null,
          fallback: true,
          error: reason,
          code: 'invalid_scene',
          enforced: false,
          appliedIsolation: isolation,
        );
      }
      final result = SandboxUiRenderResult(
        scene: scene,
        fallback: false,
        enforced: true,
        appliedIsolation: isolation,
      );
      _cachePut(cacheKey, result);
      if (reuseRenderers) {
        if (identical(_activeLease, lease)) _activeLease = null;
        // Re-insert at the most-recently-used end of the bounded pool and
        // close any evicted lease.
        _rendererPool.remove(reuseKey);
        _rendererPool[reuseKey] = lease;
        lease = null;
        await _evictOldestPooled(<_EngineLease>{});
      }
      return result;
    } catch (error) {
      if (_disposed || renderEpoch != _epoch) return _cancelledResult();
      final reason = 'sandbox render error: $error';
      _status = (_status ?? probed).copyWith(
        available: _status?.available ?? probed.available,
        enforced: false,
        fallback: true,
        reason: reason,
        error: reason,
        probed: true,
      );
      return SandboxUiRenderResult(
        scene: null,
        fallback: true,
        error: reason,
        code: 'render_error',
        enforced: false,
      );
    } finally {
      final active = lease;
      if (active != null) {
        await active.close('render-complete');
        if (identical(_activeLease, active)) _activeLease = null;
      }
    }
  }

  /// Alias for [renderHtml] returning a result whose [SandboxUiRenderResult.scene]
  /// is the parsed [EngineScene?] plus fallback flag/error.
  Future<SandboxUiRenderResult> renderToScene(
    String html, {
    required String url,
    double width = 800,
    double viewportHeight = 844,
    String? css,
    Duration? timeout,
    bool bypassCache = false,
  }) =>
      renderHtml(
        html,
        url: url,
        width: width,
        viewportHeight: viewportHeight,
        css: css,
        timeout: timeout,
        bypassCache: bypassCache,
      );

  static Future<SandboxEngineRendererOpenResult> _defaultOpen(
    SandboxSiteHost host, {
    required String url,
    required String? rendererPath,
    required SandboxResourceLimits resources,
    required Duration handshakeTimeout,
    required bool allowFallback,
  }) =>
      SandboxEngineRenderer.open(
        host: host,
        url: url,
        rendererPath: rendererPath,
        resources: resources,
        handshakeTimeout: handshakeTimeout,
        allowFallback: allowFallback,
      );

  /// Cancels in-flight work, closes any worker/host, and releases resources.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _epoch++;
    final lease = _activeLease;
    _activeLease = null;
    if (lease != null) {
      await lease.close('disposed');
    }
    final pooled = _rendererPool.values.toList(growable: false);
    _rendererPool.clear();
    for (final pooledLease in pooled) {
      await pooledLease.close('disposed');
    }
    _cache.clear();
    _status = _disposedStatus();
    final host = _host;
    _host = null;
    if (host != null) {
      try {
        await host.dispose();
      } catch (_) {}
    } else {
      final sup = _ownedSupervisor;
      _ownedSupervisor = null;
      if (sup != null) {
        try {
          await sup.dispose();
        } catch (_) {}
      }
    }
  }
}

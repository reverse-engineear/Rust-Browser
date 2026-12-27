// Multi-renderer site host: orchestrates sandboxed renderer sessions per site,
// applies COOP/COEP cross-origin isolation decisions, routes renderer resource
// requests through the policy-checked [IpcBroker], enforces renderer/process
// and memory limits, and records a bounded audit log.
//
// When `sandbox_helper` is unavailable, [SandboxSiteHost] degrades to an
// honest in-process fallback (`enforced=false`, `inProcess=true`). Fallback
// renderers still pass through broker policy checks for resource routing, but
// no OS-level isolation exists.

import 'dart:async';
import 'dart:io';

import 'ipc_broker.dart';
import 'sandbox_policy.dart';
import 'sandbox_protocol.dart';
import 'sandbox_renderer.dart';
import 'sandbox_resources.dart';
import 'sandbox_supervisor.dart';
import 'site_isolation.dart';

typedef SandboxHostResourceFetcher = FutureOr<Map<String, dynamic>> Function(
  String method,
  Map<String, dynamic> payload,
  SandboxRenderer renderer,
);

typedef SandboxHostFileReader = FutureOr<String> Function(
  String path,
  SandboxRenderer renderer,
);

class SandboxSiteHostAuditEntry {
  final DateTime timestamp;
  final String action;
  final bool allowed;
  final String detail;
  final String? url;
  final String? rendererId;
  final String? workerId;
  final String? code;
  final bool? enforced;

  const SandboxSiteHostAuditEntry({
    required this.timestamp,
    required this.action,
    required this.allowed,
    required this.detail,
    this.url,
    this.rendererId,
    this.workerId,
    this.code,
    this.enforced,
  });

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toUtc().toIso8601String(),
        'action': action,
        'allowed': allowed,
        'detail': detail,
        if (url != null) 'url': url,
        if (rendererId != null) 'rendererId': rendererId,
        if (workerId != null) 'workerId': workerId,
        if (code != null) 'code': code,
        if (enforced != null) 'enforced': enforced,
      };

  @override
  String toString() =>
      'SandboxSiteHostAuditEntry($action allowed=$allowed'
      '${code != null ? ' code=$code' : ''}: $detail)';
}

class SandboxRendererOpenResult {
  final bool ok;
  final SandboxRenderer? renderer;
  final bool enforced;
  final bool inProcessFallback;
  final bool reused;
  final bool crossOriginIsolated;
  final CrossOriginIsolationContext? isolationContext;
  final String? fallbackReason;
  final String? error;
  final String? code;

  const SandboxRendererOpenResult({
    required this.ok,
    required this.enforced,
    required this.inProcessFallback,
    this.renderer,
    this.reused = false,
    this.crossOriginIsolated = false,
    this.isolationContext,
    this.fallbackReason,
    this.error,
    this.code,
  });

  String? get rendererId => renderer?.rendererId;
  String? get workerId => renderer?.workerId;
  int? get pid => renderer?.pid;
  int? get siteProcessId => renderer?.siteProcessId;
  String? get siteKey => renderer?.siteKey.serialized;
  bool get isReady => renderer?.isReady ?? false;

  Map<String, dynamic> toJson() => {
        'ok': ok,
        if (renderer != null) 'rendererId': renderer!.rendererId,
        if (renderer?.workerId != null) 'workerId': renderer!.workerId,
        if (renderer?.pid != null) 'pid': renderer!.pid,
        if (renderer?.siteProcessId != null)
          'siteProcessId': renderer!.siteProcessId,
        if (renderer != null) 'siteKey': renderer!.siteKey.serialized,
        'enforced': enforced,
        'inProcessFallback': inProcessFallback,
        'reused': reused,
        'crossOriginIsolated': crossOriginIsolated,
        if (isolationContext != null)
          'isolation': isolationContext!.toJson(),
        if (fallbackReason != null) 'fallbackReason': fallbackReason,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
      };

  @override
  String toString() =>
      'SandboxRendererOpenResult(ok=$ok, renderer=$rendererId, '
      'enforced=$enforced, inProcess=$inProcessFallback'
      '${error != null ? ', error=$error' : ''})';
}

class SandboxSiteHostSelfTestResult {
  final bool ok;
  final bool skipped;
  final bool enforced;
  final String? reason;
  final String? error;
  final String? rendererId;
  final String? workerId;
  final Map<String, bool> checks;

  const SandboxSiteHostSelfTestResult({
    required this.ok,
    required this.enforced,
    this.skipped = false,
    this.reason,
    this.error,
    this.rendererId,
    this.workerId,
    this.checks = const {},
  });

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'skipped': skipped,
        'enforced': enforced,
        if (reason != null) 'reason': reason,
        if (error != null) 'error': error,
        if (rendererId != null) 'rendererId': rendererId,
        if (workerId != null) 'workerId': workerId,
        'checks': checks,
      };

  @override
  String toString() =>
      'SandboxSiteHostSelfTestResult(ok=$ok, skipped=$skipped, '
      'enforced=$enforced${reason != null ? ', reason=$reason' : ''})';
}

Map<String, IpcMethodRule> _defaultHostBrokerRules() {
  const rendererOnly = {ProcessRole.renderer};
  const browserOnly = {ProcessRole.browser};
  return {
    'fs.read': const IpcMethodRule(
      method: 'fs.read',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.filesystemRead,
    ),
  };
}

class SandboxSiteHost {
  final SandboxPolicy policy;
  final SandboxSupervisor supervisor;
  final IpcBroker broker;
  final SandboxResourceLimits defaultResources;
  final List<String> rendererCommand;
  final int maxRenderers;
  final int? maxTotalMemoryMb;
  final bool allowInProcessFallback;
  final SandboxHostResourceFetcher? resourceFetcher;
  final SandboxHostFileReader? fileReader;
  final Duration resourceTimeout;
  final int maxAuditEntries;
  final String hostEndpointId;
  final int hostProcessId;
  final DateTime Function() _clock;

  final Map<String, SandboxRenderer> _renderers = {};
  final Map<String, CrossOriginIsolationContext> _isolationContexts = {};
  final Map<String, Set<String>> _originGrants = {};
  final Map<String, Set<String>> _rendererExtraGrants = {};
  final List<SandboxSiteHostAuditEntry> _auditEntries = [];
  bool _disposed = false;
  bool _browserEndpointReady = false;
  int _inProcessSeq = 0;

  SandboxSiteHost({
    SandboxPolicy? policy,
    SandboxSupervisor? supervisor,
    IpcBroker? broker,
    SandboxResourceLimits? defaultResources,
    List<String> rendererCommand = const ['/bin/cat'],
    int? maxRenderers,
    this.maxTotalMemoryMb,
    this.allowInProcessFallback = true,
    this.resourceFetcher,
    this.fileReader,
    this.resourceTimeout = const Duration(seconds: 10),
    this.maxAuditEntries = 256,
    this.hostEndpointId = 'browser-host',
    this.hostProcessId = 1,
    Map<String, Iterable<String>> grantedPermissionsByOrigin = const {},
    DateTime Function()? clock,
  })  : policy = policy ?? SandboxPolicy.current(),
        supervisor = supervisor ??
            SandboxSupervisor(
              policy: policy ?? SandboxPolicy.current(),
            ),
        broker = broker ??
            IpcBroker(
              policy: policy ?? SandboxPolicy.current(),
              rules: _defaultHostBrokerRules(),
            ),
        defaultResources = defaultResources ?? SandboxResourceLimits(),
        rendererCommand = List.unmodifiable(rendererCommand),
        maxRenderers = maxRenderers ?? (supervisor?.maxProcs ?? 4),
        _clock = clock ?? DateTime.now {
    if (this.maxRenderers < 1 || this.maxRenderers > 64) {
      throw ArgumentError.value(
        this.maxRenderers,
        'maxRenderers',
        'must be 1..64',
      );
    }
    if (maxTotalMemoryMb != null && maxTotalMemoryMb! < 1) {
      throw ArgumentError.value(
        maxTotalMemoryMb,
        'maxTotalMemoryMb',
        'must be >= 1',
      );
    }
    if (maxAuditEntries < 1) {
      throw ArgumentError.value(
        maxAuditEntries,
        'maxAuditEntries',
        'must be >= 1',
      );
    }
    if (this.hostEndpointId.isEmpty) {
      throw ArgumentError.value(
        this.hostEndpointId,
        'hostEndpointId',
        'must not be empty',
      );
    }
    for (final entry in grantedPermissionsByOrigin.entries) {
      final origin = _normalizeOrigin(entry.key);
      if (origin.isEmpty) continue;
      _originGrants.putIfAbsent(origin, () => <String>{}).addAll(
            entry.value
                .map((p) => p.trim())
                .where((p) => p.isNotEmpty),
          );
    }
  }

  bool get isDisposed => _disposed;
  bool get enforced => supervisor.enforced;
  bool get fallbackMode => !supervisor.enforced;
  bool get usesInProcessFallback =>
      _renderers.values.any((r) => r.inProcess);
  int get rendererCount => _renderers.length;
  int get activeRendererCount =>
      _renderers.values.where((r) => r.isActive).length;
  List<SandboxRenderer> get renderers =>
      List.unmodifiable(_renderers.values.toList());
  List<SandboxSiteHostAuditEntry> get auditLog => List.unmodifiable(_auditEntries);
  SandboxRenderer? rendererById(String rendererId) => _renderers[rendererId];
  CrossOriginIsolationContext? isolationContextFor(String rendererId) =>
      _isolationContexts[rendererId];

  SandboxRenderer? rendererForUrl(String url, {String? tabId}) {
    final target = url.trim();
    if (target.isEmpty) return null;
    final key = siteKeyFor(target, opaqueNonce: target);
    for (final renderer in _renderers.values) {
      if (!renderer.isActive) continue;
      if (renderer.siteKey.serialized != key.serialized) continue;
      if (tabId != null && renderer.tabId != tabId) continue;
      return renderer;
    }
    return null;
  }

  /// Grants a permission token (for example `clipboardRead`, `media`,
  /// `camera`) to [origin] and re-registers active renderer endpoints so the
  /// broker sees the updated grant set. Existing expiry is not modeled here;
  /// callers revoke by closing the renderer or recreating the host.
  void grantPermission(String origin, String permission) {
    final normalizedOrigin = _normalizeOrigin(origin);
    final token = permission.trim();
    if (normalizedOrigin.isEmpty || token.isEmpty) return;
    _originGrants.putIfAbsent(normalizedOrigin, () => <String>{}).add(token);
    for (final renderer in _renderers.values) {
      if (_originForUrl(renderer.url) != normalizedOrigin) continue;
      final endpoint = broker.endpoint(renderer.endpointId);
      if (endpoint == null) continue;
      _registerRendererEndpoint(renderer, replace: true);
    }
    _audit(
      action: 'grantPermission',
      allowed: true,
      detail: 'granted $token to $normalizedOrigin',
      url: normalizedOrigin,
      enforced: enforced,
    );
  }

  Set<String> permissionsForOrigin(String origin) =>
      Set.unmodifiable(_originGrants[_normalizeOrigin(origin)] ?? const {});

  List<String> _allowedReadRoots(SandboxRenderer renderer) {
    final roots = <String>[...renderer.resources.roPaths];
    final profile = policy.maybeProfileFor(ProcessRole.renderer);
    if (profile != null && profile.capabilities.filesystemRead) {
      roots.addAll(profile.capabilities.filesystemReadPaths);
    }
    return roots;
  }

  Future<bool> _ensureBrowserEndpoint() async {
    if (_disposed || broker.isDisposed) return false;
    if (!_browserEndpointReady || broker.endpoint(hostEndpointId) == null) {
      if (broker.endpoint(hostEndpointId) == null) {
        final result = broker.registerEndpoint(IpcEndpoint(
          id: hostEndpointId,
          processId: hostProcessId,
          role: ProcessRole.browser,
          metadata: const {'host': true},
        ));
        if (!result.ok) {
          _audit(
            action: 'registerHostEndpoint',
            allowed: false,
            detail: result.detail ?? 'failed to register host endpoint',
            code: result.reason?.name,
            enforced: enforced,
          );
          return false;
        }
      }
      broker.setHandler(hostEndpointId, _handleBrokerRequest);
      _browserEndpointReady = true;
    }
    return true;
  }

  bool _registerRendererEndpoint(
    SandboxRenderer renderer, {
    bool replace = false,
  }) {
    if (_disposed || broker.isDisposed) return false;
    if (replace) broker.unregisterEndpoint(renderer.endpointId);
    if (broker.endpoint(renderer.endpointId) != null) return true;
    final origin = _originForUrl(renderer.url);
    final permissions = <String>{
      ...?_originGrants[origin],
      ...?_rendererExtraGrants[renderer.rendererId],
    };
    final processId = renderer.pid ?? renderer.siteProcessId ?? hostProcessId;
    final result = broker.registerEndpoint(IpcEndpoint(
      id: renderer.endpointId,
      processId: processId > 0 ? processId : hostProcessId,
      role: ProcessRole.renderer,
      origin: origin,
      grantedPermissions: permissions,
      metadata: {
        'rendererId': renderer.rendererId,
        'siteKey': renderer.siteKey.serialized,
        'inProcess': renderer.inProcess,
        'enforced': renderer.enforced,
        'crossOriginIsolated': renderer.crossOriginIsolated,
        if (renderer.workerId != null) 'workerId': renderer.workerId,
      },
    ));
    if (!result.ok) {
      _audit(
        action: 'registerRendererEndpoint',
        allowed: false,
        detail: result.detail ?? 'broker endpoint registration failed',
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        url: renderer.url,
        code: result.reason?.name,
        enforced: renderer.enforced,
      );
      return false;
    }
    return true;
  }

  Future<SandboxRendererOpenResult> openRenderer(
    String url, {
    Map<String, String> responseHeaders = const {},
    String? tabId,
    String? parentDocumentId,
    bool forceNewProcess = false,
    bool reuseExisting = false,
    SandboxResourceLimits? resources,
    Set<String> grantedPermissions = const {},
    List<String>? command,
    Duration? handshakeTimeout,
    bool forceInProcessFallback = false,
    String? fallbackReasonOverride,
  }) async {
    if (_disposed) {
      return _openFailure('disposed', 'SandboxSiteHost has been disposed');
    }
    final targetUrl = url.trim();
    if (targetUrl.isEmpty) {
      return _openFailure('invalid_url', 'url must not be empty');
    }
    final effectiveResources = resources ?? defaultResources;
    final resourceErrors = effectiveResources.validate();
    if (resourceErrors.isNotEmpty) {
      final message = 'invalid resource options: ${resourceErrors.join('; ')}';
      _audit(
        action: 'openRenderer',
        allowed: false,
        detail: message,
        url: targetUrl,
        code: 'invalid_resources',
        enforced: enforced,
      );
      return _openFailure('invalid_resources', message);
    }
    if (_renderers.length >= maxRenderers) {
      final message = 'renderer process limit ($maxRenderers) reached';
      _audit(
        action: 'openRenderer',
        allowed: false,
        detail: message,
        url: targetUrl,
        code: 'max_renderers',
        enforced: enforced,
      );
      return _openFailure('max_renderers', message);
    }
    if (forceInProcessFallback && !allowInProcessFallback) {
      final message = fallbackReasonOverride ??
          'sandbox renderer unavailable and in-process fallback is disabled';
      _audit(
        action: 'openRenderer',
        allowed: false,
        detail: message,
        url: targetUrl,
        code: 'renderer_unavailable',
        enforced: enforced,
      );
      return _openFailure('renderer_unavailable', message);
    }
    if (maxTotalMemoryMb != null) {
      final used = _renderers.values.fold<int>(
        0,
        (sum, r) => sum + (r.resources.maxMemoryMb ?? 0),
      );
      final requested = effectiveResources.maxMemoryMb ?? 0;
      if (used + requested > maxTotalMemoryMb!) {
        final message = 'renderer memory limit ($maxTotalMemoryMb MB) exceeded '
            '(used=${used}MB requested=${requested}MB)';
        _audit(
          action: 'openRenderer',
          allowed: false,
          detail: message,
          url: targetUrl,
          code: 'memory_limit_exceeded',
          enforced: enforced,
        );
        return _openFailure('memory_limit_exceeded', message);
      }
    }

    final origin = _originForUrl(targetUrl);
    final isolation = CrossOriginIsolationContext.fromHeaders(
      responseHeaders,
      origin: origin,
    );
    final crossOriginIsolated = isolation.crossOriginIsolated;
    final siteKey = siteKeyFor(targetUrl, opaqueNonce: targetUrl);

    if (reuseExisting && !forceNewProcess) {
      for (final existing in _renderers.values) {
        if (!existing.isActive) continue;
        if (existing.siteKey.serialized != siteKey.serialized) continue;
        if (tabId != null && existing.tabId != tabId) continue;
        if (existing.crossOriginIsolated != crossOriginIsolated) continue;
        _audit(
          action: 'openRenderer',
          allowed: true,
          detail: 'reused renderer ${existing.rendererId} for ${siteKey.serialized}',
          url: targetUrl,
          rendererId: existing.rendererId,
          workerId: existing.workerId,
          enforced: existing.enforced,
        );
        return SandboxRendererOpenResult(
          ok: true,
          renderer: existing,
          enforced: existing.enforced,
          inProcessFallback: existing.inProcess,
          reused: true,
          crossOriginIsolated: existing.crossOriginIsolated,
          isolationContext: _isolationContexts[existing.rendererId],
          fallbackReason: existing.fallbackReason,
        );
      }
    }

    try {
      final start = await supervisor.start();
      if (_disposed) {
        return _openFailure('disposed', 'SandboxSiteHost was disposed');
      }
      SandboxRenderer renderer;
      final useInProcess = allowInProcessFallback &&
          (!start.enforced || forceInProcessFallback);
      if (useInProcess) {
        final rendererId = 'renderer-inproc-${++_inProcessSeq}';
        ProcessAssignment? assignment;
        try {
          assignment = supervisor.siteManager.assign(
            url: targetUrl,
            documentId: rendererId,
            tabId: tabId,
            parentDocumentId: parentDocumentId,
            siteKey: siteKey,
            responseHeaders: responseHeaders,
            crossOriginIsolated: crossOriginIsolated,
          );
        } on ProcessLimitExceededException catch (error) {
          final message = 'site process limit exceeded: $error';
          _audit(
            action: 'openRenderer',
            allowed: false,
            detail: message,
            url: targetUrl,
            code: 'max_processes',
            enforced: false,
          );
          return _openFailure('max_processes', message);
        }
        renderer = SandboxRenderer.inProcess(
          url: targetUrl,
          resources: effectiveResources,
          siteKey: siteKey,
          tabId: tabId,
          crossOriginIsolated: crossOriginIsolated,
          rendererId: rendererId,
          clock: _clock,
        );
        renderer.siteProcessId = assignment.processId;
        renderer.assignment = assignment;
        renderer.fallbackReason = fallbackReasonOverride ??
            (start.enforced
                ? 'in-process fallback requested'
                : 'sandbox helper unavailable: '
                    '${supervisor.lastProbe?.error ?? start.fallbackReason ?? 'direct fallback'}');
        renderer.inProcessHandler = _handleInProcessCommand;
      } else {
        renderer = SandboxRenderer(
          url: targetUrl,
          supervisor: supervisor,
          command: command ?? rendererCommand,
          siteKey: siteKey,
          tabId: tabId,
          resources: effectiveResources,
          crossOriginIsolated: crossOriginIsolated,
          handshakeTimeout: handshakeTimeout ?? const Duration(seconds: 5),
          clock: _clock,
        );
      }
      renderer.resourceHandler = (r, request) =>
          _handleRendererResourceRequest(r, request);
      renderer.onCrash = (r, info) {
        _audit(
          action: 'rendererCrash',
          allowed: false,
          detail: info.message,
          url: r.url,
          rendererId: r.rendererId,
          workerId: r.workerId,
          code: info.reason,
          enforced: r.enforced,
        );
      };
      renderer.onRestart = (r, attempt) {
        _audit(
          action: 'rendererRestart',
          allowed: true,
          detail: 'renderer restart attempt $attempt',
          url: r.url,
          rendererId: r.rendererId,
          workerId: r.workerId,
          enforced: r.enforced,
        );
      };
      _renderers[renderer.rendererId] = renderer;
      _isolationContexts[renderer.rendererId] = isolation;
      _rendererExtraGrants[renderer.rendererId] = {
        ...grantedPermissions.map((p) => p.trim()).where((p) => p.isNotEmpty),
      };

      final started = await renderer.start();
      if (!started.ok || renderer.state != SandboxRendererState.ready) {
        _renderers.remove(renderer.rendererId);
        _isolationContexts.remove(renderer.rendererId);
        _rendererExtraGrants.remove(renderer.rendererId);
        await renderer.dispose();
        if (renderer.inProcess) {
          supervisor.siteManager.closeDocument(renderer.rendererId, now: _clock());
        }
        final message = started.error ?? 'renderer failed to start';
        _audit(
          action: 'openRenderer',
          allowed: false,
          detail: message,
          url: targetUrl,
          rendererId: renderer.rendererId,
          workerId: renderer.workerId,
          code: started.code ?? 'start_failed',
          enforced: renderer.enforced,
        );
        return _openFailure(
          started.code ?? 'start_failed',
          message,
          enforced: renderer.enforced,
          inProcessFallback: renderer.inProcess,
          isolation: isolation,
        );
      }

      final browserOk = await _ensureBrowserEndpoint();
      if (!browserOk || !_registerRendererEndpoint(renderer)) {
        _renderers.remove(renderer.rendererId);
        _isolationContexts.remove(renderer.rendererId);
        _rendererExtraGrants.remove(renderer.rendererId);
        await renderer.dispose();
        if (renderer.inProcess) {
          supervisor.siteManager.closeDocument(renderer.rendererId, now: _clock());
        }
        return _openFailure(
          'broker_registration_failed',
          'failed to register renderer endpoint with IPC broker',
          enforced: renderer.enforced,
          inProcessFallback: renderer.inProcess,
          isolation: isolation,
        );
      }

      _audit(
        action: 'openRenderer',
        allowed: true,
        detail: 'renderer=${renderer.rendererId} site=${siteKey.serialized} '
            'enforced=${renderer.enforced} inProcess=${renderer.inProcess} '
            'isolated=$crossOriginIsolated',
        url: targetUrl,
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        enforced: renderer.enforced,
      );
      return SandboxRendererOpenResult(
        ok: true,
        renderer: renderer,
        enforced: renderer.enforced,
        inProcessFallback: renderer.inProcess,
        crossOriginIsolated: crossOriginIsolated,
        isolationContext: isolation,
        fallbackReason: renderer.fallbackReason,
      );
    } catch (error) {
      _audit(
        action: 'openRenderer',
        allowed: false,
        detail: 'openRenderer failed: $error',
        url: targetUrl,
        code: 'open_failed',
        enforced: enforced,
      );
      return _openFailure('open_failed', 'openRenderer failed: $error');
    }
  }

  SandboxRendererOpenResult _openFailure(
    String code,
    String message, {
    bool enforced = false,
    bool inProcessFallback = false,
    CrossOriginIsolationContext? isolation,
  }) =>
      SandboxRendererOpenResult(
        ok: false,
        enforced: enforced,
        inProcessFallback: inProcessFallback,
        crossOriginIsolated: isolation?.crossOriginIsolated ?? false,
        isolationContext: isolation,
        error: message,
        code: code,
      );

  Future<void> closeRenderer(
    SandboxRenderer renderer, {
    String reason = 'closed',
  }) async {
    final known = _renderers.remove(renderer.rendererId) != null;
    broker.unregisterEndpoint(renderer.endpointId);
    _isolationContexts.remove(renderer.rendererId);
    _rendererExtraGrants.remove(renderer.rendererId);
    await renderer.dispose();
    if (renderer.inProcess) {
      supervisor.siteManager.closeDocument(renderer.rendererId, now: _clock());
    }
    _audit(
      action: 'closeRenderer',
      allowed: true,
      detail: 'closed renderer ${renderer.rendererId} ($reason)',
      url: renderer.url,
      rendererId: renderer.rendererId,
      workerId: renderer.workerId,
      enforced: renderer.enforced,
    );
    if (!known) {
      // Still audited; closing an already-removed renderer is idempotent.
    }
  }

  Future<SandboxRendererCommandResult> _handleInProcessCommand(
    SandboxRenderer renderer,
    String method,
    Map<String, dynamic> payload,
  ) async {
    if (method == 'resource.fetch') {
      final request = SandboxRendererResourceRequest(
        id: null,
        method: 'net.fetch',
        url: payload['url']?.toString() ?? '',
        resourceType: payload['resourceType']?.toString(),
        payload: Map<String, dynamic>.from(payload),
      );
      final response = await _handleRendererResourceRequest(renderer, request);
      return SandboxRendererCommandResult(
        ok: response.ok,
        enforced: false,
        inProcess: true,
        method: method,
        payload: response.toJson(),
        error: response.error,
        code: response.code,
      );
    }
    return SandboxRendererCommandResult.success(
      enforced: false,
      inProcess: true,
      method: method,
      payload: {
        'ok': true,
        'inProcess': true,
        'method': method,
        ...payload,
      },
    );
  }

  /// Public entry point for routing a renderer resource request through the
  /// host's broker allow-list, path checks and capability gates.
  Future<SandboxRendererResourceResponse> handleResourceRequest(
    SandboxRenderer renderer,
    SandboxRendererResourceRequest request,
  ) =>
      _handleRendererResourceRequest(renderer, request);

  Future<SandboxRendererResourceResponse> _handleRendererResourceRequest(
    SandboxRenderer renderer,
    SandboxRendererResourceRequest request,
  ) async {
    if (_disposed) {
      return SandboxRendererResourceResponse.failure(
        'disposed',
        'host has been disposed',
      );
    }
    if (!_renderers.containsKey(renderer.rendererId)) {
      return SandboxRendererResourceResponse.failure(
        'unknown_renderer',
        'renderer ${renderer.rendererId} is not open',
      );
    }
    final brokerMethod = _brokerMethodFor(request.method);
    if (brokerMethod == null) {
      final message =
          'method "${request.method}" is not in the host resource allow-list';
      _audit(
        action: 'resourceRequest',
        allowed: false,
        detail: message,
        url: renderer.url,
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        code: 'method_not_allowed',
        enforced: renderer.enforced,
      );
      return SandboxRendererResourceResponse.failure(
        'method_not_allowed',
        message,
      );
    }
    if (brokerMethod == 'fs.read' || brokerMethod == 'fs.write') {
      final rawPath = _requestPath(request);
      if (rawPath == null) {
        const message = 'file resource request requires a path';
        _audit(
          action: 'resourceRequest',
          allowed: false,
          detail: message,
          url: renderer.url,
          rendererId: renderer.rendererId,
          code: 'invalid_request',
          enforced: renderer.enforced,
        );
        return SandboxRendererResourceResponse.failure(
          'invalid_request',
          message,
        );
      }
      final roots = brokerMethod == 'fs.read'
          ? _allowedReadRoots(renderer)
          : renderer.resources.rwPaths;
      if (!isPathWithinRoots(rawPath, roots)) {
        final message = '$brokerMethod path is outside allowed roots: $rawPath';
        _audit(
          action: 'resourceRequest',
          allowed: false,
          detail: message,
          url: renderer.url,
          rendererId: renderer.rendererId,
          workerId: renderer.workerId,
          code: 'path_not_allowed',
          enforced: renderer.enforced,
        );
        return SandboxRendererResourceResponse.failure(
          'path_not_allowed',
          message,
        );
      }
    }
    if (brokerMethod == 'sharedMemory.create' &&
        !renderer.crossOriginIsolated) {
      const message =
          'sharedMemory.create requires cross-origin isolation '
          '(COOP: same-origin + COEP: require-corp/credentialless)';
      _audit(
        action: 'resourceRequest',
        allowed: false,
        detail: message,
        url: renderer.url,
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        code: 'cross_origin_isolation_required',
        enforced: renderer.enforced,
      );
      return SandboxRendererResourceResponse.failure(
        'cross_origin_isolation_required',
        message,
      );
    }
    final browserOk = await _ensureBrowserEndpoint();
    if (!browserOk) {
      return SandboxRendererResourceResponse.failure(
        'broker_unavailable',
        'failed to initialize browser broker endpoint',
        status: 500,
      );
    }
    final payload = <String, dynamic>{
      ...request.payload,
      'rendererId': renderer.rendererId,
      'origin': _originForUrl(renderer.url),
      'siteKey': renderer.siteKey.serialized,
      if (request.url.isNotEmpty) 'url': request.url,
      if (request.path != null) 'path': request.path,
      if (request.headers.isNotEmpty) 'headers': request.headers,
    };
    final brokerResult = await broker.request(
      from: renderer.endpointId,
      to: hostEndpointId,
      method: brokerMethod,
      payload: payload,
      timeout: resourceTimeout,
    );
    if (!brokerResult.ok) {
      final code = brokerResult.reason?.name ?? 'denied';
      final message = brokerResult.detail ?? 'broker denied $brokerMethod';
      _audit(
        action: 'resourceRequest',
        allowed: false,
        detail: message,
        url: renderer.url,
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        code: code,
        enforced: renderer.enforced,
      );
      return SandboxRendererResourceResponse.failure(code, message);
    }
    final responsePayload = Map<String, dynamic>.from(
      _asMap(brokerResult.response?.payload) ?? const <String, dynamic>{},
    );
    if (responsePayload['ok'] == false) {
      final code = responsePayload['code']?.toString() ?? 'resource_error';
      final message =
          responsePayload['error']?.toString() ?? 'resource handler failed';
      _audit(
        action: 'resourceRequest',
        allowed: false,
        detail: message,
        url: renderer.url,
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        code: code,
        enforced: renderer.enforced,
      );
      return SandboxRendererResourceResponse.failure(code, message);
    }
    responsePayload.putIfAbsent('ok', () => true);
    final response = SandboxRendererResourceResponse.fromJson(responsePayload);
    _audit(
      action: 'resourceRequest',
      allowed: true,
      detail: 'method=$brokerMethod url=${request.url}',
      url: renderer.url,
      rendererId: renderer.rendererId,
      workerId: renderer.workerId,
      enforced: renderer.enforced,
    );
    return response;
  }

  FutureOr<Object?> _handleBrokerRequest(SandboxEnvelope request) async {
    if (_disposed) {
      return {
        'ok': false,
        'code': 'disposed',
        'error': 'host has been disposed',
        'status': 503,
      };
    }
    final payload = _asMap(request.payload) ?? const <String, dynamic>{};
    final method = payload['method']?.toString() ?? '';
    final rendererId = payload['rendererId']?.toString();
    final renderer = rendererId == null ? null : _renderers[rendererId];
    if (renderer == null) {
      return {
        'ok': false,
        'code': 'unknown_renderer',
        'error': 'unknown or closed renderer: $rendererId',
        'status': 404,
      };
    }
    final fetcher = resourceFetcher;
    if (fetcher != null) {
      try {
        final result = await Future<Map<String, dynamic>>.sync(
          () => fetcher(method, payload, renderer),
        ).timeout(resourceTimeout);
        return Map<String, dynamic>.from(result);
      } catch (error) {
        return {
          'ok': false,
          'code': 'resource_handler_error',
          'error': 'resource fetcher failed: $error',
          'status': 500,
        };
      }
    }
    switch (method) {
      case 'fs.read':
        final path = payload['path']?.toString() ??
            payload['file']?.toString() ??
            payload['url']?.toString();
        if (path == null || path.trim().isEmpty) {
          return {
            'ok': false,
            'code': 'invalid_request',
            'error': 'fs.read requires a path',
            'status': 400,
          };
        }
        final roots = _allowedReadRoots(renderer);
        if (!isPathWithinRoots(path, roots)) {
          return {
            'ok': false,
            'code': 'path_not_allowed',
            'error': 'read path is outside allowed roots: $path',
            'status': 403,
          };
        }
        try {
          final String body;
          final reader = fileReader;
          if (reader != null) {
            body = await Future<String>.sync(() => reader(path, renderer))
                .timeout(resourceTimeout);
          } else {
            final file = File(path);
            final stat = await file.stat();
            if (stat.type != FileSystemEntityType.file) {
              return {
                'ok': false,
                'code': 'not_found',
                'error': 'not a readable file: $path',
                'status': 404,
              };
            }
            if (stat.size > 4 * 1024 * 1024) {
              return {
                'ok': false,
                'code': 'file_too_large',
                'error': 'file exceeds 4 MiB read limit',
                'status': 413,
              };
            }
            body = await file.readAsString();
          }
          return {
            'ok': true,
            'status': 200,
            'headers': const {'content-type': 'text/plain'},
            'body': body,
          };
        } catch (error) {
          return {
            'ok': false,
            'code': 'read_failed',
            'error': 'failed to read $path: $error',
            'status': 404,
          };
        }
      case 'fs.write':
        return {
          'ok': false,
          'code': 'not_configured',
          'error': 'filesystem write requires an explicit resourceFetcher',
          'status': 503,
        };
      case 'net.fetch':
        return {
          'ok': false,
          'code': 'not_configured',
          'error': 'network fetch requires a host resourceFetcher',
          'status': 503,
        };
      case 'clipboard.read':
      case 'clipboard.write':
      case 'media.play':
      case 'camera.start':
      case 'microphone.start':
      case 'geolocation.get':
      case 'notifications.show':
      case 'sharedMemory.create':
        // Capability authorization already happened in IpcBroker; reaching
        // the handler means the fixed policy + permission grant allowed it.
        return {
          'ok': true,
          'status': 200,
          'headers': const {},
          'body': null,
          'granted': true,
        };
      default:
        return {
          'ok': false,
          'code': 'method_not_allowed',
          'error': 'unsupported resource method: $method',
          'status': 403,
        };
    }
  }

  String? _brokerMethodFor(String raw) {
    final method = raw.trim().toLowerCase();
    switch (method) {
      case 'fetch':
      case 'net.fetch':
      case 'resource.fetch':
      case 'network.fetch':
      case 'network.request':
      case 'http.fetch':
        return 'net.fetch';
      case 'file.read':
      case 'fs.read':
      case 'resource.read':
      case 'readfile':
        return 'fs.read';
      case 'file.write':
      case 'fs.write':
      case 'resource.write':
      case 'writefile':
        return 'fs.write';
      case 'clipboard.read':
        return 'clipboard.read';
      case 'clipboard.write':
        return 'clipboard.write';
      case 'media.play':
      case 'media.read':
      case 'media':
        return 'media.play';
      case 'camera.start':
      case 'camera.read':
        return 'camera.start';
      case 'microphone.start':
      case 'microphone.read':
        return 'microphone.start';
      case 'geolocation.get':
        return 'geolocation.get';
      case 'notifications.show':
        return 'notifications.show';
      case 'sharedmemory.create':
      case 'shared_memory.create':
        return 'sharedMemory.create';
      default:
        return null;
    }
  }

  String? _requestPath(SandboxRendererResourceRequest request) {
    final candidates = <Object?>[
      request.path,
      request.payload['path'],
      request.payload['file'],
      if (request.url.isNotEmpty) request.url,
    ];
    for (final candidate in candidates) {
      if (candidate is String && candidate.trim().isNotEmpty) {
        return candidate.trim();
      }
    }
    return null;
  }

  /// Spawns a mock renderer echo worker (`/bin/cat` by default) through the
  /// real `sandbox_helper`, performs the `hello` handshake, and exercises
  /// command/navigate/render/resource-fetch IPC envelopes.
  Future<SandboxSiteHostSelfTestResult> runSelfTest({
    List<String>? echoCommand,
  }) async {
    if (_disposed) {
      return const SandboxSiteHostSelfTestResult(
        ok: false,
        enforced: false,
        reason: 'host disposed',
      );
    }
    if (supervisor.helperPath == null) {
      return const SandboxSiteHostSelfTestResult(
        ok: false,
        enforced: false,
        skipped: true,
        reason: 'sandbox_helper not found',
      );
    }
    final start = await supervisor.start();
    if (_disposed) {
      return const SandboxSiteHostSelfTestResult(
        ok: false,
        enforced: false,
        reason: 'host disposed',
      );
    }
    if (!start.enforced) {
      return SandboxSiteHostSelfTestResult(
        ok: false,
        enforced: false,
        skipped: true,
        reason: start.fallbackReason ??
            supervisor.lastProbe?.error ??
            'helper unavailable (direct fallback)',
      );
    }
    final command = echoCommand ?? const ['/bin/cat'];
    if (command.isEmpty) {
      return const SandboxSiteHostSelfTestResult(
        ok: false,
        enforced: true,
        reason: 'echo command must not be empty',
      );
    }
    final open = await openRenderer(
      'https://selftest.example/',
      command: command,
      forceNewProcess: true,
      resources: defaultResources,
      handshakeTimeout: const Duration(seconds: 5),
    );
    final renderer = open.renderer;
    if (!open.ok || renderer == null) {
      return SandboxSiteHostSelfTestResult(
        ok: false,
        enforced: open.enforced,
        reason: 'failed to start self-test renderer',
        error: open.error,
      );
    }
    final checks = <String, bool>{};
    try {
      checks['enforced'] = renderer.enforced;
      checks['handshake'] = renderer.state == SandboxRendererState.ready;
      final ping = await renderer.dispatchCommand(
        'self-test',
        payload: const {'n': 1},
      );
      checks['command'] = ping.ok;
      final nav = await renderer.navigate('https://selftest.example/page');
      checks['navigate'] = nav.ok;
      final rendered = await renderer.render(const {
        'type': 'self-test',
        'items': <Object?>[],
      });
      checks['render'] = rendered.ok;
      final fetch = await renderer.fetchResource(
        'https://selftest.example/resource',
      );
      checks['resourceFetch'] = fetch.ok;
      final ok = checks.values.every((v) => v);
      return SandboxSiteHostSelfTestResult(
        ok: ok,
        enforced: renderer.enforced,
        rendererId: renderer.rendererId,
        workerId: renderer.workerId,
        checks: checks,
        error: ok ? null : 'one or more self-test checks failed',
      );
    } finally {
      await closeRenderer(renderer, reason: 'self-test');
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final active = _renderers.values.toList();
    _renderers.clear();
    _isolationContexts.clear();
    _rendererExtraGrants.clear();
    for (final renderer in active) {
      try {
        broker.unregisterEndpoint(renderer.endpointId);
      } catch (_) {}
      try {
        await renderer.dispose();
      } catch (_) {}
    }
    try {
      await broker.dispose();
    } catch (_) {}
    try {
      await supervisor.dispose();
    } catch (_) {}
  }

  void _audit({
    required String action,
    required bool allowed,
    required String detail,
    String? url,
    String? rendererId,
    String? workerId,
    String? code,
    bool? enforced,
  }) {
    _auditEntries.add(SandboxSiteHostAuditEntry(
      timestamp: _clock(),
      action: action,
      allowed: allowed,
      detail: detail,
      url: url,
      rendererId: rendererId,
      workerId: workerId,
      code: code,
      enforced: enforced,
    ));
    while (_auditEntries.length > maxAuditEntries) {
      _auditEntries.removeAt(0);
    }
  }

  static String _originForUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return 'null';
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final defaultPort = (scheme == 'http' && uri.port == 80) ||
        (scheme == 'https' && uri.port == 443);
    final port = uri.hasPort && !defaultPort ? ':${uri.port}' : '';
    return '$scheme://$host$port';
  }

  static String _normalizeOrigin(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
      final scheme = uri.scheme.toLowerCase();
      final host = uri.host.toLowerCase();
      final defaultPort = (scheme == 'http' && uri.port == 80) ||
          (scheme == 'https' && uri.port == 443);
      final port = uri.hasPort && !defaultPort ? ':${uri.port}' : '';
      return '$scheme://$host$port';
    }
    var value = trimmed.toLowerCase();
    while (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  static Map<String, dynamic>? _asMap(Object? value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }
}

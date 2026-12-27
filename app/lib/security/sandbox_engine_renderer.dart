// Real engine renderer integration for the OS sandbox layer.
//
// `SandboxEngineRenderer` launches the Rust `sandbox_renderer` worker through
// `SandboxSiteHost`/`SandboxSupervisor`/`sandbox_helper` (under no_new_privs +
// seccomp + requested namespaces/rlimits/--deny-gpu), performs the supervisor
// `hello` handshake, sends real `render` commands carrying HTML/URL/width/ops,
// and parses the engine's scene JSON response. Resource fetches are routed
// through the site host's `IpcBroker` policy checks, and worker resource
// options (ro/rw paths, isolated network, memory/open-file limits, denyGpu)
// are propagated to the helper.
//
// When the helper or `sandbox_renderer` binary is unavailable, opening can
// degrade to an honest in-process fallback (`fallback=true`, `enforced=false`)
// instead of claiming isolation. Rendering in that fallback returns a failure
// with `fallback=true` rather than fabricating a scene.

import 'dart:convert';
import 'dart:io';

import 'sandbox_renderer.dart';
import 'sandbox_resources.dart';
import 'sandbox_site_host.dart';

const int sandboxEngineMaxHtmlBytes = 512 * 1024;

/// Result of opening an engine renderer session.
class SandboxEngineRendererOpenResult {
  final bool ok;
  final SandboxEngineRenderer? renderer;
  final bool fallback;
  final bool inProcessFallback;
  final bool enforced;
  final String? binaryPath;
  final String? fallbackReason;
  final String? error;
  final String? code;

  const SandboxEngineRendererOpenResult({
    required this.ok,
    this.renderer,
    this.fallback = false,
    this.inProcessFallback = false,
    this.enforced = false,
    this.binaryPath,
    this.fallbackReason,
    this.error,
    this.code,
  });

  String? get rendererId => renderer?.rendererId;
  String? get workerId => renderer?.workerId;
  int? get pid => renderer?.pid;

  Map<String, dynamic> toJson() => {
        'ok': ok,
        if (renderer != null) 'rendererId': renderer!.rendererId,
        if (renderer?.workerId != null) 'workerId': renderer!.workerId,
        if (renderer?.pid != null) 'pid': renderer!.pid,
        'fallback': fallback,
        'inProcessFallback': inProcessFallback,
        'enforced': enforced,
        if (binaryPath != null) 'binaryPath': binaryPath,
        if (fallbackReason != null) 'fallbackReason': fallbackReason,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
      };

  @override
  String toString() =>
      'SandboxEngineRendererOpenResult(ok=$ok, enforced=$enforced, '
      'fallback=$fallback${error != null ? ', error=$error' : ''})';
}

/// Result of a real engine `render` request.
class SandboxEngineRenderResult {
  final bool ok;
  final bool fallback;
  final bool enforced;
  final bool inProcess;
  final bool echoed;
  final String? id;
  final String? error;
  final String? code;
  final Map<String, dynamic>? scene;
  final String? sceneJson;
  final double? width;
  final double? height;
  final int? boxCount;
  final List<String> logs;
  final List<String> alerts;
  final List<String> errors;
  final Map<String, dynamic>? payload;

  const SandboxEngineRenderResult({
    required this.ok,
    required this.fallback,
    required this.enforced,
    required this.inProcess,
    this.echoed = false,
    this.id,
    this.error,
    this.code,
    this.scene,
    this.sceneJson,
    this.width,
    this.height,
    this.boxCount,
    this.logs = const [],
    this.alerts = const [],
    this.errors = const [],
    this.payload,
  });

  List<dynamic> get boxes {
    final raw = scene?['boxes'];
    return raw is List ? raw : const [];
  }

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'fallback': fallback,
        'enforced': enforced,
        'inProcess': inProcess,
        'echoed': echoed,
        if (id != null) 'id': id,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
        if (scene != null) 'scene': scene,
        if (sceneJson != null) 'sceneJson': sceneJson,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (boxCount != null) 'boxCount': boxCount,
        if (logs.isNotEmpty) 'logs': logs,
        if (alerts.isNotEmpty) 'alerts': alerts,
        if (errors.isNotEmpty) 'errors': errors,
      };

  @override
  String toString() =>
      'SandboxEngineRenderResult(ok=$ok, boxes=$boxCount, '
      'height=$height, enforced=$enforced, fallback=$fallback'
      '${code != null ? ', code=$code' : ''}'
      '${error != null ? ', error=$error' : ''})';
}

class SandboxEngineRenderer {
  final SandboxRenderer renderer;
  final SandboxSiteHost? host;
  final String? binaryPath;
  final bool fallback;
  final String? fallbackReason;
  final double defaultWidth;
  final double defaultHeight;

  SandboxEngineRenderer({
    required this.renderer,
    this.host,
    this.binaryPath,
    this.defaultWidth = 800,
    this.defaultHeight = 844,
    bool? fallback,
    String? fallbackReason,
  })  : fallback = fallback ?? renderer.inProcess,
        fallbackReason = fallbackReason ?? renderer.fallbackReason;

  String get rendererId => renderer.rendererId;
  String get url => renderer.url;
  String? get workerId => renderer.workerId;
  int? get pid => renderer.pid;
  bool get enforced => renderer.enforced && !renderer.inProcess;
  bool get inProcess => renderer.inProcess;
  bool get isReady => renderer.isReady;
  SandboxRendererState get state => renderer.state;
  SandboxResourceLimits get resources => renderer.resources;
  Object? get helloPayload => renderer.helloPayload;
  bool get crossOriginIsolated => renderer.crossOriginIsolated;
  SandboxRenderer get sandboxRenderer => renderer;

  /// Resolves the `sandbox_renderer` binary path from an explicit argument,
  /// `SANDBOX_RENDERER_BIN`, a sibling of `SANDBOX_HELPER`, or
  /// `engine/target/{debug,release}/sandbox_renderer` relative to cwd/parent.
  static String? resolveRendererBinary({String? explicitPath}) {
    String? usable(String? raw) {
      final value = raw?.trim();
      if (value == null || value.isEmpty) return null;
      if (File(value).existsSync()) return value;
      return null;
    }

    if (explicitPath != null && explicitPath.trim().isNotEmpty) {
      return usable(explicitPath);
    }
    final fromEnv = usable(Platform.environment['SANDBOX_RENDERER_BIN']);
    if (fromEnv != null) return fromEnv;

    final helperEnv = usable(Platform.environment['SANDBOX_HELPER']);
    if (helperEnv != null) {
      final dir = File(helperEnv).parent.path;
      for (final name in const ['sandbox_renderer', 'sandbox_renderer.exe']) {
        final sibling = usable('$dir/$name');
        if (sibling != null) return sibling;
      }
    }

    final cwd = Directory.current.path;
    for (final root in <String>[cwd, '$cwd/..', '$cwd/../..']) {
      for (final config in const ['debug', 'release']) {
        final candidate = usable('$root/engine/target/$config/sandbox_renderer');
        if (candidate != null) return candidate;
      }
    }
    return null;
  }

  /// Opens a real engine renderer for [url] through [host].
  ///
  /// The effective resource policy always forces isolated networking and
  /// `denyGpu`, while preserving caller-provided ro/rw paths and limits.
  /// If the renderer binary is missing (or launch fails) and [allowFallback]
  /// plus `host.allowInProcessFallback` are true, an honest in-process
  /// fallback renderer is returned with `fallback=true`.
  static Future<SandboxEngineRendererOpenResult> open({
    required SandboxSiteHost host,
    required String url,
    String? rendererPath,
    SandboxResourceLimits? resources,
    Map<String, String> responseHeaders = const {},
    String? tabId,
    bool forceNewProcess = false,
    Set<String> grantedPermissions = const {},
    Duration? handshakeTimeout,
    bool allowFallback = true,
    double width = 800,
    double height = 844,
  }) async {
    final target = url.trim();
    if (target.isEmpty) {
      return const SandboxEngineRendererOpenResult(
        ok: false,
        code: 'invalid_url',
        error: 'url must not be empty',
      );
    }
    final effectiveResources = (resources ?? SandboxResourceLimits()).copyWith(
      netMode: SandboxNetMode.isolated,
      denyGpu: true,
    );
    final resourceErrors = effectiveResources.validate();
    if (resourceErrors.isNotEmpty) {
      return SandboxEngineRendererOpenResult(
        ok: false,
        code: 'invalid_resources',
        error: 'invalid resource options: ${resourceErrors.join('; ')}',
      );
    }

    final resolved = resolveRendererBinary(explicitPath: rendererPath);
    if (resolved == null) {
      const reason = 'sandbox_renderer binary not found '
          '(set SANDBOX_RENDERER_BIN or build '
          'engine/target/debug/sandbox_renderer)';
      if (!allowFallback) {
        return const SandboxEngineRendererOpenResult(
          ok: false,
          fallback: true,
          code: 'renderer_not_found',
          fallbackReason: reason,
          error: reason,
        );
      }
      final opened = await host.openRenderer(
        target,
        responseHeaders: responseHeaders,
        tabId: tabId,
        forceNewProcess: forceNewProcess,
        resources: effectiveResources,
        grantedPermissions: grantedPermissions,
        handshakeTimeout: handshakeTimeout,
        forceInProcessFallback: true,
        fallbackReasonOverride: reason,
      );
      if (!opened.ok || opened.renderer == null) {
        return SandboxEngineRendererOpenResult(
          ok: false,
          fallback: true,
          inProcessFallback: opened.inProcessFallback,
          enforced: false,
          fallbackReason: opened.fallbackReason ?? reason,
          error: opened.error ?? reason,
          code: opened.code ?? 'open_failed',
        );
      }
      final engine = SandboxEngineRenderer(
        renderer: opened.renderer!,
        host: host,
        binaryPath: null,
        defaultWidth: width,
        defaultHeight: height,
        fallback: true,
        fallbackReason: opened.fallbackReason ?? reason,
      );
      return SandboxEngineRendererOpenResult(
        ok: true,
        renderer: engine,
        fallback: true,
        inProcessFallback: true,
        enforced: false,
        fallbackReason: engine.fallbackReason,
      );
    }

    var opened = await host.openRenderer(
      target,
      responseHeaders: responseHeaders,
      tabId: tabId,
      forceNewProcess: forceNewProcess,
      resources: effectiveResources,
      grantedPermissions: grantedPermissions,
      command: <String>[resolved],
      handshakeTimeout: handshakeTimeout,
    );
    if (!opened.ok && allowFallback && host.allowInProcessFallback) {
      final failureCode = opened.code ?? 'launch_failed';
      final failureError = opened.error ?? 'renderer launch failed';
      final fallbackOpened = await host.openRenderer(
        target,
        responseHeaders: responseHeaders,
        tabId: tabId,
        forceNewProcess: true,
        resources: effectiveResources,
        grantedPermissions: grantedPermissions,
        forceInProcessFallback: true,
        fallbackReasonOverride:
            'sandbox_renderer launch failed ($failureCode): $failureError',
      );
      if (fallbackOpened.ok) opened = fallbackOpened;
    }
    if (!opened.ok || opened.renderer == null) {
      return SandboxEngineRendererOpenResult(
        ok: false,
        fallback: opened.inProcessFallback,
        inProcessFallback: opened.inProcessFallback,
        enforced: opened.enforced,
        binaryPath: resolved,
        fallbackReason: opened.fallbackReason,
        error: opened.error ?? 'failed to open engine renderer',
        code: opened.code ?? 'open_failed',
      );
    }
    final isFallback =
        opened.inProcessFallback || opened.renderer!.inProcess;
    final engine = SandboxEngineRenderer(
      renderer: opened.renderer!,
      host: host,
      binaryPath: isFallback ? null : resolved,
      defaultWidth: width,
      defaultHeight: height,
      fallback: isFallback,
      fallbackReason: opened.fallbackReason ?? opened.renderer!.fallbackReason,
    );
    return SandboxEngineRendererOpenResult(
      ok: true,
      renderer: engine,
      fallback: isFallback,
      inProcessFallback: opened.inProcessFallback,
      enforced: engine.enforced,
      binaryPath: engine.binaryPath,
      fallbackReason: engine.fallbackReason,
    );
  }

  /// Sends a real `render` command to the sandboxed engine worker and returns
  /// the parsed scene JSON.
  Future<SandboxEngineRenderResult> renderHtml(
    String html, {
    String? url,
    double? width,
    double? height,
    List<Object?>? ops,
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) async {
    final targetUrl = (url ?? this.url).trim();
    if (targetUrl.isEmpty) {
      return _failure('invalid_url', 'url must not be empty');
    }
    final htmlBytes = utf8.encode(html).length;
    if (htmlBytes > sandboxEngineMaxHtmlBytes) {
      return _failure(
        'html_too_large',
        'html exceeds $sandboxEngineMaxHtmlBytes bytes (got $htmlBytes)',
      );
    }
    final effectiveWidth = width ?? defaultWidth;
    final effectiveHeight = height ?? defaultHeight;
    if (!effectiveWidth.isFinite || effectiveWidth <= 0) {
      return _failure('invalid_width', 'width must be a positive number');
    }
    if (!effectiveHeight.isFinite || effectiveHeight <= 0) {
      return _failure('invalid_height', 'height must be a positive number');
    }
    if (inProcess || renderer.inProcess) {
      return _failure(
        'in_process_fallback',
        fallbackReason ??
            'sandbox renderer unavailable; in-process fallback has no engine',
        fallback: true,
      );
    }
    final rendered = await renderer.render(
      const <String, dynamic>{},
      extra: <String, dynamic>{
        'html': html,
        'url': targetUrl,
        'width': effectiveWidth,
        'height': effectiveHeight,
        if (ops != null && ops.isNotEmpty) 'ops': ops,
        ...?extra,
      },
      timeout: timeout,
    );
    if (!rendered.ok) {
      return _failure(
        rendered.code ?? 'render_failed',
        rendered.error ?? 'render command failed',
        id: rendered.id,
        echoed: rendered.echoed,
      );
    }
    final payload = rendered.payloadMap;
    if (payload == null) {
      return _failure(
        'invalid_response',
        'render response payload is not an object',
        id: rendered.id,
        echoed: rendered.echoed,
      );
    }
    if (payload['ok'] == false) {
      return _failure(
        payload['code']?.toString() ?? 'render_failed',
        payload['error']?.toString() ??
            payload['message']?.toString() ??
            'render failed',
        id: rendered.id,
        echoed: rendered.echoed,
        payload: payload,
      );
    }
    Map<String, dynamic>? scene;
    String? sceneJson;
    final rawScene = payload['scene'];
    if (rawScene is Map) {
      scene = Map<String, dynamic>.from(rawScene);
      sceneJson = payload['sceneJson']?.toString() ?? jsonEncode(scene);
    } else if (rawScene is String && rawScene.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawScene);
        if (decoded is Map) {
          scene = Map<String, dynamic>.from(decoded);
          sceneJson = rawScene;
        }
      } catch (_) {
        // Reported as invalid_scene below.
      }
    }
    if (scene == null) {
      return _failure(
        'invalid_scene',
        'render response did not contain a scene object',
        id: rendered.id,
        echoed: rendered.echoed,
        payload: payload,
      );
    }
    final rawBoxes = scene['boxes'];
    final boxCount = payload['boxCount'] is num
        ? (payload['boxCount'] as num).toInt()
        : (rawBoxes is List ? rawBoxes.length : 0);
    final sceneWidth = _numOf(payload['width']) ?? _numOf(scene['width']);
    final sceneHeight =
        _numOf(payload['height']) ?? _numOf(scene['height']);
    return SandboxEngineRenderResult(
      ok: true,
      fallback: false,
      enforced: enforced,
      inProcess: inProcess,
      echoed: rendered.echoed,
      id: rendered.id,
      scene: scene,
      sceneJson: sceneJson,
      width: sceneWidth,
      height: sceneHeight,
      boxCount: boxCount,
      logs: _stringList(payload['logs']),
      alerts: _stringList(payload['alerts']),
      errors: _stringList(payload['errors']),
      payload: payload,
    );
  }

  Future<SandboxEngineRenderResult> render(
    String html, {
    String? url,
    double? width,
    double? height,
    List<Object?>? ops,
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) =>
      renderHtml(
        html,
        url: url,
        width: width,
        height: height,
        ops: ops,
        extra: extra,
        timeout: timeout,
      );

  Future<SandboxEngineRenderResult> renderDocument(
    String html, {
    String? url,
    double? width,
    double? height,
    List<Object?>? ops,
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) =>
      renderHtml(
        html,
        url: url,
        width: width,
        height: height,
        ops: ops,
        extra: extra,
        timeout: timeout,
      );

  Future<SandboxRendererCommandResult> ping({Duration? timeout}) =>
      renderer.dispatchCommand('ping', timeout: timeout);

  Future<SandboxRendererCommandResult> navigate(
    String targetUrl, {
    Duration? timeout,
  }) =>
      renderer.navigate(targetUrl, timeout: timeout);

  /// Sends a worker-side `resource.fetch` request. The engine worker forwards
  /// the request to the host through the supervisor; `SandboxSiteHost` routes
  /// it through `IpcBroker` policy/permission checks before responding.
  Future<SandboxRendererCommandResult> fetchResource(
    String resourceUrl, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? resourceType,
    Duration? timeout,
  }) =>
      renderer.fetchResource(
        resourceUrl,
        method: method,
        headers: headers,
        resourceType: resourceType,
        timeout: timeout,
      );

  /// Routes a resource request directly through the host's broker allow-list,
  /// capability grants and ro/rw path checks (useful for host-side fetches).
  Future<SandboxRendererResourceResponse> requestHostResource({
    required String method,
    String url = '',
    String? path,
    String? resourceType,
    Map<String, String> headers = const {},
    Map<String, dynamic> extra = const {},
  }) {
    final siteHost = host;
    if (siteHost == null) {
      return Future.value(SandboxRendererResourceResponse.failure(
        'no_host',
        'engine renderer was not opened through a SandboxSiteHost',
      ));
    }
    return siteHost.handleResourceRequest(
      renderer,
      SandboxRendererResourceRequest(
        method: method,
        url: url,
        path: path,
        resourceType: resourceType,
        headers: headers,
        payload: <String, dynamic>{
          'method': method,
          if (url.isNotEmpty) 'url': url,
          if (path != null) 'path': path,
          if (resourceType != null) 'resourceType': resourceType,
          if (headers.isNotEmpty) 'headers': headers,
          ...extra,
        },
      ),
    );
  }

  Future<void> shutdown() => renderer.shutdown();
  Future<void> dispose() => renderer.dispose();

  SandboxEngineRenderResult _failure(
    String code,
    String error, {
    String? id,
    bool echoed = false,
    bool? fallback,
    Map<String, dynamic>? payload,
  }) =>
      SandboxEngineRenderResult(
        ok: false,
        fallback: fallback ?? this.fallback,
        enforced: enforced,
        inProcess: inProcess,
        echoed: echoed,
        id: id,
        code: code,
        error: error,
        payload: payload,
      );

  static double? _numOf(Object? value) {
    if (value is num && value.isFinite) return value.toDouble();
    return null;
  }

  static List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    return value.map((e) => e.toString()).toList(growable: false);
  }

  @override
  String toString() =>
      'SandboxEngineRenderer($rendererId url=$url state=${state.name} '
      'worker=$workerId pid=$pid enforced=$enforced fallback=$fallback)';
}

// One isolated renderer process/session for a SiteKey/URL.
//
// `SandboxRenderer` drives a sandboxed worker launched through
// `SandboxSupervisor.launchWorker` with `ProcessRole.renderer` and
// [SandboxResourceLimits]. It performs a `hello` startup handshake, dispatches
// commands/navigate/render/resource-fetch requests as JSON-line IPC envelopes,
// handles renderer -> host resource requests, and tracks graceful shutdown and
// crash recovery (supervisor restart events or manual relaunch).
//
// When the helper binary is unavailable, `SandboxSiteHost` may create an
// in-process renderer with `enforced=false` (honest fallback flag) via
// [SandboxRenderer.inProcess].

import 'dart:async';

import 'sandbox_policy.dart';
import 'sandbox_protocol.dart';
import 'sandbox_resources.dart';
import 'sandbox_supervisor.dart';
import 'site_isolation.dart';

enum SandboxRendererState {
  created,
  launching,
  handshaking,
  ready,
  stopping,
  stopped,
  crashed,
  failed,
}

class SandboxRendererException implements Exception {
  final String message;
  final String? code;

  const SandboxRendererException(this.message, {this.code});

  @override
  String toString() =>
      'SandboxRendererException${code != null ? '($code)' : ''}: $message';
}

class SandboxRendererCrashInfo {
  final String reason;
  final int? exitCode;
  final int? signal;
  final String message;

  const SandboxRendererCrashInfo({
    required this.reason,
    required this.message,
    this.exitCode,
    this.signal,
  });

  Map<String, dynamic> toJson() => {
        'reason': reason,
        if (exitCode != null) 'exitCode': exitCode,
        if (signal != null) 'signal': signal,
        'message': message,
      };

  @override
  String toString() =>
      'SandboxRendererCrashInfo(reason=$reason, exit=$exitCode, '
      'signal=$signal, message=$message)';
}

class SandboxRendererStartResult {
  final bool ok;
  final String rendererId;
  final String? workerId;
  final int? pid;
  final bool enforced;
  final bool inProcess;
  final SandboxRendererState state;
  final String url;
  final String? siteKey;
  final int? siteProcessId;
  final bool crossOriginIsolated;
  final String? error;
  final String? code;
  final String? fallbackReason;
  final Object? helloPayload;
  final Map<String, bool> appliedNamespaces;
  final Map<String, dynamic>? appliedIsolation;

  const SandboxRendererStartResult({
    required this.ok,
    required this.rendererId,
    required this.state,
    required this.url,
    required this.enforced,
    required this.inProcess,
    this.workerId,
    this.pid,
    this.siteKey,
    this.siteProcessId,
    this.crossOriginIsolated = false,
    this.error,
    this.code,
    this.fallbackReason,
    this.helloPayload,
    this.appliedNamespaces = const {},
    this.appliedIsolation,
  });

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'rendererId': rendererId,
        if (workerId != null) 'workerId': workerId,
        if (pid != null) 'pid': pid,
        'enforced': enforced,
        'inProcess': inProcess,
        'state': state.name,
        'url': url,
        if (siteKey != null) 'siteKey': siteKey,
        if (siteProcessId != null) 'siteProcessId': siteProcessId,
        'crossOriginIsolated': crossOriginIsolated,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
        if (fallbackReason != null) 'fallbackReason': fallbackReason,
        if (appliedNamespaces.isNotEmpty)
          'appliedNamespaces': appliedNamespaces,
        if (appliedIsolation != null) 'appliedIsolation': appliedIsolation,
      };

  @override
  String toString() =>
      'SandboxRendererStartResult(ok=$ok, renderer=$rendererId, '
      'state=${state.name}, enforced=$enforced, inProcess=$inProcess'
      '${error != null ? ', error=$error' : ''})';
}

class SandboxRendererCommandResult {
  final bool ok;
  final String? id;
  final String? method;
  final SandboxEnvelope? envelope;
  final Object? payload;
  final String? error;
  final String? code;
  final bool echoed;
  final bool enforced;
  final bool inProcess;

  const SandboxRendererCommandResult({
    required this.ok,
    required this.enforced,
    this.inProcess = false,
    this.id,
    this.method,
    this.envelope,
    this.payload,
    this.error,
    this.code,
    this.echoed = false,
  });

  factory SandboxRendererCommandResult.success({
    required bool enforced,
    bool inProcess = false,
    String? id,
    String? method,
    SandboxEnvelope? envelope,
    Object? payload,
    bool echoed = false,
  }) =>
      SandboxRendererCommandResult(
        ok: true,
        enforced: enforced,
        inProcess: inProcess,
        id: id,
        method: method,
        envelope: envelope,
        payload: payload,
        echoed: echoed,
      );

  factory SandboxRendererCommandResult.failure({
    required bool enforced,
    required String error,
    bool inProcess = false,
    String? code,
    String? id,
    String? method,
    SandboxEnvelope? envelope,
  }) =>
      SandboxRendererCommandResult(
        ok: false,
        enforced: enforced,
        inProcess: inProcess,
        id: id,
        method: method,
        envelope: envelope,
        error: error,
        code: code,
      );

  Map<String, dynamic>? get payloadMap => payload is Map
      ? Map<String, dynamic>.from(payload as Map)
      : null;

  Map<String, dynamic> toJson() => {
        'ok': ok,
        if (id != null) 'id': id,
        if (method != null) 'method': method,
        if (envelope != null) 'envelope': envelope!.toJson(),
        if (payload != null) 'payload': payload,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
        'echoed': echoed,
        'enforced': enforced,
        'inProcess': inProcess,
      };

  @override
  String toString() =>
      'SandboxRendererCommandResult(ok=$ok'
      '${method != null ? ', method=$method' : ''}'
      '${code != null ? ', code=$code' : ''}'
      '${error != null ? ', error=$error' : ''})';
}

class SandboxRendererResourceRequest {
  final String? id;
  final String method;
  final String url;
  final String? path;
  final String? resourceType;
  final Map<String, String> headers;
  final Map<String, dynamic> payload;

  const SandboxRendererResourceRequest({
    required this.method,
    required this.payload,
    this.id,
    this.url = '',
    this.path,
    this.resourceType,
    this.headers = const {},
  });

  factory SandboxRendererResourceRequest.fromEnvelope(
    SandboxEnvelope envelope,
    Map<String, dynamic> payload,
  ) {
    final headerMap = <String, String>{};
    final rawHeaders = payload['headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        headerMap[entry.key.toString()] = entry.value.toString();
      }
    }
    return SandboxRendererResourceRequest(
      id: envelope.id,
      method: (payload['method'] ?? 'unknown').toString(),
      url: payload['url']?.toString() ?? '',
      path: payload['path']?.toString(),
      resourceType: payload['resourceType']?.toString(),
      headers: headerMap,
      payload: Map<String, dynamic>.from(payload),
    );
  }

  Map<String, dynamic> toJson() => {
        if (id != null) 'id': id,
        'method': method,
        'url': url,
        if (path != null) 'path': path,
        if (resourceType != null) 'resourceType': resourceType,
        if (headers.isNotEmpty) 'headers': headers,
        'payload': payload,
      };
}

class SandboxRendererResourceResponse {
  final bool ok;
  final int status;
  final Map<String, dynamic> headers;
  final Object? body;
  final String? error;
  final String? code;

  const SandboxRendererResourceResponse({
    required this.ok,
    this.status = 200,
    this.headers = const {},
    this.body,
    this.error,
    this.code,
  });

  factory SandboxRendererResourceResponse.success({
    int status = 200,
    Map<String, dynamic> headers = const {},
    Object? body,
  }) =>
      SandboxRendererResourceResponse(
        ok: true,
        status: status,
        headers: headers,
        body: body,
      );

  factory SandboxRendererResourceResponse.failure(
    String code,
    String error, {
    int status = 403,
  }) =>
      SandboxRendererResourceResponse(
        ok: false,
        status: status,
        error: error,
        code: code,
      );

  factory SandboxRendererResourceResponse.fromJson(Map<String, dynamic> json) {
    final headers = <String, dynamic>{};
    final rawHeaders = json['headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        headers[entry.key.toString()] = entry.value;
      }
    }
    final statusRaw = json['status'];
    return SandboxRendererResourceResponse(
      ok: json['ok'] != false,
      status: statusRaw is num ? statusRaw.toInt() : 200,
      headers: headers,
      body: json['body'],
      error: json['error']?.toString(),
      code: json['code']?.toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'status': status,
        if (headers.isNotEmpty) 'headers': headers,
        if (body != null) 'body': body,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
      };

  @override
  String toString() =>
      'SandboxRendererResourceResponse(ok=$ok, status=$status'
      '${code != null ? ', code=$code' : ''})';
}

typedef SandboxRendererResourceHandler = FutureOr<SandboxRendererResourceResponse>
    Function(SandboxRenderer renderer, SandboxRendererResourceRequest request);

typedef SandboxRendererInProcessHandler = FutureOr<SandboxRendererCommandResult>
    Function(
  SandboxRenderer renderer,
  String method,
  Map<String, dynamic> payload,
);

class _PendingRendererRequest {
  final String id;
  final String method;
  final Completer<SandboxRendererCommandResult> completer;
  Timer? timer;

  _PendingRendererRequest({
    required this.id,
    required this.method,
    required this.completer,
  });
}

int _rendererCounter = 0;

class SandboxRenderer {
  final String rendererId;
  final String url;
  final SiteKey siteKey;
  final SandboxResourceLimits resources;
  final bool crossOriginIsolated;
  final bool autoRecover;
  final int maxRecoveryAttempts;
  final Duration handshakeTimeout;
  final Duration requestTimeout;
  final Duration shutdownTimeout;
  final bool inProcess;
  final String? tabId;
  final SandboxSupervisor? _supervisor;
  final List<String> _command;
  final DateTime Function() _clock;

  void Function(SandboxRenderer renderer)? onReady;
  void Function(SandboxRenderer renderer, SandboxEnvelope envelope)? onMessage;
  void Function(SandboxRenderer renderer, SandboxEnvelope event)? onEvent;
  void Function(SandboxRenderer renderer, SandboxRendererCrashInfo info)?
      onCrash;
  void Function(SandboxRenderer renderer, int attempt)? onRestart;
  SandboxRendererResourceHandler? resourceHandler;
  SandboxRendererInProcessHandler? inProcessHandler;

  SandboxRendererState _state = SandboxRendererState.created;
  String? workerId;
  int? pid;
  int? siteProcessId;
  ProcessAssignment? assignment;
  bool enforced = false;
  String? fallbackReason;
  String? lastError;
  Object? helloPayload;
  Map<String, bool> appliedNamespaces = const {};
  Map<String, dynamic>? appliedIsolation;
  final Map<String, Map<String, dynamic>> _appliedByWorkerId = {};
  int restartCount = 0;

  bool _stopping = false;
  bool _disposed = false;
  bool _recovering = false;
  bool _awaitingSupervisorRestart = false;
  Timer? _restartWatchdog;
  StreamSubscription<SandboxEnvelope>? _subscription;
  final Map<String, _PendingRendererRequest> _pending = {};
  final StreamController<SandboxEnvelope> _messagesController =
      StreamController<SandboxEnvelope>.broadcast(sync: true);
  final StreamController<SandboxEnvelope> _eventsController =
      StreamController<SandboxEnvelope>.broadcast(sync: true);
  int _seq = 0;

  SandboxRenderer({
    required this.url,
    SandboxSupervisor? supervisor,
    List<String> command = const [],
    SiteKey? siteKey,
    this.tabId,
    SandboxResourceLimits? resources,
    this.crossOriginIsolated = false,
    this.autoRecover = true,
    this.maxRecoveryAttempts = 2,
    this.handshakeTimeout = const Duration(seconds: 5),
    this.requestTimeout = const Duration(seconds: 10),
    this.shutdownTimeout = const Duration(milliseconds: 250),
    String? rendererId,
    this.inProcess = false,
    this.onReady,
    this.onMessage,
    this.onEvent,
    this.onCrash,
    this.onRestart,
    this.resourceHandler,
    this.inProcessHandler,
    DateTime Function()? clock,
  })  : rendererId = rendererId ?? 'renderer-${++_rendererCounter}',
        siteKey = siteKey ?? siteKeyFor(url),
        resources = resources ?? SandboxResourceLimits(),
        _supervisor = supervisor,
        _command = List.unmodifiable(command),
        _clock = clock ?? DateTime.now {
    if (url.trim().isEmpty) {
      throw ArgumentError.value(url, 'url', 'must not be empty');
    }
    if (maxRecoveryAttempts < 0) {
      throw ArgumentError.value(
        maxRecoveryAttempts,
        'maxRecoveryAttempts',
        'must be >= 0',
      );
    }
    if (!inProcess) {
      if (supervisor == null) {
        throw ArgumentError.notNull('supervisor');
      }
      if (command.isEmpty || command.any((a) => a.isEmpty)) {
        throw ArgumentError.value(
          command,
          'command',
          'must be non-empty and contain no empty args',
        );
      }
    }
    _lastActivityAt = _clock();
  }

  /// Creates an in-process/unenforced renderer used when the helper is
  /// unavailable. This is honest fallback mode: [enforced] is always false.
  factory SandboxRenderer.inProcess({
    required String url,
    SandboxResourceLimits? resources,
    SiteKey? siteKey,
    String? tabId,
    bool crossOriginIsolated = false,
    String? rendererId,
    SandboxRendererInProcessHandler? inProcessHandler,
    SandboxRendererResourceHandler? resourceHandler,
    void Function(SandboxRenderer renderer)? onReady,
    void Function(SandboxRenderer renderer, SandboxEnvelope envelope)? onMessage,
    void Function(SandboxRenderer renderer, SandboxEnvelope event)? onEvent,
    void Function(SandboxRenderer renderer, SandboxRendererCrashInfo info)?
        onCrash,
    DateTime Function()? clock,
  }) {
    return SandboxRenderer(
      url: url,
      resources: resources,
      siteKey: siteKey,
      tabId: tabId,
      crossOriginIsolated: crossOriginIsolated,
      rendererId: rendererId,
      inProcess: true,
      inProcessHandler: inProcessHandler,
      resourceHandler: resourceHandler,
      onReady: onReady,
      onMessage: onMessage,
      onEvent: onEvent,
      onCrash: onCrash,
      clock: clock,
    );
  }

  SandboxRendererState get state => _state;
  String get endpointId => 'renderer:$rendererId';
  bool get isReady => _state == SandboxRendererState.ready;
  bool get isActive =>
      _state == SandboxRendererState.launching ||
      _state == SandboxRendererState.handshaking ||
      _state == SandboxRendererState.ready;
  bool get isDisposed => _disposed;
  int get pendingRequestCount => _pending.length;
  Stream<SandboxEnvelope> get messages => _messagesController.stream;
  Stream<SandboxEnvelope> get events => _eventsController.stream;
  SandboxSupervisor? get supervisor => _supervisor;
  DateTime get lastActivityAt => _lastActivityAt;
  DateTime _lastActivityAt = DateTime.fromMillisecondsSinceEpoch(0);

  String _nextId(String prefix) => '$prefix-${++_seq}';

  Future<SandboxRendererStartResult> start() async {
    if (_disposed) {
      return _startFailure('renderer_disposed', 'renderer has been disposed');
    }
    if (_state == SandboxRendererState.ready) {
      return _startSuccess();
    }
    if (_state == SandboxRendererState.launching ||
        _state == SandboxRendererState.handshaking) {
      return _startFailure('busy', 'renderer is already starting');
    }
    if (inProcess) {
      resources.ensureValid();
      enforced = false;
      fallbackReason ??= 'sandbox helper unavailable; in-process fallback';
      helloPayload = {
        'inProcess': true,
        'enforced': false,
        'rendererId': rendererId,
        'siteKey': siteKey.serialized,
        'url': url,
        'crossOriginIsolated': crossOriginIsolated,
      };
      _state = SandboxRendererState.ready;
      onReady?.call(this);
      return _startSuccess();
    }
    return _launchWorkerAndHandshake(isRecovery: false);
  }

  Future<SandboxRendererStartResult> _launchWorkerAndHandshake({
    required bool isRecovery,
  }) async {
    final supervisor = _supervisor!;
    _state = SandboxRendererState.launching;
    lastError = null;
    try {
      resources.ensureValid();
      await supervisor.start();
      if (_disposed) {
        return _startFailure('disposed', 'renderer disposed during start');
      }
      _subscription ??= supervisor.messages.listen(_onSupervisorMessage);
      final effectiveCommand = supervisor.enforced
          ? resources.buildSupervisedCommand(_command)
          : _command;
      final launch = await supervisor.launchWorker(
        siteKey: url,
        role: ProcessRole.renderer,
        command: effectiveCommand,
      );
      if (!launch.ok || launch.workerId == null) {
        _state = SandboxRendererState.failed;
        lastError = launch.error ?? 'worker launch failed';
        return _startFailure(
          'launch_failed',
          lastError!,
        );
      }
      workerId = launch.workerId;
      pid = launch.pid;
      enforced = launch.enforced;
      fallbackReason = launch.fallbackReason ??
          (launch.enforced
              ? null
              : (supervisor.lastError ?? 'sandbox helper unavailable'));
      final reportedIsolation = _appliedByWorkerId[workerId!];
      if (reportedIsolation != null) {
        _applyIsolationReport(reportedIsolation);
      }
      assignment = supervisor.siteManager.documentById(workerId!);
      siteProcessId = launch.worker?.siteProcessId ??
          assignment?.processId ??
          supervisor.siteManager.processIdForUrl(url, tabId: tabId);
      _state = SandboxRendererState.handshaking;
      final hello = await _performHandshake();
      if (!hello.ok) {
        _state = SandboxRendererState.failed;
        lastError = hello.error ?? 'hello handshake failed';
        await _killWorkerQuietly();
        return _startFailure(
          hello.code ?? 'handshake_failed',
          lastError!,
        );
      }
      if (_disposed) {
        await _killWorkerQuietly();
        return _startFailure('disposed', 'renderer disposed during handshake');
      }
      helloPayload = hello.payload;
      _state = SandboxRendererState.ready;
      if (isRecovery) {
        onRestart?.call(this, restartCount);
      }
      onReady?.call(this);
      return _startSuccess();
    } catch (error) {
      _state = SandboxRendererState.failed;
      lastError = error.toString();
      return _startFailure(
        error is SandboxRendererException
            ? (error.code ?? 'start_failed')
            : 'start_failed',
        lastError!,
      );
    }
  }

  Future<SandboxRendererCommandResult> _performHandshake() {
    return _sendRequest(
      'hello',
      {
        'rendererId': rendererId,
        'siteKey': siteKey.serialized,
        'url': url,
        'protocol': sandboxProtocolVersion,
        'crossOriginIsolated': crossOriginIsolated,
        'capabilities': {
          'crossOriginIsolated': crossOriginIsolated,
          'resources': resources.toJson(),
          'enforced': enforced,
          'seccompProfile': resources.seccompProfile.wireName,
          'denyNet': resources.denyNet,
          'requireIsolation': resources.requireIsolation,
          'appliedNamespaces': appliedNamespaces,
        },
        'resources': resources.toHelperOptionsJson(),
        'appliedNamespaces': appliedNamespaces,
        'enforced': enforced,
      },
      type: SandboxMessageType.hello,
      id: _nextId('hello'),
      timeout: handshakeTimeout,
      allowHandshake: true,
    );
  }

  SandboxRendererStartResult _startSuccess() => SandboxRendererStartResult(
        ok: true,
        rendererId: rendererId,
        workerId: workerId,
        pid: pid,
        enforced: enforced,
        inProcess: inProcess,
        state: _state,
        url: url,
        siteKey: siteKey.serialized,
        siteProcessId: siteProcessId,
        crossOriginIsolated: crossOriginIsolated,
        fallbackReason: fallbackReason,
        helloPayload: helloPayload,
        appliedNamespaces: appliedNamespaces,
        appliedIsolation: appliedIsolation,
      );

  SandboxRendererStartResult _startFailure(String code, String message) =>
      SandboxRendererStartResult(
        ok: false,
        rendererId: rendererId,
        workerId: workerId,
        pid: pid,
        enforced: enforced,
        inProcess: inProcess,
        state: _state,
        url: url,
        siteKey: siteKey.serialized,
        siteProcessId: siteProcessId,
        crossOriginIsolated: crossOriginIsolated,
        error: message,
        code: code,
        fallbackReason: fallbackReason,
        appliedNamespaces: appliedNamespaces,
        appliedIsolation: appliedIsolation,
      );

  Future<SandboxRendererCommandResult> dispatchCommand(
    String command, {
    Map<String, dynamic>? payload,
    Duration? timeout,
  }) {
    if (command.trim().isEmpty) {
      return Future.value(
        SandboxRendererCommandResult.failure(
          enforced: enforced,
          inProcess: inProcess,
          code: 'invalid_command',
          error: 'command must not be empty',
          method: 'command',
        ),
      );
    }
    return _sendRequest(
      'command',
      {
        'command': command,
        if (payload != null) 'payload': payload,
      },
      timeout: timeout,
    );
  }

  Future<SandboxRendererCommandResult> navigate(
    String targetUrl, {
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) {
    if (targetUrl.trim().isEmpty) {
      return Future.value(
        SandboxRendererCommandResult.failure(
          enforced: enforced,
          inProcess: inProcess,
          code: 'invalid_url',
          error: 'url must not be empty',
          method: 'navigate',
        ),
      );
    }
    return _sendRequest(
      'navigate',
      {
        'url': targetUrl.trim(),
        ...?extra,
      },
      timeout: timeout,
    );
  }

  Future<SandboxRendererCommandResult> render(
    Map<String, dynamic> scene, {
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) {
    return _sendRequest(
      'render',
      {
        'scene': scene,
        ...?extra,
      },
      timeout: timeout,
    );
  }

  Future<SandboxRendererCommandResult> fetchResource(
    String resourceUrl, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? resourceType,
    Duration? timeout,
  }) {
    if (resourceUrl.trim().isEmpty) {
      return Future.value(
        SandboxRendererCommandResult.failure(
          enforced: enforced,
          inProcess: inProcess,
          code: 'invalid_url',
          error: 'resource url must not be empty',
          method: 'resource.fetch',
        ),
      );
    }
    return _sendRequest(
      'resource.fetch',
      {
        'url': resourceUrl.trim(),
        'httpMethod': method,
        if (headers.isNotEmpty) 'headers': headers,
        if (resourceType != null) 'resourceType': resourceType,
      },
      timeout: timeout,
    );
  }

  Future<SandboxRendererCommandResult> sendEvent(
    String event, {
    Map<String, dynamic>? data,
    Duration? timeout,
  }) async {
    if (_disposed || _stopping) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        inProcess: inProcess,
        code: 'disposed',
        error: 'renderer is not active',
        method: 'event',
      );
    }
    if (inProcess) {
      final envelope = SandboxEnvelope.event(event, data: data);
      onEvent?.call(this, envelope);
      if (!_eventsController.isClosed) _eventsController.add(envelope);
      return SandboxRendererCommandResult.success(
        enforced: false,
        inProcess: true,
        method: 'event',
        envelope: envelope,
        payload: envelope.payload,
      );
    }
    if (workerId == null || _state != SandboxRendererState.ready) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        code: 'not_ready',
        error: 'renderer is not ready',
        method: 'event',
      );
    }
    final envelope = SandboxEnvelope.event(event, data: data);
    final send = await _supervisor!.send(workerId!, envelope, timeout: timeout);
    if (!send.ok) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        code: send.code ?? 'send_failed',
        error: send.error ?? 'failed to send event',
        method: 'event',
      );
    }
    return SandboxRendererCommandResult.success(
      enforced: enforced,
      method: 'event',
      envelope: envelope,
      payload: envelope.payload,
    );
  }

  Future<SandboxRendererCommandResult> _sendRequest(
    String method,
    Map<String, dynamic> payload, {
    SandboxMessageType type = SandboxMessageType.request,
    String? id,
    Duration? timeout,
    bool allowHandshake = false,
  }) async {
    if (_disposed) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        inProcess: inProcess,
        code: 'disposed',
        error: 'renderer has been disposed',
        method: method,
      );
    }
    if (_stopping) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        inProcess: inProcess,
        code: 'stopping',
        error: 'renderer is shutting down',
        method: method,
      );
    }
    if (inProcess) {
      return _sendInProcess(method, payload, type);
    }
    final supervisor = _supervisor;
    final wid = workerId;
    if (supervisor == null || wid == null) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        code: 'not_started',
        error: 'renderer worker has not been launched',
        method: method,
      );
    }
    if (!allowHandshake && _state != SandboxRendererState.ready) {
      return SandboxRendererCommandResult.failure(
        enforced: enforced,
        code: 'not_ready',
        error: 'renderer is not ready (${_state.name})',
        method: method,
      );
    }
    final reqId = id ?? _nextId('req');
    final effectiveTimeout = timeout ?? requestTimeout;
    final pending = _PendingRendererRequest(
      id: reqId,
      method: method,
      completer: Completer<SandboxRendererCommandResult>(),
    );
    _pending[reqId] = pending;
    pending.timer = Timer(effectiveTimeout, () {
      final removed = _pending.remove(reqId);
      if (removed == null) return;
      final result = SandboxRendererCommandResult.failure(
        enforced: enforced,
        code: 'timeout',
        error: 'renderer request "$method" timed out after '
            '${effectiveTimeout.inMilliseconds}ms',
        id: reqId,
        method: method,
      );
      if (!pending.completer.isCompleted) pending.completer.complete(result);
    });
    final envelope = SandboxEnvelope(
      id: reqId,
      type: type,
      payload: <String, dynamic>{'method': method, ...payload},
      seq: ++_seq,
    );
    try {
      final send = await supervisor.send(wid, envelope, timeout: timeout);
      _lastActivityAt = _clock();
      if (!send.ok) {
        _pending.remove(reqId);
        pending.timer?.cancel();
        final result = SandboxRendererCommandResult.failure(
          enforced: enforced,
          code: send.code ?? 'send_failed',
          error: send.error ?? 'failed to send $method to worker',
          id: reqId,
          method: method,
        );
        if (!pending.completer.isCompleted) pending.completer.complete(result);
      }
    } catch (error) {
      _pending.remove(reqId);
      pending.timer?.cancel();
      final result = SandboxRendererCommandResult.failure(
        enforced: enforced,
        code: 'send_failed',
        error: 'failed to send $method to worker: $error',
        id: reqId,
        method: method,
      );
      if (!pending.completer.isCompleted) pending.completer.complete(result);
    }
    return pending.completer.future;
  }

  Future<SandboxRendererCommandResult> _sendInProcess(
    String method,
    Map<String, dynamic> payload,
    SandboxMessageType type,
  ) async {
    if (type == SandboxMessageType.hello) {
      return SandboxRendererCommandResult.success(
        enforced: false,
        inProcess: true,
        method: method,
        payload: helloPayload ??
            {
              'inProcess': true,
              'enforced': false,
              'rendererId': rendererId,
              'url': url,
            },
      );
    }
    final handler = inProcessHandler;
    if (handler != null) {
      try {
        final result = await handler(this, method, payload);
        return result;
      } catch (error) {
        return SandboxRendererCommandResult.failure(
          enforced: false,
          inProcess: true,
          code: 'in_process_error',
          error: 'in-process handler failed: $error',
          method: method,
        );
      }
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

  void _onSupervisorMessage(SandboxEnvelope envelope) {
    if (_disposed) return;
    final payload = _asMap(envelope.payload);
    final envWorkerId =
        envelope.workerId ?? payload?['workerId']?.toString();
    if (envWorkerId != null &&
        workerId != null &&
        envWorkerId != workerId) {
      return;
    }
    _lastActivityAt = _clock();

    if (envelope.type == SandboxMessageType.event) {
      _handleEventEnvelope(envelope, payload);
    }

    final id = envelope.id;
    if (id != null && _pending.containsKey(id)) {
      final pending = _pending.remove(id)!;
      pending.timer?.cancel();
      if (envelope.type == SandboxMessageType.error) {
        final code = payload?['code']?.toString() ?? 'worker_error';
        final message =
            payload?['message']?.toString() ?? 'worker returned error';
        if (!pending.completer.isCompleted) {
          pending.completer.complete(SandboxRendererCommandResult.failure(
            enforced: enforced,
            code: code,
            error: message,
            id: id,
            method: pending.method,
            envelope: envelope,
          ));
        }
      } else if (envelope.type == SandboxMessageType.response) {
        if (!pending.completer.isCompleted) {
          pending.completer.complete(SandboxRendererCommandResult.success(
            enforced: enforced,
            id: id,
            method: pending.method,
            envelope: envelope,
            payload: envelope.payload,
          ));
        }
      } else if (envelope.type == SandboxMessageType.request ||
          envelope.type == SandboxMessageType.hello) {
        // Echo-style mock workers (for example `/bin/cat`) mirror the
        // request envelope. Treat a matching-id echo as a successful
        // response while flagging `echoed=true`.
        if (!pending.completer.isCompleted) {
          pending.completer.complete(SandboxRendererCommandResult.success(
            enforced: enforced,
            id: id,
            method: pending.method,
            envelope: envelope,
            payload: envelope.payload,
            echoed: true,
          ));
        }
      } else if (!pending.completer.isCompleted) {
        pending.completer.complete(SandboxRendererCommandResult.failure(
          enforced: enforced,
          code: 'unexpected_type',
          error: 'unexpected envelope type ${envelope.type.name}',
          id: id,
          method: pending.method,
          envelope: envelope,
        ));
      }
      _emitMessage(envelope);
      return;
    }

    if (envelope.type == SandboxMessageType.request && payload != null) {
      unawaited(_handleIncomingRequest(envelope, payload));
    }
    _emitMessage(envelope);
  }

  void _emitMessage(SandboxEnvelope envelope) {
    onMessage?.call(this, envelope);
    if (!_messagesController.isClosed) _messagesController.add(envelope);
  }

  void _handleEventEnvelope(
    SandboxEnvelope envelope,
    Map<String, dynamic>? payload,
  ) {
    final eventName = payload?['event']?.toString();
    if (eventName == 'worker-started' && payload != null) {
      final startedWorkerId = payload['workerId']?.toString();
      if (startedWorkerId != null && startedWorkerId.isNotEmpty) {
        _appliedByWorkerId[startedWorkerId] = payload;
        if (workerId == startedWorkerId) {
          _applyIsolationReport(payload);
        }
      }
    }
    if (eventName == 'worker-restarted') {
      if (_stopping || _disposed) return;
      _awaitingSupervisorRestart = false;
      _restartWatchdog?.cancel();
      _restartWatchdog = null;
      restartCount += 1;
      final newPid = _intOf(payload?['pid']);
      if (newPid != null) pid = newPid;
      lastError = null;
      _state = SandboxRendererState.handshaking;
      unawaited(_rehandshake());
      return;
    }
    if (eventName == 'worker-exited') {
      if (_stopping || _disposed) return;
      final reason = payload?['reason']?.toString() ?? 'exited';
      final exitCode = _intOf(payload?['exitCode']);
      final signal = _intOf(payload?['signal']);
      if (reason == 'killed' ||
          reason == 'shutdown' ||
          reason == 'host_eof' ||
          reason == 'signal') {
        return;
      }
      final info = SandboxRendererCrashInfo(
        reason: reason,
        exitCode: exitCode,
        signal: signal,
        message: 'worker $reason (exit=$exitCode signal=$signal)',
      );
      _handleCrash(info);
      return;
    }
    if (eventName == 'worker-failed') {
      if (_stopping || _disposed) return;
      final info = SandboxRendererCrashInfo(
        reason: payload?['reason']?.toString() ?? 'failed',
        message: 'worker failed after ${payload?['restarts'] ?? 0} restart(s)',
      );
      _handleCrash(info, allowSupervisorRestart: false);
      return;
    }
    onEvent?.call(this, envelope);
    if (!_eventsController.isClosed) _eventsController.add(envelope);
  }

  void _applyIsolationReport(Map<String, dynamic> report) {
    final nsRaw = report['applied_namespaces'] ??
        (report['appliedIsolation'] is Map
            ? (report['appliedIsolation'] as Map)['applied_namespaces']
            : null);
    final applied = <String, bool>{};
    if (nsRaw is Map) {
      for (final entry in nsRaw.entries) {
        final value = entry.value;
        applied[entry.key.toString()] =
            value == true || value == 1 || value == 'true';
      }
    }
    if (applied.isNotEmpty) {
      appliedNamespaces = Map.unmodifiable(applied);
    }
    final isoRaw = report['appliedIsolation'];
    Map<String, dynamic>? isolation;
    if (isoRaw is Map) {
      isolation = Map<String, dynamic>.from(isoRaw);
    } else if (report.containsKey('applied_namespaces')) {
      isolation = Map<String, dynamic>.from(report);
    }
    if (isolation != null) {
      appliedIsolation = isolation;
    }
    if (!resources.requireIsolation) return;
    final missing = <String>[];
    if (isolation != null) {
      final skipped = isolation['skipped'];
      if (skipped is List) {
        for (final item in skipped) {
          missing.add(item.toString());
        }
      }
      final rootRaw = isolation['root'];
      if (resources.root != null) {
        final rootApplied =
            rootRaw is Map ? rootRaw['applied'] == true : false;
        if (!rootApplied) missing.add('root confinement');
      }
      if (resources.denyGpu) {
        final gpuRaw = isolation['gpu'];
        if (gpuRaw is Map && gpuRaw['denied'] != true) {
          missing.add('deny-gpu (${gpuRaw['reason'] ?? 'not applied'})');
        }
      }
    }
    if (applied.isNotEmpty) {
      if (resources.unshareUser && applied['user'] != true) {
        missing.add('user namespace');
      }
      if (resources.unshareMount && applied['mount'] != true) {
        missing.add('mount namespace');
      }
      if (resources.unshareNet && applied['net'] != true) {
        missing.add('net namespace');
      }
    }
    if (missing.isNotEmpty) {
      final unique = <String>{...missing};
      enforced = false;
      fallbackReason =
          'requested isolation not fully applied: ${unique.join(', ')}';
    }
  }

  void _handleCrash(
    SandboxRendererCrashInfo info, {
    bool allowSupervisorRestart = true,
  }) {
    if (_stopping || _disposed) return;
    _state = SandboxRendererState.crashed;
    lastError = info.message;
    _failPending(
      code: 'worker_crashed',
      message: info.message,
    );
    onCrash?.call(this, info);
    final supervisor = _supervisor;
    final worker = workerId == null ? null : supervisor?.worker(workerId!);
    if (allowSupervisorRestart &&
        supervisor != null &&
        supervisor.autoRestart &&
        worker != null &&
        worker.state == SandboxWorkerState.starting) {
      _awaitingSupervisorRestart = true;
      _restartWatchdog?.cancel();
      _restartWatchdog = Timer(requestTimeout, () {
        if (_awaitingSupervisorRestart &&
            !_stopping &&
            !_disposed &&
            _state == SandboxRendererState.crashed &&
            autoRecover &&
            restartCount < maxRecoveryAttempts) {
          _awaitingSupervisorRestart = false;
          unawaited(_recoverByRelaunch());
        }
      });
      return;
    }
    if (autoRecover && restartCount < maxRecoveryAttempts) {
      unawaited(_recoverByRelaunch());
    } else {
      _state = SandboxRendererState.failed;
    }
  }

  Future<void> _rehandshake() async {
    try {
      final hello = await _performHandshake();
      if (_disposed || _stopping) return;
      if (hello.ok) {
        helloPayload = hello.payload;
        _state = SandboxRendererState.ready;
        onRestart?.call(this, restartCount);
        onReady?.call(this);
      } else {
        _handleCrash(
          SandboxRendererCrashInfo(
            reason: 'handshake_failed',
            message: hello.error ?? 'restart handshake failed',
          ),
          allowSupervisorRestart: false,
        );
      }
    } catch (error) {
      if (_disposed || _stopping) return;
      _handleCrash(
        SandboxRendererCrashInfo(
          reason: 'handshake_failed',
          message: 'restart handshake failed: $error',
        ),
        allowSupervisorRestart: false,
      );
    }
  }

  Future<void> _recoverByRelaunch() async {
    if (_recovering || _disposed || _stopping) return;
    if (_supervisor == null || inProcess) return;
    if (restartCount >= maxRecoveryAttempts) {
      _state = SandboxRendererState.failed;
      return;
    }
    _recovering = true;
    restartCount += 1;
    try {
      final result = await _launchWorkerAndHandshake(isRecovery: true);
      if (!result.ok) {
        _state = SandboxRendererState.failed;
        lastError = result.error ?? 'renderer recovery failed';
      }
    } finally {
      _recovering = false;
    }
  }

  /// Public manual relaunch used after a crash when automatic recovery is off
  /// or exhausted.
  Future<SandboxRendererStartResult> recover() async {
    if (_disposed) {
      return _startFailure('disposed', 'renderer has been disposed');
    }
    if (inProcess) return _startFailure('in_process', 'in-process renderer');
    return _launchWorkerAndHandshake(isRecovery: true);
  }

  Future<void> _handleIncomingRequest(
    SandboxEnvelope envelope,
    Map<String, dynamic> payload,
  ) async {
    if (_disposed || _stopping) return;
    final request = SandboxRendererResourceRequest.fromEnvelope(
      envelope,
      payload,
    );
    final handler = resourceHandler;
    SandboxRendererResourceResponse response;
    if (handler == null) {
      response = SandboxRendererResourceResponse.failure(
        'no_handler',
        'host has no resource handler for "${request.method}"',
      );
    } else {
      try {
        response = await Future<SandboxRendererResourceResponse>.sync(
          () => handler(this, request),
        ).timeout(requestTimeout);
      } catch (error) {
        response = SandboxRendererResourceResponse.failure(
          'handler_error',
          'resource handler failed: $error',
          status: 500,
        );
      }
    }
    final sup = _supervisor;
    final wid = workerId;
    if (sup == null || wid == null || _disposed) return;
    final responseEnvelope = response.ok
        ? SandboxEnvelope.response(
            envelope.id,
            payload: response.toJson(),
          )
        : SandboxEnvelope.error(
            envelope.id,
            response.code ?? 'resource_denied',
            response.error ?? 'resource request denied',
          );
    try {
      await sup.send(wid, responseEnvelope);
    } catch (_) {
      // Worker may have exited concurrently.
    }
  }

  Future<void> _killWorkerQuietly() async {
    final supervisor = _supervisor;
    final wid = workerId;
    if (supervisor == null || wid == null) return;
    try {
      await supervisor.killWorker(wid);
    } catch (_) {}
  }

  Future<void> shutdown() async {
    if (_disposed && _state == SandboxRendererState.stopped) return;
    if (_stopping) return;
    _stopping = true;
    _restartWatchdog?.cancel();
    _restartWatchdog = null;
    if (inProcess) {
      _failPending(code: 'stopped', message: 'renderer stopped');
      _state = SandboxRendererState.stopped;
      await _closeStreams();
      return;
    }
    _state = SandboxRendererState.stopping;
    final supervisor = _supervisor;
    final wid = workerId;
    if (supervisor != null && wid != null) {
      try {
        await supervisor.send(
          wid,
          SandboxEnvelope(
            id: _nextId('shutdown'),
            type: SandboxMessageType.shutdown,
            payload: const {'reason': 'renderer_shutdown'},
          ),
          timeout: shutdownTimeout,
        );
      } catch (_) {}
      final deadline = DateTime.now().add(shutdownTimeout);
      while (DateTime.now().isBefore(deadline)) {
        final worker = supervisor.worker(wid);
        if (worker == null || !worker.isActive) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final worker = supervisor.worker(wid);
      if (worker != null && worker.isActive) {
        try {
          await supervisor.killWorker(wid);
        } catch (_) {}
      }
    }
    _failPending(code: 'stopped', message: 'renderer stopped');
    _state = SandboxRendererState.stopped;
    await _closeStreams();
  }

  Future<void> _closeStreams() async {
    await _subscription?.cancel();
    _subscription = null;
    if (!_messagesController.isClosed) await _messagesController.close();
    if (!_eventsController.isClosed) await _eventsController.close();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    try {
      await shutdown();
    } finally {
      _disposed = true;
      _restartWatchdog?.cancel();
      _restartWatchdog = null;
      _failPending(code: 'disposed', message: 'renderer disposed');
      await _subscription?.cancel();
      _subscription = null;
      if (!_messagesController.isClosed) await _messagesController.close();
      if (!_eventsController.isClosed) await _eventsController.close();
    }
  }

  void _failPending({required String code, required String message}) {
    final ids = _pending.keys.toList();
    for (final id in ids) {
      final pending = _pending.remove(id);
      if (pending == null) continue;
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.complete(SandboxRendererCommandResult.failure(
          enforced: enforced,
          inProcess: inProcess,
          code: code,
          error: message,
          id: pending.id,
          method: pending.method,
        ));
      }
    }
  }

  static Map<String, dynamic>? _asMap(Object? value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }

  static int? _intOf(Object? value) {
    if (value is int) return value;
    if (value is num && value.isFinite) return value.toInt();
    return null;
  }

  @override
  String toString() =>
      'SandboxRenderer($rendererId url=$url state=${_state.name} '
      'worker=$workerId pid=$pid enforced=$enforced inProcess=$inProcess)';
}

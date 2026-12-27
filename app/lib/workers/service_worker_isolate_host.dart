// Separate-thread Service Worker host.
//
// [ServiceWorkerIsolateHost] runs a Service Worker script inside a dedicated
// Dart isolate with its own Rust `BrowserEngine`/Boa realm (the same model as
// [IsolateWorker]).  Lifecycle messages (`install`, `activate`, `fetch`,
// `message`, `close`, client updates, cache snapshot) are framed with the
// shared envelopes from `worker_protocol.dart` and dispatched into the
// isolate.  Inside the isolate a small JS prelude wraps the Service Worker
// global scope, tracks `event.waitUntil()` promises, captures `respondWith()`
// `Response` objects (status, headers, body/bodyBase64) and queues
// `skipWaiting()` / `clients.claim()` / client `postMessage()` notifications
// that are drained from the engine after every evaluation.
//
// [ServiceWorkerIsolateRuntime] adapts the host to the existing
// [ServiceWorkerRuntime] interface so it can be plugged directly into
// [ServiceWorkerHost].  When the native engine library cannot be opened the
// host can enter an explicit offline fallback mode (see
// [ServiceWorkerIsolateOptions.offlineFallback]) that completes lifecycle
// transitions and serves a configurable offline fallback response instead of
// throwing.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../engine/engine.dart';
import 'service_worker_host.dart';
import 'worker_protocol.dart';

/// Error raised for isolate Service Worker startup, lifecycle or protocol
/// failures.
class ServiceWorkerIsolateException implements Exception {
  final String message;
  final String? code;
  final Object? cause;

  const ServiceWorkerIsolateException(this.message, {this.code, this.cause});

  @override
  String toString() =>
      'ServiceWorkerIsolateException: $message'
      '${code == null ? '' : ' [$code]'}'
      '${cause == null ? '' : ' ($cause)'}';
}

/// Configuration for [ServiceWorkerIsolateHost].
class ServiceWorkerIsolateOptions {
  /// Debug/isolate name.
  final String name;

  /// Base URL used to resolve relative script/scope URLs.
  final String? baseUrl;

  /// Maximum encoded frame size in bytes.
  final int maxMessageBytes;

  /// Maximum script source size accepted by the host loader.
  final int maxScriptBytes;

  /// Startup handshake timeout.
  final Duration startupTimeout;

  /// Grace period before a terminate hard-kills the isolate.
  final Duration shutdownGrace;

  /// Timeout for worker-side `fetch()` requests performed with `dart:io`.
  final Duration fetchTimeout;

  /// Timeout for a single lifecycle/fetch/message event dispatch (including
  /// `waitUntil` promises and `respondWith`).
  final Duration lifecycleTimeout;

  /// Maximum response body size for worker-side `fetch()`.
  final int maxFetchResponseBytes;

  /// Whether worker-side `fetch()` / XHR requests are fulfilled over HTTP.
  final bool enableFetch;

  /// User-Agent for script loading and worker-side `fetch()`.
  final String userAgent;

  /// Explicitly allow degraded offline operation when the native engine is
  /// unavailable.  Without this flag an engine-open failure is a startup
  /// error.
  final bool offlineFallback;

  /// Skip spawning/opening the engine and enter fallback mode immediately.
  ///
  /// Requires [offlineFallback] to be true; useful on platforms without the
  /// native library and for deterministic tests of the fallback path.
  final bool forceOfflineFallback;

  /// Status of the fallback response returned when no engine is available.
  final int offlineFallbackStatus;

  /// Status text of the fallback response.
  final String offlineFallbackStatusText;

  /// Body text of the fallback response.
  final String offlineFallbackBody;

  /// Headers of the fallback response.
  final Map<String, String> offlineFallbackHeaders;

  /// Cap on concurrent pending RPC requests (excess requests fail with
  /// `QUEUE_LIMITED` and increment `metrics.dropped`).
  final int maxQueuedRequests;

  /// Maximum number of outbox event frames batched into one transport send.
  final int maxBatchFrames;

  const ServiceWorkerIsolateOptions({
    this.name = 'service-worker',
    this.baseUrl,
    this.maxMessageBytes = kDefaultMaxWorkerFrameBytes,
    this.maxScriptBytes = 4 * 1024 * 1024,
    this.startupTimeout = const Duration(seconds: 15),
    this.shutdownGrace = const Duration(milliseconds: 50),
    this.fetchTimeout = const Duration(seconds: 30),
    this.lifecycleTimeout = const Duration(seconds: 15),
    this.maxFetchResponseBytes = 8 * 1024 * 1024,
    this.enableFetch = true,
    this.userAgent = 'RustBrowserServiceWorker/0.1',
    this.offlineFallback = false,
    this.forceOfflineFallback = false,
    this.offlineFallbackStatus = 503,
    this.offlineFallbackStatusText = 'Service Unavailable',
    this.offlineFallbackBody = 'Service Worker offline fallback',
    this.offlineFallbackHeaders = const <String, String>{
      'content-type': 'text/plain; charset=utf-8',
      'x-service-worker-fallback': 'offline',
    },
    this.maxQueuedRequests = kDefaultMaxQueuedWorkerMessages,
    this.maxBatchFrames = 128,
  });

  ServiceWorkerIsolateOptions copyWith({
    String? name,
    String? baseUrl,
    int? maxMessageBytes,
    int? maxScriptBytes,
    Duration? startupTimeout,
    Duration? shutdownGrace,
    Duration? fetchTimeout,
    Duration? lifecycleTimeout,
    int? maxFetchResponseBytes,
    bool? enableFetch,
    String? userAgent,
    bool? offlineFallback,
    bool? forceOfflineFallback,
    int? offlineFallbackStatus,
    String? offlineFallbackStatusText,
    String? offlineFallbackBody,
    Map<String, String>? offlineFallbackHeaders,
    int? maxQueuedRequests,
    int? maxBatchFrames,
  }) =>
      ServiceWorkerIsolateOptions(
        name: name ?? this.name,
        baseUrl: baseUrl ?? this.baseUrl,
        maxMessageBytes: maxMessageBytes ?? this.maxMessageBytes,
        maxScriptBytes: maxScriptBytes ?? this.maxScriptBytes,
        startupTimeout: startupTimeout ?? this.startupTimeout,
        shutdownGrace: shutdownGrace ?? this.shutdownGrace,
        fetchTimeout: fetchTimeout ?? this.fetchTimeout,
        lifecycleTimeout: lifecycleTimeout ?? this.lifecycleTimeout,
        maxFetchResponseBytes:
            maxFetchResponseBytes ?? this.maxFetchResponseBytes,
        enableFetch: enableFetch ?? this.enableFetch,
        userAgent: userAgent ?? this.userAgent,
        offlineFallback: offlineFallback ?? this.offlineFallback,
        forceOfflineFallback:
            forceOfflineFallback ?? this.forceOfflineFallback,
        offlineFallbackStatus:
            offlineFallbackStatus ?? this.offlineFallbackStatus,
        offlineFallbackStatusText:
            offlineFallbackStatusText ?? this.offlineFallbackStatusText,
        offlineFallbackBody: offlineFallbackBody ?? this.offlineFallbackBody,
        offlineFallbackHeaders:
            offlineFallbackHeaders ?? this.offlineFallbackHeaders,
        maxQueuedRequests: maxQueuedRequests ?? this.maxQueuedRequests,
        maxBatchFrames: maxBatchFrames ?? this.maxBatchFrames,
      );
}

/// Event kinds emitted by [ServiceWorkerIsolateHost].
enum ServiceWorkerIsolateEventType {
  ready('ready'),
  install('install'),
  activate('activate'),
  fetch('fetch'),
  message('message'),
  skipWaiting('skipwaiting'),
  clientsClaim('clientsclaim'),
  clientMessage('clientmessage'),
  stateChange('statechange'),
  error('error'),
  close('close'),
  fallback('fallback');

  final String wireName;
  const ServiceWorkerIsolateEventType(this.wireName);

  static ServiceWorkerIsolateEventType fromWire(String? value) {
    for (final type in ServiceWorkerIsolateEventType.values) {
      if (type.wireName == value) return type;
    }
    return ServiceWorkerIsolateEventType.message;
  }
}

/// Typed event delivered by [ServiceWorkerIsolateHost].
class ServiceWorkerIsolateEvent {
  final ServiceWorkerIsolateEventType type;
  final Object? data;
  final WorkerError? error;
  final ServiceWorkerState? state;
  final String? clientId;
  final String? reason;
  final DateTime timestamp;

  ServiceWorkerIsolateEvent({
    required this.type,
    this.data,
    this.error,
    this.state,
    this.clientId,
    this.reason,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  Map<String, Object?> toJson() => <String, Object?>{
        'type': type.wireName,
        if (data != null) 'data': data,
        if (error != null) 'error': error!.toJson(),
        if (state != null) 'state': state!.wireName,
        if (clientId != null) 'clientId': clientId,
        if (reason != null) 'reason': reason,
        'timestamp': timestamp.millisecondsSinceEpoch,
      };

  @override
  String toString() => 'ServiceWorkerIsolateEvent(${type.wireName})';
}

/// Result of an install/activate lifecycle dispatch.
class ServiceWorkerIsolateLifecycleResult {
  final bool skipWaiting;
  final bool clientsClaimed;
  final Duration duration;

  const ServiceWorkerIsolateLifecycleResult({
    this.skipWaiting = false,
    this.clientsClaimed = false,
    this.duration = Duration.zero,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'skipWaiting': skipWaiting,
        'clientsClaimed': clientsClaimed,
        'durationMs': duration.inMicroseconds / 1000.0,
      };
}

/// Worker -> client message captured from `event.source.postMessage` or
/// `clients.matchAll()/get().postMessage`.
class ServiceWorkerIsolateClientMessage {
  final String clientId;
  final Object? data;
  final DateTime timestamp;

  ServiceWorkerIsolateClientMessage({
    required this.clientId,
    required this.data,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  @override
  String toString() =>
      'ServiceWorkerIsolateClientMessage(clientId: $clientId, data: $data)';
}

/// Standalone separate-isolate Service Worker host.
class ServiceWorkerIsolateHost {
  /// Script URL (resolved against options.baseUrl in [start]).
  final String scriptUrl;

  /// Requested scope (empty means the script's directory).
  final String scope;

  /// Inline script source; when null [start] loads it via [scriptLoader] or
  /// HTTP/data URL handling.
  final String? source;
  final Future<String?> Function(String url)? scriptLoader;
  final Map<String, String> importScripts;
  final ServiceWorkerIsolateOptions options;

  // Optional callbacks in addition to broadcast streams.
  void Function(ServiceWorkerIsolateEvent event)? onEvent;
  void Function(ServiceWorkerIsolateClientMessage message)? onClientMessage;
  void Function(WorkerError error)? onError;
  void Function(String reason)? onClose;

  final StreamController<ServiceWorkerIsolateEvent> _eventController =
      StreamController<ServiceWorkerIsolateEvent>.broadcast();
  final StreamController<WorkerError> _errorController =
      StreamController<WorkerError>.broadcast();
  final StreamController<ServiceWorkerIsolateClientMessage>
      _clientMessageController =
      StreamController<ServiceWorkerIsolateClientMessage>.broadcast();
  final List<ServiceWorkerIsolateEvent> _eventHistory =
      <ServiceWorkerIsolateEvent>[];
  final Map<String, ServiceWorkerClient> _clients =
      <String, ServiceWorkerClient>{};

  final Completer<void> _startCompleter = Completer<void>();
  final Completer<void> _doneCompleter = Completer<void>();
  final Map<int, Completer<WorkerResponse>> _pendingRequests =
      <int, Completer<WorkerResponse>>{};

  ReceivePort? _hostPort;
  ReceivePort? _isolateExitPort;
  ReceivePort? _isolateErrorPort;
  Isolate? _isolate;
  SendPort? _commandPort;
  Timer? _startupTimer;
  Timer? _forceKillTimer;
  Timer? _idlePumpTimer;

  String? _resolvedUrl;
  String? _resolvedScope;
  String? _resolvedSource;
  Map<String, String> _resolvedImports = const <String, String>{};
  final List<String> _queuedFrames = <String>[];
  int _nextRequestId = 1;
  bool _started = false;
  bool _closed = false;
  bool _closeEmitted = false;
  bool _disposed = false;
  bool _isFallback = false;
  bool _fallbackEntered = false;
  ServiceWorkerState _state = ServiceWorkerState.installing;
  final WorkerMetricsAccumulator _metrics = WorkerMetricsAccumulator();
  Stopwatch? _startWatch;

  /// Immutable performance metrics snapshot for this Service Worker host.
  WorkerMetrics get metrics => _metrics.snapshot();

  /// Creates a host; call [start] before lifecycle methods.
  ServiceWorkerIsolateHost({
    required this.scriptUrl,
    this.scope = '',
    this.source,
    this.scriptLoader,
    this.importScripts = const <String, String>{},
    this.options = const ServiceWorkerIsolateOptions(),
  });

  /// Convenience constructor that starts the host immediately.
  static Future<ServiceWorkerIsolateHost> spawn({
    required String scriptUrl,
    String scope = '',
    String? source,
    Future<String?> Function(String url)? scriptLoader,
    Map<String, String> importScripts = const <String, String>{},
    ServiceWorkerIsolateOptions options = const ServiceWorkerIsolateOptions(),
  }) async {
    final host = ServiceWorkerIsolateHost(
      scriptUrl: scriptUrl,
      scope: scope,
      source: source,
      scriptLoader: scriptLoader,
      importScripts: importScripts,
      options: options,
    );
    await host.start();
    return host;
  }

  Stream<ServiceWorkerIsolateEvent> get events => _eventController.stream;
  Stream<WorkerError> get errors => _errorController.stream;
  Stream<ServiceWorkerIsolateClientMessage> get clientMessages =>
      _clientMessageController.stream;

  /// Recent events (bounded to the last 256).
  List<ServiceWorkerIsolateEvent> get eventHistory =>
      List<ServiceWorkerIsolateEvent>.unmodifiable(_eventHistory);

  bool get isStarted => _started;
  bool get isRunning =>
      _started && !_closed && !_disposed && !_isFallback && _isolate != null;
  bool get isClosed => _closed;
  bool get isDisposed => _disposed;
  bool get isFallback => _isFallback;
  ServiceWorkerState get state => _state;
  String get name => options.name;
  String get resolvedScriptUrl => _resolvedUrl ?? scriptUrl;
  String get resolvedScope => _resolvedScope ?? scope;
  Map<String, ServiceWorkerClient> get clients =>
      Map<String, ServiceWorkerClient>.unmodifiable(_clients);

  /// Completes when the isolate has exited (or a fallback host is terminated).
  Future<void> get done => _doneCompleter.future;

  /// Resolves/loads the script, spawns the isolate and waits for the ready
  /// handshake (or enters explicit offline fallback mode).
  Future<void> start() {
    if (_disposed) {
      return Future<void>.error(
          StateError('Service Worker host has been disposed'));
    }
    if (_closed) {
      return Future<void>.error(StateError('Service Worker was terminated'));
    }
    if (_started) return _startCompleter.future;
    _started = true;
    _startWatch ??= Stopwatch()..start();
    unawaited(_startInternal());
    return _startCompleter.future;
  }

  Future<void> _startInternal() async {
    try {
      if (options.forceOfflineFallback) {
        if (!options.offlineFallback) {
          final error = const ServiceWorkerIsolateException(
            'Engine unavailable: forced offline fallback requires '
            'offlineFallback: true',
            code: 'ENGINE_UNAVAILABLE',
          );
          _completeStartError(error);
          _emitError(WorkerError.fromObject(error));
          _finalizeExit('engine-unavailable');
          return;
        }
        _enterFallback('forced offline fallback mode');
        return;
      }

      _resolvedUrl = _resolveUrl(scriptUrl, options.baseUrl);
      _resolvedScope = scope.trim().isEmpty
          ? _defaultScope(_resolvedUrl!)
          : _resolveUrl(scope, options.baseUrl ?? _resolvedUrl);
      final rawSource = source ?? await _loadScript(_resolvedUrl!);
      _resolvedSource = rawSource;
      _resolvedImports = <String, String>{
        for (final entry in importScripts.entries)
          _resolveUrl(entry.key, _resolvedUrl!): entry.value,
      };
      if (_closed) return;

      _hostPort = ReceivePort();
      _isolateExitPort = ReceivePort();
      _isolateErrorPort = ReceivePort();
      _hostPort!.listen(_onHostMessage);
      _isolateExitPort!.listen(_onIsolateExit);
      _isolateErrorPort!.listen(_onIsolateError);

      final boot = _ServiceWorkerIsolateBoot(
        hostPort: _hostPort!.sendPort,
        scriptUrl: _resolvedUrl!,
        scope: _resolvedScope!,
        source: _resolvedSource!,
        name: options.name,
        importScripts: _resolvedImports,
        maxMessageBytes: options.maxMessageBytes,
        fetchTimeoutMs: options.fetchTimeout.inMilliseconds,
        lifecycleTimeoutMs: options.lifecycleTimeout.inMilliseconds,
        maxFetchResponseBytes: options.maxFetchResponseBytes,
        enableFetch: options.enableFetch,
        userAgent: options.userAgent,
        forceOfflineFallback: options.forceOfflineFallback,
        maxBatchFrames: options.maxBatchFrames,
      );

      _startupTimer = Timer(options.startupTimeout, () {
        if (_startCompleter.isCompleted) return;
        final error = ServiceWorkerIsolateException(
          'Service Worker isolate did not start within ${options.startupTimeout}',
          code: 'START_TIMEOUT',
        );
        _completeStartError(error);
        _emitError(WorkerError.fromObject(error));
        terminate();
      });

      _isolate = await Isolate.spawn<_ServiceWorkerIsolateBoot>(
        _serviceWorkerIsolateEntry,
        boot,
        debugName: 'rb-sw-${options.name}',
        onError: _isolateErrorPort!.sendPort,
        onExit: _isolateExitPort!.sendPort,
      );
    } catch (e, st) {
      _completeStartError(e);
      _emitError(WorkerError.fromObject(e, st));
      _finalizeExit('start-failed');
    }
  }

  Future<String> _loadScript(String url) async {
    final loader = scriptLoader;
    if (loader != null) {
      String? loaded;
      try {
        loaded = await loader(url);
      } catch (e) {
        throw ServiceWorkerIsolateException(
            'Service Worker script loader failed for $url',
            code: 'SCRIPT_LOAD_FAILED',
            cause: e);
      }
      if (loaded == null) {
        throw ServiceWorkerIsolateException(
            'Service Worker script loader returned null for $url',
            code: 'SCRIPT_LOAD_FAILED');
      }
      if (workerUtf8ByteLength(loaded) > options.maxScriptBytes) {
        throw const ServiceWorkerIsolateException(
            'Service Worker script exceeds maxScriptBytes',
            code: 'SCRIPT_TOO_LARGE');
      }
      return loaded;
    }
    final uri = Uri.tryParse(url);
    if (uri != null && uri.scheme == 'data') {
      final comma = url.indexOf(',');
      if (comma > 0) {
        final meta = url.substring(5, comma);
        final payload = url.substring(comma + 1);
        if (meta.contains(';base64')) {
          return utf8.decode(base64Decode(payload));
        }
        return Uri.decodeComponent(payload);
      }
    }
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw ServiceWorkerIsolateException(
          'Cannot load Service Worker script "$url" without a scriptLoader',
          code: 'SCRIPT_LOAD_FAILED');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(uri).timeout(options.fetchTimeout);
      request.followRedirects = true;
      request.headers.set(HttpHeaders.userAgentHeader, options.userAgent);
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      final response = await request.close().timeout(options.fetchTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        try {
          await response.drain<void>();
        } catch (_) {}
        throw ServiceWorkerIsolateException(
            'Service Worker script HTTP ${response.statusCode} for $url',
            code: 'SCRIPT_LOAD_FAILED');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(options.fetchTimeout)) {
        builder.add(chunk);
        if (builder.length > options.maxScriptBytes) {
          throw const ServiceWorkerIsolateException(
              'Service Worker script exceeds maxScriptBytes',
              code: 'SCRIPT_TOO_LARGE');
        }
      }
      return utf8.decode(builder.takeBytes(), allowMalformed: true);
    } on ServiceWorkerIsolateException {
      rethrow;
    } catch (e) {
      throw ServiceWorkerIsolateException(
          'Service Worker script fetch failed for $url',
          code: 'SCRIPT_LOAD_FAILED',
          cause: e);
    } finally {
      client.close(force: true);
    }
  }

  // -------------------------------------------------------------------------
  // Lifecycle / operation API
  // -------------------------------------------------------------------------

  /// Runs the `install` event and waits for all `waitUntil()` promises.
  Future<ServiceWorkerIsolateLifecycleResult> install() async {
    _ensureStartedAndOpen();
    if (_isFallback) {
      _setState(ServiceWorkerState.installed);
      final result = const ServiceWorkerIsolateLifecycleResult();
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.install,
        data: result.toJson(),
      ));
      return result;
    }
    _setState(ServiceWorkerState.installing);
    final watch = Stopwatch()..start();
    try {
      final payload = await _rpcPayload('install');
      watch.stop();
      final map = payload is Map ? Map<String, Object?>.from(payload) : null;
      final result = ServiceWorkerIsolateLifecycleResult(
        skipWaiting: map?['skipWaiting'] == true,
        clientsClaimed: map?['claimed'] == true,
        duration: watch.elapsed,
      );
      _setState(ServiceWorkerState.installed);
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.install,
        data: result.toJson(),
      ));
      return result;
    } catch (_) {
      _setState(ServiceWorkerState.redundant);
      rethrow;
    }
  }

  /// Runs the `activate` event and waits for all `waitUntil()` promises.
  Future<ServiceWorkerIsolateLifecycleResult> activate() async {
    _ensureStartedAndOpen();
    if (_state != ServiceWorkerState.installed && !_isFallback) {
      throw StateError(
          'Service Worker must be installed before activate() (state: $_state)');
    }
    if (_isFallback) {
      _setState(ServiceWorkerState.activated);
      final result = const ServiceWorkerIsolateLifecycleResult();
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.activate,
        data: result.toJson(),
      ));
      return result;
    }
    _setState(ServiceWorkerState.activating);
    final watch = Stopwatch()..start();
    try {
      final payload = await _rpcPayload('activate');
      watch.stop();
      final map = payload is Map ? Map<String, Object?>.from(payload) : null;
      final result = ServiceWorkerIsolateLifecycleResult(
        skipWaiting: map?['skipWaiting'] == true,
        clientsClaimed: map?['claimed'] == true,
        duration: watch.elapsed,
      );
      _setState(ServiceWorkerState.activated);
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.activate,
        data: result.toJson(),
      ));
      return result;
    } catch (_) {
      _setState(ServiceWorkerState.redundant);
      rethrow;
    }
  }

  /// Dispatches a `fetch` event to the isolate.  Returns null when there is no
  /// active worker, the handler did not call `respondWith()`, or the handler
  /// failed.  In fallback mode returns the configured offline response.
  Future<ServiceWorkerFetchResponse?> fetch(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
    Map<String, String> headers = const <String, String>{},
    String? body,
    String? clientId,
    String? clientUrl,
  }) async {
    if (_disposed) {
      return null;
    }
    if (!_started) {
      throw StateError('Service Worker has not been started');
    }
    if (_closed) return null;
    if (_isFallback) {
      final response = _fallbackResponse(url);
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.fetch,
        data: <String, Object?>{
          'url': _resolveUrl(url, options.baseUrl ?? _resolvedUrl),
          'method': method.toUpperCase(),
          'intercepted': true,
          'fallback': true,
          'status': response.status,
        },
      ));
      return response;
    }
    if (_state != ServiceWorkerState.activated) return null;
    final absoluteUrl = _resolveUrl(url, options.baseUrl ?? _resolvedUrl);
    final payload = <String, Object?>{
      'url': absoluteUrl,
      'method': method.toUpperCase(),
      'mode': mode,
      'headers': headers,
      'body': body,
      'clientId': clientId,
      'clientUrl': clientUrl ?? _clients[clientId]?.url,
    };
    final Object? responsePayload;
    try {
      responsePayload = await _rpcPayload('fetch', payload: payload);
    } on ServiceWorkerIsolateException {
      return null;
    }
    final map = responsePayload is Map
        ? Map<String, Object?>.from(responsePayload)
        : null;
    final errorMap = map?['error'];
    if (errorMap is Map) {
      final error = WorkerError.fromJson(Map<String, dynamic>.from(errorMap));
      _emitError(error);
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.fetch,
        data: <String, Object?>{
          'url': absoluteUrl,
          'method': method.toUpperCase(),
          'intercepted': false,
          'error': error.message,
        },
      ));
      return null;
    }
    final responseMap = map?['response'];
    if (map?['intercepted'] != true || responseMap is! Map) {
      _emitEvent(ServiceWorkerIsolateEvent(
        type: ServiceWorkerIsolateEventType.fetch,
        data: <String, Object?>{
          'url': absoluteUrl,
          'method': method.toUpperCase(),
          'intercepted': false,
        },
      ));
      return null;
    }
    final response = _responseFromMap(
        Map<String, dynamic>.from(responseMap));
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.fetch,
      data: <String, Object?>{
        'url': absoluteUrl,
        'method': method.toUpperCase(),
        'intercepted': true,
        'status': response.status,
      },
    ));
    return response;
  }

  /// Alias for [fetch].
  Future<ServiceWorkerFetchResponse?> interceptFetch(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
    Map<String, String> headers = const <String, String>{},
    String? body,
    String? clientId,
    String? clientUrl,
  }) =>
      fetch(
        url,
        method: method,
        mode: mode,
        headers: headers,
        body: body,
        clientId: clientId,
        clientUrl: clientUrl,
      );

  /// Alias for [fetch].
  Future<ServiceWorkerFetchResponse?> handleFetch(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
    Map<String, String> headers = const <String, String>{},
    String? body,
    String? clientId,
    String? clientUrl,
  }) =>
      fetch(
        url,
        method: method,
        mode: mode,
        headers: headers,
        body: body,
        clientId: clientId,
        clientUrl: clientUrl,
      );

  /// Convenience overload accepting a [ServiceWorkerFetchRequest].
  Future<ServiceWorkerFetchResponse?> fetchRequest(
          ServiceWorkerFetchRequest request) =>
      fetch(
        request.url,
        method: request.method,
        mode: request.mode,
        headers: request.headers,
        body: request.body,
        clientId: request.clientId,
      );

  /// Delivers a client -> worker `message` event. Returns false when the host
  /// is closed/fallback or the handler failed.
  Future<bool> sendMessage(
    Object? data, {
    String? clientId,
    String? clientUrl,
  }) async {
    if (_disposed) return false;
    if (!_started) {
      throw StateError('Service Worker has not been started');
    }
    if (_closed) return false;
    if (_isFallback) return false;
    final payload = <String, Object?>{
      'data': data,
      'clientId': clientId,
      'clientUrl': clientUrl ?? _clients[clientId]?.url,
    };
    try {
      await _rpcPayload('message', payload: payload);
    } on WorkerDataCloneException {
      rethrow;
    } on ServiceWorkerIsolateException {
      return false;
    }
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.message,
      data: data,
      clientId: clientId,
    ));
    return true;
  }

  /// Alias for [sendMessage].
  Future<bool> postMessage(
    Object? data, {
    String? clientId,
    String? clientUrl,
  }) =>
      sendMessage(data, clientId: clientId, clientUrl: clientUrl);

  /// Registers a known client (visible to `clients.matchAll()/get()`).
  void addClient(ServiceWorkerClient client) {
    _clients[client.id] = client;
    _syncClients();
  }

  bool removeClient(String clientId) {
    final removed = _clients.remove(clientId) != null;
    if (removed) _syncClients();
    return removed;
  }

  Future<Map<String, Object?>?>? _inflightCachesSnapshot;

  /// Reads the Cache Storage snapshot from the active isolate engine.
  ///
  /// Concurrent callers within the same pending RPC share one snapshot
  /// request instead of issuing duplicate round-trips.
  Future<Map<String, Object?>?> cachesSnapshot() {
    if (_isFallback || !_started || _closed || _disposed) {
      return Future<Map<String, Object?>?>.value(null);
    }
    final existing = _inflightCachesSnapshot;
    if (existing != null) return existing;
    final future = _fetchCachesSnapshot().whenComplete(() {
      _inflightCachesSnapshot = null;
    });
    _inflightCachesSnapshot = future;
    return future;
  }

  Future<Map<String, Object?>?> _fetchCachesSnapshot() async {
    try {
      final payload = await _rpcPayload('caches');
      if (payload is Map && payload['caches'] is Map) {
        return Map<String, Object?>.from(payload['caches'] as Map);
      }
    } catch (_) {}
    return null;
  }

  /// Terminates the worker isolate (best-effort graceful request followed by a
  /// hard kill after [ServiceWorkerIsolateOptions.shutdownGrace]).
  void terminate() {
    if (_disposed && _closed) return;
    if (_isFallback) {
      if (_closed) return;
      _closed = true;
      _cancelTimers();
      _emitClose('terminated');
      _setState(ServiceWorkerState.redundant);
      _finalizeExit('terminated');
      return;
    }
    if (_closed && _isolate == null) return;
    final alreadyClosed = _closeEmitted;
    final port = _commandPort;
    _closed = true;
    _cancelTimers();
    _completeStartError(StateError('Service Worker terminated before start'));
    _completePendingWithError(const ServiceWorkerIsolateException(
      'Service Worker terminated',
      code: 'TERMINATED',
    ));
    if (!alreadyClosed) {
      _emitClose('terminated');
      _setState(ServiceWorkerState.redundant);
    }
    if (port != null) {
      try {
        port.send(encodeWorkerRequestTransportFrame(
          WorkerRequest(id: _nextRequestId++, type: 'terminate'),
          maxFrameBytes: options.maxMessageBytes,
        ));
      } catch (_) {}
    }
    _commandPort = null;
    final isolate = _isolate;
    if (isolate == null) {
      _finalizeExit('terminated');
      return;
    }
    _forceKillTimer?.cancel();
    _forceKillTimer = Timer(options.shutdownGrace, () {
      _killIsolate();
      Timer(const Duration(milliseconds: 100), () {
        if (!_doneCompleter.isCompleted) _finalizeExit('terminated');
      });
    });
  }

  /// Gracefully closes and waits for isolate exit.
  Future<void> close() async {
    terminate();
    await done;
  }

  /// Terminates and waits for the isolate to exit.
  Future<void> dispose() async {
    _disposed = true;
    terminate();
    await done;
  }

  // -------------------------------------------------------------------------
  // Message handling
  // -------------------------------------------------------------------------

  void _onHostMessage(Object? raw) {
    if (_isFallback) return;
    if (WorkerHandshake.isHandshake(raw)) {
      _handleHandshake(Map<Object?, Object?>.from(raw as Map));
      return;
    }
    try {
      if (isWorkerBatchFrame(raw)) {
        final frames = decodeWorkerBatchFrames(raw);
        _metrics.batches++;
        _metrics.rounds++;
        for (final frame in frames) {
          _handleIncomingTransportFrame(frame);
        }
        return;
      }
      if (isWorkerTransportFrame(raw)) {
        _metrics.rounds++;
        _handleIncomingTransportFrame(raw as Map);
        return;
      }
      _metrics.rounds++;
      if (raw is String) _metrics.bytesIn += workerUtf8ByteLength(raw);
      _metrics.framesIn++;
      final response = decodeWorkerResponseFrame(raw,
          maxFrameBytes: options.maxMessageBytes);
      _handleResponse(response);
    } catch (e, st) {
      _emitError(WorkerError.fromObject(e, st));
    }
  }

  void _handleIncomingTransportFrame(Map<Object?, Object?> frame) {
    try {
      _metrics.framesIn++;
      final decoded = decodeWorkerResponseTransport(
        frame,
        maxFrameBytes: options.maxMessageBytes,
        inPlace: true,
      );
      _metrics.bytesIn += decoded.bytes;
      _metrics.binaryPayloads += decoded.binaryCount;
      _handleResponse(decoded.response);
    } catch (e, st) {
      _emitError(WorkerError.fromObject(e, st));
    }
  }

  void _handleHandshake(Map<Object?, Object?> wire) {
    WorkerHandshake handshake;
    try {
      handshake = WorkerHandshake.fromWire(wire);
    } catch (e, st) {
      _startupTimer?.cancel();
      _startupTimer = null;
      _completeStartError(e);
      _emitError(WorkerError.fromObject(e, st));
      _finalizeExit('handshake-failed');
      return;
    }
    _startupTimer?.cancel();
    _startupTimer = null;
    _metrics.spawnMs = (_startWatch?.elapsedMicroseconds ?? 0) / 1000.0;
    final readyPayload = handshake.ready.payload;
    if (readyPayload is Map && readyPayload['initMs'] is num) {
      _metrics.initMs = (readyPayload['initMs'] as num).toDouble();
    }
    if (!handshake.ready.ok || handshake.commandPort == null) {
      final err = handshake.ready.error ??
          const WorkerError(message: 'Service Worker isolate did not start');
      if (options.offlineFallback &&
          (err.code == 'ENGINE_UNAVAILABLE' ||
              err.name == 'EngineUnavailableError')) {
        _enterFallback(err.message);
        return;
      }
      final exception = ServiceWorkerIsolateException(
        err.message.isEmpty
            ? 'Service Worker isolate did not start'
            : err.message,
        code: err.code ?? 'HANDSHAKE_FAILED',
        cause: err,
      );
      _completeStartError(exception);
      _emitError(err);
      _finalizeExit('handshake-failed');
      return;
    }
    final ready = handshake.ready.payload;
    var scriptOk = true;
    String? scriptError;
    if (ready is Map) {
      scriptOk = ready['scriptOk'] != false;
      scriptError = ready['scriptError']?.toString();
    }
    if (!scriptOk) {
      final err = WorkerError(
        name: 'ServiceWorkerScriptError',
        message: scriptError ?? 'Service Worker script evaluation failed',
      );
      _completeStartError(ServiceWorkerIsolateException(
        err.message,
        code: 'SCRIPT_ERROR',
      ));
      _emitError(err);
      _killIsolate();
      _finalizeExit('script-failed');
      return;
    }
    _commandPort = handshake.commandPort;
    for (final frame in _queuedFrames) {
      _commandPort!.send(frame);
    }
    _queuedFrames.clear();
    if (!_startCompleter.isCompleted) _startCompleter.complete();
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.ready,
      data: <String, Object?>{
        'url': _resolvedUrl,
        'scope': _resolvedScope,
        'name': options.name,
      },
    ));
    _syncClients();
  }

  void _handleResponse(WorkerResponse response) {
    if (response.id == 0) {
      _handleEvent(response);
      return;
    }
    _metrics.messagesIn++;
    final completer = _pendingRequests.remove(response.id);
    if (completer != null && !completer.isCompleted) {
      completer.complete(response);
    }
  }

  void _handleEvent(WorkerResponse response) {
    switch (response.type) {
      case 'skipWaiting':
        _emitEvent(ServiceWorkerIsolateEvent(
          type: ServiceWorkerIsolateEventType.skipWaiting,
          data: response.payload,
        ));
        break;
      case 'clientsClaim':
        _emitEvent(ServiceWorkerIsolateEvent(
          type: ServiceWorkerIsolateEventType.clientsClaim,
          data: response.payload,
        ));
        break;
      case 'clientMessage':
        final payload = response.payload;
        if (payload is Map) {
          final clientId = '${payload['clientId'] ?? ''}';
          final data = payload['data'];
          final message = ServiceWorkerIsolateClientMessage(
            clientId: clientId,
            data: data,
          );
          _emitEvent(ServiceWorkerIsolateEvent(
            type: ServiceWorkerIsolateEventType.clientMessage,
            data: data,
            clientId: clientId,
          ));
          if (!_clientMessageController.isClosed) {
            _clientMessageController.add(message);
          }
          onClientMessage?.call(message);
          final client = _clients[clientId];
          if (client?.onMessage != null) {
            try {
              client!.onMessage!(data, from: _resolvedScope);
            } catch (_) {}
          }
        }
        break;
      case 'error':
        final error =
            response.error ?? const WorkerError(message: 'Service Worker error');
        _emitError(error);
        break;
      case 'stateChange':
        final payload = response.payload;
        if (payload is Map && payload['state'] is String) {
          final parsed = ServiceWorkerState.values
              .where((s) => s.wireName == payload['state'])
              .firstOrNull;
          if (parsed != null) _setState(parsed);
        }
        break;
      case 'close':
        final reason = response.payload is Map
            ? (response.payload as Map)['reason']?.toString()
            : null;
        _handleRemoteClose(reason ?? 'closed');
        break;
      case 'message':
        _emitEvent(ServiceWorkerIsolateEvent(
          type: ServiceWorkerIsolateEventType.message,
          data: response.payload,
        ));
        break;
      default:
        if (!response.ok) {
          _emitError(response.error ??
              WorkerError(
                  message: 'Service Worker response error (${response.type})'));
        }
        break;
    }
  }

  void _handleRemoteClose(String reason) {
    if (_closeEmitted) return;
    _closed = true;
    _emitClose(reason);
    _setState(ServiceWorkerState.redundant);
    _completePendingWithError(
      ServiceWorkerIsolateException('Service Worker closed ($reason)',
          code: 'CLOSED'),
    );
    _forceKillTimer?.cancel();
    _forceKillTimer = Timer(options.shutdownGrace * 4, () {
      _killIsolate();
      if (!_doneCompleter.isCompleted) _finalizeExit(reason);
    });
  }

  void _onIsolateError(Object? raw) {
    if (_isFallback) return;
    String message = 'Service Worker isolate error';
    String? stack;
    if (raw is List && raw.isNotEmpty) {
      message = '${raw[0]}';
      if (raw.length > 1) stack = '${raw[1]}';
    }
    final error =
        WorkerError(name: 'IsolateError', message: message, stack: stack);
    if (!_startCompleter.isCompleted) {
      _completeStartError(ServiceWorkerIsolateException(message,
          code: 'ISOLATE_ERROR'));
    }
    _emitError(error);
  }

  void _onIsolateExit(Object? _) {
    if (_isFallback) return;
    _cancelTimers();
    final wasClosed = _closeEmitted;
    if (!_startCompleter.isCompleted) {
      _completeStartError(const ServiceWorkerIsolateException(
        'Service Worker isolate exited before ready',
        code: 'ISOLATE_EXITED',
      ));
    }
    _completePendingWithError(const ServiceWorkerIsolateException(
      'Service Worker isolate exited',
      code: 'ISOLATE_EXITED',
    ));
    if (!wasClosed) {
      _emitClose('exited');
      _setState(ServiceWorkerState.redundant);
    }
    _finalizeExit('exited');
  }

  void _finalizeExit(String reason) {
    _cancelTimers();
    try {
      _hostPort?.close();
    } catch (_) {}
    try {
      _isolateExitPort?.close();
    } catch (_) {}
    try {
      _isolateErrorPort?.close();
    } catch (_) {}
    _hostPort = null;
    _isolateExitPort = null;
    _isolateErrorPort = null;
    _commandPort = null;
    _isolate = null;
    _closed = true;
    _closeEmitted = true;
    if (!_startCompleter.isCompleted) {
      _completeStartError(ServiceWorkerIsolateException(
        'Service Worker host closed ($reason)',
        code: 'CLOSED',
      ));
    }
    _completePendingWithError(ServiceWorkerIsolateException(
      'Service Worker host closed ($reason)',
      code: 'CLOSED',
    ));
    if (!_doneCompleter.isCompleted) _doneCompleter.complete();
    scheduleMicrotask(() {
      if (!_eventController.isClosed) _eventController.close();
      if (!_errorController.isClosed) _errorController.close();
      if (!_clientMessageController.isClosed) {
        _clientMessageController.close();
      }
    });
  }

  void _enterFallback(String reason) {
    if (_fallbackEntered) return;
    _fallbackEntered = true;
    _isFallback = true;
    _startupTimer?.cancel();
    _startupTimer = null;
    _killIsolate();
    try {
      _hostPort?.close();
    } catch (_) {}
    try {
      _isolateExitPort?.close();
    } catch (_) {}
    try {
      _isolateErrorPort?.close();
    } catch (_) {}
    _hostPort = null;
    _isolateExitPort = null;
    _isolateErrorPort = null;
    _commandPort = null;
    _isolate = null;
    _queuedFrames.clear();
    _closed = false;
    if (!_startCompleter.isCompleted) _startCompleter.complete();
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.fallback,
      data: <String, Object?>{'reason': reason},
      reason: reason,
    ));
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.ready,
      data: <String, Object?>{
        'url': _resolvedUrl ?? scriptUrl,
        'scope': _resolvedScope ?? scope,
        'name': options.name,
        'fallback': true,
      },
    ));
  }

  // -------------------------------------------------------------------------
  // Requests / internals
  // -------------------------------------------------------------------------

  Future<WorkerResponse> _sendRequest(
    String type, {
    Object? payload,
    Duration? timeout,
  }) {
    if (_disposed) {
      return Future<WorkerResponse>.error(
          StateError('Service Worker host has been disposed'));
    }
    if (!_started) {
      return Future<WorkerResponse>.error(
          StateError('Service Worker has not been started'));
    }
    if (_isFallback) {
      return Future<WorkerResponse>.error(
          const ServiceWorkerIsolateException(
              'Service Worker is running in offline fallback mode',
              code: 'OFFLINE_FALLBACK'));
    }
    if (_closed || _commandPort == null) {
      return Future<WorkerResponse>.error(
          StateError('Service Worker has been terminated'));
    }
    if (_pendingRequests.length >= options.maxQueuedRequests) {
      _metrics.dropped++;
      return Future<WorkerResponse>.error(
        const ServiceWorkerIsolateException(
          'Service Worker request queue limit exceeded',
          code: 'QUEUE_LIMITED',
        ),
      );
    }
    final id = _nextRequestId++;
    final request = WorkerRequest(id: id, type: type, payload: payload);
    final frame = encodeWorkerRequestTransportFrame(request,
        maxFrameBytes: options.maxMessageBytes);
    final completer = Completer<WorkerResponse>();
    _pendingRequests[id] = completer;
    _commandPort!.send(frame);
    _metrics.messagesOut++;
    _metrics.framesOut++;
    _metrics.batches++;
    _metrics.rounds++;
    if (type == 'fetch') _metrics.fetchRequests++;
    _metrics.bytesOut += estimateWorkerTransportFrameBytes(frame);
    final binary = frame['binary'];
    if (binary is num) _metrics.binaryPayloads += binary.toInt();
    final limit = timeout ?? options.lifecycleTimeout;
    Timer? timer;
    timer = Timer(limit, () {
      final pending = _pendingRequests.remove(id);
      if (pending != null && !pending.isCompleted) {
        pending.completeError(ServiceWorkerIsolateException(
          'Service Worker request "$type" timed out after $limit',
          code: 'RPC_TIMEOUT',
        ));
      }
    });
    return completer.future.whenComplete(() {
      timer?.cancel();
      _pendingRequests.remove(id);
    });
  }

  Future<Object?> _rpcPayload(
    String type, {
    Object? payload,
    Duration? timeout,
  }) async {
    final response = await _sendRequest(type, payload: payload, timeout: timeout);
    if (!response.ok) {
      final error =
          response.error ?? WorkerError(message: 'Service Worker $type failed');
      _emitError(error);
      throw ServiceWorkerIsolateException(
        error.message,
        code: error.code,
        cause: error,
      );
    }
    return response.payload;
  }

  void _syncClients() {
    if (_isFallback || !_started || _closed || _disposed) return;
    final port = _commandPort;
    if (port == null) return;
    final list = <Map<String, Object?>>[
      for (final client in _clients.values)
        <String, Object?>{'id': client.id, 'url': client.url},
    ];
    try {
      final id = _nextRequestId++;
      final request = WorkerRequest(id: id, type: 'setClients', payload: list);
      final frame = encodeWorkerRequestTransportFrame(request,
          maxFrameBytes: options.maxMessageBytes);
      port.send(frame);
      _metrics.framesOut++;
      _metrics.bytesOut += estimateWorkerTransportFrameBytes(frame);
    } catch (_) {}
  }

  void _completeStartError(Object error) {
    if (!_startCompleter.isCompleted) {
      _startCompleter.completeError(error);
    }
  }

  void _completePendingWithError(Object error) {
    final pending = List<Completer<WorkerResponse>>.of(_pendingRequests.values);
    _pendingRequests.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  void _cancelTimers() {
    _startupTimer?.cancel();
    _startupTimer = null;
    _forceKillTimer?.cancel();
    _forceKillTimer = null;
    _idlePumpTimer?.cancel();
    _idlePumpTimer = null;
  }

  void _killIsolate() {
    final isolate = _isolate;
    if (isolate != null) {
      try {
        isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
    }
  }

  void _setState(ServiceWorkerState state) {
    if (_state == state) return;
    _state = state;
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.stateChange,
      state: state,
    ));
  }

  void _emitError(WorkerError error) {
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.error,
      error: error,
    ));
    if (!_errorController.isClosed) _errorController.add(error);
    onError?.call(error);
  }

  void _emitClose(String reason) {
    if (_closeEmitted) return;
    _closeEmitted = true;
    _emitEvent(ServiceWorkerIsolateEvent(
      type: ServiceWorkerIsolateEventType.close,
      reason: reason,
    ));
    onClose?.call(reason);
  }

  void _emitEvent(ServiceWorkerIsolateEvent event) {
    _eventHistory.add(event);
    if (_eventHistory.length > 256) {
      _eventHistory.removeRange(0, _eventHistory.length - 256);
    }
    if (!_eventController.isClosed) _eventController.add(event);
    onEvent?.call(event);
  }

  ServiceWorkerFetchResponse _fallbackResponse(String url) {
    return ServiceWorkerFetchResponse(
      status: options.offlineFallbackStatus,
      statusText: options.offlineFallbackStatusText,
      headers: options.offlineFallbackHeaders,
      body: options.offlineFallbackBody,
      url: url,
    );
  }

  ServiceWorkerFetchResponse _responseFromMap(Map<String, dynamic> map) {
    final headers = <String, String>{};
    final rawHeaders = map['headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        headers['${entry.key}'.toLowerCase()] = '${entry.value}';
      }
    }
    final body = '${map['body'] ?? ''}';
    Uint8List? bytes;
    final b64 = map['bodyBase64'];
    if (b64 is Uint8List) {
      bytes = b64;
    } else if (b64 is List<int>) {
      bytes = Uint8List.fromList(b64);
    } else if (b64 is String && b64.isNotEmpty) {
      try {
        bytes = Uint8List.fromList(base64Decode(b64));
      } catch (_) {}
    }
    final statusRaw = map['status'];
    final status = statusRaw is num ? statusRaw.toInt() : 200;
    return ServiceWorkerFetchResponse(
      status: status,
      statusText: '${map['statusText'] ?? ''}',
      headers: headers,
      body: body,
      bodyBytes: bytes,
      url: map['url']?.toString(),
    );
  }

  void _ensureStartedAndOpen() {
    if (_disposed) {
      throw StateError('Service Worker host has been disposed');
    }
    if (!_started) {
      throw StateError('Service Worker has not been started');
    }
    if (_closed) {
      throw StateError('Service Worker has been terminated');
    }
  }
}

/// [ServiceWorkerRuntime] implementation that executes the worker in a
/// separate isolate via [ServiceWorkerIsolateHost].
class ServiceWorkerIsolateRuntime
    implements ServiceWorkerRuntime, ServiceWorkerClientMessageSink {
  final ServiceWorkerIsolateOptions options;
  final Future<String?> Function(String url)? scriptLoader;
  final Map<String, String> importScripts;

  ServiceWorkerIsolateHost? _host;
  StreamSubscription<ServiceWorkerIsolateEvent>? _eventSubscription;
  StreamSubscription<ServiceWorkerIsolateClientMessage>? _clientSubscription;
  void Function(String clientId, Object? data)? _clientMessageSink;
  ServiceWorkerInstallEvent? _activeInstallEvent;
  ServiceWorkerMessageEvent? _activeMessageEvent;

  ServiceWorkerIsolateRuntime({
    this.options = const ServiceWorkerIsolateOptions(),
    this.scriptLoader,
    this.importScripts = const <String, String>{},
  });

  /// Underlying isolate host (available after [initialize]).
  ServiceWorkerIsolateHost? get host => _host;

  @override
  void setServiceWorkerClientMessageSink(
      void Function(String clientId, Object? data) sink) {
    _clientMessageSink = sink;
  }

  @override
  Future<void> initialize(ServiceWorkerRuntimeConfig config) async {
    await dispose();
    final host = ServiceWorkerIsolateHost(
      scriptUrl: config.scriptUrl,
      scope: config.scope,
      source: config.source,
      scriptLoader: scriptLoader,
      importScripts: importScripts,
      options: options.copyWith(baseUrl: options.baseUrl ?? config.scriptUrl),
    );
    _host = host;
    _eventSubscription = host.events.listen((event) {
      if (event.type == ServiceWorkerIsolateEventType.skipWaiting) {
        final installEvent = _activeInstallEvent;
        if (installEvent != null) {
          try {
            installEvent.skipWaiting();
          } catch (_) {}
        }
      }
    });
    _clientSubscription = host.clientMessages.listen((message) {
      final sink = _clientMessageSink;
      if (sink != null) {
        sink(message.clientId, message.data);
        return;
      }
      final active = _activeMessageEvent;
      if (active != null && active.source?.id == message.clientId) {
        active.reply(message.data);
      }
    });
    try {
      await host.start();
    } catch (_) {
      await host.dispose();
      _host = null;
      await _eventSubscription?.cancel();
      await _clientSubscription?.cancel();
      _eventSubscription = null;
      _clientSubscription = null;
      rethrow;
    }
  }

  @override
  Future<void> dispatchInstall(ServiceWorkerInstallEvent event) async {
    final host = _requireHost();
    _activeInstallEvent = event;
    try {
      final result = await host.install();
      if (result.skipWaiting) {
        try {
          event.skipWaiting();
        } catch (_) {}
      }
    } finally {
      _activeInstallEvent = null;
    }
  }

  @override
  Future<void> dispatchActivate(ServiceWorkerActivateEvent event) async {
    await _requireHost().activate();
  }

  @override
  Future<ServiceWorkerFetchResponse?> dispatchFetch(
      ServiceWorkerFetchEvent event) async {
    final host = _requireHost();
    final request = event.request;
    try {
      final response = await host.fetch(
        request.url,
        method: request.method,
        mode: request.mode,
        headers: request.headers,
        body: request.body,
        clientId: request.clientId,
      );
      if (response != null) {
        try {
          event.respondWith(response);
        } on StateError {
          // A runtime must not call respondWith twice.
        }
      }
      return response;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> dispatchMessage(ServiceWorkerMessageEvent event) async {
    final host = _requireHost();
    _activeMessageEvent = event;
    try {
      final ok = await host.sendMessage(
        event.data,
        clientId: event.source?.id,
        clientUrl: event.source?.url,
      );
      if (!ok) {
        throw const ServiceWorkerException(
            'Service Worker message handler failed or is unavailable');
      }
      await event.waitUntilDone();
    } finally {
      _activeMessageEvent = null;
    }
  }

  @override
  Future<Map<String, Object?>?> cachesSnapshot() async {
    final host = _host;
    if (host == null) return null;
    return host.cachesSnapshot();
  }

  ServiceWorkerIsolateHost _requireHost() {
    final host = _host;
    if (host == null) {
      throw const ServiceWorkerException(
          'Service Worker isolate runtime has not been initialized');
    }
    return host;
  }

  @override
  Future<void> dispose() async {
    final host = _host;
    _host = null;
    _activeInstallEvent = null;
    _activeMessageEvent = null;
    await _eventSubscription?.cancel();
    await _clientSubscription?.cancel();
    _eventSubscription = null;
    _clientSubscription = null;
    if (host != null) {
      await host.dispose();
    }
  }
}

// ---------------------------------------------------------------------------
// Isolate boot entry + runtime
// ---------------------------------------------------------------------------

class _ServiceWorkerIsolateBoot {
  final SendPort hostPort;
  final String scriptUrl;
  final String scope;
  final String source;
  final String name;
  final Map<String, String> importScripts;
  final int maxMessageBytes;
  final int fetchTimeoutMs;
  final int lifecycleTimeoutMs;
  final int maxFetchResponseBytes;
  final bool enableFetch;
  final String userAgent;
  final bool forceOfflineFallback;
  final int maxBatchFrames;

  const _ServiceWorkerIsolateBoot({
    required this.hostPort,
    required this.scriptUrl,
    required this.scope,
    required this.source,
    required this.name,
    required this.importScripts,
    required this.maxMessageBytes,
    required this.fetchTimeoutMs,
    required this.lifecycleTimeoutMs,
    required this.maxFetchResponseBytes,
    required this.enableFetch,
    required this.userAgent,
    required this.forceOfflineFallback,
    this.maxBatchFrames = 128,
  });
}

void _serviceWorkerIsolateEntry(_ServiceWorkerIsolateBoot boot) async {
  final commandPort = ReceivePort();
  if (boot.forceOfflineFallback) {
    final err = WorkerError(
      name: 'EngineUnavailableError',
      message: 'Forced offline fallback mode',
      code: 'ENGINE_UNAVAILABLE',
    );
    boot.hostPort.send(WorkerHandshake(
      ready: WorkerResponse.failure(0, 'error', err),
    ).toWire());
    commandPort.close();
    return;
  }
  BrowserEngine? engine;
  final engineWatch = Stopwatch()..start();
  try {
    engine = BrowserEngine.open();
  } catch (e, st) {
    final err = WorkerError(
      name: 'EngineUnavailableError',
      message: '$e',
      stack: st.toString(),
      code: 'ENGINE_UNAVAILABLE',
    );
    boot.hostPort.send(WorkerHandshake(
      ready: WorkerResponse.failure(0, 'error', err),
    ).toWire());
    commandPort.close();
    return;
  }
  engineWatch.stop();

  final runtime = _ServiceWorkerIsolateRuntime(
    boot: boot,
    engine: engine,
    commandPort: commandPort,
    baseInitMs: engineWatch.elapsedMicroseconds / 1000.0,
  );
  commandPort.listen(runtime.handleCommand);

  try {
    await runtime.initialize();
  } catch (e, st) {
    final err = WorkerError.fromObject(e, st);
    if (!runtime.handshakeSent) {
      boot.hostPort.send(WorkerHandshake(
        ready: WorkerResponse.failure(0, 'error', err),
      ).toWire());
    } else {
      runtime.sendError(err);
      runtime.sendClose('fatal');
    }
    runtime.dispose();
  }
}

class _ServiceWorkerIsolateRuntime {
  final _ServiceWorkerIsolateBoot boot;
  final BrowserEngine engine;
  final ReceivePort commandPort;
  final double _baseInitMs;
  SendPort get hostPort => boot.hostPort;

  HttpClient? _httpClient;
  Timer? _idlePumpTimer;
  Future<void> _commandQueue = Future<void>.value();
  bool _commandInFlight = false;
  bool _flushBusy = false;
  bool _disposed = false;
  bool _closedByJs = false;
  bool _closeSent = false;
  bool _handshakeSent = false;
  double initMs = 0;
  int rounds = 0;

  bool get handshakeSent => _handshakeSent;

  _ServiceWorkerIsolateRuntime({
    required this.boot,
    required this.engine,
    required this.commandPort,
    double baseInitMs = 0,
  }) : _baseInitMs = baseInitMs;

  Future<void> initialize() async {
    final initWatch = Stopwatch()..start();
    engine.setUrl(boot.scriptUrl);
    engine.loadHtml('<!doctype html><html><head></head><body></body></html>');
    final preludeOut = engine.jsEval(_serviceWorkerPrelude);
    if (preludeOut.startsWith('Error:')) {
      throw StateError('Service Worker prelude failed: $preludeOut');
    }
    final preludeErr = engine.jsLastError();
    if (preludeErr.isNotEmpty) {
      throw StateError('Service Worker prelude failed: $preludeErr');
    }

    var scriptOk = true;
    String? scriptError;
    final urlJson = jsonEncode(boot.scriptUrl);
    final scopeJson = jsonEncode(boot.scope);
    final importsJson = jsonEncode(boot.importScripts);
    final sourceJson = jsonEncode(boot.source);
    final bootOut = engine.jsEval(
      '(function(){var r=__rbSwSetEnv($urlJson, $scopeJson, $importsJson);'
      'if(r!=="ok") return "Error: Service Worker environment setup failed: "+r;'
      'return __rbSwBootScript($sourceJson);})()',
    );
    if (bootOut.startsWith('Error: Service Worker environment setup failed')) {
      throw StateError('Service Worker environment setup failed: $bootOut');
    }
    if (bootOut.startsWith('Error:')) {
      scriptOk = false;
      scriptError = bootOut;
    } else {
      try {
        final decoded = jsonDecode(bootOut);
        if (decoded is Map && decoded['ok'] == false) {
          scriptOk = false;
          scriptError = decoded['error'] is Map
              ? '${(decoded['error'] as Map)['message'] ?? 'script error'}'
              : '${decoded['error'] ?? 'script error'}';
        }
      } catch (_) {}
    }
    initWatch.stop();
    initMs = _baseInitMs + initWatch.elapsedMicroseconds / 1000.0;

    _handshakeSent = true;
    hostPort.send(WorkerHandshake(
      commandPort: commandPort.sendPort,
      ready: WorkerResponse.success(
        0,
        'ready',
        payload: <String, Object?>{
          'scriptOk': scriptOk,
          'scriptError': scriptError,
          'url': boot.scriptUrl,
          'scope': boot.scope,
          'name': boot.name,
          'initMs': initMs,
        },
      ),
    ).toWire());

    _flushOutbox();
    if (_closedByJs) {
      _shutdownFromClose();
      return;
    }
    _scheduleIdlePump();
  }

  void handleCommand(Object? raw) {
    if (_disposed) return;
    try {
      if (isWorkerBatchFrame(raw)) {
        for (final frame in decodeWorkerBatchFrames(raw)) {
          _enqueueCommand(frame);
        }
      } else {
        _enqueueCommand(raw);
      }
    } catch (e, st) {
      sendError(WorkerError.fromObject(e, st));
    }
  }

  void _enqueueCommand(Object? raw) {
    if (_disposed) return;
    WorkerRequest request;
    try {
      if (isWorkerTransportFrame(raw)) {
        request = decodeWorkerRequestTransport(raw,
                maxFrameBytes: boot.maxMessageBytes)
            .decode(inPlace: true);
      } else {
        request = decodeWorkerRequestFrame(raw,
            maxFrameBytes: boot.maxMessageBytes);
      }
    } catch (e, st) {
      sendError(WorkerError.fromObject(e, st));
      return;
    }
    _commandQueue = _commandQueue.then((_) => _dispatchCommand(request));
    _commandQueue = _commandQueue.catchError((Object e, StackTrace st) {
      sendError(WorkerError.fromObject(e, st));
    });
  }

  Future<void> _dispatchCommand(WorkerRequest request) async {
    if (_disposed) return;
    _commandInFlight = true;
    _idlePumpTimer?.cancel();
    _idlePumpTimer = null;
    try {
      switch (request.type) {
        case 'ping':
          _send(WorkerResponse.success(request.id, 'pong'));
          break;
        case 'install':
          await _handleLifecycle(request, 'install');
          break;
        case 'activate':
          await _handleLifecycle(request, 'activate');
          break;
        case 'fetch':
          await _handleFetch(request);
          break;
        case 'message':
          await _handleMessage(request);
          break;
        case 'setClients':
          _handleSetClients(request);
          break;
        case 'caches':
          _handleCaches(request);
          break;
        case 'terminate':
        case 'shutdown':
        case 'close':
          _send(WorkerResponse.success(request.id, request.type));
          _shutdownFromClose();
          return;
        default:
          _send(WorkerResponse.failure(
            request.id,
            'error',
            WorkerError(
              name: 'WorkerProtocolError',
              message: 'Unknown Service Worker request type "${request.type}"',
            ),
          ));
          break;
      }
    } finally {
      _commandInFlight = false;
      if (!_disposed && !_closedByJs) _scheduleIdlePump();
    }
  }

  Future<Map<String, Object?>> _handleLifecycle(
      WorkerRequest request, String kind) async {
    final state = await _dispatchWithPump(
        '__rbSwDispatchLifecycleFull(${jsonEncode(kind)})');
    if (_closedByJs) {
      _shutdownFromClose();
      return state;
    }
    final error = state['error'];
    if (error is Map) {
      _send(WorkerResponse.failure(
        request.id,
        kind,
        WorkerError.fromJson(Map<String, dynamic>.from(error)),
      ));
      return state;
    }
    if (state['timedOut'] == true) {
      _send(WorkerResponse.failure(
        request.id,
        kind,
        WorkerError(
          name: 'TimeoutException',
          message:
              'Service Worker $kind event timed out after ${boot.lifecycleTimeoutMs}ms',
          code: 'EVENT_TIMEOUT',
        ),
      ));
      return state;
    }
    _send(WorkerResponse.success(
      request.id,
      kind,
      payload: <String, Object?>{
        'skipWaiting': state['skipWaiting'] == true,
        'claimed': state['claimed'] == true,
      },
    ));
    return state;
  }

  Future<Map<String, Object?>> _handleFetch(WorkerRequest request) async {
    final payload = request.payload is Map
        ? Map<String, Object?>.from(request.payload as Map)
        : const <String, Object?>{};
    final height = <String, Object?>{
      'url': '${payload['url'] ?? ''}',
      'method': '${payload['method'] ?? 'GET'}',
      'mode': '${payload['mode'] ?? 'navigate'}',
      'headers': payload['headers'] is Map
          ? <String, String>{
              for (final entry in (payload['headers'] as Map).entries)
                '${entry.key}': '${entry.value}',
            }
          : const <String, String>{},
      'body': payload['body'],
      'clientId': payload['clientId'],
      'clientUrl': payload['clientUrl'],
    };
    final infoJson = jsonEncode(height);
    final state = await _dispatchWithPump(
        '__rbSwDispatchFetchFull($infoJson)');
    if (_closedByJs) {
      _send(WorkerResponse.success(
        request.id,
        'fetch',
        payload: <String, Object?>{'intercepted': false},
      ));
      _shutdownFromClose();
      return state;
    }
    final error = state['error'];
    if (error is Map || state['timedOut'] == true) {
      final errorMap = error is Map
          ? Map<String, Object?>.from(error)
          : <String, Object?>{
              'name': 'TimeoutException',
              'message':
                  'Service Worker fetch event timed out after ${boot.lifecycleTimeoutMs}ms',
              'code': 'EVENT_TIMEOUT',
            };
      _send(WorkerResponse.success(
        request.id,
        'fetch',
        payload: <String, Object?>{
          'intercepted': false,
          'error': errorMap,
        },
      ));
      return state;
    }
    final response = state['response'];
    if (state['responded'] == true && response is Map) {
      final responseMap = Map<String, Object?>.from(response);
      final b64 = responseMap['bodyBase64'];
      if (b64 is String && b64.isNotEmpty) {
        try {
          responseMap['bodyBase64'] = base64Decode(b64);
        } catch (_) {}
      }
      _send(WorkerResponse.success(
        request.id,
        'fetch',
        payload: <String, Object?>{
          'intercepted': true,
          'response': responseMap,
        },
      ));
      return state;
    }
    _send(WorkerResponse.success(
      request.id,
      'fetch',
      payload: <String, Object?>{'intercepted': false},
    ));
    return state;
  }

  Future<Map<String, Object?>> _handleMessage(WorkerRequest request) async {
    final payload = request.payload is Map
        ? Map<String, Object?>.from(request.payload as Map)
        : const <String, Object?>{};
    final info = <String, Object?>{
      'data': encodeWorkerValue(payload['data']),
      'clientId': payload['clientId'],
      'clientUrl': payload['clientUrl'],
    };
    final infoJson = jsonEncode(info);
    final state = await _dispatchWithPump(
        '__rbSwDispatchMessageFull($infoJson)');
    if (_closedByJs) {
      _shutdownFromClose();
      return state;
    }
    final error = state['error'];
    if (error is Map) {
      _send(WorkerResponse.failure(
        request.id,
        'message',
        WorkerError.fromJson(Map<String, dynamic>.from(error)),
      ));
      return state;
    }
    if (state['timedOut'] == true) {
      _send(WorkerResponse.failure(
        request.id,
        'message',
        WorkerError(
          name: 'TimeoutException',
          message:
              'Service Worker message event timed out after ${boot.lifecycleTimeoutMs}ms',
          code: 'EVENT_TIMEOUT',
        ),
      ));
      return state;
    }
    _send(WorkerResponse.success(request.id, 'message'));
    return state;
  }

  void _handleSetClients(WorkerRequest request) {
    final rawList = request.payload is List
        ? (request.payload as List)
            .whereType<Map>()
            .map((m) => <String, Object?>{
                  'id': '${m['id'] ?? ''}',
                  'url': '${m['url'] ?? ''}',
                })
            .toList()
        : const <Map<String, Object?>>[];
    final encoded = jsonEncode(rawList);
    engine.jsEval('__rbSwSetClients(${jsonEncode(encoded)})');
    _send(WorkerResponse.success(request.id, 'setClients'));
  }

  void _handleCaches(WorkerRequest request) {
    Map<String, Object?>? caches;
    try {
      final decoded = jsonDecode(engine.webStorageJson());
      if (decoded is Map && decoded['caches'] is Map) {
        caches = Map<String, Object?>.from(decoded['caches'] as Map);
      }
    } catch (_) {}
    _send(WorkerResponse.success(
      request.id,
      'caches',
      payload: <String, Object?>{'caches': caches},
    ));
  }

  void _sendHostFrames(List<Map<String, Object?>> frames) {
    if (_disposed || frames.isEmpty) return;
    final maxBatch = boot.maxBatchFrames > 0 ? boot.maxBatchFrames : 1;
    var offset = 0;
    while (offset < frames.length) {
      final end =
          (offset + maxBatch < frames.length) ? offset + maxBatch : frames.length;
      final chunk = frames.sublist(offset, end);
      try {
        if (chunk.length == 1) {
          hostPort.send(chunk.first);
        } else {
          hostPort.send(makeWorkerBatchFrame(chunk));
        }
      } catch (_) {}
      offset = end;
    }
  }

  void _processOutboxMap(Object? outbox) {
    if (outbox is! Map) return;
    final frames = <Map<String, Object?>>[];
    final events = outbox['events'];
    if (events is List) {
      for (final event in events) {
        if (event is! Map) continue;
        final type = '${event['type'] ?? ''}';
        if (type != 'skipWaiting' &&
            type != 'clientsClaim' &&
            type != 'clientMessage') {
          continue;
        }
        try {
          final transportPayload = jsonValueToWorkerTransport(event);
          frames.add(encodeWorkerResponseTransportRaw(
            id: 0,
            type: type,
            payload: transportPayload,
            payloadIsTransport: true,
            maxFrameBytes: boot.maxMessageBytes,
          ));
        } on WorkerMessageTooLargeException catch (e) {
          frames.add(encodeWorkerResponseTransportRaw(
            id: 0,
            type: 'error',
            error: WorkerError(
              name: 'WorkerMessageTooLargeException',
              message: e.message,
            ),
            maxFrameBytes: boot.maxMessageBytes,
          ));
        } catch (e, st) {
          frames.add(encodeWorkerResponseTransportRaw(
            id: 0,
            type: 'error',
            error: WorkerError.fromObject(e, st),
            maxFrameBytes: boot.maxMessageBytes,
          ));
        }
      }
    }
    final errors = outbox['errors'];
    if (errors is List) {
      for (final err in errors) {
        final workerError = err is Map
            ? WorkerError.fromJson(Map<String, dynamic>.from(err))
            : WorkerError(message: '$err');
        frames.add(encodeWorkerResponseTransportRaw(
          id: 0,
          type: 'error',
          error: workerError,
          maxFrameBytes: boot.maxMessageBytes,
        ));
      }
    }
    if (frames.isNotEmpty) _sendHostFrames(frames);
    if (outbox['closed'] == true) {
      _closedByJs = true;
    }
  }

  Map<String, Object?> _evalDispatchBundle(String code) {
    String raw;
    try {
      raw = engine.jsEval(code);
      rounds++;
    } catch (e) {
      return <String, Object?>{
        'done': true,
        'error': <String, Object?>{
          'name': 'ServiceWorkerScriptError',
          'message': '$e',
        },
      };
    }
    if (raw.startsWith('Error:')) {
      return <String, Object?>{
        'done': true,
        'error': <String, Object?>{
          'name': 'ServiceWorkerScriptError',
          'message': raw,
        },
      };
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        if (decoded.containsKey('outbox')) {
          _processOutboxMap(decoded['outbox']);
        }
        final stateRaw = decoded['state'];
        if (stateRaw is Map) {
          return Map<String, Object?>.from(stateRaw);
        }
        if (decoded.containsKey('done')) {
          return Map<String, Object?>.from(decoded);
        }
      }
    } catch (_) {}
    return <String, Object?>{'done': true};
  }

  Future<Map<String, Object?>> _dispatchWithPump(String firstCode) async {
    var state = _evalDispatchBundle(firstCode);
    final watch = Stopwatch()..start();
    final timeoutMs = boot.lifecycleTimeoutMs;
    var idleWaitMs = 1;
    var iterations = 0;
    while (!_disposed) {
      if (state['done'] == true) return state;
      if (_closedByJs) return state;
      final error = state['error'];
      if (error is Map && state['pending'] == 0 && state['responseResolved'] != false) {
        return state;
      }
      if (watch.elapsedMilliseconds >= timeoutMs) {
        _markDispatchTimeout();
        state = _evalDispatchBundle('__rbSwDispatchPollFull()');
        return state;
      }
      _runDueTimers();
      rounds++;
      final requests = _drainRequests();
      rounds++;
      if (requests.isNotEmpty) {
        for (final req in requests) {
          if (_disposed || _closedByJs) break;
          await _performRequest(req);
          _flushOutbox();
        }
        state = _evalDispatchBundle('__rbSwDispatchPollFull()');
        idleWaitMs = 1;
        iterations++;
        continue;
      }
      state = _evalDispatchBundle('__rbSwDispatchPollFull()');
      if (state['done'] == true) return state;
      if (_closedByJs) return state;
      final error2 = state['error'];
      if (error2 is Map && state['pending'] == 0 && state['responseResolved'] != false) {
        return state;
      }
      double nextMs = -1;
      try {
        nextMs = engine.jsNextTimerMs();
      } catch (_) {}
      var waitMs = idleWaitMs;
      if (nextMs.isFinite && nextMs >= 0) {
        final n = nextMs.ceil();
        waitMs = n < 1 ? 1 : (n > 50 ? 50 : n);
      } else {
        waitMs = idleWaitMs;
        idleWaitMs = idleWaitMs < 10 ? idleWaitMs * 2 : 10;
      }
      final remaining = timeoutMs - watch.elapsedMilliseconds;
      if (remaining <= 0) continue;
      if (waitMs > remaining) waitMs = remaining;
      if (waitMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: waitMs));
      }
      iterations++;
      if (iterations > 100000) return state;
    }
    return state;
  }

  void _markDispatchTimeout() {
    try {
      engine.jsEval(
        '__rbSwTimeoutDispatch(${jsonEncode(boot.lifecycleTimeoutMs)})',
      );
      rounds++;
    } catch (_) {}
  }

  void _flushOutbox() {
    if (_disposed || _flushBusy) return;
    _flushBusy = true;
    try {
      String raw;
      try {
        raw = engine.jsEval('__rbSwTakeOutbox()');
        rounds++;
      } catch (_) {
        return;
      }
      if (raw.isEmpty || raw.startsWith('Error:')) return;
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } catch (_) {
        return;
      }
      if (decoded is Map) _processOutboxMap(decoded);
    } finally {
      _flushBusy = false;
    }
  }

  void _runDueTimers() {
    if (_disposed || _closedByJs) return;
    try {
      engine.jsRunTimers();
    } catch (_) {}
  }

  List<Map<String, dynamic>> _drainRequests() {
    if (_disposed || _closedByJs) return const <Map<String, dynamic>>[];
    final out = <Map<String, dynamic>>[];
    String raw;
    try {
      raw = engine.jsDrainRequests();
    } catch (_) {
      return out;
    }
    if (raw.isEmpty) return out;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map) out.add(Map<String, dynamic>.from(item));
        }
      }
    } catch (_) {}
    return out;
  }

  Future<void> _performRequest(Map<String, dynamic> item) async {
    final id = (item['id'] as num?)?.toInt();
    if (id == null) return;
    if (!boot.enableFetch) {
      _resolveRequest(id, 0, '', 'fetch disabled in Service Worker');
      return;
    }
    final rawUrl = '${item['url'] ?? ''}';
    final method = '${item['method'] ?? 'GET'}'.toUpperCase();
    final body = '${item['body'] ?? ''}';
    final headersRaw = item['headers'];
    final headers = <String, String>{};
    if (headersRaw is Map) {
      for (final entry in headersRaw.entries) {
        headers['${entry.key}'] = '${entry.value}';
      }
    }
    final resolvedUrl = _resolveUrl(rawUrl, boot.scriptUrl);
    try {
      final uri = Uri.parse(resolvedUrl);
      if (uri.scheme != 'http' && uri.scheme != 'https') {
        throw StateError('Unsupported fetch URL scheme ${uri.scheme}');
      }
      final client = _httpClient ??= HttpClient()
        ..connectionTimeout =
            Duration(milliseconds: boot.fetchTimeoutMs.clamp(1, 600000));
      final request = await client
          .openUrl(method, uri)
          .timeout(Duration(milliseconds: boot.fetchTimeoutMs));
      request.followRedirects = true;
      request.headers.set(HttpHeaders.userAgentHeader, boot.userAgent);
      for (final entry in headers.entries) {
        try {
          request.headers.set(entry.key, entry.value);
        } catch (_) {}
      }
      if (body.isNotEmpty) {
        final bytes = utf8.encode(body);
        request.contentLength = bytes.length;
        request.add(bytes);
      }
      final response = await request
          .close()
          .timeout(Duration(milliseconds: boot.fetchTimeoutMs));
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(
          Duration(milliseconds: boot.fetchTimeoutMs))) {
        builder.add(chunk);
        if (builder.length > boot.maxFetchResponseBytes) {
          throw StateError(
              'Service Worker fetch response exceeds maxFetchResponseBytes');
        }
      }
      final bytes = builder.takeBytes();
      final text = utf8.decode(bytes, allowMalformed: true);
      _resolveRequest(id, response.statusCode, text);
    } catch (e) {
      _resolveRequest(id, 0, '', '${e.runtimeType}: $e');
    }
  }

  void _resolveRequest(int id, int status, String body, [String? error]) {
    if (_disposed) return;
    try {
      engine.jsResolveRequest(id, status, body, error: error);
    } catch (_) {}
  }

  void _scheduleIdlePump() {
    if (_disposed || _closedByJs || _commandInFlight) return;
    _idlePumpTimer?.cancel();
    _idlePumpTimer = null;
    double nextMs;
    try {
      nextMs = engine.jsNextTimerMs();
    } catch (_) {
      return;
    }
    if (!nextMs.isFinite || nextMs < 0) return;
    final ms = nextMs.ceil().clamp(1, 3600000);
    _idlePumpTimer = Timer(Duration(milliseconds: ms), () {
      _idlePumpTimer = null;
      if (_disposed || _closedByJs) return;
      _commandQueue = _commandQueue.then((_) async {
        if (_disposed || _closedByJs || _commandInFlight) return;
        _commandInFlight = true;
        try {
          _runDueTimers();
          _flushOutbox();
          if (_closedByJs) {
            _shutdownFromClose();
            return;
          }
          final requests = _drainRequests();
          for (final req in requests) {
            if (_disposed || _closedByJs) break;
            await _performRequest(req);
            _flushOutbox();
          }
        } finally {
          _commandInFlight = false;
          if (!_disposed && !_closedByJs) _scheduleIdlePump();
        }
      });
      _commandQueue = _commandQueue.catchError((Object e, StackTrace st) {
        sendError(WorkerError.fromObject(e, st));
      });
    });
  }

  void sendError(WorkerError error) {
    _send(WorkerResponse(id: 0, type: 'error', error: error));
  }

  void sendClose(String reason) {
    if (_closeSent) return;
    _closeSent = true;
    _send(WorkerResponse.event('close', payload: <String, Object?>{
      'reason': reason,
    }));
  }

  void _send(WorkerResponse response) {
    if (_disposed) return;
    try {
      final frame = encodeWorkerResponseTransportFrame(response,
          maxFrameBytes: boot.maxMessageBytes);
      _sendHostFrames(<Map<String, Object?>>[frame]);
    } on WorkerMessageTooLargeException catch (e) {
      final fallback = WorkerResponse(
        id: 0,
        type: 'error',
        error: WorkerError(
          name: 'WorkerMessageTooLargeException',
          message: e.message,
        ),
      );
      try {
        _sendHostFrames(<Map<String, Object?>>[
          encodeWorkerResponseTransportFrame(fallback,
              maxFrameBytes: boot.maxMessageBytes),
        ]);
      } catch (_) {}
    } catch (_) {}
  }

  void _shutdownFromClose() {
    if (_disposed) return;
    sendClose('closed');
    dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _idlePumpTimer?.cancel();
    _idlePumpTimer = null;
    try {
      _httpClient?.close(force: true);
    } catch (_) {}
    _httpClient = null;
    try {
      engine.dispose();
    } catch (_) {}
    try {
      commandPort.close();
    } catch (_) {}
  }
}

String _resolveUrl(String url, String? baseUrl) {
  final raw = url.trim();
  final uri = Uri.tryParse(raw);
  if (uri == null) return raw;
  if (uri.hasScheme) return uri.toString();
  final base = (baseUrl ?? '').trim();
  if (base.isEmpty) return raw;
  final baseUri = Uri.tryParse(base);
  if (baseUri == null) return raw;
  try {
    return baseUri.resolveUri(uri).toString();
  } catch (_) {
    return raw;
  }
}

String _defaultScope(String scriptUrl) {
  final uri = Uri.tryParse(scriptUrl);
  if (uri == null || !uri.hasScheme) return scriptUrl;
  final path = uri.path;
  final idx = path.lastIndexOf('/');
  final dir = idx >= 0 ? path.substring(0, idx + 1) : '/';
  final scoped = Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: dir,
  );
  return scoped.toString();
}

// ---------------------------------------------------------------------------
// ServiceWorkerGlobalScope prelude evaluated in the isolate's Boa realm
// ---------------------------------------------------------------------------

const String _serviceWorkerPrelude = r'''
(function(){
  var __g = globalThis;
  var __events = [];
  var __errors = [];
  var __closed = false;
  var __scriptUrl = '';
  var __scopeUrl = '';
  var __imports = Object.create(null);
  var __listeners = Object.create(null);
  var __clients = [];
  var __dispatchState = null;
  var __origFetch = (typeof fetch === 'function') ? fetch : null;
  var __origConsole = (typeof console !== 'undefined') ? console : null;
  var __origSetTimeout = (typeof setTimeout === 'function') ? setTimeout : null;
  var __origClearTimeout = (typeof clearTimeout === 'function') ? clearTimeout : null;
  var __origSetInterval = (typeof setInterval === 'function') ? setInterval : null;
  var __origClearInterval = (typeof clearInterval === 'function') ? clearInterval : null;
  var __origQueueMicrotask = (typeof queueMicrotask === 'function') ? queueMicrotask : null;

  var __b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var __b64tab = null;
  function __initB64Tab() {
    var tab = [];
    for (var i = 0; i < 256; i++) tab[i] = -1;
    for (var j = 0; j < 64; j++) tab[__b64chars.charCodeAt(j)] = j;
    __b64tab = tab;
  }
  function __b64enc(bytes) {
    if (!bytes) return '';
    var view = bytes;
    if (typeof ArrayBuffer !== 'undefined' && bytes instanceof ArrayBuffer) {
      view = new Uint8Array(bytes);
    }
    var len = view.length || 0;
    if (!len) return '';
    var chars = __b64chars;
    var out = [];
    var i = 0;
    for (; i + 2 < len; i += 3) {
      var b0 = view[i] & 255;
      var b1 = view[i + 1] & 255;
      var b2 = view[i + 2] & 255;
      out.push(chars.charAt(b0 >> 2) +
        chars.charAt(((b0 & 3) << 4) | (b1 >> 4)) +
        chars.charAt(((b1 & 15) << 2) | (b2 >> 6)) +
        chars.charAt(b2 & 63));
    }
    var rem = len - i;
    if (rem === 1) {
      var r0 = view[i] & 255;
      out.push(chars.charAt(r0 >> 2) + chars.charAt((r0 & 3) << 4) + '==');
    } else if (rem === 2) {
      var t0 = view[i] & 255;
      var t1 = view[i + 1] & 255;
      out.push(chars.charAt(t0 >> 2) +
        chars.charAt(((t0 & 3) << 4) | (t1 >> 4)) +
        chars.charAt((t1 & 15) << 2) + '=');
    }
    return out.join('');
  }
  function __b64dec(text) {
    if (!__b64tab) __initB64Tab();
    var s = String(text || '');
    var len = s.length;
    var pad = 0;
    if (len > 0 && s.charAt(len - 1) === '=') pad++;
    if (len > 1 && s.charAt(len - 2) === '=') pad++;
    var maxOut = ((len * 3) >> 2) - pad;
    if (maxOut < 0) maxOut = 0;
    var out = new Uint8Array(maxOut);
    var p = 0;
    var buf = 0;
    var bits = 0;
    for (var i = 0; i < len; i++) {
      var code = s.charCodeAt(i);
      if (code === 61) break;
      if (code > 255) continue;
      var v = __b64tab[code];
      if (v < 0) continue;
      buf = (buf << 6) | v;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        if (p < maxOut) out[p++] = (buf >> bits) & 255;
      }
    }
    if (p === maxOut) return out;
    var trimmed = new Uint8Array(p);
    for (var j = 0; j < p; j++) trimmed[j] = out[j];
    return trimmed;
  }
  function __decodeValue(value) {
    if (value === null || typeof value !== 'object') return value;
    if (Array.isArray(value)) {
      for (var i = 0; i < value.length; i++) {
        var item = value[i];
        var decoded = __decodeValue(item);
        if (decoded !== item) value[i] = decoded;
      }
      return value;
    }
    if (value.__rbBinary && typeof value.__rbBinary === 'object') {
      var b = value.__rbBinary;
      var bytes = __b64dec(b.base64 || '');
      var buf = (bytes && bytes.buffer && bytes.byteLength === bytes.length)
        ? bytes.buffer
        : (function() {
            var copy = new ArrayBuffer(bytes ? bytes.length : 0);
            var view = new Uint8Array(copy);
            if (bytes) for (var q = 0; q < bytes.length; q++) view[q] = bytes[q];
            return copy;
          })();
      var t = String(b.type || 'Uint8Array');
      if (t === 'ArrayBuffer') return buf;
      if (t === 'DataView' && typeof DataView === 'function') return new DataView(buf);
      var Ctor = __g[t];
      if (typeof Ctor === 'function') {
        try { return new Ctor(buf); } catch (_) {}
      }
      return new Uint8Array(buf);
    }
    var keys = Object.keys(value);
    for (var k = 0; k < keys.length; k++) {
      var key = keys[k];
      var child = value[key];
      var childDecoded = __decodeValue(child);
      if (childDecoded !== child) value[key] = childDecoded;
    }
    return value;
  }
  function __encodeValue(value, seen, depth) {
    if (depth > 64) throw new TypeError("Failed to execute 'postMessage': value could not be cloned");
    if (value === null) return null;
    var t = typeof value;
    if (t === 'undefined') return null;
    if (t === 'string' || t === 'boolean') return value;
    if (t === 'number') {
      if (!isFinite(value)) throw new TypeError("Failed to execute 'postMessage': value could not be cloned");
      return value;
    }
    if (t === 'bigint' || t === 'function' || t === 'symbol') {
      throw new TypeError("Failed to execute 'postMessage': value could not be cloned");
    }
    if (value && typeof value === 'object') {
      if (typeof ArrayBuffer !== 'undefined' && value instanceof ArrayBuffer) {
        return { __rbBinary: { type: 'ArrayBuffer', base64: __b64enc(new Uint8Array(value)) } };
      }
      if (typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView && ArrayBuffer.isView(value)) {
        var tag = Object.prototype.toString.call(value);
        var typeName = tag.slice(8, -1);
        if (typeof DataView !== 'undefined' && value instanceof DataView) typeName = 'DataView';
        var raw = new Uint8Array(value.buffer, value.byteOffset || 0, value.byteLength);
        return { __rbBinary: { type: typeName, base64: __b64enc(raw) } };
      }
      if (seen.indexOf(value) >= 0) {
        throw new TypeError("Failed to execute 'postMessage': value could not be cloned");
      }
      seen.push(value);
      try {
        if (Array.isArray(value)) {
          var outArr = [];
          for (var i = 0; i < value.length; i++) outArr.push(__encodeValue(value[i], seen, depth + 1));
          return outArr;
        }
        var outObj = {};
        var keys = Object.keys(value);
        for (var k = 0; k < keys.length; k++) {
          var v = value[keys[k]];
          var vt = typeof v;
          if (vt === 'undefined') continue;
          if (vt === 'function' || vt === 'symbol' || vt === 'bigint') {
            throw new TypeError("Failed to execute 'postMessage': value could not be cloned");
          }
          outObj[keys[k]] = __encodeValue(v, seen, depth + 1);
        }
        return outObj;
      } finally {
        seen.pop();
      }
    }
    throw new TypeError("Failed to execute 'postMessage': value could not be cloned");
  }
  function __cloneError(e) {
    var out = { name: 'Error', message: '', stack: '', filename: '', line: 0, column: 0, code: '' };
    try {
      if (e && typeof e === 'object') {
        out.name = String(e.name || 'Error');
        out.message = String(e.message !== undefined ? e.message : e);
        if (e.stack) out.stack = String(e.stack);
        var fn = e.fileName || e.filename || '';
        if (fn) out.filename = String(fn);
        var ln = Number(e.lineNumber || e.lineno || 0);
        if (isFinite(ln) && ln > 0) out.line = ln;
        var cn = Number(e.columnNumber || e.colno || 0);
        if (isFinite(cn) && cn > 0) out.column = cn;
        if (e.code !== undefined && e.code !== null) out.code = String(e.code);
      } else {
        out.message = String(e);
      }
    } catch (_) { out.message = 'Error'; }
    return out;
  }
  function __recordError(e) {
    try {
      if (e && typeof e === 'object' && e.__rbSwRecorded) return;
      if (e && typeof e === 'object') e.__rbSwRecorded = true;
    } catch (_) {}
    __errors.push(__cloneError(e));
    try {
      if (__origConsole && typeof __origConsole.error === 'function') {
        __origConsole.error('service worker error: ' + (e && e.message ? e.message : String(e)));
      }
    } catch (_) {}
  }
  function __resolveUrl(spec, base) {
    var s = String(spec === undefined || spec === null ? '' : spec);
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(s)) return s;
    var b = base || __scriptUrl;
    try {
      if (__g.URL) return new __g.URL(s, b).toString();
    } catch (_) {}
    if (s.indexOf('//') === 0) {
      var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)/.exec(b);
      return (m ? m[1] : 'https:') + s;
    }
    if (s.charAt(0) === '/') {
      var mm = /^([a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\/]+)/.exec(b);
      return (mm ? mm[1] : '') + s;
    }
    var clean = b.split('#')[0].split('?')[0];
    var idx = clean.lastIndexOf('/');
    return (idx >= 0 ? clean.slice(0, idx + 1) : clean + '/') + s;
  }
  function __dataUrlText(url) {
    if (url.slice(0, 5).toLowerCase() !== 'data:') return undefined;
    var comma = url.indexOf(',');
    if (comma < 0) return undefined;
    var meta = url.slice(5, comma);
    var payload = url.slice(comma + 1);
    if (/;base64/i.test(meta)) {
      var bytes = __b64dec(payload);
      if (typeof __g.__rb_utf8Decode === 'function') {
        try { return __g.__rb_utf8Decode(bytes); } catch (_) {}
      }
      var text = '';
      for (var i = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i]);
      return text;
    }
    try { return decodeURIComponent(payload); } catch (_) { return payload; }
  }
  function __makeBaseEvent(type) {
    return {
      type: String(type), target: null, currentTarget: null,
      defaultPrevented: false, cancelable: false,
      preventDefault: function() { this.defaultPrevented = true; },
      stopPropagation: function() {},
      stopImmediatePropagation: function() {}
    };
  }
  function __makeExtendableEvent(type, extra) {
    var ev = __makeBaseEvent(type);
    ev.waitUntil = function(p) { __trackWait(p); };
    if (extra) for (var k in extra) ev[k] = extra[k];
    return ev;
  }
  function __makeMessageEvent(data, origin, source) {
    var ev = null;
    try {
      if (__g.MessageEvent) {
        ev = new __g.MessageEvent('message', { data: data, origin: origin || '', lastEventId: '', ports: [], source: source || null });
      }
    } catch (_) {}
    if (!ev) ev = __makeBaseEvent('message');
    ev.type = 'message';
    ev.data = data;
    ev.origin = origin || '';
    ev.source = source || null;
    if (!ev.lastEventId) ev.lastEventId = '';
    if (!ev.ports) ev.ports = [];
    ev.waitUntil = function(p) { __trackWait(p); };
    return ev;
  }

  function __newDispatchState(type) {
    return {
      type: String(type), dispatched: false, pending: 0,
      responded: false, responsePending: false, responseResolved: true,
      response: null, error: null, skipWaiting: false, claimed: false,
      done: false, timedOut: false
    };
  }
  function __refreshDoneFor(st) {
    if (!st) return;
    var respOk = (st.type !== 'fetch') || st.responseResolved;
    st.done = !!st.dispatched && st.pending === 0 && !st.responsePending && respOk;
  }
  function __refreshDispatchDone() {
    __refreshDoneFor(__dispatchState);
  }
  function __setDispatchErrorOn(st, e) {
    if (!st) { __recordError(e); return; }
    if (!st.error) st.error = __cloneError(e);
  }
  function __setDispatchError(e) {
    if (__dispatchState) __setDispatchErrorOn(__dispatchState, e);
    else __recordError(e);
  }
  function __handleDispatchError(e) {
    if (__dispatchState) __setDispatchErrorOn(__dispatchState, e);
    else __recordError(e);
  }
  function __trackWait(p) {
    var st = __dispatchState;
    if (!st) {
      try { Promise.resolve(p).catch(function(e) { __recordError(e); }); } catch (_) {}
      return;
    }
    st.pending++;
    __refreshDoneFor(st);
    var promise;
    try { promise = Promise.resolve(p); } catch (e) {
      __setDispatchErrorOn(st, e);
      st.pending--;
      __refreshDoneFor(st);
      return;
    }
    promise.then(function() {
      st.pending--;
      __refreshDoneFor(st);
    }, function(e) {
      __setDispatchErrorOn(st, e);
      st.pending--;
      __refreshDoneFor(st);
    });
  }
  function __dispatchStateObj() {
    var st = __dispatchState;
    if (!st) {
      return { type: '', done: true, pending: 0, responded: false, responsePending: false,
        responseResolved: true, response: null, error: null, skipWaiting: false,
        claimed: false, timedOut: false };
    }
    var err = null;
    if (st.error) {
      err = {
        name: String(st.error.name || 'Error'),
        message: String(st.error.message || ''),
        stack: st.error.stack ? String(st.error.stack) : '',
        code: st.error.code ? String(st.error.code) : ''
      };
    }
    return {
      type: st.type,
      done: !!st.done,
      pending: st.pending,
      responded: !!st.responded,
      responsePending: !!st.responsePending,
      responseResolved: !!st.responseResolved,
      response: st.response,
      error: err,
      skipWaiting: !!st.skipWaiting,
      claimed: !!st.claimed,
      timedOut: !!st.timedOut
    };
  }
  function __dispatchStateJson() {
    return JSON.stringify(__dispatchStateObj());
  }
  function __takeOutboxObj() {
    var events = __events.slice();
    __events.length = 0;
    var errors = __errors.slice();
    __errors.length = 0;
    return { events: events, errors: errors, closed: __closed };
  }
  function __dispatchBundleJson() {
    return JSON.stringify({ state: __dispatchStateObj(), outbox: __takeOutboxObj() });
  }
  function __serializeResponseSync(resp, absUrl) {
    if (resp === undefined || resp === null) return { value: null };
    if (typeof resp !== 'object') return null;
    if (typeof resp.then === 'function') return null;
    if (typeof resp._body !== 'string' && !resp._bytes) return null;
    var headers = {};
    try {
      if (resp.headers) {
        if (typeof resp.headers.forEach === 'function') {
          resp.headers.forEach(function(v, k) { headers[String(k).toLowerCase()] = String(v); });
        } else if (typeof resp.headers === 'object') {
          var hk = Object.keys(resp.headers);
          for (var i = 0; i < hk.length; i++) headers[String(hk[i]).toLowerCase()] = String(resp.headers[hk[i]]);
        }
      }
    } catch (_) {}
    var bytes = null;
    try {
      if (resp._bytes && resp._bytes.length) bytes = resp._bytes;
    } catch (_) {}
    var status = resp.status !== undefined ? Number(resp.status) : 200;
    if (!isFinite(status)) status = 200;
    var out = {
      status: status,
      statusText: resp.statusText !== undefined ? String(resp.statusText) : '',
      headers: headers,
      body: typeof resp._body === 'string' ? resp._body : '',
      url: resp.url ? String(resp.url) : String(absUrl || '')
    };
    if (bytes && bytes.length) out.bodyBase64 = __b64enc(bytes);
    return { value: out };
  }
  function __serializeResponse(resp, absUrl) {
    return Promise.resolve().then(function() {
      var sync = __serializeResponseSync(resp, absUrl);
      if (sync !== null) return sync.value;
      if (resp === undefined || resp === null) return null;
      var headers = {};
      try {
        if (resp.headers) {
          if (typeof resp.headers.forEach === 'function') {
            resp.headers.forEach(function(v, k) { headers[String(k).toLowerCase()] = String(v); });
          } else if (typeof resp.headers === 'object') {
            var hk = Object.keys(resp.headers);
            for (var i = 0; i < hk.length; i++) headers[String(hk[i]).toLowerCase()] = String(resp.headers[hk[i]]);
          }
        }
      } catch (_) {}
      var bytes = null;
      try {
        if (resp._bytes && resp._bytes.length) bytes = resp._bytes;
      } catch (_) {}
      var textPromise;
      if (typeof resp._body === 'string') textPromise = Promise.resolve(resp._body);
      else if (typeof resp.text === 'function') textPromise = Promise.resolve(resp.text());
      else if (resp.body !== undefined && resp.body !== null) textPromise = Promise.resolve(String(resp.body));
      else textPromise = Promise.resolve('');
      return Promise.resolve(textPromise).then(function(body) {
        var status = resp && resp.status !== undefined ? Number(resp.status) : 200;
        if (!isFinite(status)) status = 200;
        var out = {
          status: status,
          statusText: resp && resp.statusText !== undefined ? String(resp.statusText) : '',
          headers: headers,
          body: body === undefined || body === null ? '' : String(body),
          url: resp && resp.url ? String(resp.url) : String(absUrl || '')
        };
        if (bytes && bytes.length) out.bodyBase64 = __b64enc(bytes);
        return out;
      });
    });
  }

  function __makeClient(entry) {
    return {
      id: String(entry && entry.id !== undefined ? entry.id : ''),
      url: String(entry && entry.url !== undefined ? entry.url : ''),
      frameType: 'nested',
      type: 'window',
      focused: true,
      visibilityState: 'visible',
      postMessage: function(data) {
        try {
          var encoded = __encodeValue(data, [], 0);
          if (typeof encoded === 'undefined') encoded = null;
          __events.push({
            type: 'clientMessage',
            clientId: String(entry && entry.id !== undefined ? entry.id : ''),
            data: encoded
          });
        } catch (e) { __recordError(e); }
      }
    };
  }
  function __findClient(id) {
    for (var i = 0; i < __clients.length; i++) {
      if (String(__clients[i].id) === String(id)) return __makeClient(__clients[i]);
    }
    return null;
  }

  function __SwHeaders(init) {
    this._m = {};
    var self = this;
    if (init) {
      if (Array.isArray(init)) {
        for (var i = 0; i < init.length; i++) {
          if (init[i] && init[i].length >= 2) self.append(init[i][0], init[i][1]);
        }
      } else if (typeof init.forEach === 'function' && typeof init.get === 'function') {
        init.forEach(function(v, k) { self.append(k, v); });
      } else if (typeof init === 'object') {
        var keys = Object.keys(init);
        for (var j = 0; j < keys.length; j++) self.append(keys[j], init[keys[j]]);
      }
    }
  }
  __SwHeaders.prototype.append = function(k, v) {
    var n = String(k).toLowerCase();
    this._m[n] = this._m[n] ? this._m[n] + ', ' + String(v) : String(v);
  };
  __SwHeaders.prototype.set = function(k, v) { this._m[String(k).toLowerCase()] = String(v); };
  __SwHeaders.prototype.get = function(k) {
    var v = this._m[String(k).toLowerCase()];
    return v === undefined ? null : v;
  };
  __SwHeaders.prototype.has = function(k) { return String(k).toLowerCase() in this._m; };
  __SwHeaders.prototype.delete = function(k) { delete this._m[String(k).toLowerCase()]; };
  __SwHeaders.prototype.forEach = function(fn) {
    var keys = Object.keys(this._m);
    for (var i = 0; i < keys.length; i++) fn(this._m[keys[i]], keys[i], this);
  };
  function __makeSwHeaders(init) {
    return new __SwHeaders(init || {});
  }

  var __registration = {
    scope: '',
    installing: null,
    waiting: null,
    active: null,
    onupdatefound: null,
    update: function() { return Promise.resolve(__registration); },
    unregister: function() { return Promise.resolve(false); },
    addEventListener: function() {},
    removeEventListener: function() {}
  };

  var __clientsApi = {
    claim: function() {
      var st = __dispatchState;
      if (st) st.claimed = true;
      var ids = [];
      for (var i = 0; i < __clients.length; i++) ids.push(String(__clients[i].id));
      __events.push({ type: 'clientsClaim', clientIds: ids });
      return Promise.resolve();
    },
    matchAll: function(options) {
      var out = [];
      for (var i = 0; i < __clients.length; i++) out.push(__makeClient(__clients[i]));
      return Promise.resolve(out);
    },
    get: function(id) {
      var c = __findClient(id);
      return Promise.resolve(c === null ? undefined : c);
    },
    openWindow: function() { return Promise.resolve(null); }
  };

  function __skipWaiting() {
    var st = __dispatchState;
    if (st) st.skipWaiting = true;
    __events.push({ type: 'skipWaiting' });
    return Promise.resolve();
  }

  var scope = {
    oninstall: null,
    onactivate: null,
    onfetch: null,
    onmessage: null,
    onmessageerror: null,
    onerror: null,
    _listeners: __listeners,
    registration: __registration,
    clients: __clientsApi,
    skipWaiting: __skipWaiting,
    addEventListener: function(type, fn, opts) {
      if (typeof fn !== 'function') return;
      var t = String(type);
      (__listeners[t] = __listeners[t] || []).push({ fn: fn, once: !!(opts && opts.once) });
    },
    removeEventListener: function(type, fn) {
      var l = __listeners[String(type)];
      if (!l) return;
      for (var i = l.length - 1; i >= 0; i--) if (l[i].fn === fn) l.splice(i, 1);
    },
    dispatchEvent: function(ev) {
      if (!ev || !ev.type) return true;
      __dispatch(ev.type, ev);
      return !ev.defaultPrevented;
    },
    importScripts: function() {
      for (var i = 0; i < arguments.length; i++) {
        var abs = __resolveUrl(String(arguments[i]), __scriptUrl);
        var src = __imports[abs];
        if (typeof src === 'undefined') src = __dataUrlText(abs);
        if (typeof src === 'undefined') {
          throw new Error('importScripts failed to load ' + abs);
        }
        __runSource(String(src));
      }
    },
    fetch: function(input, options) {
      if (!__origFetch) {
        return Promise.reject(new Error('fetch is unavailable in this Service Worker'));
      }
      var resolved = input;
      if (typeof input === 'string') {
        resolved = __resolveUrl(input, __scopeUrl || __scriptUrl);
      }
      return __origFetch(resolved, options);
    },
    setTimeout: function(fn, ms) {
      if (!__origSetTimeout) throw new Error('setTimeout unavailable');
      var args = Array.prototype.slice.call(arguments, 2);
      return __origSetTimeout(function() {
        try {
          if (typeof fn === 'function') fn.apply(scope, args);
          else (0, eval)(String(fn));
        } catch (e) {
          if (__dispatchState) __setDispatchError(e); else __recordError(e);
        }
      }, ms);
    },
    clearTimeout: function(id) { if (__origClearTimeout) __origClearTimeout(id); },
    setInterval: function(fn, ms) {
      if (!__origSetInterval) throw new Error('setInterval unavailable');
      var args = Array.prototype.slice.call(arguments, 2);
      return __origSetInterval(function() {
        try {
          if (typeof fn === 'function') fn.apply(scope, args);
          else (0, eval)(String(fn));
        } catch (e) {
          if (__dispatchState) __setDispatchError(e); else __recordError(e);
        }
      }, ms);
    },
    clearInterval: function(id) { if (__origClearInterval) __origClearInterval(id); },
    queueMicrotask: function(fn) {
      if (!__origQueueMicrotask || typeof fn !== 'function') return;
      __origQueueMicrotask(function() {
        try { fn(); } catch (e) {
          if (__dispatchState) __setDispatchError(e); else __recordError(e);
        }
      });
    },
    console: __origConsole,
    navigator: {
      userAgent: 'RustBrowser ServiceWorker',
      language: 'en-US',
      languages: ['en-US'],
      onLine: true,
      hardwareConcurrency: 2
    },
    crypto: __g.crypto,
    performance: __g.performance,
    URL: __g.URL,
    URLSearchParams: __g.URLSearchParams,
    TextEncoder: __g.TextEncoder,
    TextDecoder: __g.TextDecoder,
    Response: __g.Response,
    Request: __g.Request,
    Headers: __SwHeaders,
    Blob: __g.Blob,
    MessageEvent: __g.MessageEvent,
    Event: __g.Event,
    ErrorEvent: __g.ErrorEvent,
    caches: (typeof __g.caches !== 'undefined') ? __g.caches : undefined,
    indexedDB: __g.indexedDB,
    location: null,
    close: function() { __closed = true; }
  };
  scope.self = scope;
  scope.globalThis = scope;
  scope.window = undefined;
  scope.document = undefined;

  function __dispatch(type, ev) {
    if (!ev) ev = __makeBaseEvent(type);
    ev.type = type;
    ev.target = scope;
    ev.currentTarget = scope;
    var direct = scope['on' + type];
    if (typeof direct === 'function') {
      try { direct.call(scope, ev); } catch (e) { __handleDispatchError(e); }
    }
    var list = (__listeners[type] || []).slice();
    for (var i = 0; i < list.length; i++) {
      var ent = list[i];
      if (!ent) continue;
      if (ent.once) {
        var arr = __listeners[type] || [];
        var idx = arr.indexOf(ent);
        if (idx >= 0) arr.splice(idx, 1);
      }
      try { ent.fn.call(scope, ev); } catch (e) { __handleDispatchError(e); }
    }
  }
  function __runSource(src) {
    var fn = new Function('self', 'with (self) {\n' + String(src) + '\n}');
    fn.call(scope, scope);
  }
  function __makeLocation(href) {
    var loc = { href: String(href || ''), toString: function() { return loc.href; } };
    try {
      var u = new __g.URL(loc.href);
      loc.origin = u.origin; loc.protocol = u.protocol; loc.host = u.host;
      loc.hostname = u.hostname; loc.port = u.port; loc.pathname = u.pathname;
      loc.search = u.search; loc.hash = u.hash;
    } catch (_) {
      loc.origin = ''; loc.protocol = ''; loc.host = ''; loc.hostname = '';
      loc.port = ''; loc.pathname = '/'; loc.search = ''; loc.hash = '';
    }
    return loc;
  }
  scope.location = __makeLocation(__scriptUrl);

  try {
    __g.self = scope;
    __g.addEventListener = scope.addEventListener;
    __g.removeEventListener = scope.removeEventListener;
    __g.dispatchEvent = scope.dispatchEvent;
    __g.skipWaiting = scope.skipWaiting;
    __g.importScripts = scope.importScripts;
    __g.location = scope.location;
    __g.clients = scope.clients;
    __g.registration = scope.registration;
    __g.fetch = scope.fetch;
    __g.close = scope.close;
    try {
      Object.defineProperty(__g, 'oninstall', {
        configurable: true, enumerable: true,
        get: function() { return scope.oninstall; },
        set: function(v) { scope.oninstall = v; }
      });
      Object.defineProperty(__g, 'onactivate', {
        configurable: true, enumerable: true,
        get: function() { return scope.onactivate; },
        set: function(v) { scope.onactivate = v; }
      });
      Object.defineProperty(__g, 'onfetch', {
        configurable: true, enumerable: true,
        get: function() { return scope.onfetch; },
        set: function(v) { scope.onfetch = v; }
      });
      Object.defineProperty(__g, 'onmessage', {
        configurable: true, enumerable: true,
        get: function() { return scope.onmessage; },
        set: function(v) { scope.onmessage = v; }
      });
    } catch (_) {}
  } catch (_) {}

  __g.__rbSwSetEnv = function(url, scopeUrl, imports) {
    __scriptUrl = String(url || '');
    __scopeUrl = String(scopeUrl || __scriptUrl);
    __imports = Object.create(null);
    if (imports && typeof imports === 'object') {
      var keys = Object.keys(imports);
      for (var i = 0; i < keys.length; i++) __imports[keys[i]] = String(imports[keys[i]]);
    }
    scope.location = __makeLocation(__scriptUrl);
    try { __g.location = scope.location; } catch (_) {}
    __registration.scope = __scopeUrl;
    return 'ok';
  };
  __g.__rbSwSetClients = function(json) {
    try {
      var decoded = JSON.parse(String(json || '[]'));
      if (Array.isArray(decoded)) {
        __clients = [];
        for (var i = 0; i < decoded.length; i++) {
          if (decoded[i] && typeof decoded[i] === 'object') {
            __clients.push({ id: String(decoded[i].id || ''), url: String(decoded[i].url || '') });
          }
        }
      }
    } catch (_) {}
    return 'ok';
  };
  __g.__rbSwBootScript = function(source) {
    try {
      __runSource(source);
      return JSON.stringify({ ok: true });
    } catch (e) {
      return JSON.stringify({ ok: false, error: __cloneError(e) });
    }
  };
  function __dispatchLifecycleInternal(kind) {
    var type = String(kind || 'install');
    var st = __newDispatchState(type);
    __dispatchState = st;
    try {
      var ev = __makeExtendableEvent(type);
      __dispatch(type, ev);
    } catch (e) {
      __setDispatchErrorOn(st, e);
    }
    st.dispatched = true;
    __refreshDoneFor(st);
    return st;
  }
  __g.__rbSwDispatchLifecycle = function(kind) {
    return JSON.stringify(__dispatchLifecycleInternal(kind));
  };
  __g.__rbSwDispatchLifecycleFull = function(kind) {
    var st = __dispatchLifecycleInternal(kind);
    return JSON.stringify({ state: st, outbox: __takeOutboxObj() });
  };
  function __dispatchFetchInternal(reqInput) {
    var info = {};
    if (reqInput && typeof reqInput === 'object') {
      info = reqInput;
    } else {
      try { info = JSON.parse(String(reqInput || '{}')) || {}; } catch (_) {}
    }
    var st = __newDispatchState('fetch');
    __dispatchState = st;
    st.responseResolved = false;
    var absUrl = String(info.url || '');
    var headers = info.headers && typeof info.headers === 'object' ? info.headers : {};
    var request = null;
    var method = String(info.method || 'GET').toUpperCase();
    var mode = String(info.mode || 'navigate');
    var requestBody = null;
    if (info.body !== undefined && info.body !== null && String(info.body).length > 0) {
      requestBody = String(info.body);
    }
    try {
      var reqInit = { method: method, headers: headers, mode: mode };
      if (requestBody !== null) reqInit.body = requestBody;
      if (__g.Request) {
        request = new __g.Request(absUrl, reqInit);
      }
    } catch (_) {}
    if (!request) {
      request = {};
    }
    try {
      request.url = absUrl;
      request.method = method;
      request.mode = mode;
      request.headers = __makeSwHeaders(headers);
      request.destination = mode === 'navigate' ? 'document' : '';
      request.clientId = info.clientId || '';
      // Newer Fetch Request implementations expose `body` as a read-only
      // ReadableStream getter; the simulated service-worker request exposes
      // the materialized request body string instead.
      try {
        Object.defineProperty(request, 'body', {
          value: requestBody,
          writable: true,
          configurable: true,
          enumerable: true
        });
      } catch (_) {
        try { request.body = requestBody; } catch (_) {}
      }
    } catch (_) {}
    var ev = __makeExtendableEvent('fetch', {
      request: request,
      clientId: String(info.clientId || ''),
      resultingClientId: '',
      replacesClientId: '',
      preloadResponse: Promise.resolve(undefined)
    });
    ev.respondWith = function(p) {
      if (st.responded) {
        __setDispatchErrorOn(st, new TypeError('respondWith() already called'));
        return;
      }
      st.responded = true;
      st.responsePending = true;
      st.responseResolved = false;
      __refreshDoneFor(st);
      var sync = null;
      try { sync = __serializeResponseSync(p, absUrl); } catch (e) {
        __setDispatchErrorOn(st, e);
        st.responsePending = false;
        st.responseResolved = true;
        __refreshDoneFor(st);
        return;
      }
      if (sync !== null) {
        st.response = sync.value;
        st.responsePending = false;
        st.responseResolved = true;
        __refreshDoneFor(st);
        return;
      }
      var promise;
      try { promise = Promise.resolve(p); } catch (e) {
        __setDispatchErrorOn(st, e);
        st.responsePending = false;
        st.responseResolved = true;
        __refreshDoneFor(st);
        return;
      }
      promise.then(function(resp) {
        var direct = null;
        try { direct = __serializeResponseSync(resp, absUrl); } catch (_) {}
        if (direct !== null) {
          st.response = direct.value;
          st.responsePending = false;
          st.responseResolved = true;
          __refreshDoneFor(st);
          return null;
        }
        if (resp === undefined || resp === null) {
          st.response = null;
          st.responsePending = false;
          st.responseResolved = true;
          __refreshDoneFor(st);
          return null;
        }
        return __serializeResponse(resp, absUrl).then(function(ser) {
          st.response = ser;
          st.responsePending = false;
          st.responseResolved = true;
          __refreshDoneFor(st);
        });
      }).catch(function(e) {
        __setDispatchErrorOn(st, e);
        st.responsePending = false;
        st.responseResolved = true;
        __refreshDoneFor(st);
      });
    };
    try {
      __dispatch('fetch', ev);
    } catch (e) {
      __setDispatchErrorOn(st, e);
    }
    st.dispatched = true;
    if (!st.responded) {
      st.responsePending = false;
      st.responseResolved = true;
    }
    __refreshDoneFor(st);
    return st;
  }
  __g.__rbSwDispatchFetch = function(reqInput) {
    return JSON.stringify(__dispatchFetchInternal(reqInput));
  };
  __g.__rbSwDispatchFetchFull = function(reqInput) {
    var st = __dispatchFetchInternal(reqInput);
    return JSON.stringify({ state: st, outbox: __takeOutboxObj() });
  };
  function __dispatchMessageInternal(infoInput) {
    var info = {};
    if (infoInput && typeof infoInput === 'object') {
      info = infoInput;
    } else {
      try { info = JSON.parse(String(infoInput || '{}')) || {}; } catch (_) {}
    }
    var st = __newDispatchState('message');
    __dispatchState = st;
    var data = null;
    try { data = __decodeValue(info.data === undefined ? null : info.data); } catch (_) {}
    var source = null;
    if (info.clientId) {
      source = __makeClient({ id: String(info.clientId), url: String(info.clientUrl || '') });
    }
    var ev = __makeMessageEvent(data, '', source);
    try {
      __dispatch('message', ev);
    } catch (e) {
      __setDispatchErrorOn(st, e);
    }
    st.dispatched = true;
    __refreshDoneFor(st);
    return st;
  }
  __g.__rbSwDispatchMessage = function(infoInput) {
    return JSON.stringify(__dispatchMessageInternal(infoInput));
  };
  __g.__rbSwDispatchMessageFull = function(infoInput) {
    var st = __dispatchMessageInternal(infoInput);
    return JSON.stringify({ state: st, outbox: __takeOutboxObj() });
  };
  __g.__rbSwDispatchPoll = function() {
    return __dispatchStateJson();
  };
  __g.__rbSwDispatchPollFull = function() {
    return JSON.stringify({ state: __dispatchStateObj(), outbox: __takeOutboxObj() });
  };
  __g.__rbSwTimeoutDispatch = function(timeoutMs) {
    var st = __dispatchState;
    if (!st) return 'ok';
    if (st.done) return 'ok';
    st.timedOut = true;
    st.error = {
      name: 'TimeoutException',
      message: 'Service Worker ' + st.type + ' event timed out after ' + String(timeoutMs) + 'ms',
      stack: '', code: 'EVENT_TIMEOUT'
    };
    st.done = true;
    return 'ok';
  };
  __g.__rbSwTakeOutbox = function() {
    return JSON.stringify(__takeOutboxObj());
  };
})();
''';

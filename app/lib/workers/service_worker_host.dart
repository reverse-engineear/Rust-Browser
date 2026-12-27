// Service Worker host: registration/lifecycle state machine, install/activate
// event waitUntil tracking, fetch interception and client messaging.
//
// JavaScript execution is delegated to a pluggable [ServiceWorkerRuntime].
// [FakeServiceWorkerRuntime] is a pure-Dart adapter for tests, while
// [BrowserEngineServiceWorkerRuntime] drives the Rust engine's embedded
// Service Worker implementation (`engine_js_sw_script` /
// `engine_js_sw_intercept`).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../engine/engine.dart';
import 'worker_protocol.dart';

/// Lifecycle state of a Service Worker version.
enum ServiceWorkerState {
  installing('installing'),
  installed('installed'),
  activating('activating'),
  activated('activated'),
  redundant('redundant');

  final String wireName;
  const ServiceWorkerState(this.wireName);

  @override
  String toString() => wireName;
}

/// Error raised for registration, loading and lifecycle failures.
class ServiceWorkerException implements Exception {
  final String message;
  final Object? cause;

  const ServiceWorkerException(this.message, {this.cause});

  @override
  String toString() =>
      'ServiceWorkerException: $message${cause == null ? '' : ' ($cause)'}';
}

/// Immutable snapshot of a Service Worker registration.
class ServiceWorkerRegistration {
  final String scriptUrl;
  final String scope;
  final ServiceWorkerState state;
  final int version;
  final bool hasActive;
  final bool hasWaiting;
  final bool hasInstalling;

  const ServiceWorkerRegistration({
    required this.scriptUrl,
    required this.scope,
    required this.state,
    this.version = 0,
    this.hasActive = false,
    this.hasWaiting = false,
    this.hasInstalling = false,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'scriptUrl': scriptUrl,
        'scope': scope,
        'state': state.wireName,
        'version': version,
        'hasActive': hasActive,
        'hasWaiting': hasWaiting,
        'hasInstalling': hasInstalling,
      };

  @override
  String toString() =>
      'ServiceWorkerRegistration(scope: $scope, scriptUrl: $scriptUrl, '
      'state: $state)';
}

/// Configuration handed to a runtime when a worker version starts.
class ServiceWorkerRuntimeConfig {
  final String scriptUrl;
  final String scope;
  final String source;
  final int version;

  const ServiceWorkerRuntimeConfig({
    required this.scriptUrl,
    required this.scope,
    required this.source,
    required this.version,
  });
}

/// Base class for install/activate/fetch/message events that support
/// `event.waitUntil(promise)`.
class ServiceWorkerExtendableEvent {
  final List<Future<void>> _pending = <Future<void>>[];
  bool _sealed = false;

  /// Registers work that must finish before the event is considered complete.
  void waitUntil(FutureOr<void> promise) {
    if (_sealed) {
      throw StateError('waitUntil() called after event dispatch completed');
    }
    _pending.add(Future<void>.sync(() => promise));
  }

  /// Awaits all registered [waitUntil] promises. Further calls to
  /// [waitUntil] after this point throw [StateError].
  Future<void> waitUntilDone() async {
    _sealed = true;
    if (_pending.isEmpty) return;
    await Future.wait<void>(List<Future<void>>.of(_pending));
  }

  bool get hasPendingWork => _pending.isNotEmpty;
}

/// `install` event for a new worker version.
class ServiceWorkerInstallEvent extends ServiceWorkerExtendableEvent {
  final ServiceWorkerRuntimeConfig config;
  final void Function() _onSkipWaiting;

  ServiceWorkerInstallEvent(this.config, {required void Function() onSkipWaiting})
      : _onSkipWaiting = onSkipWaiting;

  /// Requests immediate activation once installation completes.
  Future<void> skipWaiting() async {
    _onSkipWaiting();
  }
}

/// `activate` event for a worker version being promoted.
class ServiceWorkerActivateEvent extends ServiceWorkerExtendableEvent {
  final ServiceWorkerRuntimeConfig config;

  ServiceWorkerActivateEvent(this.config);
}

/// Fetch request received by [ServiceWorkerHost.interceptFetch].
class ServiceWorkerFetchRequest {
  final String url;
  final String method;
  final String mode;
  final Map<String, String> headers;
  final String? body;
  final String? clientId;

  const ServiceWorkerFetchRequest({
    required this.url,
    this.method = 'GET',
    this.mode = 'navigate',
    this.headers = const <String, String>{},
    this.body,
    this.clientId,
  });
}

/// Synthetic response returned by a Service Worker fetch handler.
class ServiceWorkerFetchResponse {
  final int status;
  final String statusText;
  final Map<String, String> headers;
  final String body;
  final Uint8List? bodyBytes;
  final String? url;

  ServiceWorkerFetchResponse({
    this.status = 200,
    this.statusText = '',
    Map<String, String> headers = const <String, String>{},
    this.body = '',
    this.bodyBytes,
    this.url,
  }) : headers = Map<String, String>.unmodifiable(<String, String>{
          for (final entry in headers.entries)
            entry.key.toLowerCase(): entry.value,
        });

  String? header(String name) => headers[name.toLowerCase()];

  Uint8List get bytes =>
      bodyBytes ?? Uint8List.fromList(utf8.encode(body));

  factory ServiceWorkerFetchResponse.fromSwIntercept(SwInterceptResult result) {
    final decoded = result.hasBodyBase64 && result.body.isEmpty
        ? utf8.decode(result.bodyBytes, allowMalformed: true)
        : result.body;
    return ServiceWorkerFetchResponse(
      status: result.status,
      statusText: result.statusText,
      headers: result.headers,
      body: decoded,
      bodyBytes: result.hasBodyBase64 ? result.bodyBytes : null,
      url: result.url.isEmpty ? null : result.url,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'status': status,
        'statusText': statusText,
        'headers': headers,
        'body': body,
        if (url != null) 'url': url,
      };
}

/// `fetch` event dispatched to a runtime. A runtime can either call
/// [respondWith] or return a response from `dispatchFetch`.
class ServiceWorkerFetchEvent extends ServiceWorkerExtendableEvent {
  final ServiceWorkerFetchRequest request;
  Future<ServiceWorkerFetchResponse?>? _responseFuture;

  ServiceWorkerFetchEvent(this.request);

  bool get hasResponse => _responseFuture != null;

  /// Supplies the response for this request. May only be called once.
  void respondWith(FutureOr<ServiceWorkerFetchResponse?> response) {
    if (_responseFuture != null) {
      throw StateError('respondWith() has already been called');
    }
    _responseFuture = Future<ServiceWorkerFetchResponse?>.sync(() => response);
  }

  Future<ServiceWorkerFetchResponse?> resolveResponse(
      ServiceWorkerFetchResponse? fallback) async {
    final pending = _responseFuture;
    if (pending != null) return pending;
    return fallback;
  }
}

/// A controlled page/client that can exchange messages with its worker.
class ServiceWorkerClient {
  final String id;
  final String url;
  final void Function(Object? data, {String? from})? onMessage;

  const ServiceWorkerClient({
    required this.id,
    required this.url,
    this.onMessage,
  });
}

/// Message delivered to a client from a Service Worker.
class ServiceWorkerClientMessage {
  final String clientId;
  final String url;
  final Object? data;
  final String? fromScope;

  const ServiceWorkerClientMessage({
    required this.clientId,
    required this.url,
    required this.data,
    this.fromScope,
  });
}

/// `message` event delivered to a Service Worker.
class ServiceWorkerMessageEvent extends ServiceWorkerExtendableEvent {
  final Object? data;
  final ServiceWorkerClient? source;
  final void Function(Object? data)? _reply;

  ServiceWorkerMessageEvent({
    this.data,
    this.source,
    void Function(Object? data)? reply,
  }) : _reply = reply;

  /// Replies to [source] (when one is associated with the event).
  void reply(Object? data) {
    _reply?.call(data);
  }

  /// Alias mirroring `event.source.postMessage(...)`.
  void postMessage(Object? data) => reply(data);
}

/// Optional interface for runtimes that can push messages to clients
/// asynchronously (for example isolate-backed runtimes emitting
/// `clients.matchAll()` / `event.source.postMessage()` records).
///
/// [ServiceWorkerHost] attaches a delivery sink that routes messages through
/// scope matching and [ServiceWorkerHost.postMessageToClient].
abstract class ServiceWorkerClientMessageSink {
  void setServiceWorkerClientMessageSink(
      void Function(String clientId, Object? data) sink);
}

/// Adapter interface implemented by real JS execution backends and fakes.
abstract class ServiceWorkerRuntime {
  Future<void> initialize(ServiceWorkerRuntimeConfig config);

  Future<void> dispatchInstall(ServiceWorkerInstallEvent event);

  Future<void> dispatchActivate(ServiceWorkerActivateEvent event);

  Future<ServiceWorkerFetchResponse?> dispatchFetch(
      ServiceWorkerFetchEvent event);

  Future<void> dispatchMessage(ServiceWorkerMessageEvent event);

  /// Optional Cache Storage snapshot for the worker (`{cacheName: entries}`).
  Future<Map<String, Object?>?> cachesSnapshot() async => null;

  Future<void> dispose();
}

/// Pure-Dart runtime adapter for tests and local simulation.
class FakeServiceWorkerRuntime implements ServiceWorkerRuntime {
  FutureOr<void> Function(ServiceWorkerRuntimeConfig config)? onInitialize;
  FutureOr<void> Function(ServiceWorkerInstallEvent event)? onInstall;
  FutureOr<void> Function(ServiceWorkerActivateEvent event)? onActivate;
  FutureOr<void> Function(ServiceWorkerFetchEvent event)? onFetch;
  FutureOr<void> Function(ServiceWorkerMessageEvent event)? onMessage;

  final List<String> log = <String>[];
  final List<ServiceWorkerRuntimeConfig> configs =
      <ServiceWorkerRuntimeConfig>[];
  final List<ServiceWorkerInstallEvent> installEvents =
      <ServiceWorkerInstallEvent>[];
  final List<ServiceWorkerActivateEvent> activateEvents =
      <ServiceWorkerActivateEvent>[];
  final List<ServiceWorkerFetchEvent> fetchEvents =
      <ServiceWorkerFetchEvent>[];
  final List<ServiceWorkerMessageEvent> messageEvents =
      <ServiceWorkerMessageEvent>[];
  final Map<String, Object?> caches = <String, Object?>{};

  bool initialized = false;
  bool disposed = false;

  FakeServiceWorkerRuntime({
    this.onInitialize,
    this.onInstall,
    this.onActivate,
    this.onFetch,
    this.onMessage,
  });

  @override
  Future<void> initialize(ServiceWorkerRuntimeConfig config) async {
    configs.add(config);
    log.add('initialize:${config.scriptUrl}');
    initialized = true;
    await onInitialize?.call(config);
  }

  @override
  Future<void> dispatchInstall(ServiceWorkerInstallEvent event) async {
    installEvents.add(event);
    log.add('install');
    await onInstall?.call(event);
  }

  @override
  Future<void> dispatchActivate(ServiceWorkerActivateEvent event) async {
    activateEvents.add(event);
    log.add('activate');
    await onActivate?.call(event);
  }

  @override
  Future<ServiceWorkerFetchResponse?> dispatchFetch(
      ServiceWorkerFetchEvent event) async {
    fetchEvents.add(event);
    log.add('fetch:${event.request.method} ${event.request.url}');
    await onFetch?.call(event);
    return null;
  }

  @override
  Future<void> dispatchMessage(ServiceWorkerMessageEvent event) async {
    messageEvents.add(event);
    log.add('message');
    await onMessage?.call(event);
  }

  @override
  Future<Map<String, Object?>?> cachesSnapshot() async =>
      Map<String, Object?>.from(caches);

  @override
  Future<void> dispose() async {
    disposed = true;
    log.add('dispose');
  }
}

/// Service Worker runtime backed by a Rust [BrowserEngine] handle.
///
/// When [engine] is supplied the runtime reuses it and does not dispose it;
/// otherwise a private engine is opened during [initialize] and disposed by
/// [dispose].
class BrowserEngineServiceWorkerRuntime implements ServiceWorkerRuntime {
  BrowserEngine? _engine;
  final BrowserEngine? injectedEngine;
  bool _ownsEngine = false;
  bool _disposed = false;

  BrowserEngineServiceWorkerRuntime({BrowserEngine? engine})
      : injectedEngine = engine;

  BrowserEngine? get engine => _engine;

  @override
  Future<void> initialize(ServiceWorkerRuntimeConfig config) async {
    final engine = injectedEngine ?? BrowserEngine.open();
    _ownsEngine = injectedEngine == null;
    _engine = engine;
    if (!engine.supportsServiceWorker) {
      if (_ownsEngine) {
        engine.dispose();
        _engine = null;
        _ownsEngine = false;
      }
      throw const ServiceWorkerException(
          'BrowserEngine library does not export Service Worker symbols');
    }
    // Load a minimal document realm and register through the engine's
    // navigator.serviceWorker implementation so the script's lifecycle and
    // scope mapping are activated inside the engine.
    engine.setUrl(config.scriptUrl);
    engine.loadHtml('<!doctype html><html><body></body></html>');
    if (!engine.swScript(config.scriptUrl, config.source)) {
      if (_ownsEngine) {
        engine.dispose();
        _engine = null;
        _ownsEngine = false;
      }
      throw ServiceWorkerException(
          'Failed to register Service Worker script ${config.scriptUrl}');
    }
    final out = engine.jsEval(
      "navigator.serviceWorker.register(${jsonEncode(config.scriptUrl)}, "
      "{scope: ${jsonEncode(config.scope)}}); 'registered'",
    );
    if (out.startsWith('Error:') || engine.jsLastError().isNotEmpty) {
      final message = out.startsWith('Error:')
          ? out
          : engine.jsLastError();
      if (_ownsEngine) {
        engine.dispose();
        _engine = null;
        _ownsEngine = false;
      }
      throw ServiceWorkerException(
          'Failed to activate Service Worker ${config.scriptUrl}: $message');
    }
  }

  @override
  Future<void> dispatchInstall(ServiceWorkerInstallEvent event) async {
    // The embedded engine runs install/activate (including waitUntil) as part
    // of engine_js_sw_script registration.
  }

  @override
  Future<void> dispatchActivate(ServiceWorkerActivateEvent event) async {}

  @override
  Future<ServiceWorkerFetchResponse?> dispatchFetch(
      ServiceWorkerFetchEvent event) async {
    final engine = _engine;
    if (engine == null) return null;
    final result = engine.swIntercept(
      event.request.url,
      method: event.request.method,
      mode: event.request.mode,
    );
    if (result == null || !result.intercepted) return null;
    if (result.error != null && result.error!.isNotEmpty) return null;
    final response = ServiceWorkerFetchResponse.fromSwIntercept(result);
    event.respondWith(response);
    return response;
  }

  @override
  Future<void> dispatchMessage(ServiceWorkerMessageEvent event) async {
    // The Rust engine currently has no Dart -> Service Worker message bridge.
  }

  @override
  Future<Map<String, Object?>?> cachesSnapshot() async {
    final engine = _engine;
    if (engine == null) return null;
    try {
      if (!engine.supportsWebStorage) return null;
      final decoded = jsonDecode(engine.webStorageJson());
      if (decoded is Map && decoded['caches'] is Map) {
        return Map<String, Object?>.from(decoded['caches'] as Map);
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final engine = _engine;
    _engine = null;
    if (engine != null && _ownsEngine) {
      try {
        engine.dispose();
      } catch (_) {}
    }
    _ownsEngine = false;
  }
}

class _WorkerVersion {
  final int version;
  final String scriptUrl;
  final String scope;
  final String source;
  final ServiceWorkerRuntime runtime;
  ServiceWorkerState state = ServiceWorkerState.installing;
  bool skipWaitingRequested = false;

  _WorkerVersion({
    required this.version,
    required this.scriptUrl,
    required this.scope,
    required this.source,
    required this.runtime,
  });

  ServiceWorkerRuntimeConfig get config => ServiceWorkerRuntimeConfig(
        scriptUrl: scriptUrl,
        scope: scope,
        source: source,
        version: version,
      );
}

class _RegistrationRecord {
  final String scope;
  String scriptUrl;
  _WorkerVersion? installing;
  _WorkerVersion? activating;
  _WorkerVersion? waiting;
  _WorkerVersion? active;

  _RegistrationRecord({required this.scope, required this.scriptUrl});

  ServiceWorkerState get state {
    if (installing != null) return ServiceWorkerState.installing;
    if (activating != null) return ServiceWorkerState.activating;
    if (waiting != null) return ServiceWorkerState.installed;
    if (active != null) return active!.state;
    return ServiceWorkerState.redundant;
  }

  _WorkerVersion? get newest =>
      installing ?? activating ?? waiting ?? active;

  ServiceWorkerRegistration snapshot() {
    final current = newest;
    return ServiceWorkerRegistration(
      scriptUrl: scriptUrl,
      scope: scope,
      state: state,
      version: current?.version ?? 0,
      hasActive: active != null,
      hasWaiting: waiting != null,
      hasInstalling: installing != null || activating != null,
    );
  }
}

typedef ServiceWorkerScriptLoader = Future<String?> Function(String url);

/// Host-side Service Worker registry and lifecycle controller.
class ServiceWorkerHost {
  final String? baseUrl;
  final ServiceWorkerScriptLoader? scriptLoader;
  final ServiceWorkerRuntime Function() _runtimeFactory;
  final void Function(ServiceWorkerRegistration registration)?
      onRegistrationChanged;

  final Map<String, _RegistrationRecord> _records =
      <String, _RegistrationRecord>{};
  final Map<String, ServiceWorkerClient> _clients =
      <String, ServiceWorkerClient>{};
  final StreamController<ServiceWorkerClientMessage> _clientMessages =
      StreamController<ServiceWorkerClientMessage>.broadcast();
  int _nextVersion = 1;
  bool _disposed = false;

  ServiceWorkerHost({
    this.baseUrl,
    this.scriptLoader,
    ServiceWorkerRuntime Function()? runtimeFactory,
    this.onRegistrationChanged,
  }) : _runtimeFactory =
            runtimeFactory ?? (() => BrowserEngineServiceWorkerRuntime());

  /// Current registrations keyed by scope (longest scope match wins on fetch).
  List<ServiceWorkerRegistration> get registrations =>
      <ServiceWorkerRegistration>[
        for (final record in _records.values) record.snapshot(),
      ];

  /// Broadcast stream of messages delivered to clients from workers/host.
  Stream<ServiceWorkerClientMessage> get clientMessages =>
      _clientMessages.stream;

  /// Registered clients by id.
  Map<String, ServiceWorkerClient> get clients =>
      Map<String, ServiceWorkerClient>.unmodifiable(_clients);

  bool get isDisposed => _disposed;

  ServiceWorkerRegistration? registrationForScope(String scope) {
    final resolved = _safeResolve(scope);
    final record = _records[resolved] ?? _records[scope];
    return record?.snapshot();
  }

  /// Registration whose scope covers [url] (regardless of active state).
  ServiceWorkerRegistration? registrationForUrl(String url) {
    final record = _findRecordForUrl(_resolveUrl(url, baseUrl));
    return record?.snapshot();
  }

  /// Registration with an activated worker whose scope covers [url].
  ServiceWorkerRegistration? activeRegistrationForUrl(String url) {
    final record = _findRecordForUrl(_resolveUrl(url, baseUrl));
    final active = record?.active;
    if (record == null || active == null) return null;
    if (active.state != ServiceWorkerState.activated) return null;
    return record.snapshot();
  }

  /// Registers [scriptUrl] under [scope] (defaults to the script's directory).
  ///
  /// The first registration for a scope installs and activates immediately.
  /// Updating a scope with an active worker leaves the new version waiting
  /// until [skipWaiting] or an `event.skipWaiting()` call during install.
  Future<ServiceWorkerRegistration> register(
    String scriptUrl, {
    String? scope,
    String? source,
  }) async {
    _ensureNotDisposed();
    final resolvedScript = _resolveUrl(scriptUrl, baseUrl);
    final resolvedScope = scope == null
        ? _defaultScope(resolvedScript)
        : _resolveUrl(scope, baseUrl ?? resolvedScript);
    final existing = _records[resolvedScope];
    if (existing != null && existing.installing != null) {
      throw ServiceWorkerException(
          'A Service Worker is already installing for scope $resolvedScope');
    }
    final sourceText = source ?? await _loadScript(resolvedScript);
    final runtime = _runtimeFactory();
    final version = _WorkerVersion(
      version: _nextVersion++,
      scriptUrl: resolvedScript,
      scope: resolvedScope,
      source: sourceText,
      runtime: runtime,
    );
    final record = existing ??
        _RegistrationRecord(scope: resolvedScope, scriptUrl: resolvedScript);
    if (existing == null) _records[resolvedScope] = record;
    if (runtime is ServiceWorkerClientMessageSink) {
      (runtime as ServiceWorkerClientMessageSink)
          .setServiceWorkerClientMessageSink((clientId, data) {
        if (_disposed) return;
        postMessageToClient(clientId, data, scope: version.scope);
      });
    }

    record.installing = version;
    version.state = ServiceWorkerState.installing;
    _emitRegistration(record);

    final installEvent = ServiceWorkerInstallEvent(
      version.config,
      onSkipWaiting: () {
        version.skipWaitingRequested = true;
      },
    );
    try {
      await runtime.initialize(version.config);
      await runtime.dispatchInstall(installEvent);
      await installEvent.waitUntilDone();
    } catch (e) {
      version.state = ServiceWorkerState.redundant;
      if (identical(record.installing, version)) record.installing = null;
      await _safeDispose(runtime);
      _cleanupRecord(record);
      throw ServiceWorkerException('Install failed for $resolvedScript',
          cause: e);
    }

    version.state = ServiceWorkerState.installed;
    if (identical(record.installing, version)) record.installing = null;
    record.scriptUrl = resolvedScript;

    if (version.skipWaitingRequested || record.active == null) {
      // Expose the installed state before moving into activation.
      record.waiting = version;
      _emitRegistration(record);
      try {
        await _activate(record, version);
      } catch (_) {
        _cleanupRecord(record);
        rethrow;
      }
    } else {
      final previousWaiting = record.waiting;
      record.waiting = version;
      if (previousWaiting != null && !identical(previousWaiting, version)) {
        previousWaiting.state = ServiceWorkerState.redundant;
        await _safeDispose(previousWaiting.runtime);
      }
      _emitRegistration(record);
    }
    return record.snapshot();
  }

  Future<void> _activate(
      _RegistrationRecord record, _WorkerVersion version) async {
    if (identical(record.installing, version)) record.installing = null;
    if (identical(record.waiting, version)) record.waiting = null;
    record.activating = version;
    version.state = ServiceWorkerState.activating;
    _emitRegistration(record);

    final event = ServiceWorkerActivateEvent(version.config);
    try {
      await version.runtime.dispatchActivate(event);
      await event.waitUntilDone();
    } catch (e) {
      version.state = ServiceWorkerState.redundant;
      if (identical(record.activating, version)) record.activating = null;
      await _safeDispose(version.runtime);
      _emitRegistration(record);
      throw ServiceWorkerException('Activation failed for ${version.scriptUrl}',
          cause: e);
    }

    version.state = ServiceWorkerState.activated;
    if (identical(record.activating, version)) record.activating = null;
    final previousActive = record.active;
    record.active = version;
    record.scriptUrl = version.scriptUrl;
    if (previousActive != null && !identical(previousActive, version)) {
      previousActive.state = ServiceWorkerState.redundant;
      await _safeDispose(previousActive.runtime);
    }
    final staleWaiting = record.waiting;
    if (staleWaiting != null && !identical(staleWaiting, version)) {
      staleWaiting.state = ServiceWorkerState.redundant;
      record.waiting = null;
      await _safeDispose(staleWaiting.runtime);
    }
    _emitRegistration(record);
  }

  /// Activates a waiting (or installing) worker immediately.
  Future<ServiceWorkerRegistration?> skipWaiting({
    String? scope,
    String? scriptUrl,
  }) async {
    _ensureNotDisposed();
    if (scope != null || scriptUrl != null) {
      final record = _resolveRecord(scope: scope, scriptUrl: scriptUrl);
      if (record == null) return null;
      await _skipWaitingOnRecord(record);
      return record.snapshot();
    }
    ServiceWorkerRegistration? first;
    for (final record in _records.values.toList()) {
      if (record.waiting != null || record.installing != null) {
        await _skipWaitingOnRecord(record);
        first ??= record.snapshot();
      }
    }
    return first;
  }

  Future<void> _skipWaitingOnRecord(_RegistrationRecord record) async {
    final waiting = record.waiting;
    if (waiting != null && !identical(record.activating, waiting)) {
      await _activate(record, waiting);
    }
    final installing = record.installing;
    if (installing != null) {
      installing.skipWaitingRequested = true;
    }
  }

  /// Fetches a fresh script and installs it as an update for an existing
  /// registration. If an active worker exists the update waits.
  Future<ServiceWorkerRegistration> update(
    String scopeOrScriptUrl, {
    String? source,
  }) async {
    _ensureNotDisposed();
    final record = _resolveRecord(scopeOrScriptUrl: scopeOrScriptUrl);
    if (record == null) {
      throw ServiceWorkerException(
          'No Service Worker registration matches "$scopeOrScriptUrl"');
    }
    return register(record.scriptUrl, scope: record.scope, source: source);
  }

  /// Unregisters the matching scope/script and terminates all its versions.
  Future<bool> unregister(String scopeOrScriptUrl) async {
    _ensureNotDisposed();
    final record = _resolveRecord(scopeOrScriptUrl: scopeOrScriptUrl);
    if (record == null) return false;
    _records.remove(record.scope);
    final versions = <_WorkerVersion>[
      if (record.installing != null) record.installing!,
      if (record.activating != null) record.activating!,
      if (record.waiting != null) record.waiting!,
      if (record.active != null) record.active!,
    ];
    record.installing = null;
    record.activating = null;
    record.waiting = null;
    record.active = null;
    for (final version in versions) {
      version.state = ServiceWorkerState.redundant;
      await _safeDispose(version.runtime);
    }
    return true;
  }

  /// Dispatches a `fetch` event to the activated worker covering [url].
  ///
  /// Returns `null` when no worker matches, when the worker does not call
  /// `respondWith`, or when the handler fails (network fallback).
  Future<ServiceWorkerFetchResponse?> interceptFetch(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
    Map<String, String> headers = const <String, String>{},
    String? body,
    String? clientId,
  }) async {
    _ensureNotDisposed();
    final absoluteUrl = _resolveUrl(url, baseUrl);
    final record = _findRecordForUrl(absoluteUrl);
    final active = record?.active;
    if (record == null ||
        active == null ||
        active.state != ServiceWorkerState.activated) {
      return null;
    }
    final event = ServiceWorkerFetchEvent(ServiceWorkerFetchRequest(
      url: absoluteUrl,
      method: method.toUpperCase(),
      mode: mode,
      headers: Map<String, String>.unmodifiable(headers),
      body: body,
      clientId: clientId,
    ));
    try {
      final returned = await active.runtime.dispatchFetch(event);
      await event.waitUntilDone();
      return await event.resolveResponse(returned);
    } catch (_) {
      return null;
    }
  }

  /// Alias for [interceptFetch].
  Future<ServiceWorkerFetchResponse?> handleFetch(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
    Map<String, String> headers = const <String, String>{},
    String? body,
    String? clientId,
  }) =>
      interceptFetch(
        url,
        method: method,
        mode: mode,
        headers: headers,
        body: body,
        clientId: clientId,
      );

  void addClient(ServiceWorkerClient client) {
    _ensureNotDisposed();
    _clients[client.id] = client;
  }

  bool removeClient(String clientId) => _clients.remove(clientId) != null;

  /// Sends a client -> worker `message` event. Returns false when no active
  /// worker could be resolved.
  Future<bool> postMessageToServiceWorker(
    Object? data, {
    String? scope,
    String? scriptUrl,
    String? clientId,
  }) async {
    _ensureNotDisposed();
    _RegistrationRecord? record;
    if (scope != null || scriptUrl != null) {
      record = _resolveRecord(scope: scope, scriptUrl: scriptUrl);
    } else if (clientId != null) {
      final client = _clients[clientId];
      if (client != null) {
        record = _findRecordForUrl(_resolveUrl(client.url, baseUrl));
      }
    } else {
      for (final candidate in _records.values) {
        if (candidate.active != null) {
          record = candidate;
          break;
        }
      }
    }
    final active = record?.active;
    if (record == null ||
        active == null ||
        active.state != ServiceWorkerState.activated) {
      return false;
    }
    final source = clientId == null ? null : _clients[clientId];
    final cloned = _cloneForMessage(data);
    final event = ServiceWorkerMessageEvent(
      data: cloned,
      source: source,
      reply: (replyData) {
        if (source != null) {
          postMessageToClient(source.id, replyData, scope: record!.scope);
        }
      },
    );
    try {
      await active.runtime.dispatchMessage(event);
      await event.waitUntilDone();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Delivers a worker -> client message to [clientId].
  bool postMessageToClient(
    String clientId,
    Object? data, {
    String? scope,
  }) {
    _ensureNotDisposed();
    final client = _clients[clientId];
    if (client == null) return false;
    final fromScope = _fromScopeForClient(client, scope);
    if (fromScope == null) return false;
    final cloned = _cloneForMessage(data);
    client.onMessage?.call(cloned, from: fromScope);
    if (!_clientMessages.isClosed) {
      _clientMessages.add(ServiceWorkerClientMessage(
        clientId: clientId,
        url: client.url,
        data: cloned,
        fromScope: fromScope,
      ));
    }
    return true;
  }

  /// Broadcasts a worker -> clients message to all controlled clients of the
  /// active worker (or [scope]). Returns the number of clients reached.
  int postMessageToClients(Object? data, {String? scope}) {
    _ensureNotDisposed();
    var delivered = 0;
    for (final client in _clients.values.toList()) {
      if (postMessageToClient(client.id, data, scope: scope)) delivered++;
    }
    return delivered;
  }

  /// Optional Cache Storage hook for the active runtime.
  Future<Map<String, Object?>?> cachesSnapshot({String? scope}) async {
    _ensureNotDisposed();
    _RegistrationRecord? record;
    if (scope != null) {
      record = _resolveRecord(scope: scope);
    } else {
      for (final candidate in _records.values) {
        if (candidate.active != null) {
          record = candidate;
          break;
        }
      }
    }
    final active = record?.active;
    if (active == null) return null;
    return active.runtime.cachesSnapshot();
  }

  /// Disposes all runtimes and clears registrations/clients.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final records = _records.values.toList();
    _records.clear();
    for (final record in records) {
      final versions = <_WorkerVersion>[
        if (record.installing != null) record.installing!,
        if (record.activating != null) record.activating!,
        if (record.waiting != null) record.waiting!,
        if (record.active != null) record.active!,
      ];
      for (final version in versions) {
        version.state = ServiceWorkerState.redundant;
        await _safeDispose(version.runtime);
      }
    }
    _clients.clear();
    if (!_clientMessages.isClosed) await _clientMessages.close();
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  String? _fromScopeForClient(ServiceWorkerClient client, String? scope) {
    if (scope != null) {
      final record = _resolveRecord(scope: scope);
      final active = record?.active;
      if (active == null || active.state != ServiceWorkerState.activated) {
        return null;
      }
      final clientUrl = _resolveUrl(client.url, baseUrl);
      if (!_scopeMatches(active.scope, clientUrl)) return null;
      return active.scope;
    }
    final record = _findRecordForUrl(_resolveUrl(client.url, baseUrl));
    final active = record?.active;
    if (active == null || active.state != ServiceWorkerState.activated) {
      return null;
    }
    return active.scope;
  }

  _RegistrationRecord? _findRecordForUrl(String absoluteUrl) {
    _RegistrationRecord? best;
    for (final record in _records.values) {
      if (!_scopeMatches(record.scope, absoluteUrl)) continue;
      if (best == null || record.scope.length > best.scope.length) {
        best = record;
      }
    }
    return best;
  }

  _RegistrationRecord? _resolveRecord({
    String? scope,
    String? scriptUrl,
    String? scopeOrScriptUrl,
  }) {
    if (scope != null) {
      final direct = _records[scope];
      if (direct != null) return direct;
      final resolved = _safeResolve(scope);
      final match = _records[resolved];
      if (match != null) return match;
    }
    if (scriptUrl != null) {
      final resolved = _resolveUrl(scriptUrl, baseUrl);
      for (final record in _records.values) {
        if (record.scriptUrl == scriptUrl || record.scriptUrl == resolved) {
          return record;
        }
      }
    }
    if (scopeOrScriptUrl != null) {
      final direct = _records[scopeOrScriptUrl];
      if (direct != null) return direct;
      final resolved = _safeResolve(scopeOrScriptUrl);
      final scopeMatch = _records[resolved];
      if (scopeMatch != null) return scopeMatch;
      for (final record in _records.values) {
        if (record.scope == resolved ||
            record.scriptUrl == scopeOrScriptUrl ||
            record.scriptUrl == resolved) {
          return record;
        }
      }
    }
    return null;
  }

  void _cleanupRecord(_RegistrationRecord record) {
    if (record.active == null &&
        record.waiting == null &&
        record.installing == null &&
        record.activating == null &&
        identical(_records[record.scope], record)) {
      _records.remove(record.scope);
    }
  }

  void _emitRegistration(_RegistrationRecord record) {
    if (_disposed) return;
    try {
      onRegistrationChanged?.call(record.snapshot());
    } catch (_) {}
  }

  Future<String> _loadScript(String url) async {
    final loader = scriptLoader;
    if (loader != null) {
      String? loaded;
      try {
        loaded = await loader(url);
      } catch (e) {
        throw ServiceWorkerException(
            'Service Worker script loader failed for $url', cause: e);
      }
      if (loaded == null) {
        throw ServiceWorkerException(
            'Service Worker script loader returned null for $url');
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
      throw ServiceWorkerException(
          'Cannot load Service Worker script "$url" without a scriptLoader');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        try {
          await response.drain<void>();
        } catch (_) {}
        throw ServiceWorkerException(
            'Service Worker script HTTP ${response.statusCode} for $url');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        builder.add(chunk);
      }
      return utf8.decode(builder.takeBytes(), allowMalformed: true);
    } on ServiceWorkerException {
      rethrow;
    } catch (e) {
      throw ServiceWorkerException(
          'Service Worker script fetch failed for $url', cause: e);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _safeDispose(ServiceWorkerRuntime runtime) async {
    try {
      await runtime.dispose();
    } catch (_) {}
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('ServiceWorkerHost has been disposed');
  }

  String _resolveUrl(String url, String? relativeTo) {
    final raw = url.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null) return raw;
    if (uri.hasScheme) return uri.toString();
    final base = (relativeTo ?? '').trim();
    if (base.isEmpty) return raw;
    final baseUri = Uri.tryParse(base);
    if (baseUri == null) return raw;
    try {
      return baseUri.resolveUri(uri).toString();
    } catch (_) {
      return raw;
    }
  }

  String _safeResolve(String value) {
    try {
      return _resolveUrl(value, baseUrl);
    } catch (_) {
      return value;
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

  bool _scopeMatches(String scope, String url) =>
      url == scope || url.startsWith(scope);

  Object? _cloneForMessage(Object? data) {
    try {
      return decodeWorkerValue(encodeWorkerValue(data));
    } catch (e) {
      throw ServiceWorkerException('Message value could not be cloned', cause: e);
    }
  }
}


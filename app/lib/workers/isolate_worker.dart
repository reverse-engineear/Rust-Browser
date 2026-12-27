// Real isolate-backed Web Worker host.
//
// Each [IsolateWorker] spawns a dedicated Dart isolate.  The isolate opens its
// own Rust `BrowserEngine` handle (its own Boa realm), evaluates a small
// WorkerGlobalScope prelude, runs the worker script and then exchanges framed
// messages with the host isolate.  `postMessage`, `onmessage`,
// `addEventListener('message')`, `close`, `setTimeout`/`setInterval`,
// `importScripts` (from caller-supplied pre-fetched scripts or data URLs) and
// same-engine `fetch` requests are supported.  Network requests are performed
// with `dart:io` inside the worker isolate and resolved back into the Boa realm
// through `engine.jsResolveRequest`; timer callbacks are pumped through
// `engine.jsRunTimers`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../engine/engine.dart';
import 'worker_protocol.dart';

/// Script execution mode for a worker.
enum WorkerScriptType {
  classic('classic'),
  module('module');

  final String wireName;
  const WorkerScriptType(this.wireName);

  static WorkerScriptType fromWire(String? value) {
    switch ((value ?? '').trim().toLowerCase()) {
      case 'module':
        return WorkerScriptType.module;
      default:
        return WorkerScriptType.classic;
    }
  }
}

/// Options controlling an [IsolateWorker].
class WorkerOptions {
  /// Human readable debug name (also used as the Dart isolate debug name).
  final String name;

  /// Classic script (default) or ES module worker.
  final WorkerScriptType type;

  /// Base URL used to resolve a relative [IsolateWorker.scriptUrl] and
  /// relative module/importScripts map keys.
  final String? baseUrl;

  /// Maximum encoded frame/message size in bytes.
  final int maxMessageBytes;

  /// Maximum worker script source size accepted by the main-side loader.
  final int maxScriptBytes;

  /// How long [IsolateWorker.start] waits for the isolate ready handshake.
  final Duration startupTimeout;

  /// Grace period before an explicit `terminate()` hard-kills the isolate.
  final Duration shutdownGrace;

  /// Timeout applied to each worker-initiated `fetch`/XHR request.
  final Duration fetchTimeout;

  /// Maximum HTTP response body size accepted inside the worker isolate.
  final int maxFetchResponseBytes;

  /// Whether `fetch`/XHR requests queued by the worker are fulfilled inside
  /// the isolate with `dart:io` `HttpClient`.  When false, requests are
  /// rejected with an error.
  final bool enableFetch;

  /// User-Agent sent for worker script loading and worker `fetch` requests.
  final String userAgent;

  /// Cap on queued host -> worker messages before handshake/backpressure drops
  /// traffic (silently, like a closed Worker; counted in `metrics.dropped`).
  final int maxQueuedMessages;

  /// Maximum number of queued postMessage frames coalesced into one isolate
  /// delivery batch.
  final int maxBatchFrames;

  const WorkerOptions({
    this.name = 'worker',
    this.type = WorkerScriptType.classic,
    this.baseUrl,
    this.maxMessageBytes = kDefaultMaxWorkerFrameBytes,
    this.maxScriptBytes = 4 * 1024 * 1024,
    this.startupTimeout = const Duration(seconds: 15),
    this.shutdownGrace = const Duration(milliseconds: 50),
    this.fetchTimeout = const Duration(seconds: 30),
    this.maxFetchResponseBytes = 8 * 1024 * 1024,
    this.enableFetch = true,
    this.userAgent = 'RustBrowserWorker/0.1',
    this.maxQueuedMessages = kDefaultMaxQueuedWorkerMessages,
    this.maxBatchFrames = 128,
  });

  WorkerOptions copyWith({
    String? name,
    WorkerScriptType? type,
    String? baseUrl,
    int? maxMessageBytes,
    int? maxScriptBytes,
    Duration? startupTimeout,
    Duration? shutdownGrace,
    Duration? fetchTimeout,
    int? maxFetchResponseBytes,
    bool? enableFetch,
    String? userAgent,
    int? maxQueuedMessages,
    int? maxBatchFrames,
  }) =>
      WorkerOptions(
        name: name ?? this.name,
        type: type ?? this.type,
        baseUrl: baseUrl ?? this.baseUrl,
        maxMessageBytes: maxMessageBytes ?? this.maxMessageBytes,
        maxScriptBytes: maxScriptBytes ?? this.maxScriptBytes,
        startupTimeout: startupTimeout ?? this.startupTimeout,
        shutdownGrace: shutdownGrace ?? this.shutdownGrace,
        fetchTimeout: fetchTimeout ?? this.fetchTimeout,
        maxFetchResponseBytes:
            maxFetchResponseBytes ?? this.maxFetchResponseBytes,
        enableFetch: enableFetch ?? this.enableFetch,
        userAgent: userAgent ?? this.userAgent,
        maxQueuedMessages: maxQueuedMessages ?? this.maxQueuedMessages,
        maxBatchFrames: maxBatchFrames ?? this.maxBatchFrames,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'type': type.wireName,
        'baseUrl': baseUrl,
        'maxMessageBytes': maxMessageBytes,
        'maxScriptBytes': maxScriptBytes,
        'fetchTimeoutMs': fetchTimeout.inMilliseconds,
        'maxFetchResponseBytes': maxFetchResponseBytes,
        'enableFetch': enableFetch,
        'userAgent': userAgent,
        'maxQueuedMessages': maxQueuedMessages,
        'maxBatchFrames': maxBatchFrames,
      };

  factory WorkerOptions.fromJson(Map<String, dynamic> json) => WorkerOptions(
        name: '${json['name'] ?? 'worker'}',
        type: WorkerScriptType.fromWire(json['type']?.toString()),
        baseUrl: json['baseUrl']?.toString(),
        maxMessageBytes:
            (json['maxMessageBytes'] as num?)?.toInt() ?? kDefaultMaxWorkerFrameBytes,
        maxScriptBytes: (json['maxScriptBytes'] as num?)?.toInt() ??
            4 * 1024 * 1024,
        fetchTimeout: Duration(
            milliseconds: (json['fetchTimeoutMs'] as num?)?.toInt() ?? 30000),
        maxFetchResponseBytes:
            (json['maxFetchResponseBytes'] as num?)?.toInt() ?? 8 * 1024 * 1024,
        enableFetch: json['enableFetch'] as bool? ?? true,
        userAgent: json['userAgent']?.toString() ?? 'RustBrowserWorker/0.1',
        maxQueuedMessages: (json['maxQueuedMessages'] as num?)?.toInt() ??
            kDefaultMaxQueuedWorkerMessages,
        maxBatchFrames: (json['maxBatchFrames'] as num?)?.toInt() ?? 128,
      );
}

/// Raised when the worker script source cannot be loaded/decoded.
class WorkerLoadException implements Exception {
  final String message;
  const WorkerLoadException(this.message);

  @override
  String toString() => 'WorkerLoadException: $message';
}

/// Raised when the isolate fails to become ready before the startup timeout.
class WorkerStartTimeoutException implements Exception {
  final Duration timeout;
  const WorkerStartTimeoutException(this.timeout);

  @override
  String toString() =>
      'WorkerStartTimeoutException: worker did not start within $timeout';
}

/// Main-isolate handle for a worker running in its own Dart isolate thread
/// with its own Rust engine/Boa realm.
class IsolateWorker {
  /// Absolute script URL (resolved against [WorkerOptions.baseUrl] in [start]).
  final String scriptUrl;

  /// Inline worker script source.  When null, [start] loads it through
  /// [scriptLoader] or the built-in HTTP loader.
  final String? source;

  /// Optional custom loader used when [source] is null (and recursively by
  /// callers that want cookies/CORS/proxy handling from `PageLoader`).
  final Future<String?> Function(String url)? scriptLoader;

  /// Pre-fetched `importScripts()` sources keyed by absolute URL (relative
  /// keys are resolved against the worker script URL).
  final Map<String, String> importScripts;

  /// Module sources keyed by absolute URL for `type: 'module'` workers.
  final Map<String, String> modules;

  final WorkerOptions options;

  IsolateWorker({
    required this.scriptUrl,
    this.source,
    this.scriptLoader,
    this.importScripts = const <String, String>{},
    this.modules = const <String, String>{},
    this.options = const WorkerOptions(),
  }) : _poolSlot = null;

  IsolateWorker._pooled({
    required this.scriptUrl,
    this.source,
    this.scriptLoader,
    this.importScripts = const <String, String>{},
    this.modules = const <String, String>{},
    required this.options,
    required _IsolateWorkerPoolSlot slot,
  }) : _poolSlot = slot;

  /// Convenience constructor that starts the worker immediately.
  static Future<IsolateWorker> spawn({
    required String scriptUrl,
    String? source,
    Future<String?> Function(String url)? scriptLoader,
    Map<String, String> importScripts = const <String, String>{},
    Map<String, String> modules = const <String, String>{},
    WorkerOptions options = const WorkerOptions(),
  }) async {
    final worker = IsolateWorker(
      scriptUrl: scriptUrl,
      source: source,
      scriptLoader: scriptLoader,
      importScripts: importScripts,
      modules: modules,
      options: options,
    );
    await worker.start();
    return worker;
  }

  /// Optional callbacks (in addition to the broadcast streams).
  void Function(Object? data)? onMessage;
  void Function(WorkerError error)? onError;
  void Function()? onClose;
  void Function()? onOnline;

  final StreamController<WorkerEvent> _eventController =
      StreamController<WorkerEvent>.broadcast();
  final StreamController<Object?> _messageController =
      StreamController<Object?>.broadcast();
  final StreamController<WorkerError> _errorController =
      StreamController<WorkerError>.broadcast();
  final List<WorkerEvent> _eventHistory = <WorkerEvent>[];

  final Completer<void> _startCompleter = Completer<void>();
  final Completer<void> _exitCompleter = Completer<void>();

  ReceivePort? _hostPort;
  ReceivePort? _isolateExitPort;
  ReceivePort? _isolateErrorPort;
  Isolate? _isolate;
  SendPort? _commandPort;
  Timer? _startupTimer;
  Timer? _forceKillTimer;

  String? _resolvedUrl;
  String? _resolvedSource;
  Map<String, String> _resolvedImports = const <String, String>{};
  Map<String, String> _resolvedModules = const <String, String>{};
  final List<Map<String, Object?>> _queuedFrames =
      <Map<String, Object?>>[];
  final List<Map<String, Object?>> _pendingSend = <Map<String, Object?>>[];
  bool _sendScheduled = false;
  int _nextRequestId = 1;
  bool _started = false;
  bool _closed = false;
  bool _closeEmitted = false;
  bool _finalized = false;
  bool _isolateCounted = false;
  Stopwatch? _startWatch;
  final WorkerMetricsAccumulator _metrics = WorkerMetricsAccumulator();
  final _IsolateWorkerPoolSlot? _poolSlot;

  static int _activeIsolateCount = 0;

  /// Number of live worker isolates spawned through [IsolateWorker] or
  /// [IsolateWorkerPool] in this isolate group (useful for leak assertions).
  static int get activeIsolateCount => _activeIsolateCount;

  static void _markIsolateStarted() {
    _activeIsolateCount++;
  }

  static void _markIsolateStopped() {
    if (_activeIsolateCount > 0) _activeIsolateCount--;
  }

  /// Immutable performance metrics snapshot for this worker.
  WorkerMetrics get metrics => _metrics.snapshot();

  /// All events emitted so far (bounded to the most recent 512 events).
  List<WorkerEvent> get eventHistory => List<WorkerEvent>.unmodifiable(_eventHistory);

  /// Broadcast event stream (`message` / `error` / `close` / `online`).
  Stream<WorkerEvent> get events => _eventController.stream;

  /// Broadcast stream of `message` payloads.
  Stream<Object?> get messages => _messageController.stream;

  /// Broadcast stream of worker errors.
  Stream<WorkerError> get errors => _errorController.stream;

  bool get isRunning => _started && !_closed;
  bool get isClosed => _closed;
  bool get isStarted => _started;
  String get name => options.name;

  /// Completes when the worker isolate has exited (or was terminated).
  Future<void> get done => _exitCompleter.future;

  /// Resolves and loads the script, spawns the isolate, and waits for the
  /// worker isolate ready handshake.
  Future<void> start() {
    if (_closed) {
      return Future<void>.error(StateError('Worker has been terminated'));
    }
    if (_started) return _startCompleter.future;
    _started = true;
    _startWatch ??= Stopwatch()..start();
    unawaited(_startInternal());
    return _startCompleter.future;
  }

  Future<void> _startInternal() async {
    try {
      _resolvedUrl = _resolveUrl(scriptUrl, options.baseUrl);
      final rawSource = source ?? await _loadScript(_resolvedUrl!);
      _resolvedSource = rawSource;
      _resolvedImports = <String, String>{
        for (final entry in importScripts.entries)
          _resolveUrl(entry.key, _resolvedUrl!): entry.value,
      };
      _resolvedModules = <String, String>{
        for (final entry in modules.entries)
          _resolveUrl(entry.key, _resolvedUrl!): entry.value,
      };
      if (_closed) return;

      _hostPort = ReceivePort();
      _hostPort!.listen(_onHostMessage);

      if (_poolSlot == null) {
        _isolateExitPort = ReceivePort();
        _isolateErrorPort = ReceivePort();
        _isolateExitPort!.listen(_onIsolateExit);
        _isolateErrorPort!.listen(_onIsolateError);
      }

      final boot = _WorkerIsolateBoot(
        hostPort: _hostPort!.sendPort,
        scriptUrl: _resolvedUrl!,
        source: _resolvedSource!,
        scriptType: options.type.wireName,
        name: options.name,
        modules: _resolvedModules,
        importScripts: _resolvedImports,
        maxMessageBytes: options.maxMessageBytes,
        fetchTimeoutMs: options.fetchTimeout.inMilliseconds,
        maxFetchResponseBytes: options.maxFetchResponseBytes,
        enableFetch: options.enableFetch,
        userAgent: options.userAgent,
        maxBatchFrames: options.maxBatchFrames,
      );

      _startupTimer = Timer(options.startupTimeout, () {
        if (_startCompleter.isCompleted) return;
        final err = WorkerStartTimeoutException(options.startupTimeout);
        _completeStartError(err);
        _emitError(WorkerError.fromObject(err));
        terminate();
      });

      final poolSlot = _poolSlot;
      if (poolSlot != null) {
        if (!poolSlot.startJob(this, boot)) {
          throw StateError('Worker pool slot is not ready');
        }
        return;
      }

      _isolate = await Isolate.spawn<_WorkerIsolateBoot>(
        _workerIsolateEntry,
        boot,
        debugName: 'rb-worker-${options.name}',
        onError: _isolateErrorPort!.sendPort,
        onExit: _isolateExitPort!.sendPort,
      );
      _isolateCounted = true;
      _markIsolateStarted();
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
        throw WorkerLoadException('Worker script loader failed for $url: $e');
      }
      if (loaded == null) {
        throw WorkerLoadException('Worker script loader returned null for $url');
      }
      if (workerUtf8ByteLength(loaded) > options.maxScriptBytes) {
        throw WorkerLoadException('Worker script exceeds maxScriptBytes');
      }
      return loaded;
    }
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw WorkerLoadException(
          'Cannot load worker script "$url" without a custom scriptLoader');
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
        throw WorkerLoadException(
            'Worker script HTTP ${response.statusCode} for $url');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(options.fetchTimeout)) {
        bytes.add(chunk);
        if (bytes.length > options.maxScriptBytes) {
          throw WorkerLoadException('Worker script exceeds maxScriptBytes');
        }
      }
      return utf8.decode(bytes.takeBytes(), allowMalformed: true);
    } on WorkerLoadException {
      rethrow;
    } catch (e) {
      throw WorkerLoadException('Worker script fetch failed for $url: $e');
    } finally {
      client.close(force: true);
    }
  }

  void _completeStartError(Object error) {
    if (!_startCompleter.isCompleted) {
      _startCompleter.completeError(error);
    }
  }

  void _onHostMessage(Object? raw) {
    if (WorkerHandshake.isHandshake(raw)) {
      _handleHandshake(Map<Object?, Object?>.from(raw as Map));
      return;
    }
    if (raw is Map && raw['_rbPoolDone'] == true) {
      if (_poolSlot != null) _finalizeExit('job-done');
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
          const WorkerError(message: 'Worker isolate did not start');
      _completeStartError(WorkerLoadException(err.toString()));
      _emitError(err);
      _finalizeExit('handshake-failed');
      return;
    }
    _commandPort = handshake.commandPort;
    final queued = List<Map<String, Object?>>.of(_queuedFrames);
    _queuedFrames.clear();
    if (queued.isNotEmpty) _sendTransportFrames(queued);
    if (!_startCompleter.isCompleted) {
      _startCompleter.complete();
    }
    _emit(WorkerEvent.online());
    onOnline?.call();
  }

  bool _enqueueSend(Map<String, Object?> frame) {
    if (_pendingSend.length >= options.maxQueuedMessages) {
      _metrics.dropped++;
      return false;
    }
    _pendingSend.add(frame);
    if (!_sendScheduled) {
      _sendScheduled = true;
      scheduleMicrotask(_flushPendingSends);
    }
    return true;
  }

  void _flushPendingSends() {
    _sendScheduled = false;
    if (_pendingSend.isEmpty) return;
    final frames = List<Map<String, Object?>>.of(_pendingSend);
    _pendingSend.clear();
    if (_closed || _commandPort == null) {
      _metrics.dropped += frames.length;
      return;
    }
    _sendTransportFrames(frames);
  }

  void _sendTransportFrames(List<Map<String, Object?>> frames) {
    if (frames.isEmpty) return;
    final port = _commandPort;
    if (port == null) {
      _metrics.dropped += frames.length;
      return;
    }
    final maxBatch = options.maxBatchFrames > 0 ? options.maxBatchFrames : 1;
    var offset = 0;
    while (offset < frames.length) {
      final end =
          (offset + maxBatch < frames.length) ? offset + maxBatch : frames.length;
      final chunk = frames.sublist(offset, end);
      try {
        if (chunk.length == 1) {
          port.send(chunk.first);
        } else {
          port.send(makeWorkerBatchFrame(chunk));
        }
        _metrics.batches++;
        _metrics.rounds++;
        _metrics.framesOut += chunk.length;
        for (final frame in chunk) {
          _metrics.bytesOut += estimateWorkerTransportFrameBytes(frame);
          final b = frame['binary'];
          if (b is num) _metrics.binaryPayloads += b.toInt();
        }
      } catch (_) {
        _metrics.dropped += chunk.length;
      }
      offset = end;
    }
  }

  void _handleResponse(WorkerResponse response) {
    switch (response.type) {
      case 'message':
        _metrics.messagesIn++;
        _emitMessage(response.payload);
        break;
      case 'error':
        final error = response.error ??
            WorkerError(
              message: '${response.payload ?? 'Worker error'}',
            );
        _emitError(error);
        break;
      case 'close':
        final reason = response.payload is Map
            ? (response.payload as Map)['reason']?.toString()
            : null;
        _emitClose(reason ?? 'closed');
        break;
      case 'online':
        _emit(WorkerEvent.online());
        onOnline?.call();
        break;
      case 'ack':
      case 'pong':
        break;
      default:
        if (!response.ok) {
          _emitError(response.error ??
              WorkerError(message: 'Worker response error (${response.type})'));
        }
        break;
    }
  }

  void _emitMessage(Object? data) {
    if (_closed && _closeEmitted) return;
    final event = WorkerEvent.message(data ?? null);
    _emit(event);
    onMessage?.call(event.data);
  }

  void _emitError(WorkerError error) {
    if (_closed && _closeEmitted) return;
    _emit(WorkerEvent.errorEvent(error));
    onError?.call(error);
  }

  void _emitClose(String reason) {
    if (_closeEmitted) return;
    _closed = true;
    _closeEmitted = true;
    _emit(WorkerEvent.close(reason: reason));
    onClose?.call();
    _commandPort = null;
    _cancelTimers();
    if (!_exitCompleter.isCompleted) {
      // If the isolate closed itself it exits naturally; keep `done` tied to
      // the actual isolate exit, with a short fallback kill.
      _forceKillTimer?.cancel();
      _forceKillTimer = Timer(options.shutdownGrace * 4, () {
        _killIsolate();
        _finalizeExit(reason);
      });
    }
  }

  void _emit(WorkerEvent event) {
    _eventHistory.add(event);
    if (_eventHistory.length > 512) {
      _eventHistory.removeRange(0, _eventHistory.length - 512);
    }
    if (!_eventController.isClosed) _eventController.add(event);
    if (event.type == WorkerEventType.message &&
        !_messageController.isClosed) {
      _messageController.add(event.data);
    }
    if (event.type == WorkerEventType.error &&
        event.error != null &&
        !_errorController.isClosed) {
      _errorController.add(event.error!);
    }
  }

  void _onIsolateError(Object? raw) {
    String message = 'Worker isolate error';
    String? stack;
    if (raw is List && raw.isNotEmpty) {
      message = '${raw[0]}';
      if (raw.length > 1) stack = '${raw[1]}';
    }
    final error = WorkerError(name: 'IsolateError', message: message, stack: stack);
    if (!_startCompleter.isCompleted) {
      _completeStartError(WorkerLoadException(message));
    }
    _emitError(error);
  }

  void _onPoolIsolateExit(String message) {
    if (!_startCompleter.isCompleted) {
      _completeStartError(WorkerLoadException(message));
    }
    if (!_closed) {
      _emitError(WorkerError(name: 'IsolateError', message: message));
    }
    _finalizeExit('exited');
  }

  void _onIsolateExit(Object? _) {
    _cancelTimers();
    final wasClosed = _closeEmitted;
    if (!_startCompleter.isCompleted) {
      _completeStartError(
          WorkerLoadException('Worker isolate exited before ready'));
    }
    if (!wasClosed) {
      _emitClose('exited');
    }
    _finalizeExit('exited');
  }

  void _finalizeExit(String reason) {
    if (_finalized) return;
    _finalized = true;
    _cancelTimers();
    _metrics.dropped += _queuedFrames.length + _pendingSend.length;
    _queuedFrames.clear();
    _pendingSend.clear();
    _sendScheduled = false;
    if (_isolateCounted) {
      _isolateCounted = false;
      _markIsolateStopped();
    }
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
    final slot = _poolSlot;
    if (slot != null) slot.onWorkerFinished(this);
    if (!_exitCompleter.isCompleted) _exitCompleter.complete();
    // Give queued stream events a chance to deliver before closing.
    scheduleMicrotask(() {
      if (!_eventController.isClosed) _eventController.close();
      if (!_messageController.isClosed) _messageController.close();
      if (!_errorController.isClosed) _errorController.close();
    });
  }

  void _cancelTimers() {
    _startupTimer?.cancel();
    _startupTimer = null;
    _forceKillTimer?.cancel();
    _forceKillTimer = null;
  }

  void _killIsolate() {
    final slot = _poolSlot;
    if (slot != null) {
      slot.abortActiveJob(this);
      return;
    }
    final isolate = _isolate;
    if (isolate != null) {
      try {
        isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
    }
  }

  /// Sends a `postMessage` payload to the worker thread.
  ///
  /// The value is cloned synchronously with [encodeWorkerValue]; non-cloneable
  /// Dart values throw [WorkerDataCloneException] and oversized messages throw
  /// [WorkerMessageTooLargeException].  Calling this before [start] throws a
  /// [StateError]; calling it after close/terminate is a no-op, mirroring the
  /// browser's silently-discarded postMessage behaviour.
  void postMessage(Object? data, {List<String> transferables = const <String>[]}) {
    if (_closed) {
      _metrics.dropped++;
      return;
    }
    if (!_started) {
      throw StateError('Worker has not been started');
    }
    final request = WorkerRequest(
      id: _nextRequestId++,
      type: 'postMessage',
      payload: data,
      transferables: transferables,
    );
    final frame = encodeWorkerRequestTransportFrame(request,
        maxFrameBytes: options.maxMessageBytes);
    if (_commandPort != null) {
      if (!_enqueueSend(frame)) return;
    } else if (!_closeEmitted) {
      if (_queuedFrames.length >= options.maxQueuedMessages) {
        _metrics.dropped++;
        return;
      }
      _queuedFrames.add(frame);
    } else {
      _metrics.dropped++;
      return;
    }
    _metrics.messagesOut++;
  }

  /// Terminates the worker.
  ///
  /// A `terminate` request is sent best-effort so an idle isolate can dispose
  /// its `BrowserEngine` handle, and the isolate is hard-killed after
  /// [WorkerOptions.shutdownGrace] (immediately if the isolate has not started
  /// or is stuck in JavaScript).  `done` completes when the isolate exits.
  void terminate() {
    if (_closed && _isolate == null && _poolSlot == null) return;
    final alreadyClosed = _closeEmitted;
    if (!_closed && _commandPort != null) {
      _flushPendingSends();
    }
    final port = _commandPort;
    _closed = true;
    _completeStartError(StateError('Worker terminated before start completed'));
    if (!alreadyClosed) {
      _emitClose('terminated');
    }
    if (port != null) {
      try {
        final frame = encodeWorkerRequestTransportFrame(
          WorkerRequest(id: _nextRequestId++, type: 'terminate'),
          maxFrameBytes: options.maxMessageBytes,
        );
        port.send(frame);
      } catch (_) {}
    }
    final slot = _poolSlot;
    if (slot != null) {
      if (slot.activeWorker == this) {
        _forceKillTimer?.cancel();
        _forceKillTimer = Timer(options.shutdownGrace, () {
          if (!_finalized) {
            slot.abortActiveJob(this);
            _finalizeExit('terminated');
          }
        });
      } else if (slot.isWarmingOrIdleFor(this)) {
        _finalizeExit('terminated');
      } else if (!_exitCompleter.isCompleted && port == null) {
        _finalizeExit('terminated');
      }
      return;
    }
    if (_isolate == null) {
      _finalizeExit('terminated');
      return;
    }
    _forceKillTimer?.cancel();
    _forceKillTimer = Timer(options.shutdownGrace, () {
      _killIsolate();
      // onExit normally fires promptly after kill; fall back in case it does
      // not arrive on this platform.
      Timer(const Duration(milliseconds: 100), () {
        if (!_exitCompleter.isCompleted) _finalizeExit('terminated');
      });
    });
  }

  /// Convenience alias that terminates and waits for isolate exit.
  Future<void> dispose() async {
    terminate();
    await done;
  }
}

// ---------------------------------------------------------------------------
// Optional warm isolate pool
// ---------------------------------------------------------------------------

/// Optional pool of warm worker isolates.
///
/// Each slot owns one long-lived Dart isolate.  While idle, the isolate keeps
/// a fresh `BrowserEngine`/Boa realm with the Worker prelude already evaluated
/// so acquiring a worker avoids the isolate spawn and realm/prelude startup
/// cost.  Jobs never share a realm: after a job finishes the old engine is
/// disposed and a brand-new engine/prelude is prepared before the slot is
/// handed out again, so JavaScript globals, prototype mutations and timers
/// cannot leak between jobs.
class IsolateWorkerPool {
  /// Maximum number of isolate slots (active + warming + idle).
  final int maxWorkers;

  /// Default worker options applied to acquired workers unless overridden in
  /// [acquire].
  final WorkerOptions options;

  /// Maximum number of fully warmed idle slots retained for reuse.
  final int maxIdle;

  IsolateWorkerPool({
    this.maxWorkers = 4,
    this.options = const WorkerOptions(),
    int? maxIdle,
  }) : maxIdle = maxIdle ?? maxWorkers {
    if (maxWorkers <= 0) {
      throw ArgumentError.value(maxWorkers, 'maxWorkers', 'must be > 0');
    }
  }

  final ReceivePort _poolPort = ReceivePort();
  bool _listening = false;
  bool _disposed = false;
  int _nextSlotId = 1;
  final Map<int, _IsolateWorkerPoolSlot> _slots = {};
  final List<_IsolateWorkerPoolSlot> _idle = [];
  final List<Completer<_IsolateWorkerPoolSlot>> _slotWaiters = [];
  final List<_PoolWarmWaiter> _warmWaiters = [];
  int _spawnedIsolates = 0;
  int _openIsolates = 0;
  int _reuseCount = 0;
  final WorkerMetricsAccumulator _foldedMetrics = WorkerMetricsAccumulator();

  bool get isDisposed => _disposed;

  /// Number of warm, immediately acquirable slots.
  int get idleCount => _idle
      .where((slot) => slot.ready && !slot.dead && slot.activeWorker == null)
      .length;

  /// Number of slots currently running a worker job.
  int get activeCount =>
      _slots.values.where((slot) => slot.activeWorker != null).length;

  /// Total isolate slots that have not been disposed/killed yet.
  int get openIsolateCount => _openIsolates;

  /// Total isolates spawned over the lifetime of this pool.
  int get spawnedIsolates => _spawnedIsolates;

  /// Number of jobs that reused an isolate slot that had already completed a
  /// previous job (fresh realm each time).
  int get reuseCount => _reuseCount;

  /// Aggregate metrics of active + finished pooled workers.
  WorkerMetrics get metrics {
    final out = _foldedMetrics.snapshot();
    var spawnMs = out.spawnMs;
    var initMs = out.initMs;
    var messagesIn = out.messagesIn;
    var messagesOut = out.messagesOut;
    var bytesIn = out.bytesIn;
    var bytesOut = out.bytesOut;
    var rounds = out.rounds;
    var dropped = out.dropped;
    var framesIn = out.framesIn;
    var framesOut = out.framesOut;
    var batches = out.batches;
    var binaryPayloads = out.binaryPayloads;
    var fetchRequests = out.fetchRequests;
    for (final slot in _slots.values) {
      final worker = slot.activeWorker;
      if (worker == null) continue;
      final m = worker.metrics;
      if (m.spawnMs > spawnMs) spawnMs = m.spawnMs;
      if (m.initMs > initMs) initMs = m.initMs;
      messagesIn += m.messagesIn;
      messagesOut += m.messagesOut;
      bytesIn += m.bytesIn;
      bytesOut += m.bytesOut;
      rounds += m.rounds;
      dropped += m.dropped;
      framesIn += m.framesIn;
      framesOut += m.framesOut;
      batches += m.batches;
      binaryPayloads += m.binaryPayloads;
      fetchRequests += m.fetchRequests;
    }
    return WorkerMetrics(
      spawnMs: spawnMs,
      initMs: initMs,
      messagesIn: messagesIn,
      messagesOut: messagesOut,
      bytesIn: bytesIn,
      bytesOut: bytesOut,
      rounds: rounds,
      dropped: dropped,
      framesIn: framesIn,
      framesOut: framesOut,
      batches: batches,
      binaryPayloads: binaryPayloads,
      fetchRequests: fetchRequests,
    );
  }

  void _ensureListening() {
    if (_listening || _disposed) return;
    _listening = true;
    _poolPort.listen(_onSlotMessage);
  }

  void _foldWorkerMetrics(WorkerMetrics m) {
    if (m.spawnMs > _foldedMetrics.spawnMs) {
      _foldedMetrics.spawnMs = m.spawnMs;
    }
    if (m.initMs > _foldedMetrics.initMs) {
      _foldedMetrics.initMs = m.initMs;
    }
    _foldedMetrics.messagesIn += m.messagesIn;
    _foldedMetrics.messagesOut += m.messagesOut;
    _foldedMetrics.bytesIn += m.bytesIn;
    _foldedMetrics.bytesOut += m.bytesOut;
    _foldedMetrics.rounds += m.rounds;
    _foldedMetrics.dropped += m.dropped;
    _foldedMetrics.framesIn += m.framesIn;
    _foldedMetrics.framesOut += m.framesOut;
    _foldedMetrics.batches += m.batches;
    _foldedMetrics.binaryPayloads += m.binaryPayloads;
    _foldedMetrics.fetchRequests += m.fetchRequests;
  }

  /// Pre-spawns and warms up to [count] isolate slots (bounded by
  /// [maxWorkers]).  Warm slots are ready for immediate [acquire] calls.
  Future<void> warmUp({int count = 1}) async {
    if (_disposed) {
      throw StateError('IsolateWorkerPool has been disposed');
    }
    _ensureListening();
    final target = count < 1 ? 1 : (count > maxWorkers ? maxWorkers : count);
    final waits = <Future<void>>[];
    while (_slots.values.where((slot) => !slot.dead).length < target) {
      final slot = _createSlot(reserveForAcquire: false);
      waits.add(slot.initialReady.future);
    }
    if (waits.isNotEmpty) await Future.wait(waits);
    if (idleCount < target) await waitForWarm(count: target);
  }

  /// Waits until at least [count] warm idle slots are available.
  Future<void> waitForWarm({int count = 1}) {
    if (_disposed) {
      return Future<void>.error(StateError('IsolateWorkerPool has been disposed'));
    }
    _ensureListening();
    final target = count < 1 ? 1 : (count > maxWorkers ? maxWorkers : count);
    if (idleCount >= target) return Future<void>.value();
    final waiter = _PoolWarmWaiter(target, Completer<void>());
    _warmWaiters.add(waiter);
    return waiter.completer.future;
  }

  void _notifyWarmWaiters() {
    if (_warmWaiters.isEmpty) return;
    final done = <_PoolWarmWaiter>[];
    for (final waiter in _warmWaiters) {
      if (idleCount >= waiter.count) done.add(waiter);
    }
    for (final waiter in done) {
      _warmWaiters.remove(waiter);
      if (!waiter.completer.isCompleted) waiter.completer.complete();
    }
  }

  _IsolateWorkerPoolSlot _createSlot({required bool reserveForAcquire}) {
    final id = _nextSlotId++;
    final slot = _IsolateWorkerPoolSlot(this, id);
    slot.reserved = reserveForAcquire;
    slot.reservedForAcquire = reserveForAcquire;
    _slots[id] = slot;

    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    slot.exitPort = exitPort;
    slot.errorPort = errorPort;
    exitPort.listen((_) => _handleSlotExit(slot));
    errorPort.listen((raw) {
      slot.lastError = '$raw';
      final worker = slot.activeWorker;
      if (worker != null) worker._onIsolateError(raw);
    });

    final init = _PooledIsolateInit(
      poolPort: _poolPort.sendPort,
      slotId: id,
    );
    slot.counted = true;
    _spawnedIsolates++;
    _openIsolates++;
    IsolateWorker._markIsolateStarted();
    Isolate.spawn<_PooledIsolateInit>(
      _pooledWorkerIsolateEntry,
      init,
      debugName: 'rb-worker-pool-$id',
      onError: errorPort.sendPort,
      onExit: exitPort.sendPort,
    ).then((isolate) {
      if (slot.dead || _disposed) {
        try {
          isolate.kill(priority: Isolate.immediate);
        } catch (_) {}
        return;
      }
      slot.isolate = isolate;
    }).catchError((Object e, StackTrace st) {
      _failSlot(slot, e, st);
    });
    return slot;
  }

  void _handleSlotExit(_IsolateWorkerPoolSlot slot) {
    if (slot.dead) {
      _closeSlotPorts(slot);
      return;
    }
    slot.dead = true;
    _closeSlotPorts(slot);
    _slotCleanupBookkeeping(slot);
    final worker = slot.activeWorker;
    if (worker != null) {
      slot.onWorkerFinished(worker);
      slot.activeWorker = null;
      worker._onPoolIsolateExit('Worker pool isolate exited unexpectedly');
    }
    if (!slot.initialReady.isCompleted) {
      slot.initialReady.completeError(StateError('Worker pool slot exited'));
    }
    _slots.remove(slot.id);
    _idle.remove(slot);
    if (_slotWaiters.isNotEmpty && !_disposed) {
      _createSlot(reserveForAcquire: false);
    }
    _failSlotWaitersIfDisposed();
  }

  void _slotCleanupBookkeeping(_IsolateWorkerPoolSlot slot) {
    if (slot.counted) {
      slot.counted = false;
      if (_openIsolates > 0) _openIsolates--;
      IsolateWorker._markIsolateStopped();
    }
  }

  void _closeSlotPorts(_IsolateWorkerPoolSlot slot) {
    try {
      slot.exitPort?.close();
    } catch (_) {}
    try {
      slot.errorPort?.close();
    } catch (_) {}
    slot.exitPort = null;
    slot.errorPort = null;
  }

  void _failSlot(_IsolateWorkerPoolSlot slot, Object error, StackTrace st) {
    if (slot.dead) return;
    slot.dead = true;
    slot.reserved = false;
    _closeSlotPorts(slot);
    _slotCleanupBookkeeping(slot);
    _slots.remove(slot.id);
    _idle.remove(slot);
    if (!slot.initialReady.isCompleted) {
      slot.initialReady.completeError(error);
    }
    for (final waiter in _warmWaiters) {
      if (!waiter.completer.isCompleted) {
        waiter.completer.completeError(error);
      }
    }
    _warmWaiters.clear();
  }

  void _onSlotMessage(Object? raw) {
    if (raw is! Map) return;
    if (raw['tag'] != 'rbWorkerPool') return;
    final slotId = raw['slot'];
    final slot = slotId is num ? _slots[slotId.toInt()] : null;
    if (slot == null || slot.dead) return;
    final event = raw['event'];
    if (event == 'ready') {
      final error = raw['error'];
      if (error != null) {
        _failSlot(slot, StateError('$error'), StackTrace.current);
        return;
      }
      final port = raw['port'];
      if (port is! SendPort) {
        _failSlot(slot, StateError('Pool slot did not send a job port'),
            StackTrace.current);
        return;
      }
      slot.jobStartPort = port;
      slot.ready = true;
      final init = raw['initMs'];
      if (init is num) slot.lastInitMs = init.toDouble();
      if (!slot.everReady) {
        slot.everReady = true;
        if (!slot.initialReady.isCompleted) slot.initialReady.complete();
      }
      _onSlotReady(slot);
    }
  }

  void _onSlotReady(_IsolateWorkerPoolSlot slot) {
    if (_disposed || slot.shuttingDown) return;
    if (slot.reservedForAcquire) {
      // The creator (acquire) will consume this initial slot directly.
      slot.reservedForAcquire = false;
      return;
    }
    if (_slotWaiters.isNotEmpty) {
      final waiter = _slotWaiters.removeAt(0);
      slot.reserved = true;
      slot.reservedForAcquire = false;
      if (!waiter.isCompleted) waiter.complete(slot);
      return;
    }
    slot.reserved = false;
    if (!_idle.contains(slot) && _idle.length < maxIdle) {
      _idle.add(slot);
    }
    _notifyWarmWaiters();
  }

  void _failSlotWaitersIfDisposed() {
    if (!_disposed) return;
    for (final waiter in _slotWaiters) {
      if (!waiter.isCompleted) {
        waiter.completeError(StateError('IsolateWorkerPool has been disposed'));
      }
    }
    _slotWaiters.clear();
  }

  Future<_IsolateWorkerPoolSlot> _reserveSlot() async {
    if (_disposed) {
      throw StateError('IsolateWorkerPool has been disposed');
    }
    _ensureListening();

    while (_idle.isNotEmpty) {
      final slot = _idle.removeLast();
      if (slot.ready &&
          !slot.dead &&
          slot.activeWorker == null &&
          !slot.shuttingDown) {
        slot.reserved = true;
        return slot;
      }
    }

    final live = _slots.values.where((slot) => !slot.dead).length;
    if (live < maxWorkers) {
      final slot = _createSlot(reserveForAcquire: true);
      await slot.initialReady.future;
      if (slot.dead) {
        throw StateError('Worker pool slot failed to start');
      }
      slot.reserved = true;
      slot.reservedForAcquire = false;
      return slot;
    }

    final completer = Completer<_IsolateWorkerPoolSlot>();
    _slotWaiters.add(completer);
    return completer.future;
  }

  /// Acquires a warm pooled worker for a single job.  Dispose the returned
  /// worker to release the pool slot for its next (fresh-realm) job.
  Future<IsolateWorker> acquire({
    required String scriptUrl,
    String? source,
    Future<String?> Function(String url)? scriptLoader,
    Map<String, String> importScripts = const <String, String>{},
    Map<String, String> modules = const <String, String>{},
    WorkerOptions? options,
  }) async {
    if (_disposed) {
      throw StateError('IsolateWorkerPool has been disposed');
    }
    final slot = await _reserveSlot();
    if (_disposed) {
      slot.reserved = false;
      throw StateError('IsolateWorkerPool has been disposed');
    }
    final worker = IsolateWorker._pooled(
      scriptUrl: scriptUrl,
      source: source,
      scriptLoader: scriptLoader,
      importScripts: importScripts,
      modules: modules,
      options: options ?? this.options,
      slot: slot,
    );
    worker._metrics.initMs = slot.lastInitMs;
    try {
      await worker.start();
      return worker;
    } catch (e) {
      if (slot.activeWorker == worker) {
        slot.activeWorker = null;
      }
      slot.reserved = false;
      if (slot.ready && !slot.dead && !_disposed) {
        _onSlotReady(slot);
      }
      rethrow;
    }
  }

  /// Acquires a worker, runs [action], and always disposes/releases it.
  Future<T> run<T>({
    required String scriptUrl,
    String? source,
    Future<String?> Function(String url)? scriptLoader,
    Map<String, String> importScripts = const <String, String>{},
    Map<String, String> modules = const <String, String>{},
    WorkerOptions? options,
    required Future<T> Function(IsolateWorker worker) action,
  }) async {
    final worker = await acquire(
      scriptUrl: scriptUrl,
      source: source,
      scriptLoader: scriptLoader,
      importScripts: importScripts,
      modules: modules,
      options: options,
    );
    try {
      return await action(worker);
    } finally {
      await worker.dispose();
    }
  }

  Future<void> dispose() async {
    if (_disposed && _slots.isEmpty && !_listening) return;
    _disposed = true;
    for (final waiter in _warmWaiters) {
      if (!waiter.completer.isCompleted) {
        waiter.completer.completeError(
            StateError('IsolateWorkerPool has been disposed'));
      }
    }
    _warmWaiters.clear();
    _failSlotWaitersIfDisposed();

    final slots = List<_IsolateWorkerPoolSlot>.of(_slots.values);
    final activeWorkers = <IsolateWorker>[];
    for (final slot in slots) {
      slot.shuttingDown = true;
      final port = slot.jobStartPort;
      if (port != null) {
        try {
          port.send(<String, Object?>{'type': 'poolShutdown'});
        } catch (_) {}
      }
      final worker = slot.activeWorker;
      if (worker != null) activeWorkers.add(worker);
    }

    for (final worker in activeWorkers) {
      try {
        await worker.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {
        worker._killIsolate();
      }
    }

    for (final slot in slots) {
      if (slot.dead) continue;
      if (!slot.initialReady.isCompleted) {
        slot.initialReady.completeError(StateError('IsolateWorkerPool disposed'));
      }
      slot.dead = true;
      try {
        slot.isolate?.kill(priority: Isolate.immediate);
      } catch (_) {}
      _closeSlotPorts(slot);
      _slotCleanupBookkeeping(slot);
      slot.activeWorker = null;
    }
    _slots.clear();
    _idle.clear();
    if (_listening) {
      try {
        _poolPort.close();
      } catch (_) {}
      _listening = false;
    }
  }
}

class _PoolWarmWaiter {
  final int count;
  final Completer<void> completer;
  _PoolWarmWaiter(this.count, this.completer);
}

class _IsolateWorkerPoolSlot {
  final IsolateWorkerPool pool;
  final int id;
  Isolate? isolate;
  ReceivePort? exitPort;
  ReceivePort? errorPort;
  SendPort? jobStartPort;
  final Completer<void> initialReady = Completer<void>();
  IsolateWorker? activeWorker;
  String? lastError;
  double lastInitMs = 0;
  int jobsRun = 0;
  bool jobStarted = false;
  bool ready = false;
  bool everReady = false;
  bool dead = false;
  bool reserved = false;
  bool reservedForAcquire = false;
  bool shuttingDown = false;
  bool counted = false;

  _IsolateWorkerPoolSlot(this.pool, this.id);

  bool startJob(IsolateWorker worker, _WorkerIsolateBoot boot) {
    if (dead ||
        !ready ||
        shuttingDown ||
        jobStartPort == null ||
        activeWorker != null) {
      return false;
    }
    if (jobsRun > 0) pool._reuseCount++;
    jobsRun++;
    jobStarted = true;
    ready = false;
    reserved = false;
    activeWorker = worker;
    try {
      jobStartPort!.send(<String, Object?>{
        'type': 'poolStartJob',
        'boot': boot,
      });
      return true;
    } catch (_) {
      activeWorker = null;
      return false;
    }
  }

  void onWorkerFinished(IsolateWorker worker) {
    final active = activeWorker;
    if (active != null) {
      pool._foldWorkerMetrics(active.metrics);
      if (identical(active, worker)) activeWorker = null;
    } else if (identical(activeWorker, worker)) {
      activeWorker = null;
    }
    if (!jobStarted) {
      reserved = false;
      return;
    }
    jobStarted = false;
    reserved = false;
    ready = false;
  }

  bool isWarmingOrIdleFor(IsolateWorker worker) => !identical(activeWorker, worker);

  void abortActiveJob(IsolateWorker worker) {
    if (activeWorker != null && !identical(activeWorker, worker)) return;
    final isolate = this.isolate;
    if (isolate != null) {
      try {
        isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
    }
    pool._handleSlotExit(this);
  }
}

class _PooledIsolateInit {
  final SendPort poolPort;
  final int slotId;
  const _PooledIsolateInit({required this.poolPort, required this.slotId});
}

void _sendPoolSlotEvent(
  _PooledIsolateInit init,
  String event, {
  SendPort? port,
  double? initMs,
  String? error,
}) {
  try {
    init.poolPort.send(<String, Object?>{
      'tag': 'rbWorkerPool',
      'slot': init.slotId,
      'event': event,
      if (port != null) 'port': port,
      if (initMs != null) 'initMs': initMs,
      if (error != null) 'error': error,
    });
  } catch (_) {}
}

Future<void> _pooledWorkerIsolateEntry(_PooledIsolateInit init) async {
  final jobPort = ReceivePort();
  BrowserEngine? warmEngine;
  var warmInitMs = 0.0;
  var busy = false;
  var shuttingDown = false;

  void closeWarmEngine() {
    final engine = warmEngine;
    warmEngine = null;
    if (engine != null) {
      try {
        engine.dispose();
      } catch (_) {}
    }
  }

  double prepareWarmEngine() {
    final watch = Stopwatch()..start();
    final engine = BrowserEngine.open();
    engine.setUrl('about:blank');
    engine.loadHtml('<!doctype html><html><head></head><body></body></html>');
    final preludeOut = engine.jsEval(_workerPrelude);
    if (preludeOut.startsWith('Error:')) {
      try {
        engine.dispose();
      } catch (_) {}
      throw StateError('Worker prelude failed: $preludeOut');
    }
    final preludeErr = engine.jsLastError();
    if (preludeErr.isNotEmpty) {
      try {
        engine.dispose();
      } catch (_) {}
      throw StateError('Worker prelude failed: $preludeErr');
    }
    warmEngine = engine;
    watch.stop();
    return watch.elapsedMicroseconds / 1000.0;
  }

  void announceReady() {
    _sendPoolSlotEvent(
      init,
      'ready',
      port: jobPort.sendPort,
      initMs: warmInitMs,
    );
  }

  jobPort.listen((raw) {
    if (raw is! Map) return;
    final type = raw['type'];
    if (type == 'poolShutdown') {
      shuttingDown = true;
      if (!busy) {
        closeWarmEngine();
        try {
          jobPort.close();
        } catch (_) {}
      }
      return;
    }
    if (type != 'poolStartJob') return;
    if (busy || shuttingDown) return;
    final boot = raw['boot'];
    if (boot is! _WorkerIsolateBoot) {
      _sendPoolSlotEvent(init, 'ready', error: 'Invalid pooled worker boot');
      return;
    }
    final engine = warmEngine;
    if (engine == null) {
      _sendPoolSlotEvent(init, 'ready', error: 'Pooled worker engine unavailable');
      return;
    }
    warmEngine = null;
    busy = true;
    final commandPort = ReceivePort();
    late _WorkerIsolateRuntime runtime;
    runtime = _WorkerIsolateRuntime(
      boot: boot,
      engine: engine,
      commandPort: commandPort,
      preloaded: true,
      onDisposed: () {
        try {
          boot.hostPort.send(<String, Object?>{'_rbPoolDone': true});
        } catch (_) {}
        busy = false;
        scheduleMicrotask(() {
          if (shuttingDown) {
            try {
              jobPort.close();
            } catch (_) {}
            return;
          }
          try {
            warmInitMs = prepareWarmEngine();
            announceReady();
          } catch (e) {
            _sendPoolSlotEvent(init, 'ready',
                error: 'Failed to prewarm worker pool slot: $e');
            closeWarmEngine();
            try {
              jobPort.close();
            } catch (_) {}
          }
        });
      },
    );
    commandPort.listen(runtime.handleCommand);
    runtime.initialize().catchError((Object e, StackTrace st) {
      final err = WorkerError.fromObject(e, st);
      if (!runtime.handshakeSent) {
        try {
          boot.hostPort.send(WorkerHandshake(
            ready: WorkerResponse.failure(0, 'error', err),
          ).toWire());
        } catch (_) {}
      } else {
        runtime.sendError(err);
        runtime.sendClose('fatal');
      }
      runtime.dispose();
    });
  });

  try {
    warmInitMs = prepareWarmEngine();
    announceReady();
  } catch (e) {
    _sendPoolSlotEvent(init, 'ready',
        error: 'Failed to initialize worker pool slot: $e');
    closeWarmEngine();
    try {
      jobPort.close();
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// Isolate entry + runtime
// ---------------------------------------------------------------------------

class _WorkerIsolateBoot {
  final SendPort hostPort;
  final String scriptUrl;
  final String source;
  final String scriptType;
  final String name;
  final Map<String, String> modules;
  final Map<String, String> importScripts;
  final int maxMessageBytes;
  final int fetchTimeoutMs;
  final int maxFetchResponseBytes;
  final bool enableFetch;
  final String userAgent;
  final int maxBatchFrames;

  const _WorkerIsolateBoot({
    required this.hostPort,
    required this.scriptUrl,
    required this.source,
    required this.scriptType,
    required this.name,
    required this.modules,
    required this.importScripts,
    required this.maxMessageBytes,
    required this.fetchTimeoutMs,
    required this.maxFetchResponseBytes,
    required this.enableFetch,
    required this.userAgent,
    this.maxBatchFrames = 128,
  });
}

void _workerIsolateEntry(_WorkerIsolateBoot boot) async {
  final commandPort = ReceivePort();
  BrowserEngine? engine;
  final engineWatch = Stopwatch()..start();
  try {
    engine = BrowserEngine.open();
  } catch (e, st) {
    final err = WorkerError.fromObject(e, st);
    boot.hostPort.send(WorkerHandshake(
      ready: WorkerResponse.failure(0, 'error', err),
    ).toWire());
    commandPort.close();
    return;
  }
  engineWatch.stop();

  final runtime = _WorkerIsolateRuntime(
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

class _WorkerIsolateRuntime {
  final _WorkerIsolateBoot boot;
  final BrowserEngine engine;
  final ReceivePort commandPort;
  final double _baseInitMs;
  final bool _preloaded;
  final void Function()? _onDisposed;
  SendPort get hostPort => boot.hostPort;

  HttpClient? _httpClient;
  Timer? _pumpTimer;
  bool _pumpRunning = false;
  bool _pumpAgain = false;
  bool _flushBusy = false;
  bool _disposed = false;
  bool _closedByJs = false;
  bool _closeSent = false;
  bool _handshakeSent = false;
  double initMs = 0;
  int rounds = 0;

  bool get handshakeSent => _handshakeSent;

  _WorkerIsolateRuntime({
    required this.boot,
    required this.engine,
    required this.commandPort,
    double baseInitMs = 0,
    bool preloaded = false,
    void Function()? onDisposed,
  })  : _baseInitMs = baseInitMs,
        _preloaded = preloaded,
        _onDisposed = onDisposed;

  Future<void> initialize() async {
    final initWatch = Stopwatch()..start();
    engine.setUrl(boot.scriptUrl);
    if (!_preloaded) {
      engine.loadHtml('<!doctype html><html><head></head><body></body></html>');
      final preludeOut = engine.jsEval(_workerPrelude);
      if (preludeOut.startsWith('Error:')) {
        throw StateError('Worker prelude failed: $preludeOut');
      }
      final preludeErr = engine.jsLastError();
      if (preludeErr.isNotEmpty) {
        throw StateError('Worker prelude failed: $preludeErr');
      }
    }

    final isModule = boot.scriptType == 'module';
    for (final entry in boot.modules.entries) {
      engine.addModule(entry.key, entry.value);
    }
    if (isModule) {
      engine.addModule(boot.scriptUrl, boot.source);
    }

    var scriptOk = true;
    if (isModule) {
      final envOut = engine.jsEval(
        '__rbWorkerSetEnv(${jsonEncode(boot.scriptUrl)}, '
        '${jsonEncode(boot.importScripts)}, ${jsonEncode(boot.scriptUrl)})',
      );
      if (envOut.startsWith('Error:')) {
        throw StateError('Worker environment setup failed: $envOut');
      }
      final beforeLogs = _logCount();
      final moduleOut = engine.jsEval(
          '__rbWorkerBootModule(${jsonEncode(boot.scriptUrl)})');
      if (moduleOut.startsWith('Error:')) {
        scriptOk = false;
        _recordExternalError('Error', moduleOut);
      }
      final newErrors = _moduleErrorsSince(beforeLogs);
      if (newErrors.isNotEmpty) {
        scriptOk = false;
        for (final line in newErrors) {
          _recordExternalError('Error', line);
        }
      }
    } else {
      final urlJson = jsonEncode(boot.scriptUrl);
      final importsJson = jsonEncode(boot.importScripts);
      final sourceJson = jsonEncode(boot.source);
      final bootOut = engine.jsEval(
        '(function(){var r=__rbWorkerSetEnv($urlJson, $importsJson, $urlJson);'
        'if(r!=="ok") return "Error: Worker environment setup failed: "+r;'
        'return __rbWorkerBootClassic($sourceJson);})()',
      );
      if (bootOut.startsWith('Error: Worker environment setup failed')) {
        throw StateError('Worker environment setup failed: $bootOut');
      } else if (bootOut.startsWith('Error:')) {
        scriptOk = false;
        _recordExternalError('Error', bootOut);
      } else {
        try {
          final decoded = jsonDecode(bootOut);
          if (decoded is Map && decoded['ok'] == false) scriptOk = false;
        } catch (_) {}
      }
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
          'url': boot.scriptUrl,
          'name': boot.name,
          'type': boot.scriptType,
          'initMs': initMs,
        },
      ),
    ).toWire());

    _flushOutbox();
    if (_closedByJs) {
      _shutdownFromClose();
      return;
    }
    unawaited(_pump());
  }

  int _logCount() {
    try {
      final decoded = jsonDecode(engine.jsLogs());
      return decoded is List ? decoded.length : 0;
    } catch (_) {
      return 0;
    }
  }

  List<String> _moduleErrorsSince(int beforeCount) {
    final out = <String>[];
    try {
      final decoded = jsonDecode(engine.jsLogs());
      if (decoded is List && decoded.length > beforeCount) {
        for (final item in decoded.skip(beforeCount)) {
          final text = '$item';
          if (text.contains('ERROR module')) out.add(text);
        }
      }
    } catch (_) {}
    final lastErr = engine.jsLastError();
    if (lastErr.isNotEmpty) out.add(lastErr);
    return out;
  }

  void _recordExternalError(String name, String message, [String? stack]) {
    try {
      engine.jsEval(
        '__rbWorkerRecordExternalError(${jsonEncode(name)}, ${jsonEncode(message)}, ${jsonEncode(stack ?? '')})',
      );
    } catch (_) {}
  }

  void handleCommand(Object? raw) {
    if (_disposed) return;
    try {
      final frames = <Object?>[];
      if (isWorkerBatchFrame(raw)) {
        frames.addAll(decodeWorkerBatchFrames(raw));
      } else {
        frames.add(raw);
      }
      final deliveries = <Object?>[];
      for (final item in frames) {
        if (_disposed) return;
        if (isWorkerTransportFrame(item)) {
          final request = decodeWorkerRequestTransport(item,
              maxFrameBytes: boot.maxMessageBytes);
          if (request.type == 'postMessage') {
            deliveries.add(request.hasPayload ? request.payload : null);
            continue;
          }
          if (deliveries.isNotEmpty) {
            _deliverMessagePayloads(deliveries);
            deliveries.clear();
            if (_disposed) return;
          }
          _handleControlRequest(request.id, request.type);
        } else {
          final request = decodeWorkerRequestFrame(item,
              maxFrameBytes: boot.maxMessageBytes);
          if (request.type == 'postMessage') {
            deliveries.add(encodeWorkerTransportValue(request.payload).value);
            continue;
          }
          if (deliveries.isNotEmpty) {
            _deliverMessagePayloads(deliveries);
            deliveries.clear();
            if (_disposed) return;
          }
          _handleControlRequest(request.id, request.type);
        }
      }
      if (deliveries.isNotEmpty && !_disposed) {
        _deliverMessagePayloads(deliveries);
      }
    } catch (e, st) {
      sendError(WorkerError.fromObject(e, st));
    }
  }

  void _handleControlRequest(int id, String type) {
    if (_disposed) return;
    switch (type) {
      case 'ping':
        _send(WorkerResponse.success(id, 'pong'));
        break;
      case 'terminate':
      case 'shutdown':
        dispose();
        break;
      default:
        _send(WorkerResponse.failure(
          id,
          'error',
          WorkerError(
            name: 'WorkerProtocolError',
            message: 'Unknown worker request type "$type"',
          ),
        ));
        break;
    }
  }

  void _deliverMessagePayloads(List<Object?> payloads) {
    if (_disposed || _closedByJs || payloads.isEmpty) return;
    final maxBatch = boot.maxBatchFrames > 0 ? boot.maxBatchFrames : 1;
    var offset = 0;
    while (offset < payloads.length) {
      if (_disposed || _closedByJs) break;
      final end = (offset + maxBatch < payloads.length)
          ? offset + maxBatch
          : payloads.length;
      final chunk = payloads.sublist(offset, end);
      String out;
      try {
        final encoded = <String>[];
        for (final payload in chunk) {
          encoded.add(workerTransportToJsJson(payload));
        }
        rounds++;
        if (encoded.length == 1) {
          out = engine.jsEval('__rbWorkerDeliverValue(${encoded.first})');
        } else {
          out = engine.jsEval(
              '__rbWorkerDeliverBatch([${encoded.join(',')}])');
        }
      } catch (e, st) {
        sendError(WorkerError.fromObject(e, st));
        offset = end;
        continue;
      }
      if (out.startsWith('Error:')) {
        sendError(WorkerError(name: 'WorkerScriptError', message: out));
      }
      offset = end;
      if (out == 'closed') break;
    }
    _flushOutbox();
    if (_closedByJs) {
      _shutdownFromClose();
      return;
    }
    unawaited(_pump());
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

  void _flushOutbox() {
    if (_disposed || _flushBusy) return;
    _flushBusy = true;
    try {
      String rawOut;
      try {
        rawOut = engine.jsEval('__rbWorkerTakeOutbox()');
        rounds++;
      } catch (_) {
        return;
      }
      if (rawOut.isEmpty || rawOut.startsWith('Error:')) return;
      Object? decoded;
      try {
        decoded = jsonDecode(rawOut);
      } catch (_) {
        return;
      }
      if (decoded is! Map) return;
      final frames = <Map<String, Object?>>[];
      final posts = decoded['posts'];
      if (posts is List) {
        for (final post in posts) {
          try {
            final transportPayload = jsonValueToWorkerTransport(post);
            frames.add(encodeWorkerResponseTransportRaw(
              id: 0,
              type: 'message',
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
      final errors = decoded['errors'];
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
      if (decoded['closed'] == true) {
        _closedByJs = true;
      }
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

  Future<void> _pump() async {
    if (_disposed || _closedByJs) return;
    if (_pumpRunning) {
      _pumpAgain = true;
      return;
    }
    _pumpRunning = true;
    try {
      var guard = 0;
      do {
        _pumpAgain = false;
        guard++;
        if (_disposed || _closedByJs) break;

        _runDueTimers();
        _flushOutbox();
        if (_closedByJs) {
          _shutdownFromClose();
          return;
        }

        final requests = _drainRequests();
        if (requests.isNotEmpty) {
          for (final req in requests) {
            if (_disposed || _closedByJs) break;
            await _performRequest(req);
            _flushOutbox();
            if (_closedByJs) break;
          }
          _pumpAgain = true;
          _runDueTimers();
          _flushOutbox();
          if (_closedByJs) {
            _shutdownFromClose();
            return;
          }
        }
      } while (_pumpAgain && guard < 16 && !_disposed && !_closedByJs);
    } finally {
      _pumpRunning = false;
      if (!_disposed && !_closedByJs) _scheduleNextPump();
    }
  }

  void _scheduleNextPump() {
    if (_disposed || _closedByJs) return;
    _pumpTimer?.cancel();
    _pumpTimer = null;
    double nextMs;
    try {
      nextMs = engine.jsNextTimerMs();
    } catch (_) {
      return;
    }
    if (!nextMs.isFinite || nextMs < 0) return;
    final ms = nextMs.ceil().clamp(1, 3600000);
    _pumpTimer = Timer(Duration(milliseconds: ms), () {
      _pumpTimer = null;
      unawaited(_pump());
    });
  }

  Future<void> _performRequest(Map<String, dynamic> item) async {
    final id = (item['id'] as num?)?.toInt();
    if (id == null) return;
    if (!boot.enableFetch) {
      _resolveRequest(id, 0, '', 'fetch disabled in worker');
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
        throw WorkerLoadException('Unsupported fetch URL scheme ${uri.scheme}');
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
        } catch (_) {
          // Skip headers dart:io disallows (Host, Content-Length, ...).
        }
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
          throw WorkerLoadException(
              'Worker fetch response exceeds maxFetchResponseBytes');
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

  void _shutdownFromClose() {
    if (_disposed) return;
    sendClose('closed');
    dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pumpTimer?.cancel();
    _pumpTimer = null;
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
    try {
      _onDisposed?.call();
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

// ---------------------------------------------------------------------------
// WorkerGlobalScope prelude evaluated inside the worker isolate's Boa realm
// ---------------------------------------------------------------------------

const String _workerPrelude = r'''
(function(){
  // Force the modern Boa realm path: `rb-worker-prelude`
  var __g = globalThis;
  var __posts = [];
  var __errors = [];
  var __closed = false;
  var __scriptUrl = '';
  var __imports = Object.create(null);
  var __listeners = Object.create(null);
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
    var out = { name: 'Error', message: '', stack: '', filename: '', line: 0, column: 0 };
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
      if (e && typeof e === 'object' && e.__rbWorkerRecorded) return;
      if (e && typeof e === 'object') e.__rbWorkerRecorded = true;
    } catch (_) {}
    __errors.push(__cloneError(e));
    try {
      if (__origConsole && typeof __origConsole.error === 'function') {
        __origConsole.error('worker error: ' + (e && e.message ? e.message : String(e)));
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
  function __makeEvent(type, extra) {
    var ev = {
      type: String(type), target: null, currentTarget: null,
      defaultPrevented: false, cancelable: false,
      preventDefault: function() { this.defaultPrevented = true; },
      stopPropagation: function() {},
      stopImmediatePropagation: function() {}
    };
    if (extra) for (var k in extra) ev[k] = extra[k];
    return ev;
  }
  function __makeMessageEvent(type, data, origin, source) {
    try {
      if (__g.MessageEvent) {
        return new __g.MessageEvent(type, { data: data, origin: origin || '', lastEventId: '', ports: [], source: source || null });
      }
    } catch (_) {}
    return __makeEvent(type, { data: data, origin: origin || '', lastEventId: '', ports: [], source: source || null });
  }
  var scope = {
    onmessage: null,
    onmessageerror: null,
    onerror: null,
    _listeners: __listeners,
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
    postMessage: function(data, transfer) {
      if (__closed) return;
      var encoded = __encodeValue(data, [], 0);
      if (typeof encoded === 'undefined') encoded = null;
      __posts.push(encoded);
    },
    close: function() { __closed = true; },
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
        return Promise.reject(new Error('fetch is unavailable in this worker'));
      }
      var resolved = input;
      if (typeof input === 'string') {
        resolved = __resolveUrl(input, __scriptUrl);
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
        } catch (e) { __recordError(e); }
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
        } catch (e) { __recordError(e); }
      }, ms);
    },
    clearInterval: function(id) { if (__origClearInterval) __origClearInterval(id); },
    queueMicrotask: function(fn) {
      if (!__origQueueMicrotask || typeof fn !== 'function') return;
      __origQueueMicrotask(function() {
        try { fn(); } catch (e) { __recordError(e); }
      });
    },
    console: __origConsole,
    navigator: {
      userAgent: 'RustBrowser Worker',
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
    Headers: __g.Headers,
    Blob: __g.Blob,
    MessageEvent: __g.MessageEvent,
    Event: __g.Event,
    ErrorEvent: __g.ErrorEvent,
    CloseEvent: __g.CloseEvent,
    caches: (typeof caches !== 'undefined') ? caches : undefined,
    indexedDB: __g.indexedDB
  };
  scope.self = scope;
  scope.globalThis = scope;
  scope.window = undefined;
  scope.document = undefined;
  function __dispatch(type, ev) {
    ev.type = type; ev.target = scope; ev.currentTarget = scope;
    var direct = scope['on' + type];
    if (typeof direct === 'function') {
      try { direct.call(scope, ev); } catch (e) { __recordError(e); }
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
      try { ent.fn.call(scope, ev); } catch (e) { __recordError(e); }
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

  // Wire globals used by worker scripts and by module evaluation.
  try {
    __g.self = scope;
    __g.addEventListener = scope.addEventListener;
    __g.removeEventListener = scope.removeEventListener;
    __g.dispatchEvent = scope.dispatchEvent;
    __g.postMessage = scope.postMessage;
    __g.close = scope.close;
    __g.importScripts = scope.importScripts;
    __g.location = scope.location;
    if (__origFetch) __g.fetch = scope.fetch;
    try {
      Object.defineProperty(__g, 'onmessage', {
        configurable: true, enumerable: true,
        get: function() { return scope.onmessage; },
        set: function(v) { scope.onmessage = v; }
      });
      Object.defineProperty(__g, 'onerror', {
        configurable: true, enumerable: true,
        get: function() { return scope.onerror; },
        set: function(v) { scope.onerror = v; }
      });
    } catch (_) {}
  } catch (_) {}

  __g.__rbWorkerBootClassic = function(src) {
    __scriptUrl = String(__scriptUrl || '');
    try {
      __runSource(src);
      return JSON.stringify({ ok: true });
    } catch (e) {
      __recordError(e);
      return JSON.stringify({ ok: false });
    }
  };
  __g.__rbWorkerBootModule = function(url) {
    try {
      if (typeof __g.__rb_importModule === 'function') {
        __g.__rb_importModule(String(url));
      }
      return JSON.stringify({ ok: true });
    } catch (e) {
      __recordError(e);
      return JSON.stringify({ ok: false });
    }
  };
  __g.__rbWorkerSetEnv = function(url, imports, locationHref) {
    __scriptUrl = String(url || '');
    __imports = Object.create(null);
    if (imports && typeof imports === 'object') {
      var keys = Object.keys(imports);
      for (var i = 0; i < keys.length; i++) __imports[keys[i]] = String(imports[keys[i]]);
    }
    scope.location = __makeLocation(locationHref || __scriptUrl);
    try { __g.location = scope.location; } catch (_) {}
    return 'ok';
  };
  __g.__rbWorkerRecordExternalError = function(name, message, stack) {
    __errors.push({
      name: String(name || 'Error'),
      message: String(message || ''),
      stack: String(stack || ''),
      filename: '', line: 0, column: 0
    });
    return 'ok';
  };
  function __deliverWorkerMessage(data) {
    if (__closed) return 'closed';
    var decoded;
    try {
      decoded = __decodeValue(data);
    } catch (e) {
      __recordError(e);
      return 'error';
    }
    var ev = __makeMessageEvent('message', decoded, '', null);
    __dispatch('message', ev);
    return __closed ? 'closed' : 'ok';
  }
  __g.__rbWorkerDeliverValue = function(data) {
    return __deliverWorkerMessage(data);
  };
  __g.__rbWorkerDeliverBatch = function(values) {
    var status = 'ok';
    var len = values ? values.length : 0;
    for (var i = 0; i < len; i++) {
      if (__closed) return 'closed';
      var out = __deliverWorkerMessage(values[i]);
      if (out === 'error') status = 'error';
    }
    return __closed ? 'closed' : status;
  };
  __g.__rbWorkerDeliver = function(payloadJson) {
    var data;
    try {
      data = JSON.parse(String(payloadJson));
    } catch (e) {
      __recordError(e);
      return 'error';
    }
    return __deliverWorkerMessage(data);
  };
  __g.__rbWorkerTakeOutbox = function() {
    var posts = __posts.slice();
    __posts.length = 0;
    var errors = __errors.slice();
    __errors.length = 0;
    return JSON.stringify({ posts: posts, errors: errors, closed: __closed });
  };
})();
''';

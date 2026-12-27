// Realtime host networking for the Rust engine's JS WebSocket, EventSource
// (SSE) and Web Worker queues.
//
// The Rust engine parses/mutates page-side JS objects and queues host actions
// (connects, sends, closes). This bridge drains those queues, performs the
// actual dart:io networking, and pushes results back into the engine realm via
// the JS event FFI functions in `engine.dart`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../engine/engine.dart';
import 'page_loader.dart';

export '../engine/engine.dart' show RealtimeEngine;

/// Fetches a module worker script graph (`main URL -> source`) including its
/// static and dynamic string-import dependencies.
typedef WorkerModuleLoader = Future<Map<String, String>?> Function(String url);

const String kRealtimeUserAgent =
    'Mozilla/5.0 (Linux; Android 16; KB2003) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36 RustBrowser/0.1';

/// Resolves a page-provided URL against [baseUrl].
///
/// When [websocket] is true, `http`/`https` schemes are converted to
/// `ws`/`wss`; otherwise only `http`/`https` URLs are accepted. Returns null
/// for empty, unsupported, or scheme-less URLs without a usable base.
String? resolveRealtimeUrl(
  String baseUrl,
  String rawUrl, {
  bool websocket = false,
}) {
  var raw = rawUrl.trim();
  if (raw.isEmpty) return null;
  if (websocket) {
    final lower = raw.toLowerCase();
    if (lower.startsWith('http://')) {
      raw = 'ws://${raw.substring(7)}';
    } else if (lower.startsWith('https://')) {
      raw = 'wss://${raw.substring(8)}';
    }
  }
  Uri? uri = Uri.tryParse(raw);
  if (uri == null) return null;
  if (!uri.hasScheme) {
    final base = baseUrl.trim();
    if (base.isEmpty) return null;
    final parsedBase = Uri.tryParse(base);
    if (parsedBase == null) return null;
    try {
      uri = parsedBase.resolveUri(uri);
    } catch (_) {
      return null;
    }
  }
  var scheme = uri.scheme.toLowerCase();
  if (websocket) {
    if (scheme == 'http') scheme = 'ws';
    if (scheme == 'https') scheme = 'wss';
    if (scheme != 'ws' && scheme != 'wss') return null;
    if (uri.host.isEmpty) return null;
    return uri.replace(scheme: scheme).toString();
  }
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  return uri.replace(scheme: scheme).toString();
}

// ---------------------------------------------------------------------------
// Incremental Server-Sent Events parser
// ---------------------------------------------------------------------------

/// A single dispatched Server-Sent Event.
class SseEvent {
  final String event;
  final String data;
  final String lastEventId;
  final int? retryMs;

  const SseEvent({
    required this.event,
    required this.data,
    required this.lastEventId,
    this.retryMs,
  });

  @override
  String toString() =>
      'SseEvent(event: $event, data: ${jsonEncode(data)}, lastEventId: '
      '${jsonEncode(lastEventId)}, retryMs: $retryMs)';
}

/// Incremental parser for the `text/event-stream` wire format.
///
/// Feed arbitrary UTF-8 decoded chunks to [add]; complete events are returned
/// in order. Handles LF/CRLF/CR line endings (including splits across chunks),
/// a leading UTF-8 BOM, comments, multi-line `data:`, `event:`, `id:` and
/// `retry:` fields, and the single optional space after `:`.
class SseParser {
  String _buffer = '';
  String _eventName = '';
  final List<String> _dataLines = [];
  bool _started = false;
  String _lastEventId = '';
  int? _retryMs;

  /// Last event id seen on the stream (persists across events/reconnect).
  String get lastEventId => _lastEventId;

  /// Latest valid `retry:` value in milliseconds, if the server sent one.
  int? get retryMs => _retryMs;

  /// Clears buffered partial line/event state but keeps lastEventId/retry.
  void reset() {
    _buffer = '';
    _eventName = '';
    _dataLines.clear();
    _started = false;
  }

  /// Feeds [chunk] and returns any events completed by it.
  List<SseEvent> add(String chunk) {
    if (chunk.isEmpty) return const [];
    if (!_started) {
      _started = true;
      if (chunk.startsWith('\uFEFF')) chunk = chunk.substring(1);
    }
    _buffer += chunk;
    final events = <SseEvent>[];
    while (true) {
      final line = _takeLine();
      if (line == null) break;
      _processLine(line, events);
    }
    return events;
  }

  /// Alias for [add].
  List<SseEvent> addChunk(String chunk) => add(chunk);

  /// Alias for [add].
  List<SseEvent> feed(String chunk) => add(chunk);

  /// Flushes a trailing line terminator that was deferred waiting for a
  /// possible following LF. Does not dispatch an unterminated event.
  List<SseEvent> finish() {
    final events = <SseEvent>[];
    if (_buffer.endsWith('\r')) {
      final line = _buffer.substring(0, _buffer.length - 1);
      _buffer = '';
      _processLine(line, events);
    }
    _buffer = '';
    _eventName = '';
    _dataLines.clear();
    return events;
  }

  String? _takeLine() {
    var cr = -1;
    var lf = -1;
    for (var i = 0; i < _buffer.length; i++) {
      final c = _buffer.codeUnitAt(i);
      if (c == 0x0A) {
        lf = i;
        break;
      }
      if (c == 0x0D) {
        cr = i;
        break;
      }
    }
    if (cr >= 0) {
      if (cr == _buffer.length - 1) {
        // Could be the first half of CRLF split across chunks.
        return null;
      }
      final line = _buffer.substring(0, cr);
      final skip = _buffer.codeUnitAt(cr + 1) == 0x0A ? 2 : 1;
      _buffer = _buffer.substring(cr + skip);
      return line;
    }
    if (lf >= 0) {
      final line = _buffer.substring(0, lf);
      _buffer = _buffer.substring(lf + 1);
      return line;
    }
    return null;
  }

  void _processLine(String line, List<SseEvent> events) {
    if (line.isEmpty) {
      if (_dataLines.isNotEmpty) {
        final type = _eventName.isEmpty ? 'message' : _eventName;
        events.add(SseEvent(
          event: type,
          data: _dataLines.join('\n'),
          lastEventId: _lastEventId,
          retryMs: _retryMs,
        ));
      }
      _dataLines.clear();
      _eventName = '';
      return;
    }
    if (line.startsWith(':')) return; // comment
    final colon = line.indexOf(':');
    final String field;
    String value;
    if (colon < 0) {
      field = line;
      value = '';
    } else {
      field = line.substring(0, colon);
      value = line.substring(colon + 1);
      if (value.startsWith(' ')) value = value.substring(1);
    }
    switch (field) {
      case 'event':
        _eventName = value;
        break;
      case 'data':
        _dataLines.add(value);
        break;
      case 'id':
        if (!value.contains('\u0000')) _lastEventId = value;
        break;
      case 'retry':
        if (value.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(value)) {
          final parsed = int.tryParse(value);
          if (parsed != null && parsed >= 0) _retryMs = parsed;
        }
        break;
      default:
        break;
    }
  }
}

// ---------------------------------------------------------------------------
// Bridge
// ---------------------------------------------------------------------------

class _WsConnection {
  final int id;
  final String url;
  WebSocket? socket;
  StreamSubscription<dynamic>? subscription;
  bool closing = false;
  bool closeRequested = false;
  bool closed = false;
  int? requestedCloseCode;
  String? requestedCloseReason;

  _WsConnection(this.id, this.url);
}

class _SseConnection {
  final int id;
  final String url;
  final bool withCredentials;
  String lastEventId;
  final SseParser parser = SseParser();
  int? serverRetryMs;
  int attempt = 0;
  int generation = 0;
  bool closed = false;
  StreamSubscription<String>? subscription;
  HttpClient? client;
  Timer? retryTimer;

  _SseConnection({
    required this.id,
    required this.url,
    required this.withCredentials,
    required this.lastEventId,
  });
}

class _WorkerRecord {
  final int id;
  final String url;
  final String type;
  bool closed = false;

  _WorkerRecord({required this.id, required this.url, required this.type});
}

/// Wires the engine's WebSocket / SSE / Worker FFI queues to real dart:io
/// networking.
///
/// Call [start] once with the [RealtimeEngine], then either let the periodic
/// timer call [pumpOnce] or call it manually (e.g. from tests or the shell's
/// own engine timer). Call [dispose] before disposing the engine.
class RealtimeBridge {
  RealtimeEngine? _engine;
  Future<String?> Function(String url)? scriptLoader;
  final WorkerModuleLoader? moduleLoader;
  final String userAgent;
  final Duration pollInterval;
  final Duration connectTimeout;
  final int maxWebSockets;
  final int maxSseConnections;
  final int maxSseRetries;
  final Duration sseDefaultRetry;
  final Duration sseMaxRetryDelay;
  final int maxWorkerScriptBytes;
  final void Function(String message)? onLog;
  final void Function(int workerId, String data)? onWorkerPost;
  final void Function(int workerId, String message)? onWorkerError;
  final void Function(String url, int status, int bytes, String kind)?
      onNetworkEvent;

  String _baseUrl = '';
  String _pageUrl = '';
  Timer? _timer;
  bool _disposed = false;
  bool _started = false;

  final Map<int, _WsConnection> _webSockets = {};
  final Map<int, _SseConnection> _sseConnections = {};
  final Map<int, _WorkerRecord> _workers = {};
  final Map<String, String> _workerScriptCache = {};
  final Map<String, Future<String?>> _workerFetches = {};
  final Map<String, Map<String, String>> _workerModuleGraphCache = {};
  final Map<String, Future<Map<String, String>?>> _workerModuleGraphFetches =
      {};

  RealtimeBridge({
    RealtimeEngine? engine,
    this.scriptLoader,
    this.moduleLoader,
    this.userAgent = kRealtimeUserAgent,
    this.pollInterval = const Duration(milliseconds: 40),
    this.connectTimeout = const Duration(seconds: 15),
    this.maxWebSockets = 32,
    this.maxSseConnections = 32,
    this.maxSseRetries = 5,
    this.sseDefaultRetry = const Duration(seconds: 3),
    this.sseMaxRetryDelay = const Duration(seconds: 30),
    this.maxWorkerScriptBytes = 4 * 1024 * 1024,
    this.onLog,
    this.onWorkerPost,
    this.onWorkerError,
    this.onNetworkEvent,
  }) {
    _engine = engine;
  }

  /// Starts pumping [engine] and (by default) schedules a periodic timer.
  void start(
    RealtimeEngine engine, {
    String baseUrl = '',
    String? pageUrl,
    bool startTimer = true,
  }) {
    if (_disposed) return;
    _engine = engine;
    _baseUrl = baseUrl;
    _pageUrl = pageUrl ?? baseUrl;
    _started = true;
    if (startTimer) {
      _timer?.cancel();
      _timer = Timer.periodic(pollInterval, (_) {
        unawaited(pumpOnce());
      });
    }
  }

  /// Updates the page base/document URLs used to resolve relative requests.
  ///
  /// When the page changes (or [forceReset] is true, e.g. on a reload/new
  /// document), active realtime connections are closed because the engine's
  /// JS realm has been reset for the new document.
  void updatePageContext({
    required String baseUrl,
    String? pageUrl,
    bool forceReset = false,
  }) {
    final nextPage = pageUrl ?? baseUrl;
    final changed = baseUrl != _baseUrl || nextPage != _pageUrl;
    _baseUrl = baseUrl;
    _pageUrl = nextPage;
    if (changed || forceReset) _closeAllConnections();
  }

  /// Closes all active realtime connections without changing page context.
  void resetConnections() {
    _closeAllConnections();
  }

  /// Convenience alias for [updatePageContext].
  void setPageContext(String baseUrl,
      {String? pageUrl, bool forceReset = false}) {
    updatePageContext(
        baseUrl: baseUrl, pageUrl: pageUrl, forceReset: forceReset);
  }

  String get baseUrl => _baseUrl;
  String get pageUrl => _pageUrl;
  bool get isStarted => _started;
  int get activeWebSocketCount => _webSockets.length;
  int get activeSseCount => _sseConnections.length;

  void _log(String message) {
    onLog?.call(message);
  }

  List<dynamic> _decodeList(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) return decoded;
    } catch (_) {}
    return const [];
  }

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  String _cookieFor(RealtimeEngine engine, String url) {
    try {
      return engine.cookieHeader(url);
    } catch (_) {
      return '';
    }
  }

  bool _isBlocked(RealtimeEngine engine, String url, List<String> kinds) {
    for (final kind in kinds) {
      try {
        if (engine.shouldBlock(url, kind)) return true;
      } catch (_) {}
    }
    return false;
  }

  /// Drains all pending engine realtime queues and services active sockets.
  Future<void> pumpOnce() async {
    if (_disposed) return;
    final engine = _engine;
    if (engine == null) return;
    _drainWsRequests(engine);
    _processWsTraffic(engine);
    _drainSseRequests(engine);
    _processSseCloses(engine);
    _drainWorkerRequests(engine);
    _processWorkerTraffic(engine);
  }

  // -------------------------------------------------------------------------
  // WebSocket
  // -------------------------------------------------------------------------

  void _emitWsFailure(RealtimeEngine engine, int id, String message,
      {int code = 1006}) {
    engine.jsWsEvent(id, 'error', data: message);
    engine.jsWsEvent(id, 'close', data: '$code|${_sanitizeWsReason(message)}');
  }

  String _sanitizeWsReason(String reason) =>
      reason.replaceAll('\r', ' ').replaceAll('\n', ' ');

  int _validCloseCode(int code) {
    if (code == 1000 || (code >= 3000 && code <= 4999)) return code;
    return 1000;
  }

  String _clampWsReason(String reason) {
    if (reason.isEmpty) return '';
    var out = StringBuffer();
    var bytes = 0;
    for (final rune in reason.runes) {
      final s = String.fromCharCode(rune);
      final len = utf8.encode(s).length;
      if (bytes + len > 123) break;
      out.write(s);
      bytes += len;
    }
    return out.toString();
  }

  void _drainWsRequests(RealtimeEngine engine) {
    final raw = engine.jsDrainWsRequests();
    for (final item in _decodeList(raw)) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final rawUrl = '${item['url'] ?? ''}'.trim();
      final protocolsRaw = '${item['protocols'] ?? ''}';
      final resolved = resolveRealtimeUrl(_baseUrl, rawUrl, websocket: true);
      if (resolved == null) {
        _log('WebSocket invalid URL: ${jsonEncode(rawUrl)}');
        _emitWsFailure(engine, id, 'Invalid WebSocket URL');
        continue;
      }
      if (_isBlocked(engine, resolved, const ['connect', 'websocket'])) {
        _log('WebSocket blocked: $resolved');
        _emitWsFailure(engine, id, 'Blocked by extension rule');
        continue;
      }
      if (_webSockets.containsKey(id)) {
        _log('WebSocket duplicate id $id ignored');
        continue;
      }
      if (_webSockets.length >= maxWebSockets) {
        _log('WebSocket connection limit ($maxWebSockets) reached');
        _emitWsFailure(engine, id, 'WebSocket connection limit exceeded');
        continue;
      }
      final entry = _WsConnection(id, resolved);
      _webSockets[id] = entry;
      _connectWebSocket(engine, entry, protocolsRaw);
    }
  }

  void _connectWebSocket(
      RealtimeEngine engine, _WsConnection entry, String protocolsRaw) {
    final protocols = protocolsRaw
        .split(',')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList(growable: false);
    final headers = <String, String>{'User-Agent': userAgent};
    final cookie = _cookieFor(engine, entry.url);
    if (cookie.isNotEmpty) headers['Cookie'] = cookie;
    () async {
      try {
        final ws = await WebSocket.connect(
          entry.url,
          protocols: protocols.isEmpty ? null : protocols,
          headers: headers,
        ).timeout(connectTimeout);
        if (_disposed ||
            entry.closed ||
            !identical(_webSockets[entry.id], entry)) {
          try {
            await ws.close();
          } catch (_) {}
          return;
        }
        entry.socket = ws;
        if (entry.closeRequested) {
          final code = _validCloseCode(entry.requestedCloseCode ?? 1000);
          final reason = _clampWsReason(entry.requestedCloseReason ?? '');
          try {
            await ws.close(code, reason);
          } catch (_) {}
          _finishWs(engine, entry,
              code: entry.requestedCloseCode ?? 1000,
              reason: entry.requestedCloseReason ?? '');
          return;
        }
        engine.jsWsEvent(entry.id, 'open', data: ws.protocol ?? '');
        entry.subscription = ws.listen(
          (data) {
            if (_disposed || entry.closed) return;
            if (data is String) {
              engine.jsWsEvent(entry.id, 'message', data: data);
            } else if (data is List<int>) {
              engine.jsWsEvent(entry.id, 'message',
                  data: 'base64:${base64Encode(data)}');
            } else {
              engine.jsWsEvent(entry.id, 'message', data: '$data');
            }
          },
          onError: (Object error, StackTrace stack) {
            if (_disposed || entry.closed) return;
            engine.jsWsEvent(entry.id, 'error', data: '$error');
            _finishWs(engine, entry, code: 1006, reason: '$error');
          },
          onDone: () {
            if (_disposed || entry.closed) return;
            final code = ws.closeCode ?? entry.requestedCloseCode ?? 1006;
            final reason = ws.closeReason ?? entry.requestedCloseReason ?? '';
            _finishWs(engine, entry, code: code, reason: reason);
          },
          cancelOnError: false,
        );
      } catch (e) {
        if (_disposed ||
            entry.closed ||
            !identical(_webSockets[entry.id], entry)) {
          return;
        }
        if (entry.closeRequested) {
          _finishWs(engine, entry,
              code: entry.requestedCloseCode ?? 1006,
              reason: entry.requestedCloseReason ?? '',
              emitEvent: false);
        } else {
          engine.jsWsEvent(entry.id, 'error', data: '$e');
          _finishWs(engine, entry, code: 1006, reason: '$e');
        }
      }
    }();
  }

  void _finishWs(RealtimeEngine engine, _WsConnection entry,
      {required int code, required String reason, bool emitEvent = true}) {
    if (entry.closed) return;
    entry.closed = true;
    if (identical(_webSockets[entry.id], entry)) _webSockets.remove(entry.id);
    final sub = entry.subscription;
    entry.subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().then((_) {}, onError: (_) {}));
    }
    if (emitEvent && !_disposed) {
      engine.jsWsEvent(entry.id, 'close',
          data: '$code|${_sanitizeWsReason(reason)}');
    }
  }

  void _requestWsClose(_WsConnection entry, int code, String reason) {
    if (entry.closed || entry.closing) return;
    entry.closing = true;
    entry.requestedCloseCode = code;
    entry.requestedCloseReason = reason;
    final ws = entry.socket;
    if (ws == null) {
      entry.closeRequested = true;
      return;
    }
    try {
      unawaited(ws.close(_validCloseCode(code), _clampWsReason(reason)));
    } catch (_) {
      final engine = _engine;
      if (engine != null) {
        _finishWs(engine, entry, code: code, reason: reason);
      }
    }
  }

  void _sendWsData(_WsConnection entry, String data) {
    if (entry.closed || entry.closing) return;
    final ws = entry.socket;
    if (ws == null) return;
    try {
      ws.add(data);
    } catch (e) {
      _log('WebSocket send failed for ${entry.id}: $e');
    }
  }

  void _processWsTraffic(RealtimeEngine engine) {
    for (final item in _decodeList(engine.jsTakeWsSends())) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final entry = _webSockets[id];
      if (entry == null) continue;
      _sendWsData(entry, '${item['data'] ?? ''}');
    }
    for (final item in _decodeList(engine.jsDrainWsOutgoing())) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final entry = _webSockets[id];
      if (entry == null) continue;
      final kind = '${item['kind'] ?? ''}'.toLowerCase();
      if (kind == 'send') {
        _sendWsData(entry, '${item['data'] ?? ''}');
      } else if (kind == 'close') {
        final code = _asInt(item['code']) ?? 1000;
        final reason = '${item['data'] ?? ''}';
        _requestWsClose(entry, code, reason);
      }
    }
    for (final entry in _webSockets.values.toList(growable: false)) {
      if (entry.closed || entry.closing || entry.socket == null) continue;
      final state = engine.jsWsState(entry.id);
      if (state == 2) {
        _requestWsClose(entry, 1000, '');
      } else if (state == -1) {
        // Engine no longer tracks this socket (realm reset or socket already
        // dispatched as closed): close the host side silently.
        final ws = entry.socket;
        entry.closed = true;
        _webSockets.remove(entry.id);
        final sub = entry.subscription;
        entry.subscription = null;
        if (sub != null) {
          unawaited(sub.cancel().then((_) {}, onError: (_) {}));
        }
        if (ws != null) {
          try {
            unawaited(ws.close(1000, ''));
          } catch (_) {}
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // Server-Sent Events
  // -------------------------------------------------------------------------

  void _drainSseRequests(RealtimeEngine engine) {
    final raw = engine.jsDrainSseRequests();
    for (final item in _decodeList(raw)) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final rawUrl = '${item['url'] ?? ''}'.trim();
      final withCredentials = item['withCredentials'] == true;
      final lastEventId = '${item['lastEventId'] ?? ''}';
      final resolved = resolveRealtimeUrl(_baseUrl, rawUrl);
      if (resolved == null) {
        _log('SSE invalid URL: ${jsonEncode(rawUrl)}');
        engine.jsSseEvent(id, 'error', lastEventId: lastEventId);
        engine.jsSseEvent(id, 'close', lastEventId: lastEventId);
        continue;
      }
      if (_isBlocked(engine, resolved, const ['connect', 'eventstream'])) {
        _log('SSE blocked: $resolved');
        engine.jsSseEvent(id, 'error', lastEventId: lastEventId);
        engine.jsSseEvent(id, 'close', lastEventId: lastEventId);
        continue;
      }
      if (_sseConnections.containsKey(id)) {
        _log('SSE duplicate id $id ignored');
        continue;
      }
      if (_sseConnections.length >= maxSseConnections) {
        _log('SSE connection limit ($maxSseConnections) reached');
        engine.jsSseEvent(id, 'error', lastEventId: lastEventId);
        engine.jsSseEvent(id, 'close', lastEventId: lastEventId);
        continue;
      }
      final conn = _SseConnection(
        id: id,
        url: resolved,
        withCredentials: withCredentials,
        lastEventId: lastEventId,
      );
      _sseConnections[id] = conn;
      _startSse(engine, conn);
    }
  }

  HttpClient _newHttpClient() {
    final client = HttpClient();
    client.connectionTimeout = connectTimeout;
    client.autoUncompress = false;
    return client;
  }

  void _startSse(RealtimeEngine engine, _SseConnection conn) {
    if (_disposed || conn.closed) return;
    final generation = ++conn.generation;
    final client = _newHttpClient();
    conn.client = client;
    () async {
      try {
        final request = await client.getUrl(Uri.parse(conn.url));
        request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        request.headers.set(HttpHeaders.userAgentHeader, userAgent);
        final cookie = _cookieFor(engine, conn.url);
        if (cookie.isNotEmpty) {
          request.headers.set(HttpHeaders.cookieHeader, cookie);
        }
        if (conn.lastEventId.isNotEmpty) {
          request.headers.set('Last-Event-ID', conn.lastEventId);
        }
        final response = await request.close();
        if (_disposed || conn.closed || conn.generation != generation) {
          try {
            await response.drain<void>();
          } catch (_) {}
          client.close(force: true);
          return;
        }
        if (response.statusCode != 200) {
          try {
            await response.drain<void>();
          } catch (_) {}
          throw HttpException('SSE HTTP ${response.statusCode}',
              uri: Uri.parse(conn.url));
        }
        onNetworkEvent?.call(conn.url, response.statusCode, 0, 'sse');
        engine.jsSseEvent(conn.id, 'open', lastEventId: conn.lastEventId);
        conn.subscription =
            response.transform(const Utf8Decoder(allowMalformed: true)).listen(
          (chunk) {
            if (_disposed || conn.closed || conn.generation != generation) {
              return;
            }
            final events = conn.parser.add(chunk);
            if (conn.parser.retryMs != null) {
              conn.serverRetryMs = conn.parser.retryMs;
            }
            if (conn.parser.lastEventId != conn.lastEventId) {
              conn.lastEventId = conn.parser.lastEventId;
            }
            for (final ev in events) {
              if (_disposed || conn.closed) return;
              conn.lastEventId = ev.lastEventId;
              conn.attempt = 0;
              engine.jsSseEvent(
                conn.id,
                ev.event,
                data: ev.data,
                lastEventId: ev.lastEventId,
              );
            }
          },
          onError: (Object error, StackTrace stack) {
            _onSseAttemptEnded(engine, conn, generation, '$error');
          },
          onDone: () {
            _onSseAttemptEnded(engine, conn, generation, 'stream closed');
          },
          cancelOnError: false,
        );
      } catch (e) {
        if (_disposed || conn.closed || conn.generation != generation) {
          return;
        }
        _onSseAttemptEnded(engine, conn, generation, '$e');
      }
    }();
  }

  void _onSseAttemptEnded(
      RealtimeEngine engine, _SseConnection conn, int generation, String why) {
    if (_disposed || conn.closed || conn.generation != generation) {
      return;
    }
    conn.generation++;
    final sub = conn.subscription;
    conn.subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().then((_) {}, onError: (_) {}));
    }
    final client = conn.client;
    conn.client = null;
    if (client != null) {
      client.close(force: true);
    }
    conn.parser.reset();
    engine.jsSseEvent(conn.id, 'error', lastEventId: conn.lastEventId);
    if (_disposed || conn.closed) return;
    conn.attempt++;
    if (conn.attempt > maxSseRetries) {
      _log('SSE $conn.url gave up after ${conn.attempt} attempts: $why');
      final closing = conn;
      closing.closed = true;
      _sseConnections.remove(closing.id);
      engine.jsSseEvent(closing.id, 'close', lastEventId: closing.lastEventId);
      return;
    }
    final Duration delay;
    if (conn.serverRetryMs != null) {
      final ms = conn.serverRetryMs!
          .clamp(10, sseMaxRetryDelay.inMilliseconds)
          .toInt();
      delay = Duration(milliseconds: ms);
    } else {
      final baseMs = sseDefaultRetry.inMilliseconds;
      final scaled = baseMs * (1 << (conn.attempt - 1));
      final capped = scaled.clamp(10, sseMaxRetryDelay.inMilliseconds).toInt();
      delay = Duration(milliseconds: capped);
    }
    conn.retryTimer?.cancel();
    conn.retryTimer = Timer(delay, () {
      conn.retryTimer = null;
      if (_disposed || conn.closed) return;
      _startSse(engine, conn);
    });
  }

  void _processSseCloses(RealtimeEngine engine) {
    for (final item in _decodeList(engine.jsTakeSseCloses())) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final conn = _sseConnections.remove(id);
      if (conn != null) _closeSseConnection(conn, userInitiated: true);
    }
  }

  void _closeSseConnection(_SseConnection conn, {bool userInitiated = false}) {
    if (conn.closed) return;
    conn.closed = true;
    conn.generation++;
    conn.retryTimer?.cancel();
    conn.retryTimer = null;
    final sub = conn.subscription;
    conn.subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().then((_) {}, onError: (_) {}));
    }
    final client = conn.client;
    conn.client = null;
    if (client != null) client.close(force: true);
  }

  // -------------------------------------------------------------------------
  // Web Workers
  // -------------------------------------------------------------------------

  void _drainWorkerRequests(RealtimeEngine engine) {
    final raw = engine.jsDrainWorkerRequests();
    for (final item in _decodeList(raw)) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final rawUrl = '${item['url'] ?? ''}'.trim();
      final type = '${item['type'] ?? 'classic'}'.trim().toLowerCase();
      final resolved = resolveRealtimeUrl(_baseUrl, rawUrl);
      if (resolved == null) {
        final message = 'Worker invalid URL: ${jsonEncode(rawUrl)}';
        _log(message);
        onWorkerError?.call(id, message);
        continue;
      }
      if (_isBlocked(engine, resolved, const ['script', 'worker'])) {
        final message = 'Worker blocked: $resolved';
        _log(message);
        onWorkerError?.call(id, message);
        continue;
      }
      if (_workers.containsKey(id)) {
        _log('Worker duplicate id $id ignored');
        continue;
      }
      final record = _WorkerRecord(id: id, url: resolved, type: type);
      _workers[id] = record;
      _loadWorkerScript(engine, record);
    }
  }

  void _loadWorkerScript(RealtimeEngine engine, _WorkerRecord record) {
    if (record.type == 'module') {
      _loadWorkerModuleGraph(engine, record);
      return;
    }
    final url = record.url;
    final cached = _workerScriptCache[url];
    if (cached != null) {
      engine.jsWorkerScript(url, cached);
      return;
    }
    var future = _workerFetches[url];
    if (future == null) {
      future = _fetchWorkerScript(url);
      _workerFetches[url] = future;
      unawaited(future.then<void>((_) {
        _workerFetches.remove(url);
      }, onError: (_) {
        _workerFetches.remove(url);
      }));
    }
    unawaited(future.then<void>((source) {
      if (_disposed) return;
      if (source == null) {
        final message = 'Worker script fetch failed: $url';
        _log(message);
        onWorkerError?.call(record.id, message);
        return;
      }
      _workerScriptCache[url] = source;
      if (record.closed) return;
      engine.jsWorkerScript(url, source);
      onNetworkEvent?.call(url, 200, source.length, 'worker');
    }, onError: (Object e) {
      final message = 'Worker script fetch error for $url: $e';
      _log(message);
      onWorkerError?.call(record.id, message);
    }));
  }

  void _loadWorkerModuleGraph(RealtimeEngine engine, _WorkerRecord record) {
    final url = record.url;
    final cached = _workerModuleGraphCache[url];
    if (cached != null) {
      _registerWorkerModuleGraph(engine, url, cached);
      return;
    }
    var future = _workerModuleGraphFetches[url];
    if (future == null) {
      future = _fetchWorkerModuleGraph(url);
      _workerModuleGraphFetches[url] = future;
      unawaited(future.then<void>((_) {
        _workerModuleGraphFetches.remove(url);
      }, onError: (_) {
        _workerModuleGraphFetches.remove(url);
      }));
    }
    unawaited(future.then<void>((graph) {
      if (_disposed) return;
      if (graph == null || graph.isEmpty) {
        final message = 'Worker module graph fetch failed: $url';
        _log(message);
        onWorkerError?.call(record.id, message);
        return;
      }
      _workerModuleGraphCache[url] = Map<String, String>.unmodifiable(graph);
      if (record.closed) return;
      _registerWorkerModuleGraph(engine, url, graph);
      final mainSource = graph[url] ?? graph.values.first;
      onNetworkEvent?.call(url, 200, mainSource.length, 'worker');
    }, onError: (Object e) {
      final message = 'Worker module graph fetch error for $url: $e';
      _log(message);
      onWorkerError?.call(record.id, message);
    }));
  }

  Future<Map<String, String>?> _fetchWorkerModuleGraph(String url) async {
    final loader = moduleLoader;
    if (loader != null) {
      try {
        return await loader(url);
      } catch (e) {
        _log('Worker module loader error for $url: $e');
        return null;
      }
    }
    try {
      final engine = _engine;
      final browserEngine = engine is BrowserEngine ? engine : null;
      final pageUrl = _pageUrl.isNotEmpty ? _pageUrl : _baseUrl;
      final headers = <String, String>{};
      if (browserEngine == null && engine != null) {
        final cookie = _cookieFor(engine, url);
        if (cookie.isNotEmpty) headers['Cookie'] = cookie;
      }
      final graph = await PageLoader.fetchModuleGraphForWorker(
        url,
        engine: browserEngine,
        pageUrl: pageUrl.isNotEmpty ? pageUrl : null,
        headers: headers,
      );
      return graph.isEmpty ? null : graph;
    } catch (e) {
      _log('Worker module graph loader error for $url: $e');
      return null;
    }
  }

  bool _registerWorkerModuleSource(
    RealtimeEngine engine,
    String url,
    String source,
  ) {
    if (engine is BrowserEngine) {
      try {
        engine.addModule(url, source);
        return true;
      } catch (_) {}
    }
    try {
      final dynamic dynamicEngine = engine;
      dynamicEngine.addModule(url, source);
      return true;
    } catch (_) {}
    try {
      engine.jsWorkerScript(url, source);
    } catch (_) {}
    return false;
  }

  void _registerWorkerModuleGraph(
    RealtimeEngine engine,
    String mainUrl,
    Map<String, String> graph,
  ) {
    for (final entry in graph.entries) {
      _registerWorkerModuleSource(engine, entry.key, entry.value);
    }
    final mainSource =
        graph[mainUrl] ?? (graph.isNotEmpty ? graph.values.first : null);
    if (mainSource != null) {
      try {
        engine.jsWorkerScript(mainUrl, mainSource);
      } catch (e) {
        _log('Worker module registration failed for $mainUrl: $e');
      }
    }
  }

  Future<String?> _fetchWorkerScript(String url) async {
    final loader = scriptLoader;
    if (loader != null) {
      try {
        return await loader(url);
      } catch (e) {
        _log('Worker loader error for $url: $e');
        return null;
      }
    }
    final engine = _engine;
    if (engine is BrowserEngine) {
      final pageUrl = _pageUrl.isNotEmpty ? _pageUrl : _baseUrl;
      final source = await PageLoader.fetchWorkerScript(
        url,
        engine: engine,
        pageUrl: pageUrl.isNotEmpty ? pageUrl : null,
        maxBytes: maxWorkerScriptBytes,
      );
      if (source != null) return source;
      return null;
    }
    final client = _newHttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      if (engine != null) {
        final cookie = _cookieFor(engine, url);
        if (cookie.isNotEmpty) {
          request.headers.set(HttpHeaders.cookieHeader, cookie);
        }
      }
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        try {
          await response.drain<void>();
        } catch (_) {}
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length > maxWorkerScriptBytes) return null;
      }
      return utf8.decode(bytes, allowMalformed: true);
    } catch (e) {
      _log('Worker script HTTP error for $url: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  void _processWorkerTraffic(RealtimeEngine engine) {
    for (final item in _decodeList(engine.jsTakeWorkerPosts())) {
      if (item is! Map) continue;
      final workerId = _asInt(item['workerId']);
      if (workerId == null) continue;
      final data = '${item['data'] ?? ''}';
      onNetworkEvent?.call(
          _workers[workerId]?.url ?? '', 0, data.length, 'worker-post');
      if (onWorkerPost != null) {
        onWorkerPost!(workerId, data);
      } else {
        _log('Worker $workerId post (no worker runtime): $data');
      }
    }
    for (final item in _decodeList(engine.jsTakeWorkerCloses())) {
      if (item is! Map) continue;
      final id = _asInt(item['id']);
      if (id == null) continue;
      final record = _workers.remove(id);
      if (record != null) record.closed = true;
    }
  }

  // -------------------------------------------------------------------------
  // Lifecycle
  // -------------------------------------------------------------------------

  void _closeAllConnections() {
    for (final entry in _webSockets.values.toList(growable: false)) {
      entry.closed = true;
      final sub = entry.subscription;
      entry.subscription = null;
      if (sub != null) {
        unawaited(sub.cancel().then((_) {}, onError: (_) {}));
      }
      final ws = entry.socket;
      if (ws != null) {
        try {
          unawaited(ws.close(1000, ''));
        } catch (_) {}
      }
    }
    _webSockets.clear();
    for (final conn in _sseConnections.values.toList(growable: false)) {
      _closeSseConnection(conn);
    }
    _sseConnections.clear();
    for (final record in _workers.values) {
      record.closed = true;
    }
    _workers.clear();
  }

  /// Stops timers and closes all active WebSocket/SSE connections.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _closeAllConnections();
    _engine = null;
    _started = false;
  }
}

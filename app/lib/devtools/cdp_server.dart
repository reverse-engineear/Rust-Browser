// Minimal Chrome DevTools Protocol (CDP) subset over loopback HTTP + WebSocket.
//
// This is intentionally a small, honest subset: it exposes the endpoints and
// commands needed by external DevTools MCP / Playwright-style agents, backed by
// an McpBrowserSession (standalone headless engine, or the in-app bridge
// session adapter). It is NOT a full CDP implementation.
//
// Pure Dart: dart:io only, no third-party packages.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'mcp_tools.dart';

const String cdpProtocolVersion = '1.3';
const String cdpDefaultProduct = 'RustBrowser/0.1.0';
const String cdpDefaultUserAgent =
    'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/131.0.0.0 Safari/537.36 RustBrowser/0.1.0';

/// Browser-level CDP endpoint id metadata.
const List<String> cdpSupportedDomains = <String>[
  'Browser',
  'Target',
  'Page',
  'Runtime',
  'DOM',
  'CSS',
  'Debugger',
  'Fetch',
  'Storage',
  'Network',
  'Log',
  'Emulation',
  'Input',
];

/// Internal CDP JSON-RPC / command error.
class _CdpException implements Exception {
  final int code;
  final String message;

  const _CdpException(this.code, this.message);

  @override
  String toString() => '_CdpException($code): $message';
}

class _PendingFetch {
  final int clientId;
  final Completer<Map<String, dynamic>> completer;

  const _PendingFetch(this.clientId, this.completer);
}

class _CdpTab {
  final int index;
  final String title;
  final String url;
  final bool active;

  const _CdpTab({
    required this.index,
    required this.title,
    required this.url,
    required this.active,
  });

  String get id => 'TAB-${index + 1}';
}

String _randomToken(int bytes) {
  final rng = Random.secure();
  final data = List<int>.generate(bytes, (_) => rng.nextInt(256));
  return base64Url.encode(data).replaceAll('=', '');
}

/// Loopback HTTP + WebSocket Chrome DevTools Protocol subset server.
class CdpServer {
  final McpBrowserSession session;
  final int requestedPort;
  final void Function(String message)? onLog;
  final int maxClients;
  final int maxMessageBytes;
  final int maxScriptChars;
  final Duration commandTimeout;
  final String product;
  final String userAgent;
  final String protocolVersion;
  final String? _token;

  final Stopwatch _clock = Stopwatch()..start();
  final String _browserId = _randomToken(16);
  final Set<_CdpClient> _clients = <_CdpClient>{};

  HttpServer? _http;
  StreamSubscription<HttpRequest>? _subscription;
  Future<void> _serialized = Future<void>.value();
  int _sessionCounter = 0;

  CdpServer({
    required this.session,
    this.requestedPort = 9222,
    String? token,
    this.onLog,
    this.maxClients = 32,
    this.maxMessageBytes = 4 * 1024 * 1024,
    this.maxScriptChars = 65536,
    this.commandTimeout = const Duration(seconds: 30),
    this.product = cdpDefaultProduct,
    this.userAgent = cdpDefaultUserAgent,
    this.protocolVersion = cdpProtocolVersion,
  }) : _token = (token != null && token.trim().isNotEmpty)
            ? token.trim()
            : null {
    if (requestedPort < 0 || requestedPort > 65535) {
      throw ArgumentError.value(
          requestedPort, 'requestedPort', 'must be between 0 and 65535');
    }
    if (maxClients < 1) {
      throw ArgumentError.value(maxClients, 'maxClients', 'must be >= 1');
    }
    if (maxMessageBytes < 256) {
      throw ArgumentError.value(maxMessageBytes, 'maxMessageBytes', 'too small');
    }
    if (maxScriptChars < 1) {
      throw ArgumentError.value(maxScriptChars, 'maxScriptChars', 'must be >= 1');
    }
  }

  String? get token => _token;
  bool get authRequired => _token != null;
  String get browserId => _browserId;
  String get bindAddress => InternetAddress.loopbackIPv4.address;
  int get port => _http?.port ?? 0;
  bool get isRunning => _http != null;
  int get clientCount => _clients.length;

  String get httpEndpoint => 'http://$bindAddress:$port';
  String get versionEndpoint => '$httpEndpoint/json/version';
  String get listEndpoint => '$httpEndpoint/json/list';
  String get protocolEndpoint => '$httpEndpoint/json/protocol';
  String get wsBrowserEndpoint =>
      'ws://$bindAddress:$port/devtools/browser/$_browserId';
  String wsPageEndpoint(String targetId) =>
      'ws://$bindAddress:$port/devtools/page/$targetId';

  double timestampSeconds() => _clock.elapsedMicroseconds / 1000000.0;

  String nextSessionId() => 'S-${++_sessionCounter}-${_randomToken(6)}';

  Future<void> start() async {
    if (_http != null) return;
    final http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      requestedPort,
      shared: false,
    );
    _http = http;
    _subscription = http.listen(
      (request) {
        unawaited(_handleHttp(request));
      },
      onError: (Object error, StackTrace stack) {
        _log('CDP HTTP server error: $error');
      },
    );
    _log('CDP listening on $httpEndpoint '
        '(browser ws: $wsBrowserEndpoint)');
  }

  Future<void> stop({bool force = false}) async {
    final http = _http;
    final sub = _subscription;
    _http = null;
    _subscription = null;
    final clients = _clients.toList();
    _clients.clear();
    for (final client in clients) {
      await client.close();
    }
    await sub?.cancel();
    if (http != null) {
      await http.close(force: force);
    }
  }

  void _log(String message) {
    onLog?.call(message);
  }

  /// Serializes access to the single shared browser session.
  Future<T> _sync<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serialized = _serialized.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<List<_CdpTab>> _tabs() async {
    final raw = await session.tabsList();
    final listed = raw['tabs'];
    final tabs = <_CdpTab>[];
    final activeIndex = (raw['activeIndex'] as num?)?.toInt();
    if (listed is List) {
      for (var i = 0; i < listed.length; i++) {
        final item = listed[i];
        if (item is! Map) continue;
        tabs.add(_CdpTab(
          index: tabs.length,
          title: '${item['title'] ?? ''}',
          url: '${item['url'] ?? 'about:blank'}',
          active: item['active'] == true || activeIndex == i,
        ));
      }
    }
    if (tabs.isEmpty) {
      tabs.add(const _CdpTab(
        index: 0,
        title: 'New Tab',
        url: 'about:blank',
        active: true,
      ));
    }
    if (!tabs.any((t) => t.active)) {
      final first = tabs.first;
      tabs[0] = _CdpTab(
        index: first.index,
        title: first.title,
        url: first.url,
        active: true,
      );
    }
    return tabs;
  }

  int _activeIndexOf(List<_CdpTab> tabs) {
    for (final tab in tabs) {
      if (tab.active) return tab.index;
    }
    return 0;
  }

  int? _targetIndexFromId(String id, List<_CdpTab> tabs) {
    final match = RegExp(r'^TAB-(\d+)$').firstMatch(id);
    if (match == null) return null;
    final n = int.tryParse(match.group(1)!);
    if (n == null) return null;
    final index = n - 1;
    if (index < 0 || index >= tabs.length) return null;
    return index;
  }

  Map<String, dynamic> _targetInfo(_CdpTab tab, {bool attached = false}) =>
      <String, dynamic>{
        'targetId': tab.id,
        'type': 'page',
        'title': tab.title,
        'url': tab.url,
        'attached': attached,
        'canAccessOpener': false,
        'browserContextId': 'default',
      };

  Map<String, dynamic> _targetJson(_CdpTab tab) => <String, dynamic>{
        'description': '',
        'devtoolsFrontendUrl':
            'devtools://devtools/bundled/inspector.html?ws='
                '$bindAddress:$port/devtools/page/${tab.id}',
        'id': tab.id,
        'title': tab.title,
        'type': 'page',
        'url': tab.url,
        'webSocketDebuggerUrl': wsPageEndpoint(tab.id),
        'active': tab.active,
      };

  bool _isAuthorized(HttpRequest request) {
    final token = _token;
    if (token == null) return true;
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header != null) {
      final trimmed = header.trim();
      final space = trimmed.indexOf(' ');
      if (space > 0 &&
          trimmed.substring(0, space).toLowerCase() == 'bearer') {
        final provided = trimmed.substring(space + 1).trim();
        if (_constantTimeEquals(provided, token)) return true;
      }
    }
    final queryToken = request.uri.queryParameters['token'] ??
        request.uri.queryParameters['access_token'];
    if (queryToken != null && _constantTimeEquals(queryToken, token)) {
      return true;
    }
    return false;
  }

  bool _constantTimeEquals(String a, String b) {
    final ab = utf8.encode(a);
    final bb = utf8.encode(b);
    var diff = ab.length ^ bb.length;
    final n = ab.length < bb.length ? ab.length : bb.length;
    for (var i = 0; i < n; i++) {
      diff |= ab[i] ^ bb[i];
    }
    return diff == 0;
  }

  bool _isLoopbackHost(String? hostHeader) {
    if (hostHeader == null || hostHeader.trim().isEmpty) return false;
    var host = hostHeader.trim().toLowerCase();
    if (host.startsWith('[')) {
      final end = host.indexOf(']');
      if (end <= 1) return false;
      host = host.substring(1, end);
    } else {
      final colon = host.lastIndexOf(':');
      if (colon >= 0) host = host.substring(0, colon);
    }
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }

  bool _isAllowedOrigin(String? origin) {
    if (origin == null) return true;
    final trimmed = origin.trim().toLowerCase();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('devtools://') ||
        trimmed.startsWith('chrome-devtools://')) {
      return true;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    final host = uri.host.toLowerCase();
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }

  Future<void> _respondRaw(
    HttpResponse response,
    int status,
    String body, {
    String? contentType,
    Map<String, String>? headers,
  }) async {
    response.statusCode = status;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.set('X-Content-Type-Options', 'nosniff');
    if (contentType != null) {
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    }
    headers?.forEach(response.headers.set);
    if (body.isNotEmpty) response.add(utf8.encode(body));
    await response.close();
  }

  Future<void> _respondJson(
    HttpResponse response,
    int status,
    Object? value, {
    Map<String, String>? headers,
  }) =>
      _respondRaw(
        response,
        status,
        jsonEncode(value),
        contentType: 'application/json; charset=utf-8',
        headers: headers,
      );

  Future<void> _respondError(
    HttpResponse response,
    int status,
    String message, {
    Map<String, String>? headers,
  }) =>
      _respondJson(
        response,
        status,
        <String, dynamic>{'error': message},
        headers: headers,
      );

  Future<String> _readSmallBody(HttpRequest request) async {
    const maxBytes = 64 * 1024;
    if (request.contentLength > maxBytes) return '';
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in request) {
      total += chunk.length;
      if (total > maxBytes) return '';
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }

  Future<void> _handleHttp(HttpRequest request) async {
    final response = request.response;
    try {
      if (!_isLoopbackHost(request.headers.value(HttpHeaders.hostHeader))) {
        await _respondError(response, 400, 'Invalid Host header');
        return;
      }
      final origin = request.headers.value('origin');
      if (origin != null && !_isAllowedOrigin(origin)) {
        await _respondError(
            response, 403, 'Cross-origin requests are not allowed');
        return;
      }
      if (!_isAuthorized(request)) {
        await _respondError(
          response,
          401,
          'Unauthorized: missing or invalid token',
          headers: <String, String>{
            HttpHeaders.wwwAuthenticateHeader: 'Bearer realm="browser-cdp"',
          },
        );
        return;
      }

      final path = request.uri.path;
      final segments = request.uri.pathSegments;

      if (path.startsWith('/devtools/')) {
        await _handleWebSocketUpgrade(request, segments);
        return;
      }

      if (path == '/json' || path == '/json/list') {
        if (request.method != 'GET') {
          await _respondError(response, 405, 'Method not allowed: use GET',
              headers: <String, String>{HttpHeaders.allowHeader: 'GET'});
          return;
        }
        List<_CdpTab> tabs;
        try {
          tabs = await _sync(_tabs);
        } catch (_) {
          tabs = <_CdpTab>[
            const _CdpTab(
                index: 0, title: 'New Tab', url: 'about:blank', active: true),
          ];
        }
        await _respondJson(response, 200, <Map<String, dynamic>>[
          for (final tab in tabs) _targetJson(tab),
        ]);
        return;
      }

      if (path == '/json/version') {
        if (request.method != 'GET') {
          await _respondError(response, 405, 'Method not allowed: use GET',
              headers: <String, String>{HttpHeaders.allowHeader: 'GET'});
          return;
        }
        await _respondJson(response, 200, <String, dynamic>{
          'Browser': product,
          'Protocol-Version': protocolVersion,
          'User-Agent': userAgent,
          'V8-Version': 'Boa',
          'WebKit-Version': '537.36',
          'webSocketDebuggerUrl': wsBrowserEndpoint,
        });
        return;
      }

      if (path == '/json/protocol') {
        if (request.method != 'GET') {
          await _respondError(response, 405, 'Method not allowed: use GET',
              headers: <String, String>{HttpHeaders.allowHeader: 'GET'});
          return;
        }
        await _respondJson(response, 200, <String, dynamic>{
          'version': <String, dynamic>{'major': '1', 'minor': '3'},
          'domains': <Map<String, dynamic>>[
            for (final domain in cdpSupportedDomains)
              <String, dynamic>{
                'domain': domain,
                'description': 'Rust Browser CDP subset ($domain)',
                'experimental': false,
                'commands': <dynamic>[],
                'events': <dynamic>[],
                'types': <dynamic>[],
              },
          ],
        });
        return;
      }

      if (path == '/json/new') {
        if (request.method != 'GET' &&
            request.method != 'POST' &&
            request.method != 'PUT') {
          await _respondError(response, 405,
              'Method not allowed: use GET, POST or PUT',
              headers: <String, String>{
                HttpHeaders.allowHeader: 'GET, POST, PUT'
              });
          return;
        }
        String? requestedUrl = request.uri.queryParameters['url'];
        if (requestedUrl == null &&
            (request.method == 'POST' || request.method == 'PUT')) {
          final body = (await _readSmallBody(request)).trim();
          if (body.isNotEmpty) {
            try {
              final decoded = jsonDecode(body);
              if (decoded is Map && decoded['url'] is String) {
                requestedUrl = decoded['url'] as String;
              } else if (decoded is String) {
                requestedUrl = decoded;
              }
            } catch (_) {
              if (body.startsWith('http://') ||
                  body.startsWith('https://') ||
                  body.startsWith('about:')) {
                requestedUrl = body;
              }
            }
          }
        }
        final requested = requestedUrl?.trim() ?? '';
        try {
          _CdpTab createdTab = await _sync(() async {
            final res = await session.newTab(
                url: (requested.isEmpty || requested == 'about:blank')
                    ? null
                    : requested);
            final tabs = await _tabs();
            int idx = -1;
            final selected = res['selected'] ?? res['activeIndex'];
            if (selected is num) idx = selected.toInt();
            if (idx < 0 || idx >= tabs.length) {
              idx = _activeIndexOf(tabs);
            }
            return tabs[idx];
          });
          await _respondJson(response, 200, _targetJson(createdTab));
        } on McpToolException catch (e) {
          final status =
              e.message.contains('not available') ? 501 : 400;
          await _respondError(response, status, e.message);
        }
        return;
      }

      if (segments.length == 3 &&
          segments[0] == 'json' &&
          segments[1] == 'activate') {
        if (request.method != 'GET' && request.method != 'POST') {
          await _respondError(response, 405,
              'Method not allowed: use GET or POST',
              headers: <String, String>{HttpHeaders.allowHeader: 'GET, POST'});
          return;
        }
        final targetId = segments[2];
        try {
          final found = await _sync(() async {
            final tabs = await _tabs();
            final idx = _targetIndexFromId(targetId, tabs);
            if (idx == null) return false;
            await session.selectTab(idx);
            return true;
          });
          if (!found) {
            await _respondError(response, 404, 'No such target id: $targetId');
            return;
          }
          await _respondRaw(response, 200, 'Target activated',
              contentType: 'text/plain; charset=utf-8');
        } on McpToolException catch (e) {
          await _respondError(response, 400, e.message);
        }
        return;
      }

      if (segments.length == 3 &&
          segments[0] == 'json' &&
          segments[1] == 'close') {
        if (request.method != 'GET' && request.method != 'POST') {
          await _respondError(response, 405,
              'Method not allowed: use GET or POST',
              headers: <String, String>{HttpHeaders.allowHeader: 'GET, POST'});
          return;
        }
        final targetId = segments[2];
        try {
          final closed = await _sync(() async {
            final tabs = await _tabs();
            final idx = _targetIndexFromId(targetId, tabs);
            if (idx == null) return false;
            await session.closeTab(idx);
            return true;
          });
          if (!closed) {
            await _respondError(response, 404, 'No such target id: $targetId');
            return;
          }
          await _respondRaw(response, 200, 'Target is closing',
              contentType: 'text/plain; charset=utf-8');
        } on McpToolException catch (e) {
          final status =
              e.message.contains('not available') ? 501 : 400;
          await _respondError(response, status, e.message);
        }
        return;
      }

      await _respondError(response, 404, 'Not found');
    } catch (e) {
      _log('CDP HTTP handler error: $e');
      try {
        await _respondError(response, 500, 'Internal server error');
      } catch (_) {
        // Response already closed.
      }
    }
  }

  Future<void> _handleWebSocketUpgrade(
    HttpRequest request,
    List<String> segments,
  ) async {
    final response = request.response;
    if (segments.length != 3 || segments[0] != 'devtools') {
      await _respondError(response, 404, 'Not found');
      return;
    }
    final kind = segments[1];
    final id = segments[2];
    String? pageTargetId;
    if (kind == 'browser') {
      if (id != _browserId) {
        await _respondError(response, 404, 'No such browser id');
        return;
      }
    } else if (kind == 'page') {
      List<_CdpTab> tabs;
      try {
        tabs = await _sync(_tabs);
      } catch (_) {
        tabs = const <_CdpTab>[];
      }
      if (_targetIndexFromId(id, tabs) == null) {
        await _respondError(response, 404, 'No such target id: $id');
        return;
      }
      pageTargetId = id;
    } else {
      await _respondError(response, 404, 'Not found');
      return;
    }
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      await _respondError(response, 400, 'WebSocket upgrade required');
      return;
    }
    if (_clients.length >= maxClients) {
      await _respondError(response, 503, 'Too many CDP WebSocket clients');
      return;
    }
    WebSocket socket;
    try {
      socket = await WebSocketTransformer.upgrade(request);
    } catch (e) {
      _log('CDP WebSocket upgrade failed: $e');
      return;
    }
    final client = _CdpClient(
      server: this,
      socket: socket,
      pageTargetId: pageTargetId,
      id: ++_clientIdCounter,
    );
    _clients.add(client);
    client.start();
    _log('CDP WebSocket client #${client.id} connected '
        '(${pageTargetId == null ? 'browser' : 'page $pageTargetId'})');
  }

  int _clientIdCounter = 0;
  int _fetchIdCounter = 0;
  final Map<String, _PendingFetch> _pendingFetches =
      <String, _PendingFetch>{};

  bool get _anyClientFetchEnabled =>
      _clients.any((client) => !client.closed && client.fetchEnabled);

  Future<void> _syncFetchInterceptor() async {
    if (!session.supportsRequestInterception) return;
    if (_anyClientFetchEnabled) {
      await session.installRequestPausedHandler(_handleFetchRequestPaused);
    } else {
      await session.installRequestPausedHandler(null);
    }
  }

  Future<Map<String, dynamic>> _handleFetchRequestPaused(
    Map<String, dynamic> request,
  ) async {
    _CdpClient? owner;
    for (final client in _clients.toList()) {
      if (client.closed || !client.fetchEnabled) continue;
      if (client.matchesFetchRequest(request)) {
        owner = client;
        break;
      }
    }
    if (owner == null) return <String, dynamic>{'action': 'continue'};
    final requestId = 'fetch-${++_fetchIdCounter}';
    final completer = Completer<Map<String, dynamic>>();
    _pendingFetches[requestId] = _PendingFetch(owner.id, completer);
    owner._pendingFetchIds.add(requestId);
    final headers = <String, dynamic>{};
    final rawHeaders = request['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((key, value) => headers['$key'] = '$value');
    }
    owner.sendEvent('Fetch.requestPaused', <String, dynamic>{
      'requestId': requestId,
      'request': <String, dynamic>{
        'url': '${request['url'] ?? ''}',
        'method': '${request['method'] ?? 'GET'}',
        'headers': headers,
        if (request['postData'] != null)
          'postData': '${request['postData']}',
        if (request['postData'] != null) 'hasPostData': true,
        'initialPriority': 'High',
        'referrerPolicy': 'strict-origin-when-cross-origin',
        'mixedContentType': 'none',
      },
      'frameId': 'main',
      'resourceType': '${request['resourceType'] ?? 'Other'}',
    }, sessionId: owner.fetchSessionId);
    try {
      return await completer.future.timeout(commandTimeout);
    } on TimeoutException {
      return <String, dynamic>{'action': 'fail', 'errorReason': 'TimedOut'};
    } finally {
      _pendingFetches.remove(requestId);
      owner._pendingFetchIds.remove(requestId);
    }
  }

  Map<String, dynamic> _resolvePendingFetch(
    String requestId,
    Map<String, dynamic> decision,
  ) {
    final pending = _pendingFetches.remove(requestId);
    if (pending == null) {
      throw _CdpException(-32000, 'Invalid InterceptionId: $requestId');
    }
    _CdpClient? owner;
    for (final client in _clients) {
      if (client.id == pending.clientId) {
        owner = client;
        break;
      }
    }
    owner?._pendingFetchIds.remove(requestId);
    if (!pending.completer.isCompleted) pending.completer.complete(decision);
    return <String, dynamic>{};
  }

  void _cancelPendingFetch(String requestId, String reason) {
    final pending = _pendingFetches.remove(requestId);
    if (pending == null) return;
    if (!pending.completer.isCompleted) {
      pending.completer.complete(
          <String, dynamic>{'action': 'fail', 'errorReason': reason});
    }
  }

  void _broadcastTargetEvent(
    String method,
    Map<String, dynamic> params, {
    _CdpClient? except,
  }) {
    for (final client in _clients.toList()) {
      if (client == except || client.closed) continue;
      if (!client.browserEndpoint) continue;
      if (method == 'Target.targetCreated' &&
          !client.discoverTargets &&
          !client.autoAttach) {
        continue;
      }
      client.sendEvent(method, params);
    }
  }
}

/// Alias matching the file / MCP bridge naming style.
typedef BrowserCdpServer = CdpServer;

class _CdpClient {
  final CdpServer server;
  final WebSocket socket;
  final String? pageTargetId;
  final int id;

  late final StreamSubscription<dynamic> _sub;
  Timer? _pollTimer;
  Future<void> _queue = Future<void>.value();
  bool _closed = false;
  bool _flushing = false;

  bool pageEnabled = false;
  bool runtimeEnabled = false;
  bool networkEnabled = false;
  bool logEnabled = false;
  bool domEnabled = false;
  bool cssEnabled = false;
  bool debuggerEnabled = false;
  bool fetchEnabled = false;
  bool autoAttach = false;
  bool discoverTargets = false;

  List<Map<String, dynamic>> fetchPatterns = <Map<String, dynamic>>[];
  String? fetchSessionId;
  final Set<String> _pendingFetchIds = <String>{};
  final Map<int, String> _nodeSelectors = <int, String>{};
  final Map<String, String?> _objectGroups = <String, String?>{};

  bool debuggerPaused = false;
  String? _pausedCallFrameId;
  final Map<String, String> _scriptSources = <String, String>{};
  final Map<String, String> _scriptUrls = <String, String>{};
  int _scriptCounter = 0;
  int _breakpointCounter = 0;
  final Map<String, Map<String, dynamic>> _breakpoints =
      <String, Map<String, dynamic>>{};
  int _newDocScriptCounter = 0;
  final Map<String, String> _newDocScripts = <String, String>{};
  final Map<String, String> _newDocAdapterIds = <String, String>{};

  final Map<String, String> sessions = <String, String>{};
  final Map<String, dynamic> objects = <String, dynamic>{};
  int _nextObjectId = 1;

  final Map<String, int> _queryNodeIds = <String, int>{};
  int _nextQueryNodeId = 10000;

  final List<Map<String, dynamic>> _pendingEvents = <Map<String, dynamic>>[];
  List<String> _lastNetworkKeys = <String>[];
  int _networkReqCounter = 0;
  int _consoleEmitted = 0;
  String _loaderId = 'loader-1';
  int _loaderCounter = 0;
  Map<String, dynamic>? deviceMetrics;
  Map<String, dynamic>? userAgentOverride;

  _CdpClient({
    required this.server,
    required this.socket,
    required this.pageTargetId,
    required this.id,
  });

  bool get closed => _closed;
  bool get browserEndpoint => pageTargetId == null;

  void start() {
    _sub = socket.listen(
      (data) {
        if (_isFetchDecisionMessage(data)) {
          // Fetch.continueRequest/failRequest/fulfillRequest must bypass the
          // per-client command queue while a navigation is paused waiting for
          // the decision.
          unawaited(_handleRaw(data, fastFetch: true));
          return;
        }
        _queue = _queue.then((_) async {
          try {
            await _handleRaw(data);
          } catch (e) {
            server._log('CDP client #$id message handler error: $e');
          }
        });
      },
      onDone: () {
        _markClosed();
      },
      onError: (Object error, StackTrace stack) {
        server._log('CDP client #$id socket error: $error');
        _markClosed();
      },
      cancelOnError: false,
    );
    _pollTimer = Timer.periodic(const Duration(milliseconds: 80), (_) {
      if (_closed) return;
      if (networkEnabled || runtimeEnabled || logEnabled) {
        unawaited(_flushEvents());
      }
    });
  }

  bool _isFetchDecisionMessage(dynamic data) {
    String text;
    if (data is String) {
      text = data;
    } else if (data is List<int>) {
      try {
        text = utf8.decode(data, allowMalformed: false);
      } catch (_) {
        return false;
      }
    } else {
      return false;
    }
    if (!text.contains('Fetch.')) return false;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return false;
      final method = decoded['method'];
      return method == 'Fetch.continueRequest' ||
          method == 'Fetch.failRequest' ||
          method == 'Fetch.fulfillRequest';
    } catch (_) {
      return false;
    }
  }

  void _markClosed() {
    if (_closed) return;
    _closed = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    for (final requestId in _pendingFetchIds.toList()) {
      server._cancelPendingFetch(requestId, 'Aborted');
    }
    _pendingFetchIds.clear();
    server._clients.remove(this);
    if (server.isRunning) {
      unawaited(server._syncFetchInterceptor().catchError((_) {}));
    }
  }

  Future<void> close() async {
    if (_closed) {
      try {
        await _sub.cancel();
      } catch (_) {}
      return;
    }
    _markClosed();
    try {
      await _sub.cancel();
    } catch (_) {}
    try {
      await socket.close();
    } catch (_) {}
  }

  void _send(Map<String, dynamic> message) {
    if (_closed) return;
    try {
      if (socket.readyState != WebSocket.open) return;
      socket.add(jsonEncode(message));
    } catch (e) {
      _markClosed();
    }
  }

  void _sendResponse(Object? id, Map<String, dynamic> result,
      {String? sessionId}) {
    _send(<String, dynamic>{
      'id': id,
      'result': result,
      if (sessionId != null) 'sessionId': sessionId,
    });
  }

  void _sendError(Object? id, int code, String message,
      {Object? data, String? sessionId}) {
    _send(<String, dynamic>{
      'id': id,
      'error': <String, dynamic>{
        'code': code,
        'message': message,
        if (data != null) 'data': data,
      },
      if (sessionId != null) 'sessionId': sessionId,
    });
  }

  void sendEvent(String method, Map<String, dynamic> params,
      {String? sessionId}) {
    _send(<String, dynamic>{
      'method': method,
      'params': params,
      if (sessionId != null) 'sessionId': sessionId,
    });
  }

  void _queueEvent(String method, Map<String, dynamic> params,
      {String? sessionId}) {
    _pendingEvents.add(<String, dynamic>{
      'method': method,
      'params': params,
      if (sessionId != null) 'sessionId': sessionId,
    });
  }

  Future<void> _drainPendingEvents() async {
    if (_pendingEvents.isEmpty) return;
    final copy = List<Map<String, dynamic>>.from(_pendingEvents);
    _pendingEvents.clear();
    for (final event in copy) {
      _send(event);
    }
  }

  Future<void> _handleRaw(dynamic data, {bool fastFetch = false}) async {
    String text;
    if (data is String) {
      text = data;
    } else if (data is List<int>) {
      try {
        text = utf8.decode(data, allowMalformed: false);
      } on FormatException {
        _sendError(null, -32700, 'Parse error: invalid UTF-8');
        return;
      }
    } else {
      _sendError(null, -32600, 'Invalid Request: expected text frame');
      return;
    }
    if (text.length > server.maxMessageBytes) {
      _sendError(null, -32600,
          'Invalid Request: message exceeds ${server.maxMessageBytes} bytes');
      return;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      _sendError(null, -32700, 'Parse error: ${e.message}');
      return;
    }
    if (decoded is! Map) {
      _sendError(null, -32600, 'Invalid Request: expected object');
      return;
    }
    final map = Map<String, dynamic>.from(decoded);
    if (!map.containsKey('method')) {
      // Clients may send responses to server-initiated events; ignore them.
      if (map.containsKey('result') || map.containsKey('error')) return;
      _sendError(
          null, -32600, 'Invalid Request: method must be a non-empty string');
      return;
    }
    final method = map['method'];
    final hasId = map.containsKey('id');
    final rawId = map['id'];
    final idValid = rawId == null || rawId is String || rawId is num;
    if (hasId && !idValid) {
      _sendError(null, -32600,
          'Invalid Request: id must be a string, number, or null');
      return;
    }
    if (method is! String || method.isEmpty) {
      if (hasId) {
        _sendError(rawId, -32600,
            'Invalid Request: method must be a non-empty string');
      }
      return;
    }
    Map<String, dynamic> params = <String, dynamic>{};
    final rawParams = map['params'];
    if (rawParams != null) {
      if (rawParams is! Map) {
        if (hasId) {
          _sendError(rawId, -32602, 'Invalid params: expected object');
        }
        return;
      }
      params = Map<String, dynamic>.from(rawParams);
    }
    final rawSessionId = map['sessionId'];
    if (rawSessionId != null && rawSessionId is! String) {
      if (hasId) {
        _sendError(
            rawId, -32600, 'Invalid Request: sessionId must be a string');
      }
      return;
    }
    final sessionId = rawSessionId as String?;

    if (!hasId) {
      try {
        await _process(method, params, sessionId)
            .timeout(server.commandTimeout);
        if (!fastFetch) {
          await _drainPendingEvents();
          await _flushEvents();
        }
      } catch (_) {
        // Notifications never produce a response.
      }
      return;
    }

    try {
      final result = await _process(method, params, sessionId)
          .timeout(server.commandTimeout);
      _sendResponse(rawId, result, sessionId: sessionId);
      if (!fastFetch) {
        await _drainPendingEvents();
        await _flushEvents();
      }
    } on TimeoutException {
      _sendError(rawId, -32000, 'Command timed out: $method',
          sessionId: sessionId);
    } on _CdpException catch (e) {
      _sendError(rawId, e.code, e.message, sessionId: sessionId);
    } on McpToolException catch (e) {
      _sendError(rawId, -32000, e.message, sessionId: sessionId);
    } catch (e) {
      _sendError(rawId, -32000, '$e', sessionId: sessionId);
    }
  }

  Future<Map<String, dynamic>> _process(
    String method,
    Map<String, dynamic> params,
    String? sessionId,
  ) async {
    if (sessionId != null) {
      final targetId = sessions[sessionId];
      if (targetId == null) {
        throw const _CdpException(-32000, 'No session with given id');
      }
      return _dispatch(method, params, targetId: targetId, sessionId: sessionId);
    }
    if (pageTargetId != null) {
      return _dispatch(method, params, targetId: pageTargetId, sessionId: null);
    }
    return _dispatch(method, params, targetId: null, sessionId: null);
  }

  Future<List<_CdpTab>> _readTabs() => server._sync(server._tabs);

  Future<Map<String, dynamic>> _withTarget(
    String? targetId,
    Future<Map<String, dynamic>> Function(_CdpTab tab) action,
  ) {
    return server._sync(() async {
      final tabs = await server._tabs();
      int index;
      if (targetId != null) {
        final parsed = server._targetIndexFromId(targetId, tabs);
        if (parsed == null) {
          throw _CdpException(-32000, 'No target with given id: $targetId');
        }
        index = parsed;
      } else {
        index = server._activeIndexOf(tabs);
      }
      final tab = tabs[index];
      if (!tab.active) {
        await server.session.selectTab(index);
        return action(_CdpTab(
          index: tab.index,
          title: tab.title,
          url: tab.url,
          active: true,
        ));
      }
      return action(tab);
    });
  }

  Future<Map<String, dynamic>> _dispatch(
    String method,
    Map<String, dynamic> params, {
    String? targetId,
    String? sessionId,
  }) async {
    switch (method) {
      case 'Browser.getVersion':
        return <String, dynamic>{
          'protocolVersion': server.protocolVersion,
          'product': server.product,
          'revision': '@rust-browser',
          'userAgent': server.session.userAgentOverride ?? server.userAgent,
          'jsVersion': 'Boa',
        };
      case 'Browser.getBrowserCommandLine':
        return <String, dynamic>{'arguments': <String>[]};
      case 'Browser.close':
        return <String, dynamic>{};
      case 'Browser.getWindowForTarget':
        return <String, dynamic>{
          'windowId': 1,
          'bounds': <String, dynamic>{
            'left': 0,
            'top': 0,
            'width': deviceMetrics?['width'] ?? 1024,
            'height': deviceMetrics?['height'] ?? 768,
            'windowState': 'normal',
          },
        };
      case 'Browser.setWindowBounds':
        return <String, dynamic>{};
      case 'Target.getTargets':
        final tabs = await _readTabs();
        return <String, dynamic>{
          'targetInfos': <Map<String, dynamic>>[
            for (final tab in tabs)
              server._targetInfo(tab,
                  attached: sessions.containsValue(tab.id)),
          ],
        };
      case 'Target.getTargetInfo':
        final requested = params['targetId'];
        if (requested != null && requested is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: targetId must be a string');
        }
        final tabs = await _readTabs();
        _CdpTab? found;
        if (requested is String) {
          final idx = server._targetIndexFromId(requested, tabs);
          if (idx != null) found = tabs[idx];
        } else {
          found = tabs[server._activeIndexOf(tabs)];
        }
        if (found == null) {
          throw _CdpException(
              -32000, 'No target with given id: $requested');
        }
        return <String, dynamic>{
          'targetInfo': server._targetInfo(found,
              attached: sessions.containsValue(found.id)),
        };
      case 'Target.createTarget':
        final rawUrl = params['url'];
        if (rawUrl != null && rawUrl is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: url must be a string');
        }
        final url = rawUrl is String ? rawUrl.trim() : '';
        final created = await server._sync(() async {
          final res = await server.session.newTab(
              url: (url.isEmpty || url == 'about:blank') ? null : url);
          final tabs = await server._tabs();
          int idx = -1;
          final selected = res['selected'] ?? res['activeIndex'];
          if (selected is num) idx = selected.toInt();
          if (idx < 0 || idx >= tabs.length) {
            idx = server._activeIndexOf(tabs);
          }
          return tabs[idx];
        });
        final info = server._targetInfo(created);
        _queueEvent('Target.targetCreated', <String, dynamic>{
          'targetInfo': info,
        }, sessionId: sessionId);
        server._broadcastTargetEvent(
          'Target.targetCreated',
          <String, dynamic>{'targetInfo': info},
          except: this,
        );
        return <String, dynamic>{'targetId': created.id};
      case 'Target.activateTarget':
        final targetIdRaw = params['targetId'];
        if (targetIdRaw is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: targetId must be a string');
        }
        await server._sync(() async {
          final tabs = await server._tabs();
          final idx = server._targetIndexFromId(targetIdRaw, tabs);
          if (idx == null) {
            throw _CdpException(
                -32000, 'No target with given id: $targetIdRaw');
          }
          await server.session.selectTab(idx);
        });
        return <String, dynamic>{};
      case 'Target.closeTarget':
        final targetIdRaw = params['targetId'];
        if (targetIdRaw is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: targetId must be a string');
        }
        await server._sync(() async {
          final tabs = await server._tabs();
          final idx = server._targetIndexFromId(targetIdRaw, tabs);
          if (idx == null) {
            throw _CdpException(
                -32000, 'No target with given id: $targetIdRaw');
          }
          await server.session.closeTab(idx);
        });
        sessions.removeWhere((_, value) => value == targetIdRaw);
        _queueEvent('Target.targetDestroyed',
            <String, dynamic>{'targetId': targetIdRaw},
            sessionId: sessionId);
        server._broadcastTargetEvent(
          'Target.targetDestroyed',
          <String, dynamic>{'targetId': targetIdRaw},
          except: this,
        );
        return <String, dynamic>{'success': true};
      case 'Target.attachToTarget':
        final targetIdRaw = params['targetId'];
        if (targetIdRaw is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: targetId must be a string');
        }
        final tabs = await _readTabs();
        if (server._targetIndexFromId(targetIdRaw, tabs) == null) {
          throw _CdpException(
              -32000, 'No target with given id: $targetIdRaw');
        }
        final sid = server.nextSessionId();
        sessions[sid] = targetIdRaw;
        return <String, dynamic>{'sessionId': sid};
      case 'Target.detachFromTarget':
        final sid = params['sessionId'];
        if (sid is String) {
          sessions.remove(sid);
        } else if (params['targetId'] is String) {
          sessions.removeWhere((_, value) => value == params['targetId']);
        }
        return <String, dynamic>{};
      case 'Target.setAutoAttach':
        final raw = params['autoAttach'];
        autoAttach = raw is bool ? raw : true;
        if (autoAttach) {
          final tabs = await _readTabs();
          final attachedTargets = sessions.values.toSet();
          for (final tab in tabs) {
            if (attachedTargets.contains(tab.id)) continue;
            final sid = server.nextSessionId();
            sessions[sid] = tab.id;
            _queueEvent(
              'Target.attachedToTarget',
              <String, dynamic>{
                'sessionId': sid,
                'targetInfo':
                    server._targetInfo(tab, attached: true),
                'waitingForDebugger': false,
              },
              sessionId: sessionId,
            );
          }
        }
        return <String, dynamic>{};
      case 'Target.setDiscoverTargets':
        discoverTargets = params['discover'] == true;
        if (discoverTargets) {
          final tabs = await _readTabs();
          for (final tab in tabs) {
            _queueEvent(
              'Target.targetCreated',
              <String, dynamic>{
                'targetInfo': server._targetInfo(tab,
                    attached: sessions.containsValue(tab.id)),
              },
              sessionId: sessionId,
            );
          }
        }
        return <String, dynamic>{};
      case 'Target.getBrowserContexts':
        return <String, dynamic>{'browserContextIds': <String>[]};
      case 'Target.createBrowserContext':
        return <String, dynamic>{'browserContextId': 'default'};
      case 'Target.disposeBrowserContext':
        return <String, dynamic>{};

      // Fetch is handled at server scope without session serialization so a
      // paused navigation can be resumed by this client's next WebSocket frame.
      case 'Fetch.enable':
        if (!server.session.supportsRequestInterception) {
          throw const _CdpException(
              -32000, 'Fetch interception is not available in this session.');
        }
        final rawPatterns = params['patterns'];
        final parsedPatterns = <Map<String, dynamic>>[];
        if (rawPatterns != null) {
          if (rawPatterns is! List) {
            throw const _CdpException(
                -32602, 'Invalid params: patterns must be an array');
          }
          for (final item in rawPatterns) {
            if (item is! Map) {
              throw const _CdpException(
                  -32602, 'Invalid params: pattern entries must be objects');
            }
            final pattern = Map<String, dynamic>.from(item);
            final urlPattern = pattern['urlPattern'];
            if (urlPattern != null && urlPattern is! String) {
              throw const _CdpException(-32602,
                  'Invalid params: pattern.urlPattern must be a string');
            }
            final resourceType = pattern['resourceType'];
            if (resourceType != null && resourceType is! String) {
              throw const _CdpException(-32602,
                  'Invalid params: pattern.resourceType must be a string');
            }
            final requestStage = pattern['requestStage'];
            if (requestStage != null && requestStage is! String) {
              throw const _CdpException(-32602,
                  'Invalid params: pattern.requestStage must be a string');
            }
            parsedPatterns.add(<String, dynamic>{
              'urlPattern': urlPattern is String && urlPattern.isNotEmpty
                  ? urlPattern
                  : '*',
              if (resourceType is String) 'resourceType': resourceType,
              if (requestStage is String) 'requestStage': requestStage,
            });
          }
        }
        fetchPatterns = parsedPatterns;
        fetchEnabled = true;
        fetchSessionId = sessionId;
        try {
          await server._syncFetchInterceptor();
        } on McpToolException catch (e) {
          fetchEnabled = false;
          fetchPatterns = <Map<String, dynamic>>[];
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};
      case 'Fetch.disable':
        fetchEnabled = false;
        fetchSessionId = null;
        fetchPatterns = <Map<String, dynamic>>[];
        for (final requestId in _pendingFetchIds.toList()) {
          server._cancelPendingFetch(requestId, 'Aborted');
        }
        _pendingFetchIds.clear();
        await server._syncFetchInterceptor();
        return <String, dynamic>{};
      case 'Fetch.continueRequest':
        final requestId =
            _requireStringParam(params, 'requestId', allowEmpty: false);
        final decision = <String, dynamic>{'action': 'continue'};
        final overrideUrl = params['url'];
        if (overrideUrl != null) {
          if (overrideUrl is! String) {
            throw const _CdpException(
                -32602, 'Invalid params: url must be a string');
          }
          if (overrideUrl.isNotEmpty) decision['url'] = overrideUrl;
        }
        final overrideMethod = params['method'];
        if (overrideMethod != null) {
          if (overrideMethod is! String) {
            throw const _CdpException(
                -32602, 'Invalid params: method must be a string');
          }
          if (overrideMethod.isNotEmpty) {
            decision['method'] = overrideMethod.toUpperCase();
          }
        }
        final postData = params['postData'];
        if (postData != null) {
          if (postData is! String) {
            throw const _CdpException(
                -32602, 'Invalid params: postData must be a base64 string');
          }
          try {
            decision['postData'] = utf8.decode(base64Decode(postData),
                allowMalformed: true);
          } catch (_) {
            throw const _CdpException(
                -32602, 'Invalid params: postData is not valid base64');
          }
        }
        final headers = _parseFetchHeaders(params['headers']);
        if (headers.isNotEmpty) decision['headers'] = headers;
        return server._resolvePendingFetch(requestId, decision);
      case 'Fetch.failRequest':
        final requestId =
            _requireStringParam(params, 'requestId', allowEmpty: false);
        final reasonRaw = params['errorReason'];
        if (reasonRaw != null && reasonRaw is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: errorReason must be a string');
        }
        final reason = reasonRaw is String && reasonRaw.isNotEmpty
            ? reasonRaw
            : 'Failed';
        return server._resolvePendingFetch(requestId, <String, dynamic>{
          'action': 'fail',
          'errorReason': reason,
        });
      case 'Fetch.fulfillRequest':
        final requestId =
            _requireStringParam(params, 'requestId', allowEmpty: false);
        final responseCode = params['responseCode'];
        if (responseCode is! num ||
            !responseCode.isFinite ||
            responseCode < 0 ||
            responseCode > 999) {
          throw const _CdpException(-32602,
              'Invalid params: responseCode must be an HTTP status code');
        }
        final headers = _parseFetchHeaders(params['responseHeaders']);
        String body = '';
        final rawBody = params['body'];
        if (rawBody != null) {
          if (rawBody is! String) {
            throw const _CdpException(
                -32602, 'Invalid params: body must be a base64 string');
          }
          try {
            body = utf8.decode(base64Decode(rawBody), allowMalformed: true);
          } catch (_) {
            throw const _CdpException(
                -32602, 'Invalid params: body is not valid base64');
          }
        }
        return server._resolvePendingFetch(requestId, <String, dynamic>{
          'action': 'fulfill',
          'statusCode': responseCode.toInt(),
          'headers': headers,
          'body': body,
        });
      case 'Fetch.getResponseBody':
        return <String, dynamic>{'body': '', 'base64Encoded': false};
    }

    if (method == 'Page.stopLoading') {
      return <String, dynamic>{};
    }
    if (method == 'Emulation.setTouchEmulationEnabled') {
      return <String, dynamic>{};
    }

    const targetedPrefixes = <String>[
      'Page.',
      'Runtime.',
      'DOM.',
      'CSS.',
      'Debugger.',
      'Storage.',
      'Network.',
      'Log.',
      'Emulation.',
      'Input.',
    ];
    if (targetedPrefixes.any(method.startsWith)) {
      return _withTarget(
        targetId,
        (tab) => _dispatchTargeted(method, params, tab, sessionId),
      );
    }

    throw _CdpException(-32601, 'Method not found: $method');
  }

  Future<Map<String, dynamic>> _dispatchTargeted(
    String method,
    Map<String, dynamic> params,
    _CdpTab tab,
    String? sessionId,
  ) async {
    switch (method) {
      case 'Page.enable':
        pageEnabled = true;
        return <String, dynamic>{};
      case 'Page.disable':
        pageEnabled = false;
        return <String, dynamic>{};
      case 'Page.navigate':
        final urlRaw = params['url'];
        if (urlRaw is! String || urlRaw.trim().isEmpty) {
          throw const _CdpException(
              -32602, 'Invalid params: url must be a non-empty string');
        }
        final res = await server.session.navigate(urlRaw.trim());
        if (res['error'] != null && '${res['error']}'.isNotEmpty) {
          throw _CdpException(-32000, '${res['error']}');
        }
        final finalUrl = '${res['url'] ?? urlRaw.trim()}';
        _loaderId = 'loader-${++_loaderCounter}';
        await _runFallbackNewDocumentScripts();
        if (pageEnabled) {
          _queueEvent(
            'Page.frameNavigated',
            <String, dynamic>{
              'frame': _frameInfo(finalUrl),
            },
            sessionId: sessionId,
          );
          _queueEvent(
            'Page.loadEventFired',
            <String, dynamic>{'timestamp': server.timestampSeconds()},
            sessionId: sessionId,
          );
        }
        return <String, dynamic>{
          'frameId': 'main',
          'loaderId': _loaderId,
          'url': finalUrl,
        };
      case 'Page.reload':
        final res = await server.session.reload();
        if (res['error'] != null && '${res['error']}'.isNotEmpty) {
          throw _CdpException(-32000, '${res['error']}');
        }
        final url = '${res['url'] ?? tab.url}';
        _loaderId = 'loader-${++_loaderCounter}';
        await _runFallbackNewDocumentScripts();
        if (pageEnabled) {
          _queueEvent(
            'Page.frameNavigated',
            <String, dynamic>{
              'frame': _frameInfo(url),
            },
            sessionId: sessionId,
          );
          _queueEvent(
            'Page.loadEventFired',
            <String, dynamic>{'timestamp': server.timestampSeconds()},
            sessionId: sessionId,
          );
        }
        return <String, dynamic>{};
      case 'Page.getNavigationHistory':
        final raw = await server.session.navigationHistory();
        final entriesRaw = raw['entries'];
        final entries = <Map<String, dynamic>>[];
        if (entriesRaw is List) {
          for (var i = 0; i < entriesRaw.length; i++) {
            final item = entriesRaw[i];
            if (item is! Map) continue;
            entries.add(<String, dynamic>{
              'id': item['id'] is num ? (item['id'] as num).toInt() : i,
              'url': '${item['url'] ?? ''}',
              'title': '${item['title'] ?? ''}',
              'transitionType': '${item['transitionType'] ?? 'typed'}',
              if (item['userTypedURL'] != null)
                'userTypedURL': '${item['userTypedURL']}',
            });
          }
        }
        if (entries.isEmpty) {
          entries.add(<String, dynamic>{
            'id': 0,
            'url': tab.url,
            'title': tab.title,
            'transitionType': 'typed',
          });
        }
        var currentIndex =
            (raw['currentIndex'] as num?)?.toInt() ?? entries.length - 1;
        if (currentIndex < 0) currentIndex = 0;
        if (currentIndex >= entries.length) {
          currentIndex = entries.length - 1;
        }
        return <String, dynamic>{
          'currentIndex': currentIndex,
          'entries': entries,
        };
      case 'Page.captureScreenshot':
        final format = '${params['format'] ?? 'png'}'.toLowerCase();
        if (format != 'png') {
          throw _CdpException(
            -32602,
            'Unsupported screenshot format: $format (only png is supported)',
          );
        }
        final raw = await server.session.screenshot(format: 'png');
        if (raw['error'] != null) {
          throw _CdpException(-32000, '${raw['error']}');
        }
        final b64 = raw['base64'];
        if (b64 is! String || b64.isEmpty) {
          throw const _CdpException(
              -32000, 'Screenshot unavailable: session returned no image data');
        }
        return <String, dynamic>{'data': b64};
      case 'Page.getFrameTree':
        return <String, dynamic>{
          'frameTree': <String, dynamic>{
            'frame': _frameInfo(tab.url),
            'childFrames': <dynamic>[],
          },
        };
      case 'Page.addScriptToEvaluateOnNewDocument':
        final source = params['source'];
        if (source is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: source must be a string');
        }
        if (source.length > server.maxScriptChars) {
          throw _CdpException(-32602,
              'Invalid params: source exceeds ${server.maxScriptChars} characters');
        }
        final identifier = 'newdoc-${++_newDocScriptCounter}';
        _newDocScripts[identifier] = source;
        if (server.session.supportsNewDocumentScripts) {
          try {
            final adapterId =
                await server.session.addScriptOnNewDocument(source);
            _newDocAdapterIds[identifier] = adapterId;
          } catch (_) {
            // Fall back to server-side post-navigation evaluation.
          }
        }
        if (params['runImmediately'] == true &&
            !server.session.scriptExecutionDisabled) {
          try {
            await server.session.evaluate(source);
          } catch (_) {}
        }
        return <String, dynamic>{'identifier': identifier};
      case 'Page.removeScriptToEvaluateOnNewDocument':
        final identifier = _requireStringParam(params, 'identifier');
        if (!_newDocScripts.containsKey(identifier)) {
          throw _CdpException(
              -32000, 'No script with given identifier: $identifier');
        }
        _newDocScripts.remove(identifier);
        final adapterId = _newDocAdapterIds.remove(identifier);
        if (adapterId != null) {
          try {
            await server.session.removeScriptOnNewDocument(adapterId);
          } catch (_) {}
        }
        return <String, dynamic>{};
      case 'Page.getResourceTree':
        final resources = <Map<String, dynamic>>[];
        try {
          final listed = await server.session.listResources();
          for (final item in listed) {
            resources.add(<String, dynamic>{
              'url': '${item['url'] ?? ''}',
              'type': '${item['type'] ?? 'Other'}',
              'mimeType': '${item['mimeType'] ?? 'application/octet-stream'}',
              if (item['contentSize'] is num)
                'contentSize': (item['contentSize'] as num).toInt(),
            });
          }
        } catch (_) {}
        if (!resources.any((r) => r['url'] == tab.url)) {
          resources.insert(0, <String, dynamic>{
            'url': tab.url,
            'type': 'Document',
            'mimeType': 'text/html',
          });
        }
        return <String, dynamic>{
          'frameTree': <String, dynamic>{
            'frame': _frameInfo(tab.url),
            'resources': <Map<String, dynamic>>[
              for (final item in resources)
                <String, dynamic>{...item, 'frameId': 'main'},
            ],
            'childFrames': <dynamic>[],
          },
        };
      case 'Page.getResourceContent':
        final frameId = params['frameId'];
        if (frameId is! String || frameId.isEmpty) {
          throw const _CdpException(
              -32602, 'Invalid params: frameId must be a non-empty string');
        }
        if (frameId != 'main') {
          throw _CdpException(-32000, 'No frame with given id: $frameId');
        }
        final urlRaw = params['url'];
        if (urlRaw is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: url must be a string');
        }
        final resourceUrl = urlRaw.isEmpty ? tab.url : urlRaw;
        try {
          final content = await server.session.resourceContent(resourceUrl);
          return <String, dynamic>{
            'content': '${content['content'] ?? ''}',
            'base64Encoded': content['base64Encoded'] == true,
          };
        } on McpToolException catch (e) {
          if (e.message.contains('not available') && resourceUrl == tab.url) {
            try {
              final html = await server.session.getOuterHTML(selector: 'html');
              return <String, dynamic>{
                'content': '${html['outerHTML'] ?? ''}',
                'base64Encoded': false,
              };
            } catch (_) {}
          }
          throw _CdpException(-32000, e.message);
        }
      case 'Page.getLayoutMetrics':
        final scene = await server.session.getScene(maxBoxes: 1);
        final width = (scene['width'] as num?)?.toDouble() ?? 1024.0;
        final height = (scene['height'] as num?)?.toDouble() ?? 768.0;
        return <String, dynamic>{
          'layoutViewport': <String, dynamic>{
            'pageX': 0,
            'pageY': 0,
            'clientWidth': width.round(),
            'clientHeight': height.round(),
          },
          'visualViewport': <String, dynamic>{
            'offsetX': 0,
            'offsetY': 0,
            'pageX': 0,
            'pageY': 0,
            'clientWidth': width.round(),
            'clientHeight': height.round(),
            'scale': 1,
            'zoom': 1,
          },
          'contentSize': <String, dynamic>{
            'x': 0,
            'y': 0,
            'width': width,
            'height': height,
          },
          'cssLayoutViewport': <String, dynamic>{
            'pageX': 0,
            'pageY': 0,
            'clientWidth': width.round(),
            'clientHeight': height.round(),
          },
          'cssVisualViewport': <String, dynamic>{
            'offsetX': 0,
            'offsetY': 0,
            'pageX': 0,
            'pageY': 0,
            'clientWidth': width.round(),
            'clientHeight': height.round(),
            'scale': 1,
            'zoom': 1,
          },
          'cssContentSize': <String, dynamic>{
            'x': 0,
            'y': 0,
            'width': width,
            'height': height,
          },
        };
      case 'Page.bringToFront':
        return <String, dynamic>{};
      case 'Page.setLifecycleEventsEnabled':
      case 'Page.setDownloadBehavior':
        return <String, dynamic>{};
      case 'Runtime.enable':
        final wasStreaming = runtimeEnabled || logEnabled;
        runtimeEnabled = true;
        if (!wasStreaming) _consoleEmitted = 0;
        final origin = _originOf(tab.url);
        _queueEvent(
          'Runtime.executionContextCreated',
          <String, dynamic>{
            'context': <String, dynamic>{
              'id': 1,
              'origin': origin,
              'name': '',
              'uniqueId': 'ctx-main',
              'auxData': <String, dynamic>{
                'isDefault': true,
                'type': 'default',
                'frameId': 'main',
              },
            },
          },
          sessionId: sessionId,
        );
        return <String, dynamic>{};
      case 'Runtime.disable':
        runtimeEnabled = false;
        return <String, dynamic>{};
      case 'Runtime.evaluate':
        final expression = params['expression'];
        if (expression is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: expression must be a string');
        }
        if (expression.length > server.maxScriptChars) {
          throw _CdpException(-32602,
              'Invalid params: expression exceeds ${server.maxScriptChars} characters');
        }
        final returnByValue = params['returnByValue'] == true;
        final awaitPromise = params['awaitPromise'] == true;
        final objectGroup =
            params['objectGroup'] is String ? params['objectGroup'] as String : null;
        int? timeoutMs;
        final rawTimeout = params['timeout'];
        if (rawTimeout != null) {
          if (rawTimeout is! num || !rawTimeout.isFinite || rawTimeout < 0) {
            throw const _CdpException(
                -32602, 'Invalid params: timeout must be a non-negative number');
          }
          timeoutMs = rawTimeout.toInt();
        }
        return _evaluateExpression(
          expression,
          returnByValue: returnByValue,
          awaitPromise: awaitPromise,
          timeoutMs: timeoutMs,
          objectGroup: objectGroup,
        );
      case 'Runtime.callFunctionOn':
        return _callFunctionOn(params);
      case 'Runtime.getProperties':
        final objectId = params['objectId'];
        if (objectId is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: objectId must be a string');
        }
        if (!objects.containsKey(objectId)) {
          throw _CdpException(
              -32000, 'Could not find object with given id: $objectId');
        }
        final value = objects[objectId];
        final group = _objectGroups[objectId];
        final properties = <Map<String, dynamic>>[];
        if (value is Map) {
          value.forEach((key, item) {
            properties.add(<String, dynamic>{
              'name': '$key',
              'value': _remoteForValue(item, objectGroup: group),
              'writable': true,
              'configurable': true,
              'enumerable': true,
              'isOwn': true,
            });
          });
        } else if (value is List) {
          for (var i = 0; i < value.length; i++) {
            properties.add(<String, dynamic>{
              'name': '$i',
              'value': _remoteForValue(value[i], objectGroup: group),
              'writable': true,
              'configurable': true,
              'enumerable': true,
              'isOwn': true,
            });
          }
        }
        return <String, dynamic>{
          'result': properties,
          'internalProperties': <dynamic>[],
          'privateProperties': <dynamic>[],
        };
      case 'Runtime.releaseObject':
        final objectId = params['objectId'];
        if (objectId is String) {
          objects.remove(objectId);
          _objectGroups.remove(objectId);
        }
        return <String, dynamic>{};
      case 'Runtime.releaseObjectGroup':
        final groupName = params['objectGroup'];
        if (groupName is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: objectGroup must be a string');
        }
        final removeIds = <String>[
          for (final entry in _objectGroups.entries)
            if (entry.value == groupName) entry.key,
        ];
        for (final id in removeIds) {
          objects.remove(id);
          _objectGroups.remove(id);
        }
        return <String, dynamic>{};
      case 'Runtime.terminateExecution':
        return <String, dynamic>{};
      case 'Runtime.runIfWaitingForDebugger':
        return <String, dynamic>{};
      case 'DOM.enable':
        domEnabled = true;
        return <String, dynamic>{};
      case 'DOM.disable':
        domEnabled = false;
        return <String, dynamic>{};
      case 'DOM.getDocument':
        return _buildDocument(tab, params);
      case 'DOM.querySelector':
        final selector = params['selector'];
        if (selector is! String || selector.trim().isEmpty) {
          throw const _CdpException(
              -32602, 'Invalid params: selector must be a non-empty string');
        }
        final nodeId = params['nodeId'];
        if (nodeId != null && nodeId is! num) {
          throw const _CdpException(
              -32602, 'Invalid params: nodeId must be an integer');
        }
        final result = await server.session.evaluate(
            _querySelectorScript(selector));
        _throwIfEvalError(result, 'DOM.querySelector');
        final out = '${result['result'] ?? ''}';
        if (!out.startsWith('found:')) {
          return <String, dynamic>{'nodeId': 0};
        }
        final id = _queryNodeIds.putIfAbsent(
            'single:$selector', () => _nextQueryNodeId++);
        _nodeSelectors[id] = selector;
        return <String, dynamic>{'nodeId': id};
      case 'DOM.querySelectorAll':
        final selector = params['selector'];
        if (selector is! String || selector.trim().isEmpty) {
          throw const _CdpException(
              -32602, 'Invalid params: selector must be a non-empty string');
        }
        final nodeId = params['nodeId'];
        if (nodeId != null && nodeId is! num) {
          throw const _CdpException(
              -32602, 'Invalid params: nodeId must be an integer');
        }
        final result = await server.session.evaluate(
            _querySelectorAllScript(selector));
        _throwIfEvalError(result, 'DOM.querySelectorAll');
        final out = '${result['result'] ?? ''}'.trim();
        final count = int.tryParse(out);
        if (count == null) {
          throw _CdpException(
              -32000, 'DOM.querySelectorAll failed: invalid result "$out"');
        }
        final limited = count < 0 ? 0 : (count > 500 ? 500 : count);
        final allIds = <int>[];
        for (var i = 0; i < limited; i++) {
          final id = _queryNodeIds.putIfAbsent(
              'all:$selector:$i', () => _nextQueryNodeId++);
          _nodeSelectors[id] = selector;
          allIds.add(id);
        }
        return <String, dynamic>{'nodeIds': allIds};
      case 'DOM.describeNode':
        final rawNodeId = params['nodeId'];
        if (rawNodeId is! num) {
          throw const _CdpException(
              -32602, 'Invalid params: nodeId must be an integer');
        }
        final nodeId = rawNodeId.toInt();
        return <String, dynamic>{'node': _describeNode(nodeId)};
      case 'DOM.getOuterHTML':
        int? nodeId = _optionalIntParam(params, 'nodeId');
        nodeId ??= _optionalIntParam(params, 'backendNodeId');
        if (nodeId == null) {
          throw const _CdpException(
              -32602, 'Invalid params: nodeId must be an integer');
        }
        final selector = _selectorForNodeId(nodeId);
        try {
          final res = await server.session.getOuterHTML(selector: selector);
          if (res['found'] != true) {
            throw _CdpException(
                -32000, 'No node found for selector: $selector');
          }
          return <String, dynamic>{'outerHTML': '${res['outerHTML'] ?? ''}'};
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
      case 'DOM.setAttributeValue':
        final nodeId = _requireIntParam(params, 'nodeId');
        final selector = _selectorForNodeId(nodeId);
        final name = _requireStringParam(params, 'name');
        final valueRaw = params['value'];
        if (valueRaw is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: value must be a string');
        }
        try {
          await server.session
              .setAttribute(selector: selector, name: name, value: valueRaw);
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};
      case 'DOM.removeAttribute':
        final nodeId = _requireIntParam(params, 'nodeId');
        final selector = _selectorForNodeId(nodeId);
        final name = _requireStringParam(params, 'name');
        try {
          await server.session
              .removeAttribute(selector: selector, name: name);
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};

      case 'CSS.enable':
        if (!cssEnabled) {
          cssEnabled = true;
          _queueEvent(
            'CSS.styleSheetAdded',
            <String, dynamic>{
              'header': <String, dynamic>{
                'styleSheetId': 'stylesheet-1',
                'sourceURL': tab.url,
                'origin': 'regular',
                'title': '',
                'disabled': false,
                'isInline': false,
                'startLine': 0,
                'startColumn': 0,
              },
            },
            sessionId: sessionId,
          );
        }
        return <String, dynamic>{};
      case 'CSS.disable':
        cssEnabled = false;
        return <String, dynamic>{};
      case 'CSS.getComputedStyleForNode':
        final nodeId = _requireIntParam(params, 'nodeId');
        final selector = _selectorForNodeId(nodeId);
        final rawPseudo = params['pseudo'];
        if (rawPseudo != null && rawPseudo is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: pseudo must be a string');
        }
        final pseudo = rawPseudo is String && rawPseudo.isNotEmpty
            ? rawPseudo
            : null;
        try {
          final style = await server.session.computedStyle(
              selector: selector, pseudo: pseudo);
          final computed = <Map<String, dynamic>>[];
          final props = style['properties'];
          if (props is Map) {
            props.forEach((key, value) {
              computed.add(<String, dynamic>{
                'name': '$key',
                'value': '$value',
              });
            });
          } else if (style['computedStyle'] is List) {
            for (final item in style['computedStyle'] as List) {
              if (item is Map) {
                computed.add(<String, dynamic>{
                  'name': '${item['name'] ?? ''}',
                  'value': '${item['value'] ?? ''}',
                });
              }
            }
          }
          computed.sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
          return <String, dynamic>{'computedStyle': computed};
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
      case 'CSS.getMatchedStylesForNode':
        final nodeId = _requireIntParam(params, 'nodeId');
        final selector = _selectorForNodeId(nodeId);
        return _matchedStylesForNode(selector);
      case 'CSS.getInlineStylesForNode':
        final nodeId = _requireIntParam(params, 'nodeId');
        final selector = _selectorForNodeId(nodeId);
        return _inlineStylesForNode(selector);

      case 'Debugger.enable':
        return _debuggerEnable(tab, sessionId);
      case 'Debugger.disable':
        debuggerEnabled = false;
        debuggerPaused = false;
        _pausedCallFrameId = null;
        return <String, dynamic>{};
      case 'Debugger.setBreakpointsByUrl':
        return _debuggerSetBreakpointsByUrl(params, sessionId);
      case 'Debugger.setBreakpointByUrl':
        return _debuggerSetBreakpointByUrl(params, sessionId);
      case 'Debugger.setBreakpoint':
        return _debuggerSetBreakpoint(params);
      case 'Debugger.setBreakpointsActive':
      case 'Debugger.setPauseOnExceptions':
      case 'Debugger.setSkipAllPauses':
        return <String, dynamic>{};
      case 'Debugger.removeBreakpoint':
        return _debuggerRemoveBreakpoint(params);
      case 'Debugger.pause':
        return _debuggerPause(tab, sessionId);
      case 'Debugger.resume':
        return _debuggerResume(sessionId);
      case 'Debugger.stepOver':
        return _debuggerStep('stepOver', tab, sessionId);
      case 'Debugger.stepInto':
        return _debuggerStep('stepInto', tab, sessionId);
      case 'Debugger.stepOut':
        return _debuggerStep('stepOut', tab, sessionId);
      case 'Debugger.evaluateOnCallFrame':
        return _debuggerEvaluateOnCallFrame(params);
      case 'Debugger.getScriptSource':
        final scriptId = _requireStringParam(params, 'scriptId');
        if (!_scriptSources.containsKey(scriptId)) {
          throw _CdpException(-32000, 'No script with given id: $scriptId');
        }
        return <String, dynamic>{
          'scriptSource': _scriptSources[scriptId] ?? '',
          'bytecode': '',
        };

      case 'Storage.getCookies':
        try {
          final raw = await server.session.getCookies();
          final cookies = raw['cookies'];
          return <String, dynamic>{
            'cookies': cookies is List ? cookies : <dynamic>[],
          };
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
      case 'Storage.setCookie':
        final rawCookie = params['cookie'];
        if (rawCookie is! Map) {
          throw const _CdpException(
              -32602, 'Invalid params: cookie must be an object');
        }
        final cookie = Map<String, dynamic>.from(rawCookie);
        final name = cookie['name'];
        if (name is! String || name.trim().isEmpty) {
          throw const _CdpException(-32602,
              'Invalid params: cookie.name must be a non-empty string');
        }
        final value = cookie['value'];
        if (value != null && value is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: cookie.value must be a string');
        }
        final cookieUrl = cookie['url'];
        final cookieDomain = cookie['domain'];
        if ((cookieUrl is! String || cookieUrl.trim().isEmpty) &&
            (cookieDomain is! String || cookieDomain.trim().isEmpty)) {
          throw const _CdpException(-32602,
              'Invalid params: cookie requires url or domain');
        }
        try {
          await server.session.setCookie(cookie);
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{'success': true};
      case 'Storage.deleteCookies':
        final name = params['name'];
        if (name != null && name is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: name must be a string');
        }
        final url = params['url'];
        final domain = params['domain'];
        final path = params['path'];
        for (final entry in <String, dynamic>{
          'url': url,
          'domain': domain,
          'path': path,
        }.entries) {
          if (entry.value != null && entry.value is! String) {
            throw _CdpException(
                -32602, 'Invalid params: ${entry.key} must be a string');
          }
        }
        try {
          await server.session.deleteCookies(
            name: name as String?,
            url: url as String?,
            domain: domain as String?,
            path: path as String?,
          );
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};
      case 'Storage.clearCookies':
        try {
          await server.session.clearCookies();
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};
      case 'Storage.getStorageKeyForFrame':
        final frameId = _requireStringParam(params, 'frameId');
        if (frameId != 'main') {
          throw _CdpException(-32000, 'No frame with given id: $frameId');
        }
        return <String, dynamic>{'storageKey': _originOf(tab.url)};
      case 'Network.enable':
        final wasEnabled = networkEnabled;
        networkEnabled = true;
        if (!wasEnabled) _lastNetworkKeys = <String>[];
        return <String, dynamic>{};
      case 'Network.disable':
        networkEnabled = false;
        return <String, dynamic>{};
      case 'Network.setCacheDisabled':
      case 'Network.setBypassServiceWorker':
      case 'Network.emulateNetworkConditions':
      case 'Network.setExtraHTTPHeaders':
      case 'Network.setUserAgentOverride':
      case 'Network.clearBrowserCache':
        return <String, dynamic>{};
      case 'Network.clearBrowserCookies':
        try {
          await server.session.clearCookies();
        } catch (_) {}
        return <String, dynamic>{};
      case 'Network.getCookies':
        String? cookieUrl;
        final urls = params['urls'];
        if (urls is List && urls.isNotEmpty && urls.first is String) {
          cookieUrl = urls.first as String;
        }
        try {
          final raw = await server.session.getCookies(url: cookieUrl);
          final cookies = raw['cookies'];
          return <String, dynamic>{
            'cookies': cookies is List ? cookies : <dynamic>[],
          };
        } catch (_) {
          return <String, dynamic>{'cookies': <dynamic>[]};
        }
      case 'Log.enable':
        final wasStreaming = runtimeEnabled || logEnabled;
        logEnabled = true;
        if (!wasStreaming) _consoleEmitted = 0;
        return <String, dynamic>{};
      case 'Log.disable':
        logEnabled = false;
        return <String, dynamic>{};
      case 'Log.clear':
        return <String, dynamic>{};
      case 'Log.startViolationsReport':
        return <String, dynamic>{};
      case 'Emulation.setDeviceMetricsOverride':
        final widthRaw = params['width'];
        final heightRaw = params['height'];
        if (widthRaw is! num ||
            heightRaw is! num ||
            !widthRaw.isFinite ||
            !heightRaw.isFinite ||
            widthRaw <= 0 ||
            heightRaw <= 0 ||
            widthRaw > 16384 ||
            heightRaw > 16384) {
          throw const _CdpException(-32602,
              'Invalid params: width and height must be between 1 and 16384');
        }
        final width = widthRaw.toDouble();
        final height = heightRaw.toDouble();
        await server.session.setViewport(width: width, height: height);
        deviceMetrics = <String, dynamic>{
          'width': width,
          'height': height,
          'deviceScaleFactor':
              (params['deviceScaleFactor'] as num?)?.toDouble() ?? 1.0,
          'mobile': params['mobile'] == true,
        };
        return <String, dynamic>{};
      case 'Emulation.clearDeviceMetricsOverride':
        deviceMetrics = null;
        return <String, dynamic>{};
      case 'Emulation.setUserAgentOverride':
        final ua = params['userAgent'];
        if (ua is! String || ua.isEmpty) {
          throw const _CdpException(-32602,
              'Invalid params: userAgent must be a non-empty string');
        }
        final acceptLanguage = params['acceptLanguage'];
        if (acceptLanguage != null && acceptLanguage is! String) {
          throw const _CdpException(-32602,
              'Invalid params: acceptLanguage must be a string');
        }
        final platform = params['platform'];
        if (platform != null && platform is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: platform must be a string');
        }
        try {
          await server.session.setUserAgent(
            userAgent: ua,
            acceptLanguage: acceptLanguage as String?,
            platform: platform as String?,
          );
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        userAgentOverride = <String, dynamic>{
          'userAgent': ua,
          if (acceptLanguage != null) 'acceptLanguage': acceptLanguage,
          if (platform != null) 'platform': platform,
        };
        return <String, dynamic>{};
      case 'Emulation.setEmulatedMedia':
        final media = params['media'];
        if (media != null && media is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: media must be a string');
        }
        final features = <Map<String, String>>[];
        final rawFeatures = params['features'];
        if (rawFeatures != null) {
          if (rawFeatures is! List) {
            throw const _CdpException(
                -32602, 'Invalid params: features must be an array');
          }
          for (final item in rawFeatures) {
            if (item is! Map) {
              throw const _CdpException(-32602,
                  'Invalid params: feature entries must be objects');
            }
            final name = item['name'];
            final value = item['value'];
            if (name is! String || name.isEmpty || value is! String) {
              throw const _CdpException(-32602,
                  'Invalid params: each feature needs string name and value');
            }
            features.add(<String, String>{'name': name, 'value': value});
          }
        }
        try {
          await server.session.setEmulatedMedia(features: features);
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};
      case 'Emulation.setTimezoneOverride':
      case 'Emulation.setGeolocationOverride':
        return <String, dynamic>{};
      case 'Emulation.setScriptExecutionDisabled':
        final disabled = params['value'];
        if (disabled is! bool) {
          throw const _CdpException(
              -32602, 'Invalid params: value must be a boolean');
        }
        try {
          await server.session.setScriptExecutionDisabled(disabled);
        } on McpToolException catch (e) {
          throw _CdpException(-32000, e.message);
        }
        return <String, dynamic>{};
      case 'Input.dispatchMouseEvent':
        final type = params['type'];
        if (type is! String || type.isEmpty) {
          throw const _CdpException(
              -32602, 'Invalid params: type must be a non-empty string');
        }
        final x = (params['x'] as num?)?.toDouble();
        final y = (params['y'] as num?)?.toDouble();
        if (x == null || y == null) {
          throw const _CdpException(
              -32602, 'Invalid params: x and y must be numbers');
        }
        if (type == 'mousePressed') {
          final button = '${params['button'] ?? 'left'}'.toLowerCase();
          if (button == 'left' || button == 'none' || button.isEmpty) {
            await server.session.click(x: x, y: y);
          }
        } else if (type == 'mouseWheel') {
          final dx = (params['deltaX'] as num?)?.toDouble() ?? 0.0;
          final dy = (params['deltaY'] as num?)?.toDouble() ?? 0.0;
          await server.session.scroll(dx: dx, dy: dy);
        }
        return <String, dynamic>{};
      case 'Input.insertText':
        final text = params['text'];
        if (text is! String) {
          throw const _CdpException(
              -32602, 'Invalid params: text must be a string');
        }
        if (text.isEmpty) return <String, dynamic>{};
        await server.session.typeText(text: text);
        return <String, dynamic>{};
      case 'Input.dispatchKeyEvent':
        final type = params['type'];
        if (type == 'keyDown' || type == 'keyPress' || type == 'char') {
          final text = params['text'];
          if (text is String && text.isNotEmpty) {
            await server.session.typeText(text: text);
          }
        }
        return <String, dynamic>{};
      case 'Input.dispatchTouchEvent':
      case 'Input.setIgnoreInputEvents':
        return <String, dynamic>{};
    }
    throw _CdpException(-32601, 'Method not found: $method');
  }

  // -------------------------------------------------------------------------
  // Extended CDP helpers (Runtime/CSS/Debugger/Fetch/Storage/Page)
  // -------------------------------------------------------------------------

  String _requireStringParam(
    Map<String, dynamic> params,
    String name, {
    bool allowEmpty = false,
  }) {
    final value = params[name];
    if (value is! String || (!allowEmpty && value.isEmpty)) {
      throw _CdpException(
          -32602, 'Invalid params: $name must be a non-empty string');
    }
    return value;
  }

  int _requireIntParam(Map<String, dynamic> params, String name) {
    final value = params[name];
    if (value is! num || !value.isFinite) {
      throw _CdpException(-32602, 'Invalid params: $name must be an integer');
    }
    return value.toInt();
  }

  int? _optionalIntParam(Map<String, dynamic> params, String name) {
    final value = params[name];
    if (value == null) return null;
    if (value is! num || !value.isFinite) {
      throw _CdpException(-32602, 'Invalid params: $name must be an integer');
    }
    return value.toInt();
  }

  Map<String, String> _parseFetchHeaders(Object? raw) {
    final out = <String, String>{};
    if (raw == null) return out;
    if (raw is Map) {
      raw.forEach((key, value) => out['$key'] = '$value');
      return out;
    }
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) {
          throw const _CdpException(
              -32602, 'Invalid params: header entries must be objects');
        }
        final name = item['name'];
        if (name is! String || name.isEmpty) {
          throw const _CdpException(-32602,
              'Invalid params: header entry name must be a non-empty string');
        }
        out[name] = '${item['value'] ?? ''}';
      }
      return out;
    }
    throw const _CdpException(
        -32602, 'Invalid params: headers must be an array');
  }

  bool _fetchUrlMatches(String pattern, String url) {
    if (pattern.isEmpty || pattern == '*') return true;
    final sb = StringBuffer('^');
    for (final rune in pattern.runes) {
      final ch = String.fromCharCode(rune);
      if (ch == '*') {
        sb.write('.*');
      } else if (ch == '?') {
        sb.write('.');
      } else {
        sb.write(RegExp.escape(ch));
      }
    }
    sb.write(r'$');
    try {
      return RegExp(sb.toString()).hasMatch(url);
    } catch (_) {
      return false;
    }
  }

  bool matchesFetchRequest(Map<String, dynamic> request) {
    if (!fetchEnabled) return false;
    if (fetchPatterns.isEmpty) return true;
    final url = '${request['url'] ?? ''}';
    final resourceType = '${request['resourceType'] ?? 'Other'}';
    for (final pattern in fetchPatterns) {
      final urlPattern = '${pattern['urlPattern'] ?? '*'}';
      if (!_fetchUrlMatches(urlPattern, url)) continue;
      final wantedType = pattern['resourceType'];
      if (wantedType is String &&
          wantedType.isNotEmpty &&
          wantedType != resourceType) {
        continue;
      }
      final stage = pattern['requestStage'];
      if (stage is String && stage.isNotEmpty && stage != 'Request') {
        continue;
      }
      return true;
    }
    return false;
  }

  String _selectorForNodeId(int nodeId) {
    if (nodeId == 1 || nodeId == 2) return 'html';
    if (nodeId == 3) return 'body';
    final mapped = _nodeSelectors[nodeId];
    if (mapped != null) return mapped;
    if (nodeId >= 4 && nodeId < 10000) {
      throw const _CdpException(
          -32000, 'Node has no element selector (text/document node)');
    }
    throw _CdpException(-32000, 'No node with given id: $nodeId');
  }

  Future<void> _runFallbackNewDocumentScripts() async {
    if (server.session.scriptExecutionDisabled) return;
    for (final entry in _newDocScripts.entries) {
      if (_newDocAdapterIds.containsKey(entry.key)) continue;
      try {
        await server.session.evaluate(entry.value);
      } catch (_) {}
    }
  }

  Map<String, dynamic> _exceptionResult(String message) {
    final remote = <String, dynamic>{
      'type': 'object',
      'subtype': 'error',
      'className': 'Error',
      'description': message,
    };
    return <String, dynamic>{
      'result': remote,
      'exceptionDetails': <String, dynamic>{
        'exceptionId': 1,
        'text': 'Uncaught',
        'lineNumber': 0,
        'columnNumber': 0,
        'exception': remote,
        'executionContextId': 1,
      },
    };
  }

  Future<Map<String, dynamic>> _evaluateExpression(
    String expression, {
    required bool returnByValue,
    bool awaitPromise = false,
    int? timeoutMs,
    String? objectGroup,
  }) async {
    if (server.session.scriptExecutionDisabled) {
      return _exceptionResult('Script execution is disabled');
    }
    if (!awaitPromise) {
      return _evaluateRaw(
        expression,
        returnByValue: returnByValue,
        objectGroup: objectGroup,
      );
    }
    return _evaluateAwaitPromise(
      expression,
      returnByValue: returnByValue,
      timeoutMs: timeoutMs,
      objectGroup: objectGroup,
    );
  }

  Future<Map<String, dynamic>> _evaluateRaw(
    String expression, {
    required bool returnByValue,
    String? objectGroup,
  }) async {
    final data = await server.session.evaluate(expression);
    final err = data['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      return _exceptionResult('$err');
    }
    final rawResult = data['result'];
    final Map<String, dynamic> remote;
    if (rawResult is String) {
      remote = _parseEvalString(
        rawResult,
        returnByValue,
        objectGroup: objectGroup,
      );
    } else if (rawResult == null) {
      remote = _parseEvalString(
        'null',
        returnByValue,
        objectGroup: objectGroup,
      );
    } else {
      remote = _remoteForValue(
        rawResult,
        includeValue: returnByValue,
        objectGroup: objectGroup,
      );
    }
    return <String, dynamic>{'result': remote};
  }

  Map<String, dynamic> _remoteFromAwaitEncoded(
    String encoded,
    bool returnByValue,
    String? objectGroup,
  ) {
    final trimmed = encoded.trim();
    if (trimmed == 'undefined') {
      return <String, dynamic>{'type': 'undefined'};
    }
    if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is String) {
          return <String, dynamic>{
            'type': 'string',
            'value': decoded,
            'description': decoded,
          };
        }
      } catch (_) {}
    }
    return _parseEvalString(
      trimmed,
      returnByValue,
      objectGroup: objectGroup,
    );
  }

  Future<Map<String, dynamic>> _evaluateAwaitPromise(
    String expression, {
    required bool returnByValue,
    int? timeoutMs,
    String? objectGroup,
  }) async {
    final encodedExpression = jsonEncode(expression);
    final wrapper = '(function(){try{'
        'function __enc(r){'
        'if(typeof r==="undefined")return "undefined";'
        'if(r===null)return "null";'
        'if(typeof r==="string")return JSON.stringify(r);'
        'if(typeof r==="number"||typeof r==="boolean")return String(r);'
        'try{var j=JSON.stringify(r);return j===undefined?"undefined":j;}'
        'catch(_){try{return JSON.stringify(String(r));}catch(__){return "undefined";}}'
        '}'
        'var __v=eval($encodedExpression);'
        'if(__v&&(typeof __v==="object"||typeof __v==="function")&&typeof __v.then==="function"){'
        'window.__cdpAwait={done:false,ok:false,encoded:"undefined"};'
        'try{__v.then(function(r){window.__cdpAwait={done:true,ok:true,encoded:String(__enc(r))};},'
        'function(err){var m="Error";try{m=(err&&err.message)?String(err.message):String(err);}catch(_){}'
        'window.__cdpAwait={done:true,ok:false,encoded:JSON.stringify(m)};});}'
        'catch(e){return "__CDP_AWAIT_ERROR__:"+String(e&&e.message?e.message:e);}'
        'return "__CDP_AWAIT_PENDING__";'
        '}'
        'return "__CDP_AWAIT_VALUE__:"+String(__enc(__v));'
        '}catch(e){return "__CDP_AWAIT_ERROR__:"+String(e&&e.message?e.message:e);}})()';
    final first = await server.session.evaluate(wrapper);
    final err = first['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      return _exceptionResult('$err');
    }
    final raw = '${first['result'] ?? ''}';
    if (raw.startsWith('__CDP_AWAIT_ERROR__:')) {
      return _exceptionResult(raw.substring('__CDP_AWAIT_ERROR__:'.length));
    }
    if (raw.startsWith('__CDP_AWAIT_VALUE__:')) {
      final enc = raw.substring('__CDP_AWAIT_VALUE__:'.length);
      return <String, dynamic>{
        'result': _remoteFromAwaitEncoded(enc, returnByValue, objectGroup),
      };
    }
    if (!raw.startsWith('__CDP_AWAIT_PENDING__')) {
      // Sessions that do not implement the await wrapper (mocks) fall back to
      // treating the raw result as a normal evaluation result.
      final Map<String, dynamic> remote;
      if (raw.trim() == 'undefined') {
        remote = <String, dynamic>{'type': 'undefined'};
      } else {
        remote = _parseEvalString(
          raw,
          returnByValue,
          objectGroup: objectGroup,
        );
      }
      return <String, dynamic>{'result': remote};
    }
    final commandBudget = server.commandTimeout.inMilliseconds > 400
        ? server.commandTimeout.inMilliseconds - 300
        : server.commandTimeout.inMilliseconds;
    var budgetMs = timeoutMs != null && timeoutMs > 0 ? timeoutMs : 10000;
    if (budgetMs > commandBudget) budgetMs = commandBudget;
    if (budgetMs < 50) budgetMs = 50;
    final stopwatch = Stopwatch()..start();
    const stateScript =
        '(function(){try{return JSON.stringify(window.__cdpAwait||null);}'
        'catch(e){return "Error:"+e;}})()';
    while (true) {
      if (stopwatch.elapsedMilliseconds >= budgetMs) {
        return _exceptionResult(
            'Promise timed out after $budgetMs ms while awaiting runtime result');
      }
      await server.session.pumpEventLoop();
      final stateData = await server.session.evaluate(stateScript);
      final stateErr = stateData['error'];
      if (stateErr != null && '$stateErr'.trim().isNotEmpty) {
        return _exceptionResult('$stateErr');
      }
      final rawState = '${stateData['result'] ?? ''}'.trim();
      if (rawState.startsWith('{')) {
        try {
          final decodedState = jsonDecode(rawState);
          if (decodedState is Map && decodedState['done'] == true) {
            final encoded = '${decodedState['encoded'] ?? 'undefined'}';
            if (decodedState['ok'] == true) {
              return <String, dynamic>{
                'result':
                    _remoteFromAwaitEncoded(encoded, returnByValue, objectGroup),
              };
            }
            String rejection = encoded;
            try {
              final decoded = jsonDecode(encoded);
              if (decoded is String) rejection = decoded;
            } catch (_) {}
            return _exceptionResult('Uncaught (in promise): $rejection');
          }
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  Future<Map<String, dynamic>> _callFunctionOn(
    Map<String, dynamic> params,
  ) async {
    final objectId = _requireStringParam(params, 'objectId');
    if (!objects.containsKey(objectId)) {
      throw _CdpException(
          -32000, 'Could not find object with given id: $objectId');
    }
    final declaration = params['functionDeclaration'];
    if (declaration is! String || declaration.trim().isEmpty) {
      throw const _CdpException(-32602,
          'Invalid params: functionDeclaration must be a non-empty string');
    }
    if (declaration.length > server.maxScriptChars) {
      throw _CdpException(-32602,
          'Invalid params: functionDeclaration exceeds ${server.maxScriptChars} characters');
    }
    final rawArgs = params['arguments'];
    final args = <Object?>[];
    if (rawArgs != null) {
      if (rawArgs is! List) {
        throw const _CdpException(
            -32602, 'Invalid params: arguments must be an array');
      }
      for (final item in rawArgs) {
        if (item is! Map) {
          throw const _CdpException(
              -32602, 'Invalid params: call argument must be an object');
        }
        if (item.containsKey('objectId')) {
          final argId = item['objectId'];
          if (argId is! String) {
            throw const _CdpException(
                -32602, 'Invalid params: argument.objectId must be a string');
          }
          if (!objects.containsKey(argId)) {
            throw _CdpException(
                -32000, 'Could not find object with given id: $argId');
          }
          args.add(objects[argId]);
        } else if (item.containsKey('unserializableValue')) {
          final raw = '${item['unserializableValue']}';
          switch (raw) {
            case 'NaN':
              args.add(double.nan);
              break;
            case 'Infinity':
              args.add(double.infinity);
              break;
            case '-Infinity':
              args.add(double.negativeInfinity);
              break;
            case '-0':
              args.add(-0.0);
              break;
            case 'undefined':
              args.add(jsUndefined);
              break;
            default:
              args.add(raw);
          }
        } else {
          args.add(item['value']);
        }
      }
    }
    final returnByValue = params['returnByValue'] == true;
    final group = params['objectGroup'] is String
        ? params['objectGroup'] as String
        : _objectGroups[objectId];
    Object? value;
    try {
      value = StoredFunctionEvaluator(objects[objectId], args)
          .invoke(declaration);
    } catch (e) {
      throw _CdpException(-32000, 'Runtime.callFunctionOn failed: $e');
    }
    final Map<String, dynamic> remote;
    if (identical(value, jsUndefined)) {
      remote = <String, dynamic>{'type': 'undefined'};
    } else {
      remote = _remoteForValue(
        value,
        includeValue: returnByValue,
        objectGroup: group,
      );
    }
    return <String, dynamic>{'result': remote};
  }

  // -- CSS helpers ----------------------------------------------------------

  String? _extractHtmlAttribute(String html, String name) {
    final trimmed = html.trimLeft();
    if (!trimmed.startsWith('<')) return null;
    final end = trimmed.indexOf('>');
    if (end < 0) return null;
    final tag = trimmed.substring(0, end + 1);
    final lower = tag.toLowerCase();
    final needle = name.toLowerCase();
    var from = 1;
    while (true) {
      final idx = lower.indexOf(needle, from);
      if (idx < 0) return null;
      final beforeOk =
          idx > 0 && RegExp(r'\s').hasMatch(lower[idx - 1]);
      final afterIdx = idx + needle.length;
      if (!beforeOk) {
        from = idx + needle.length;
        continue;
      }
      var i = afterIdx;
      while (i < lower.length && RegExp(r'\s').hasMatch(lower[i])) {
        i++;
      }
      if (i >= lower.length || lower[i] != '=') {
        from = afterIdx;
        continue;
      }
      i++;
      while (i < lower.length && RegExp(r'\s').hasMatch(lower[i])) {
        i++;
      }
      if (i >= lower.length) return null;
      final quote = lower[i];
      if (quote == '"' || quote == "'") {
        final close = lower.indexOf(quote, i + 1);
        if (close < 0) return null;
        return tag.substring(i + 1, close);
      }
      var j = i;
      while (j < lower.length && !RegExp(r'[\s>]').hasMatch(lower[j])) {
        j++;
      }
      return tag.substring(i, j);
    }
  }

  List<Map<String, dynamic>> _parseCssDeclarations(String raw) {
    final out = <Map<String, dynamic>>[];
    for (final part in raw.split(';')) {
      final text = part.trim();
      if (text.isEmpty) continue;
      final colon = text.indexOf(':');
      if (colon <= 0) continue;
      final name = text.substring(0, colon).trim().toLowerCase();
      var value = text.substring(colon + 1).trim();
      if (name.isEmpty || value.isEmpty) continue;
      var important = false;
      final imp =
          RegExp(r'\s*!important\s*$', caseSensitive: false).firstMatch(value);
      if (imp != null) {
        important = true;
        value = value.substring(0, imp.start).trim();
      }
      out.add(<String, dynamic>{
        'name': name,
        'value': value,
        'important': important,
        'implicit': false,
        'text': '$name: $value${important ? ' !important' : ''};',
        'parsedOk': true,
      });
    }
    return out;
  }

  Map<String, dynamic> _cssStyleObject(
    List<Map<String, dynamic>> properties, {
    String? styleSheetId,
    String? cssText,
  }) {
    final text = cssText ??
        properties
            .map((p) =>
                '${p['name']}: ${p['value']}${p['important'] == true ? ' !important' : ''};')
            .join(' ');
    return <String, dynamic>{
      if (styleSheetId != null) 'styleSheetId': styleSheetId,
      'cssProperties': properties,
      'shorthandEntries': <dynamic>[],
      'cssText': text,
    };
  }

  List<Map<String, dynamic>> _parseCssRules(String css, String styleSheetId) {
    final text = css.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
    final rules = <Map<String, dynamic>>[];
    void parseBlock(String src) {
      var i = 0;
      while (i < src.length) {
        final brace = src.indexOf('{', i);
        if (brace < 0) break;
        final prelude = src.substring(i, brace).trim();
        var depth = 1;
        var j = brace + 1;
        while (j < src.length && depth > 0) {
          final ch = src[j];
          if (ch == '{') {
            depth++;
          } else if (ch == '}') {
            depth--;
          }
          j++;
        }
        final bodyEnd = j - 1 < brace + 1 ? brace + 1 : j - 1;
        final body = src.substring(brace + 1, bodyEnd);
        if (prelude.startsWith('@')) {
          final lower = prelude.toLowerCase();
          if (lower.startsWith('@media') ||
              lower.startsWith('@supports') ||
              lower.startsWith('@layer')) {
            parseBlock(body);
          }
        } else if (prelude.isNotEmpty && rules.length < 250) {
          final properties = _parseCssDeclarations(body);
          if (properties.isNotEmpty) {
            final selectors = <String>[
              for (final part in prelude.split(','))
                if (part.trim().isNotEmpty) part.trim(),
            ];
            if (selectors.isNotEmpty) {
              rules.add(<String, dynamic>{
                'styleSheetId': styleSheetId,
                'selectorText': prelude,
                'selectors': selectors,
                'style': _cssStyleObject(
                  properties,
                  styleSheetId: styleSheetId,
                  cssText: body.trim(),
                ),
              });
            }
          }
        }
        i = j;
      }
    }

    parseBlock(text);
    return rules;
  }

  Future<List<bool>?> _matchSelectorsOnNode(
    String selector,
    List<String> selectors,
  ) async {
    if (selectors.isEmpty) return <bool>[];
    final script = '(function(){try{'
        'var el=document.querySelector(${jsonEncode(selector)});'
        'if(!el)return "__CDP_NOT_FOUND__";'
        'var sels=${jsonEncode(selectors)};var out=[];'
        'for(var i=0;i<sels.length;i++){var m=false;'
        'try{m=el.matches?el.matches(sels[i]):false;}catch(_){m=false;}'
        'out.push(!!m);}'
        'return JSON.stringify(out);'
        '}catch(e){return "Error:"+e;}})()';
    try {
      final data = await server.session.evaluate(script);
      final err = data['error'];
      if (err != null && '$err'.trim().isNotEmpty) return null;
      final raw = '${data['result'] ?? ''}'.trim();
      if (!raw.startsWith('[')) return null;
      final decoded = jsonDecode(raw);
      if (decoded is List && decoded.length == selectors.length) {
        return <bool>[
          for (final item in decoded) item == true,
        ];
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>> _inlineStylesForNode(String selector) async {
    var outer = '';
    try {
      final res = await server.session.getOuterHTML(selector: selector);
      if (res['found'] == true) outer = '${res['outerHTML'] ?? ''}';
    } catch (_) {}
    final styleRaw = _extractHtmlAttribute(outer, 'style');
    final inlineStyle = styleRaw == null
        ? null
        : _cssStyleObject(
            _parseCssDeclarations(styleRaw),
            cssText: styleRaw,
          );
    final presentation = <Map<String, dynamic>>[];
    for (final entry in <String, String>{
      'width': 'width',
      'height': 'height',
      'bgcolor': 'background-color',
      'align': 'text-align',
    }.entries) {
      final value = _extractHtmlAttribute(outer, entry.key);
      if (value != null && value.trim().isNotEmpty) {
        final props = _parseCssDeclarations('${entry.value}: ${value.trim()}');
        if (props.isNotEmpty) presentation.add(props.first);
      }
    }
    final attributesStyle = presentation.isEmpty
        ? null
        : _cssStyleObject(presentation);
    return <String, dynamic>{
      'inlineStyle': inlineStyle,
      'attributesStyle': attributesStyle,
    };
  }

  Future<Map<String, dynamic>> _matchedStylesForNode(String selector) async {
    final inline = await _inlineStylesForNode(selector);
    String css = '';
    try {
      css = await server.session.documentStylesheetText();
    } catch (_) {}
    final parsed = _parseCssRules(css, 'stylesheet-1');
    List<bool>? matched;
    if (parsed.isNotEmpty) {
      final selectors = <String>[
        for (final rule in parsed) ...(rule['selectors'] as List).cast<String>(),
      ];
      matched = await _matchSelectorsOnNode(selector, selectors);
    }
    final matchedCSSRules = <Map<String, dynamic>>[];
    if (matched == null) {
      for (final rule in parsed) {
        matchedCSSRules.add(<String, dynamic>{
          'rule': <String, dynamic>{
            'styleSheetId': rule['styleSheetId'],
            'selectorList': <String, dynamic>{
              'text': rule['selectorText'],
              'selectors': <Map<String, dynamic>>[
                for (final text in rule['selectors'] as List)
                  <String, dynamic>{'text': '$text'},
              ],
            },
            'origin': 'regular',
            'style': rule['style'],
          },
          'matchingSelectors': <int>[0],
        });
      }
    } else {
      var offset = 0;
      for (final rule in parsed) {
        final selectors = rule['selectors'] as List;
        final matching = <int>[];
        for (var i = 0; i < selectors.length; i++) {
          if (offset + i < matched.length && matched[offset + i]) {
            matching.add(i);
          }
        }
        offset += selectors.length;
        if (matching.isEmpty) continue;
        matchedCSSRules.add(<String, dynamic>{
          'rule': <String, dynamic>{
            'styleSheetId': rule['styleSheetId'],
            'selectorList': <String, dynamic>{
              'text': rule['selectorText'],
              'selectors': <Map<String, dynamic>>[
                for (final text in selectors)
                  <String, dynamic>{'text': '$text'},
              ],
            },
            'origin': 'regular',
            'style': rule['style'],
          },
          'matchingSelectors': matching,
        });
      }
    }
    return <String, dynamic>{
      'inlineStyle': inline['inlineStyle'],
      'attributesStyle': inline['attributesStyle'],
      'matchedCSSRules': matchedCSSRules,
      'pseudoElements': <dynamic>[],
      'inherited': <dynamic>[],
    };
  }

  // -- Debugger helpers -----------------------------------------------------

  void _emitScriptParsed(
    String scriptId,
    String url,
    String source,
    String? sessionId,
  ) {
    final lines = source.split('\n');
    final endLine = lines.isEmpty ? 0 : lines.length - 1;
    final endColumn = lines.isEmpty ? 0 : lines.last.length;
    _queueEvent(
      'Debugger.scriptParsed',
      <String, dynamic>{
        'scriptId': scriptId,
        'url': url,
        'startLine': 0,
        'startColumn': 0,
        'endLine': endLine,
        'endColumn': endColumn,
        'executionContextId': 1,
        'hash': '',
        'executionContextAuxData': <String, dynamic>{},
        'isLiveEdit': false,
        'sourceMapURL': '',
        'hasSourceURL': false,
        'isModule': false,
        'length': source.length,
      },
      sessionId: sessionId,
    );
  }

  Future<Map<String, dynamic>> _debuggerEnable(
    _CdpTab tab,
    String? sessionId,
  ) async {
    if (debuggerEnabled) {
      return <String, dynamic>{'debuggerId': 'rust-browser-synthetic'};
    }
    debuggerEnabled = true;
    debuggerPaused = false;
    _pausedCallFrameId = null;
    _scriptSources.clear();
    _scriptUrls.clear();
    _scriptCounter = 0;
    var html = '';
    try {
      final res = await server.session.resourceContent(tab.url);
      html = '${res['content'] ?? ''}';
    } catch (_) {
      try {
        final res = await server.session.getOuterHTML(selector: 'html');
        html = '${res['outerHTML'] ?? ''}';
      } catch (_) {}
    }
    final scriptRe = RegExp(
      r'<script\b([^>]*)>([\s\S]*?)</script\s*>',
      caseSensitive: false,
    );
    for (final match in scriptRe.allMatches(html)) {
      final attrs = match.group(1) ?? '';
      if (RegExp(r'\bsrc\s*=', caseSensitive: false).hasMatch(attrs)) {
        continue;
      }
      final source = match.group(2) ?? '';
      if (source.trim().isEmpty) continue;
      final id = '${++_scriptCounter}';
      _scriptSources[id] = source;
      _scriptUrls[id] = tab.url;
      _emitScriptParsed(id, tab.url, source, sessionId);
    }
    if (_scriptSources.isEmpty) {
      final id = '${++_scriptCounter}';
      _scriptSources[id] = '';
      _scriptUrls[id] = tab.url;
      _emitScriptParsed(id, tab.url, '', sessionId);
    }
    return <String, dynamic>{'debuggerId': 'rust-browser-synthetic'};
  }

  Map<String, dynamic> _debuggerSetBreakpointsByUrl(
    Map<String, dynamic> params,
    String? sessionId,
  ) {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    final url = _requireStringParam(params, 'url');
    final rawList = params['breakpoints'];
    if (rawList is! List) {
      throw const _CdpException(
          -32602, 'Invalid params: breakpoints must be an array');
    }
    final ids = <String>[];
    for (final item in rawList) {
      if (item is! Map) {
        throw const _CdpException(
            -32602, 'Invalid params: breakpoint entries must be objects');
      }
      final lineRaw = item['lineNumber'];
      if (lineRaw is! num || !lineRaw.isFinite || lineRaw < 0) {
        throw const _CdpException(
            -32602, 'Invalid params: lineNumber must be a non-negative number');
      }
      final colRaw = item['columnNumber'];
      if (colRaw != null &&
          (colRaw is! num || !colRaw.isFinite || colRaw < 0)) {
        throw const _CdpException(-32602,
            'Invalid params: columnNumber must be a non-negative number');
      }
      final id = 'bp-${++_breakpointCounter}';
      _breakpoints[id] = <String, dynamic>{
        'breakpointId': id,
        'url': url,
        'lineNumber': lineRaw.toInt(),
        'columnNumber': colRaw is num ? colRaw.toInt() : 0,
      };
      ids.add(id);
      for (final entry in _scriptUrls.entries) {
        if (entry.value != url) continue;
        _queueEvent(
          'Debugger.breakpointResolved',
          <String, dynamic>{
            'breakpointId': id,
            'location': <String, dynamic>{
              'scriptId': entry.key,
              'lineNumber': lineRaw.toInt(),
              'columnNumber': colRaw is num ? colRaw.toInt() : 0,
            },
          },
          sessionId: sessionId,
        );
      }
    }
    return <String, dynamic>{'breakpointIds': ids};
  }

  Map<String, dynamic> _debuggerSetBreakpointByUrl(
    Map<String, dynamic> params,
    String? sessionId,
  ) {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    final url = params['url'];
    if (url != null && url is! String) {
      throw const _CdpException(
          -32602, 'Invalid params: url must be a string');
    }
    final urlRegex = params['urlRegex'];
    if (urlRegex != null && urlRegex is! String) {
      throw const _CdpException(
          -32602, 'Invalid params: urlRegex must be a string');
    }
    if ((url is! String || url.isEmpty) &&
        (urlRegex is! String || urlRegex.isEmpty)) {
      throw const _CdpException(
          -32602, 'Invalid params: url or urlRegex is required');
    }
    final lineRaw = params['lineNumber'];
    if (lineRaw is! num || !lineRaw.isFinite || lineRaw < 0) {
      throw const _CdpException(
          -32602, 'Invalid params: lineNumber must be a non-negative number');
    }
    final colRaw = params['columnNumber'];
    if (colRaw != null &&
        (colRaw is! num || !colRaw.isFinite || colRaw < 0)) {
      throw const _CdpException(-32602,
          'Invalid params: columnNumber must be a non-negative number');
    }
    final line = lineRaw.toInt();
    final column = colRaw is num ? colRaw.toInt() : 0;
    final id = 'bp-${++_breakpointCounter}';
    _breakpoints[id] = <String, dynamic>{
      'breakpointId': id,
      'url': url is String ? url : '',
      'urlRegex': urlRegex is String ? urlRegex : '',
      'lineNumber': line,
      'columnNumber': column,
    };
    final locations = <Map<String, dynamic>>[];
    RegExp? regex;
    if (urlRegex is String && urlRegex.isNotEmpty) {
      try {
        regex = RegExp(urlRegex);
      } catch (_) {
        throw const _CdpException(
            -32602, 'Invalid params: urlRegex is not a valid regex');
      }
    }
    for (final entry in _scriptUrls.entries) {
      final scriptUrl = entry.value;
      final matches = url is String && url.isNotEmpty
          ? scriptUrl == url
          : (regex?.hasMatch(scriptUrl) ?? false);
      if (!matches) continue;
      final location = <String, dynamic>{
        'scriptId': entry.key,
        'lineNumber': line,
        'columnNumber': column,
      };
      locations.add(location);
      _queueEvent(
        'Debugger.breakpointResolved',
        <String, dynamic>{'breakpointId': id, 'location': location},
        sessionId: sessionId,
      );
    }
    return <String, dynamic>{
      'breakpointId': id,
      'locations': locations,
    };
  }

  Map<String, dynamic> _debuggerSetBreakpoint(Map<String, dynamic> params) {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    final locationRaw = params['location'];
    if (locationRaw is! Map) {
      throw const _CdpException(
          -32602, 'Invalid params: location must be an object');
    }
    final scriptId = locationRaw['scriptId'];
    if (scriptId is! String || scriptId.isEmpty) {
      throw const _CdpException(-32602,
          'Invalid params: location.scriptId must be a non-empty string');
    }
    if (!_scriptSources.containsKey(scriptId)) {
      throw _CdpException(-32000, 'No script with given id: $scriptId');
    }
    final lineRaw = locationRaw['lineNumber'];
    if (lineRaw is! num || !lineRaw.isFinite || lineRaw < 0) {
      throw const _CdpException(-32602,
          'Invalid params: location.lineNumber must be a non-negative number');
    }
    final colRaw = locationRaw['columnNumber'];
    if (colRaw != null &&
        (colRaw is! num || !colRaw.isFinite || colRaw < 0)) {
      throw const _CdpException(-32602,
          'Invalid params: location.columnNumber must be a non-negative number');
    }
    final column = colRaw is num ? colRaw.toInt() : 0;
    final id = 'bp-${++_breakpointCounter}';
    _breakpoints[id] = <String, dynamic>{
      'breakpointId': id,
      'url': _scriptUrls[scriptId] ?? '',
      'scriptId': scriptId,
      'lineNumber': lineRaw.toInt(),
      'columnNumber': column,
    };
    return <String, dynamic>{
      'breakpointId': id,
      'actualLocation': <String, dynamic>{
        'scriptId': scriptId,
        'lineNumber': lineRaw.toInt(),
        'columnNumber': column,
      },
    };
  }

  Map<String, dynamic> _debuggerRemoveBreakpoint(Map<String, dynamic> params) {
    final id = _requireStringParam(params, 'breakpointId');
    if (_breakpoints.remove(id) == null) {
      throw _CdpException(-32000, 'Breakpoint not found: $id');
    }
    return <String, dynamic>{};
  }

  Map<String, dynamic> _syntheticPausedParams(_CdpTab tab) =>
      <String, dynamic>{
        'reason': 'other',
        'callFrames': <Map<String, dynamic>>[
          <String, dynamic>{
            'callFrameId': 'call-frame-1',
            'functionName': '(synthetic)',
            'functionLocation': <String, dynamic>{
              'scriptId': '1',
              'lineNumber': 0,
              'columnNumber': 0,
            },
            'location': <String, dynamic>{
              'scriptId': '1',
              'lineNumber': 0,
              'columnNumber': 0,
            },
            'url': tab.url,
            'scopeChain': <dynamic>[],
            'this': <String, dynamic>{
              'type': 'object',
              'className': 'Window',
              'description': 'Window',
            },
          },
        ],
        'hitBreakpoints': <dynamic>[],
      };

  Map<String, dynamic> _debuggerPause(_CdpTab tab, String? sessionId) {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    debuggerPaused = true;
    _pausedCallFrameId = 'call-frame-1';
    _queueEvent('Debugger.paused', _syntheticPausedParams(tab),
        sessionId: sessionId);
    return <String, dynamic>{};
  }

  Map<String, dynamic> _debuggerResume(String? sessionId) {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    if (debuggerPaused) {
      debuggerPaused = false;
      _pausedCallFrameId = null;
      _queueEvent('Debugger.resumed', <String, dynamic>{},
          sessionId: sessionId);
    }
    return <String, dynamic>{};
  }

  Map<String, dynamic> _debuggerStep(
    String step,
    _CdpTab tab,
    String? sessionId,
  ) {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    if (!debuggerPaused) {
      throw _CdpException(
          -32000, 'Can only perform $step while debugger is paused');
    }
    _queueEvent('Debugger.resumed', <String, dynamic>{},
        sessionId: sessionId);
    _queueEvent('Debugger.paused', _syntheticPausedParams(tab),
        sessionId: sessionId);
    return <String, dynamic>{};
  }

  Future<Map<String, dynamic>> _debuggerEvaluateOnCallFrame(
    Map<String, dynamic> params,
  ) async {
    if (!debuggerEnabled) {
      throw const _CdpException(-32000, 'Debugger is not enabled');
    }
    final callFrameId = _requireStringParam(params, 'callFrameId');
    if (!debuggerPaused || callFrameId != _pausedCallFrameId) {
      throw _CdpException(
          -32000, 'No paused call frame with id: $callFrameId');
    }
    final expression = params['expression'];
    if (expression is! String) {
      throw const _CdpException(
          -32602, 'Invalid params: expression must be a string');
    }
    if (expression.length > server.maxScriptChars) {
      throw _CdpException(-32602,
          'Invalid params: expression exceeds ${server.maxScriptChars} characters');
    }
    return _evaluateExpression(
      expression,
      returnByValue: params['returnByValue'] == true,
      objectGroup:
          params['objectGroup'] is String ? params['objectGroup'] as String : null,
    );
  }

  // -------------------------------------------------------------------------
  // DOM helpers
  // -------------------------------------------------------------------------

  String _querySelectorScript(String selector) =>
      '(function(){try{'
      'var el=document.querySelector(${jsonEncode(selector)});'
      'if(!el)return "";'
      'return "found:"+((el.tagName)||"ELEMENT");'
      '}catch(e){return "Error:"+e;}})()';

  String _querySelectorAllScript(String selector) =>
      '(function(){try{'
      'var list=document.querySelectorAll(${jsonEncode(selector)});'
      'return String(list.length);'
      '}catch(e){return "Error:"+e;}})()';

  void _throwIfEvalError(Map<String, dynamic> result, String operation) {
    final err = result['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      throw _CdpException(-32000, '$operation failed: $err');
    }
    final out = '${result['result'] ?? ''}';
    if (out.startsWith('Error:')) {
      throw _CdpException(-32000, '$operation failed: $out');
    }
  }

  Future<Map<String, dynamic>> _buildDocument(
    _CdpTab tab,
    Map<String, dynamic> params,
  ) async {
    final snap = await server.session.snapshot(maxChars: 32000, maxBoxes: 80);
    final title = '${snap['title'] ?? tab.title}';
    final url = '${snap['url'] ?? tab.url}';
    final textNodes = <Map<String, dynamic>>[];
    final boxes = snap['boxes'];
    var nextTextNodeId = 4;
    if (boxes is List) {
      for (final box in boxes) {
        if (box is! Map) continue;
        final text = '${box['text'] ?? ''}'.trim();
        if (text.isEmpty) continue;
        textNodes.add(<String, dynamic>{
          'nodeId': nextTextNodeId,
          'backendNodeId': nextTextNodeId,
          'parentId': 3,
          'nodeType': 3,
          'nodeName': '#text',
          'localName': '',
          'nodeValue': clipText(text, 240),
          'childNodeCount': 0,
        });
        nextTextNodeId++;
        if (textNodes.length >= 60) break;
      }
    }
    if (textNodes.isEmpty) {
      final text = '${snap['text'] ?? ''}'.trim();
      if (text.isNotEmpty) {
        textNodes.add(<String, dynamic>{
          'nodeId': nextTextNodeId,
          'backendNodeId': nextTextNodeId,
          'parentId': 3,
          'nodeType': 3,
          'nodeName': '#text',
          'localName': '',
          'nodeValue': clipText(text, 240),
          'childNodeCount': 0,
        });
      }
    }
    final body = <String, dynamic>{
      'nodeId': 3,
      'backendNodeId': 3,
      'parentId': 2,
      'nodeType': 1,
      'nodeName': 'BODY',
      'localName': 'body',
      'nodeValue': '',
      'attributes': <String>[],
      'childNodeCount': textNodes.length,
      if (textNodes.isNotEmpty) 'children': textNodes,
    };
    final html = <String, dynamic>{
      'nodeId': 2,
      'backendNodeId': 2,
      'parentId': 1,
      'nodeType': 1,
      'nodeName': 'HTML',
      'localName': 'html',
      'nodeValue': '',
      'attributes': <String>[],
      'childNodeCount': 1,
      'children': <Map<String, dynamic>>[body],
    };
    Map<String, dynamic> root = <String, dynamic>{
      'nodeId': 1,
      'backendNodeId': 1,
      'nodeType': 9,
      'nodeName': '#document',
      'localName': '',
      'nodeValue': '',
      'childNodeCount': 1,
      'children': <Map<String, dynamic>>[html],
      'documentURL': url,
      'baseURL': url,
      'xmlVersion': '',
      'frameId': 'main',
      'title': title,
    };
    final depthRaw = params['depth'];
    if (depthRaw is num) {
      final depth = depthRaw.toInt();
      if (depth >= 0) {
        root = _trimDomDepth(root, depth);
      }
    }
    return <String, dynamic>{'root': root};
  }

  Map<String, dynamic> _trimDomDepth(Map<String, dynamic> node, int depth) {
    final copy = Map<String, dynamic>.from(node);
    if (depth <= 0) {
      copy.remove('children');
      return copy;
    }
    final children = copy['children'];
    if (children is List) {
      copy['children'] = <Map<String, dynamic>>[
        for (final child in children)
          if (child is Map)
            _trimDomDepth(Map<String, dynamic>.from(child), depth - 1),
      ];
    }
    return copy;
  }

  Map<String, dynamic> _describeNode(int nodeId) {
    if (nodeId == 1) {
      return <String, dynamic>{
        'nodeId': 1,
        'backendNodeId': 1,
        'nodeType': 9,
        'nodeName': '#document',
        'localName': '',
        'nodeValue': '',
        'childNodeCount': 1,
      };
    }
    if (nodeId == 2) {
      return <String, dynamic>{
        'nodeId': 2,
        'backendNodeId': 2,
        'nodeType': 1,
        'nodeName': 'HTML',
        'localName': 'html',
        'nodeValue': '',
        'attributes': <String>[],
        'childNodeCount': 1,
      };
    }
    if (nodeId == 3) {
      return <String, dynamic>{
        'nodeId': 3,
        'backendNodeId': 3,
        'nodeType': 1,
        'nodeName': 'BODY',
        'localName': 'body',
        'nodeValue': '',
        'attributes': <String>[],
        'childNodeCount': 0,
      };
    }
    if (nodeId >= 4 && nodeId < 10000) {
      return <String, dynamic>{
        'nodeId': nodeId,
        'backendNodeId': nodeId,
        'nodeType': 3,
        'nodeName': '#text',
        'localName': '',
        'nodeValue': '',
        'childNodeCount': 0,
      };
    }
    if (_queryNodeIds.containsValue(nodeId)) {
      return <String, dynamic>{
        'nodeId': nodeId,
        'backendNodeId': nodeId,
        'nodeType': 1,
        'nodeName': 'ELEMENT',
        'localName': 'element',
        'nodeValue': '',
        'attributes': <String>[],
        'childNodeCount': 0,
      };
    }
    throw _CdpException(-32000, 'No node with given id: $nodeId');
  }

  // -------------------------------------------------------------------------
  // Runtime value helpers
  // -------------------------------------------------------------------------

  String _storeObject(Object? value, {String? objectGroup}) {
    final id = 'cdp-object-${_nextObjectId++}';
    objects[id] = value;
    _objectGroups[id] = objectGroup;
    return id;
  }

  Map<String, dynamic> _parseEvalString(
    String out,
    bool returnByValue, {
    String? objectGroup,
  }) {
    final trimmed = out.trim();
    if (trimmed == 'undefined') {
      return <String, dynamic>{'type': 'undefined'};
    }
    if (trimmed == 'null') {
      return <String, dynamic>{
        'type': 'object',
        'subtype': 'null',
        'value': null,
        'description': 'null',
      };
    }
    if (trimmed == 'true' || trimmed == 'false') {
      return <String, dynamic>{
        'type': 'boolean',
        'value': trimmed == 'true',
        'description': trimmed,
      };
    }
    if (RegExp(r'^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$')
        .hasMatch(trimmed)) {
      final numValue = num.tryParse(trimmed);
      if (numValue != null) {
        return <String, dynamic>{
          'type': 'number',
          'value': numValue,
          'description': trimmed,
        };
      }
    }
    if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
        (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map || decoded is List) {
          return _remoteForValue(decoded,
              includeValue: returnByValue, objectGroup: objectGroup);
        }
      } catch (_) {
        // Not JSON; fall through to a string remote object.
      }
    }
    return <String, dynamic>{
      'type': 'string',
      'value': out,
      'description': out,
    };
  }

  Map<String, dynamic> _remoteForValue(
    Object? value, {
    bool includeValue = false,
    String? objectGroup,
  }) {
    if (identical(value, jsUndefined)) {
      return <String, dynamic>{'type': 'undefined'};
    }
    if (value == null) {
      return <String, dynamic>{
        'type': 'object',
        'subtype': 'null',
        'value': null,
        'description': 'null',
      };
    }
    if (value is bool) {
      return <String, dynamic>{
        'type': 'boolean',
        'value': value,
        'description': '$value',
      };
    }
    if (value is num) {
      return <String, dynamic>{
        'type': 'number',
        'value': value,
        'description': '$value',
      };
    }
    if (value is String) {
      return <String, dynamic>{
        'type': 'string',
        'value': value,
        'description': value,
      };
    }
    if (value is List) {
      final id = includeValue
          ? null
          : _storeObject(value, objectGroup: objectGroup);
      return <String, dynamic>{
        'type': 'object',
        'subtype': 'array',
        'className': 'Array',
        'description': 'Array(${value.length})',
        if (includeValue) 'value': value,
        if (id != null) 'objectId': id,
      };
    }
    if (value is Map) {
      final id = includeValue
          ? null
          : _storeObject(value, objectGroup: objectGroup);
      return <String, dynamic>{
        'type': 'object',
        'className': 'Object',
        'description': 'Object',
        if (includeValue) 'value': value,
        if (id != null) 'objectId': id,
      };
    }
    return <String, dynamic>{
      'type': 'string',
      'value': '$value',
      'description': '$value',
    };
  }

  // -------------------------------------------------------------------------
  // Event streaming helpers
  // -------------------------------------------------------------------------

  Future<void> _flushEvents() async {
    if (_closed || _flushing) return;
    _flushing = true;
    try {
      if (networkEnabled) await _flushNetwork();
      if (runtimeEnabled || logEnabled) await _flushConsole();
    } catch (_) {
      // Session may be closing; polling will retry while the client lives.
    } finally {
      _flushing = false;
    }
  }

  String _networkKey(Map<String, dynamic> entry) => jsonEncode(<dynamic>[
        entry['url'],
        entry['method'],
        entry['status'],
        entry['time'],
        entry['size'],
        entry['type'],
        entry['error'],
      ]);

  Future<void> _flushNetwork() async {
    Map<String, dynamic> result;
    try {
      result = await server._sync(
          () => server.session.networkLog(limit: 200));
    } catch (_) {
      return;
    }
    if (_closed || !networkEnabled) return;
    final entriesRaw = result['entries'];
    if (entriesRaw is! List) return;
    final entries = <Map<String, dynamic>>[];
    for (final item in entriesRaw) {
      if (item is Map) entries.add(Map<String, dynamic>.from(item));
    }
    final keys = entries.map(_networkKey).toList();
    var newCount = 0;
    if (_lastNetworkKeys.isEmpty) {
      newCount = entries.length;
    } else {
      final oldHead = _lastNetworkKeys.first;
      final found = keys.indexOf(oldHead);
      if (found >= 0) {
        newCount = found;
      } else {
        final oldSet = _lastNetworkKeys.toSet();
        var firstOld = keys.length;
        for (var i = 0; i < keys.length; i++) {
          if (oldSet.contains(keys[i])) {
            firstOld = i;
            break;
          }
        }
        newCount = firstOld == keys.length ? entries.length : firstOld;
      }
    }
    _lastNetworkKeys = keys;
    if (newCount <= 0) return;
    final fresh = entries.take(newCount).toList().reversed;
    for (final entry in fresh) {
      _emitNetworkEntry(entry);
    }
  }

  void _emitNetworkEntry(Map<String, dynamic> entry) {
    final requestId = 'req-${++_networkReqCounter}';
    final url = '${entry['url'] ?? ''}';
    final method = '${entry['method'] ?? 'GET'}'.toUpperCase();
    final status = (entry['status'] as num?)?.toInt() ?? 0;
    final size = (entry['size'] as num?)?.toInt() ?? 0;
    final error = entry['error'];
    final type = _cdpResourceType('${entry['type'] ?? 'other'}');
    final ts = server.timestampSeconds();
    final parsedTime = entry['time'] is String
        ? DateTime.tryParse(entry['time'] as String)
        : null;
    final wallTime =
        (parsedTime ?? DateTime.now()).millisecondsSinceEpoch / 1000.0;
    sendEvent('Network.requestWillBeSent', <String, dynamic>{
      'requestId': requestId,
      'loaderId': _loaderId,
      'documentURL': url,
      'request': <String, dynamic>{
        'url': url,
        'method': method,
        'headers': <String, dynamic>{},
        'mixedContentType': 'none',
        'initialPriority': 'High',
        'referrerPolicy': 'strict-origin-when-cross-origin',
      },
      'timestamp': ts,
      'wallTime': wallTime,
      'initiator': <String, dynamic>{'type': 'other'},
      'redirectHasExtraInfo': false,
      'type': type,
      'frameId': 'main',
      'hasUserGesture': false,
    });
    final hasError = error != null && '$error'.trim().isNotEmpty;
    if (status == 0 || hasError) {
      sendEvent('Network.loadingFailed', <String, dynamic>{
        'requestId': requestId,
        'timestamp': ts,
        'type': type,
        'errorText': hasError ? '$error' : 'net::ERR_FAILED',
        'canceled': false,
      });
      return;
    }
    sendEvent('Network.responseReceived', <String, dynamic>{
      'requestId': requestId,
      'loaderId': _loaderId,
      'timestamp': ts,
      'type': type,
      'response': <String, dynamic>{
        'url': url,
        'status': status,
        'statusText': _statusText(status),
        'headers': <String, dynamic>{},
        'mimeType': _mimeForType(type),
        'connectionReused': false,
        'connectionId': 0,
        'encodedDataLength': size,
        'securityState': 'neutral',
        'protocol': 'http/1.1',
      },
      'hasExtraInfo': false,
      'frameId': 'main',
    });
    sendEvent('Network.loadingFinished', <String, dynamic>{
      'requestId': requestId,
      'timestamp': ts,
      'encodedDataLength': size,
    });
  }

  Future<void> _flushConsole() async {
    Map<String, dynamic> result;
    try {
      result = await server._sync(
          () => server.session.consoleLogs(limit: 200));
    } catch (_) {
      return;
    }
    if (_closed || (!runtimeEnabled && !logEnabled)) return;
    final logsRaw = result['logs'];
    if (logsRaw is! List) return;
    final logs = logsRaw.map((e) => '$e').toList();
    final total = (result['count'] as num?)?.toInt() ?? logs.length;
    var newCount = 0;
    if (total > _consoleEmitted) {
      newCount = total - _consoleEmitted;
      if (newCount > logs.length) newCount = logs.length;
    } else if (total < _consoleEmitted) {
      _consoleEmitted = 0;
      newCount = logs.length;
    }
    if (newCount <= 0) {
      _consoleEmitted = total;
      return;
    }
    final start = logs.length - newCount;
    final fresh = logs.sublist(start < 0 ? 0 : start);
    _consoleEmitted = total;
    final wallTime = DateTime.now().millisecondsSinceEpoch / 1000.0;
    for (final text in fresh) {
      final level = _consoleLevel(text);
      if (runtimeEnabled) {
        sendEvent('Runtime.consoleAPICalled', <String, dynamic>{
          'type': level == 'error'
              ? 'error'
              : (level == 'warning' ? 'warning' : 'log'),
          'args': <Map<String, dynamic>>[
            <String, dynamic>{
              'type': 'string',
              'value': text,
              'description': text,
            },
          ],
          'executionContextId': 1,
          'timestamp': wallTime,
          'stackTrace': <String, dynamic>{'callFrames': <dynamic>[]},
        });
      }
      if (logEnabled) {
        sendEvent('Log.entryAdded', <String, dynamic>{
          'entry': <String, dynamic>{
            'source': 'javascript',
            'level': level,
            'text': text,
            'timestamp': wallTime,
            'url': '',
            'lineNumber': 0,
            'stackTrace': <String, dynamic>{'callFrames': <dynamic>[]},
          },
        });
      }
    }
  }

  String _consoleLevel(String text) {
    final lower = text.trim().toLowerCase();
    if (lower.startsWith('error') ||
        lower.startsWith('uncaught') ||
        lower.contains('error:')) {
      return 'error';
    }
    if (lower.startsWith('warn')) return 'warning';
    return 'info';
  }

  String _cdpResourceType(String raw) {
    switch (raw.toLowerCase()) {
      case 'document':
        return 'Document';
      case 'script':
        return 'Script';
      case 'stylesheet':
      case 'css':
        return 'Stylesheet';
      case 'image':
        return 'Image';
      case 'font':
        return 'Font';
      case 'media':
        return 'Media';
      case 'fetch':
        return 'Fetch';
      case 'xhr':
        return 'XHR';
      default:
        return 'Other';
    }
  }

  String _mimeForType(String type) {
    switch (type) {
      case 'Document':
        return 'text/html';
      case 'Script':
        return 'application/javascript';
      case 'Stylesheet':
        return 'text/css';
      case 'Image':
        return 'image/png';
      case 'Font':
        return 'font/woff2';
      default:
        return 'application/octet-stream';
    }
  }

  String _statusText(int status) {
    switch (status) {
      case 200:
        return 'OK';
      case 204:
        return 'No Content';
      case 301:
        return 'Moved Permanently';
      case 302:
        return 'Found';
      case 304:
        return 'Not Modified';
      case 400:
        return 'Bad Request';
      case 401:
        return 'Unauthorized';
      case 403:
        return 'Forbidden';
      case 404:
        return 'Not Found';
      case 500:
        return 'Internal Server Error';
      default:
        return '';
    }
  }

  String _originOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return 'null';
    final portPart = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host}$portPart';
  }

  Map<String, dynamic> _frameInfo(String url) => <String, dynamic>{
        'id': 'main',
        'loaderId': _loaderId,
        'url': url,
        'domainAndRegistry': '',
        'mimeType': 'text/html',
        'secureContext': url.startsWith('https://'),
        'crossOriginIsolatedContextType': 'NotIsolated',
        'securityOrigin': _originOf(url),
        'gatedAPIFeatures': <dynamic>[],
      };
}

// ---------------------------------------------------------------------------
// Runtime.callFunctionOn: safe mini-evaluator over stored JSON values
// ---------------------------------------------------------------------------

const Object jsUndefined = _JsUndefined();

class _JsUndefined {
  const _JsUndefined();

  @override
  String toString() => 'undefined';
}

class _ParsedFunction {
  final List<String> params;
  final String? body;
  final String? expression;

  const _ParsedFunction({
    required this.params,
    this.body,
    this.expression,
  });
}

class StoredFunctionEvaluator {
  final Object? self;
  final List<Object?> args;
  final Map<String, Object?> _env = <String, Object?>{};

  StoredFunctionEvaluator(this.self, this.args);

  Object? invoke(String declaration) {
    var decl = declaration.trim();
    while (decl.endsWith(';')) {
      decl = decl.substring(0, decl.length - 1).trimRight();
    }
    final parsed = _parseFunction(decl);
    if (parsed == null) {
      throw FormatException('unsupported function declaration syntax');
    }
    for (var i = 0; i < parsed.params.length; i++) {
      _env[parsed.params[i]] = i < args.length ? args[i] : jsUndefined;
    }
    if (parsed.expression != null) {
      return _eval(parsed.expression!);
    }
    final body = (parsed.body ?? '').trim();
    if (body.isEmpty) return jsUndefined;
    final ret = RegExp(r'\breturn\b').firstMatch(body);
    if (ret == null) {
      throw FormatException('function body has no return statement');
    }
    var expr = body.substring(ret.end).trim();
    if (expr.endsWith(';')) {
      expr = expr.substring(0, expr.length - 1).trim();
    }
    final semicolon = _findTopLevelSemicolon(expr);
    if (semicolon >= 0) expr = expr.substring(0, semicolon).trim();
    if (expr.isEmpty) return jsUndefined;
    return _eval(expr);
  }

  _ParsedFunction? _parseFunction(String decl) {
    final fn = RegExp(
      r'^(?:async\s+)?function\s*[A-Za-z0-9_$]*\s*\(([^)]*)\)\s*\{([\s\S]*)\}$',
    ).firstMatch(decl);
    if (fn != null) {
      return _ParsedFunction(
        params: _parseParams(fn.group(1) ?? ''),
        body: fn.group(2) ?? '',
      );
    }
    final arrowBlock = RegExp(
      r'^(?:async\s+)?(?:\(([^)]*)\)|([A-Za-z_$][A-Za-z0-9_$]*))\s*=>\s*\{([\s\S]*)\}$',
    ).firstMatch(decl);
    if (arrowBlock != null) {
      final rawParams = arrowBlock.group(1) ?? arrowBlock.group(2) ?? '';
      return _ParsedFunction(
        params: _parseParams(rawParams),
        body: arrowBlock.group(3) ?? '',
      );
    }
    final arrowExpr = RegExp(
      r'^(?:async\s+)?(?:\(([^)]*)\)|([A-Za-z_$][A-Za-z0-9_$]*))\s*=>\s*([\s\S]+)$',
    ).firstMatch(decl);
    if (arrowExpr != null) {
      final rawParams = arrowExpr.group(1) ?? arrowExpr.group(2) ?? '';
      var expr = (arrowExpr.group(3) ?? '').trim();
      if (expr.endsWith(';')) {
        expr = expr.substring(0, expr.length - 1).trim();
      }
      return _ParsedFunction(
        params: _parseParams(rawParams),
        expression: expr,
      );
    }
    return null;
  }

  List<String> _parseParams(String raw) {
    final out = <String>[];
    for (final part in raw.split(',')) {
      var name = part.trim();
      if (name.isEmpty) continue;
      final eq = name.indexOf('=');
      if (eq >= 0) name = name.substring(0, eq).trim();
      if (name.startsWith('...')) {
        throw FormatException('rest parameters are not supported');
      }
      if (!RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(name)) {
        throw FormatException('unsupported parameter syntax: $name');
      }
      out.add(name);
    }
    return out;
  }

  int _findTopLevelSemicolon(String expr) {
    var quote = '';
    var escape = false;
    var depth = 0;
    for (var i = 0; i < expr.length; i++) {
      final ch = expr[i];
      if (quote.isNotEmpty) {
        if (escape) {
          escape = false;
        } else if (ch == r'\') {
          escape = true;
        } else if (ch == quote) {
          quote = '';
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
      } else if (ch == '(' || ch == '[' || ch == '{') {
        depth++;
      } else if (ch == ')' || ch == ']' || ch == '}') {
        depth--;
      } else if (ch == ';' && depth == 0) {
        return i;
      }
    }
    return -1;
  }

  Object? _eval(String raw) {
    var expr = raw.trim();
    while (expr.endsWith(';')) {
      expr = expr.substring(0, expr.length - 1).trim();
    }
    if (expr.isEmpty) throw FormatException('empty expression');
    while (expr.startsWith('(') &&
        expr.endsWith(')') &&
        _matchingClose(expr, 0) == expr.length - 1) {
      expr = expr.substring(1, expr.length - 1).trim();
      if (expr.isEmpty) throw FormatException('empty expression');
    }
    if (expr == 'true') return true;
    if (expr == 'false') return false;
    if (expr == 'null') return null;
    if (expr == 'undefined') return jsUndefined;
    if (expr == 'NaN') return double.nan;
    if (expr == 'Infinity') return double.infinity;
    if (expr.startsWith('"') || expr.startsWith("'")) {
      final parsed = _readQuoted(expr, 0);
      if (parsed.end == expr.length) return parsed.value;
    }
    final numberMatch =
        RegExp(r'^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?').firstMatch(expr);
    if (numberMatch != null && numberMatch.end == expr.length) {
      final text = numberMatch.group(0)!;
      return text.contains('.') || text.contains('e') || text.contains('E')
          ? double.parse(text)
          : int.parse(text);
    }
    if (expr.startsWith('typeof ')) {
      return _typeOf(_eval(expr.substring('typeof '.length)));
    }
    if (expr.startsWith('!')) {
      return !_truthy(_eval(expr.substring(1)));
    }
    if (expr.startsWith('-') && expr.length > 1) {
      final value = _toNumber(_eval(expr.substring(1)));
      return value is int ? -value : -value.toDouble();
    }
    Object? combine(String op) {
      final idx = _findTopLevelOp(expr, op);
      if (idx < 0) return _sentinel;
      final left = _eval(expr.substring(0, idx));
      final right = _eval(expr.substring(idx + op.length));
      switch (op) {
        case '??':
          return (left == null || identical(left, jsUndefined)) ? right : left;
        case '||':
          return _truthy(left) ? left : right;
        case '&&':
          return _truthy(left) ? right : left;
        case '+':
          if (left is num && right is num) return left + right;
          return _jsToString(left) + _jsToString(right);
        case '-':
          return _numOp(left, right, (a, b) => a - b);
        case '*':
          return _numOp(left, right, (a, b) => a * b);
        case '/':
          return _toNumber(left) / _toNumber(right);
        case '%':
          return _toNumber(left) % _toNumber(right);
        case '===':
          return _strictEquals(left, right);
        case '!==':
          return !_strictEquals(left, right);
        case '==':
          return _looseEquals(left, right);
        case '!=':
          return !_looseEquals(left, right);
        case '<':
          return _compare(left, right) < 0;
        case '<=':
          return _compare(left, right) <= 0;
        case '>':
          return _compare(left, right) > 0;
        case '>=':
          return _compare(left, right) >= 0;
      }
      return _sentinel;
    }

    for (final op in <String>[
      '??',
      '||',
      '&&',
      '===',
      '!==',
      '==',
      '!=',
      '<=',
      '>=',
      '<',
      '>',
      '+',
      '-',
      '*',
      '/',
      '%',
    ]) {
      final result = combine(op);
      if (!identical(result, _sentinel)) return result;
    }
    return _evalAccess(expr);
  }

  static const Object _sentinel = _Sentinel();

  int _findTopLevelOp(String expr, String op) {
    var quote = '';
    var escape = false;
    var depth = 0;
    var found = -1;
    for (var i = 0; i <= expr.length - op.length; i++) {
      final ch = expr[i];
      if (quote.isNotEmpty) {
        if (escape) {
          escape = false;
        } else if (ch == r'\') {
          escape = true;
        } else if (ch == quote) {
          quote = '';
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
        continue;
      }
      if (ch == '(' || ch == '[' || ch == '{') {
        depth++;
        continue;
      }
      if (ch == ')' || ch == ']' || ch == '}') {
        depth--;
        continue;
      }
      if (depth != 0) continue;
      if (expr.substring(i, i + op.length) != op) continue;
      // Avoid splitting unary +/- or HTML-like comparisons inside operators.
      if (op == '+' || op == '-' || op == '*' || op == '/' || op == '%') {
        var p = i - 1;
        while (p >= 0 && expr[p].trim().isEmpty) {
          p--;
        }
        if (p < 0) continue;
        const beforeOps = '([,=<>!&|?+-*/%:';
        if (beforeOps.contains(expr[p])) continue;
      }
      if ((op == '==' || op == '!=') &&
          ((i + 2 < expr.length && expr[i + 2] == '=') ||
              (i > 0 && (expr[i - 1] == '=' || expr[i - 1] == '!')))) {
        continue;
      }
      if ((op == '<' || op == '>') &&
          i + 1 < expr.length &&
          (expr[i + 1] == '=')) {
        continue;
      }
      if ((op == '||' || op == '&&' || op == '??') &&
          (i > 0 && expr[i - 1] == op[0])) {
        continue;
      }
      found = i;
    }
    return found;
  }

  Object? _evalAccess(String expr) {
    var pos = 0;
    Object? base;
    Object? readPrimary() {
      final rest = expr.substring(pos).trimLeft();
      // Keep pos in sync with leading whitespace.
      pos = expr.length - rest.length;
      if (rest.startsWith('this') &&
          (rest.length == 4 ||
              !RegExp(r'[A-Za-z0-9_$]').hasMatch(rest[4]))) {
        pos += 4;
        return self;
      }
      final callMatch = RegExp(
        r'^(JSON\.(?:stringify|parse)|Object\.(?:keys|values)|Array\.isArray|String|Number|Boolean|parseInt|parseFloat)\s*\(',
      ).firstMatch(rest);
      if (callMatch != null) {
        final name = callMatch.group(1)!;
        final open = pos + callMatch.end - 1;
        final close = _matchingClose(expr, open);
        if (close < 0) throw FormatException('unterminated call to $name');
        final argsRaw = expr.substring(open + 1, close).trim();
        final callArgs = <Object?>[];
        if (argsRaw.isNotEmpty) {
          for (final part in _splitTopLevel(argsRaw, ',')) {
            callArgs.add(_eval(part));
          }
        }
        pos = close + 1;
        return _applyCall(name, callArgs);
      }
      if (rest.isEmpty) throw FormatException('unexpected end of expression');
      final first = rest[0];
      if (first == '"' || first == "'") {
        final parsed = _readQuoted(expr, pos);
        pos = parsed.end;
        return parsed.value;
      }
      final number =
          RegExp(r'^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?').firstMatch(rest);
      if (number != null) {
        final text = number.group(0)!;
        pos += number.end;
        return text.contains('.') ||
                text.contains('e') ||
                text.contains('E')
            ? double.parse(text)
            : int.parse(text);
      }
      if (first == '(') {
        final close = _matchingClose(expr, pos);
        if (close < 0) throw FormatException('unterminated parenthesis');
        final value = _eval(expr.substring(pos + 1, close));
        pos = close + 1;
        return value;
      }
      final ident = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*').firstMatch(rest);
      if (ident != null) {
        final name = ident.group(0)!;
        pos += ident.end;
        if (name == 'NaN') return double.nan;
        if (name == 'Infinity') return double.infinity;
        if (_env.containsKey(name)) return _env[name];
        throw FormatException('unknown identifier: $name');
      }
      throw FormatException('unsupported expression: $expr');
    }

    base = readPrimary();
    while (true) {
      while (pos < expr.length && expr[pos].trim().isEmpty) {
        pos++;
      }
      if (pos >= expr.length) break;
      final ch = expr[pos];
      if (ch == '.') {
        pos++;
        final ident =
            RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*').firstMatch(expr.substring(pos));
        if (ident == null) throw FormatException('invalid property access');
        pos += ident.end;
        base = _getProperty(base, ident.group(0)!);
      } else if (ch == '[') {
        final close = _matchingClose(expr, pos);
        if (close < 0) throw FormatException('unterminated index');
        final index = _eval(expr.substring(pos + 1, close));
        pos = close + 1;
        base = _getProperty(base, index);
      } else {
        throw FormatException('unsupported operator in expression: $expr');
      }
    }
    return base;
  }

  int _matchingClose(String expr, int openIndex) {
    final open = expr[openIndex];
    final close = open == '('
        ? ')'
        : open == '['
            ? ']'
            : '}';
    var depth = 0;
    var quote = '';
    var escape = false;
    for (var i = openIndex; i < expr.length; i++) {
      final ch = expr[i];
      if (quote.isNotEmpty) {
        if (escape) {
          escape = false;
        } else if (ch == r'\') {
          escape = true;
        } else if (ch == quote) {
          quote = '';
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
      } else if (ch == open) {
        depth++;
      } else if (ch == close) {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }

  List<String> _splitTopLevel(String raw, String separator) {
    final out = <String>[];
    var start = 0;
    var depth = 0;
    var quote = '';
    var escape = false;
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (quote.isNotEmpty) {
        if (escape) {
          escape = false;
        } else if (ch == r'\') {
          escape = true;
        } else if (ch == quote) {
          quote = '';
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
      } else if (ch == '(' || ch == '[' || ch == '{') {
        depth++;
      } else if (ch == ')' || ch == ']' || ch == '}') {
        depth--;
      } else if (depth == 0 && ch == separator) {
        out.add(raw.substring(start, i));
        start = i + 1;
      }
    }
    out.add(raw.substring(start));
    return out;
  }

  ({String value, int end}) _readQuoted(String expr, int start) {
    final quote = expr[start];
    final buffer = StringBuffer();
    var i = start + 1;
    while (i < expr.length) {
      final ch = expr[i];
      if (ch == r'\' && i + 1 < expr.length) {
        final next = expr[i + 1];
        switch (next) {
          case 'n':
            buffer.write('\n');
            break;
          case 'r':
            buffer.write('\r');
            break;
          case 't':
            buffer.write('\t');
            break;
          case '\\':
            buffer.write('\\');
            break;
          case '"':
            buffer.write('"');
            break;
          case "'":
            buffer.write("'");
            break;
          default:
            buffer.write(next);
        }
        i += 2;
        continue;
      }
      if (ch == quote) {
        return (value: buffer.toString(), end: i + 1);
      }
      buffer.write(ch);
      i++;
    }
    throw FormatException('unterminated string literal');
  }

  Object? _getProperty(Object? base, Object? key) {
    final name = key is String ? key : _jsToString(key);
    if (base == null || identical(base, jsUndefined)) {
      throw FormatException('cannot read property $name of $base');
    }
    if (base is Map) {
      if (base.containsKey(name)) return base[name];
      return jsUndefined;
    }
    if (base is List) {
      if (name == 'length') return base.length;
      final idx = int.tryParse(name);
      if (idx != null && idx >= 0 && idx < base.length) return base[idx];
      return jsUndefined;
    }
    if (base is String) {
      if (name == 'length') return base.length;
      final idx = int.tryParse(name);
      if (idx != null && idx >= 0 && idx < base.length) {
        return base.substring(idx, idx + 1);
      }
      return jsUndefined;
    }
    return jsUndefined;
  }

  Object? _applyCall(String name, List<Object?> callArgs) {
    final first = callArgs.isEmpty ? jsUndefined : callArgs[0];
    switch (name) {
      case 'String':
        if (callArgs.isEmpty) return '';
        return _jsToString(first);
      case 'Number':
        if (callArgs.isEmpty) return 0;
        return _toNumber(first);
      case 'Boolean':
        return _truthy(first);
      case 'JSON.stringify':
        if (identical(first, jsUndefined)) return jsUndefined;
        if (first == null) return 'null';
        if (first is String) return jsonEncode(first);
        if (first is num || first is bool) return '$first';
        return jsonEncode(first);
      case 'JSON.parse':
        if (first is! String) {
          throw FormatException('JSON.parse expects a string');
        }
        return jsonDecode(first);
      case 'Object.keys':
        if (first is Map) return first.keys.map((k) => '$k').toList();
        if (first is List) {
          return <String>[for (var i = 0; i < first.length; i++) '$i'];
        }
        return <String>[];
      case 'Object.values':
        if (first is Map) return first.values.toList();
        if (first is List) return List<Object?>.from(first);
        return <Object?>[];
      case 'Array.isArray':
        return first is List;
      case 'parseInt':
        final text = _jsToString(first).trim();
        final m = RegExp(r'^[+-]?\d+').firstMatch(text);
        return m == null ? double.nan : int.tryParse(m.group(0)!) ?? double.nan;
      case 'parseFloat':
        final text = _jsToString(first).trim();
        final m = RegExp(r'^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?')
            .firstMatch(text);
        return m == null ? double.nan : double.tryParse(m.group(0)!) ?? double.nan;
    }
    throw FormatException('unsupported call: $name');
  }

  String _typeOf(Object? value) {
    if (identical(value, jsUndefined)) return 'undefined';
    if (value == null) return 'object';
    if (value is bool) return 'boolean';
    if (value is num) return 'number';
    if (value is String) return 'string';
    return 'object';
  }

  bool _truthy(Object? value) {
    if (value == null || identical(value, jsUndefined)) return false;
    if (value is bool) return value;
    if (value is num) return value != 0 && !value.isNaN;
    if (value is String) return value.isNotEmpty;
    return true;
  }

  String _jsToString(Object? value) {
    if (identical(value, jsUndefined)) return 'undefined';
    if (value == null) return 'null';
    if (value is bool) return '$value';
    if (value is num) {
      if (value is double && value.isFinite && value == value.truncateToDouble()) {
        return value.toInt().toString();
      }
      return '$value';
    }
    if (value is String) return value;
    if (value is List) return value.map(_jsToString).join(',');
    if (value is Map) {
      return value.entries.map((e) => '${e.key}: ${_jsToString(e.value)}').join(', ');
    }
    return '$value';
  }

  num _toNumber(Object? value) {
    if (identical(value, jsUndefined)) return double.nan;
    if (value == null) return 0;
    if (value is num) return value;
    if (value is bool) return value ? 1 : 0;
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return 0;
      return double.tryParse(trimmed) ?? double.nan;
    }
    return double.nan;
  }

  Object? _numOp(
    Object? a,
    Object? b,
    num Function(num, num) op,
  ) {
    final left = a is num ? a : _toNumber(a);
    final right = b is num ? b : _toNumber(b);
    return op(left, right);
  }

  bool _strictEquals(Object? a, Object? b) {
    if (identical(a, jsUndefined) || identical(b, jsUndefined)) {
      return identical(a, jsUndefined) && identical(b, jsUndefined);
    }
    if (a is num && b is num) return a == b;
    if (a is String && b is String) return a == b;
    if (a is bool && b is bool) return a == b;
    if (a == null || b == null) return a == null && b == null;
    return identical(a, b);
  }

  bool _looseEquals(Object? a, Object? b) {
    final aNull = a == null || identical(a, jsUndefined);
    final bNull = b == null || identical(b, jsUndefined);
    if (aNull || bNull) return aNull && bNull;
    if (a is num && b is String) return a == double.tryParse(b);
    if (a is String && b is num) return double.tryParse(a) == b;
    return _strictEquals(a, b);
  }

  int _compare(Object? a, Object? b) {
    if (a is String && b is String) return a.compareTo(b);
    final left = a is num ? a : _toNumber(a);
    final right = b is num ? b : _toNumber(b);
    if (left.isNaN || right.isNaN) return 1;
    return left.compareTo(right);
  }
}

class _Sentinel {
  const _Sentinel();
}

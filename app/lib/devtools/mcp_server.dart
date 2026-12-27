// MCP JSON-RPC server core + loopback HTTP transport.
//
// Pure Dart. `BrowserMcpServer` handles protocol messages independently of any
// transport so tests can drive it with in-memory streams or the HTTP server.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'cdp_server.dart';
import 'mcp_protocol.dart';
import 'mcp_tools.dart';

const String _defaultInstructions =
    'Opt-in Rust Browser MCP bridge. Tools operate on the browser session. '
    'Permissions default to read-only; navigation, JavaScript evaluation and '
    'page interaction must be enabled explicitly. No filesystem or shell '
    'tools are exposed. Call browser_snapshot first to inspect the page.';

/// Transport-independent MCP JSON-RPC handler.
class BrowserMcpServer {
  final McpBrowserSession session;
  final McpToolRegistry tools;
  final McpLimits limits;
  final String serverName;
  final String serverVersion;
  final String instructions;

  String? _negotiatedVersion;
  bool _initialized = false;

  BrowserMcpServer({
    required this.session,
    McpPermissionPolicy policy = const McpPermissionPolicy(),
    this.limits = const McpLimits(),
    McpAuditLog? audit,
    void Function(McpAuditEntry entry)? onAudit,
    this.serverName = 'rust-browser-mcp',
    this.serverVersion = '0.1.0',
    String? instructions,
  })  : instructions = instructions ?? _defaultInstructions,
        tools = McpToolRegistry(
          session: session,
          policy: policy,
          limits: limits,
          audit: audit,
          onAudit: onAudit,
        );

  String? get negotiatedProtocolVersion => _negotiatedVersion;
  bool get initialized => _initialized;

  /// Handles one JSON text payload (single message or JSON-RPC batch).
  ///
  /// Returns the JSON response text, or null for notifications.
  Future<String?> handleRawMessage(
    String raw, {
    String? source = 'stdio',
  }) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException catch (e) {
      return jsonEncode(McpJsonRpc.error(
        null,
        JsonRpcErrorCode.parseError,
        'Parse error: ${clipText(e.message, 160, addEllipsis: false)}',
      ));
    }
    if (decoded is List) {
      if (decoded.isEmpty) {
        return jsonEncode(McpJsonRpc.error(
          null,
          JsonRpcErrorCode.invalidRequest,
          'Invalid Request: empty batch',
        ));
      }
      final responses = <Map<String, dynamic>>[];
      for (final item in decoded) {
        final resp = await _handleDecoded(item, source: source);
        if (resp != null) responses.add(resp);
      }
      if (responses.isEmpty) return null;
      return jsonEncode(responses);
    }
    final response = await _handleDecoded(decoded, source: source);
    return response == null ? null : jsonEncode(response);
  }

  Future<Map<String, dynamic>?> _handleDecoded(
    Object? decoded, {
    String? source,
  }) async {
    McpRequest request;
    try {
      request = McpRequest.parse(decoded);
    } on McpException catch (e) {
      Object? id;
      if (decoded is Map) {
        final rawId = decoded['id'];
        if (rawId is String || rawId is num) id = rawId;
      }
      return McpJsonRpc.exception(e, id: id);
    }

    if (request.isNotification) {
      if (request.method == 'notifications/initialized') {
        _initialized = true;
      }
      return null;
    }

    try {
      return await _handleRequest(request, source: source);
    } on McpException catch (e) {
      return McpJsonRpc.exception(e, id: request.id);
    } catch (e) {
      return McpJsonRpc.error(
        request.id,
        JsonRpcErrorCode.internalError,
        'Internal error: $e',
      );
    }
  }

  Future<Map<String, dynamic>> _handleRequest(
    McpRequest request, {
    String? source,
  }) async {
    switch (request.method) {
      case 'initialize':
        final params = request.params;
        if (params.containsKey('protocolVersion') &&
            params['protocolVersion'] is! String) {
          throw const McpException(JsonRpcErrorCode.invalidParams,
              'Invalid params: protocolVersion must be a string');
        }
        final requested = params['protocolVersion'];
        final negotiated = requested is String &&
                mcpSupportedProtocolVersions.contains(requested)
            ? requested
            : mcpLatestProtocolVersion;
        _negotiatedVersion = negotiated;
        return McpJsonRpc.success(request.id, <String, dynamic>{
          'protocolVersion': negotiated,
          'capabilities': <String, dynamic>{
            'tools': <String, dynamic>{'listChanged': false},
          },
          'serverInfo': <String, dynamic>{
            'name': serverName,
            'version': serverVersion,
          },
          'instructions': instructions,
        });
      case 'ping':
        return McpJsonRpc.success(request.id, <String, dynamic>{});
      case 'tools/list':
        return McpJsonRpc.success(request.id, <String, dynamic>{
          'tools': tools.listToolsJson(),
        });
      case 'tools/call':
        final name = request.params['name'];
        if (name is! String || name.isEmpty) {
          throw const McpException(JsonRpcErrorCode.invalidParams,
              'Invalid params: name must be a non-empty string');
        }
        final rawArgs = request.params['arguments'];
        Map<String, dynamic> args;
        if (rawArgs == null) {
          args = <String, dynamic>{};
        } else if (rawArgs is Map) {
          args = Map<String, dynamic>.from(rawArgs);
        } else {
          throw const McpException(JsonRpcErrorCode.invalidParams,
              'Invalid params: arguments must be an object');
        }
        final result = await tools.callTool(name, args, source: source);
        return McpJsonRpc.success(request.id, result.toJson());
      default:
        throw McpException(
          JsonRpcErrorCode.methodNotFound,
          'Method not found: ${request.method}',
        );
    }
  }

  /// Serves newline-delimited JSON-RPC over byte streams.
  ///
  /// [source] is recorded in audit log entries (for example `stdio` or
  /// `http:127.0.0.1`). Set [closeOutput] when the server owns the sink.
  Future<void> serveStream(
    Stream<List<int>> input,
    StreamSink<List<int>> output, {
    String? source = 'stdio',
    bool closeOutput = false,
  }) async {
    late McpLineFramer framer;
    var closed = false;
    void writeLine(String line) {
      if (closed) return;
      output.add(utf8.encode('$line\n'));
    }

    framer = McpLineFramer(
      maxLineBytes: limits.maxRequestBytes,
      onOversize: () {
        writeLine(jsonEncode(McpJsonRpc.error(
          null,
          JsonRpcErrorCode.invalidRequest,
          'Request too large (max ${limits.maxRequestBytes} bytes)',
        )));
      },
    );

    try {
      await for (final chunk in input) {
        for (final line in framer.addBytes(chunk)) {
          final response = await handleRawMessage(line, source: source);
          if (response != null) writeLine(response);
        }
      }
      for (final line in framer.finish()) {
        final response = await handleRawMessage(line, source: source);
        if (response != null) writeLine(response);
      }
    } finally {
      if (closeOutput) {
        closed = true;
        await output.close();
      }
    }
  }
}

/// Loopback-only HTTP POST transport for the MCP server.
///
/// Security properties:
///  * binds `127.0.0.1` only (never all interfaces),
///  * requires `Authorization: Bearer <token>` with a random token generated
///    at start unless one was explicitly supplied,
///  * rejects non-loopback `Host` headers (DNS rebinding defense),
///  * rejects any request carrying an `Origin` header (browser cross-origin),
///  * enforces JSON content type and a maximum body size.
class BrowserMcpHttpServer {
  final BrowserMcpServer server;
  final int requestedPort;
  final void Function(String message)? onLog;
  final String token;

  /// Optional CDP subset server sharing the same browser session. When set,
  /// [start] and [stop] manage its lifecycle alongside the MCP HTTP endpoint.
  final CdpServer? cdpServer;

  HttpServer? _http;
  StreamSubscription<HttpRequest>? _subscription;

  BrowserMcpHttpServer({
    required this.server,
    this.requestedPort = 8765,
    String? token,
    this.onLog,
    this.cdpServer,
  }) : token = (token != null && token.trim().isNotEmpty)
            ? token.trim()
            : generateMcpToken();

  static String generateMcpToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  bool get isRunning => _http != null;
  int get port => _http?.port ?? 0;
  String get bindAddress => InternetAddress.loopbackIPv4.address;
  String get endpoint => 'http://$bindAddress:$port/mcp';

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
        unawaited(_handleRequest(request));
      },
      onError: (Object error, StackTrace stack) {
        _log('http server error: $error');
      },
    );
    final cdp = cdpServer;
    if (cdp != null && !cdp.isRunning) {
      try {
        await cdp.start();
      } catch (e) {
        await _stopHttp(force: true);
        rethrow;
      }
    }
    _log('MCP HTTP listening on $endpoint');
    if (cdp != null) {
      _log('CDP listening on ${cdp.httpEndpoint}/json');
    }
  }

  Future<void> _stopHttp({bool force = false}) async {
    final http = _http;
    final sub = _subscription;
    _http = null;
    _subscription = null;
    if (http != null) {
      await http.close(force: force);
    }
    await sub?.cancel();
  }

  Future<void> stop({bool force = false}) async {
    await _stopHttp(force: force);
    await cdpServer?.stop(force: force);
  }

  void _log(String message) {
    onLog?.call(message);
  }

  bool _isAuthorized(String? header) {
    if (header == null) return false;
    final trimmed = header.trim();
    final space = trimmed.indexOf(' ');
    if (space <= 0) return false;
    if (trimmed.substring(0, space).toLowerCase() != 'bearer') return false;
    final provided = trimmed.substring(space + 1).trim();
    return _constantTimeEquals(provided, token);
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
    if (body.isNotEmpty) response.write(body);
    await response.close();
  }

  Future<void> _respondError(
    HttpResponse response,
    int status,
    String message, {
    Map<String, String>? headers,
  }) =>
      _respondRaw(
        response,
        status,
        jsonEncode(<String, dynamic>{'error': message}),
        contentType: 'application/json',
        headers: headers,
      );

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path != '/mcp') {
        await _respondError(response, 404, 'Not found');
        return;
      }
      if (!_isLoopbackHost(request.headers.value(HttpHeaders.hostHeader))) {
        await _respondError(response, 400, 'Invalid Host header');
        return;
      }
      if (request.headers.value('origin') != null) {
        await _respondError(
            response, 403, 'Cross-origin requests are not allowed');
        return;
      }
      if (!_isAuthorized(request.headers.value(HttpHeaders.authorizationHeader))) {
        await _respondError(
          response,
          401,
          'Unauthorized: missing or invalid bearer token',
          headers: <String, String>{
            HttpHeaders.wwwAuthenticateHeader: 'Bearer realm="browser-mcp"',
          },
        );
        return;
      }
      if (request.method != 'POST') {
        await _respondError(
          response,
          405,
          'Method not allowed: use POST',
          headers: <String, String>{HttpHeaders.allowHeader: 'POST'},
        );
        return;
      }
      final contentType =
          request.headers.value(HttpHeaders.contentTypeHeader) ?? '';
      if (!contentType.toLowerCase().contains('application/json')) {
        await _respondError(
            response, 415, 'Content-Type must be application/json');
        return;
      }
      final maxBytes = server.limits.maxRequestBytes;
      if (request.contentLength > maxBytes) {
        await _respondError(
            response, 413, 'Request body exceeds $maxBytes bytes');
        return;
      }
      final builder = BytesBuilder(copy: false);
      var total = 0;
      var tooLarge = false;
      await for (final chunk in request) {
        if (tooLarge) continue;
        total += chunk.length;
        if (total > maxBytes) {
          tooLarge = true;
          builder.clear();
          continue;
        }
        builder.add(chunk);
      }
      if (tooLarge) {
        await _respondError(
            response, 413, 'Request body exceeds $maxBytes bytes');
        return;
      }
      final body = utf8.decode(builder.takeBytes(), allowMalformed: true);
      if (body.trim().isEmpty) {
        await _respondError(response, 400, 'Empty request body');
        return;
      }
      final remote =
          request.connectionInfo?.remoteAddress.address ?? 'loopback';
      final rpcResponse = await server.handleRawMessage(
        body,
        source: 'http:$remote',
      );
      _log('POST /mcp -> ${rpcResponse == null ? '202 notification' : '200'}');
      if (rpcResponse == null) {
        await _respondRaw(response, 202, '');
        return;
      }
      await _respondRaw(
        response,
        200,
        '$rpcResponse\n',
        contentType: 'application/json',
      );
    } catch (e) {
      _log('http handler error: $e');
      try {
        await _respondError(response, 500, 'Internal server error');
      } catch (_) {
        // Response already closed.
      }
    }
  }
}

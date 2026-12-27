// Pure-Dart MCP JSON-RPC 2.0 protocol primitives.
//
// No third-party MCP package is used. The bridge speaks newline-delimited
// JSON-RPC 2.0 over stdio or a loopback HTTP POST endpoint.

import 'dart:convert';

const String mcpLatestProtocolVersion = '2025-06-18';
const List<String> mcpSupportedProtocolVersions = <String>[
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];

/// Standard JSON-RPC 2.0 error codes used by the MCP bridge.
abstract final class JsonRpcErrorCode {
  static const int parseError = -32700;
  static const int invalidRequest = -32600;
  static const int methodNotFound = -32601;
  static const int invalidParams = -32602;
  static const int internalError = -32603;
  static const int serverError = -32000;
}

/// A protocol-level JSON-RPC error.
class McpException implements Exception {
  final int code;
  final String message;
  final Object? data;

  const McpException(this.code, this.message, {this.data});

  Map<String, dynamic> toJson() => <String, dynamic>{
        'code': code,
        'message': message,
        if (data != null) 'data': data,
      };

  @override
  String toString() => 'McpException($code): $message';
}

/// A parsed JSON-RPC request or notification.
class McpRequest {
  final Object? id;
  final bool hasId;
  final String method;
  final Map<String, dynamic> params;

  const McpRequest({
    required this.id,
    required this.hasId,
    required this.method,
    required this.params,
  });

  bool get isNotification => !hasId;

  /// Parses and validates one decoded JSON value as an MCP request.
  ///
  /// Throws [McpException] with `-32600` (invalid request) or `-32602`
  /// (invalid params) so the transport can emit a JSON-RPC error response.
  factory McpRequest.parse(Object? decoded) {
    if (decoded is! Map) {
      throw const McpException(
          JsonRpcErrorCode.invalidRequest, 'Invalid Request: expected object');
    }
    final map = Map<String, dynamic>.from(decoded);
    if (map['jsonrpc'] != '2.0') {
      throw const McpException(JsonRpcErrorCode.invalidRequest,
          'Invalid Request: jsonrpc must be "2.0"');
    }
    final method = map['method'];
    if (method is! String || method.isEmpty) {
      throw const McpException(JsonRpcErrorCode.invalidRequest,
          'Invalid Request: method must be a non-empty string');
    }
    final hasId = map.containsKey('id');
    final id = map['id'];
    if (hasId && id != null && id is! String && id is! num) {
      throw const McpException(JsonRpcErrorCode.invalidRequest,
          'Invalid Request: id must be a string, number, or null');
    }
    var params = const <String, dynamic>{};
    if (map.containsKey('params') && map['params'] != null) {
      final rawParams = map['params'];
      if (rawParams is! Map) {
        throw const McpException(
            JsonRpcErrorCode.invalidParams, 'Invalid params: expected object');
      }
      params = Map<String, dynamic>.from(rawParams);
    }
    return McpRequest(
      id: id,
      hasId: hasId,
      method: method,
      params: params,
    );
  }
}

/// JSON-RPC 2.0 response/notification constructors.
abstract final class McpJsonRpc {
  static Map<String, dynamic> success(Object? id, Object? result) =>
      <String, dynamic>{
        'jsonrpc': '2.0',
        'id': id,
        'result': result,
      };

  static Map<String, dynamic> error(
    Object? id,
    int code,
    String message, {
    Object? data,
  }) =>
      <String, dynamic>{
        'jsonrpc': '2.0',
        'id': id,
        'error': <String, dynamic>{
          'code': code,
          'message': message,
          if (data != null) 'data': data,
        },
      };

  static Map<String, dynamic> notification(
    String method, [
    Map<String, dynamic>? params,
  ]) =>
      <String, dynamic>{
        'jsonrpc': '2.0',
        'method': method,
        if (params != null) 'params': params,
      };

  static Map<String, dynamic> exception(McpException e, {Object? id}) =>
      error(id, e.code, e.message, data: e.data);
}

/// Newline-delimited framing for MCP stdio streams.
///
/// Handles chunk splits at arbitrary byte boundaries, CRLF and LF line endings,
/// blank lines, and a hard byte cap per line. Lines larger than [maxLineBytes]
/// are dropped and reported once via [onOversize] / [oversizeLines].
class McpLineFramer {
  final int maxLineBytes;
  final void Function()? onOversize;

  final List<int> _buffer = <int>[];
  bool _dropping = false;
  int oversizeLines = 0;

  McpLineFramer({this.maxLineBytes = 1024 * 1024, this.onOversize}) {
    if (maxLineBytes <= 0) {
      throw ArgumentError.value(maxLineBytes, 'maxLineBytes', 'must be > 0');
    }
  }

  /// Number of bytes currently buffered for the in-progress line.
  int get bufferedBytes => _buffer.length;

  /// Feeds a raw byte chunk and returns any complete decoded lines.
  List<String> addBytes(List<int> chunk) {
    final lines = <String>[];
    for (final byte in chunk) {
      if (byte == 0x0A) {
        if (_dropping) {
          _dropping = false;
          _buffer.clear();
          continue;
        }
        final bytes = List<int>.from(_buffer);
        _buffer.clear();
        if (bytes.isNotEmpty && bytes.last == 0x0D) bytes.removeLast();
        if (bytes.isEmpty) continue;
        lines.add(utf8.decode(bytes, allowMalformed: true));
        continue;
      }
      if (_dropping) continue;
      if (_buffer.length >= maxLineBytes) {
        _dropping = true;
        _buffer.clear();
        oversizeLines++;
        onOversize?.call();
        continue;
      }
      _buffer.add(byte);
    }
    return lines;
  }

  /// Flushes a final line that was not terminated by a newline.
  List<String> finish() {
    final lines = <String>[];
    if (!_dropping && _buffer.isNotEmpty) {
      final bytes = List<int>.from(_buffer);
      if (bytes.isNotEmpty && bytes.last == 0x0D) bytes.removeLast();
      if (bytes.isNotEmpty) {
        lines.add(utf8.decode(bytes, allowMalformed: true));
      }
    }
    _buffer.clear();
    _dropping = false;
    return lines;
  }

  /// Encodes one JSON message as a newline-terminated UTF-8 frame.
  static String encodeLine(Map<String, dynamic> message) =>
      '${jsonEncode(message)}\n';
}

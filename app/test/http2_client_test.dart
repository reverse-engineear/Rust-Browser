import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/http2_client.dart';
import 'package:rust_browser/net/page_loader.dart';

Uint8List _hex(String value) {
  final clean = value.replaceAll(RegExp(r'\s+'), '');
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _frameBytes(int type, int flags, int streamId, List<int> payload) {
  final out = Uint8List(9 + payload.length);
  final len = payload.length;
  out[0] = (len >> 16) & 0xff;
  out[1] = (len >> 8) & 0xff;
  out[2] = len & 0xff;
  out[3] = type;
  out[4] = flags;
  out[5] = (streamId >> 24) & 0x7f;
  out[6] = (streamId >> 16) & 0xff;
  out[7] = (streamId >> 8) & 0xff;
  out[8] = streamId & 0xff;
  out.setRange(9, 9 + len, payload);
  return out;
}

void _appendSetting(List<int> out, int id, int value) {
  out.add((id >> 8) & 0xff);
  out.add(id & 0xff);
  out.add((value >> 24) & 0xff);
  out.add((value >> 16) & 0xff);
  out.add((value >> 8) & 0xff);
  out.add(value & 0xff);
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 4),
  String reason = 'condition',
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw StateError('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<({SecurityContext context, Directory dir})>
    _createSelfSignedContext() async {
  final dir = Directory.systemTemp.createTempSync('rb_h2_tls_');
  final certPath = '${dir.path}/cert.pem';
  final keyPath = '${dir.path}/key.pem';
  final openssl = await Process.run('openssl', [
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-keyout',
    keyPath,
    '-out',
    certPath,
    '-days',
    '1',
    '-nodes',
    '-subj',
    '/CN=127.0.0.1',
    '-addext',
    'subjectAltName=IP:127.0.0.1',
  ]);
  if (openssl.exitCode != 0) {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
    throw StateError('openssl failed: ${openssl.stderr}');
  }
  final context = SecurityContext()
    ..useCertificateChain(certPath)
    ..usePrivateKey(keyPath);
  return (context: context, dir: dir);
}

class _ServerRequest {
  final int streamId;
  final String method;
  final String path;
  final Map<String, List<String>> headers;
  final Uint8List body;

  _ServerRequest({
    required this.streamId,
    required this.method,
    required this.path,
    required this.headers,
    required this.body,
  });

  String? header(String name) => headers[name.toLowerCase()]?.join(', ');
}

class _ServerStream {
  final int id;
  final String method;
  final String path;
  final Map<String, List<String>> headers;
  final BytesBuilder body = BytesBuilder(copy: false);
  int sendWindow;
  bool routed = false;
  bool closed = false;
  bool responseEnded = false;

  _ServerStream({
    required this.id,
    required this.method,
    required this.path,
    required this.headers,
    required this.sendWindow,
  });
}

class _H2TestAcceptor {
  final int port;
  final bool huffmanResponses;
  final int maxConcurrentStreams;
  final int initialStreamWindowSize;
  final int maxFrameSize;
  final Future<void> Function() _closeServer;
  late final StreamSubscription<Socket> _subscription;

  final List<_H2ServerConnection> connections = <_H2ServerConnection>[];
  final List<_ServerRequest> requests = <_ServerRequest>[];
  final List<String> errors = <String>[];
  final List<Completer<_H2ServerConnection>> _connectionWaiters =
      <Completer<_H2ServerConnection>>[];
  final List<_H2ServerConnection> _unclaimedConnections =
      <_H2ServerConnection>[];
  bool _closed = false;

  _H2TestAcceptor._(
    this.port,
    Stream<Socket> sockets,
    this._closeServer, {
    this.huffmanResponses = true,
    this.maxConcurrentStreams = 100,
    this.initialStreamWindowSize = 16384,
    this.maxFrameSize = 16384,
  }) {
    _subscription = sockets.listen((socket) {
      if (_closed) {
        socket.destroy();
        return;
      }
      final connection = _H2ServerConnection(socket, this);
      connections.add(connection);
      if (_connectionWaiters.isNotEmpty) {
        _connectionWaiters.removeAt(0).complete(connection);
      } else {
        _unclaimedConnections.add(connection);
      }
    });
  }

  static Future<_H2TestAcceptor> start({
    bool huffmanResponses = true,
    int maxConcurrentStreams = 100,
    int initialStreamWindowSize = 16384,
    int maxFrameSize = 16384,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _H2TestAcceptor._(
      server.port,
      server,
      () => server.close(),
      huffmanResponses: huffmanResponses,
      maxConcurrentStreams: maxConcurrentStreams,
      initialStreamWindowSize: initialStreamWindowSize,
      maxFrameSize: maxFrameSize,
    );
  }

  static Future<_H2TestAcceptor> startTls(
    SecurityContext context, {
    List<String> alpnProtocols = const <String>['h2'],
    bool huffmanResponses = true,
    int maxConcurrentStreams = 100,
    int initialStreamWindowSize = 16384,
    int maxFrameSize = 16384,
  }) async {
    context.setAlpnProtocols(alpnProtocols, true);
    final server = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      context,
      supportedProtocols: alpnProtocols,
    );
    return _H2TestAcceptor._(
      server.port,
      server,
      () => server.close(),
      huffmanResponses: huffmanResponses,
      maxConcurrentStreams: maxConcurrentStreams,
      initialStreamWindowSize: initialStreamWindowSize,
      maxFrameSize: maxFrameSize,
    );
  }

  Future<_H2ServerConnection> nextConnection() {
    if (_unclaimedConnections.isNotEmpty) {
      return Future<_H2ServerConnection>.value(
          _unclaimedConnections.removeAt(0));
    }
    final waiter = Completer<_H2ServerConnection>();
    _connectionWaiters.add(waiter);
    return waiter.future.timeout(const Duration(seconds: 5));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _subscription.cancel();
    await _closeServer();
    for (final connection in connections) {
      connection.destroy();
    }
  }
}

class _H2ServerConnection {
  final Socket socket;
  final _H2TestAcceptor server;
  final List<int> _rx = <int>[];
  late final HpackDecoder _decoder = HpackDecoder();
  late final HpackEncoder _encoder =
      HpackEncoder(maxTableSize: 4096, useHuffman: server.huffmanResponses);

  bool prefaceDone = false;
  bool closed = false;
  bool goAwayReceived = false;
  int? receivedGoAwayLastStreamId;
  int? receivedGoAwayErrorCode;
  int _connectionSendWindow = 65535;
  int _clientInitialWindowSize = 65535;
  int _peerMaxFrameSize = 16384;

  final Map<int, _ServerStream> _streams = <int, _ServerStream>{};
  final List<int> streamIds = <int>[];
  final List<int> receivedDataFrameSizes = <int>[];
  final List<int> receivedWindowUpdateStreams = <int>[];
  final Map<int, int> receivedRstStreams = <int, int>{};
  final List<List<int>> receivedPingAcks = <List<int>>[];
  int receivedWindowUpdateCount = 0;
  int activeRouteCount = 0;
  int maxActiveRouteCount = 0;

  int? _pendingHeaderStream;
  bool _pendingHeaderEndStream = false;
  final List<int> _pendingHeaderFragment = <int>[];
  Completer<void> _windowSignal = Completer<void>();

  _H2ServerConnection(this.socket, this.server) {
    socket.listen(
      _onData,
      onError: (_) => _markClosed(),
      onDone: _markClosed,
    );
    _sendInitialSettings();
  }

  void _onData(List<int> chunk) {
    if (closed) return;
    _rx.addAll(chunk);
    _drain();
  }

  void destroy() {
    _markClosed();
    try {
      socket.destroy();
    } catch (_) {}
  }

  void _markClosed() {
    if (closed) return;
    closed = true;
    for (final stream in _streams.values) {
      stream.closed = true;
    }
    _notifyWindow();
  }

  void _notifyWindow() {
    if (!_windowSignal.isCompleted) _windowSignal.complete();
    _windowSignal = Completer<void>();
  }

  void _writeFrame(int type, int flags, int streamId, List<int> payload) {
    if (closed) return;
    try {
      socket.add(_frameBytes(type, flags, streamId, payload));
    } catch (_) {
      _markClosed();
    }
  }

  void _sendInitialSettings() {
    final payload = <int>[];
    _appendSetting(payload, 1, 4096); // HEADER_TABLE_SIZE
    _appendSetting(payload, 3, server.maxConcurrentStreams);
    _appendSetting(payload, 4, server.initialStreamWindowSize);
    _appendSetting(payload, 5, server.maxFrameSize);
    _writeFrame(Http2FrameType.settings, 0, 0, payload);
  }

  void _drain() {
    const preface = <int>[
      0x50, 0x52, 0x49, 0x20, 0x2a, 0x20, // PRI *
      0x48, 0x54, 0x54, 0x50, 0x2f, 0x32, 0x2e, 0x30, // HTTP/2.0
      0x0d, 0x0a, 0x0d, 0x0a, 0x53, 0x4d,
      0x0d, 0x0a, 0x0d, 0x0a,
    ];
    var offset = 0;
    if (!prefaceDone) {
      if (_rx.length - offset < preface.length) return;
      for (var i = 0; i < preface.length; i++) {
        if (_rx[offset + i] != preface[i]) {
          destroy();
          return;
        }
      }
      offset += preface.length;
      prefaceDone = true;
    }
    while (_rx.length - offset >= 9 && !closed) {
      final len = (_rx[offset] << 16) |
          (_rx[offset + 1] << 8) |
          _rx[offset + 2];
      if (len > 16 * 1024 * 1024) {
        destroy();
        return;
      }
      if (_rx.length - offset < 9 + len) break;
      final type = _rx[offset + 3];
      final flags = _rx[offset + 4];
      final streamId = ((_rx[offset + 5] & 0x7f) << 24) |
          (_rx[offset + 6] << 16) |
          (_rx[offset + 7] << 8) |
          _rx[offset + 8];
      final payload = Uint8List.fromList(
          _rx.sublist(offset + 9, offset + 9 + len));
      offset += 9 + len;
      _handleFrame(type, flags, streamId, payload);
    }
    if (offset > 0) _rx.removeRange(0, offset);
  }

  void _handleFrame(
      int type, int flags, int streamId, Uint8List payload) {
    switch (type) {
      case Http2FrameType.settings:
        _handleSettings(flags, streamId, payload);
      case Http2FrameType.headers:
        _handleHeaders(flags, streamId, payload);
      case Http2FrameType.continuation:
        _handleContinuation(flags, streamId, payload);
      case Http2FrameType.data:
        _handleData(flags, streamId, payload);
      case Http2FrameType.ping:
        if (payload.length == 8 && (flags & Http2Flags.ack) != 0) {
          receivedPingAcks.add(List<int>.from(payload));
        } else if (payload.length == 8) {
          _writeFrame(Http2FrameType.ping, Http2Flags.ack, 0, payload);
        }
      case Http2FrameType.windowUpdate:
        if (payload.length == 4) {
          final inc = ((payload[0] & 0x7f) << 24) |
              (payload[1] << 16) |
              (payload[2] << 8) |
              payload[3];
          receivedWindowUpdateCount++;
          receivedWindowUpdateStreams.add(streamId);
          if (streamId == 0) {
            _connectionSendWindow += inc;
          } else {
            final stream = _streams[streamId];
            if (stream != null) stream.sendWindow += inc;
          }
          _notifyWindow();
        }
      case Http2FrameType.rstStream:
        if (payload.length == 4) {
          final code = (payload[0] << 24) |
              (payload[1] << 16) |
              (payload[2] << 8) |
              payload[3];
          receivedRstStreams[streamId] = code;
          final stream = _streams[streamId];
          if (stream != null) {
            stream.closed = true;
          }
          _notifyWindow();
        }
      case Http2FrameType.goAway:
        goAwayReceived = true;
        if (payload.length >= 8) {
          receivedGoAwayLastStreamId = ((payload[0] & 0x7f) << 24) |
              (payload[1] << 16) |
              (payload[2] << 8) |
              payload[3];
          receivedGoAwayErrorCode = (payload[4] << 24) |
              (payload[5] << 16) |
              (payload[6] << 8) |
              payload[7];
        }
      default:
        break;
    }
  }

  void _handleSettings(int flags, int streamId, Uint8List payload) {
    if ((flags & Http2Flags.ack) != 0) return;
    for (var i = 0; i + 5 < payload.length; i += 6) {
      final id = (payload[i] << 8) | payload[i + 1];
      final value = (payload[i + 2] << 24) |
          (payload[i + 3] << 16) |
          (payload[i + 4] << 8) |
          payload[i + 5];
      if (id == 4) {
        final delta = value - _clientInitialWindowSize;
        _clientInitialWindowSize = value;
        for (final stream in _streams.values) {
          stream.sendWindow += delta;
        }
        _notifyWindow();
      } else if (id == 5 && value >= 16384 && value <= 0xffffff) {
        _peerMaxFrameSize = value;
      }
    }
    _writeFrame(Http2FrameType.settings, Http2Flags.ack, 0, const <int>[]);
  }

  void _handleHeaders(int flags, int streamId, Uint8List payload) {
    if (streamId == 0) return;
    var offset = 0;
    var end = payload.length;
    if ((flags & Http2Flags.padded) != 0) {
      if (payload.isEmpty) return;
      final pad = payload[0];
      if (pad >= payload.length) return;
      offset = 1;
      end = payload.length - pad;
    }
    if ((flags & Http2Flags.priority) != 0) {
      if (offset + 5 > end) return;
      offset += 5;
    }
    _pendingHeaderFragment.addAll(payload.sublist(offset, end));
    _pendingHeaderEndStream = (flags & Http2Flags.endStream) != 0;
    if ((flags & Http2Flags.endHeaders) != 0) {
      _finishRequestHeaders(streamId);
    } else {
      _pendingHeaderStream = streamId;
    }
  }

  void _handleContinuation(int flags, int streamId, Uint8List payload) {
    if (_pendingHeaderStream != streamId) return;
    _pendingHeaderFragment.addAll(payload);
    if ((flags & Http2Flags.endHeaders) != 0) {
      _finishRequestHeaders(streamId);
    }
  }

  void _finishRequestHeaders(int streamId) {
    final block = List<int>.from(_pendingHeaderFragment);
    _pendingHeaderFragment.clear();
    _pendingHeaderStream = null;
    List<HpackHeader> decoded;
    try {
      decoded = _decoder.decode(block);
    } catch (error) {
      server.errors.add('H2 server HPACK decode error: $error');
      _writeRst(streamId, Http2ErrorCode.compressionError);
      return;
    }
    var method = 'GET';
    var path = '/';
    final headers = <String, List<String>>{};
    for (final h in decoded) {
      if (h.name == ':method') {
        method = h.value;
      } else if (h.name == ':path') {
        path = h.value;
      } else if (h.name.startsWith(':')) {
        continue;
      } else {
        headers.putIfAbsent(h.name, () => <String>[]).add(h.value);
      }
    }
    final stream = _ServerStream(
      id: streamId,
      method: method,
      path: path,
      headers: headers,
      sendWindow: _clientInitialWindowSize,
    );
    _streams[streamId] = stream;
    streamIds.add(streamId);
    if (_pendingHeaderEndStream) {
      _startRoute(stream);
    }
  }

  void _handleData(int flags, int streamId, Uint8List payload) {
    final stream = _streams[streamId];
    if (stream == null) return;
    receivedDataFrameSizes.add(payload.length);
    var offset = 0;
    var end = payload.length;
    if ((flags & Http2Flags.padded) != 0) {
      if (payload.isEmpty) return;
      final pad = payload[0];
      if (pad >= payload.length) return;
      offset = 1;
      end = payload.length - pad;
    }
    final endStream = (flags & Http2Flags.endStream) != 0;
    if (end > offset) {
      stream.body.add(payload.sublist(offset, end));
    }
    if (payload.isNotEmpty) {
      // Replenish both windows so the client can continue sending large bodies.
      final connUpdate = <int>[
        (payload.length >> 24) & 0x7f,
        (payload.length >> 16) & 0xff,
        (payload.length >> 8) & 0xff,
        payload.length & 0xff,
      ];
      _writeFrame(Http2FrameType.windowUpdate, 0, 0, connUpdate);
      if (!endStream) {
        _writeFrame(Http2FrameType.windowUpdate, 0, streamId, connUpdate);
      }
    }
    if (endStream) {
      _startRoute(stream);
    }
  }

  void _startRoute(_ServerStream stream) {
    if (stream.routed || closed) return;
    stream.routed = true;
    activeRouteCount++;
    maxActiveRouteCount = math.max(maxActiveRouteCount, activeRouteCount);
    final body = stream.body.toBytes();
    final request = _ServerRequest(
      streamId: stream.id,
      method: stream.method,
      path: stream.path,
      headers: stream.headers,
      body: body,
    );
    server.requests.add(request);
    unawaited(_route(stream, request).catchError((Object error) {
      server.errors.add('H2 server route error for ${stream.path}: $error');
      if (!closed) _writeRst(stream.id, Http2ErrorCode.internalError);
    }).whenComplete(() {
      activeRouteCount = math.max(0, activeRouteCount - 1);
    }));
  }

  Future<void> _route(_ServerStream stream, _ServerRequest request) async {
    final parsed = Uri.parse(request.path);
    final path = parsed.path;
    final query = parsed.queryParameters;
    if (path == '/get' || path == '/huffman' || path == '/ping') {
      await _sendResponse(
        stream,
        200,
        headers: <String, String>{
          'content-type': 'text/plain',
          'x-test': 'h2',
        },
        body: utf8.encode('hello h2'),
      );
    } else if (path == '/headers') {
      await _sendResponse(
        stream,
        200,
        headers: <String, String>{
          'content-type': 'text/plain',
          'x-single': 'one',
        },
        extraHeaders: const <HpackHeader>[
          HpackHeader('set-cookie', 'a=1; Path=/'),
          HpackHeader('set-cookie', 'b=2; Path=/'),
        ],
        body: utf8.encode('headers'),
      );
    } else if (path == '/echo') {
      final bodyText = utf8.decode(request.body, allowMalformed: true);
      final custom = request.header('x-custom') ?? '';
      await _sendResponse(
        stream,
        200,
        headers: <String, String>{
          'content-type': 'text/plain',
          'x-echo-method': request.method,
          'x-echo-custom': custom,
        },
        body: utf8.encode('${request.method} ${request.path} $bodyText'),
      );
    } else if (path == '/headers-echo') {
      final cookie = request.header('cookie') ?? '';
      await _sendResponse(
        stream,
        200,
        headers: <String, String>{'content-type': 'text/plain'},
        body: utf8.encode('cookie:$cookie'),
      );
    } else if (path == '/large') {
      final size = int.tryParse(query['size'] ?? '') ?? 200000;
      final body = Uint8List(size);
      for (var i = 0; i < size; i++) {
        body[i] = i % 251;
      }
      await _sendResponse(
        stream,
        200,
        headers: <String, String>{
          'content-type': 'application/octet-stream',
        },
        body: body,
      );
    } else if (path == '/chunked') {
      final headers = <HpackHeader>[
        const HpackHeader(':status', '200'),
        const HpackHeader('content-type', 'text/plain'),
      ];
      _sendHeaderList(stream, headers, endStream: false);
      await _sendData(stream, utf8.encode('hello '), endStream: false);
      await _sendData(stream, utf8.encode('chunked '), endStream: false);
      await _sendData(stream, utf8.encode('h2'), endStream: true);
    } else if (path == '/continuation') {
      final headers = <HpackHeader>[
        const HpackHeader(':status', '200'),
        const HpackHeader('content-type', 'text/plain'),
        HpackHeader('content-length', '${utf8.encode('continuation!').length}'),
        HpackHeader('x-long', 'abcdefghij' * 8),
      ];
      _sendHeaderList(stream, headers, endStream: false, splitAt: 7);
      await _sendData(stream, utf8.encode('continuation!'), endStream: true);
    } else if (path == '/padded') {
      final body = utf8.encode('padded-body');
      final headers = <HpackHeader>[
        const HpackHeader(':status', '200'),
        const HpackHeader('content-type', 'text/plain'),
        HpackHeader('content-length', '${body.length}'),
      ];
      _sendHeaderList(stream, headers, endStream: false, padded: true);
      await _sendData(stream, body, endStream: true, padded: true);
    } else if (path == '/trailers') {
      final body = utf8.encode('body');
      final headers = <HpackHeader>[
        const HpackHeader(':status', '200'),
        const HpackHeader('content-type', 'text/plain'),
        HpackHeader('content-length', '${body.length}'),
      ];
      _sendHeaderList(stream, headers, endStream: false);
      await _sendData(stream, body, endStream: false);
      _sendHeaderList(
        stream,
        const <HpackHeader>[HpackHeader('x-trailer', 'yes')],
        endStream: true,
      );
      stream.responseEnded = true;
    } else if (path == '/interim') {
      _sendHeaderList(
        stream,
        const <HpackHeader>[HpackHeader(':status', '103')],
        endStream: false,
      );
      final body = utf8.encode('after-interim');
      await _sendResponse(
        stream,
        200,
        headers: <String, String>{'content-type': 'text/plain'},
        body: body,
      );
    } else if (path == '/delay') {
      final ms = int.tryParse(query['ms'] ?? '') ?? 100;
      await Future<void>.delayed(Duration(milliseconds: ms));
      if (!closed && !stream.closed) {
        await _sendResponse(
          stream,
          200,
          headers: <String, String>{'content-type': 'text/plain'},
          body: utf8.encode('delayed'),
        );
      }
    } else if (path == '/reset') {
      final code = int.tryParse(query['code'] ?? '') ?? 7;
      _writeRst(stream.id, code);
      stream.closed = true;
    } else if (path == '/goaway') {
      sendGoAway(
        lastStreamId: 0,
        errorCode: Http2ErrorCode.enhanceYourCalm,
        debug: 'too much',
      );
    } else if (path == '/bad-header') {
      // Indexed :status 200 then literal "Bad: x" (uppercase forbidden).
      _writeFrame(
        Http2FrameType.headers,
        Http2Flags.endHeaders | Http2Flags.endStream,
        stream.id,
        <int>[0x88, 0x00, 0x03, 0x42, 0x61, 0x64, 0x01, 0x78],
      );
      stream.responseEnded = true;
    } else if (path == '/bad-connection') {
      final name = utf8.encode('connection');
      final value = utf8.encode('close');
      _writeFrame(
        Http2FrameType.headers,
        Http2Flags.endHeaders | Http2Flags.endStream,
        stream.id,
        <int>[
          0x88,
          0x00,
          name.length,
          ...name,
          value.length,
          ...value,
        ],
      );
      stream.responseEnded = true;
    } else if (path == '/missing-status') {
      final name = utf8.encode('x-test');
      _writeFrame(
        Http2FrameType.headers,
        Http2Flags.endHeaders | Http2Flags.endStream,
        stream.id,
        <int>[0x00, name.length, ...name, 0x01, 0x31],
      );
      stream.responseEnded = true;
    } else if (path == '/bad-frame') {
      _sendHeaderList(
        stream,
        const <HpackHeader>[
          HpackHeader(':status', '200'),
          HpackHeader('content-type', 'text/plain'),
        ],
        endStream: false,
      );
      // Deliberately exceeds the client's default 16384-byte max frame size.
      _writeFrame(
        Http2FrameType.data,
        Http2Flags.endStream,
        stream.id,
        Uint8List(20000),
      );
      stream.responseEnded = true;
    } else if (path == '/redirect') {
      await _sendResponse(
        stream,
        302,
        headers: const <String, String>{'location': '/html'},
        body: const <int>[],
      );
    } else if (path == '/html') {
      final html = '<html><head><title>H2 Page</title>'
          '<link rel="stylesheet" href="/style.css"></head>'
          '<body><h1>H2 works</h1></body></html>';
      await _sendResponse(
        stream,
        200,
        headers: const <String, String>{'content-type': 'text/html'},
        extraHeaders: const <HpackHeader>[
          HpackHeader('set-cookie', 'h2=1; Path=/'),
        ],
        body: utf8.encode(html),
      );
    } else if (path == '/style.css') {
      await _sendResponse(
        stream,
        200,
        headers: const <String, String>{'content-type': 'text/css'},
        body: utf8.encode('h1 { color: red; }'),
      );
    } else if (path == '/notfound') {
      final html = '<html><head><title>Missing H2</title></head>'
          '<body>not found</body></html>';
      await _sendResponse(
        stream,
        404,
        headers: const <String, String>{'content-type': 'text/html'},
        body: utf8.encode(html),
      );
    } else {
      await _sendResponse(
        stream,
        404,
        headers: const <String, String>{'content-type': 'text/plain'},
        body: utf8.encode('unknown ${request.path}'),
      );
    }
  }

  void _sendHeaderList(
    _ServerStream stream,
    List<HpackHeader> headers, {
    required bool endStream,
    bool padded = false,
    int? splitAt,
  }) {
    if (closed) return;
    final block = _encoder.encode(headers);
    final maxFrame = _peerMaxFrameSize < 16384 ? 16384 : _peerMaxFrameSize;
    if (padded) {
      const padLength = 3;
      final payload = <int>[
        padLength,
        ...block,
        ...List<int>.filled(padLength, 0),
      ];
      _writeFrame(
        Http2FrameType.headers,
        Http2Flags.endHeaders |
            Http2Flags.padded |
            (endStream ? Http2Flags.endStream : 0),
        stream.id,
        payload,
      );
      return;
    }
    if (splitAt != null && splitAt > 0 && splitAt < block.length) {
      _writeFrame(
        Http2FrameType.headers,
        endStream ? Http2Flags.endStream : 0,
        stream.id,
        block.sublist(0, splitAt),
      );
      var offset = splitAt;
      while (offset < block.length) {
        final length = math.min(maxFrame, block.length - offset);
        final flags =
            offset + length >= block.length ? Http2Flags.endHeaders : 0;
        _writeFrame(Http2FrameType.continuation, flags, stream.id,
            block.sublist(offset, offset + length));
        offset += length;
      }
      return;
    }
    final firstLength = math.min(maxFrame, block.length);
    final firstFlags = (endStream ? Http2Flags.endStream : 0) |
        (firstLength >= block.length ? Http2Flags.endHeaders : 0);
    _writeFrame(Http2FrameType.headers, firstFlags, stream.id,
        block.sublist(0, firstLength));
    var offset = firstLength;
    while (offset < block.length) {
      final length = math.min(maxFrame, block.length - offset);
      final flags =
          offset + length >= block.length ? Http2Flags.endHeaders : 0;
      _writeFrame(Http2FrameType.continuation, flags, stream.id,
          block.sublist(offset, offset + length));
      offset += length;
    }
  }

  Future<void> _sendResponse(
    _ServerStream stream,
    int status, {
    Map<String, String> headers = const <String, String>{},
    List<HpackHeader> extraHeaders = const <HpackHeader>[],
    List<int> body = const <int>[],
    bool includeContentLength = true,
    bool padded = false,
  }) async {
    final lower = <String, String>{};
    headers.forEach((key, value) => lower[key.toLowerCase()] = value);
    if ((status < 200 || status >= 300) &&
        status != 302 &&
        status != 304 &&
        !lower.containsKey('content-type')) {
      lower['content-type'] = 'text/plain';
    }
    if (includeContentLength &&
        status != 204 &&
        status != 304 &&
        !lower.containsKey('content-length')) {
      lower['content-length'] = '${body.length}';
    }
    final headerList = <HpackHeader>[
      HpackHeader(':status', '$status'),
      for (final entry in lower.entries) HpackHeader(entry.key, entry.value),
      ...extraHeaders,
    ];
    if (body.isEmpty) {
      _sendHeaderList(stream, headerList, endStream: true, padded: padded);
      stream.responseEnded = true;
      return;
    }
    _sendHeaderList(stream, headerList, endStream: false, padded: padded);
    await _sendData(stream, body, endStream: true, padded: padded);
    stream.responseEnded = true;
  }

  Future<void> _sendData(
    _ServerStream stream,
    List<int> data, {
    required bool endStream,
    bool padded = false,
  }) async {
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    if (bytes.isEmpty) {
      if (endStream) {
        _writeFrame(Http2FrameType.data, Http2Flags.endStream, stream.id,
            const <int>[]);
      }
      return;
    }
    var offset = 0;
    while (offset < bytes.length) {
      if (closed || stream.closed) return;
      final available =
          math.min(_connectionSendWindow, stream.sendWindow);
      if (available <= 0) {
        final signal = _windowSignal.future;
        try {
          await signal.timeout(const Duration(seconds: 10));
        } on TimeoutException {
          server.errors.add('H2 server timed out waiting for WINDOW_UPDATE');
          return;
        }
        continue;
      }
      final overhead = padded ? 4 : 0;
      final maxPayload = math.min(available, _peerMaxFrameSize);
      if (maxPayload <= overhead) {
        try {
          await _windowSignal.future.timeout(const Duration(seconds: 10));
        } on TimeoutException {
          return;
        }
        continue;
      }
      final chunkLength =
          math.min(bytes.length - offset, maxPayload - overhead);
      final isLast = offset + chunkLength >= bytes.length;
      List<int> payload;
      if (padded) {
        payload = <int>[
          3,
          ...bytes.sublist(offset, offset + chunkLength),
          0,
          0,
          0,
        ];
      } else {
        payload = Uint8List.sublistView(
            bytes, offset, offset + chunkLength);
      }
      _connectionSendWindow -= payload.length;
      stream.sendWindow -= payload.length;
      _writeFrame(
        Http2FrameType.data,
        (isLast && endStream ? Http2Flags.endStream : 0) |
            (padded ? Http2Flags.padded : 0),
        stream.id,
        payload,
      );
      offset += chunkLength;
    }
  }

  void _writeRst(int streamId, int code) {
    final payload = <int>[
      (code >> 24) & 0xff,
      (code >> 16) & 0xff,
      (code >> 8) & 0xff,
      code & 0xff,
    ];
    _writeFrame(Http2FrameType.rstStream, 0, streamId, payload);
  }

  void sendPing(List<int> payload) {
    _writeFrame(Http2FrameType.ping, 0, 0, payload);
  }

  void sendGoAway({
    required int lastStreamId,
    required int errorCode,
    String debug = '',
  }) {
    final debugBytes = utf8.encode(debug);
    final payload = <int>[
      (lastStreamId >> 24) & 0x7f,
      (lastStreamId >> 16) & 0xff,
      (lastStreamId >> 8) & 0xff,
      lastStreamId & 0xff,
      (errorCode >> 24) & 0xff,
      (errorCode >> 16) & 0xff,
      (errorCode >> 8) & 0xff,
      errorCode & 0xff,
      ...debugBytes,
    ];
    _writeFrame(Http2FrameType.goAway, 0, 0, payload);
  }
}

class _TlsHttp1FallbackServer {
  final SecureServerSocket _server;
  final List<Socket> _sockets = <Socket>[];

  _TlsHttp1FallbackServer._(this._server) {
    _server.listen(_handle, onError: (_) {});
  }

  int get port => _server.port;

  static Future<_TlsHttp1FallbackServer> start(SecurityContext context) async {
    context.setAlpnProtocols(const <String>['http/1.1'], true);
    final server = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      context,
      supportedProtocols: const <String>['http/1.1'],
    );
    return _TlsHttp1FallbackServer._(server);
  }

  void _handle(SecureSocket socket) {
    _sockets.add(socket);
    final buffer = <int>[];
    var replied = false;
    socket.listen((data) {
      if (replied) return;
      buffer.addAll(data);
      if (latin1.decode(buffer, allowInvalid: true).contains('\r\n\r\n')) {
        replied = true;
        final body =
            '<html><head><title>Fallback</title></head><body>http1</body></html>';
        final bodyBytes = utf8.encode(body);
        final head = 'HTTP/1.1 200 OK\r\n'
            'Content-Type: text/html\r\n'
            'Content-Length: ${bodyBytes.length}\r\n'
            'Connection: close\r\n'
            '\r\n';
        socket.add(utf8.encode(head));
        socket.add(bodyBytes);
        socket.close().catchError((_) {});
      }
    }, onError: (_) {
      socket.destroy();
    }, onDone: () {
      socket.destroy();
    });
  }

  Future<void> close() async {
    await _server.close();
    for (final socket in _sockets) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }
}

void main() {
  group('HPACK (RFC 7541)', () {
    test('static table matches RFC 7541 Appendix A', () {
      expect(HpackStaticTable.length, 61);
      expect(HpackStaticTable.entryAt(1)?.name, ':authority');
      expect(HpackStaticTable.indexOf(':method', 'GET'), 2);
      expect(HpackStaticTable.indexOf(':method', 'POST'), 3);
      expect(HpackStaticTable.indexOf(':path', '/'), 4);
      expect(HpackStaticTable.indexOf(':scheme', 'https'), 7);
      expect(HpackStaticTable.indexOf(':status', '404'), 13);
      expect(HpackStaticTable.entryAt(16)?.name, 'accept-encoding');
      expect(HpackStaticTable.entryAt(16)?.value, 'gzip, deflate');
      expect(HpackStaticTable.entryAt(58)?.name, 'user-agent');
      expect(HpackStaticTable.entryAt(61)?.name, 'www-authenticate');
      expect(HpackStaticTable.entryAt(0), isNull);
      expect(HpackStaticTable.entryAt(62), isNull);
    });

    test('integer prefix coding vectors and overflow', () {
      // RFC 7541 Section 5.1 examples.
      expect(_toHex(HpackInteger.encode(10, prefixBits: 5)), '0a');
      expect(_toHex(HpackInteger.encode(1337, prefixBits: 5)), '1f9a0a');
      expect(_toHex(HpackInteger.encode(42, prefixBits: 8)), '2a');

      final a = HpackInteger.decode(<int>[0x0a], 0, prefixBits: 5);
      expect(a.value, 10);
      expect(a.offset, 1);
      final b = HpackInteger.decode(<int>[0x1f, 0x9a, 0x0a], 0,
          prefixBits: 5);
      expect(b.value, 1337);
      expect(b.offset, 3);
      final c = HpackInteger.decode(<int>[0xff, 0x2a, 0x99], 1,
          prefixBits: 8);
      expect(c.value, 42);
      expect(c.offset, 2);

      expect(
        () => HpackInteger.decode(<int>[0x1f], 0, prefixBits: 5),
        throwsA(isA<HpackException>()),
      );
      expect(
        () => HpackInteger.decode(<int>[0x1f, 0xff, 0xff, 0xff, 0xff, 0x0f], 0,
            prefixBits: 5),
        throwsA(isA<HpackException>()),
      );
    });

    test('Huffman encode/decode RFC vectors and full code table', () {
      expect(_toHex(HpackHuffman.encodeString('www.example.com')),
          'f1e3c2e5f23a6ba0ab90f4ff');
      expect(
        HpackHuffman.decodeString(_hex('f1e3c2e5f23a6ba0ab90f4ff')),
        'www.example.com',
      );
      expect(
        HpackHuffman.decodeString(_hex('a8eb10649cbf')),
        'no-cache',
      );
      expect(
        HpackHuffman.decodeString(_hex('25a849e95ba97d7f')),
        'custom-key',
      );
      expect(
        HpackHuffman.decodeString(_hex('25a849e95bb8e8b4bf')),
        'custom-value',
      );

      // Every octet round-trips through the full Appendix B code table.
      final allBytes = List<int>.generate(256, (i) => i);
      final encoded = HpackHuffman.encode(allBytes);
      expect(HpackHuffman.decode(encoded), allBytes);

      // EOS symbol and invalid padding are rejected.
      expect(
        () => HpackHuffman.decode(<int>[0xff, 0xff, 0xff, 0xff]),
        throwsA(isA<HpackException>()),
      );
      expect(
        () => HpackHuffman.decode(<int>[0x00]),
        throwsA(isA<HpackException>()),
      );
    });

    test('C.2 literal representations (indexing, without, never, indexed)',
        () {
      final d1 = HpackDecoder();
      final h1 = d1.decode(_hex(
          '400a637573746f6d2d6b65790d637573746f6d2d686561646572'));
      expect(h1.length, 1);
      expect(h1.first.name, 'custom-key');
      expect(h1.first.value, 'custom-header');
      expect(d1.dynamicTable.size, 55);
      expect(d1.dynamicTable.length, 1);

      final d2 = HpackDecoder();
      final h2 = d2.decode(_hex('040c2f73616d706c652f70617468'));
      expect(h2.first.name, ':path');
      expect(h2.first.value, '/sample/path');
      expect(d2.dynamicTable.isEmpty, isTrue);

      final d3 = HpackDecoder();
      final h3 = d3.decode(_hex('100870617373776f726406736563726574'));
      expect(h3.first.name, 'password');
      expect(h3.first.value, 'secret');
      expect(d3.dynamicTable.isEmpty, isTrue);

      final d4 = HpackDecoder();
      final h4 = d4.decode(_hex('82'));
      expect(h4.single.name, ':method');
      expect(h4.single.value, 'GET');
    });

    test('C.3 request examples without Huffman across one connection', () {
      final decoder = HpackDecoder();
      final first = decoder.decode(
          _hex('828684410f7777772e6578616d706c652e636f6d'));
      expect(first.map((h) => '${h.name}:${h.value}').toList(), <String>[
        ':method:GET',
        ':scheme:http',
        ':path:/',
        ':authority:www.example.com',
      ]);
      expect(decoder.dynamicTable.size, 57);

      final second = decoder.decode(_hex('828684be58086e6f2d6361636865'));
      expect(second.map((h) => '${h.name}:${h.value}').toList(), <String>[
        ':method:GET',
        ':scheme:http',
        ':path:/',
        ':authority:www.example.com',
        'cache-control:no-cache',
      ]);
      expect(decoder.dynamicTable.size, 110);

      final third = decoder.decode(
          _hex('828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565'));
      expect(third.map((h) => '${h.name}:${h.value}').toList(), <String>[
        ':method:GET',
        ':scheme:https',
        ':path:/index.html',
        ':authority:www.example.com',
        'custom-key:custom-value',
      ]);
    });

    test('C.4 request examples with Huffman across one connection', () {
      final decoder = HpackDecoder();
      final first =
          decoder.decode(_hex('828684418cf1e3c2e5f23a6ba0ab90f4ff'));
      expect(first.last.name, ':authority');
      expect(first.last.value, 'www.example.com');

      final second = decoder.decode(_hex('828684be5886a8eb10649cbf'));
      expect(second.last.name, 'cache-control');
      expect(second.last.value, 'no-cache');

      final third = decoder.decode(
          _hex('828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf'));
      expect(third.last.name, 'custom-key');
      expect(third.last.value, 'custom-value');
    });

    test('C.6 response examples with Huffman decode', () {
      final decoder = HpackDecoder();
      final r1 = decoder.decode(_hex(
          '488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f0b97c8e9ae82ae43d3'));
      expect(r1.first.name, ':status');
      expect(r1.first.value, '302');
      expect(r1.map((h) => h.name), contains('cache-control'));
      expect(r1.map((h) => h.name), contains('location'));

      final r2 = decoder.decode(_hex('4883640effc1c0bf'));
      expect(r2.first.value, '307');

      final r3 = decoder.decode(_hex(
          '88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821dd7f2e6c7b335dfdfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007'));
      expect(r3.first.value, '200');
      expect(r3.any((h) => h.name == 'set-cookie'), isTrue);
    });

    test('dynamic table eviction, size updates and header list limits', () {
      final table = HpackDynamicTable(maxSize: 100);
      table.add(const HpackHeader('a', 'b')); // 34 bytes
      table.add(const HpackHeader('c', 'd')); // 34 bytes
      expect(table.length, 2);
      expect(table.size, 68);
      table.add(const HpackHeader('e', 'f')); // 34 -> evicts a
      expect(table.length, 2);
      expect(table.entries.map((e) => e.name), <String>['e', 'c']);
      table.setMaxSize(40);
      expect(table.length, 1);
      expect(table.entries.single.name, 'e');
      table.add(HpackHeader('x' * 40, 'y')); // too big -> clears
      expect(table.isEmpty, isTrue);
      expect(table.size, 0);

      // Dynamic table size update [prefix 001, size 100] = 0x3f 0x45.
      final decoder = HpackDecoder(maxAllowedTableSize: 4096);
      final update = HpackInteger.encode(100, prefixBits: 5, prefixMask: 0x20);
      decoder.decode(update);
      expect(decoder.dynamicTable.maxSize, 100);

      final tooBig = HpackInteger.encode(5000, prefixBits: 5, prefixMask: 0x20);
      expect(() => HpackDecoder().decode(tooBig), throwsA(isA<HpackException>()));

      // Size updates must precede header fields.
      final lateUpdate = <int>[
        0x82,
        ...HpackInteger.encode(100, prefixBits: 5, prefixMask: 0x20),
      ];
      expect(() => HpackDecoder().decode(lateUpdate),
          throwsA(isA<HpackException>()));

      // Header list size limit (indexed :method GET = 42 octets).
      expect(
        () => HpackDecoder().decode(<int>[0x82], maxHeaderListSize: 10),
        throwsA(isA<HpackException>()),
      );
    });

    test('encoder round-trip with Huffman, indexing and sensitive headers', () {
      final encoder = HpackEncoder(maxTableSize: 4096, useHuffman: true);
      final decoder = HpackDecoder();
      final headers = <HpackHeader>[
        const HpackHeader(':method', 'GET'),
        const HpackHeader(':scheme', 'https'),
        const HpackHeader(':authority', 'example.test:8443'),
        const HpackHeader(':path', '/path?q=1'),
        const HpackHeader('user-agent', 'rust-browser-test/1.0'),
        const HpackHeader('authorization', 'Bearer secret'),
        const HpackHeader('cookie', 'a=1; b=2'),
        const HpackHeader('x-custom', 'value-123'),
      ];
      final encoded = encoder.encode(
        headers,
        sensitiveNames: const <String>{'authorization', 'cookie'},
      );
      final decoded = decoder.decode(encoded);
      expect(decoded.map((h) => '${h.name}:${h.value}').toList(),
          headers.map((h) => '${h.name}:${h.value}').toList());
      // Sensitive fields never enter the decoder's dynamic table.
      expect(decoder.dynamicTable.entries.any((h) => h.name == 'authorization'),
          isFalse);
      expect(decoder.dynamicTable.entries.any((h) => h.name == 'cookie'),
          isFalse);

      // Re-encoding a repeated header uses the dynamic/static table.
      final encoded2 = encoder.encode(headers,
          sensitiveNames: const <String>{'authorization', 'cookie'});
      expect(encoded2.length, lessThanOrEqualTo(encoded.length));
      final decoded2 = decoder.decode(encoded2);
      expect(decoded2.length, headers.length);

      // Encoder size update is emitted at the start of the next block.
      encoder.setMaxTableSize(0);
      final encoded3 = encoder.encode(const <HpackHeader>[
        HpackHeader(':method', 'POST'),
      ]);
      expect(encoded3.first & 0xe0, 0x20);
      expect(decoder.decode(encoded3).single.value, 'POST');
    });
  });

  group('HTTP/2 client framing and streams', () {
    late _H2TestAcceptor server;

    setUp(() async {
      server = await _H2TestAcceptor.start();
    });

    tearDown(() async {
      await server.close();
    });

    test('h2c prior knowledge: GET with Huffman response headers', () async {
      final uri = Uri.parse('http://127.0.0.1:${server.port}/get');
      final connection = await Http2Client.connect(uri);
      addTearDown(connection.close);
      expect(connection.isConnected, isTrue);
      expect(connection.isTls, isFalse);
      expect(connection.alpnProtocol, isNull);
      expect(connection.peerInitialWindowSize, 16384);

      final response = await connection.get(uri);
      expect(response.statusCode, 200);
      expect(response.protocolVersion, '2.0');
      expect(response.header('content-type'), 'text/plain');
      expect(response.header('x-test'), 'h2');
      expect(utf8.decode(response.body), 'hello h2');
      expect(response.headerValuesFor('x-test'), <String>['h2']);
      expect(server.requests.single.method, 'GET');
      expect(server.requests.single.path, '/get');
      final serverConn = await server.nextConnection();
      expect(serverConn.prefaceDone, isTrue);
      expect(serverConn.streamIds, <int>[1]);
    });

    test('POST echo, custom headers, cookies and multiple set-cookie',
        () async {
      final uri = Uri.parse('http://127.0.0.1:${server.port}/echo');
      final connection = await Http2Client.connect(uri);
      addTearDown(connection.close);

      final response = await connection.post(
        uri,
        body: 'a=1&b=two',
        contentType: 'application/x-www-form-urlencoded',
        headers: const <String, String>{
          'X-Custom': 'custom-value',
          'Cookie': 'sid=abc',
        },
      );
      expect(response.statusCode, 200);
      expect(utf8.decode(response.body), 'POST /echo a=1&b=two');
      expect(response.header('x-echo-method'), 'POST');
      expect(response.header('x-echo-custom'), 'custom-value');
      final request = server.requests.single;
      expect(request.header('cookie'), 'sid=abc');
      expect(request.header('content-type'), 'application/x-www-form-urlencoded');
      expect(request.header('content-length'), '9');

      final headersResponse =
          await connection.get(Uri.parse('http://127.0.0.1:${server.port}/headers'));
      expect(headersResponse.statusCode, 200);
      expect(headersResponse.headerValuesFor('set-cookie'),
          <String>['a=1; Path=/', 'b=2; Path=/']);
      expect(headersResponse.header('x-single'), 'one');
    });

    test('HEADERS + CONTINUATION response reassembly, padded frames, trailers, 1xx',
        () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);

      final cont = await connection.get(Uri.parse('$base/continuation'));
      expect(cont.statusCode, 200);
      expect(cont.header('x-long'), 'abcdefghij' * 8);
      expect(utf8.decode(cont.body), 'continuation!');

      final padded = await connection.get(Uri.parse('$base/padded'));
      expect(padded.statusCode, 200);
      expect(utf8.decode(padded.body), 'padded-body');

      final trailers = await connection.get(Uri.parse('$base/trailers'));
      expect(trailers.statusCode, 200);
      expect(utf8.decode(trailers.body), 'body');
      expect(trailers.trailers['x-trailer'], <String>['yes']);

      final interim = await connection.get(Uri.parse('$base/interim'));
      expect(interim.statusCode, 200);
      expect(utf8.decode(interim.body), 'after-interim');

      final chunked = await connection.get(Uri.parse('$base/chunked'));
      expect(utf8.decode(chunked.body), 'hello chunked h2');
    });

    test('concurrent streams get odd ascending IDs and all complete', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      final futures = <Future<Http2Response>>[
        for (var i = 0; i < 6; i++)
          connection.get(Uri.parse('$base/delay?ms=${i.isEven ? 40 : 5}')),
      ];
      final responses = await Future.wait(futures);
      expect(responses.every((r) => r.statusCode == 200), isTrue);
      expect(responses.every((r) => utf8.decode(r.body) == 'delayed'), isTrue);
      expect(responses.map((r) => r.streamId).toList(),
          <int>[1, 3, 5, 7, 9, 11]);
    });

    test('MAX_CONCURRENT_STREAMS queues excess streams', () async {
      final limited = await _H2TestAcceptor.start(maxConcurrentStreams: 2);
      addTearDown(limited.close);
      final base = 'http://127.0.0.1:${limited.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      expect(connection.maxConcurrentStreams, 2);

      final responses = await Future.wait(<Future<Http2Response>>[
        connection.get(Uri.parse('$base/delay?ms=120')),
        connection.get(Uri.parse('$base/delay?ms=120')),
        connection.get(Uri.parse('$base/delay?ms=120')),
      ]);
      expect(responses.every((r) => r.statusCode == 200), isTrue);
      final serverConn = await limited.nextConnection();
      expect(serverConn.maxActiveRouteCount, lessThanOrEqualTo(2));
      expect(serverConn.streamIds, <int>[1, 3, 5]);
    });

    test('large response body uses DATA chunks and WINDOW_UPDATE flow control',
        () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      const size = 200000;
      final response =
          await connection.get(Uri.parse('$base/large?size=$size'));
      expect(response.statusCode, 200);
      expect(response.body.length, size);
      for (var i = 0; i < size; i++) {
        if (response.body[i] != i % 251) {
          fail('body mismatch at $i');
        }
      }
      final serverConn = await server.nextConnection();
      expect(serverConn.receivedWindowUpdateCount, greaterThan(0));
      expect(
          serverConn.receivedWindowUpdateStreams.contains(0), isTrue);
    });

    test('large POST body respects peer window and frame limits', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      final payload = List<int>.generate(100000, (i) => i % 251);
      final response = await connection.request(
        Uri.parse('$base/echo'),
        method: 'POST',
        bodyBytes: payload,
        headers: const <String, String>{'content-type': 'application/octet-stream'},
      );
      expect(response.statusCode, 200);
      final text = utf8.decode(response.body, allowMalformed: true);
      expect(text, startsWith('POST /echo '));
      expect(response.header('x-echo-method'), 'POST');
      final serverConn = await server.nextConnection();
      expect(serverConn.receivedDataFrameSizes.length, greaterThan(1));
      // Server advertised INITIAL_WINDOW_SIZE=16384; client must not exceed
      // the stream window in one DATA frame (padding overhead excluded here).
      expect(serverConn.receivedDataFrameSizes.every((s) => s <= 16384), isTrue);
      final req = server.requests.single;
      expect(req.body.length, 100000);
      expect(req.body[0], 0);
      expect(req.body[99999], 99999 % 251);
    });

    test('PING/PING ACK both directions and client-initiated ping', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      final serverConn = await server.nextConnection();

      final payload = <int>[1, 2, 3, 4, 5, 6, 7, 8];
      final pong = await connection.ping(payload: payload);
      expect(pong, payload);

      final serverPayload = <int>[9, 8, 7, 6, 5, 4, 3, 2];
      serverConn.sendPing(serverPayload);
      await _waitFor(() => serverConn.receivedPingAcks.isNotEmpty,
          reason: 'server PING ACK');
      expect(serverConn.receivedPingAcks.first, serverPayload);
    });

    test('request timeout sends RST_STREAM CANCEL and connection remains usable',
        () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      final serverConn = await server.nextConnection();

      await expectLater(
        connection.get(
          Uri.parse('$base/delay?ms=1000'),
          timeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<TimeoutException>()),
      );
      await _waitFor(
          () => serverConn.receivedRstStreams.containsKey(1),
          reason: 'RST_STREAM after timeout');
      expect(serverConn.receivedRstStreams[1], Http2ErrorCode.cancel);

      final ok = await connection.get(Uri.parse('$base/get'));
      expect(ok.statusCode, 200);
    });

    test('RST_STREAM REFUSED_STREAM is reported as retryable stream error',
        () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      try {
        await connection.get(Uri.parse('$base/reset?code=7'));
        fail('expected stream reset');
      } on Http2StreamException catch (error) {
        expect(error.streamId, 1);
        expect(error.streamErrorCode, Http2ErrorCode.refusedStream);
        expect(error.retryable, isTrue);
      }
    });

    test('GOAWAY fails active streams and rejects new requests', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      try {
        await connection.get(Uri.parse('$base/goaway'));
        fail('expected GOAWAY error');
      } on Http2GoAwayException catch (error) {
        expect(error.goAwayErrorCode, Http2ErrorCode.enhanceYourCalm);
        expect(error.retryable, isTrue);
      }
      expect(connection.goAwayReceived, isTrue);
      await expectLater(
        connection.get(Uri.parse('$base/get')),
        throwsA(isA<Http2GoAwayException>()),
      );
    });

    test('malformed response headers and oversized body/frame errors', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);

      await expectLater(
        connection.get(Uri.parse('$base/bad-header')),
        throwsA(isA<Http2Exception>()),
      );
      await expectLater(
        connection.get(Uri.parse('$base/bad-connection')),
        throwsA(isA<Http2Exception>()),
      );
      await expectLater(
        connection.get(Uri.parse('$base/missing-status')),
        throwsA(isA<Http2Exception>()),
      );
      final serverConn = await server.nextConnection();
      await _waitFor(
          () => serverConn.receivedRstStreams.length >= 3,
          reason: 'RST_STREAM for malformed headers');

      final stillOk = await connection.get(Uri.parse('$base/get'));
      expect(stillOk.statusCode, 200);

      await expectLater(
        connection.get(Uri.parse('$base/large?size=2048'),
            maxBodyBytes: 512),
        throwsA(isA<Http2BodyTooLargeException>()),
      );
      await _waitFor(
          () => serverConn.receivedRstStreams.isNotEmpty,
          reason: 'RST_STREAM for body limit');

      final badFrame = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(badFrame.close);
      await expectLater(
        badFrame.get(Uri.parse('$base/bad-frame')),
        throwsA(
          isA<Http2Exception>().having(
              (e) => e.errorCode, 'errorCode', Http2ErrorCode.frameSizeError),
        ),
      );
    });

    test('client-side header/method validation rejects forbidden inputs',
        () async {
      final base = 'http://127.0.0.1:${server.port}';
      final connection = await Http2Client.connect(Uri.parse('$base/get'));
      addTearDown(connection.close);
      await expectLater(
        connection.get(Uri.parse('$base/get'),
            headers: const <String, String>{'Connection': 'keep-alive'}),
        throwsA(isA<Http2Exception>()),
      );
      await expectLater(
        connection.request(Uri.parse('$base/get'),
            method: 'BAD METHOD'),
        throwsA(isA<Http2Exception>()),
      );
      await expectLater(
        connection.get(Uri.parse('$base/get'),
            headers: const <String, String>{'x-bad': 'a\r\nb'}),
        throwsA(isA<Http2Exception>()),
      );
      await expectLater(
        connection.get(Uri.parse('$base/get'),
            headers: const <String, String>{':path': '/'}),
        throwsA(isA<Http2Exception>()),
      );
    });
  });

  group('PageLoader HTTP/2 integration', () {
    late Directory cacheDir;

    setUp(() {
      cacheDir = Directory.systemTemp.createTempSync('rb_h2_loader_');
      PageLoader.httpCacheDirOverride = cacheDir.path;
      PageLoader.proxyOverride = null;
      PageLoader.enableHttp2 = true;
      PageLoader.http2PriorKnowledgeHosts.clear();
      PageLoader.tlsStrict = true;
      PageLoader.tlsAllowBadCertHosts.clear();
      PageLoader.tlsBlockOnCertChange = false;
      PageLoader.requestTimeout = const Duration(seconds: 10);
      PageLoader.clearSecurityState();
      PageLoader.clearHttpCache(disk: false);
      PageLoader.clearTlsState();
      PageLoader.clearAltSvcCache();
    });

    tearDown(() async {
      PageLoader.closeHttpClients();
      PageLoader.enableHttp2 = true;
      PageLoader.http2PriorKnowledgeHosts.clear();
      PageLoader.proxyOverride = null;
      PageLoader.tlsStrict = true;
      PageLoader.tlsAllowBadCertHosts.clear();
      PageLoader.tlsBlockOnCertChange = false;
      PageLoader.requestTimeout = const Duration(seconds: 30);
      PageLoader.clearSecurityState();
      PageLoader.clearHttpCache(disk: false);
      await PageLoader.clearTlsState();
      await PageLoader.clearAltSvcCache();
      PageLoader.httpCacheDirOverride = null;
      try {
        cacheDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('PageLoader fetches HTML/CSS/cookies/redirect and POST over h2c',
        () async {
      final server = await _H2TestAcceptor.start();
      addTearDown(server.close);
      final base = 'http://127.0.0.1:${server.port}';
      PageLoader.http2PriorKnowledgeHosts.add('127.0.0.1:${server.port}');
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      final loaded = await PageLoader.fetch(engine, '$base/html');
      expect(loaded.statusCode, 200);
      expect(loaded.title, 'H2 Page');
      expect(loaded.css, contains('color: red'));
      expect(loaded.html, contains('H2 works'));
      // The Set-Cookie from the HTML response is sent on the CSS stream/request.
      final cssRequest = server.requests
          .where((r) => r.path == '/style.css')
          .toList();
      expect(cssRequest, isNotEmpty);
      expect(cssRequest.last.header('cookie'), contains('h2=1'));

      final redirected = await PageLoader.fetch(engine, '$base/redirect');
      expect(redirected.finalUrl, '$base/html');
      expect(redirected.title, 'H2 Page');

      final sent = await PageLoader.send(
        engine,
        '$base/echo',
        method: 'POST',
        body: 'x=42',
        headers: const <String, String>{
          'Content-Type': 'application/x-www-form-urlencoded',
        },
      );
      expect(sent.status, 200);
      expect(sent.body, 'POST /echo x=42');

      final missing = await PageLoader.fetch(engine, '$base/notfound');
      expect(missing.statusCode, 404);
      expect(missing.title, 'Missing H2');
    });

    test('PageLoader falls back to HTTP/1.1 when enableHttp2 is false',
        () async {
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => httpServer.close(force: true));
      httpServer.listen((request) async {
        request.response.headers.contentType = ContentType.html;
        request.response.write(
            '<html><head><title>HTTP11</title></head><body>ok</body></html>');
        await request.response.close();
      });
      PageLoader.enableHttp2 = false;
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final loaded = await PageLoader.fetch(
          engine, 'http://127.0.0.1:${httpServer.port}/');
      expect(loaded.title, 'HTTP11');
      expect(PageLoader.enableHttp2, isFalse);
    });

    test('TLS ALPN h2 connection and PageLoader certificate metadata',
        () async {
      final cert = await _createSelfSignedContext();
      addTearDown(() {
        try {
          cert.dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final server =
          await _H2TestAcceptor.startTls(cert.context, alpnProtocols: ['h2']);
      addTearDown(server.close);
      final base = 'https://127.0.0.1:${server.port}';

      // Direct client: ALPN selects h2 and exposes the peer certificate.
      final connection = await Http2Client.connect(
        Uri.parse('$base/get'),
        onBadCertificate: (certificate, host, port) => true,
      );
      addTearDown(connection.close);
      expect(connection.isTls, isTrue);
      expect(connection.alpnProtocol, 'h2');
      expect(connection.certificate, isNotNull);
      final response = await connection.get(Uri.parse('$base/get'));
      expect(response.statusCode, 200);

      // PageLoader honours tlsAllowBadCertHosts and records TLS state.
      PageLoader.tlsAllowBadCertHosts.add('127.0.0.1');
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final loaded = await PageLoader.fetch(engine, '$base/html');
      expect(loaded.title, 'H2 Page');
      expect(loaded.css, contains('color: red'));
      final record = PageLoader.tlsStateFor('127.0.0.1');
      expect(record, isNotNull);
      expect(record!.fingerprint, hasLength(64));
      expect(record.allowBadCert, isTrue);
    });

    test('TLS ALPN http/1.1 signals fallback and PageLoader uses HTTP/1.1',
        () async {
      final cert = await _createSelfSignedContext();
      addTearDown(() {
        try {
          cert.dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final server = await _TlsHttp1FallbackServer.start(cert.context);
      addTearDown(server.close);
      final base = 'https://127.0.0.1:${server.port}';

      await expectLater(
        Http2Client.connect(
          Uri.parse('$base/'),
          onBadCertificate: (certificate, host, port) => true,
        ),
        throwsA(
          isA<Http2FallbackException>().having(
            (e) => e.selectedProtocol,
            'selectedProtocol',
            isNot('h2'),
          ),
        ),
      );

      PageLoader.tlsAllowBadCertHosts.add('127.0.0.1');
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final loaded = await PageLoader.fetch(engine, '$base/');
      expect(loaded.title, 'Fallback');
      expect(loaded.statusCode, 200);
    });
  });
}

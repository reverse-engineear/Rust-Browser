// Minimal but real pure-Dart HTTP/2 client (RFC 9113 / RFC 7540) with HPACK
// (RFC 7541).
//
// Supports:
//  - TLS ALPN `h2` (with explicit fallback signal when the server negotiates
//    HTTP/1.1 or no ALPN protocol) and cleartext h2c prior knowledge
//  - client connection preface, SETTINGS exchange/ACK, PING/PING ACK,
//    WINDOW_UPDATE and outbound/inbound DATA flow control
//  - HEADERS + CONTINUATION (including padded/priority response headers),
//    DATA, RST_STREAM, GOAWAY
//  - concurrent streams with MAX_CONCURRENT_STREAMS queuing and odd stream IDs
//  - per-request timeouts/cancellation (RST_STREAM CANCEL), header validation,
//    max header block/list, max frame size and max response body limits
//
// The client intentionally does not implement server push, PRIORITY
// scheduling, HTTP/3/QUIC, or h2c `Upgrade:` (cleartext uses prior knowledge
// only, as opted into by the caller / PageLoader).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'hpack.dart';

export 'hpack.dart';

/// HTTP/2 frame types (RFC 9113 Section 6).
class Http2FrameType {
  const Http2FrameType._();

  static const int data = 0x0;
  static const int headers = 0x1;
  static const int priority = 0x2;
  static const int rstStream = 0x3;
  static const int settings = 0x4;
  static const int pushPromise = 0x5;
  static const int ping = 0x6;
  static const int goAway = 0x7;
  static const int windowUpdate = 0x8;
  static const int continuation = 0x9;
}

/// HTTP/2 frame flags.
class Http2Flags {
  const Http2Flags._();

  static const int endStream = 0x1;
  static const int ack = 0x1;
  static const int endHeaders = 0x4;
  static const int padded = 0x8;
  static const int priority = 0x20;
}

/// HTTP/2 error codes (RFC 9113 Section 7).
class Http2ErrorCode {
  const Http2ErrorCode._();

  static const int noError = 0x0;
  static const int protocolError = 0x1;
  static const int internalError = 0x2;
  static const int flowControlError = 0x3;
  static const int settingsTimeout = 0x4;
  static const int streamClosed = 0x5;
  static const int frameSizeError = 0x6;
  static const int refusedStream = 0x7;
  static const int cancel = 0x8;
  static const int compressionError = 0x9;
  static const int connectError = 0xa;
  static const int enhanceYourCalm = 0xb;
  static const int inadequateSecurity = 0xc;
  static const int http11Required = 0xd;
}

/// Base HTTP/2 error. Extends [HttpException] so existing PageLoader retry /
/// error handling treats HTTP/2 transport failures like other HTTP errors.
class Http2Exception extends HttpException {
  final int? errorCode;
  final bool retryable;

  Http2Exception(
    super.message, {
    super.uri,
    this.errorCode,
    this.retryable = false,
  });

  @override
  String toString() {
    final code = errorCode == null ? '' : ' (code $errorCode)';
    return 'Http2Exception$code: $message';
  }
}

/// Raised by [Http2Client.connect] when ALPN did not select `h2` (for example
/// the server selected `http/1.1` or no protocol), signalling the caller to
/// fall back to the HTTP/1.1 pipeline.
class Http2FallbackException extends Http2Exception {
  final String? selectedProtocol;
  final X509Certificate? certificate;

  Http2FallbackException(
    super.message, {
    super.uri,
    this.selectedProtocol,
    this.certificate,
  });
}

/// Stream-level HTTP/2 error (RST_STREAM or malformed stream response).
class Http2StreamException extends Http2Exception {
  final int streamId;
  final int streamErrorCode;

  Http2StreamException(
    super.message, {
    required this.streamId,
    required int errorCode,
    super.uri,
    super.retryable,
  })  : streamErrorCode = errorCode,
        super(errorCode: errorCode);

  @override
  String toString() =>
      'Http2StreamException(stream $streamId, code $streamErrorCode): $message';
}

/// Connection-level GOAWAY error.
class Http2GoAwayException extends Http2Exception {
  final int lastStreamId;
  final int goAwayErrorCode;
  final Uint8List debugData;

  Http2GoAwayException(
    super.message, {
    required this.lastStreamId,
    required int errorCode,
    Uint8List? debugData,
    super.uri,
    super.retryable = true,
  })  : goAwayErrorCode = errorCode,
        debugData = debugData ?? Uint8List(0),
        super(errorCode: errorCode);

  @override
  String toString() =>
      'Http2GoAwayException(lastStream=$lastStreamId, code=$goAwayErrorCode): '
      '$message';
}

/// Response body exceeded the configured maximum.
class Http2BodyTooLargeException extends Http2Exception {
  final int limit;

  Http2BodyTooLargeException(
    String message, {
    required this.limit,
    super.uri,
  }) : super(message, retryable: false);
}

/// Response from one HTTP/2 stream.
class Http2Response {
  final int streamId;
  final int statusCode;
  final Map<String, List<String>> headerValues;
  final Map<String, String> headers;
  final Map<String, List<String>> trailers;
  final Uint8List body;
  final String? alpnProtocol;
  final X509Certificate? certificate;

  Http2Response({
    required this.streamId,
    required this.statusCode,
    required this.headerValues,
    required this.headers,
    required this.body,
    Map<String, List<String>> trailers = const <String, List<String>>{},
    this.alpnProtocol,
    this.certificate,
  }) : trailers = trailers;

  int get status => statusCode;
  String get protocolVersion => '2.0';

  String? header(String name) => headers[name.toLowerCase()];

  List<String> headerValuesFor(String name) =>
      headerValues[name.toLowerCase()] ?? const <String>[];
}

class _ClientStream {
  final int id;
  final Uri uri;
  final String method;
  final Completer<Http2Response> completer;
  final int maxBodyBytes;
  final DateTime? deadline;

  final BytesBuilder bodyBuilder = BytesBuilder(copy: false);
  int? statusCode;
  Map<String, List<String>> headerValues = <String, List<String>>{};
  Map<String, List<String>> trailerValues = <String, List<String>>{};
  final List<int> headerFragment = <int>[];
  int headerBlockBytes = 0;
  int sendWindow;
  int receivedBytes = 0;
  bool headersReceived = false;
  bool endStreamReceived = false;
  bool closed = false;
  Timer? timeoutTimer;

  _ClientStream({
    required this.id,
    required this.uri,
    required this.method,
    required this.maxBodyBytes,
    required this.sendWindow,
    required this.deadline,
    required this.completer,
  });
}

class _Http2ResponseHeaders {
  final int statusCode;
  final Map<String, List<String>> values;

  const _Http2ResponseHeaders(this.statusCode, this.values);
}

/// Pure-Dart HTTP/2 client entry point.
class Http2Client {
  const Http2Client._();

  /// Opens an HTTP/2 connection to [uri].
  ///
  /// For `https://` this connects with `SecureSocket.connect` advertising
  /// `supportedProtocols` (default `['h2', 'http/1.1']`). If ALPN does not
  /// select `h2`, the socket is closed and [Http2FallbackException] is thrown
  /// so the caller can fall back to HTTP/1.1.
  ///
  /// For `http://` this performs h2c prior knowledge using a raw [Socket].
  /// Set [allowH2c] to false to disable cleartext prior knowledge.
  static Future<Http2Connection> connect(
    Uri uri, {
    Duration timeout = const Duration(seconds: 15),
    bool Function(X509Certificate certificate, String host, int port)?
        onBadCertificate,
    List<String> supportedProtocols = const <String>['h2', 'http/1.1'],
    int maxBodyBytes = 25 * 1024 * 1024,
    int maxHeaderListSize = 128 * 1024,
    int maxHeaderBlockBytes = 256 * 1024,
    int localMaxFrameSize = 16384,
    int initialMaxConcurrentStreams = 100,
    int receiveWindowSize = 65535,
    bool enablePush = false,
    bool allowH2c = true,
  }) async {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw Http2Exception('Unsupported scheme "${uri.scheme}" for $uri',
          uri: uri);
    }
    final host = uri.host;
    if (host.isEmpty) {
      throw Http2Exception('URI has no host: $uri', uri: uri);
    }
    if (localMaxFrameSize < 16384 || localMaxFrameSize > 0xffffff) {
      throw ArgumentError.value(
          localMaxFrameSize, 'localMaxFrameSize', 'Must be 16384..16777215');
    }
    if (receiveWindowSize < 0 || receiveWindowSize > 0x7fffffff) {
      throw ArgumentError.value(
          receiveWindowSize, 'receiveWindowSize', 'Must be 0..2^31-1');
    }
    final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);

    Socket socket;
    bool isTls = false;
    String? alpnProtocol;
    X509Certificate? certificate;

    if (scheme == 'https') {
      // Dart's `supportedProtocols` argument is not sufficient on every SDK
      // build: ALPN protocols must also be configured on the client
      // SecurityContext. Use a fresh context with trusted roots so we never
      // mutate the process-wide default context.
      final tlsContext = SecurityContext(withTrustedRoots: true);
      if (supportedProtocols.isNotEmpty) {
        tlsContext.setAlpnProtocols(supportedProtocols, false);
      }
      final secure = await SecureSocket.connect(
        host,
        port,
        context: tlsContext,
        timeout: timeout,
        supportedProtocols: supportedProtocols,
        onBadCertificate: onBadCertificate == null
            ? null
            : (cert) => onBadCertificate(cert, host, port),
      );
      alpnProtocol = secure.selectedProtocol;
      certificate = secure.peerCertificate;
      if (alpnProtocol != 'h2') {
        try {
          secure.destroy();
        } catch (_) {}
        throw Http2FallbackException(
          'ALPN did not negotiate h2 for $uri '
          '(selected: ${alpnProtocol ?? 'none'})',
          uri: uri,
          selectedProtocol: alpnProtocol,
          certificate: certificate,
        );
      }
      socket = secure;
      isTls = true;
    } else {
      if (!allowH2c) {
        throw Http2FallbackException(
          'Cleartext h2c prior knowledge disabled for $uri',
          uri: uri,
        );
      }
      socket = await Socket.connect(host, port, timeout: timeout);
    }

    final conn = Http2Connection._(
      uri: uri,
      socket: socket,
      isTls: isTls,
      alpnProtocol: alpnProtocol,
      certificate: certificate,
      maxBodyBytes: maxBodyBytes,
      maxHeaderListSize: maxHeaderListSize,
      maxHeaderBlockBytes: maxHeaderBlockBytes,
      localMaxFrameSize: localMaxFrameSize,
      initialMaxConcurrentStreams: initialMaxConcurrentStreams,
      receiveWindowSize: receiveWindowSize,
      enablePush: enablePush,
    );
    await conn._awaitHandshake(timeout);
    return conn;
  }
}

/// One live HTTP/2 connection (multiplexed stream client).
class Http2Connection {
  final Uri uri;
  final bool isTls;
  final String? alpnProtocol;
  final X509Certificate? certificate;

  final Socket _socket;
  StreamSubscription<Uint8List>? _subscription;

  final int _maxBodyBytes;
  final int _maxHeaderListSize;
  final int _maxHeaderBlockBytes;
  final int _localMaxFrameSize;
  final int _receiveWindowSize;
  final bool _enablePush;

  late final HpackEncoder _encoder;
  late final HpackDecoder _decoder;

  final List<int> _rx = <int>[];
  final Map<int, _ClientStream> _streams = <int, _ClientStream>{};
  final List<Completer<void>> _slotWaiters = <Completer<void>>[];
  final Map<String, Completer<List<int>>> _pendingPings =
      <String, Completer<List<int>>>{};

  final Completer<void> _ready = Completer<void>();
  Object? _fatalError;

  bool _receivedServerPreface = false;
  bool _closed = false;
  bool _destroyed = false;
  bool _goAwayReceived = false;
  int? _goAwayLastStreamId;
  int? _goAwayErrorCode;

  int _nextStreamId = 1;
  int _lastAllocatedStreamId = 0;
  int _lastCompletedStreamId = 0;
  int _activeRequests = 0;
  int _reservedSlots = 0;

  int _peerMaxConcurrentStreams = 100;
  int _peerInitialWindowSize = 65535;
  int _peerMaxFrameSize = 16384;
  int _peerHeaderTableSize = 4096;
  int? _peerMaxHeaderListSize;
  int _encoderTableSizeTarget = 4096;
  int _connectionSendWindow = 65535;

  int? _pendingHeaderStream;
  bool _pendingHeaderEndStream = false;

  Completer<void> _sendWindowSignal = Completer<void>();
  final math.Random _random = math.Random.secure();

  Http2Connection._({
    required this.uri,
    required Socket socket,
    required this.isTls,
    required this.alpnProtocol,
    required this.certificate,
    required int maxBodyBytes,
    required int maxHeaderListSize,
    required int maxHeaderBlockBytes,
    required int localMaxFrameSize,
    required int initialMaxConcurrentStreams,
    required int receiveWindowSize,
    required bool enablePush,
  })  : _socket = socket,
        _maxBodyBytes = maxBodyBytes,
        _maxHeaderListSize = maxHeaderListSize,
        _maxHeaderBlockBytes = maxHeaderBlockBytes,
        _localMaxFrameSize = localMaxFrameSize,
        _receiveWindowSize = receiveWindowSize,
        _enablePush = enablePush,
        _peerMaxConcurrentStreams =
            initialMaxConcurrentStreams <= 0 ? 100 : initialMaxConcurrentStreams {
    _encoder = HpackEncoder(maxTableSize: 4096, useHuffman: false);
    _decoder = HpackDecoder(
      maxTableSize: 4096,
      maxAllowedTableSize: 4096,
      maxHeaderListSize: maxHeaderListSize,
    );
    _subscription = _socket.listen(
      _onData,
      onError: _onSocketError,
      onDone: _onSocketDone,
      cancelOnError: false,
    );
    _writePrefaceAndSettings();
  }

  bool get isConnected => !_destroyed && !_closed;
  bool get isClosed => _destroyed || _closed;
  bool get goAwayReceived => _goAwayReceived;
  int? get goAwayLastStreamId => _goAwayLastStreamId;
  int? get goAwayErrorCode => _goAwayErrorCode;
  int get lastStreamId => _lastAllocatedStreamId;
  int get activeStreamCount => _streams.length;
  int get maxConcurrentStreams => _peerMaxConcurrentStreams;
  int get peerMaxFrameSize => _peerMaxFrameSize;
  int get peerInitialWindowSize => _peerInitialWindowSize;
  int get peerHeaderTableSize => _peerHeaderTableSize;
  int? get peerMaxHeaderListSize => _peerMaxHeaderListSize;
  int get connectionSendWindow => _connectionSendWindow;
  int get maxBodyBytes => _maxBodyBytes;
  int get maxHeaderListSize => _maxHeaderListSize;
  int get maxHeaderBlockBytes => _maxHeaderBlockBytes;
  int get localMaxFrameSize => _localMaxFrameSize;

  Future<void> _awaitHandshake(Duration timeout) async {
    try {
      await _ready.future.timeout(timeout);
    } on TimeoutException {
      final error = TimeoutException(
        'HTTP/2 preface/SETTINGS handshake timed out after '
        '${timeout.inMilliseconds}ms for $uri',
        timeout,
      );
      _forceClose(error);
      rethrow;
    }
    if (_fatalError != null) {
      final error = _fatalError!;
      _forceClose(error);
      throw error;
    }
    if (_destroyed) {
      throw Http2Exception('HTTP/2 connection closed during handshake',
          uri: uri, retryable: true);
    }
  }

  void _writePrefaceAndSettings() {
    final out = BytesBuilder(copy: false);
    out.add(<int>[
      0x50, 0x52, 0x49, 0x20, 0x2a, 0x20, // "PRI * "
      0x48, 0x54, 0x54, 0x50, 0x2f, 0x32, 0x2e, 0x30, // "HTTP/2.0"
      0x0d, 0x0a, 0x0d, 0x0a, // CRLF CRLF
      0x53, 0x4d, 0x0d, 0x0a, // "SM\r\n"
      0x0d, 0x0a, // CRLF
    ]);
    final settings = <int>[];
    _appendSetting(settings, 2, _enablePush ? 1 : 0); // ENABLE_PUSH
    _appendSetting(settings, 3, 100); // MAX_CONCURRENT_STREAMS (server push)
    if (_receiveWindowSize != 65535) {
      _appendSetting(settings, 4, _receiveWindowSize); // INITIAL_WINDOW_SIZE
    }
    _appendSetting(settings, 5, _localMaxFrameSize); // MAX_FRAME_SIZE
    _appendSetting(settings, 6, _maxHeaderListSize); // MAX_HEADER_LIST_SIZE
    out.add(_buildFrame(Http2FrameType.settings, 0, 0, settings));
    try {
      _socket.add(out.takeBytes());
    } catch (error) {
      _fatalError = Http2Exception('Failed to write client preface: $error',
          uri: uri, retryable: true);
      _finishReady();
    }
  }

  void _appendSetting(List<int> out, int id, int value) {
    out.add((id >> 8) & 0xff);
    out.add(id & 0xff);
    out.add((value >> 24) & 0xff);
    out.add((value >> 16) & 0xff);
    out.add((value >> 8) & 0xff);
    out.add(value & 0xff);
  }

  void _finishReady() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void _notifySendWindow() {
    if (!_sendWindowSignal.isCompleted) {
      _sendWindowSignal.complete();
    }
    _sendWindowSignal = Completer<void>();
  }

  void _notifySlots() {
    if (_slotWaiters.isEmpty) return;
    final waiters = _slotWaiters.toList(growable: false);
    _slotWaiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Uint8List _buildFrame(
    int type,
    int flags,
    int streamId,
    List<int> payload,
  ) {
    final length = payload.length;
    if (length > 0xffffff) {
      throw ArgumentError('HTTP/2 frame payload exceeds 24-bit length');
    }
    final frame = Uint8List(9 + length);
    frame[0] = (length >> 16) & 0xff;
    frame[1] = (length >> 8) & 0xff;
    frame[2] = length & 0xff;
    frame[3] = type & 0xff;
    frame[4] = flags & 0xff;
    frame[5] = (streamId >> 24) & 0x7f;
    frame[6] = (streamId >> 16) & 0xff;
    frame[7] = (streamId >> 8) & 0xff;
    frame[8] = streamId & 0xff;
    if (length > 0) frame.setRange(9, 9 + length, payload);
    return frame;
  }

  bool _writeFrame(int type, int flags, int streamId, List<int> payload) {
    if (_destroyed || _closed) return false;
    try {
      _socket.add(_buildFrame(type, flags, streamId, payload));
      return true;
    } on SocketException {
      return false;
    } on StateError {
      return false;
    }
  }

  void _writeHeaderBlock(
    int streamId,
    Uint8List block, {
    required bool endStream,
  }) {
    if (_destroyed || _closed) {
      throw Http2Exception('HTTP/2 connection is closed', uri: uri,
          retryable: true);
    }
    final maxFrame = _peerMaxFrameSize;
    final out = BytesBuilder(copy: false);
    final firstLength = block.length <= maxFrame ? block.length : maxFrame;
    final firstFlags = (endStream ? Http2Flags.endStream : 0) |
        (firstLength >= block.length ? Http2Flags.endHeaders : 0);
    out.add(_buildFrame(
      Http2FrameType.headers,
      firstFlags,
      streamId,
      Uint8List.sublistView(block, 0, firstLength),
    ));
    var offset = firstLength;
    while (offset < block.length) {
      final length = math.min(maxFrame, block.length - offset);
      final flags = offset + length >= block.length
          ? Http2Flags.endHeaders
          : 0;
      out.add(_buildFrame(
        Http2FrameType.continuation,
        flags,
        streamId,
        Uint8List.sublistView(block, offset, offset + length),
      ));
      offset += length;
    }
    try {
      _socket.add(out.takeBytes());
    } on SocketException catch (error) {
      throw Http2Exception('Failed writing HEADERS: $error',
          uri: uri, retryable: true);
    } on StateError catch (error) {
      throw Http2Exception('Failed writing HEADERS: $error',
          uri: uri, retryable: true);
    }
  }

  void _onData(Uint8List chunk) {
    if (_destroyed) return;
    _rx.addAll(chunk);
    _drainFrames();
  }

  void _drainFrames() {
    var offset = 0;
    try {
      while (_rx.length - offset >= 9 && !_destroyed) {
        final b0 = _rx[offset];
        final b1 = _rx[offset + 1];
        final b2 = _rx[offset + 2];
        final length = (b0 << 16) | (b1 << 8) | b2;
        if (length > _localMaxFrameSize) {
          _connectionError(
            Http2ErrorCode.frameSizeError,
            'Received frame length $length exceeds local maximum '
            '$_localMaxFrameSize',
          );
          return;
        }
        if (_rx.length - offset < 9 + length) break;
        final type = _rx[offset + 3];
        final flags = _rx[offset + 4];
        final streamId = ((_rx[offset + 5] & 0x7f) << 24) |
            (_rx[offset + 6] << 16) |
            (_rx[offset + 7] << 8) |
            _rx[offset + 8];
        final payload = Uint8List.fromList(
            _rx.sublist(offset + 9, offset + 9 + length));
        offset += 9 + length;
        _handleFrame(type, flags, streamId, payload);
        if (_destroyed) break;
      }
    } on HpackException catch (error) {
      _connectionError(Http2ErrorCode.compressionError, error.message);
      return;
    } on RangeError catch (error) {
      _connectionError(
          Http2ErrorCode.protocolError, 'Malformed HTTP/2 frame: $error');
      return;
    } finally {
      if (offset > 0 && offset <= _rx.length) {
        _rx.removeRange(0, offset);
      }
    }
  }

  void _handleFrame(int type, int flags, int streamId, Uint8List payload) {
    if (!_receivedServerPreface) {
      if (type != Http2FrameType.settings ||
          (flags & Http2Flags.ack) != 0 ||
          streamId != 0) {
        _connectionError(
          Http2ErrorCode.protocolError,
          'Server preface must start with a non-ACK SETTINGS frame',
        );
        return;
      }
      _receivedServerPreface = true;
    }

    final pendingStream = _pendingHeaderStream;
    if (pendingStream != null) {
      if (type != Http2FrameType.continuation || streamId != pendingStream) {
        _connectionError(
          Http2ErrorCode.protocolError,
          'Expected CONTINUATION for stream $pendingStream, got frame type '
          '$type on stream $streamId',
        );
        return;
      }
    }

    switch (type) {
      case Http2FrameType.data:
        _handleData(flags, streamId, payload);
      case Http2FrameType.headers:
        _handleHeaders(flags, streamId, payload);
      case Http2FrameType.priority:
        if (streamId == 0) {
          _connectionError(
              Http2ErrorCode.protocolError, 'PRIORITY on stream 0');
          return;
        }
        if (payload.length != 5) {
          _streamError(
            streamId,
            Http2ErrorCode.frameSizeError,
            'PRIORITY frame length ${payload.length} != 5',
          );
        }
      case Http2FrameType.rstStream:
        _handleRstStream(streamId, payload);
      case Http2FrameType.settings:
        _handleSettings(flags, streamId, payload);
      case Http2FrameType.pushPromise:
        _connectionError(
          Http2ErrorCode.protocolError,
          'Server push (PUSH_PROMISE) is disabled/unsupported',
        );
      case Http2FrameType.ping:
        _handlePing(flags, streamId, payload);
      case Http2FrameType.goAway:
        _handleGoAway(streamId, payload);
      case Http2FrameType.windowUpdate:
        _handleWindowUpdate(streamId, payload);
      case Http2FrameType.continuation:
        _handleContinuation(flags, streamId, payload);
      default:
        // Unknown frame types must be ignored (RFC 9113 Section 4.1).
        break;
    }
  }

  void _handleSettings(int flags, int streamId, Uint8List payload) {
    if (streamId != 0) {
      _connectionError(
          Http2ErrorCode.protocolError, 'SETTINGS on non-zero stream');
      return;
    }
    if ((flags & Http2Flags.ack) != 0) {
      if (payload.isNotEmpty) {
        _connectionError(Http2ErrorCode.frameSizeError,
            'SETTINGS ACK with non-empty payload');
      }
      return;
    }
    if (payload.length % 6 != 0) {
      _connectionError(Http2ErrorCode.frameSizeError,
          'SETTINGS payload length ${payload.length} not a multiple of 6');
      return;
    }
    for (var i = 0; i < payload.length; i += 6) {
      final id = (payload[i] << 8) | payload[i + 1];
      final value = (payload[i + 2] << 24) |
          (payload[i + 3] << 16) |
          (payload[i + 4] << 8) |
          payload[i + 5];
      switch (id) {
        case 0x1: // HEADER_TABLE_SIZE
          _peerHeaderTableSize = value;
          final target = value > 4096 ? 4096 : value;
          if (target != _encoderTableSizeTarget) {
            _encoderTableSizeTarget = target;
            _encoder.setMaxTableSize(target);
          }
        case 0x2: // ENABLE_PUSH
          if (value > 1) {
            _connectionError(Http2ErrorCode.protocolError,
                'Invalid SETTINGS_ENABLE_PUSH value $value');
            return;
          }
        case 0x3: // MAX_CONCURRENT_STREAMS
          _peerMaxConcurrentStreams = value;
          _notifySlots();
        case 0x4: // INITIAL_WINDOW_SIZE
          if (value > 0x7fffffff) {
            _connectionError(Http2ErrorCode.flowControlError,
                'SETTINGS_INITIAL_WINDOW_SIZE $value > 2^31-1');
            return;
          }
          final delta = value - _peerInitialWindowSize;
          _peerInitialWindowSize = value;
          if (delta != 0) {
            for (final stream in _streams.values) {
              stream.sendWindow += delta;
            }
          }
          _notifySendWindow();
        case 0x5: // MAX_FRAME_SIZE
          if (value < 16384 || value > 0xffffff) {
            _connectionError(Http2ErrorCode.protocolError,
                'Invalid SETTINGS_MAX_FRAME_SIZE value $value');
            return;
          }
          _peerMaxFrameSize = value;
        case 0x6: // MAX_HEADER_LIST_SIZE
          _peerMaxHeaderListSize = value;
        default:
          // Unknown settings must be ignored.
          break;
      }
    }
    _writeFrame(Http2FrameType.settings, Http2Flags.ack, 0, const <int>[]);
    _finishReady();
  }

  void _handlePing(int flags, int streamId, Uint8List payload) {
    if (streamId != 0) {
      _connectionError(Http2ErrorCode.protocolError, 'PING on non-zero stream');
      return;
    }
    if (payload.length != 8) {
      _connectionError(Http2ErrorCode.frameSizeError,
          'PING payload length ${payload.length} != 8');
      return;
    }
    if ((flags & Http2Flags.ack) != 0) {
      final completer = _pendingPings.remove(_pingKey(payload));
      if (completer != null && !completer.isCompleted) {
        completer.complete(List<int>.from(payload));
      }
    } else {
      _writeFrame(Http2FrameType.ping, Http2Flags.ack, 0, payload);
    }
  }

  String _pingKey(List<int> payload) =>
      payload.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  void _handleGoAway(int streamId, Uint8List payload) {
    if (streamId != 0) {
      _connectionError(Http2ErrorCode.protocolError, 'GOAWAY on non-zero stream');
      return;
    }
    if (payload.length < 8) {
      _connectionError(Http2ErrorCode.frameSizeError,
          'GOAWAY payload length ${payload.length} < 8');
      return;
    }
    final lastStreamId = _readUint32(payload, 0) & 0x7fffffff;
    final errorCode = _readUint32(payload, 4);
    final debugData = payload.length > 8
        ? Uint8List.fromList(utf8.encode(utf8.decode(
            Uint8List.sublistView(payload, 8),
            allowMalformed: true,
          )))
        : Uint8List(0);
    _goAwayReceived = true;
    _goAwayLastStreamId = lastStreamId;
    _goAwayErrorCode = errorCode;
    _notifySlots();
    final exception = Http2GoAwayException(
      'HTTP/2 GOAWAY received (last stream $lastStreamId, error $errorCode)'
      '${debugData.isEmpty ? '' : ': ${utf8.decode(debugData, allowMalformed: true)}'}',
      lastStreamId: lastStreamId,
      errorCode: errorCode,
      debugData: debugData,
      uri: uri,
      retryable: true,
    );
    if (errorCode != Http2ErrorCode.noError) {
      _failAll(exception);
      _terminateSocket();
      return;
    }
    final toFail = _streams.values
        .where((stream) => stream.id > lastStreamId)
        .toList(growable: false);
    for (final stream in toFail) {
      _failStream(stream, exception);
    }
    if (_streams.isEmpty) {
      _terminateSocket();
    }
  }

  void _handleWindowUpdate(int streamId, Uint8List payload) {
    if (payload.length != 4) {
      _connectionError(Http2ErrorCode.frameSizeError,
          'WINDOW_UPDATE payload length ${payload.length} != 4');
      return;
    }
    final increment = _readUint32(payload, 0) & 0x7fffffff;
    if (increment == 0) {
      if (streamId == 0) {
        _connectionError(Http2ErrorCode.protocolError,
            'WINDOW_UPDATE increment 0 on connection');
      } else {
        _streamError(streamId, Http2ErrorCode.protocolError,
            'WINDOW_UPDATE increment 0 on stream');
      }
      return;
    }
    if (streamId == 0) {
      if (_connectionSendWindow + increment > 0x7fffffff) {
        _connectionError(Http2ErrorCode.flowControlError,
            'Connection send window overflow');
        return;
      }
      _connectionSendWindow += increment;
      _notifySendWindow();
      return;
    }
    final stream = _streams[streamId];
    if (stream == null) return;
    if (stream.sendWindow + increment > 0x7fffffff) {
      _failStream(
        stream,
        Http2StreamException(
          'Stream send window overflow',
          streamId: streamId,
          errorCode: Http2ErrorCode.flowControlError,
          uri: uri,
        ),
        sendRstCode: Http2ErrorCode.flowControlError,
      );
      return;
    }
    stream.sendWindow += increment;
    _notifySendWindow();
  }

  void _handleRstStream(int streamId, Uint8List payload) {
    if (streamId == 0) {
      _connectionError(
          Http2ErrorCode.protocolError, 'RST_STREAM on stream 0');
      return;
    }
    if (payload.length != 4) {
      _connectionError(Http2ErrorCode.frameSizeError,
          'RST_STREAM payload length ${payload.length} != 4');
      return;
    }
    final code = _readUint32(payload, 0);
    final stream = _streams[streamId];
    if (stream == null) return;
    final retryable = code == Http2ErrorCode.refusedStream;
    _failStream(
      stream,
      Http2StreamException(
        'Stream $streamId reset by peer with error code $code',
        streamId: streamId,
        errorCode: code,
        uri: uri,
        retryable: retryable,
      ),
    );
  }

  void _handleHeaders(int flags, int streamId, Uint8List payload) {
    if (streamId == 0) {
      _connectionError(Http2ErrorCode.protocolError, 'HEADERS on stream 0');
      return;
    }
    if (streamId.isEven) {
      _connectionError(Http2ErrorCode.protocolError,
          'HEADERS on even server-push stream $streamId without PUSH_PROMISE');
      return;
    }
    final stream = _streams[streamId];
    if (stream == null) {
      if (streamId > _lastAllocatedStreamId) {
        _connectionError(Http2ErrorCode.protocolError,
            'HEADERS on idle stream $streamId');
      } else {
        _writeRst(streamId, Http2ErrorCode.streamClosed);
      }
      return;
    }
    var offset = 0;
    var end = payload.length;
    if ((flags & Http2Flags.padded) != 0) {
      if (payload.isEmpty) {
        _connectionError(
            Http2ErrorCode.protocolError, 'Padded HEADERS empty payload');
        return;
      }
      final padLength = payload[0];
      if (padLength >= payload.length) {
        _connectionError(Http2ErrorCode.protocolError,
            'HEADERS padding $padLength >= payload ${payload.length}');
        return;
      }
      offset = 1;
      end = payload.length - padLength;
      if (end < offset) {
        _connectionError(Http2ErrorCode.protocolError, 'Invalid HEADERS padding');
        return;
      }
    }
    if ((flags & Http2Flags.priority) != 0) {
      if (offset + 5 > end) {
        _connectionError(Http2ErrorCode.frameSizeError,
            'HEADERS priority fields exceed payload');
        return;
      }
      offset += 5;
    }
    final fragment = payload.sublist(offset, end);
    final endStream = (flags & Http2Flags.endStream) != 0;
    _appendHeaderFragment(stream, streamId, fragment);
    if (stream.closed) return;
    if ((flags & Http2Flags.endHeaders) != 0) {
      _processHeaders(stream, stream.headerFragment, endStream);
    } else {
      _pendingHeaderStream = streamId;
      _pendingHeaderEndStream = endStream;
    }
  }

  void _handleContinuation(int flags, int streamId, Uint8List payload) {
    final stream = _streams[streamId];
    if (stream == null) {
      if ((flags & Http2Flags.endHeaders) != 0) {
        _pendingHeaderStream = null;
        _pendingHeaderEndStream = false;
      }
      return;
    }
    _appendHeaderFragment(stream, streamId, payload);
    if (stream.closed) {
      if ((flags & Http2Flags.endHeaders) != 0) {
        _pendingHeaderStream = null;
        _pendingHeaderEndStream = false;
      }
      return;
    }
    if ((flags & Http2Flags.endHeaders) != 0) {
      final endStream = _pendingHeaderEndStream;
      _pendingHeaderStream = null;
      _pendingHeaderEndStream = false;
      _processHeaders(stream, stream.headerFragment, endStream);
    }
  }

  void _appendHeaderFragment(
    _ClientStream stream,
    int streamId,
    List<int> fragment,
  ) {
    stream.headerBlockBytes += fragment.length;
    if (stream.headerBlockBytes > _maxHeaderBlockBytes) {
      _failStream(
        stream,
        Http2Exception(
          'Response header block exceeds $_maxHeaderBlockBytes bytes',
          uri: uri,
          errorCode: Http2ErrorCode.enhanceYourCalm,
        ),
        sendRstCode: Http2ErrorCode.enhanceYourCalm,
      );
      return;
    }
    stream.headerFragment.addAll(fragment);
  }

  void _processHeaders(
    _ClientStream stream,
    List<int> block,
    bool endStream,
  ) {
    if (stream.closed) return;
    final headerBlock = Uint8List.fromList(block);
    stream.headerFragment.clear();
    stream.headerBlockBytes = 0;
    List<HpackHeader> headers;
    try {
      headers = _decoder.decode(headerBlock,
          maxHeaderListSize: _maxHeaderListSize);
    } on HpackException catch (error) {
      _connectionError(Http2ErrorCode.compressionError, error.message,
          requestUri: stream.uri);
      return;
    }
    _Http2ResponseHeaders parsed;
    try {
      parsed = _validateResponseHeaders(
        headers,
        isTrailers: stream.headersReceived,
        streamId: stream.id,
      );
    } on Http2Exception catch (error) {
      _failStream(
        stream,
        error,
        sendRstCode: error.errorCode ?? Http2ErrorCode.protocolError,
      );
      return;
    }
    if (stream.headersReceived) {
      // Trailers must end the stream and must not carry pseudo headers.
      if (!endStream) {
        _failStream(
          stream,
          Http2Exception(
            'Trailers HEADERS without END_STREAM on stream ${stream.id}',
            uri: uri,
            errorCode: Http2ErrorCode.protocolError,
          ),
          sendRstCode: Http2ErrorCode.protocolError,
        );
        return;
      }
      stream.trailerValues = parsed.values;
      stream.endStreamReceived = true;
      _completeStream(stream);
      return;
    }
    final status = parsed.statusCode;
    if (status >= 100 && status < 200) {
      if (status == 101) {
        _failStream(
          stream,
          Http2Exception(
            '101 Switching Protocols is forbidden in HTTP/2',
            uri: uri,
            errorCode: Http2ErrorCode.protocolError,
          ),
          sendRstCode: Http2ErrorCode.protocolError,
        );
        return;
      }
      if (endStream) {
        _failStream(
          stream,
          Http2Exception(
            'Informational response with END_STREAM on stream ${stream.id}',
            uri: uri,
            errorCode: Http2ErrorCode.protocolError,
          ),
          sendRstCode: Http2ErrorCode.protocolError,
        );
        return;
      }
      return;
    }
    stream.headersReceived = true;
    stream.statusCode = status;
    stream.headerValues = parsed.values;
    if (endStream) {
      stream.endStreamReceived = true;
      _completeStream(stream);
    }
  }

  _Http2ResponseHeaders _validateResponseHeaders(
    List<HpackHeader> headers, {
    required bool isTrailers,
    required int streamId,
  }) {
    int? status;
    var sawRegular = false;
    final values = <String, List<String>>{};
    for (final header in headers) {
      final name = header.name;
      final value = header.value;
      if (name.isEmpty) {
        throw Http2Exception('Empty header name on stream $streamId',
            uri: uri, errorCode: Http2ErrorCode.protocolError);
      }
      if (name.startsWith(':')) {
        if (isTrailers) {
          throw Http2Exception(
              'Pseudo-header "$name" in trailers on stream $streamId',
              uri: uri,
              errorCode: Http2ErrorCode.protocolError);
        }
        if (sawRegular) {
          throw Http2Exception(
              'Pseudo-header "$name" after regular header on stream $streamId',
              uri: uri,
              errorCode: Http2ErrorCode.protocolError);
        }
        if (name != ':status') {
          throw Http2Exception(
              'Unexpected response pseudo-header "$name" on stream $streamId',
              uri: uri,
              errorCode: Http2ErrorCode.protocolError);
        }
        if (status != null) {
          throw Http2Exception('Duplicate :status on stream $streamId',
              uri: uri, errorCode: Http2ErrorCode.protocolError);
        }
        if (!RegExp(r'^[1-9][0-9]{2}$').hasMatch(value)) {
          throw Http2Exception('Invalid :status "$value" on stream $streamId',
              uri: uri, errorCode: Http2ErrorCode.protocolError);
        }
        status = int.parse(value);
        if (status < 100 || status > 599) {
          throw Http2Exception(
              'Out-of-range :status $status on stream $streamId',
              uri: uri,
              errorCode: Http2ErrorCode.protocolError);
        }
        continue;
      }
      sawRegular = true;
      _validateHeaderField(name, value, isRequest: false);
      values.putIfAbsent(name, () => <String>[]).add(value);
    }
    if (!isTrailers) {
      if (status == null) {
        throw Http2Exception('Missing :status on stream $streamId',
            uri: uri, errorCode: Http2ErrorCode.protocolError);
      }
    }
    return _Http2ResponseHeaders(status ?? 0, values);
  }

  static final RegExp _headerNamePattern =
      RegExp(r"^[!#$%&'*+\-.^_`|~0-9a-z]+$");
  static const Set<String> _forbiddenConnectionHeaders = <String>{
    'connection',
    'keep-alive',
    'proxy-connection',
    'transfer-encoding',
    'upgrade',
  };

  void _validateHeaderField(
    String name,
    String value, {
    required bool isRequest,
  }) {
    if (name != name.toLowerCase()) {
      throw Http2Exception('Header name must be lowercase: "$name"',
          uri: uri, errorCode: Http2ErrorCode.protocolError);
    }
    if (!_headerNamePattern.hasMatch(name)) {
      throw Http2Exception('Invalid header name "$name"',
          uri: uri, errorCode: Http2ErrorCode.protocolError);
    }
    if (value.contains('\r') || value.contains('\n') || value.contains('\u0000')) {
      throw Http2Exception('Invalid control character in header "$name"',
          uri: uri, errorCode: Http2ErrorCode.protocolError);
    }
    if (_forbiddenConnectionHeaders.contains(name)) {
      throw Http2Exception(
          'Connection-specific header "$name" is forbidden in HTTP/2',
          uri: uri,
          errorCode: Http2ErrorCode.protocolError);
    }
    if (name == 'te') {
      if (value.trim().toLowerCase() != 'trailers') {
        throw Http2Exception('TE header may only be "trailers" in HTTP/2',
            uri: uri, errorCode: Http2ErrorCode.protocolError);
      }
    }
    if (name.startsWith(':') && !isRequest) {
      throw Http2Exception('Invalid pseudo-header "$name"',
          uri: uri, errorCode: Http2ErrorCode.protocolError);
    }
  }

  void _handleData(int flags, int streamId, Uint8List payload) {
    if (streamId == 0) {
      _connectionError(Http2ErrorCode.protocolError, 'DATA on stream 0');
      return;
    }
    if (streamId.isEven) {
      _connectionError(
          Http2ErrorCode.protocolError, 'DATA on even stream $streamId');
      return;
    }
    final stream = _streams[streamId];
    if (stream == null) {
      if (streamId > _lastAllocatedStreamId) {
        _connectionError(Http2ErrorCode.protocolError,
            'DATA on idle stream $streamId');
      }
      return;
    }
    if (stream.closed) return;
    if (!stream.headersReceived) {
      _failStream(
        stream,
        Http2Exception('DATA before HEADERS on stream $streamId',
            uri: uri, errorCode: Http2ErrorCode.protocolError),
        sendRstCode: Http2ErrorCode.protocolError,
      );
      return;
    }
    var offset = 0;
    var dataEnd = payload.length;
    if ((flags & Http2Flags.padded) != 0) {
      if (payload.isEmpty) {
        _connectionError(Http2ErrorCode.protocolError,
            'Padded DATA frame has empty payload');
        return;
      }
      final padLength = payload[0];
      if (padLength >= payload.length) {
        _connectionError(Http2ErrorCode.protocolError,
            'DATA padding $padLength >= payload ${payload.length}');
        return;
      }
      offset = 1;
      dataEnd = payload.length - padLength;
      if (dataEnd < offset) {
        _connectionError(Http2ErrorCode.protocolError, 'Invalid DATA padding');
        return;
      }
    }
    final endStream = (flags & Http2Flags.endStream) != 0;
    if (payload.isNotEmpty) {
      // Flow control counts the entire DATA frame payload (including padding).
      _writeWindowUpdate(0, payload.length);
      if (!endStream) {
        _writeWindowUpdate(streamId, payload.length);
      }
    }
    if (dataEnd > offset) {
      final data = Uint8List.sublistView(payload, offset, dataEnd);
      stream.receivedBytes += data.length;
      if (stream.receivedBytes > stream.maxBodyBytes) {
        _failStream(
          stream,
          Http2BodyTooLargeException(
            'HTTP/2 response body exceeds ${stream.maxBodyBytes} bytes '
            'for ${stream.uri}',
            limit: stream.maxBodyBytes,
            uri: stream.uri,
          ),
          sendRstCode: Http2ErrorCode.cancel,
        );
        return;
      }
      stream.bodyBuilder.add(data);
    }
    if (endStream) {
      stream.endStreamReceived = true;
      _completeStream(stream);
    }
  }

  void _writeWindowUpdate(int streamId, int increment) {
    if (_destroyed || increment <= 0) return;
    final payload = <int>[
      (increment >> 24) & 0x7f,
      (increment >> 16) & 0xff,
      (increment >> 8) & 0xff,
      increment & 0xff,
    ];
    _writeFrame(Http2FrameType.windowUpdate, 0, streamId, payload);
  }

  void _completeStream(_ClientStream stream) {
    if (stream.closed) return;
    final headers = <String, String>{};
    stream.headerValues.forEach((name, values) {
      headers[name] = values.join(', ');
    });
    // RFC 9113 content-length validation (skip HEAD and bodyless statuses).
    final contentLengthValues = stream.headerValues['content-length'];
    if (contentLengthValues != null &&
        contentLengthValues.isNotEmpty &&
        stream.method != 'HEAD' &&
        stream.statusCode != 204 &&
        stream.statusCode != 304 &&
        (stream.statusCode ?? 0) >= 200) {
      final clText = contentLengthValues.join(',').trim();
      final parsedLength = int.tryParse(clText);
      if (parsedLength == null || parsedLength < 0) {
        _failStream(
          stream,
          Http2Exception('Invalid content-length "$clText" for ${stream.uri}',
              uri: stream.uri, errorCode: Http2ErrorCode.protocolError),
          sendRstCode: Http2ErrorCode.protocolError,
        );
        return;
      }
      if (parsedLength != stream.receivedBytes) {
        _failStream(
          stream,
          Http2Exception(
            'Response content-length $parsedLength does not match '
            '${stream.receivedBytes} body bytes for ${stream.uri}',
            uri: stream.uri,
            errorCode: Http2ErrorCode.protocolError,
          ),
          sendRstCode: Http2ErrorCode.protocolError,
        );
        return;
      }
    }
    final response = Http2Response(
      streamId: stream.id,
      statusCode: stream.statusCode ?? 0,
      headerValues: Map<String, List<String>>.unmodifiable(
        stream.headerValues.map((key, value) =>
            MapEntry<String, List<String>>(key, List<String>.unmodifiable(value))),
      ),
      headers: headers,
      trailers: Map<String, List<String>>.unmodifiable(
        stream.trailerValues.map((key, value) =>
            MapEntry<String, List<String>>(key, List<String>.unmodifiable(value))),
      ),
      body: stream.bodyBuilder.takeBytes(),
      alpnProtocol: alpnProtocol,
      certificate: certificate,
    );
    _lastCompletedStreamId =
        math.max(_lastCompletedStreamId, stream.id);
    _removeStream(stream);
    if (!stream.completer.isCompleted) {
      stream.completer.complete(response);
    }
    if (_goAwayReceived && _streams.isEmpty && !_destroyed) {
      _terminateSocket();
    }
  }

  void _releaseReservation() {
    _reservedSlots = math.max(0, _reservedSlots - 1);
    _notifySlots();
  }

  void _removeStream(_ClientStream stream) {
    if (stream.closed) return;
    stream.closed = true;
    stream.timeoutTimer?.cancel();
    stream.timeoutTimer = null;
    if (_streams.remove(stream.id) != null) {
      _activeRequests = math.max(0, _activeRequests - 1);
    }
    _notifySlots();
    _notifySendWindow();
  }

  void _failStream(
    _ClientStream stream,
    Object error, {
    int? sendRstCode,
  }) {
    if (stream.closed) return;
    if (sendRstCode != null && !_destroyed && !_closed) {
      _writeRst(stream.id, sendRstCode);
    }
    _removeStream(stream);
    if (!stream.completer.isCompleted) {
      stream.completer.completeError(error);
    }
  }

  void _writeRst(int streamId, int errorCode) {
    final payload = <int>[
      (errorCode >> 24) & 0xff,
      (errorCode >> 16) & 0xff,
      (errorCode >> 8) & 0xff,
      errorCode & 0xff,
    ];
    _writeFrame(Http2FrameType.rstStream, 0, streamId, payload);
  }

  void _streamError(int streamId, int errorCode, String message) {
    final stream = _streams[streamId];
    if (stream != null) {
      _failStream(
        stream,
        Http2StreamException(message,
            streamId: streamId, errorCode: errorCode, uri: uri),
        sendRstCode: errorCode,
      );
    } else {
      _writeRst(streamId, errorCode);
    }
  }

  void _connectionError(
    int errorCode,
    String message, {
    Uri? requestUri,
  }) {
    if (_destroyed) return;
    final payload = <int>[];
    final streamId = _lastCompletedStreamId & 0x7fffffff;
    payload.add((streamId >> 24) & 0x7f);
    payload.add((streamId >> 16) & 0xff);
    payload.add((streamId >> 8) & 0xff);
    payload.add(streamId & 0xff);
    payload.add((errorCode >> 24) & 0xff);
    payload.add((errorCode >> 16) & 0xff);
    payload.add((errorCode >> 8) & 0xff);
    payload.add(errorCode & 0xff);
    final debug = utf8.encode(message);
    final maxDebug = math.min(debug.length, 256);
    payload.addAll(debug.sublist(0, maxDebug));
    _writeFrame(Http2FrameType.goAway, 0, 0, payload);
    final error = Http2Exception(
      'HTTP/2 connection error (code $errorCode): $message',
      uri: requestUri ?? uri,
      errorCode: errorCode,
      retryable: false,
    );
    _failAll(error);
    _forceClose(error);
  }

  void _failAll(Object error) {
    final streams = _streams.values.toList(growable: false);
    for (final stream in streams) {
      _failStream(stream, error);
    }
    _notifySlots();
  }

  void _completePendingPings(Object error) {
    final pings = _pendingPings.values.toList(growable: false);
    _pendingPings.clear();
    for (final pinger in pings) {
      if (!pinger.isCompleted) pinger.completeError(error);
    }
  }

  void _onSocketError(Object error) {
    if (_destroyed) return;
    final wrapped = error is Http2Exception
        ? error
        : Http2Exception('HTTP/2 socket error: $error',
            uri: uri, retryable: true);
    _forceClose(wrapped);
  }

  void _onSocketDone() {
    if (_destroyed) return;
    final error = _fatalError ??
        Http2Exception('HTTP/2 connection closed by peer',
            uri: uri, retryable: true);
    _forceClose(error);
  }

  void _terminateSocket() {
    if (_destroyed) return;
    _destroyed = true;
    _closed = true;
    _fatalError ??= Http2Exception('HTTP/2 connection closed',
        uri: uri, retryable: true);
    _finishReady();
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      try {
        subscription.cancel();
      } catch (_) {}
    }
    try {
      _socket.destroy();
    } catch (_) {}
    _rx.clear();
    _notifySlots();
    _notifySendWindow();
  }

  void _forceClose(Object error) {
    if (_destroyed) {
      _fatalError ??= error;
      return;
    }
    _fatalError ??= error;
    _closed = true;
    _failAll(error);
    _completePendingPings(error);
    _finishReady();
    _terminateSocket();
  }

  /// Sends a PING and waits for the matching ACK. Returns the 8-byte payload.
  Future<List<int>> ping({
    List<int>? payload,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_destroyed || _closed) {
      throw Http2Exception('HTTP/2 connection is closed', uri: uri,
          retryable: true);
    }
    final data = payload == null
        ? List<int>.generate(8, (_) => _random.nextInt(256))
        : List<int>.from(payload);
    if (data.length != 8) {
      throw ArgumentError.value(payload, 'payload', 'PING payload must be 8 bytes');
    }
    final key = _pingKey(data);
    final completer = Completer<List<int>>();
    _pendingPings[key] = completer;
    if (!_writeFrame(Http2FrameType.ping, 0, 0, data)) {
      _pendingPings.remove(key);
      throw Http2Exception('Failed to send PING', uri: uri, retryable: true);
    }
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          _pendingPings.remove(key);
          throw TimeoutException(
            'HTTP/2 PING timed out after ${timeout.inMilliseconds}ms',
            timeout,
          );
        },
      );
    } catch (_) {
      _pendingPings.remove(key);
      rethrow;
    }
  }

  /// Sends a GET request.
  Future<Http2Response> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Duration? timeout,
    int? maxBodyBytes,
    Future<void>? cancelSignal,
  }) =>
      request(uri,
          method: 'GET',
          headers: headers,
          timeout: timeout,
          maxBodyBytes: maxBodyBytes,
          cancelSignal: cancelSignal);

  /// Sends a POST request with [body] or [bodyBytes].
  Future<Http2Response> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    String? body,
    List<int>? bodyBytes,
    String? contentType,
    Duration? timeout,
    int? maxBodyBytes,
    Future<void>? cancelSignal,
  }) =>
      request(uri,
          method: 'POST',
          headers: headers,
          body: body,
          bodyBytes: bodyBytes,
          contentType: contentType,
          timeout: timeout,
          maxBodyBytes: maxBodyBytes,
          cancelSignal: cancelSignal);

  /// Sends one HTTP/2 request on a new stream.
  Future<Http2Response> request(
    Uri uri, {
    String method = 'GET',
    Map<String, String> headers = const <String, String>{},
    String? body,
    List<int>? bodyBytes,
    String? contentType,
    Duration? timeout,
    int? maxBodyBytes,
    Future<void>? cancelSignal,
  }) async {
    if (_goAwayReceived) {
      throw Http2GoAwayException(
        'HTTP/2 connection received GOAWAY; refusing new stream',
        lastStreamId: _goAwayLastStreamId ?? 0,
        errorCode: _goAwayErrorCode ?? Http2ErrorCode.noError,
        uri: uri,
        retryable: true,
      );
    }
    if (_destroyed || _closed) {
      throw Http2Exception('HTTP/2 connection is closed', uri: uri,
          retryable: true);
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw Http2Exception('Unsupported scheme "${uri.scheme}" for $uri',
          uri: uri);
    }
    if (uri.host.isEmpty) {
      throw Http2Exception('URI has no host: $uri', uri: uri);
    }
    final upperMethod = method.toUpperCase();
    if (upperMethod.isEmpty ||
        !RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Z]+$").hasMatch(upperMethod)) {
      throw Http2Exception('Invalid HTTP method "$method"', uri: uri);
    }
    var path = uri.path.isEmpty ? '/' : uri.path;
    if (uri.hasQuery) path = '$path?${uri.query}';
    if (path.contains('\r') ||
        path.contains('\n') ||
        path.contains(' ') ||
        path.contains('\u0000')) {
      throw Http2Exception('Invalid request path "$path"', uri: uri);
    }
    final authority = _authorityFor(uri);
    if (authority.contains('\r') ||
        authority.contains('\n') ||
        authority.contains(' ')) {
      throw Http2Exception('Invalid authority "$authority"', uri: uri);
    }

    final normalized = <String, String>{};
    headers.forEach((rawName, rawValue) {
      final name = rawName.toLowerCase();
      if (name.isEmpty) {
        throw Http2Exception('Empty request header name', uri: uri);
      }
      if (name.startsWith(':')) {
        throw Http2Exception(
            'User-supplied pseudo-header "$rawName" is not allowed',
            uri: uri);
      }
      if (name == 'host' || name == 'content-length') return;
      _validateHeaderField(name, rawValue, isRequest: true);
      if (name == 'cookie' && normalized.containsKey('cookie')) {
        normalized['cookie'] = '${normalized['cookie']}; $rawValue';
      } else {
        normalized[name] = rawValue;
      }
    });
    if (contentType != null) {
      if (contentType.contains('\r') || contentType.contains('\n')) {
        throw Http2Exception('Invalid content-type value', uri: uri);
      }
      normalized['content-type'] = contentType;
    }
    Uint8List? data;
    if (bodyBytes != null || body != null) {
      data = bodyBytes != null
          ? Uint8List.fromList(bodyBytes)
          : Uint8List.fromList(utf8.encode(body!));
      normalized['content-length'] = data.length.toString();
    }

    final requestHeaders = <HpackHeader>[
      HpackHeader(':method', upperMethod),
      HpackHeader(':scheme', scheme),
      HpackHeader(':authority', authority),
      HpackHeader(':path', path),
      for (final entry in normalized.entries)
        HpackHeader(entry.key, entry.value),
    ];

    final deadline =
        timeout == null ? null : DateTime.now().add(timeout);
    await _acquireSlot(deadline, uri);
    if (_destroyed || _closed) {
      _releaseReservation();
      throw Http2Exception('HTTP/2 connection closed while queued',
          uri: uri, retryable: true);
    }
    if (_goAwayReceived) {
      _releaseReservation();
      throw Http2GoAwayException(
        'HTTP/2 connection received GOAWAY while queued',
        lastStreamId: _goAwayLastStreamId ?? 0,
        errorCode: _goAwayErrorCode ?? Http2ErrorCode.noError,
        uri: uri,
        retryable: true,
      );
    }

    final streamId = _nextStreamId;
    _nextStreamId += 2;
    if (_nextStreamId > 0x7fffffff) {
      _releaseReservation();
      throw Http2Exception('HTTP/2 stream IDs exhausted', uri: uri,
          retryable: false);
    }
    _lastAllocatedStreamId = streamId;
    final responseCompleter = Completer<Http2Response>();
    final stream = _ClientStream(
      id: streamId,
      uri: uri,
      method: upperMethod,
      maxBodyBytes: maxBodyBytes ?? _maxBodyBytes,
      sendWindow: _peerInitialWindowSize,
      deadline: deadline,
      completer: responseCompleter,
    );
    _streams[streamId] = stream;
    _releaseReservation();
    _activeRequests++;

    if (deadline != null) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        _failStream(
          stream,
          TimeoutException(
            'HTTP/2 request timed out after ${timeout!.inMilliseconds}ms '
            'for $uri',
            timeout,
          ),
          sendRstCode: Http2ErrorCode.cancel,
        );
        return responseCompleter.future;
      }
      stream.timeoutTimer = Timer(remaining, () {
        if (!stream.closed) {
          _failStream(
            stream,
            TimeoutException(
              'HTTP/2 request timed out after ${timeout!.inMilliseconds}ms '
              'for $uri',
              timeout,
            ),
            sendRstCode: Http2ErrorCode.cancel,
          );
        }
      });
    }
    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) {
        if (!stream.closed) {
          _failStream(
            stream,
            Http2Exception('HTTP/2 request cancelled for $uri',
                uri: uri, retryable: false),
            sendRstCode: Http2ErrorCode.cancel,
          );
        }
      }));
    }

    Uint8List block;
    try {
      block = _encoder.encode(
        requestHeaders,
        sensitiveNames: const <String>{
          'authorization',
          'cookie',
          'proxy-authorization',
        },
      );
    } on HpackException catch (error) {
      _failStream(
        stream,
        Http2Exception('HPACK encode failed: ${error.message}', uri: uri),
      );
      return responseCompleter.future;
    }

    final hasBody = data != null && data.isNotEmpty;
    try {
      _writeHeaderBlock(streamId, block, endStream: !hasBody);
    } catch (error) {
      _failStream(
        stream,
        error is Http2Exception
            ? error
            : Http2Exception('Failed sending request headers: $error',
                uri: uri, retryable: true),
      );
      return responseCompleter.future;
    }
    if (hasBody) {
      unawaited(_sendBody(stream, data).catchError((Object error) {
        _failStream(
          stream,
          error is Http2Exception
              ? error
              : Http2Exception('Failed sending request body: $error',
                  uri: uri, retryable: true),
          sendRstCode: error is TimeoutException
              ? Http2ErrorCode.cancel
              : Http2ErrorCode.protocolError,
        );
      }));
    }
    return responseCompleter.future;
  }

  String _authorityFor(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    var host = uri.host;
    if (host.contains(':') && !host.startsWith('[')) {
      host = '[$host]';
    }
    final defaultPort = scheme == 'https' ? 443 : 80;
    final port = uri.port;
    if (port != defaultPort) return '$host:$port';
    return host;
  }

  Future<void> _acquireSlot(DateTime? deadline, Uri requestUri) async {
    while (true) {
      if (_destroyed || _closed) {
        throw Http2Exception('HTTP/2 connection is closed',
            uri: requestUri, retryable: true);
      }
      if (_goAwayReceived) {
        throw Http2GoAwayException(
          'HTTP/2 connection received GOAWAY while queued',
          lastStreamId: _goAwayLastStreamId ?? 0,
          errorCode: _goAwayErrorCode ?? Http2ErrorCode.noError,
          uri: requestUri,
          retryable: true,
        );
      }
      final limit = _peerMaxConcurrentStreams;
      if (_streams.length + _reservedSlots < limit) {
        _reservedSlots++;
        return;
      }
      if (deadline != null && !deadline.isAfter(DateTime.now())) {
        throw TimeoutException('HTTP/2 request timed out while queued',
            deadline.difference(DateTime.now()));
      }
      final waiter = Completer<void>();
      _slotWaiters.add(waiter);
      try {
        if (deadline == null) {
          await waiter.future;
        } else {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            throw TimeoutException('HTTP/2 request timed out while queued');
          }
          await waiter.future.timeout(remaining);
        }
      } finally {
        _slotWaiters.remove(waiter);
      }
    }
  }

  Future<void> _sendBody(_ClientStream stream, Uint8List data) async {
    var offset = 0;
    while (offset < data.length) {
      if (stream.closed || _destroyed || _closed) return;
      final deadline = stream.deadline;
      if (deadline != null) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          return; // Per-stream timeout timer sends RST_STREAM CANCEL.
        }
      }
      final available = math.min(
        _connectionSendWindow,
        stream.sendWindow,
      );
      if (available <= 0) {
        final signal = _sendWindowSignal.future;
        try {
          if (deadline != null) {
            final remaining = deadline.difference(DateTime.now());
            if (remaining <= Duration.zero) return;
            await signal.timeout(remaining);
          } else {
            await signal;
          }
        } on TimeoutException {
          return; // Per-stream timeout timer handles cancellation.
        }
        continue;
      }
      final chunkLength = math.min(
        math.min(available, _peerMaxFrameSize),
        data.length - offset,
      );
      if (chunkLength <= 0) continue;
      final endStream = offset + chunkLength >= data.length;
      _connectionSendWindow -= chunkLength;
      stream.sendWindow -= chunkLength;
      final chunk = Uint8List.sublistView(data, offset, offset + chunkLength);
      final ok = _writeFrame(
        Http2FrameType.data,
        endStream ? Http2Flags.endStream : 0,
        stream.id,
        chunk,
      );
      if (!ok) {
        throw Http2Exception('Connection closed while sending request body',
            uri: stream.uri, retryable: true);
      }
      offset += chunkLength;
    }
  }

  /// Gracefully sends GOAWAY and closes the connection. Active streams fail
  /// with [Http2Exception].
  Future<void> close({
    int errorCode = Http2ErrorCode.noError,
  }) async {
    if (_destroyed) return;
    if (_receivedServerPreface && !_closed) {
      final streamId = _lastCompletedStreamId & 0x7fffffff;
      final payload = <int>[
        (streamId >> 24) & 0x7f,
        (streamId >> 16) & 0xff,
        (streamId >> 8) & 0xff,
        streamId & 0xff,
        (errorCode >> 24) & 0xff,
        (errorCode >> 16) & 0xff,
        (errorCode >> 8) & 0xff,
        errorCode & 0xff,
      ];
      _writeFrame(Http2FrameType.goAway, 0, 0, payload);
      try {
        await _socket.flush().timeout(const Duration(milliseconds: 100));
      } catch (_) {}
    }
    final error = Http2Exception('HTTP/2 connection closed', uri: uri,
        retryable: true);
    _closed = true;
    _failAll(error);
    _completePendingPings(error);
    _finishReady();
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      try {
        await subscription.cancel();
      } catch (_) {}
    }
    _destroyed = true;
    try {
      _socket.destroy();
    } catch (_) {}
    _notifySlots();
    _notifySendWindow();
  }
}

int _readUint32(Uint8List bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

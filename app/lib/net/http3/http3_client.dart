// Pure-Dart HTTP/3 client (RFC 9114) over the QUIC connection layer.
//
// Real end-to-end behavior:
//  - ALPN `h3` check after the pluggable handshake completes
//  - client control stream (type 0x00) with SETTINGS
//    (QPACK_MAX_TABLE_CAPACITY=0, QPACK_BLOCKED_STREAMS=0, MAX_FIELD_SECTION_SIZE)
//  - QPACK encoder (0x02) and decoder (0x03) unidirectional streams
//  - server control stream parsing: SETTINGS, GOAWAY, duplicate/forbidden frame
//    rejection, unknown unidirectional stream types ignored
//  - request bidirectional streams: QPACK-encoded HEADERS frame with
//    `:method/:scheme/:authority/:path`, optional DATA frame, FIN
//  - response parsing: informational 1xx HEADERS, final HEADERS, DATA, trailing
//    HEADERS, frame ordering errors, QPACK errors, body/section size limits,
//    request timeout cancellation (STOP_SENDING + RESET_STREAM)
//
// Handshake limitation:
//  - static `Http3Client.connect` uses [UnsupportedQuicHandshakeProvider] by
//    default and fails fast with [QuicHandshakeUnsupportedException] before
//    opening a socket. Real TLS 1.3 handshake cryptography is intentionally not
//    bundled; inject a [QuicHandshakeProvider] (platform/FFI or fake server) to
//    complete the handshake and drive this client end-to-end.
//  - real UDP transport is [UdpQuicTransport] over RawDatagramSocket; an
//    injectable [QuicDatagramTransport] (or LoopbackQuicTransport) can be used
//    for deterministic tests.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'http3_frames.dart';
import 'qpack.dart';
import 'quic_connection.dart';

export 'alt_svc_h3.dart';
export 'http3_frames.dart';
export 'qpack.dart';
export 'quic_connection.dart';

/// HTTP/3 request timeout error.
class Http3TimeoutException extends Http3Exception {
  const Http3TimeoutException(super.message, {super.retryable = true});
}

/// Informational (1xx) response block.
class Http3InformationalResponse {
  final int statusCode;
  final List<Http3Header> headers;
  const Http3InformationalResponse(this.statusCode, this.headers);
}

/// A complete HTTP/3 response.
class Http3Response {
  final int statusCode;
  final List<Http3Header> headers;
  final Uint8List body;
  final List<Http3Header> trailers;
  final List<Http3InformationalResponse> informational;
  final int streamId;
  final Http3Settings? serverSettings;
  final String? alpnProtocol;

  const Http3Response({
    required this.statusCode,
    required this.headers,
    required this.body,
    this.trailers = const <Http3Header>[],
    this.informational = const <Http3InformationalResponse>[],
    required this.streamId,
    this.serverSettings,
    this.alpnProtocol,
  });

  bool get isSuccessful => statusCode >= 200 && statusCode < 300;

  /// First value for [name] (case-insensitive), or null.
  String? header(String name) => http3HeaderValue(headers, name.toLowerCase());

  String get bodyText => utf8.decode(body, allowMalformed: true);

  @override
  String toString() =>
      'Http3Response(status=$statusCode, headers=${headers.length}, body=${body.length}, stream=$streamId)';
}

/// An HTTP/3 request.
class Http3Request {
  final String method;
  final Uri uri;
  final List<Http3Header> headers;
  final Uint8List body;
  final String? authorityOverride;
  final String? schemeOverride;

  Http3Request({
    required this.method,
    required this.uri,
    List<Http3Header>? headers,
    List<int>? body,
    this.authorityOverride,
    this.schemeOverride,
  })  : headers = List<Http3Header>.unmodifiable(headers ?? const <Http3Header>[]),
        body = body == null
            ? Uint8List(0)
            : (body is Uint8List ? body : Uint8List.fromList(body));

  factory Http3Request.get(Uri uri, {List<Http3Header>? headers}) =>
      Http3Request(method: 'GET', uri: uri, headers: headers);

  factory Http3Request.head(Uri uri, {List<Http3Header>? headers}) =>
      Http3Request(method: 'HEAD', uri: uri, headers: headers);

  factory Http3Request.post(
    Uri uri, {
    List<Http3Header>? headers,
    List<int>? body,
    String? contentType,
  }) {
    final list = <Http3Header>[...?headers];
    if (contentType != null) {
      list.add(Http3Header('content-type', contentType));
    }
    return Http3Request(method: 'POST', uri: uri, headers: list, body: body);
  }
}

/// Pure-Dart HTTP/3 client.
class Http3Client {
  final QuicConnection connection;
  final QuicTransportConfig config;
  final QpackEncoder encoder;
  final QpackDecoder decoder;
  final Http3Settings localSettings;
  final Duration requestTimeout;
  final int maxBodySize;
  final int maxFieldSectionSize;

  QuicStream? _controlStream;
  QuicStream? _qpackEncoderStream;
  QuicStream? _qpackDecoderStream;
  StreamSubscription<QuicStream>? _incomingSubscription;
  final Completer<Http3Settings> _serverSettingsCompleter =
      Completer<Http3Settings>();
  Http3Settings? _serverSettings;
  bool _settingsReceived = false;
  bool _controlStreamSeen = false;
  int? _goAwayLastStreamId;
  bool _closed = false;
  bool _established = false;
  bool _waitingForSettings = false;

  Http3Client._({
    required this.connection,
    required this.config,
    required QpackEncoder encoder,
    required QpackDecoder decoder,
    required Http3Settings settings,
    required this.requestTimeout,
    required this.maxBodySize,
  })  : encoder = encoder,
        decoder = decoder,
        localSettings = settings,
        maxFieldSectionSize = settings[Http3SettingId.maxFieldSectionSize] ??
            65536;

  /// Creates a client over an already-constructed transport/connection.
  factory Http3Client.withTransport({
    required QuicDatagramTransport transport,
    QuicHandshakeProvider? handshakeProvider,
    String host = 'localhost',
    int port = 443,
    String? serverName,
    QuicTransportConfig config = const QuicTransportConfig(),
    QpackEncoder? encoder,
    QpackDecoder? decoder,
    Http3Settings? localSettings,
    Duration? requestTimeout,
    int maxBodySize = 8 * 1024 * 1024,
    QuicConnectionId? localConnectionId,
    QuicConnectionId? destinationConnectionId,
    math.Random? random,
  }) {
    final settings = localSettings ??
        Http3Settings(<int, int>{
          Http3SettingId.qpackMaxTableCapacity: 0,
          Http3SettingId.qpackBlockedStreams: 0,
          Http3SettingId.maxFieldSectionSize: 65536,
        });
    final connection = QuicConnection(
      host: host,
      port: port,
      serverName: serverName,
      transport: transport,
      handshakeProvider: handshakeProvider,
      config: config,
      localConnectionId: localConnectionId,
      destinationConnectionId: destinationConnectionId,
      random: random,
    );
    return Http3Client._(
      connection: connection,
      config: config,
      encoder: encoder ?? const QpackEncoder(useHuffman: false),
      decoder: decoder ?? const QpackDecoder(maxTableCapacity: 0),
      settings: settings,
      requestTimeout: requestTimeout ?? config.requestTimeout,
      maxBodySize: maxBodySize,
    );
  }

  /// Connects to [uri] (must be https). Uses a real UDP socket unless
  /// [transport] is injected. Throws [QuicHandshakeUnsupportedException]
  /// immediately when no handshake provider is supplied, because this build
  /// does not bundle TLS 1.3 handshake cryptography.
  static Future<Http3Client> connect(
    Uri uri, {
    QuicHandshakeProvider? handshakeProvider,
    QuicDatagramTransport? transport,
    String? serverName,
    QuicTransportConfig config = const QuicTransportConfig(),
    QpackEncoder? encoder,
    QpackDecoder? decoder,
    Http3Settings? localSettings,
    Duration? requestTimeout,
    int maxBodySize = 8 * 1024 * 1024,
    QuicConnectionId? localConnectionId,
    QuicConnectionId? destinationConnectionId,
    math.Random? random,
  }) async {
    if (uri.scheme != 'https') {
      throw const Http3Exception(
        'HTTP/3 requires an https URI (QUIC uses TLS 1.3; h3c is not defined)',
        errorCode: Http3ErrorCode.generalProtocolError,
      );
    }
    if (uri.host.isEmpty) {
      throw const Http3Exception('URI has no host',
          errorCode: Http3ErrorCode.messageError);
    }
    final provider = handshakeProvider ?? const UnsupportedQuicHandshakeProvider();
    if (provider is UnsupportedQuicHandshakeProvider) {
      throw const QuicHandshakeUnsupportedException();
    }
    final port = uri.hasPort ? uri.port : 443;
    QuicDatagramTransport? createdTransport;
    final QuicDatagramTransport effectiveTransport;
    if (transport != null) {
      effectiveTransport = transport;
    } else {
      createdTransport = await UdpQuicTransport.connect(uri.host, port);
      effectiveTransport = createdTransport;
    }
    final client = Http3Client.withTransport(
      transport: effectiveTransport,
      handshakeProvider: provider,
      host: uri.host,
      port: port,
      serverName: serverName,
      config: config,
      encoder: encoder,
      decoder: decoder,
      localSettings: localSettings,
      requestTimeout: requestTimeout,
      maxBodySize: maxBodySize,
      localConnectionId: localConnectionId,
      destinationConnectionId: destinationConnectionId,
      random: random,
    );
    try {
      await client.establish();
      return client;
    } catch (e) {
      await client.close();
      rethrow;
    }
  }

  Http3Settings? get serverSettings => _serverSettings;
  bool get isClosed => _closed || connection.isClosed;
  bool get isEstablished => _established;
  int? get goAwayLastStreamId => _goAwayLastStreamId;

  /// Performs handshake + HTTP/3 control stream setup and waits for the
  /// server's SETTINGS frame.
  Future<void> establish() async {
    if (_established || _closed) {
      throw const Http3Exception('HTTP/3 client is already established or closed');
    }
    _incomingSubscription =
        connection.incomingStreams.listen(_onIncomingStream, onError: (Object e) {
      _failSettings(e);
    });
    await connection.connect();
    if (connection.negotiatedProtocol != 'h3') {
      final protocol = connection.negotiatedProtocol;
      await close();
      throw Http3Exception(
        'ALPN did not negotiate h3 (selected: ${protocol ?? 'none'})',
        errorCode: Http3ErrorCode.versionFallback,
      );
    }
    if (_closed) {
      throw const Http3Exception('HTTP/3 connection closed during setup');
    }
    // Client control stream: type 0x00 + SETTINGS frame.
    _controlStream = connection.openUnidirectionalStream();
    final settingsFrame = Http3FrameCodec.encodeSettings(localSettings);
    final controlBytes = Uint8List(1 + settingsFrame.length);
    controlBytes[0] = Http3StreamType.control;
    controlBytes.setRange(1, controlBytes.length, settingsFrame);
    _controlStream!.send(controlBytes);
    // QPACK encoder and decoder unidirectional streams (no dynamic table).
    _qpackEncoderStream = connection.openUnidirectionalStream();
    _qpackEncoderStream!.send(<int>[Http3StreamType.qpackEncoder]);
    _qpackDecoderStream = connection.openUnidirectionalStream();
    _qpackDecoderStream!.send(<int>[Http3StreamType.qpackDecoder]);

    _waitingForSettings = true;
    try {
      await _serverSettingsCompleter.future.timeout(config.handshakeTimeout);
    } on TimeoutException {
      throw const Http3Exception(
        'Server did not send a SETTINGS frame on its control stream',
        errorCode: Http3ErrorCode.missingSettings,
      );
    } finally {
      _waitingForSettings = false;
    }
    _established = true;
  }

  void _failSettings(Object error) {
    if (!_serverSettingsCompleter.isCompleted && _waitingForSettings) {
      _serverSettingsCompleter.completeError(error);
    }
  }

  void _onIncomingStream(QuicStream stream) {
    if (_closed) return;
    if (stream.bidirectional) {
      _abortProtocol(
        'Server-initiated bidirectional streams are not valid HTTP/3',
        Http3ErrorCode.streamCreationError,
      );
      return;
    }
    var typeParsed = false;
    var ignoreRest = false;
    var streamType = -1;
    var buffer = <int>[];
    Http3FrameParser? parser;
    stream.incoming.listen(
      (chunk) {
        if (_closed || ignoreRest) return;
        try {
          buffer.addAll(chunk);
          if (!typeParsed) {
            final bytes = Uint8List.fromList(buffer);
            (int, int)? info;
            try {
              info = QuicByteReader.readVarIntAt(bytes, 0);
            } on QuicException {
              info = null;
            }
            if (info == null) {
              if (buffer.length > 8) {
                _abortProtocol('Invalid unidirectional stream type',
                    Http3ErrorCode.streamCreationError);
              }
              return;
            }
            streamType = info.$1;
            buffer.removeRange(0, info.$2);
            typeParsed = true;
            if (streamType == Http3StreamType.control) {
              if (_controlStreamSeen) {
                _abortProtocol('Duplicate server control stream',
                    Http3ErrorCode.streamCreationError);
                return;
              }
              _controlStreamSeen = true;
              parser = Http3FrameParser(maxFrameSize: 1024 * 1024);
            } else if (streamType == Http3StreamType.push) {
              _abortProtocol('Server push is not supported (no MAX_PUSH_ID sent)',
                  Http3ErrorCode.idError);
              return;
            } else if (streamType == Http3StreamType.qpackEncoder ||
                streamType == Http3StreamType.qpackDecoder) {
              // With QPACK_MAX_TABLE_CAPACITY=0 no dynamic table updates are
              // expected; drain and ignore any instructions.
              buffer.clear();
              ignoreRest = true;
              return;
            } else {
              // Unknown unidirectional stream types must be ignored.
              buffer.clear();
              ignoreRest = true;
              return;
            }
          }
          if (streamType == Http3StreamType.control && buffer.isNotEmpty) {
            final frames = parser!.addBytes(buffer);
            buffer.clear();
            for (final frame in frames) {
              _handleControlFrame(frame);
              if (_closed) return;
            }
          }
        } on Http3Exception catch (e) {
          _abortProtocol(e.message, e.errorCode ?? Http3ErrorCode.frameError);
        } catch (e) {
          _abortProtocol('Malformed server stream: $e',
              Http3ErrorCode.frameError);
        }
      },
      onError: (Object error) {
        if (!_closed) {
          _abortProtocol('Server stream error: $error',
              Http3ErrorCode.internalError);
        }
      },
    );
  }

  void _handleControlFrame(Http3Frame frame) {
    if (frame.type == Http3FrameType.settings) {
      if (_settingsReceived) {
        throw const Http3Exception('Duplicate SETTINGS frame',
            errorCode: Http3ErrorCode.settingsError);
      }
      final settings = Http3Settings.decode(frame.payload);
      _settingsReceived = true;
      _serverSettings = settings;
      if (!_serverSettingsCompleter.isCompleted) {
        _serverSettingsCompleter.complete(settings);
      }
      return;
    }
    if (frame.type == Http3FrameType.goAway) {
      final (streamId, lastStreamId) = Http3FrameCodec.decodeGoAway(frame.payload);
      if (_goAwayLastStreamId != null && lastStreamId > _goAwayLastStreamId!) {
        throw const Http3Exception('GOAWAY last stream ID increased',
            errorCode: Http3ErrorCode.idError);
      }
      _goAwayLastStreamId = lastStreamId;
      // Suppress unused warning for streamId; client stream ID ordering check
      // is performed during decodeGoAway.
      if (streamId < 0) {
        throw const Http3Exception('Invalid GOAWAY stream ID',
            errorCode: Http3ErrorCode.idError);
      }
      return;
    }
    if (frame.type == Http3FrameType.data ||
        frame.type == Http3FrameType.headers ||
        frame.type == Http3FrameType.pushPromise) {
      throw Http3Exception(
        'Frame type 0x${frame.type.toRadixString(16)} is not allowed on the control stream',
        errorCode: Http3ErrorCode.frameUnexpected,
      );
    }
    // CANCEL_PUSH, MAX_PUSH_ID and unknown/extension frames are ignored.
  }

  void _abortProtocol(String message, int errorCode) {
    if (_closed) return;
    final error = Http3Exception(message, errorCode: errorCode);
    _failSettings(error);
    _closed = true;
    unawaited(connection
        .close(errorCode: errorCode, reason: message, applicationClose: true)
        .catchError((_) {}));
  }

  /// Sends a request on a new client bidirectional stream and returns the
  /// parsed response.
  Future<Http3Response> send(Http3Request request) async {
    if (_closed || connection.isClosed) {
      final error = connection.closeError;
      throw Http3Exception(
        'HTTP/3 client is closed${error == null ? '' : ': $error'}',
        errorCode: Http3ErrorCode.internalError,
      );
    }
    if (!_established) {
      throw const Http3Exception('HTTP/3 client is not established');
    }
    if (_goAwayLastStreamId != null) {
      // A received GOAWAY means no new requests may be started.
      throw const Http3Exception('Server sent GOAWAY; no new requests',
          errorCode: Http3ErrorCode.requestRejected, retryable: true);
    }
    final fields = buildHttp3RequestHeaders(
      method: request.method,
      uri: request.uri,
      headers: request.headers,
      authorityOverride: request.authorityOverride,
      schemeOverride: request.schemeOverride,
    );
    final fieldSection = encoder.encodeFieldSection(fields);
    if (fieldSection.length > maxFieldSectionSize) {
      throw Http3Exception(
        'Request field section exceeds MAX_FIELD_SECTION_SIZE',
        errorCode: Http3ErrorCode.excessiveLoad,
      );
    }
    final headersFrame = Http3FrameCodec.encodeHeaders(fieldSection);
    final QuicStream stream;
    try {
      stream = connection.openBidirectionalStream();
    } on QuicException catch (e) {
      throw Http3Exception(e.message, errorCode: e.errorCode);
    }
    final bytes = BytesBuilder(copy: false)..add(headersFrame);
    if (request.body.isNotEmpty) {
      bytes.add(Http3FrameCodec.encodeData(request.body));
    }
    try {
      stream.send(bytes.toBytes(), fin: true);
    } on QuicException catch (e) {
      stream.cancel(Http3ErrorCode.requestCancelled);
      throw Http3Exception(e.message, errorCode: e.errorCode);
    }

    final Uint8List raw;
    // Basic event-loop integration: periodically run connection.poll() so PTO
    // retransmissions are driven even on runtimes with coarse timer delivery,
    // in addition to the connection's own PTO timer.
    final baseDelay = config.ptoBaseDelay;
    var pollMillis = baseDelay.inMilliseconds ~/ 4;
    if (pollMillis < 1) pollMillis = 1;
    if (pollMillis > 25) pollMillis = 25;
    final pollTimer =
        Timer.periodic(Duration(milliseconds: pollMillis), (_) => poll());
    try {
      raw = await stream.readAll(timeout: requestTimeout);
    } on TimeoutException {
      stream.cancel(Http3ErrorCode.requestCancelled);
      throw Http3TimeoutException(
          'HTTP/3 request timed out after $requestTimeout');
    } on QuicStreamResetException catch (e) {
      throw Http3Exception('Response stream reset: ${e.message}',
          errorCode: e.errorCode ?? Http3ErrorCode.requestCancelled);
    } on QuicException catch (e) {
      throw Http3Exception('HTTP/3 transport error: ${e.message}',
          errorCode: e.errorCode);
    } finally {
      pollTimer.cancel();
    }

    return _parseResponse(stream, raw);
  }

  /// Runs one QUIC connection event-loop poll (PTO loss recovery).
  void poll() {
    if (!isClosed) connection.poll();
  }

  /// Initiates a QUIC 1-RTT key update for subsequent requests (RFC 9001).
  Future<void> initiateKeyUpdate() => connection.initiateKeyUpdate();

  Http3Response _parseResponse(QuicStream stream, Uint8List raw) {
    final parser = Http3FrameParser(maxFrameSize: maxBodySize + 1024);
    final List<Http3Frame> frames;
    try {
      frames = parser.addBytes(raw);
    } on Http3Exception catch (e) {
      stream.cancel(Http3ErrorCode.frameError);
      _abortProtocol(e.message, e.errorCode ?? Http3ErrorCode.frameError);
      rethrow;
    }
    if (parser.bufferedBytes != 0) {
      stream.cancel(Http3ErrorCode.frameError);
      _abortProtocol('Truncated HTTP/3 frame on response stream',
          Http3ErrorCode.frameError);
      throw const Http3Exception('Truncated HTTP/3 frame on response stream',
          errorCode: Http3ErrorCode.frameError);
    }

    int? finalStatus;
    List<Http3Header> finalHeaders = const <Http3Header>[];
    final informational = <Http3InformationalResponse>[];
    final trailers = <Http3Header>[];
    final body = BytesBuilder(copy: false);
    var seenTrailers = false;

    try {
      for (final frame in frames) {
        if (frame.type == Http3FrameType.headers) {
          if (finalStatus == null) {
            final fields = decoder.decodeFieldSection(frame.payload);
            final parsed = parseHttp3ResponseHeaders(fields);
            if (parsed.status >= 100 && parsed.status < 200) {
              if (parsed.status == 101) {
                throw const Http3Exception('101 Switching Protocols is invalid in HTTP/3',
                    errorCode: Http3ErrorCode.messageError);
              }
              informational.add(Http3InformationalResponse(
                  parsed.status, parsed.headers));
              continue;
            }
            if (parsed.status < 200 || parsed.status > 599) {
              throw Http3Exception('Invalid final :status ${parsed.status}',
                  errorCode: Http3ErrorCode.messageError);
            }
            finalStatus = parsed.status;
            finalHeaders = parsed.headers;
          } else {
            if (seenTrailers) {
              throw const Http3Exception('Multiple trailing HEADERS frames',
                  errorCode: Http3ErrorCode.messageError);
            }
            seenTrailers = true;
            final fields = decoder.decodeFieldSection(frame.payload);
            final parsed = parseHttp3ResponseHeaders(fields, trailers: true);
            trailers.addAll(parsed.headers);
          }
        } else if (frame.type == Http3FrameType.data) {
          if (finalStatus == null) {
            throw const Http3Exception('DATA frame before response HEADERS',
                errorCode: Http3ErrorCode.frameUnexpected);
          }
          if (seenTrailers) {
            throw const Http3Exception('DATA frame after trailers',
                errorCode: Http3ErrorCode.frameUnexpected);
          }
          if (body.length + frame.payload.length > maxBodySize) {
            throw Http3Exception(
                'Response body exceeds limit ($maxBodySize bytes)',
                errorCode: Http3ErrorCode.excessiveLoad);
          }
          body.add(frame.payload);
        } else if (frame.type == Http3FrameType.settings ||
            frame.type == Http3FrameType.goAway ||
            frame.type == Http3FrameType.cancelPush ||
            frame.type == Http3FrameType.maxPushId ||
            frame.type == Http3FrameType.pushPromise) {
          throw Http3Exception(
            'Frame type 0x${frame.type.toRadixString(16)} is not allowed on a request stream',
            errorCode: Http3ErrorCode.frameUnexpected,
          );
        } else {
          // Unknown/extension frames are ignored (RFC 9114 Section 9).
        }
      }
    } on QpackException catch (e) {
      stream.cancel(Http3ErrorCode.qpackDecompressionFailed);
      _abortProtocol(e.message, Http3ErrorCode.qpackDecompressionFailed);
      throw Http3Exception(e.message,
          errorCode: Http3ErrorCode.qpackDecompressionFailed);
    } on Http3Exception catch (e) {
      final code = e.errorCode ?? Http3ErrorCode.messageError;
      stream.cancel(code);
      if (code == Http3ErrorCode.frameUnexpected ||
          code == Http3ErrorCode.frameError ||
          code == Http3ErrorCode.settingsError ||
          code == Http3ErrorCode.idError ||
          code == Http3ErrorCode.excessiveLoad) {
        _abortProtocol(e.message, code);
      }
      rethrow;
    }

    if (finalStatus == null) {
      stream.cancel(Http3ErrorCode.requestIncomplete);
      final error = const Http3Exception('Response ended without HEADERS',
          errorCode: Http3ErrorCode.messageError);
      _abortProtocol(error.message, error.errorCode!);
      throw error;
    }
    return Http3Response(
      statusCode: finalStatus,
      headers: finalHeaders,
      body: body.toBytes(),
      trailers: trailers,
      informational: informational,
      streamId: stream.id,
      serverSettings: _serverSettings,
      alpnProtocol: connection.negotiatedProtocol,
    );
  }

  Future<Http3Response> get(
    Uri uri, {
    List<Http3Header> headers = const <Http3Header>[],
  }) =>
      send(Http3Request.get(uri, headers: headers));

  Future<Http3Response> post(
    Uri uri, {
    List<Http3Header> headers = const <Http3Header>[],
    List<int>? body,
    String? contentType,
  }) =>
      send(Http3Request.post(
        uri,
        headers: headers,
        body: body,
        contentType: contentType,
      ));

  /// Closes the HTTP/3 client and underlying QUIC connection/transport.
  Future<void> close() async {
    if (_closed && connection.isClosed) return;
    _closed = true;
    if (_waitingForSettings && !_serverSettingsCompleter.isCompleted) {
      _serverSettingsCompleter.completeError(
          const Http3Exception('HTTP/3 client closed before SETTINGS'));
    }
    await _incomingSubscription?.cancel();
    _incomingSubscription = null;
    try {
      await connection.close(
        errorCode: Http3ErrorCode.noError,
        reason: 'client shutdown',
        applicationClose: true,
      );
    } catch (_) {}
  }
}

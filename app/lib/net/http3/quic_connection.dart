// QUIC v1 connection layer (RFC 9000) over an injectable datagram transport.
//
// What is real here:
//  - Initial packet exchange: client CRYPTO(ClientHello bytes) in a padded
//    Initial packet, server Initial CRYPTO response, Initial key derivation
//    from the client's original Destination Connection ID
//  - 1-RTT packet protection (AES-128-GCM / ChaCha20-Poly1305), header
//    protection removal/application, packet number encoding/decoding
//  - bidirectional/unidirectional stream IDs, STREAM frame chunking and
//    out-of-order reassembly, FIN handling, flow-control accounting
//  - ACK generation (immediate acknowledgement of ack-eliciting packets) and
//    ACK processing with a simple NewReno-like congestion controller
//  - connection close (transport/application CONNECTION_CLOSE)
//  - real UDP transport via RawDatagramSocket, plus an in-memory loopback pair
//
// What is pluggable / limited:
//  - TLS 1.3 handshake cryptography is abstracted behind
//    QuicHandshakeProvider / QuicHandshakeSession. The default provider is
//    [UnsupportedQuicHandshakeProvider], which throws a clear
//    [QuicHandshakeUnsupportedException]. Supplying a provider (real platform
//    TLS integration or test fake) yields 1-RTT application traffic secrets.
//  - Handshake-level QUIC packets after the Initial flight require handshake
//    traffic keys from the TLS provider; this implementation only takes
//    application secrets and sends/receives CRYPTO in Initial packets during
//    the handshake abstraction phase.
//  - No connection migration/path validation, 0-RTT, PMTU discovery or
//    coalesced long packets. Packet loss detection/PTO retransmission for
//    CRYPTO/STREAM frames and RFC 9001 1-RTT key updates are implemented.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'quic_packet.dart';

export 'quic_packet.dart';

// ---------------------------------------------------------------------------
// Datagram transports
// ---------------------------------------------------------------------------

/// One received UDP datagram with its source address/port.
class QuicDatagram {
  final Uint8List data;
  final InternetAddress address;
  final int port;

  const QuicDatagram(this.data, this.address, this.port);
}

/// Abstract datagram transport used by [QuicConnection] (injectable in tests).
abstract class QuicDatagramTransport {
  /// Incoming datagrams from peers.
  Stream<QuicDatagram> get incoming;

  /// Sends [datagram] to the default peer or to [address]/[port].
  Future<void> send(List<int> datagram, {InternetAddress? address, int? port});

  Future<void> close();
}

/// Real UDP transport backed by [RawDatagramSocket].
class UdpQuicTransport implements QuicDatagramTransport {
  final RawDatagramSocket _socket;
  final InternetAddress? _remoteAddress;
  final int? _remotePort;
  final StreamController<QuicDatagram> _controller =
      StreamController<QuicDatagram>();
  StreamSubscription<RawSocketEvent>? _subscription;
  bool _closed = false;

  UdpQuicTransport._(this._socket, this._remoteAddress, this._remotePort) {
    _subscription = _socket.listen(
      (event) {
        if (event == RawSocketEvent.read) {
          Datagram? datagram;
          while ((datagram = _socket.receive()) != null) {
            if (!_controller.isClosed) {
              _controller.add(QuicDatagram(
                Uint8List.fromList(datagram!.data),
                datagram.address,
                datagram.port,
              ));
            }
          }
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_controller.isClosed) {
          _controller.addError(error, stack);
        }
      },
      onDone: () {
        if (!_controller.isClosed) {
          _controller.close();
        }
      },
    );
  }

  /// Resolves [host], binds an ephemeral local UDP socket and targets
  /// [host]:[port].
  static Future<UdpQuicTransport> connect(String host, int port) async {
    final addresses = await InternetAddress.lookup(host);
    if (addresses.isEmpty) {
      throw QuicException('Unable to resolve host "$host"');
    }
    final remote = addresses.firstWhere(
      (a) => a.type == InternetAddressType.IPv4,
      orElse: () => addresses.first,
    );
    final bindAddress = remote.type == InternetAddressType.IPv6
        ? InternetAddress.anyIPv6
        : InternetAddress.anyIPv4;
    final socket = await RawDatagramSocket.bind(bindAddress, 0);
    return UdpQuicTransport._(socket, remote, port);
  }

  /// Binds a local UDP socket for a server (used by loopback test servers).
  static Future<UdpQuicTransport> bind({
    InternetAddress? address,
    int port = 0,
  }) async {
    final socket = await RawDatagramSocket.bind(
        address ?? InternetAddress.loopbackIPv4, port);
    return UdpQuicTransport._(socket, null, null);
  }

  int get boundPort => _socket.port;
  InternetAddress get boundAddress => _socket.address;

  @override
  Stream<QuicDatagram> get incoming => _controller.stream;

  @override
  Future<void> send(List<int> datagram, {InternetAddress? address, int? port}) async {
    if (_closed) {
      throw const QuicException('Transport is closed');
    }
    final targetAddress = address ?? _remoteAddress;
    final targetPort = port ?? _remotePort;
    if (targetAddress == null || targetPort == null) {
      throw const QuicException('No destination address for UDP send');
    }
    final sent = _socket.send(datagram, targetAddress, targetPort);
    if (sent <= 0) {
      throw const QuicException('UDP send failed');
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _subscription?.cancel();
    _subscription = null;
    _socket.close();
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

/// In-memory datagram transport pair for deterministic tests and local pipes.
class LoopbackQuicTransport implements QuicDatagramTransport {
  final int port;
  final InternetAddress _address = InternetAddress.loopbackIPv4;
  final StreamController<QuicDatagram> _controller =
      StreamController<QuicDatagram>();
  LoopbackQuicTransport? _peer;
  bool _closed = false;

  LoopbackQuicTransport._(this.port);

  static (LoopbackQuicTransport, LoopbackQuicTransport) pair() {
    final client = LoopbackQuicTransport._(40001);
    final server = LoopbackQuicTransport._(40002);
    client._peer = server;
    server._peer = client;
    return (client, server);
  }

  @override
  Stream<QuicDatagram> get incoming => _controller.stream;

  @override
  Future<void> send(List<int> datagram, {InternetAddress? address, int? port}) async {
    final peer = _peer;
    if (_closed || peer == null || peer._closed) {
      throw const QuicException('Loopback transport peer is closed');
    }
    peer._controller.add(QuicDatagram(
      Uint8List.fromList(datagram),
      _address,
      this.port,
    ));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

// ---------------------------------------------------------------------------
// TLS 1.3 handshake plug-in abstraction
// ---------------------------------------------------------------------------

/// Honest error when no TLS 1.3 QUIC handshake provider is available.
class QuicHandshakeUnsupportedException extends QuicException {
  const QuicHandshakeUnsupportedException([
    super.message =
        'HTTP/3 requires a QUIC TLS 1.3 handshake provider, but this pure-Dart '
            'build does not ship a TLS 1.3 implementation. Supply a '
            'QuicHandshakeProvider (e.g. a platform TLS/FFI bridge or a test '
            'fake) to complete real HTTP/3 connections.',
  ]);
}

/// Application traffic secrets produced by a TLS 1.3 handshake (RFC 9001).
class QuicTrafficSecrets {
  final Uint8List clientApplicationSecret;
  final Uint8List serverApplicationSecret;
  final QuicCipherSuite cipherSuite;

  QuicTrafficSecrets({
    required List<int> clientApplicationSecret,
    required List<int> serverApplicationSecret,
    required this.cipherSuite,
  })  : clientApplicationSecret =
            Uint8List.fromList(clientApplicationSecret),
        serverApplicationSecret =
            Uint8List.fromList(serverApplicationSecret) {
    if (this.clientApplicationSecret.length != 32 ||
        this.serverApplicationSecret.length != 32) {
      throw ArgumentError('QUIC traffic secrets must be 32 bytes');
    }
  }
}

/// Handshake-level traffic secrets produced by a TLS 1.3 handshake (RFC 9001
/// Section 5.1). Implementations that expose these enable QUIC Handshake
/// packet protection between Initial (ServerHello) and 1-RTT (application).
class QuicHandshakeTrafficKeys {
  final Uint8List clientHandshakeSecret;
  final Uint8List serverHandshakeSecret;
  final QuicCipherSuite cipherSuite;

  QuicHandshakeTrafficKeys({
    required List<int> clientHandshakeSecret,
    required List<int> serverHandshakeSecret,
    required this.cipherSuite,
  })  : clientHandshakeSecret = Uint8List.fromList(clientHandshakeSecret),
        serverHandshakeSecret = Uint8List.fromList(serverHandshakeSecret) {
    if (this.clientHandshakeSecret.length != 32 ||
        this.serverHandshakeSecret.length != 32) {
      throw ArgumentError('QUIC handshake traffic secrets must be 32 bytes');
    }
  }
}

/// Result of a completed QUIC handshake, including application secrets and
/// peer transport-parameter limits.
class QuicHandshakeResult {
  final String alpnProtocol;
  final QuicTrafficSecrets trafficSecrets;
  final int peerMaxData;
  final int peerMaxStreamData;
  final int peerMaxStreamsBidi;
  final int peerMaxStreamsUni;

  const QuicHandshakeResult({
    required this.alpnProtocol,
    required this.trafficSecrets,
    this.peerMaxData = 1024 * 1024,
    this.peerMaxStreamData = 256 * 1024,
    this.peerMaxStreamsBidi = 100,
    this.peerMaxStreamsUni = 100,
  });
}

/// Context passed to a handshake provider when opening a connection.
class QuicHandshakeContext {
  final String host;
  final int port;
  final String serverName;
  final List<String> alpnProtocols;
  final Uint8List destinationConnectionId;
  final Uint8List localConnectionId;

  const QuicHandshakeContext({
    required this.host,
    required this.port,
    required this.serverName,
    required this.alpnProtocols,
    required this.destinationConnectionId,
    required this.localConnectionId,
  });
}

/// Outbound/inbound TLS handshake byte channel (CRYPTO frames). The provider
/// emits outbound bytes (ClientHello, etc.), receives inbound server bytes
/// through [addInbound], and completes [result] with traffic secrets.
abstract class QuicHandshakeSession {
  Stream<Uint8List> get outbound;
  void addInbound(Uint8List data);
  Future<QuicHandshakeResult> get result;
  Future<void> close();

  /// Optional handshake-level traffic secrets exposed synchronously as soon
  /// as ServerHello has been processed. Returning non-null allows the QUIC
  /// connection to decrypt/send Handshake packets carrying the encrypted
  /// server flight and client Finished. Legacy/fake providers can leave this
  /// null to keep carrying all CRYPTO data in Initial packets.
  QuicHandshakeTrafficKeys? get handshakeTrafficKeys => null;
}

/// Pluggable TLS 1.3 handshake implementation.
abstract class QuicHandshakeProvider {
  Future<QuicHandshakeSession> start(QuicHandshakeContext context);
}

/// Default provider: reports clearly that TLS 1.3 handshake crypto is not
/// bundled in this pure-Dart implementation.
class UnsupportedQuicHandshakeProvider implements QuicHandshakeProvider {
  const UnsupportedQuicHandshakeProvider();

  @override
  Future<QuicHandshakeSession> start(QuicHandshakeContext context) {
    throw const QuicHandshakeUnsupportedException();
  }
}

// ---------------------------------------------------------------------------
// Connection configuration and congestion control
// ---------------------------------------------------------------------------

/// QUIC connection configuration.
class QuicTransportConfig {
  final int maxDatagramPayload;
  final int initialMaxData;
  final int initialMaxStreamData;
  final int initialMaxStreamsBidi;
  final int initialMaxStreamsUni;
  final int maxBufferedStreamBytes;
  final Duration handshakeTimeout;
  final Duration requestTimeout;

  /// Base Probe Timeout delay used for packet-loss retransmission. Doubles on
  /// each consecutive PTO up to [maxPtoDelay] and resets on ACK progress.
  final Duration ptoBaseDelay;

  /// Upper bound for the exponential PTO backoff.
  final Duration maxPtoDelay;

  const QuicTransportConfig({
    this.maxDatagramPayload = 1100,
    this.initialMaxData = 1024 * 1024,
    this.initialMaxStreamData = 256 * 1024,
    this.initialMaxStreamsBidi = 100,
    this.initialMaxStreamsUni = 100,
    this.maxBufferedStreamBytes = 16 * 1024 * 1024,
    this.handshakeTimeout = const Duration(seconds: 10),
    this.requestTimeout = const Duration(seconds: 15),
    this.ptoBaseDelay = const Duration(milliseconds: 200),
    this.maxPtoDelay = const Duration(seconds: 2),
  });
}

/// Raised when the congestion window has no room for an ack-eliciting packet.
class QuicCongestionException extends QuicException {
  const QuicCongestionException(super.message);
}

/// Raised when stream or connection-level flow control would be exceeded.
class QuicFlowControlException extends QuicException {
  const QuicFlowControlException(super.message,
      {super.errorCode = QuicTransportError.flowControlError});
}

/// Raised when a peer opens more streams than advertised.
class QuicStreamLimitException extends QuicException {
  const QuicStreamLimitException(super.message,
      {super.errorCode = QuicTransportError.streamLimitError});
}

/// Raised when a peer does not support QUIC v1.
class QuicVersionNegotiationException extends QuicException {
  final List<int> supportedVersions;
  const QuicVersionNegotiationException(this.supportedVersions)
      : super('Peer does not support QUIC v1');
}

/// Raised when the handshake does not complete within the configured timeout.
class QuicHandshakeTimeoutException extends QuicException {
  const QuicHandshakeTimeoutException(super.message);
}

/// Raised when the peer sends CONNECTION_CLOSE or the connection is closed.
class QuicConnectionClosedException extends QuicException {
  final String reason;
  final bool applicationClose;
  const QuicConnectionClosedException({
    required int errorCode,
    this.reason = '',
    this.applicationClose = false,
  }) : super('Connection closed: $reason', errorCode: errorCode);
}

/// Raised when a stream is RESET_STREAM'd by the peer.
class QuicStreamResetException extends QuicException {
  final int streamId;
  final String reason;
  const QuicStreamResetException({
    required this.streamId,
    required int errorCode,
    this.reason = '',
  }) : super('Stream $streamId reset: $reason', errorCode: errorCode);
}

/// Simple NewReno-like congestion controller (basic slow start / congestion
/// avoidance and loss response). No pacing, recovery periods or RTT sampling.
class QuicCongestionController {
  final int maxDatagramSize;
  int congestionWindow;
  int slowStartThreshold;
  int bytesInFlight = 0;

  QuicCongestionController({
    this.maxDatagramSize = 1200,
    int? initialWindow,
    int? initialSlowStartThreshold,
  })  : congestionWindow = initialWindow ?? 10 * maxDatagramSize,
        slowStartThreshold = initialSlowStartThreshold ?? (1 << 30);

  bool canSend(int bytes) =>
      bytesInFlight == 0 || bytesInFlight + bytes <= congestionWindow;

  void onPacketSent(int bytes) {
    bytesInFlight += bytes;
  }

  void onPacketAcked(int bytes) {
    bytesInFlight = math.max(0, bytesInFlight - bytes);
    if (congestionWindow < slowStartThreshold) {
      congestionWindow += bytes;
    } else {
      final increment = math.max(1, (maxDatagramSize * bytes) ~/ congestionWindow);
      congestionWindow += increment;
    }
  }

  void onPacketLost(int bytes) {
    bytesInFlight = math.max(0, bytesInFlight - bytes);
    slowStartThreshold =
        math.max(congestionWindow ~/ 2, 2 * maxDatagramSize);
    congestionWindow = slowStartThreshold;
  }

  void onCongestionEvent() {
    slowStartThreshold =
        math.max(congestionWindow ~/ 2, 2 * maxDatagramSize);
    congestionWindow = slowStartThreshold;
  }
}

// ---------------------------------------------------------------------------
// Streams
// ---------------------------------------------------------------------------

/// A QUIC stream with send chunking, receive reassembly and flow control.
class QuicStream {
  final QuicConnection _connection;
  final int id;
  final bool initiatedByClient;
  final bool bidirectional;
  final int maxBufferedBytes;

  int sendOffset = 0;
  int maxSendData;
  int _finSentOffset = -1;
  bool _resetSent = false;
  bool _resetReceived = false;
  int? _resetErrorCode;

  // Receive state.
  int _recvNext = 0;
  int? _finOffset;
  final List<MapEntry<int, Uint8List>> _pending = <MapEntry<int, Uint8List>>[];
  final List<Uint8List> _allChunks = <Uint8List>[];
  int _allBytesLength = 0;
  int _localConsumed = 0;
  int _localMaxStreamDataAdvertised;

  final List<Uint8List> _backlog = <Uint8List>[];
  StreamController<Uint8List>? _dataController;
  bool _closedForData = false;
  bool _streamCancelled = false;

  final Completer<void> _done = Completer<void>();
  bool _finDelivered = false;
  Object? _failureError;

  QuicStream._(
    this._connection, {
    required this.id,
    required this.initiatedByClient,
    required this.bidirectional,
    required this.maxSendData,
    required this.maxBufferedBytes,
    required int localMaxStreamData,
  }) : _localMaxStreamDataAdvertised = localMaxStreamData;

  /// True if this endpoint may send on the stream.
  bool get canSend => initiatedByClient || bidirectional;

  /// Future that completes when the stream is finished (FIN, reset, or the
  /// connection closes with an error).
  Future<void> get done => _done.future;

  bool get isDone => _finDelivered || _done.isCompleted;
  bool get finReceived => _finOffset != null;
  int get receivedBytes => _recvNext;

  /// Incremental received data. Data arriving before a listener subscribes is
  /// buffered and replayed on listen, so no chunks are lost between stream
  /// creation and handler attachment.
  Stream<Uint8List> get incoming {
    if (_dataController == null) {
      late StreamController<Uint8List> controller;
      controller = StreamController<Uint8List>(
        onListen: () {
          if (_backlog.isNotEmpty) {
            final pending = List<Uint8List>.from(_backlog);
            _backlog.clear();
            for (final chunk in pending) {
              controller.add(chunk);
            }
          }
          if (_closedForData && !controller.isClosed) {
            controller.close();
          }
        },
        onCancel: () {
          _streamCancelled = true;
        },
      );
      _dataController = controller;
    }
    return _dataController!.stream;
  }

  /// Waits for stream completion and returns all received bytes.
  Future<Uint8List> readAll({Duration? timeout}) async {
    if (timeout != null) {
      await _done.future.timeout(timeout, onTimeout: () {
        throw TimeoutException('Timed out reading QUIC stream $id', timeout);
      });
    } else {
      await _done.future;
    }
    if (_resetReceived) {
      throw QuicStreamResetException(
        streamId: id,
        errorCode: _resetErrorCode ?? 0,
        reason: 'peer reset stream',
      );
    }
    if (_failureError != null) {
      throw _failureError!;
    }
    var total = 0;
    for (final c in _allChunks) {
      total += c.length;
    }
    final out = Uint8List(total);
    var offset = 0;
    for (final c in _allChunks) {
      out.setRange(offset, offset + c.length, c);
      offset += c.length;
    }
    return out;
  }

  /// Sends [data] on this stream, optionally marking FIN.
  void send(List<int> data, {bool fin = false}) {
    _connection._sendStreamData(this, data, fin: fin);
  }

  /// Sends FIN with no data.
  void finish() => send(const <int>[], fin: true);

  /// Resets this stream sending RESET_STREAM (peer send side is stopped).
  void reset(int errorCode) {
    _connection._sendResetStream(this, errorCode);
  }

  /// Asks the peer to stop sending (STOP_SENDING).
  void requestStopSending(int errorCode) {
    _connection._sendStopSending(this, errorCode);
  }

  /// Cancels both directions (STOP_SENDING + RESET_STREAM).
  void cancel(int errorCode) {
    _connection._sendStopSending(this, errorCode);
    _connection._sendResetStream(this, errorCode);
  }

  void _onData(int offset, Uint8List data, bool fin) {
    if (_done.isCompleted) return;
    if (_resetReceived) {
      throw QuicProtocolException('STREAM frame after RESET_STREAM on stream $id',
          errorCode: QuicTransportError.streamStateError);
    }
    if (offset > QuicVarInt.max - data.length) {
      throw const QuicProtocolException('STREAM offset overflow');
    }
    final end = offset + data.length;
    if (_finOffset != null) {
      if (end > _finOffset!) {
        throw QuicProtocolException(
            'STREAM data exceeds known final size on stream $id',
            errorCode: QuicTransportError.finalSizeError);
      }
    }
    if (fin) {
      if (_finOffset != null && _finOffset != end) {
        throw QuicProtocolException('Conflicting FIN offsets on stream $id',
            errorCode: QuicTransportError.finalSizeError);
      }
      _finOffset = end;
    }
    var start = offset;
    var bytes = data;
    if (start < _recvNext) {
      final skip = _recvNext - start;
      if (skip >= bytes.length) {
        bytes = Uint8List(0);
        start = _recvNext;
      } else {
        bytes = Uint8List.sublistView(bytes, skip);
        start = _recvNext;
      }
    }
    if (bytes.isNotEmpty) {
      _pending.add(MapEntry<int, Uint8List>(start, Uint8List.fromList(bytes)));
      _pending.sort((a, b) => a.key.compareTo(b.key));
    }
    _drain();
  }

  void _drain() {
    while (_pending.isNotEmpty) {
      final first = _pending.first;
      if (first.key > _recvNext) break;
      var chunk = first.value;
      _pending.removeAt(0);
      if (first.key < _recvNext) {
        final skip = _recvNext - first.key;
        if (skip >= chunk.length) continue;
        chunk = Uint8List.sublistView(chunk, skip);
      }
      _recvNext += chunk.length;
      if (_finOffset != null && _recvNext > _finOffset!) {
        throw QuicProtocolException('STREAM data beyond final size',
            errorCode: QuicTransportError.finalSizeError);
      }
      _emit(chunk);
    }
    if (_finOffset != null && _recvNext == _finOffset && !_finDelivered) {
      _finish();
    }
  }

  void _emit(Uint8List chunk) {
    _allBytesLength += chunk.length;
    if (_allBytesLength > maxBufferedBytes) {
      throw QuicProtocolException(
          'Stream $id exceeded buffered byte limit $maxBufferedBytes',
          errorCode: QuicTransportError.flowControlError);
    }
    _allChunks.add(Uint8List.fromList(chunk));
    _localConsumed += chunk.length;
    final controller = _dataController;
    if (controller != null && !controller.isClosed && !_streamCancelled) {
      controller.add(Uint8List.fromList(chunk));
    } else if (controller == null) {
      _backlog.add(Uint8List.fromList(chunk));
    }
    if (_localConsumed * 2 >= _localMaxStreamDataAdvertised &&
        _localMaxStreamDataAdvertised <
            _connection.config.initialMaxStreamData +
                _connection.config.initialMaxStreamData * 1024) {
      final newMax = _localConsumed + _connection.config.initialMaxStreamData;
      _localMaxStreamDataAdvertised = newMax;
      _connection._sendMaxStreamData(id, newMax);
    }
    _connection._onStreamDataConsumed(chunk.length);
  }

  void _finish() {
    if (_finDelivered) return;
    _finDelivered = true;
    final controller = _dataController;
    if (controller != null && !controller.isClosed) {
      _closedForData = true;
      controller.close();
    } else {
      _closedForData = true;
    }
    if (!_done.isCompleted) _done.complete();
  }

  void _onReset(int errorCode) {
    _resetReceived = true;
    _resetErrorCode = errorCode;
    _closedForData = true;
    final controller = _dataController;
    if (controller != null && !controller.isClosed) {
      controller.close();
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  void _onStopSending(int errorCode) {
    if (canSend && !_resetSent) {
      _resetSent = true;
      _connection._sendResetStream(this, errorCode);
    }
  }

  void _fail(Object error) {
    _failureError = error;
    _closedForData = true;
    final controller = _dataController;
    if (controller != null && !controller.isClosed) {
      controller.close();
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

// ---------------------------------------------------------------------------
// Connection
// ---------------------------------------------------------------------------

class _SentPacket {
  final int size;
  final bool ackEliciting;
  final DateTime sentAt;
  final List<QuicFrame> frames;
  _SentPacket(
    this.size,
    this.ackEliciting,
    this.sentAt, [
    this.frames = const <QuicFrame>[],
  ]);
}

class _CryptoChunk {
  final int offset;
  final Uint8List data;
  _CryptoChunk(this.offset, this.data);
}

/// Reassembles contiguous CRYPTO frame bytes for one packet-number space.
class _CryptoReassembler {
  int nextOffset = 0;
  final List<MapEntry<int, Uint8List>> _pending =
      <MapEntry<int, Uint8List>>[];

  Uint8List add(int offset, Uint8List data) {
    if (data.isEmpty) return Uint8List(0);
    var start = offset;
    var chunk = data;
    if (start < nextOffset) {
      final skip = nextOffset - start;
      if (skip >= chunk.length) return Uint8List(0);
      chunk = Uint8List.sublistView(chunk, skip);
      start = nextOffset;
    }
    _pending.add(MapEntry<int, Uint8List>(start, Uint8List.fromList(chunk)));
    _pending.sort((a, b) => a.key.compareTo(b.key));
    final builder = BytesBuilder(copy: false);
    while (_pending.isNotEmpty) {
      final entry = _pending.first;
      if (entry.key > nextOffset) break;
      _pending.removeAt(0);
      var bytes = entry.value;
      if (entry.key < nextOffset) {
        final skip = nextOffset - entry.key;
        if (skip >= bytes.length) continue;
        bytes = Uint8List.sublistView(bytes, skip);
      }
      builder.add(bytes);
      nextOffset += bytes.length;
    }
    return builder.toBytes();
  }
}

/// QUIC v1 connection with streams, ACK/congestion and pluggable TLS handshake.
class QuicConnection {
  final String host;
  final int port;
  final String serverName;
  final QuicDatagramTransport transport;
  final QuicHandshakeProvider handshakeProvider;
  final QuicTransportConfig config;

  final QuicConnectionId localConnectionId;
  QuicConnectionId remoteConnectionId;
  final QuicConnectionId originalDestinationConnectionId;
  Uint8List retryToken = Uint8List(0);

  late QuicInitialSecrets initialSecrets;
  QuicPacketProtection? clientHandshakeProtection;
  QuicPacketProtection? serverHandshakeProtection;
  QuicPacketProtection? clientApplicationProtection;
  QuicPacketProtection? serverApplicationProtection;
  QuicHandshakeResult? handshakeResult;
  String? alpnProtocol;

  final QuicCongestionController congestion;

  StreamSubscription<QuicDatagram>? _datagramSubscription;
  StreamSubscription<Uint8List>? _outboundSubscription;
  QuicHandshakeSession? _handshakeSession;

  final Map<int, QuicStream> _streams = <int, QuicStream>{};
  final StreamController<QuicStream> _incomingStreamsController =
      StreamController<QuicStream>.broadcast();
  int _nextLocalBidiId = 0;
  int _nextLocalUniId = 2;
  int _nextPeerBidiOpened = 0;
  int _nextPeerUniOpened = 0;

  int remoteMaxData = 1024 * 1024;
  int remoteMaxStreamData = 256 * 1024;
  int remoteMaxStreamsBidi = 100;
  int remoteMaxStreamsUni = 100;
  int _remoteDataSent = 0;
  int _localDataConsumed = 0;
  int _localMaxDataAdvertised = 1024 * 1024;

  final Map<QuicPacketKind, int> _sendPacketNumber = <QuicPacketKind, int>{
    QuicPacketKind.initial: 0,
    QuicPacketKind.handshake: 0,
    QuicPacketKind.oneRtt: 0,
  };
  final Map<QuicPacketKind, int> _highestSent = <QuicPacketKind, int>{
    QuicPacketKind.initial: -1,
    QuicPacketKind.handshake: -1,
    QuicPacketKind.oneRtt: -1,
  };
  final Map<QuicPacketKind, int> _largestReceived = <QuicPacketKind, int>{
    QuicPacketKind.initial: -1,
    QuicPacketKind.handshake: -1,
    QuicPacketKind.oneRtt: -1,
  };
  final Map<QuicPacketKind, Set<int>> _receivedPackets =
      <QuicPacketKind, Set<int>>{
    QuicPacketKind.initial: <int>{},
    QuicPacketKind.handshake: <int>{},
    QuicPacketKind.oneRtt: <int>{},
  };
  final Map<QuicPacketKind, Set<int>> _ackPending = <QuicPacketKind, Set<int>>{
    QuicPacketKind.initial: <int>{},
    QuicPacketKind.handshake: <int>{},
    QuicPacketKind.oneRtt: <int>{},
  };
  final Map<QuicPacketKind, Map<int, _SentPacket>> _sentPackets =
      <QuicPacketKind, Map<int, _SentPacket>>{
    QuicPacketKind.initial: <int, _SentPacket>{},
    QuicPacketKind.handshake: <int, _SentPacket>{},
    QuicPacketKind.oneRtt: <int, _SentPacket>{},
  };
  final Map<int, int> _pendingMaxStreamData = <int, int>{};

  final List<_CryptoChunk> _sentCryptoChunks = <_CryptoChunk>[];
  int _cryptoSendOffset = 0;
  int _handshakeCryptoSendOffset = 0;
  final List<Uint8List> _pendingShortDatagrams = <Uint8List>[];
  final List<Uint8List> _pendingHandshakeDatagrams = <Uint8List>[];
  final Map<QuicPacketKind, _CryptoReassembler> _cryptoReassemblers =
      <QuicPacketKind, _CryptoReassembler>{
    QuicPacketKind.initial: _CryptoReassembler(),
    QuicPacketKind.handshake: _CryptoReassembler(),
  };

  final Completer<QuicHandshakeResult> _connected =
      Completer<QuicHandshakeResult>();
  final Completer<void> _closed = Completer<void>();
  bool _closedByUser = false;
  bool _closedSent = false;
  bool _shuttingDown = false;
  Object? closeError;
  int? closeErrorCode;
  bool _handshakeInstalled = false;

  // Application traffic secrets / key phase state (RFC 9001 Section 6).
  Uint8List? _clientAppSecret;
  Uint8List? _serverAppSecret;
  QuicCipherSuite? _appCipherSuite;
  bool _localKeyPhase = false;
  bool _remoteKeyPhase = false;
  QuicPacketProtection? _previousServerAppProtection;
  bool? _previousServerKeyPhase;
  int _localKeyUpdateCount = 0;
  int _remoteKeyUpdateCount = 0;

  // Loss detection / PTO timer state.
  Timer? _ptoTimeout;
  int _ptoCount = 0;
  final DateTime Function() _clock;

  factory QuicConnection({
    required String host,
    required int port,
    String? serverName,
    required QuicDatagramTransport transport,
    QuicHandshakeProvider? handshakeProvider,
    QuicTransportConfig config = const QuicTransportConfig(),
    QuicConnectionId? localConnectionId,
    QuicConnectionId? destinationConnectionId,
    math.Random? random,
    DateTime Function()? clock,
  }) {
    final rng = random ?? math.Random.secure();
    final localId = localConnectionId ?? QuicConnectionId.random(rng, 8);
    final remoteId = destinationConnectionId ?? QuicConnectionId.random(rng, 8);
    return QuicConnection._(
      host: host,
      port: port,
      serverNameOverride: serverName,
      transport: transport,
      handshakeProvider:
          handshakeProvider ?? const UnsupportedQuicHandshakeProvider(),
      config: config,
      localConnectionId: localId,
      remoteConnectionId: remoteId,
      originalDestinationConnectionId: remoteId,
      clock: clock,
    );
  }

  QuicConnection._({
    required this.host,
    required this.port,
    String? serverNameOverride,
    required this.transport,
    required this.handshakeProvider,
    required this.config,
    required this.localConnectionId,
    required this.remoteConnectionId,
    required this.originalDestinationConnectionId,
    DateTime Function()? clock,
  })  : serverName = serverNameOverride ?? host,
        _clock = clock ?? DateTime.now,
        congestion = QuicCongestionController(
          maxDatagramSize: config.maxDatagramPayload,
        ) {
    initialSecrets = QuicInitialSecrets.derive(remoteConnectionId.bytes);
    remoteMaxData = config.initialMaxData;
    remoteMaxStreamData = config.initialMaxStreamData;
    remoteMaxStreamsBidi = config.initialMaxStreamsBidi;
    remoteMaxStreamsUni = config.initialMaxStreamsUni;
    _localMaxDataAdvertised = config.initialMaxData;
  }

  QuicHandshakeResult? get result => handshakeResult;
  bool get isConnected => handshakeResult != null;
  bool get isClosed => _closed.isCompleted;
  Future<void> get closed => _closed.future;
  String? get negotiatedProtocol => alpnProtocol;

  /// Incoming peer-initiated streams (server unidirectional/bidirectional).
  Stream<QuicStream> get incomingStreams => _incomingStreamsController.stream;

  Map<int, QuicStream> get streams => Map<int, QuicStream>.unmodifiable(_streams);

  /// Local key phase bit currently used for outgoing 1-RTT packets.
  bool get localKeyPhase => _localKeyPhase;

  /// Peer key phase bit currently used for incoming 1-RTT packets.
  bool get remoteKeyPhase => _remoteKeyPhase;

  /// Number of key updates initiated locally / observed from the peer.
  int get localKeyUpdateCount => _localKeyUpdateCount;
  int get remoteKeyUpdateCount => _remoteKeyUpdateCount;
  int get keyUpdateCount => _localKeyUpdateCount + _remoteKeyUpdateCount;

  /// Current PTO delay (exponential backoff) and consecutive PTO count.
  Duration get ptoDelay => _currentPtoDelay();
  int get ptoCount => _ptoCount;

  /// True while any ack-eliciting sent packet is still unacknowledged.
  bool get hasPendingRetransmissions {
    for (final sent in _sentPackets.values) {
      for (final packet in sent.values) {
        if (packet.ackEliciting) return true;
      }
    }
    return false;
  }

  /// Initiates a QUIC 1-RTT key update (RFC 9001 Section 6): derives the next
  /// application traffic secret with HKDF-Expand-Label("quic ku"), toggles the
  /// Key Phase bit, installs new packet protection keys and sends a PING in
  /// the new phase so the peer learns about the update.
  Future<void> initiateKeyUpdate() async {
    startKeyUpdate();
  }

  /// Synchronous variant of [initiateKeyUpdate].
  void startKeyUpdate() {
    if (isClosed) {
      throw const QuicException('Connection is closed');
    }
    if (!_handshakeInstalled ||
        _clientAppSecret == null ||
        _appCipherSuite == null ||
        clientApplicationProtection == null) {
      throw const QuicException('1-RTT keys are not installed yet');
    }
    final next = hkdfExpandLabel(
      _clientAppSecret!,
      'quic ku',
      const <int>[],
      32,
    );
    _clientAppSecret = next;
    _localKeyPhase = !_localKeyPhase;
    clientApplicationProtection =
        QuicPacketProtection.fromSecret(next, _appCipherSuite!);
    _localKeyUpdateCount++;
    // Key update is signalled by the Key Phase bit on a packet protected with
    // the new keys; send an ack-eliciting PING so the peer processes it.
    final ping = const QuicPingFrame();
    _sendProtectedShort(
      QuicFrameCodec.encode(ping),
      ackEliciting: true,
      frames: <QuicFrame>[ping],
    );
  }

  /// Runs one event-loop poll: retransmits CRYPTO/STREAM (and other
  /// ack-eliciting) frames whose PTO has expired. May be called manually by a
  /// host event loop/tests or from the internal PTO timer.
  void poll({DateTime? now}) {
    if (isClosed) return;
    final at = now ?? _clock();
    final delay = _currentPtoDelay();
    var retransmitted = false;
    for (final space in <QuicPacketKind>[
      QuicPacketKind.initial,
      QuicPacketKind.handshake,
      QuicPacketKind.oneRtt,
    ]) {
      final sent = _sentPackets[space]!;
      if (sent.isEmpty) continue;
      final entries = sent.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final expired = <MapEntry<int, _SentPacket>>[];
      for (final entry in entries) {
        if (!entry.value.ackEliciting) continue;
        if (!at.isBefore(entry.value.sentAt.add(delay))) {
          expired.add(entry);
        }
      }
      if (expired.isEmpty) continue;
      final framesToSend = <QuicFrame>[];
      for (final entry in expired) {
        sent.remove(entry.key);
        congestion.onPacketLost(entry.value.size);
        framesToSend.addAll(entry.value.frames);
      }
      if (framesToSend.isEmpty) {
        framesToSend.add(const QuicPingFrame());
      }
      _resendFrames(space, framesToSend);
      retransmitted = true;
    }
    if (retransmitted) {
      _ptoCount++;
    }
    _armPtoTimer();
  }

  void _cancelPtoTimer() {
    _ptoTimeout?.cancel();
    _ptoTimeout = null;
  }

  Duration _currentPtoDelay() {
    final base = config.ptoBaseDelay;
    final shift = math.min(_ptoCount, 6);
    final scaled = base * (1 << shift);
    return scaled > config.maxPtoDelay ? config.maxPtoDelay : scaled;
  }

  DateTime? _oldestUnackedSentAt() {
    DateTime? oldest;
    for (final sent in _sentPackets.values) {
      for (final packet in sent.values) {
        if (!packet.ackEliciting) continue;
        if (oldest == null || packet.sentAt.isBefore(oldest)) {
          oldest = packet.sentAt;
        }
      }
    }
    return oldest;
  }

  void _armPtoTimer() {
    if (isClosed) return;
    _cancelPtoTimer();
    final oldest = _oldestUnackedSentAt();
    if (oldest == null) return;
    final due = oldest.add(_currentPtoDelay());
    final now = _clock();
    var wait = due.difference(now);
    if (wait.isNegative) wait = Duration.zero;
    _ptoTimeout = Timer(wait, () {
      _ptoTimeout = null;
      poll();
    });
  }

  void _resendFrames(QuicPacketKind space, List<QuicFrame> frames) {
    if (isClosed) return;
    for (final frame in frames) {
      try {
        final plaintext = QuicFrameCodec.encode(frame);
        final frameList = <QuicFrame>[frame];
        switch (space) {
          case QuicPacketKind.initial:
            _sendProtectedLong(
              QuicLongPacketType.initial,
              plaintext,
              ackEliciting: true,
              minDatagramLength: 1200,
              frames: frameList,
            );
            break;
          case QuicPacketKind.handshake:
            if (clientHandshakeProtection == null) continue;
            _sendProtectedLong(
              QuicLongPacketType.handshake,
              plaintext,
              ackEliciting: true,
              frames: frameList,
            );
            break;
          case QuicPacketKind.oneRtt:
            if (clientApplicationProtection == null) continue;
            _sendProtectedShort(
              plaintext,
              ackEliciting: true,
              frames: frameList,
            );
            break;
          case QuicPacketKind.zeroRtt:
            break;
        }
      } catch (_) {
        // Keys for this encryption level may have been discarded; a higher
        // level or the request timeout handles recovery.
      }
    }
  }

  /// Starts the handshake and packet processing. Throws
  /// [QuicHandshakeUnsupportedException] when no handshake provider is
  /// available.
  Future<QuicHandshakeResult> connect() async {
    if (isClosed) {
      throw QuicException('Connection already closed');
    }
    _datagramSubscription = transport.incoming.listen(
      _onDatagram,
      onError: (Object error, StackTrace stack) {
        _fail(error);
      },
      onDone: () {
        if (!isClosed) {
          _fail(const QuicException('Datagram transport closed'));
        }
      },
    );
    final QuicHandshakeSession session;
    try {
      session = await handshakeProvider.start(QuicHandshakeContext(
        host: host,
        port: port,
        serverName: serverName,
        alpnProtocols: const <String>['h3'],
        destinationConnectionId: remoteConnectionId.bytes,
        localConnectionId: localConnectionId.bytes,
      ));
    } catch (e) {
      _fail(e);
      rethrow;
    }
    _handshakeSession = session;
    _outboundSubscription = session.outbound.listen(
      (data) => _sendCryptoData(data),
      onError: (Object error, StackTrace stack) => _fail(error),
    );
    session.result.then(
      (value) => _installHandshakeResult(value),
      onError: (Object error, StackTrace stack) => _fail(error),
    );
    return _connected.future.timeout(
      config.handshakeTimeout,
      onTimeout: () {
        final error = QuicHandshakeTimeoutException(
            'QUIC handshake timed out after ${config.handshakeTimeout}');
        _fail(error);
        throw error;
      },
    );
  }

  /// Opens a client-initiated bidirectional stream (IDs 0, 4, 8, ...).
  QuicStream openBidirectionalStream() {
    _ensureOpenForStreams();
    final active = _streams.values
        .where((s) => s.initiatedByClient && s.bidirectional)
        .length;
    if (active >= remoteMaxStreamsBidi) {
      throw const QuicStreamLimitException('Peer bidirectional stream limit reached');
    }
    final id = _nextLocalBidiId;
    _nextLocalBidiId += 4;
    final stream = QuicStream._(
      this,
      id: id,
      initiatedByClient: true,
      bidirectional: true,
      maxSendData: remoteMaxStreamData,
      maxBufferedBytes: config.maxBufferedStreamBytes,
      localMaxStreamData: config.initialMaxStreamData,
    );
    _streams[id] = stream;
    return stream;
  }

  /// Opens a client-initiated unidirectional stream (IDs 2, 6, 10, ...).
  QuicStream openUnidirectionalStream() {
    _ensureOpenForStreams();
    final active = _streams.values
        .where((s) => s.initiatedByClient && !s.bidirectional)
        .length;
    if (active >= remoteMaxStreamsUni) {
      throw const QuicStreamLimitException('Peer unidirectional stream limit reached');
    }
    final id = _nextLocalUniId;
    _nextLocalUniId += 4;
    final stream = QuicStream._(
      this,
      id: id,
      initiatedByClient: true,
      bidirectional: false,
      maxSendData: remoteMaxStreamData,
      maxBufferedBytes: config.maxBufferedStreamBytes,
      localMaxStreamData: config.initialMaxStreamData,
    );
    _streams[id] = stream;
    return stream;
  }

  void _ensureOpenForStreams() {
    if (isClosed) throw const QuicException('Connection is closed');
    if (!_handshakeInstalled) {
      throw const QuicException('QUIC handshake is not complete');
    }
  }

  /// Sends a CONNECTION_CLOSE (application close once connected) and closes
  /// the transport.
  Future<void> close({
    int errorCode = 0,
    String reason = '',
    bool applicationClose = true,
  }) async {
    if (isClosed) return;
    _closedByUser = true;
    if (!_closedSent && clientApplicationProtection != null) {
      _closedSent = true;
      try {
        final plaintext = QuicFrameCodec.encode(QuicConnectionCloseFrame(
          errorCode: errorCode,
          reason: reason,
          application: applicationClose,
        ));
        _sendProtectedShort(plaintext, ackEliciting: false);
      } catch (_) {
        // Best-effort close notification.
      }
    }
    closeError = QuicConnectionClosedException(
      errorCode: errorCode,
      reason: reason,
      applicationClose: applicationClose,
    );
    closeErrorCode = errorCode;
    await _shutdown(sendClose: false);
  }

  void _fail(Object error) {
    if (isClosed) return;
    closeError = error;
    if (error is QuicConnectionClosedException) {
      closeErrorCode = error.errorCode;
    } else if (error is QuicException) {
      closeErrorCode = error.errorCode;
    }
    if (!_connected.isCompleted) {
      _connected.completeError(error);
    }
    for (final stream in _streams.values.toList()) {
      stream._fail(error);
    }
    if (!_connected.isCompleted) {
      // already completed above
    }
    unawaited(_shutdown(sendClose: true).catchError((_) {}));
  }

  Future<void> _shutdown({required bool sendClose}) async {
    if (_closed.isCompleted || _shuttingDown) return;
    _shuttingDown = true;
    if (sendClose && !_closedSent && clientApplicationProtection != null && !_closedByUser) {
      _closedSent = true;
      try {
        final plaintext = QuicFrameCodec.encode(QuicConnectionCloseFrame(
          errorCode: closeErrorCode ?? 0,
          reason: 'connection error',
          application: true,
        ));
        _sendProtectedShort(plaintext, ackEliciting: false);
      } catch (_) {
        // best-effort
      }
    }
    await _outboundSubscription?.cancel();
    _outboundSubscription = null;
    await _datagramSubscription?.cancel();
    _datagramSubscription = null;
    _cancelPtoTimer();
    try {
      await _handshakeSession?.close();
    } catch (_) {}
    if (!_incomingStreamsController.isClosed) {
      await _incomingStreamsController.close();
    }
    try {
      await transport.close();
    } catch (_) {}
    if (!_connected.isCompleted) {
      _connected.completeError(
          closeError ?? const QuicException('Connection closed before handshake'));
    }
    _closed.complete();
  }

  // -------------------------------------------------------------------------
  // Sending
  // -------------------------------------------------------------------------

  void _sendCryptoData(Uint8List data) {
    if (data.isEmpty || isClosed) return;
    const chunkSize = 1000;
    var offset = 0;
    while (offset < data.length) {
      final useHandshake = clientHandshakeProtection != null;
      final take = math.min(chunkSize, data.length - offset);
      final chunk = Uint8List.fromList(data.sublist(offset, offset + take));
      final cryptoOffset =
          useHandshake ? _handshakeCryptoSendOffset : _cryptoSendOffset;
      final frame = QuicCryptoFrame(
        offset: cryptoOffset,
        data: chunk,
      );
      if (useHandshake) {
        _handshakeCryptoSendOffset += chunk.length;
      } else {
        _sentCryptoChunks.add(_CryptoChunk(_cryptoSendOffset, chunk));
        _cryptoSendOffset += chunk.length;
      }
      final plaintext = QuicFrameCodec.encode(frame);
      _sendProtectedLong(
        useHandshake
            ? QuicLongPacketType.handshake
            : QuicLongPacketType.initial,
        plaintext,
        ackEliciting: true,
        minDatagramLength: useHandshake ? 0 : 1200,
        frames: <QuicFrame>[frame],
      );
      offset += take;
    }
  }

  void _resendInitialCrypto() {
    for (final chunk in _sentCryptoChunks) {
      final frame = QuicCryptoFrame(offset: chunk.offset, data: chunk.data);
      _sendProtectedLong(
        QuicLongPacketType.initial,
        QuicFrameCodec.encode(frame),
        ackEliciting: true,
        minDatagramLength: 1200,
        frames: <QuicFrame>[frame],
      );
    }
  }

  void _sendProtectedLong(
    QuicLongPacketType packetType,
    Uint8List plaintext, {
    required bool ackEliciting,
    int minDatagramLength = 0,
    List<QuicFrame> frames = const <QuicFrame>[],
  }) {
    if (isClosed) return;
    final kind = packetType == QuicLongPacketType.initial
        ? QuicPacketKind.initial
        : QuicPacketKind.handshake;
    final QuicPacketProtection protection;
    if (packetType == QuicLongPacketType.initial) {
      protection = initialSecrets.client;
    } else if (packetType == QuicLongPacketType.handshake) {
      final handshakeProtection = clientHandshakeProtection;
      if (handshakeProtection == null) {
        throw const QuicException('Handshake traffic keys are not installed yet');
      }
      protection = handshakeProtection;
    } else {
      throw QuicProtocolException(
          'Unsupported long packet type for sending: $packetType');
    }
    final pn = _sendPacketNumber[kind]!;
    final estimatedSize = plaintext.length + 80;
    if (ackEliciting && !congestion.canSend(estimatedSize)) {
      throw const QuicCongestionException('Congestion window full');
    }
    final packet = QuicPacketCodec.protectLongPacket(
      packetType: packetType,
      destinationConnectionId: remoteConnectionId,
      sourceConnectionId: localConnectionId,
      protection: protection,
      packetNumber: pn,
      plaintext: plaintext,
      token: packetType == QuicLongPacketType.initial ? retryToken : const <int>[],
      packetNumberLength: 4,
      minDatagramLength: minDatagramLength,
    );
    _sendPacketNumber[kind] = pn + 1;
    _highestSent[kind] = math.max(_highestSent[kind]!, pn);
    if (ackEliciting) {
      _sentPackets[kind]![pn] = _SentPacket(
        packet.length,
        true,
        _clock(),
        List<QuicFrame>.unmodifiable(frames),
      );
      congestion.onPacketSent(packet.length);
    }
    _rawSend(packet);
    if (ackEliciting) _armPtoTimer();
  }

  void _sendProtectedShort(
    Uint8List plaintext, {
    required bool ackEliciting,
    List<QuicFrame> frames = const <QuicFrame>[],
  }) {
    if (isClosed) return;
    final protection = clientApplicationProtection;
    if (protection == null) {
      throw const QuicException('1-RTT keys are not installed yet');
    }
    final pn = _sendPacketNumber[QuicPacketKind.oneRtt]!;
    final estimatedSize = plaintext.length + 64;
    if (ackEliciting && !congestion.canSend(estimatedSize)) {
      throw const QuicCongestionException('Congestion window full');
    }
    final packet = QuicPacketCodec.protectShortPacket(
      destinationConnectionId: remoteConnectionId,
      protection: protection,
      packetNumber: pn,
      plaintext: plaintext,
      packetNumberLength: 4,
      keyPhase: _localKeyPhase,
    );
    _sendPacketNumber[QuicPacketKind.oneRtt] = pn + 1;
    _highestSent[QuicPacketKind.oneRtt] =
        math.max(_highestSent[QuicPacketKind.oneRtt]!, pn);
    if (ackEliciting) {
      _sentPackets[QuicPacketKind.oneRtt]![pn] = _SentPacket(
        packet.length,
        true,
        _clock(),
        List<QuicFrame>.unmodifiable(frames),
      );
      congestion.onPacketSent(packet.length);
    }
    _rawSend(packet);
    if (ackEliciting) _armPtoTimer();
  }

  void _rawSend(Uint8List packet) {
    if (isClosed) return;
    transport.send(packet).catchError((Object error, StackTrace stack) {
      _fail(error);
    });
  }

  void _sendStreamData(QuicStream stream, List<int> data, {required bool fin}) {
    if (isClosed) {
      throw const QuicException('Connection is closed');
    }
    if (!stream.canSend) {
      throw QuicProtocolException('Cannot send on peer unidirectional stream ${stream.id}',
          errorCode: QuicTransportError.streamStateError);
    }
    if (stream._finSentOffset >= 0) {
      throw QuicProtocolException('Stream ${stream.id} FIN already sent',
          errorCode: QuicTransportError.streamStateError);
    }
    if (stream._resetSent) {
      throw QuicProtocolException('Stream ${stream.id} was reset',
          errorCode: QuicTransportError.streamStateError);
    }
    final total = data.length;
    if (_remoteDataSent + total > remoteMaxData) {
      throw const QuicFlowControlException('Connection flow-control limit exceeded');
    }
    if (stream.sendOffset + total > stream.maxSendData) {
      throw const QuicFlowControlException('Stream flow-control limit exceeded');
    }
    if (!_handshakeInstalled) {
      throw const QuicException('1-RTT keys are not installed yet');
    }
    final chunkSize = math.max(64, config.maxDatagramPayload - 96);
    if (data.isEmpty) {
      final frame = QuicStreamFrame(
        streamId: stream.id,
        offset: stream.sendOffset,
        data: const <int>[],
        fin: fin,
      );
      _sendProtectedShort(QuicFrameCodec.encode(frame),
          ackEliciting: true, frames: <QuicFrame>[frame]);
      if (fin) stream._finSentOffset = stream.sendOffset;
      return;
    }
    var offset = 0;
    while (offset < data.length) {
      final take = math.min(chunkSize, data.length - offset);
      final isLast = offset + take >= data.length;
      final chunk = Uint8List.fromList(data.sublist(offset, offset + take));
      final frame = QuicStreamFrame(
        streamId: stream.id,
        offset: stream.sendOffset,
        data: chunk,
        fin: fin && isLast,
      );
      _sendProtectedShort(QuicFrameCodec.encode(frame),
          ackEliciting: true, frames: <QuicFrame>[frame]);
      stream.sendOffset += chunk.length;
      _remoteDataSent += chunk.length;
      if (fin && isLast) {
        stream._finSentOffset = stream.sendOffset;
      }
      offset += take;
    }
  }

  void _sendResetStream(QuicStream stream, int errorCode) {
    if (stream._resetSent || isClosed) return;
    stream._resetSent = true;
    final frame = QuicResetStreamFrame(
      streamId: stream.id,
      errorCode: errorCode,
      finalSize: stream.sendOffset,
    );
    try {
      _sendProtectedShort(QuicFrameCodec.encode(frame),
          ackEliciting: true, frames: <QuicFrame>[frame]);
    } catch (_) {
      // Best effort; connection may not have 1-RTT keys yet.
    }
  }

  void _sendStopSending(QuicStream stream, int errorCode) {
    if (isClosed) return;
    final frame = QuicStopSendingFrame(
      streamId: stream.id,
      errorCode: errorCode,
    );
    try {
      _sendProtectedShort(QuicFrameCodec.encode(frame),
          ackEliciting: true, frames: <QuicFrame>[frame]);
    } catch (_) {}
  }

  void _sendMaxStreamData(int streamId, int maxData) {
    if (isClosed || !_handshakeInstalled) return;
    try {
      final frame = QuicMaxStreamDataFrame(
        streamId: streamId,
        maxStreamData: maxData,
      );
      _sendProtectedShort(QuicFrameCodec.encode(frame),
          ackEliciting: true, frames: <QuicFrame>[frame]);
    } catch (_) {}
  }

  void _onStreamDataConsumed(int bytes) {
    _localDataConsumed += bytes;
    if (_localDataConsumed * 2 >= _localMaxDataAdvertised &&
        _localMaxDataAdvertised <
            config.initialMaxData + config.initialMaxData * 1024) {
      final newMax = _localDataConsumed + config.initialMaxData;
      _localMaxDataAdvertised = newMax;
      if (_handshakeInstalled && !isClosed) {
        try {
          final frame = QuicMaxDataFrame(newMax);
          _sendProtectedShort(QuicFrameCodec.encode(frame),
              ackEliciting: true, frames: <QuicFrame>[frame]);
        } catch (_) {}
      }
    }
  }

  // -------------------------------------------------------------------------
  // Receiving
  // -------------------------------------------------------------------------

  void _onDatagram(QuicDatagram datagram) {
    if (isClosed) return;
    try {
      final data = datagram.data;
      if (data.isEmpty) {
        throw const QuicProtocolException('Empty UDP datagram');
      }
      if ((data[0] & 0x80) != 0) {
        _handleLongDatagram(data);
      } else {
        if (serverApplicationProtection == null) {
          _pendingShortDatagrams.add(Uint8List.fromList(data));
          return;
        }
        _handleShortDatagram(data);
      }
    } catch (e) {
      _fail(e);
    }
  }

  void _handleLongDatagram(Uint8List data) {
    final header = QuicLongHeader.parse(data);
    if (header.isVersionNegotiation) {
      throw QuicVersionNegotiationException(
          header.supportedVersions ?? const <int>[]);
    }
    if (header.version != QuicVersions.v1) {
      throw QuicProtocolException(
          'Unsupported QUIC version 0x${header.version.toRadixString(16)}');
    }
    if (header.isRetry) {
      _handleRetry(data);
      return;
    }
    if (header.packetType == QuicLongPacketType.initial) {
      final decoded = QuicPacketCodec.decodeProtectedLongPacket(
        data,
        initialSecrets.server,
        largestReceivedPacketNumber: _largestReceived[QuicPacketKind.initial]!,
      );
      if (decoded.sourceConnectionId != null &&
          decoded.sourceConnectionId!.isNotEmpty) {
        remoteConnectionId = decoded.sourceConnectionId!;
      }
      _onDecodedPacket(decoded);
      return;
    }
    if (header.packetType == QuicLongPacketType.handshake) {
      final protection = serverHandshakeProtection;
      if (protection == null) {
        _pendingHandshakeDatagrams.add(Uint8List.fromList(data));
        return;
      }
      final decoded = QuicPacketCodec.decodeProtectedLongPacket(
        data,
        protection,
        largestReceivedPacketNumber:
            _largestReceived[QuicPacketKind.handshake]!,
      );
      _onDecodedPacket(decoded);
      return;
    }
    throw const QuicProtocolException('0-RTT packets are not supported');
  }

  void _syncHandshakeKeys() {
    if (isClosed || serverHandshakeProtection != null) return;
    final session = _handshakeSession;
    if (session == null) return;
    final keys = session.handshakeTrafficKeys;
    if (keys == null) return;
    clientHandshakeProtection = QuicPacketProtection.fromSecret(
      keys.clientHandshakeSecret,
      keys.cipherSuite,
    );
    serverHandshakeProtection = QuicPacketProtection.fromSecret(
      keys.serverHandshakeSecret,
      keys.cipherSuite,
    );
    final pending = List<Uint8List>.from(_pendingHandshakeDatagrams);
    _pendingHandshakeDatagrams.clear();
    for (final datagram in pending) {
      if (isClosed) break;
      try {
        final decoded = QuicPacketCodec.decodeProtectedLongPacket(
          datagram,
          serverHandshakeProtection!,
          largestReceivedPacketNumber:
              _largestReceived[QuicPacketKind.handshake]!,
        );
        _onDecodedPacket(decoded);
      } catch (e) {
        _fail(e);
        break;
      }
    }
  }

  void _handleRetry(Uint8List data) {
    final retry = QuicPacketCodec.parseAndVerifyRetryPacket(
      data,
      originalDestinationConnectionId: originalDestinationConnectionId,
    );
    remoteConnectionId = retry.sourceConnectionId;
    retryToken = retry.token;
    initialSecrets = QuicInitialSecrets.derive(remoteConnectionId.bytes);
    clientHandshakeProtection = null;
    serverHandshakeProtection = null;
    _pendingHandshakeDatagrams.clear();
    _handshakeCryptoSendOffset = 0;
    _cryptoReassemblers[QuicPacketKind.initial] = _CryptoReassembler();
    _cryptoReassemblers[QuicPacketKind.handshake] = _CryptoReassembler();
    _sendPacketNumber[QuicPacketKind.initial] = 0;
    _highestSent[QuicPacketKind.initial] = -1;
    _sentPackets[QuicPacketKind.initial]!.clear();
    _receivedPackets[QuicPacketKind.initial]!.clear();
    _largestReceived[QuicPacketKind.initial] = -1;
    _ackPending[QuicPacketKind.initial]!.clear();
    congestion.bytesInFlight = 0;
    _resendInitialCrypto();
  }

  void _handleShortDatagram(Uint8List data) {
    final protection = serverApplicationProtection;
    if (protection == null) {
      _pendingShortDatagrams.add(Uint8List.fromList(data));
      return;
    }
    final candidates = <(QuicPacketProtection, bool)>[];
    candidates.add((protection, _remoteKeyPhase));
    Uint8List? nextServerSecret;
    QuicPacketProtection? nextProtection;
    final serverSecret = _serverAppSecret;
    final suite = _appCipherSuite;
    if (serverSecret != null && suite != null) {
      nextServerSecret =
          hkdfExpandLabel(serverSecret, 'quic ku', const <int>[], 32);
      nextProtection =
          QuicPacketProtection.fromSecret(nextServerSecret, suite);
      candidates.add((nextProtection, !_remoteKeyPhase));
    }
    final previousProtection = _previousServerAppProtection;
    final previousPhase = _previousServerKeyPhase;
    if (previousProtection != null && previousPhase != null) {
      candidates.add((previousProtection, previousPhase));
    }
    QuicDecodedPacket? decoded;
    bool? decodedPhase;
    bool usedNext = false;
    Object? lastError;
    for (final candidate in candidates) {
      try {
        final attempt = QuicPacketCodec.decodeProtectedShortPacket(
          data,
          destinationConnectionIdLength: localConnectionId.length,
          protection: candidate.$1,
          largestReceivedPacketNumber: _largestReceived[QuicPacketKind.oneRtt]!,
        );
        if (attempt.destinationConnectionId != localConnectionId) continue;
        if (attempt.keyPhase != candidate.$2) continue;
        decoded = attempt;
        decodedPhase = candidate.$2;
        usedNext = nextProtection != null &&
            identical(candidate.$1, nextProtection);
        break;
      } catch (e) {
        lastError = e;
      }
    }
    if (decoded == null) {
      throw lastError is QuicException
          ? lastError
          : const QuicProtocolException(
              'Failed to decrypt 1-RTT packet',
              errorCode: QuicTransportError.aeadLimitReached,
            );
    }
    if (usedNext && nextServerSecret != null && nextProtection != null) {
      _previousServerAppProtection = protection;
      _previousServerKeyPhase = _remoteKeyPhase;
      _serverAppSecret = nextServerSecret;
      serverApplicationProtection = nextProtection;
      _remoteKeyPhase = !_remoteKeyPhase;
      _remoteKeyUpdateCount++;
    } else if (decodedPhase != null && decodedPhase != _remoteKeyPhase) {
      // Previous-key packet after a remote key update; keys retained for
      // in-flight packets (RFC 9001 Section 6.5).
    }
    _onDecodedPacket(decoded);
  }

  void _onDecodedPacket(QuicDecodedPacket decoded) {
    final space = decoded.kind;
    final received = _receivedPackets[space]!;
    final isNew = received.add(decoded.packetNumber);
    if (received.length > 512) {
      final sorted = received.toList()..sort();
      received.remove(sorted.first);
    }
    if (decoded.packetNumber > _largestReceived[space]!) {
      _largestReceived[space] = decoded.packetNumber;
    }
    if (!isNew) return;
    final frames = QuicFrameCodec.decodeAll(decoded.plaintext);
    var ackEliciting = false;
    for (final frame in frames) {
      if (frame.ackEliciting) ackEliciting = true;
      _processFrame(frame, space);
      if (isClosed) return;
    }
    if (ackEliciting) {
      _ackPending[space]!.add(decoded.packetNumber);
      _flushAck(space);
    }
  }

  void _flushAck(QuicPacketKind space) {
    final pending = _ackPending[space]!;
    if (pending.isEmpty || isClosed) return;
    final received = _receivedPackets[space]!;
    if (received.isEmpty) return;
    pending.clear();
    try {
      final ack = QuicAckFrame.fromPacketNumbers(received);
      final plaintext = QuicFrameCodec.encode(ack);
      switch (space) {
        case QuicPacketKind.initial:
          _sendProtectedLong(
            QuicLongPacketType.initial,
            plaintext,
            ackEliciting: false,
            minDatagramLength: 1200,
          );
          break;
        case QuicPacketKind.handshake:
          _sendProtectedLong(
            QuicLongPacketType.handshake,
            plaintext,
            ackEliciting: false,
          );
          break;
        case QuicPacketKind.oneRtt:
          _sendProtectedShort(plaintext, ackEliciting: false);
          break;
        case QuicPacketKind.zeroRtt:
          break;
      }
    } catch (_) {
      // ACK sending is best-effort; high-level request timeouts handle loss.
    }
  }

  void _processFrame(QuicFrame frame, QuicPacketKind space) {
    if (frame is QuicAckFrame) {
      _onAck(frame, space);
    } else if (frame is QuicCryptoFrame) {
      final session = _handshakeSession;
      if (session != null && !_handshakeInstalled) {
        final reassembler = _cryptoReassemblers[space];
        final bytes = reassembler == null
            ? frame.data
            : reassembler.add(frame.offset, frame.data);
        if (bytes.isNotEmpty) {
          session.addInbound(bytes);
          _syncHandshakeKeys();
        }
      }
    } else if (frame is QuicStreamFrame) {
      _onStreamFrame(frame);
    } else if (frame is QuicResetStreamFrame) {
      _streams[frame.streamId]?._onReset(frame.errorCode);
    } else if (frame is QuicStopSendingFrame) {
      _streams[frame.streamId]?._onStopSending(frame.errorCode);
    } else if (frame is QuicMaxDataFrame) {
      remoteMaxData = math.max(remoteMaxData, frame.maxData);
    } else if (frame is QuicMaxStreamDataFrame) {
      _pendingMaxStreamData[frame.streamId] = frame.maxStreamData;
      final stream = _streams[frame.streamId];
      if (stream != null) {
        stream.maxSendData = math.max(stream.maxSendData, frame.maxStreamData);
      }
    } else if (frame is QuicMaxStreamsFrame) {
      if (frame.bidirectional) {
        remoteMaxStreamsBidi = math.max(remoteMaxStreamsBidi, frame.maxStreams);
      } else {
        remoteMaxStreamsUni = math.max(remoteMaxStreamsUni, frame.maxStreams);
      }
    } else if (frame is QuicNewConnectionIdFrame) {
      // Additional connection IDs are accepted but not rotated.
    } else if (frame is QuicConnectionCloseFrame) {
      throw QuicConnectionClosedException(
        errorCode: frame.errorCode,
        reason: frame.reason,
        applicationClose: frame.application,
      );
    } else if (frame is QuicHandshakeDoneFrame) {
      // Handshake confirmation; nothing to do.
    } else if (frame is QuicPaddingFrame ||
        frame is QuicPingFrame ||
        frame is QuicDataBlockedFrame ||
        frame is QuicStreamDataBlockedFrame ||
        frame is QuicStreamsBlockedFrame ||
        frame is QuicStopSendingUnknownFrame) {
      // Accepted/ignored.
    } else {
      throw QuicProtocolException('Unhandled QUIC frame ${frame.runtimeType}');
    }
  }

  void _onAck(QuicAckFrame ack, QuicPacketKind space) {
    final highestSent = _highestSent[space]!;
    if (ack.largestAcknowledged > highestSent) {
      throw QuicProtocolException(
          'ACK acknowledges unsent packet ${ack.largestAcknowledged}',
          errorCode: QuicTransportError.protocolViolation);
    }
    final sent = _sentPackets[space]!;
    final toRemove = <int>[];
    final lostFrames = <QuicFrame>[];
    var newlyAcked = false;
    for (final entry in sent.entries) {
      final pn = entry.key;
      if (ack.acknowledges(pn)) {
        toRemove.add(pn);
        congestion.onPacketAcked(entry.value.size);
        newlyAcked = true;
      } else if (pn < ack.largestAcknowledged - 3) {
        toRemove.add(pn);
        congestion.onPacketLost(entry.value.size);
        lostFrames.addAll(entry.value.frames);
      }
    }
    for (final pn in toRemove) {
      sent.remove(pn);
    }
    if (newlyAcked) {
      _ptoCount = 0;
    }
    if (lostFrames.isNotEmpty) {
      _resendFrames(space, lostFrames);
    }
    _armPtoTimer();
  }

  void _onStreamFrame(QuicStreamFrame frame) {
    final id = frame.streamId;
    var stream = _streams[id];
    if (stream == null) {
      final initiatorBits = id & 0x3;
      if (initiatorBits == 0 || initiatorBits == 2) {
        throw QuicProtocolException(
            'STREAM frame for locally initiated unknown stream $id',
            errorCode: QuicTransportError.streamStateError);
      }
      final isBidi = initiatorBits == 1;
      if (isBidi) {
        _nextPeerBidiOpened++;
        if (_nextPeerBidiOpened > config.initialMaxStreamsBidi) {
          throw const QuicStreamLimitException('Peer exceeded bidirectional stream limit');
        }
      } else {
        _nextPeerUniOpened++;
        if (_nextPeerUniOpened > config.initialMaxStreamsUni) {
          throw const QuicStreamLimitException('Peer exceeded unidirectional stream limit');
        }
      }
      stream = QuicStream._(
        this,
        id: id,
        initiatedByClient: false,
        bidirectional: isBidi,
        maxSendData: _pendingMaxStreamData[id] ?? remoteMaxStreamData,
        maxBufferedBytes: config.maxBufferedStreamBytes,
        localMaxStreamData: config.initialMaxStreamData,
      );
      _streams[id] = stream;
      if (!_incomingStreamsController.isClosed) {
        _incomingStreamsController.add(stream);
      }
    }
    stream._onData(frame.offset, frame.data, frame.fin);
  }

  void _installHandshakeResult(QuicHandshakeResult value) {
    if (isClosed || _handshakeInstalled) return;
    _handshakeInstalled = true;
    handshakeResult = value;
    alpnProtocol = value.alpnProtocol;
    final secrets = value.trafficSecrets;
    _clientAppSecret = Uint8List.fromList(secrets.clientApplicationSecret);
    _serverAppSecret = Uint8List.fromList(secrets.serverApplicationSecret);
    _appCipherSuite = secrets.cipherSuite;
    _localKeyPhase = false;
    _remoteKeyPhase = false;
    _previousServerAppProtection = null;
    _previousServerKeyPhase = null;
    _localKeyUpdateCount = 0;
    _remoteKeyUpdateCount = 0;
    clientApplicationProtection = QuicPacketProtection.fromSecret(
      secrets.clientApplicationSecret,
      secrets.cipherSuite,
    );
    serverApplicationProtection = QuicPacketProtection.fromSecret(
      secrets.serverApplicationSecret,
      secrets.cipherSuite,
    );
    // Initial/Handshake packet number spaces are discarded once 1-RTT keys
    // are installed; do not PTO-retransmit stale handshake packets.
    _sentPackets[QuicPacketKind.initial]!.clear();
    _sentPackets[QuicPacketKind.handshake]!.clear();
    _sentCryptoChunks.clear();
    congestion.bytesInFlight = 0;
    _ptoCount = 0;
    _cancelPtoTimer();
    remoteMaxData = value.peerMaxData;
    remoteMaxStreamData = value.peerMaxStreamData;
    remoteMaxStreamsBidi = value.peerMaxStreamsBidi;
    remoteMaxStreamsUni = value.peerMaxStreamsUni;
    for (final entry in _pendingMaxStreamData.entries) {
      final s = _streams[entry.key];
      if (s != null) {
        s.maxSendData = math.max(s.maxSendData, entry.value);
      }
    }
    if (!_connected.isCompleted) {
      _connected.complete(value);
    }
    // Process any 1-RTT datagrams that arrived before keys were installed.
    final pending = List<Uint8List>.from(_pendingShortDatagrams);
    _pendingShortDatagrams.clear();
    for (final datagram in pending) {
      if (isClosed) break;
      try {
        _handleShortDatagram(datagram);
      } catch (e) {
        _fail(e);
        break;
      }
    }
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/http3/http3_client.dart';
import 'package:rust_browser/net/http3/http3_route_manager.dart';
import 'package:rust_browser/net/http3/tls13_client.dart';
import 'package:rust_browser/net/net_config.dart';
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

List<int> _cat(List<List<int>> parts) => <int>[
      for (final p in parts) ...p,
    ];

List<int> _u16(int v) => <int>[(v >>> 8) & 0xff, v & 0xff];

List<int> _u24(int v) => <int>[
      (v >>> 16) & 0xff,
      (v >>> 8) & 0xff,
      v & 0xff,
    ];

List<int> _vec8(List<int> b) => _cat(<List<int>>[
      <int>[b.length & 0xff],
      b,
    ]);

List<int> _vec16(List<int> b) => _cat(<List<int>>[
      _u16(b.length),
      b,
    ]);

List<int> _vec24(List<int> b) => _cat(<List<int>>[
      _u24(b.length),
      b,
    ]);

List<int> _handshakeMsg(int type, List<int> body) =>
    _cat(<List<int>>[
      <int>[type & 0xff],
      _u24(body.length),
      body,
    ]);

List<int> _extension(int type, List<int> data) =>
    _cat(<List<int>>[_u16(type), _vec16(data)]);

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String reason = 'condition',
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw StateError('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// ---------------------------------------------------------------------------
// Deterministic mock TLS 1.3 server using the same primitives
// ---------------------------------------------------------------------------

class _MockTlsServerFlight {
  final Tls13ClientHello clientHello;
  final QuicCipherSuite cipherSuite;
  final Uint8List serverHelloMessage;
  final List<Uint8List> serverHandshakeMessages;
  final Uint8List serverFlightBytes;
  final Uint8List transcriptAfterServerHello;
  final Uint8List transcriptAfterServerFinished;
  final Uint8List sharedSecret;
  final Uint8List handshakeSecret;
  final Uint8List clientHandshakeTrafficSecret;
  final Uint8List serverHandshakeTrafficSecret;
  final Uint8List masterSecret;
  final Uint8List clientApplicationTrafficSecret;
  final Uint8List serverApplicationTrafficSecret;
  final Uint8List certificateVerifySignedContent;
  final Uint8List certificateVerifySignature;
  final Uint8List expectedClientFinishedVerifyData;
  final Uint8List expectedClientFinishedMessage;
  final QuicTransportParameters? transportParameters;

  _MockTlsServerFlight({
    required this.clientHello,
    required this.cipherSuite,
    required this.serverHelloMessage,
    required this.serverHandshakeMessages,
    required this.serverFlightBytes,
    required this.transcriptAfterServerHello,
    required this.transcriptAfterServerFinished,
    required this.sharedSecret,
    required this.handshakeSecret,
    required this.clientHandshakeTrafficSecret,
    required this.serverHandshakeTrafficSecret,
    required this.masterSecret,
    required this.clientApplicationTrafficSecret,
    required this.serverApplicationTrafficSecret,
    required this.certificateVerifySignedContent,
    required this.certificateVerifySignature,
    required this.expectedClientFinishedVerifyData,
    required this.expectedClientFinishedMessage,
    required this.transportParameters,
  });
}

class _MockTls13Server {
  final Uint8List serverPrivateKey;
  final Uint8List signatureKey;
  final Uint8List originalDestinationConnectionId;
  final Uint8List serverSourceConnectionId;
  final bool quicMode;
  final List<Uint8List>? certificateChain;
  final int? certificateVerifyScheme;
  final Uint8List Function(Uint8List signedContent)? certificateVerifySigner;

  _MockTls13Server({
    required this.serverPrivateKey,
    required this.signatureKey,
    required this.originalDestinationConnectionId,
    required this.serverSourceConnectionId,
    this.quicMode = true,
    this.certificateChain,
    this.certificateVerifyScheme,
    this.certificateVerifySigner,
  });

  Uint8List get serverPublicKey => x25519PublicKey(serverPrivateKey);

  _MockTlsServerFlight createFlight(
    Uint8List clientHelloMessage, {
    String alpn = 'h3',
    bool tamperFinished = false,
    bool tamperSignature = false,
    bool omitServerTransportParameters = false,
    Uint8List? originalDestinationConnectionIdOverride,
  }) {
    final hello = Tls13ClientHello.parseHandshakeMessage(clientHelloMessage);
    final offered = hello.cipherSuites;
    final chosenId = offered.contains(Tls13Constants.cipherSuiteAes128GcmSha256)
        ? Tls13Constants.cipherSuiteAes128GcmSha256
        : offered.first;
    final suite = Tls13Constants.cipherSuiteFromId(chosenId)!;
    final transcript = Tls13TranscriptHash()..update(clientHelloMessage);

    final serverHelloExt = _cat(<List<int>>[
      _extension(Tls13Constants.extensionSupportedVersions, <int>[0x03, 0x04]),
      _extension(
          Tls13Constants.extensionKeyShare,
          _cat(<List<int>>[
            _u16(Tls13Constants.groupX25519),
            _vec16(serverPublicKey),
          ])),
    ]);
    final serverHelloBody = _cat(<List<int>>[
      _u16(Tls13Constants.legacyVersion),
      List<int>.generate(32, (i) => 0xa0 + (i % 16)),
      _vec8(hello.legacySessionId),
      _u16(chosenId),
      <int>[0],
      _vec16(serverHelloExt),
    ]);
    final serverHelloMessage = _handshakeMsg(
        Tls13Constants.handshakeServerHello, serverHelloBody);
    transcript.update(serverHelloMessage);
    final transcriptAfterServerHello = transcript.digest();

    final shared = x25519(serverPrivateKey, hello.keySharePublicKey!);
    final early = Tls13KeySchedule.deriveEarlySecret();
    final handshakeSecret =
        Tls13KeySchedule.deriveHandshakeSecret(early, shared);
    final clientHs = Tls13KeySchedule.deriveTrafficSecret(
        handshakeSecret, 'c hs traffic', transcriptAfterServerHello);
    final serverHs = Tls13KeySchedule.deriveTrafficSecret(
        handshakeSecret, 's hs traffic', transcriptAfterServerHello);

    QuicTransportParameters? serverParams;
    final eeExt = <List<int>>[
      _extension(
        Tls13Constants.extensionAlpn,
        _vec16(_vec8(utf8.encode(alpn))),
      ),
    ];
    if (quicMode && !omitServerTransportParameters) {
      final odcid = originalDestinationConnectionIdOverride ??
          originalDestinationConnectionId;
      serverParams = QuicTransportParameters(
        originalDestinationConnectionId: odcid,
        maxIdleTimeoutMs: 45000,
        maxUdpPayloadSize: 1200,
        initialMaxData: 2 * 1024 * 1024,
        initialMaxStreamDataBidiLocal: 1111,
        initialMaxStreamDataBidiRemote: 512 * 1024,
        initialMaxStreamDataUni: 128 * 1024,
        initialMaxStreamsBidi: 64,
        initialMaxStreamsUni: 32,
        ackDelayExponent: 3,
        maxAckDelayMs: 25,
        disableActiveMigration: true,
        activeConnectionIdLimit: 4,
        initialSourceConnectionId: serverSourceConnectionId,
      );
      eeExt.add(_extension(
        Tls13Constants.extensionQuicTransportParameters,
        serverParams.encode(),
      ));
    }
    final eeBody = _vec16(_cat(eeExt));
    final eeMessage = _handshakeMsg(
        Tls13Constants.handshakeEncryptedExtensions, eeBody);
    transcript.update(eeMessage);

    final dummyCert = List<int>.generate(64, (i) => (i * 7 + 3) & 0xff);
    final certChain = certificateChain ?? <Uint8List>[Uint8List.fromList(dummyCert)];
    final certBody = _cat(<List<int>>[
      _vec8(const <int>[]),
      _vec24(_cat(<List<int>>[
        for (final cert in certChain) ...<List<int>>[
          _vec24(cert),
          _vec16(const <int>[]),
        ],
      ])),
    ]);
    final certMessage =
        _handshakeMsg(Tls13Constants.handshakeCertificate, certBody);
    transcript.update(certMessage);

    const cvContext = 'TLS 1.3, server CertificateVerify';
    final signedContent = Uint8List(
        64 + cvContext.length + 1 + Tls13KeySchedule.hashLength);
    signedContent.fillRange(0, 64, 0x20);
    final contextBytes = utf8.encode(cvContext);
    signedContent.setRange(64, 64 + contextBytes.length, contextBytes);
    signedContent[64 + contextBytes.length] = 0;
    signedContent.setRange(
      64 + contextBytes.length + 1,
      signedContent.length,
      transcript.digest(),
    );
    final scheme = certificateVerifyScheme ??
        Tls13Constants.signatureRsaPssRsaeSha256;
    final signer = certificateVerifySigner;
    final signature = signer != null
        ? Uint8List.fromList(signer(signedContent))
        : Uint8List.fromList(hmacSha256(signatureKey, signedContent));
    if (tamperSignature) signature[0] ^= 0x01;
    final cvBody = _cat(<List<int>>[
      _u16(scheme),
      _vec16(signature),
    ]);
    final cvMessage = _handshakeMsg(
        Tls13Constants.handshakeCertificateVerify, cvBody);
    transcript.update(cvMessage);

    final serverFinishedKey =
        Tls13KeySchedule.deriveFinishedKey(serverHs);
    final serverVerifyData = Tls13KeySchedule.computeFinishedVerifyData(
        serverFinishedKey, transcript.digest());
    if (tamperFinished) serverVerifyData[0] ^= 0x80;
    final finishedMessage = _handshakeMsg(
        Tls13Constants.handshakeFinished, serverVerifyData);
    transcript.update(finishedMessage);

    final transcriptAfterServerFinished = transcript.digest();
    final masterSecret =
        Tls13KeySchedule.deriveMasterSecret(handshakeSecret);
    final clientApp = Tls13KeySchedule.deriveTrafficSecret(
        masterSecret, 'c ap traffic', transcriptAfterServerFinished);
    final serverApp = Tls13KeySchedule.deriveTrafficSecret(
        masterSecret, 's ap traffic', transcriptAfterServerFinished);
    final clientFinishedKey =
        Tls13KeySchedule.deriveFinishedKey(clientHs);
    final expectedClientVerify = Tls13KeySchedule.computeFinishedVerifyData(
        clientFinishedKey, transcriptAfterServerFinished);
    final expectedClientFinished = _handshakeMsg(
        Tls13Constants.handshakeFinished, expectedClientVerify);
    final flightMessages = <Uint8List>[
      Uint8List.fromList(eeMessage),
      Uint8List.fromList(certMessage),
      Uint8List.fromList(cvMessage),
      Uint8List.fromList(finishedMessage),
    ];
    return _MockTlsServerFlight(
      clientHello: hello,
      cipherSuite: suite,
      serverHelloMessage: Uint8List.fromList(serverHelloMessage),
      serverHandshakeMessages: flightMessages,
      serverFlightBytes:
          Uint8List.fromList(_cat(flightMessages)),
      transcriptAfterServerHello: transcriptAfterServerHello,
      transcriptAfterServerFinished: transcriptAfterServerFinished,
      sharedSecret: shared,
      handshakeSecret: handshakeSecret,
      clientHandshakeTrafficSecret: clientHs,
      serverHandshakeTrafficSecret: serverHs,
      masterSecret: masterSecret,
      clientApplicationTrafficSecret: clientApp,
      serverApplicationTrafficSecret: serverApp,
      certificateVerifySignedContent: signedContent,
      certificateVerifySignature: signature,
      expectedClientFinishedVerifyData: expectedClientVerify,
      expectedClientFinishedMessage: Uint8List.fromList(expectedClientFinished),
      transportParameters: serverParams,
    );
  }
}

String _serverNameForInfo(Tls13CertificateInfo info) => info.serverName;

bool _verifyMockSignature(
  _MockTlsServerFlight flight,
  Uint8List signatureKey,
  Tls13CertificateVerifyInfo info,
) {
  final expected = hmacSha256(signatureKey, info.signedContent);
  return constantTimeEquals(expected, info.signature) &&
      constantTimeEquals(info.signedContent,
          flight.certificateVerifySignedContent);
}

// ---------------------------------------------------------------------------
// Deterministic QUIC/HTTP3 server performing the TLS 1.3 handshake
// ---------------------------------------------------------------------------

class _ServerRequestRecord {
  final int streamId;
  final String method;
  final String scheme;
  final String authority;
  final String path;
  final Map<String, String> headers;
  final Uint8List body;

  _ServerRequestRecord({
    required this.streamId,
    required this.method,
    required this.scheme,
    required this.authority,
    required this.path,
    required this.headers,
    required this.body,
  });
}

class _ServerStreamBuffer {
  int nextOffset = 0;
  int? finOffset;
  final List<MapEntry<int, Uint8List>> _pending = <MapEntry<int, Uint8List>>[];
  final List<int> data = <int>[];

  bool get finished => finOffset != null && nextOffset >= finOffset!;

  void add(int offset, Uint8List bytes, bool fin) {
    if (fin) finOffset = offset + bytes.length;
    var start = offset;
    var b = bytes;
    if (start < nextOffset) {
      final skip = nextOffset - start;
      if (skip >= b.length) {
        b = Uint8List(0);
        start = nextOffset;
      } else {
        b = Uint8List.sublistView(b, skip);
        start = nextOffset;
      }
    }
    if (b.isNotEmpty) {
      _pending.add(MapEntry<int, Uint8List>(start, Uint8List.fromList(b)));
      _pending.sort((a, b) => a.key.compareTo(b.key));
    }
    while (_pending.isNotEmpty && _pending.first.key <= nextOffset) {
      final entry = _pending.removeAt(0);
      var chunk = entry.value;
      if (entry.key < nextOffset) {
        final skip = nextOffset - entry.key;
        if (skip >= chunk.length) continue;
        chunk = Uint8List.sublistView(chunk, skip);
      }
      data.addAll(chunk);
      nextOffset += chunk.length;
    }
  }
}

class _MockQuicH3Server {
  final QuicDatagramTransport transport;
  final Uint8List serverPrivateKey;
  final Uint8List signatureKey;
  final List<Uint8List>? certificateChain;
  final int? certificateVerifyScheme;
  final Uint8List Function(Uint8List signedContent)? certificateVerifySigner;

  late final QuicConnectionId _serverCid =
      QuicConnectionId.fromHex('f067a5502a4262b5');
  QuicConnectionId? _clientCid;
  QuicConnectionId? _originalDcid;
  QuicInitialSecrets? _initialSecrets;
  QuicPacketProtection? _clientHandshakeProtection;
  QuicPacketProtection? _serverHandshakeProtection;
  QuicPacketProtection? _clientAppProtection;
  QuicPacketProtection? _serverAppProtection;
  _MockTlsServerFlight? _flight;

  StreamSubscription<QuicDatagram>? _subscription;
  InternetAddress? _peerAddress;
  int? _peerPort;
  int _serverInitialPn = 0;
  int _serverHandshakePn = 0;
  int _serverAppPn = 0;
  int _largestClientInitialPn = -1;
  int _largestClientHandshakePn = -1;
  int _largestClientAppPn = -1;
  final Set<int> _clientAppPns = <int>{};
  final List<int> _clientInitialCrypto = <int>[];
  int _clientInitialCryptoNext = 0;
  final _ServerStreamBuffer _clientHandshakeCrypto = _ServerStreamBuffer();
  final Map<int, _ServerStreamBuffer> _streams = <int, _ServerStreamBuffer>{};
  final Map<int, int> _serverStreamOffsets = <int, int>{};
  final Set<int> _handledRequestStreams = <int>{};
  final List<_ServerRequestRecord> requests = <_ServerRequestRecord>[];
  final List<String> log = <String>[];
  bool clientFinishedVerified = false;
  bool clientFinishedSeen = false;
  bool _sentControl = false;
  bool _closed = false;

  _MockQuicH3Server(
    this.transport, {
    required this.serverPrivateKey,
    required this.signatureKey,
    this.certificateChain,
    this.certificateVerifyScheme,
    this.certificateVerifySigner,
  });

  void start() {
    _subscription = transport.incoming.listen(
      _onDatagram,
      onError: (Object error, StackTrace stack) =>
          log.add('transport error: $error'),
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _subscription?.cancel();
    _subscription = null;
    try {
      await transport.close();
    } catch (_) {}
  }

  void _onDatagram(QuicDatagram datagram) {
    if (_closed) return;
    _peerAddress = datagram.address;
    _peerPort = datagram.port;
    try {
      final data = datagram.data;
      if (data.isEmpty) return;
      if ((data[0] & 0x80) != 0) {
        final header = QuicLongHeader.parse(data);
        if (header.packetType == QuicLongPacketType.initial) {
          _handleInitial(data, header);
        } else if (header.packetType == QuicLongPacketType.handshake) {
          _handleHandshakePacket(data);
        }
      } else {
        _handleShort(data);
      }
    } catch (e, st) {
      log.add('server error: $e\n$st');
    }
  }

  void _handleInitial(Uint8List data, QuicLongHeader header) {
    if (_initialSecrets == null) {
      _originalDcid = header.destinationConnectionId;
      _clientCid = header.sourceConnectionId;
      _initialSecrets = QuicInitialSecrets.derive(_originalDcid!.bytes);
    }
    final decoded = QuicPacketCodec.decodeProtectedLongPacket(
      data,
      _initialSecrets!.client,
      largestReceivedPacketNumber: _largestClientInitialPn,
    );
    _largestClientInitialPn =
        math.max(_largestClientInitialPn, decoded.packetNumber);
    for (final frame in QuicFrameCodec.decodeAll(decoded.plaintext)) {
      if (frame is QuicCryptoFrame) {
        if (frame.offset < _clientInitialCryptoNext) {
          final skip = _clientInitialCryptoNext - frame.offset;
          if (skip >= frame.data.length) continue;
          _clientInitialCrypto.addAll(
              frame.data.sublist(skip));
          _clientInitialCryptoNext += frame.data.length - skip;
        } else if (frame.offset == _clientInitialCryptoNext) {
          _clientInitialCrypto.addAll(frame.data);
          _clientInitialCryptoNext += frame.data.length;
        }
      }
    }
    _maybeHandleClientHello();
  }

  void _maybeHandleClientHello() {
    if (_flight != null || _clientInitialCrypto.length < 4) return;
    final length = (_clientInitialCrypto[1] << 16) |
        (_clientInitialCrypto[2] << 8) |
        _clientInitialCrypto[3];
    if (_clientInitialCrypto.length < 4 + length) return;
    final ch = Uint8List.fromList(
        _clientInitialCrypto.sublist(0, 4 + length));
    final server = _MockTls13Server(
      serverPrivateKey: serverPrivateKey,
      signatureKey: signatureKey,
      originalDestinationConnectionId: _originalDcid!.bytes,
      serverSourceConnectionId: _serverCid.bytes,
      quicMode: true,
      certificateChain: certificateChain,
      certificateVerifyScheme: certificateVerifyScheme,
      certificateVerifySigner: certificateVerifySigner,
    );
    final flight = server.createFlight(ch);
    _flight = flight;
    _clientHandshakeProtection = QuicPacketProtection.fromSecret(
      flight.clientHandshakeTrafficSecret,
      flight.cipherSuite,
    );
    _serverHandshakeProtection = QuicPacketProtection.fromSecret(
      flight.serverHandshakeTrafficSecret,
      flight.cipherSuite,
    );
    _clientAppProtection = QuicPacketProtection.fromSecret(
      flight.clientApplicationTrafficSecret,
      flight.cipherSuite,
    );
    _serverAppProtection = QuicPacketProtection.fromSecret(
      flight.serverApplicationTrafficSecret,
      flight.cipherSuite,
    );
    // ServerHello in an Initial packet.
    final initialPlaintext = QuicFrameCodec.encode(
      QuicCryptoFrame(offset: 0, data: flight.serverHelloMessage),
    );
    final initialPacket = QuicPacketCodec.protectLongPacket(
      packetType: QuicLongPacketType.initial,
      destinationConnectionId: _clientCid!,
      sourceConnectionId: _serverCid,
      protection: _initialSecrets!.server,
      packetNumber: _serverInitialPn++,
      plaintext: initialPlaintext,
      minDatagramLength: 1200,
    );
    _sendRaw(initialPacket);
    // Encrypted server handshake flight in a Handshake packet.
    final handshakePlaintext = QuicFrameCodec.encode(
      QuicCryptoFrame(offset: 0, data: flight.serverFlightBytes),
    );
    final handshakePacket = QuicPacketCodec.protectLongPacket(
      packetType: QuicLongPacketType.handshake,
      destinationConnectionId: _clientCid!,
      sourceConnectionId: _serverCid,
      protection: _serverHandshakeProtection!,
      packetNumber: _serverHandshakePn++,
      plaintext: handshakePlaintext,
    );
    _sendRaw(handshakePacket);
  }

  void _handleHandshakePacket(Uint8List data) {
    final protection = _clientHandshakeProtection;
    if (protection == null) return;
    final decoded = QuicPacketCodec.decodeProtectedLongPacket(
      data,
      protection,
      largestReceivedPacketNumber: _largestClientHandshakePn,
    );
    _largestClientHandshakePn =
        math.max(_largestClientHandshakePn, decoded.packetNumber);
    for (final frame in QuicFrameCodec.decodeAll(decoded.plaintext)) {
      if (frame is QuicCryptoFrame) {
        final before = _clientHandshakeCrypto.nextOffset;
        _clientHandshakeCrypto.add(frame.offset, frame.data, false);
        if (_clientHandshakeCrypto.data.length > _clientHandshakeConsumed) {
          final bytes = Uint8List.fromList(_clientHandshakeCrypto.data.sublist(
              _clientHandshakeConsumed));
          _clientHandshakeConsumed = _clientHandshakeCrypto.data.length;
          if (bytes.isNotEmpty && _clientHandshakeCrypto.nextOffset > before) {
            _consumeClientHandshakeCrypto(bytes);
          }
        }
      }
    }
  }

  int _clientHandshakeConsumed = 0;

  void _consumeClientHandshakeCrypto(Uint8List bytes) {
    final flight = _flight;
    if (flight == null) return;
    // Client Finished may arrive with other bytes; scan messages.
    _clientHandshakeBuffer.addAll(bytes);
    while (_clientHandshakeBuffer.length >= 4) {
      final len = (_clientHandshakeBuffer[1] << 16) |
          (_clientHandshakeBuffer[2] << 8) |
          _clientHandshakeBuffer[3];
      if (_clientHandshakeBuffer.length < 4 + len) break;
      final msg = Uint8List.fromList(
          _clientHandshakeBuffer.sublist(0, 4 + len));
      _clientHandshakeBuffer.removeRange(0, 4 + len);
      if (msg[0] == Tls13Constants.handshakeFinished && len == 32) {
        clientFinishedSeen = true;
        clientFinishedVerified = constantTimeEquals(
          msg,
          flight.expectedClientFinishedMessage,
        );
      }
    }
  }

  final List<int> _clientHandshakeBuffer = <int>[];

  void _handleShort(Uint8List data) {
    if (_clientCid == null ||
        _clientAppProtection == null ||
        _serverAppProtection == null) {
      return;
    }
    final decoded = QuicPacketCodec.decodeProtectedShortPacket(
      data,
      destinationConnectionIdLength: _serverCid.length,
      protection: _clientAppProtection!,
      largestReceivedPacketNumber: _largestClientAppPn,
    );
    if (decoded.destinationConnectionId != _serverCid) return;
    _largestClientAppPn =
        math.max(_largestClientAppPn, decoded.packetNumber);
    _clientAppPns.add(decoded.packetNumber);
    if (!_sentControl) {
      _sentControl = true;
      final settings = Http3Settings(<int, int>{
        Http3SettingId.qpackMaxTableCapacity: 0,
        Http3SettingId.qpackBlockedStreams: 0,
        Http3SettingId.maxFieldSectionSize: 65536,
      });
      _sendServerStreamData(
        3,
        <int>[
          Http3StreamType.control,
          ...Http3FrameCodec.encodeSettings(settings),
        ],
      );
    }
    for (final frame in QuicFrameCodec.decodeAll(decoded.plaintext)) {
      if (frame is QuicStreamFrame) {
        final stream = _streams.putIfAbsent(
            frame.streamId, () => _ServerStreamBuffer());
        stream.add(frame.offset, frame.data, frame.fin);
        if (stream.finished && !_handledRequestStreams.contains(frame.streamId)) {
          if ((frame.streamId & 0x3) == 0) {
            _handledRequestStreams.add(frame.streamId);
            _handleRequest(frame.streamId, stream.data);
          }
        }
      }
    }
  }

  void _handleRequest(int streamId, List<int> data) {
    List<Http3Header> fields = const <Http3Header>[];
    var body = Uint8List(0);
    try {
      final parser = Http3FrameParser();
      final frames = parser.addBytes(Uint8List.fromList(data));
      const decoder = QpackDecoder(maxTableCapacity: 0);
      var gotHeaders = false;
      for (final frame in frames) {
        if (frame.type == Http3FrameType.headers && !gotHeaders) {
          fields = decoder.decodeFieldSection(frame.payload);
          gotHeaders = true;
        } else if (frame.type == Http3FrameType.data) {
          body = Uint8List.fromList(<int>[...body, ...frame.payload]);
        }
      }
    } catch (e) {
      log.add('request parse error: $e');
      return;
    }
    var method = '';
    var scheme = '';
    var authority = '';
    var path = '';
    final headers = <String, String>{};
    for (final h in fields) {
      switch (h.name) {
        case ':method':
          method = h.value;
        case ':scheme':
          scheme = h.value;
        case ':authority':
          authority = h.value;
        case ':path':
          path = h.value;
        default:
          headers[h.name] = h.value;
      }
    }
    final request = _ServerRequestRecord(
      streamId: streamId,
      method: method,
      scheme: scheme,
      authority: authority,
      path: path,
      headers: headers,
      body: body,
    );
    requests.add(request);
    log.add('request $method $authority$path');

    final routePath = path.split('?').first;
    var status = 200;
    var contentType = 'text/plain; charset=utf-8';
    var responseBody = utf8.encode('hello over tls h3');
    final extraHeaders = <Http3Header>[];
    if (routePath == '/page' || routePath == '/') {
      contentType = 'text/html; charset=utf-8';
      responseBody = utf8.encode(
          '<html><head><title>H3 Page</title></head>'
          '<body><h1>H3 works</h1></body></html>');
      extraHeaders.add(const Http3Header('set-cookie', 'h3sid=xyz; Path=/'));
    } else if (routePath == '/hello') {
      responseBody = utf8.encode('hello over tls h3');
    } else {
      status = 404;
      responseBody = utf8.encode('not found');
    }
    final headersOut = <Http3Header>[
      const Http3Header('content-type', 'text/plain; charset=utf-8'),
    ];
    headersOut[0] = Http3Header('content-type', contentType);
    headersOut.add(const Http3Header('x-server', 'mock-quic-h3'));
    headersOut.addAll(extraHeaders);
    headersOut.add(Http3Header('content-length', '${responseBody.length}'));
    const encoder = QpackEncoder(useHuffman: false);
    final out = BytesBuilder(copy: false);
    out.add(Http3FrameCodec.encodeHeaders(encoder.encodeFieldSection(
      <Http3Header>[
        Http3Header(':status', '$status'),
        ...headersOut,
      ],
    )));
    if (responseBody.isNotEmpty) {
      out.add(Http3FrameCodec.encodeData(responseBody));
    }
    _sendServerStreamData(streamId, out.toBytes());
  }

  void _sendServerStreamData(int streamId, List<int> data) {
    if (_closed || _clientCid == null) return;
    var offset = _serverStreamOffsets[streamId] ?? 0;
    const chunkSize = 900;
    var sent = 0;
    while (sent < data.length) {
      final take = math.min(chunkSize, data.length - sent);
      final isLast = sent + take >= data.length;
      final frames = <QuicFrame>[
        QuicStreamFrame(
          streamId: streamId,
          offset: offset,
          data: data.sublist(sent, sent + take),
          fin: isLast,
        ),
      ];
      _sendServerApp(QuicFrameCodec.encodeAll(frames));
      offset += take;
      sent += take;
    }
    _serverStreamOffsets[streamId] = offset;
  }

  void _sendServerApp(List<int> plaintext) {
    if (_closed || _clientCid == null || _serverAppProtection == null) return;
    final packet = QuicPacketCodec.protectShortPacket(
      destinationConnectionId: _clientCid!,
      protection: _serverAppProtection!,
      packetNumber: _serverAppPn++,
      plaintext: plaintext,
      packetNumberLength: 4,
    );
    _sendRaw(packet);
  }

  void _sendRaw(List<int> bytes) {
    if (_closed || _peerAddress == null || _peerPort == null) return;
    transport.send(bytes, address: _peerAddress, port: _peerPort).catchError(
      (Object e) {
        log.add('send error: $e');
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  final hasOpenSsl = _opensslAvailable();
  late _TestPki pki;
  final savedProxyOverride = PageLoader.proxyOverride;
  setUpAll(() {
    // Isolate tests from ambient proxy environment variables so loopback and
    // Alt-Svc routing decisions are deterministic.
    PageLoader.proxyOverride = ProxyConfig.direct;
    PageLoader.http3RouteManager.clearSync();
    if (hasOpenSsl) pki = _generateTestPki();
  });
  tearDownAll(() {
    PageLoader.proxyOverride = savedProxyOverride;
    if (hasOpenSsl) pki.dispose();
  });
  final opensslSkip = hasOpenSsl ? null : 'openssl CLI unavailable';

  group('X.509 parsing and pure-Dart certificate verification (OpenSSL PKI)',
      () {
    test('parses RSA/ECDSA/Ed25519 chains and extensions', () {
      for (final entry in pki.bundles.entries) {
        final kind = entry.key;
        final bundle = entry.value;
        final root = X509Certificate.parse(bundle.rootDer);
        final leaf = X509Certificate.parse(bundle.leafDer);
        expect(leaf.version, 3, reason: kind);
        expect(leaf.serialNumber, isNotEmpty, reason: kind);
        final expectedOid = kind == 'rsa'
            ? '1.2.840.113549.1.1.11'
            : kind == 'ec'
                ? '1.2.840.10045.4.3.2'
                : '1.3.101.112';
        expect(leaf.signatureAlgorithmOid, expectedOid, reason: kind);
        expect(leaf.signatureAlgorithm, isNot(X509SignatureAlgorithm.unknown));
        expect(leaf.issuer.formatted, contains('Test'));
        expect(leaf.subject.formatted, contains('CN=example.test'));
        expect(leaf.notAfter.isAfter(leaf.notBefore), isTrue);
        expect(leaf.hasBasicConstraints, isTrue);
        expect(leaf.isCertificateAuthority, isFalse);
        expect(leaf.keyUsage, contains('digitalSignature'));
        expect(leaf.extendedKeyUsage, contains(oidServerAuth));
        expect(leaf.dnsNames,
            containsAll(<String>['example.test', '*.example.test']));
        expect(leaf.ipAddresses, contains('127.0.0.1'));
        expect(leaf.subjectKeyIdentifier, isNotNull);
        expect(leaf.authorityKeyIdentifier, isNotNull);
        final expectedKeyType = kind == 'rsa'
            ? X509PublicKeyType.rsa
            : kind == 'ec'
                ? X509PublicKeyType.ecP256
                : X509PublicKeyType.ed25519;
        expect(leaf.publicKey.type, expectedKeyType, reason: kind);
        expect(root.isCertificateAuthority, isTrue);
        expect(root.keyUsage, contains('keyCertSign'));
        expect(root.subjectKeyIdentifier, isNotNull);
        // Server chain order is preserved with leaf first.
        expect(bundle.chainDer.first, bundle.leafDer);
        if (kind == 'rsa') {
          expect(bundle.chainDer.length, 2);
          final intermediate = X509Certificate.parse(bundle.chainDer[1]);
          expect(intermediate.isCertificateAuthority, isTrue);
          expect(intermediate.pathLengthConstraint, 0);
          expect(leaf.verifySignatureBy(intermediate), isTrue);
          expect(intermediate.verifySignatureBy(root), isTrue);
        } else {
          expect(leaf.verifySignatureBy(root), isTrue);
        }
      }
    }, skip: opensslSkip);

    test('builds chains and enforces SAN DNS/IP hostname matching', () {
      for (final entry in pki.bundles.entries) {
        final kind = entry.key;
        final bundle = entry.value;
        final root = X509Certificate.parse(bundle.rootDer);
        final verifier = TlsCertificateVerifier(
          trustStore: X509TrustStore(<X509Certificate>[root]),
        );
        final leaf = verifier.validateChain('example.test', bundle.chainDer);
        expect(leaf.subject.commonName, 'example.test', reason: kind);
        expect(
          verifier
              .validateChain('a.example.test', bundle.chainDer)
              .subject
              .commonName,
          'example.test',
        );
        expect(
          verifier
              .validateChain('127.0.0.1', bundle.chainDer)
              .subject
              .commonName,
          'example.test',
        );
        for (final badHost in <String>[
          'evil.test',
          'a.b.example.test',
          '127.0.0.2',
        ]) {
          expect(
            () => verifier.validateChain(badHost, bundle.chainDer),
            throwsA(isA<Tls13CertificateException>()),
            reason: '$kind $badHost',
          );
        }
      }
      final rsaBundle = pki.bundles['rsa']!;
      final rsaVerifier = TlsCertificateVerifier(
        trustStore: X509TrustStore(<X509Certificate>[
          X509Certificate.parse(rsaBundle.rootDer),
        ]),
      );
      // Missing intermediate fails to build to the root.
      expect(
        () => rsaVerifier.validateChain(
            'example.test', <Uint8List>[rsaBundle.leafDer]),
        throwsA(isA<Tls13CertificateException>()),
      );
      // Reversed chain order is rejected (root is not a valid leaf for host).
      expect(
        () => rsaVerifier.validateChain(
            'example.test', rsaBundle.chainDer.reversed.toList()),
        throwsA(isA<Tls13CertificateException>()),
      );
      // maxChainDepth=0 rejects the leaf -> intermediate -> root chain.
      final shallowVerifier = TlsCertificateVerifier(
        trustStore: X509TrustStore(<X509Certificate>[
          X509Certificate.parse(rsaBundle.rootDer),
        ]),
        maxChainDepth: 0,
      );
      expect(
        () => shallowVerifier.validateChain('example.test', rsaBundle.chainDer),
        throwsA(isA<Tls13CertificateException>()),
      );
      // Convenience roots injection.
      final rootsVerifier = SystemCertificateVerifier(
        roots: <X509Certificate>[X509Certificate.parse(rsaBundle.rootDer)],
      );
      expect(rootsVerifier.trustStore.roots, hasLength(1));
      expect(rootsVerifier.validateChain('example.test', rsaBundle.chainDer),
          isNotNull);
    }, skip: opensslSkip);

    test('rejects expired, wrong-host, wrong-CA, wrong-EKU and tampered certs',
        () {
      final rsaRoot = X509Certificate.parse(pki.bundles['rsa']!.rootDer);
      final rsaVerifier = TlsCertificateVerifier(
        trustStore: X509TrustStore(<X509Certificate>[rsaRoot]),
      );
      final validChain = pki.bundles['rsa']!.chainDer;
      expect(rsaVerifier.validateChain('example.test', validChain), isNotNull);

      expect(
        () => rsaVerifier.validateChain(
            'example.test', <Uint8List>[pki.expiredLeafDer]),
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('expired'))),
      );
      final futureVerifier = TlsCertificateVerifier(
        trustStore: X509TrustStore(<X509Certificate>[rsaRoot]),
        clock: () => DateTime.now().add(const Duration(days: 365)),
      );
      expect(
        () => futureVerifier.validateChain('example.test', validChain),
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('expired'))),
      );

      expect(
        () => rsaVerifier.validateChain(
            'example.test', <Uint8List>[pki.wrongHostLeafDer]),
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('hostname'))),
      );
      expect(
        rsaVerifier
            .validateChain('wrong.test', <Uint8List>[pki.wrongHostLeafDer])
            .subject
            .commonName,
        'wrong.test',
      );

      expect(
        () => rsaVerifier.validateChain(
            'example.test', <Uint8List>[pki.clientOnlyLeafDer]),
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('extKeyUsage'))),
      );

      // Wrong CA: EC leaf with only the RSA root trusted.
      expect(
        () => rsaVerifier.validateChain(
            'example.test', pki.bundles['ec']!.chainDer),
        throwsA(isA<Tls13CertificateException>()),
      );

      final tampered = Uint8List.fromList(pki.bundles['rsa']!.leafDer);
      tampered[tampered.length - 1] ^= 0x01;
      expect(
        () => rsaVerifier.validateChain(
            'example.test', <Uint8List>[tampered, validChain[1]]),
        throwsA(isA<Tls13CertificateException>()),
      );
      expect(
        X509Certificate.parse(tampered)
            .verifySignatureBy(X509Certificate.parse(validChain[1])),
        isFalse,
      );

      expect(
        () => rsaVerifier
            .validateChain('example.test', const <Uint8List>[]),
        throwsA(isA<Tls13CertificateException>()),
      );
    }, skip: opensslSkip);

    test('verifies RSA PKCS#1/PSS, ECDSA P-256 and Ed25519 signatures',
        () async {
      final message = Uint8List.fromList(
          utf8.encode('TLS 1.3, server CertificateVerify test message'));
      for (final entry in pki.bundles.entries) {
        final kind = entry.key;
        final bundle = entry.value;
        final verifier = TlsCertificateVerifier(
          trustStore: X509TrustStore(<X509Certificate>[
            X509Certificate.parse(bundle.rootDer),
          ]),
        );
        final info = Tls13CertificateInfo(
          serverName: 'example.test',
          certificateChain: bundle.chainDer,
        );
        await verifier.validateCertificate(info);
        final schemes = <int>[bundle.signatureScheme];
        if (kind == 'rsa') {
          schemes.addAll(<int>[
            Tls13Constants.signatureRsaPkcs1Sha256,
            Tls13Constants.signatureRsaPssRsaeSha256,
          ]);
        }
        for (final scheme in schemes) {
          final sig = _opensslSignData(
              pki.dir.path, bundle.leafKeyPath, scheme, message);
          expect(
            verifier.verifySignature(
              signatureScheme: scheme,
              signature: sig,
              signedContent: message,
              leafCertificateDer: bundle.leafDer,
            ),
            isTrue,
            reason: '$kind $scheme',
          );
          final tamperedMessage = Uint8List.fromList(message)..[0] ^= 0x01;
          expect(
            verifier.verifySignature(
              signatureScheme: scheme,
              signature: sig,
              signedContent: tamperedMessage,
              leafCertificateDer: bundle.leafDer,
            ),
            isFalse,
          );
          final tamperedSig = Uint8List.fromList(sig)
            ..[sig.length - 1] ^= 0x01;
          expect(
            verifier.verifySignature(
              signatureScheme: scheme,
              signature: tamperedSig,
              signedContent: message,
              leafCertificateDer: bundle.leafDer,
            ),
            isFalse,
          );
          final cvInfo = Tls13CertificateVerifyInfo(
            serverName: 'example.test',
            signatureScheme: scheme,
            signature: sig,
            signedContent: message,
            certificateChain: bundle.chainDer,
          );
          expect(await verifier.verifyCertificateVerify(cvInfo), isTrue);
        }
        // Scheme/key mismatch fails closed.
        expect(
          verifier.verifySignature(
            signatureScheme:
                kind == 'ed' ? 0x0403 : Tls13Constants.signatureEd25519,
            signature: _opensslSignData(
                pki.dir.path,
                bundle.leafKeyPath,
                bundle.signatureScheme,
                message),
            signedContent: message,
            leafCertificateDer: bundle.leafDer,
          ),
          isFalse,
        );
      }
    }, skip: opensslSkip);

    test('TLS 1.3 mock peer with real CertificateVerify signature path',
        () async {
      final serverPriv = _hex(
          '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final signatureKey =
          Uint8List.fromList(List<int>.generate(32, (i) => 0x20 + i));
      final odcid = _hex('8394c8f03e515708');
      final serverCid = _hex('f067a5502a4262b5');
      final localCid = _hex('a1a2a3a4a5a6a7a8');
      final clientPriv = _hex(
          '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a');

      Tls13ClientHandshake makeHandshake(
        TlsCertificateVerifier verifier,
        int scheme, {
        Tls13CertificateValidator? validatorOverride,
        Tls13SignatureVerifier? signatureOverride,
      }) {
        return Tls13ClientHandshake(
          serverName: 'example.test',
          quicMode: true,
          clientTransportParameters: QuicTransportParameters.client(
            initialSourceConnectionId: localCid,
          ),
          expectedOriginalDestinationConnectionId: odcid,
          certificateValidator:
              validatorOverride ?? verifier.validateCertificate,
          signatureVerifier:
              signatureOverride ?? verifier.verifyCertificateVerify,
          signatureAlgorithms: kTls13DefaultSignatureAlgorithms,
          clientPrivateKey: clientPriv,
          clientRandom: List<int>.generate(32, (i) => 0x30 + i),
          random: math.Random(3),
        );
      }

      for (final entry in pki.bundles.entries) {
        final kind = entry.key;
        final bundle = entry.value;
        final verifier = TlsCertificateVerifier(
          trustStore: X509TrustStore(<X509Certificate>[
            X509Certificate.parse(bundle.rootDer),
          ]),
        );
        final mock = _MockTls13Server(
          serverPrivateKey: serverPriv,
          signatureKey: signatureKey,
          originalDestinationConnectionId: odcid,
          serverSourceConnectionId: serverCid,
          certificateChain: bundle.chainDer,
          certificateVerifyScheme: bundle.signatureScheme,
          certificateVerifySigner: (Uint8List content) => _opensslSignData(
            pki.dir.path,
            bundle.leafKeyPath,
            bundle.signatureScheme,
            content,
          ),
        );
        final handshake = makeHandshake(verifier, bundle.signatureScheme);
        final sub = handshake.outbound.listen((_) {});
        final flight = mock.createFlight(handshake.clientHelloMessage);
        handshake.addInbound(flight.serverHelloMessage);
        handshake.addInbound(flight.serverFlightBytes);
        final result = await handshake.result;
        await sub.cancel();
        expect(result.alpnProtocol, 'h3', reason: kind);
        expect(result.negotiatedSignatureScheme, bundle.signatureScheme,
            reason: kind);
        expect(handshake.peerCertificates, hasLength(bundle.chainDer.length));
        expect(handshake.peerCertificates.first, bundle.leafDer);
      }

      // Real CertificateVerify signature tampered -> rejected.
      final rsa = pki.bundles['rsa']!;
      final rsaVerifier = TlsCertificateVerifier(
        trustStore: X509TrustStore(<X509Certificate>[
          X509Certificate.parse(rsa.rootDer),
        ]),
      );
      final mock = _MockTls13Server(
        serverPrivateKey: serverPriv,
        signatureKey: signatureKey,
        originalDestinationConnectionId: odcid,
        serverSourceConnectionId: serverCid,
        certificateChain: rsa.chainDer,
        certificateVerifyScheme: rsa.signatureScheme,
        certificateVerifySigner: (Uint8List content) => _opensslSignData(
          pki.dir.path,
          rsa.leafKeyPath,
          rsa.signatureScheme,
          content,
        ),
      );
      final tamperedHandshake =
          makeHandshake(rsaVerifier, rsa.signatureScheme);
      final tamperedSub = tamperedHandshake.outbound.listen((_) {});
      final tamperedFlight =
          mock.createFlight(tamperedHandshake.clientHelloMessage,
              tamperSignature: true);
      tamperedHandshake.addInbound(tamperedFlight.serverHelloMessage);
      tamperedHandshake.addInbound(tamperedFlight.serverFlightBytes);
      await expectLater(
        tamperedHandshake.result,
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('signature'))),
      );
      await tamperedSub.cancel();
    }, skip: opensslSkip);

    test('Tls13QuicHandshakeProvider wires SystemCertificateVerifier by default',
        () {
      final provider = Tls13QuicHandshakeProvider();
      expect(provider.certificateVerifier, isA<SystemCertificateVerifier>());
      expect(provider.insecureSkipVerification, isFalse);
      if (File(SystemCertificateVerifier.defaultTrustStorePath).existsSync()) {
        final systemVerifier = SystemCertificateVerifier();
        expect(systemVerifier.trustStore.roots, isNotEmpty);
      }
      final disabled =
          Tls13QuicHandshakeProvider(enableBuiltInVerification: false);
      expect(disabled.certificateVerifier, isNull);
      final injected = SystemCertificateVerifier(
        trustStore: X509TrustStore(const <X509Certificate>[]),
      );
      final custom = Tls13QuicHandshakeProvider(certificateVerifier: injected);
      expect(custom.certificateVerifier, same(injected));
      expect(Tls13QuicHandshakeProvider.insecure().insecureSkipVerification,
          isTrue);
    });

    test('built-in verifier fails closed for an untrusted OpenSSL chain',
        () async {
      final rsa = pki.bundles['rsa']!;
      final emptyTrust = SystemCertificateVerifier(
        trustStore: X509TrustStore(const <X509Certificate>[]),
      );
      final provider =
          Tls13QuicHandshakeProvider(certificateVerifier: emptyTrust);
      final serverPriv = _hex(
          '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final odcid = _hex('8394c8f03e515708');
      final serverCid = _hex('f067a5502a4262b5');
      final localCid = _hex('a1a2a3a4a5a6a7a8');
      final mock = _MockTls13Server(
        serverPrivateKey: serverPriv,
        signatureKey:
            Uint8List.fromList(List<int>.generate(32, (i) => 0x20 + i)),
        originalDestinationConnectionId: odcid,
        serverSourceConnectionId: serverCid,
        certificateChain: rsa.chainDer,
        certificateVerifyScheme: rsa.signatureScheme,
        certificateVerifySigner: (Uint8List content) => _opensslSignData(
          pki.dir.path,
          rsa.leafKeyPath,
          rsa.signatureScheme,
          content,
        ),
      );
      final handshake = Tls13ClientHandshake(
        serverName: 'example.test',
        quicMode: true,
        clientTransportParameters: QuicTransportParameters.client(
          initialSourceConnectionId: localCid,
        ),
        expectedOriginalDestinationConnectionId: odcid,
        certificateValidator: provider.certificateValidator,
        signatureVerifier: provider.signatureVerifier,
        signatureAlgorithms: kTls13DefaultSignatureAlgorithms,
        clientPrivateKey: _hex(
            '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a'),
        clientRandom: List<int>.generate(32, (i) => 0x30 + i),
        random: math.Random(3),
      );
      final sub = handshake.outbound.listen((_) {});
      final flight = mock.createFlight(handshake.clientHelloMessage);
      handshake.addInbound(flight.serverHelloMessage);
      handshake.addInbound(flight.serverFlightBytes);
      await expectLater(
        handshake.result,
        throwsA(isA<Tls13CertificateException>()),
      );
      await sub.cancel();
    }, skip: opensslSkip);
  });

  group('X25519 (RFC 7748)', () {
    test('scalar multiplication RFC 7748 Section 5.2 vectors', () {
      // Test vector 1.
      final scalar1 = _hex(
          'a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4');
      final u1 = _hex(
          'e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c');
      expect(_toHex(x25519(scalar1, u1)),
          'c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552');

      // Test vector 2.
      final scalar2 = _hex(
          '4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d');
      final u2 = _hex(
          'e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493');
      expect(_toHex(x25519(scalar2, u2)),
          '95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957');
    });

    test('Diffie-Hellman RFC 7748 Section 6.1 key agreement', () {
      final alicePriv = _hex(
          '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a');
      final bobPriv = _hex(
          '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final alicePub = x25519PublicKey(alicePriv);
      final bobPub = x25519PublicKey(bobPriv);
      expect(_toHex(alicePub),
          '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a');
      expect(_toHex(bobPub),
          'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f');
      final sharedA = x25519(alicePriv, bobPub);
      final sharedB = x25519(bobPriv, alicePub);
      expect(_toHex(sharedA),
          '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742');
      expect(_toHex(sharedB), _toHex(sharedA));
    });

    test('rejects wrong-sized inputs and handles low-order point as zero', () {
      expect(() => x25519(Uint8List(31), Uint8List(32)),
          throwsA(isA<Tls13Exception>()));
      expect(() => x25519(Uint8List(32), Uint8List(33)),
          throwsA(isA<Tls13Exception>()));
      expect(_toHex(x25519(Uint8List(32), Uint8List(32))),
          List<String>.filled(64, '0').join());
    });
  });

  group('TLS 1.3 key schedule and transcript', () {
    test('Sha-256 transcript + key schedule known-answer values', () {
      final transcript = Tls13TranscriptHash()
        ..update(utf8.encode('ClientHello...ServerHello test transcript'));
      expect(_toHex(transcript.digest()),
          '14db45af6a70a0cf365fc8189445f49032f82578b99b00642177980b8492f043');

      final early = Tls13KeySchedule.deriveEarlySecret();
      // RFC 8448 zero-PSK Early Secret and derived secret.
      expect(_toHex(early),
          '33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a');
      expect(_toHex(Tls13KeySchedule.deriveDerivedSecret(early)),
          '6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba');

      final shared = _hex(
          '8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d');
      final handshakeSecret =
          Tls13KeySchedule.deriveHandshakeSecret(early, shared);
      expect(_toHex(handshakeSecret),
          '1dc826e93606aa6fdc0aadc12f741b01046aa6b99f691ed221a9f0ca043fbeac');

      final hash = transcript.digest();
      final clientHs = Tls13KeySchedule.deriveTrafficSecret(
          handshakeSecret, 'c hs traffic', hash);
      final serverHs = Tls13KeySchedule.deriveTrafficSecret(
          handshakeSecret, 's hs traffic', hash);
      expect(_toHex(clientHs),
          '8ee4551b5f18b926473fd56e1b54d806459fe2109e36ff2c46176826712fbc5f');
      expect(_toHex(serverHs),
          '9ec1465623b8c9641be938c622758313f5352cc1f5ed7d51c4c5f45092647472');

      final master = Tls13KeySchedule.deriveMasterSecret(handshakeSecret);
      expect(_toHex(master),
          '18df06843d13a08bf2a449844c5f8a478001bc4d4c627984d5a41da8d0402919');

      final transcript2 = Tls13TranscriptHash()
        ..update(utf8.encode(
            'ClientHello...server Finished test transcript'));
      final hash2 = transcript2.digest();
      final clientApp = Tls13KeySchedule.deriveTrafficSecret(
          master, 'c ap traffic', hash2);
      final serverApp = Tls13KeySchedule.deriveTrafficSecret(
          master, 's ap traffic', hash2);
      expect(_toHex(clientApp),
          'd0951f2bd5dc6ecac1e33f346d2881417876743fd64cc7f8d5bc592906139d2c');
      expect(_toHex(serverApp),
          '318d431cd9aebcee2b53bff9e9b20095f40515bb1597b036c2a9d7dede75ad76');

      expect(_toHex(Tls13KeySchedule.deriveTrafficKey(
              clientHs, QuicCipherSuite.aes128GcmSha256)),
          '63c2e0e5eaa69d75e50a4aa5df02b2b8');
      expect(_toHex(Tls13KeySchedule.deriveTrafficIv(clientHs)),
          '5f16a8eee78bdf5c2206f35f');
      final finishedKey = Tls13KeySchedule.deriveFinishedKey(clientHs);
      expect(_toHex(finishedKey),
          'cbcae0f35f601f8789976defce41c2706d65ad4a131b8a8e4283ced5e9b036de');
      expect(
          _toHex(Tls13KeySchedule.computeFinishedVerifyData(finishedKey, hash)),
          'b3cd8ab8981a3531f34d70ecfb37cf406cf117c1933113f7c98d993132e4302e');
    });
  });

  group('TLS 1.3 messages, transport parameters and ClientHello', () {
    test('ClientHello encodes/parses SNI, ALPN h3, key_share and QUIC params',
        () {
      final priv = _hex(
          '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a');
      final pub = x25519PublicKey(priv);
      final tp = QuicTransportParameters.client(
        initialSourceConnectionId: <int>[1, 2, 3, 4, 5, 6, 7, 8],
        initialMaxData: 123456,
        initialMaxStreamsBidi: 42,
      );
      final hello = Tls13ClientHello(
        random: List<int>.generate(32, (i) => i),
        legacySessionId: const <int>[9, 8, 7],
        cipherSuites: const <int>[
          Tls13Constants.cipherSuiteAes128GcmSha256,
          Tls13Constants.cipherSuiteChacha20Poly1305Sha256,
        ],
        serverName: 'example.test',
        alpnProtocols: const <String>['h3'],
        keyShareGroup: Tls13Constants.groupX25519,
        keySharePublicKey: pub,
        transportParameters: tp,
      );
      final encoded = hello.encodeHandshakeMessage();
      expect(encoded[0], Tls13Constants.handshakeClientHello);
      final parsed = Tls13ClientHello.parseHandshakeMessage(encoded);
      expect(parsed.legacyVersion, Tls13Constants.legacyVersion);
      expect(_toHex(parsed.random), _toHex(hello.random));
      expect(parsed.legacySessionId, <int>[9, 8, 7]);
      expect(parsed.cipherSuites, <int>[0x1301, 0x1303]);
      expect(parsed.serverName, 'example.test');
      expect(parsed.alpnProtocols, <String>['h3']);
      expect(parsed.supportedVersions, <int>[Tls13Constants.tls13Version]);
      expect(parsed.supportedGroups, <int>[Tls13Constants.groupX25519]);
      expect(parsed.keyShareGroup, Tls13Constants.groupX25519);
      expect(_toHex(parsed.keySharePublicKey!), _toHex(pub));
      expect(parsed.signatureAlgorithms, kTls13DefaultSignatureAlgorithms);
      expect(parsed.transportParameters, isNotNull);
      expect(parsed.transportParameters!.initialMaxData, 123456);
      expect(parsed.transportParameters!.initialMaxStreamsBidi, 42);
      expect(
        parsed.transportParameters!.initialSourceConnectionId,
        <int>[1, 2, 3, 4, 5, 6, 7, 8],
      );
      for (final id in <int>[
        Tls13Constants.extensionServerName,
        Tls13Constants.extensionSupportedVersions,
        Tls13Constants.extensionSupportedGroups,
        Tls13Constants.extensionSignatureAlgorithms,
        Tls13Constants.extensionKeyShare,
        Tls13Constants.extensionAlpn,
        Tls13Constants.extensionQuicTransportParameters,
      ]) {
        expect(parsed.wireExtensionTypes, contains(id));
      }
      expect(
        () => Tls13ClientHello.parseHandshakeMessage(encoded.sublist(1)),
        throwsA(isA<Tls13HandshakeException>()),
      );
    });

    test('QUIC transport parameters encode/parse and validation', () {
      final odcid = _hex('8394c8f03e515708');
      final iscid = _hex('a1a2a3a4a5a6a7a8');
      final clientParams = QuicTransportParameters.client(
        initialSourceConnectionId: iscid,
        initialMaxData: 77777,
        initialMaxStreamDataBidiRemote: 33333,
        initialMaxStreamsUni: 12,
      );
      final parsedClient = QuicTransportParameters.parse(
        clientParams.encode(),
        fromServer: false,
      );
      expect(parsedClient.initialMaxData, 77777);
      expect(parsedClient.initialMaxStreamDataBidiRemote, 33333);
      expect(parsedClient.initialMaxStreamsUni, 12);
      expect(parsedClient.initialSourceConnectionId, iscid);

      final serverParams = QuicTransportParameters(
        originalDestinationConnectionId: odcid,
        initialSourceConnectionId: _hex('f067a5502a4262b5'),
        maxUdpPayloadSize: 1200,
        initialMaxData: 200000,
        initialMaxStreamDataBidiRemote: 50000,
        initialMaxStreamsBidi: 7,
        disableActiveMigration: true,
      );
      final parsedServer = QuicTransportParameters.parse(
        serverParams.encode(),
        fromServer: true,
        expectedOriginalDestinationConnectionId: odcid,
      );
      expect(parsedServer.originalDestinationConnectionId, odcid);
      expect(parsedServer.initialMaxData, 200000);
      expect(parsedServer.initialMaxStreamDataBidiRemote, 50000);
      expect(parsedServer.initialMaxStreamsBidi, 7);
      expect(parsedServer.disableActiveMigration, isTrue);

      // Duplicate parameter id rejected.
      final encoded = serverParams.encode();
      final duplicate = _cat(<List<int>>[
        encoded,
        <int>[QuicTransportParameterId.initialMaxData, 1, 1],
      ]);
      expect(
        () => QuicTransportParameters.parse(duplicate, fromServer: true),
        throwsA(isA<Tls13HandshakeException>()),
      );
      // Wrong original_destination_connection_id rejected.
      expect(
        () => QuicTransportParameters.parse(
          encoded,
          fromServer: true,
          expectedOriginalDestinationConnectionId: <int>[0, 0, 0, 0],
        ),
        throwsA(isA<Tls13HandshakeException>()),
      );
      // Server missing required ODCID/ISCID rejected.
      final noOdcd = QuicTransportParameters(
        initialSourceConnectionId: iscid,
      ).encode();
      expect(
        () => QuicTransportParameters.parse(noOdcd, fromServer: true),
        throwsA(isA<Tls13HandshakeException>()),
      );
      // max_udp_payload_size < 1200 rejected.
      final smallUdp = QuicTransportParameters(
        originalDestinationConnectionId: odcid,
        initialSourceConnectionId: iscid,
        maxUdpPayloadSize: 1000,
      ).encode();
      expect(
        () => QuicTransportParameters.parse(smallUdp, fromServer: true),
        throwsA(isA<Tls13HandshakeException>()),
      );
      // Client must not send server-only parameters.
      final badClient = QuicTransportParameters(
        originalDestinationConnectionId: odcid,
        initialSourceConnectionId: iscid,
      ).encode();
      expect(
        () => QuicTransportParameters.parse(badClient, fromServer: false),
        throwsA(isA<Tls13HandshakeException>()),
      );
    });
  });

  group('TLS 1.3 handshake engine with deterministic mock peer', () {
    late _MockTls13Server server;
    final serverPriv = _hex(
        '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
    final signatureKey =
        Uint8List.fromList(List<int>.generate(32, (i) => 0x20 + i));
    final odcid = _hex('8394c8f03e515708');
    final serverCid = _hex('f067a5502a4262b5');
    final localCid = _hex('a1a2a3a4a5a6a7a8');

    Tls13ClientHandshake makeHandshake({
      _MockTlsServerFlight? flightForVerifier,
      Tls13CertificateValidator? certValidator,
      Tls13SignatureVerifier? sigVerifier,
      bool allowAny = true,
      bool quicMode = true,
      List<int>? legacySessionId,
      bool insecure = false,
    }) {
      return Tls13ClientHandshake(
        serverName: 'example.test',
        quicMode: quicMode,
        clientTransportParameters: quicMode
            ? QuicTransportParameters.client(
                initialSourceConnectionId: localCid,
              )
            : null,
        expectedOriginalDestinationConnectionId: quicMode ? odcid : null,
        certificateValidator: certValidator ??
            (allowAny ? tls13AcceptAnyCertificateForTests : null),
        signatureVerifier: sigVerifier ??
            (allowAny ? tls13AcceptAnySignatureForTests : null),
        insecureSkipVerification: insecure,
        clientPrivateKey: _hex(
            '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a'),
        clientRandom: List<int>.generate(32, (i) => 0x30 + i),
        legacySessionId: legacySessionId,
        random: math.Random(3),
      );
    }

    _MockTls13Server makeServer() => _MockTls13Server(
          serverPrivateKey: serverPriv,
          signatureKey: signatureKey,
          originalDestinationConnectionId: odcid,
          serverSourceConnectionId: serverCid,
        );

    test('full flight: key exchange, transcript, Finished, validators, app secrets',
        () async {
      server = makeServer();
      final outbound = <Uint8List>[];
      var streamClosed = false;
      var certValidated = false;
      var sigValidated = false;

      late _MockTlsServerFlight flight;
      late Tls13ClientHandshake handshake;
      handshake = makeHandshake(
        certValidator: (info) async {
          certValidated = true;
          expect(_serverNameForInfo(info), 'example.test');
          expect(info.certificateChain, hasLength(1));
          expect(info.leafCertificate, isNotEmpty);
        },
        sigVerifier: (info) async {
          sigValidated = true;
          expect(info.signatureScheme,
              Tls13Constants.signatureRsaPssRsaeSha256);
          expect(info.serverName, 'example.test');
          expect(_toHex(info.signedContent),
              _toHex(flight.certificateVerifySignedContent));
          return _verifyMockSignature(flight, signatureKey, info);
        },
      );
      final sub = handshake.outbound.listen(
        outbound.add,
        onDone: () => streamClosed = true,
      );
      addTearDown(() async {
        await sub.cancel();
      });

      await _waitFor(() => outbound.isNotEmpty, reason: 'ClientHello');
      expect(outbound, hasLength(1));
      flight = server.createFlight(outbound.first);

      // Feed ServerHello alone; handshake keys must become available
      // synchronously for QUIC Handshake packet protection.
      handshake.addInbound(flight.serverHelloMessage);
      final hsSecrets = handshake.handshakeTrafficSecrets;
      expect(hsSecrets, isNotNull);
      expect(hsSecrets!.cipherSuite, QuicCipherSuite.aes128GcmSha256);
      expect(_toHex(hsSecrets.clientHandshakeTrafficSecret),
          _toHex(flight.clientHandshakeTrafficSecret));
      expect(_toHex(hsSecrets.serverHandshakeTrafficSecret),
          _toHex(flight.serverHandshakeTrafficSecret));

      // Feed encrypted server flight in awkward chunk sizes to exercise
      // handshake message re-framing.
      final rest = flight.serverFlightBytes;
      for (var i = 0; i < rest.length; i += 7) {
        final end = math.min(i + 7, rest.length);
        handshake.addInbound(Uint8List.fromList(rest.sublist(i, end)));
      }
      final result = await handshake.result;
      await _waitFor(() => streamClosed, reason: 'client Finished outbound');
      expect(certValidated, isTrue);
      expect(sigValidated, isTrue);
      expect(result.alpnProtocol, 'h3');
      expect(result.cipherSuite, QuicCipherSuite.aes128GcmSha256);
      expect(result.negotiatedSignatureScheme,
          Tls13Constants.signatureRsaPssRsaeSha256);
      expect(_toHex(result.clientApplicationTrafficSecret),
          _toHex(flight.clientApplicationTrafficSecret));
      expect(_toHex(result.serverApplicationTrafficSecret),
          _toHex(flight.serverApplicationTrafficSecret));
      expect(_toHex(result.masterSecret), _toHex(flight.masterSecret));
      expect(result.peerTransportParameters, isNotNull);
      expect(result.peerTransportParameters!.initialMaxData, 2 * 1024 * 1024);
      expect(result.peerTransportParameters!.initialMaxStreamDataBidiRemote,
          512 * 1024);
      expect(result.peerTransportParameters!.initialMaxStreamsBidi, 64);

      expect(outbound, hasLength(2));
      expect(_toHex(outbound.last),
          _toHex(flight.expectedClientFinishedMessage));
      expect(_toHex(handshake.clientFinishedMessage!),
          _toHex(flight.expectedClientFinishedMessage));
    });

    test('tampered Finished MAC, CertificateVerify and transport params fail',
        () async {
      // Tampered server Finished MAC.
      server = makeServer();
      var handshake = makeHandshake();
      await _waitFor(() => handshake.clientHelloMessage.isNotEmpty);
      var flight =
          server.createFlight(handshake.clientHelloMessage, tamperFinished: true);
      handshake.addInbound(flight.serverHelloMessage);
      handshake.addInbound(flight.serverFlightBytes);
      await expectLater(
        handshake.result,
        throwsA(isA<Tls13HandshakeException>().having(
            (e) => e.message, 'message', contains('Finished'))),
      );

      // Tampered CertificateVerify signature checked by real callback.
      server = makeServer();
      flight = server.createFlight(handshake.clientHelloMessage);
      final tamperedFlight =
          server.createFlight(handshake.clientHelloMessage, tamperSignature: true);
      handshake = makeHandshake(
        sigVerifier: (info) async =>
            _verifyMockSignature(tamperedFlight, signatureKey, info),
      );
      handshake.addInbound(tamperedFlight.serverHelloMessage);
      handshake.addInbound(tamperedFlight.serverFlightBytes);
      await expectLater(
        handshake.result,
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('signature'))),
      );

      // Missing verifiers fail closed (default policy).
      handshake = makeHandshake(allowAny: false);
      handshake.addInbound(flight.serverHelloMessage);
      handshake.addInbound(flight.serverFlightBytes);
      await expectLater(
        handshake.result,
        throwsA(isA<Tls13CertificateException>().having(
            (e) => e.message, 'message', contains('fail closed'))),
      );

      // Server advertises wrong original_destination_connection_id.
      server = makeServer();
      final badParams = server.createFlight(
        handshake.clientHelloMessage,
        originalDestinationConnectionIdOverride: _hex('0102030405060708'),
      );
      handshake = makeHandshake();
      handshake.addInbound(badParams.serverHelloMessage);
      handshake.addInbound(badParams.serverFlightBytes);
      await expectLater(
        handshake.result,
        throwsA(isA<Tls13HandshakeException>().having(
            (e) => e.message, 'message', contains('original_destination'))),
      );

      // Missing quic_transport_parameters extension in QUIC mode fails.
      final missingParams = server.createFlight(
        handshake.clientHelloMessage,
        omitServerTransportParameters: true,
      );
      handshake = makeHandshake();
      handshake.addInbound(missingParams.serverHelloMessage);
      handshake.addInbound(missingParams.serverFlightBytes);
      await expectLater(
        handshake.result,
        throwsA(isA<Tls13HandshakeException>().having(
            (e) => e.message, 'message', contains('quic_transport_parameters'))),
      );
    });

    test('TLS record layer protects handshake and application traffic',
        () async {
      server = makeServer();
      final sessionId = List<int>.generate(32, (i) => 0x50 + i);
      final handshake = makeHandshake(
        quicMode: false,
        legacySessionId: sessionId,
      );
      final outbound = <Uint8List>[];
      final sub = handshake.outbound.listen(outbound.add);
      addTearDown(() async {
        await sub.cancel();
      });
      await _waitFor(() => outbound.isNotEmpty, reason: 'ClientHello record');

      final reader = Tls13RecordReader();
      final clientHelloRecord = Tls13RecordCipher.encodePlaintextRecord(
        Tls13Constants.recordHandshake,
        outbound.first,
        version: 0x0301,
      );
      final records = reader.add(clientHelloRecord);
      expect(records, hasLength(1));
      expect(records.single.contentType, Tls13Constants.recordHandshake);
      expect(_toHex(records.single.fragment), _toHex(outbound.first));

      final recordServer = _MockTls13Server(
        serverPrivateKey: serverPriv,
        signatureKey: signatureKey,
        originalDestinationConnectionId: odcid,
        serverSourceConnectionId: serverCid,
        quicMode: false,
      );
      final flight = recordServer.createFlight(records.single.fragment);
      expect(flight.clientHello.alpnProtocols, <String>['h3']);

      // ServerHello arrives in a plaintext handshake record.
      final serverHelloRecord = Tls13RecordCipher.encodePlaintextRecord(
        Tls13Constants.recordHandshake,
        flight.serverHelloMessage,
      );
      final serverHelloParsed = reader.add(serverHelloRecord);
      handshake.addInbound(serverHelloParsed.single.fragment);
      final hs = handshake.handshakeTrafficSecrets!;

      // Client decrypts encrypted server handshake records with derived
      // handshake traffic keys.
      final serverRecordCipher = Tls13RecordCipher.fromTrafficSecret(
        flight.serverHandshakeTrafficSecret,
        flight.cipherSuite,
      );
      final serverEncryptedRecord = serverRecordCipher.seal(
        flight.serverFlightBytes,
        innerContentType: Tls13Constants.recordHandshake,
      );
      final parsedServerRecords = reader.add(<int>[
        ...Tls13RecordCipher.encodePlaintextRecord(
            Tls13Constants.recordChangeCipherSpec, const <int>[1]),
        ...serverEncryptedRecord,
      ]);
      expect(parsedServerRecords, hasLength(2));
      expect(parsedServerRecords.first.contentType,
          Tls13Constants.recordChangeCipherSpec);

      final clientServerRecordCipher = Tls13RecordCipher.fromTrafficSecret(
        hs.serverHandshakeTrafficSecret,
        hs.cipherSuite,
      );
      expect(_toHex(clientServerRecordCipher.key),
          _toHex(serverRecordCipher.key));
      expect(_toHex(clientServerRecordCipher.iv),
          _toHex(serverRecordCipher.iv));
      final opened = clientServerRecordCipher.open(
        parsedServerRecords.last.raw,
      );
      expect(opened.contentType, Tls13Constants.recordHandshake);
      expect(_toHex(opened.content), _toHex(flight.serverFlightBytes));
      handshake.addInbound(opened.content);

      final result = await handshake.result;
      await _waitFor(() => outbound.length >= 2, reason: 'client Finished');
      final clientFinished = outbound.last;
      expect(_toHex(clientFinished), _toHex(flight.expectedClientFinishedMessage));

      final clientRecordCipher = Tls13RecordCipher.fromTrafficSecret(
        hs.clientHandshakeTrafficSecret,
        hs.cipherSuite,
      );
      final clientFinishedRecord = clientRecordCipher.seal(
        clientFinished,
        innerContentType: Tls13Constants.recordHandshake,
      );
      final serverClientRecordCipher = Tls13RecordCipher.fromTrafficSecret(
        flight.clientHandshakeTrafficSecret,
        flight.cipherSuite,
      );
      final openedClient =
          serverClientRecordCipher.open(reader.add(clientFinishedRecord).single.raw);
      expect(openedClient.contentType, Tls13Constants.recordHandshake);
      expect(_toHex(openedClient.content), _toHex(clientFinished));
      expect(clientRecordCipher.sequenceNumber, 1);

      // Application data level with keys derived from app traffic secrets.
      final serverAppCipher = Tls13RecordCipher.fromTrafficSecret(
        flight.serverApplicationTrafficSecret,
        flight.cipherSuite,
      );
      final clientAppCipher = Tls13RecordCipher.fromTrafficSecret(
        result.serverApplicationTrafficSecret,
        result.cipherSuite,
      );
      final appRecord = serverAppCipher.seal(
        utf8.encode('application secret payload'),
        innerContentType: Tls13Constants.recordApplicationData,
      );
      final openApp = clientAppCipher.open(reader.add(appRecord).single.raw);
      expect(openApp.contentType, Tls13Constants.recordApplicationData);
      expect(utf8.decode(openApp.content), 'application secret payload');

      // Tampered ciphertext must fail authentication.
      final tampered = Uint8List.fromList(appRecord);
      tampered[tampered.length - 1] ^= 0x01;
      expect(
        () => clientAppCipher.open(reader.add(tampered).single.raw),
        throwsA(isA<Tls13DecryptException>()),
      );
    });
  });

  group('QUIC + HTTP/3 end-to-end with real TLS 1.3 handshake', () {
    final serverPriv = _hex(
        '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
    final signatureKey =
        Uint8List.fromList(List<int>.generate(32, (i) => 0x20 + i));

    test('TLS 1.3 provider drives Initial/Handshake/1-RTT and HTTP/3 request',
        () async {
      final pair = LoopbackQuicTransport.pair();
      final server = _MockQuicH3Server(
        pair.$2,
        serverPrivateKey: serverPriv,
        signatureKey: signatureKey,
      )..start();
      final provider = Tls13QuicHandshakeProvider.insecure(
        random: math.Random(11),
      );
      final client = Http3Client.withTransport(
        transport: pair.$1,
        handshakeProvider: provider,
        host: 'origin.test',
        port: 443,
        requestTimeout: const Duration(seconds: 4),
        localConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
        destinationConnectionId: QuicConnectionId.fromHex('8394c8f03e515708'),
        random: math.Random(7),
      );
      try {
        await client.establish();
        expect(client.connection.negotiatedProtocol, 'h3');
        expect(client.connection.handshakeResult, isNotNull);
        expect(client.connection.handshakeResult!.peerMaxData, 2 * 1024 * 1024);
        expect(client.connection.handshakeResult!.peerMaxStreamData, 512 * 1024);
        expect(client.connection.handshakeResult!.peerMaxStreamsBidi, 64);
        expect(client.connection.handshakeResult!.peerMaxStreamsUni, 32);

        final response =
            await client.get(Uri.parse('https://origin.test/hello'));
        expect(response.statusCode, 200);
        expect(response.bodyText, 'hello over tls h3');
        await _waitFor(() => server.clientFinishedVerified,
            reason: 'server verifies client Finished');
        expect(server.requests, hasLength(1));
        expect(server.requests.single.method, 'GET');
        expect(server.requests.single.path, '/hello');
        expect(server.requests.single.authority, 'origin.test');
      } finally {
        await client.close();
        await server.close();
      }
    });

    test('real X.509 chain and OpenSSL CertificateVerify drive HTTP/3',
        () async {
      final bundle = pki.bundles['rsa']!;
      final verifier = TlsCertificateVerifier(
        trustStore: X509TrustStore(<X509Certificate>[
          X509Certificate.parse(bundle.rootDer),
        ]),
      );
      final pair = LoopbackQuicTransport.pair();
      final server = _MockQuicH3Server(
        pair.$2,
        serverPrivateKey: serverPriv,
        signatureKey: signatureKey,
        certificateChain: bundle.chainDer,
        certificateVerifyScheme: bundle.signatureScheme,
        certificateVerifySigner: (Uint8List content) => _opensslSignData(
          pki.dir.path,
          bundle.leafKeyPath,
          bundle.signatureScheme,
          content,
        ),
      )..start();
      final provider = Tls13QuicHandshakeProvider(
        certificateVerifier: verifier,
        random: math.Random(11),
      );
      final client = Http3Client.withTransport(
        transport: pair.$1,
        handshakeProvider: provider,
        host: 'example.test',
        port: 443,
        requestTimeout: const Duration(seconds: 4),
        localConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
        destinationConnectionId: QuicConnectionId.fromHex('8394c8f03e515708'),
        random: math.Random(7),
      );
      try {
        await client.establish();
        final response =
            await client.get(Uri.parse('https://example.test/hello'));
        expect(response.statusCode, 200);
        expect(response.bodyText, 'hello over tls h3');
        expect(server.requests.single.path, '/hello');
      } finally {
        await client.close();
        await server.close();
      }
    }, skip: hasOpenSsl ? null : opensslSkip);
  });

  group('Http3RouteManager Alt-Svc cache/routing/failure/backoff', () {
    test('parses header, routes eligible https, expires, clears and persists',
        () async {
      final dir = Directory.systemTemp.createTempSync('rb_h3_route_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      var now = DateTime.utc(2026, 1, 1, 12);
      final manager = Http3RouteManager(
        clock: () => now,
        directoryOverride: dir.path,
        failureBackoff: const Duration(seconds: 30),
      );
      final origin = Uri.parse('https://origin.test/a/b?x=1');
      manager.applyAltSvcHeader(
          Uri.parse('https://origin.test/'), 'h3="alt.example.test:8443"; ma=60');
      expect(manager.length, 1);
      expect(File('${dir.path}/${Http3RouteManager.fileName}').existsSync(),
          isTrue);

      var decision = manager.decide(origin,
          enabled: true, direct: true, hasHandshakeProvider: true);
      expect(decision.useHttp3, isTrue);
      expect(decision.reason, 'alt-svc-h3');
      expect(decision.connectUri.toString(), 'https://alt.example.test:8443');
      expect(decision.serverName, 'origin.test');
      expect(decision.alternative!.raw, contains('h3='));

      expect(
          manager
              .decide(origin,
                  enabled: false, direct: true, hasHandshakeProvider: true)
              .reason,
          'http3-disabled');
      expect(
          manager
              .decide(origin,
                  enabled: true, direct: false, hasHandshakeProvider: true)
              .reason,
          'proxy');
      expect(
          manager
              .decide(origin,
                  enabled: true, direct: true, hasHandshakeProvider: false)
              .reason,
          'no-handshake-provider');
      expect(
          manager
              .decide(Uri.parse('http://origin.test/x'),
                  enabled: true, direct: true, hasHandshakeProvider: true)
              .reason,
          'non-https');

      // Failure backoff falls back and recovers on markSuccess/expiry.
      manager.markFailure(origin, reason: 'simulated failure');
      expect(
          manager
              .decide(origin,
                  enabled: true, direct: true, hasHandshakeProvider: true)
              .reason,
          'failure-backoff');
      // Persisted across a fresh manager instance.
      final reloaded = Http3RouteManager(
        clock: () => now,
        directoryOverride: dir.path,
        failureBackoff: const Duration(seconds: 30),
      );
      expect(
          reloaded
              .decide(origin,
                  enabled: true, direct: true, hasHandshakeProvider: true)
              .reason,
          'failure-backoff');
      now = now.add(const Duration(seconds: 31));
      decision = reloaded.decide(origin,
          enabled: true, direct: true, hasHandshakeProvider: true);
      expect(decision.useHttp3, isTrue);

      manager.markSuccess(origin);
      expect(manager.isFailureBackedOff(origin), isFalse);

      // Persisted h3 route survives a fresh manager with the same directory.
      final fresh = Http3RouteManager(
        clock: () => now,
        directoryOverride: dir.path,
      );
      expect(
          fresh
              .decide(origin,
                  enabled: true, direct: true, hasHandshakeProvider: true)
              .useHttp3,
          isTrue);

      // ma expiry removes the alternative.
      now = now.add(const Duration(seconds: 61));
      expect(
          fresh
              .decide(origin,
                  enabled: true, direct: true, hasHandshakeProvider: true)
              .reason,
          'no-alt-h3');

      // clear header removes cached origin; manager clear deletes file.
      manager.applyAltSvcHeader(
          Uri.parse('https://origin.test/'), 'h3=":443"; ma=60');
      expect(manager.length, 1);
      manager.applyAltSvcHeader(Uri.parse('https://origin.test/'), 'clear');
      expect(manager.length, 0);
      manager.clearSync();
      expect(
          File('${dir.path}/${Http3RouteManager.fileName}').existsSync(),
          isFalse);
    });
  });

  group('PageLoader HTTP/3 Alt-Svc routing', () {
    late Directory cacheDir;

    setUp(() async {
      cacheDir = Directory.systemTemp.createTempSync('rb_h3_loader_');
      PageLoader.httpCacheDirOverride = cacheDir.path;
      // Direct by default so ambient proxy env vars don't hide Alt-Svc routing.
      PageLoader.proxyOverride = ProxyConfig.direct;
      PageLoader.enableHttp2 = true;
      PageLoader.http2PriorKnowledgeHosts.clear();
      PageLoader.tlsStrict = true;
      PageLoader.tlsAllowBadCertHosts.clear();
      PageLoader.tlsBlockOnCertChange = false;
      PageLoader.requestTimeout = const Duration(seconds: 10);
      PageLoader.clearSecurityState();
      PageLoader.clearHttpCache(disk: false);
      PageLoader.clearAltSvcCache();
      PageLoader.http3Enabled = false;
      PageLoader.http3HandshakeProvider = null;
      PageLoader.http3ClientFactory = null;
    });

    tearDown(() async {
      PageLoader.closeHttpClients();
      PageLoader.http3Enabled = false;
      PageLoader.http3HandshakeProvider = null;
      PageLoader.http3ClientFactory = null;
      PageLoader.proxyOverride = null;
      PageLoader.enableHttp2 = true;
      PageLoader.http2PriorKnowledgeHosts.clear();
      PageLoader.tlsStrict = true;
      PageLoader.tlsAllowBadCertHosts.clear();
      PageLoader.tlsBlockOnCertChange = false;
      PageLoader.requestTimeout = const Duration(seconds: 30);
      PageLoader.clearSecurityState();
      PageLoader.clearHttpCache(disk: false);
      await PageLoader.clearAltSvcCache();
      PageLoader.httpCacheDirOverride = null;
      try {
        cacheDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('fetches via real Http3Client/TLS loopback when Alt-Svc h3 is cached',
        () async {
      final serverPriv = _hex(
          '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final signatureKey =
          Uint8List.fromList(List<int>.generate(32, (i) => 0x20 + i));
      final servers = <_MockQuicH3Server>[];
      addTearDown(() async {
        for (final server in servers) {
          try {
            await server.close();
          } catch (_) {}
        }
      });
      PageLoader.http3Enabled = true;
      PageLoader.http3HandshakeProvider =
          Tls13QuicHandshakeProvider.insecure(random: math.Random(19));
      Uri? capturedConnectUri;
      Uri? capturedOriginUri;
      PageLoader.http3ClientFactory = (
        connectUri,
        originUri, {
        required handshakeProvider,
        required timeout,
        required maxBodyBytes,
      }) async {
        capturedConnectUri = connectUri;
        capturedOriginUri = originUri;
        final pair = LoopbackQuicTransport.pair();
        final server = _MockQuicH3Server(
          pair.$2,
          serverPrivateKey: serverPriv,
          signatureKey: signatureKey,
        )..start();
        servers.add(server);
        final client = Http3Client.withTransport(
          transport: pair.$1,
          handshakeProvider: handshakeProvider,
          host: connectUri.host,
          port: connectUri.port,
          serverName: originUri.host,
          requestTimeout: timeout,
          maxBodySize: maxBodyBytes,
          localConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
          destinationConnectionId:
              QuicConnectionId.fromHex('8394c8f03e515708'),
          random: math.Random(7),
        );
        await client.establish();
        return Http3ClientRouteAdapter(client);
      };
      PageLoader.http3RouteManager.applyAltSvcHeader(
        Uri.parse('https://origin.test/'),
        'h3="alt.example.test:8443"; ma=600',
      );
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      engine.addCookie('https://origin.test/page', 'sid=abc; Path=/');

      final loaded = await PageLoader.fetch(engine, 'https://origin.test/page');
      expect(loaded.statusCode, 200);
      expect(loaded.title, 'H3 Page');
      expect(loaded.html, contains('H3 works'));
      expect(capturedConnectUri.toString(), 'https://alt.example.test:8443');
      expect(capturedOriginUri!.host, 'origin.test');
      expect(servers, hasLength(1));
      final request = servers.single.requests.single;
      expect(request.method, 'GET');
      expect(request.scheme, 'https');
      expect(request.authority, 'origin.test');
      expect(request.path, '/page');
      expect(request.headers['cookie'], contains('sid=abc'));
      expect(request.headers['user-agent'], contains('RustBrowser'));
      expect(request.headers['accept-language'], contains('en-US'));
      expect(servers.single.clientFinishedVerified, isTrue);
      expect(engine.cookieHeader('https://origin.test/next'), contains('h3sid=xyz'));
    });

    test('reuses pooled HTTP/3 route client across requests', () async {
      final serverPriv = _hex(
          '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final signatureKey =
          Uint8List.fromList(List<int>.generate(32, (i) => 0x20 + i));
      final servers = <_MockQuicH3Server>[];
      addTearDown(() async {
        PageLoader.clearHttp3ConnectionPool();
        for (final server in servers) {
          try {
            await server.close();
          } catch (_) {}
        }
      });
      PageLoader.http3Enabled = true;
      PageLoader.http3HandshakeProvider =
          Tls13QuicHandshakeProvider.insecure(random: math.Random(31));
      var factoryCalls = 0;
      PageLoader.http3ClientFactory = (
        connectUri,
        originUri, {
        required handshakeProvider,
        required timeout,
        required maxBodyBytes,
      }) async {
        factoryCalls++;
        final pair = LoopbackQuicTransport.pair();
        final server = _MockQuicH3Server(
          pair.$2,
          serverPrivateKey: serverPriv,
          signatureKey: signatureKey,
        )..start();
        servers.add(server);
        final client = Http3Client.withTransport(
          transport: pair.$1,
          handshakeProvider: handshakeProvider,
          host: connectUri.host,
          port: connectUri.port,
          serverName: originUri.host,
          requestTimeout: timeout,
          maxBodySize: maxBodyBytes,
          localConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
          destinationConnectionId:
              QuicConnectionId.fromHex('8394c8f03e515708'),
          random: math.Random(7),
        );
        await client.establish();
        return Http3ClientRouteAdapter(client);
      };
      PageLoader.http3RouteManager.applyAltSvcHeader(
        Uri.parse('https://origin.test/'),
        'h3="alt.example.test:8443"; ma=600',
      );
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      final page = await PageLoader.fetch(engine, 'https://origin.test/page');
      expect(page.title, 'H3 Page');
      final hello =
          await PageLoader.fetch(engine, 'https://origin.test/hello');
      expect(hello.html, contains('hello over tls h3'));
      expect(factoryCalls, 1);
      expect(servers, hasLength(1));
      expect(servers.single.requests, hasLength(2));
      expect(servers.single.requests.map((r) => r.path).toList(),
          <String>['/page', '/hello']);
    });

    test('falls back to HTTP/1.1 on h3 failure and backs off cached route',
        () async {
      final cert = await _createSelfSignedContext();
      addTearDown(() {
        try {
          cert.dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      var hits = 0;
      final httpsServer = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        cert.context,
      );
      addTearDown(() => httpsServer.close(force: true));
      final base = 'https://127.0.0.1:${httpsServer.port}';
      httpsServer.listen((req) async {
        hits++;
        req.response.headers.set('Alt-Svc', 'h3=":8443"; ma=600');
        req.response.headers.contentType = ContentType.html;
        req.response.write(
            '<html><head><title>Fallback Page</title></head>'
            '<body>fallback $hits</body></html>');
        await req.response.close();
      });
      PageLoader.tlsAllowBadCertHosts.add('127.0.0.1');
      PageLoader.enableHttp2 = false;
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      // First request with h3 disabled caches Alt-Svc h3 from the response.
      var loaded = await PageLoader.fetch(engine, '$base/page');
      expect(loaded.title, 'Fallback Page');
      expect(hits, 1);
      expect(PageLoader.http3RouteDecisionFor(Uri.parse('$base/page')).reason,
          'http3-disabled');

      var h3Attempts = 0;
      Uri? attemptedConnect;
      PageLoader.http3Enabled = true;
      PageLoader.http3HandshakeProvider =
          Tls13QuicHandshakeProvider.insecure(random: math.Random(21));
      PageLoader.http3ClientFactory = (
        connectUri,
        originUri, {
        required handshakeProvider,
        required timeout,
        required maxBodyBytes,
      }) async {
        h3Attempts++;
        attemptedConnect = connectUri;
        throw const HttpException('simulated h3 transport failure');
      };
      final decision =
          PageLoader.http3RouteDecisionFor(Uri.parse('$base/page'));
      expect(decision.useHttp3, isTrue);
      expect(decision.connectUri.toString(), 'https://127.0.0.1:8443');

      // h3 fails -> fallback HTTP/1.1 succeeds and marks failure backoff.
      loaded = await PageLoader.fetch(engine, '$base/page');
      expect(loaded.title, 'Fallback Page');
      expect(loaded.html, contains('fallback 2'));
      expect(hits, 2);
      expect(h3Attempts, 1);
      expect(attemptedConnect.toString(), 'https://127.0.0.1:8443');
      expect(
          PageLoader.http3RouteManager
              .isFailureBackedOff(Uri.parse('$base/page')),
          isTrue);
      expect(PageLoader.http3RouteDecisionFor(Uri.parse('$base/page')).reason,
          'failure-backoff');

      // While backed off, h3 is not attempted again.
      loaded = await PageLoader.fetch(engine, '$base/page');
      expect(loaded.html, contains('fallback 3'));
      expect(hits, 3);
      expect(h3Attempts, 1);
    });

    test('proxy configuration and non-https URLs never route to h3', () {
      PageLoader.http3Enabled = true;
      PageLoader.http3HandshakeProvider =
          Tls13QuicHandshakeProvider.insecure(random: math.Random(23));
      PageLoader.http3RouteManager.applyAltSvcHeader(
        Uri.parse('https://origin.test/'),
        'h3=":443"; ma=600',
      );
      expect(
          PageLoader.http3RouteDecisionFor(
                  Uri.parse('https://origin.test/path'))
              .useHttp3,
          isTrue);
      PageLoader.proxyOverride =
          const ProxyConfig(httpsProxy: 'http://127.0.0.1:8888');
      final proxied =
          PageLoader.http3RouteDecisionFor(Uri.parse('https://origin.test/path'));
      expect(proxied.useHttp3, isFalse);
      expect(proxied.reason, 'proxy');
      PageLoader.proxyOverride = ProxyConfig.direct;
      final plain =
          PageLoader.http3RouteDecisionFor(Uri.parse('http://origin.test/path'));
      expect(plain.useHttp3, isFalse);
      expect(plain.reason, 'non-https');
    });
  });
}

Future<({SecurityContext context, Directory dir})>
    _createSelfSignedContext() async {
  final dir = Directory.systemTemp.createTempSync('rb_h3_tls_');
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

// ---------------------------------------------------------------------------
// OpenSSL-generated PKI fixtures for pure-Dart X.509/TLS verification tests
// ---------------------------------------------------------------------------

bool _opensslAvailable() {
  try {
    final result = Process.runSync('openssl', <String>['version']);
    return result.exitCode == 0;
  } catch (_) {
    return false;
  }
}

ProcessResult _runOpenssl(List<String> args) {
  final result = Process.runSync('openssl', args);
  if (result.exitCode != 0) {
    throw StateError(
        'openssl ${args.join(' ')} failed (${result.exitCode}): ${result.stderr}');
  }
  return result;
}

Uint8List _readDerFromPem(String path) => X509Certificate.parsePem(
      File(path).readAsStringSync(),
    ).single.der;

void _generateKey(String kind, String path) {
  switch (kind) {
    case 'rsa':
      _runOpenssl(<String>['genrsa', '-out', path, '2048']);
      break;
    case 'ec':
      _runOpenssl(<String>[
        'ecparam',
        '-name',
        'prime256v1',
        '-genkey',
        '-noout',
        '-out',
        path,
      ]);
      break;
    case 'ed':
      _runOpenssl(<String>['genpkey', '-algorithm', 'Ed25519', '-out', path]);
      break;
    default:
      throw ArgumentError('unknown key kind $kind');
  }
}

List<String> _digestArgsForKind(String kind) =>
    kind == 'ed' ? const <String>[] : const <String>['-sha256'];

void _generateRoot(
  String kind,
  String keyPath,
  String certPath,
  String commonName,
) {
  _runOpenssl(<String>[
    'req',
    '-x509',
    '-new',
    '-key',
    keyPath,
    ..._digestArgsForKind(kind),
    '-days',
    '30',
    '-out',
    certPath,
    '-subj',
    '/CN=$commonName/O=RB',
    '-addext',
    'basicConstraints=critical,CA:TRUE',
    '-addext',
    'keyUsage=critical,keyCertSign,cRLSign',
    '-addext',
    'subjectKeyIdentifier=hash',
  ]);
}

void _generateCsr(String keyPath, String csrPath, String commonName) {
  _runOpenssl(<String>[
    'req',
    '-new',
    '-key',
    keyPath,
    '-out',
    csrPath,
    '-subj',
    '/CN=$commonName/O=RB',
  ]);
}

void _signCsr({
  required String kind,
  required String csrPath,
  required String caCertPath,
  required String caKeyPath,
  required String outPath,
  required String extPath,
  List<String> extra = const <String>[],
}) {
  _runOpenssl(<String>[
    'x509',
    '-req',
    '-in',
    csrPath,
    '-CA',
    caCertPath,
    '-CAkey',
    caKeyPath,
    '-CAcreateserial',
    '-out',
    outPath,
    ..._digestArgsForKind(kind),
    '-extfile',
    extPath,
    ...extra,
  ]);
}

/// Signs an already-expired certificate. OpenSSL >= 3.2 accepts
/// `-not_before`/`-not_after` on `x509 -req`; older 3.x releases only expose
/// explicit dates through `openssl ca -startdate/-enddate`, so fall back to a
/// temporary CA database there.
void _signExpiredCsr({
  required String kind,
  required String csrPath,
  required String caCertPath,
  required String caKeyPath,
  required String outPath,
  required String extPath,
  required String notBefore,
  required String notAfter,
}) {
  final probe = Process.runSync('openssl', <String>['x509', '-help']);
  final help = '${probe.stdout}\n${probe.stderr}';
  if (help.contains('-not_before')) {
    _signCsr(
      kind: kind,
      csrPath: csrPath,
      caCertPath: caCertPath,
      caKeyPath: caKeyPath,
      outPath: outPath,
      extPath: extPath,
      extra: <String>['-not_before', notBefore, '-not_after', notAfter],
    );
    return;
  }
  final dir = File(csrPath).parent;
  final dbDir = Directory('${dir.path}/ca_db')..createSync(recursive: true);
  Directory('${dbDir.path}/newcerts').createSync(recursive: true);
  File('${dbDir.path}/index.txt').writeAsStringSync('');
  File('${dbDir.path}/serial').writeAsStringSync('1000\n');
  final configPath = '${dbDir.path}/openssl.cnf';
  File(configPath).writeAsStringSync('''
[ca]
default_ca = CA_default
[CA_default]
dir = ${dbDir.path}
database = \$dir/index.txt
new_certs_dir = \$dir/newcerts
certificate = $caCertPath
private_key = $caKeyPath
serial = \$dir/serial
default_md = sha256
policy = policy_any
[policy_any]
commonName = supplied
''');
  _runOpenssl(<String>[
    'ca',
    '-batch',
    '-config',
    configPath,
    '-in',
    csrPath,
    '-out',
    outPath,
    '-startdate',
    notBefore,
    '-enddate',
    notAfter,
    '-extfile',
    extPath,
    '-notext',
  ]);
}

const String _leafExt = '''
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:example.test,DNS:*.example.test,IP:127.0.0.1
authorityKeyIdentifier=keyid,issuer
subjectKeyIdentifier=hash
''';

const String _wrongHostExt = '''
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:wrong.test
authorityKeyIdentifier=keyid,issuer
subjectKeyIdentifier=hash
''';

const String _clientOnlyExt = '''
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth
subjectAltName=DNS:example.test,IP:127.0.0.1
authorityKeyIdentifier=keyid,issuer
subjectKeyIdentifier=hash
''';

const String _intermediateExt = '''
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
''';

class _TestCertBundle {
  final String kind;
  final int signatureScheme;
  final Uint8List rootDer;
  final Uint8List leafDer;
  final List<Uint8List> chainDer;
  final String leafKeyPath;
  final String rootCertPath;

  const _TestCertBundle({
    required this.kind,
    required this.signatureScheme,
    required this.rootDer,
    required this.leafDer,
    required this.chainDer,
    required this.leafKeyPath,
    required this.rootCertPath,
  });
}

class _TestPki {
  final Directory dir;
  final Map<String, _TestCertBundle> bundles;
  final Uint8List expiredLeafDer;
  final Uint8List wrongHostLeafDer;
  final Uint8List clientOnlyLeafDer;

  const _TestPki({
    required this.dir,
    required this.bundles,
    required this.expiredLeafDer,
    required this.wrongHostLeafDer,
    required this.clientOnlyLeafDer,
  });

  void dispose() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

_TestPki _generateTestPki() {
  final dir = Directory.systemTemp.createTempSync('rb_h3_x509_');
  final path = (String name) => '${dir.path}/$name';
  File(path('leaf.ext')).writeAsStringSync(_leafExt);
  File(path('wrong_host.ext')).writeAsStringSync(_wrongHostExt);
  File(path('client_only.ext')).writeAsStringSync(_clientOnlyExt);
  File(path('int.ext')).writeAsStringSync(_intermediateExt);

  final bundles = <String, _TestCertBundle>{};

  // EC P-256 root -> leaf.
  _generateKey('ec', path('ec_root.key'));
  _generateRoot('ec', path('ec_root.key'), path('ec_root.pem'), 'Test EC Root');
  _generateKey('ec', path('ec_leaf.key'));
  _generateCsr(path('ec_leaf.key'), path('ec_leaf.csr'), 'example.test');
  _signCsr(
    kind: 'ec',
    csrPath: path('ec_leaf.csr'),
    caCertPath: path('ec_root.pem'),
    caKeyPath: path('ec_root.key'),
    outPath: path('ec_leaf.pem'),
    extPath: path('leaf.ext'),
  );
  final ecRootDer = _readDerFromPem(path('ec_root.pem'));
  final ecLeafDer = _readDerFromPem(path('ec_leaf.pem'));
  bundles['ec'] = _TestCertBundle(
    kind: 'ec',
    signatureScheme: Tls13Constants.signatureEcdsaSecp256r1Sha256,
    rootDer: ecRootDer,
    leafDer: ecLeafDer,
    chainDer: <Uint8List>[ecLeafDer],
    leafKeyPath: path('ec_leaf.key'),
    rootCertPath: path('ec_root.pem'),
  );

  // Ed25519 root -> leaf.
  _generateKey('ed', path('ed_root.key'));
  _generateRoot('ed', path('ed_root.key'), path('ed_root.pem'), 'Test Ed Root');
  _generateKey('ed', path('ed_leaf.key'));
  _generateCsr(path('ed_leaf.key'), path('ed_leaf.csr'), 'example.test');
  _signCsr(
    kind: 'ed',
    csrPath: path('ed_leaf.csr'),
    caCertPath: path('ed_root.pem'),
    caKeyPath: path('ed_root.key'),
    outPath: path('ed_leaf.pem'),
    extPath: path('leaf.ext'),
  );
  final edRootDer = _readDerFromPem(path('ed_root.pem'));
  final edLeafDer = _readDerFromPem(path('ed_leaf.pem'));
  bundles['ed'] = _TestCertBundle(
    kind: 'ed',
    signatureScheme: Tls13Constants.signatureEd25519,
    rootDer: edRootDer,
    leafDer: edLeafDer,
    chainDer: <Uint8List>[edLeafDer],
    leafKeyPath: path('ed_leaf.key'),
    rootCertPath: path('ed_root.pem'),
  );

  // RSA root -> intermediate CA -> leaf (depth 2 chain).
  _generateKey('rsa', path('rsa_root.key'));
  _generateRoot(
      'rsa', path('rsa_root.key'), path('rsa_root.pem'), 'Test RSA Root');
  _generateKey('rsa', path('rsa_int.key'));
  _generateCsr(path('rsa_int.key'), path('rsa_int.csr'), 'Test RSA Intermediate');
  _signCsr(
    kind: 'rsa',
    csrPath: path('rsa_int.csr'),
    caCertPath: path('rsa_root.pem'),
    caKeyPath: path('rsa_root.key'),
    outPath: path('rsa_int.pem'),
    extPath: path('int.ext'),
  );
  _generateKey('rsa', path('rsa_leaf.key'));
  _generateCsr(path('rsa_leaf.key'), path('rsa_leaf.csr'), 'example.test');
  _signCsr(
    kind: 'rsa',
    csrPath: path('rsa_leaf.csr'),
    caCertPath: path('rsa_int.pem'),
    caKeyPath: path('rsa_int.key'),
    outPath: path('rsa_leaf.pem'),
    extPath: path('leaf.ext'),
  );
  final rsaRootDer = _readDerFromPem(path('rsa_root.pem'));
  final rsaIntDer = _readDerFromPem(path('rsa_int.pem'));
  final rsaLeafDer = _readDerFromPem(path('rsa_leaf.pem'));
  bundles['rsa'] = _TestCertBundle(
    kind: 'rsa',
    signatureScheme: Tls13Constants.signatureRsaPssRsaeSha256,
    rootDer: rsaRootDer,
    leafDer: rsaLeafDer,
    chainDer: <Uint8List>[rsaLeafDer, rsaIntDer],
    leafKeyPath: path('rsa_leaf.key'),
    rootCertPath: path('rsa_root.pem'),
  );

  // Negative variants signed by the RSA root.
  _generateKey('rsa', path('expired.key'));
  _generateCsr(path('expired.key'), path('expired.csr'), 'example.test');
  _signExpiredCsr(
    kind: 'rsa',
    csrPath: path('expired.csr'),
    caCertPath: path('rsa_root.pem'),
    caKeyPath: path('rsa_root.key'),
    outPath: path('expired.pem'),
    extPath: path('leaf.ext'),
    notBefore: '20200101000000Z',
    notAfter: '20200102000000Z',
  );

  _generateKey('rsa', path('wrong_host.key'));
  _generateCsr(path('wrong_host.key'), path('wrong_host.csr'), 'wrong.test');
  _signCsr(
    kind: 'rsa',
    csrPath: path('wrong_host.csr'),
    caCertPath: path('rsa_root.pem'),
    caKeyPath: path('rsa_root.key'),
    outPath: path('wrong_host.pem'),
    extPath: path('wrong_host.ext'),
  );

  _generateKey('rsa', path('client_only.key'));
  _generateCsr(path('client_only.key'), path('client_only.csr'), 'example.test');
  _signCsr(
    kind: 'rsa',
    csrPath: path('client_only.csr'),
    caCertPath: path('rsa_root.pem'),
    caKeyPath: path('rsa_root.key'),
    outPath: path('client_only.pem'),
    extPath: path('client_only.ext'),
  );

  return _TestPki(
    dir: dir,
    bundles: bundles,
    expiredLeafDer: _readDerFromPem(path('expired.pem')),
    wrongHostLeafDer: _readDerFromPem(path('wrong_host.pem')),
    clientOnlyLeafDer: _readDerFromPem(path('client_only.pem')),
  );
}

int _opensslSignCounter = 0;

Uint8List _opensslSignData(
  String dir,
  String keyPath,
  int signatureScheme,
  Uint8List content,
) {
  final id = _opensslSignCounter++;
  final inPath = '$dir/sign_$id.bin';
  final outPath = '$dir/sign_$id.sig';
  File(inPath).writeAsBytesSync(content);
  try {
    switch (signatureScheme) {
      case Tls13Constants.signatureRsaPkcs1Sha256:
        _runOpenssl(<String>[
          'dgst',
          '-sha256',
          '-sign',
          keyPath,
          '-out',
          outPath,
          inPath,
        ]);
        break;
      case Tls13Constants.signatureRsaPssRsaeSha256:
        _runOpenssl(<String>[
          'dgst',
          '-sha256',
          '-sigopt',
          'rsa_padding_mode:pss',
          '-sigopt',
          'rsa_pss_saltlen:32',
          '-sign',
          keyPath,
          '-out',
          outPath,
          inPath,
        ]);
        break;
      case Tls13Constants.signatureEcdsaSecp256r1Sha256:
        _runOpenssl(<String>[
          'dgst',
          '-sha256',
          '-sign',
          keyPath,
          '-out',
          outPath,
          inPath,
        ]);
        break;
      case Tls13Constants.signatureEd25519:
        _runOpenssl(<String>[
          'pkeyutl',
          '-sign',
          '-inkey',
          keyPath,
          '-rawin',
          '-in',
          inPath,
          '-out',
          outPath,
        ]);
        break;
      default:
        throw ArgumentError('unsupported signature scheme $signatureScheme');
    }
    return File(outPath).readAsBytesSync();
  } finally {
    try {
      File(inPath).deleteSync();
    } catch (_) {}
    try {
      File(outPath).deleteSync();
    } catch (_) {}
  }
}

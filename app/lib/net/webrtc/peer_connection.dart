// RTCPeerConnection-compatible core state machine for the browser's WebRTC
// transport layer.
//
// Scope:
//   - connection state: new -> connecting -> connected -> disconnected/closed
//   - signaling state and local/remote SDP descriptions
//   - createOffer / createAnswer (SDP via `sdp.dart`), addIceCandidate and
//     trickle/local candidate event callbacks
//   - real ICE agent integration over an injectable [IceDatagramTransport]
//     (default real UDP via [UdpDatagramTransport])
//   - optional [DtlsHandshakeProvider] hook (a real [DtlsHandshakeEngine] can
//     be attached): DTLS records are exchanged over the nominated ICE pair
//     through the same UDP transport after connect; SRTP keying material is
//     exported through the RFC 5705 callback. The provider is not created
//     automatically, so callers can select local certificates and a peer
//     certificate verifier (for example pinning the remote SDP fingerprint).
//   - SRTP/SRTCP contexts can be constructed from exported DTLS-SRTP material
//     with `createSrtpSession` (AES-CM or AES-GCM profiles)
//   - minimal SCTP/DataChannel support: `createDataChannel` starts a DCEP
//     OPEN/ACK exchange over DTLS application data and exposes send/receive
//     callbacks (`onOpen`/`onMessage`/`onClose`) plus `onDataChannel`
//
// Limitations (documented in docs/webrtc.md): no media capture/codec
// pipeline, no page-JS binding in this file, the DTLS engine supports
// ECDSA P-256 CBC and AES-128-GCM suites (no RSA signing/ECDHE_RSA or
// SHA-384), SCTP has only basic congestion/flow control, and local SDP
// fingerprints default to a deterministic placeholder unless supplied in
// [PeerConnectionConfig].

import 'dart:async';
import 'dart:typed_data';

import 'dtls_handshake.dart';
import 'dtls_record.dart';
import 'ice.dart';
import 'sdp.dart';
import 'srtp.dart';
import 'sctp.dart';
import 'stun.dart';
import 'webrtc_crypto.dart';

class PeerConnectionException implements Exception {
  final String message;
  const PeerConnectionException(this.message);

  @override
  String toString() => 'PeerConnectionException: $message';
}

enum PeerConnectionState {
  newState,
  connecting,
  connected,
  disconnected,
  closed,
}

enum PeerSignalingState {
  stable,
  haveLocalOffer,
  haveRemoteOffer,
  haveLocalPrAnswer,
  haveRemotePrAnswer,
  closed,
}

class PeerConnectionConfig {
  /// True for the offerer / controlling ICE agent.
  final bool controlling;
  final String bindHost;
  final int bindPort;

  /// Injectable transport (for tests or custom sockets). When null the
  /// connection creates a [UdpDatagramTransport] bound to [bindHost]/[bindPort].
  final IceDatagramTransport? transport;

  final String? localUfrag;
  final String? localPassword;
  final int? tieBreaker;
  final String? localFingerprint;
  final int? sessionId;
  final List<String> mediaKinds;
  final List<int> srtpProfiles;
  final SdpDirection localCapability;
  final int localPreference;
  final Duration checkInterval;
  final Duration rto;
  final int maxRetries;

  PeerConnectionConfig({
    this.controlling = true,
    this.bindHost = '127.0.0.1',
    this.bindPort = 0,
    this.transport,
    this.localUfrag,
    this.localPassword,
    this.tieBreaker,
    this.localFingerprint,
    this.sessionId,
    List<String> mediaKinds = const <String>['audio', 'video'],
    List<int> srtpProfiles = const <int>[],
    this.localCapability = SdpDirection.sendrecv,
    this.localPreference = 65535,
    this.checkInterval = const Duration(milliseconds: 40),
    this.rto = const Duration(milliseconds: 150),
    this.maxRetries = 6,
  })  : mediaKinds = List<String>.from(mediaKinds),
        srtpProfiles = List<int>.from(srtpProfiles);
}

/// RTCPeerConnection-compatible transport core.
class PeerConnection {
  final PeerConnectionConfig config;

  PeerConnectionState _connectionState = PeerConnectionState.newState;
  PeerSignalingState _signalingState = PeerSignalingState.stable;
  IceConnectionState _iceConnectionState = IceConnectionState.newState;
  SdpSession? _localDescription;
  SdpSession? _remoteDescription;
  IceCandidatePair? _nominatedPair;
  late final String localUfrag;
  late final String localPwd;
  late final String localFingerprint;
  late final SdpOrigin _localOrigin;

  String? _remoteUfrag;
  String? _remotePwd;
  IceAgent? _agent;
  IceDatagramTransport? _transport;
  bool _iceStarted = false;
  bool _closed = false;
  bool _pendingLocalIsOffer = true;
  final List<IceCandidate> _pendingRemoteCandidates = <IceCandidate>[];
  final Set<String> _emittedCandidates = <String>{};

  DtlsHandshakeProvider? _dtlsProvider;
  StreamSubscription<DtlsRecord>? _dtlsOutboundSub;
  StreamSubscription<Uint8List>? _dtlsApplicationSub;
  bool _dtlsStarted = false;
  Future<void>? _dtlsStartFuture;

  SctpAssociation? _sctp;
  final List<Uint8List> _pendingSctpPackets = <Uint8List>[];

  // Event callbacks (mutable so callers can attach after construction).
  void Function(PeerConnectionState state)? onConnectionStateChange;
  void Function(PeerSignalingState state)? onSignalingStateChange;
  void Function(IceConnectionState state)? onIceConnectionStateChange;
  void Function(IceCandidate candidate)? onIceCandidate;
  void Function(IceCandidatePair pair)? onSelectedCandidatePairChange;
  void Function(List<int> data, StunAddress source)? onApplicationData;
  void Function(DataChannel channel)? onDataChannel;
  void Function(Object error)? onDtlsError;

  PeerConnection({
    required this.config,
    DtlsHandshakeProvider? dtlsProvider,
    this.onConnectionStateChange,
    this.onSignalingStateChange,
    this.onIceConnectionStateChange,
    this.onIceCandidate,
    this.onSelectedCandidatePairChange,
    this.onApplicationData,
    this.onDataChannel,
    this.onDtlsError,
  }) {
    final creds = (config.localUfrag != null && config.localPassword != null)
        ? IceCredentials(ufrag: config.localUfrag!, pwd: config.localPassword!)
        : IceCredentials.generate();
    localUfrag = creds.ufrag;
    localPwd = creds.pwd;
    localFingerprint = config.localFingerprint ?? _defaultFingerprint();
    _localOrigin = SdpOrigin(
      username: '-',
      sessionId: config.sessionId ??
          (DateTime.now().microsecondsSinceEpoch & 0xffffffff),
      sessionVersion: 1,
      address: config.bindHost,
    );
    if (dtlsProvider != null) _dtlsProvider = dtlsProvider;
  }

  static String _defaultFingerprint() {
    final bytes = deterministicBytes(32, 0x52574252);
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(':');
    return 'sha-256 $hex';
  }

  PeerConnectionState get connectionState => _connectionState;
  PeerSignalingState get signalingState => _signalingState;
  IceConnectionState get iceConnectionState => _iceConnectionState;
  SdpSession? get localDescription => _localDescription;
  SdpSession? get remoteDescription => _remoteDescription;

  /// The peer's session-level SDP fingerprint (from the remote description),
  /// suitable for constructing a `DtlsFingerprintCertificateVerifier`.
  SdpFingerprint? get remoteFingerprint => _remoteDescription?.fingerprint;
  List<int> get remoteSrtpProfiles =>
      _remoteDescription?.srtpProfiles ?? const <int>[];
  List<DataChannel> get dataChannels =>
      _sctp?.dataChannels ?? const <DataChannel>[];
  IceAgent? get iceAgent => _agent;
  IceCandidatePair? get selectedCandidatePair => _nominatedPair;
  List<IceCandidate> get localCandidates => List<IceCandidate>.unmodifiable(
      _agent?.localCandidates ?? const <IceCandidate>[]);
  List<IceCandidate> get remoteCandidates => List<IceCandidate>.unmodifiable(
      _agent?.remoteCandidates ?? const <IceCandidate>[]);
  bool get isClosed => _closed;

  void _setConnectionState(PeerConnectionState next) {
    if (_connectionState == next) return;
    _connectionState = next;
    onConnectionStateChange?.call(next);
  }

  void _setSignalingState(PeerSignalingState next) {
    if (_signalingState == next) return;
    _signalingState = next;
    onSignalingStateChange?.call(next);
  }

  IceAgent _ensureAgent() {
    final existing = _agent;
    if (existing != null) return existing;
    final transport = config.transport ??
        UdpDatagramTransport(
            bindHost: config.bindHost, bindPort: config.bindPort);
    _transport = transport;
    final agent = IceAgent(
      config: IceAgentConfig(
        role: config.controlling ? IceRole.controlling : IceRole.controlled,
        localUfrag: localUfrag,
        localPassword: localPwd,
        tieBreaker: config.tieBreaker,
        checkInterval: config.checkInterval,
        rto: config.rto,
        maxRetries: config.maxRetries,
        localPreference: config.localPreference,
      ),
      transport: transport,
      remoteUfrag: _remoteUfrag,
      remotePassword: _remotePwd,
    );
    agent.onIceConnectionStateChange = _handleIceState;
    agent.onNominatedPair = _handleNominatedPair;
    agent.onLocalCandidate = (candidate) {
      if (_emittedCandidates.add(
          '${candidate.type.name}:${candidate.address}:${candidate.port}')) {
        onIceCandidate?.call(candidate);
      }
    };
    agent.onNonStunDatagram = (datagram) {
      final provider = _dtlsProvider;
      if (provider != null) {
        provider.handleDatagram(datagram.data).catchError((Object e) {
          onDtlsError?.call(e);
        });
      }
      onApplicationData?.call(datagram.data, datagram.source);
    };
    _agent = agent;
    for (final c in _pendingRemoteCandidates) {
      agent.addRemoteCandidate(c);
    }
    _pendingRemoteCandidates.clear();
    return agent;
  }

  Future<IceCandidate> _ensureHostCandidate() async {
    final agent = _ensureAgent();
    final host = await agent.ensureHostCandidate();
    if (_emittedCandidates
        .add('${host.type.name}:${host.address}:${host.port}')) {
      onIceCandidate?.call(host);
    }
    return host;
  }

  void _handleIceState(IceConnectionState state) {
    _iceConnectionState = state;
    onIceConnectionStateChange?.call(state);
    if (_closed) return;
    if (state == IceConnectionState.checking) {
      if (_connectionState == PeerConnectionState.newState) {
        _setConnectionState(PeerConnectionState.connecting);
      }
    } else if (state == IceConnectionState.connected ||
        state == IceConnectionState.completed) {
      _setConnectionState(PeerConnectionState.connected);
      _startAttachedDtls();
    } else if (state == IceConnectionState.failed ||
        state == IceConnectionState.disconnected) {
      if (_connectionState == PeerConnectionState.connecting ||
          _connectionState == PeerConnectionState.connected) {
        _setConnectionState(PeerConnectionState.disconnected);
      }
    } else if (state == IceConnectionState.closed) {
      if (_connectionState != PeerConnectionState.closed) {
        _setConnectionState(PeerConnectionState.closed);
      }
    }
  }

  void _handleNominatedPair(IceCandidatePair pair) {
    _nominatedPair = pair;
    onSelectedCandidatePairChange?.call(pair);
    if (!_closed && _connectionState != PeerConnectionState.connected) {
      _setConnectionState(PeerConnectionState.connected);
    }
    _startAttachedDtls();
  }

  /// Creates an offer and binds the local ICE transport to obtain a host
  /// candidate. Does not set the local description; call
  /// [setLocalDescription] with the result.
  Future<SdpSession> createOffer({SdpDirection? direction}) async {
    _checkNotClosed();
    await _ensureHostCandidate();
    final offer = SdpOfferAnswer.createOffer(
      origin: _localOrigin,
      iceUfrag: localUfrag,
      icePwd: localPwd,
      fingerprint: localFingerprint,
      candidates: _agent!.localCandidates,
      kinds: config.mediaKinds,
      direction: direction ?? config.localCapability,
      srtpProfiles: config.srtpProfiles,
    );
    _pendingLocalIsOffer = true;
    return offer;
  }

  /// Creates an answer to [offer]. If [offer] is supplied it is also set as
  /// the remote description, matching the common
  /// `setRemoteDescription(offer); createAnswer()` flow.
  Future<SdpSession> createAnswer([dynamic offer]) async {
    _checkNotClosed();
    if (offer != null) {
      await setRemoteDescription(offer);
    }
    final remote = _remoteDescription;
    if (remote == null) {
      throw const PeerConnectionException(
        'createAnswer requires a remote offer description',
      );
    }
    await _ensureHostCandidate();
    final answer = SdpOfferAnswer.createAnswer(
      offer: remote,
      origin: _localOrigin,
      iceUfrag: localUfrag,
      icePwd: localPwd,
      fingerprint: localFingerprint,
      candidates: _agent!.localCandidates,
      localCapability: config.localCapability,
      srtpProfiles: config.srtpProfiles,
    );
    _pendingLocalIsOffer = false;
    return answer;
  }

  Future<void> setLocalDescription(dynamic description) async {
    _checkNotClosed();
    final parsed = _coerceDescription(description);
    _localDescription = parsed;
    _bumpOriginIfNeeded(parsed);
    if (_pendingLocalIsOffer) {
      _setSignalingState(_remoteDescription == null
          ? PeerSignalingState.haveLocalOffer
          : PeerSignalingState.stable);
    } else {
      _setSignalingState(PeerSignalingState.stable);
    }
    if (_remoteDescription != null) {
      await _startIceIfReady();
    }
  }

  Future<void> setRemoteDescription(dynamic description) async {
    _checkNotClosed();
    final parsed = _coerceDescription(description);
    _remoteDescription = parsed;
    _remoteUfrag = parsed.effectiveIceUfrag ?? _remoteUfrag;
    _remotePwd = parsed.effectiveIcePwd ?? _remotePwd;
    if (_agent != null && _remoteUfrag != null && _remotePwd != null) {
      _agent!.setRemoteCredentials(
        ufrag: _remoteUfrag!,
        password: _remotePwd!,
      );
    }
    final candidates = parsed.allIceCandidates;
    for (final c in candidates) {
      await addIceCandidate(c);
    }
    if (_localDescription == null) {
      _setSignalingState(PeerSignalingState.haveRemoteOffer);
    } else {
      _setSignalingState(PeerSignalingState.stable);
    }
    if (_localDescription != null) {
      await _startIceIfReady();
    }
  }

  /// Adds a remote ICE candidate (trickle or from a parsed SDP candidate).
  Future<void> addIceCandidate(dynamic candidate) async {
    _checkNotClosed();
    if (candidate == null) return;
    IceCandidate parsed;
    if (candidate is IceCandidate) {
      parsed = candidate;
    } else if (candidate is String) {
      if (candidate.trim().isEmpty) return;
      parsed = IceCandidate.parse(candidate);
    } else {
      throw PeerConnectionException(
        'unsupported candidate type: ${candidate.runtimeType}',
      );
    }
    final agent = _agent;
    if (agent != null) {
      agent.addRemoteCandidate(parsed);
    } else {
      for (final c in _pendingRemoteCandidates) {
        if (c.address == parsed.address &&
            c.port == parsed.port &&
            c.component == parsed.component) {
          return;
        }
      }
      _pendingRemoteCandidates.add(parsed);
    }
  }

  Future<void> _startIceIfReady() async {
    if (_closed || _iceStarted) return;
    if (_localDescription == null || _remoteDescription == null) return;
    if (_remoteUfrag == null || _remotePwd == null) {
      throw const PeerConnectionException(
        'remote description is missing ice-ufrag / ice-pwd',
      );
    }
    final agent = _ensureAgent();
    agent.setRemoteCredentials(ufrag: _remoteUfrag!, password: _remotePwd!);
    await agent.ensureHostCandidate();
    _iceStarted = true;
    _setConnectionState(PeerConnectionState.connecting);
    await agent.start();
  }

  /// Attaches a DTLS handshake provider. Outbound DTLS records are sent to
  /// the nominated ICE pair's remote address; inbound non-STUN datagrams are
  /// delivered to [DtlsHandshakeProvider.handleDatagram].
  Future<void> attachDtlsProvider(DtlsHandshakeProvider provider) async {
    if (_closed) {
      throw const PeerConnectionException('connection is closed');
    }
    if (_dtlsProvider != null) {
      throw const PeerConnectionException(
          'a DTLS provider is already attached');
    }
    _dtlsProvider = provider;
    await _dtlsOutboundSub?.cancel();
    _dtlsOutboundSub = provider.outboundRecords.listen((record) {
      _sendRawToPeer(record.encode());
    });
    await _dtlsApplicationSub?.cancel();
    _dtlsApplicationSub = null;
    if (provider is DtlsHandshakeEngine) {
      _dtlsApplicationSub = provider.applicationData.listen((data) {
        _handleDtlsApplicationData(data);
      });
      provider.completed.then((_) {
        if (!_closed && provider.state == DtlsHandshakeState.connected) {
          _handleDtlsConnected();
        }
      });
    }
    if (_connectionState == PeerConnectionState.connected) {
      await _startAttachedDtls();
    }
  }

  SctpAssociation _ensureSctp() {
    final existing = _sctp;
    if (existing != null) return existing;
    final provider = _dtlsProvider;
    final isClient = provider == null
        ? config.controlling
        : provider.role == DtlsRole.client;
    final association = SctpAssociation(
      isClient: isClient,
      onSend: _sendSctpPacket,
      onDataChannel: (channel) {
        onDataChannel?.call(channel);
      },
    );
    _sctp = association;
    return association;
  }

  void _handleDtlsConnected() {
    if (_closed) return;
    final provider = _dtlsProvider;
    if (provider is! DtlsHandshakeEngine) return;
    final association = _ensureSctp();
    if (provider.role == DtlsRole.client &&
        association.state == SctpState.closed) {
      association.start();
    }
    _flushPendingSctpPackets();
  }

  void _handleDtlsApplicationData(Uint8List data) {
    if (_closed) return;
    final association = _ensureSctp();
    try {
      association.handlePacket(data);
    } on Object catch (error) {
      onDtlsError?.call(error);
    }
  }

  void _sendSctpPacket(Uint8List packet) {
    if (_closed) return;
    final provider = _dtlsProvider;
    if (provider is DtlsHandshakeEngine &&
        provider.state == DtlsHandshakeState.connected) {
      provider.sendApplicationData(packet).catchError((Object error) {
        onDtlsError?.call(error);
      });
    } else {
      _pendingSctpPackets.add(Uint8List.fromList(packet));
    }
  }

  void _flushPendingSctpPackets() {
    if (_pendingSctpPackets.isEmpty) return;
    final provider = _dtlsProvider;
    if (provider is! DtlsHandshakeEngine ||
        provider.state != DtlsHandshakeState.connected) {
      return;
    }
    final pending = List<Uint8List>.from(_pendingSctpPackets);
    _pendingSctpPackets.clear();
    for (final packet in pending) {
      provider.sendApplicationData(packet).catchError((Object error) {
        onDtlsError?.call(error);
      });
    }
  }

  /// Creates a WebRTC DataChannel over SCTP/DTLS. If the DTLS handshake is
  /// not complete yet the channel is queued and its DCEP OPEN is sent once
  /// SCTP becomes established.
  DataChannel createDataChannel(
    String label, {
    String protocol = '',
    bool ordered = true,
    int? maxPacketLifeTime,
    int? maxRetransmits,
    int priority = 0,
  }) {
    _checkNotClosed();
    final sctp = _ensureSctp();
    final channel = sctp.createDataChannel(
      label: label,
      protocol: protocol,
      ordered: ordered,
      maxPacketLifeTime: maxPacketLifeTime,
      maxRetransmits: maxRetransmits,
      priority: priority,
    );
    final provider = _dtlsProvider;
    if (provider is DtlsHandshakeEngine &&
        provider.state == DtlsHandshakeState.connected &&
        provider.role == DtlsRole.client &&
        sctp.state == SctpState.closed) {
      sctp.start();
      _flushPendingSctpPackets();
    }
    return channel;
  }

  Future<void> _startAttachedDtls() async {
    final provider = _dtlsProvider;
    if (provider == null || _dtlsStarted || _closed) return;
    _dtlsStarted = true;
    final future = provider.start().catchError((Object e) {
      onDtlsError?.call(e);
    });
    _dtlsStartFuture = future;
    await future;
  }

  void _sendRawToPeer(List<int> data) {
    final pair = _nominatedPair ?? _agent?.nominatedPair;
    final transport = _transport;
    if (pair == null || transport == null) return;
    transport
        .send(data, StunAddress(pair.remote.address, pair.remote.port))
        .catchError((Object e) {
      onDtlsError?.call(e);
    });
  }

  /// Exports keying material from the attached DTLS provider (RFC 5705).
  /// For DTLS-SRTP call with [dtlsSrtpExporterLabel].
  Future<Uint8List> exportKeyingMaterial(
    String label,
    List<int> context,
    int length,
  ) async {
    final provider = _dtlsProvider;
    if (provider == null) {
      throw const PeerConnectionException('no DTLS provider attached');
    }
    await _dtlsStartFuture;
    return provider.exportKeyingMaterial(label, context, length);
  }

  /// Convenience: exports DTLS-SRTP key material and constructs a local SRTP
  /// session for [role] (client write keys when this peer is the DTLS client,
  /// server write keys otherwise), using the async provider exporter hook.
  Future<SrtpSession> createSrtpSession({
    required DtlsRole role,
    SrtpProtectionProfile profile = SrtpProtectionProfile.aesCm128HmacSha1_80,
  }) async {
    final keyLen = profile.masterKeyLength;
    final saltLen = profile.masterSaltLength;
    final total = 2 * keyLen + 2 * saltLen;
    final material = await exportKeyingMaterial(
      dtlsSrtpExporterLabel,
      const <int>[],
      total,
    );
    final clientKey = material.sublist(0, keyLen);
    final serverKey = material.sublist(keyLen, 2 * keyLen);
    final clientSalt = material.sublist(2 * keyLen, 2 * keyLen + saltLen);
    final serverSalt =
        material.sublist(2 * keyLen + saltLen, 2 * keyLen + 2 * saltLen);
    final key = role == DtlsRole.client ? clientKey : serverKey;
    final salt = role == DtlsRole.client ? clientSalt : serverSalt;
    return SrtpSession(masterKey: key, masterSalt: salt, profile: profile);
  }

  /// Simulates network loss and moves the connection to disconnected.
  void markDisconnected() {
    if (_closed) return;
    if (_agent != null) {
      _agent!.markDisconnected();
    } else {
      _setConnectionState(PeerConnectionState.disconnected);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _dtlsOutboundSub?.cancel();
    _dtlsOutboundSub = null;
    await _dtlsApplicationSub?.cancel();
    _dtlsApplicationSub = null;
    _sctp?.close();
    _sctp = null;
    _pendingSctpPackets.clear();
    final provider = _dtlsProvider;
    if (provider != null) {
      try {
        await provider.close();
      } on Object {
        // Closing is best-effort.
      }
    }
    await _agent?.close();
    _agent = null;
    _setConnectionState(PeerConnectionState.closed);
    _setSignalingState(PeerSignalingState.closed);
  }

  void _checkNotClosed() {
    if (_closed) {
      throw const PeerConnectionException('connection is closed');
    }
  }

  SdpSession _coerceDescription(dynamic description) {
    if (description is SdpSession) return description;
    if (description is String) return SdpSession.parse(description);
    throw PeerConnectionException(
      'unsupported description type: ${description.runtimeType}',
    );
  }

  void _bumpOriginIfNeeded(SdpSession description) {
    // Keep session version stable for deterministic tests; only assign the
    // local origin if the caller passed a description with a foreign one.
    if (description.origin.sessionId == _localOrigin.sessionId) {
      description.origin = _localOrigin;
    }
  }
}

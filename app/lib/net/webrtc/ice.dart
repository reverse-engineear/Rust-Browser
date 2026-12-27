// ICE (RFC 8445) agent, candidate/pair checklist and UDP datagram transport.
//
// Implemented:
//   - host / srflx / prflx / relay candidate model with RFC 8445 priority
//     and foundation computation, SDP `candidate:` parse/serialize
//   - candidate-pair checklist with pair priority ordering and per-foundation
//     frozen/waiting/in-progress/succeeded/failed state machine
//   - controlling / controlled roles, short-term STUN credential connectivity
//     checks, role-conflict 487 handling, retransmission/timeout budget
//   - regular nomination (controlling sends USE-CANDIDATE; controlled accepts
//     USE-CANDIDATE), peer-reflexive learning and srflx local learning
//   - injectable [IceDatagramTransport] plus a real `RawDatagramSocket`
//     implementation ([UdpDatagramTransport]) for loopback / real UDP
//
// TURN relay allocation is not driven by the agent automatically; the wire
// builders/parsers for Allocate, CreatePermission, ChannelBind, Send/Data and
// Allocate responses live in `stun.dart`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'stun.dart';
import 'webrtc_crypto.dart';

class IceException implements Exception {
  final String message;
  const IceException(this.message);

  @override
  String toString() => 'IceException: $message';
}

enum IceRole { controlling, controlled }

enum IceCandidateType { host, srflx, prflx, relay }

enum IceCandidatePairState { frozen, waiting, inProgress, succeeded, failed }

enum IceConnectionState {
  newState,
  checking,
  connected,
  completed,
  disconnected,
  failed,
  closed,
}

/// ICE username fragment + password pair.
class IceCredentials {
  final String ufrag;
  final String pwd;

  const IceCredentials({required this.ufrag, required this.pwd});

  static IceCredentials generate({
    int ufragBytes = 6,
    int pwdBytes = 18,
  }) {
    String token(int bytes) =>
        base64Url.encode(randomBytes(bytes)).replaceAll('=', '');
    return IceCredentials(ufrag: token(ufragBytes), pwd: token(pwdBytes));
  }
}

/// An ICE candidate as signaled in SDP `a=candidate:` lines.
class IceCandidate {
  final String foundation;
  final int component;
  final String transport;
  final int priority;
  final String address;
  final int port;
  final IceCandidateType type;
  final String? relatedAddress;
  final int? relatedPort;
  final int? generation;
  final String? ufrag;
  final double? networkCost;

  const IceCandidate({
    required this.foundation,
    required this.component,
    required this.transport,
    required this.priority,
    required this.address,
    required this.port,
    required this.type,
    this.relatedAddress,
    this.relatedPort,
    this.generation,
    this.ufrag,
    this.networkCost,
  });

  /// RFC 8445 Section 5.1.2.1 candidate priority:
  /// `(2^24)*typePreference + (2^8)*localPreference + (256 - component)`.
  static int computePriority({
    required IceCandidateType type,
    int component = 1,
    int localPreference = 65535,
  }) {
    const typePreference = <IceCandidateType, int>{
      IceCandidateType.host: 126,
      IceCandidateType.prflx: 110,
      IceCandidateType.srflx: 100,
      IceCandidateType.relay: 0,
    };
    if (component < 1 || component > 256) {
      throw const IceException('component must be in 1..256');
    }
    return (typePreference[type]! << 24) +
        ((localPreference & 0xffff) << 8) +
        (256 - component);
  }

  /// Foundation derived from candidate type, base address/port and transport.
  /// The result is an 8-character lowercase hex CRC-32 string (valid ice-char).
  static String computeFoundation({
    required IceCandidateType type,
    required String baseAddress,
    required int basePort,
    String protocol = 'udp',
  }) {
    final input =
        '${type.name} ${baseAddress.toLowerCase()} $basePort ${protocol.toLowerCase()}';
    final crc = crc32(utf8.encode(input));
    return crc.toRadixString(16).padLeft(8, '0');
  }

  factory IceCandidate.host({
    required String address,
    required int port,
    int component = 1,
    String transport = 'udp',
    int localPreference = 65535,
    int? generation,
    String? ufrag,
    String? foundation,
  }) {
    return IceCandidate(
      foundation: foundation ??
          IceCandidate.computeFoundation(
            type: IceCandidateType.host,
            baseAddress: address,
            basePort: port,
            protocol: transport,
          ),
      component: component,
      transport: transport.toUpperCase(),
      priority: IceCandidate.computePriority(
        type: IceCandidateType.host,
        component: component,
        localPreference: localPreference,
      ),
      address: address,
      port: port,
      type: IceCandidateType.host,
      generation: generation,
      ufrag: ufrag,
    );
  }

  factory IceCandidate.serverReflexive({
    required String address,
    required int port,
    required String baseAddress,
    required int basePort,
    int component = 1,
    String transport = 'udp',
    int localPreference = 65535,
    int? generation,
    String? ufrag,
  }) {
    return IceCandidate(
      foundation: IceCandidate.computeFoundation(
        type: IceCandidateType.srflx,
        baseAddress: baseAddress,
        basePort: basePort,
        protocol: transport,
      ),
      component: component,
      transport: transport.toUpperCase(),
      priority: IceCandidate.computePriority(
        type: IceCandidateType.srflx,
        component: component,
        localPreference: localPreference,
      ),
      address: address,
      port: port,
      type: IceCandidateType.srflx,
      relatedAddress: baseAddress,
      relatedPort: basePort,
      generation: generation,
      ufrag: ufrag,
    );
  }

  factory IceCandidate.relay({
    required String address,
    required int port,
    required String baseAddress,
    required int basePort,
    int component = 1,
    String transport = 'udp',
    int localPreference = 65535,
    int? generation,
    String? ufrag,
  }) {
    return IceCandidate(
      foundation: IceCandidate.computeFoundation(
        type: IceCandidateType.relay,
        baseAddress: baseAddress,
        basePort: basePort,
        protocol: transport,
      ),
      component: component,
      transport: transport.toUpperCase(),
      priority: IceCandidate.computePriority(
        type: IceCandidateType.relay,
        component: component,
        localPreference: localPreference,
      ),
      address: address,
      port: port,
      type: IceCandidateType.relay,
      relatedAddress: baseAddress,
      relatedPort: basePort,
      generation: generation,
      ufrag: ufrag,
    );
  }

  String get typeName => type.name;

  /// Serializes the candidate without the leading `a=` for SDP attribute lines.
  String toSdpAttribute() {
    final sb = StringBuffer()
      ..write('candidate:')
      ..write('$foundation $component ${transport.toLowerCase()} $priority ')
      ..write('$address $port typ ${type.name}');
    if (relatedAddress != null) {
      sb.write(' raddr $relatedAddress');
      if (relatedPort != null) sb.write(' rport $relatedPort');
    }
    if (generation != null) sb.write(' generation $generation');
    if (ufrag != null) sb.write(' ufrag $ufrag');
    final nc = networkCost;
    if (nc != null) {
      sb.write(
        ' network-cost ${nc == nc.roundToDouble() ? nc.toInt() : nc}',
      );
    }
    return sb.toString();
  }

  /// Full SDP attribute line (`a=candidate:...`).
  String toSdpLine() => 'a=${toSdpAttribute()}';

  /// Parses a `candidate:` attribute value, accepting an optional leading
  /// `a=` and `candidate:` prefix.
  static IceCandidate parse(String input) {
    var text = input.trim();
    if (text.startsWith('a=')) text = text.substring(2).trim();
    if (text.startsWith('candidate:')) {
      text = text.substring('candidate:'.length).trim();
    }
    final tokens = text.split(RegExp(r'\s+'));
    if (tokens.length < 8) {
      throw IceException('candidate too short: $input');
    }
    final foundation = tokens[0];
    final component = int.tryParse(tokens[1]);
    final transport = tokens[2];
    final priority = int.tryParse(tokens[3]);
    final address = tokens[4];
    final port = int.tryParse(tokens[5]);
    if (tokens[6] != 'typ') {
      throw IceException('expected "typ" in candidate: $input');
    }
    final typeName = tokens[7];
    IceCandidateType? type;
    for (final t in IceCandidateType.values) {
      if (t.name == typeName) type = t;
    }
    if (component == null ||
        priority == null ||
        port == null ||
        type == null ||
        component < 1 ||
        port < 0 ||
        port > 65535) {
      throw IceException('invalid candidate fields: $input');
    }
    final addr = InternetAddress.tryParse(address);
    if (addr == null) {
      throw IceException('invalid candidate IP address: $address');
    }
    String? raddr;
    int? rport;
    int? generation;
    String? ufrag;
    double? networkCost;
    var i = 8;
    while (i + 1 < tokens.length) {
      final key = tokens[i];
      final value = tokens[i + 1];
      switch (key) {
        case 'raddr':
          raddr = value;
          break;
        case 'rport':
          rport = int.tryParse(value);
          break;
        case 'generation':
          generation = int.tryParse(value);
          break;
        case 'ufrag':
          ufrag = value;
          break;
        case 'network-cost':
          networkCost = double.tryParse(value);
          break;
        default:
          // Unknown extensions carry one value token; skip.
          break;
      }
      i += 2;
    }
    return IceCandidate(
      foundation: foundation,
      component: component,
      transport: transport.toUpperCase(),
      priority: priority,
      address: addr.address,
      port: port,
      type: type,
      relatedAddress: raddr,
      relatedPort: rport,
      generation: generation,
      ufrag: ufrag,
      networkCost: networkCost,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is IceCandidate &&
      other.foundation == foundation &&
      other.component == component &&
      other.transport == transport &&
      other.priority == priority &&
      other.address == address &&
      other.port == port &&
      other.type == type &&
      other.relatedAddress == relatedAddress &&
      other.relatedPort == relatedPort;

  @override
  int get hashCode => Object.hash(foundation, component, transport, priority,
      address, port, type, relatedAddress, relatedPort);

  @override
  String toString() => 'IceCandidate(${type.name} $address:$port '
      'priority=$priority foundation=$foundation)';
}

/// A candidate pair tracked by the ICE checklist.
class IceCandidatePair {
  final IceCandidate local;
  final IceCandidate remote;
  final String foundation;
  IceCandidatePairState state;
  int priority;
  int retransmissions;
  DateTime? lastSentAt;
  Uint8List? lastRequestBytes;
  bool nominated;
  bool nominationInFlight;

  IceCandidatePair({
    required this.local,
    required this.remote,
    required this.foundation,
    required this.priority,
    this.state = IceCandidatePairState.frozen,
    this.retransmissions = 0,
    this.lastSentAt,
    this.lastRequestBytes,
    this.nominated = false,
    this.nominationInFlight = false,
  });

  /// RFC 8445 Section 6.1.2.3 pair priority formula. [role] is the local
  /// agent's role; G is the controlling candidate's priority and D the
  /// controlled candidate's priority.
  static int computePriority(
    IceCandidate local,
    IceCandidate remote,
    IceRole role,
  ) {
    final g = role == IceRole.controlling ? local.priority : remote.priority;
    final d = role == IceRole.controlling ? remote.priority : local.priority;
    final minP = g < d ? g : d;
    final maxP = g > d ? g : d;
    return (minP * 0x100000000) + (2 * maxP) + (g > d ? 1 : 0);
  }

  bool matchesEndpoint(StunAddress source) =>
      remote.address == source.host && remote.port == source.port;

  @override
  String toString() => 'IcePair(${local.address}:${local.port} -> '
      '${remote.address}:${remote.port}, ${state.name}, '
      'priority=$priority${nominated ? ', nominated' : ''})';
}

/// Ordered checklist of candidate pairs for one ICE stream.
class IceChecklist {
  IceRole role;
  final List<IceCandidatePair> pairs = <IceCandidatePair>[];

  IceChecklist({required this.role});

  /// Adds a pair if an equivalent address pair is not already present.
  IceCandidatePair addPair(IceCandidate local, IceCandidate remote) {
    for (final existing in pairs) {
      if (existing.local.address == local.address &&
          existing.local.port == local.port &&
          existing.remote.address == remote.address &&
          existing.remote.port == remote.port &&
          existing.local.component == local.component &&
          existing.remote.component == remote.component &&
          existing.local.transport == local.transport &&
          existing.remote.transport == remote.transport) {
        return existing;
      }
    }
    final pair = IceCandidatePair(
      local: local,
      remote: remote,
      foundation: '${local.foundation}:${remote.foundation}',
      priority: IceCandidatePair.computePriority(local, remote, role),
    );
    pairs.add(pair);
    return pair;
  }

  /// All pairs sorted by descending pair priority.
  List<IceCandidatePair> get orderedPairs {
    final sorted = List<IceCandidatePair>.from(pairs);
    sorted.sort((a, b) {
      final c = b.priority.compareTo(a.priority);
      if (c != 0) return c;
      final ra = '${a.remote.address}:${a.remote.port}';
      final rb = '${b.remote.address}:${b.remote.port}';
      return ra.compareTo(rb);
    });
    return sorted;
  }

  /// Unfreezes the highest-priority frozen pair of each foundation that does
  /// not already have a waiting / in-progress / succeeded pair.
  void activate() {
    final groups = <String, List<IceCandidatePair>>{};
    for (final p in pairs) {
      groups.putIfAbsent(p.foundation, () => <IceCandidatePair>[]).add(p);
    }
    for (final group in groups.values) {
      final hasActive = group.any((p) =>
          p.state == IceCandidatePairState.waiting ||
          p.state == IceCandidatePairState.inProgress ||
          p.state == IceCandidatePairState.succeeded);
      if (hasActive) continue;
      IceCandidatePair? best;
      for (final p in group) {
        if (p.state != IceCandidatePairState.frozen) continue;
        if (best == null || p.priority > best.priority) best = p;
      }
      if (best != null) best.state = IceCandidatePairState.waiting;
    }
  }

  /// Initial setup: all pairs start frozen and [activate] unfreezes one pair
  /// per foundation.
  void initialize() {
    for (final p in pairs) {
      p.state = IceCandidatePairState.frozen;
    }
    activate();
  }

  IceCandidatePair? nextWaiting() {
    IceCandidatePair? best;
    for (final p in pairs) {
      if (p.state != IceCandidatePairState.waiting) continue;
      if (best == null || p.priority > best.priority) best = p;
    }
    return best;
  }

  void markFailed(IceCandidatePair pair) {
    pair.state = IceCandidatePairState.failed;
    pair.nominated = false;
    pair.nominationInFlight = false;
    activate();
  }

  void markSucceeded(IceCandidatePair pair) {
    pair.state = IceCandidatePairState.succeeded;
    pair.retransmissions = 0;
    pair.lastRequestBytes = null;
  }

  /// Recomputes all pair priorities after a role change.
  void updateRole(IceRole newRole) {
    role = newRole;
    for (final p in pairs) {
      p.priority = IceCandidatePair.computePriority(p.local, p.remote, role);
    }
  }

  List<IceCandidatePair> get succeededPairs => orderedPairs
      .where((p) => p.state == IceCandidatePairState.succeeded)
      .toList(growable: false);

  IceCandidatePair? get nominatedPair {
    for (final p in pairs) {
      if (p.nominated && p.state == IceCandidatePairState.succeeded) return p;
    }
    return null;
  }

  bool get allPairsFailed =>
      pairs.isNotEmpty &&
      pairs.every((p) => p.state == IceCandidatePairState.failed);
}

/// A received UDP datagram and its source endpoint.
class IceDatagram {
  final Uint8List data;
  final StunAddress source;

  IceDatagram(List<int> data, this.source) : data = Uint8List.fromList(data);
}

/// Abstraction over the datagram transport used by [IceAgent]. Tests can
/// inject an in-memory transport; production uses [UdpDatagramTransport].
abstract class IceDatagramTransport {
  Future<void> bind();
  String? get boundAddress;
  int? get boundPort;

  /// Address to advertise in candidates (loopback instead of 0.0.0.0).
  String? get candidateAddress => boundAddress;

  Future<void> send(List<int> data, StunAddress destination);
  Stream<IceDatagram> get datagrams;
  Future<void> close();
}

/// Real UDP transport backed by `dart:io` [RawDatagramSocket].
class UdpDatagramTransport implements IceDatagramTransport {
  final String bindHost;
  final int bindPort;
  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _subscription;
  final StreamController<IceDatagram> _controller =
      StreamController<IceDatagram>.broadcast();
  bool _bound = false;

  UdpDatagramTransport({
    this.bindHost = '127.0.0.1',
    this.bindPort = 0,
  });

  @override
  Future<void> bind() async {
    if (_bound) return;
    final addr = InternetAddress.tryParse(bindHost);
    if (addr == null) {
      throw IceException('invalid bind address: $bindHost');
    }
    final socket = await RawDatagramSocket.bind(addr, bindPort);
    socket.broadcastEnabled = true;
    _socket = socket;
    _bound = true;
    _subscription = socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        while (true) {
          final d = socket.receive();
          if (d == null) break;
          if (!_controller.isClosed) {
            _controller.add(
              IceDatagram(d.data, StunAddress(d.address.address, d.port)),
            );
          }
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_controller.isClosed) _controller.addError(error, stack);
      },
    );
  }

  @override
  String? get boundAddress => _socket?.address.address;

  @override
  int? get boundPort => _socket?.port;

  @override
  Stream<IceDatagram> get datagrams => _controller.stream;

  @override
  String? get candidateAddress {
    final addr = boundAddress;
    if (addr == null) return null;
    if (addr == '0.0.0.0') return '127.0.0.1';
    if (addr == '::') return '::1';
    return addr;
  }

  @override
  Future<void> send(List<int> data, StunAddress destination) async {
    final socket = _socket;
    if (socket == null) throw const IceException('UDP transport not bound');
    final addr = InternetAddress.tryParse(destination.host);
    if (addr == null) {
      throw IceException('invalid destination: ${destination.host}');
    }
    final sent = socket.send(data, addr, destination.port);
    if (sent != data.length) {
      throw IceException('short UDP send ($sent/${data.length})');
    }
  }

  @override
  Future<void> close() async {
    if (!_bound) return;
    _bound = false;
    await _subscription?.cancel();
    _subscription = null;
    _socket?.close();
    _socket = null;
    if (!_controller.isClosed) await _controller.close();
  }
}

class IceAgentConfig {
  final IceRole role;
  final String localUfrag;
  final String localPassword;
  final int tieBreaker;
  final Duration checkInterval;
  final Duration rto;
  final int maxRetries;
  final int maxConcurrentChecks;
  final int component;
  final int localPreference;

  IceAgentConfig({
    required this.role,
    required this.localUfrag,
    required this.localPassword,
    int? tieBreaker,
    this.checkInterval = const Duration(milliseconds: 100),
    this.rto = const Duration(milliseconds: 200),
    this.maxRetries = 5,
    this.maxConcurrentChecks = 4,
    this.component = 1,
    this.localPreference = 65535,
  }) : tieBreaker = tieBreaker ?? _randomTieBreaker();

  static int _randomTieBreaker() {
    final bytes = randomBytes(7);
    var v = 0;
    for (final b in bytes) {
      v = (v << 8) | b;
    }
    return v == 0 ? 1 : v;
  }
}

class _PendingTransaction {
  final Uint8List transactionId;
  final IceCandidatePair pair;
  final Uint8List wireBytes;
  final bool nomination;
  final bool useCandidate;
  DateTime lastSentAt;
  int retries = 0;

  _PendingTransaction({
    required this.transactionId,
    required this.pair,
    required this.wireBytes,
    required this.nomination,
    required this.useCandidate,
    required this.lastSentAt,
  });
}

/// ICE connectivity-check agent for a single component.
class IceAgent {
  final IceAgentConfig config;
  final IceDatagramTransport transport;
  late final IceChecklist checklist;

  String? remoteUfrag;
  String? remotePassword;
  int? remoteTieBreaker;

  final List<IceCandidate> localCandidates = <IceCandidate>[];
  final List<IceCandidate> remoteCandidates = <IceCandidate>[];
  final Map<String, _PendingTransaction> _pending =
      <String, _PendingTransaction>{};

  IceConnectionState _state = IceConnectionState.newState;
  IceCandidatePair? _nominatedPair;
  IceRole _role;
  IceCandidate? _hostCandidate;
  StreamSubscription<IceDatagram>? _datagramSubscription;
  Timer? _timer;
  bool _started = false;
  bool _closed = false;
  bool _transportBound = false;
  bool _checklistInitialized = false;

  void Function(IceConnectionState state)? onIceConnectionStateChange;
  void Function(IceCandidatePair pair)? onNominatedPair;
  void Function(IceCandidate candidate)? onLocalCandidate;
  void Function(IceCandidate candidate)? onPeerReflexiveCandidate;
  void Function(IceDatagram datagram)? onNonStunDatagram;

  IceAgent({
    required this.config,
    required this.transport,
    this.remoteUfrag,
    this.remotePassword,
    this.remoteTieBreaker,
    void Function(IceConnectionState state)? onIceConnectionStateChange,
    void Function(IceCandidatePair pair)? onNominatedPair,
    void Function(IceCandidate candidate)? onLocalCandidate,
  }) : _role = config.role {
    checklist = IceChecklist(role: _role);
    this.onIceConnectionStateChange = onIceConnectionStateChange;
    this.onNominatedPair = onNominatedPair;
    this.onLocalCandidate = onLocalCandidate;
  }

  IceConnectionState get state => _state;
  IceRole get role => _role;
  IceCandidatePair? get nominatedPair => _nominatedPair;
  bool get isStarted => _started;

  void _setState(IceConnectionState next) {
    if (_state == next) return;
    _state = next;
    onIceConnectionStateChange?.call(next);
  }

  void setRemoteCredentials({
    required String ufrag,
    required String password,
    int? tieBreaker,
  }) {
    remoteUfrag = ufrag;
    remotePassword = password;
    remoteTieBreaker = tieBreaker;
    if (_started) _buildPairs();
  }

  /// Binds the transport once and creates the local host candidate.
  Future<IceCandidate> ensureHostCandidate() async {
    if (_hostCandidate != null) return _hostCandidate!;
    if (!_transportBound) {
      await transport.bind();
      _transportBound = true;
    }
    final address = transport.candidateAddress;
    final port = transport.boundPort;
    if (address == null || port == null) {
      throw const IceException('transport has no bound address');
    }
    final candidate = IceCandidate.host(
      address: address,
      port: port,
      component: config.component,
      localPreference: config.localPreference,
      ufrag: config.localUfrag,
    );
    _hostCandidate = candidate;
    localCandidates.add(candidate);
    _hostCandidate = candidate;
    _buildPairs();
    return candidate;
  }

  void addLocalCandidate(IceCandidate candidate) {
    for (final c in localCandidates) {
      if (c.address == candidate.address &&
          c.port == candidate.port &&
          c.type == candidate.type &&
          c.component == candidate.component) {
        return;
      }
    }
    localCandidates.add(candidate);
    _buildPairs();
    onLocalCandidate?.call(candidate);
  }

  void addRemoteCandidate(IceCandidate candidate) {
    for (final c in remoteCandidates) {
      if (c.address == candidate.address &&
          c.port == candidate.port &&
          c.component == candidate.component) {
        return;
      }
    }
    remoteCandidates.add(candidate);
    _buildPairs();
  }

  void _buildPairs() {
    if (localCandidates.isEmpty || remoteCandidates.isEmpty) return;
    var added = false;
    for (final local in localCandidates) {
      for (final remote in remoteCandidates) {
        if (local.component != remote.component) continue;
        if (local.transport != remote.transport) continue;
        final before = checklist.pairs.length;
        final pair = checklist.addPair(local, remote);
        if (checklist.pairs.length != before) {
          added = true;
        } else if (!_checklistInitialized &&
            pair.state == IceCandidatePairState.frozen) {
          // existing pair from a prior partial build
        }
      }
    }
    if (added || !_checklistInitialized) {
      if (!_checklistInitialized) {
        checklist.initialize();
        _checklistInitialized = true;
      } else {
        checklist.activate();
      }
    }
  }

  /// Starts connectivity checks. Safe to call multiple times.
  Future<void> start() async {
    if (_closed) return;
    await ensureHostCandidate();
    if (_started) return;
    _started = true;
    _datagramSubscription = transport.datagrams.listen(
      _handleDatagram,
      onError: (_) {
        if (!_closed) _setState(IceConnectionState.disconnected);
      },
      onDone: () {
        if (!_closed && _state != IceConnectionState.connected) {
          _setState(IceConnectionState.disconnected);
        }
      },
    );
    if (_state == IceConnectionState.newState) {
      _setState(IceConnectionState.checking);
    }
    _timer = Timer.periodic(config.checkInterval, (_) => _tick());
    _tick();
  }

  bool get _canCheck => remoteUfrag != null && remotePassword != null;

  void _tick() {
    if (_closed || !_started || !_canCheck) return;
    if (_nominatedPair != null) return;
    final now = DateTime.now();

    // Retransmit / expire in-progress checks.
    final expired = <String>[];
    final toResend = <_PendingTransaction>[];
    for (final entry in _pending.entries) {
      final p = entry.value;
      if (now.difference(p.lastSentAt) < config.rto) continue;
      if (p.retries >= config.maxRetries) {
        expired.add(entry.key);
      } else {
        p.retries += 1;
        p.lastSentAt = now;
        toResend.add(p);
      }
    }
    for (final key in expired) {
      final p = _pending.remove(key)!;
      if (p.nomination) {
        p.pair.nominationInFlight = false;
        checklist.markFailed(p.pair);
      } else if (p.pair.state == IceCandidatePairState.inProgress) {
        checklist.markFailed(p.pair);
      }
    }
    for (final p in toResend) {
      transport.send(p.wireBytes, _remoteAddress(p.pair)).catchError((_) {});
    }

    if (checklist.allPairsFailed) {
      _setState(IceConnectionState.failed);
      _timer?.cancel();
      _timer = null;
      return;
    }

    // Launch new ordinary checks up to the concurrency cap.
    var inProgress = _pending.values.where((p) => !p.nomination).length;
    while (inProgress < config.maxConcurrentChecks) {
      final pair = checklist.nextWaiting();
      if (pair == null) break;
      _sendCheck(pair, nomination: false, useCandidate: false);
      inProgress++;
    }

    if (_role == IceRole.controlling) {
      _maybeNominate();
    }
  }

  StunAddress _remoteAddress(IceCandidatePair pair) =>
      StunAddress(pair.remote.address, pair.remote.port);

  String _txKey(List<int> txid) => bytesToHex(txid);

  _PendingTransaction _sendCheck(
    IceCandidatePair pair, {
    required bool nomination,
    required bool useCandidate,
  }) {
    final txid = randomBytes(stunTransactionIdLength);
    final isControlling = _role == IceRole.controlling;
    final request = StunMessage.bindingRequest(
      transactionId: txid,
      username: '$remoteUfrag:${config.localUfrag}',
      priority: pair.local.priority,
      iceControlling: isControlling ? config.tieBreaker : null,
      iceControlled: isControlling ? null : config.tieBreaker,
      useCandidate: isControlling && useCandidate,
    );
    final bytes = request.encode(
      integrityKey: utf8.encode(remotePassword!),
      fingerprint: true,
    );
    if (!nomination) {
      pair.state = IceCandidatePairState.inProgress;
    } else {
      pair.nominationInFlight = true;
    }
    pair.retransmissions = 0;
    pair.lastSentAt = DateTime.now();
    pair.lastRequestBytes = bytes;
    final pending = _PendingTransaction(
      transactionId: txid,
      pair: pair,
      wireBytes: bytes,
      nomination: nomination,
      useCandidate: useCandidate,
      lastSentAt: DateTime.now(),
    );
    _pending[_txKey(txid)] = pending;
    transport.send(bytes, _remoteAddress(pair)).catchError((_) {});
    return pending;
  }

  void _maybeNominate() {
    if (_role != IceRole.controlling) return;
    if (_nominatedPair != null) return;
    for (final pair in checklist.succeededPairs) {
      if (pair.nominated || pair.nominationInFlight) continue;
      _sendCheck(pair, nomination: true, useCandidate: true);
      return;
    }
  }

  void _handleDatagram(IceDatagram datagram) {
    if (_closed) return;
    final data = datagram.data;
    // STUN messages are identified by the fixed magic cookie at bytes 4..7;
    // DTLS record headers have a content type in bytes 0 and version in 1..2,
    // which can overlap the top bits of a STUN type, so the cookie is the
    // reliable demultiplexer on the shared UDP socket.
    if (data.length < stunHeaderLength || readU32(data, 4) != stunMagicCookie) {
      onNonStunDatagram?.call(datagram);
      return;
    }
    StunMessage msg;
    try {
      msg = StunMessage.decode(data);
    } on Object {
      return;
    }
    if (msg.method != Stun.methodBinding) return;
    if (msg.isRequest) {
      _handleBindingRequest(msg, datagram);
    } else if (msg.isSuccessResponse || msg.isErrorResponse) {
      _handleBindingResponse(msg, datagram, data);
    }
  }

  void _handleBindingRequest(StunMessage msg, IceDatagram datagram) {
    if (!_canCheck) return;
    final expectedUsername = '${config.localUfrag}:$remoteUfrag';
    if (msg.username != expectedUsername) return;

    // Authenticate with our local password (requests addressed to us use it).
    StunMessage verified;
    try {
      verified = StunMessage.decode(
        datagram.data,
        integrityKey: utf8.encode(config.localPassword),
      );
    } on StunException {
      return;
    }

    // Role conflict handling (RFC 8445 Section 7.3.1.1).
    final incomingControlling = verified.iceControlling;
    final incomingControlled = verified.iceControlled;
    if (_role == IceRole.controlling && incomingControlling != null) {
      if (incomingControlling >= config.tieBreaker) {
        final err = StunMessage.bindingError(
          transactionId: verified.transactionId,
          code: 487,
        ).encode(
          integrityKey: utf8.encode(config.localPassword),
          fingerprint: true,
        );
        transport.send(err, datagram.source).catchError((_) {});
        return;
      }
      _switchRole(IceRole.controlled);
    } else if (_role == IceRole.controlled && incomingControlled != null) {
      if (incomingControlled >= config.tieBreaker) {
        final err = StunMessage.bindingError(
          transactionId: verified.transactionId,
          code: 487,
        ).encode(
          integrityKey: utf8.encode(config.localPassword),
          fingerprint: true,
        );
        transport.send(err, datagram.source).catchError((_) {});
        return;
      }
      _switchRole(IceRole.controlling);
    }

    final pair = _pairForIncoming(datagram.source);
    if (pair == null) return;
    checklist.markSucceeded(pair);

    final response = StunMessage.bindingResponse(
      transactionId: verified.transactionId,
      mappedAddress: datagram.source,
    ).encode(
      integrityKey: utf8.encode(config.localPassword),
      fingerprint: true,
    );
    transport.send(response, datagram.source).catchError((_) {});

    if (verified.useCandidate && _role == IceRole.controlled) {
      pair.nominated = true;
      _nominate(pair);
    }
  }

  void _switchRole(IceRole next) {
    _role = next;
    checklist.updateRole(next);
  }

  IceCandidatePair? _pairForIncoming(StunAddress source) {
    for (final p in checklist.pairs) {
      if (p.matchesEndpoint(source)) {
        return p;
      }
    }
    // No signaled remote candidate at this source: learn a peer-reflexive
    // candidate and pair it with the local host candidate.
    final local = _hostCandidate;
    if (local == null) return null;
    final prflx = IceCandidate(
      foundation: IceCandidate.computeFoundation(
        type: IceCandidateType.prflx,
        baseAddress: source.host,
        basePort: source.port,
        protocol: local.transport,
      ),
      component: local.component,
      transport: local.transport,
      priority: IceCandidate.computePriority(
        type: IceCandidateType.prflx,
        component: local.component,
        localPreference: config.localPreference,
      ),
      address: source.host,
      port: source.port,
      type: IceCandidateType.prflx,
      ufrag: remoteUfrag,
      relatedAddress: source.host,
      relatedPort: source.port,
    );
    remoteCandidates.add(prflx);
    onPeerReflexiveCandidate?.call(prflx);
    final existingBefore = checklist.pairs.length;
    final pair = checklist.addPair(local, prflx);
    if (checklist.pairs.length != existingBefore) {
      // Let the new pair become active if its foundation has no active pair.
      checklist.activate();
    }
    return pair;
  }

  void _handleBindingResponse(
    StunMessage msg,
    IceDatagram datagram,
    List<int> raw,
  ) {
    if (remotePassword == null) return;
    final key = _txKey(msg.transactionId);
    final pending = _pending[key];
    if (pending == null) return;

    StunMessage verified;
    try {
      verified = StunMessage.decode(
        raw,
        integrityKey: utf8.encode(remotePassword!),
      );
    } on StunException {
      return;
    }

    if (verified.isErrorResponse) {
      final err = verified.errorCode;
      _pending.remove(key);
      if (pending.nomination) {
        pending.pair.nominationInFlight = false;
      }
      if (err?.code == 487) {
        // The peer wins the role conflict; retry as controlled after the
        // next tick if we are still controlling with the higher tie breaker.
        return;
      }
      if (pending.pair.state == IceCandidatePairState.inProgress) {
        checklist.markFailed(pending.pair);
      }
      return;
    }

    _pending.remove(key);
    final pair = pending.pair;
    checklist.markSucceeded(pair);

    // The mapped address in the response is our own public transport address
    // as observed by the peer; learn an srflx candidate when it differs from
    // our host candidate.
    final mapped = verified.reflexiveAddress;
    if (mapped != null) {
      _learnServerReflexive(mapped);
    }

    if (pending.nomination || pending.useCandidate) {
      pair.nominationInFlight = false;
      pair.nominated = true;
      _nominate(pair);
    } else if (_role == IceRole.controlling) {
      _maybeNominate();
    }
  }

  void _learnServerReflexive(StunAddress mapped) {
    final host = _hostCandidate;
    if (host == null) return;
    if (mapped.host == host.address && mapped.port == host.port) return;
    final candidate = IceCandidate.serverReflexive(
      address: mapped.host,
      port: mapped.port,
      baseAddress: host.address,
      basePort: host.port,
      component: host.component,
      transport: host.transport,
      localPreference: config.localPreference,
      ufrag: config.localUfrag,
    );
    for (final c in localCandidates) {
      if (c.address == candidate.address &&
          c.port == candidate.port &&
          c.type == candidate.type) {
        return;
      }
    }
    localCandidates.add(candidate);
    onLocalCandidate?.call(candidate);
  }

  void _nominate(IceCandidatePair pair) {
    if (_closed) return;
    _nominatedPair = pair;
    pair.nominated = true;
    pair.nominationInFlight = false;
    _timer?.cancel();
    _timer = null;
    _setState(IceConnectionState.connected);
    onNominatedPair?.call(pair);
  }

  /// Simulates loss of the underlying network; transitions to disconnected.
  void markDisconnected() {
    if (_closed) return;
    _setState(IceConnectionState.disconnected);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    _pending.clear();
    await _datagramSubscription?.cancel();
    _datagramSubscription = null;
    if (_state != IceConnectionState.closed) {
      _state = IceConnectionState.closed;
      onIceConnectionStateChange?.call(_state);
    }
    await transport.close();
  }
}

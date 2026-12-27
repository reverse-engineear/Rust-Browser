import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/webrtc/dtls_record.dart';
import 'package:rust_browser/net/webrtc/ice.dart';
import 'package:rust_browser/net/webrtc/peer_connection.dart';
import 'package:rust_browser/net/webrtc/sdp.dart';
import 'package:rust_browser/net/webrtc/srtp.dart';
import 'package:rust_browser/net/webrtc/stun.dart';
import 'package:rust_browser/net/webrtc/webrtc_crypto.dart';

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String label = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $label');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Uint8List _rtpPacket({
  required int seq,
  required int ssrc,
  required List<int> payload,
  int timestamp = 0x12345678,
}) {
  final out = Uint8List(12 + payload.length);
  out[0] = 0x80;
  out[1] = 0x6e;
  writeU16(out, 2, seq);
  writeU32(out, 4, timestamp);
  writeU32(out, 8, ssrc);
  out.setRange(12, 12 + payload.length, payload);
  return out;
}

Uint8List _rtcpSenderReport({int ssrc = 0x11223344, int payloadSize = 20}) {
  final out = Uint8List(8 + payloadSize);
  out[0] = 0x80;
  out[1] = 0xc8;
  writeU16(out, 2, (out.length ~/ 4) - 1);
  writeU32(out, 4, ssrc);
  for (var i = 8; i < out.length; i++) {
    out[i] = i & 0xff;
  }
  return out;
}

class _FakeDtlsProvider implements DtlsHandshakeProvider {
  @override
  final DtlsRole role;
  @override
  DtlsHandshakeState state = DtlsHandshakeState.idle;
  final StreamController<DtlsRecord> _out =
      StreamController<DtlsRecord>.broadcast();
  final List<DtlsRecord> received = <DtlsRecord>[];
  final List<String> exportedLabels = <String>[];
  final int seed = 0x1234;
  int _seq = 0;

  _FakeDtlsProvider(this.role);

  @override
  Stream<DtlsRecord> get outboundRecords => _out.stream;

  void _emit(int contentType, List<int> fragment, {int epoch = 0}) {
    _out.add(
      DtlsRecord(
        contentType: contentType,
        epoch: epoch,
        sequenceNumber: _seq++,
        fragment: fragment,
      ),
    );
  }

  @override
  Future<void> start() async {
    state = DtlsHandshakeState.negotiating;
    if (role == DtlsRole.client) {
      final hello = DtlsClientHello(
        random: deterministicBytes(32, seed + 1),
      ).toHandshakeMessage();
      _emit(Dtls.handshake, hello.encode());
    }
  }

  @override
  Future<void> handleDatagram(List<int> datagram) async {
    for (final record in DtlsRecord.decodeDatagram(datagram)) {
      await handleRecord(record);
    }
  }

  @override
  Future<void> handleRecord(DtlsRecord record) async {
    received.add(record);
    if (record.contentType != Dtls.handshake || record.fragment.isEmpty) {
      return;
    }
    final fragments = DtlsHandshakeFragment.decodeAll(record.fragment);
    for (final frag in fragments) {
      if (role == DtlsRole.server && frag.msgType == Dtls.clientHello) {
        final hello = DtlsClientHello.decodeBody(frag.fragment);
        final response = DtlsServerHello(
          random: deterministicBytes(32, seed + 2),
          cookie: hello.cookie,
          cipherSuite: hello.cipherSuites.first,
        ).toHandshakeMessage(messageSeq: 1);
        _emit(Dtls.handshake, response.encode());
        state = DtlsHandshakeState.connected;
      } else if (role == DtlsRole.client &&
          frag.msgType == Dtls.serverHello) {
        DtlsServerHello.decodeBody(frag.fragment);
        state = DtlsHandshakeState.connected;
      }
    }
  }

  @override
  Future<Uint8List> exportKeyingMaterial(
    String label,
    List<int> context,
    int length,
  ) async {
    exportedLabels.add(label);
    return deterministicBytes(length, seed);
  }

  @override
  Future<void> close() async {
    state = DtlsHandshakeState.closed;
    await _out.close();
  }
}

void main() {
  group('WebRTC crypto primitives', () {
    test('SHA-1, HMAC-SHA1, MD5 and CRC-32 vectors', () {
      expect(
        bytesToHex(sha1(utf8.encode('abc'))),
        'a9993e364706816aba3e25717850c26c9cd0d89d',
      );
      expect(
        bytesToHex(sha1(utf8.encode('')))
            .toLowerCase(),
        'da39a3ee5e6b4b0d3255bfef95601890afd80709',
      );

      // RFC 2202 test cases 1 and 2.
      final key1 = Uint8List(20)..fillRange(0, 20, 0x0b);
      expect(
        bytesToHex(hmacSha1(key1, utf8.encode('Hi There'))),
        'b617318655057264e28bc0b6fb378c8ef146be00',
      );
      expect(
        bytesToHex(hmacSha1(
          utf8.encode('Jefe'),
          utf8.encode('what do ya want for nothing?'),
        )),
        'effcdf6ae5eb2fa2d27416d5f184df9c259a7c79',
      );
      // Key longer than the SHA-1 block size is hashed first.
      final longKey = Uint8List(80)..fillRange(0, 80, 0xaa);
      expect(
        bytesToHex(hmacSha1(longKey, utf8.encode('Test Using Larger Than Block-Size Key - Hash Key First'))),
        'aa4ae5e15272d00e95705637ce8a3b55ed402112',
      );

      // RFC 1321 MD5 vectors.
      expect(bytesToHex(md5(const <int>[])),
          'd41d8cd98f00b204e9800998ecf8427e');
      expect(bytesToHex(md5(utf8.encode('abc'))),
          '900150983cd24fb0d6963f7d28e17f72');
      expect(
        bytesToHex(md5(utf8.encode(
            '12345678901234567890123456789012345678901234567890123456789012345678901234567890'))),
        '57edf4a22be3c955ac49da2e2107b67a',
      );

      // Standard CRC-32 check value.
      expect(crc32(utf8.encode('123456789')), 0xcbf43926);
    });

    test('AES-128 block and RFC 3711 Appendix B.2 AES-CM keystream', () {
      final aes = Aes128(hexToBytes('000102030405060708090a0b0c0d0e0f'));
      expect(
        bytesToHex(aes.encryptBlock(hexToBytes('00112233445566778899aabbccddeeff'))),
        '69c4e0d86a7b0430d8cdb78070b4c55a',
      );

      final key = hexToBytes('2b7e151628aed2a6abf7158809cf4f3c');
      final shiftedSalt = hexToBytes('f0f1f2f3f4f5f6f7f8f9fafbfcfd0000');
      final stream = aes128CtrXorRaw(key, shiftedSalt, Uint8List(48));
      expect(
        bytesToHex(stream),
        'e03ead0935c95e80e166b16dd92b4eb4'
        'd23513162b02d0f72a43a2fe4a5f97ab'
        '41e95b3bb0a2e8dd477901e4fca894c0',
      );
    });

    test('constant-time compare and hex helpers', () {
      expect(constantTimeEquals(<int>[1, 2, 3], <int>[1, 2, 3]), isTrue);
      expect(constantTimeEquals(<int>[1, 2, 3], <int>[1, 2, 4]), isFalse);
      expect(constantTimeEquals(<int>[1, 2], <int>[1, 2, 3]), isFalse);
      expect(hexToBytes('00:ff:A0'), <int>[0, 255, 160]);
      expect(bytesToHex(<int>[0, 255, 160]), '00ffa0');
      expect(() => hexToBytes('abc'), throwsA(isA<WebRtcProtocolException>()));
    });
  });

  group('STUN (RFC 5389/8489)', () {
    test('decodes RFC 5769 sample binding request header', () {
      final raw = hexToBytes('000100002112a442b7e7a701bc34d686fa87dfae');
      final msg = StunMessage.decode(raw);
      expect(msg.method, Stun.methodBinding);
      expect(msg.cls, StunClass.request);
      expect(msg.type, 0x0001);
      expect(msg.transactionId, hexToBytes('b7e7a701bc34d686fa87dfae'));
      expect(msg.attributes, isEmpty);
      expect(bytesToHex(msg.encode()), bytesToHex(raw));
    });

    test('XOR-MAPPED-ADDRESS IPv4 matches RFC 5769 value', () {
      final txid = hexToBytes('b7e7a701bc34d686fa87dfae');
      final response = StunMessage.bindingResponse(
        transactionId: txid,
        mappedAddress: const StunAddress('192.0.2.1', 32853),
      );
      final raw = response.encode();
      expect(readU32(raw, 4), stunMagicCookie);
      final decoded = StunMessage.decode(raw);
      expect(decoded.isSuccessResponse, isTrue);
      expect(decoded.xorMappedAddress, const StunAddress('192.0.2.1', 32853));
      expect(
        bytesToHex(decoded.firstAttribute(Stun.attrXorMappedAddress)!.value),
        '0001a147e112a643',
      );
      // XOR-MAPPED-ADDRESS with MAPPED-ADDRESS legacy copy.
      final both = StunMessage.bindingResponse(
        transactionId: txid,
        mappedAddress: const StunAddress('198.51.100.7', 1234),
        includeMappedAddress: true,
      );
      final parsedBoth = StunMessage.decode(both.encode());
      expect(parsedBoth.mappedAddress,
          const StunAddress('198.51.100.7', 1234));
      expect(parsedBoth.xorMappedAddress,
          const StunAddress('198.51.100.7', 1234));
    });

    test('IPv6 XOR-MAPPED-ADDRESS roundtrip', () {
      final txid = deterministicBytes(12, 42);
      final address = const StunAddress('2001:db8::1', 32853);
      final response = StunMessage.bindingResponse(
        transactionId: txid,
        mappedAddress: address,
      );
      final decoded = StunMessage.decode(response.encode());
      expect(decoded.xorMappedAddress, address);
      final value = decoded.firstAttribute(Stun.attrXorMappedAddress)!.value;
      expect(value.length, 20);
      expect(value[1], 0x02);
    });

    test('MESSAGE-INTEGRITY, FINGERPRINT and tamper rejection', () {
      final txid = deterministicBytes(12, 7);
      final key = StunMessage.shortTermCredentialKey('secret-password');
      final request = StunMessage.bindingRequest(
        transactionId: txid,
        username: 'remoteUfrag:localUfrag',
        priority: 2130706431,
        iceControlling: 0x11223344556677,
        useCandidate: true,
      );
      final wire = request.encode(integrityKey: key, fingerprint: true);
      expect(wire.length % 4, 0);
      expect(readU32(wire, 4), stunMagicCookie);

      final parsed = StunMessage.decode(
        wire,
        integrityKey: key,
        verifyFingerprint: true,
      );
      expect(parsed.method, Stun.methodBinding);
      expect(parsed.cls, StunClass.request);
      expect(parsed.username, 'remoteUfrag:localUfrag');
      expect(parsed.priority, 2130706431);
      expect(parsed.iceControlling, 0x11223344556677);
      expect(parsed.iceControlled, isNull);
      expect(parsed.useCandidate, isTrue);
      expect(parsed.hasMessageIntegrity, isTrue);
      expect(parsed.hasFingerprint, isTrue);
      expect(parsed.attributes.last.type, Stun.attrFingerprint);
      expect(
        parsed.attributes[parsed.attributes.length - 2].type,
        Stun.attrMessageIntegrity,
      );

      // Attribute encoding TLV with padding for non-multiple-of-4 length.
      final odd = StunMessage(
        method: Stun.methodBinding,
        cls: StunClass.indication,
        transactionId: txid,
        attributes: <StunAttribute>[
          StunAttribute(Stun.attrSoftware, utf8.encode('abc')),
        ],
      );
      final oddWire = odd.encode();
      expect(readU16(oddWire, 2), 8); // 4 header + 4 padded value
      expect(StunMessage.decode(oddWire).software, 'abc');

      // Wrong key, tampered byte and missing fingerprint all fail.
      expect(
        () => StunMessage.decode(wire, integrityKey: utf8.encode('wrong')),
        throwsA(isA<StunException>()),
      );
      final tampered = Uint8List.fromList(wire);
      tampered[25] ^= 0x01;
      expect(() => StunMessage.decode(tampered), throwsA(isA<StunException>()));
      final noFp = request.encode(integrityKey: key);
      expect(
        () => StunMessage.decode(noFp, verifyFingerprint: true),
        throwsA(isA<StunException>()),
      );
      expect(
        StunMessage.decode(noFp, integrityKey: key).username,
        'remoteUfrag:localUfrag',
      );
    });

    test('long-term credential key and ERROR-CODE roundtrip', () {
      final key = StunMessage.longTermCredentialKey(
        username: 'user',
        realm: 'example.org',
        password: 'pass',
      );
      expect(key, md5(utf8.encode('user:example.org:pass')));
      expect(key.length, 16);
      expect(
        StunMessage.shortTermCredentialKey('pass'),
        utf8.encode('pass'),
      );

      final error = StunMessage.bindingError(
        transactionId: deterministicBytes(12, 3),
        code: 487,
        reason: 'Role Conflict',
      );
      final decoded = StunMessage.decode(error.encode());
      expect(decoded.isErrorResponse, isTrue);
      expect(decoded.errorCode?.code, 487);
      expect(decoded.errorCode?.reason, 'Role Conflict');

      // Challenge response with REALM/NONCE for long-term auth.
      final challenge = StunMessage.response(
        method: Stun.methodAllocate,
        transactionId: deterministicBytes(12, 4),
        success: false,
        errorCode: 401,
        reason: 'Unauthorized',
        realm: 'turn.example.org',
        nonce: 'abcd1234',
      );
      final parsedChallenge = StunMessage.decode(challenge.encode());
      expect(parsedChallenge.errorCode?.code, 401);
      expect(parsedChallenge.realm, 'turn.example.org');
      expect(parsedChallenge.nonce, 'abcd1234');
    });

    test('malformed headers and attributes are rejected', () {
      final valid = StunMessage.bindingRequest(
        transactionId: deterministicBytes(12, 9),
      ).encode();
      expect(
        () => StunMessage.decode(valid.sublist(0, 10)),
        throwsA(isA<StunException>()),
      );
      final badCookie = Uint8List.fromList(valid);
      badCookie[4] ^= 0xff;
      expect(() => StunMessage.decode(badCookie), throwsA(isA<StunException>()));
      final badLength = Uint8List.fromList(valid);
      writeU16(badLength, 2, 4); // claims an attribute without bytes
      expect(
        () => StunMessage.decode(badLength),
        throwsA(isA<StunException>()),
      );
      final badAttr = Uint8List(24);
      writeU16(badAttr, 0, 0x0001);
      writeU16(badAttr, 2, 4);
      writeU32(badAttr, 4, stunMagicCookie);
      writeU16(badAttr, 20, Stun.attrUsername);
      writeU16(badAttr, 22, 64); // exceeds message length
      expect(() => StunMessage.decode(badAttr), throwsA(isA<StunException>()));
    });

    test('TURN Allocate / permission / channel / data builders and parse', () {
      final txid = deterministicBytes(12, 21);
      final allocate = StunMessage.allocateRequest(
        transactionId: txid,
        username: 'user',
        realm: 'turn.example.org',
        nonce: 'nonce',
      );
      expect(allocate.method, Stun.methodAllocate);
      expect(allocate.username, 'user');
      expect(allocate.realm, 'turn.example.org');
      expect(allocate.requestedTransport, Stun.transportUdp);
      final key = StunMessage.longTermCredentialKey(
        username: 'user',
        realm: 'turn.example.org',
        password: 'pass',
      );
      final allocateWire =
          allocate.encode(integrityKey: key, fingerprint: true);
      expect(
        StunMessage.decode(allocateWire, integrityKey: key).method,
        Stun.methodAllocate,
      );

      // Allocate success response with relayed/mapped/lifetime attributes.
      final draft = StunMessage(
        method: Stun.methodAllocate,
        cls: StunClass.successResponse,
        transactionId: txid,
      );
      final success = StunMessage(
        method: Stun.methodAllocate,
        cls: StunClass.successResponse,
        transactionId: txid,
        attributes: <StunAttribute>[
          StunAttribute(
            Stun.attrXorRelayedAddress,
            draft.encodeAddressValue(const StunAddress('203.0.113.5', 50000),
                xor: true),
          ),
          StunAttribute(
            Stun.attrXorMappedAddress,
            draft.encodeAddressValue(const StunAddress('198.51.100.9', 40000),
                xor: true),
          ),
          StunAttribute(Stun.attrLifetime, be32(600)),
        ],
      );
      final parsedSuccess =
          TurnAllocateResponse.fromMessage(StunMessage.decode(success.encode(
        integrityKey: key,
      )));
      expect(parsedSuccess.success, isTrue);
      expect(parsedSuccess.relayedAddress,
          const StunAddress('203.0.113.5', 50000));
      expect(parsedSuccess.mappedAddress,
          const StunAddress('198.51.100.9', 40000));
      expect(parsedSuccess.lifetimeSeconds, 600);

      final createPermission = StunMessage.createPermissionRequest(
        peerAddress: const StunAddress('192.0.2.10', 6000),
      );
      expect(createPermission.method, Stun.methodCreatePermission);
      expect(createPermission.xorPeerAddress,
          const StunAddress('192.0.2.10', 6000));

      final channelBind = StunMessage.channelBindRequest(
        channelNumber: 0x4001,
        peerAddress: const StunAddress('192.0.2.10', 6000),
      );
      expect(channelBind.channelNumber, 0x4001);
      expect(channelBind.xorPeerAddress,
          const StunAddress('192.0.2.10', 6000));

      final send = StunMessage.sendIndication(
        peerAddress: const StunAddress('192.0.2.10', 6000),
        payload: utf8.encode('hello'),
      );
      expect(send.isIndication, isTrue);
      expect(utf8.decode(StunMessage.decode(send.encode()).data!), 'hello');

      final data = StunMessage.dataIndication(
        peerAddress: const StunAddress('192.0.2.10', 6000),
        payload: <int>[1, 2, 3],
      );
      final parsedData = StunMessage.decode(data.encode());
      expect(parsedData.method, Stun.methodData);
      expect(parsedData.xorPeerAddress, const StunAddress('192.0.2.10', 6000));
      expect(parsedData.data, <int>[1, 2, 3]);
    });
  });

  group('ICE candidates, priorities, checklist', () {
    test('candidate priority and foundation formulas', () {
      expect(IceCandidate.computePriority(type: IceCandidateType.host), 2130706431);
      expect(IceCandidate.computePriority(type: IceCandidateType.srflx),
          1694498815);
      expect(IceCandidate.computePriority(type: IceCandidateType.prflx), 1862270975);
      expect(IceCandidate.computePriority(type: IceCandidateType.relay), 16777215);
      expect(
        IceCandidate.computePriority(
          type: IceCandidateType.host,
          component: 2,
          localPreference: 100,
        ),
        (126 << 24) + (100 << 8) + 254,
      );

      final f1 = IceCandidate.computeFoundation(
        type: IceCandidateType.host,
        baseAddress: '192.0.2.1',
        basePort: 5000,
      );
      final f2 = IceCandidate.computeFoundation(
        type: IceCandidateType.host,
        baseAddress: '192.0.2.1',
        basePort: 5000,
      );
      final f3 = IceCandidate.computeFoundation(
        type: IceCandidateType.host,
        baseAddress: '192.0.2.2',
        basePort: 5000,
      );
      final f4 = IceCandidate.computeFoundation(
        type: IceCandidateType.srflx,
        baseAddress: '192.0.2.1',
        basePort: 5000,
      );
      expect(f1, f2);
      expect(f1, isNot(f3));
      expect(f1, isNot(f4));
      expect(RegExp(r'^[A-Za-z0-9+/]{8}$').hasMatch(f1), isTrue);
    });

    test('candidate SDP serialization and parsing roundtrip', () {
      final host = IceCandidate.host(
        address: '192.0.2.1',
        port: 5000,
        ufrag: 'ufrag1',
        generation: 0,
      );
      final srflx = IceCandidate.serverReflexive(
        address: '203.0.113.9',
        port: 6000,
        baseAddress: '192.0.2.1',
        basePort: 5000,
        ufrag: 'ufrag1',
      );
      final relay = IceCandidate.relay(
        address: '198.51.100.20',
        port: 7000,
        baseAddress: '192.0.2.1',
        basePort: 5000,
        ufrag: 'ufrag1',
      );
      for (final candidate in <IceCandidate>[host, srflx, relay]) {
        final line = candidate.toSdpAttribute();
        expect(line, startsWith('candidate:'));
        final parsed = IceCandidate.parse('a=$line');
        expect(parsed.foundation, candidate.foundation);
        expect(parsed.component, candidate.component);
        expect(parsed.transport, 'UDP');
        expect(parsed.priority, candidate.priority);
        expect(parsed.address, candidate.address);
        expect(parsed.port, candidate.port);
        expect(parsed.type, candidate.type);
        expect(parsed.relatedAddress, candidate.relatedAddress);
        expect(parsed.relatedPort, candidate.relatedPort);
        expect(parsed.ufrag, candidate.ufrag);
      }
      expect(host.toSdpAttribute(), contains('typ host'));
      expect(srflx.toSdpAttribute(), contains('raddr 192.0.2.1 rport 5000'));
      expect(relay.toSdpAttribute(), contains('typ relay'));
      expect(() => IceCandidate.parse('candidate:broken'),
          throwsA(isA<IceException>()));
    });

    test('pair priority formula and checklist ordering/unfreezing', () {
      final local = IceCandidate.host(address: '192.0.2.1', port: 5000);
      final remote = IceCandidate.host(address: '192.0.2.2', port: 5001);
      final controllingPriority = IceCandidatePair.computePriority(
        local,
        remote,
        IceRole.controlling,
      );
      final controlledPriority = IceCandidatePair.computePriority(
        local,
        remote,
        IceRole.controlled,
      );
      final g = local.priority;
      final d = remote.priority;
      expect(
        controllingPriority,
        (g < d ? g : d) * 0x100000000 + 2 * (g > d ? g : d) + (g > d ? 1 : 0),
      );
      expect(
        controlledPriority,
        (g < d ? g : d) * 0x100000000 + 2 * (g > d ? g : d) + (d > g ? 1 : 0),
      );
      expect(controllingPriority, controlledPriority); // equal priorities
      final lowerRemote = IceCandidate.host(
        address: '192.0.2.3',
        port: 5002,
        localPreference: 1000,
      );
      // Local host priority (g) > remote priority (d).
      final control2 =
          IceCandidatePair.computePriority(local, lowerRemote, IceRole.controlling);
      final controlled2 =
          IceCandidatePair.computePriority(local, lowerRemote, IceRole.controlled);
      expect(control2, controlled2 + 1);

      // Construct candidates sharing foundations across components/priorities
      // to exercise per-foundation freeze/unfreeze ordering.
      const sharedLocalFoundation = 'localfnd';
      const sharedRemoteFoundation = 'remotefnd';
      IceCandidate localWithPriority(int priority) => IceCandidate(
            foundation: sharedLocalFoundation,
            component: 1,
            transport: 'UDP',
            priority: priority,
            address: '192.0.2.1',
            port: 5000 + priority,
            type: IceCandidateType.host,
          );
      IceCandidate remoteWithPriority(int priority) => IceCandidate(
            foundation: sharedRemoteFoundation,
            component: 1,
            transport: 'UDP',
            priority: priority,
            address: '192.0.2.2',
            port: 6000 + priority,
            type: IceCandidateType.host,
          );
      final checklist = IceChecklist(role: IceRole.controlling);
      final p1 = checklist.addPair(
        localWithPriority(300),
        remoteWithPriority(100),
      );
      final p2 = checklist.addPair(
        localWithPriority(200),
        remoteWithPriority(100),
      );
      final p3 = checklist.addPair(
        localWithPriority(100),
        remoteWithPriority(100),
      );
      checklist.initialize();
      final waitingAfterInit =
          checklist.pairs.where((p) => p.state == IceCandidatePairState.waiting).toList();
      expect(waitingAfterInit.length, 1);
      final firstWaiting = waitingAfterInit.single;
      expect(firstWaiting.state, IceCandidatePairState.waiting);
      // Highest pair priority depends on min priority * 2^32; p3 has min 100,
      // p1 has min 100 too, so tie-break on max and G>D bit decides.
      final ordered = checklist.orderedPairs;
      for (var i = 0; i + 1 < ordered.length; i++) {
        expect(ordered[i].priority >= ordered[i + 1].priority, isTrue);
      }
      expect(checklist.nextWaiting(), firstWaiting);

      // Failing the active pair unfreezes the next highest frozen pair.
      checklist.markFailed(firstWaiting);
      expect(firstWaiting.state, IceCandidatePairState.failed);
      final secondWaiting = checklist.nextWaiting();
      expect(secondWaiting, isNotNull);
      expect(secondWaiting, isNot(firstWaiting));
      expect(checklist.pairs.where((p) => p.state == IceCandidatePairState.waiting).length, 1);
      expect(p1.state != IceCandidatePairState.failed || p2.state != IceCandidatePairState.failed || p3.state != IceCandidatePairState.failed, isTrue);

      // Different foundations each get one active pair; ordered descending.
      final checklist2 = IceChecklist(role: IceRole.controlling);
      final hostRemote = IceCandidate.host(
        address: '192.0.2.2',
        port: 5001,
        localPreference: 500,
      );
      final srflxRemote = IceCandidate(
        foundation: 'srflxremote',
        component: 1,
        transport: 'UDP',
        priority: 50000,
        address: '203.0.113.2',
        port: 5002,
        type: IceCandidateType.srflx,
      );
      final localHost = IceCandidate.host(address: '192.0.2.1', port: 5000);
      checklist2.addPair(localHost, srflxRemote);
      checklist2.addPair(localHost, hostRemote);
      checklist2.initialize();
      final sorted = checklist2.orderedPairs;
      expect(sorted.first.priority >= sorted.last.priority, isTrue);
      expect(checklist2.nextWaiting()!.priority, sorted.first.priority);
    });
  });

  group('SDP parser/serializer and offer/answer', () {
    const sampleSdp = 'v=0\r\n'
        'o=- 4611731400430051336 2 IN IP4 127.0.0.1\r\n'
        's=-\r\n'
        't=0 0\r\n'
        'c=IN IP4 127.0.0.1\r\n'
        'a=group:BUNDLE 0 1\r\n'
        'a=ice-ufrag:sessionUfrag\r\n'
        'a=ice-pwd:sessionPassword1234567890\r\n'
        'a=fingerprint:sha-256 '
        '11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:'
        '11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00\r\n'
        'a=setup:actpass\r\n'
        'm=audio 9 UDP/TLS/RTP/SAVPF 111 0 8\r\n'
        'c=IN IP4 127.0.0.1\r\n'
        'a=mid:0\r\n'
        'a=ice-ufrag:audioUfrag\r\n'
        'a=ice-pwd:audioPassword1234567890\r\n'
        'a=sendrecv\r\n'
        'a=rtpmap:111 opus/48000/2\r\n'
        'a=fmtp:111 minptime=10;useinbandfec=1\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        'a=rtpmap:8 PCMA/8000\r\n'
        'a=candidate:842163049 1 udp 1677729535 192.168.1.10 54321 typ srflx '
        'raddr 10.0.0.2 rport 54321 generation 0 ufrag audioUfrag\r\n'
        'a=end-of-candidates\r\n'
        'm=video 9 UDP/TLS/RTP/SAVPF 96\r\n'
        'a=mid:1\r\n'
        'a=recvonly\r\n'
        'a=rtpmap:96 VP8/90000\r\n'
        'a=rtcp-mux\r\n';

    test('parses session/media lines, attributes, codecs and candidates', () {
      final session = SdpSession.parse(sampleSdp);
      expect(session.version, 0);
      expect(session.origin.sessionId, 4611731400430051336);
      expect(session.origin.sessionVersion, 2);
      expect(session.origin.address, '127.0.0.1');
      expect(session.sessionName, '-');
      expect(session.timing.start, 0);
      expect(session.connection?.address, '127.0.0.1');
      expect(session.effectiveIceUfrag, 'sessionUfrag');
      expect(session.effectiveIcePwd, 'sessionPassword1234567890');
      expect(session.media.length, 2);

      final audio = session.media[0];
      expect(audio.media, 'audio');
      expect(audio.port, 9);
      expect(audio.protocol, 'UDP/TLS/RTP/SAVPF');
      expect(audio.formats, <String>['111', '0', '8']);
      expect(audio.mid, '0');
      expect(audio.direction, SdpDirection.sendrecv);
      expect(audio.iceUfrag, 'audioUfrag');
      expect(audio.icePwd, 'audioPassword1234567890');
      expect(session.fingerprint?.algorithm, 'sha-256');
      expect(audio.fingerprint, isNull); // session-level attributes here
      expect(session.setup, 'actpass');
      expect(audio.setup, isNull);
      expect(audio.hasAttribute('rtcp-mux'), isFalse);
      final opus = audio.codecByName('opus');
      expect(opus, isNotNull);
      expect(opus!.payloadType, 111);
      expect(opus.clockRate, 48000);
      expect(opus.channels, 2);
      expect(opus.fmtp, 'minptime=10;useinbandfec=1');
      expect(audio.codecForPayloadType(0)?.encodingName, 'PCMU');
      expect(audio.codecForPayloadType(8)?.encodingName, 'PCMA');
      expect(audio.iceCandidates.length, 1);
      final cand = audio.iceCandidates.single;
      expect(cand.type, IceCandidateType.srflx);
      expect(cand.address, '192.168.1.10');
      expect(cand.port, 54321);
      expect(cand.relatedAddress, '10.0.0.2');
      expect(cand.ufrag, 'audioUfrag');

      final video = session.media[1];
      expect(video.media, 'video');
      expect(video.direction, SdpDirection.recvonly);
      expect(video.mid, '1');
      expect(video.codecByName('VP8')?.payloadType, 96);
      expect(video.hasAttribute('rtcp-mux'), isTrue);
      expect(session.allIceCandidates.length, 1);

      // Serialize -> reparse preserves key fields.
      final serialized = session.toSdp();
      expect(serialized, startsWith('v=0\r\n'));
      expect(serialized, contains('\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\n'));
      final reparsed = SdpSession.parse(serialized);
      expect(reparsed.origin.sessionId, session.origin.sessionId);
      expect(reparsed.media.length, 2);
      expect(reparsed.media[0].codecByName('opus')?.fmtp,
          'minptime=10;useinbandfec=1');
      expect(reparsed.media[0].iceCandidates.single.port, 54321);
      expect(reparsed.media[1].direction, SdpDirection.recvonly);
      expect(reparsed.media[1].hasAttribute('rtcp-mux'), isTrue);
    });

    test('malformed SDP is rejected', () {
      expect(() => SdpSession.parse('v=0\r\n'), throwsA(isA<SdpException>()));
      expect(
        () => SdpSession.parse('v=1\r\no=- 1 1 IN IP4 1.2.3.4\r\ns=-\r\nt=0 0\r\n'),
        throwsA(isA<SdpException>()),
      );
      expect(
        () => SdpSession.parse('v=0\r\no=- 1 1 IN IP4 1.2.3.4\r\ns=-\r\nt=0 0\r\nm=audio nope UDP 0\r\n'),
        throwsA(isA<SdpException>()),
      );
    });

    test('direction negotiation matrix', () {
      expect(
        SdpOfferAnswer.negotiateDirection(
          SdpDirection.sendrecv,
          SdpDirection.sendrecv,
        ),
        SdpDirection.sendrecv,
      );
      expect(
        SdpOfferAnswer.negotiateDirection(
          SdpDirection.sendrecv,
          SdpDirection.recvonly,
        ),
        SdpDirection.recvonly,
      );
      expect(
        SdpOfferAnswer.negotiateDirection(
          SdpDirection.sendonly,
          SdpDirection.sendrecv,
        ),
        SdpDirection.recvonly,
      );
      expect(
        SdpOfferAnswer.negotiateDirection(
          SdpDirection.sendonly,
          SdpDirection.sendonly,
        ),
        SdpDirection.inactive,
      );
      expect(
        SdpOfferAnswer.negotiateDirection(
          SdpDirection.recvonly,
          SdpDirection.sendrecv,
        ),
        SdpDirection.sendonly,
      );
      expect(
        SdpOfferAnswer.negotiateDirection(
          SdpDirection.inactive,
          SdpDirection.sendrecv,
        ),
        SdpDirection.inactive,
      );
    });

    test('offer/answer skeleton negotiates codecs and direction', () {
      final offer = SdpOfferAnswer.createOffer(
        origin: const SdpOrigin(sessionId: 100, sessionVersion: 1),
        iceUfrag: 'offerUfrag',
        icePwd: 'offerPassword1234567890',
        fingerprint: 'sha-256 ${'AB:' * 31}AB',
        candidates: <IceCandidate>[
          IceCandidate.host(address: '192.0.2.10', port: 5000),
        ],
        kinds: const <String>['audio', 'video'],
        direction: SdpDirection.sendonly,
      );
      final offerParsed = SdpSession.parse(offer.toSdp());
      expect(offerParsed.media.length, 2);
      expect(offerParsed.media[0].media, 'audio');
      expect(offerParsed.media[0].direction, SdpDirection.sendonly);
      expect(offerParsed.media[0].iceUfrag, 'offerUfrag');
      expect(offerParsed.media[0].iceCandidates.single.port, 5000);
      expect(offerParsed.media[0].codecByName('opus')?.payloadType, 111);
      expect(offerParsed.media[1].codecByName('VP8')?.payloadType, 96);

      final answer = SdpOfferAnswer.createAnswer(
        offer: offerParsed,
        origin: const SdpOrigin(sessionId: 200, sessionVersion: 1),
        iceUfrag: 'answerUfrag',
        icePwd: 'answerPassword1234567890',
        fingerprint: 'sha-256 ${'CD:' * 31}CD',
        candidates: <IceCandidate>[
          IceCandidate.host(address: '192.0.2.20', port: 6000),
        ],
        localCapability: SdpDirection.sendrecv,
      );
      final answerParsed = SdpSession.parse(answer.toSdp());
      expect(answerParsed.media.length, 2);
      expect(answerParsed.media[0].direction, SdpDirection.recvonly);
      expect(answerParsed.media[1].direction, SdpDirection.recvonly);
      expect(answerParsed.media[0].formats, <String>['0', '8', '111']);
      expect(answerParsed.media[0].codecForPayloadType(111)?.encodingName,
          'opus');
      expect(answerParsed.media[0].codecForPayloadType(111)?.fmtp,
          'minptime=10;useinbandfec=1');
      expect(answerParsed.media[1].formats, <String>['96']);
      expect(answerParsed.media[0].iceUfrag, 'answerUfrag');
      expect(answerParsed.media[0].setup, 'active');
      expect(answerParsed.media[0].iceCandidates.single.port, 6000);

      // A second answer limited to a subset of supported codecs (audio only).
      final subsetAnswer = SdpOfferAnswer.createAnswer(
        offer: offerParsed,
        origin: const SdpOrigin(sessionId: 201, sessionVersion: 1),
        iceUfrag: 'answer2',
        icePwd: 'answerPassword2234567890',
        fingerprint: 'sha-256 ${'EF:' * 31}EF',
        localCapability: SdpDirection.sendrecv,
        supportedCodecs: const <SdpCodec>[SdpCodec.opus, SdpCodec.vp8],
      );
      expect(subsetAnswer.media[0].formats, <String>['111']);
      expect(subsetAnswer.media[1].formats, <String>['96']);

      // No common codec -> SdpException.
      const unknownOffer = 'v=0\r\n'
          'o=- 1 1 IN IP4 127.0.0.1\r\n'
          's=-\r\n'
          't=0 0\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 120\r\n'
          'a=mid:0\r\n'
          'a=rtpmap:120 unknowncodec/8000\r\n';
      expect(
        () => SdpOfferAnswer.createAnswer(
          offer: SdpSession.parse(unknownOffer),
          origin: const SdpOrigin(sessionId: 300, sessionVersion: 1),
          iceUfrag: 'a',
          icePwd: 'passwordPassword12345',
          fingerprint: 'sha-256 ${'00:' * 31}00',
        ),
        throwsA(isA<SdpException>()),
      );
    });
  });

  group('SRTP/SRTCP (RFC 3711)', () {
    const masterKey = 'e1f97a0d3e018be0d64fa32c06de4139';
    const masterSalt = '0ec675ad498afeebb6960b3aabe6';

    test('RFC 3711 Appendix B.3 key derivation vectors', () {
      final key = SrtpKeyDerivation.deriveKey(
        masterKey: hexToBytes(masterKey),
        masterSalt: hexToBytes(masterSalt),
        label: SrtpKeyDerivation.labelSrtpEncryption,
        length: 16,
      );
      expect(bytesToHex(key), 'c61e7a93744f39ee10734afe3ff7a087');

      final salt = SrtpKeyDerivation.deriveKey(
        masterKey: hexToBytes(masterKey),
        masterSalt: hexToBytes(masterSalt),
        label: SrtpKeyDerivation.labelSrtpSalt,
        length: 14,
      );
      expect(bytesToHex(salt), '30cbbc08863d8c85d49db34a9ae1');

      final auth = SrtpKeyDerivation.deriveKey(
        masterKey: hexToBytes(masterKey),
        masterSalt: hexToBytes(masterSalt),
        label: SrtpKeyDerivation.labelSrtpAuth,
        length: 94,
      );
      expect(
        bytesToHex(auth),
        'cebe321f6ff7716b6fd4ab49af256a15'
        '6d38baa48f0a0acf3c34e2359e6cdbce'
        'e049646c43d9327ad175578ef7227098'
        '6371c10c9a369ac2f94a8c5fbcdddc25'
        '6d6e919a48b610ef17c2041e47403576'
        '6b68642c59bbfc2f34db60dbdfb2',
      );

      final srtpKeys = SrtpKeyDerivation.deriveSrtpKeys(
        masterKey: hexToBytes(masterKey),
        masterSalt: hexToBytes(masterSalt),
      );
      expect(bytesToHex(srtpKeys.encryptionKey), bytesToHex(key));
      expect(bytesToHex(srtpKeys.salt), bytesToHex(salt));
      expect(bytesToHex(srtpKeys.authenticationKey),
          bytesToHex(auth.sublist(0, 20)));
      final rtcpKeys = SrtpKeyDerivation.deriveRtcpKeys(
        masterKey: hexToBytes(masterKey),
        masterSalt: hexToBytes(masterSalt),
      );
      expect(bytesToHex(rtcpKeys.encryptionKey),
          isNot(bytesToHex(srtpKeys.encryptionKey)));
      expect(bytesToHex(rtcpKeys.authenticationKey),
          isNot(bytesToHex(srtpKeys.authenticationKey)));
      expect(bytesToHex(rtcpKeys.salt), isNot(bytesToHex(srtpKeys.salt)));
    });

    test('SRTP protect/unprotect roundtrip, tamper and replay rejection', () {
      final key = hexToBytes('00112233445566778899aabbccddeeff');
      final salt = hexToBytes('0a0b0c0d0e0f1011121314151617');
      final sender = SrtpSession(masterKey: key, masterSalt: salt);
      final receiver = SrtpSession(masterKey: key, masterSalt: salt);
      final plaintext = List<int>.generate(37, (i) => i * 3 + 1);
      final rtp = _rtpPacket(seq: 100, ssrc: 0xdeadbeef, payload: plaintext);
      final protected = sender.protectRtp(rtp);
      expect(protected.length, rtp.length + 10);
      expect(protected.sublist(0, 12), rtp.sublist(0, 12));
      expect(protected.sublist(12, 12 + plaintext.length),
          isNot(plaintext));
      final restored = receiver.unprotectRtp(protected);
      expect(restored, rtp);

      // Replay of the exact packet is rejected.
      final replayReceiver = SrtpSession(masterKey: key, masterSalt: salt);
      expect(replayReceiver.unprotectRtp(protected), rtp);
      expect(
        () => replayReceiver.unprotectRtp(protected),
        throwsA(isA<SrtpException>()),
      );

      // Tampering header/ciphertext/tag fails authentication.
      final tampered = Uint8List.fromList(protected);
      tampered[14] ^= 0x40;
      final freshReceiver = SrtpSession(masterKey: key, masterSalt: salt);
      expect(
        () => freshReceiver.unprotectRtp(tampered),
        throwsA(isA<SrtpException>()),
      );
      final tamperedHeader = Uint8List.fromList(protected);
      tamperedHeader[5] ^= 0x01;
      expect(
        () => SrtpSession(masterKey: key, masterSalt: salt)
            .unprotectRtp(tamperedHeader),
        throwsA(isA<SrtpException>()),
      );
      final tamperedTag = Uint8List.fromList(protected);
      tamperedTag[tamperedTag.length - 1] ^= 0x01;
      expect(
        () => SrtpSession(masterKey: key, masterSalt: salt)
            .unprotectRtp(tamperedTag),
        throwsA(isA<SrtpException>()),
      );
      expect(
        () => SrtpSession(
          masterKey: hexToBytes('ff' * 16),
          masterSalt: salt,
        ).unprotectRtp(protected),
        throwsA(isA<SrtpException>()),
      );
    });

    test('SRTP sequence rollover advances ROC and out-of-order packets work', () {
      final key = deterministicBytes(16, 11);
      final salt = deterministicBytes(14, 12);
      final sender = SrtpSession(masterKey: key, masterSalt: salt);
      final receiver = SrtpSession(masterKey: key, masterSalt: salt);
      final packets = <int, Uint8List>{};
      final protected = <int, Uint8List>{};
      for (final seq in <int>[65534, 65535, 0, 1, 2]) {
        final rtp = _rtpPacket(
          seq: seq,
          ssrc: 0x01020304,
          payload: List<int>.generate(20, (i) => (seq + i) & 0xff),
        );
        packets[seq] = rtp;
        protected[seq] = sender.protectRtp(rtp);
      }
      expect(sender.senderRoc, 1);
      // Receiver starts from seq 65534, crosses wrap at 0.
      expect(receiver.unprotectRtp(protected[65534]!), packets[65534]);
      expect(receiver.unprotectRtp(protected[65535]!), packets[65535]);
      expect(receiver.unprotectRtp(protected[0]!), packets[0]);
      expect(receiver.receiverRoc, 1);
      expect(receiver.unprotectRtp(protected[2]!), packets[2]);
      // Out-of-order (but inside replay window) packet 1 is accepted.
      expect(receiver.unprotectRtp(protected[1]!), packets[1]);
      expect(
        () => receiver.unprotectRtp(protected[1]!),
        throwsA(isA<SrtpException>()),
      );
      expect(receiver.receiverRoc, 1);
    });

    test('replay window unit semantics', () {
      final window = SrtpReplayWindow(windowSize: 8);
      expect(window.check(10), isTrue);
      window.accept(10);
      expect(window.check(10), isFalse);
      expect(window.check(11), isTrue);
      window.accept(11);
      expect(window.check(12), isTrue);
      expect(window.check(3), isFalse); // outside window (11 - 3 >= 8)
      window.accept(12);
      expect(window.check(5), isTrue);
      window.accept(5);
      expect(window.check(5), isFalse);
      expect(window.check(4), isFalse); // index 4 is outside [5..12]
      window.accept(100);
      expect(window.check(93), isTrue);
      expect(window.check(92), isFalse);
      expect(window.check(99), isTrue);
      expect(window.check(100), isFalse);
    });

    test('SRTCP E-bit, index, encryption and replay protection', () {
      final key = hexToBytes('00112233445566778899aabbccddeeff');
      final salt = hexToBytes('0a0b0c0d0e0f1011121314151617');
      final sender = SrtpSession(masterKey: key, masterSalt: salt);
      final receiver = SrtpSession(masterKey: key, masterSalt: salt);
      final rtcp = _rtcpSenderReport();
      final protected = sender.protectRtcp(rtcp);
      expect(protected.length, rtcp.length + 4 + 10);
      final eIndex = readU32(protected, protected.length - 10 - 4);
      expect((eIndex >>> 31) & 1, 1);
      expect(eIndex & 0x7fffffff, 0);
      expect(protected.sublist(0, 8), rtcp.sublist(0, 8));
      expect(protected.sublist(8, 8 + 12),
          isNot(rtcp.sublist(8, 20)));
      final restored = receiver.unprotectRtcp(protected);
      expect(restored, rtcp);
      expect(
        () => receiver.unprotectRtcp(protected),
        throwsA(isA<SrtpException>()),
      );

      // Second SRTCP packet has index 1; unencrypted path keeps E-bit 0.
      final clear = sender.protectRtcp(rtcp, encrypt: false);
      final clearEIndex = readU32(clear, clear.length - 10 - 4);
      expect((clearEIndex >>> 31) & 1, 0);
      expect(clearEIndex & 0x7fffffff, 1);
      expect(clear.sublist(8, clear.length - 14), rtcp.sublist(8));
      final receiver2 = SrtpSession(masterKey: key, masterSalt: salt);
      expect(receiver2.unprotectRtcp(clear), rtcp);

      // Tampered tag/middle fails authentication; wrong key fails.
      final tampered = Uint8List.fromList(protected);
      tampered[tampered.length - 1] ^= 0x01;
      expect(
        () => SrtpSession(masterKey: key, masterSalt: salt)
            .unprotectRtcp(tampered),
        throwsA(isA<SrtpException>()),
      );
      final fresh = SrtpSession(masterKey: key, masterSalt: salt);
      final tamperedBody = Uint8List.fromList(protected);
      tamperedBody[12] ^= 0x80;
      expect(
        () => fresh.unprotectRtcp(tamperedBody),
        throwsA(isA<SrtpException>()),
      );
      expect(
        () => SrtpSession(
          masterKey: hexToBytes('ff' * 16),
          masterSalt: salt,
        ).unprotectRtcp(protected),
        throwsA(isA<SrtpException>()),
      );
    });

    test('optional MKI placement and validation', () {
      final key = deterministicBytes(16, 31);
      final salt = deterministicBytes(14, 32);
      final mki = <int>[0xaa, 0xbb, 0xcc, 0xdd];
      final sender = SrtpSession(masterKey: key, masterSalt: salt, mki: mki);
      final receiver = SrtpSession(masterKey: key, masterSalt: salt, mki: mki);
      final rtp = _rtpPacket(seq: 7, ssrc: 0x99, payload: <int>[1, 2, 3, 4]);
      final protected = sender.protectRtp(rtp);
      expect(protected.length, rtp.length + mki.length + 10);
      expect(protected.sublist(protected.length - 14, protected.length - 10),
          mki);
      expect(receiver.unprotectRtp(protected), rtp);
      final wrongMkiReceiver =
          SrtpSession(masterKey: key, masterSalt: salt, mki: <int>[1, 2, 3, 4]);
      expect(
        () => wrongMkiReceiver.unprotectRtp(protected),
        throwsA(isA<SrtpException>()),
      );
    });
  });

  group('DTLS 1.2 record layer, hello and exporter hooks', () {
    test('record encode/decode, datagram batching and malformed rejection', () {
      final record = DtlsRecord(
        contentType: Dtls.handshake,
        epoch: 1,
        sequenceNumber: 0x010203040506,
        fragment: <int>[1, 2, 3, 4, 5],
      );
      final encoded = record.encode();
      expect(encoded.length, 13 + 5);
      expect(encoded[0], Dtls.handshake);
      expect(readU16(encoded, 1), Dtls.version12);
      expect(readU16(encoded, 3), 1);
      expect(readU48(encoded, 5), 0x010203040506);
      expect(readU16(encoded, 11), 5);
      final decoded = DtlsRecord.decode(encoded);
      expect(decoded.contentType, Dtls.handshake);
      expect(decoded.version, Dtls.version12);
      expect(decoded.epoch, 1);
      expect(decoded.sequenceNumber, 0x010203040506);
      expect(decoded.fragment, <int>[1, 2, 3, 4, 5]);

      final alert = DtlsRecord(
        contentType: Dtls.alert,
        epoch: 0,
        sequenceNumber: 7,
        fragment: <int>[2, 40],
      );
      final batched = concatBytes(
        <List<int>>[encoded, alert.encode(), DtlsRecord(
          contentType: Dtls.applicationData,
          epoch: 1,
          sequenceNumber: 9,
          fragment: utf8.encode('hello'),
        ).encode()],
      );
      final records = DtlsRecord.decodeDatagram(batched);
      expect(records.length, 3);
      expect(records[1].contentType, Dtls.alert);
      expect(records[2].epoch, 1);
      expect(utf8.decode(records[2].fragment), 'hello');

      expect(() => DtlsRecord.decode(<int>[]), throwsA(isA<DtlsException>()));
      expect(
        () => DtlsRecord.decode(<int>[22, 0xfe, 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 1]),
        throwsA(isA<DtlsException>()),
      );
      final badVersion = Uint8List.fromList(encoded);
      writeU16(badVersion, 1, 0x0303);
      expect(() => DtlsRecord.decode(badVersion), throwsA(isA<DtlsException>()));
      final badType = Uint8List.fromList(encoded);
      badType[0] = 99;
      expect(() => DtlsRecord.decode(badType), throwsA(isA<DtlsException>()));
      final badEpoch = encoded.sublist(0, 8);
      expect(() => DtlsRecord.decode(badEpoch), throwsA(isA<DtlsException>()));
    });

    test('handshake fragmentation and out-of-order reassembly', () {
      final message = DtlsHandshakeMessage(
        msgType: Dtls.certificate,
        messageSeq: 3,
        body: List<int>.generate(500, (i) => (i * 7) & 0xff),
      );
      final fragments = message.fragment(120);
      expect(fragments.length, 5);
      expect(fragments.first.fragmentOffset, 0);
      expect(fragments.last.fragmentOffset + fragments.last.fragment.length, 500);
      for (final f in fragments) {
        final decoded = DtlsHandshakeFragment.decodeExact(f.encode());
        expect(decoded.msgType, Dtls.certificate);
        expect(decoded.messageSeq, 3);
        expect(decoded.totalLength, 500);
        expect(decoded.fragmentOffset, f.fragmentOffset);
        expect(decoded.fragment, f.fragment);
      }

      final reassembler = DtlsHandshakeReassembler();
      DtlsHandshakeMessage? complete;
      for (final index in <int>[2, 0, 4, 1]) {
        final result = reassembler.addFragment(fragments[index]);
        expect(result, isNull);
      }
      expect(reassembler.addFragment(fragments[0]), isNull); // duplicate
      complete = reassembler.addFragment(fragments[3]);
      expect(complete, isNotNull);
      expect(complete!.msgType, Dtls.certificate);
      expect(complete.messageSeq, 3);
      expect(complete.body, message.body);
      expect(reassembler.addFragment(fragments[3]), isNull); // duplicate after done

      // Concatenated fragments in a single handshake record payload.
      final reassembler2 = DtlsHandshakeReassembler();
      final payload = concatBytes(
        <List<int>>[for (final f in fragments) f.encode()],
      );
      final messages = reassembler2.addRecordPayload(payload);
      expect(messages.length, 1);
      expect(messages.single.body, message.body);

      // Conflicting overlap is rejected.
      final conflict = DtlsHandshakeReassembler();
      conflict.addFragment(fragments[0]);
      final conflicting = DtlsHandshakeFragment(
        msgType: Dtls.certificate,
        totalLength: 500,
        messageSeq: 3,
        fragmentOffset: 10,
        fragment: <int>[fragments[0].fragment[10] ^ 0xff],
      );
      expect(
        () => conflict.addFragment(conflicting),
        throwsA(isA<DtlsException>()),
      );
      expect(
        () => DtlsHandshakeMessage.decodeExact(fragments[0].encode()),
        throwsA(isA<DtlsException>()),
      );
    });

    test('ClientHello/ServerHello/HelloVerifyRequest and use_srtp extension', () {
      final random = deterministicBytes(32, 77);
      final useSrtp = DtlsUseSrtpExtension(
        protectionProfiles: <int>[0x0001, 0x0007],
        mki: <int>[1, 2, 3, 4],
      );
      expect(useSrtp.encode()[0], 0);
      final ext = useSrtp.toExtension();
      expect(ext.type, Dtls.extensionUseSrtp);
      final decodedExt = DtlsUseSrtpExtension.decode(ext.data);
      expect(decodedExt.protectionProfiles, <int>[0x0001, 0x0007]);
      expect(decodedExt.mki, <int>[1, 2, 3, 4]);
      expect(
        () => DtlsUseSrtpExtension.decode(<int>[]),
        throwsA(isA<DtlsException>()),
      );

      final clientHello = DtlsClientHello(
        random: random,
        cookie: <int>[9, 8, 7, 6],
        cipherSuites: <int>[0xc02b, 0xc02f],
        extensions: <DtlsExtension>[ext],
      );
      final chBody = clientHello.encodeBody();
      final chParsed = DtlsClientHello.decodeBody(chBody);
      expect(chParsed.version, Dtls.version12);
      expect(chParsed.random, random);
      expect(chParsed.cookie, <int>[9, 8, 7, 6]);
      expect(chParsed.cipherSuites, <int>[0xc02b, 0xc02f]);
      expect(chParsed.compressionMethods, <int>[0]);
      expect(chParsed.extension(Dtls.extensionUseSrtp), isNotNull);
      expect(
        DtlsUseSrtpExtension.decode(
          chParsed.extension(Dtls.extensionUseSrtp)!.data,
        ).protectionProfiles,
        <int>[0x0001, 0x0007],
      );

      final chMessage = clientHello.toHandshakeMessage(messageSeq: 0);
      expect(chMessage.msgType, Dtls.clientHello);
      expect(DtlsClientHello.fromMessage(chMessage).random, random);

      final serverHello = DtlsServerHello(
        random: deterministicBytes(32, 78),
        cookie: <int>[9, 8, 7, 6],
        cipherSuite: 0xc02b,
        extensions: <DtlsExtension>[
          DtlsExtension(
            type: Dtls.extensionUseSrtp,
            data: DtlsUseSrtpExtension(
              protectionProfiles: <int>[0x0001],
            ).encode(),
          ),
        ],
      );
      final shParsed = DtlsServerHello.decodeBody(serverHello.encodeBody());
      expect(shParsed.random, serverHello.random);
      expect(shParsed.cookie, <int>[9, 8, 7, 6]);
      expect(shParsed.cipherSuite, 0xc02b);
      expect(shParsed.compressionMethod, 0);
      expect(shParsed.extension(Dtls.extensionUseSrtp), isNotNull);
      expect(DtlsServerHello.fromMessage(serverHello.toHandshakeMessage()).cipherSuite,
          0xc02b);

      final verify = DtlsHelloVerifyRequest(cookie: <int>[1, 2, 3, 4, 5]);
      final verifyParsed =
          DtlsHelloVerifyRequest.decodeBody(verify.encodeBody());
      expect(verifyParsed.version, Dtls.version12);
      expect(verifyParsed.cookie, <int>[1, 2, 3, 4, 5]);
      expect(
        DtlsHelloVerifyRequest.fromMessage(verify.toHandshakeMessage()).cookie,
        <int>[1, 2, 3, 4, 5],
      );

      final cookie = DtlsCookie.generate(
        secret: utf8.encode('cookie-secret'),
        peerAddressBytes: const <int>[127, 0, 0, 1, 0x8c, 0xa0],
        clientRandom: random,
        length: 16,
      );
      expect(cookie.length, 16);
      expect(
        DtlsCookie.verify(
          secret: utf8.encode('cookie-secret'),
          peerAddressBytes: const <int>[127, 0, 0, 1, 0x8c, 0xa0],
          clientRandom: random,
          cookie: cookie,
        ),
        isTrue,
      );
      expect(
        DtlsCookie.verify(
          secret: utf8.encode('cookie-secret'),
          peerAddressBytes: const <int>[127, 0, 0, 1, 0x8c, 0xa1],
          clientRandom: random,
          cookie: cookie,
        ),
        isFalse,
      );
    });

    test('DTLS-SRTP exporter label hook and key splitting', () {
      String? seenLabel;
      List<int>? seenContext;
      int? seenLength;
      final material = DtlsSrtpExporter.export(
        exporter: (label, context, length) {
          seenLabel = label;
          seenContext = List<int>.from(context);
          seenLength = length;
          return deterministicBytes(length, 0x55aa);
        },
      );
      expect(seenLabel, 'EXTRACTOR-dtls_srtp');
      expect(seenContext, isEmpty);
      expect(seenLength, 60); // 16 + 16 + 14 + 14
      final bytes = deterministicBytes(60, 0x55aa);
      expect(material.clientWriteMasterKey, bytes.sublist(0, 16));
      expect(material.serverWriteMasterKey, bytes.sublist(16, 32));
      expect(material.clientWriteSalt, bytes.sublist(32, 46));
      expect(material.serverWriteSalt, bytes.sublist(46, 60));
      expect(
        () => DtlsSrtpExporter.export(
          exporter: (label, context, length) => Uint8List.fromList(<int>[1, 2, 3]),
        ),
        throwsA(isA<DtlsException>()),
      );
    });

    test('fake DtlsHandshakeProvider peer exchange and exporter', () async {
      final client = _FakeDtlsProvider(DtlsRole.client);
      final server = _FakeDtlsProvider(DtlsRole.server);
      final serverDone = Completer<DtlsRecord>();
      final clientDone = Completer<DtlsRecord>();
      final subS = server.outboundRecords.listen(serverDone.complete);
      final subC = client.outboundRecords.listen(clientDone.complete);
      await server.start();
      await client.start();
      final clientHello = await clientDone.future.timeout(
        const Duration(seconds: 2),
      );
      await server.handleDatagram(clientHello.encode());
      final serverHello = await serverDone.future.timeout(
        const Duration(seconds: 2),
      );
      await client.handleDatagram(serverHello.encode());
      expect(server.state, DtlsHandshakeState.connected);
      expect(client.state, DtlsHandshakeState.connected);
      expect(server.received.single.contentType, Dtls.handshake);
      expect(client.received.single.contentType, Dtls.handshake);
      final exported =
          await client.exportKeyingMaterial(dtlsSrtpExporterLabel, const <int>[], 60);
      expect(exported, deterministicBytes(60, 0x1234));
      expect(client.exportedLabels, <String>[dtlsSrtpExporterLabel]);
      await subS.cancel();
      await subC.cancel();
      await client.close();
      await server.close();
    });
  });

  group('UDP loopback, ICE and PeerConnection', () {
    test('real UDP STUN binding request/response with auth', () async {
      final server = UdpDatagramTransport(bindHost: '127.0.0.1');
      final client = UdpDatagramTransport(bindHost: '127.0.0.1');
      await server.bind();
      await client.bind();
      final key = utf8.encode('short-term-password');
      final txid = deterministicBytes(12, 0xbeef);
      final responseCompleter = Completer<StunMessage>();
      final serverSub = server.datagrams.listen((datagram) async {
        final request = StunMessage.decode(
          datagram.data,
          integrityKey: key,
          verifyFingerprint: true,
        );
        expect(request.method, Stun.methodBinding);
        expect(request.isRequest, isTrue);
        expect(request.username, 'peer:pwd');
        final response = StunMessage.bindingResponse(
          transactionId: request.transactionId,
          mappedAddress: datagram.source,
        ).encode(integrityKey: key, fingerprint: true);
        await server.send(response, datagram.source);
      });
      final clientSub = client.datagrams.listen((datagram) {
        final msg = StunMessage.decode(
          datagram.data,
          integrityKey: key,
          verifyFingerprint: true,
        );
        if (!responseCompleter.isCompleted) responseCompleter.complete(msg);
      });
      try {
        final request = StunMessage.bindingRequest(
          transactionId: txid,
          username: 'peer:pwd',
          priority: 123456,
          iceControlling: 42,
        ).encode(integrityKey: key, fingerprint: true);
        await client.send(
          request,
          StunAddress('127.0.0.1', server.boundPort!),
        );
        final response = await responseCompleter.future.timeout(
          const Duration(seconds: 3),
        );
        expect(response.transactionId, txid);
        expect(response.isSuccessResponse, isTrue);
        expect(response.xorMappedAddress?.host, '127.0.0.1');
        expect(response.xorMappedAddress?.port, client.boundPort);
      } finally {
        await clientSub.cancel();
        await serverSub.cancel();
        await client.close();
        await server.close();
      }
    });

    test('two ICE agents reach nominated pair over real UDP loopback',
        () async {
      final transportA = UdpDatagramTransport(bindHost: '127.0.0.1');
      final transportB = UdpDatagramTransport(bindHost: '127.0.0.1');
      final credentialsA =
          IceCredentials.generate(ufragBytes: 6, pwdBytes: 18);
      final credentialsB =
          IceCredentials.generate(ufragBytes: 6, pwdBytes: 18);
      final agentA = IceAgent(
        config: IceAgentConfig(
          role: IceRole.controlling,
          localUfrag: credentialsA.ufrag,
          localPassword: credentialsA.pwd,
          tieBreaker: 100,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
        transport: transportA,
      );
      final agentB = IceAgent(
        config: IceAgentConfig(
          role: IceRole.controlled,
          localUfrag: credentialsB.ufrag,
          localPassword: credentialsB.pwd,
          tieBreaker: 200,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
        transport: transportB,
      );
      try {
        final candidateA = await agentA.ensureHostCandidate();
        final candidateB = await agentB.ensureHostCandidate();
        expect(candidateA.type, IceCandidateType.host);
        expect(candidateB.type, IceCandidateType.host);
        expect(candidateA.port, transportA.boundPort);
        expect(candidateB.port, transportB.boundPort);

        agentA.setRemoteCredentials(
          ufrag: credentialsB.ufrag,
          password: credentialsB.pwd,
        );
        agentB.setRemoteCredentials(
          ufrag: credentialsA.ufrag,
          password: credentialsA.pwd,
        );
        agentA.addRemoteCandidate(candidateB);
        agentB.addRemoteCandidate(candidateA);

        await agentA.start();
        await agentB.start();
        await _waitFor(
          () =>
              agentA.state == IceConnectionState.connected &&
              agentB.state == IceConnectionState.connected,
          label: 'ICE agents connected',
        );
        expect(agentA.nominatedPair, isNotNull);
        expect(agentB.nominatedPair, isNotNull);
        expect(agentA.nominatedPair!.remote.port, candidateB.port);
        expect(agentB.nominatedPair!.remote.port, candidateA.port);
        expect(agentA.nominatedPair!.nominated, isTrue);
        expect(agentB.nominatedPair!.nominated, isTrue);
        expect(agentA.checklist.pairs.length, 1);
        expect(agentB.checklist.pairs.length, 1);
      } finally {
        await agentA.close();
        await agentB.close();
      }
    });

    test('PeerConnection offer/answer/ICE reaches connected and closes',
        () async {
      final states1 = <PeerConnectionState>[];
      final states2 = <PeerConnectionState>[];
      final candidates1 = <IceCandidate>[];
      final candidates2 = <IceCandidate>[];
      final pc1 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: true,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragOffer',
          localPassword: 'passwordOffer1234567890',
          tieBreaker: 10,
          sessionId: 1001,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
        onConnectionStateChange: states1.add,
        onIceCandidate: candidates1.add,
      );
      final pc2 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: false,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragAnswer',
          localPassword: 'passwordAnswer1234567890',
          tieBreaker: 20,
          sessionId: 1002,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
        onConnectionStateChange: states2.add,
        onIceCandidate: candidates2.add,
      );
      try {
        expect(pc1.connectionState, PeerConnectionState.newState);
        final offer = await pc1.createOffer();
        expect(offer.media.single.media, 'audio');
        expect(offer.media.single.iceUfrag, 'ufragOffer');
        expect(offer.media.single.iceCandidates.single.address, '127.0.0.1');
        expect(candidates1, isNotEmpty);
        await pc1.setLocalDescription(offer);
        expect(pc1.signalingState, PeerSignalingState.haveLocalOffer);
        expect(pc1.localDescription, isNotNull);

        final answer = await pc2.createAnswer(offer);
        expect(answer.media.single.iceUfrag, 'ufragAnswer');
        expect(answer.media.single.direction, SdpDirection.sendrecv);
        expect(answer.media.single.codecByName('opus'), isNotNull);
        expect(candidates2, isNotEmpty);
        await pc2.setLocalDescription(answer);
        expect(pc2.signalingState, PeerSignalingState.stable);
        expect(pc2.remoteDescription, isNotNull);
        expect(pc2.localDescription, isNotNull);

        await pc1.setRemoteDescription(answer);
        expect(pc1.signalingState, PeerSignalingState.stable);
        expect(pc1.remoteDescription?.effectiveIceUfrag, 'ufragAnswer');
        expect(pc1.remoteDescription?.allIceCandidates.single.address,
            '127.0.0.1');

        await _waitFor(
          () =>
              pc1.connectionState == PeerConnectionState.connected &&
              pc2.connectionState == PeerConnectionState.connected,
          label: 'PeerConnections connected',
        );
        expect(states1, contains(PeerConnectionState.connecting));
        expect(states1.last, PeerConnectionState.connected);
        expect(states2.last, PeerConnectionState.connected);
        expect(pc1.selectedCandidatePair, isNotNull);
        expect(pc2.selectedCandidatePair, isNotNull);
        expect(pc1.selectedCandidatePair!.remote.port,
            pc2.localCandidates.single.port);
        expect(pc2.selectedCandidatePair!.remote.port,
            pc1.localCandidates.single.port);

        // Trickle candidate parsing on an already-established peer is
        // accepted idempotently (duplicate endpoint is ignored).
        await pc1.addIceCandidate(pc2.localCandidates.single.toSdpLine());
        expect(pc1.iceAgent!.remoteCandidates.length, 1);

        // DTLS hook: attached fake providers exchange records over the
        // nominated UDP pair and expose exported keying material.
        final fakeClient = _FakeDtlsProvider(DtlsRole.client);
        final fakeServer = _FakeDtlsProvider(DtlsRole.server);
        await pc1.attachDtlsProvider(fakeClient);
        await pc2.attachDtlsProvider(fakeServer);
        await _waitFor(
          () =>
              fakeClient.state == DtlsHandshakeState.connected &&
              fakeServer.state == DtlsHandshakeState.connected,
          label: 'fake DTLS hello exchange',
        );
        expect(fakeClient.received, isNotEmpty);
        expect(fakeServer.received, isNotEmpty);
        final exported = await pc1.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        expect(exported, deterministicBytes(60, 0x1234));
        final srtpClient = await pc1.createSrtpSession(role: DtlsRole.client);
        final srtpServer = await pc2.createSrtpSession(role: DtlsRole.server);
        expect(srtpClient.masterKey, deterministicBytes(16, 0x1234));
        expect(srtpServer.masterKey,
            deterministicBytes(60, 0x1234).sublist(16, 32));
        expect(srtpClient.masterSalt,
            deterministicBytes(60, 0x1234).sublist(32, 46));
        expect(srtpServer.masterSalt,
            deterministicBytes(60, 0x1234).sublist(46, 60));

        // srtpClient can protect a packet that an identical-key receiver
        // unprotects; here we just verify roundtrip via matching session.
        final packet = _rtpPacket(
          seq: 1,
          ssrc: 0x12345678,
          payload: utf8.encode('media'),
        );
        final protected = srtpClient.protectRtp(packet);
        final peerSession = SrtpSession(
          masterKey: srtpClient.masterKey,
          masterSalt: srtpClient.masterSalt,
        );
        expect(peerSession.unprotectRtp(protected), packet);

        pc1.markDisconnected();
        expect(pc1.connectionState, PeerConnectionState.disconnected);
        await pc1.close();
        await pc2.close();
        expect(pc1.connectionState, PeerConnectionState.closed);
        expect(pc2.connectionState, PeerConnectionState.closed);
        expect(states1, contains(PeerConnectionState.closed));
        expect(
          () => pc1.createOffer(),
          throwsA(isA<PeerConnectionException>()),
        );
      } finally {
        await pc1.close();
        await pc2.close();
      }
    });
  });
}

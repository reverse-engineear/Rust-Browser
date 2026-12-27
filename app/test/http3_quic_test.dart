import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/http3/http3_client.dart';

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

String _ascii(List<int> bytes) => utf8.decode(bytes, allowMalformed: true);

void main() {
  group('crypto vectors (NIST / RFC)', () {
    test('SHA-256, HMAC-SHA-256, HKDF RFC 5869', () {
      expect(_toHex(sha256(utf8.encode('abc'))),
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(_toHex(sha256(const <int>[])),
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');

      final key = Uint8List.fromList(List<int>.filled(20, 0x0b));
      expect(_toHex(hmacSha256(key, utf8.encode('Hi There'))),
          'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7');
      expect(_toHex(hmacSha256(utf8.encode('Jefe'), utf8.encode('what do ya want for nothing?'))),
          '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');

      // RFC 5869 Test Case 1.
      final ikm = Uint8List.fromList(List<int>.filled(22, 0x0b));
      final salt = _hex('000102030405060708090a0b0c');
      final info = _hex('f0f1f2f3f4f5f6f7f8f9');
      final prk = hkdfExtract(salt, ikm);
      expect(_toHex(prk),
          '077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5');
      expect(_toHex(hkdfExpand(prk, info, 42)),
          '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
    });

    test('AES-128 ECB FIPS-197 vector and AES-GCM NIST vectors', () {
      final key = _hex('000102030405060708090a0b0c0d0e0f');
      final plaintext = _hex('00112233445566778899aabbccddeeff');
      expect(_toHex(aes128EcbEncryptBlock(key, plaintext)),
          '69c4e0d86a7b0430d8cdb78070b4c55a');

      final zeroKey = Uint8List(16);
      final zeroNonce = Uint8List(12);
      expect(
          _toHex(aes128GcmSeal(
              key: zeroKey, nonce: zeroNonce, aad: const [], plaintext: const [])),
          '58e2fccefa7e3061367f1d57a4e7455a');
      expect(_toHex(aes128GcmSeal(
              key: zeroKey,
              nonce: zeroNonce,
              aad: const [],
              plaintext: Uint8List(16))),
          '0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf');

      // NIST GCM Test Case 4 (with AAD).
      final k4 = _hex('feffe9928665731c6d6a8f9467308308');
      final iv4 = _hex('cafebabefacedbaddecaf888');
      final pt4 = _hex(
          'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
          '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39');
      final aad4 = _hex('feedfacedeadbeeffeedfacedeadbeefabaddad2');
      final sealed4 =
          aes128GcmSeal(key: k4, nonce: iv4, aad: aad4, plaintext: pt4);
      expect(
          _toHex(sealed4),
          '42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e'
          '21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091'
          '5bc94fbc3221a5db94fae95ae7121a47');
      expect(
          _toHex(aes128GcmOpen(key: k4, nonce: iv4, aad: aad4, ciphertextAndTag: sealed4)),
          _toHex(pt4));

      // Tampered tag/ciphertext must fail and never return plaintext.
      final tampered = Uint8List.fromList(sealed4);
      tampered[tampered.length - 1] ^= 0x01;
      expect(
          () => aes128GcmOpen(key: k4, nonce: iv4, aad: aad4, ciphertextAndTag: tampered),
          throwsA(isA<QuicCryptoException>()));
      final wrongAad = Uint8List.fromList(aad4)..[0] ^= 0x80;
      expect(
          () => aes128GcmOpen(key: k4, nonce: iv4, aad: wrongAad, ciphertextAndTag: sealed4),
          throwsA(isA<QuicCryptoException>()));
    });

    test('ChaCha20, Poly1305 and ChaCha20-Poly1305 RFC 8439 vectors', () {
      final key = _hex(
          '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f');
      final nonce = _hex('000000090000004a00000000');
      expect(
          _toHex(chacha20Block(key, 1, nonce)),
          '10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e'
          'd2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e');

      expect(
          _toHex(poly1305(
              _hex('85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b'),
              utf8.encode('Cryptographic Forum Research Group'))),
          'a8061dc1305136c6c22b8baf0c0127a9');

      final ck = _hex(
          '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f');
      final cn = _hex('070000004041424344454647');
      final ca = _hex('50515253c0c1c2c3c4c5c6c7');
      final cp = utf8.encode(
          "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.");
      final sealed = chacha20Poly1305Seal(key: ck, nonce: cn, aad: ca, plaintext: cp);
      expect(
          _toHex(sealed),
          'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6'
          '3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36'
          '92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc'
          '3ff4def08e4b7a9de576d26586cec64b6116'
          '1ae10b594f09e26a7e902ecbd0600691');
      expect(_toHex(chacha20Poly1305Open(key: ck, nonce: cn, aad: ca, ciphertextAndTag: sealed)),
          _toHex(cp));

      final bad = Uint8List.fromList(sealed)..[sealed.length - 1] ^= 0x40;
      expect(
          () => chacha20Poly1305Open(key: ck, nonce: cn, aad: ca, ciphertextAndTag: bad),
          throwsA(isA<QuicCryptoException>()));
      expect(constantTimeEquals(const [1, 2, 3], const [1, 2, 3]), isTrue);
      expect(constantTimeEquals(const [1, 2, 3], const [1, 2, 4]), isFalse);
      expect(constantTimeEquals(const [1, 2], const [1, 2, 3]), isFalse);
    });
  });

  group('QUIC v1 codec (RFC 9000 / RFC 9001)', () {
    test('variable-length integers match RFC 9000 Appendix A.1', () {
      final vectors = <int, String>{
        0: '00',
        37: '25',
        63: '3f',
        64: '4040',
        15293: '7bbd',
        16383: '7fff',
        16384: '80004000',
        494878333: '9d7f3e7d',
        1073741823: 'bfffffff',
        1073741824: 'c000000040000000',
        151288809941952652: 'c2197c5eff14e88c',
        QuicVarInt.max: 'ffffffffffffffff',
      };
      for (final entry in vectors.entries) {
        final encoded = QuicVarInt.encode(entry.key);
        expect(_toHex(encoded), entry.value, reason: 'encode ${entry.key}');
        expect(QuicByteReader(encoded).readVarInt(), entry.key);
      }
      expect(() => QuicVarInt.encode(-1), throwsRangeError);
      expect(() => QuicVarInt.encode(QuicVarInt.max + 1), throwsRangeError);
      expect(() => QuicByteReader(_hex('40')).readVarInt(), throwsA(isA<QuicException>()));
      expect(() => QuicByteReader(_hex('8000')).readVarInt(), throwsA(isA<QuicException>()));
      // Non-minimal 2-byte encoding of 0 is rejected in strict mode.
      expect(
          () => QuicByteReader(_hex('4000'), requireMinimalVarInts: true).readVarInt(),
          throwsA(isA<QuicProtocolException>()));
    });

    test('Initial secrets and keys match RFC 9001 Appendix A.1/A.2', () {
      final dcid = _hex('8394c8f03e515708');
      final s = QuicInitialSecrets.derive(dcid);
      expect(_toHex(s.initialSecret),
          '7db5df06e7a69e432496adedb00851923595221596ae2ae9fb8115c1e9ed0a44');
      expect(_toHex(s.clientInitialSecret),
          'c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea');
      expect(_toHex(s.serverInitialSecret),
          '3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b');
      expect(_toHex(s.client.key), '1f369613dd76d5467730efcbe3b1a22d');
      expect(_toHex(s.client.iv), 'fa044b2f42a3fd3b46fb255c');
      expect(_toHex(s.client.hpKey), '9f50449e04a0e810283a1e9933adedd2');
      expect(_toHex(s.server.key), 'cf3a5331653c364c88f0f379b6067e37');
      expect(_toHex(s.server.iv), '0ac1493ca1905853b0bba03e');
      expect(_toHex(s.server.hpKey), 'c206b8d9b9f0f37644430b490eeaa314');
    });

    test('Retry integrity tag matches RFC 9001 Appendix A.4 and verifies', () {
      final odcid = QuicConnectionId.fromHex('8394c8f03e515708');
      final packet = QuicPacketCodec.buildRetryPacket(
        originalDestinationConnectionId: odcid,
        destinationConnectionId: QuicConnectionId(const <int>[]),
        sourceConnectionId: QuicConnectionId.fromHex('f067a5502a4262b5'),
        token: utf8.encode('token'),
      );
      expect(
          _toHex(packet),
          'ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba');
      final parsed = QuicPacketCodec.parseAndVerifyRetryPacket(packet,
          originalDestinationConnectionId: odcid);
      expect(parsed.sourceConnectionId.toHex(), 'f067a5502a4262b5');
      expect(parsed.destinationConnectionId.isEmpty, isTrue);
      expect(_ascii(parsed.token), 'token');
      expect(_toHex(parsed.integrityTag), '04a265ba2eff4d829058fb3f0f2496ba');

      final tampered = Uint8List.fromList(packet);
      tampered[tampered.length - 1] ^= 0xff;
      expect(
          () => QuicPacketCodec.parseAndVerifyRetryPacket(tampered,
              originalDestinationConnectionId: odcid),
          throwsA(isA<QuicProtocolException>()));
      expect(
          () => QuicPacketCodec.parseAndVerifyRetryPacket(packet,
              originalDestinationConnectionId: QuicConnectionId.fromHex('0001020304050607')),
          throwsA(isA<QuicProtocolException>()));
    });

    test('version negotiation and long/short headers parse and encode', () {
      final vn = QuicPacketCodec.encodeVersionNegotiation(
        destinationConnectionId: QuicConnectionId.fromHex('0102030405060708'),
        sourceConnectionId: QuicConnectionId.fromHex('1112131415161718'),
        supportedVersions: const <int>[QuicVersions.v1, QuicVersions.v2],
      );
      final header = QuicLongHeader.parse(vn);
      expect(header.isVersionNegotiation, isTrue);
      expect(header.version, 0);
      expect(header.supportedVersions, <int>[QuicVersions.v1, QuicVersions.v2]);
      expect(header.destinationConnectionId.toHex(), '0102030405060708');
      expect(
          () => QuicPacketCodec.decodeProtectedLongPacket(
              vn, QuicInitialSecrets.derive(const <int>[1]).client),
          throwsA(isA<QuicProtocolException>()));

      expect(
          () => QuicLongHeader.parse(_hex('83000001')),
          throwsA(isA<QuicProtocolException>()));
      expect(
          () => QuicLongHeader.parse(Uint8List.fromList(<int>[0x00, 1, 2, 3])),
          throwsA(isA<QuicProtocolException>()));
    });

    test('Initial packet protection round-trips and authenticates (AES + ChaCha)', () {
      final dcid = QuicConnectionId.fromHex('8394c8f03e515708');
      final scid = QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8');
      final secrets = QuicInitialSecrets.derive(dcid.bytes);
      final crypto = QuicFrameCodec.encode(
          QuicCryptoFrame(offset: 0, data: utf8.encode('hello quic')));
      final packet = QuicPacketCodec.protectLongPacket(
        packetType: QuicLongPacketType.initial,
        destinationConnectionId: dcid,
        sourceConnectionId: scid,
        protection: secrets.client,
        packetNumber: 0,
        plaintext: crypto,
        token: const <int>[0xde, 0xad],
        minDatagramLength: 1200,
      );
      expect(packet.length, greaterThanOrEqualTo(1200));
      final parsedHeader = QuicLongHeader.parse(packet);
      expect(parsedHeader.packetType, QuicLongPacketType.initial);
      expect(parsedHeader.destinationConnectionId, dcid);
      expect(parsedHeader.sourceConnectionId, scid);
      expect(parsedHeader.token, const <int>[0xde, 0xad]);
      final decoded = QuicPacketCodec.decodeProtectedLongPacket(packet, secrets.client);
      expect(decoded.kind, QuicPacketKind.initial);
      expect(decoded.packetNumber, 0);
      final decodedFrames = QuicFrameCodec.decodeAll(decoded.plaintext);
      final cryptoFrame =
          decodedFrames.whereType<QuicCryptoFrame>().single;
      expect(_ascii(cryptoFrame.data), 'hello quic');
      expect(decodedFrames.whereType<QuicPaddingFrame>(), isNotEmpty);
      expect(
          () => QuicPacketCodec.decodeProtectedLongPacket(packet, secrets.server),
          throwsA(isA<QuicProtocolException>()));

      final tampered = Uint8List.fromList(packet);
      tampered[tampered.length - 20] ^= 0x01;
      expect(
          () => QuicPacketCodec.decodeProtectedLongPacket(tampered, secrets.client),
          throwsA(isA<QuicProtocolException>()));

      // ChaCha20-Poly1305 1-RTT short packets.
      final cSecret = hmacSha256(utf8.encode('test'), utf8.encode('client'));
      final chacha = QuicPacketProtection.fromSecret(
          cSecret, QuicCipherSuite.chacha20Poly1305Sha256);
      final plaintext = QuicFrameCodec.encode(QuicStreamFrame(
          streamId: 0, offset: 0, data: utf8.encode('streamed body'), fin: true));
      final short = QuicPacketCodec.protectShortPacket(
        destinationConnectionId: scid,
        protection: chacha,
        packetNumber: 7,
        plaintext: plaintext,
        packetNumberLength: 2,
      );
      final shortDecoded = QuicPacketCodec.decodeProtectedShortPacket(
        short,
        destinationConnectionIdLength: scid.length,
        protection: chacha,
        largestReceivedPacketNumber: 5,
      );
      expect(shortDecoded.kind, QuicPacketKind.oneRtt);
      expect(shortDecoded.packetNumber, 7);
      expect(shortDecoded.destinationConnectionId, scid);
      expect(_ascii(shortDecoded.plaintext), _ascii(plaintext));
    });

    test('packet number encode/decode and truncation rules', () {
      expect(QuicPacketNumber.minLength(0, -1), 1);
      expect(QuicPacketNumber.minLength(0x7e, -1), 1);
      expect(QuicPacketNumber.minLength(0x7f, -1), 2);
      expect(QuicPacketNumber.minLength(0x80, -1), 2);
      expect(QuicPacketNumber.minLength(0x8000, -1), 3);
      expect(QuicPacketNumber.minLength(0x800000, -1), 4);
      expect(_toHex(QuicPacketNumber.encode(0x12345678, 2)), '5678');
      expect(QuicPacketNumber.decode(0x5678, 2, 0x12345677), 0x12345678);
      expect(QuicPacketNumber.decode(0x5678, 2, 0x12345600), 0x12345678);
      // Wrap-around below largest received.
      expect(QuicPacketNumber.decode(0x01, 1, 0x100), 0x101);
      // Reconstruct a number whose low byte wrapped past 255.
      expect(QuicPacketNumber.decode(0xff, 1, 0xff), 0xff);
      expect(QuicPacketNumber.decode(0x00, 1, 0xff), 0x100);
      expect(() => QuicPacketNumber.encode(1, 0), throwsRangeError);
      expect(() => QuicPacketNumber.encode(1, 5), throwsRangeError);
    });

    test('QUIC frames round-trip and malformed frames are rejected', () {
      final frames = <QuicFrame>[
        const QuicPaddingFrame(4),
        const QuicPingFrame(),
        QuicAckFrame.fromPacketNumbers(const <int>[8, 7, 5, 2, 1, 0]),
        QuicResetStreamFrame(streamId: 4, errorCode: 0x10c, finalSize: 42),
        const QuicStopSendingFrame(streamId: 4, errorCode: 0x10c),
        QuicCryptoFrame(offset: 10, data: utf8.encode('crypto')),
        QuicStreamFrame(
            streamId: 0, offset: 10, data: utf8.encode('hello'), fin: true),
        QuicStreamFrame(streamId: 2, offset: 0, data: const <int>[1, 2, 3]),
        const QuicMaxDataFrame(1000000),
        const QuicMaxStreamDataFrame(streamId: 0, maxStreamData: 65536),
        const QuicMaxStreamsFrame(maxStreams: 32, bidirectional: true),
        const QuicMaxStreamsFrame(maxStreams: 8, bidirectional: false),
        const QuicDataBlockedFrame(1000),
        const QuicStreamDataBlockedFrame(streamId: 0, limit: 500),
        const QuicStreamsBlockedFrame(limit: 4, bidirectional: true),
        QuicNewConnectionIdFrame(
          sequenceNumber: 1,
          retirePriorTo: 0,
          connectionId: QuicConnectionId.fromHex('0102030405060708'),
          statelessResetToken: Uint8List(16),
        ),
        const QuicConnectionCloseFrame(
            errorCode: 0x0a, frameType: 0x08, reason: 'protocol violation'),
        const QuicConnectionCloseFrame(
            errorCode: 0x10c, reason: 'cancelled', application: true),
        const QuicHandshakeDoneFrame(),
      ];
      final encoded = QuicFrameCodec.encodeAll(frames);
      final decoded = QuicFrameCodec.decodeAll(encoded);
      expect(decoded.length, frames.length);
      // Canonical re-encode matches the original byte stream.
      expect(_toHex(QuicFrameCodec.encodeAll(decoded)), _toHex(encoded));

      final ack = decoded[2] as QuicAckFrame;
      expect(ack.largestAcknowledged, 8);
      expect(ack.additionalRanges.length, 2);
      for (final pn in <int>[0, 1, 2, 5, 7, 8]) {
        expect(ack.acknowledges(pn), isTrue, reason: 'pn $pn');
      }
      for (final pn in <int>[3, 4, 6, 9]) {
        expect(ack.acknowledges(pn), isFalse, reason: 'pn $pn');
      }
      final streamFrame = decoded[6] as QuicStreamFrame;
      expect(streamFrame.streamId, 0);
      expect(streamFrame.offset, 10);
      expect(streamFrame.fin, isTrue);
      expect(_ascii(streamFrame.data), 'hello');
      final nc = decoded[15] as QuicNewConnectionIdFrame;
      expect(nc.connectionId.toHex(), '0102030405060708');

      // Truncated CRYPTO frame.
      expect(() => QuicFrameCodec.decodeAll(_hex('06040a01')),
          throwsA(isA<QuicProtocolException>()));
      // Unknown frame type.
      expect(() => QuicFrameCodec.decodeAll(_hex('3f')),
          throwsA(isA<QuicProtocolException>()));
      // ACK claiming an invalid range.
      expect(() => QuicFrameCodec.decodeAll(_hex('020500')),
          throwsA(isA<QuicProtocolException>()));
      // STREAM frame with frame length beyond known stream length.
      final reader = QuicByteReader(_hex('0800050102030405'));
      expect(
          () => QuicFrameCodec.decodeOne(reader, knownStreamLength: 2),
          throwsA(isA<QuicProtocolException>()));
    });

    test('congestion controller basics (slow start, ack, loss)', () {
      final cc = QuicCongestionController(maxDatagramSize: 1200);
      expect(cc.congestionWindow, 12000);
      expect(cc.canSend(12000), isTrue);
      cc.onPacketSent(6000);
      cc.onPacketSent(6000);
      expect(cc.bytesInFlight, 12000);
      expect(cc.canSend(1), isFalse);
      cc.onPacketAcked(1200);
      expect(cc.bytesInFlight, 10800);
      expect(cc.congestionWindow, 13200);
      cc.onPacketLost(1200);
      expect(cc.congestionWindow, 6600);
      expect(cc.bytesInFlight, 9600);
      expect(cc.slowStartThreshold, 6600);
      // Congestion avoidance grows linearly.
      final before = cc.congestionWindow;
      cc.onPacketAcked(1200);
      expect(cc.congestionWindow, greaterThan(before));
      expect(cc.congestionWindow, 6818);
      cc.onCongestionEvent();
      expect(cc.congestionWindow, 3409);
    });
  });

  group('QPACK (RFC 9204)', () {
    test('static table indices and RFC 9204 B.1 request encoding', () {
      expect(QpackStaticTable.length, 100);
      expect(QpackStaticTable.at(0), const Http3Header(':authority', ''));
      expect(QpackStaticTable.at(17), const Http3Header(':method', 'GET'));
      expect(QpackStaticTable.at(23), const Http3Header(':scheme', 'https'));
      expect(QpackStaticTable.at(25), const Http3Header(':status', '200'));
      expect(QpackStaticTable.at(99), const Http3Header('x-frame-options', 'sameorigin'));
      expect(() => QpackStaticTable.at(100), throwsA(isA<QpackException>()));

      const encoder = QpackEncoder();
      final headers = const <Http3Header>[
        Http3Header(':method', 'GET'),
        Http3Header(':scheme', 'https'),
        Http3Header(':path', '/'),
        Http3Header(':authority', 'www.example.com'),
      ];
      final encoded = encoder.encodeFieldSection(headers);
      expect(
          _toHex(encoded),
          '0000d1d7c1500f'
          '7777772e6578616d706c652e636f6d');
      final decoded = const QpackDecoder().decodeFieldSection(encoded);
      expect(decoded, headers);
    });

    test('prefix integers, static names, literals, sensitive headers, Huffman', () {
      // 4-bit prefix continuation (static name index 46 = content-type).
      expect(_toHex(QpackInteger.encode(46, 4, highBits: 0x50)), '5f1f');
      final r = QuicByteReader(_hex('5f1f'));
      final first = r.readUint8();
      expect(QpackInteger.decodeFromFirst(r, 4, first), 46);
      expect(_toHex(QpackInteger.encode(15, 4, highBits: 0x50)), '5f00');
      expect(QpackInteger.decodeFromFirst(QuicByteReader(_hex('00')), 4, 0x5f), 15);
      expect(() => QpackInteger.decodeFromFirst(QuicByteReader(_hex('ff80')), 4, 0x5f),
          throwsA(isA<QpackException>()));

      const headers = <Http3Header>[
        Http3Header(':method', 'POST'),
        Http3Header(':scheme', 'https'),
        Http3Header(':path', '/submit?x=1'),
        Http3Header(':authority', 'example.test'),
        Http3Header('content-type', 'text/plain'),
        Http3Header('x-literal-name', 'literal value'),
        Http3Header('authorization', 'Bearer secret'),
        Http3Header('cookie', 'a=b'),
        Http3Header('x-empty', ''),
      ];
      for (final useHuffman in <bool>[false, true]) {
        final encoder = QpackEncoder(useHuffman: useHuffman);
        final encoded = encoder.encodeFieldSection(headers);
        final decoded = const QpackDecoder().decodeFieldSection(encoded);
        expect(decoded, headers, reason: 'huffman=$useHuffman');
      }
      // Sensitive headers are never indexed / never referenced by static index.
      final sensitiveBlock =
          const QpackEncoder().encodeFieldSection(const [Http3Header('authorization', 'Bearer secret')]);
      // prefix 00 00, then literal-with-name-reference N=1 T=1 (0x70...) for
      // static index 86 (authorization).
      expect(sensitiveBlock[0], 0x00);
      expect(sensitiveBlock[1], 0x00);
      expect(sensitiveBlock[2] & 0xf0, 0x70);
      // Indexed static :status 200 encodes as 0xd9.
      final statusBlock =
          const QpackEncoder().encodeFieldSection(const [Http3Header(':status', '200')]);
      expect(_toHex(statusBlock), '0000d9');
    });

    test('dynamic table references and malformed blocks are rejected', () {
      const decoder = QpackDecoder(maxTableCapacity: 0);
      // Required Insert Count nonzero with capacity 0.
      expect(() => decoder.decodeFieldSection(_hex('0100')),
          throwsA(isA<QpackException>()));
      // Dynamic indexed field line (T=0) with RIC=0.
      expect(() => decoder.decodeFieldSection(_hex('000080')),
          throwsA(isA<QpackException>()));
      // Dynamic name reference (T=0, index 0).
      expect(() => decoder.decodeFieldSection(_hex('000040')),
          throwsA(isA<QpackException>()));
      // Post-base indexed field line and post-base name reference.
      expect(() => decoder.decodeFieldSection(_hex('000010')),
          throwsA(isA<QpackException>()));
      expect(() => decoder.decodeFieldSection(_hex('000000')),
          throwsA(isA<QpackException>()));
      // Invalid static index 100 (6-bit prefix continuation).
      expect(() => decoder.decodeFieldSection(_hex('0000ff25')),
          throwsA(isA<QpackException>()));
      // Truncated literal value.
      expect(() => decoder.decodeFieldSection(_hex('000050056162')),
          throwsA(isA<QpackException>()));
      // Field section size limit.
      expect(
          () => const QpackDecoder(maxFieldSectionSize: 2)
              .decodeFieldSection(_hex('0000d9')),
          throwsA(isA<QpackException>()));
      // Huffman flag with invalid code/padding.
      expect(() => const QpackDecoder().decodeFieldSection(_hex('000029ff00')),
          throwsA(isA<QpackException>()));
    });
  });

  group('HTTP/3 frames, settings and header validation', () {
    test('frame encode/parse across split chunks and limits', () {
      final headers = Http3FrameCodec.encodeHeaders(_hex('0000d9'));
      final data = Http3FrameCodec.encodeData(utf8.encode('body'));
      final wire = <int>[...headers, ...data];
      final parser = Http3FrameParser();
      final frames = <Http3Frame>[];
      for (final byte in wire) {
        frames.addAll(parser.addBytes(<int>[byte]));
      }
      expect(frames.length, 2);
      expect(frames[0].type, Http3FrameType.headers);
      expect(_toHex(frames[0].payload), '0000d9');
      expect(frames[1].type, Http3FrameType.data);
      expect(_ascii(frames[1].payload), 'body');
      expect(parser.bufferedBytes, 0);

      final huge = Http3FrameParser(maxFrameSize: 4);
      expect(
          () => huge.addBytes(<int>[Http3FrameType.data, 0x05, 1, 2, 3, 4, 5]),
          throwsA(isA<Http3Exception>()));
    });

    test('SETTINGS codec and validation', () {
      final settings = Http3Settings(<int, int>{
        Http3SettingId.qpackMaxTableCapacity: 0,
        Http3SettingId.maxFieldSectionSize: 65536,
        Http3SettingId.enableConnectProtocol: 1,
        0x99: 7,
      });
      final encoded = settings.encodePayload();
      final decoded = Http3Settings.decode(encoded);
      expect(decoded.qpackMaxTableCapacity, 0);
      expect(decoded.maxFieldSectionSize, 65536);
      expect(decoded.enableConnectProtocol, isTrue);
      expect(decoded[0x99], 7);
      // Duplicate setting.
      expect(() => Http3Settings.decode(_hex('01000100')), throwsA(isA<Http3Exception>()));
      // Forbidden HTTP/2 setting 0x2.
      expect(() => Http3Settings.decode(_hex('0201')), throwsA(isA<Http3Exception>()));
      // Missing value.
      expect(() => Http3Settings.decode(_hex('01')), throwsA(isA<Http3Exception>()));
    });

    test('request pseudo-header construction and validation errors', () {
      final fields = buildHttp3RequestHeaders(
        method: 'get',
        uri: Uri.parse('https://example.com:8443/path?q=1'),
        headers: const <Http3Header>[
          Http3Header('accept', 'application/json'),
          Http3Header('te', 'trailers'),
          Http3Header('x-custom', 'v'),
        ],
      );
      expect(fields.sublist(0, 4), const <Http3Header>[
        Http3Header(':method', 'GET'),
        Http3Header(':scheme', 'https'),
        Http3Header(':authority', 'example.com:8443'),
        Http3Header(':path', '/path?q=1'),
      ]);
      expect(fields.length, 7);

      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET', uri: Uri.parse('http://example.com/')),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header('Connection', 'keep-alive')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header('connection', 'keep-alive')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header('te', 'gzip')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header('host', 'example.com')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header(':method', 'GET')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header('bad name', 'x')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => buildHttp3RequestHeaders(
              method: 'GET',
              uri: Uri.parse('https://example.com/'),
              headers: const [Http3Header('x-test', 'bad\r\nvalue')]),
          throwsA(isA<Http3Exception>()));
    });

    test('response header parsing, informational and trailers', () {
      final parsed = parseHttp3ResponseHeaders(const <Http3Header>[
        Http3Header(':status', '200'),
        Http3Header('content-type', 'text/plain'),
      ]);
      expect(parsed.status, 200);
      expect(parsed.headers.length, 1);

      expect(
          parseHttp3ResponseHeaders(
              const <Http3Header>[Http3Header(':status', '103')]).status,
          103);
      expect(
          () => parseHttp3ResponseHeaders(
              const <Http3Header>[Http3Header(':status', '700')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => parseHttp3ResponseHeaders(const <Http3Header>[
            Http3Header(':status', '200'),
            Http3Header('x-a', '1'),
            Http3Header(':status', '201'),
          ]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => parseHttp3ResponseHeaders(
              const <Http3Header>[Http3Header('content-type', 'text/plain')]),
          throwsA(isA<Http3Exception>()));
      expect(
          () => parseHttp3ResponseHeaders(
              const <Http3Header>[Http3Header('connection', 'close')]),
          throwsA(isA<Http3Exception>()));

      final trailerFields = parseHttp3ResponseHeaders(
          const <Http3Header>[Http3Header('x-trailer', 'done')],
          trailers: true);
      expect(trailerFields.status, 0);
      expect(trailerFields.headers.single.value, 'done');
      expect(
          () => parseHttp3ResponseHeaders(
              const <Http3Header>[Http3Header(':status', '200')],
              trailers: true),
          throwsA(isA<Http3Exception>()));

      final goAway = Http3FrameCodec.decodeGoAway(
          Http3FrameCodec.encodeGoAway(streamId: 0, lastStreamId: 4).sublist(2));
      expect(goAway, (0, 4));
    });
  });

  group('Alt-Svc h3 parsing, cache expiry and routing', () {
    final origin = Uri.parse('https://example.com/');

    test('parse h3 alternatives, parameters, IPv6, multiple entries and clear', () {
      final t0 = DateTime.utc(2026, 1, 1, 12);
      final parsed = AltSvcH3Parser.parse(
          'h3="alt.example.com:8443"; ma=3600; persist=1, h3=":9443"; ma=60, h2=":443"',
          origin: origin,
          now: t0);
      expect(parsed.clear, isFalse);
      expect(parsed.alternatives.length, 3);
      final first = parsed.alternatives[0];
      expect(first.protocol, 'h3');
      expect(first.host, 'alt.example.com');
      expect(first.port, 8443);
      expect(first.maxAgeSeconds, 3600);
      expect(first.persist, isTrue);
      expect(first.expiresAt, t0.add(const Duration(seconds: 3600)));
      expect(first.isExpired(t0), isFalse);
      expect(first.isExpired(t0.add(const Duration(seconds: 3600))), isTrue);
      final second = parsed.alternatives[1];
      expect(second.host, 'example.com');
      expect(second.port, 9443);
      expect(second.maxAgeSeconds, 60);
      expect(second.persist, isFalse);
      expect(parsed.alternatives[2].protocol, 'h2');
      expect(parsed.h3Alternatives.length, 2);

      final v6 = AltSvcH3Parser.parse('h3="[2001:db8::1]:8443"; ma=10',
          origin: origin, now: t0);
      expect(v6.alternatives.single.host, '2001:db8::1');
      expect(v6.alternatives.single.port, 8443);
      expect(v6.alternatives.single.authority, '[2001:db8::1]:8443');

      expect(AltSvcH3Parser.parse('clear', origin: origin, now: t0).clear, isTrue);
      expect(AltSvcH3Parser.parse('CLEAR', origin: origin, now: t0).clear, isTrue);

      final invalid = AltSvcH3Parser.parse(
          'h3="bad host:443", h3=noquotes, h3="example.com:0", '
          'h3="example.com:99999", h3="::1:443", h3="x:443"; ma=-1, '
          'h3="ok.example:443"; ma=5',
          origin: origin,
          now: t0);
      expect(invalid.alternatives.length, 1);
      expect(invalid.alternatives.single.host, 'ok.example');

      // Default max-age is 86400 seconds.
      final defaultAge = AltSvcH3Parser.parse('h3="alt.example:443"',
          origin: origin, now: t0);
      expect(defaultAge.alternatives.single.maxAgeSeconds, 86400);
    });

    test('cache stores, expires, clears and serializes alternatives', () {
      final t0 = DateTime.utc(2026, 2, 1);
      final cache = AltSvcH3Cache(clock: () => t0);
      cache.applyHeader(
          Uri.parse('https://EXAMPLE.com:443/start'),
          'h3="alt.example:8443"; ma=60, h3="second.example:443"; ma=120');
      expect(cache.length, 1);
      final alt = cache.lookup(Uri.parse('https://example.com/other'));
      expect(alt, isNotNull);
      // Longest remaining lifetime is preferred.
      expect(alt!.host, 'second.example');
      expect(alt.port, 443);
      expect(cache.lookup(Uri.parse('https://example.com/'),
          now: t0.add(const Duration(seconds: 60))), isNotNull);
      expect(cache.lookup(Uri.parse('https://example.com/'),
          now: t0.add(const Duration(seconds: 121))), isNull);
      expect(cache.length, 0);

      // ma=0 is immediately expired and not stored.
      cache.applyHeader(origin, 'h3="alt.example:8443"; ma=0', now: t0);
      expect(cache.lookup(origin, now: t0), isNull);

      // h2 and draft h3-29 are not stored as usable h3 routes.
      cache.applyHeader(origin, 'h2=":443"; ma=60, h3-29=":443"; ma=60', now: t0);
      expect(cache.lookup(origin, now: t0), isNull);

      // clear removes entries.
      cache.applyHeader(origin, 'h3="alt.example:8443"; ma=60', now: t0);
      expect(cache.lookup(origin, now: t0), isNotNull);
      cache.applyHeader(origin, 'clear', now: t0);
      expect(cache.lookup(origin, now: t0), isNull);

      // Snapshot/restore (in-memory persistence).
      cache.applyHeader(origin, 'h3="alt.example:8443"; ma=300; persist=1',
          now: t0);
      final snapshot = cache.serialize();
      final restored = AltSvcH3Cache(clock: () => t0)..restore(snapshot);
      final restoredAlt = restored.lookup(origin, now: t0);
      expect(restoredAlt?.host, 'alt.example');
      expect(restoredAlt?.port, 8443);
      expect(restoredAlt?.persist, isTrue);
    });

    test('chooseProtocol routes https to h3 alt or falls back to h2/http11', () {
      final t0 = DateTime.utc(2026, 3, 1);
      final cache = AltSvcH3Cache(clock: () => t0);
      final uri = Uri.parse('https://example.com/path?q=1');

      final fallback = chooseProtocol(uri, cache);
      expect(fallback.protocol, HttpProtocol.h2);
      expect(fallback.host, 'example.com');
      expect(fallback.port, 443);
      expect(fallback.viaAltSvc, isFalse);
      expect(chooseProtocol(uri, null).protocol, HttpProtocol.h2);

      cache.applyHeader(uri, 'h3="alt.example.com:8443"; ma=30', now: t0);
      final routed = chooseProtocol(uri, cache, now: t0);
      expect(routed.protocol, HttpProtocol.h3);
      expect(routed.host, 'alt.example.com');
      expect(routed.port, 8443);
      expect(routed.viaAltSvc, isTrue);
      expect(routed.alternative?.protocol, 'h3');
      expect(routed.targetUri.toString(), 'https://alt.example.com:8443/path?q=1');

      final expired = chooseProtocol(uri, cache,
          now: t0.add(const Duration(seconds: 31)));
      expect(expired.protocol, HttpProtocol.h2);

      final httpChoice = chooseProtocol(Uri.parse('http://example.com/'), cache);
      expect(httpChoice.protocol, HttpProtocol.http11);
      expect(httpChoice.port, 80);
      expect(httpChoice.targetUri.toString(), 'http://example.com/');
    });
  });

  group('end-to-end HTTP/3 over fake QUIC handshake', () {
    late LoopbackQuicTransport clientTransport;
    late LoopbackQuicTransport serverTransport;
    late _FakeH3Server server;
    late Http3Client client;

    Future<Http3Client> startClient({
      Duration? requestTimeout,
      int maxBodySize = 8 * 1024 * 1024,
      QuicTransportConfig? config,
    }) async {
      final pair = LoopbackQuicTransport.pair();
      clientTransport = pair.$1;
      serverTransport = pair.$2;
      server = _FakeH3Server(serverTransport)..start();
      final c = Http3Client.withTransport(
        transport: clientTransport,
        handshakeProvider: FakeHandshakeProvider(),
        host: 'example.test',
        port: 443,
        config: config ?? const QuicTransportConfig(),
        requestTimeout: requestTimeout ?? const Duration(seconds: 3),
        maxBodySize: maxBodySize,
        localConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
        destinationConnectionId: QuicConnectionId.fromHex('8394c8f03e515708'),
        random: math.Random(7),
      );
      await c.establish();
      return c;
    }

    tearDown(() async {
      try {
        await client.close();
      } catch (_) {}
      try {
        await server.close();
      } catch (_) {}
    });

    test('GET request/response with settings, headers and body', () async {
      client = await startClient();
      expect(client.connection.negotiatedProtocol, 'h3');
      expect(client.isEstablished, isTrue);
      expect(client.serverSettings, isNotNull);
      expect(client.serverSettings!.qpackMaxTableCapacity, 0);
      expect(client.localSettings[Http3SettingId.qpackMaxTableCapacity], 0);
      expect(server.clientSettings?.qpackBlockedStreams, 0);

      final response =
          await client.get(Uri.parse('https://example.test:443/hello'));
      expect(response.statusCode, 200);
      expect(response.isSuccessful, isTrue);
      expect(response.bodyText, 'hello from fake h3');
      expect(response.header('content-type'), 'text/plain; charset=utf-8');
      expect(response.header('x-server'), 'fake-h3');
      expect(response.header('content-length'), '${response.body.length}');
      expect(response.alpnProtocol, 'h3');
      expect(response.serverSettings, isNotNull);
      expect(response.streamId, 0);
      expect(server.requests.single.method, 'GET');
      expect(server.requests.single.path, '/hello');
      expect(server.requests.single.authority, 'example.test');
      expect(server.requests.single.scheme, 'https');
      // Server included ACK frames; client processed them (some bytes acked).
      expect(client.connection.congestion.bytesInFlight,
          lessThan(client.connection.congestion.congestionWindow));
    });

    test('POST echo, custom/QPACK headers, literal names and sensitive header',
        () async {
      client = await startClient();
      final response = await client.post(
        Uri.parse('https://example.test:443/echo?x=1'),
        headers: const <Http3Header>[
          Http3Header('authorization', 'Bearer secret'),
          Http3Header('x-literal', 'value'),
          Http3Header('te', 'trailers'),
        ],
        body: utf8.encode('request body payload'),
        contentType: 'text/plain',
      );
      expect(response.statusCode, 200);
      expect(response.bodyText, 'request body payload');
      expect(response.header('x-method'), 'POST');
      expect(response.header('x-echo-path'), '/echo?x=1');
      expect(response.header('x-auth-seen'), 'yes');
      final req = server.requests.single;
      expect(req.method, 'POST');
      expect(req.bodyText, 'request body payload');
      expect(req.headers['content-type'], 'text/plain');
      expect(req.headers['x-literal'], 'value');
      expect(req.headers['authorization'], 'Bearer secret');
      expect(req.headers['te'], 'trailers');
    });

    test('informational 1xx, trailers, 204 and large body', () async {
      client = await startClient();
      final info = await client
          .get(Uri.parse('https://example.test:443/informational'));
      expect(info.statusCode, 200);
      expect(info.bodyText, 'after 103');
      expect(info.informational.length, 1);
      expect(info.informational.single.statusCode, 103);
      expect(info.informational.single.headers.single.name, 'link');

      final trailers =
          await client.get(Uri.parse('https://example.test:443/trailers'));
      expect(trailers.statusCode, 200);
      expect(trailers.bodyText, 'with trailers');
      expect(trailers.trailers.single, const Http3Header('x-trailer', 'done'));
      expect(trailers.header('trailer'), 'x-trailer');

      final noContent =
          await client.get(Uri.parse('https://example.test:443/status/204'));
      expect(noContent.statusCode, 204);
      expect(noContent.body, isEmpty);

      final large =
          await client.get(Uri.parse('https://example.test:443/large'));
      expect(large.body.length, 128);
      expect(large.bodyText.startsWith('ABCDEFGHIJKLMNOPQRSTUVWXYZ'), isTrue);
    });

    test('fake QUIC connection handles multiple sequential requests', () async {
      client = await startClient();
      for (var i = 0; i < 3; i++) {
        final response =
            await client.get(Uri.parse('https://example.test:443/hello'));
        expect(response.statusCode, 200);
        expect(response.bodyText, 'hello from fake h3');
      }
      expect(server.requests.length, 3);
      expect(server.requests.map((r) => r.streamId).toList(), <int>[0, 4, 8]);
    });

    test('error paths: handshake unsupported, protocol mismatch, malformed responses',
        () async {
      // No handshake provider => honest clear unsupported error before UDP.
      await expectLater(
        Http3Client.connect(Uri.parse('https://example.test/')),
        throwsA(isA<QuicHandshakeUnsupportedException>().having(
            (e) => e.message, 'message', contains('TLS 1.3 handshake provider'))),
      );
      // Non-https rejected.
      await expectLater(
        Http3Client.connect(Uri.parse('http://example.test/')),
        throwsA(isA<Http3Exception>()
            .having((e) => e.errorCode, 'errorCode', Http3ErrorCode.generalProtocolError)),
      );

      // ALPN mismatch.
      final pair = LoopbackQuicTransport.pair();
      final server2 = _FakeH3Server(pair.$2)..start();
      final badClient = Http3Client.withTransport(
        transport: pair.$1,
        handshakeProvider: FakeHandshakeProvider(alpn: 'h2'),
        host: 'example.test',
        port: 443,
        requestTimeout: const Duration(seconds: 1),
        localConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
        destinationConnectionId: QuicConnectionId.fromHex('8394c8f03e515708'),
      );
      await expectLater(
        badClient.establish(),
        throwsA(isA<Http3Exception>()
            .having((e) => e.errorCode, 'errorCode', Http3ErrorCode.versionFallback)),
      );
      await badClient.close();
      await server2.close();

      // Malformed response: DATA frame before HEADERS.
      client = await startClient();
      await expectLater(
        client.get(Uri.parse('https://example.test:443/bad-data-first')),
        throwsA(isA<Http3Exception>()
            .having((e) => e.errorCode, 'errorCode', Http3ErrorCode.frameUnexpected)),
      );
      expect(client.isClosed, isTrue);
      await client.close();
      await server.close();

      // Malformed response: QPACK dynamic reference.
      client = await startClient();
      await expectLater(
        client.get(Uri.parse('https://example.test:443/bad-qpack')),
        throwsA(isA<Http3Exception>().having(
            (e) => e.errorCode,
            'errorCode',
            Http3ErrorCode.qpackDecompressionFailed)),
      );
      await client.close();
      await server.close();
    });

    test('request timeout cancels the stream; body limit rejects large body',
        () async {
      client = await startClient(
          requestTimeout: const Duration(milliseconds: 120));
      await expectLater(
        client.get(Uri.parse('https://example.test:443/slow')),
        throwsA(isA<Http3TimeoutException>()),
      );
      // Client remains usable for another request after cancelling one.
      final ok =
          await client.get(Uri.parse('https://example.test:443/hello'));
      expect(ok.statusCode, 200);
      await client.close();
      await server.close();

      client = await startClient(maxBodySize: 16);
      await expectLater(
        client.get(Uri.parse('https://example.test:443/large')),
        throwsA(isA<Http3Exception>()
            .having((e) => e.errorCode, 'errorCode', Http3ErrorCode.excessiveLoad)),
      );
      await client.close();
      await server.close();

      // Sending after close fails cleanly.
      await expectLater(
        client.get(Uri.parse('https://example.test:443/hello')),
        throwsA(isA<Http3Exception>()),
      );
    });

    test('real UDP loopback sockets carry QUIC packets and an HTTP/3 exchange',
        () async {
      final serverUdp = await UdpQuicTransport.bind(
          address: InternetAddress.loopbackIPv4, port: 0);
      final udpServer = _FakeH3Server(serverUdp)..start();
      final port = serverUdp.boundPort;
      final clientUdp =
          await UdpQuicTransport.connect(InternetAddress.loopbackIPv4.address, port);
      final udpClient = Http3Client.withTransport(
        transport: clientUdp,
        handshakeProvider: FakeHandshakeProvider(),
        host: '127.0.0.1',
        port: port,
        requestTimeout: const Duration(seconds: 3),
        localConnectionId: QuicConnectionId.fromHex('b1b2b3b4b5b6b7b8'),
        destinationConnectionId: QuicConnectionId.fromHex('c1c2c3c4c5c6c7c8'),
        random: math.Random(9),
      );
      try {
        await udpClient.establish();
        final response =
            await udpClient.get(Uri.parse('https://127.0.0.1:$port/hello'));
        expect(response.statusCode, 200);
        expect(response.bodyText, 'hello from fake h3');
        expect(udpServer.requests.single.path, '/hello');
        final post = await udpClient.post(
          Uri.parse('https://127.0.0.1:$port/echo'),
          body: utf8.encode('over real udp loopback'),
          contentType: 'text/plain',
        );
        expect(post.bodyText, 'over real udp loopback');
      } finally {
        await udpClient.close();
        await udpServer.close();
      }
    });

    test('PTO retransmits dropped Initial and 1-RTT packets', () async {
      final pair = LoopbackQuicTransport.pair();
      var droppedInitial = false;
      var droppedShort = false;
      final dropTransport = _DroppingTransport(pair.$1, (data, _) {
        if (!droppedInitial && (data[0] & 0x80) != 0) {
          droppedInitial = true;
          return true;
        }
        if (droppedInitial && !droppedShort && (data[0] & 0x80) == 0) {
          droppedShort = true;
          return true;
        }
        return false;
      });
      final srv = _FakeH3Server(pair.$2)..start();
      final c = Http3Client.withTransport(
        transport: dropTransport,
        handshakeProvider: FakeHandshakeProvider(),
        host: 'example.test',
        port: 443,
        config: const QuicTransportConfig(
          ptoBaseDelay: Duration(milliseconds: 40),
          maxPtoDelay: Duration(milliseconds: 120),
          handshakeTimeout: Duration(seconds: 2),
        ),
        requestTimeout: const Duration(seconds: 2),
        localConnectionId: QuicConnectionId.fromHex('d1d2d3d4d5d6d7d8'),
        destinationConnectionId: QuicConnectionId.fromHex('e1e2e3e4e5e6e7e8'),
        random: math.Random(13),
      );
      try {
        await c.establish();
        final response =
            await c.get(Uri.parse('https://example.test:443/hello'));
        expect(response.statusCode, 200);
        expect(response.bodyText, 'hello from fake h3');
        expect(droppedInitial, isTrue);
        expect(droppedShort, isTrue);
        expect(dropTransport.dropped, 2);
        // Retransmitted content was delivered to the server.
        expect(srv.requests.single.path, '/hello');
        expect(srv.clientSettings, isNotNull);
      } finally {
        await c.close();
        await srv.close();
      }
    });

    test('PTO retransmits until request timeout when packets keep dropping',
        () async {
      final pair = LoopbackQuicTransport.pair();
      var dropRequests = false;
      final dropTransport = _DroppingTransport(pair.$1, (data, _) {
        if (dropRequests && (data[0] & 0x80) == 0) return true;
        return false;
      });
      final srv = _FakeH3Server(pair.$2)..start();
      final c = Http3Client.withTransport(
        transport: dropTransport,
        handshakeProvider: FakeHandshakeProvider(),
        host: 'example.test',
        port: 443,
        config: const QuicTransportConfig(
          ptoBaseDelay: Duration(milliseconds: 30),
          maxPtoDelay: Duration(milliseconds: 90),
          handshakeTimeout: Duration(seconds: 2),
        ),
        requestTimeout: const Duration(milliseconds: 260),
        localConnectionId: QuicConnectionId.fromHex('f1f2f3f4f5f6f7f8'),
        destinationConnectionId: QuicConnectionId.fromHex('a1a2a3a4a5a6a7a8'),
        random: math.Random(17),
      );
      try {
        await c.establish();
        dropRequests = true;
        final before = dropTransport.dropped;
        await expectLater(
          c.get(Uri.parse('https://example.test:443/hello')),
          throwsA(isA<Http3TimeoutException>()),
        );
        expect(dropTransport.dropped - before, greaterThanOrEqualTo(2));
        expect(c.connection.ptoCount, greaterThanOrEqualTo(2));
        expect(c.connection.ptoDelay,
            greaterThan(const Duration(milliseconds: 30)));
      } finally {
        await c.close();
        await srv.close();
      }
    });

    test('QUIC key update works in both directions and toggles key phase',
        () async {
      client = await startClient(
        requestTimeout: const Duration(seconds: 3),
        config: const QuicTransportConfig(
          ptoBaseDelay: Duration(milliseconds: 40),
          maxPtoDelay: Duration(milliseconds: 120),
          handshakeTimeout: Duration(seconds: 2),
        ),
      );
      expect(client.connection.localKeyPhase, isFalse);
      expect(client.connection.remoteKeyPhase, isFalse);

      // Peer-initiated update.
      server.initiateServerKeyUpdate();
      await _waitUntil(
        () => client.connection.remoteKeyUpdateCount == 1,
        reason: 'client processes peer key update',
      );
      expect(client.connection.remoteKeyPhase, isTrue);
      expect(client.connection.remoteKeyUpdateCount, 1);
      expect(client.connection.localKeyPhase, isFalse);

      // Client-initiated update.
      await client.initiateKeyUpdate();
      expect(client.connection.localKeyPhase, isTrue);
      expect(client.connection.localKeyUpdateCount, 1);
      await _waitUntil(
        () => server.clientKeyUpdatesSeen == 1,
        reason: 'server processes client key update',
      );

      // Both directions encrypted with updated keys.
      var response = await client.get(Uri.parse('https://example.test:443/hello'));
      expect(response.statusCode, 200);
      expect(response.bodyText, 'hello from fake h3');

      // Second update toggles both phases back to false and derives the next
      // generation of traffic secrets.
      server.initiateServerKeyUpdate();
      await _waitUntil(
        () => client.connection.remoteKeyUpdateCount == 2,
        reason: 'client processes second peer key update',
      );
      expect(client.connection.remoteKeyPhase, isFalse);
      await client.initiateKeyUpdate();
      expect(client.connection.localKeyPhase, isFalse);
      expect(client.connection.localKeyUpdateCount, 2);
      await _waitUntil(
        () => server.clientKeyUpdatesSeen == 2,
        reason: 'server processes second client key update',
      );
      response =
          await client.get(Uri.parse('https://example.test:443/echo'));
      expect(response.statusCode, 200);
      expect(server.requests.last.path, '/echo');
      expect(client.connection.keyUpdateCount, 4);
    });
  });
}

// ---------------------------------------------------------------------------
// Test fake: deterministic QUIC handshake provider + minimal HTTP/3 server
// ---------------------------------------------------------------------------

final Uint8List _fakeSharedKey =
    Uint8List.fromList(List<int>.generate(32, (i) => 0x40 + (i % 32)));

String _hexTag(List<int> bytes) => _toHex(bytes);

Uint8List _fakeTrafficSecret(String label, List<int> dcid) =>
    hmacSha256(_fakeSharedKey, <int>[...utf8.encode('fake-h3-$label'), ...dcid]);

class FakeHandshakeProvider implements QuicHandshakeProvider {
  final String alpn;
  final QuicCipherSuite cipherSuite;

  FakeHandshakeProvider({
    this.alpn = 'h3',
    this.cipherSuite = QuicCipherSuite.aes128GcmSha256,
  });

  @override
  Future<QuicHandshakeSession> start(QuicHandshakeContext context) async {
    return _FakeHandshakeSession(context, alpn, cipherSuite);
  }
}

class _FakeHandshakeSession implements QuicHandshakeSession {
  final QuicHandshakeContext context;
  final String alpn;
  final QuicCipherSuite cipherSuite;
  final StreamController<Uint8List> _outbound =
      StreamController<Uint8List>();
  final Completer<QuicHandshakeResult> _result =
      Completer<QuicHandshakeResult>();

  _FakeHandshakeSession(this.context, this.alpn, this.cipherSuite) {
    _outbound.onListen = () {
      scheduleMicrotask(() {
        if (!_outbound.isClosed) {
          _outbound.add(utf8.encode(
              'FAKE-CH:${_hexTag(context.destinationConnectionId)}'));
          _outbound.close();
        }
      });
    };
  }

  @override
  Stream<Uint8List> get outbound => _outbound.stream;

  @override
  QuicHandshakeTrafficKeys? get handshakeTrafficKeys => null;

  @override
  void addInbound(Uint8List data) {
    if (_result.isCompleted) return;
    final text = _ascii(data);
    if (text.startsWith('FAKE-SH:${_hexTag(context.destinationConnectionId)}')) {
      final cs = _fakeTrafficSecret('client', context.destinationConnectionId);
      final ss = _fakeTrafficSecret('server', context.destinationConnectionId);
      _result.complete(QuicHandshakeResult(
        alpnProtocol: alpn,
        trafficSecrets: QuicTrafficSecrets(
          clientApplicationSecret: cs,
          serverApplicationSecret: ss,
          cipherSuite: cipherSuite,
        ),
      ));
    }
  }

  @override
  Future<QuicHandshakeResult> get result => _result.future;

  @override
  Future<void> close() async {
    if (!_outbound.isClosed) await _outbound.close();
  }
}

class _RequestRecord {
  final int streamId;
  final String method;
  final String scheme;
  final String authority;
  final String path;
  final Map<String, String> headers;
  final Uint8List body;

  _RequestRecord({
    required this.streamId,
    required this.method,
    required this.scheme,
    required this.authority,
    required this.path,
    required this.headers,
    required this.body,
  });

  String get bodyText => _ascii(body);
}

class _ServerStream {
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

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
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

/// Loopback transport wrapper that drops selected outgoing datagrams.
class _DroppingTransport implements QuicDatagramTransport {
  final QuicDatagramTransport _inner;
  final bool Function(List<int> datagram, int sendIndex) _shouldDrop;
  int sent = 0;
  int dropped = 0;

  _DroppingTransport(this._inner, this._shouldDrop);

  @override
  Stream<QuicDatagram> get incoming => _inner.incoming;

  @override
  Future<void> send(List<int> datagram,
      {InternetAddress? address, int? port}) async {
    sent++;
    if (_shouldDrop(datagram, sent)) {
      dropped++;
      return;
    }
    await _inner.send(datagram, address: address, port: port);
  }

  @override
  Future<void> close() => _inner.close();
}

class _FakeH3Server {
  final QuicDatagramTransport transport;
  final QuicCipherSuite cipherSuite = QuicCipherSuite.aes128GcmSha256;

  _FakeH3Server(this.transport);

  final QuicConnectionId _serverCid =
      QuicConnectionId.fromHex('f067a5502a4262b5');
  QuicConnectionId? _clientCid;
  QuicConnectionId? _originalDcid;
  QuicInitialSecrets? _initialSecrets;
  QuicPacketProtection? _clientAppProtection;
  QuicPacketProtection? _serverAppProtection;
  QuicPacketProtection? _clientPrevProtection;
  bool? _clientPrevPhase;
  Uint8List? _clientAppSecret;
  Uint8List? _serverAppSecret;
  bool _clientKeyPhase = false;
  bool _serverKeyPhase = false;
  int clientKeyUpdatesSeen = 0;
  int serverKeyUpdates = 0;

  StreamSubscription<QuicDatagram>? _subscription;
  InternetAddress? _peerAddress;
  int? _peerPort;
  int _serverInitialPn = 0;
  int _serverAppPn = 0;
  int _largestClientInitialPn = -1;
  int _largestClientAppPn = -1;
  final Set<int> _clientAppPns = <int>{};
  final Map<int, _ServerStream> _streams = <int, _ServerStream>{};
  final Map<int, int> _serverStreamOffsets = <int, int>{};
  final Set<int> _handledRequestStreams = <int>{};
  final Map<int, Timer> _timers = <int, Timer>{};
  final List<_RequestRecord> requests = <_RequestRecord>[];
  final List<String> log = <String>[];
  Http3Settings? clientSettings;
  bool _sentControl = false;
  bool _parsedClientControl = false;
  bool _closed = false;

  void start() {
    _subscription = transport.incoming.listen(
      _onDatagram,
      onError: (Object error, StackTrace stack) => log.add('transport error: $error'),
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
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
        }
      } else {
        _handleShort(data);
      }
    } catch (e) {
      log.add('server error: $e');
    }
  }

  void _handleInitial(Uint8List data, QuicLongHeader header) {
    if (_initialSecrets == null) {
      _originalDcid = header.destinationConnectionId;
      _clientCid = header.sourceConnectionId;
      _initialSecrets =
          QuicInitialSecrets.derive(_originalDcid!.bytes);
      _clientAppSecret = _fakeTrafficSecret('client', _originalDcid!.bytes);
      _serverAppSecret = _fakeTrafficSecret('server', _originalDcid!.bytes);
      _clientAppProtection = QuicPacketProtection.fromSecret(
        _clientAppSecret!,
        cipherSuite,
      );
      _serverAppProtection = QuicPacketProtection.fromSecret(
        _serverAppSecret!,
        cipherSuite,
      );
    }
    final decoded = QuicPacketCodec.decodeProtectedLongPacket(
      data,
      _initialSecrets!.client,
      largestReceivedPacketNumber: _largestClientInitialPn,
    );
    _largestClientInitialPn = math.max(_largestClientInitialPn, decoded.packetNumber);
    for (final frame in QuicFrameCodec.decodeAll(decoded.plaintext)) {
      if (frame is QuicCryptoFrame) {
        final text = _ascii(frame.data);
        log.add('client crypto: $text');
        if (text.startsWith('FAKE-CH:')) {
          final hello = utf8.encode('FAKE-SH:${_hexTag(_originalDcid!.bytes)}');
          final plaintext = QuicFrameCodec.encode(
            QuicCryptoFrame(offset: 0, data: hello),
          );
          final packet = QuicPacketCodec.protectLongPacket(
            packetType: QuicLongPacketType.initial,
            destinationConnectionId: _clientCid!,
            sourceConnectionId: _serverCid,
            protection: _initialSecrets!.server,
            packetNumber: _serverInitialPn++,
            plaintext: plaintext,
            minDatagramLength: 1200,
          );
          _sendRaw(packet);
        }
      }
    }
  }

  void _handleShort(Uint8List data) {
    if (_clientCid == null ||
        _clientAppProtection == null ||
        _serverAppProtection == null) {
      return;
    }
    if (_clientAppProtection == null ||
        _serverAppProtection == null ||
        _clientAppSecret == null ||
        _serverAppSecret == null) {
      return;
    }
    final nextClientSecret = hkdfExpandLabel(
        _clientAppSecret!, 'quic ku', const <int>[], 32);
    final nextClientProtection = QuicPacketProtection.fromSecret(
      nextClientSecret,
      cipherSuite,
    );
    final candidates = <(QuicPacketProtection, bool)>[
      (_clientAppProtection!, _clientKeyPhase),
      (nextClientProtection, !_clientKeyPhase),
      if (_clientPrevProtection != null && _clientPrevPhase != null)
        (_clientPrevProtection!, _clientPrevPhase!),
    ];
    QuicDecodedPacket? decoded;
    bool usedNext = false;
    for (final candidate in candidates) {
      try {
        final attempt = QuicPacketCodec.decodeProtectedShortPacket(
          data,
          destinationConnectionIdLength: _serverCid.length,
          protection: candidate.$1,
          largestReceivedPacketNumber: _largestClientAppPn,
        );
        if (attempt.destinationConnectionId != _serverCid) continue;
        if (attempt.keyPhase != candidate.$2) continue;
        decoded = attempt;
        usedNext = identical(candidate.$1, nextClientProtection);
        break;
      } catch (_) {
        // Try the next key phase candidate.
      }
    }
    if (decoded == null) {
      log.add('server decrypt failed');
      return;
    }
    if (usedNext) {
      _clientPrevProtection = _clientAppProtection;
      _clientPrevPhase = _clientKeyPhase;
      _clientAppSecret = nextClientSecret;
      _clientAppProtection = nextClientProtection;
      _clientKeyPhase = !_clientKeyPhase;
      clientKeyUpdatesSeen++;
      log.add('client key update phase=$_clientKeyPhase');
    }
    _largestClientAppPn =
        math.max(_largestClientAppPn, decoded.packetNumber);
    _clientAppPns.add(decoded.packetNumber);
    final frames = QuicFrameCodec.decodeAll(decoded.plaintext);
    if (!_sentControl) {
      _sendServerControl();
    }
    for (final frame in frames) {
      if (frame is QuicStreamFrame) {
        _onStreamFrame(frame);
      } else if (frame is QuicPingFrame) {
        log.add('client ping');
        if (_clientAppPns.isNotEmpty) {
          _sendServerApp(QuicFrameCodec.encode(
              QuicAckFrame.fromPacketNumbers(_clientAppPns)));
        }
      } else if (frame is QuicConnectionCloseFrame) {
        log.add('client close: ${frame.errorCode} ${frame.reason}');
      }
    }
  }

  /// Server-initiated RFC 9001 key update: derive the next server traffic
  /// secret, flip the server Key Phase bit and send a PING in the new phase.
  void initiateServerKeyUpdate() {
    final secret = _serverAppSecret;
    if (_closed || secret == null || _clientCid == null) {
      throw StateError('Server not ready for key update');
    }
    final next = hkdfExpandLabel(secret, 'quic ku', const <int>[], 32);
    _serverAppSecret = next;
    _serverKeyPhase = !_serverKeyPhase;
    _serverAppProtection =
        QuicPacketProtection.fromSecret(next, cipherSuite);
    serverKeyUpdates++;
    log.add('server key update phase=$_serverKeyPhase');
    _sendServerApp(QuicFrameCodec.encode(const QuicPingFrame()));
  }

  void _sendServerControl() {
    _sentControl = true;
    final settings = Http3Settings(<int, int>{
      Http3SettingId.qpackMaxTableCapacity: 0,
      Http3SettingId.qpackBlockedStreams: 0,
      Http3SettingId.maxFieldSectionSize: 65536,
    });
    final payload = <int>[
      Http3StreamType.control,
      ...Http3FrameCodec.encodeSettings(settings),
    ];
    _sendServerStreamData(3, payload, includeAck: true);
  }

  void _onStreamFrame(QuicStreamFrame frame) {
    final stream = _streams.putIfAbsent(frame.streamId, () => _ServerStream());
    stream.add(frame.offset, frame.data, frame.fin);
    if (frame.streamId == 2) {
      _maybeParseClientControl(stream);
    }
    if (stream.finished && !_handledRequestStreams.contains(frame.streamId)) {
      if ((frame.streamId & 0x3) == 0) {
        _handledRequestStreams.add(frame.streamId);
        _handleRequest(frame.streamId, stream.data);
      }
    }
  }

  void _maybeParseClientControl(_ServerStream stream) {
    if (_parsedClientControl || stream.data.isEmpty) return;
    try {
      final bytes = Uint8List.fromList(stream.data);
      final typeInfo = QuicByteReader.readVarIntAt(bytes, 0);
      if (typeInfo.$1 != Http3StreamType.control) return;
      final parser = Http3FrameParser();
      final frames = parser.addBytes(bytes.sublist(typeInfo.$2));
      for (final frame in frames) {
        if (frame.type == Http3FrameType.settings) {
          clientSettings = Http3Settings.decode(frame.payload);
          _parsedClientControl = true;
        }
      }
    } catch (_) {
      // Wait for more bytes.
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
    requests.add(_RequestRecord(
      streamId: streamId,
      method: method,
      scheme: scheme,
      authority: authority,
      path: path,
      headers: headers,
      body: body,
    ));
    log.add('request $method $path');
    final authSeen = headers['authorization'] == 'Bearer secret';
    unawaited(_respond(streamId, method, path, body, authSeen));
  }

  Future<void> _respond(int streamId, String method, String path,
      Uint8List body, bool authSeen) async {
    if (path == '/slow') {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (_closed) return;
    }
    var status = 200;
    final routePath = path.split('?').first;
    final headers = <Http3Header>[
      const Http3Header('content-type', 'text/plain; charset=utf-8'),
    ];
    final trailers = <Http3Header>[];
    var respBody = Uint8List.fromList(utf8.encode('hello from fake h3'));
    headers.add(const Http3Header('x-server', 'fake-h3'));
    if (routePath.startsWith('/status/')) {
      status = int.tryParse(routePath.substring('/status/'.length)) ?? 500;
      respBody = status == 204
          ? Uint8List(0)
          : Uint8List.fromList(utf8.encode('status $status'));
    } else if (routePath == '/echo') {
      respBody = body;
      headers.add(Http3Header('x-method', method));
      headers.add(Http3Header('x-echo-path', path));
      headers.add(Http3Header('x-auth-seen', authSeen ? 'yes' : 'no'));
    } else if (routePath == '/large') {
      respBody = Uint8List.fromList(
          List<int>.generate(128, (i) => 65 + (i % 26)));
    } else if (routePath == '/trailers') {
      respBody = Uint8List.fromList(utf8.encode('with trailers'));
      headers.add(const Http3Header('trailer', 'x-trailer'));
      trailers.add(const Http3Header('x-trailer', 'done'));
    } else if (routePath == '/informational') {
      respBody = Uint8List.fromList(utf8.encode('after 103'));
    } else if (routePath == '/slow') {
      respBody = Uint8List.fromList(utf8.encode('slow'));
    } else if (routePath == '/bad-data-first') {
      _sendServerStreamData(
        streamId,
        Http3FrameCodec.encodeData(utf8.encode('oops')),
        includeAck: true,
      );
      return;
    } else if (routePath == '/bad-qpack') {
      final bad = Http3FrameCodec.encodeFrame(
          Http3FrameType.headers, const <int>[0x01, 0x00]);
      _sendServerStreamData(streamId, bad, includeAck: true);
      return;
    }
    if (status != 204) {
      headers.add(Http3Header('content-length', '${respBody.length}'));
    }
    const encoder = QpackEncoder();
    final out = BytesBuilder(copy: false);
    if (routePath == '/informational') {
      out.add(Http3FrameCodec.encodeHeaders(encoder.encodeFieldSection(
        const <Http3Header>[
          Http3Header(':status', '103'),
          Http3Header('link', '</style.css>; rel=preload'),
        ],
      )));
    }
    out.add(Http3FrameCodec.encodeHeaders(encoder.encodeFieldSection(
      <Http3Header>[Http3Header(':status', '$status'), ...headers],
    )));
    if (respBody.isNotEmpty) {
      out.add(Http3FrameCodec.encodeData(respBody));
    }
    if (trailers.isNotEmpty) {
      out.add(Http3FrameCodec.encodeHeaders(
          encoder.encodeFieldSection(trailers)));
    }
    _sendServerStreamData(streamId, out.toBytes(), includeAck: true);
  }

  void _sendServerStreamData(
    int streamId,
    List<int> data, {
    required bool includeAck,
  }) {
    if (_closed || _clientCid == null) return;
    var offset = _serverStreamOffsets[streamId] ?? 0;
    const chunkSize = 900;
    if (data.isEmpty) {
      final frames = <QuicFrame>[
        if (includeAck && _clientAppPns.isNotEmpty)
          QuicAckFrame.fromPacketNumbers(_clientAppPns),
        QuicStreamFrame(
            streamId: streamId, offset: offset, data: const <int>[], fin: true),
      ];
      _sendServerApp(QuicFrameCodec.encodeAll(frames));
      return;
    }
    var sent = 0;
    var first = true;
    while (sent < data.length) {
      final take = math.min(chunkSize, data.length - sent);
      final isLast = sent + take >= data.length;
      final frames = <QuicFrame>[
        if (first && includeAck && _clientAppPns.isNotEmpty)
          QuicAckFrame.fromPacketNumbers(_clientAppPns),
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
      first = false;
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
      keyPhase: _serverKeyPhase,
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

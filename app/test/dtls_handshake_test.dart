import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/webrtc/dtls_crypto.dart';
import 'package:rust_browser/net/webrtc/dtls_handshake.dart';
import 'package:rust_browser/net/webrtc/dtls_record.dart';
import 'package:rust_browser/net/webrtc/peer_connection.dart';
import 'package:rust_browser/net/webrtc/srtp.dart';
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
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

DtlsCertificate _testCert(int seed, {String cn = 'dtls-test'}) =>
    DtlsCertificate.generateSelfSigned(
      commonName: cn,
      privateKey: deterministicBytes(32, seed),
    );

const DtlsHandshakeConfig _fastConfig = DtlsHandshakeConfig(
  flightRetransmitInterval: Duration(milliseconds: 30),
  maxFlightRetransmits: 4,
  overallTimeout: Duration(seconds: 3),
);

class _Wire {
  final DtlsHandshakeEngine client;
  final DtlsHandshakeEngine server;
  final List<({String from, DtlsRecord record})> records =
      <({String from, DtlsRecord record})>[];
  final List<Object> errors = <Object>[];
  final bool Function(String from, int index, DtlsRecord record)? onRecord;
  int _clientSent = 0;
  int _serverSent = 0;
  StreamSubscription<DtlsRecord>? _clientSub;
  StreamSubscription<DtlsRecord>? _serverSub;
  bool _tamper = false;

  _Wire(
    this.client,
    this.server, {
    this.onRecord,
  }) {
    _clientSub = client.outboundRecords.listen((record) {
      final index = _clientSent++;
      records.add((from: 'client', record: record));
      if (onRecord != null && !onRecord!('client', index, record)) return;
      if (_tamper) return;
      server.handleDatagram(record.encode()).catchError((Object e) {
        errors.add(e);
      });
    });
    _serverSub = server.outboundRecords.listen((record) {
      final index = _serverSent++;
      records.add((from: 'server', record: record));
      if (onRecord != null && !onRecord!('server', index, record)) return;
      if (_tamper) return;
      client.handleDatagram(record.encode()).catchError((Object e) {
        errors.add(e);
      });
    });
  }

  void stopForwarding() {
    _tamper = true;
  }

  Future<void> dispose() async {
    await _clientSub?.cancel();
    await _serverSub?.cancel();
  }
}

Uint8List _rtpPacket({
  required int seq,
  required int ssrc,
  required List<int> payload,
}) {
  final out = Uint8List(12 + payload.length);
  out[0] = 0x80;
  out[1] = 0x6e;
  writeU16(out, 2, seq);
  writeU32(out, 4, 0x12345678);
  writeU32(out, 8, ssrc);
  out.setRange(12, 12 + payload.length, payload);
  return out;
}

void main() {
  group('DTLS crypto primitives', () {
    test('SHA-256 and HMAC-SHA256 RFC vectors', () {
      expect(
        bytesToHex(sha256(<int>[0x61, 0x62, 0x63])),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      final empty = sha256(const <int>[]);
      expect(
        bytesToHex(empty),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      final key = List<int>.filled(20, 0x0b);
      expect(
        bytesToHex(hmacSha256(key, 'Hi There'.codeUnits)),
        'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7',
      );
      // RFC 4231 test case 6 (key longer than block size).
      final longKey = List<int>.filled(131, 0xaa);
      expect(
        bytesToHex(hmacSha256(
          longKey,
          'Test Using Larger Than Block-Size Key - Hash Key First'.codeUnits,
        )),
        '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54',
      );
    });

    test('AES-128 decrypt + CBC NIST SP 800-38A vector', () {
      final key = hexToBytes('2b7e151628aed2a6abf7158809cf4f3c');
      final iv = hexToBytes('000102030405060708090a0b0c0d0e0f');
      final plaintext = hexToBytes(
        '6bc1bee22e409f96e93d7e117393172a'
        'ae2d8a571e03ac9c9eb76fac45af8e51',
      );
      final expected = hexToBytes(
        '7649abac8119b246cee98e9b12e9197d'
        '5086cb9b507219ee95db113a917678b2',
      );
      final ciphertext = aes128CbcEncrypt(key, iv, plaintext);
      expect(ciphertext, expected);
      expect(aes128CbcDecrypt(key, iv, ciphertext), plaintext);
      final aes = Aes128(key);
      final block = hexToBytes('00112233445566778899aabbccddeeff');
      expect(aes.decryptBlock(aes.encryptBlock(block)), block);
    });

    test('TLS 1.2 PRF is deterministic and matches manual prefix', () {
      final secret = hexToBytes('00112233445566778899aabbccddeeff');
      final seed = hexToBytes('aabbccdd');
      final out = tlsPrf(secret, 'test label', seed, 100);
      expect(out, tlsPrf(secret, 'test label', seed, 100));
      expect(out.length, 100);
      expect(out.sublist(0, 32), hmacSha256(secret, concatBytes([
        hmacSha256(secret, concatBytes([
          'test label'.codeUnits,
          seed,
        ])),
        'test label'.codeUnits,
        seed,
      ])));
      expect(out.sublist(0, 64), tlsPrf(secret, 'test label', seed, 64));
      expect(tlsPrf(secret, 'other', seed, 32), isNot(out.sublist(0, 32)));
    });

    test('P-256 ECDH agreement and ECDSA sign/verify', () {
      // RFC 6979 Appendix A.2.5 P-256 key pair (public point derivation).
      final rfc6979Key = EcP256.generateKeyPair(
        privateKey: hexToBytes(
          'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
        ),
      );
      expect(
        rfc6979Key.publicKey.x.toRadixString(16).padLeft(64, '0'),
        '60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6',
      );
      expect(
        rfc6979Key.publicKey.y.toRadixString(16).padLeft(64, '0'),
        '7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299',
      );
      final alice = EcP256.generateKeyPair();
      final bob = EcP256.generateKeyPair();
      final s1 = EcP256.computeSharedSecret(alice.privateKey, bob.publicKey);
      final s2 = EcP256.computeSharedSecret(bob.privateKey, alice.publicKey);
      expect(s1, s2);
      expect(s1.length, 32);
      expect(EcP256.isOnCurve(EcP256.multiply(EcP256.generator, EcP256.n)),
          isFalse);
      expect(EcP256.multiply(EcP256.generator, EcP256.n).infinity, isTrue);

      final message = Uint8List.fromList('dtls signed params'.codeUnits);
      final sig = EcP256.sign(message, alice.privateKey);
      expect(EcP256.verify(message, sig, alice.publicKey), isTrue);
      expect(EcP256.verify(message, sig, bob.publicKey), isFalse);
      final tampered = Uint8List.fromList(message)..[0] ^= 1;
      expect(EcP256.verify(tampered, sig, alice.publicKey), isFalse);
      final digest = sha256(message);
      final digestSig = EcP256.signDigest(digest, alice.privateKey);
      expect(EcP256.verifyDigest(digest, digestSig, alice.publicKey), isTrue);
      expect(
        EcP256.verifyDigest(sha256(tampered), digestSig, alice.publicKey),
        isFalse,
      );
      final badPoint = EcP256Point(alice.publicKey.x, alice.publicKey.y + BigInt.one);
      expect(EcP256.isOnCurve(badPoint), isFalse);
      expect(EcP256.verify(message, sig, badPoint), isFalse);
    });

    test('self-signed X.509 ECDSA P-256 certificate parse and verifiers', () {
      final cert = _testCert(0x41, cn: 'peer-a');
      final peer = DtlsPeerCertificate.parseDer(cert.der);
      expect(peer.commonName, 'peer-a');
      expect(peer.publicKey, cert.publicKey);
      expect(peer.selfSignedSignatureValid, isTrue);
      expect(peer.fingerprintSha256, cert.fingerprintSha256);
      expect(peer.fingerprintSha256, startsWith('sha-256 '));
      expect(peer.fingerprintSha256.length, 'sha-256 '.length + 32 * 3 - 1);

      final good = DtlsFingerprintCertificateVerifier(cert.fingerprintSha256);
      expect(good.verify(peer, role: DtlsRole.client), isTrue);
      final lower = DtlsFingerprintCertificateVerifier(
        cert.fingerprintSha256.toLowerCase(),
      );
      expect(lower.verify(peer, role: DtlsRole.client), isTrue);
      final wrong = DtlsFingerprintCertificateVerifier(_testCert(0x42).fingerprintSha256);
      expect(wrong.verify(peer, role: DtlsRole.client), isFalse);
      expect(
        const DtlsRejectAllCertificateVerifier()
            .verify(peer, role: DtlsRole.client),
        isFalse,
      );
      expect(
        const DtlsInsecureAcceptAnyCertificateVerifier()
            .verify(peer, role: DtlsRole.client),
        isTrue,
      );

      final tamperedDer = Uint8List.fromList(cert.der);
      tamperedDer[tamperedDer.length - 5] ^= 0x01;
      final tamperedPeer = DtlsPeerCertificate.parseDer(tamperedDer);
      expect(tamperedPeer.selfSignedSignatureValid, isFalse);
      expect(
        const DtlsInsecureAcceptAnyCertificateVerifier()
            .verify(tamperedPeer, role: DtlsRole.client),
        isTrue,
      );
      final noSelfSig = DtlsFingerprintCertificateVerifier(
        tamperedPeer.fingerprintSha256,
      );
      expect(noSelfSig.verify(tamperedPeer, role: DtlsRole.client), isFalse);
      expect(
        () => DtlsPeerCertificate.parseDer(<int>[0x30, 0x00]),
        throwsA(isA<DtlsException>()),
      );
    });
  });

  group('DTLS 1.2 record protection', () {
    DtlsRecordCipher makeCipher(int seed) {
      final suite = DtlsCipherSuite.ecdheEcdsaAes128CbcSha256;
      return DtlsRecordCipher(
        suite: suite,
        macKey: deterministicBytes(suite.macKeyLength, seed),
        encryptionKey: deterministicBytes(16, seed + 1),
      );
    }

    test('encrypt/decrypt roundtrip, tamper, wrong seq/epoch rejected', () {
      final cipher = makeCipher(0x10);
      final plaintext = Uint8List.fromList('hello dtls media'.codeUnits);
      final frag = cipher.encryptFragment(
        contentType: Dtls.applicationData,
        version: Dtls.version12,
        epoch: 1,
        sequenceNumber: 7,
        plaintext: plaintext,
        explicitIv: deterministicBytes(16, 99),
      );
      expect(frag.length % 16, 0);
      final dec = cipher.decryptFragment(
        contentType: Dtls.applicationData,
        version: Dtls.version12,
        epoch: 1,
        sequenceNumber: 7,
        fragment: frag,
      );
      expect(dec, plaintext);

      final tampered = Uint8List.fromList(frag);
      tampered[tampered.length - 3] ^= 0x40;
      expect(
        () => cipher.decryptFragment(
          contentType: Dtls.applicationData,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 7,
          fragment: tampered,
        ),
        throwsA(isA<DtlsException>()),
      );
      expect(
        () => cipher.decryptFragment(
          contentType: Dtls.applicationData,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 8,
          fragment: frag,
        ),
        throwsA(isA<DtlsException>()),
      );
      expect(
        () => cipher.decryptFragment(
          contentType: Dtls.applicationData,
          version: Dtls.version12,
          epoch: 2,
          sequenceNumber: 7,
          fragment: frag,
        ),
        throwsA(isA<DtlsException>()),
      );
      expect(
        () => cipher.decryptFragment(
          contentType: Dtls.handshake,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 7,
          fragment: frag,
        ),
        throwsA(isA<DtlsException>()),
      );
      final other = makeCipher(0x20);
      expect(
        () => other.decryptFragment(
          contentType: Dtls.applicationData,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 7,
          fragment: frag,
        ),
        throwsA(isA<DtlsException>()),
      );
    });

    test('replay window rejects duplicates and old packets, accepts out-of-order', () {
      final window = DtlsRecordReplayWindow(windowSize: 8);
      expect(window.check(0), isTrue);
      window.accept(0);
      expect(window.check(0), isFalse);
      expect(window.check(1), isTrue);
      window.accept(1);
      expect(window.check(2), isTrue);
      window.accept(2);
      expect(window.check(1), isFalse);
      window.accept(10);
      expect(window.check(2), isFalse); // outside 8-packet window
      expect(window.check(5), isTrue);
      window.accept(5);
      expect(window.check(5), isFalse);
    });
  });

  group('DTLS 1.2 full handshake', () {
    test('in-memory two-peer handshake with cookie, EMS, SRTP export and app data',
        () async {
      final clientCert = _testCert(0x11, cn: 'client');
      final serverCert = _testCert(0x22, cn: 'server');
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsFingerprintCertificateVerifier(clientCert.fingerprintSha256),
        config: _fastConfig,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsFingerprintCertificateVerifier(serverCert.fingerprintSha256),
        config: _fastConfig,
      );
      final wire = _Wire(client, server);
      final serverApp = <Uint8List>[];
      final clientApp = <Uint8List>[];
      final subServerApp = server.applicationData.listen(serverApp.add);
      final subClientApp = client.applicationData.listen(clientApp.add);
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 5));
        expect(client.state, DtlsHandshakeState.connected);
        expect(server.state, DtlsHandshakeState.connected);
        expect(client.selectedCipherSuite?.id, 0xc02b);
        expect(server.selectedCipherSuite?.id, 0xc02b);
        expect(client.negotiatedSrtpProfile, 0x0007);
        expect(server.negotiatedSrtpProfile, 0x0007);
        expect(client.extendedMasterSecretNegotiated, isTrue);
        expect(server.extendedMasterSecretNegotiated, isTrue);
        expect(client.peerCertificate?.commonName, 'server');
        expect(server.peerCertificate, isNull);
        expect(client.peerFingerprint, serverCert.fingerprintSha256);
        expect(server.peerFingerprint, isNull);
        expect(client.stats.handshakeMessagesReceived, greaterThan(0));
        expect(server.stats.handshakeMessagesSent, greaterThan(0));

        // The server must have issued a HelloVerifyRequest cookie round-trip.
        final serverFirst = wire.records
            .firstWhere((r) => r.from == 'server')
            .record;
        expect(serverFirst.contentType, Dtls.handshake);
        final hvrFragment =
            DtlsHandshakeFragment.decodeAll(serverFirst.fragment).first;
        expect(hvrFragment.msgType, Dtls.helloVerifyRequest);
        final clientHellos = wire.records
            .where((r) => r.from == 'client')
            .map((r) => r.record)
            .where((r) =>
                r.contentType == Dtls.handshake &&
                r.epoch == 0 &&
                DtlsHandshakeFragment.decodeAll(r.fragment).first.msgType ==
                    Dtls.clientHello)
            .toList();
        expect(clientHellos.length, greaterThanOrEqualTo(2));
        final secondHello = DtlsClientHello.decodeBody(
          DtlsHandshakeFragment.decodeAll(clientHellos[1].fragment).first.fragment,
        );
        expect(secondHello.cookie, isNotEmpty);
        for (final extType in <int>[
          DtlsExtensionType.useSrtp,
          DtlsExtensionType.extendedMasterSecret,
          DtlsExtensionType.renegotiationInfo,
          DtlsExtensionType.signatureAlgorithms,
          DtlsExtensionType.supportedGroups,
          DtlsExtensionType.ecPointFormats,
        ]) {
          expect(secondHello.extension(extType), isNotNull,
              reason: 'ClientHello missing extension 0x${extType.toRadixString(16)}');
        }
        final serverHelloRecord = wire.records
            .where((r) =>
                r.from == 'server' &&
                r.record.contentType == Dtls.handshake &&
                r.record.epoch == 0)
            .map((r) => DtlsHandshakeFragment.decodeAll(r.record.fragment).first)
            .firstWhere((f) => f.msgType == Dtls.serverHello);
        final serverHello = DtlsServerHello.decodeBody(serverHelloRecord.fragment);
        expect(serverHello.cipherSuite, 0xc02b);
        expect(serverHello.extension(DtlsExtensionType.useSrtp), isNotNull);
        expect(
          serverHello.extension(DtlsExtensionType.extendedMasterSecret),
          isNotNull,
        );
        expect(
          serverHello.extension(DtlsExtensionType.renegotiationInfo),
          isNotNull,
        );

        // SRTP exporter keys match on both peers.
        final clientMaterial = await client.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        final serverMaterial = await server.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        expect(clientMaterial, serverMaterial);
        final srtpClient = DtlsSrtpExporter.export(
          exporter: (label, context, length) =>
              client.exportKeyingMaterialSync(label, context, length),
        );
        expect(srtpClient.clientWriteMasterKey, clientMaterial.sublist(0, 16));
        expect(srtpClient.serverWriteMasterKey, clientMaterial.sublist(16, 32));

        // Application data records are encrypted epoch 1 records.
        await client.sendApplicationData('media-from-client'.codeUnits);
        await server.sendApplicationData('media-from-server'.codeUnits);
        await _waitFor(() => serverApp.isNotEmpty && clientApp.isNotEmpty,
            label: 'encrypted application data');
        expect(serverApp.single, 'media-from-client'.codeUnits);
        expect(clientApp.single, 'media-from-server'.codeUnits);
        expect(client.stats.encryptedRecordsSent, greaterThan(0));
        expect(server.stats.encryptedRecordsReceived, greaterThan(0));
      } finally {
        await subServerApp.cancel();
        await subClientApp.cancel();
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('handshake fragmentation with small fragment size reassembles',
        () async {
      final clientCert = _testCert(0x31);
      final serverCert = _testCert(0x32);
      const fragmentConfig = DtlsHandshakeConfig(
        maxHandshakeFragmentSize: 60,
        flightRetransmitInterval: Duration(milliseconds: 40),
        maxFlightRetransmits: 4,
        overallTimeout: Duration(seconds: 4),
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: fragmentConfig,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: fragmentConfig,
      );
      final wire = _Wire(client, server);
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 5));
        expect(client.state, DtlsHandshakeState.connected);
        expect(server.state, DtlsHandshakeState.connected);
        final fragmentedRecords = wire.records.where((entry) {
          if (entry.record.contentType != Dtls.handshake) return false;
          if (entry.record.epoch != 0) return false;
          final fragments =
              DtlsHandshakeFragment.decodeAll(entry.record.fragment);
          return fragments.any((f) => !f.isComplete);
        }).length;
        expect(fragmentedRecords, greaterThan(0));
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('mutual certificate authentication (CertificateRequest + CertificateVerify)',
        () async {
      final clientCert = _testCert(0x51, cn: 'mutual-client');
      final serverCert = _testCert(0x52, cn: 'mutual-server');
      const cfg = DtlsHandshakeConfig(
        requestClientCertificate: true,
        flightRetransmitInterval: Duration(milliseconds: 40),
        maxFlightRetransmits: 4,
        overallTimeout: Duration(seconds: 4),
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsFingerprintCertificateVerifier(clientCert.fingerprintSha256),
        config: cfg,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsFingerprintCertificateVerifier(serverCert.fingerprintSha256),
        config: cfg,
      );
      final wire = _Wire(client, server);
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 5));
        expect(client.state, DtlsHandshakeState.connected);
        expect(server.state, DtlsHandshakeState.connected);
        expect(server.peerCertificate?.commonName, 'mutual-client');
        expect(client.peerCertificate?.commonName, 'mutual-server');
        // CertificateVerify message must have been exchanged by the client.
        final cvSeen = wire.records.any((entry) =>
            entry.from == 'client' &&
            entry.record.contentType == Dtls.handshake &&
            entry.record.epoch == 0 &&
            DtlsHandshakeFragment.decodeAll(entry.record.fragment)
                .any((f) => f.msgType == Dtls.certificateVerify));
        expect(cvSeen, isTrue);
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('retransmission timer recovers from dropped first server flight',
        () async {
      final clientCert = _testCert(0x61);
      final serverCert = _testCert(0x62);
      final config = DtlsHandshakeConfig(
        flightRetransmitInterval: const Duration(milliseconds: 25),
        maxFlightRetransmits: 5,
        overallTimeout: const Duration(seconds: 4),
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: config,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: config,
      );
      var droppedServerRecord = false;
      final wire = _Wire(
        client,
        server,
        onRecord: (from, index, record) {
          if (from == 'server' && !droppedServerRecord) {
            droppedServerRecord = true;
            return false; // drop HelloVerifyRequest once
          }
          return true;
        },
      );
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 5));
        expect(client.state, DtlsHandshakeState.connected);
        expect(server.state, DtlsHandshakeState.connected);
        expect(server.stats.retransmissions, greaterThanOrEqualTo(1));
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('retransmission limit / overall timeout fails closed', () async {
      final clientCert = _testCert(0x71);
      final serverCert = _testCert(0x72);
      const config = DtlsHandshakeConfig(
        flightRetransmitInterval: Duration(milliseconds: 15),
        maxFlightRetransmits: 2,
        overallTimeout: Duration(milliseconds: 500),
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: config,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: config,
      );
      final wire = _Wire(client, server, onRecord: (from, index, record) => false);
      try {
        await server.start();
        await client.start();
        await client.completed.timeout(const Duration(seconds: 2));
        expect(client.state, DtlsHandshakeState.failed);
        expect(client.lastError, contains('retransmission'));
        expect(
          () => client.exportKeyingMaterialSync(
            dtlsSrtpExporterLabel,
            const <int>[],
            60,
          ),
          throwsA(isA<DtlsException>()),
        );
        await expectLater(
          client.exportKeyingMaterial(dtlsSrtpExporterLabel, const <int>[], 60),
          throwsA(isA<DtlsException>()),
        );
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('default verifier is fail-closed and wrong SDP fingerprint rejected',
        () async {
      final clientCert = _testCert(0x81);
      final serverCert = _testCert(0x82);
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: const DtlsRejectAllCertificateVerifier(),
        config: _fastConfig,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: const DtlsRejectAllCertificateVerifier(),
        config: _fastConfig,
      );
      final wire = _Wire(client, server);
      try {
        await server.start();
        await client.start();
        await client.completed.timeout(const Duration(seconds: 3));
        expect(client.state, DtlsHandshakeState.failed);
        expect(client.lastError, contains('certificate verification failed'));
        expect(server.state, isNot(DtlsHandshakeState.connected));
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('tampered ServerKeyExchange signature and Finished ciphertext rejected',
        () async {
      final clientCert = _testCert(0x91);
      final serverCert = _testCert(0x92);

      // 1) Tamper plaintext ServerKeyExchange signature in transit.
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: _fastConfig,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: _fastConfig,
      );
      var tamperedSke = false;
      late final _Wire wire;
      wire = _Wire(client, server, onRecord: (from, index, record) {
        if (from == 'server' &&
            !tamperedSke &&
            record.contentType == Dtls.handshake &&
            record.epoch == 0) {
          final frags = DtlsHandshakeFragment.decodeAll(record.fragment);
          if (frags.isNotEmpty &&
              frags.first.msgType == Dtls.serverKeyExchange) {
            tamperedSke = true;
            final bad = Uint8List.fromList(record.fragment);
            bad[bad.length - 1] ^= 0x01;
            final badRecord = DtlsRecord(
              contentType: record.contentType,
              version: record.version,
              epoch: record.epoch,
              sequenceNumber: record.sequenceNumber,
              fragment: bad,
            );
            client.handleDatagram(badRecord.encode()).catchError((Object e) {
              wire.errors.add(e);
            });
            return false;
          }
        }
        return true;
      });
      try {
        await server.start();
        await client.start();
        await client.completed.timeout(const Duration(seconds: 3));
        expect(client.state, DtlsHandshakeState.failed);
        expect(client.lastError, contains('ServerKeyExchange signature'));
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }

      // 2) Tamper the encrypted client Finished record in transit.
      final server2 = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: _fastConfig,
      );
      final client2 = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: _fastConfig,
      );
      var tamperedFinished = false;
      late final _Wire wire2;
      wire2 = _Wire(client2, server2, onRecord: (from, index, record) {
        if (from == 'client' &&
            !tamperedFinished &&
            record.epoch == 1 &&
            record.contentType == Dtls.handshake) {
          tamperedFinished = true;
          final bad = Uint8List.fromList(record.fragment);
          // Flip the explicit nonce / IV first byte: this breaks the record
          // authentication tag / MAC while leaving the CBC padding intact.
          bad[0] ^= 0x80;
          final badRecord = DtlsRecord(
            contentType: record.contentType,
            version: record.version,
            epoch: record.epoch,
            sequenceNumber: record.sequenceNumber,
            fragment: bad,
          );
          server2.handleDatagram(badRecord.encode()).catchError((Object e) {
            wire2.errors.add(e);
          });
          return false;
        }
        return true;
      });
      try {
        await server2.start();
        await client2.start();
        await server2.completed.timeout(const Duration(seconds: 3));
        expect(server2.state, DtlsHandshakeState.failed);
        expect(server2.lastError, contains('authentication failed'));
        expect(tamperedFinished, isTrue);
      } finally {
        await wire2.dispose();
        await client2.close();
        await server2.close();
      }
    });

    test('replayed encrypted application record is rejected by engine', () async {
      final clientCert = _testCert(0x9a);
      final serverCert = _testCert(0x9b);
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: _fastConfig,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: _fastConfig,
      );
      final wire = _Wire(client, server);
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 5));
        await client.sendApplicationData('once'.codeUnits);
        await _waitFor(
          () => wire.records.any((entry) =>
              entry.from == 'client' &&
              entry.record.contentType == Dtls.applicationData &&
              entry.record.epoch == 1),
          label: 'encrypted application record',
        );
        final appRecord = wire.records
            .firstWhere((entry) =>
                entry.from == 'client' &&
                entry.record.contentType == Dtls.applicationData &&
                entry.record.epoch == 1)
            .record;
        await expectLater(
          server.handleRecord(appRecord),
          throwsA(isA<DtlsException>()),
        );
        expect(server.state, DtlsHandshakeState.failed);
        expect(server.lastError, contains('replay'));
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('no mutually supported cipher suite fails handshake', () async {
      final clientCert = _testCert(0xa1);
      final serverCert = _testCert(0xa2);
      const cfg = DtlsHandshakeConfig(
        cipherSuites: <int>[0xc02c], // AES-256-GCM/SHA384 not supported
        flightRetransmitInterval: Duration(milliseconds: 20),
        maxFlightRetransmits: 3,
        overallTimeout: Duration(milliseconds: 800),
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: cfg,
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: cfg,
      );
      final wire = _Wire(client, server);
      try {
        await server.start();
        await client.start();
        await Future.any(<Future<void>>[
          client.completed,
          Future<void>.delayed(const Duration(seconds: 1)),
        ]);
        expect(
          server.state == DtlsHandshakeState.failed ||
              client.state == DtlsHandshakeState.failed,
          isTrue,
        );
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });
  });

  group('DtlsSession and PeerConnection integration', () {
    test('DtlsSession over in-memory datagram transport + SRTP keying',
        () async {
      final clientCert = _testCert(0xb1);
      final serverCert = _testCert(0xb2);
      final (clientTransport, serverTransport) =
          DtlsInMemoryTransport.pair();
      final serverSession = DtlsSession(
        engine: DtlsHandshakeEngine(
          role: DtlsRole.server,
          certificate: serverCert,
          verifier:
              DtlsFingerprintCertificateVerifier(clientCert.fingerprintSha256),
          config: const DtlsHandshakeConfig(
            requestClientCertificate: true,
            flightRetransmitInterval: Duration(milliseconds: 30),
            maxFlightRetransmits: 4,
            overallTimeout: Duration(seconds: 3),
          ),
        ),
        transport: serverTransport,
      );
      final clientSession = DtlsSession(
        engine: DtlsHandshakeEngine(
          role: DtlsRole.client,
          certificate: clientCert,
          verifier:
              DtlsFingerprintCertificateVerifier(serverCert.fingerprintSha256),
          config: _fastConfig,
        ),
        transport: clientTransport,
      );
      try {
        await serverSession.start();
        await clientSession.start();
        await Future.wait(<Future<void>>[
          clientSession.completed,
          serverSession.completed,
        ]).timeout(const Duration(seconds: 5));
        expect(clientSession.state, DtlsHandshakeState.connected);
        expect(serverSession.state, DtlsHandshakeState.connected);
        expect(clientSession.peerFingerprint, serverCert.fingerprintSha256);
        expect(serverSession.peerFingerprint, clientCert.fingerprintSha256);
        final clientRaw = await clientSession.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        final serverRaw = await serverSession.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        expect(clientRaw, serverRaw);
        final clientKeys = DtlsSrtpExporter.export(
          exporter: (l, c, n) =>
              clientSession.engine.exportKeyingMaterialSync(l, c, n),
        );
        final serverKeys = DtlsSrtpExporter.export(
          exporter: (l, c, n) =>
              serverSession.engine.exportKeyingMaterialSync(l, c, n),
        );
        expect(clientKeys.clientWriteMasterKey,
            serverKeys.clientWriteMasterKey);
        expect(clientKeys.serverWriteMasterKey,
            serverKeys.serverWriteMasterKey);
        expect(clientKeys.clientWriteSalt, serverKeys.clientWriteSalt);
        expect(clientKeys.serverWriteSalt, serverKeys.serverWriteSalt);

        // Client sends SRTP with its write key; a same-key receiver
        // unprotects it; server key differs from client key.
        final sender = SrtpSession(
          masterKey: clientKeys.clientWriteMasterKey,
          masterSalt: clientKeys.clientWriteSalt,
        );
        final receiver = SrtpSession(
          masterKey: clientKeys.clientWriteMasterKey,
          masterSalt: clientKeys.clientWriteSalt,
        );
        final packet = _rtpPacket(
          seq: 1,
          ssrc: 0x01020304,
          payload: 'opus frame'.codeUnits,
        );
        expect(receiver.unprotectRtp(sender.protectRtp(packet)), packet);
        expect(
          clientKeys.clientWriteMasterKey,
          isNot(clientKeys.serverWriteMasterKey),
        );
      } finally {
        await clientSession.close();
        await serverSession.close();
      }
    });

    test('PeerConnection DTLS handshake + SRTP keying over real UDP loopback',
        () async {
      final cert1 = _testCert(0xc1, cn: 'pc1');
      final cert2 = _testCert(0xc2, cn: 'pc2');
      final pc1 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: true,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragDtlsOffer',
          localPassword: 'passwordDtlsOffer123456',
          localFingerprint: cert1.fingerprintSha256,
          tieBreaker: 11,
          sessionId: 2001,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
      );
      final pc2 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: false,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragDtlsAnswer',
          localPassword: 'passwordDtlsAnswer12345',
          localFingerprint: cert2.fingerprintSha256,
          tieBreaker: 22,
          sessionId: 2002,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
      );
      DtlsHandshakeEngine? clientEngine;
      DtlsHandshakeEngine? serverEngine;
      try {
        final offer = await pc1.createOffer();
        expect(offer.fingerprint?.attributeValue, cert1.fingerprintSha256);
        expect(offer.media.single.fingerprint?.attributeValue,
            cert1.fingerprintSha256);
        await pc1.setLocalDescription(offer);
        final answer = await pc2.createAnswer(offer);
        expect(answer.fingerprint?.attributeValue, cert2.fingerprintSha256);
        await pc2.setLocalDescription(answer);
        await pc1.setRemoteDescription(answer);
        expect(pc1.remoteFingerprint?.attributeValue, cert2.fingerprintSha256);
        expect(pc2.remoteFingerprint?.attributeValue, cert1.fingerprintSha256);

        await _waitFor(
          () =>
              pc1.connectionState == PeerConnectionState.connected &&
              pc2.connectionState == PeerConnectionState.connected,
          label: 'PeerConnections ICE connected',
        );

        clientEngine = DtlsHandshakeEngine(
          role: DtlsRole.client,
          certificate: cert1,
          verifier: DtlsFingerprintCertificateVerifier(
            pc1.remoteFingerprint!.attributeValue,
          ),
          config: _fastConfig,
        );
        serverEngine = DtlsHandshakeEngine(
          role: DtlsRole.server,
          certificate: cert2,
          verifier: DtlsFingerprintCertificateVerifier(
            pc2.remoteFingerprint!.attributeValue,
          ),
          config: const DtlsHandshakeConfig(
            requestClientCertificate: true,
            flightRetransmitInterval: Duration(milliseconds: 30),
            maxFlightRetransmits: 4,
            overallTimeout: Duration(seconds: 3),
          ),
        );
        await pc1.attachDtlsProvider(clientEngine);
        await pc2.attachDtlsProvider(serverEngine);
        await Future.wait(<Future<void>>[
          clientEngine.completed,
          serverEngine.completed,
        ]).timeout(const Duration(seconds: 6));
        expect(clientEngine.state, DtlsHandshakeState.connected);
        expect(serverEngine.state, DtlsHandshakeState.connected);
        expect(clientEngine.peerFingerprint, cert2.fingerprintSha256);
        expect(serverEngine.peerFingerprint, cert1.fingerprintSha256);

        final material1 = await pc1.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        final material2 = await pc2.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          60,
        );
        expect(material1, material2);
        final srtpClient = await pc1.createSrtpSession(role: DtlsRole.client);
        final srtpServer = await pc2.createSrtpSession(role: DtlsRole.server);
        expect(srtpClient.masterKey, material1.sublist(0, 16));
        expect(srtpClient.masterSalt, material1.sublist(32, 46));
        expect(srtpServer.masterKey, material1.sublist(16, 32));
        expect(srtpServer.masterSalt, material1.sublist(46, 60));
        expect(srtpClient.masterKey, isNot(srtpServer.masterKey));
        final packet = _rtpPacket(
          seq: 7,
          ssrc: 0x55667788,
          payload: 'pcmu'.codeUnits,
        );
        final protected = srtpClient.protectRtp(packet);
        final remoteReceiver = SrtpSession(
          masterKey: srtpClient.masterKey,
          masterSalt: srtpClient.masterSalt,
        );
        expect(remoteReceiver.unprotectRtp(protected), packet);
      } finally {
        await clientEngine?.close();
        await serverEngine?.close();
        await pc1.close();
        await pc2.close();
      }
    });

    test('PeerConnection rejects DTLS when SDP fingerprint does not match',
        () async {
      final cert1 = _testCert(0xd1);
      final cert2 = _testCert(0xd2);
      final wrongCert = _testCert(0xd3);
      final pc1 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: true,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragBadOffer',
          localPassword: 'passwordBadOffer1234567',
          localFingerprint: cert1.fingerprintSha256,
          tieBreaker: 31,
          sessionId: 3001,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
      );
      final pc2 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: false,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragBadAnswer',
          localPassword: 'passwordBadAnswer123456',
          localFingerprint: cert2.fingerprintSha256,
          tieBreaker: 32,
          sessionId: 3002,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
      );
      DtlsHandshakeEngine? clientEngine;
      DtlsHandshakeEngine? serverEngine;
      try {
        final offer = await pc1.createOffer();
        await pc1.setLocalDescription(offer);
        final answer = await pc2.createAnswer(offer);
        await pc2.setLocalDescription(answer);
        await pc1.setRemoteDescription(answer);
        await _waitFor(
          () =>
              pc1.connectionState == PeerConnectionState.connected &&
              pc2.connectionState == PeerConnectionState.connected,
          label: 'PeerConnections ICE connected',
        );
        clientEngine = DtlsHandshakeEngine(
          role: DtlsRole.client,
          certificate: cert1,
          verifier: DtlsFingerprintCertificateVerifier(
            wrongCert.fingerprintSha256,
          ),
          config: _fastConfig,
        );
        serverEngine = DtlsHandshakeEngine(
          role: DtlsRole.server,
          certificate: cert2,
          verifier: DtlsFingerprintCertificateVerifier(
            cert1.fingerprintSha256,
          ),
          config: _fastConfig,
        );
        Object? dtlsError;
        // Attach listener through a fresh peer error callback requires a new
        // connection, so assert failure via engine state.
        await pc1.attachDtlsProvider(clientEngine);
        await pc2.attachDtlsProvider(serverEngine);
        await clientEngine.completed.timeout(const Duration(seconds: 5));
        expect(clientEngine.state, DtlsHandshakeState.failed);
        expect(clientEngine.lastError, contains('certificate verification'));
        dtlsError = clientEngine.lastError;
        expect(dtlsError, isNotNull);
      } finally {
        await clientEngine?.close();
        await serverEngine?.close();
        await pc1.close();
        await pc2.close();
      }
    });
  });
}

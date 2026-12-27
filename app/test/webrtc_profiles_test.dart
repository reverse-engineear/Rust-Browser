import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/webrtc/dtls_crypto.dart';
import 'package:rust_browser/net/webrtc/dtls_handshake.dart';
import 'package:rust_browser/net/webrtc/dtls_record.dart';
import 'package:rust_browser/net/webrtc/peer_connection.dart';
import 'package:rust_browser/net/webrtc/sdp.dart';
import 'package:rust_browser/net/webrtc/srtp.dart';
import 'package:rust_browser/net/webrtc/sctp.dart';
import 'package:rust_browser/net/webrtc/webrtc_crypto.dart';

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 6),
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

DtlsCertificate _testCert(int seed, {String cn = 'profile-test'}) =>
    DtlsCertificate.generateSelfSigned(
      commonName: cn,
      privateKey: deterministicBytes(32, seed),
    );

const DtlsHandshakeConfig _fastConfig = DtlsHandshakeConfig(
  flightRetransmitInterval: Duration(milliseconds: 30),
  maxFlightRetransmits: 4,
  overallTimeout: Duration(seconds: 4),
);

class _DtlsWire {
  final DtlsHandshakeEngine client;
  final DtlsHandshakeEngine server;
  final List<({String from, DtlsRecord record})> records =
      <({String from, DtlsRecord record})>[];
  final List<Object> errors = <Object>[];
  StreamSubscription<DtlsRecord>? _clientSub;
  StreamSubscription<DtlsRecord>? _serverSub;

  _DtlsWire(this.client, this.server) {
    _clientSub = client.outboundRecords.listen((record) {
      records.add((from: 'client', record: record));
      server.handleDatagram(record.encode()).catchError(errors.add);
    });
    _serverSub = server.outboundRecords.listen((record) {
      records.add((from: 'server', record: record));
      client.handleDatagram(record.encode()).catchError(errors.add);
    });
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
  int timestamp = 0x8041f8d3,
}) {
  final out = Uint8List(12 + payload.length);
  out[0] = 0x80;
  out[1] = 0x40;
  writeU16(out, 2, seq);
  writeU32(out, 4, timestamp);
  writeU32(out, 8, ssrc);
  out.setRange(12, 12 + payload.length, payload);
  return out;
}

Uint8List _rtcpSenderReport({int ssrc = 0x4d617273, int words = 5}) {
  final out = Uint8List(8 + words * 4);
  out[0] = 0x81;
  out[1] = 0xc8;
  writeU16(out, 2, words - 1);
  writeU32(out, 4, ssrc);
  for (var i = 8; i < out.length; i++) {
    out[i] = (0x40 + i) & 0xff;
  }
  return out;
}

String _stripHex(String input) => input.replaceAll(RegExp(r'\s+'), '');

void main() {
  group('AES-GCM and SRTP AEAD profiles (RFC 7714)', () {
    test('AES-128/256 block cipher and NIST GCM vector', () {
      // FIPS-197 AES-256 Appendix C.3 vector.
      final aes256 = AesBlockCipher(
        hexToBytes('000102030405060708090a0b0c0d0e0f'
            '101112131415161718191a1b1c1d1e1f'),
      );
      expect(
        bytesToHex(aes256.encryptBlock(
          hexToBytes('00112233445566778899aabbccddeeff'),
        )),
        '8ea2b7ca516745bfeafc49904b496089',
      );
      expect(
        bytesToHex(aes256.decryptBlock(
          hexToBytes('8ea2b7ca516745bfeafc49904b496089'),
        )),
        '00112233445566778899aabbccddeeff',
      );

      // NIST SP 800-38D GCM Test Case 2 (AES-128, all-zero key/IV/plaintext).
      final key = Uint8List(16);
      final nonce = Uint8List(12);
      final plaintext = Uint8List(16);
      final encrypted = aesGcmEncrypt(
        key: key,
        nonce: nonce,
        aad: const <int>[],
        plaintext: plaintext,
      );
      expect(
        bytesToHex(encrypted.sublist(0, 16)),
        '0388dace60b6a392f328c2b971b2fe78',
      );
      expect(
        bytesToHex(encrypted.sublist(16)),
        'ab6e47d42cec13bdf53a67b21257bddf',
      );
      expect(
        aesGcmDecrypt(
          key: key,
          nonce: nonce,
          aad: const <int>[],
          ciphertextAndTag: encrypted,
        ),
        plaintext,
      );
      final tampered = Uint8List.fromList(encrypted);
      tampered[0] ^= 1;
      expect(
        () => aesGcmDecrypt(
          key: key,
          nonce: nonce,
          aad: const <int>[],
          ciphertextAndTag: tampered,
        ),
        throwsA(isA<WebRtcProtocolException>()),
      );
    });

    test('RFC 7714 Section 16 SRTP AEAD_AES_128/256_GCM vectors', () {
      const saltHex = '517569642070726f2071756f';
      final salt = hexToBytes(saltHex);
      final input = hexToBytes(_stripHex('''
        8040f17b 8041f8d3 5501a0b2 47616c6c
        69612065 7374206f 6d6e6973 20646976
        69736120 696e2070 61727465 73207472
        6573'''));
      final header = input.sublist(0, 12);
      final payload = input.sublist(12);
      final seq = readU16(input, 2);
      final ssrc = readU32(input, 8);
      final nonce = SrtpSession.gcmRtpNonce(salt, ssrc, 0, seq);
      expect(bytesToHex(nonce), '51753c6580c2726f20718414');

      final key128 = hexToBytes('000102030405060708090a0b0c0d0e0f');
      final cipherAndTag128 = aesGcmEncrypt(
        key: key128,
        nonce: nonce,
        aad: header,
        plaintext: payload,
      );
      final expected128 = hexToBytes(_stripHex('''
        8040f17b 8041f8d3 5501a0b2 f24de3a3
        fb34de6c acba861c 9d7e4bca be633bd5
        0d294e6f 42a5f47a 51c7d19b 36de3adf
        8833899d 7f27beb1 6a9152cf 765ee439
        0cce'''));
      expect(
        concatBytes(<List<int>>[header, cipherAndTag128]),
        expected128,
      );
      expect(
        aesGcmDecrypt(
          key: key128,
          nonce: nonce,
          aad: header,
          ciphertextAndTag: cipherAndTag128,
        ),
        payload,
      );

      final key256 = hexToBytes('000102030405060708090a0b0c0d0e0f'
          '101112131415161718191a1b1c1d1e1f');
      final cipherAndTag256 = aesGcmEncrypt(
        key: key256,
        nonce: nonce,
        aad: header,
        plaintext: payload,
      );
      final expected256 = hexToBytes(_stripHex('''
        8040f17b 8041f8d3 5501a0b2 32b1de78
        a822fe12 ef9f78fa 332e33aa b1801238
        9a58e2f3 b50b2a02 76ffae0f 1ba63799
        b87b7aa3 db36dfff d6b0f9bb 7878d7a7
        6c13'''));
      expect(
        concatBytes(<List<int>>[header, cipherAndTag256]),
        expected256,
      );
    });

    test('RFC 7714 Section 17 SRTCP AEAD_AES_128_GCM vectors', () {
      final salt = hexToBytes('517569642070726f2071756f');
      final key = hexToBytes('000102030405060708090a0b0c0d0e0f');
      const ssrc = 0x4d617273;
      const index = 0x5d4;
      final nonce = SrtpSession.gcmRtcpNonce(salt, ssrc, index);
      expect(bytesToHex(nonce), '517524055203726f207170bb');

      final original = hexToBytes(_stripHex('''
        81c8000d 4d617273 4e545031 4e545032
        52545020 0000042a 0000e930 4c756e61
        deadbeef deadbeef deadbeef deadbeef
        deadbeef'''));
      final header = original.sublist(0, 8);
      final plaintext = original.sublist(8);
      final esrtcp = be32(0x80000000 | index);
      final cipherAndTag = aesGcmEncrypt(
        key: key,
        nonce: nonce,
        aad: concatBytes(<List<int>>[header, esrtcp]),
        plaintext: plaintext,
      );
      final expected = hexToBytes(_stripHex('''
        81c8000d 4d617273 63e94885 dcdab67c
        a727d766 2f6b7e99 7ff5c0f7 6c06f32d
        c676a5f1 730d6fda 4ce09b46 86303ded
        0bb9275b c84aa458 96cf4d2f c5abf872
        45d9eade 800005d4'''));
      expect(
        concatBytes(<List<int>>[header, cipherAndTag, esrtcp]),
        expected,
      );

      // Section 17.3 tagging-only (E=0) vector.
      final tag = aesGcmEncrypt(
        key: key,
        nonce: nonce,
        aad: concatBytes(<List<int>>[original, be32(index)]),
        plaintext: const <int>[],
      );
      expect(bytesToHex(tag), '841dd9683dd78ec92ae58790125f62b3');
      final expectedTagOnly = hexToBytes(_stripHex('''
        81c8000d 4d617273 4e545031 4e545032
        52545020 0000042a 0000e930 4c756e61
        deadbeef deadbeef deadbeef deadbeef
        deadbeef 841dd968 3dd78ec9 2ae58790
        125f62b3 000005d4'''));
      expect(
        concatBytes(<List<int>>[original, tag, be32(index)]),
        expectedTagOnly,
      );
    });

    test('AES-256 CM PRF RFC 6188 vector and exporter split lengths', () {
      final keys = SrtpKeyDerivation.deriveSrtpKeys(
        masterKey: hexToBytes('f0f04914b513f2763a1b1fa130f10e29'
            '98f6f6e43e4309d1e622a0e332b9f1b6'),
        masterSalt: hexToBytes('3b04803de51ee7c96423ab5b78d2'),
        masterKeyLength: 32,
        authKeyLength: 20,
        saltLength: 14,
      );
      expect(
        bytesToHex(keys.encryptionKey),
        '5ba1064e30ec51613cad926c5a28ef73'
        '1ec7fb397f70a960653caf06554cd8c4',
      );
      expect(bytesToHex(keys.salt), 'fa31791685ca444a9e07c6c64e93');
      expect(
        bytesToHex(keys.authenticationKey),
        'fd9c32d39ed5fbb5a9dc96b30818454d1313dc05',
      );

      final material = deterministicBytes(128, 0x7714);
      final exported128 = DtlsSrtpExporter.export(
        exporter: (label, context, length) => material.sublist(0, length),
        profile: SrtpProtectionProfile.aeadAes128Gcm,
      );
      expect(exported128.clientWriteMasterKey.length, 16);
      expect(exported128.serverWriteMasterKey.length, 16);
      expect(exported128.clientWriteSalt.length, 12);
      expect(exported128.serverWriteSalt.length, 12);
      expect(exported128.clientWriteMasterKey, material.sublist(0, 16));
      expect(exported128.serverWriteMasterKey, material.sublist(16, 32));
      expect(exported128.clientWriteSalt, material.sublist(32, 44));
      expect(exported128.serverWriteSalt, material.sublist(44, 56));

      final exported256 = DtlsSrtpExporter.export(
        exporter: (label, context, length) => material.sublist(0, length),
        profile: SrtpProtectionProfile.aeadAes256Gcm,
      );
      expect(exported256.clientWriteMasterKey.length, 32);
      expect(exported256.serverWriteMasterKey.length, 32);
      expect(exported256.clientWriteSalt.length, 12);
      expect(exported256.serverWriteSalt.length, 12);
      expect(exported256.serverWriteSalt, material.sublist(76, 88));
    });

    test('SrtpSession AEAD RTP/SRTCP roundtrip, tamper, replay and MKI', () {
      for (final profile in <SrtpProtectionProfile>[
        SrtpProtectionProfile.aeadAes128Gcm,
        SrtpProtectionProfile.aeadAes256Gcm,
      ]) {
        final masterKey = deterministicBytes(
          profile.masterKeyLength,
          profile == SrtpProtectionProfile.aeadAes128Gcm ? 0x101 : 0x202,
        );
        final masterSalt = deterministicBytes(profile.masterSaltLength, 0x303);
        final sender = SrtpSession(
          masterKey: masterKey,
          masterSalt: masterSalt,
          profile: profile,
        );
        final receiver = SrtpSession(
          masterKey: masterKey,
          masterSalt: masterSalt,
          profile: profile,
        );
        for (var i = 0; i < 4; i++) {
          final packet = _rtpPacket(
            seq: i + 1,
            ssrc: 0x11223344,
            payload: utf8.encode('gcm-media-$i'),
          );
          final protected = sender.protectRtp(packet);
          expect(protected.length, packet.length + 16);
          expect(receiver.unprotectRtp(protected), packet);
          // Tamper ciphertext/tag and header must fail authentication.
          final badTag = Uint8List.fromList(protected);
          badTag[badTag.length - 1] ^= 0x01;
          expect(() => receiver.unprotectRtp(badTag),
              throwsA(isA<SrtpException>()));
          final badHeader = Uint8List.fromList(protected);
          badHeader[0] ^= 0x01;
          expect(() => receiver.unprotectRtp(badHeader),
              throwsA(isA<SrtpException>()));
        }
        final last = sender.protectRtp(
          _rtpPacket(seq: 5, ssrc: 0x11223344, payload: <int>[1, 2, 3]),
        );
        expect(receiver.unprotectRtp(last), isNotEmpty);
        expect(
            () => receiver.unprotectRtp(last), throwsA(isA<SrtpException>()));

        // SRTCP encrypted and clear mode roundtrip, replay and tamper.
        final rtcp = _rtcpSenderReport(ssrc: 0x55667788);
        final encrypted = sender.protectRtcp(rtcp);
        expect(receiver.unprotectRtcp(encrypted), rtcp);
        expect(() => receiver.unprotectRtcp(encrypted),
            throwsA(isA<SrtpException>()));
        final badRtcp = Uint8List.fromList(encrypted);
        badRtcp[10] ^= 0x20;
        expect(() => receiver.unprotectRtcp(badRtcp),
            throwsA(isA<SrtpException>()));
        final clear = sender.protectRtcp(rtcp, encrypt: false);
        expect(receiver.unprotectRtcp(clear), rtcp);
        final badClear = Uint8List.fromList(clear);
        badClear[badClear.length - 5] ^= 0x01;
        expect(() => receiver.unprotectRtcp(badClear),
            throwsA(isA<SrtpException>()));

        // MKI is carried after the AEAD cipher/tag (SRTP) and ESRTCP (SRTCP).
        final mkiSender = SrtpSession(
          masterKey: masterKey,
          masterSalt: masterSalt,
          profile: profile,
          mki: const <int>[0xde, 0xad, 0xbe, 0xef],
        );
        final mkiReceiver = SrtpSession(
          masterKey: masterKey,
          masterSalt: masterSalt,
          profile: profile,
          mki: const <int>[0xde, 0xad, 0xbe, 0xef],
        );
        final packet = _rtpPacket(
          seq: 1,
          ssrc: 0x11223344,
          payload: 'with-mki'.codeUnits,
        );
        final protected = mkiSender.protectRtp(packet);
        expect(protected.sublist(protected.length - 4),
            <int>[0xde, 0xad, 0xbe, 0xef]);
        expect(mkiReceiver.unprotectRtp(protected), packet);
        final badMki = Uint8List.fromList(protected);
        badMki[badMki.length - 1] ^= 0x01;
        expect(() => mkiReceiver.unprotectRtp(badMki),
            throwsA(isA<SrtpException>()));
      }
    });

    test('SRTP profile ids and SDP utility mapping', () {
      expect(SrtpProtectionProfile.byIanaId(0x0001),
          SrtpProtectionProfile.aesCm128HmacSha1_80);
      expect(SrtpProtectionProfile.byIanaId(0x0007),
          SrtpProtectionProfile.aeadAes128Gcm);
      expect(SrtpProtectionProfile.byIanaId(0x0008),
          SrtpProtectionProfile.aeadAes256Gcm);
      expect(SrtpProtectionProfile.bySdpName('AEAD_AES_128_GCM'),
          SrtpProtectionProfile.aeadAes128Gcm);
      expect(
        SrtpProtectionProfile.aeadAes256Gcm.masterKeyLength,
        32,
      );
      expect(SrtpProtectionProfile.aeadAes128Gcm.masterSaltLength, 12);
      expect(SrtpProtectionProfile.aeadAes128Gcm.authTagLength, 16);
    });
  });

  group('DTLS GCM handshake and RSA certificate support', () {
    test('DTLS trace cipher AES-128-GCM record protection and tamper', () {
      const suite = DtlsCipherSuite.ecdheEcdsaAes128GcmSha256;
      final cipher = DtlsRecordCipher(
        suite: suite,
        macKey: const <int>[],
        encryptionKey: deterministicBytes(16, 0x71),
        fixedIv: deterministicBytes(4, 0x72),
      );
      final plaintext = utf8.encode('dtls-gcm application data');
      final fragment = cipher.encryptFragment(
        contentType: Dtls.applicationData,
        version: Dtls.version12,
        epoch: 1,
        sequenceNumber: 7,
        plaintext: plaintext,
      );
      expect(fragment.length, 8 + plaintext.length + 16);
      expect(
        cipher.decryptFragment(
          contentType: Dtls.applicationData,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 7,
          fragment: fragment,
        ),
        plaintext,
      );
      for (final tamper in <void Function(Uint8List)>[
        (b) => b[0] ^= 1, // explicit nonce
        (b) => b[8] ^= 1, // ciphertext
        (b) => b[b.length - 1] ^= 1, // tag
      ]) {
        final bad = Uint8List.fromList(fragment);
        tamper(bad);
        expect(
          () => cipher.decryptFragment(
            contentType: Dtls.applicationData,
            version: Dtls.version12,
            epoch: 1,
            sequenceNumber: 7,
            fragment: bad,
          ),
          throwsA(isA<DtlsException>()),
        );
      }
      expect(
        () => cipher.decryptFragment(
          contentType: Dtls.handshake,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 7,
          fragment: fragment,
        ),
        throwsA(isA<DtlsException>()),
      );
      expect(
        () => cipher.decryptFragment(
          contentType: Dtls.applicationData,
          version: Dtls.version12,
          epoch: 1,
          sequenceNumber: 8,
          fragment: fragment,
        ),
        throwsA(isA<DtlsException>()),
      );
    });

    test('two-peer DTLS AES-128-GCM handshake, exporter and SRTP keying',
        () async {
      final clientCert = _testCert(0x31, cn: 'gcm-client');
      final serverCert = _testCert(0x32, cn: 'gcm-server');
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsFingerprintCertificateVerifier(
          serverCert.fingerprintSha256,
        ),
        config: _fastConfig,
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsFingerprintCertificateVerifier(
          clientCert.fingerprintSha256,
        ),
        config: _fastConfig,
      );
      final wire = _DtlsWire(client, server);
      final serverApp = <Uint8List>[];
      final clientApp = <Uint8List>[];
      final sub1 = server.applicationData.listen(serverApp.add);
      final sub2 = client.applicationData.listen(clientApp.add);
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 6));
        expect(client.state, DtlsHandshakeState.connected);
        expect(server.state, DtlsHandshakeState.connected);
        expect(client.selectedCipherSuite?.id, 0xc02b);
        expect(server.selectedCipherSuite?.id, 0xc02b);
        expect(client.negotiatedSrtpProfile, srtpProfileAeadAes128Gcm);
        expect(server.negotiatedSrtpProfile, srtpProfileAeadAes128Gcm);

        final material = await client.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          56,
        );
        final serverMaterial = await server.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          56,
        );
        expect(material, serverMaterial);
        final clientKeys = DtlsSrtpExporter.export(
          exporter: (l, c, n) => client.exportKeyingMaterialSync(l, c, n),
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        final serverKeys = DtlsSrtpExporter.export(
          exporter: (l, c, n) => server.exportKeyingMaterialSync(l, c, n),
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        expect(clientKeys.clientWriteMasterKey, material.sublist(0, 16));
        expect(clientKeys.serverWriteMasterKey, material.sublist(16, 32));
        expect(clientKeys.clientWriteSalt, material.sublist(32, 44));
        expect(clientKeys.serverWriteSalt, material.sublist(44, 56));
        expect(
            serverKeys.clientWriteMasterKey, clientKeys.clientWriteMasterKey);
        expect(serverKeys.serverWriteSalt, clientKeys.serverWriteSalt);

        final sender = SrtpSession(
          masterKey: clientKeys.clientWriteMasterKey,
          masterSalt: clientKeys.clientWriteSalt,
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        final receiver = SrtpSession(
          masterKey: serverKeys.clientWriteMasterKey,
          masterSalt: serverKeys.clientWriteSalt,
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        final packet = _rtpPacket(
          seq: 9,
          ssrc: 0x01020304,
          payload: utf8.encode('opus-gcm-frame'),
        );
        expect(receiver.unprotectRtp(sender.protectRtp(packet)), packet);

        await client.sendApplicationData(utf8.encode('client-app-gcm'));
        await server.sendApplicationData(utf8.encode('server-app-gcm'));
        await _waitFor(() => serverApp.length == 1 && clientApp.length == 1,
            label: 'DTLS GCM application data');
        expect(utf8.decode(serverApp.single), 'client-app-gcm');
        expect(utf8.decode(clientApp.single), 'server-app-gcm');

        final epoch1 = wire.records
            .where((r) => r.record.epoch == 1)
            .map((r) => r.record)
            .toList();
        expect(epoch1, isNotEmpty);
        expect(
            epoch1.any((r) => r.contentType == Dtls.applicationData), isTrue);
      } finally {
        await sub1.cancel();
        await sub2.cancel();
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('DTLS CBC fallback when GCM is not offered', () async {
      final clientCert = _testCert(0x41);
      final serverCert = _testCert(0x42);
      const cbcConfig = DtlsHandshakeConfig(
        cipherSuites: <int>[0xc023, 0xc009],
        srtpProfiles: <int>[srtpProfileAesCm128HmacSha1_80],
        flightRetransmitInterval: Duration(milliseconds: 30),
        maxFlightRetransmits: 4,
        overallTimeout: Duration(seconds: 4),
      );
      final client = DtlsHandshakeEngine(
        role: DtlsRole.client,
        certificate: clientCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: cbcConfig,
      );
      final server = DtlsHandshakeEngine(
        role: DtlsRole.server,
        certificate: serverCert,
        verifier: DtlsInsecureAcceptAnyCertificateVerifier(),
        config: cbcConfig,
      );
      final wire = _DtlsWire(client, server);
      try {
        await server.start();
        await client.start();
        await Future.wait(<Future<void>>[
          client.completed,
          server.completed,
        ]).timeout(const Duration(seconds: 6));
        expect(client.selectedCipherSuite?.id, 0xc023);
        expect(server.selectedCipherSuite?.id, 0xc023);
        expect(client.negotiatedSrtpProfile, 0x0001);
        expect(server.negotiatedSrtpProfile, 0x0001);
        final keys = DtlsSrtpExporter.export(
          exporter: (l, c, n) => server.exportKeyingMaterialSync(l, c, n),
        );
        expect(keys.clientWriteMasterKey.length, 16);
        expect(keys.clientWriteSalt.length, 14);
        final session = SrtpSession(
          masterKey: keys.clientWriteMasterKey,
          masterSalt: keys.clientWriteSalt,
        );
        final packet = _rtpPacket(
          seq: 1,
          ssrc: 0x0a0b0c0d,
          payload: utf8.encode('cbc-fallback'),
        );
        expect(session.unprotectRtp(session.protectRtp(packet)), packet);
      } finally {
        await wire.dispose();
        await client.close();
        await server.close();
      }
    });

    test('RSA certificate parser and PKCS#1 SHA-256 self-signature verify', () {
      final rsaDer = base64.decode(
        'MIICAjCCAWugAwIBAgIUJfC04XgT77nDqHE8z7315RdDtgEwDQYJKoZIhvcNAQEL'
        'BQAwEzERMA8GA1UEAwwIcnNhLXRlc3QwHhcNMjYxMjI2MTMyNjAzWhcNMzYxMjIz'
        'MTMyNjAzWjATMREwDwYDVQQDDAhyc2EtdGVzdDCBnzANBgkqhkiG9w0BAQEFAAOB'
        'jQAwgYkCgYEA4b4l8gomkksWytTVkMJ+YzgbPGdVy4LB+zsoQ82WHNtaiuBocKqR'
        'KzQk0Xf20VqhMCdrBUtgQ3AnSQ3c5cViD67WdJDfTyFQCl1d6sEK59W4YRkdUe26'
        'njD23JC+RuIuCqt9c1AJ6V6wzDMmVfj7eAWaFpZRm/xwwd3kT9Gk1ikCAwEAAaNT'
        'MFEwHQYDVR0OBBYEFIG5m8PxJtc5ibiFQTh5NTHp3Yz0MB8GA1UdIwQYMBaAFIG5'
        'm8PxJtc5ibiFQTh5NTHp3Yz0MA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQEL'
        'BQADgYEAft1PwgPSXZc9RR3kWDheFdGeaqCAvPJKUNN3Bj0E1pNTLNIWgtsh2dwj'
        'KkTb/UaKV1RfOALtIZn2ZCH11foZ1rFPIYROQBk/S2A3QWoekbAwp6d4nqRmb2Fk'
        'KqpBpCeXBorUrxJGw3EHkF6a5O26F7pvblxNIdrFfHfQj3UP48w=',
      );
      final peer = DtlsPeerCertificate.parseDer(rsaDer);
      expect(peer.isRsa, isTrue);
      expect(peer.publicKey, isNull);
      expect(peer.rsaPublicKey, isNotNull);
      expect(peer.rsaPublicKey!.modulusLengthBytes, 128);
      expect(peer.rsaPublicKey!.exponent, BigInt.from(65537));
      expect(peer.commonName, 'rsa-test');
      expect(peer.selfSignedSignatureValid, isTrue);
      expect(
        const DtlsInsecureAcceptAnyCertificateVerifier()
            .verify(peer, role: DtlsRole.client),
        isTrue,
      );
      expect(
        DtlsFingerprintCertificateVerifier(peer.fingerprintSha256)
            .verify(peer, role: DtlsRole.client),
        isTrue,
      );
      final tampered = Uint8List.fromList(rsaDer);
      tampered[tampered.length - 1] ^= 0x01;
      final badPeer = DtlsPeerCertificate.parseDer(tampered);
      expect(badPeer.selfSignedSignatureValid, isFalse);
      expect(
        DtlsFingerprintCertificateVerifier(peer.fingerprintSha256)
            .verify(badPeer, role: DtlsRole.client),
        isFalse,
      );
      // ECDSA certificates still parse as before.
      final ecCert = _testCert(0x55);
      final ecPeer = DtlsPeerCertificate.parseDer(ecCert.der);
      expect(ecPeer.isRsa, isFalse);
      expect(ecPeer.publicKey, ecCert.publicKey);
      expect(ecPeer.selfSignedSignatureValid, isTrue);
    });

    test('SDP use_srtp serialization and profile negotiation', () {
      final origin = const SdpOrigin(sessionId: 500, sessionVersion: 1);
      final offer = SdpOfferAnswer.createOffer(
        origin: origin,
        iceUfrag: 'ufragSrtp',
        icePwd: 'passwordSrtp123456',
        fingerprint: 'sha-256 AA:BB',
        kinds: const <String>['audio'],
        srtpProfiles: const <int>[0x0007, 0x0008, 0x0001],
      );
      final offerText = offer.toSdp();
      expect(
          offerText,
          contains('a=use_srtp:AEAD_AES_128_GCM '
              'AEAD_AES_256_GCM AES_CM_128_HMAC_SHA1_80'));
      final reparsed = SdpSession.parse(offerText);
      expect(reparsed.srtpProfiles, <int>[0x0007, 0x0008, 0x0001]);
      expect(reparsed.media.first.useSrtp?.profiles.first, 0x0007);

      final answer = SdpOfferAnswer.createAnswer(
        offer: reparsed,
        origin: origin,
        iceUfrag: 'ufragAnswer',
        icePwd: 'passwordAnswer12345',
        fingerprint: 'sha-256 CC:DD',
        srtpProfiles: const <int>[0x0008, 0x0001],
      );
      expect(answer.srtpProfiles, <int>[0x0008]);
      expect(answer.toSdp(), contains('AEAD_AES_256_GCM'));
      expect(
        SdpUseSrtp.negotiate(
          const <int>[0x0007, 0x0001],
          const <int>[0x0008, 0x0007],
        ),
        0x0007,
      );
      expect(
        SdpUseSrtp.negotiate(const <int>[0x0001], const <int>[0x0007]),
        isNull,
      );
      expect(
        () => SdpOfferAnswer.createAnswer(
          offer: reparsed,
          origin: origin,
          iceUfrag: 'ufragAnswer2',
          icePwd: 'passwordAnswer12345',
          fingerprint: 'sha-256 CC:DD',
          srtpProfiles: const <int>[0x0002],
        ),
        throwsA(isA<SdpException>()),
      );
      final parsedMki = SdpUseSrtp.parse(
        'AEAD_AES_128_GCM AES_CM_128_HMAC_SHA1_80;mki=aabb',
      );
      expect(parsedMki.profiles, <int>[0x0007, 0x0001]);
      expect(parsedMki.mki, 'aabb');
    });
  });

  group('SCTP / DCEP / DataChannel', () {
    test('CRC32c vector and SCTP packet/chunk codec', () {
      expect(crc32c(utf8.encode('123456789')), 0xe3069283);

      final packet = SctpPacket(
        sourcePort: 5000,
        destinationPort: 5000,
        verificationTag: 0x11223344,
        chunks: <SctpChunk>[
          SctpInitChunk(
            initiateTag: 0x55667788,
            aRwnd: 65536,
            initialTsn: 0x1000,
          ),
          SctpHeartbeatChunk(const <int>[1, 2, 3, 4, 5]),
          SctpDataChunk(
            flags: SctpDataChunk.flagBeginning | SctpDataChunk.flagEnding,
            tsn: 0x1000,
            streamId: 0,
            streamSequence: 0,
            ppid: webrtcStringPpid,
            userData: utf8.encode('hello'),
          ),
          SctpReconfigChunk(<SctpReconfigParam>[
            SctpReconfigParam.outgoingReset(
              requestSequence: 1,
              senderLastTsn: 0x1000,
              streams: const <int>[0],
            ),
          ]),
        ],
      );
      final encoded = packet.encode();
      expect(encoded.length % 4, 0);
      final decoded = SctpPacket.decode(encoded);
      expect(decoded.sourcePort, 5000);
      expect(decoded.destinationPort, 5000);
      expect(decoded.verificationTag, 0x11223344);
      expect(decoded.chunks.length, 4);
      expect((decoded.chunks[0] as SctpInitChunk).initiateTag, 0x55667788);
      expect(
          (decoded.chunks[1] as SctpHeartbeatChunk).info, <int>[1, 2, 3, 4, 5]);
      final data = decoded.chunks[2] as SctpDataChunk;
      expect(data.tsn, 0x1000);
      expect(data.ppid, webrtcStringPpid);
      expect(utf8.decode(data.userData), 'hello');
      final reconfig = decoded.chunks[3] as SctpReconfigChunk;
      expect(
          reconfig.params.single.type, SctpReconfigParam.outgoingResetRequest);

      final tampered = Uint8List.fromList(encoded);
      tampered[tampered.length - 1] ^= 0x01;
      expect(() => SctpPacket.decode(tampered), throwsA(isA<SctpException>()));

      final initAck = SctpInitAckChunk(
        initiateTag: 0x99aabbcc,
        aRwnd: 65536,
        initialTsn: 0x2000,
        stateCookie: const <int>[9, 8, 7, 6, 5],
      );
      final ackDecoded =
          SctpChunk.parse(2, 0, initAck.encodeBody()) as SctpInitAckChunk;
      expect(ackDecoded.initiateTag, 0x99aabbcc);
      expect(ackDecoded.stateCookie, <int>[9, 8, 7, 6, 5]);

      final sack = SctpSackChunk(
        cumulativeTsnAck: 0x1001,
        aRwnd: 4096,
        gapBlocks: const <SctpGapBlock>[SctpGapBlock(2, 3)],
        duplicateTsns: const <int>[0x1000],
      );
      final sackDecoded =
          SctpChunk.parse(3, 0, sack.encodeBody()) as SctpSackChunk;
      expect(sackDecoded.cumulativeTsnAck, 0x1001);
      expect(sackDecoded.gapBlocks.single.start, 2);
      expect(sackDecoded.duplicateTsns, <int>[0x1000]);

      final cookieEcho = SctpChunk.parse(
        10,
        0,
        SctpCookieEchoChunk(const <int>[1, 2, 3]).encodeBody(),
      ) as SctpCookieEchoChunk;
      expect(cookieEcho.cookie, <int>[1, 2, 3]);
      expect(
        SctpChunk.parse(11, 0, const <int>[]) is SctpCookieAckChunk,
        isTrue,
      );
      expect(
        SctpChunk.parse(4, 0, SctpHeartbeatChunk(const <int>[7]).encodeBody())
            is SctpHeartbeatChunk,
        isTrue,
      );
      expect(
        SctpChunk.parse(
          7,
          0,
          SctpShutdownChunk(0x1002).encodeBody(),
        ) as SctpShutdownChunk,
        isA<SctpShutdownChunk>(),
      );
    });

    test('DCEP OPEN/ACK codec fields', () {
      final open = DcepOpenMessage(
        channelType: 0x81,
        priority: 7,
        reliabilityParameter: 3,
        label: 'chat-stream',
        protocol: 'proto-v1',
      );
      final encoded = open.encode();
      final decoded = DcepOpenMessage.decode(encoded);
      expect(decoded.channelType, 0x81);
      expect(decoded.priority, 7);
      expect(decoded.reliabilityParameter, 3);
      expect(decoded.label, 'chat-stream');
      expect(decoded.protocol, 'proto-v1');

      final truncated = encoded.sublist(0, encoded.length - 2);
      expect(() => DcepOpenMessage.decode(truncated),
          throwsA(isA<SctpException>()));
      final wrongType = Uint8List.fromList(encoded)..[0] = 0x02;
      expect(() => DcepOpenMessage.decode(wrongType),
          throwsA(isA<SctpException>()));

      final ack = const DcepAckMessage().encode();
      expect(ack, <int>[0x02]);
      expect(
          const DcepAckMessage().encode(), DcepAckMessage.decode(ack).encode());
      expect(() => DcepAckMessage.decode(const <int>[0x03]),
          throwsA(isA<SctpException>()));
    });

    test('SCTP association loopback, fragmentation, flow control and close',
        () async {
      final sentClientToServer = <Uint8List>[];
      final sentServerToClient = <Uint8List>[];
      DataChannel? pendingRemote;
      late final SctpAssociation client;
      late final SctpAssociation server;
      client = SctpAssociation(
        isClient: true,
        localVerificationTag: 0x11112222,
        localInitialTsn: 1000,
        maxDataChunkSize: 128,
        maxInFlightChunks: 2,
        onSend: (packet) {
          sentClientToServer.add(packet);
          scheduleMicrotask(() => server.handlePacket(packet));
        },
      );
      server = SctpAssociation(
        isClient: false,
        localVerificationTag: 0x33334444,
        localInitialTsn: 5000,
        maxDataChunkSize: 128,
        maxInFlightChunks: 2,
        onSend: (packet) {
          sentServerToClient.add(packet);
          scheduleMicrotask(() => client.handlePacket(packet));
        },
        onDataChannel: (channel) {
          pendingRemote = channel;
        },
      );
      final clientChannel = client.createDataChannel(
        label: 'chat',
        protocol: 'test-proto',
        ordered: true,
      );
      expect(clientChannel.id, 0);
      client.start();
      await _waitFor(
        () =>
            client.state == SctpState.established &&
            server.state == SctpState.established,
        label: 'SCTP association established',
      );
      await _waitFor(
        () =>
            pendingRemote != null &&
            pendingRemote!.isOpen &&
            clientChannel.isOpen,
        label: 'DCEP channel open handshake',
      );
      final serverChannel = pendingRemote!;
      expect(serverChannel.id, 0);
      expect(serverChannel.label, 'chat');
      expect(serverChannel.protocol, 'test-proto');
      expect(serverChannel.isLocal, isFalse);

      final clientMessages = <Object>[];
      final serverMessages = <Object>[];
      clientChannel.onMessage = clientMessages.add;
      serverChannel.onMessage = serverMessages.add;

      clientChannel.send('hello from client');
      serverChannel.send(utf8.encode('hello from server'));
      await _waitFor(
        () => serverMessages.length == 1 && clientMessages.length == 1,
        label: 'SCTP small messages',
      );
      expect(serverMessages.single, 'hello from client');
      expect(clientMessages.single,
          orderedEquals(utf8.encode('hello from server')));

      // Large payload forces many DATA fragments; flow control queues chunks
      // until SACK advances the cumulative TSN ack.
      final large = Uint8List.fromList(
        List<int>.generate(5000, (i) => (i * 31 + 7) & 0xff),
      );
      clientChannel.sendBytes(large);
      await _waitFor(
        () => serverMessages.length == 2,
        label: 'SCTP fragmented large message',
      );
      expect(serverMessages[1], orderedEquals(large));
      await _waitFor(
        () => client.unackedChunks == 0 && client.queuedChunks == 0,
        label: 'SACK drains unacked and queued chunks',
      );

      // Empty string/binary messages use the WebRTC empty PPIDs.
      clientChannel.send('');
      clientChannel.sendBytes(const <int>[]);
      await _waitFor(() => serverMessages.length == 4,
          label: 'empty data channel messages');
      expect(serverMessages[2], '');
      expect(serverMessages[3], orderedEquals(const <int>[]));

      // Server-initiated channel (odd stream id).
      DataChannel? clientSideRemote;
      client.onDataChannel = (channel) {
        clientSideRemote = channel;
      };
      final serverInitiated = server.createDataChannel(
        label: 'server-channel',
        ordered: false,
      );
      expect(serverInitiated.id.isOdd, isTrue);
      await _waitFor(
        () =>
            serverInitiated.isOpen &&
            clientSideRemote != null &&
            clientSideRemote!.isOpen,
        label: 'server-initiated data channel open',
      );
      expect(clientSideRemote!.label, 'server-channel');
      expect(clientSideRemote!.ordered, isFalse);

      // Close one channel via minimal RE-CONFIG reset request/response.
      var localClosed = false;
      var remoteClosed = false;
      clientChannel.onClose = () => localClosed = true;
      serverChannel.onClose = () => remoteClosed = true;
      clientChannel.close();
      await _waitFor(
        () => localClosed && remoteClosed,
        label: 'data channel close handshake',
      );
      expect(clientChannel.state, DataChannelState.closed);
      expect(serverChannel.state, DataChannelState.closed);

      // Association shutdown closes remaining channels.
      var serverInitiatedClosed = false;
      serverInitiated.onClose = () => serverInitiatedClosed = true;
      server.close();
      await _waitFor(
        () =>
            client.state == SctpState.shutdownComplete ||
            client.state == SctpState.closed,
        label: 'SCTP shutdown completes',
      );
      expect(serverInitiatedClosed, isTrue);
      expect(sentClientToServer, isNotEmpty);
      expect(sentServerToClient, isNotEmpty);
    });

    test('PeerConnection data channels over DTLS/ICE loopback', () async {
      final cert1 = _testCert(0xc1, cn: 'dc-pc1');
      final cert2 = _testCert(0xc2, cn: 'dc-pc2');
      final pc1 = PeerConnection(
        config: PeerConnectionConfig(
          controlling: true,
          bindHost: '127.0.0.1',
          mediaKinds: const <String>['audio'],
          localUfrag: 'ufragDcOffer',
          localPassword: 'passwordDcOffer123456',
          localFingerprint: cert1.fingerprintSha256,
          srtpProfiles: const <int>[0x0007, 0x0008, 0x0001],
          tieBreaker: 11,
          sessionId: 4001,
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
          localUfrag: 'ufragDcAnswer',
          localPassword: 'passwordDcAnswer12345',
          localFingerprint: cert2.fingerprintSha256,
          srtpProfiles: const <int>[0x0008, 0x0001],
          tieBreaker: 22,
          sessionId: 4002,
          checkInterval: const Duration(milliseconds: 25),
          rto: const Duration(milliseconds: 120),
          maxRetries: 5,
        ),
      );
      DtlsHandshakeEngine? clientEngine;
      DtlsHandshakeEngine? serverEngine;
      DataChannel? remoteChannel;
      final remoteMessages = <Object>[];
      final clientMessages = <Object>[];
      try {
        pc2.onDataChannel = (channel) {
          remoteChannel = channel;
          remoteMessages.clear();
          channel.onMessage = remoteMessages.add;
        };
        final offer = await pc1.createOffer();
        await pc1.setLocalDescription(offer);
        final answer = await pc2.createAnswer(offer);
        await pc2.setLocalDescription(answer);
        await pc1.setRemoteDescription(answer);
        expect(answer.srtpProfiles, <int>[0x0008]);
        expect(pc1.remoteSrtpProfiles, <int>[0x0008]);
        expect(offer.srtpProfiles.first, 0x0007);

        await _waitFor(
          () =>
              pc1.connectionState == PeerConnectionState.connected &&
              pc2.connectionState == PeerConnectionState.connected,
          label: 'PeerConnections ICE connected',
        );

        // Created before DTLS attaches: queued until SCTP is established.
        final localChannel = pc1.createDataChannel(
          'data-channel',
          protocol: 'demo',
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
          config: _fastConfig,
        );
        await pc1.attachDtlsProvider(clientEngine);
        await pc2.attachDtlsProvider(serverEngine);
        await Future.wait(<Future<void>>[
          clientEngine.completed,
          serverEngine.completed,
        ]).timeout(const Duration(seconds: 6));
        await _waitFor(
          () =>
              localChannel.isOpen &&
              remoteChannel != null &&
              remoteChannel!.isOpen,
          label: 'DTLS/SCTP data channel open over PeerConnection',
        );
        localChannel.onMessage = clientMessages.add;
        expect(remoteChannel!.label, 'data-channel');
        expect(remoteChannel!.protocol, 'demo');

        localChannel.send('hello over DTLS/SCTP');
        await _waitFor(() => remoteMessages.length == 1,
            label: 'PeerConnection data channel string');
        expect(remoteMessages.single, 'hello over DTLS/SCTP');

        final large = Uint8List.fromList(
          List<int>.generate(4096, (i) => (i * 17 + 3) & 0xff),
        );
        localChannel.sendBytes(large);
        await _waitFor(() => remoteMessages.length == 2,
            label: 'PeerConnection data channel large binary');
        expect(remoteMessages[1], orderedEquals(large));

        remoteChannel!.send(utf8.encode('reply-bytes'));
        await _waitFor(() => clientMessages.length == 1,
            label: 'PeerConnection data channel reply');
        expect(
            clientMessages.single, orderedEquals(utf8.encode('reply-bytes')));

        // DTLS-SRTP exporter still produces matching GCM key lengths.
        final material = await pc1.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          56,
        );
        final material2 = await pc2.exportKeyingMaterial(
          dtlsSrtpExporterLabel,
          const <int>[],
          56,
        );
        expect(material, material2);
        final srtpClient = await pc1.createSrtpSession(
          role: DtlsRole.client,
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        final srtpServer = await pc2.createSrtpSession(
          role: DtlsRole.server,
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        expect(srtpClient.masterKey.length, 16);
        expect(srtpClient.masterSalt.length, 12);
        expect(srtpServer.masterSalt.length, 12);
        final media = _rtpPacket(
          seq: 1,
          ssrc: 0x44556677,
          payload: utf8.encode('srtp-over-pc'),
        );
        final sender = await pc1.createSrtpSession(
          role: DtlsRole.client,
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        final receiver = await pc2.createSrtpSession(
          role: DtlsRole.client,
          profile: SrtpProtectionProfile.aeadAes128Gcm,
        );
        expect(receiver.unprotectRtp(sender.protectRtp(media)), media);

        var localClosed = false;
        var remoteClosed = false;
        localChannel.onClose = () => localClosed = true;
        remoteChannel!.onClose = () => remoteClosed = true;
        localChannel.close();
        await _waitFor(() => localClosed && remoteClosed,
            label: 'PeerConnection data channel close');
      } finally {
        await clientEngine?.close();
        await serverEngine?.close();
        await pc1.close();
        await pc2.close();
      }
    });
  });
}

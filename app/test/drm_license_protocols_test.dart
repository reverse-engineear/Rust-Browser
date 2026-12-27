import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/cenc_crypto.dart';
import 'package:rust_browser/drm/fairplay.dart';
import 'package:rust_browser/drm/fairplay_binary.dart';
import 'package:rust_browser/drm/license_protocols.dart';
import 'package:rust_browser/drm/playready.dart' show playReadySystemId;
import 'package:rust_browser/drm/playready_soap.dart';

Uint8List _u32(int v) =>
    Uint8List.fromList((ByteData(4)..setUint32(0, v)).buffer.asUint8List());

Uint8List _psshBox(String systemId, Uint8List initData,
    {int version = 0, List<Uint8List> keyIds = const []}) {
  final uuid = hexToBytes(systemId.replaceAll('-', ''));
  final body = BytesBuilder(copy: false);
  body.add(<int>[version, 0, 0, 0]);
  body.add(uuid);
  if (version > 0) {
    body.add(_u32(keyIds.length));
    for (final kid in keyIds) {
      body.add(kid);
    }
  }
  body.add(_u32(initData.length));
  body.add(initData);
  final payload = body.takeBytes();
  final out = Uint8List(8 + payload.length);
  ByteData.sublistView(out).setUint32(0, out.length);
  out.setAll(4, 'pssh'.codeUnits);
  out.setAll(8, payload);
  return out;
}

class _FakeTransport implements LicenseHttpTransport {
  final Future<LicenseHttpResponse> Function(LicenseHttpRequest request) handler;
  final List<LicenseHttpRequest> requests = [];

  _FakeTransport(this.handler);

  @override
  Future<LicenseHttpResponse> send(LicenseHttpRequest request) {
    requests.add(request);
    return handler(request);
  }
}

void main() {
  final kidBytes = Uint8List.fromList(List<int>.generate(16, (i) => 0x10 + i));
  final kidHex = bytesToHex(kidBytes);
  final keyBytes = Uint8List.fromList(List<int>.generate(16, (i) => 0xa0 + i));
  final keyHex = bytesToHex(keyBytes);

  group('FairPlay binary codec', () {
    test('skd:// content id parsing and URI roundtrip', () {
      final id = parseFairPlayContentIdentifier(
          'skd://itunes.apple.com/show/episode%201?kid=${kidHex.toUpperCase()}');
      expect(id.assetId, 'itunes.apple.com/show/episode 1');
      expect(id.contentId, 'itunes.apple.com/show/episode 1');
      expect(id.keyId, kidHex);
      expect(id.uri, startsWith('skd://'));
      expect(parseFairPlayContentIdentifier(id.uri).contentId, id.contentId);
      expect(id.assetIdBytes, utf8.encode(id.contentId));
      expect(
          () => parseFairPlayContentIdentifier('skd://'), throwsFormatException);
      expect(parseSkdUri('skd://asset-1').assetId, 'asset-1');
    });

    test('TLLV encode/parse roundtrip and strict bounds checks', () {
      final stream = encodeFairPlayTllvStream([
        (tag: fpTagAssetId, value: utf8.encode('asset-42')),
        (tag: fpTagAntiReplaySeed, value: List<int>.filled(16, 0x5a)),
      ]);
      final blocks = parseFairPlayTllvStream(stream);
      expect(blocks.length, 2);
      expect(blocks[0].tag, fpTagAssetId);
      expect(decodeFairPlayAssetId(blocks[0].value), 'asset-42');
      expect(blocks[1].value, List<int>.filled(16, 0x5a));
      expect(blocks[0].blockLength % 16, 0);

      // Truncated header.
      expect(
          () => parseFairPlayTllvStream(
              Uint8List.fromList(stream.sublist(0, 8))),
          throwsA(isA<LicenseProtocolException>()));
      // Truncated value/block.
      expect(
          () => parseFairPlayTllvStream(
              Uint8List.fromList(stream.sublist(0, stream.length - 4))),
          throwsA(isA<LicenseProtocolException>()));
      // Value length larger than block length.
      final bad = Uint8List.fromList(stream);
      ByteData.sublistView(bad).setUint32(12, 4096);
      expect(() => parseFairPlayTllvStream(bad),
          throwsA(isA<LicenseProtocolException>()));
      // Non-16-aligned block for CKC slabs.
      final unaligned = encodeFairPlayTllvBlock(0x1234, [1, 2, 3],
          alignTo16: false);
      expect(
          () => parseFairPlayTllvStream(unaligned, requireBlockAlignment: true),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => encodeFairPlayTllvBlock(0x1234, [1, 2],
              forcedBlockLength: 1),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('SPC v1/v2 container parse, decrypt and malformed inputs', () {
      final spck = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final dataIv = Uint8List.fromList(List<int>.filled(16, 0x33));
      final cert = parseFairPlayCertificate(buildSyntheticFairPlayCertificateDer());
      final certHash = fairPlayCertificateHashSha1(cert.bytes);
      final tllv = encodeFairPlayTllvStream([
        (tag: fpTagAssetId, value: encodeFairPlayAssetIdBytes('asset-spc')),
        (tag: fpTagAntiReplaySeed, value: List<int>.filled(16, 0x44)),
        (tag: fpTagTransactionId, value: List<int>.filled(8, 0x55)),
      ]);

      for (final version in [fairPlaySpcVersion1, fairPlaySpcVersion2]) {
        final wrappedLen = version == fairPlaySpcVersion1
            ? fairPlaySpcWrappedKeyV1Length
            : fairPlaySpcWrappedKeyV2Length;
        final spc = buildSyntheticFairPlaySpc(
          spck: spck,
          plaintextTllv: tllv,
          dataIv: dataIv,
          wrappedKey: List<int>.filled(wrappedLen, 0xaa),
          certHash: certHash,
          version: version,
        );
        final parsed = FairPlaySpcContainer.parse(spc);
        expect(parsed.version, version);
        expect(parsed.wrappedKey.length, wrappedLen);
        expect(parsed.matchesCertificateHash(certHash), isTrue);
        expect(parsed.matchesCertificateHash(List<int>.filled(20, 0)), isFalse);
        final plain = parsed.decryptPayload(spck);
        final info = parseFairPlaySpcTllvInfo(parseFairPlayTllvStream(plain));
        expect(info.assetId, 'asset-spc');
        expect(info.antiReplaySeed, List<int>.filled(16, 0x44));
        expect(info.transactionId, List<int>.filled(8, 0x55));
        expect(
            parseFairPlaySpcTllvInfo(parsed.parsePayloadTllvs(spck)).assetId,
            'asset-spc');
      }

      // Synthetic artifact helper.
      final artifact = FairPlaySpcArtifact.synthetic(
        spck: spck,
        dataIv: dataIv,
        wrappedKey: List<int>.filled(256, 0xbb),
        certHash: certHash,
        r1: Uint8List.fromList(List<int>.filled(44, 0x11)),
        antiReplaySeed: Uint8List.fromList(List<int>.filled(16, 0x22)),
        sessionKey: Uint8List.fromList(List<int>.filled(16, 0x33)),
        assetId: 'asset-artifact',
      );
      expect(artifact.hasCkcMaterials, isTrue);
      final parsedArtifactSpc = FairPlaySpcContainer.parse(artifact.spc);
      expect(
          parseFairPlaySpcTllvInfo(parsedArtifactSpc.parsePayloadTllvs(spck))
              .assetId,
          'asset-artifact');

      // Malformed/truncated inputs.
      expect(
          () => FairPlaySpcContainer.parse(
              Uint8List.fromList(List<int>.filled(20, 0))),
          throwsA(isA<LicenseProtocolException>()));
      final unsupported = Uint8List.fromList(
          [...(ByteData(4)..setUint32(0, 99)).buffer.asUint8List(), ...List<int>.filled(400, 0)]);
      expect(() => FairPlaySpcContainer.parse(unsupported),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'fairplay.unsupportedSpcVersion')));
      final good = buildSyntheticFairPlaySpc(
        spck: spck,
        plaintextTllv: tllv,
        dataIv: dataIv,
        wrappedKey: List<int>.filled(256, 0xcc),
        certHash: certHash,
      );
      expect(
          () => FairPlaySpcContainer.parse(
              Uint8List.fromList(good.sublist(0, good.length - 1))),
          throwsA(isA<LicenseProtocolException>()));
      final badPayload = Uint8List.fromList(good);
      ByteData.sublistView(badPayload)
          .setUint32(fairPlaySpcHeaderV2Length - 4, 15);
      expect(() => FairPlaySpcContainer.parse(badPayload),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('CKC synthetic fixture unwraps with session materials and validates R1',
        () {
      final r1 = Uint8List.fromList(List<int>.filled(44, 0x61));
      final antiReplay = Uint8List.fromList(List<int>.generate(16, (i) => i + 5));
      final sessionKey =
          Uint8List.fromList(List<int>.generate(16, (i) => 0x70 + i));
      final ckcIv = Uint8List.fromList(List<int>.generate(16, (i) => i + 9));
      final contentIv = Uint8List.fromList(List<int>.filled(16, 0x99));
      final ckc = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: contentIv,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        ckcIv: ckcIv,
        includeDuration: true,
        leaseDurationSeconds: 3600,
      );
      final msg = FairPlayCkcMessage.parse(ckc);
      expect(msg.version, 1);
      expect(msg.iv, ckcIv);
      expect(msg.payloadLength, msg.payload.length);

      final result = unwrapFairPlayCkc(
        ckc,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        kid: kidHex,
      );
      expect(result.key.kid, kidHex);
      expect(result.key.key, keyHex);
      expect(result.key.type, 'CONTENT');
      expect(result.contentIv, contentIv);
      expect(result.metadata.hasEncryptedCk, isTrue);
      expect(result.metadata.hasExtendedCk, isFalse);
      expect(result.metadata.hasR1, isTrue);
      expect(result.metadata.duration, isNotNull);

      // Wrong R1 changes the wrap key; decryption must fail safely.
      expect(
          () => unwrapFairPlayCkc(
                ckc,
                r1: List<int>.filled(44, 0x62),
                antiReplaySeed: antiReplay,
                sessionKey: sessionKey,
              ),
          throwsA(isA<LicenseProtocolException>()));
      // R1 slab echo mismatch is rejected by anti-replay validation.
      final mismatchedR1 = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: contentIv,
        r1: r1,
        r1Echo: List<int>.filled(44, 0x62),
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        ckcIv: ckcIv,
      );
      expect(
          () => unwrapFairPlayCkc(mismatchedR1,
              r1: r1, antiReplaySeed: antiReplay, sessionKey: sessionKey),
          throwsA(predicate((e) =>
              e is LicenseProtocolException && e.code == 'fairplay.r1Mismatch')));
      // Missing R1 echo fails.
      final noR1 = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: contentIv,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        includeR1Echo: false,
      );
      expect(
          () => unwrapFairPlayCkc(noR1,
              r1: r1, antiReplaySeed: antiReplay, sessionKey: sessionKey),
          throwsA(isA<LicenseProtocolException>()));
      // Wrong anti-replay seed -> garbage slabs / invalid CKC, never a key.
      expect(
          () => unwrapFairPlayCkc(ckc,
              r1: r1,
              antiReplaySeed: List<int>.filled(16, 0),
              sessionKey: sessionKey),
          throwsA(isA<LicenseProtocolException>()));
      // Truncated / invalid outer container.
      expect(
          () => FairPlayCkcMessage.parse(
              Uint8List.fromList(ckc.sublist(0, 10))),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => FairPlayCkcMessage.parse(
              Uint8List.fromList(ckc.sublist(0, ckc.length - 1))),
          throwsA(isA<LicenseProtocolException>()));
      final badVersion = Uint8List.fromList(ckc);
      ByteData.sublistView(badVersion).setUint32(0, 7);
      expect(
          () => FairPlayCkcMessage.parse(badVersion),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'fairplay.unsupportedCkcVersion')));
      // ExtendedCK is detected and reported honestly.
      final extended = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: contentIv,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        ckcIv: ckcIv,
        includeEncryptedCk: false,
        includeR1Echo: true,
        extraSlabs: [
          (tag: fpTagCkcExtendedCk, value: List<int>.filled(72, 0x5a)),
        ],
      );
      expect(
          () => unwrapFairPlayCkc(extended,
              r1: r1, antiReplaySeed: antiReplay, sessionKey: sessionKey),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'fairplay.unsupportedKeyFormat')));
    });

    test('SPCP envelope framing, version and error codes', () {
      final payload = Uint8List.fromList([1, 2, 3, 4]);
      final encoded = FairPlaySpcpMessage.encode(
        type: FairPlaySpcpMessageType.keyRequest,
        requestId: 0x12345678,
        payload: payload,
      );
      expect(FairPlaySpcpMessage.looksLikeSpcp(encoded), isTrue);
      final msg = FairPlaySpcpMessage.parse(encoded);
      expect(msg.version, 1);
      expect(msg.type, FairPlaySpcpMessageType.keyRequest);
      expect(msg.requestId, 0x12345678);
      expect(msg.errorCode, 0);
      expect(msg.payload, payload);
      expect(msg.isError, isFalse);

      final err = FairPlaySpcpMessage.parse(FairPlaySpcpMessage.encodeError(
        errorCode: FairPlaySpcpErrorCode.licenseExpired,
        message: 'expired',
        requestId: 9,
      ));
      expect(err.isError, isTrue);
      expect(err.type, FairPlaySpcpMessageType.error);
      expect(err.errorName, 'licenseExpired');
      expect(utf8.decode(err.payload), 'expired');

      final truncated =
          Uint8List.fromList(encoded.sublist(0, encoded.length - 2));
      expect(() => FairPlaySpcpMessage.parse(truncated),
          throwsA(isA<LicenseProtocolException>()));
      final badVersion = Uint8List.fromList(encoded);
      ByteData.sublistView(badVersion).setUint16(4, 77);
      expect(
          () => FairPlaySpcpMessage.parse(badVersion),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'fairplay.unsupportedSpcpVersion')));
      final badMagic = Uint8List.fromList(encoded);
      badMagic[0] = 0;
      expect(() => FairPlaySpcpMessage.parse(badMagic),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('FairPlayKeyExchange state machine with injected providers/transport',
        () async {
      final certBytes = buildSyntheticFairPlayCertificateDer();
      final spck = Uint8List.fromList(List<int>.generate(16, (i) => i + 3));
      final r1 = Uint8List.fromList(List<int>.filled(44, 0x71));
      final antiReplay =
          Uint8List.fromList(List<int>.generate(16, (i) => i + 0x20));
      final sessionKey =
          Uint8List.fromList(List<int>.generate(16, (i) => i + 0x80));
      final contentIv = Uint8List.fromList(List<int>.filled(16, 0x77));
      final artifact = FairPlaySpcArtifact.synthetic(
        spck: spck,
        dataIv: List<int>.filled(16, 0x12),
        wrappedKey: List<int>.filled(256, 0x34),
        certHash: fairPlayCertificateHashSha1(certBytes),
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        assetId: 'asset-state',
      );
      final ckc = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: contentIv,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
      );
      final spcpResponse = FairPlaySpcpMessage.encode(
        type: FairPlaySpcpMessageType.licenseResponse,
        requestId: 42,
        payload: ckc,
      );
      final states = <FairPlayKeyExchangeState>[];
      final request = FairPlayKeyRequest.fromSkdUri(
          'skd://asset-state?kid=$kidHex');
      final exchange = FairPlayKeyExchange(
        keyRequest: request,
        certificateProvider:
            FairPlayCallbackCertificateProvider((_) async => certBytes),
        spcProvider: FairPlayCallbackSpcProvider(
            ({required keyRequest, required certificate}) async {
          expect(certificate.format, 'cms');
          return artifact;
        }),
        licenseTransport: _FairPlayTestTransport((req) async {
          expect(req.assetId, 'asset-state');
          expect(FairPlaySpcContainer.parse(req.spc).version, 2);
          return spcpResponse;
        }),
        onStateChanged: (state, _) => states.add(state),
      );
      final keys = await exchange.exchange();
      expect(keys.single.kid, kidHex);
      expect(keys.single.key, keyHex);
      expect(exchange.state, FairPlayKeyExchangeState.keysReady);
      expect(exchange.history.map((e) => e.state).toList(), [
        FairPlayKeyExchangeState.idle,
        FairPlayKeyExchangeState.certRequest,
        FairPlayKeyExchangeState.keyRequest,
        FairPlayKeyExchangeState.licenseReceived,
        FairPlayKeyExchangeState.keysReady,
      ]);
      expect(states, [
        FairPlayKeyExchangeState.certRequest,
        FairPlayKeyExchangeState.keyRequest,
        FairPlayKeyExchangeState.licenseReceived,
        FairPlayKeyExchangeState.keysReady,
      ]);
      expect(exchange.ckcMessage!.version, 1);
      exchange.reset();
      expect(exchange.state, FairPlayKeyExchangeState.idle);
    });

    test('FairPlayKeyExchange external-key fallback and error paths', () async {
      final certBytes = buildSyntheticFairPlayCertificateDer();
      final spck = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final r1 = Uint8List.fromList(List<int>.filled(44, 0x55));
      final antiReplay = Uint8List.fromList(List<int>.filled(16, 0x66));
      final sessionKey = Uint8List.fromList(List<int>.filled(16, 0x77));
      final spcOnly = FairPlaySpcArtifact.synthetic(
        spck: spck,
        dataIv: List<int>.filled(16, 0x22),
        wrappedKey: List<int>.filled(256, 0x88),
        certHash: fairPlayCertificateHashSha1(certBytes),
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        assetId: 'asset-ext',
      );
      final ckc = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: List<int>.filled(16, 0x99),
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
      );
      final provider = FairPlayExternalKeyProvider.fromText('asset-ext:$keyHex');
      final externalKeys = await FairPlayKeyExchange(
        keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset-ext'),
        certificate: parseFairPlayCertificate(certBytes),
        spcProvider: FairPlayCallbackSpcProvider(
            ({required keyRequest, required certificate}) async =>
                FairPlaySpcArtifact(spc: spcOnly.spc)),
        licenseTransport: _FairPlayTestTransport((_) async => ckc),
        externalKeys: provider,
      ).exchange();
      expect(externalKeys.single.key, keyHex);

      // No session materials and no external keys -> honest sealed-CDM error.
      final noMats = FairPlayKeyExchange(
        keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset-ext'),
        certificate: parseFairPlayCertificate(certBytes),
        spcProvider: FairPlayCallbackSpcProvider(
            ({required keyRequest, required certificate}) async =>
                FairPlaySpcArtifact(spc: spcOnly.spc)),
        licenseTransport: _FairPlayTestTransport((_) async => ckc),
      );
      await expectLater(
        noMats.exchange(),
        throwsA(predicate((e) =>
            e is LicenseProtocolException &&
            e.code == 'fairplay.sealedCdmRequired')),
      );
      expect(noMats.state, FairPlayKeyExchangeState.error);

      // Missing SPC provider (no platform CDM) fails at key-request setup.
      final noCdm = FairPlayKeyExchange(
        keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset-ext'),
        certificate: parseFairPlayCertificate(certBytes),
        licenseTransport: _FairPlayTestTransport((_) async => ckc),
      );
      await expectLater(
        noCdm.exchange(),
        throwsA(predicate((e) =>
            e is LicenseProtocolException &&
            e.code == 'fairplay.sealedCdmRequired')),
      );
      expect(noCdm.history.map((e) => e.state), contains(FairPlayKeyExchangeState.certRequest));
      expect(noCdm.state, FairPlayKeyExchangeState.error);

      // SPCP error response maps to protocol exception.
      final errExchange = FairPlayKeyExchange(
        keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset-ext'),
        certificate: parseFairPlayCertificate(certBytes),
        spcProvider: FairPlayCallbackSpcProvider(
            ({required keyRequest, required certificate}) async => spcOnly),
        licenseTransport: _FairPlayTestTransport((_) async =>
            FairPlaySpcpMessage.encodeError(
                errorCode: FairPlaySpcpErrorCode.assetNotFound,
                message: 'no asset')),
      );
      await expectLater(
        errExchange.exchange(),
        throwsA(predicate((e) =>
            e is LicenseProtocolException &&
            e.code == 'fairplay.assetNotFound')),
      );
      expect(errExchange.state, FairPlayKeyExchangeState.error);

      // Transport timeout maps to fairplay.timeout.
      final timeoutExchange = FairPlayKeyExchange(
        keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset-ext'),
        certificate: parseFairPlayCertificate(certBytes),
        spcProvider: FairPlayCallbackSpcProvider(
            ({required keyRequest, required certificate}) async => spcOnly),
        licenseTransport: _FairPlayTestTransport((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return ckc;
        }),
        timeout: const Duration(milliseconds: 30),
      );
      await expectLater(
        timeoutExchange.exchange(),
        throwsA(predicate((e) =>
            e is LicenseProtocolException && e.code == 'fairplay.timeout')),
      );
    });

    test('FairPlayHttpLicenseTransport posts SPC and decodes JSON CKC', () async {
      final certBytes = buildSyntheticFairPlayCertificateDer();
      final spck = Uint8List.fromList(List<int>.generate(16, (i) => i + 4));
      final r1 = Uint8List.fromList(List<int>.filled(44, 0x41));
      final antiReplay = Uint8List.fromList(List<int>.filled(16, 0x42));
      final sessionKey = Uint8List.fromList(List<int>.filled(16, 0x43));
      final artifact = FairPlaySpcArtifact.synthetic(
        spck: spck,
        dataIv: List<int>.filled(16, 0x44),
        wrappedKey: List<int>.filled(256, 0x45),
        certHash: fairPlayCertificateHashSha1(certBytes),
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        assetId: 'asset-http',
      );
      final ckc = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: List<int>.filled(16, 0x46),
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? capturedBody;
      server.listen((req) async {
        capturedBody = await utf8.decoder.bind(req).join();
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ckc': base64Encode(ckc)}));
        await req.response.close();
      });
      try {
        final exchange = FairPlayKeyExchange(
          keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset-http?kid=$kidHex'),
          certificate: parseFairPlayCertificate(certBytes),
          spcProvider: FairPlayCallbackSpcProvider(
              ({required keyRequest, required certificate}) async => artifact),
          licenseTransport: FairPlayHttpLicenseTransport(
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/fps/key'),
          ),
        );
        final keys = await exchange.exchange();
        expect(keys.single.key, keyHex);
        expect(keys.single.kid, kidHex);
        final sent = jsonDecode(capturedBody!) as Map<String, dynamic>;
        expect(sent['asset_id'], 'asset-http');
        expect(base64Decode(sent['spc'] as String), artifact.spc);
      } finally {
        await server.close(force: true);
      }
    });
  });

  group('PlayReady protocol codecs', () {
    test('WRMHEADER v4.0/v4.1/v4.2/v4.3 XML parse/build with LE GUID KIDs', () {
      // PlayReady GUID byte layout swaps the first three UUID fields.
      expect(playReadyGuidToKidBytes(kidBytesToPlayReadyGuid(kidBytes)), kidBytes);
      final guidB64 = base64Encode(kidBytesToPlayReadyGuid(kidBytes));

      for (final version in const ['4.0.0.0', '4.1.0.0', '4.2.0.0', '4.3.0.0']) {
        final xml = buildPlayReadyWrmHeaderXml(
          version: version,
          keyIds: [kidHex],
          algid: version == '4.3.0.0' ? 'AESCBC' : 'AESCTR',
          laUrl: 'https://lic.test/pr',
          luiUrl: 'https://ui.test/pr',
          dsId: 'AH+03juKbUGbHl1V/QIwRA==',
          checksum: version == '4.0.0.0' ? null : 'xNvWVxoWk04=',
          customAttributes: '<mm:Publisher xmlns:mm="urn:test">x</mm:Publisher>',
        );
        expect(xml, contains('version="$version"'));
        final parsed = parsePlayReadyWrmHeaderXml(xml);
        expect(parsed.version, version);
        expect(parsed.keyIds, [kidHex]);
        expect(parsed.licenseUrl, 'https://lic.test/pr');
        expect(parsed.luiUrl, 'https://ui.test/pr');
        expect(parsed.dsId, 'AH+03juKbUGbHl1V/QIwRA==');
        expect(parsed.customAttributes, contains('Publisher'));
        if (version != '4.0.0.0') {
          expect(parsed.kids.single.algid,
              version == '4.3.0.0' ? 'AESCBC' : 'AESCTR');
        } else {
          expect(parsed.algId, 'AESCTR');
          expect(parsed.keyLen, '16');
        }
        if (version == '4.0.0.0') {
          expect(xml, contains('<KID>$guidB64</KID>'));
        } else {
          expect(xml, contains('VALUE="$guidB64"'));
        }
      }

      // v4.2 multiple KIDs + validate raw LE GUID decode.
      final kid2Bytes = Uint8List.fromList(List<int>.filled(16, 0x7e));
      final kid2Hex = bytesToHex(kid2Bytes);
      final multi = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex, kid2Hex]);
      final parsedMulti = parsePlayReadyWrmHeaderXml(multi);
      expect(parsedMulti.keyIds, [kidHex, kid2Hex]);

      // KIDs inside CUSTOMATTRIBUTES are ignored.
      final withCustom = '<WRMHEADER xmlns="$playReadyHeaderNamespace" version="4.2.0.0"><DATA>'
          '<PROTECTINFO><KIDS><KID ALGID="AESCTR" VALUE="$guidB64"/></KIDS></PROTECTINFO>'
          '<CUSTOMATTRIBUTES><KID VALUE="${base64Encode(kid2Bytes)}"/></CUSTOMATTRIBUTES>'
          '</DATA></WRMHEADER>';
      final parsedCustom = parsePlayReadyWrmHeaderXml(withCustom);
      expect(parsedCustom.keyIds, [kidHex]);

      // Malformed / unsupported headers fail safely.
      expect(() => parsePlayReadyWrmHeaderXml('<DATA/>'),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => parsePlayReadyWrmHeaderXml(
              '<WRMHEADER version="5.0.0.0"><DATA/></WRMHEADER>'),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'playready.unsupportedWrmHeaderVersion')));
      expect(
          () => parsePlayReadyWrmHeaderXml(
              '<WRMHEADER version="4.2.0.0"><DATA><PROTECTINFO><KIDS>'
              '<KID ALGID="AESCTR" VALUE="not-base64"/></KIDS></PROTECTINFO></DATA></WRMHEADER>'),
          throwsA(predicate((e) =>
              e is LicenseProtocolException && e.code == 'playready.invalidKid')));
      expect(() => buildPlayReadyWrmHeaderXml(version: '4.0.0.0', keyIds: [kidHex, kid2Hex]),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('PRO little-endian + big-endian PIFF parse/build and malformed bounds', () {
      final xml = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex], laUrl: 'https://lic.test/wrm');
      final proBytes = buildPlayReadyPro(
          headerXml: xml, licenseServerUrl: 'https://lic.test/record2');
      final pro = parsePlayReadyPro(proBytes);
      expect(pro.bigEndian, isFalse);
      expect(pro.header!.version, '4.2.0.0');
      expect(pro.keyIds, [kidHex]);
      expect(pro.header!.licenseUrl, 'https://lic.test/wrm');
      expect(pro.licenseUrl, 'https://lic.test/record2');
      expect(pro.records.length, 2);
      expect(pro.headerXml, xml);

      // Big-endian PIFF variant.
      final be = buildPlayReadyPro(headerXml: xml, bigEndian: true);
      final parsedBe = parsePlayReadyPro(be);
      expect(parsedBe.bigEndian, isTrue);
      expect(parsedBe.keyIds, [kidHex]);

      // UTF-16LE BOM header record.
      final bomHeader = encodePlayReadyUtf16Le(xml, bom: true);
      final bomPro = Uint8List(6 + 4 + bomHeader.length);
      final bd = ByteData.sublistView(bomPro);
      bd.setUint32(0, bomPro.length, Endian.little);
      bd.setUint16(4, 1, Endian.little);
      bd.setUint16(6, 1, Endian.little);
      bd.setUint16(8, bomHeader.length, Endian.little);
      bomPro.setAll(10, bomHeader);
      expect(parsePlayReadyPro(bomPro).keyIds, [kidHex]);

      // Malformed inputs.
      expect(() => parsePlayReadyPro(Uint8List.fromList([1, 2, 3])),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => parsePlayReadyPro(
              Uint8List.fromList(proBytes.sublist(0, proBytes.length - 4))),
          throwsA(isA<LicenseProtocolException>()));
      final badCount = Uint8List.fromList(proBytes);
      ByteData.sublistView(badCount).setUint16(4, 0xffff, Endian.little);
      expect(() => parsePlayReadyPro(badCount),
          throwsA(isA<LicenseProtocolException>()));
      final badLen = Uint8List.fromList(proBytes);
      ByteData.sublistView(badLen).setUint16(8, 0xffff, Endian.little);
      expect(() => parsePlayReadyPro(badLen),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('PlayReady PSSH v0 PRO + v1 KID parsing', () {
      final xml = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex]);
      final proBytes = buildPlayReadyPro(headerXml: xml);
      final pssh = _psshBox(playReadySystemId, proBytes);
      final parsed = parsePlayReadyPsshBox(pssh);
      expect(parsed.version, 0);
      expect(parsed.systemId, playReadySystemId);
      expect(parsed.pro, isNotNull);
      expect(parsed.keyIds, [kidHex]);

      final v1 = _psshBox(playReadySystemId, Uint8List(0),
          version: 1, keyIds: [kidBytes]);
      final parsedV1 = parsePlayReadyPsshBox(v1);
      expect(parsedV1.version, 1);
      expect(parsedV1.pro, isNull);
      expect(parsedV1.keyIds, [kidHex]);

      // Wrong system id and malformed PSSH fail.
      final widevine = _psshBox('edef8ba9-79d6-4ace-a3c8-27dcd51d21ed', proBytes);
      expect(() => parsePlayReadyPsshBox(widevine),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => parsePlayReadyPsshBox(
              Uint8List.fromList(pssh.sublist(0, pssh.length - 2))),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('PlayReadyKeyMessage + Challenge XML + SOAP request roundtrips', () {
      final xml = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex], laUrl: 'https://lic.test/pr');
      final proBytes = buildPlayReadyPro(headerXml: xml);
      final envelope = buildPlayReadyLicenseRequest(
        pro: parsePlayReadyPro(proBytes),
        customData: 'User=Roland&x=<1>',
        clientTime: 1700000000,
        licenseNonce: base64Encode(List<int>.filled(16, 0x33)),
      );
      expect(envelope.challengeXml, contains('<CustomData>User=Roland&amp;x=&lt;1&gt;</CustomData>'));
      expect(envelope.challengeXml, contains('WRMHEADER'));
      expect(envelope.soapXml,
          contains('http://schemas.microsoft.com/DRM/2007/03/protocols'));
      expect(envelope.headers['SOAPAction'],
          '"$playReadySoapActionAcquireLicense"');
      expect(envelope.headers['Content-Type'], contains('text/xml'));
      expect(envelope.keyMessageXml, contains('<Pro encoding="base64encoded">'));
      expect(envelope.keyMessageXml, contains('<Action>'));

      final challenge = PlayReadyChallengeXml.parse(envelope.challengeXml);
      expect(challenge.version, 1);
      expect(challenge.customData, 'User=Roland&x=<1>');
      expect(challenge.clientTime, 1700000000);
      expect(challenge.clientVersion, playReadyDefaultClientVersion);
      expect(challenge.hasEncryptedData, isFalse);
      expect(parsePlayReadyWrmHeaderXml(challenge.wrmHeaderXml).keyIds, [kidHex]);

      final soapParsed = PlayReadySoapRequest.parse(envelope.soapXml);
      expect(soapParsed.challengeXml, envelope.challengeXml);
      expect(soapParsed.action, playReadySoapActionAcquireLicense);
      expect(soapParsed.httpHeaders['Content-Type'], contains('text/xml'));

      final km = PlayReadyKeyMessage.parse(envelope.keyMessageXml);
      expect(km.type, 'LicenseAcquisition');
      expect(km.version, 1);
      expect(utf8.decode(km.challenge), envelope.soapXml);
      expect(km.pro, proBytes);
      expect(km.action, playReadySoapActionAcquireLicense);
      expect(km.headers['SOAPAction'], '"$playReadySoapActionAcquireLicense"');
      expect(km.headers['Content-Type'], contains('text/xml'));
      expect(km.customData, 'User=Roland&x=<1>');

      // UTF-16LE key message (with and without BOM) from EME/Edge.
      final kmUtf16 = PlayReadyKeyMessage.parseBytes(
          envelope.keyMessage.toUtf16LeBytes(bom: true));
      expect(utf8.decode(kmUtf16.challenge), envelope.soapXml);
      expect(kmUtf16.headers['SOAPAction'],
          '"$playReadySoapActionAcquireLicense"');
      final kmUtf16NoBom = PlayReadyKeyMessage.parseBytes(
          envelope.keyMessage.toUtf16LeBytes());
      expect(kmUtf16NoBom.headers.length, envelope.keyMessage.headers.length);

      // SOAP 1.2 variant carries action in Content-Type.
      final soap12 = buildPlayReadySoapRequest(
          challengeXml: envelope.challengeXml, soap12: true);
      expect(soap12.xml, contains('soap12:Envelope'));
      expect(soap12.httpHeaders['Content-Type'], contains('application/soap+xml'));
      expect(soap12.httpHeaders['Content-Type'], contains('AcquireLicense'));
      expect(PlayReadySoapRequest.parse(soap12.xml).soap12, isTrue);

      // Malformed wrappers fail safely.
      expect(() => PlayReadyKeyMessage.parse('<PlayReadyKeyMessage/>'),
          throwsA(isA<LicenseProtocolException>()));
      expect(() => PlayReadyKeyMessage.parse('<PlayReadyKeyMessage><LicenseAcquisition>'
          '<Challenge encoding="base64encoded">***</Challenge>'
          '</LicenseAcquisition></PlayReadyKeyMessage>'),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => PlayReadyChallengeXml.parse(
              '<Challenge><LA><Version>1</Version></LA></Challenge>'),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => PlayReadySoapRequest.parse('<soap:Envelope/>'),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('PlayReady SOAP response parsing + clear JSON/XML license key extraction',
        () {
      final jsonPayload = Uint8List.fromList(utf8.encode(jsonEncode({
        'keys': [
          {'kid': kidHex, 'key': keyHex, 'type': 'CONTENT'}
        ],
        'expiration': '2030-05-01T12:00:00Z',
        'customData': 'payload-custom',
      })));
      final responseXml = buildPlayReadySoapResponse(
        licenses: [jsonPayload],
        transactionId: 'tx-123',
        customData: 'top-custom',
        licenseNonce: 'nonce-abc',
        responseId: 'rid-456',
        expiration: DateTime.utc(2031, 1, 1),
      );
      final parsed = PlayReadySoapResponse.parse(responseXml);
      expect(parsed.isFault, isFalse);
      expect(parsed.hasError, isFalse);
      expect(parsed.hasLicense, isTrue);
      expect(parsed.licenseBlobs.single, jsonPayload);
      expect(parsed.transactionId, 'tx-123');
      expect(parsed.customData, 'top-custom');
      expect(parsed.licenseNonce, 'nonce-abc');
      expect(parsed.responseId, 'rid-456');
      expect(parsed.expiration, DateTime.utc(2031, 1, 1));

      final jsonResult = parsePlayReadyLicenseBlob(jsonPayload);
      expect(jsonResult.keys.single.kid, kidHex);
      expect(jsonResult.keys.single.key, keyHex);
      expect(jsonResult.keys.single.type, 'CONTENT');
      expect(jsonResult.keyIds, [kidHex]);
      expect(jsonResult.expiration, DateTime.utc(2030, 5, 1, 12));
      expect(jsonResult.customData, 'payload-custom');
      expect(jsonResult.sealedCdm, isFalse);

      final xmlPayload = Uint8List.fromList(utf8.encode(
          '<LicenseKeys><Key KID="$kidHex" KEY="$keyHex" TYPE="CONTENT"/>'
          '<Expiration>2032-02-02T00:00:00Z</Expiration>'
          '<CustomData>xml-custom</CustomData></LicenseKeys>'));
      final xmlResult = parsePlayReadyLicenseBlob(xmlPayload);
      expect(xmlResult.keys.single.kid, kidHex);
      expect(xmlResult.keys.single.key, keyHex);
      expect(xmlResult.expiration, DateTime.utc(2032, 2, 2));
      expect(xmlResult.customData, 'xml-custom');

      // Paired KID/KEY XML variant.
      final paired = Uint8List.fromList(utf8.encode(
          '<License><KID>$kidHex</KID><KEY>$keyHex</KEY></License>'));
      expect(parsePlayReadyLicenseBlob(paired).keys.single.key, keyHex);

      // Sealed XMR blob is detected without pretending to decrypt it.
      final sealedBlob = Uint8List.fromList(<int>[0x58, 0x4d, 0x52, 0x00, 1, 2, 3, 4]);
      expect(playReadyLicenseBlobLooksSealed(sealedBlob), isTrue);
      final sealedResult = parsePlayReadyLicenseBlob(sealedBlob);
      expect(sealedResult.sealedCdm, isTrue);
      expect(sealedResult.keys, isEmpty);
      expect(sealedResult.note, contains('sealed'));

      // Malformed payloads fail safely.
      expect(
          () => parsePlayReadyLicenseBlob(
              Uint8List.fromList(utf8.encode('{not-json'))),
          throwsA(isA<LicenseProtocolException>()));
      expect(
          () => parsePlayReadyLicenseBlob(
              Uint8List.fromList(utf8.encode('{"keys":[{"kid":"bad","key":"$keyHex"}]}'))),
          throwsA(isA<LicenseProtocolException>()));
      expect(() => parsePlayReadyLicenseBlob(Uint8List(0)),
          throwsA(isA<LicenseProtocolException>()));
      expect(() => PlayReadySoapResponse.parse(''),
          throwsA(isA<LicenseProtocolException>()));
      expect(() => PlayReadySoapResponse.parse('<soap:Envelope><soap:Body>'),
          throwsA(isA<LicenseProtocolException>()));
      expect(() => PlayReadySoapResponse.parse('not xml at all'),
          throwsA(isA<LicenseProtocolException>()));
    });

    test('PlayReady SOAP fault/HRESULT error mapping + ACK parsing', () {
      final faultXml = buildPlayReadySoapResponse(
          errorCode: 0x8004C601, errorMessage: 'bad challenge');
      final parsedFault = PlayReadySoapResponse.parse(faultXml);
      expect(parsedFault.isFault, isTrue);
      expect(parsedFault.hasError, isTrue);
      expect(parsedFault.errorCode, 0x8004C601);
      expect(parsedFault.errorCodeName, 'DRM_E_SERVER_INVALID_MESSAGE');
      final ex = parsedFault.toException(httpStatus: 500);
      expect(ex.code, 'playready.invalidMessage');
      expect(ex.numericCode, 0x8004C601);
      expect(ex.httpStatus, 500);
      expect(ex.message, contains('DRM_E_SERVER_INVALID_MESSAGE'));

      final nonFaultError = PlayReadySoapResponse.parse(
          '<AcquireLicenseResponse><Response><ErrorCode>0x8004C605</ErrorCode>'
          '<ErrorMessage>join domain</ErrorMessage></Response></AcquireLicenseResponse>');
      expect(nonFaultError.errorCode, 0x8004C605);
      expect(nonFaultError.toException().code, 'playready.domainRequired');

      final faultStringOnly = PlayReadySoapResponse.parse(
          '<s:Envelope xmlns:s="$playReadySoap11Namespace"><s:Body><s:Fault>'
          '<faultcode>s:Receiver</faultcode>'
          '<faultstring>0x8004C604 service specific denied'
          '</faultstring></s:Fault></s:Body></s:Envelope>');
      expect(faultStringOnly.errorCode, 0x8004C604);
      expect(faultStringOnly.toException().code, 'playready.serviceSpecific');

      final plainFault = PlayReadySoapResponse.parse(
          '<soap:Envelope xmlns:soap="$playReadySoap11Namespace"><soap:Body><soap:Fault>'
          '<faultcode>soap:Server</faultcode><faultstring>denied</faultstring>'
          '</soap:Fault></soap:Body></soap:Envelope>');
      expect(plainFault.isFault, isTrue);
      expect(plainFault.errorCode, isNull);
      expect(plainFault.toException().code, 'playready.soapFault');
      expect(PlayReadyErrorCodes.name(0x8004C600), 'DRM_E_SERVER_INTERNAL_ERROR');
      expect(PlayReadyErrorCodes.isRetryable(0x8004C600), isTrue);
      expect(PlayReadyErrorCodes.isRetryable(0x8004C601), isFalse);
    });

    test('license server / domain URL resolution', () {
      final headerNoLa = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex], dsId: 'domain-id');
      final pro = parsePlayReadyPro(buildPlayReadyPro(
          headerXml: headerNoLa, licenseServerUrl: 'https://la.test/record2'));
      final manifestUri = Uri.parse('https://cdn.test/dash/manifest.mpd');

      final override = PlayReadyLicenseUrlResolver.resolve(
        overrideUrl: 'https://override.test/lic',
        wrmHeaderLicenseUrl: 'https://la.test/wrm',
        pro: pro,
        manifestLicenseUrl: '/manifest-lic',
        manifestUri: manifestUri,
        domainServiceUrl: '/domain',
      );
      expect(override.licenseUrl.toString(), 'https://override.test/lic');
      expect(override.source, 'override');
      expect(override.dsId, 'domain-id');
      expect(override.domainServiceUrl.toString(), 'https://cdn.test/domain');

      final fromRecord = PlayReadyLicenseUrlResolver.resolve(
        pro: pro,
        manifestLicenseUrl: '/manifest-lic',
        manifestUri: manifestUri,
      );
      expect(fromRecord.licenseUrl.toString(), 'https://la.test/record2');
      expect(fromRecord.source, 'proRecord2');

      final wrmHeaderWithLa = parsePlayReadyWrmHeaderXml(buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex], laUrl: 'https://la.test/wrm'));
      final fromWrm = PlayReadyLicenseUrlResolver.resolve(
        wrmHeaderLicenseUrl: wrmHeaderWithLa.licenseUrl,
        pro: pro,
        manifestUri: manifestUri,
      );
      expect(fromWrm.licenseUrl.toString(), 'https://la.test/wrm');
      expect(fromWrm.source, 'wrmheader');

      final relative = PlayReadyLicenseUrlResolver.resolve(
          manifestLicenseUrl: '/lic', manifestUri: manifestUri);
      expect(relative.licenseUrl.toString(), 'https://cdn.test/lic');
      expect(relative.source, 'manifest');

      final none = PlayReadyLicenseUrlResolver.resolve();
      expect(() => none.requireLicenseUrl(),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'playready.missingLicenseUrl')));
      expect(
          () => PlayReadyLicenseUrlResolver.resolve(
              manifestLicenseUrl: '/lic'),
          throwsA(predicate((e) =>
              e is LicenseProtocolException && e.code == 'playready.invalidUrl')));
      expect(
          () => PlayReadyLicenseUrlResolver.resolve(
              overrideUrl: 'ftp://lic.test/x'),
          throwsA(predicate((e) =>
              e is LicenseProtocolException && e.code == 'playready.invalidUrl')));
    });

    test('PlayReadyLicenseClient injected transport + platform challenge', () async {
      final xml = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex]);
      final pro = parsePlayReadyPro(buildPlayReadyPro(headerXml: xml));
      final payload = Uint8List.fromList(utf8.encode(jsonEncode({
        'keys': [
          {'kid': kidHex, 'key': keyHex}
        ],
        'expiration': '2035-01-01T00:00:00Z',
      })));
      final responseXml = buildPlayReadySoapResponse(
        licenses: [payload],
        transactionId: 'injected-tx',
      );
      final transport = _FakeTransport((req) async => LicenseHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'text/xml; charset=utf-8'},
            body: Uint8List.fromList(utf8.encode(responseXml)),
          ));
      final client = PlayReadyLicenseClient(
        licenseUrl: Uri.parse('https://lic.test/acquire'),
        httpTransport: transport,
        soapAction: playReadySoapActionAcquireLicense,
        defaultHeaders: const {'X-Test': '1'},
      );
      final result = await client.acquireLicense(
        pro: pro,
        customData: 'token=abc',
        extraHeaders: const {'X-Extra': '2'},
      );
      expect(result.keys.single.kid, kidHex);
      expect(result.keys.single.key, keyHex);
      expect(result.expiration, DateTime.utc(2035, 1, 1));
      expect(result.transactionId, 'injected-tx');
      expect(transport.requests.length, 1);
      final sent = transport.requests.single;
      expect(sent.method, 'POST');
      expect(sent.uri.toString(), 'https://lic.test/acquire');
      expect(sent.headers['SOAPAction'],
          '"$playReadySoapActionAcquireLicense"');
      expect(sent.headers['Content-Type'], contains('text/xml'));
      expect(sent.headers['X-Test'], '1');
      expect(sent.headers['X-Extra'], '2');
      final sentText = utf8.decode(sent.body);
      expect(sentText, contains('<AcquireLicense'));
      final sentSoap = PlayReadySoapRequest.parse(sentText);
      final sentChallenge = PlayReadyChallengeXml.parse(sentSoap.challengeXml);
      expect(sentChallenge.customData, 'token=abc');
      expect(parsePlayReadyWrmHeaderXml(sentChallenge.wrmHeaderXml).keyIds, [kidHex]);

      // Platform-sealed-CDM style prebuilt PlayReadyKeyMessage (UTF-16LE) is
      // unwrapped to its SOAP challenge and its headers are honoured.
      final envelope = buildPlayReadyLicenseRequest(pro: pro, customData: 'c');
      final platformTransport = _FakeTransport((req) async =>
          LicenseHttpResponse(
              statusCode: 200,
              body: Uint8List.fromList(utf8.encode(responseXml))));
      final platformClient = PlayReadyLicenseClient(
        licenseUrl: Uri.parse('https://lic.test/acquire'),
        httpTransport: platformTransport,
      );
      final kmBytes = PlayReadyKeyMessage(
        challenge: Uint8List.fromList(utf8.encode(envelope.soapXml)),
        action: 'https://custom.test/Action',
        headers: {
          'Content-Type': 'text/xml; charset=utf-8',
          'SOAPAction': '"https://custom.test/Action"',
          'X-Platform': 'sealed',
        },
      ).toUtf16LeBytes(bom: true);
      final platformResult = await platformClient.acquireLicense(
          platformChallenge: kmBytes);
      expect(platformResult.keys.single.key, keyHex);
      final psent = platformTransport.requests.single;
      expect(utf8.decode(psent.body), envelope.soapXml);
      expect(psent.headers['SOAPAction'], '"https://custom.test/Action"');
      expect(psent.headers['X-Platform'], 'sealed');

      // Sealed XMR response: honest error by default, inspectable with
      // requireKeys: false.
      final sealedBlob = Uint8List.fromList([0x58, 0x4d, 0x52, 0x00, 9, 8, 7, 6]);
      final sealedXml = buildPlayReadySoapResponse(licenses: [sealedBlob]);
      final sealedTransport = _FakeTransport((req) async => LicenseHttpResponse(
          statusCode: 200,
          body: Uint8List.fromList(utf8.encode(sealedXml))));
      final sealedClient = PlayReadyLicenseClient(
        licenseUrl: Uri.parse('https://lic.test/acquire'),
        httpTransport: sealedTransport,
      );
      await expectLater(
        sealedClient.acquireLicense(pro: pro),
        throwsA(predicate((e) =>
            e is LicenseProtocolException &&
            e.code == 'playready.sealedCdmRequired')),
      );
      final inspect = await sealedClient.acquireLicense(
          pro: pro, requireKeys: false);
      expect(inspect.sealedCdmDetected, isTrue);
      expect(inspect.keys, isEmpty);
      expect(inspect.licenseBlobs.length, 1);
    });

    test('PlayReadyLicenseClient HTTP local server: success, errors, timeout',
        () async {
      final xml = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0', keyIds: [kidHex], laUrl: 'https://ignored.test/la');
      final pro = parsePlayReadyPro(buildPlayReadyPro(headerXml: xml));
      final payload = Uint8List.fromList(utf8.encode(jsonEncode({
        'keys': [
          {'kid': kidHex, 'key': keyHex}
        ],
        'expiration': '2033-03-03T00:00:00Z',
        'customData': 'from-payload',
      })));
      final okResponse = buildPlayReadySoapResponse(
        licenses: [payload],
        transactionId: 'tx-http-1',
        licenseNonce: 'nonce-http',
        responseId: 'resp-http',
        customData: 'from-soap',
      );

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final captured = <String, Object?>{};
      final subs = server.listen((req) async {
        try {
          final body = await utf8.decoder.bind(req).join();
          if (req.uri.path == '/ok') {
            captured['path'] = req.uri.path;
            captured['soapaction'] = req.headers.value('soapaction');
            captured['content-type'] = req.headers.value('content-type');
            captured['body'] = body;
            req.response.statusCode = 200;
            req.response.headers.set(
                HttpHeaders.contentTypeHeader, 'text/xml; charset=utf-8');
            req.response.write(okResponse);
            await req.response.close();
          } else if (req.uri.path == '/fault') {
            req.response.statusCode = 500;
            req.response.headers.set(
                HttpHeaders.contentTypeHeader, 'text/xml; charset=utf-8');
            req.response.write(buildPlayReadySoapResponse(
                errorCode: 0x8004C600, errorMessage: 'server busted'));
            await req.response.close();
          } else if (req.uri.path == '/forbidden') {
            req.response.statusCode = 403;
            req.response.write('denied');
            await req.response.close();
          } else if (req.uri.path == '/delay') {
            await Future<void>.delayed(const Duration(milliseconds: 700));
            req.response.statusCode = 200;
            req.response.write(okResponse);
            await req.response.close();
          } else {
            req.response.statusCode = 404;
            req.response.write('not found');
            await req.response.close();
          }
        } catch (_) {
          // Client may have timed out/closed the socket first.
        }
      });
      try {
        final base = 'http://127.0.0.1:${server.port}';
        final client = PlayReadyLicenseClient(
          licenseUrl: Uri.parse('$base/ok'),
          timeout: const Duration(seconds: 5),
          defaultHeaders: const {'X-Client': 'dart-test'},
        );
        final result = await client.acquireLicense(
            pro: pro, customData: 'User=test');
        expect(result.keys.single.kid, kidHex);
        expect(result.keys.single.key, keyHex);
        expect(result.keyIds, [kidHex]);
        expect(result.expiration, DateTime.utc(2033, 3, 3));
        expect(result.customData, 'from-soap');
        expect(result.transactionId, 'tx-http-1');
        expect(result.licenseNonce, 'nonce-http');
        expect(result.responseId, 'resp-http');
        expect(result.httpStatus, 200);
        expect(captured['path'], '/ok');
        expect(captured['soapaction'], '"$playReadySoapActionAcquireLicense"');
        expect(captured['content-type'], contains('text/xml'));
        final sent = PlayReadySoapRequest.parse(captured['body'] as String);
        expect(PlayReadyChallengeXml.parse(sent.challengeXml).customData,
            'User=test');

        // SOAP fault / server error on HTTP 500 maps HRESULT.
        final faultClient = PlayReadyLicenseClient(
            licenseUrl: Uri.parse('$base/fault'),
            timeout: const Duration(seconds: 5));
        await expectLater(
          faultClient.acquireLicense(pro: pro),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'playready.serverInternal' &&
              e.numericCode == 0x8004C600 &&
              e.httpStatus == 500 &&
              e.retryable == true)),
        );

        // HTTP 403 without SOAP body maps unauthorized.
        final forbiddenClient = PlayReadyLicenseClient(
            licenseUrl: Uri.parse('$base/forbidden'),
            timeout: const Duration(seconds: 5));
        await expectLater(
          forbiddenClient.acquireLicense(pro: pro),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'playready.unauthorized' &&
              e.httpStatus == 403)),
        );

        // Timeout maps to playready.timeout.
        final slowClient = PlayReadyLicenseClient(
          licenseUrl: Uri.parse('$base/delay'),
          timeout: const Duration(milliseconds: 120),
        );
        await expectLater(
          slowClient.acquireLicense(pro: pro),
          throwsA(predicate((e) =>
              e is LicenseProtocolException && e.code == 'playready.timeout')),
        );

        // 404 maps notFound.
        final missingClient = PlayReadyLicenseClient(
            licenseUrl: Uri.parse('$base/missing'),
            timeout: const Duration(seconds: 5));
        await expectLater(
          missingClient.acquireLicense(pro: pro),
          throwsA(predicate((e) =>
              e is LicenseProtocolException &&
              e.code == 'playready.notFound' &&
              e.httpStatus == 404)),
        );
      } finally {
        await subs.cancel();
        await server.close(force: true);
      }
    });
  });
}

class _FairPlayTestTransport implements FairPlayLicenseTransport {
  final Future<Uint8List> Function(FairPlayKeyExchangeRequest request) callback;
  _FairPlayTestTransport(this.callback);

  @override
  Future<Uint8List> sendKeyRequest(FairPlayKeyExchangeRequest request) =>
      callback(request);
}

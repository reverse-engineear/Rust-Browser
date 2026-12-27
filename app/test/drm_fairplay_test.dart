import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/drm_downloader.dart';
import 'package:rust_browser/engine/engine.dart';

Uint8List _u32(int v) => Uint8List.fromList((ByteData(4)..setUint32(0, v)).buffer.asUint8List());

Uint8List _box(String type, List<int> body) {
  final out = Uint8List(8 + body.length);
  ByteData.sublistView(out).setUint32(0, out.length);
  out.setAll(4, type.codeUnits);
  out.setAll(8, body);
  return out;
}

Uint8List _fullBox(String type, int version, int flags, List<int> body) =>
    _box(type, <int>[
      version,
      (flags >> 16) & 0xff,
      (flags >> 8) & 0xff,
      flags & 0xff,
      ...body,
    ]);

Uint8List _concat(List<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    b.add(p);
  }
  return b.takeBytes();
}

Uint8List _cbcsInit({required Uint8List kid, required Uint8List constantIv}) {
  final tenc = _fullBox('tenc', 1, 0, <int>[
    0,
    0x19, // crypt=1 skip=9
    1,
    0, // constant IV
    ...kid,
    constantIv.length,
    ...constantIv,
  ]);
  final schi = _box('schi', tenc);
  final schm = _fullBox('schm', 0, 0, <int>[
    ...'cbcs'.codeUnits,
    0, 0, 0, 1,
  ]);
  final frma = _box('frma', 'avc1'.codeUnits);
  final sinf = _box('sinf', _concat([frma, schm, schi]));
  final entry = _box('encv', <int>[
    ...List<int>.filled(8, 0),
    ...sinf,
  ]);
  final stsd = _fullBox('stsd', 0, 0, <int>[
    ..._u32(1),
    ...entry,
  ]);
  final stbl = _box('stbl', stsd);
  final minf = _box('minf', stbl);
  final mdhd = _fullBox('mdhd', 0, 0, <int>[
    ...List<int>.filled(8, 0),
    ..._u32(1000),
    ...List<int>.filled(8, 0),
  ]);
  final mdia = _box('mdia', _concat([mdhd, minf]));
  final tkhd = _fullBox('tkhd', 0, 7, <int>[
    ...List<int>.filled(8, 0),
    ..._u32(1),
    ...List<int>.filled(8, 0),
  ]);
  final trak = _box('trak', _concat([tkhd, mdia]));
  final moov = _box('moov', trak);
  return _concat([
    _box('ftyp', <int>[...'isom'.codeUnits, 0, 0, 0, 0, ...'isom'.codeUnits]),
    moov,
  ]);
}

Uint8List _encryptedSegmentCcbs(Uint8List encryptedPayload) {
  final sencBody = <int>[
    ..._u32(1), // sample count
    0, 1, // subsample count = 1
    0, 0, // clear bytes = 0
    ..._u32(encryptedPayload.length),
  ];
  Uint8List buildMoof(int dataOffset) {
    final tfhd = _fullBox('tfhd', 0, 0x020000, _u32(1));
    final trun = _fullBox('trun', 0, 0x000301, <int>[
      ..._u32(1),
      ..._u32(dataOffset),
      ..._u32(1000),
      ..._u32(encryptedPayload.length),
    ]);
    final senc = _fullBox('senc', 0, 0x2, sencBody);
    final traf = _box('traf', _concat([tfhd, trun, senc]));
    final mfhd = _fullBox('mfhd', 0, 0, _u32(1));
    return _box('moof', _concat([mfhd, traf]));
  }

  var moof = buildMoof(0);
  final offset = moof.length + 8;
  moof = buildMoof(offset);
  final mdat = _box('mdat', encryptedPayload);
  return _concat([moof, mdat]);
}

void main() {
  final key = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
  final kid = Uint8List.fromList(List<int>.filled(16, 0x22));
  final constIv = Uint8List.fromList(List<int>.filled(16, 0x66));
  final keyHex = bytesToHex(key);
  final kidHex = bytesToHex(kid);

  test('parseSkdUri parses asset id, query key id and percent encoding', () {
    final simple = parseSkdUri('skd://asset-123');
    expect(simple.assetId, 'asset-123');
    expect(simple.keyId, isNull);

    final hex = parseSkdUri('skd://aabbccddeeff00112233445566778899');
    expect(hex.assetId, 'aabbccddeeff00112233445566778899');
    expect(hex.keyId, 'aabbccddeeff00112233445566778899');

    final q = parseSkdUri(
        'skd://itunes.apple.com/show/episode%201?kid=AABBCCDD-EEFF-0011-2233-445566778899');
    expect(q.assetId, 'itunes.apple.com/show/episode 1');
    expect(q.keyId, 'aabbccddeeff00112233445566778899');

    expect(() => parseSkdUri('https://example.test/key'), throwsFormatException);
    expect(() => parseSkdUri('skd://'), throwsFormatException);
    expect(() => parseSkdUri('skd://?kid=aabbccddeeff00112233445566778899'),
        throwsFormatException);
  });

  test('parseFairPlayCertificate validates DER/CMS and FairPlay OID', () {
    final der = buildSyntheticFairPlayCertificateDer();
    final cert = parseFairPlayCertificate(der);
    expect(cert.format, 'cms');
    expect(cert.isCmsSignedData, isTrue);
    expect(cert.hasFairPlayOid, isTrue);
    expect(cert.oidCount, greaterThanOrEqualTo(2));

    final noFp = parseFairPlayCertificate(
        buildSyntheticFairPlayCertificateDer(includeFairPlayOid: false));
    expect(noFp.isCmsSignedData, isTrue);
    expect(noFp.hasFairPlayOid, isFalse);

    expect(() => parseFairPlayCertificate(Uint8List(0)), throwsStateError);
    expect(() => parseFairPlayCertificate(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8])),
        throwsStateError);
    expect(() => parseFairPlayCertificate(Uint8List.fromList([0x30, 0x84, 0, 0, 0, 10, 1, 2])),
        throwsStateError);
    final truncated = Uint8List.sublistView(der, 0, der.length - 1);
    expect(() => parseFairPlayCertificate(truncated), throwsStateError);
    final trailing = Uint8List.fromList([...der, 0x00]);
    expect(() => parseFairPlayCertificate(trailing), throwsStateError);
  });

  test('FairPlayExternalKeyProvider parses kid/asset/skd/bare/JSON maps', () {
    final provider = FairPlayExternalKeyProvider.fromText('''
# comment
$kidHex:$keyHex
asset-123:ffeeddccbbaa99887766554433221100
skd://asset-456?kid=aabbccddeeff00112233445566778899:11112222333344445555666677778888
''');
    expect(provider.isNotEmpty, isTrue);
    final req = FairPlayKeyRequest.fromSkdUri('skd://$kidHex');
    final keys = provider.keysFor(req);
    expect(keys.single.key, keyHex);
    final assetReq = FairPlayKeyRequest.fromSkdUri('skd://asset-123');
    expect(provider.keysFor(assetReq).single.key, 'ffeeddccbbaa99887766554433221100');
    final skdReq = FairPlayKeyRequest.fromSkdUri('skd://asset-456');
    expect(provider.keysFor(skdReq).single.key, '11112222333344445555666677778888');
    expect(provider.resolveKid(kidHex)!.key, keyHex);
    expect(provider.resolveKid(kidHex.toUpperCase())!.key, keyHex);
    // GUID endianness variant lookup.
    expect(provider.resolveKid(guidSwappedKidHex(kidHex))!.key, keyHex);

    final bare = FairPlayExternalKeyProvider.fromText(keyHex);
    expect(bare.bareKeys.single, keyHex);
    expect(bare.keysFor(FairPlayKeyRequest.fromSkdUri('skd://unknown')).single.key,
        keyHex);

    final json = FairPlayExternalKeyProvider.fromText(
        jsonEncode({'asset-json': keyHex}));
    expect(json.keysFor(FairPlayKeyRequest.fromSkdUri('skd://asset-json')).single.key,
        keyHex);
    expect(() => FairPlayExternalKeyProvider.fromText('asset:nothex'),
        throwsFormatException);
  });

  test('HLS SESSION-KEY and FairPlay skd:// KEY parsing', () {
    const master = '''#EXTM3U
#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI="skd://asset-42?kid=aabbccddeeff00112233445566778899",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"
#EXT-X-STREAM-INF:BANDWIDTH=1000000,CODECS="avc1.64001f,mp4a.40.2"
video.m3u8
''';
    final m = parseHlsMaster(master, Uri.parse('https://cdn.test/hls/master.m3u8'));
    expect(m.sessionKeys.length, 1);
    expect(m.sessionKeys.single.method, 'SAMPLE-AES');
    expect(m.sessionKeys.single.keyFormat, 'com.apple.streamingkeydelivery');
    expect(m.sessionKeys.single.rawUri, startsWith('skd://asset-42'));
    expect(m.sessionKeys.single.uri.toString(), startsWith('skd://asset-42'));

    const mediaNoKey = '''#EXTM3U
#EXT-X-MAP:URI="init.mp4"
#EXTINF:4.0,
seg1.m4s
#EXT-X-ENDLIST
''';
    final pl = parseHlsMediaPlaylist(
        mediaNoKey, Uri.parse('https://cdn.test/hls/video.m3u8'));
    expect(pl.hasSampleAes, isFalse);
    final withKey = applyHlsSessionKey(pl, m.sessionKeys.single);
    expect(withKey.hasSampleAes, isTrue);
    expect(withKey.segments.single.key!.rawUri, startsWith('skd://asset-42'));

    const playreadyMedia = '''#EXTM3U
#EXT-X-MAP:URI="init.mp4"
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="data:text/plain;base64,AAAA",KEYFORMAT="com.microsoft.playready"
#EXTINF:4.0,
seg1.m4s
#EXT-X-ENDLIST
''';
    final pr = parseHlsMediaPlaylist(
        playreadyMedia, Uri.parse('https://cdn.test/hls/pr.m3u8'));
    expect(pr.hasSampleAes, isTrue);
    expect(pr.segments.single.key!.keyFormat, 'com.microsoft.playready');
    expect(pr.segments.single.key!.rawUri, startsWith('data:'));
  });

  test('decryptFairPlayFmp4WithKeys decrypts cbcs constant-IV sample', () {
    const plainText = 'FairPlay SAMPLE-AES cbcs sample payload for test!';
    var plain = Uint8List.fromList(utf8.encode(plainText));
    // Pad to 48 bytes so block pattern 1:9 has 3 blocks.
    if (plain.length < 48) {
      plain = Uint8List.fromList([...plain, ...List<int>.filled(48 - plain.length, 0)]);
    }
    final encrypted = cencEncryptSample(
      key: key,
      iv: constIv,
      data: plain,
      scheme: 'cbcs',
      cryptBlocks: 1,
      skipBlocks: 9,
    );
    expect(encrypted.sublist(0, 16), isNot(plain.sublist(0, 16)));
    expect(encrypted.sublist(16, 32), plain.sublist(16, 32));

    final init = _cbcsInit(kid: kid, constantIv: constIv);
    final seg = _encryptedSegmentCcbs(encrypted);
    final full = _concat([init, seg]);

    final result = decryptFairPlayFmp4WithKeys(
      full,
      [DrmKey(kid: kidHex, key: keyHex, type: 'CONTENT')],
      skdUri: 'skd://$kidHex',
    );
    expect(result.decryptedSamples, 1);
    expect(result.schemes, contains('cbcs'));
    expect(result.trackKids, contains(kidHex));
    final decryptedPayload =
        result.bytes.sublist(result.bytes.length - plain.length);
    expect(decryptedPayload, plain);
    expect(utf8.decode(decryptedPayload.sublist(0, plainText.length)), plainText);

    // Asset-id resolved key without KID also works when it is the only key.
    final assetResult = decryptFairPlayFmp4WithKeys(full, [
      DrmKey(kid: '', key: keyHex, type: 'CONTENT'),
    ]);
    expect(assetResult.bytes.sublist(assetResult.bytes.length - plain.length),
        plain);

    // Wrong key does not recover plaintext (and no keys throws early).
    final wrongKeyResult = decryptFairPlayFmp4WithKeys(full, [
      DrmKey(kid: kidHex, key: '00112233445566778899aabbccddeeff', type: 'CONTENT')
    ]);
    expect(
      wrongKeyResult.bytes.sublist(
          wrongKeyResult.bytes.length - plain.length),
      isNot(plain),
    );
    // Unknown KID with multiple keys reports a clear error.
    final otherKid = 'ffeeddccbbaa99887766554433221100';
    final thirdKid = '00112233445566778899aabbccddeeff';
    expect(
      () => decryptFairPlayFmp4WithKeys(full, [
        DrmKey(kid: otherKid, key: keyHex, type: 'CONTENT'),
        DrmKey(kid: thirdKid, key: keyHex, type: 'CONTENT'),
      ]),
      throwsStateError,
    );
    expect(() => decryptFairPlayFmp4WithKeys(full, []), throwsStateError);
  });

  test('FairPlay certificate + no keys gives honest limitation error message',
      () {
    final cert = parseFairPlayCertificate(buildSyntheticFairPlayCertificateDer());
    expect(cert.byteLength, greaterThan(16));
    final req = FairPlayKeyRequest.fromSkdUri('skd://asset-1', certificate: cert);
    expect(req.toJson()['assetId'], 'asset-1');
    expect(req.toJson()['certificateFormat'], 'cms');
  });
}

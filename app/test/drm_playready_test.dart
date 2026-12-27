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

Uint8List _psshBox(String systemUuid, Uint8List initData) {
  final sys = Uint8List.fromList(
      hexToBytes(systemUuid.replaceAll('-', '')));
  final body = _concat([
    <int>[0, 0, 0, 0], // version/flags
    sys,
    _u32(initData.length),
    initData,
  ]);
  return _box('pssh', body);
}

Uint8List _cencInit({required Uint8List kid}) {
  final tenc = _fullBox('tenc', 1, 0, <int>[
    0,
    0, // pattern none (cenc)
    1,
    16, // per-sample IV size
    ...kid,
  ]);
  final schi = _box('schi', tenc);
  final schm = _fullBox('schm', 0, 0, <int>[
    ...'cenc'.codeUnits,
    0, 0, 0, 1,
  ]);
  final frma = _box('frma', 'mp4a'.codeUnits);
  final sinf = _box('sinf', _concat([frma, schm, schi]));
  final entry = _box('enca', <int>[
    ...List<int>.filled(8, 0),
    ...sinf,
  ]);
  final stsd = _fullBox('stsd', 0, 0, <int>[..._u32(1), ...entry]);
  final stbl = _box('stbl', stsd);
  final minf = _box('minf', stbl);
  final mdhd = _fullBox('mdhd', 0, 0, <int>[
    ...List<int>.filled(8, 0),
    ..._u32(48000),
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

Uint8List _cencSegment(Uint8List encryptedPayload, Uint8List iv) {
  final sencBody = <int>[
    ..._u32(1),
    ...iv,
  ];
  Uint8List buildMoof(int dataOffset) {
    final tfhd = _fullBox('tfhd', 0, 0x020000, _u32(1));
    final trun = _fullBox('trun', 0, 0x000301, <int>[
      ..._u32(1),
      ..._u32(dataOffset),
      ..._u32(1024),
      ..._u32(encryptedPayload.length),
    ]);
    final senc = _fullBox('senc', 0, 0, sencBody);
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
  final kidBytes = Uint8List.fromList(List<int>.generate(16, (i) => 0x10 + i));
  final kidHex = bytesToHex(kidBytes);
  final kidB64 = base64Encode(kidBytes);
  final keyBytes = Uint8List.fromList(List<int>.filled(16, 0x5a));
  final keyHex = bytesToHex(keyBytes);

  test('parsePlayReadyObject parses PRO records and UTF-16LE WRMHEADER KIDs',
      () {
    final xml =
        '<WRMHEADER xmlns="http://schemas.microsoft.com/DRM/2007/03/PlayReadyHeader" version="4.3.0.0">'
        '<DATA><PROTECTINFO><KID>$kidB64</KID></PROTECTINFO>'
        '<LA_URL>https://lic.test/playready</LA_URL></DATA></WRMHEADER>';
    final proBytes = buildPlayReadyObject(
        xml: xml, licenseUrl: 'https://lic.test/record2');
    final pro = parsePlayReadyObject(proBytes);
    expect(pro.keyIds, [kidHex]);
    expect(pro.records.length, 2);
    expect(pro.records.first.type, 1);
    expect(pro.licenseUrl, 'https://lic.test/playready');

    // Hex GUID form in header.
    final dashed =
        '${kidHex.substring(0, 8)}-${kidHex.substring(8, 12)}-${kidHex.substring(12, 16)}-${kidHex.substring(16, 20)}-${kidHex.substring(20)}';
    final pro2 = parsePlayReadyObject(buildPlayReadyObject(
        xml: '<WRMHEADER><DATA><KID>{${dashed.toUpperCase()}}</KID></DATA></WRMHEADER>'));
    expect(pro2.keyIds, [kidHex]);

    expect(() => parsePlayReadyObject(Uint8List.fromList([1, 2])),
        throwsStateError);
    expect(() => parsePlayReadyObject(Uint8List.fromList([0xff, 0xff, 0, 0, 1, 0])),
        throwsStateError);
  });

  test('PSSH box PlayReady ObjectID + PRO key id extraction', () {
    final xml =
        '<WRMHEADER><DATA><PROTECTINFO><KID>$kidB64</KID></PROTECTINFO></DATA></WRMHEADER>';
    final proBytes = buildPlayReadyObject(xml: xml);
    final boxBytes = _psshBox(playReadySystemId, proBytes);
    final box = parsePsshBox(boxBytes);
    expect(box.isPlayReady, isTrue);
    expect(box.isWidevine, isFalse);
    expect(box.systemName, 'PlayReady');
    expect(box.systemId, playReadySystemId);
    expect(box.keyIds, [kidHex]);
    expect(box.initData, proBytes);

    final boxes = extractPsshBoxesFromBytes(
        Uint8List.fromList([..._box('free', [1, 2, 3]), ...boxBytes]));
    expect(boxes.length, 1);
    expect(boxes.single.keyIds, [kidHex]);
  });

  test('DASH PlayReady ContentProtection (mspr:pro + cenc:pssh) parsing', () {
    final xml =
        '<WRMHEADER><DATA><PROTECTINFO><KID>$kidB64</KID></PROTECTINFO></DATA></WRMHEADER>';
    final proBytes = buildPlayReadyObject(
        xml: xml, licenseUrl: 'https://lic.test/playready');
    final proB64 = base64Encode(proBytes);
    final psshB64 = base64Encode(_psshBox(playReadySystemId, proBytes));
    final mpd = '''<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" xmlns:cenc="urn:mpeg:cenc:2013" xmlns:mspr="urn:microsoft:playready">
  <Period>
    <AdaptationSet mimeType="video/mp4">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="$kidHex"/>
      <ContentProtection schemeIdUri="urn:uuid:$playReadySystemId" value="MSPR 2.0">
        <cenc:pssh>$psshB64</cenc:pssh>
        <mspr:pro>$proB64</mspr:pro>
      </ContentProtection>
      <Representation id="v" bandwidth="1000" codecs="avc1.64001f"/>
    </AdaptationSet>
  </Period>
</MPD>''';
    final info = parsePlayReadyFromMpd(mpd);
    expect(info.present, isTrue);
    expect(info.keyIds, contains(kidHex));
    expect(info.objects, isNotEmpty);
    expect(info.psshBoxes.single.isPlayReady, isTrue);
    expect(info.pro, proBytes);
    expect(info.licenseUrl, 'https://lic.test/playready');

    // Widevine-only MPD does not report PlayReady.
    final wvMpd =
        '<MPD><ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/></MPD>';
    expect(parsePlayReadyFromMpd(wvMpd).present, isFalse);
  });

  test('HLS PlayReady KEY URI parsing + external key resolution errors', () {
    final xml =
        '<WRMHEADER><DATA><PROTECTINFO><KID>$kidB64</KID></PROTECTINFO></DATA></WRMHEADER>';
    final proBytes = buildPlayReadyObject(xml: xml);
    final uri = 'data:text/plain;base64,${base64Encode(proBytes)}';
    final info = parsePlayReadyKeyUri(uri);
    expect(info.isLicenseServer, isFalse);
    expect(info.keyIds, [kidHex]);
    expect(info.objects.single.keyIds, [kidHex]);

    final server = parsePlayReadyKeyUri('https://lic.test/playready');
    expect(server.isLicenseServer, isTrue);
    expect(server.keyIds, isEmpty);

    final emptyProvider = FairPlayExternalKeyProvider.empty();
    expect(
      () => resolvePlayReadyExternalKeys(emptyProvider,
          keyIds: [kidHex], playlistLabel: 'HLS'),
      throwsA(predicate((e) =>
          e.toString().contains('not supported') &&
          e.toString().contains(kidHex))),
    );

    final provider =
        FairPlayExternalKeyProvider.fromText('$kidHex:$keyHex');
    final resolved = resolvePlayReadyExternalKeys(provider, keyIds: [kidHex]);
    expect(resolved.single.kid, kidHex);
    expect(resolved.single.key, keyHex);
  });

  test('PlayReady encrypted fMP4 CENC decrypts with external keys', () {
    const plainText = 'PlayReady CENC sample payload';
    final plain = Uint8List.fromList(utf8.encode(plainText));
    final iv = Uint8List.fromList(List<int>.generate(16, (i) => 0x30 + i));
    final encrypted = cencEncryptSample(
      key: keyBytes,
      iv: iv,
      data: plain,
      scheme: 'cenc',
    );
    expect(encrypted, isNot(plain));
    final full = _concat([
      _cencInit(kid: kidBytes),
      _cencSegment(encrypted, iv),
    ]);
    final provider =
        FairPlayExternalKeyProvider.fromText('$kidHex:$keyHex');
    final keys = resolvePlayReadyExternalKeys(provider, keyIds: [kidHex])
        .map((e) => DrmKey(kid: e.kid, key: e.key, type: 'CONTENT'))
        .toList();
    final result = decryptCencFmp4WithKeys(full, keys);
    expect(result.decryptedSamples, 1);
    expect(result.schemes, contains('cenc'));
    final payload = result.bytes.sublist(result.bytes.length - plain.length);
    expect(payload, plain);
    expect(utf8.decode(payload), plainText);

    // Wrong key yields clear error / wrong plaintext; empty keys throws early.
    expect(() => decryptCencFmp4WithKeys(full, const []), throwsStateError);
  });
}

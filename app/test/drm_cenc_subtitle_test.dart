import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/drm_downloader.dart';
import 'package:rust_browser/engine/engine.dart';

List<int> _u32(int v) => (ByteData(4)..setUint32(0, v)).buffer.asUint8List();

List<int> _u16(int v) => (ByteData(2)..setUint16(0, v)).buffer.asUint8List();

Uint8List _box(String type, List<int> body) {
  final out = Uint8List(8 + body.length);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, out.length);
  out.setAll(4, type.codeUnits);
  out.setAll(8, body);
  return out;
}

Uint8List _fullBox(String type, int version, int flags, List<int> body) {
  return _box(type, <int>[
    version,
    (flags >> 16) & 0xff,
    (flags >> 8) & 0xff,
    flags & 0xff,
    ...body,
  ]);
}

Uint8List _concat(List<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    b.add(p);
  }
  return b.takeBytes();
}

Uint8List _tenc({
  required String scheme,
  required int pattern,
  required int isProtected,
  required int ivSize,
  required Uint8List kid,
  Uint8List? constantIv,
}) {
  final body = <int>[0, pattern, isProtected, ivSize, ...kid];
  if (constantIv != null) {
    body.add(constantIv.length);
    body.addAll(constantIv);
  }
  final tenc = _fullBox('tenc', 1, 0, body);
  final schi = _box('schi', tenc);
  final schm = _fullBox('schm', 0, 0, [...scheme.codeUnits, 0, 0, 0, 1]);
  final frma = _box('frma', scheme == 'cbcs' ? 'wvtt'.codeUnits : 'wvtt'.codeUnits);
  return _box('sinf', _concat([frma, schm, schi]));
}

Uint8List _initBox({
  required String kind,
  required Uint8List tencOrSinf,
  int trackId = 1,
  int timescale = 1000,
}) {
  final tkhd = _fullBox('tkhd', 0, 7, [
    ...List<int>.filled(8, 0),
    ..._u32(trackId),
    ...List<int>.filled(8, 0),
  ]);
  final mdhd = _fullBox('mdhd', 0, 0, [
    ...List<int>.filled(8, 0),
    ..._u32(timescale),
    ...List<int>.filled(8, 0),
  ]);
  final entryBody = <int>[
    ...List<int>.filled(8, 0),
    if (kind == 'stpp') ...utf8.encode('http://www.w3.org/ns/ttml\u0000\u0000\u0000'),
    ...tencOrSinf,
  ];
  if (kind == 'wvtt') {
    entryBody.addAll(_box('vttC', utf8.encode('WEBVTT')));
  }
  final stsd = _fullBox('stsd', 0, 0, [..._u32(1), ..._box(kind, entryBody)]);
  final stbl = _box('stbl', stsd);
  final minf = _box('minf', stbl);
  final mdia = _box('mdia', _concat([mdhd, minf]));
  final trak = _box('trak', _concat([tkhd, mdia]));
  return _concat([_box('ftyp', [...'mp41'.codeUnits, 0, 0, 0, 0, ...'isom'.codeUnits]), _box('moov', trak)]);
}

Uint8List _segment({
  int trackId = 1,
  int baseTime = 0,
  int duration = 1000,
  required Uint8List encryptedPayload,
  required Uint8List sencBody,
  bool sencSubsampleFlag = true,
}) {
  Uint8List buildMoof(int dataOffset) {
    final tfhd = _fullBox('tfhd', 0, 0x020000, _u32(trackId));
    final tfdt = _fullBox('tfdt', 0, 0, _u32(baseTime));
    final trun = _fullBox('trun', 0, 0x000301, [
      ..._u32(1),
      ..._u32(dataOffset),
      ..._u32(duration),
      ..._u32(encryptedPayload.length),
    ]);
    final senc = _fullBox('senc', 0, sencSubsampleFlag ? 0x2 : 0, sencBody);
    final traf = _box('traf', _concat([tfhd, tfdt, trun, senc]));
    final mfhd = _fullBox('mfhd', 0, 0, _u32(1));
    return _box('moof', _concat([mfhd, traf]));
  }

  var moof = buildMoof(0);
  final offset = moof.length + 8; // mdat header
  moof = buildMoof(offset);
  final mdat = _box('mdat', encryptedPayload);
  return _concat([moof, mdat]);
}

Uint8List _wvttPayload(String text) {
  final sttg = _box('sttg', utf8.encode('align:center'));
  final payl = _box('payl', utf8.encode(text));
  final vttc = _box('vttc', _concat([sttg, payl]));
  return _concat([vttc, _box('vtte', <int>[])]);
}

void main() {
  final key = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
  final kid = Uint8List.fromList(List<int>.filled(16, 0x22));
  final iv = Uint8List.fromList(List<int>.generate(16, (i) => 0x40 + i));
  final keyHex = bytesToHex(key);
  final kidHex = bytesToHex(kid);

  test('AES-128 CTR and CBC NIST vectors', () {
    final k = hexToBytes('2b7e151628aed2a6abf7158809cf4f3c');
    final ctrIv = hexToBytes('f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff');
    final ct = hexToBytes('874d6191b620e3261bef6864990db6ce');
    expect(bytesToHex(aesCtrCrypt(k, ctrIv, ct)), '6bc1bee22e409f96e93d7e117393172a');
    final ivc = hexToBytes('000102030405060708090a0b0c0d0e0f');
    final cbcCt = hexToBytes('7649abac8119b246cee98e9b12e9197d');
    expect(
      bytesToHex(aesCbcDecryptNoPadding(k, ivc, cbcCt)),
      '6bc1bee22e409f96e93d7e117393172a',
    );
    // 8-byte CENC IV = high 64 bits, zero-padded low 64 bits.
    final data = Uint8List.fromList(List<int>.generate(40, (i) => i));
    final a = aesCtrCrypt(k, Uint8List.fromList(ctrIv.sublist(0, 8)), data);
    final b = aesCtrCrypt(k, Uint8List.fromList([...ctrIv.sublist(0, 8), ...List.filled(8, 0)]), data);
    expect(a, b);
  });

  test('cbcs pattern 1:1 encrypt/decrypt roundtrip', () {
    final plain = Uint8List.fromList(List<int>.generate(48, (i) => i));
    final enc = cencEncryptSample(
      key: key,
      iv: iv,
      data: plain,
      scheme: 'cbcs',
      cryptBlocks: 1,
      skipBlocks: 1,
    );
    expect(enc.sublist(16, 32), plain.sublist(16, 32)); // skipped block unchanged
    expect(enc.sublist(0, 16), isNot(plain.sublist(0, 16)));
    final dec = cencDecryptSample(
      key: key,
      iv: iv,
      data: enc,
      scheme: 'cbcs',
      cryptBlocks: 1,
      skipBlocks: 1,
    );
    expect(dec, plain);
  });

  test('encrypted wvtt fMP4 (cenc full sample + subsample) decrypts to WebVTT', () {
    final payload = _wvttPayload('Hello CENC subtitle');
    final enc = cencEncryptSample(
      key: key,
      iv: iv,
      data: payload,
      scheme: 'cenc',
    );
    final init = _initBox(
      kind: 'wvtt',
      tencOrSinf: _tenc(
        scheme: 'cenc',
        pattern: 0,
        isProtected: 1,
        ivSize: 16,
        kid: kid,
      ),
    );
    final senc = _concat([_u32(1), iv]);
    final seg = _segment(encryptedPayload: enc, sencBody: senc, sencSubsampleFlag: false);
    final full = _concat([init, seg]);
    final vtt = extractTextSubtitleFromFmp4(
      full,
      contentKeys: [DrmKey(kid: kidHex, key: keyHex, type: 'CONTENT')],
    );
    expect(vtt, isNotNull);
    expect(vtt!, startsWith('WEBVTT'));
    expect(vtt, contains('00:00:00.000 --> 00:00:01.000'));
    expect(vtt, contains('Hello CENC subtitle'));

    // Missing key throws.
    expect(() => extractTextSubtitleFromFmp4(full), throwsStateError);

    // Subsample encryption: first 8 bytes clear, rest encrypted, 8-byte IV.
    final iv8 = Uint8List.fromList(iv.sublist(0, 8));
    final mixed = Uint8List.fromList(payload);
    final tailEnc = cencEncryptSample(
      key: key,
      iv: iv8,
      data: Uint8List.fromList(payload.sublist(8)),
      scheme: 'cenc',
    );
    mixed.setAll(8, tailEnc);
    final sencSub = _concat([
      _u32(1),
      iv8,
      _u16(1),
      _u16(8),
      _u32(payload.length - 8),
    ]);
    final init8 = _initBox(
      kind: 'wvtt',
      tencOrSinf: _tenc(
        scheme: 'cenc',
        pattern: 0,
        isProtected: 1,
        ivSize: 8,
        kid: kid,
      ),
    );
    final segSub = _segment(encryptedPayload: mixed, sencBody: sencSub);
    final vttSub = extractTextSubtitleFromFmp4(
      _concat([init8, segSub]),
      contentKeys: [DrmKey(kid: kidHex, key: keyHex, type: 'CONTENT')],
    );
    expect(vttSub, contains('Hello CENC subtitle'));
  });

  test('encrypted stpp fMP4 (cbcs constant IV pattern) decrypts to TTML/VTT', () {
    const ttml =
        '<tt><body><div><p begin="00:00:00.500" end="00:00:02.000">Encrypted TTML cue</p></div></body></tt>';
    final payload = Uint8List.fromList(utf8.encode(ttml));
    final constIv = Uint8List.fromList(List<int>.filled(16, 0x66));
    final enc = cencEncryptSample(
      key: key,
      iv: constIv,
      data: payload,
      scheme: 'cbcs',
      cryptBlocks: 1,
      skipBlocks: 9,
    );
    final init = _initBox(
      kind: 'stpp',
      tencOrSinf: _tenc(
        scheme: 'cbcs',
        pattern: 0x19,
        isProtected: 1,
        ivSize: 0,
        kid: kid,
        constantIv: constIv,
      ),
    );
    // senc flags=2, no per-sample IV (constant IV), 1 subsample covering data.
    final senc = _concat([
      _u32(1),
      _u16(1),
      _u16(0),
      _u32(payload.length),
    ]);
    final seg = _segment(
      baseTime: 500,
      duration: 1500,
      encryptedPayload: enc,
      sencBody: senc,
    );
    final full = _concat([init, seg]);
    final keys = [DrmKey(kid: kidHex, key: keyHex, type: 'CONTENT')];
    final ttmlOut = extractTtmlSubtitleFromFmp4(full, contentKeys: keys);
    expect(ttmlOut, isNotNull);
    expect(ttmlOut, contains('<tt>'));
    expect(ttmlOut, contains('Encrypted TTML cue'));
    final vtt = extractTextSubtitleFromFmp4(full, contentKeys: keys);
    expect(vtt, contains('00:00:00.500 --> 00:00:02.000'));
    expect(vtt, contains('Encrypted TTML cue'));
  });

  test('parseWidevineLicensePolicy extracts duration metadata', () {
    // SignedMessage{ msg: License{ policy: Policy{ license_duration=120,
    // renewal_delay=30 } } }
    List<int> varint(int v) {
      final out = <int>[];
      var x = v;
      while (true) {
        var b = x & 0x7f;
        x >>= 7;
        if (x != 0) b |= 0x80;
        out.add(b);
        if (x == 0) break;
      }
      return out;
    }

    List<int> fieldBytes(int field, List<int> bytes) =>
        [...varint((field << 3) | 2), ...varint(bytes.length), ...bytes];
    final policy = [...varint((6 << 3) | 0), ...varint(120), ...varint((7 << 3) | 0), ...varint(30)];
    final license = fieldBytes(2, policy);
    final signed = fieldBytes(2, license);
    final parsed = parseWidevineLicensePolicy(Uint8List.fromList(signed));
    expect(parsed, isNotNull);
    expect(parsed!.licenseDurationSeconds, 120);
    expect(parsed.renewalDelaySeconds, 30);
    expect(parsed.suggestedRefreshInterval, const Duration(seconds: 30));
  });
}

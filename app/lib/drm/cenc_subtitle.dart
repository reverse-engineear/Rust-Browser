// Encrypted fragmented-MP4 subtitle sample parsing + CENC decryption.
//
// Supports `wvtt` (WebVTT-in-ISO-BMFF) and `stpp` (TTML-in-ISO-BMFF) tracks,
// parsing:
//   - moov/trak/stsd sample entry + sinf/frma/schm/tenc (or tenv)
//   - moof/traf tfhd/tfdt/trun sample tables
//   - senc (subsample + full-sample, per-sample or constant IV) and
//     saiz/saio auxiliary info; PIFF `uuid` sample-encryption boxes
//   - traf sgpd/sbgp `seig` key rotation groups (per-sample KID/IV override)
// and decrypting with cenc/cens (AES-CTR), cbcs (AES-CBC pattern) or cbc1.

import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;
import 'cenc_crypto.dart';

class Fmp4SubtitleSample {
  final double startMs;
  final double endMs;
  final Uint8List payload;
  final bool encrypted;

  const Fmp4SubtitleSample({
    required this.startMs,
    required this.endMs,
    required this.payload,
    required this.encrypted,
  });
}

class Fmp4SubtitleDecryptionResult {
  final String kind; // wvtt | stpp
  final bool encrypted;
  final String? scheme;
  final String? trackKid;
  final List<Fmp4SubtitleSample> samples;

  const Fmp4SubtitleDecryptionResult({
    required this.kind,
    required this.encrypted,
    required this.scheme,
    required this.trackKid,
    required this.samples,
  });
}

// ---------------------------------------------------------------------------
// MP4 boxes
// ---------------------------------------------------------------------------

class _Box {
  final String type;
  final int start;
  final int bodyStart;
  final int end;
  final String? uuidType;

  const _Box(this.type, this.start, this.bodyStart, this.end, this.uuidType);
}

String _fourcc(Uint8List data, int off) {
  if (off + 4 > data.length) return '';
  return String.fromCharCodes(data.sublist(off, off + 4));
}

List<_Box> _parseBoxes(Uint8List data, int start, int end) {
  final out = <_Box>[];
  final bd = ByteData.sublistView(data);
  var off = start;
  while (off + 8 <= end) {
    var size = bd.getUint32(off);
    final type = _fourcc(data, off + 4);
    var header = 8;
    if (size == 1) {
      if (off + 16 > end) break;
      size = bd.getUint64(off + 8);
      header = 16;
    } else if (size == 0) {
      size = end - off;
    }
    if (size < header || off + size > end) break;
    var bodyStart = off + header;
    String? uuid;
    if (type == 'uuid') {
      if (bodyStart + 16 > off + size) break;
      uuid = bytesToHex(data.sublist(bodyStart, bodyStart + 16));
      bodyStart += 16;
    }
    out.add(_Box(type, off, bodyStart, off + size, uuid));
    off += size;
  }
  return out;
}

_Box? _firstBox(List<_Box> boxes, String type) {
  for (final b in boxes) {
    if (b.type == type) return b;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Track encryption metadata
// ---------------------------------------------------------------------------

class _TrackEncryption {
  String scheme;
  bool isProtected;
  int perSampleIvSize;
  String kidHex;
  Uint8List? constantIv;
  int cryptBlocks;
  int skipBlocks;

  _TrackEncryption({
    this.scheme = 'cenc',
    this.isProtected = false,
    this.perSampleIvSize = 0,
    this.kidHex = '',
    this.constantIv,
    this.cryptBlocks = 0,
    this.skipBlocks = 0,
  });

  _TrackEncryption copy() => _TrackEncryption(
        scheme: scheme,
        isProtected: isProtected,
        perSampleIvSize: perSampleIvSize,
        kidHex: kidHex,
        constantIv: constantIv,
        cryptBlocks: cryptBlocks,
        skipBlocks: skipBlocks,
      );
}

String _normalizeKid(String hex) {
  var t = hex.trim().replaceFirst(RegExp(r'^0[xX]'), '').toLowerCase();
  if (t.isNotEmpty && t.length < 32) t = t.padLeft(32, '0');
  return t;
}

_TrackEncryption? _parseTencOrTenv(Uint8List data, _Box box, String? scheme) {
  if (box.bodyStart + 11 > box.end) return null;
  final te = _TrackEncryption();
  if (scheme != null && scheme.isNotEmpty) te.scheme = scheme;
  var p = box.bodyStart + 4; // version/flags
  if (p + 2 + 2 + 16 > box.end) return null;
  p++; // reserved
  final pattern = data[p++];
  te.cryptBlocks = (pattern >> 4) & 0x0f;
  te.skipBlocks = pattern & 0x0f;
  te.isProtected = data[p++] != 0;
  te.perSampleIvSize = data[p++];
  if (p + 16 > box.end) return null;
  te.kidHex = bytesToHex(data.sublist(p, p + 16));
  p += 16;
  if (te.isProtected && te.perSampleIvSize == 0 && p < box.end) {
    final n = data[p++];
    if (p + n <= box.end && n > 0) {
      te.constantIv = Uint8List.fromList(data.sublist(p, p + n));
    }
  }
  return te;
}

class _SinfInfo {
  String? originalFormat;
  String? scheme;
  _TrackEncryption? encryption;
}

_SinfInfo _parseSinf(Uint8List data, _Box sinf) {
  final info = _SinfInfo();
  final children = _parseBoxes(data, sinf.bodyStart, sinf.end);
  for (final b in children) {
    if (b.type == 'frma' && b.bodyStart + 4 <= b.end) {
      info.originalFormat = _fourcc(data, b.bodyStart);
    } else if (b.type == 'schm' && b.bodyStart + 8 <= b.end) {
      info.scheme = _fourcc(data, b.bodyStart + 4).trim().toLowerCase();
    } else if (b.type == 'schi') {
      for (final c in _parseBoxes(data, b.bodyStart, b.end)) {
        if (c.type == 'tenc' || c.type == 'tenv') {
          info.encryption = _parseTencOrTenv(data, c, info.scheme);
        }
      }
    }
  }
  if (info.encryption != null && info.scheme != null && info.scheme!.isNotEmpty) {
    info.encryption!.scheme = info.scheme!;
  }
  return info;
}

class _TrackInfo {
  final int trackId;
  final int timescale;
  final String kind;
  final String entryType;
  final _TrackEncryption? encryption;

  _TrackInfo({
    required this.trackId,
    required this.timescale,
    required this.kind,
    required this.entryType,
    required this.encryption,
  });
}

_TrackInfo? _parseMoovTrack(Uint8List data, _Box moov) {
  final bd = ByteData.sublistView(data);
  for (final trak in _parseBoxes(data, moov.bodyStart, moov.end)) {
    if (trak.type != 'trak') continue;
    int? trackId;
    var timescale = 1000;
    String? kind;
    String? entryType;
    _TrackEncryption? encryption;
    for (final box in _parseBoxes(data, trak.bodyStart, trak.end)) {
      if (box.type == 'tkhd' && box.bodyStart + 20 <= box.end) {
        final version = data[box.bodyStart];
        final off = box.bodyStart + (version == 1 ? 20 : 12);
        if (off + 4 <= box.end) trackId = bd.getUint32(off);
      } else if (box.type == 'mdia') {
        for (final m in _parseBoxes(data, box.bodyStart, box.end)) {
          if (m.type == 'mdhd' && m.bodyStart + 20 <= m.end) {
            final version = data[m.bodyStart];
            final off = m.bodyStart + (version == 1 ? 20 : 12);
            if (off + 4 <= m.end) {
              final ts = bd.getUint32(off);
              if (ts > 0) timescale = ts;
            }
          } else if (m.type == 'minf') {
            for (final mi in _parseBoxes(data, m.bodyStart, m.end)) {
              if (mi.type != 'stbl') continue;
              for (final sb in _parseBoxes(data, mi.bodyStart, mi.end)) {
                if (sb.type != 'stsd' || sb.bodyStart + 8 > sb.end) continue;
                final entryCount = bd.getUint32(sb.bodyStart + 4);
                var off = sb.bodyStart + 8;
                for (var e = 0; e < entryCount && off + 8 <= sb.end; e++) {
                  final entries = _parseBoxes(data, off, sb.end);
                  if (entries.isEmpty) break;
                  final entry = entries.first;
                  off = entry.end;
                  final et = entry.type;
                  String? sinfKind;
                  _TrackEncryption? sinfEnc;
                  String? sinfScheme;
                  // Sample entry fixed header is 8 bytes (6 reserved + data_ref_index).
                  // For stpp/wvtt entries there may also be null-terminated
                  // strings before child boxes, so fall back to locating a
                  // `sinf` box by its header if the direct child scan misses.
                  if (entry.bodyStart + 8 <= entry.end) {
                    for (final child in _parseBoxes(data, entry.bodyStart + 8, entry.end)) {
                      if (child.type == 'sinf') {
                        final info = _parseSinf(data, child);
                        sinfKind = info.originalFormat;
                        sinfEnc = info.encryption;
                        sinfScheme = info.scheme;
                      }
                    }
                    if (sinfEnc == null) {
                      final findBd = ByteData.sublistView(data);
                      for (var i = entry.bodyStart + 12; i + 4 <= entry.end; i++) {
                        if (data[i] == 0x73 &&
                            data[i + 1] == 0x69 &&
                            data[i + 2] == 0x6e &&
                            data[i + 3] == 0x66) {
                          final boxStart = i - 4;
                          final sz = findBd.getUint32(boxStart);
                          if (sz >= 16 && boxStart + sz <= entry.end) {
                            final info = _parseSinf(
                              data,
                              _Box('sinf', boxStart, boxStart + 8, boxStart + sz, null),
                            );
                            sinfKind = info.originalFormat;
                            sinfEnc = info.encryption;
                            sinfScheme = info.scheme;
                            if (sinfEnc != null) break;
                          }
                        }
                      }
                    }
                  }
                  final candidateKind =
                      (et == 'wvtt' || et == 'stpp') ? et : sinfKind;
                  if (candidateKind != 'wvtt' && candidateKind != 'stpp') continue;
                  if (kind != null) continue;
                  kind = candidateKind;
                  entryType = et;
                  encryption = sinfEnc;
                  if (encryption != null && sinfScheme != null) {
                    encryption.scheme = sinfScheme;
                  }
                }
              }
            }
          }
        }
      }
    }
    if (kind != null && trackId != null) {
      return _TrackInfo(
        trackId: trackId,
        timescale: timescale <= 0 ? 1000 : timescale,
        kind: kind,
        entryType: entryType ?? kind,
        encryption: encryption,
      );
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Sample encryption info parsing
// ---------------------------------------------------------------------------

class _SampleAux {
  Uint8List? iv;
  List<CencSubsample>? subsamples;
  String? kidHex; // per-box override (senc flags & 1)

  _SampleAux({this.iv, this.subsamples, this.kidHex});
}

class _SaizInfo {
  final int defaultSize;
  final List<int> sizes;
  const _SaizInfo(this.defaultSize, this.sizes);
}

_SaizInfo? _parseSaiz(Uint8List data, _Box box) {
  final bd = ByteData.sublistView(data);
  if (box.bodyStart + 9 > box.end) return null;
  final version = data[box.bodyStart];
  var p = box.bodyStart + 4;
  var defaultSize = 0;
  if (version == 0) {
    defaultSize = data[p++];
  } else {
    // version 1 uses aux_info_type/parameter, skip? Not emitted for CENC.
    if (p + 8 > box.end) return null;
    p += 8;
    defaultSize = data[p++];
  }
  if (p + 4 > box.end) return null;
  final count = bd.getUint32(p);
  p += 4;
  if (defaultSize != 0) {
    return _SaizInfo(defaultSize, List<int>.filled(count, defaultSize));
  }
  if (p + count > box.end) return null;
  return _SaizInfo(0, data.sublist(p, p + count));
}

List<int>? _parseSaio(Uint8List data, _Box box) {
  final bd = ByteData.sublistView(data);
  if (box.bodyStart + 8 > box.end) return null;
  final version = data[box.bodyStart];
  var p = box.bodyStart + 4;
  if (version > 0) {
    // aux_info_type + parameter
    if (p + 8 > box.end) return null;
    p += 8;
  }
  if (p + 4 > box.end) return null;
  final count = bd.getUint32(p);
  p += 4;
  final offsets = <int>[];
  for (var i = 0; i < count; i++) {
    if (version == 0) {
      if (p + 4 > box.end) break;
      offsets.add(bd.getUint32(p));
      p += 4;
    } else {
      if (p + 8 > box.end) break;
      offsets.add(bd.getUint64(p));
      p += 8;
    }
  }
  return offsets;
}

List<_SampleAux> _parseSenc(
  Uint8List data,
  _Box box,
  _TrackEncryption? tenc, {
  required int expectedSampleCount,
}) {
  final bd = ByteData.sublistView(data);
  if (box.bodyStart + 4 > box.end) return const [];
  final flags = bd.getUint32(box.bodyStart) & 0xffffff;
  var p = box.bodyStart + 4;
  var ivSize = tenc?.perSampleIvSize ?? 0;
  String? overrideKid;
  if ((flags & 0x1) != 0) {
    // Override track encryption: AlgorithmID (3), IV_size (1), KID (16).
    if (p + 20 > box.end) return const [];
    p += 3;
    ivSize = data[p++];
    overrideKid = bytesToHex(data.sublist(p, p + 16));
    p += 16;
  }
  if (p + 4 > box.end) return const [];
  final sampleCount = bd.getUint32(p);
  p += 4;
  final useSubsamples = (flags & 0x2) != 0;
  if (ivSize == 0 && tenc?.constantIv == null && sampleCount > 0) {
    // Missing tenc: infer per-sample IV size where possible.
    if (!useSubsamples) {
      final remaining = box.end - p;
      if (remaining >= sampleCount * 8) {
        final inferred = remaining ~/ sampleCount;
        if (inferred == 8 || inferred == 16) ivSize = inferred;
      }
    }
    if (ivSize == 0) ivSize = 8;
  }
  final out = <_SampleAux>[];
  for (var i = 0; i < sampleCount; i++) {
    Uint8List? iv;
    if (ivSize > 0) {
      if (p + ivSize > box.end) break;
      iv = Uint8List.fromList(data.sublist(p, p + ivSize));
      p += ivSize;
    }
    List<CencSubsample>? subs;
    if (useSubsamples) {
      if (p + 2 > box.end) break;
      final n = bd.getUint16(p);
      p += 2;
      subs = <CencSubsample>[];
      var valid = true;
      for (var j = 0; j < n; j++) {
        if (p + 6 > box.end) {
          valid = false;
          break;
        }
        final clear = bd.getUint16(p);
        final enc = bd.getUint32(p + 2);
        p += 6;
        subs.add(CencSubsample(clear, enc));
      }
      if (!valid) break;
    }
    out.add(_SampleAux(iv: iv, subsamples: subs, kidHex: overrideKid));
  }
  // A wider senc may contain fewer records than the trun; that's tolerated.
  if (expectedSampleCount > 0 && out.length > expectedSampleCount) {
    return out.sublist(0, expectedSampleCount);
  }
  return out;
}

List<_SampleAux> _parseAuxRecords(
  Uint8List data,
  int base,
  List<int> sizes,
  int ivSize, {
  String? overrideKid,
}) {
  final out = <_SampleAux>[];
  var p = base;
  for (final size in sizes) {
    if (size <= 0) {
      out.add(_SampleAux(kidHex: overrideKid));
      continue;
    }
    if (p + size > data.length) break;
    final rec = data.sublist(p, p + size);
    p += size;
    var rp = 0;
    Uint8List? iv;
    if (ivSize > 0 && rp + ivSize <= rec.length) {
      iv = Uint8List.fromList(rec.sublist(rp, rp + ivSize));
      rp += ivSize;
    }
    List<CencSubsample>? subs;
    if (rp + 2 <= rec.length) {
      final bd = ByteData.sublistView(rec);
      final n = bd.getUint16(rp);
      if (rp + 2 + n * 6 == rec.length) {
        rp += 2;
        subs = <CencSubsample>[];
        for (var j = 0; j < n; j++) {
          final clear = bd.getUint16(rp);
          final enc = bd.getUint32(rp + 2);
          rp += 6;
          subs.add(CencSubsample(clear, enc));
        }
      }
    }
    out.add(_SampleAux(iv: iv, subsamples: subs, kidHex: overrideKid));
  }
  return out;
}

_TrackEncryption? _parseSeigEntry(Uint8List bytes, int start, int end, String scheme) {
  if (start + 20 > end) return null;
  var p = start;
  p++; // reserved
  final pattern = bytes[p++];
  final te = _TrackEncryption(
    scheme: scheme,
    cryptBlocks: (pattern >> 4) & 0x0f,
    skipBlocks: pattern & 0x0f,
  );
  te.isProtected = bytes[p++] != 0;
  te.perSampleIvSize = bytes[p++];
  if (p + 16 > end) return null;
  te.kidHex = bytesToHex(bytes.sublist(p, p + 16));
  p += 16;
  if (te.isProtected && te.perSampleIvSize == 0 && p < end) {
    final n = bytes[p++];
    if (n > 0 && p + n <= end) {
      te.constantIv = Uint8List.fromList(bytes.sublist(p, p + n));
    }
  }
  return te;
}

List<_TrackEncryption> _parseSgpdSeig(Uint8List data, _Box box, String scheme) {
  final bd = ByteData.sublistView(data);
  if (box.bodyStart + 8 > box.end) return const [];
  final version = data[box.bodyStart];
  var p = box.bodyStart + 4;
  if (_fourcc(data, p) != 'seig') return const [];
  p += 4;
  var defaultLength = 0;
  if (version >= 1) {
    if (p + 4 > box.end) return const [];
    defaultLength = bd.getUint32(p);
    p += 4;
  }
  if (p + 4 > box.end) return const [];
  final entryCount = bd.getUint32(p);
  p += 4;
  final entries = <_TrackEncryption>[];
  for (var i = 0; i < entryCount; i++) {
    var len = defaultLength;
    if (version >= 1 && defaultLength == 0) {
      if (p + 4 > box.end) break;
      len = bd.getUint32(p);
      p += 4;
    }
    if (len == 0) len = box.end - p;
    if (p + len > box.end) break;
    final te = _parseSeigEntry(data, p, p + len, scheme);
    if (te == null) break;
    entries.add(te);
    p += len;
  }
  return entries;
}

List<int> _parseSbgpSeig(Uint8List data, _Box box, int sampleCount) {
  final bd = ByteData.sublistView(data);
  if (box.bodyStart + 12 > box.end) return List<int>.filled(sampleCount, 0);
  final version = data[box.bodyStart];
  var p = box.bodyStart + 4;
  if (_fourcc(data, p) != 'seig') return List<int>.filled(sampleCount, 0);
  p += 4;
  if (version == 1) p += 4; // grouping_type_parameter
  final entryCount = bd.getUint32(p);
  p += 4;
  final groups = List<int>.filled(sampleCount, 0);
  var sampleIdx = 0;
  for (var i = 0; i < entryCount; i++) {
    if (p + 8 > box.end) break;
    final count = bd.getUint32(p);
    final group = bd.getUint32(p + 4);
    p += 8;
    for (var k = 0; k < count && sampleIdx < sampleCount; k++) {
      groups[sampleIdx++] = group;
    }
  }
  return groups;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Parse an fMP4 (`init + moof/mdat` segments concatenated) subtitle track and
/// decrypt each sample when the track is CENC-protected. [contentKeys] comes
/// from the DRM license/manual keys (`kid`/`key` hex; a single key matches any
/// track KID). Returns null when no `wvtt`/`stpp` track exists. Throws
/// [StateError] when the track is encrypted but no usable key is available.
Fmp4SubtitleDecryptionResult? parseSubtitleFmp4Samples(
  Uint8List data, {
  List<DrmKey> contentKeys = const [],
}) {
  final top = _parseBoxes(data, 0, data.length);
  final moov = _firstBox(top, 'moov');
  if (moov == null) return null;
  final track = _parseMoovTrack(data, moov);
  if (track == null) return null;
  final bd = ByteData.sublistView(data);
  final trackEnc = track.encryption;
  final encryptedTrack = trackEnc != null && trackEnc.isProtected;
  final scheme = trackEnc?.scheme ?? 'cenc';

  // Pre-normalize content keys once.
  final normalizedKeys = <({String kid, Uint8List key})>[];
  for (final k in contentKeys) {
    final keyHex = k.key.trim().replaceFirst(RegExp(r'^0[xX]'), '');
    if (keyHex.isEmpty) continue;
    try {
      normalizedKeys.add((
        kid: _normalizeKid(k.kid),
        key: hexToBytes(keyHex),
      ));
    } catch (_) {
      // Ignore malformed key entries so another key can still match.
    }
  }

  Uint8List resolveKey(String kidHex, int sampleIndex) {
    final kid = _normalizeKid(kidHex);
    if (kid.isNotEmpty) {
      for (final k in normalizedKeys) {
        if (k.kid == kid) return k.key;
      }
    }
    if (normalizedKeys.length == 1) return normalizedKeys.first.key;
    if (kid.isEmpty && normalizedKeys.isNotEmpty) return normalizedKeys.first.key;
    throw StateError(
        'Encrypted fMP4 subtitle sample $sampleIndex requires key for KID '
        '${kid.isEmpty ? "(unknown)" : kid}; have '
        '${normalizedKeys.map((k) => k.kid).join(",")}');
  }

  final pending = <_PendingSamples>[];
  int? lastEndUnits;

  for (var bi = 0; bi < top.length; bi++) {
    final moof = top[bi];
    if (moof.type != 'moof') continue;
    _Box? mdat;
    for (var k = bi + 1; k < top.length; k++) {
      if (top[k].type == 'mdat') {
        mdat = top[k];
        break;
      }
      if (top[k].type == 'moof') break;
    }
    for (final traf in _parseBoxes(data, moof.bodyStart, moof.end)) {
      if (traf.type != 'traf') continue;
      final children = _parseBoxes(data, traf.bodyStart, traf.end);
      int? tfTrack;
      int? baseDataOffset;
      int? defaultDuration;
      int? defaultSize;
      int? baseTime;
      var sawTfdt = false;
      final truns = <_Box>[];
      _Box? sencBox;
      _Box? saizBox;
      _Box? saioBox;
      _Box? sgpdBox;
      _Box? sbgpBox;
      for (final b in children) {
        switch (b.type) {
          case 'tfhd':
            if (b.bodyStart + 8 <= b.end) {
              var p = b.bodyStart;
              final flags = bd.getUint32(p) & 0xffffff;
              p += 4;
              tfTrack = bd.getUint32(p);
              p += 4;
              if ((flags & 0x01) != 0 && p + 8 <= b.end) {
                baseDataOffset = bd.getUint64(p);
                p += 8;
              }
              if ((flags & 0x02) != 0) p += 4;
              if ((flags & 0x08) != 0 && p + 4 <= b.end) {
                defaultDuration = bd.getUint32(p);
                p += 4;
              } else if ((flags & 0x08) != 0 && p + 4 > b.end) {
                // truncated box; leave defaults
              }
              if ((flags & 0x10) != 0 && p + 4 <= b.end) {
                defaultSize = bd.getUint32(p);
                p += 4;
              }
              if ((flags & 0x20) != 0 && p + 4 <= b.end) {
                p += 4;
              }
            }
            break;
          case 'tfdt':
            if (b.bodyStart + 8 <= b.end) {
              final version = data[b.bodyStart];
              baseTime = version == 1 && b.bodyStart + 12 <= b.end
                  ? bd.getUint64(b.bodyStart + 4)
                  : bd.getUint32(b.bodyStart + 4);
              sawTfdt = true;
            }
            break;
          case 'trun':
            truns.add(b);
            break;
          case 'senc':
            sencBox = b;
            break;
          case 'uuid':
            // PIFF SampleEncryptionBox uuid: a2394f52-5a9b-4f14-a244-6c427c648df4
            if (b.uuidType == 'a2394f525a9b4f14a2446c427c648df4') {
              sencBox ??= b;
            }
            break;
          case 'saiz':
            saizBox = b;
            break;
          case 'saio':
            saioBox = b;
            break;
          case 'sgpd':
            sgpdBox = b;
            break;
          case 'sbgp':
            sbgpBox = b;
            break;
        }
      }
      if (tfTrack != track.trackId) continue;

      var currentTime = baseTime ?? (sawTfdt ? 0 : (lastEndUnits ?? 0));
      var nextDataOffset = mdat?.bodyStart ?? moof.end;
      final sampleRecords = <_RawSample>[];
      for (final trun in truns) {
        if (trun.bodyStart + 8 > trun.end) continue;
        var p = trun.bodyStart;
        final flags = bd.getUint32(p) & 0xffffff;
        p += 4;
        final count = bd.getUint32(p);
        p += 4;
        int? dataOffset;
        if ((flags & 0x001) != 0 && p + 4 <= trun.end) {
          dataOffset = bd.getInt32(p);
          p += 4;
        }
        if ((flags & 0x004) != 0 && p + 4 <= trun.end) {
          p += 4; // first_sample_flags
        }
        var pos = dataOffset != null
            ? (baseDataOffset ?? moof.start) + dataOffset
            : nextDataOffset;
        for (var i = 0; i < count; i++) {
          int dur;
          if ((flags & 0x100) != 0 && p + 4 <= trun.end) {
            dur = bd.getUint32(p);
            p += 4;
          } else {
            dur = defaultDuration ?? 0;
          }
          int size;
          if ((flags & 0x200) != 0 && p + 4 <= trun.end) {
            size = bd.getUint32(p);
            p += 4;
          } else {
            size = defaultSize ?? 0;
          }
          if ((flags & 0x400) != 0 && p + 4 <= trun.end) p += 4;
          if ((flags & 0x800) != 0 && p + 4 <= trun.end) p += 4;
          final startMs = currentTime * 1000.0 / track.timescale;
          final endMs = (currentTime + dur) * 1000.0 / track.timescale;
          sampleRecords.add(_RawSample(pos, size, startMs, endMs));
          pos += size;
          currentTime += dur;
          lastEndUnits = currentTime;
        }
        nextDataOffset = pos;
      }
      if (sampleRecords.isEmpty) continue;

      // Parse per-sample seig overrides if present.
      List<_TrackEncryption>? seigEntries;
      List<int>? seigGroups;
      if (sgpdBox != null) {
        seigEntries = _parseSgpdSeig(data, sgpdBox, scheme);
      }
      if (sbgpBox != null && seigEntries != null) {
        seigGroups = _parseSbgpSeig(data, sbgpBox, sampleRecords.length);
      }

      // Parse per-sample auxiliary encryption info: senc first, then saiz/saio.
      List<_SampleAux>? aux;
      final effectiveTenc = trackEnc;
      if (sencBox != null) {
        aux = _parseSenc(data, sencBox, effectiveTenc,
            expectedSampleCount: sampleRecords.length);
      }
      if ((aux == null || aux.isEmpty) && saizBox != null && saioBox != null) {
        final saiz = _parseSaiz(data, saizBox);
        final offsets = _parseSaio(data, saioBox);
        if (saiz != null && offsets != null && offsets.isNotEmpty) {
          final ivSize = effectiveTenc?.perSampleIvSize ?? 0;
          final total = saiz.sizes.fold<int>(0, (a, b) => a + b);
          final candidates = <int>[
            moof.start + offsets.first,
            offsets.first,
          ];
          for (final base in candidates) {
            if (base < 0 || base + total > data.length) continue;
            final parsed = _parseAuxRecords(data, base, saiz.sizes, ivSize);
            if (parsed.isNotEmpty) {
              aux = parsed;
              break;
            }
          }
        }
      }

      pending.add(_PendingSamples(
        sampleRecords,
        aux,
        seigEntries,
        seigGroups,
      ));
    }
  }

  if (pending.isEmpty) return null;

  final samples = <Fmp4SubtitleSample>[];
  var anyEncrypted = false;
  var sampleCounter = 0;
  for (final group in pending) {
    for (var i = 0; i < group.samples.length; i++) {
      final rs = group.samples[i];
      var payload = (rs.pos >= 0 && rs.size > 0 && rs.pos + rs.size <= data.length)
          ? Uint8List.fromList(data.sublist(rs.pos, rs.pos + rs.size))
          : Uint8List(0);
      _SampleAux? aux = (group.aux != null && i < group.aux!.length) ? group.aux![i] : null;
      _TrackEncryption? perSampleSeig;
      final groups = group.seigGroups;
      final entries = group.seigEntries;
      if (groups != null && entries != null && i < groups.length) {
        final idx = groups[i];
        if (idx > 0 && idx <= entries.length) {
          perSampleSeig = entries[idx - 1];
        }
      } else if (entries != null && entries.length == group.samples.length) {
        perSampleSeig = entries[i];
      }
      final encInfo = perSampleSeig ?? trackEnc;
      final isProtected = encInfo?.isProtected ?? false;
      var sampleEncrypted = false;
      if (isProtected && payload.isNotEmpty) {
        final info = encInfo!;
        anyEncrypted = true;
        sampleEncrypted = true;
        final iv = aux?.iv ?? info.constantIv;
        if (iv == null || iv.isEmpty) {
          throw StateError(
              'Encrypted subtitle sample ${sampleCounter + i} has no IV '
              '(perSampleIvSize=${info.perSampleIvSize})');
        }
        final sampleKid = aux?.kidHex ?? info.kidHex;
        final key = resolveKey(sampleKid, sampleCounter + i);
        final sampleScheme = (info.scheme.isNotEmpty ? info.scheme : scheme);
        try {
          payload = cencDecryptSample(
            key: key,
            iv: iv,
            data: payload,
            scheme: sampleScheme,
            subsamples: aux?.subsamples ?? const [],
            cryptBlocks: info.cryptBlocks,
            skipBlocks: info.skipBlocks,
          );
        } catch (e) {
          throw StateError(
              'CENC subtitle sample ${sampleCounter + i} decrypt failed '
              '(scheme=$sampleScheme kid=$sampleKid): $e');
        }
      }
      samples.add(Fmp4SubtitleSample(
        startMs: rs.startMs,
        endMs: rs.endMs,
        payload: payload,
        encrypted: sampleEncrypted,
      ));
    }
    sampleCounter += group.samples.length;
  }
  if (samples.isEmpty) return null;

  return Fmp4SubtitleDecryptionResult(
    kind: track.kind,
    encrypted: anyEncrypted || encryptedTrack,
    scheme: scheme,
    trackKid: trackEnc?.kidHex,
    samples: samples,
  );
}

class _RawSample {
  final int pos;
  final int size;
  final double startMs;
  final double endMs;

  const _RawSample(this.pos, this.size, this.startMs, this.endMs);
}

class _PendingSamples {
  final List<_RawSample> samples;
  final List<_SampleAux>? aux;
  final List<_TrackEncryption>? seigEntries;
  final List<int>? seigGroups;

  const _PendingSamples(this.samples, this.aux, this.seigEntries, this.seigGroups);
}

// FairPlay Streaming external-key support (honest limitation: Apple's binary
// key exchange requires an Apple FPS certificate private key + device/FairPlay
// CDM and is NOT implemented here). What is implemented:
//
//   * `skd://` URI parsing (asset id + derived/query key id)
//   * user-provided FairPlay certificate (DER/CMS) structural validation
//   * external content-key maps (`kid:key`, `assetId:key`, `skd://...:key`,
//     bare key hex, optional JSON object) via FairPlayExternalKeyProvider
//   * pure-Dart CENC/CBCS fMP4 sample decryption for FairPlay (cbcs) and
//     PlayReady (cenc/cbcs/cens/cbc1) media when the content keys are supplied
//     externally.
//
// This file has no Flutter/FFI dependencies so it is directly unit-testable.

import 'dart:convert';
import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;
import 'cenc_crypto.dart';

const String fairPlayKeyFormat = 'com.apple.streamingkeydelivery';
const String fairPlaySystemId = '94ce86fb-07ff-4f43-adb8-93d2fa968ca2';

/// Parsed identifier carried by an HLS FairPlay `skd://` key URI.
class FairPlaySkdIdentifier {
  final String rawUri;
  final String assetId;
  final String? keyId;
  final Map<String, String> query;

  const FairPlaySkdIdentifier({
    required this.rawUri,
    required this.assetId,
    this.keyId,
    this.query = const {},
  });

  bool get isKeyIdHex => keyId != null;

  @override
  String toString() =>
      'FairPlaySkdIdentifier(assetId="$assetId", keyId=${keyId ?? "null"})';
}

String? _normalizeKidHex(String? value) {
  if (value == null) return null;
  var t = value.trim();
  if (t.isEmpty) return null;
  t = t.replaceAll(RegExp(r'[{}]'), '').replaceAll('-', '');
  if (t.length != 32) return null;
  if (!RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(t)) return null;
  return t.toLowerCase();
}

/// Some DRM headers (notably PlayReady WRMHEADER) encode KIDs as GUIDs in
/// little-endian field order. Return the standard mixed-endian variant.
String guidSwappedKidHex(String hex) {
  final t = hex.replaceAll('-', '').toLowerCase();
  if (t.length != 32) return t;
  final b = hexToBytes(t);
  final swapped = Uint8List.fromList(<int>[
    b[3], b[2], b[1], b[0],
    b[5], b[4],
    b[7], b[6],
    ...b.sublist(8),
  ]);
  return bytesToHex(swapped);
}

/// Parse an HLS FairPlay key URI (`skd://<asset-id>[?kid=...]`).
///
/// Accepts `skd://` case-insensitively and percent-encoded asset ids. The key
/// id is taken from an explicit `kid`/`keyid`/`key_id` query parameter when it
/// is 32 hex digits (or a dashed GUID), or from a 32-hex asset id. Otherwise
/// [FairPlaySkdIdentifier.keyId] is null and only the asset id is known.
FairPlaySkdIdentifier parseSkdUri(String uri) {
  final raw = uri.trim();
  if (!raw.toLowerCase().startsWith('skd://')) {
    throw FormatException('Not a FairPlay skd:// URI: $uri');
  }
  var rest = raw.substring('skd://'.length);
  final fragmentIdx = rest.indexOf('#');
  if (fragmentIdx >= 0) rest = rest.substring(0, fragmentIdx);
  String assetPart = rest;
  String queryPart = '';
  final qIdx = rest.indexOf('?');
  if (qIdx >= 0) {
    assetPart = rest.substring(0, qIdx);
    queryPart = rest.substring(qIdx + 1);
  }
  String decode(String value) {
    try {
      return Uri.decodeComponent(value);
    } catch (_) {
      return value;
    }
  }

  final query = <String, String>{};
  for (final pair in queryPart.split('&')) {
    if (pair.isEmpty) continue;
    final eq = pair.indexOf('=');
    final k = decode(eq >= 0 ? pair.substring(0, eq) : pair);
    final v = decode(eq >= 0 ? pair.substring(eq + 1) : '');
    query[k] = v;
  }
  assetPart = decode(assetPart);
  while (assetPart.startsWith('/')) {
    assetPart = assetPart.substring(1);
  }
  final assetId = assetPart;
  if (assetId.isEmpty) {
    throw FormatException('skd:// URI has no asset id: $uri');
  }
  String? keyId;
  for (final key in const ['kid', 'keyid', 'key_id', 'id']) {
    final candidate = query[key] ?? query[key.toUpperCase()];
    final normalized = _normalizeKidHex(candidate);
    if (normalized != null) {
      keyId = normalized;
      break;
    }
  }
  keyId ??= _normalizeKidHex(assetId);
  return FairPlaySkdIdentifier(
    rawUri: raw,
    assetId: assetId,
    keyId: keyId,
    query: Map.unmodifiable(query),
  );
}

// ---------------------------------------------------------------------------
// FairPlay certificate (DER / CMS SignedData) structural validation
// ---------------------------------------------------------------------------

class FairPlayCertificate {
  final Uint8List bytes;
  final String format; // cms | der
  final bool isCmsSignedData;
  final bool hasFairPlayOid;
  final int oidCount;

  const FairPlayCertificate({
    required this.bytes,
    required this.format,
    required this.isCmsSignedData,
    required this.hasFairPlayOid,
    required this.oidCount,
  });

  int get byteLength => bytes.length;

  @override
  String toString() =>
      'FairPlayCertificate($format, $byteLength bytes, '
      'fairPlayOid=$hasFairPlayOid, oids=$oidCount)';
}

List<int> _encodeDerOid(String oid) {
  final parts = oid.split('.').map((e) => int.parse(e)).toList();
  if (parts.length < 2) throw ArgumentError('invalid OID');
  final out = <int>[parts[0] * 40 + parts[1]];
  for (final raw in parts.sublist(2)) {
    var v = raw;
    final chunk = <int>[v & 0x7f];
    v >>= 7;
    while (v > 0) {
      chunk.insert(0, (v & 0x7f) | 0x80);
      v >>= 7;
    }
    out.addAll(chunk);
  }
  return out;
}

String _decodeDerOid(List<int> content) {
  if (content.isEmpty) return '';
  final first = content[0];
  final parts = <int>[first ~/ 40, first % 40];
  var value = 0;
  for (var i = 1; i < content.length; i++) {
    value = (value << 7) | (content[i] & 0x7f);
    if ((content[i] & 0x80) == 0) {
      parts.add(value);
      value = 0;
    }
  }
  return parts.join('.');
}

class _DerTlv {
  final int tag;
  final int contentStart;
  final int contentEnd;
  final int end;
  const _DerTlv(this.tag, this.contentStart, this.contentEnd, this.end);
}

_DerTlv? _readDerTlv(Uint8List data, int off, int limit) {
  if (off + 2 > limit) return null;
  final tag = data[off];
  var pos = off + 1;
  final firstLen = data[pos++];
  int len;
  if (firstLen < 0x80) {
    len = firstLen;
  } else {
    final n = firstLen & 0x7f;
    if (n == 0 || n > 4 || pos + n > limit) return null;
    len = 0;
    for (var i = 0; i < n; i++) {
      len = (len << 8) | data[pos++];
    }
  }
  if (len < 0 || pos + len > limit) return null;
  return _DerTlv(tag, pos, pos + len, pos + len);
}

void _scanDerOids(
  Uint8List data,
  int start,
  int end,
  int depth,
  Map<String, int> oids, {
  required int maxDepth,
}) {
  if (depth > maxDepth) return;
  var off = start;
  while (off + 2 <= end) {
    final tlv = _readDerTlv(data, off, end);
    if (tlv == null) {
      off++;
      continue;
    }
    if (tlv.tag == 0x06) {
      final oid = _decodeDerOid(data.sublist(tlv.contentStart, tlv.contentEnd));
      if (oid.isNotEmpty) oids[oid] = (oids[oid] ?? 0) + 1;
    } else if ((tlv.tag & 0x20) != 0) {
      _scanDerOids(data, tlv.contentStart, tlv.contentEnd, depth + 1, oids,
          maxDepth: maxDepth);
    }
    if (tlv.end <= off) break;
    off = tlv.end;
  }
}

/// Validate a user-provided FairPlay certificate blob (DER or CMS SignedData).
///
/// No private key is required to inspect the blob; this only verifies that it
/// is structurally valid DER, classifies CMS vs plain DER, and reports whether
/// an Apple FairPlay OID (`1.2.840.113635.100.*`) is present.
FairPlayCertificate parseFairPlayCertificate(Uint8List bytes) {
  if (bytes.isEmpty) {
    throw StateError('FairPlay certificate is empty');
  }
  if (bytes.length < 8) {
    throw StateError('FairPlay certificate too short (${bytes.length} bytes)');
  }
  final top = _readDerTlv(bytes, 0, bytes.length);
  if (top == null) {
    throw StateError('FairPlay certificate is not valid DER (bad TLV)');
  }
  if (top.tag != 0x30) {
    throw StateError(
        'FairPlay certificate must be a DER SEQUENCE (got tag 0x${top.tag.toRadixString(16)})');
  }
  if (top.end != bytes.length) {
    throw StateError(
        'FairPlay certificate has ${bytes.length - top.end} trailing byte(s)');
  }
  if (top.contentEnd - top.contentStart < 8) {
    throw StateError('FairPlay certificate SEQUENCE is too small');
  }
  final oids = <String, int>{};
  _scanDerOids(bytes, top.contentStart, top.contentEnd, 0, oids, maxDepth: 12);
  if (oids.isEmpty) {
    throw StateError('FairPlay certificate contains no DER object identifiers');
  }
  final isCms =
      oids.containsKey('1.2.840.113549.1.7.2') || // id-signedData
      oids.containsKey('1.2.840.113549.1.7.1'); // id-data
  final hasFairPlay = oids.keys.any((o) => o.startsWith('1.2.840.113635.100.'));
  return FairPlayCertificate(
    bytes: Uint8List.fromList(bytes),
    format: isCms ? 'cms' : 'der',
    isCmsSignedData: oids.containsKey('1.2.840.113549.1.7.2'),
    hasFairPlayOid: hasFairPlay,
    oidCount: oids.values.fold<int>(0, (a, b) => a + b),
  );
}

/// Build a synthetic/minimal DER certificate blob for tests and tooling.
/// Not meant for production key exchanges.
Uint8List buildSyntheticFairPlayCertificateDer({
  bool includeCmsSignedData = true,
  bool includeFairPlayOid = true,
}) {
  List<int> derTlv(int tag, List<int> content) {
    final len = content.length;
    final lenBytes = len < 0x80
        ? <int>[len]
        : (len < 0x100
            ? <int>[0x81, len]
            : <int>[0x82, (len >> 8) & 0xff, len & 0xff]);
    return <int>[tag, ...lenBytes, ...content];
  }

  List<int> oid(String value) => derTlv(0x06, _encodeDerOid(value));
  final children = <int>[
    ...oid('1.2.840.113549.1.7.2'),
    if (includeFairPlayOid) ...oid('1.2.840.113635.100.6.1.3'),
    ...derTlv(0x04, List<int>.filled(32, 0xab)),
  ];
  return Uint8List.fromList(derTlv(0x30, children));
}

// ---------------------------------------------------------------------------
// FairPlay key request + external key provider
// ---------------------------------------------------------------------------

class FairPlayKeyRequest {
  final String keyFormat;
  final FairPlaySkdIdentifier? skd;
  final FairPlayCertificate? certificate;
  final String? contentId;

  const FairPlayKeyRequest({
    this.keyFormat = fairPlayKeyFormat,
    this.skd,
    this.certificate,
    this.contentId,
  });

  factory FairPlayKeyRequest.fromSkdUri(
    String uri, {
    FairPlayCertificate? certificate,
    String keyFormat = fairPlayKeyFormat,
  }) {
    final skd = parseSkdUri(uri);
    return FairPlayKeyRequest(
      keyFormat: keyFormat,
      skd: skd,
      certificate: certificate,
      contentId: skd.assetId,
    );
  }

  String? get assetId => skd?.assetId;
  String? get keyId => skd?.keyId;

  Map<String, dynamic> toJson() => {
        'keyFormat': keyFormat,
        if (skd != null) 'uri': skd!.rawUri,
        if (assetId != null) 'assetId': assetId,
        if (keyId != null) 'keyId': keyId,
        if (certificate != null) 'certificateFormat': certificate!.format,
      };

  @override
  String toString() =>
      'FairPlayKeyRequest(assetId=${assetId ?? "?"}, keyId=${keyId ?? "?"})';
}

class FairPlayKeyMapEntry {
  final String identifier;
  final String? kid;
  final String? assetId;
  final String keyHex;
  const FairPlayKeyMapEntry({
    required this.identifier,
    this.kid,
    this.assetId,
    required this.keyHex,
  });

  @override
  String toString() =>
      'FairPlayKeyMapEntry(id=$identifier, kid=${kid ?? "-"}, key=${keyHex.substring(0, 4)}…)';
}

/// External content-key map shared by FairPlay `skd://` and PlayReady KIDs.
///
/// Accepted text formats (one per line/comma/semicolon):
///   * `<kidHexOrGuid>:<keyHex>`           (32/48/64 hex key)
///   * `<assetId>:<keyHex>`                (FairPlay asset id or skd:// URI)
///   * `skd://<assetId>?kid=<kid>:<keyHex>`
///   * `<keyHex>`                          (bare key fallback)
///   * JSON object `{"<kid-or-asset>":"<keyHex>", ...}`
class FairPlayExternalKeyProvider {
  final List<FairPlayKeyMapEntry> entries;
  final List<String> bareKeys;

  const FairPlayExternalKeyProvider({
    this.entries = const [],
    this.bareKeys = const [],
  });

  factory FairPlayExternalKeyProvider.empty() =>
      const FairPlayExternalKeyProvider();

  factory FairPlayExternalKeyProvider.fromText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return FairPlayExternalKeyProvider.empty();
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          final map = <String, String>{};
          decoded.forEach((k, v) => map['$k'] = '$v');
          return FairPlayExternalKeyProvider.fromEntries(map);
        }
      } catch (_) {
        // Fall through to line-based parsing with a clear error below.
      }
    }
    final entries = <FairPlayKeyMapEntry>[];
    final bare = <String>[];
    for (final raw in trimmed.split(RegExp(r'[\n,;]+'))) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#') || line.startsWith('//')) {
        continue;
      }
      final colon = line.lastIndexOf(':');
      final keyCandidate = colon >= 0 ? line.substring(colon + 1) : line;
      final keyHex = _normalizeExternalKeyHex(keyCandidate);
      if (keyHex == null) {
        throw FormatException('Invalid external key line (expected hex key): $line');
      }
      if (colon < 0) {
        bare.add(keyHex);
        continue;
      }
      var ident = line.substring(0, colon).trim();
      if (ident.isEmpty) {
        throw FormatException('External key line has empty identifier: $line');
      }
      String? kid;
      String? assetId;
      if (ident.toLowerCase().startsWith('skd://')) {
        final skd = parseSkdUri(ident);
        assetId = skd.assetId;
        kid = skd.keyId;
      } else {
        kid = _normalizeKidHex(ident);
        if (kid == null) {
          ident = ident.replaceFirst(RegExp(r'^asset:', caseSensitive: false), '');
          assetId = ident;
        }
      }
      entries.add(FairPlayKeyMapEntry(
        identifier: ident,
        kid: kid,
        assetId: assetId,
        keyHex: keyHex,
      ));
    }
    return FairPlayExternalKeyProvider(entries: entries, bareKeys: bare);
  }

  factory FairPlayExternalKeyProvider.fromEntries(Map<String, String> map) {
    final lines = <String>[];
    map.forEach((id, key) => lines.add('$id:$key'));
    return FairPlayExternalKeyProvider.fromText(lines.join('\n'));
  }

  factory FairPlayExternalKeyProvider.fromDrmKeys(List<DrmKey> keys) {
    final entries = <FairPlayKeyMapEntry>[];
    final bare = <String>[];
    for (final k in keys) {
      final keyHex = _normalizeExternalKeyHex(k.key);
      if (keyHex == null) continue;
      final kid = _normalizeKidHex(k.kid);
      if (kid != null) {
        entries.add(FairPlayKeyMapEntry(
            identifier: k.kid, kid: kid, keyHex: keyHex));
      } else if (k.kid.trim().isNotEmpty) {
        final ident = k.kid.trim();
        if (ident.toLowerCase().startsWith('skd://')) {
          final skd = parseSkdUri(ident);
          entries.add(FairPlayKeyMapEntry(
              identifier: ident,
              kid: skd.keyId,
              assetId: skd.assetId,
              keyHex: keyHex));
        } else {
          entries.add(FairPlayKeyMapEntry(
              identifier: ident, assetId: ident, keyHex: keyHex));
        }
      } else {
        bare.add(keyHex);
      }
    }
    return FairPlayExternalKeyProvider(entries: entries, bareKeys: bare);
  }

  bool get isEmpty => entries.isEmpty && bareKeys.isEmpty;
  bool get isNotEmpty => !isEmpty;

  /// Combine two key maps (entries from [other] appended after this one).
  FairPlayExternalKeyProvider mergedWith(FairPlayExternalKeyProvider other) {
    return FairPlayExternalKeyProvider(
      entries: [...entries, ...other.entries],
      bareKeys: [...bareKeys, ...other.bareKeys],
    );
  }

  static String? _normalizeExternalKeyHex(String value) {
    var t = value.trim().replaceFirst(RegExp(r'^0[xX]'), '');
    if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(t)) return null;
    if (t.length != 32 && t.length != 48 && t.length != 64) return null;
    return t.toLowerCase();
  }

  FairPlayKeyMapEntry? _matchKid(String kidHex) {
    final variants = <String>{
      kidHex.toLowerCase(),
      guidSwappedKidHex(kidHex),
    };
    for (final e in entries) {
      if (e.kid != null &&
          (variants.contains(e.kid) || variants.contains(guidSwappedKidHex(e.kid!)))) {
        return e;
      }
    }
    return null;
  }

  FairPlayKeyMapEntry? _matchAsset(String assetId) {
    final a = assetId.toLowerCase();
    final withScheme = 'skd://$a';
    for (final e in entries) {
      if (e.assetId == null) continue;
      final candidate = e.assetId!.toLowerCase();
      if (candidate == a || candidate == withScheme) return e;
    }
    for (final e in entries) {
      if (e.kid != null) continue;
      final ident = e.identifier.toLowerCase();
      if (ident == a || ident == withScheme) return e;
    }
    return null;
  }

  /// Resolve a key id to a [DrmKey] (tries `kid`, then GUID byte-swapped kid).
  DrmKey? resolveKid(String kid) {
    final normalized = _normalizeKidHex(kid);
    if (normalized == null) return null;
    final hit = _matchKid(normalized);
    if (hit == null) return null;
    return DrmKey(kid: normalized, key: hit.keyHex, type: 'CONTENT');
  }

  /// Resolve a FairPlay asset id to a [DrmKey].
  DrmKey? resolveAsset(String assetId) {
    final hit = _matchAsset(assetId);
    if (hit == null) return null;
    final kid = hit.kid ?? _normalizeKidHex(hit.assetId) ?? '';
    return DrmKey(kid: kid, key: hit.keyHex, type: 'CONTENT');
  }

  /// Keys applicable to a FairPlay [request]. Prefers an exact KID match, then
  /// asset-id match, then bare fallback keys.
  List<DrmKey> keysFor(FairPlayKeyRequest request) {
    final out = <DrmKey>[];
    final kid = request.keyId;
    if (kid != null) {
      final direct = resolveKid(kid);
      if (direct != null) out.add(direct);
      // Also try asset lookup if kid was derived from asset id.
      final asset = request.assetId;
      if (asset != null) {
        final assetHit = resolveAsset(asset);
        if (assetHit != null &&
            !out.any((k) => k.key == assetHit.key && k.kid == assetHit.kid)) {
          out.add(assetHit);
        }
      }
    } else if (request.assetId != null) {
      final assetHit = resolveAsset(request.assetId!);
      if (assetHit != null) out.add(assetHit);
    }
    if (out.isEmpty) {
      for (final k in bareKeys) {
        out.add(DrmKey(kid: '', key: k, type: 'CONTENT'));
      }
    }
    return out;
  }

  List<DrmKey> keysForSkdUri(String uri) =>
      keysFor(FairPlayKeyRequest.fromSkdUri(uri));

  List<DrmKey> allKeys() {
    final out = <DrmKey>[];
    final seen = <String>{};
    for (final e in entries) {
      final kid = e.kid ?? _normalizeKidHex(e.assetId) ?? '';
      final sig = '$kid:${e.keyHex}';
      if (seen.add(sig)) {
        out.add(DrmKey(kid: kid, key: e.keyHex, type: 'CONTENT'));
      }
    }
    for (final k in bareKeys) {
      if (seen.add(':${k}')) {
        out.add(DrmKey(kid: '', key: k, type: 'CONTENT'));
      }
    }
    return out;
  }
}

// ---------------------------------------------------------------------------
// Pure-Dart encrypted fMP4 (CENC/CBCS) sample decryption
// ---------------------------------------------------------------------------

class _Box {
  final String type;
  final int start;
  final int bodyStart;
  final int end;
  const _Box(this.type, this.start, this.bodyStart, this.end);
}

String _fourcc(Uint8List data, int off) {
  if (off + 4 > data.length) return '';
  return String.fromCharCodes(data.sublist(off, off + 4));
}

List<_Box> _parseBoxes(Uint8List data, int start, int end) {
  final out = <_Box>[];
  final bd = ByteData.sublistView(data);
  var off = start;
  while (off + 8 <= end && off + 8 <= data.length) {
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
    out.add(_Box(type, off, off + header, off + size));
    off += size;
  }
  return out;
}

class _TrackEncryption {
  String scheme;
  bool isProtected = false;
  int perSampleIvSize = 0;
  String kidHex = '';
  Uint8List? constantIv;
  int cryptBlocks = 0;
  int skipBlocks = 0;

  _TrackEncryption({this.scheme = 'cenc'});
}

class _SampleAux {
  Uint8List? iv;
  List<CencSubsample>? subsamples;
  String? kidHex;
  _SampleAux({this.iv, this.subsamples, this.kidHex});
}

_TrackEncryption? _parseTenc(Uint8List data, _Box box, String? scheme) {
  if (box.bodyStart + 11 > box.end) return null;
  final te = _TrackEncryption();
  if (scheme != null && scheme.isNotEmpty) te.scheme = scheme;
  var p = box.bodyStart + 4;
  if (p + 2 + 2 + 16 > box.end) return null;
  p++;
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
    if (n > 0 && p + n <= box.end) {
      te.constantIv = Uint8List.fromList(data.sublist(p, p + n));
    }
  }
  return te;
}

_TrackEncryption? _parseSinfEncryption(Uint8List data, _Box sinf) {
  String? scheme;
  _TrackEncryption? enc;
  for (final b in _parseBoxes(data, sinf.bodyStart, sinf.end)) {
    if (b.type == 'schm' && b.bodyStart + 8 <= b.end) {
      scheme = _fourcc(data, b.bodyStart + 4).trim().toLowerCase();
    } else if (b.type == 'schi') {
      for (final c in _parseBoxes(data, b.bodyStart, b.end)) {
        if (c.type == 'tenc' || c.type == 'tenv') {
          enc = _parseTenc(data, c, scheme);
        }
      }
    }
  }
  if (enc != null && scheme != null && scheme.isNotEmpty) enc.scheme = scheme;
  return enc;
}

_TrackEncryption? _findEntryEncryption(Uint8List data, _Box entry) {
  final bd = ByteData.sublistView(data);
  // Fast path: child boxes directly after the 8-byte SampleEntry header.
  if (entry.bodyStart + 8 <= entry.end) {
    for (final child in _parseBoxes(data, entry.bodyStart + 8, entry.end)) {
      if (child.type == 'sinf') {
        final enc = _parseSinfEncryption(data, child);
        if (enc != null) return enc;
      }
    }
  }
  // Visual/audio sample entries have fixed fields before child boxes; scan for
  // a valid `sinf` box header within this sample entry.
  for (var i = entry.bodyStart + 8; i + 8 <= entry.end; i++) {
    if (data[i] == 0x73 &&
        data[i + 1] == 0x69 &&
        data[i + 2] == 0x6e &&
        data[i + 3] == 0x66) {
      final start = i - 4;
      if (start < entry.start) continue;
      final sz = bd.getUint32(start);
      if (sz >= 16 && start + sz <= entry.end) {
        final enc = _parseSinfEncryption(
            data, _Box('sinf', start, start + 8, start + sz));
        if (enc != null) return enc;
      }
    }
  }
  return null;
}

Map<int, _TrackEncryption?> _parseTrackEncryptions(Uint8List data, _Box moov) {
  final tracks = <int, _TrackEncryption?>{};
  final bd = ByteData.sublistView(data);
  for (final trak in _parseBoxes(data, moov.bodyStart, moov.end)) {
    if (trak.type != 'trak') continue;
    int? trackId;
    _TrackEncryption? enc;
    for (final box in _parseBoxes(data, trak.bodyStart, trak.end)) {
      if (box.type == 'tkhd' && box.bodyStart + 20 <= box.end) {
        final version = data[box.bodyStart];
        final off = box.bodyStart + (version == 1 ? 20 : 12);
        if (off + 4 <= box.end) trackId = bd.getUint32(off);
      } else if (box.type == 'mdia') {
        for (final m in _parseBoxes(data, box.bodyStart, box.end)) {
          if (m.type != 'minf') continue;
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
                enc ??= _findEntryEncryption(data, entry);
              }
            }
          }
        }
      }
    }
    if (trackId != null) tracks[trackId] = enc;
  }
  return tracks;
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
    if (base < 0 || p + size > data.length) break;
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

_TrackEncryption? _parseSeigEntry(
    Uint8List bytes, int start, int end, String scheme) {
  if (start + 20 > end) return null;
  var p = start;
  p++;
  final pattern = bytes[p++];
  final te = _TrackEncryption(scheme: scheme)
    ..cryptBlocks = (pattern >> 4) & 0x0f
    ..skipBlocks = pattern & 0x0f;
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

List<_TrackEncryption> _parseSgpdSeig(
    Uint8List data, _Box box, String scheme) {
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

List<int> _parseSbgpSeig(
    Uint8List data, _Box box, int sampleCount) {
  final bd = ByteData.sublistView(data);
  if (box.bodyStart + 12 > box.end) return List<int>.filled(sampleCount, 0);
  final version = data[box.bodyStart];
  var p = box.bodyStart + 4;
  if (_fourcc(data, p) != 'seig') return List<int>.filled(sampleCount, 0);
  p += 4;
  if (version == 1) p += 4;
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

class Fmp4DecryptionResult {
  final Uint8List bytes;
  final int decryptedSamples;
  final int encryptedTrackCount;
  final Set<String> schemes;
  final Set<String> trackKids;

  const Fmp4DecryptionResult({
    required this.bytes,
    required this.decryptedSamples,
    required this.encryptedTrackCount,
    required this.schemes,
    required this.trackKids,
  });

  bool get encrypted => decryptedSamples > 0;
}

String _normalizeSampleKid(String kid) {
  var t = kid.trim().replaceFirst(RegExp(r'^0[xX]'), '').replaceAll('-', '');
  if (t.isNotEmpty && t.length < 32) t = t.padLeft(32, '0');
  return t.toLowerCase();
}

/// Decrypt encrypted samples in a fragmented MP4 (init + concatenated
/// moof/mdat segments) using externally supplied content keys.
///
/// Supports cenc/cens (AES-CTR), cbcs (AES-CBC pattern, FairPlay) and cbc1,
/// per-sample or constant IVs, senc or saiz/saio auxiliary info, and
/// sgpd/sbgp `seig` key rotation groups. Returns a copy with decrypted sample
/// bytes at the same offsets (container boxes are preserved).
Fmp4DecryptionResult decryptCencFmp4WithKeys(
  Uint8List data,
  List<DrmKey> keys, {
  bool requireEncryptedSamples = true,
}) {
  if (keys.isEmpty) {
    throw StateError('No external content keys provided for fMP4 decryption');
  }
  final keyLookup = <String, Uint8List>{};
  for (final k in keys) {
    final keyHex = k.key.trim().replaceFirst(RegExp(r'^0[xX]'), '');
    if (keyHex.isEmpty) continue;
    Uint8List keyBytes;
    try {
      keyBytes = hexToBytes(keyHex);
    } catch (_) {
      continue;
    }
    final kid = _normalizeSampleKid(k.kid);
    if (kid.isNotEmpty) {
      keyLookup[kid] = keyBytes;
      keyLookup[guidSwappedKidHex(kid)] = keyBytes;
    } else {
      keyLookup[''] = keyBytes;
    }
  }
  if (keyLookup.isEmpty) {
    throw StateError('External content keys are malformed (not hex)');
  }
  final singleKey = keyLookup.length == 1 ? keyLookup.values.first : null;

  Uint8List resolveKey(String kidHex) {
    final kid = _normalizeSampleKid(kidHex);
    if (kid.isNotEmpty) {
      final direct = keyLookup[kid];
      if (direct != null) return direct;
      final swapped = keyLookup[guidSwappedKidHex(kid)];
      if (swapped != null) return swapped;
    }
    final emptyKey = keyLookup[''];
    if (emptyKey != null && (kid.isEmpty || keyLookup.length == 1)) {
      return emptyKey;
    }
    if (singleKey != null) return singleKey;
    throw StateError(
        'No external key matches KID ${kid.isEmpty ? "(unknown)" : kid}; '
        'available=${keyLookup.keys.where((k) => k.isNotEmpty).toSet().join(",")}');
  }

  final top = _parseBoxes(data, 0, data.length);
  _Box? moov;
  for (final b in top) {
    if (b.type == 'moov') {
      moov = b;
      break;
    }
  }
  if (moov == null) {
    throw StateError('fMP4 decryption failed: no moov box found');
  }
  final trackCrypto = _parseTrackEncryptions(data, moov);
  final output = Uint8List.fromList(data);
  final bd = ByteData.sublistView(data);
  var decryptedSamples = 0;
  var encryptedTracks = 0;
  final schemes = <String>{};
  final trackKids = <String>{};
  for (final enc in trackCrypto.values) {
    if (enc != null && enc.isProtected) {
      encryptedTracks++;
      schemes.add(enc.scheme);
      if (enc.kidHex.isNotEmpty) trackKids.add(enc.kidHex);
    }
  }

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
      int? defaultSize;
      var defaultBaseIsMoof = false;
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
              if ((flags & 0x08) != 0) p += 4; // default duration
              if ((flags & 0x10) != 0 && p + 4 <= b.end) {
                defaultSize = bd.getUint32(p);
                p += 4;
              }
              if ((flags & 0x20) != 0) p += 4;
              defaultBaseIsMoof = (flags & 0x020000) != 0;
            }
            break;
          case 'trun':
            truns.add(b);
            break;
          case 'senc':
            sencBox = b;
            break;
          case 'uuid':
            // PIFF SampleEncryptionBox uuid a2394f52-5a9b-4f14-a244-6c427c648df4
            if (b.bodyStart + 16 <= b.end &&
                bytesToHex(data.sublist(b.bodyStart, b.bodyStart + 16)) ==
                    'a2394f525a9b4f14a2446c427c648df4') {
              sencBox ??= _Box('senc', b.start, b.bodyStart + 16, b.end);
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
      if (tfTrack == null) continue;
      final trackEnc = trackCrypto[tfTrack];
      final scheme = trackEnc?.scheme ?? 'cenc';

      var nextDataOffset = mdat?.bodyStart ?? moof.end;
      final sampleRanges = <_SampleRange>[];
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
        if ((flags & 0x004) != 0 && p + 4 <= trun.end) p += 4;
        int pos;
        if (dataOffset != null) {
          final base = baseDataOffset ??
              ((defaultBaseIsMoof || baseDataOffset == null)
                  ? moof.start
                  : moof.start);
          pos = base + dataOffset;
        } else {
          pos = nextDataOffset;
        }
        for (var i = 0; i < count; i++) {
          if ((flags & 0x100) != 0) {
            if (p + 4 <= trun.end) p += 4;
          }
          int size;
          if ((flags & 0x200) != 0 && p + 4 <= trun.end) {
            size = bd.getUint32(p);
            p += 4;
          } else {
            size = defaultSize ?? 0;
          }
          if ((flags & 0x400) != 0) {
            if (p + 4 <= trun.end) p += 4;
          }
          if ((flags & 0x800) != 0) {
            if (p + 4 <= trun.end) p += 4;
          }
          sampleRanges.add(_SampleRange(pos, size));
          pos += size;
        }
        nextDataOffset = pos;
      }
      if (sampleRanges.isEmpty) continue;

      List<_SampleAux>? aux;
      _Box? effectiveSenc = sencBox;
      if (effectiveSenc != null) {
        aux = _parseSenc(data, effectiveSenc, trackEnc,
            expectedSampleCount: sampleRanges.length);
      }
      if ((aux == null || aux.isEmpty) && saizBox != null && saioBox != null) {
        final saiz = _parseSaiz(data, saizBox);
        final offsets = _parseSaio(data, saioBox);
        if (saiz != null && offsets != null && offsets.isNotEmpty) {
          final ivSize = trackEnc?.perSampleIvSize ?? 0;
          final total = saiz.sizes.fold<int>(0, (a, b) => a + b);
          for (final base in [moof.start + offsets.first, offsets.first]) {
            if (base < 0 || base + total > data.length) continue;
            final parsed = _parseAuxRecords(data, base, saiz.sizes, ivSize);
            if (parsed.isNotEmpty) {
              aux = parsed;
              break;
            }
          }
        }
      }

      List<_TrackEncryption>? seigEntries;
      List<int>? seigGroups;
      if (sgpdBox != null) {
        seigEntries = _parseSgpdSeig(data, sgpdBox, scheme);
      }
      if (sbgpBox != null && seigEntries != null) {
        seigGroups = _parseSbgpSeig(data, sbgpBox, sampleRanges.length);
      }

      for (var i = 0; i < sampleRanges.length; i++) {
        final rs = sampleRanges[i];
        if (rs.size <= 0 || rs.pos < 0 || rs.pos + rs.size > data.length) {
          continue;
        }
        _SampleAux? sampleAux =
            (aux != null && i < aux.length) ? aux[i] : null;
        _TrackEncryption? enc = trackEnc;
        if (seigGroups != null &&
            seigEntries != null &&
            i < seigGroups.length &&
            seigGroups[i] > 0 &&
            seigGroups[i] <= seigEntries.length) {
          enc = seigEntries[seigGroups[i] - 1];
        } else if (seigEntries != null &&
            seigEntries.length == sampleRanges.length) {
          enc = seigEntries[i];
        }
        if (enc == null || !enc.isProtected) continue;
        final iv = sampleAux?.iv ?? enc.constantIv;
        if (iv == null || iv.isEmpty) {
          throw StateError(
              'Encrypted sample $i (track $tfTrack) has no IV '
              '(perSampleIvSize=${enc.perSampleIvSize})');
        }
        final sampleKid = sampleAux?.kidHex ?? enc.kidHex;
        final key = resolveKey(sampleKid);
        final sampleScheme = enc.scheme.isNotEmpty ? enc.scheme : scheme;
        final payload =
            Uint8List.fromList(data.sublist(rs.pos, rs.pos + rs.size));
        Uint8List decrypted;
        try {
          decrypted = cencDecryptSample(
            key: key,
            iv: iv,
            data: payload,
            scheme: sampleScheme,
            subsamples: sampleAux?.subsamples ?? const [],
            cryptBlocks: enc.cryptBlocks,
            skipBlocks: enc.skipBlocks,
          );
        } catch (e) {
          throw StateError(
              'CENC sample $i decryption failed (scheme=$sampleScheme kid=$sampleKid): $e');
        }
        if (decrypted.length != payload.length) {
          throw StateError(
              'CENC sample $i scheme=$sampleScheme changed sample length '
              '(${payload.length} -> ${decrypted.length}); in-place fMP4 '
              'rewrite not supported for shrinking CBC1 samples');
        }
        output.setAll(rs.pos, decrypted);
        decryptedSamples++;
        schemes.add(sampleScheme);
      }
    }
  }

  if (requireEncryptedSamples && decryptedSamples == 0) {
    throw StateError(
        'No encrypted CENC/CBCS fMP4 samples found to decrypt '
        '(tracks=${trackCrypto.length}, encryptedTracks=$encryptedTracks)');
  }
  return Fmp4DecryptionResult(
    bytes: output,
    decryptedSamples: decryptedSamples,
    encryptedTrackCount: encryptedTracks,
    schemes: schemes,
    trackKids: trackKids,
  );
}

class _SampleRange {
  final int pos;
  final int size;
  const _SampleRange(this.pos, this.size);
}

/// FairPlay fMP4 (SAMPLE-AES / cbcs) decryption with external content keys.
/// Apple's FairPlay binary key exchange is not implemented; keys must be
/// supplied out of band (e.g. from a FairPlay key server / external tool).
Fmp4DecryptionResult decryptFairPlayFmp4WithKeys(
  Uint8List data,
  List<DrmKey> keys, {
  String? skdUri,
}) {
  final result = decryptCencFmp4WithKeys(data, keys);
  if (result.schemes.isNotEmpty &&
      !result.schemes.every((s) => s == 'cbcs' || s == 'cenc')) {
    // cenc is tolerated for SAMPLE-AES-CTR-like FairPlay variants; anything
    // else is still returned but noted via result.schemes.
  }
  return result;
}

/// FairPlay external-key convenience used by the downloader.
FairPlayKeyRequest? fairPlayKeyRequestForPlaylistUri(
  String uri, {
  FairPlayCertificate? certificate,
}) {
  final trimmed = uri.trim();
  if (!trimmed.toLowerCase().startsWith('skd://')) return null;
  return FairPlayKeyRequest.fromSkdUri(trimmed, certificate: certificate);
}

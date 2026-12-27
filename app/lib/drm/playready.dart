// PlayReady / PRM (PlayReady Rights Management) header and external-key
// support.
//
// PlayReady's content keys are normally delivered through a PlayReady license
// server and a sealed CDM (SL2000/SL3000). This file does not implement
// PlayReady license acquisition. It parses the metadata needed to work with
// externally supplied content keys:
//
//   * PSSH boxes / PlayReady system id (`9a04f079-9840-4286-ab92-e65be0885f95`)
//   * PlayReady Object (PRO) records (little-endian header, UTF-16LE
//     WRMHEADER XML), extracting `<KID>` values (base64 or hex/GUID)
//   * DASH `ContentProtection` (`<mspr:pro>`, `<cenc:pssh>`,
//     `cenc:default_KID`) and HLS `KEYFORMAT="com.microsoft.playready"`
//   * external key maps shared with FairPlay (`kid:key` / `assetId:key`)
//
// Decryption of PlayReady fMP4 (CENC AES-CTR or CBCS AES-CBC) with supplied
// keys is done by `decryptCencFmp4WithKeys` in fairplay.dart / FFmpeg.

import 'dart:convert';
import 'dart:typed_data';

import 'cenc_crypto.dart';
import 'fairplay.dart';

const String playReadySystemId = '9a04f079-9840-4286-ab92-e65be0885f95';
const String playReadyKeyFormat = 'com.microsoft.playready';
const String widevineSystemId = 'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed';

String normalizePlayReadyKid(String value) {
  var t = value.trim();
  if (t.isEmpty) return '';
  // Hex / GUID form.
  var hex = t.replaceAll(RegExp(r'[{}]'), '').replaceAll('-', '');
  if (hex.length == 32 && RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(hex)) {
    return hex.toLowerCase();
  }
  // Base64 form (16-byte KID).
  try {
    final b = base64Decode(t);
    if (b.length == 16) return bytesToHex(b);
  } catch (_) {
    // Not base64.
  }
  return '';
}

class PlayReadyRecord {
  final int type;
  final Uint8List data;
  const PlayReadyRecord(this.type, this.data);
}

class PlayReadyObject {
  final List<PlayReadyRecord> records;
  final List<String> keyIds;
  final List<String> headers;
  final String? licenseUrl;

  const PlayReadyObject({
    required this.records,
    required this.keyIds,
    this.headers = const [],
    this.licenseUrl,
  });

  bool get isEmpty => records.isEmpty && keyIds.isEmpty;
}

String _decodeUtf16Le(Uint8List data, {int start = 0}) {
  var off = start;
  final units = <int>[];
  while (off + 1 < data.length) {
    final unit = data[off] | (data[off + 1] << 8);
    if (units.isEmpty && unit == 0xFEFF) {
      off += 2;
      continue;
    }
    if (unit != 0) units.add(unit);
    off += 2;
  }
  if (units.isEmpty) {
    return latin1.decode(data, allowInvalid: true);
  }
  return String.fromCharCodes(units);
}

String _decodeMaybeUtf16Le(Uint8List data) {
  if (data.length >= 2 && data[0] == 0xff && data[1] == 0xfe) {
    return _decodeUtf16Le(data, start: 2);
  }
  // Heuristic: ASCII XML encoded as UTF-16LE has NUL bytes on odd positions.
  final limit = data.length < 1024 ? data.length : 1024;
  var oddNuls = 0;
  var pairs = 0;
  for (var i = 0; i + 1 < limit; i += 2) {
    pairs++;
    if (data[i + 1] == 0) oddNuls++;
  }
  if (limit >= 4 && pairs > 0 && oddNuls * 2 >= pairs) {
    return _decodeUtf16Le(data);
  }
  try {
    return utf8.decode(data);
  } catch (_) {
    return latin1.decode(data, allowInvalid: true);
  }
}

List<String> _extractXmlValues(String xml, String tag) {
  final out = <String>[];
  final re = RegExp(
    '<$tag(?:\\s[^>]*)?>\\s*([^<]*?)\\s*</$tag>',
    caseSensitive: false,
  );
  for (final m in re.allMatches(xml)) {
    final v = m.group(1)?.trim() ?? '';
    if (v.isNotEmpty) out.add(v);
  }
  return out;
}

List<String> _kidsFromHeaderText(String xml) {
  final out = <String>[];
  void addKid(String raw) {
    final kid = normalizePlayReadyKid(raw);
    if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
  }

  for (final v in _extractXmlValues(xml, 'KID')) {
    addKid(v);
  }
  if (out.isEmpty) {
    // Bare GUIDs anywhere in the header.
    final re = RegExp(
      r'\{?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}?',
    );
    for (final m in re.allMatches(xml)) {
      addKid(m.group(0)!);
    }
  }
  return out;
}

/// Parse a PlayReady Object (PRO): 4-byte LE total length, 2-byte LE record
/// count, then records of (u16 LE type, u16 LE length, data).
PlayReadyObject parsePlayReadyObject(Uint8List data) {
  if (data.length < 6) {
    throw StateError('PlayReady Object too short (${data.length} bytes)');
  }
  final bd = ByteData.sublistView(data);
  final totalLen = bd.getUint32(0, Endian.little);
  final recordCount = bd.getUint16(4, Endian.little);
  if (totalLen < 6 || totalLen > data.length) {
    throw StateError(
        'PlayReady Object length header $totalLen exceeds ${data.length} bytes');
  }
  final records = <PlayReadyRecord>[];
  final keyIds = <String>[];
  final headers = <String>[];
  String? licenseUrl;
  var off = 6;
  for (var i = 0; i < recordCount; i++) {
    if (off + 4 > totalLen) {
      throw StateError('PlayReady Object record $i header truncated');
    }
    final type = bd.getUint16(off, Endian.little);
    final len = bd.getUint16(off + 2, Endian.little);
    off += 4;
    if (off + len > totalLen) {
      throw StateError('PlayReady Object record $i data truncated');
    }
    final rec = Uint8List.fromList(data.sublist(off, off + len));
    off += len;
    records.add(PlayReadyRecord(type, rec));
    final text = _decodeMaybeUtf16Le(rec).trim();
    if (text.isNotEmpty) {
      if (type == 1) {
        headers.add(text);
        for (final kid in _kidsFromHeaderText(text)) {
          if (!keyIds.contains(kid)) keyIds.add(kid);
        }
        final laUrl = _extractXmlValues(text, 'LA_URL');
        if (laUrl.isNotEmpty) licenseUrl ??= laUrl.first;
      } else if (type == 2) {
        // License Server record is a plain UTF-16LE URL.
        final url = text.replaceAll(RegExp(r'[\u0000\s]+'), '');
        if (url.startsWith('http')) licenseUrl ??= url;
      } else {
        for (final kid in _kidsFromHeaderText(text)) {
          if (!keyIds.contains(kid)) keyIds.add(kid);
        }
      }
    }
  }
  return PlayReadyObject(
    records: records,
    keyIds: keyIds,
    headers: headers,
    licenseUrl: licenseUrl,
  );
}

/// Build a PlayReady Object around a UTF-16LE WRMHEADER XML string (used by
/// tests and synthetic fixtures).
Uint8List buildPlayReadyObject({
  required String xml,
  String? licenseUrl,
  bool littleEndianGuidBase64 = false,
}) {
  final records = <List<int>>[];
  List<int> utf16le(String s) {
    final out = <int>[];
    for (final unit in s.codeUnits) {
      out.add(unit & 0xff);
      out.add((unit >> 8) & 0xff);
    }
    return out;
  }

  final header = utf16le(xml);
  final rec1 = <int>[
    1, 0, // type = Rights Management Header
    header.length & 0xff, (header.length >> 8) & 0xff,
    ...header,
  ];
  records.add(rec1);
  if (licenseUrl != null && licenseUrl.isNotEmpty) {
    final url = utf16le(licenseUrl);
    records.add(<int>[
      2, 0,
      url.length & 0xff, (url.length >> 8) & 0xff,
      ...url,
    ]);
  }
  final body = <int>[];
  for (final r in records) {
    body.addAll(r);
  }
  // littleEndianGuidBase64 parameter kept for API symmetry; KID encoding is
  // controlled by the caller-supplied XML.
  assert(littleEndianGuidBase64 || !littleEndianGuidBase64);
  final total = 6 + body.length;
  return Uint8List.fromList(<int>[
    total & 0xff, (total >> 8) & 0xff, // total length LE (u16)
    0, 0, // reserved
    records.length & 0xff, (records.length >> 8) & 0xff,
    ...body,
  ]);
}

class DrmPsshBox {
  final String systemId;
  final String systemName;
  final int version;
  final List<String> keyIds;
  final Uint8List initData;
  final Uint8List raw;
  const DrmPsshBox({
    required this.systemId,
    required this.systemName,
    required this.version,
    required this.keyIds,
    required this.initData,
    required this.raw,
  });

  bool get isPlayReady => systemId == playReadySystemId;
  bool get isWidevine => systemId == widevineSystemId;
  bool get isFairPlay => systemId == fairPlaySystemId;
}

String _uuidFromBytes(Uint8List data, int off) {
  String h(int start, int len) =>
      bytesToHex(data.sublist(off + start, off + start + len));
  return '${h(0, 4)}-${h(4, 2)}-${h(6, 2)}-${h(8, 2)}-${h(10, 6)}';
}

String _systemName(String id) {
  switch (id.toLowerCase()) {
    case widevineSystemId:
      return 'Widevine';
    case playReadySystemId:
      return 'PlayReady';
    case fairPlaySystemId:
      return 'FairPlay';
    default:
      return 'Unknown';
  }
}

/// Parse one MP4 `pssh` box. For PlayReady, the PlayReady Object in init data
/// (or v1 KIDs) is parsed to extract key IDs.
DrmPsshBox parsePsshBox(Uint8List data) {
  if (data.length < 32 || String.fromCharCodes(data.sublist(4, 8)) != 'pssh') {
    throw StateError('Not a pssh box');
  }
  final bd = ByteData.sublistView(data);
  final size = bd.getUint32(0);
  final full = (size == 0 || size > data.length) ? data.length : size;
  final version = data[8];
  final systemId = _uuidFromBytes(data, 12);
  var off = 28;
  final keyIds = <String>[];
  if (version > 0) {
    if (off + 4 > full) throw StateError('Truncated pssh key id count');
    final count = bd.getUint32(off);
    off += 4;
    for (var i = 0; i < count; i++) {
      if (off + 16 > full) throw StateError('Truncated pssh key ids');
      keyIds.add(bytesToHex(data.sublist(off, off + 16)));
      off += 16;
    }
  }
  if (off + 4 > full) throw StateError('Truncated pssh init data size');
  final initLen = bd.getUint32(off);
  off += 4;
  if (off + initLen > full) throw StateError('Truncated pssh init data');
  final initData = Uint8List.fromList(data.sublist(off, off + initLen));
  if (systemId == playReadySystemId && initData.isNotEmpty) {
    try {
      final pro = parsePlayReadyObject(initData);
      for (final kid in pro.keyIds) {
        if (!keyIds.contains(kid)) keyIds.add(kid);
      }
    } catch (_) {
      // Some PlayReady PSSH payloads are not PRO; keep v1 KIDs.
    }
  }
  return DrmPsshBox(
    systemId: systemId,
    systemName: _systemName(systemId),
    version: version,
    keyIds: keyIds,
    initData: initData,
    raw: Uint8List.fromList(data.sublist(0, full)),
  );
}

bool _isContainer(String type) => const {
      'moov',
      'trak',
      'mdia',
      'minf',
      'stbl',
      'moof',
      'traf',
      'mvex',
      'sinf',
    }.contains(type);

List<DrmPsshBox> extractPsshBoxesFromBytes(Uint8List data) {
  final out = <DrmPsshBox>[];
  void scan(int start, int end, int depth) {
    if (depth > 12) return;
    final bd = ByteData.sublistView(data);
    var off = start;
    while (off + 8 <= end) {
      var size = bd.getUint32(off);
      final type = String.fromCharCodes(data.sublist(off + 4, off + 8));
      var header = 8;
      if (size == 1) {
        if (off + 16 > end) break;
        size = bd.getUint64(off + 8);
        header = 16;
      } else if (size == 0) {
        size = end - off;
      }
      if (size < header || off + size > end) break;
      if (type == 'pssh') {
        try {
          out.add(parsePsshBox(Uint8List.sublistView(data, off, off + size)));
        } catch (_) {}
      } else if (_isContainer(type)) {
        scan(off + header, off + size, depth + 1);
      }
      off += size;
    }
  }

  scan(0, data.length, 0);
  return out;
}

class PlayReadyManifestInfo {
  final bool present;
  final List<String> keyIds;
  final List<PlayReadyObject> objects;
  final List<DrmPsshBox> psshBoxes;
  final Uint8List? pro;
  final String? licenseUrl;

  const PlayReadyManifestInfo({
    required this.present,
    this.keyIds = const [],
    this.objects = const [],
    this.psshBoxes = const [],
    this.pro,
    this.licenseUrl,
  });
}

/// Parse PlayReady protection metadata from a DASH MPD.
PlayReadyManifestInfo parsePlayReadyFromMpd(String mpd) {
  final lower = mpd.toLowerCase();
  final present = lower.contains(playReadySystemId) ||
      lower.contains('mspr:pro') ||
      lower.contains('com.microsoft.playready') ||
      lower.contains('playready');
  final keyIds = <String>[];
  final objects = <PlayReadyObject>[];
  final psshBoxes = <DrmPsshBox>[];
  Uint8List? proBytes;
  String? licenseUrl;

  void addKids(Iterable<String> kids) {
    for (final kid in kids) {
      if (kid.isNotEmpty && !keyIds.contains(kid)) keyIds.add(kid);
    }
  }

  // <mspr:pro> base64 PlayReady Objects.
  for (final m in RegExp(
    r'<(?:[A-Za-z0-9_]+:)?pro\b[^>]*>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?pro>',
    caseSensitive: false,
  ).allMatches(mpd)) {
    final b64 = m.group(1)!.replaceAll(RegExp(r'\s+'), '');
    if (b64.isEmpty) continue;
    try {
      final bytes = base64Decode(b64);
      proBytes ??= bytes;
      final obj = parsePlayReadyObject(bytes);
      objects.add(obj);
      addKids(obj.keyIds);
      licenseUrl ??= obj.licenseUrl;
    } catch (_) {
      // Ignore malformed PRO chunks but keep scanning other blocks.
    }
  }

  // ContentProtection blocks referencing PlayReady (or carrying mspr:pro).
  final cpBlocks = RegExp(
    r'<ContentProtection\b[^>]*>[\s\S]*?</ContentProtection>',
    caseSensitive: false,
  );
  for (final cp in cpBlocks.allMatches(mpd)) {
    final block = cp.group(0)!;
    final blockLower = block.toLowerCase();
    final isPlayReady = blockLower.contains(playReadySystemId) ||
        blockLower.contains('mspr:pro') ||
        blockLower.contains('com.microsoft.playready');
    if (!isPlayReady) continue;
    for (final psshMatch in RegExp(
      r'<(?:[A-Za-z0-9_]+:)?pssh\b[^>]*>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?pssh>',
      caseSensitive: false,
    ).allMatches(block)) {
      final b64 = psshMatch.group(1)!.replaceAll(RegExp(r'\s+'), '');
      if (b64.isEmpty) continue;
      try {
        final bytes = base64Decode(b64);
        final box = parsePsshBox(bytes);
        psshBoxes.add(box);
        addKids(box.keyIds);
        if (box.isPlayReady && box.initData.isNotEmpty) {
          proBytes ??= box.initData;
          try {
            final obj = parsePlayReadyObject(box.initData);
            objects.add(obj);
            addKids(obj.keyIds);
            licenseUrl ??= obj.licenseUrl;
          } catch (_) {}
        }
      } catch (_) {}
    }
    for (final url in RegExp(r'''https?://[^<\s"']+''').allMatches(block)) {
      licenseUrl ??= url.group(0);
    }
  }

  // Also scan any pssh boxes outside ContentProtection blocks for PlayReady.
  for (final psshMatch in RegExp(
    r'<(?:[A-Za-z0-9_]+:)?pssh\b[^>]*>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?pssh>',
    caseSensitive: false,
  ).allMatches(mpd)) {
    final b64 = psshMatch.group(1)!.replaceAll(RegExp(r'\s+'), '');
    if (b64.isEmpty) continue;
    try {
      final box = parsePsshBox(base64Decode(b64));
      if (!box.isPlayReady) continue;
      if (!psshBoxes.any((b) => bytesToHex(b.raw) == bytesToHex(box.raw))) {
        psshBoxes.add(box);
      }
      addKids(box.keyIds);
      if (box.initData.isNotEmpty) {
        proBytes ??= box.initData;
        try {
          final obj = parsePlayReadyObject(box.initData);
          objects.add(obj);
          addKids(obj.keyIds);
          licenseUrl ??= obj.licenseUrl;
        } catch (_) {}
      }
    } catch (_) {}
  }

  // cenc:default_KID attributes are useful when no PRO carries KIDs.
  for (final m in RegExp(
    r'''default_KID\s*=\s*["']([0-9a-fA-F-]+)["']''',
    caseSensitive: false,
  ).allMatches(mpd)) {
    final kid = normalizePlayReadyKid(m.group(1)!);
    if (kid.isNotEmpty && !keyIds.contains(kid)) keyIds.add(kid);
  }

  return PlayReadyManifestInfo(
    present: present,
    keyIds: keyIds,
    objects: objects,
    psshBoxes: psshBoxes,
    pro: proBytes,
    licenseUrl: licenseUrl,
  );
}

class PlayReadyKeyUriInfo {
  final String rawUri;
  final bool isLicenseServer;
  final List<PlayReadyObject> objects;
  final List<DrmPsshBox> psshBoxes;
  final List<String> keyIds;
  final Uint8List? bytes;

  const PlayReadyKeyUriInfo({
    required this.rawUri,
    this.isLicenseServer = false,
    this.objects = const [],
    this.psshBoxes = const [],
    this.keyIds = const [],
    this.bytes,
  });

  bool get hasKeyIds => keyIds.isNotEmpty;
}

Uint8List? _decodeBase64Lenient(String text) {
  var t = text.replaceAll(RegExp(r'\s+'), '');
  t = t.replaceAll('-', '+').replaceAll('_', '/');
  while (t.length % 4 != 0) {
    t += '=';
  }
  try {
    return Uint8List.fromList(base64Decode(t));
  } catch (_) {
    return null;
  }
}

/// Parse an HLS PlayReady `EXT-X-KEY` URI. Handles:
///   * `data:...;base64,<PRO or PSSH>` data URIs
///   * bare base64 PlayReady Objects
///   * a license server URL (`https://...`) which yields keyIds == [] with a
///     clear `isLicenseServer` flag (no license exchange implemented).
PlayReadyKeyUriInfo parsePlayReadyKeyUri(String uri) {
  final raw = uri.trim();
  final lower = raw.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return PlayReadyKeyUriInfo(rawUri: raw, isLicenseServer: true);
  }
  Uint8List? payload;
  if (lower.startsWith('data:')) {
    final comma = raw.indexOf(',');
    if (comma < 0) {
      throw StateError('Malformed PlayReady data URI (no comma)');
    }
    final header = lower.substring(0, comma);
    final body = raw.substring(comma + 1);
    if (header.contains(';base64')) {
      payload = _decodeBase64Lenient(body);
    } else {
      payload = Uint8List.fromList(utf8.encode(Uri.decodeComponent(body)));
    }
  } else if (raw.startsWith('<')) {
    payload = Uint8List.fromList(utf8.encode(raw));
  } else {
    payload = _decodeBase64Lenient(raw);
  }
  if (payload == null || payload.isEmpty) {
    throw StateError('PlayReady KEY URI does not contain decodable data');
  }
  final keyIds = <String>[];
  final objects = <PlayReadyObject>[];
  final psshBoxes = <DrmPsshBox>[];
  if (payload.length >= 12 && String.fromCharCodes(payload.sublist(4, 8)) == 'pssh') {
    final box = parsePsshBox(payload);
    psshBoxes.add(box);
    for (final k in box.keyIds) {
      if (!keyIds.contains(k)) keyIds.add(k);
    }
  } else if (payload.isNotEmpty && payload[0] == 0x30) {
    // Could be CMS/der or arbitrary; fall through to XML/PRO attempt.
    try {
      final obj = parsePlayReadyObject(payload);
      objects.add(obj);
      for (final k in obj.keyIds) {
        if (!keyIds.contains(k)) keyIds.add(k);
      }
    } catch (_) {}
  } else {
    try {
      final obj = parsePlayReadyObject(payload);
      objects.add(obj);
      for (final k in obj.keyIds) {
        if (!keyIds.contains(k)) keyIds.add(k);
      }
    } catch (_) {
      final text = _decodeMaybeUtf16Le(payload);
      for (final k in _kidsFromHeaderText(text)) {
        if (!keyIds.contains(k)) keyIds.add(k);
      }
    }
  }
  return PlayReadyKeyUriInfo(
    rawUri: raw,
    objects: objects,
    psshBoxes: psshBoxes,
    keyIds: keyIds,
    bytes: payload,
  );
}

/// Resolve PlayReady external keys for a set of KIDs from a key map/provider.
/// Returns a clear error when only a license server / no keys are available.
List<({String kid, String key})> resolvePlayReadyExternalKeys(
  FairPlayExternalKeyProvider provider, {
  List<String> keyIds = const [],
  String? playlistLabel,
}) {
  final out = <({String kid, String key})>[];
  for (final kid in keyIds) {
    final key = provider.resolveKid(kid);
    if (key != null) {
      out.add((kid: kid, key: key.key));
    }
  }
  if (out.isEmpty) {
    final all = provider.allKeys();
    for (final k in all) {
      out.add((kid: k.kid, key: k.key));
    }
  }
  if (out.isEmpty) {
    final label = playlistLabel == null || playlistLabel.isEmpty
        ? ''
        : '$playlistLabel: ';
    throw StateError(
        '${label}PlayReady license server exchange / sealed CDM is not '
        'supported; supply external content keys (kid:key or assetId:key). '
        '${keyIds.isEmpty ? "No KID could be extracted from the manifest." : "Detected KIDs: ${keyIds.join(",")}"}');
  }
  return out;
}

// PlayReady protocol-level codecs and license client (pure Dart, no pub deps).
//
// Implemented here:
//   * PlayReady Object (PRO) framing: little-endian spec layout and the older
//     big-endian PIFF variant, records + UTF-16LE PlayReady Header (PRH) XML
//   * WRMHEADER v4.0/v4.1/v4.2/v4.3 XML parsing/building with PlayReady
//     little-endian GUID -> canonical CENC KID conversion
//   * PlayReady PSSH box parsing (v0 PRO init data + v1 KID fallback)
//   * PlayReadyKeyMessage XML (Challenge/Pro/Action/Headers) parsing/building
//     in UTF-8 or UTF-16LE, Challenge XML (LA/ContentHeader/CustomData), and
//     SOAP 1.1/1.2 AcquireLicense request/response envelopes
//   * PlayReady SOAP response parsing: faults/HRESULT error mapping, License
//     ACK transaction id, license blobs, expiration, custom data, response id
//   * Clear-key license payload extraction (JSON/XML test/mock server format)
//     into DrmKey; sealed XMR licenses are detected and reported honestly
//   * PlayReadyLicenseClient HTTP POST flow with injected transport, timeout,
//     error mapping and domain/license URL resolution
//
// NOT implemented (device/platform bound): generating a genuine sealed-CDM
// license challenge or decrypting an XMR PlayReady license requires a PlayReady
// device certificate + sealed CDM (Media Foundation / ExoPlayer / PlayReady
// SDK). A platform adapter can pass its prebuilt challenge via
// `PlayReadyLicenseClient.acquireLicense(platformChallenge: ...)`; clear-key
// mock/license servers can use the protocol builder directly. See
// docs/drm_protocols.md.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;
import 'cenc_crypto.dart';
import 'license_protocols.dart';
import 'playready.dart'
    show DrmPsshBox, parsePsshBox, playReadySystemId;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const String playReadyHeaderNamespace =
    'http://schemas.microsoft.com/DRM/2007/03/PlayReadyHeader';
const String playReadyProtocolsNamespace =
    'http://schemas.microsoft.com/DRM/2007/03/protocols';
const String playReadyMessagesNamespace =
    'http://schemas.microsoft.com/DRM/2007/03/protocols/messages';
const String playReadySoap11Namespace =
    'http://schemas.xmlsoap.org/soap/envelope/';
const String playReadySoap12Namespace =
    'http://www.w3.org/2003/05/soap-envelope';
const String playReadySoapActionAcquireLicense =
    '$playReadyProtocolsNamespace/AcquireLicense';
const String playReadyDefaultClientVersion = '3.1.0.1017';

const String playReadySealedCdmLimitation =
    'PlayReady license keys are sealed to a device certificate/CDM (XMR '
    'license). Extracting them requires a platform sealed CDM (Windows Media '
    'Foundation/PlayReady, Android ExoPlayer/MediaDrm, or PlayReady SDK); this '
    'pure-Dart layer can parse the protocol envelopes and extract clear keys '
    'from mock/external-key license payloads only.';

LicenseProtocolException _prError(
  String code,
  String message, {
  int? httpStatus,
  int? numericCode,
  bool retryable = false,
}) =>
    LicenseProtocolException(code, message,
        httpStatus: httpStatus, numericCode: numericCode, retryable: retryable);

/// Known PlayReady server/HRESULT error codes and names.
class PlayReadyErrorCodes {
  static const Map<int, String> names = {
    0x8004C065: 'DRM_E_DEVCERT_REVOKED',
    0x8004C600: 'DRM_E_SERVER_INTERNAL_ERROR',
    0x8004C601: 'DRM_E_SERVER_INVALID_MESSAGE',
    0x8004C602: 'DRM_E_SERVER_DEVICE_LIMIT_REACHED',
    0x8004C603: 'DRM_E_SERVER_INDIV_REQUIRED',
    0x8004C604: 'DRM_E_SERVER_SERVICE_SPECIFIC',
    0x8004C605: 'DRM_E_SERVER_DOMAIN_REQUIRED',
    0x8004C606: 'DRM_E_SERVER_RENEW_DOMAIN',
    0x8004C607: 'DRM_E_SERVER_UNKNOWN_METERINGID',
    0x8004C608: 'DRM_E_SERVER_COMPUTER_LIMIT_REACHED',
    0x8004C609: 'DRM_E_SERVER_PROTOCOL_FALLBACK',
    0x8004C60A: 'DRM_E_SERVER_NOT_A_MEMBER',
    0x8004C60B: 'DRM_E_SERVER_PROTOCOL_VERSION_MISMATCH',
    0x8004C60C: 'DRM_E_SERVER_UNKNOWN_ACCOUNTID',
    0x8004C60D: 'DRM_E_SERVER_PROTOCOL_REDIRECT',
    0x8004C610: 'DRM_E_SERVER_UNKNOWN_TRANSACTIONID',
    0x8004C611: 'DRM_E_SERVER_INVALID_LICENSEID',
    0x8004C612: 'DRM_E_SERVER_MAXIMUM_LICENSEID_EXCEEDED',
    0x8004C700: 'DRM_E_LICACQ_TOO_MANY_LICENSES',
    0x8004C701: 'DRM_E_LICACQ_ACK_TRANSACTION_ID_TOO_BIG',
    0x8004C702: 'DRM_E_LICACQ_ACK_MESSAGE_NOT_CREATED',
  };

  static String name(int code) =>
      names[code & 0xffffffff] ?? '0x${code.toUnsigned(32).toRadixString(16).toUpperCase()}';

  static String protocolCode(int code) {
    switch (code & 0xffffffff) {
      case 0x8004C065:
        return 'playready.deviceCertificateRevoked';
      case 0x8004C600:
        return 'playready.serverInternal';
      case 0x8004C601:
        return 'playready.invalidMessage';
      case 0x8004C602:
        return 'playready.deviceLimitReached';
      case 0x8004C603:
        return 'playready.individualizationRequired';
      case 0x8004C604:
        return 'playready.serviceSpecific';
      case 0x8004C605:
        return 'playready.domainRequired';
      case 0x8004C606:
        return 'playready.renewDomain';
      case 0x8004C607:
        return 'playready.unknownMeteringId';
      case 0x8004C608:
        return 'playready.computerLimitReached';
      case 0x8004C609:
        return 'playready.protocolFallback';
      case 0x8004C60A:
        return 'playready.notDomainMember';
      case 0x8004C60B:
        return 'playready.protocolVersionMismatch';
      case 0x8004C60C:
        return 'playready.unknownAccountId';
      case 0x8004C60D:
        return 'playready.protocolRedirect';
      case 0x8004C610:
        return 'playready.unknownTransactionId';
      case 0x8004C611:
        return 'playready.invalidLicenseId';
      case 0x8004C612:
        return 'playready.maximumLicenseIdExceeded';
      case 0x8004C700:
        return 'playready.tooManyLicenses';
      case 0x8004C701:
        return 'playready.ackTransactionIdTooBig';
      case 0x8004C702:
        return 'playready.ackMessageNotCreated';
      default:
        return 'playready.serverError';
    }
  }

  static bool isRetryable(int code) {
    final c = code & 0xffffffff;
    return c == 0x8004C600 || c == 0x8004C609;
  }
}

/// Sealed CDM capability probe reported by this pure-Dart layer.
class PlayReadySealedCdmInfo {
  static const bool platformSealedCdmAvailable = false;
  static const bool canParseProtocolEnvelopes = true;
  static const bool canExtractClearExternalKeys = true;
  static const String note = playReadySealedCdmLimitation;
}

class PlayReadyXmlFault {
  final String? code;
  final String? string;
  const PlayReadyXmlFault({this.code, this.string});
}

// ---------------------------------------------------------------------------
// XML / text helpers
// ---------------------------------------------------------------------------

String playReadyXmlEscape(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

String playReadyXmlUnescape(String value) {
  return value.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|[A-Za-z][A-Za-z0-9]+);'),
    (m) {
      final e = m.group(1)!;
      if (e.startsWith('#x') || e.startsWith('#X')) {
        final code = int.tryParse(e.substring(2), radix: 16);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      }
      if (e.startsWith('#')) {
        final code = int.tryParse(e.substring(1));
        return code == null ? m.group(0)! : String.fromCharCode(code);
      }
      switch (e) {
        case 'amp':
          return '&';
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
        default:
          return m.group(0)!;
      }
    },
  );
}

String _stripXmlComments(String xml) =>
    xml.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');

String _stripCdata(String text) {
  final trimmed = text.trim();
  if (!trimmed.startsWith('<![CDATA[')) return trimmed;
  return trimmed
      .replaceFirst('<![CDATA[', '')
      .replaceFirst(RegExp(r'\]\]>\s*$'), '');
}

/// Decode UTF-16LE bytes to a Dart string. Throws on odd byte count.
String decodePlayReadyUtf16Le(Uint8List data, {bool stripBom = true}) {
  var off = 0;
  var bytes = data;
  if (stripBom && data.length >= 2 && data[0] == 0xff && data[1] == 0xfe) {
    off = 2;
  }
  if ((data.length - off).isOdd) {
    throw _prError(
        'playready.invalidUtf16',
        'UTF-16LE data has odd byte length (${data.length - off} bytes)');
  }
  final units = <int>[];
  for (var i = off; i + 1 < data.length; i += 2) {
    units.add(bytes[i] | (bytes[i + 1] << 8));
  }
  return String.fromCharCodes(units);
}

/// Decode UTF-16BE bytes to a Dart string. Throws on odd byte count.
String decodePlayReadyUtf16Be(Uint8List data, {bool stripBom = true}) {
  var off = 0;
  if (stripBom && data.length >= 2 && data[0] == 0xfe && data[1] == 0xff) {
    off = 2;
  }
  if ((data.length - off).isOdd) {
    throw _prError(
        'playready.invalidUtf16',
        'UTF-16BE data has odd byte length (${data.length - off} bytes)');
  }
  final units = <int>[];
  for (var i = off; i + 1 < data.length; i += 2) {
    units.add((data[i] << 8) | data[i + 1]);
  }
  return String.fromCharCodes(units);
}

Uint8List encodePlayReadyUtf16Le(String text, {bool bom = false}) {
  final units = text.codeUnits;
  final out = Uint8List((bom ? 2 : 0) + units.length * 2);
  var off = 0;
  if (bom) {
    out[0] = 0xff;
    out[1] = 0xfe;
    off = 2;
  }
  for (final u in units) {
    out[off++] = u & 0xff;
    out[off++] = (u >> 8) & 0xff;
  }
  return out;
}

/// Decode PlayReady XML text from UTF-16LE/BE or UTF-8 bytes, handling BOMs,
/// NUL padding and the UTF-16LE heuristic used by EME/Edge key messages.
String decodePlayReadyText(Uint8List data) {
  if (data.isEmpty) {
    throw _prError('playready.emptyData', 'Empty PlayReady text payload');
  }
  if (data.length >= 2 && data[0] == 0xff && data[1] == 0xfe) {
    return decodePlayReadyUtf16Le(data).replaceAll('\u0000', '').trim();
  }
  if (data.length >= 2 && data[0] == 0xfe && data[1] == 0xff) {
    return decodePlayReadyUtf16Be(data).replaceAll('\u0000', '').trim();
  }
  if (data.length >= 3 &&
      data[0] == 0xef &&
      data[1] == 0xbb &&
      data[2] == 0xbf) {
    return utf8
        .decode(data.sublist(3), allowMalformed: false)
        .replaceAll('\u0000', '')
        .trim();
  }
  // Heuristic: UTF-16LE ASCII XML has NULs at odd byte offsets.
  final limit = data.length < 1024 ? data.length : 1024;
  var oddNul = 0;
  var pairs = 0;
  for (var i = 0; i + 1 < limit; i += 2) {
    pairs++;
    if (data[i + 1] == 0) oddNul++;
  }
  if (limit >= 4 && pairs > 0 && oddNul * 2 >= pairs) {
    if (data.length.isOdd) {
      // Trim a trailing NUL padding byte if present.
      if (data.last == 0) {
        return decodePlayReadyUtf16Le(Uint8List.sublistView(data, 0, data.length - 1))
            .replaceAll('\u0000', '')
            .trim();
      }
      throw _prError('playready.invalidUtf16',
          'UTF-16LE PlayReady payload has odd byte length ${data.length}');
    }
    return decodePlayReadyUtf16Le(data).replaceAll('\u0000', '').trim();
  }
  try {
    return utf8.decode(data).replaceAll('\u0000', '').trim();
  } catch (_) {
    throw _prError(
        'playready.invalidEncoding', 'PlayReady payload is not valid UTF-8/UTF-16 text');
  }
}

class _XmlElementMatch {
  final String attributes;
  final String? inner;
  final String raw;
  const _XmlElementMatch(this.attributes, this.inner, this.raw);
}

RegExp _tagRegex(String tag) => RegExp(
      '<(?:[A-Za-z0-9_.-]+:)?$tag\\b([^>]*?)(?:/>|>([\\s\\S]*?)</(?:[A-Za-z0-9_.-]+:)?$tag\\s*>)',
      caseSensitive: false,
    );

List<_XmlElementMatch> _extractElements(String xml, String tag) {
  final out = <_XmlElementMatch>[];
  for (final m in _tagRegex(tag).allMatches(xml)) {
    out.add(_XmlElementMatch(m.group(1) ?? '', m.group(2), m.group(0)!));
  }
  return out;
}

_XmlElementMatch? _firstElement(String xml, String tag) {
  final it = _tagRegex(tag).allMatches(xml);
  for (final m in it) {
    return _XmlElementMatch(m.group(1) ?? '', m.group(2), m.group(0)!);
  }
  return null;
}

String? _firstElementText(String xml, String tag, {bool unescape = true}) {
  final el = _firstElement(xml, tag);
  if (el == null || el.inner == null) return null;
  var text = _stripCdata(el.inner!).trim();
  if (unescape) text = playReadyXmlUnescape(text);
  return text.isEmpty ? null : text;
}

List<String> _allElementTexts(String xml, String tag, {bool unescape = true}) {
  final out = <String>[];
  for (final el in _extractElements(xml, tag)) {
    if (el.inner == null) continue;
    var text = _stripCdata(el.inner!).trim();
    if (unescape) text = playReadyXmlUnescape(text);
    if (text.isNotEmpty) out.add(text);
  }
  return out;
}

String _stripElementBlocks(String xml, String tag) =>
    xml.replaceAll(_tagRegex(tag), '');

Map<String, String> _parseXmlAttributes(String attrs) {
  final out = <String, String>{};
  final re = RegExp(
    r'''([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
  );
  for (final m in re.allMatches(attrs)) {
    final value = m.group(2) ?? m.group(3) ?? '';
    out[m.group(1)!.toLowerCase()] = playReadyXmlUnescape(value);
  }
  return out;
}

String? _attrIgnoreCase(Map<String, String> attrs, String name) {
  final lower = name.toLowerCase();
  if (attrs.containsKey(lower)) return attrs[lower];
  for (final entry in attrs.entries) {
    if (entry.key.toLowerCase() == lower) return entry.value;
  }
  return null;
}

int? _parseNumericCode(String? raw) {
  if (raw == null) return null;
  var t = raw.trim();
  if (t.isEmpty) return null;
  // Extract a 0x-prefixed or 8-hex-digit PlayReady HRESULT from text.
  final hx = RegExp(r'0x([0-9a-fA-F]{8})').firstMatch(t);
  if (hx != null) return int.parse(hx.group(1)!, radix: 16);
  final bareHx = RegExp(r'\b(8004[0-9a-fA-F]{4})\b').firstMatch(t);
  if (bareHx != null) return int.parse(bareHx.group(1)!, radix: 16);
  if (RegExp(r'^-?[0-9]+$').hasMatch(t)) {
    final dec = int.tryParse(t);
    if (dec != null) {
      if (dec < 0) return dec.toUnsigned(32);
      if (dec > 0xffff) return dec;
      return dec;
    }
  }
  if (RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(t)) {
    return int.parse(t, radix: 16);
  }
  return null;
}

DateTime? parsePlayReadyDateTime(dynamic value) {
  if (value == null) return null;
  if (value is DateTime) return value.toUtc();
  if (value is int) {
    if (value <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      value < 100000000000 ? value * 1000 : value,
      isUtc: true,
    );
  }
  final text = value.toString().trim();
  if (text.isEmpty) return null;
  final asInt = int.tryParse(text);
  if (asInt != null) return parsePlayReadyDateTime(asInt);
  final parsed = DateTime.tryParse(text);
  return parsed?.toUtc();
}

// ---------------------------------------------------------------------------
// WRMHEADER XML parsing/building
// ---------------------------------------------------------------------------

class PlayReadyKidInfo {
  final String kidHex;
  final Uint8List guidBytes;
  final String guidBase64;
  final String algid;
  final String? checksum;

  const PlayReadyKidInfo({
    required this.kidHex,
    required this.guidBytes,
    required this.guidBase64,
    this.algid = '',
    this.checksum,
  });

  @override
  String toString() => 'PlayReadyKidInfo($kidHex, algid=$algid)';
}

class PlayReadyWrmHeader {
  final String version;
  final List<PlayReadyKidInfo> kids;
  final List<String> keyIds;
  final String? licenseUrl;
  final String? luiUrl;
  final String? dsId;
  final String? customAttributes;
  final String? decryptorsetup;
  final String? keyLen;
  final String? algId;
  final String? checksum;
  final bool licenseRequested;
  final String rawXml;

  const PlayReadyWrmHeader({
    required this.version,
    required this.kids,
    required this.keyIds,
    this.licenseUrl,
    this.luiUrl,
    this.dsId,
    this.customAttributes,
    this.decryptorsetup,
    this.keyLen,
    this.algId,
    this.checksum,
    this.licenseRequested = true,
    required this.rawXml,
  });

  String? get primaryKid => keyIds.isEmpty ? null : keyIds.first;
  bool get isSupportedVersion => const {
        '4.0.0.0',
        '4.1.0.0',
        '4.2.0.0',
        '4.3.0.0',
      }.contains(version);
}

const Set<String> playReadySupportedWrmHeaderVersions = {
  '4.0.0.0',
  '4.1.0.0',
  '4.2.0.0',
  '4.3.0.0',
};

/// Parse a PlayReady WRMHEADER XML document (v4.0/v4.1/v4.2/v4.3).
///
/// KIDs in `KID VALUE` attributes / v4.0 `<KID>` text are base64 little-endian
/// PlayReady GUIDs and are converted to canonical CENC KID hex. KIDs inside
/// `<CUSTOMATTRIBUTES>` are ignored.
PlayReadyWrmHeader parsePlayReadyWrmHeaderXml(String xml) {
  final cleaned = _stripXmlComments(xml).trim();
  final root = _firstElement(cleaned, 'WRMHEADER');
  if (root == null) {
    throw _prError(
        'playready.invalidWrmHeader', 'PlayReady header XML has no WRMHEADER');
  }
  final rootAttrs = _parseXmlAttributes(root.attributes);
  final version = (_attrIgnoreCase(rootAttrs, 'version') ?? '').trim();
  if (!playReadySupportedWrmHeaderVersions.contains(version)) {
    throw _prError(
      'playready.unsupportedWrmHeaderVersion',
      'Unsupported PlayReady WRMHEADER version "$version" '
          '(supported: ${playReadySupportedWrmHeaderVersions.join(", ")})',
    );
  }
  final dataEl = _firstElement(cleaned, 'DATA');
  final dataScope = dataEl?.inner ?? cleaned;
  final noCustom = _stripElementBlocks(dataScope, 'CUSTOMATTRIBUTES');
  final protectEl = _firstElement(noCustom, 'PROTECTINFO');
  final protectScope = protectEl?.inner ?? noCustom;
  final protectAttrs = protectEl == null
      ? const <String, String>{}
      : _parseXmlAttributes(protectEl.attributes);

  final algIdElement = _firstElementText(protectScope, 'ALGID');
  final keyLen = _firstElementText(protectScope, 'KEYLEN');
  final checksumTop = _firstElementText(noCustom, 'CHECKSUM');
  final licenseRequested = (_attrIgnoreCase(protectAttrs, 'licenserequested') ??
              _attrIgnoreCase(rootAttrs, 'licenserequested') ??
              'true')
          .toLowerCase() !=
      'false';

  final kids = <PlayReadyKidInfo>[];
  // Scan KID elements inside PROTECTINFO (v4.1+ attributes, v4.0 text).
  for (final el in _extractElements(protectScope, 'KID')) {
    final attrs = _parseXmlAttributes(el.attributes);
    var raw = _attrIgnoreCase(attrs, 'value');
    if (raw == null || raw.trim().isEmpty) {
      raw = el.inner == null ? '' : playReadyXmlUnescape(el.inner!).trim();
    }
    if (raw.isEmpty) {
      throw _prError(
          'playready.invalidKid', 'PlayReady KID element has no VALUE/text');
    }
    final bytes = decodeBase64Lenient(raw);
    if (bytes == null || bytes.length != 16) {
      throw _prError(
          'playready.invalidKid',
          'PlayReady KID is not base64 of a 16-byte GUID '
              '(${bytes?.length ?? "invalid"} bytes)');
    }
    final canonical = playReadyGuidToKidBytes(bytes);
    final kidAlgId = _attrIgnoreCase(attrs, 'algid') ?? algIdElement ?? '';
    // v4.0 <ALGID> element has no attributes; v4.1+ KID has ALGID attr.
    kids.add(PlayReadyKidInfo(
      kidHex: bytesToHex(canonical),
      guidBytes: bytes,
      guidBase64: raw.trim(),
      algid: kidAlgId,
      checksum: _attrIgnoreCase(attrs, 'checksum') ?? checksumTop,
    ));
  }
  // v4.0 allows <KID> under DATA outside PROTECTINFO in the wild; if no KID was
  // found under PROTECTINFO, scan the DATA scope (custom attributes stripped).
  if (kids.isEmpty) {
    for (final el in _extractElements(noCustom, 'KID')) {
      final attrs = _parseXmlAttributes(el.attributes);
      var raw = _attrIgnoreCase(attrs, 'value');
      if (raw == null || raw.trim().isEmpty) {
        raw = el.inner == null ? '' : playReadyXmlUnescape(el.inner!).trim();
      }
      if (raw.isEmpty) continue;
      final bytes = decodeBase64Lenient(raw);
      if (bytes == null || bytes.length != 16) {
        throw _prError('playready.invalidKid',
            'PlayReady KID is not base64 of a 16-byte GUID');
      }
      kids.add(PlayReadyKidInfo(
        kidHex: bytesToHex(playReadyGuidToKidBytes(bytes)),
        guidBytes: bytes,
        guidBase64: raw.trim(),
        algid: _attrIgnoreCase(attrs, 'algid') ?? algIdElement ?? '',
        checksum: _attrIgnoreCase(attrs, 'checksum') ?? checksumTop,
      ));
    }
  }
  final keyIds = <String>[];
  for (final k in kids) {
    if (!keyIds.contains(k.kidHex)) keyIds.add(k.kidHex);
  }

  String? optText(String tag) {
    final t = _firstElementText(noCustom, tag);
    return t == null || t.isEmpty ? null : t;
  }

  final customEl = _firstElement(dataScope, 'CUSTOMATTRIBUTES');
  final customInner = customEl?.inner?.trim();
  final decryptor = optText('DECRYPTORSETUP');

  return PlayReadyWrmHeader(
    version: version,
    kids: List.unmodifiable(kids),
    keyIds: List.unmodifiable(keyIds),
    licenseUrl: optText('LA_URL'),
    luiUrl: optText('LUI_URL'),
    dsId: optText('DS_ID'),
    customAttributes:
        customInner == null || customInner.isEmpty ? null : customInner,
    decryptorsetup: decryptor,
    keyLen: keyLen,
    algId: algIdElement,
    checksum: checksumTop,
    licenseRequested: licenseRequested,
    rawXml: cleaned,
  );
}

/// Parse WRMHEADER XML from UTF-16LE/UTF-8 bytes.
PlayReadyWrmHeader parsePlayReadyWrmHeaderBytes(Uint8List bytes) =>
    parsePlayReadyWrmHeaderXml(decodePlayReadyText(bytes));

/// Build a WRMHEADER XML document (v4.0/v4.1/v4.2/v4.3) for the given
/// canonical CENC key IDs.
String buildPlayReadyWrmHeaderXml({
  required String version,
  required List<String> keyIds,
  String algid = 'AESCTR',
  String? laUrl,
  String? luiUrl,
  String? dsId,
  String? checksum,
  String? customAttributes,
  String decryptorsetup = '',
  bool licenseRequested = false,
}) {
  if (!playReadySupportedWrmHeaderVersions.contains(version)) {
    throw _prError('playready.unsupportedWrmHeaderVersion',
        'Unsupported PlayReady WRMHEADER version "$version"');
  }
  final normalizedKids = <({String hex, String b64})>[];
  for (final raw in keyIds) {
    final hex = normalizeKidHexValue(raw);
    if (hex == null) {
      throw _prError(
          'playready.invalidKid', 'Invalid KID "$raw" (expected 16-byte hex/GUID)');
    }
    final kidBytes = hexToBytes(hex);
    final guidBytes = kidBytesToPlayReadyGuid(kidBytes);
    normalizedKids.add((hex: hex, b64: base64Encode(guidBytes)));
  }
  if (version == '4.0.0.0' || version == '4.1.0.0') {
    if (normalizedKids.length > 1) {
      throw _prError(
          'playready.invalidArgument',
          'PlayReady WRMHEADER $version supports a single KID '
              '(${normalizedKids.length} supplied)');
    }
  }
  if (normalizedKids.isEmpty) {
    throw _prError(
        'playready.invalidArgument', 'PlayReady WRMHEADER needs at least one KID');
  }
  final algUpper = algid.toUpperCase();
  final buf = StringBuffer();
  buf.write('<WRMHEADER xmlns="$playReadyHeaderNamespace" '
      'version="$version"><DATA>');
  if (version == '4.0.0.0') {
    final keyLen = algUpper == 'COCKTAIL' ? 7 : 16;
    buf.write('<PROTECTINFO><ALGID>$algUpper</ALGID>'
        '<KEYLEN>$keyLen</KEYLEN></PROTECTINFO>');
    final kid = normalizedKids.first;
    buf.write('<KID>${kid.b64}</KID>');
  } else if (version == '4.1.0.0') {
    final kid = normalizedKids.first;
    final check =
        checksum == null ? '' : ' CHECKSUM="${playReadyXmlEscape(checksum)}"';
    buf.write('<PROTECTINFO><KID ALGID="$algUpper"$check '
        'VALUE="${kid.b64}"/></PROTECTINFO>');
  } else {
    final licAttr = licenseRequested ? ' LICENSEREQUESTED="true"' : '';
    buf.write('<PROTECTINFO$licAttr><KIDS>');
    for (final kid in normalizedKids) {
      final check =
          checksum == null ? '' : ' CHECKSUM="${playReadyXmlEscape(checksum)}"';
      buf.write('<KID ALGID="$algUpper"$check VALUE="${kid.b64}"/>');
    }
    buf.write('</KIDS></PROTECTINFO>');
  }
  if (laUrl != null && laUrl.isNotEmpty) {
    buf.write('<LA_URL>${playReadyXmlEscape(laUrl)}</LA_URL>');
  }
  if (luiUrl != null && luiUrl.isNotEmpty) {
    buf.write('<LUI_URL>${playReadyXmlEscape(luiUrl)}</LUI_URL>');
  }
  if (dsId != null && dsId.isNotEmpty) {
    buf.write('<DS_ID>${playReadyXmlEscape(dsId)}</DS_ID>');
  }
  if (customAttributes != null && customAttributes.isNotEmpty) {
    buf.write('<CUSTOMATTRIBUTES xmlns="">$customAttributes</CUSTOMATTRIBUTES>');
  }
  if (version == '4.0.0.0' && checksum != null && checksum.isNotEmpty) {
    buf.write('<CHECKSUM>${playReadyXmlEscape(checksum)}</CHECKSUM>');
  }
  if (decryptorsetup.isNotEmpty) {
    buf.write('<DECRYPTORSETUP>${playReadyXmlEscape(decryptorsetup)}</DECRYPTORSETUP>');
  }
  buf.write('</DATA></WRMHEADER>');
  return buf.toString();
}

// ---------------------------------------------------------------------------
// PlayReady Object (PRO) + PSSH parsing/building
// ---------------------------------------------------------------------------

class PlayReadyBinaryRecord {
  final int type;
  final Uint8List value;
  const PlayReadyBinaryRecord(this.type, this.value);
}

class PlayReadyPro {
  final List<PlayReadyBinaryRecord> records;
  final bool bigEndian;
  final String? headerXml;
  final PlayReadyWrmHeader? header;
  final String? licenseUrl;
  final List<Uint8List> embeddedLicenseStores;
  final Uint8List raw;

  const PlayReadyPro({
    required this.records,
    required this.bigEndian,
    this.headerXml,
    this.header,
    this.licenseUrl,
    this.embeddedLicenseStores = const [],
    required this.raw,
  });

  List<String> get keyIds => header?.keyIds ?? const [];
  String? get primaryKid => header?.primaryKid;
  bool get isEmpty => records.isEmpty;
}

String _decodeUrlRecord(Uint8List bytes) {
  final text = decodePlayReadyText(bytes);
  return text.replaceAll(RegExp(r'[\u0000\s]+'), ' ').trim();
}

PlayReadyPro _parseProWithEndian(Uint8List data, Endian endian) {
  if (data.length < 6) {
    throw _prError(
        'playready.truncatedPro', 'PlayReady Object shorter than 6-byte header');
  }
  final bd = ByteData.sublistView(data);
  final total = endian == Endian.little
      ? bd.getUint32(0, Endian.little)
      : bd.getUint32(0, Endian.big);
  final count = endian == Endian.little
      ? bd.getUint16(4, Endian.little)
      : bd.getUint16(4, Endian.big);
  if (total < 6 || total > data.length) {
    throw _prError(
        'playready.invalidPro',
        'PlayReady Object length header $total is invalid for '
            '${data.length} bytes');
  }
  if (count > 1024) {
    throw _prError(
        'playready.invalidPro', 'PlayReady Object record count $count is unreasonable');
  }
  final records = <PlayReadyBinaryRecord>[];
  var off = 6;
  for (var i = 0; i < count; i++) {
    if (off + 4 > total) {
      throw _prError('playready.truncatedPro',
          'PlayReady Object record $i header truncated at offset $off');
    }
    final type = endian == Endian.little
        ? bd.getUint16(off, Endian.little)
        : bd.getUint16(off, Endian.big);
    final len = endian == Endian.little
        ? bd.getUint16(off + 2, Endian.little)
        : bd.getUint16(off + 2, Endian.big);
    off += 4;
    if (off + len > total) {
      throw _prError(
          'playready.truncatedPro',
          'PlayReady Object record $i (type $type) length $len exceeds '
              '${total - off} remaining bytes');
    }
    records.add(PlayReadyBinaryRecord(
        type, Uint8List.fromList(data.sublist(off, off + len))));
    off += len;
  }
  if (off != total) {
    throw _prError(
        'playready.invalidPro',
        'PlayReady Object records end at $off but length header says $total');
  }
  String? headerXml;
  PlayReadyWrmHeader? header;
  String? licenseUrl;
  final els = <Uint8List>[];
  for (final rec in records) {
    if (rec.type == 1) {
      try {
        final text = decodePlayReadyText(rec.value);
        if (text.contains('WRMHEADER')) {
          headerXml ??= text;
          header ??= parsePlayReadyWrmHeaderXml(text);
        }
      } catch (e) {
        if (headerXml != null || rec.value.isEmpty) rethrow;
        // A header record that is not UTF-16 XML is malformed for this codec;
        // surface it as a clear protocol error.
        if (e is LicenseProtocolException) rethrow;
        throw _prError('playready.invalidPro',
            'PlayReady Object header record is malformed: $e');
      }
    } else if (rec.type == 2) {
      try {
        final url = _decodeUrlRecord(rec.value);
        if (url.startsWith('http://') || url.startsWith('https://')) {
          licenseUrl ??= url;
        }
      } catch (_) {
        // Ignore non-UTF16 license-server record; header LA_URL may exist.
      }
    } else if (rec.type == 3) {
      els.add(Uint8List.fromList(rec.value));
    }
  }
  if (headerXml == null && records.any((r) => r.type == 1)) {
    throw _prError('playready.invalidPro',
        'PlayReady Object header record contains no WRMHEADER XML');
  }
  return PlayReadyPro(
    records: List.unmodifiable(records),
    bigEndian: endian == Endian.big,
    headerXml: headerXml,
    header: header,
    licenseUrl: licenseUrl,
    embeddedLicenseStores: List.unmodifiable(els),
    raw: Uint8List.fromList(data.sublist(0, total)),
  );
}

/// Parse a PlayReady Object. Detects the standard little-endian spec layout and
/// the older big-endian PIFF layout (u32 BE length, u16 BE count/records).
PlayReadyPro parsePlayReadyPro(Uint8List data) {
  if (data.length < 6) {
    throw _prError(
        'playready.truncatedPro', 'PlayReady Object too short (${data.length} bytes)');
  }
  final bd = ByteData.sublistView(data);
  final leTotal = bd.getUint32(0, Endian.little);
  final beTotal = bd.getUint32(0, Endian.big);
  final candidates = <Endian>[];
  if (leTotal == data.length) candidates.add(Endian.little);
  if (beTotal == data.length && !candidates.contains(Endian.big)) {
    candidates.add(Endian.big);
  }
  if (leTotal >= 6 && leTotal <= data.length && !candidates.contains(Endian.little)) {
    candidates.add(Endian.little);
  }
  if (beTotal >= 6 && beTotal <= data.length && !candidates.contains(Endian.big)) {
    candidates.add(Endian.big);
  }
  if (candidates.isEmpty) {
    throw _prError(
        'playready.invalidPro',
        'PlayReady Object length header is invalid: LE=$leTotal BE=$beTotal, '
            'actual=${data.length}');
  }
  LicenseProtocolException? lastError;
  for (final endian in candidates) {
    try {
      return _parseProWithEndian(data, endian);
    } on LicenseProtocolException catch (e) {
      lastError = e;
    }
  }
  throw lastError!;
}

/// Build a PlayReady Object (standard little-endian by default, optional
/// big-endian PIFF variant) around WRMHEADER XML encoded as UTF-16LE.
Uint8List buildPlayReadyPro({
  required String headerXml,
  String? licenseServerUrl,
  bool bigEndian = false,
}) {
  List<int> utf16(String text) => encodePlayReadyUtf16Le(text).toList();
  final records = <({int type, List<int> value})>[];
  final headerBytes = utf16(headerXml);
  if (headerBytes.length > 0xffff) {
    throw _prError(
        'playready.invalidArgument', 'PlayReady header record exceeds 65535 bytes');
  }
  records.add((type: 1, value: headerBytes));
  if (licenseServerUrl != null && licenseServerUrl.isNotEmpty) {
    final urlBytes = utf16(licenseServerUrl);
    if (urlBytes.length > 0xffff) {
      throw _prError('playready.invalidArgument',
          'PlayReady license URL record exceeds 65535 bytes');
    }
    records.add((type: 2, value: urlBytes));
  }
  final bodyLen = records.fold<int>(6, (sum, r) => sum + 4 + r.value.length);
  if (bodyLen > 0xffffffff) {
    throw _prError('playready.invalidArgument', 'PlayReady Object too large');
  }
  final out = Uint8List(bodyLen);
  final bd = ByteData.sublistView(out);
  if (bigEndian) {
    bd.setUint32(0, bodyLen, Endian.big);
    bd.setUint16(4, records.length, Endian.big);
  } else {
    bd.setUint32(0, bodyLen, Endian.little);
    bd.setUint16(4, records.length, Endian.little);
  }
  var off = 6;
  for (final r in records) {
    if (bigEndian) {
      bd.setUint16(off, r.type, Endian.big);
      bd.setUint16(off + 2, r.value.length, Endian.big);
    } else {
      bd.setUint16(off, r.type, Endian.little);
      bd.setUint16(off + 2, r.value.length, Endian.little);
    }
    off += 4;
    out.setAll(off, r.value);
    off += r.value.length;
  }
  return out;
}

class PlayReadyPsshInfo {
  final int version;
  final String systemId;
  final Uint8List initData;
  final PlayReadyPro? pro;
  final List<String> keyIds;
  final Uint8List raw;

  const PlayReadyPsshInfo({
    required this.version,
    required this.systemId,
    required this.initData,
    this.pro,
    required this.keyIds,
    required this.raw,
  });
}

/// Parse a PlayReady PSSH box (v0 PRO init data or v1 KID list fallback).
PlayReadyPsshInfo parsePlayReadyPsshBox(Uint8List data) {
  DrmPsshBox box;
  try {
    box = parsePsshBox(data);
  } on LicenseProtocolException {
    rethrow;
  } catch (e) {
    throw _prError('playready.invalidPssh', 'Malformed PlayReady PSSH box: $e');
  }
  if (box.systemId.toLowerCase() != playReadySystemId.toLowerCase()) {
    throw _prError(
        'playready.invalidPssh',
        'PSSH system id ${box.systemId} is not PlayReady ($playReadySystemId)');
  }
  PlayReadyPro? pro;
  final keyIds = <String>[];
  if (box.initData.isNotEmpty) {
    try {
      pro = parsePlayReadyPro(box.initData);
    } on LicenseProtocolException catch (e) {
      throw _prError(
          'playready.invalidPssh',
          'PlayReady PSSH init data is not a valid PlayReady Object: ${e.message}');
    }
    for (final k in pro.keyIds) {
      if (!keyIds.contains(k)) keyIds.add(k);
    }
  }
  if (pro == null) {
    for (final k in box.keyIds) {
      final norm = normalizeKidHexValue(k) ?? k.toLowerCase();
      if (!keyIds.contains(norm)) keyIds.add(norm);
    }
  }
  return PlayReadyPsshInfo(
    version: box.version,
    systemId: box.systemId,
    initData: box.initData,
    pro: pro,
    keyIds: List.unmodifiable(keyIds),
    raw: box.raw,
  );
}

// ---------------------------------------------------------------------------
// PlayReadyKeyMessage / Challenge XML / SOAP request
// ---------------------------------------------------------------------------

/// Edge/IE style `PlayReadyKeyMessage` wrapper. `challenge` is the SOAP
/// AcquireLicense request body (or an opaque platform CDM challenge); `pro` is
/// the optional base64 PlayReady Object; `action` and `headers` carry the HTTP
/// action/headers the client should use when POSTing.
class PlayReadyKeyMessage {
  final String type;
  final int version;
  final Uint8List challenge;
  final Uint8List? pro;
  final String? action;
  final Map<String, String> headers;
  final String? customData;

  const PlayReadyKeyMessage({
    this.type = 'LicenseAcquisition',
    this.version = 1,
    required this.challenge,
    this.pro,
    this.action,
    this.headers = const {},
    this.customData,
  });

  String toXml() {
    final buf = StringBuffer();
    buf.write('<PlayReadyKeyMessage type="${playReadyXmlEscape(type)}">');
    buf.write('<LicenseAcquisition Version="$version">');
    if (pro != null) {
      buf.write('<Pro encoding="base64encoded">${base64Encode(pro!)}</Pro>');
    }
    if (action != null && action!.isNotEmpty) {
      buf.write('<Action>${playReadyXmlEscape(action!)}</Action>');
    }
    buf.write(
        '<Challenge encoding="base64encoded">${base64Encode(challenge)}</Challenge>');
    if (headers.isNotEmpty) {
      buf.write('<HttpHeaders>');
      headers.forEach((name, value) {
        buf.write('<HttpHeader><name>${playReadyXmlEscape(name)}</name>'
            '<value>${playReadyXmlEscape(value)}</value></HttpHeader>');
      });
      buf.write('</HttpHeaders>');
    }
    if (customData != null && customData!.isNotEmpty) {
      buf.write('<CustomData>${playReadyXmlEscape(customData!)}</CustomData>');
    }
    buf.write('</LicenseAcquisition></PlayReadyKeyMessage>');
    return buf.toString();
  }

  Uint8List toUtf16LeBytes({bool bom = false}) =>
      encodePlayReadyUtf16Le(toXml(), bom: bom);

  static PlayReadyKeyMessage parseBytes(Uint8List bytes) =>
      parse(decodePlayReadyText(bytes));

  static PlayReadyKeyMessage parse(String xml) {
    final cleaned = _stripXmlComments(xml).trim();
    final root = _firstElement(cleaned, 'PlayReadyKeyMessage');
    if (root == null) {
      throw _prError('playready.invalidKeyMessage',
          'PlayReadyKeyMessage root element not found');
    }
    final rootAttrs = _parseXmlAttributes(root.attributes);
    final type = _attrIgnoreCase(rootAttrs, 'type') ?? 'LicenseAcquisition';
    final lic = _firstElement(cleaned, 'LicenseAcquisition');
    final licAttrs =
        lic == null ? const <String, String>{} : _parseXmlAttributes(lic.attributes);
    final version =
        int.tryParse(_attrIgnoreCase(licAttrs, 'version') ?? '1') ?? 1;
    final challengeEl = _firstElement(cleaned, 'Challenge');
    if (challengeEl == null || challengeEl.inner == null) {
      throw _prError(
          'playready.invalidKeyMessage', 'PlayReadyKeyMessage has no Challenge');
    }
    final chAttrs = _parseXmlAttributes(challengeEl.attributes);
    final encoding =
        (_attrIgnoreCase(chAttrs, 'encoding') ?? 'base64encoded').toLowerCase();
    final challengeText = _stripCdata(challengeEl.inner!).replaceAll(RegExp(r'\s+'), '');
    Uint8List challenge;
    if (encoding.contains('base64')) {
      final decoded = decodeBase64Lenient(challengeText);
      if (decoded == null || decoded.isEmpty) {
        throw _prError('playready.invalidKeyMessage',
            'PlayReadyKeyMessage Challenge is not valid base64');
      }
      challenge = decoded;
    } else {
      challenge = Uint8List.fromList(utf8.encode(playReadyXmlUnescape(
          _stripCdata(challengeEl.inner!).trim())));
    }
    final proEl = _firstElement(cleaned, 'Pro');
    Uint8List? pro;
    if (proEl != null && proEl.inner != null) {
      final text = proEl.inner!.replaceAll(RegExp(r'\s+'), '');
      final decoded = decodeBase64Lenient(text);
      if (decoded == null) {
        throw _prError('playready.invalidKeyMessage',
            'PlayReadyKeyMessage Pro is not valid base64');
      }
      pro = decoded;
    }
    final action = _firstElementText(cleaned, 'Action');
    final headers = <String, String>{};
    // Accept both <HttpHeaders> (real Edge) and <Headers> aliases.
    for (final containerTag in const ['HttpHeaders', 'Headers']) {
      for (final container in _extractElements(cleaned, containerTag)) {
        final inner = container.inner ?? '';
        final headerEls = _extractElements(inner, 'HttpHeader');
        if (headerEls.isNotEmpty) {
          for (final h in headerEls) {
            final attrs = _parseXmlAttributes(h.attributes);
            final innerName = _firstElementText(h.inner ?? '', 'name');
            final innerValue = _firstElementText(h.inner ?? '', 'value');
            final name = _attrIgnoreCase(attrs, 'name') ?? innerName;
            final value = _attrIgnoreCase(attrs, 'value') ?? innerValue;
            if (name != null && name.isNotEmpty && value != null) {
              headers[name] = value;
            }
          }
        } else {
          // Simple <Headers><Header name=".." value=".."/></Headers> form.
          for (final tag in const ['Header', 'HttpHeader']) {
            for (final h in _extractElements(inner, tag)) {
              final attrs = _parseXmlAttributes(h.attributes);
              final name = _attrIgnoreCase(attrs, 'name');
              final value = _attrIgnoreCase(attrs, 'value');
              if (name != null && value != null) headers[name] = value;
            }
          }
        }
      }
    }
    final customData = _firstElementText(cleaned, 'CustomData');
    return PlayReadyKeyMessage(
      type: type,
      version: version,
      challenge: challenge,
      pro: pro,
      action: action,
      headers: Map.unmodifiable(headers),
      customData: customData,
    );
  }
}

/// Structured PlayReady Challenge XML (`<Challenge><LA>...`).
class PlayReadyChallengeXml {
  final int version;
  final String wrmHeaderXml;
  final String? customData;
  final String? clientVersion;
  final int? clientTime;
  final String? licenseNonce;
  final bool hasEncryptedData;
  final String rawXml;

  const PlayReadyChallengeXml({
    required this.version,
    required this.wrmHeaderXml,
    this.customData,
    this.clientVersion,
    this.clientTime,
    this.licenseNonce,
    this.hasEncryptedData = false,
    required this.rawXml,
  });

  static PlayReadyChallengeXml parse(String xml) {
    final cleaned = _stripXmlComments(xml).trim();
    if (_firstElement(cleaned, 'Challenge') == null) {
      throw _prError(
          'playready.invalidChallenge', 'PlayReady Challenge XML has no Challenge root');
    }
    final versionText = _firstElementText(cleaned, 'Version') ?? '1';
    final version = int.tryParse(versionText);
    if (version == null) {
      throw _prError(
          'playready.invalidChallenge', 'PlayReady Challenge Version is invalid');
    }
    final wrmMatch = RegExp(
      r'<(?:[A-Za-z0-9_.-]+:)?WRMHEADER\b[\s\S]*?</(?:[A-Za-z0-9_.-]+:)?WRMHEADER\s*>',
      caseSensitive: false,
    ).firstMatch(cleaned);
    if (wrmMatch == null) {
      throw _prError('playready.invalidChallenge',
          'PlayReady Challenge has no ContentHeader WRMHEADER');
    }
    final wrm = wrmMatch.group(0)!;
    // Validate the embedded header to fail early on malformed challenges.
    parsePlayReadyWrmHeaderXml(wrm);
    final custom = _firstElementText(cleaned, 'CustomData');
    final clientVersion = _firstElementText(cleaned, 'CLIENTVERSION');
    final timeText = _firstElementText(cleaned, 'ClientTime');
    final licenseNonce = _firstElementText(cleaned, 'LicenseNonce');
    final hasEncrypted = _firstElement(cleaned, 'EncryptedData') != null;
    return PlayReadyChallengeXml(
      version: version,
      wrmHeaderXml: wrm,
      customData: custom,
      clientVersion: clientVersion,
      clientTime: timeText == null ? null : int.tryParse(timeText),
      licenseNonce: licenseNonce,
      hasEncryptedData: hasEncrypted,
      rawXml: cleaned,
    );
  }
}

String buildPlayReadyChallengeXml({
  required String wrmHeaderXml,
  String? customData,
  String? clientVersion,
  int? clientTime,
  String? licenseNonce,
  String? encryptedDataXml,
}) {
  final cleanedHeader = wrmHeaderXml.trim();
  if (!cleanedHeader.contains('WRMHEADER')) {
    throw _prError('playready.invalidArgument',
        'Challenge ContentHeader needs WRMHEADER XML');
  }
  final buf = StringBuffer();
  buf.write('<?xml version="1.0" encoding="utf-8"?>');
  buf.write('<Challenge xmlns="$playReadyMessagesNamespace">');
  buf.write('<LA xmlns="$playReadyProtocolsNamespace" Id="SignedData" '
      'xml:space="preserve">');
  buf.write('<Version>1</Version>');
  buf.write('<ContentHeader>$cleanedHeader</ContentHeader>');
  buf.write('<CLIENTINFO><CLIENTVERSION>'
      '${playReadyXmlEscape(clientVersion ?? playReadyDefaultClientVersion)}'
      '</CLIENTVERSION></CLIENTINFO>');
  if (customData != null && customData.isNotEmpty) {
    buf.write('<CustomData>${playReadyXmlEscape(customData)}</CustomData>');
  }
  if (licenseNonce != null && licenseNonce.isNotEmpty) {
    buf.write('<LicenseNonce>${playReadyXmlEscape(licenseNonce)}</LicenseNonce>');
  }
  if (clientTime != null) {
    buf.write('<ClientTime>$clientTime</ClientTime>');
  }
  if (encryptedDataXml != null && encryptedDataXml.isNotEmpty) {
    // Platform CDM supplied opaque EncryptedData/Signature elements.
    buf.write(encryptedDataXml);
  }
  buf.write('</LA></Challenge>');
  return buf.toString();
}

/// SOAP AcquireLicense request (SOAP 1.1 or 1.2) plus its HTTP headers.
class PlayReadySoapRequest {
  final String action;
  final String challengeXml;
  final String xml;
  final Map<String, String> httpHeaders;
  final bool soap12;

  const PlayReadySoapRequest({
    required this.action,
    required this.challengeXml,
    required this.xml,
    required this.httpHeaders,
    required this.soap12,
  });

  String toXml() => xml;
  Uint8List toUtf8Bytes() => Uint8List.fromList(utf8.encode(xml));

  static PlayReadySoapRequest parse(String xml, {Map<String, String>? headers}) {
    final cleaned = _stripXmlComments(xml).trim();
    final challengeEl = _firstElement(cleaned, 'challenge');
    if (challengeEl == null) {
      throw _prError(
          'playready.invalidSoapRequest', 'SOAP request has no challenge element');
    }
    String challengeXml;
    if (challengeEl.inner != null) {
      final inner = challengeEl.inner!.trim();
      if (inner.startsWith('&lt;') || inner.startsWith('&#')) {
        challengeXml = playReadyXmlUnescape(inner).trim();
      } else if (inner.contains('<Challenge')) {
        challengeXml = _stripCdata(inner);
      } else {
        challengeXml = playReadyXmlUnescape(_stripCdata(inner)).trim();
      }
    } else {
      challengeXml = playReadyXmlUnescape(challengeEl.raw).trim();
    }
    final soap12 = cleaned.contains('soap12:') ||
        cleaned.contains(playReadySoap12Namespace);
    final action = headers?['SOAPAction']?.replaceAll('"', '') ??
        (soap12
            ? playReadySoapActionAcquireLicense
            : playReadySoapActionAcquireLicense);
    final h = Map<String, String>.from(headers ?? const <String, String>{});
    if (!h.keys.any((k) => k.toLowerCase() == 'content-type')) {
      h['Content-Type'] = soap12
          ? 'application/soap+xml; charset=utf-8'
          : 'text/xml; charset=utf-8';
    }
    if (!soap12 && !h.keys.any((k) => k.toLowerCase() == 'soapaction')) {
      h['SOAPAction'] = '"$action"';
    }
    return PlayReadySoapRequest(
      action: action,
      challengeXml: challengeXml,
      xml: cleaned,
      httpHeaders: Map.unmodifiable(h),
      soap12: soap12,
    );
  }
}

PlayReadySoapRequest buildPlayReadySoapRequest({
  required String challengeXml,
  String? action,
  Map<String, String>? headers,
  bool soap12 = false,
}) {
  final actionValue = action ?? playReadySoapActionAcquireLicense;
  final envPrefix = soap12 ? 'soap12' : 'soap';
  final envNs = soap12 ? playReadySoap12Namespace : playReadySoap11Namespace;
  final xml = '<?xml version="1.0" encoding="utf-8"?>'
      '<$envPrefix:Envelope '
      'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
      'xmlns:xsd="http://www.w3.org/2001/XMLSchema" '
      'xmlns:$envPrefix="$envNs">'
      '<$envPrefix:Body>'
      '<AcquireLicense xmlns="$playReadyProtocolsNamespace">'
      '<challenge>${playReadyXmlEscape(challengeXml)}</challenge>'
      '</AcquireLicense>'
      '</$envPrefix:Body>'
      '</$envPrefix:Envelope>';
  final h = <String, String>{};
  if (soap12) {
    h['Content-Type'] =
        'application/soap+xml; charset=utf-8; action="$actionValue"';
  } else {
    h['Content-Type'] = 'text/xml; charset=utf-8';
    h['SOAPAction'] = '"$actionValue"';
  }
  if (headers != null) {
    headers.forEach((name, value) {
      final existing = h.keys
          .where((k) => k.toLowerCase() == name.toLowerCase())
          .toList();
      for (final e in existing) {
        h.remove(e);
      }
      h[name] = value;
    });
  }
  return PlayReadySoapRequest(
    action: actionValue,
    challengeXml: challengeXml,
    xml: xml,
    httpHeaders: Map.unmodifiable(h),
    soap12: soap12,
  );
}

/// Complete PlayReady license request build: Pro/Challenge XML, SOAP request,
/// and the Edge/IE PlayReadyKeyMessage wrapper with Action/Headers.
class PlayReadyLicenseRequestEnvelope {
  final Uint8List? proBytes;
  final PlayReadyChallengeXml challenge;
  final PlayReadySoapRequest soap;
  final PlayReadyKeyMessage keyMessage;

  const PlayReadyLicenseRequestEnvelope({
    this.proBytes,
    required this.challenge,
    required this.soap,
    required this.keyMessage,
  });

  String get challengeXml => challenge.rawXml;
  String get soapXml => soap.xml;
  String get keyMessageXml => keyMessage.toXml();
  Map<String, String> get headers => soap.httpHeaders;
}

PlayReadyLicenseRequestEnvelope buildPlayReadyLicenseRequest({
  PlayReadyPro? pro,
  Uint8List? proBytes,
  String? wrmHeaderXml,
  String? customData,
  String? action,
  Map<String, String>? headers,
  bool soap12 = false,
  String? clientVersion,
  int? clientTime,
  String? licenseNonce,
  String? encryptedDataXml,
}) {
  final headerXml = wrmHeaderXml ?? pro?.headerXml;
  if (headerXml == null || headerXml.trim().isEmpty) {
    throw _prError(
        'playready.invalidArgument',
        'PlayReady license request needs a PlayReady Object or WRMHEADER XML');
  }
  final challengeXml = buildPlayReadyChallengeXml(
    wrmHeaderXml: headerXml,
    customData: customData,
    clientVersion: clientVersion,
    clientTime: clientTime,
    licenseNonce: licenseNonce,
    encryptedDataXml: encryptedDataXml,
  );
  final soap = buildPlayReadySoapRequest(
    challengeXml: challengeXml,
    action: action,
    headers: headers,
    soap12: soap12,
  );
  final km = PlayReadyKeyMessage(
    challenge: Uint8List.fromList(utf8.encode(soap.xml)),
    pro: proBytes ?? pro?.raw,
    action: action ?? playReadySoapActionAcquireLicense,
    headers: soap.httpHeaders,
    customData: customData,
  );
  return PlayReadyLicenseRequestEnvelope(
    proBytes: proBytes ?? pro?.raw,
    challenge: PlayReadyChallengeXml.parse(challengeXml),
    soap: soap,
    keyMessage: km,
  );
}

// ---------------------------------------------------------------------------
// PlayReady SOAP response + license payload extraction
// ---------------------------------------------------------------------------

class PlayReadySoapResponse {
  final String rawXml;
  final bool isFault;
  final PlayReadyXmlFault? fault;
  final int? errorCode;
  final String? errorCodeName;
  final String? errorMessage;
  final List<Uint8List> licenseBlobs;
  final String? licenseResponseXml;
  final String? transactionId;
  final String? licenseNonce;
  final String? responseId;
  final String? customData;
  final DateTime? expiration;
  final bool hasLicense;

  const PlayReadySoapResponse({
    required this.rawXml,
    required this.isFault,
    this.fault,
    this.errorCode,
    this.errorCodeName,
    this.errorMessage,
    this.licenseBlobs = const [],
    this.licenseResponseXml,
    this.transactionId,
    this.licenseNonce,
    this.responseId,
    this.customData,
    this.expiration,
    this.hasLicense = false,
  });

  bool get hasError => isFault || errorCode != null;

  static PlayReadySoapResponse parseBytes(Uint8List bytes) =>
      parse(decodePlayReadyText(bytes));

  static PlayReadySoapResponse parse(String xml) {
    final cleaned = _stripXmlComments(xml).trim();
    if (cleaned.isEmpty) {
      throw _prError(
          'playready.invalidResponse', 'PlayReady SOAP response is empty');
    }
    final faultEl = _firstElement(cleaned, 'Fault');
    PlayReadyXmlFault? fault;
    if (faultEl != null) {
      final inner = faultEl.inner ?? '';
      final code = _firstElementText(inner, 'faultcode') ??
          _firstElementText(inner, 'Value');
      final str = _firstElementText(inner, 'faultstring') ??
          _firstElementText(inner, 'Text') ??
          _firstElementText(inner, 'Reason');
      fault = PlayReadyXmlFault(code: code, string: str);
    }
    final errorCodeText = _firstElementText(cleaned, 'ErrorCode') ??
        _firstElementText(cleaned, 'ErrorNumber');
    final errorMsg = _firstElementText(cleaned, 'ErrorMessage') ??
        _firstElementText(cleaned, 'ErrorDescription') ??
        _firstElementText(cleaned, 'Error');
    int? numericError = _parseNumericCode(errorCodeText);
    if (numericError == null) {
      numericError = _parseNumericCode(fault?.string) ??
          _parseNumericCode(fault?.code) ??
          _parseNumericCode(errorMsg);
    }
    // Some servers put the HRESULT directly in a <Fault> text or <Code>.
    if (numericError == null && fault != null) {
      numericError = _parseNumericCode(cleaned);
    }

    String? licenseResponseXml;
    final blobs = <Uint8List>[];
    final licenseResponseEl = _firstElement(cleaned, 'LicenseResponse');
    if (licenseResponseEl != null) {
      final inner = licenseResponseEl.inner?.trim() ?? '';
      if (inner.isNotEmpty) {
        if (inner.contains('<')) {
          licenseResponseXml = inner;
        } else {
          final decoded = decodeBase64Lenient(inner);
          if (decoded == null || decoded.isEmpty) {
            throw _prError('playready.invalidResponse',
                'LicenseResponse is not valid XML or base64');
          }
          final asText = _tryUtf8(decoded)?.trim() ?? '';
          if (asText.startsWith('<') || asText.startsWith('{')) {
            licenseResponseXml = asText;
            if (asText.startsWith('{')) {
              blobs.add(decoded);
            }
          } else {
            blobs.add(decoded);
          }
        }
      }
    }
    final licenseScope = licenseResponseXml ?? cleaned;
    // If the license response itself was a clear JSON payload, skip XML scan.
    if (blobs.isEmpty && licenseResponseXml != null) {
      for (final el in _extractElements(licenseScope, 'License')) {
        if (el.inner == null) continue;
        String text = _stripCdata(el.inner!).trim();
        if (text.isEmpty) continue;
        if (text.startsWith('{') || text.startsWith('<')) {
          blobs.add(Uint8List.fromList(utf8.encode(text)));
        } else {
          text = text.replaceAll(RegExp(r'\s+'), '');
          final decoded = decodeBase64Lenient(text);
          if (decoded == null || decoded.isEmpty) {
            throw _prError('playready.invalidResponse',
                'License element is not valid base64');
          }
          blobs.add(decoded);
        }
      }
    } else if (blobs.isEmpty) {
      for (final el in _extractElements(licenseScope, 'License')) {
        if (el.inner == null) continue;
        final text = _stripCdata(el.inner!).trim();
        if (text.isEmpty) continue;
        final decoded = decodeBase64Lenient(text.replaceAll(RegExp(r'\s+'), ''));
        if (decoded == null || decoded.isEmpty) {
          throw _prError('playready.invalidResponse',
              'License element is not valid base64');
        }
        blobs.add(decoded);
      }
    }

    final transactionId = _firstElementText(cleaned, 'TransactionID') ??
        _firstElementText(cleaned, 'TransactionId');
    final licenseNonce = _firstElementText(cleaned, 'LicenseNonce');
    final responseId = _firstElementText(cleaned, 'ResponseID') ??
        _firstElementText(cleaned, 'ResponseId');
    final customData = _firstElementText(cleaned, 'CustomData');
    final expirationText = _firstElementText(cleaned, 'Expiration') ??
        _firstElementText(cleaned, 'ExpirationDate') ??
        _firstElementText(cleaned, 'EndDate') ??
        _firstElementText(cleaned, 'LicenseExpiration');
    final expiration = parsePlayReadyDateTime(expirationText);

    final hasError = fault != null || numericError != null || errorMsg != null;
    if (!hasError && blobs.isEmpty && licenseResponseEl == null) {
      throw _prError(
          'playready.invalidResponse',
          'PlayReady SOAP response contains no license, error code or SOAP fault');
    }
    return PlayReadySoapResponse(
      rawXml: cleaned,
      isFault: fault != null || hasError,
      fault: fault,
      errorCode: numericError,
      errorCodeName: numericError == null ? null : PlayReadyErrorCodes.name(numericError),
      errorMessage: errorMsg ?? fault?.string,
      licenseBlobs: List.unmodifiable(blobs),
      licenseResponseXml: licenseResponseXml,
      transactionId: transactionId,
      licenseNonce: licenseNonce,
      responseId: responseId,
      customData: customData,
      expiration: expiration,
      hasLicense: blobs.isNotEmpty,
    );
  }

  LicenseProtocolException toException({int? httpStatus}) {
    if (errorCode != null) {
      final code = PlayReadyErrorCodes.protocolCode(errorCode!);
      final name = errorCodeName ?? PlayReadyErrorCodes.name(errorCode!);
      final msg = errorMessage ?? fault?.string ?? 'PlayReady server error';
      return _prError(
        code,
        '$name (${errorCodeHex(errorCode!)}): $msg',
        httpStatus: httpStatus,
        numericCode: errorCode,
        retryable: PlayReadyErrorCodes.isRetryable(errorCode!),
      );
    }
    if (fault != null) {
      return _prError(
        'playready.soapFault',
        'PlayReady SOAP fault${fault!.code == null ? '' : ' ${fault!.code}'}: '
            '${fault!.string ?? 'unknown fault'}',
        httpStatus: httpStatus,
        retryable: false,
      );
    }
    return _prError('playready.serverError',
        errorMessage ?? 'PlayReady server returned an error',
        httpStatus: httpStatus);
  }
}

String? _tryUtf8(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } catch (_) {
    return null;
  }
}

/// Build a PlayReady SOAP response matching the real AcquireLicenseResponse
/// nesting, with base64 `<License>` blobs. Used by tests/mock servers and tools.
String buildPlayReadySoapResponse({
  List<Uint8List> licenses = const [],
  String? transactionId,
  String? customData,
  String? licenseNonce,
  String? responseId,
  DateTime? expiration,
  int? errorCode,
  String? errorMessage,
  bool asSoapFault = false,
  bool soap12 = false,
}) {
  final envPrefix = soap12 ? 'soap12' : 'soap';
  final envNs = soap12 ? playReadySoap12Namespace : playReadySoap11Namespace;
  final buf = StringBuffer();
  buf.write('<?xml version="1.0" encoding="utf-8"?>');
  buf.write('<$envPrefix:Envelope xmlns:$envPrefix="$envNs" '
      'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
      'xmlns:xsd="http://www.w3.org/2001/XMLSchema">');
  buf.write('<$envPrefix:Body>');
  if (errorCode != null || asSoapFault) {
    final codeName =
        errorCode == null ? '' : PlayReadyErrorCodes.name(errorCode);
    final faultString = [
      if (errorCode != null) '${errorCodeHex(errorCode)} $codeName',
      if (errorMessage != null && errorMessage.isNotEmpty) errorMessage,
    ].join(': ');
    buf.write('<$envPrefix:Fault>');
    buf.write('<faultcode>$envPrefix:Receiver</faultcode>');
    buf.write('<faultstring>${playReadyXmlEscape(faultString)}</faultstring>');
    buf.write('<detail>');
    if (errorCode != null) {
      buf.write('<ErrorCode>${errorCodeHex(errorCode)}</ErrorCode>');
    }
    if (errorMessage != null && errorMessage.isNotEmpty) {
      buf.write('<ErrorMessage>${playReadyXmlEscape(errorMessage)}</ErrorMessage>');
    }
    if (customData != null && customData.isNotEmpty) {
      buf.write('<CustomData>${playReadyXmlEscape(customData)}</CustomData>');
    }
    buf.write('</detail>');
    buf.write('</$envPrefix:Fault>');
  } else {
    buf.write(
        '<AcquireLicenseResponse xmlns="$playReadyProtocolsNamespace">'
        '<AcquireLicenseResult>'
        '<Response xmlns="$playReadyMessagesNamespace">'
        '<LicenseResponse xmlns="$playReadyProtocolsNamespace" Id="SignedData">'
        '<Version>1</Version><Licenses>');
    for (final blob in licenses) {
      buf.write('<License>${base64Encode(blob)}</License>');
    }
    buf.write('</Licenses>');
    if (transactionId != null && transactionId.isNotEmpty) {
      buf.write('<Acknowledgement><TransactionID>'
          '${playReadyXmlEscape(transactionId)}</TransactionID></Acknowledgement>');
    }
    if (licenseNonce != null && licenseNonce.isNotEmpty) {
      buf.write('<LicenseNonce>${playReadyXmlEscape(licenseNonce)}</LicenseNonce>');
    }
    if (responseId != null && responseId.isNotEmpty) {
      buf.write('<ResponseID>${playReadyXmlEscape(responseId)}</ResponseID>');
    }
    if (expiration != null) {
      buf.write('<Expiration>${expiration.toUtc().toIso8601String()}</Expiration>');
    }
    if (customData != null && customData.isNotEmpty) {
      buf.write('<CustomData>${playReadyXmlEscape(customData)}</CustomData>');
    }
    buf.write('</LicenseResponse>');
    buf.write('</Response>');
    buf.write('</AcquireLicenseResult>');
    buf.write('</AcquireLicenseResponse>');
  }
  buf.write('</$envPrefix:Body>');
  buf.write('</$envPrefix:Envelope>');
  return buf.toString();
}

/// True when a license blob is a sealed XMR PlayReady license (base64 `WE1S`
/// decodes to ASCII `XMR`). Such licenses can only be decrypted by a PlayReady
/// sealed CDM/device certificate.
bool playReadyLicenseBlobLooksSealed(List<int> bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x58 && // X
    bytes[1] == 0x4d && // M
    bytes[2] == 0x52 && // R
    bytes[3] == 0x00;

class PlayReadyLicensePayloadResult {
  final List<DrmKey> keys;
  final List<String> keyIds;
  final DateTime? expiration;
  final String? customData;
  final bool sealedCdm;
  final String? note;

  const PlayReadyLicensePayloadResult({
    required this.keys,
    required this.keyIds,
    this.expiration,
    this.customData,
    this.sealedCdm = false,
    this.note,
  });
}

String? _normalizeKeyBlobKid(dynamic raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  // Hex/GUID first; base64 is PlayReady little-endian GUID layout.
  final hex = tryHexToBytes(text);
  if (hex != null && hex.length == 16) return bytesToHex(hex);
  final b64 = decodeBase64Lenient(text);
  if (b64 != null && b64.length == 16) {
    return bytesToHex(playReadyGuidToKidBytes(b64));
  }
  return null;
}

String? _normalizeLicenseKeyValue(dynamic raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  return normalizeContentKeyHex(text);
}

PlayReadyLicensePayloadResult _parseJsonLicensePayload(Uint8List blob) {
  final text = utf8.decode(blob);
  dynamic decoded;
  try {
    decoded = jsonDecode(text);
  } catch (e) {
    throw _prError(
        'playready.invalidLicensePayload', 'License JSON payload is malformed: $e');
  }
  if (decoded is! Map) {
    throw _prError('playready.invalidLicensePayload',
        'License JSON payload is not an object');
  }
  final map = Map<String, dynamic>.from(decoded);
  final keys = <DrmKey>[];
  final keyIds = <String>[];
  void addKey(dynamic entry) {
    if (entry is! Map) {
      throw _prError('playready.invalidLicensePayload',
          'License JSON key entry is not an object');
    }
    final e = Map<String, dynamic>.from(entry);
    final kidRaw = e['kid'] ??
        e['kidHex'] ??
        e['kid_hex'] ??
        e['keyId'] ??
        e['key_id'] ??
        e['KID'];
    final keyRaw = e['key'] ??
        e['keyHex'] ??
        e['key_hex'] ??
        e['contentKey'] ??
        e['content_key'] ??
        e['KEY'] ??
        e['value'];
    final kid = _normalizeKeyBlobKid(kidRaw);
    if (kidRaw != null && kidRaw.toString().trim().isNotEmpty && kid == null) {
      throw _prError('playready.invalidLicensePayload',
          'License JSON KID is invalid: $kidRaw');
    }
    final key = _normalizeLicenseKeyValue(keyRaw);
    if (key == null) {
      throw _prError(
          'playready.invalidLicensePayload', 'License JSON key is missing/invalid');
    }
    final normalizedKid = kid ?? '';
    if (normalizedKid.isNotEmpty && !keyIds.contains(normalizedKid)) {
      keyIds.add(normalizedKid);
    }
    keys.add(DrmKey(
      kid: normalizedKid,
      key: key,
      type: (e['type'] ?? 'CONTENT').toString(),
    ));
  }

  final keysRaw = map['keys'] ?? map['contentKeys'] ?? map['content_keys'];
  if (keysRaw is List) {
    for (final entry in keysRaw) {
      addKey(entry);
    }
  } else if (keysRaw is Map) {
    keysRaw.forEach((k, v) {
      addKey(<String, dynamic>{'kid': k, 'key': v});
    });
  } else if (map.containsKey('kid') || map.containsKey('key') || map.containsKey('keyHex')) {
    addKey(map);
  } else {
    // Fallback: flat {"<kid>":"<key>"} object.
    for (final entry in map.entries) {
      if (entry.value is String &&
          _normalizeKeyBlobKid(entry.key) != null &&
          _normalizeLicenseKeyValue(entry.value) != null) {
        addKey(<String, dynamic>{'kid': entry.key, 'key': entry.value});
      }
    }
  }
  final rawKeyIds = map['keyIds'] ?? map['kids'];
  if (rawKeyIds is List) {
    for (final k in rawKeyIds) {
      final kid = _normalizeKeyBlobKid(k);
      if (kid != null && !keyIds.contains(kid)) keyIds.add(kid);
    }
  }
  if (keys.isEmpty && keyIds.isEmpty) {
    throw _prError('playready.invalidLicensePayload',
        'License JSON payload contains no keys or KIDs');
  }
  final expiration = parsePlayReadyDateTime(
      map['expiration'] ?? map['expires'] ?? map['expirationDate'] ?? map['endDate']);
  final customRaw = map['customData'] ?? map['custom_data'];
  final customData = customRaw == null
      ? null
      : customRaw is String
          ? customRaw
          : jsonEncode(customRaw);
  return PlayReadyLicensePayloadResult(
    keys: List.unmodifiable(keys),
    keyIds: List.unmodifiable(keyIds),
    expiration: expiration,
    customData: customData,
  );
}

String? _xmlChildText(String xml, String tag) => _firstElementText(xml, tag);

PlayReadyLicensePayloadResult _parseXmlLicensePayload(Uint8List blob) {
  final xml = decodePlayReadyText(blob);
  final cleaned = _stripXmlComments(xml);
  final entries = <({Map<String, String> attrs, String? inner})>[];
  for (final tag in const ['Key', 'LicenseKey', 'ContentKey']) {
    for (final el in _extractElements(cleaned, tag)) {
      final attrs = _parseXmlAttributes(el.attributes);
      final inner = el.inner;
      // A bare <KEY>hex</KEY> element belongs to the paired KID/KEY fallback
      // below, not to an attribute-style <Key .../> entry.
      if (tag == 'Key' &&
          attrs.isEmpty &&
          (inner == null || inner.trim().isEmpty || !inner.contains('<'))) {
        continue;
      }
      entries.add((attrs: attrs, inner: inner));
    }
  }
  final keys = <DrmKey>[];
  final keyIds = <String>[];
  void add(String? kidRaw, String? keyRaw, {String type = 'CONTENT'}) {
    if (kidRaw == null || keyRaw == null) {
      throw _prError('playready.invalidLicensePayload',
          'License XML key entry is missing KID or KEY');
    }
    final kid = _normalizeKeyBlobKid(kidRaw);
    if (kid == null) {
      throw _prError(
          'playready.invalidLicensePayload', 'License XML KID is invalid: $kidRaw');
    }
    final key = _normalizeLicenseKeyValue(keyRaw);
    if (key == null) {
      throw _prError(
          'playready.invalidLicensePayload', 'License XML key is invalid');
    }
    if (!keyIds.contains(kid)) keyIds.add(kid);
    keys.add(DrmKey(kid: kid, key: key, type: type));
  }

  if (entries.isNotEmpty) {
    for (final e in entries) {
      final inner = e.inner ?? '';
      final kid = _attrIgnoreCase(e.attrs, 'kid') ??
          _attrIgnoreCase(e.attrs, 'keyid') ??
          _attrIgnoreCase(e.attrs, 'key_id') ??
          _attrIgnoreCase(e.attrs, 'KID') ??
          _xmlChildText(inner, 'KID') ??
          _xmlChildText(inner, 'KeyID');
      final key = _attrIgnoreCase(e.attrs, 'key') ??
          _attrIgnoreCase(e.attrs, 'keyhex') ??
          _attrIgnoreCase(e.attrs, 'contentkey') ??
          _xmlChildText(inner, 'KEY') ??
          _xmlChildText(inner, 'Key');
      final type = _attrIgnoreCase(e.attrs, 'type') ?? 'CONTENT';
      add(kid, key, type: type);
    }
  } else {
    // Pair <KID>/<KEY> child elements.
    final kids = _allElementTexts(cleaned, 'KID');
    final keyTexts = _allElementTexts(cleaned, 'KEY');
    final count = kids.length < keyTexts.length ? kids.length : keyTexts.length;
    for (var i = 0; i < count; i++) {
      add(kids[i], keyTexts[i]);
    }
  }
  if (keys.isEmpty) {
    throw _prError('playready.invalidLicensePayload',
        'License XML payload contains no key entries');
  }
  final expiration = parsePlayReadyDateTime(
      _xmlChildText(cleaned, 'Expiration') ??
          _xmlChildText(cleaned, 'ExpirationDate') ??
          _xmlChildText(cleaned, 'EndDate'));
  final customData = _xmlChildText(cleaned, 'CustomData');
  return PlayReadyLicensePayloadResult(
    keys: List.unmodifiable(keys),
    keyIds: List.unmodifiable(keyIds),
    expiration: expiration,
    customData: customData,
  );
}

/// Parse one decoded `<License>` blob.
///
/// * `XMR` blobs are reported as `sealedCdm: true` (no keys; requires platform
///   PlayReady CDM/device certificate).
/// * UTF-8 JSON/XML clear-key payloads are parsed into [DrmKey]s (used by
///   mock/clear license servers and external-key tooling).
PlayReadyLicensePayloadResult parsePlayReadyLicenseBlob(Uint8List blob) {
  if (playReadyLicenseBlobLooksSealed(blob)) {
    return const PlayReadyLicensePayloadResult(
      keys: [],
      keyIds: [],
      sealedCdm: true,
      note: playReadySealedCdmLimitation,
    );
  }
  var start = 0;
  if (blob.length >= 3 &&
      blob[0] == 0xef &&
      blob[1] == 0xbb &&
      blob[2] == 0xbf) {
    start = 3;
  }
  while (start < blob.length &&
      (blob[start] == 0x20 ||
          blob[start] == 0x09 ||
          blob[start] == 0x0a ||
          blob[start] == 0x0d)) {
    start++;
  }
  if (start >= blob.length) {
    throw _prError(
        'playready.invalidLicensePayload', 'License payload is empty');
  }
  final trimmed = Uint8List.sublistView(blob, start);
  if (trimmed[0] == 0x7b) {
    return _parseJsonLicensePayload(trimmed);
  }
  if (trimmed[0] == 0x3c) {
    return _parseXmlLicensePayload(trimmed);
  }
  return PlayReadyLicensePayloadResult(
    keys: const [],
    keyIds: const [],
    sealedCdm: false,
    note: 'Unrecognized PlayReady license payload (${blob.length} bytes). '
        'Binary XMR licenses need a platform sealed CDM; clear-key payloads '
        'must be JSON or XML.',
  );
}

// ---------------------------------------------------------------------------
// Domain / license server URL resolution
// ---------------------------------------------------------------------------

class PlayReadyLicenseUrlResolution {
  final Uri? licenseUrl;
  final Uri? domainServiceUrl;
  final String? dsId;
  final String source;

  const PlayReadyLicenseUrlResolution({
    this.licenseUrl,
    this.domainServiceUrl,
    this.dsId,
    required this.source,
  });

  Uri requireLicenseUrl() {
    final url = licenseUrl;
    if (url == null) {
      throw _prError('playready.missingLicenseUrl',
          'No PlayReady license URL found (checked override, WRMHEADER LA_URL, PRO record 2, manifest); source=$source');
    }
    return url;
  }
}

Uri? _resolveAndValidateUrl(String? raw, Uri? manifestUri, String field) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return null;
  final parsed = Uri.tryParse(text);
  if (parsed == null) {
    throw _prError('playready.invalidUrl', 'Invalid $field URL: $text');
  }
  final resolved = parsed.hasScheme ? parsed : manifestUri?.resolveUri(parsed);
  if (resolved == null || !resolved.hasScheme) {
    throw _prError('playready.invalidUrl',
        'Relative $field URL "$text" cannot be resolved without a manifest URL');
  }
  final scheme = resolved.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    throw _prError('playready.invalidUrl',
        '$field URL must be http(s), got "$resolved"');
  }
  return resolved;
}

/// Resolve the PlayReady license server URL with precedence:
/// explicit override > WRMHEADER `<LA_URL>` > PRO record type 2 > manifest
/// `Laurl`/ContentProtection URL. Also validates an optional domain service URL
/// and exposes the header `DS_ID`.
class PlayReadyLicenseUrlResolver {
  static PlayReadyLicenseUrlResolution resolve({
    String? overrideUrl,
    String? wrmHeaderLicenseUrl,
    PlayReadyPro? pro,
    String? manifestLicenseUrl,
    Uri? manifestUri,
    String? domainServiceUrl,
  }) {
    final candidates = <(String, String?)>[
      ('override', overrideUrl),
      ('wrmheader', wrmHeaderLicenseUrl ?? pro?.header?.licenseUrl),
      ('proRecord2', pro?.licenseUrl),
      ('manifest', manifestLicenseUrl),
    ];
    Uri? licenseUrl;
    var source = 'none';
    for (final (name, raw) in candidates) {
      final resolved = _resolveAndValidateUrl(raw, manifestUri, 'license server');
      if (resolved != null) {
        licenseUrl = resolved;
        source = name;
        break;
      }
    }
    final domain = _resolveAndValidateUrl(
        domainServiceUrl, manifestUri, 'domain service');
    return PlayReadyLicenseUrlResolution(
      licenseUrl: licenseUrl,
      domainServiceUrl: domain,
      dsId: pro?.header?.dsId,
      source: source,
    );
  }
}

// ---------------------------------------------------------------------------
// PlayReadyLicenseClient
// ---------------------------------------------------------------------------

class PlayReadyLicenseResult {
  final List<DrmKey> keys;
  final List<String> keyIds;
  final DateTime? expiration;
  final String? customData;
  final String? transactionId;
  final String? licenseNonce;
  final String? responseId;
  final bool sealedCdmDetected;
  final List<Uint8List> licenseBlobs;
  final String? rawResponseXml;
  final int? httpStatus;

  const PlayReadyLicenseResult({
    required this.keys,
    required this.keyIds,
    this.expiration,
    this.customData,
    this.transactionId,
    this.licenseNonce,
    this.responseId,
    this.sealedCdmDetected = false,
    this.licenseBlobs = const [],
    this.rawResponseXml,
    this.httpStatus,
  });

  bool get hasKeys => keys.isNotEmpty;
}

Map<String, String> _mergeHttpHeaders(Map<String, String> base, Map<String, String> extra) {
  final result = <String, String>{};
  final names = <String, String>{};
  void put(String name, String value) {
    final lower = name.toLowerCase();
    final existing = names[lower];
    if (existing != null && existing != name) result.remove(existing);
    names[lower] = name;
    result[name] = value;
  }

  base.forEach(put);
  extra.forEach(put);
  return result;
}

class PlayReadyLicenseClient {
  final Uri licenseUrl;
  final LicenseHttpTransport httpTransport;
  final Duration timeout;
  final String soapAction;
  final Map<String, String> defaultHeaders;
  final bool soap12;

  const PlayReadyLicenseClient({
    required this.licenseUrl,
    this.httpTransport = const IoSocketLicenseHttpTransport(),
    this.timeout = const Duration(seconds: 20),
    this.soapAction = playReadySoapActionAcquireLicense,
    this.defaultHeaders = const {},
    this.soap12 = false,
  });

  /// Acquire a PlayReady license over SOAP/HTTP.
  ///
  /// Pass either a [pro] (or [proBytes]/[wrmHeaderXml]) to build a protocol
  /// request, or [platformChallenge] supplied by a real sealed-CDM adapter
  /// (`PlayReadyKeyMessage` XML UTF-16/UTF-8 or a complete SOAP request).
  /// [requireKeys] defaults to true: sealed XMR responses without clear keys
  /// throw `playready.sealedCdmRequired`; set false to inspect the response and
  /// `sealedCdmDetected` without keys.
  Future<PlayReadyLicenseResult> acquireLicense({
    PlayReadyPro? pro,
    Uint8List? proBytes,
    String? wrmHeaderXml,
    String? customData,
    Uint8List? platformChallenge,
    Map<String, String>? extraHeaders,
    bool requireKeys = true,
    Uri? overrideLicenseUrl,
  }) async {
    final target = overrideLicenseUrl ?? licenseUrl;
    if (target.scheme != 'http' && target.scheme != 'https') {
      throw _prError(
          'playready.invalidUrl', 'License URL must be http(s): $target');
    }
    Uint8List requestBody;
    Map<String, String> headers;
    if (platformChallenge != null && platformChallenge.isNotEmpty) {
      final prepared = _preparePlatformChallenge(platformChallenge);
      requestBody = prepared.body;
      headers = _mergeHttpHeaders(
        _mergeHttpHeaders(defaultHeaders, prepared.headers),
        extraHeaders ?? const {},
      );
    } else {
      final envelope = buildPlayReadyLicenseRequest(
        pro: pro,
        proBytes: proBytes,
        wrmHeaderXml: wrmHeaderXml,
        customData: customData,
        action: soapAction,
        headers: defaultHeaders,
        soap12: soap12,
      );
      requestBody = envelope.soap.toUtf8Bytes();
      headers = _mergeHttpHeaders(
          envelope.soap.httpHeaders, extraHeaders ?? const {});
      if (!headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
        headers['Content-Type'] =
            soap12 ? 'application/soap+xml; charset=utf-8' : 'text/xml; charset=utf-8';
      }
    }
    LicenseHttpResponse response;
    try {
      response = await httpTransport.send(LicenseHttpRequest(
        uri: target,
        method: 'POST',
        headers: headers,
        body: requestBody,
        timeout: timeout,
      ));
    } on LicenseProtocolException catch (e) {
      final mappedCode = e.code.startsWith('playready.')
          ? e.code
          : e.code == 'timeout'
              ? 'playready.timeout'
              : 'playready.${e.code}';
      throw LicenseProtocolException(
        mappedCode,
        e.message,
        numericCode: e.numericCode,
        retryable: e.retryable,
      );
    } catch (e) {
      throw _prError('playready.network',
          'PlayReady license request failed: $e',
          retryable: true);
    }
    final responseText = _decodeResponseText(response.body);
    if (!response.isSuccess) {
      LicenseProtocolException? mapped;
      if (responseText.contains('<')) {
        try {
          final parsed = PlayReadySoapResponse.parse(responseText);
          if (parsed.hasError) {
            mapped = parsed.toException(httpStatus: response.statusCode);
          }
        } catch (_) {
          // Fall through to HTTP status mapping.
        }
      }
      if (mapped != null) throw mapped;
      final code = switch (response.statusCode) {
        400 => 'playready.invalidRequest',
        401 || 403 => 'playready.unauthorized',
        404 => 'playready.notFound',
        408 || 504 => 'playready.timeout',
        429 => 'playready.throttled',
        >= 500 => 'playready.serverError',
        _ => 'playready.httpError',
      };
      final snippet = responseText.trim();
      throw _prError(
        code,
        'PlayReady license server HTTP ${response.statusCode}'
            '${snippet.isEmpty ? '' : ': ${snippet.length > 300 ? snippet.substring(0, 300) : snippet}'}',
        httpStatus: response.statusCode,
        retryable: response.statusCode == 429 ||
            response.statusCode == 408 ||
            response.statusCode >= 500,
      );
    }
    if (responseText.trim().isEmpty) {
      throw _prError('playready.invalidResponse',
          'PlayReady license server returned an empty response',
          httpStatus: response.statusCode);
    }
    PlayReadySoapResponse soapResponse;
    try {
      soapResponse = PlayReadySoapResponse.parse(responseText);
    } on LicenseProtocolException catch (e) {
      throw _prError(e.code, e.message,
          httpStatus: response.statusCode, numericCode: e.numericCode);
    } catch (e) {
      throw _prError('playready.invalidResponse',
          'PlayReady SOAP response is malformed: $e',
          httpStatus: response.statusCode);
    }
    if (soapResponse.hasError) {
      throw soapResponse.toException(httpStatus: response.statusCode);
    }
    final keys = <DrmKey>[];
    final keyIds = <String>[];
    DateTime? expiration = soapResponse.expiration;
    String? resolvedCustomData = soapResponse.customData;
    var sealed = false;
    String? unparsedNote;
    for (final blob in soapResponse.licenseBlobs) {
      final parsed = parsePlayReadyLicenseBlob(blob);
      sealed = sealed || parsed.sealedCdm;
      unparsedNote ??= parsed.note;
      for (final k in parsed.keys) {
        final sig = '${k.kid}:${k.key}:${k.type}';
        final exists = keys.any((e) => '${e.kid}:${e.key}:${e.type}' == sig);
        if (!exists) keys.add(k);
      }
      for (final kid in parsed.keyIds) {
        if (!keyIds.contains(kid)) keyIds.add(kid);
      }
      if (parsed.expiration != null &&
          (expiration == null || parsed.expiration!.isBefore(expiration))) {
        expiration = parsed.expiration;
      }
      if (resolvedCustomData == null && parsed.customData != null) {
        resolvedCustomData = parsed.customData;
      }
    }
    if (keys.isNotEmpty) {
      for (final k in keys) {
        if (k.kid.isNotEmpty && !keyIds.contains(k.kid)) keyIds.add(k.kid);
      }
    }
    if (keys.isEmpty && requireKeys) {
      if (sealed) {
        throw _prError(
          'playready.sealedCdmRequired',
          '$playReadySealedCdmLimitation '
              'Response had ${soapResponse.licenseBlobs.length} sealed license blob(s).',
          httpStatus: response.statusCode,
        );
      }
      if (soapResponse.licenseBlobs.isEmpty && !soapResponse.hasLicense) {
        throw _prError('playready.noLicense',
            'PlayReady response did not contain a license',
            httpStatus: response.statusCode);
      }
      throw _prError(
        'playready.noContentKeys',
        unparsedNote ??
            'PlayReady license response contained no extractable CONTENT keys',
        httpStatus: response.statusCode,
      );
    }
    return PlayReadyLicenseResult(
      keys: List.unmodifiable(keys),
      keyIds: List.unmodifiable(keyIds),
      expiration: expiration,
      customData: resolvedCustomData,
      transactionId: soapResponse.transactionId,
      licenseNonce: soapResponse.licenseNonce,
      responseId: soapResponse.responseId,
      sealedCdmDetected: sealed,
      licenseBlobs: List.unmodifiable(soapResponse.licenseBlobs),
      rawResponseXml: responseText,
      httpStatus: response.statusCode,
    );
  }

  String _decodeResponseText(Uint8List body) {
    if (body.isEmpty) return '';
    if (body.length >= 2 &&
        ((body[0] == 0xff && body[1] == 0xfe) ||
            (body[0] == 0xfe && body[1] == 0xff))) {
      return decodePlayReadyText(body);
    }
    try {
      return utf8.decode(body).trim();
    } catch (_) {
      return decodePlayReadyText(body);
    }
  }

  ({Uint8List body, Map<String, String> headers}) _preparePlatformChallenge(
      Uint8List challenge) {
    String? text;
    try {
      text = decodePlayReadyText(challenge);
    } catch (_) {
      text = null;
    }
    if (text != null && text.contains('PlayReadyKeyMessage')) {
      final km = PlayReadyKeyMessage.parse(text);
      var body = km.challenge;
      // The decoded challenge is normally a UTF-8/UTF-16 SOAP XML body.
      try {
        final decoded = decodePlayReadyText(body);
        if (decoded.trimLeft().startsWith('<')) {
          body = Uint8List.fromList(utf8.encode(decoded));
        }
      } catch (_) {
        // Keep raw challenge bytes.
      }
      return (body: body, headers: Map<String, String>.from(km.headers));
    }
    if (text != null && text.trimLeft().startsWith('<')) {
      return (body: Uint8List.fromList(utf8.encode(text.trim())), headers: const {});
    }
    return (body: challenge, headers: const {});
  }
}

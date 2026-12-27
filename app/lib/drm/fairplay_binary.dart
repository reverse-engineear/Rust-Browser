// Apple FairPlay Streaming protocol-level codecs and key-exchange state
// machine.
//
// Implemented here (pure Dart, no Flutter/FFI):
//   * FairPlay SPC v1/v2 binary container parsing/building and TLLV parsing
//   * FairPlay CKC binary container parsing/building, TLLV slabs, and real
//     anti-replay/session-key unwrapping when the platform CDM supplies the
//     session materials (R1, anti-replay seed, SK)
//   * synthetic CKC/SPC fixture builders with the documented wire layout
//   * SPCP key-exchange envelope framing (magic/version/type/error codes)
//   * `skd://` content-id mapping helpers
//   * `FairPlayKeyExchange` state machine with injectable certificate provider,
//     SPC provider, license transport and external-key fallback
//
// NOT implemented (platform/device bound): generating a genuine Apple SPC
// requires the FairPlay device CDM / Apple FPS certificate private key and
// KSM-side D-function. Those are injected through `FairPlaySpcProvider` and
// `FairPlaySpcArtifact`; the external key map can be used instead when no
// device CDM is available. See docs/drm_protocols.md.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;
import 'cenc_crypto.dart';
import 'fairplay.dart';
import 'license_protocols.dart';

// ---------------------------------------------------------------------------
// FairPlay binary constants (public FairPlay Streaming wire layout)
// ---------------------------------------------------------------------------

const int fairPlaySpcVersion1 = 1;
const int fairPlaySpcVersion2 = 2;
const int fairPlaySpcHeaderV1Length = 176;
const int fairPlaySpcHeaderV2Length = 304;
const int fairPlaySpcWrappedKeyV1Length = 128;
const int fairPlaySpcWrappedKeyV2Length = 256;
const int fairPlayCertHashLength = 20;

/// SPC/PRH TLLV tags (Apple FairPlay Streaming public TLLV identifiers).
const int fpTagAssetId = 0x1bf7f53f5d5d5a1f;
const int fpTagTransactionId = 0x47aa7ad3440577de;
const int fpTagAntiReplaySeed = 0x89c90f12204106b2;
const int fpTagSessionKeyR1 = 0x3d1a10b8bffac2ec;
const int fpTagSessionKeyR1Integrity = 0xb349d4809e910687;
const int fpTagR2 = 0x71b5595ac1521133;
const int fpTagReturnRequest = 0x19f9d4e5ab7609cb;
const int fpTagProtocolVersionsSupported = 0x67b8fb79ecce1a13;
const int fpTagProtocolVersionUsed = 0x5d81bcbcc7f61703;
const int fpTagStreamingIndicator = 0xabb0256a31843974;
const int fpTagMediaPlaybackState = 0xeb8efdf2b25ab3a0;
const int fpTagClientCapabilities = 0x9c02af3253c07fb2;
const int fpTagDeviceInfo = 0xd43fc6abc596aae7;

/// CKC TLLV tags.
const int fpTagEncryptedCk = 0x58b38165af0e3d5a;
const int fpTagCkcR1 = 0xea74c4645d5efee9;
const int fpTagCkcExtendedCk = 0x657f8b8da628ef83;
const int fpTagSessionKeyVersionUsed = 0x42ca089e8e9fa924;
const int fpTagDurationCk = 0x47acf6a418cd091a;
const int fpTagHdcp = 0x2e52f1530d8ddb4a;
const int fpTagSecurityLevelRequired = 0x644cb1dac0313250;
const int fpTagOfflineKey = 0x6375d9727060218c;

String fairPlayTllvTagName(int tag) {
  switch (tag) {
    case fpTagAssetId:
      return 'AssetID';
    case fpTagTransactionId:
      return 'TransactionID';
    case fpTagAntiReplaySeed:
      return 'AntiReplaySeed';
    case fpTagSessionKeyR1:
      return '[SK..R1]';
    case fpTagSessionKeyR1Integrity:
      return '[SK..R1]Integrity';
    case fpTagR2:
      return 'R2';
    case fpTagReturnRequest:
      return 'ReturnTagRequest';
    case fpTagProtocolVersionsSupported:
      return 'ProtocolVersionsSupported';
    case fpTagProtocolVersionUsed:
      return 'ProtocolVersionUsed';
    case fpTagStreamingIndicator:
      return 'StreamingIndicator';
    case fpTagMediaPlaybackState:
      return 'MediaPlaybackState';
    case fpTagClientCapabilities:
      return 'ClientCapabilities';
    case fpTagDeviceInfo:
      return 'DeviceInfo';
    case fpTagEncryptedCk:
      return 'EncryptedCK';
    case fpTagCkcR1:
      return 'R1';
    case fpTagCkcExtendedCk:
      return 'ExtendedCK';
    case fpTagSessionKeyVersionUsed:
      return 'SessionKeyVersionUsed';
    case fpTagDurationCk:
      return 'DurationCK';
    case fpTagHdcp:
      return 'HDCPEnforcement';
    case fpTagSecurityLevelRequired:
      return 'SecurityLevelRequired';
    case fpTagOfflineKey:
      return 'OfflineKey';
    default:
      return '0x${(tag >>> 32).toRadixString(16).padLeft(8, '0')}'
          '${(tag & 0xffffffff).toRadixString(16).padLeft(8, '0')}';
  }
}

LicenseProtocolException _fpError(
  String code,
  String message, {
  int? numericCode,
  bool retryable = false,
}) =>
    LicenseProtocolException(code, message,
        numericCode: numericCode, retryable: retryable);

// ---------------------------------------------------------------------------
// TLLV (tag + block length + value length + padded value) codec
// ---------------------------------------------------------------------------

class FairPlayTllvBlock {
  final int tag;
  final Uint8List value;
  final int blockLength;

  const FairPlayTllvBlock({
    required this.tag,
    required this.value,
    required this.blockLength,
  });

  int get paddingLength => blockLength - value.length;
  String get tagName => fairPlayTllvTagName(tag);

  @override
  String toString() =>
      'FairPlayTllvBlock($tagName, value=${value.length}B, block=${blockLength}B)';
}

/// Encode one FairPlay TLLV block.
///
/// Layout (big-endian): `tag u64 | blockLength u32 | valueLength u32 | value |
/// padding`. `blockLength` counts value+padding (not the 16-byte header) and is
/// padded to a 16-byte boundary by default.
Uint8List encodeFairPlayTllvBlock(
  int tag,
  List<int> value, {
  bool alignTo16 = true,
  int? forcedBlockLength,
  List<int>? padding,
}) {
  if (value.length > 0xffffffff) {
    throw _fpError('fairplay.invalidArgument', 'TLLV value too large');
  }
  var blockLen = forcedBlockLength ??
      (alignTo16 ? ((value.length + 15) ~/ 16) * 16 : value.length);
  if (blockLen < value.length) {
    throw _fpError('fairplay.invalidArgument',
        'TLLV blockLength $blockLen < valueLength ${value.length}');
  }
  if (alignTo16 && blockLen % 16 != 0) {
    throw _fpError('fairplay.invalidArgument',
        'TLLV blockLength $blockLen is not 16-byte aligned');
  }
  final padLen = blockLen - value.length;
  final out = Uint8List(16 + blockLen);
  final bd = ByteData.sublistView(out);
  for (var i = 0; i < 8; i++) {
    out[i] = (tag >> (8 * (7 - i))) & 0xff;
  }
  bd.setUint32(8, blockLen);
  bd.setUint32(12, value.length);
  out.setAll(16, value);
  if (padding != null) {
    if (padding.length < padLen) {
      throw _fpError('fairplay.invalidArgument',
          'TLLV padding too short (${padding.length} < $padLen)');
    }
    out.setAll(16 + value.length, padding.sublist(0, padLen));
  }
  return out;
}

/// Parse a FairPlay TLLV stream with strict bounds checks.
///
/// Throws [LicenseProtocolException] on truncated headers, overrunning block
/// lengths, value lengths larger than the block, or (when requested) non
/// 16-byte-aligned blocks.
List<FairPlayTllvBlock> parseFairPlayTllvStream(
  Uint8List data, {
  bool requireBlockAlignment = false,
  int maxBlocks = 4096,
}) {
  final blocks = <FairPlayTllvBlock>[];
  if (data.isEmpty) return blocks;
  final bd = ByteData.sublistView(data);
  var off = 0;
  while (off < data.length) {
    if (blocks.length >= maxBlocks) {
      throw _fpError('fairplay.invalidTllv',
          'TLLV stream exceeds $maxBlocks blocks');
    }
    if (data.length - off < 16) {
      throw _fpError('fairplay.truncatedTllv',
          'Truncated TLLV header at offset $off (${data.length - off} bytes left)');
    }
    final tag = bd.getUint64(off);
    final blockLen = bd.getUint32(off + 8);
    final valueLen = bd.getUint32(off + 12);
    final available = data.length - (off + 16);
    if (blockLen > available) {
      throw _fpError(
          'fairplay.truncatedTllv',
          'TLLV ${fairPlayTllvTagName(tag)} block length $blockLen exceeds '
              '$available remaining bytes at offset $off');
    }
    if (valueLen > blockLen) {
      throw _fpError(
          'fairplay.invalidTllv',
          'TLLV ${fairPlayTllvTagName(tag)} value length $valueLen exceeds '
              'block length $blockLen at offset $off');
    }
    if (requireBlockAlignment && blockLen % 16 != 0) {
      throw _fpError(
          'fairplay.invalidTllv',
          'TLLV ${fairPlayTllvTagName(tag)} block length $blockLen is not '
              '16-byte aligned at offset $off');
    }
    final value =
        Uint8List.fromList(data.sublist(off + 16, off + 16 + valueLen));
    blocks.add(FairPlayTllvBlock(
        tag: tag, value: value, blockLength: blockLen));
    off += 16 + blockLen;
  }
  return blocks;
}

Uint8List encodeFairPlayTllvStream(List<({int tag, List<int> value})> items,
    {bool alignTo16 = true}) {
  final builder = BytesBuilder(copy: false);
  for (final item in items) {
    builder.add(encodeFairPlayTllvBlock(item.tag, item.value,
        alignTo16: alignTo16));
  }
  return builder.takeBytes();
}

// ---------------------------------------------------------------------------
// Asset id / skd:// content id helpers
// ---------------------------------------------------------------------------

/// Decode an asset-id TLLV value. FairPlay asset ids are opaque bytes; when
/// they are printable UTF-8 they are returned as text, otherwise lowercase hex.
String decodeFairPlayAssetId(List<int> bytes) {
  var b = bytes;
  while (b.isNotEmpty && b.last == 0) {
    b = b.sublist(0, b.length - 1);
  }
  if (b.isEmpty) return '';
  try {
    final text = utf8.decode(b);
    if (text.isNotEmpty &&
        text.runes.every((r) => r >= 0x20 && r != 0x7f)) {
      return text;
    }
  } catch (_) {
    // Fall through to hex.
  }
  return bytesToHex(b);
}

Uint8List encodeFairPlayAssetIdBytes(String assetId) {
  final trimmed = assetId.trim();
  if (trimmed.isEmpty) {
    throw _fpError('fairplay.invalidArgument', 'FairPlay asset id is empty');
  }
  return Uint8List.fromList(utf8.encode(trimmed));
}

/// Parsed `skd://` content identifier used by HLS FairPlay key requests.
class FairPlayContentIdentifier {
  final String rawUri;
  final String assetId;
  final String contentId;
  final String? keyId;
  final Map<String, String> query;

  const FairPlayContentIdentifier({
    required this.rawUri,
    required this.assetId,
    required this.contentId,
    this.keyId,
    this.query = const {},
  });

  /// Canonical `skd://` URI for the content id.
  String get uri => fairPlaySkdUriForContentId(contentId);

  Uint8List get assetIdBytes => encodeFairPlayAssetIdBytes(contentId);

  @override
  String toString() =>
      'FairPlayContentIdentifier(contentId="$contentId", keyId=${keyId ?? "null"})';
}

/// Parse `skd://<asset-id>[?kid=...]` and expose the content id in URI/string
/// and byte forms. Delegates URI syntax/percent decoding to [parseSkdUri].
FairPlayContentIdentifier parseFairPlayContentIdentifier(String skdUri) {
  final skd = parseSkdUri(skdUri);
  return FairPlayContentIdentifier(
    rawUri: skd.rawUri,
    assetId: skd.assetId,
    contentId: skd.assetId,
    keyId: skd.keyId,
    query: skd.query,
  );
}

/// Build a canonical `skd://` URI for an asset/content id.
String fairPlaySkdUriForContentId(String contentId) {
  final trimmed = contentId.trim();
  if (trimmed.isEmpty) {
    throw _fpError('fairplay.invalidArgument', 'Content id is empty');
  }
  return 'skd://${Uri.encodeComponent(trimmed)}';
}

/// SHA-1 of a FairPlay certificate/leaf blob (the certificate hash field in an
/// SPC is SHA-1 of the leaf certificate DER). Callers with a CMS bundle must
/// pass the extracted leaf certificate DER.
Uint8List fairPlayCertificateHashSha1(Uint8List certificateBytes) =>
    sha1Digest(certificateBytes);

// ---------------------------------------------------------------------------
// SPC container (Server Playback Context)
// ---------------------------------------------------------------------------

/// Parsed FairPlay SPC binary container.
///
/// v1 header (176 bytes): version(1), reserved, IV[16], wrappedKey[128],
/// certHash[20], payloadLength(4). v2 header (304 bytes): same with a 256-byte
/// RSA-2048 wrapped key. Payload is AES-128-CBC encrypted with the ephemeral
/// SPCK; the payload plaintext is a TLLV stream.
class FairPlaySpcContainer {
  final int version;
  final int reserved;
  final Uint8List dataIv;
  final Uint8List wrappedKey;
  final Uint8List certHash;
  final int payloadLength;
  final Uint8List payload;
  final Uint8List raw;

  const FairPlaySpcContainer({
    required this.version,
    required this.reserved,
    required this.dataIv,
    required this.wrappedKey,
    required this.certHash,
    required this.payloadLength,
    required this.payload,
    required this.raw,
  });

  static FairPlaySpcContainer parse(Uint8List data) {
    if (data.length < 8) {
      throw _fpError('fairplay.truncatedSpc',
          'FairPlay SPC too short (${data.length} bytes)');
    }
    final bd = ByteData.sublistView(data);
    final version = bd.getUint32(0);
    final int headerLen;
    final int wrappedLen;
    if (version == fairPlaySpcVersion1) {
      headerLen = fairPlaySpcHeaderV1Length;
      wrappedLen = fairPlaySpcWrappedKeyV1Length;
    } else if (version == fairPlaySpcVersion2) {
      headerLen = fairPlaySpcHeaderV2Length;
      wrappedLen = fairPlaySpcWrappedKeyV2Length;
    } else {
      throw _fpError(
          'fairplay.unsupportedSpcVersion',
          'Unsupported FairPlay SPC version $version (expected 1 or 2)',
          numericCode: version);
    }
    if (data.length < headerLen) {
      throw _fpError(
          'fairplay.truncatedSpc',
          'FairPlay SPC v$version header truncated '
              '(${data.length} < $headerLen bytes)');
    }
    final reserved = bd.getUint32(4);
    final iv = Uint8List.fromList(data.sublist(8, 24));
    final wrapped = Uint8List.fromList(data.sublist(24, 24 + wrappedLen));
    final certHashOff = 24 + wrappedLen;
    final certHash =
        Uint8List.fromList(data.sublist(certHashOff, certHashOff + 20));
    final payloadLenOff = certHashOff + 20;
    final payloadLength = bd.getUint32(payloadLenOff);
    final payloadStart = headerLen;
    if (payloadLength == 0 || payloadLength % 16 != 0) {
      throw _fpError(
          'fairplay.invalidSpc',
          'FairPlay SPC payload length $payloadLength is not a positive '
              'multiple of 16');
    }
    if (payloadLength > data.length - payloadStart) {
      throw _fpError(
          'fairplay.truncatedSpc',
          'FairPlay SPC payload length $payloadLength exceeds '
              '${data.length - payloadStart} available bytes');
    }
    final expected = payloadStart + payloadLength;
    if (expected != data.length) {
      throw _fpError(
          'fairplay.invalidSpc',
          'FairPlay SPC length mismatch: header+payload=$expected, '
              'actual=${data.length}');
    }
    final payload = Uint8List.fromList(data.sublist(payloadStart, expected));
    return FairPlaySpcContainer(
      version: version,
      reserved: reserved,
      dataIv: iv,
      wrappedKey: wrapped,
      certHash: certHash,
      payloadLength: payloadLength,
      payload: payload,
      raw: Uint8List.fromList(data),
    );
  }

  /// Decrypt the payload with the externally supplied 16-byte SPCK.
  Uint8List decryptPayload(List<int> spck) {
    if (spck.length != 16) {
      throw _fpError('fairplay.invalidArgument',
          'SPCK must be 16 bytes (got ${spck.length})');
    }
    return aesCbcDecryptNoPadding(spck, dataIv, payload);
  }

  /// Parse the decrypted payload TLLV stream.
  List<FairPlayTllvBlock> parsePayloadTllvs(List<int> spck) {
    final plain = decryptPayload(spck);
    return parseFairPlayTllvStream(plain, requireBlockAlignment: false);
  }

  /// True when this SPC was built for [certificateHash] (SHA-1 of leaf DER).
  bool matchesCertificateHash(List<int> certificateHash) {
    if (certificateHash.length != 20) return false;
    for (var i = 0; i < 20; i++) {
      if (certHash[i] != certificateHash[i]) return false;
    }
    return true;
  }
}

/// Build an SPC container from already-prepared fields (low-level helper).
Uint8List buildFairPlaySpcContainer({
  required int version,
  required List<int> dataIv,
  required List<int> wrappedKey,
  required List<int> certHash,
  required List<int> payload,
  int reserved = 0,
}) {
  final int headerLen;
  final int wrappedLen;
  if (version == fairPlaySpcVersion1) {
    headerLen = fairPlaySpcHeaderV1Length;
    wrappedLen = fairPlaySpcWrappedKeyV1Length;
  } else if (version == fairPlaySpcVersion2) {
    headerLen = fairPlaySpcHeaderV2Length;
    wrappedLen = fairPlaySpcWrappedKeyV2Length;
  } else {
    throw _fpError('fairplay.unsupportedSpcVersion',
        'Unsupported FairPlay SPC version $version',
        numericCode: version);
  }
  if (dataIv.length != 16) {
    throw _fpError('fairplay.invalidArgument',
        'SPC data IV must be 16 bytes (got ${dataIv.length})');
  }
  if (wrappedKey.length != wrappedLen) {
    throw _fpError(
        'fairplay.invalidArgument',
        'SPC v$version wrapped key must be $wrappedLen bytes '
            '(got ${wrappedKey.length})');
  }
  if (certHash.length != fairPlayCertHashLength) {
    throw _fpError(
        'fairplay.invalidArgument',
        'SPC certificate hash must be 20 bytes (got ${certHash.length})');
  }
  if (payload.isEmpty || payload.length % 16 != 0) {
    throw _fpError('fairplay.invalidArgument',
        'SPC payload must be a positive multiple of 16 bytes');
  }
  final out = Uint8List(headerLen + payload.length);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, version);
  bd.setUint32(4, reserved);
  out.setAll(8, dataIv);
  out.setAll(24, wrappedKey);
  out.setAll(24 + wrappedLen, certHash);
  bd.setUint32(24 + wrappedLen + 20, payload.length);
  out.setAll(headerLen, payload);
  return out;
}

/// Build a synthetic SPC container encrypted with a caller-supplied SPCK.
///
/// This is a wire-format fixture/tooling helper, NOT a device SPC: [wrappedKey]
/// is an opaque placeholder because wrapping SPCK to Apple's certificate needs
/// RSA-OAEP and a genuine certificate leaf; real SPCs are produced by the
/// platform FairPlay CDM.
Uint8List buildSyntheticFairPlaySpc({
  required List<int> spck,
  required List<int> plaintextTllv,
  required List<int> dataIv,
  required List<int> wrappedKey,
  required List<int> certHash,
  int version = fairPlaySpcVersion2,
}) {
  if (spck.length != 16) {
    throw _fpError('fairplay.invalidArgument', 'SPCK must be 16 bytes');
  }
  if (plaintextTllv.isEmpty || plaintextTllv.length % 16 != 0) {
    throw _fpError('fairplay.invalidArgument',
        'SPC plaintext TLLV must be a positive multiple of 16 bytes');
  }
  final cipher =
      aesCbcEncryptNoPadding(spck, dataIv, Uint8List.fromList(plaintextTllv));
  return buildFairPlaySpcContainer(
    version: version,
    dataIv: dataIv,
    wrappedKey: wrappedKey,
    certHash: certHash,
    payload: cipher,
  );
}

/// Extracted SPC TLLV metadata (plaintext items after the platform CDM/SPCK
/// decrypts the SPC payload).
class FairPlaySpcTllvInfo {
  final List<FairPlayTllvBlock> blocks;
  final Uint8List? rawAssetId;
  final String? assetId;
  final Uint8List? transactionId;
  final Uint8List? antiReplaySeed;
  final Uint8List? sessionKeyR1;
  final Uint8List? sessionKeyR1Integrity;
  final Uint8List? r2;
  final Uint8List? protocolVersionUsed;
  final Uint8List? mediaPlaybackState;

  const FairPlaySpcTllvInfo({
    required this.blocks,
    this.rawAssetId,
    this.assetId,
    this.transactionId,
    this.antiReplaySeed,
    this.sessionKeyR1,
    this.sessionKeyR1Integrity,
    this.r2,
    this.protocolVersionUsed,
    this.mediaPlaybackState,
  });

  Map<int, List<FairPlayTllvBlock>> get byTag {
    final out = <int, List<FairPlayTllvBlock>>{};
    for (final b in blocks) {
      out.putIfAbsent(b.tag, () => []).add(b);
    }
    return out;
  }

  FairPlayTllvBlock? first(int tag) {
    for (final b in blocks) {
      if (b.tag == tag) return b;
    }
    return null;
  }
}

FairPlaySpcTllvInfo parseFairPlaySpcTllvInfo(List<FairPlayTllvBlock> blocks) {
  final assetBlock = blocks.where((b) => b.tag == fpTagAssetId).firstOrNull;
  Uint8List? single(int tag) =>
      blocks.where((b) => b.tag == tag).firstOrNull?.value;
  return FairPlaySpcTllvInfo(
    blocks: List.unmodifiable(blocks),
    rawAssetId: assetBlock?.value,
    assetId: assetBlock == null ? null : decodeFairPlayAssetId(assetBlock.value),
    transactionId: single(fpTagTransactionId),
    antiReplaySeed: single(fpTagAntiReplaySeed),
    sessionKeyR1: single(fpTagSessionKeyR1),
    sessionKeyR1Integrity: single(fpTagSessionKeyR1Integrity),
    r2: single(fpTagR2),
    protocolVersionUsed: single(fpTagProtocolVersionUsed),
    mediaPlaybackState: single(fpTagMediaPlaybackState),
  );
}

/// Session materials retained by the platform CDM for one SPC/CKC transaction.
/// They are opaque to this library except for the raw bytes used by CKC
/// unwrapping.
class FairPlaySpcArtifact {
  final Uint8List spc;
  final Uint8List? r1;
  final Uint8List? antiReplaySeed;
  final Uint8List? sessionKey;

  const FairPlaySpcArtifact({
    required this.spc,
    this.r1,
    this.antiReplaySeed,
    this.sessionKey,
  });

  bool get hasCkcMaterials =>
      r1 != null &&
      r1!.isNotEmpty &&
      antiReplaySeed != null &&
      antiReplaySeed!.length == 16 &&
      sessionKey != null &&
      sessionKey!.length == 16;

  /// Build a synthetic artifact from TLLV parameters, wrapping the TLLV stream
  /// in a synthetic SPC v2 container encrypted with [spck].
  factory FairPlaySpcArtifact.synthetic({
    required List<int> spck,
    required List<int> dataIv,
    required List<int> wrappedKey,
    required List<int> certHash,
    required Uint8List r1,
    required Uint8List antiReplaySeed,
    required Uint8List sessionKey,
    String? assetId,
    int version = fairPlaySpcVersion2,
  }) {
    if (antiReplaySeed.length != 16) {
      throw _fpError('fairplay.invalidArgument', 'antiReplaySeed must be 16 bytes');
    }
    if (sessionKey.length != 16) {
      throw _fpError('fairplay.invalidArgument', 'sessionKey must be 16 bytes');
    }
    if (r1.isEmpty) {
      throw _fpError('fairplay.invalidArgument', 'R1 must not be empty');
    }
    final blocks = <({int tag, List<int> value})>[
      if (assetId != null && assetId.isNotEmpty)
        (tag: fpTagAssetId, value: encodeFairPlayAssetIdBytes(assetId)),
      (tag: fpTagAntiReplaySeed, value: antiReplaySeed),
      (tag: fpTagSessionKeyR1, value: r1),
      (tag: fpTagSessionKeyR1Integrity, value: sha1Digest(r1).sublist(0, 16)),
    ];
    final tllv = encodeFairPlayTllvStream(blocks);
    final spc = buildSyntheticFairPlaySpc(
      spck: spck,
      plaintextTllv: tllv,
      dataIv: dataIv,
      wrappedKey: wrappedKey,
      certHash: certHash,
      version: version,
    );
    return FairPlaySpcArtifact(
      spc: spc,
      r1: Uint8List.fromList(r1),
      antiReplaySeed: Uint8List.fromList(antiReplaySeed),
      sessionKey: Uint8List.fromList(sessionKey),
    );
  }
}

// ---------------------------------------------------------------------------
// CKC binary container + TLLV slabs + unwrap
// ---------------------------------------------------------------------------

/// Parsed FairPlay CKC outer container.
///
/// Layout: version u32 BE (=1), reserved u32 BE, IV[16], encrypted payload
/// length u32 BE, encrypted payload (AES-128-CBC with the anti-replay wrap key).
class FairPlayCkcMessage {
  static const int headerLength = 28;
  static const int supportedVersion = 1;
  final int version;
  final int reserved;
  final Uint8List iv;
  final int payloadLength;
  final Uint8List payload;
  final Uint8List raw;

  const FairPlayCkcMessage({
    required this.version,
    required this.reserved,
    required this.iv,
    required this.payloadLength,
    required this.payload,
    required this.raw,
  });

  static FairPlayCkcMessage parse(Uint8List data) {
    if (data.length < headerLength) {
      throw _fpError('fairplay.truncatedCkc',
          'FairPlay CKC shorter than $headerLength-byte header '
              '(${data.length} bytes)');
    }
    final bd = ByteData.sublistView(data);
    final version = bd.getUint32(0);
    if (version != supportedVersion) {
      throw _fpError(
          'fairplay.unsupportedCkcVersion',
          'Unsupported FairPlay CKC version $version (expected 1)',
          numericCode: version);
    }
    final reserved = bd.getUint32(4);
    final iv = Uint8List.fromList(data.sublist(8, 24));
    final payloadLen = bd.getUint32(24);
    if (payloadLen == 0 || payloadLen % 16 != 0) {
      throw _fpError(
          'fairplay.invalidCkc',
          'FairPlay CKC payload length $payloadLen is not a positive multiple '
              'of 16');
    }
    final expected = headerLength + payloadLen;
    if (expected > data.length) {
      throw _fpError(
          'fairplay.truncatedCkc',
          'FairPlay CKC declares $payloadLen payload bytes '
              '($expected total) but only ${data.length} bytes are present');
    }
    if (expected != data.length) {
      throw _fpError(
          'fairplay.invalidCkc',
          'FairPlay CKC length mismatch: declared $expected, '
              'actual ${data.length}');
    }
    return FairPlayCkcMessage(
      version: version,
      reserved: reserved,
      iv: iv,
      payloadLength: payloadLen,
      payload: Uint8List.fromList(data.sublist(headerLength, expected)),
      raw: Uint8List.fromList(data),
    );
  }

  static Uint8List build({
    required List<int> iv,
    required List<int> payload,
    int version = supportedVersion,
    int reserved = 0,
  }) {
    if (version != supportedVersion) {
      throw _fpError('fairplay.unsupportedCkcVersion',
          'Unsupported FairPlay CKC version $version',
          numericCode: version);
    }
    if (iv.length != 16) {
      throw _fpError('fairplay.invalidArgument',
          'CKC IV must be 16 bytes (got ${iv.length})');
    }
    if (payload.isEmpty || payload.length % 16 != 0) {
      throw _fpError('fairplay.invalidArgument',
          'CKC payload must be a positive multiple of 16 bytes');
    }
    final out = Uint8List(headerLength + payload.length);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, version);
    bd.setUint32(4, reserved);
    out.setAll(8, iv);
    bd.setUint32(24, payload.length);
    out.setAll(headerLength, payload);
    return out;
  }
}

class FairPlayCkcMetadata {
  final bool hasEncryptedCk;
  final bool hasExtendedCk;
  final bool hasR1;
  final Uint8List? r1;
  final Uint8List? contentIv;
  final Uint8List? encryptedContentKey;
  final Uint8List? sessionKeyVersionUsed;
  final Uint8List? duration;
  final Uint8List? hdcp;
  final Uint8List? securityLevelRequired;
  final Uint8List? offlineKey;

  const FairPlayCkcMetadata({
    required this.hasEncryptedCk,
    required this.hasExtendedCk,
    required this.hasR1,
    this.r1,
    this.contentIv,
    this.encryptedContentKey,
    this.sessionKeyVersionUsed,
    this.duration,
    this.hdcp,
    this.securityLevelRequired,
    this.offlineKey,
  });
}

/// Parse decrypted CKC TLLV slabs. CKC slabs must be 16-byte aligned.
List<FairPlayTllvBlock> parseFairPlayCkcSlabs(Uint8List plaintext) {
  if (plaintext.isEmpty || plaintext.length % 16 != 0) {
    throw _fpError(
        'fairplay.invalidCkc',
        'CKC plaintext must be a positive multiple of 16 bytes '
            '(got ${plaintext.length})');
  }
  return parseFairPlayTllvStream(plaintext,
      requireBlockAlignment: true, maxBlocks: 1024);
}

FairPlayCkcMetadata inspectFairPlayCkcSlabs(List<FairPlayTllvBlock> slabs) {
  FairPlayTllvBlock? first(int tag) =>
      slabs.where((b) => b.tag == tag).firstOrNull;
  final r1 = first(fpTagCkcR1)?.value;
  final enc = first(fpTagEncryptedCk);
  final hasEnc = enc != null;
  Uint8List? contentIv;
  Uint8List? encryptedCk;
  if (enc != null && enc.value.length >= 16) {
    contentIv = Uint8List.fromList(enc.value.sublist(0, 16));
    if (enc.value.length >= 32) {
      encryptedCk = Uint8List.fromList(enc.value.sublist(16, 32));
    }
  }
  return FairPlayCkcMetadata(
    hasEncryptedCk: hasEnc,
    hasExtendedCk: first(fpTagCkcExtendedCk) != null,
    hasR1: r1 != null,
    r1: r1,
    contentIv: contentIv,
    encryptedContentKey: encryptedCk,
    sessionKeyVersionUsed: first(fpTagSessionKeyVersionUsed)?.value,
    duration: first(fpTagDurationCk)?.value,
    hdcp: first(fpTagHdcp)?.value,
    securityLevelRequired: first(fpTagSecurityLevelRequired)?.value,
    offlineKey: first(fpTagOfflineKey)?.value,
  );
}

class FairPlayCkcUnwrapResult {
  final DrmKey key;
  final Uint8List contentIv;
  final Uint8List r1;
  final List<FairPlayTllvBlock> slabs;
  final FairPlayCkcMetadata metadata;

  const FairPlayCkcUnwrapResult({
    required this.key,
    required this.contentIv,
    required this.r1,
    required this.slabs,
    required this.metadata,
  });
}

/// Compute the FairPlay CKC anti-replay wrap key:
/// `AES-128-ECB(key = SHA1(R1)[:16], block = antiReplaySeed)`.
Uint8List fairPlayCkcWrapKey(List<int> r1, List<int> antiReplaySeed) {
  if (r1.isEmpty) {
    throw _fpError('fairplay.invalidArgument', 'R1 must not be empty');
  }
  if (antiReplaySeed.length != 16) {
    throw _fpError('fairplay.invalidArgument',
        'anti-replay seed must be 16 bytes (got ${antiReplaySeed.length})');
  }
  final arKey = sha1Digest(r1).sublist(0, 16);
  return aesEcbEncrypt(arKey, antiReplaySeed);
}

/// Decrypt the CKC payload and parse its TLLV slabs with externally supplied
/// session materials.
({Uint8List plaintext, List<FairPlayTllvBlock> slabs, FairPlayCkcMetadata metadata})
    decryptFairPlayCkcPayload(
  FairPlayCkcMessage message, {
  required List<int> r1,
  required List<int> antiReplaySeed,
}) {
  final wrapKey = fairPlayCkcWrapKey(r1, antiReplaySeed);
  final plaintext =
      aesCbcDecryptNoPadding(wrapKey, message.iv, message.payload);
  final slabs = parseFairPlayCkcSlabs(plaintext);
  if (slabs.isEmpty) {
    throw _fpError('fairplay.invalidCkc', 'CKC contains no TLLV slabs');
  }
  final r1Slab = slabs.where((b) => b.tag == fpTagCkcR1).firstOrNull;
  if (r1Slab == null) {
    throw _fpError('fairplay.invalidCkc',
        'CKC is missing the R1 echo slab required for anti-replay validation');
  }
  if (r1Slab.value.length != r1.length) {
    throw _fpError('fairplay.r1Mismatch',
        'CKC R1 echo length mismatch (expected ${r1.length}, '
            'got ${r1Slab.value.length})');
  }
  for (var i = 0; i < r1.length; i++) {
    if (r1Slab.value[i] != r1[i]) {
      throw _fpError('fairplay.r1Mismatch',
          'CKC R1 echo does not match the SPC R1 (anti-replay check failed)');
    }
  }
  return (
    plaintext: plaintext,
    slabs: slabs,
    metadata: inspectFairPlayCkcSlabs(slabs),
  );
}

/// Unwrap a CKC into a content key using platform-CDM/external session
/// materials (`r1`, `antiReplaySeed`, `sessionKey`).
///
/// Real FairPlay uses `AES-ECB(SK, encryptedCK)` for the 16-byte AES-128 content
/// key and validates the 44-byte R1 echo. The extended video key format
/// (ExtendedCK tag) requires Apple's video key derivation and is detected but
/// not unwrapped.
FairPlayCkcUnwrapResult unwrapFairPlayCkc(
  Uint8List ckcBytes, {
  required List<int> r1,
  required List<int> antiReplaySeed,
  required List<int> sessionKey,
  String? kid,
  String? assetId,
  String keyType = 'CONTENT',
}) {
  if (sessionKey.length != 16) {
    throw _fpError('fairplay.invalidArgument',
        'session key must be 16 bytes (got ${sessionKey.length})');
  }
  final message = FairPlayCkcMessage.parse(ckcBytes);
  final decrypted = decryptFairPlayCkcPayload(
    message,
    r1: r1,
    antiReplaySeed: antiReplaySeed,
  );
  final metadata = decrypted.metadata;
  final encBlock = decrypted.slabs
      .where((b) => b.tag == fpTagEncryptedCk)
      .firstOrNull;
  if (encBlock == null) {
    if (metadata.hasExtendedCk) {
      throw _fpError(
          'fairplay.unsupportedKeyFormat',
          'CKC uses the extended video key format (ExtendedCK '
              '0x657f8b8da628ef83); deriving the AES-CBC video key requires '
              'Apple platform video-key derivation or external keys');
    }
    throw _fpError('fairplay.invalidCkc',
        'CKC has neither EncryptedCK (0x58b38165af0e3d5a) nor ExtendedCK');
  }
  if (encBlock.value.length != 32) {
    throw _fpError(
        'fairplay.invalidCkc',
        'CKC EncryptedCK value must be 32 bytes (IV 16 + encrypted CK 16), '
            'got ${encBlock.value.length}');
  }
  final contentIv = Uint8List.fromList(encBlock.value.sublist(0, 16));
  final encryptedCk = Uint8List.fromList(encBlock.value.sublist(16, 32));
  final contentKey = aesEcbDecrypt(sessionKey, encryptedCk);
  if (contentKey.length != 16) {
    throw _fpError('fairplay.invalidCkc',
        'Unwrapped content key has unexpected length ${contentKey.length}');
  }
  String normalizedKid = '';
  if (kid != null && kid.trim().isNotEmpty) {
    normalizedKid =
        normalizeKidHexValue(kid, base64LittleEndianGuid: true) ?? kid.trim();
  } else if (assetId != null) {
    normalizedKid = normalizeKidHexValue(assetId) ?? '';
  }
  final key = DrmKey(
    kid: normalizedKid,
    key: bytesToHex(contentKey),
    type: keyType,
  );
  return FairPlayCkcUnwrapResult(
    key: key,
    contentIv: contentIv,
    r1: Uint8List.fromList(r1),
    slabs: decrypted.slabs,
    metadata: metadata,
  );
}

/// Build a synthetic CKC fixture using the real CKC container/TLLV layout and
/// real anti-replay/session-key encryption.
///
/// The caller provides the content key, content IV and the session materials
/// (R1, anti-replay seed, SK) that a key server/CDM pair would hold. This is
/// for protocol tests and offline tooling; a device CDM is still required to
/// generate real SPCs and consume real Apple CKCs.
Uint8List buildSyntheticFairPlayCkc({
  required List<int> contentKey,
  required List<int> contentIv,
  required List<int> r1,
  required List<int> antiReplaySeed,
  required List<int> sessionKey,
  List<int>? ckcIv,
  List<int>? r1Echo,
  List<({int tag, List<int> value})> extraSlabs = const [],
  bool includeEncryptedCk = true,
  bool includeR1Echo = true,
  bool includeDuration = false,
  int leaseDurationSeconds = 0,
}) {
  if (contentKey.length != 16) {
    throw _fpError('fairplay.invalidArgument',
        'content key must be 16 bytes for AES-128 FairPlay');
  }
  if (contentIv.length != 16) {
    throw _fpError('fairplay.invalidArgument', 'content IV must be 16 bytes');
  }
  if (antiReplaySeed.length != 16 || sessionKey.length != 16) {
    throw _fpError('fairplay.invalidArgument',
        'antiReplaySeed and sessionKey must be 16 bytes');
  }
  if (r1.isEmpty) {
    throw _fpError('fairplay.invalidArgument', 'R1 must not be empty');
  }
  final iv = ckcIv == null
      ? Uint8List.fromList(List<int>.generate(16, (i) => (0x40 + i) & 0xff))
      : Uint8List.fromList(ckcIv);
  if (iv.length != 16) {
    throw _fpError('fairplay.invalidArgument', 'CKC IV must be 16 bytes');
  }
  final encryptedCk = aesEcbEncrypt(sessionKey, contentKey);
  final encValue = <int>[...contentIv, ...encryptedCk];
  final blocks = <({int tag, List<int> value})>[
    if (includeEncryptedCk) (tag: fpTagEncryptedCk, value: encValue),
    if (includeR1Echo) (tag: fpTagCkcR1, value: r1Echo ?? r1),
    if (includeDuration)
      (
        tag: fpTagDurationCk,
        value: <int>[
          0, 0, 0, 0,
          (leaseDurationSeconds >> 24) & 0xff,
          (leaseDurationSeconds >> 16) & 0xff,
          (leaseDurationSeconds >> 8) & 0xff,
          leaseDurationSeconds & 0xff,
          0, 0, 0, 0, 0, 0, 0, 0,
        ],
      ),
    ...extraSlabs,
  ];
  final plaintext = encodeFairPlayTllvStream(blocks);
  final wrapKey = fairPlayCkcWrapKey(r1, antiReplaySeed);
  final cipher = aesCbcEncryptNoPadding(wrapKey, iv, plaintext);
  return FairPlayCkcMessage.build(iv: iv, payload: cipher);
}

// ---------------------------------------------------------------------------
// SPCP key-exchange envelope framing
// ---------------------------------------------------------------------------

/// SPCP message types used by the local/injected FairPlay key-exchange
/// envelope. Version 1 is current; version 2 is reserved for extended headers.
const int fairPlaySpcpVersion1 = 1;
const int fairPlaySpcpVersion2 = 2;
const int fairPlaySpcpHeaderLength = 20;

const int fairPlaySpcpMagic0 = 0x53; // 'S'
const int fairPlaySpcpMagic1 = 0x50; // 'P'
const int fairPlaySpcpMagic2 = 0x43; // 'C'
const int fairPlaySpcpMagic3 = 0x50; // 'P'

class FairPlaySpcpMessageType {
  static const int certificateRequest = 1;
  static const int certificateResponse = 2;
  static const int keyRequest = 3;
  static const int licenseResponse = 4;
  static const int error = 5;

  static String name(int type) {
    switch (type) {
      case certificateRequest:
        return 'certificateRequest';
      case certificateResponse:
        return 'certificateResponse';
      case keyRequest:
        return 'keyRequest';
      case licenseResponse:
        return 'licenseResponse';
      case error:
        return 'error';
      default:
        return 'unknown($type)';
    }
  }
}

class FairPlaySpcpErrorCode {
  static const int none = 0;
  static const int invalidRequest = 1;
  static const int unsupportedVersion = 2;
  static const int certificateRequired = 3;
  static const int certificateInvalid = 4;
  static const int assetNotFound = 5;
  static const int keyNotFound = 6;
  static const int spcParseFailed = 7;
  static const int ckcParseFailed = 8;
  static const int licenseExpired = 9;
  static const int unauthorized = 10;
  static const int transportError = 11;
  static const int timeout = 12;
  static const int sealedCdmRequired = 13;
  static const int internalError = 14;

  static String name(int code) {
    switch (code) {
      case none:
        return 'none';
      case invalidRequest:
        return 'invalidRequest';
      case unsupportedVersion:
        return 'unsupportedVersion';
      case certificateRequired:
        return 'certificateRequired';
      case certificateInvalid:
        return 'certificateInvalid';
      case assetNotFound:
        return 'assetNotFound';
      case keyNotFound:
        return 'keyNotFound';
      case spcParseFailed:
        return 'spcParseFailed';
      case ckcParseFailed:
        return 'ckcParseFailed';
      case licenseExpired:
        return 'licenseExpired';
      case unauthorized:
        return 'unauthorized';
      case transportError:
        return 'transportError';
      case timeout:
        return 'timeout';
      case sealedCdmRequired:
        return 'sealedCdmRequired';
      case internalError:
        return 'internalError';
      default:
        return 'unknown($code)';
    }
  }
}

/// SPCP envelope:
/// `magic "SPCP"[4] | version u16 BE | type u8 | flags u8 | requestId u32 BE |
///  errorCode u16 BE | reserved u16 BE | payloadLength u32 BE | payload`.
/// Used around SPC/CKC bytes by injected transports/servers that need explicit
/// framing, version negotiation and typed errors.
class FairPlaySpcpMessage {
  final int version;
  final int type;
  final int flags;
  final int requestId;
  final int errorCode;
  final Uint8List payload;
  final Uint8List raw;

  const FairPlaySpcpMessage({
    required this.version,
    required this.type,
    this.flags = 0,
    this.requestId = 0,
    this.errorCode = FairPlaySpcpErrorCode.none,
    required this.payload,
    required this.raw,
  });

  bool get isError => type == FairPlaySpcpMessageType.error || errorCode != 0;

  String get errorName =>
      FairPlaySpcpErrorCode.name(errorCode);

  static bool looksLikeSpcp(Uint8List data) {
    return data.length >= 4 &&
        data[0] == fairPlaySpcpMagic0 &&
        data[1] == fairPlaySpcpMagic1 &&
        data[2] == fairPlaySpcpMagic2 &&
        data[3] == fairPlaySpcpMagic3;
  }

  static Uint8List encode({
    int version = fairPlaySpcpVersion1,
    required int type,
    int flags = 0,
    int requestId = 0,
    int errorCode = FairPlaySpcpErrorCode.none,
    List<int> payload = const [],
    int maxPayload = 4 * 1024 * 1024,
  }) {
    if (version != fairPlaySpcpVersion1 && version != fairPlaySpcpVersion2) {
      throw _fpError('fairplay.unsupportedSpcpVersion',
          'Unsupported SPCP version $version', numericCode: version);
    }
    if (type < 1 || type > 255) {
      throw _fpError('fairplay.invalidSpcp', 'Invalid SPCP type $type');
    }
    if (payload.length > maxPayload) {
      throw _fpError('fairplay.invalidSpcp',
          'SPCP payload ${payload.length} exceeds $maxPayload bytes');
    }
    final out = Uint8List(fairPlaySpcpHeaderLength + payload.length);
    final bd = ByteData.sublistView(out);
    out[0] = fairPlaySpcpMagic0;
    out[1] = fairPlaySpcpMagic1;
    out[2] = fairPlaySpcpMagic2;
    out[3] = fairPlaySpcpMagic3;
    bd.setUint16(4, version);
    out[6] = type & 0xff;
    out[7] = flags & 0xff;
    bd.setUint32(8, requestId & 0xffffffff);
    bd.setUint16(12, errorCode & 0xffff);
    bd.setUint16(14, 0);
    bd.setUint32(16, payload.length);
    out.setAll(fairPlaySpcpHeaderLength, payload);
    return out;
  }

  static Uint8List encodeError({
    required int errorCode,
    String message = '',
    int requestId = 0,
    int version = fairPlaySpcpVersion1,
  }) =>
      encode(
        version: version,
        type: FairPlaySpcpMessageType.error,
        requestId: requestId,
        errorCode: errorCode,
        payload: message.isEmpty ? const [] : utf8.encode(message),
      );

  static FairPlaySpcpMessage parse(Uint8List data,
      {int maxPayload = 4 * 1024 * 1024}) {
    if (data.length < fairPlaySpcpHeaderLength) {
      throw _fpError('fairplay.truncatedSpcp',
          'SPCP message shorter than $fairPlaySpcpHeaderLength-byte header '
              '(${data.length} bytes)');
    }
    if (!looksLikeSpcp(data)) {
      throw _fpError('fairplay.invalidSpcp', 'SPCP magic bytes missing');
    }
    final bd = ByteData.sublistView(data);
    final version = bd.getUint16(4);
    if (version != fairPlaySpcpVersion1 && version != fairPlaySpcpVersion2) {
      throw _fpError('fairplay.unsupportedSpcpVersion',
          'Unsupported SPCP version $version', numericCode: version);
    }
    final type = data[6];
    if (type < 1 || type > 5) {
      throw _fpError('fairplay.invalidSpcp', 'Unknown SPCP message type $type');
    }
    final flags = data[7];
    final requestId = bd.getUint32(8);
    final errorCode = bd.getUint16(12);
    final payloadLen = bd.getUint32(16);
    if (payloadLen > maxPayload) {
      throw _fpError('fairplay.invalidSpcp',
          'SPCP payload length $payloadLen exceeds $maxPayload bytes');
    }
    final expected = fairPlaySpcpHeaderLength + payloadLen;
    if (expected > data.length) {
      throw _fpError(
          'fairplay.truncatedSpcp',
          'SPCP payload length $payloadLen exceeds '
              '${data.length - fairPlaySpcpHeaderLength} available bytes');
    }
    if (expected != data.length) {
      throw _fpError('fairplay.invalidSpcp',
          'SPCP length mismatch: declared $expected, actual ${data.length}');
    }
    return FairPlaySpcpMessage(
      version: version,
      type: type,
      flags: flags,
      requestId: requestId,
      errorCode: errorCode,
      payload: Uint8List.fromList(data.sublist(fairPlaySpcpHeaderLength)),
      raw: Uint8List.fromList(data),
    );
  }
}

// ---------------------------------------------------------------------------
// License transport interfaces + HTTP implementation
// ---------------------------------------------------------------------------

class FairPlayKeyExchangeRequest {
  final FairPlayKeyRequest keyRequest;
  final FairPlayCertificate certificate;
  final Uint8List spc;

  const FairPlayKeyExchangeRequest({
    required this.keyRequest,
    required this.certificate,
    required this.spc,
  });

  String? get assetId => keyRequest.assetId;
  String? get keyId => keyRequest.keyId;
  String? get rawUri => keyRequest.skd?.rawUri;
}

abstract class FairPlayLicenseTransport {
  Future<Uint8List> sendKeyRequest(FairPlayKeyExchangeRequest request);
}

/// Default HTTP(S) FairPlay key-server transport.
///
/// Supports raw SPC POST (`application/octet-stream`) and the common JSON
/// `{"spc":"<base64>"}` request. Responses may be raw CKC bytes, JSON with a
/// `ckc` base64 field, base64 text, or an SPCP envelope; decoding is performed
/// by [FairPlayKeyExchange].
class FairPlayHttpLicenseTransport implements FairPlayLicenseTransport {
  final Uri endpoint;
  final LicenseHttpTransport httpTransport;
  final bool jsonBody;
  final Duration timeout;
  final Map<String, String> headers;

  const FairPlayHttpLicenseTransport({
    required this.endpoint,
    this.httpTransport = const IoSocketLicenseHttpTransport(),
    this.jsonBody = true,
    this.timeout = const Duration(seconds: 20),
    this.headers = const {},
  });

  @override
  Future<Uint8List> sendKeyRequest(FairPlayKeyExchangeRequest request) async {
    final requestHeaders = <String, String>{
      ...headers,
      if (jsonBody) 'Content-Type': 'application/json; charset=utf-8',
      if (!jsonBody) 'Content-Type': 'application/octet-stream',
    };
    final bodyBytes = jsonBody
        ? Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            'spc': base64Encode(request.spc),
            if (request.assetId != null) 'asset_id': request.assetId,
            if (request.keyId != null) 'kid': request.keyId,
          })))
        : request.spc;
    final response = await httpTransport.send(LicenseHttpRequest(
      uri: endpoint,
      method: 'POST',
      headers: requestHeaders,
      body: bodyBytes,
      timeout: timeout,
    ));
    if (!response.isSuccess) {
      final code = switch (response.statusCode) {
        400 => 'fairplay.invalidRequest',
        401 || 403 => 'fairplay.unauthorized',
        404 => 'fairplay.assetNotFound',
        408 || 504 => 'fairplay.timeout',
        429 => 'fairplay.rateLimited',
        >= 500 => 'fairplay.serverError',
        _ => 'fairplay.httpError',
      };
      final snippet = response.bodyText.trim();
      throw _fpError(
        code,
        'FairPlay key server HTTP ${response.statusCode}'
            '${snippet.isEmpty ? '' : ': ${snippet.length > 300 ? snippet.substring(0, 300) : snippet}'}',
        numericCode: response.statusCode,
        retryable: response.statusCode == 429 || response.statusCode >= 500,
      );
    }
    return response.body;
  }
}

// ---------------------------------------------------------------------------
// FairPlayKeyExchange state machine
// ---------------------------------------------------------------------------

enum FairPlayKeyExchangeState {
  idle,
  certRequest,
  keyRequest,
  licenseReceived,
  keysReady,
  error,
}

class FairPlayStateTransition {
  final FairPlayKeyExchangeState state;
  final String? message;
  final DateTime timestamp;

  FairPlayStateTransition(this.state, this.message)
      : timestamp = DateTime.now();

  @override
  String toString() =>
      'FairPlayStateTransition(${state.name}${message == null ? '' : ': $message'})';
}

/// Injected certificate provider (Apple FPS certificate DER/CMS from developer
/// portal/asset configuration or a platform certificate store).
abstract class FairPlayCertificateProvider {
  Future<Uint8List> obtainCertificate(FairPlayKeyRequest request);
}

class FairPlayCallbackCertificateProvider implements FairPlayCertificateProvider {
  final Future<Uint8List> Function(FairPlayKeyRequest request) callback;

  const FairPlayCallbackCertificateProvider(this.callback);

  @override
  Future<Uint8List> obtainCertificate(FairPlayKeyRequest request) =>
      callback(request);
}

/// Injected SPC provider. On a real device this adapter calls the platform
/// FairPlay CDM/Apple SDK with the certificate + asset id and returns the
/// generated SPC bytes plus the per-request session materials held by the CDM.
abstract class FairPlaySpcProvider {
  Future<FairPlaySpcArtifact> createSpc({
    required FairPlayKeyRequest keyRequest,
    required FairPlayCertificate certificate,
  });
}

class FairPlayCallbackSpcProvider implements FairPlaySpcProvider {
  final Future<FairPlaySpcArtifact> Function({
    required FairPlayKeyRequest keyRequest,
    required FairPlayCertificate certificate,
  }) callback;

  const FairPlayCallbackSpcProvider(this.callback);

  @override
  Future<FairPlaySpcArtifact> createSpc({
    required FairPlayKeyRequest keyRequest,
    required FairPlayCertificate certificate,
  }) =>
      callback(keyRequest: keyRequest, certificate: certificate);
}

/// FairPlay license exchange state machine:
/// `idle -> certRequest -> keyRequest -> licenseReceived -> keysReady`
/// with any failure transitioning to `error`.
///
/// The state machine is protocol-level; it requires an injected
/// [FairPlaySpcProvider] (platform CDM) when exchanging a license with a key
/// server, and either the returned session materials or an
/// [FairPlayExternalKeyProvider] to resolve content keys into [DrmKey]s.
class FairPlayKeyExchange {
  final FairPlayKeyRequest keyRequest;
  final FairPlayCertificateProvider? certificateProvider;
  final FairPlayCertificate? certificate;
  final FairPlaySpcProvider? spcProvider;
  final FairPlayLicenseTransport? licenseTransport;
  final FairPlayExternalKeyProvider? externalKeys;
  final String? expectedKid;
  final Duration timeout;
  final void Function(FairPlayKeyExchangeState state, String? message)?
      onStateChanged;

  FairPlayKeyExchangeState _state = FairPlayKeyExchangeState.idle;
  LicenseProtocolException? _error;
  List<DrmKey> _keys = const [];
  FairPlayCertificate? _resolvedCertificate;
  FairPlaySpcContainer? _spcContainer;
  FairPlaySpcArtifact? _spcArtifact;
  Uint8List? _ckcBytes;
  FairPlayCkcMessage? _ckcMessage;
  bool _running = false;
  final List<FairPlayStateTransition> _history = [];

  FairPlayKeyExchange({
    required this.keyRequest,
    this.certificateProvider,
    this.certificate,
    this.spcProvider,
    this.licenseTransport,
    this.externalKeys,
    this.expectedKid,
    this.timeout = const Duration(seconds: 20),
    this.onStateChanged,
  }) {
    _history.add(FairPlayStateTransition(
        FairPlayKeyExchangeState.idle, 'initialized'));
  }

  FairPlayKeyExchangeState get state => _state;
  bool get isTerminal =>
      _state == FairPlayKeyExchangeState.keysReady ||
      _state == FairPlayKeyExchangeState.error;
  LicenseProtocolException? get error => _error;
  List<DrmKey> get keys => List.unmodifiable(_keys);
  List<String> get keyIds =>
      _keys.map((k) => k.kid).where((k) => k.isNotEmpty).toList();
  FairPlayCertificate? get resolvedCertificate => _resolvedCertificate;
  FairPlaySpcContainer? get spcContainer => _spcContainer;
  FairPlaySpcArtifact? get spcArtifact => _spcArtifact;
  Uint8List? get ckcBytes => _ckcBytes;
  FairPlayCkcMessage? get ckcMessage => _ckcMessage;
  List<FairPlayStateTransition> get history => List.unmodifiable(_history);

  void reset() {
    if (_running) {
      throw StateError('Cannot reset a running FairPlayKeyExchange');
    }
    _state = FairPlayKeyExchangeState.idle;
    _error = null;
    _keys = const [];
    _resolvedCertificate = null;
    _spcContainer = null;
    _spcArtifact = null;
    _ckcBytes = null;
    _ckcMessage = null;
    _history
      ..clear()
      ..add(FairPlayStateTransition(
          FairPlayKeyExchangeState.idle, 'reset'));
  }

  void _transition(FairPlayKeyExchangeState next, [String? message]) {
    _state = next;
    _history.add(FairPlayStateTransition(next, message));
    final cb = onStateChanged;
    if (cb != null) {
      try {
        cb(next, message);
      } catch (_) {
        // Observer callbacks must not break the exchange state machine.
      }
    }
  }

  Future<List<DrmKey>> exchange() async {
    if (_running) {
      throw StateError('FairPlayKeyExchange is already running');
    }
    if (_state != FairPlayKeyExchangeState.idle &&
        _state != FairPlayKeyExchangeState.error) {
      throw StateError(
          'FairPlayKeyExchange already finished; call reset() before retrying');
    }
    _running = true;
    _error = null;
    _keys = const [];
    _ckcBytes = null;
    _ckcMessage = null;
    try {
      // 1. Certificate acquisition.
      _transition(FairPlayKeyExchangeState.certRequest, 'requesting certificate');
      Uint8List certBytes;
      if (certificate != null) {
        certBytes = certificate!.bytes;
      } else if (certificateProvider != null) {
        try {
          certBytes = await certificateProvider!
              .obtainCertificate(keyRequest)
              .timeout(timeout);
        } on TimeoutException {
          throw _fpError('fairplay.timeout',
              'FairPlay certificate provider timed out after '
                  '${timeout.inMilliseconds} ms',
              retryable: true);
        } on LicenseProtocolException {
          rethrow;
        } catch (e) {
          throw _fpError('fairplay.certificateUnavailable',
              'FairPlay certificate provider failed: $e');
        }
      } else {
        throw _fpError(
            'fairplay.certificateRequired',
            'FairPlay key exchange requires a FairPlay certificate or an '
                'injected certificateProvider');
      }
      FairPlayCertificate cert;
      try {
        cert = parseFairPlayCertificate(certBytes);
      } catch (e) {
        throw _fpError('fairplay.certificateInvalid',
            'FairPlay certificate is invalid: $e');
      }
      _resolvedCertificate = cert;

      // 2. External platform CDM generates the SPC + session materials.
      if (spcProvider == null) {
        throw _fpError(
            'fairplay.sealedCdmRequired',
            'FairPlay SPC generation requires the Apple FairPlay device CDM / '
                'certificate private key. Inject a FairPlaySpcProvider (platform '
                'CDM adapter) or supply external content keys instead.');
      }
      FairPlaySpcArtifact artifact;
      try {
        artifact = await spcProvider!
            .createSpc(keyRequest: keyRequest, certificate: cert)
            .timeout(timeout);
      } on TimeoutException {
        throw _fpError('fairplay.timeout',
            'FairPlay SPC provider timed out after ${timeout.inMilliseconds} ms',
            retryable: true);
      } on LicenseProtocolException {
        rethrow;
      } catch (e) {
        throw _fpError(
            'fairplay.spcProviderFailed', 'FairPlay SPC provider failed: $e');
      }
      if (artifact.spc.isEmpty) {
        throw _fpError(
            'fairplay.spcInvalid', 'FairPlay SPC provider returned empty SPC');
      }
      try {
        _spcContainer = FairPlaySpcContainer.parse(artifact.spc);
      } on LicenseProtocolException {
        rethrow;
      } catch (e) {
        throw _fpError('fairplay.spcInvalid',
            'FairPlay SPC from provider is malformed: $e');
      }
      _spcArtifact = artifact;

      // 3. Send the SPC to the license transport.
      _transition(FairPlayKeyExchangeState.keyRequest, 'sending SPC');
      if (licenseTransport == null) {
        throw _fpError(
            'fairplay.transportMissing',
            'FairPlay key exchange requires a licenseTransport (HTTP or '
                'injected transport)');
      }
      Uint8List responseBytes;
      try {
        responseBytes = await licenseTransport!
            .sendKeyRequest(FairPlayKeyExchangeRequest(
              keyRequest: keyRequest,
              certificate: cert,
              spc: artifact.spc,
            ))
            .timeout(timeout);
      } on TimeoutException {
        throw _fpError('fairplay.timeout',
            'FairPlay license transport timed out after '
                '${timeout.inMilliseconds} ms',
            retryable: true);
      } on LicenseProtocolException {
        rethrow;
      } catch (e) {
        throw _fpError('fairplay.transportError',
            'FairPlay license transport failed: $e',
            retryable: true);
      }
      if (responseBytes.isEmpty) {
        throw _fpError(
            'fairplay.invalidResponse', 'FairPlay license transport returned no data');
      }

      // 4. Decode SPCP/JSON/base64/raw response into CKC bytes and parse CKC.
      final ckcBytes = _decodeFairPlayResponse(responseBytes);
      FairPlayCkcMessage ckcMessage;
      try {
        ckcMessage = FairPlayCkcMessage.parse(ckcBytes);
      } on LicenseProtocolException {
        rethrow;
      } catch (e) {
        throw _fpError('fairplay.ckcParseFailed',
            'FairPlay CKC response is malformed: $e');
      }
      _ckcBytes = ckcBytes;
      _ckcMessage = ckcMessage;
      _transition(FairPlayKeyExchangeState.licenseReceived,
          'received CKC (${ckcBytes.length} bytes)');

      // 5. Extract keys via session materials or externally supplied keys.
      final keys = <DrmKey>[];
      if (artifact.hasCkcMaterials) {
        final result = unwrapFairPlayCkc(
          ckcBytes,
          r1: artifact.r1!,
          antiReplaySeed: artifact.antiReplaySeed!,
          sessionKey: artifact.sessionKey!,
          kid: expectedKid ?? keyRequest.keyId,
          assetId: keyRequest.assetId,
        );
        keys.add(result.key);
      } else if (externalKeys != null && externalKeys!.isNotEmpty) {
        final resolved = externalKeys!.keysFor(keyRequest);
        keys.addAll(resolved);
        if (keys.isEmpty) {
          throw _fpError(
              'fairplay.keyNotFound',
              'External key map has no key for asset '
                  '${keyRequest.assetId ?? "?"}');
        }
      } else {
        final missing = <String>[
          if (artifact.r1 == null) 'R1',
          if (artifact.antiReplaySeed == null || artifact.antiReplaySeed!.length != 16)
            'antiReplaySeed',
          if (artifact.sessionKey == null || artifact.sessionKey!.length != 16)
            'sessionKey',
        ];
        throw _fpError(
            'fairplay.sealedCdmRequired',
            'CKC is wrapped to the device CDM session; supply the SPC session '
                'materials from the platform CDM (missing: '
                '${missing.isEmpty ? "materials" : missing.join(", ")}), or '
                'supply FairPlayExternalKeyProvider keys. Asset: '
                '${keyRequest.assetId ?? "?"}');
      }
      if (keys.isEmpty) {
        throw _fpError(
            'fairplay.keyNotFound', 'FairPlay exchange produced no keys');
      }
      _keys = List.unmodifiable(keys);
      _transition(FairPlayKeyExchangeState.keysReady,
          'resolved ${keys.length} key(s)');
      return _keys;
    } on LicenseProtocolException catch (e) {
      _error = e;
      _transition(FairPlayKeyExchangeState.error, e.message);
      rethrow;
    } on TimeoutException catch (e) {
      final wrapped = _fpError(
          'fairplay.timeout', 'FairPlay exchange timed out: $e',
          retryable: true);
      _error = wrapped;
      _transition(FairPlayKeyExchangeState.error, wrapped.message);
      throw wrapped;
    } catch (e) {
      final wrapped =
          _fpError('fairplay.error', 'FairPlay key exchange failed: $e');
      _error = wrapped;
      _transition(FairPlayKeyExchangeState.error, wrapped.message);
      throw wrapped;
    } finally {
      _running = false;
    }
  }

  Uint8List _decodeFairPlayResponse(Uint8List raw, {int depth = 0}) {
    if (depth > 3) {
      throw _fpError('fairplay.invalidResponse',
          'FairPlay license response is nested too deeply');
    }
    if (raw.isEmpty) {
      throw _fpError(
          'fairplay.invalidResponse', 'FairPlay license response is empty');
    }
    if (FairPlaySpcpMessage.looksLikeSpcp(raw)) {
      final msg = FairPlaySpcpMessage.parse(raw);
      if (msg.isError) {
        final message = utf8.decode(msg.payload, allowMalformed: true).trim();
        throw _fpError(
          _spcpErrorToCode(msg.errorCode),
          'SPCP error ${msg.errorCode} (${msg.errorName})'
              '${message.isEmpty ? '' : ': $message'}',
          numericCode: msg.errorCode,
          retryable: msg.errorCode == FairPlaySpcpErrorCode.timeout ||
              msg.errorCode == FairPlaySpcpErrorCode.transportError,
        );
      }
      if (msg.type != FairPlaySpcpMessageType.licenseResponse &&
          msg.type != FairPlaySpcpMessageType.keyRequest) {
        throw _fpError('fairplay.invalidResponse',
            'Unexpected SPCP message type ${FairPlaySpcpMessageType.name(msg.type)}');
      }
      if (msg.payload.isEmpty) {
        throw _fpError('fairplay.invalidResponse',
            'SPCP licenseResponse has an empty payload');
      }
      return _decodeFairPlayResponse(msg.payload, depth: depth + 1);
    }

    // Text forms: JSON {"ckc": ...} / {"error": ...}, or raw base64 CKC.
    final isPrintable = raw.every((b) => b == 9 || b == 10 || b == 13 || (b >= 0x20 && b <= 0x7e));
    if (isPrintable) {
      final text = utf8.decode(raw).trim();
      if (text.startsWith('{')) {
        dynamic decoded;
        try {
          decoded = jsonDecode(text);
        } catch (e) {
          throw _fpError('fairplay.invalidResponse',
              'FairPlay JSON response is malformed: $e');
        }
        if (decoded is! Map) {
          throw _fpError(
              'fairplay.invalidResponse', 'FairPlay JSON response is not an object');
        }
        final errorField = decoded['error'] ?? decoded['message'];
        if (decoded['ckc'] == null) {
          if (errorField != null) {
            final code = decoded['code'];
            throw _fpError(
              'fairplay.serverError',
              'FairPlay key server error: $errorField',
              numericCode: code is int ? code : null,
            );
          }
          throw _fpError('fairplay.invalidResponse',
              'FairPlay JSON response has no "ckc" field');
        }
        final ckcB64 = decoded['ckc'];
        if (ckcB64 is! String || ckcB64.trim().isEmpty) {
          throw _fpError(
              'fairplay.invalidResponse', 'FairPlay JSON "ckc" field is not base64 text');
        }
        return decodeBase64Strict(ckcB64, field: 'FairPlay ckc');
      }
      // Plain base64 response (some key servers return base64 CKC directly).
      if (RegExp(r'^[A-Za-z0-9+/=_\-\s]+$').hasMatch(text)) {
        final decoded = decodeBase64Lenient(text);
        if (decoded != null && decoded.isNotEmpty) return decoded;
      }
    }
    return raw;
  }

  String _spcpErrorToCode(int errorCode) {
    switch (errorCode) {
      case FairPlaySpcpErrorCode.invalidRequest:
        return 'fairplay.invalidRequest';
      case FairPlaySpcpErrorCode.unsupportedVersion:
        return 'fairplay.unsupportedSpcpVersion';
      case FairPlaySpcpErrorCode.certificateRequired:
        return 'fairplay.certificateRequired';
      case FairPlaySpcpErrorCode.certificateInvalid:
        return 'fairplay.certificateInvalid';
      case FairPlaySpcpErrorCode.assetNotFound:
        return 'fairplay.assetNotFound';
      case FairPlaySpcpErrorCode.keyNotFound:
        return 'fairplay.keyNotFound';
      case FairPlaySpcpErrorCode.spcParseFailed:
        return 'fairplay.spcInvalid';
      case FairPlaySpcpErrorCode.ckcParseFailed:
        return 'fairplay.ckcParseFailed';
      case FairPlaySpcpErrorCode.licenseExpired:
        return 'fairplay.licenseExpired';
      case FairPlaySpcpErrorCode.unauthorized:
        return 'fairplay.unauthorized';
      case FairPlaySpcpErrorCode.transportError:
        return 'fairplay.transportError';
      case FairPlaySpcpErrorCode.timeout:
        return 'fairplay.timeout';
      case FairPlaySpcpErrorCode.sealedCdmRequired:
        return 'fairplay.sealedCdmRequired';
      case FairPlaySpcpErrorCode.internalError:
        return 'fairplay.internalError';
      default:
        return 'fairplay.spcpError';
    }
  }
}

extension<T> on Iterable<T> {
  T? get firstOrNull {
    final it = iterator;
    if (it.moveNext()) return it.current;
    return null;
  }
}

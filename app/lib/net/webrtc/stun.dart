// STUN (RFC 5389 / RFC 8489) message codec and builders, plus the minimal
// TURN (RFC 5766) allocate / permission / channel-bind / data message
// builders used by the ICE relay candidate path.
//
// Supported:
//   - 20-byte header: type, length, magic cookie, 96-bit transaction ID
//   - TLV attributes with 4-byte padding
//   - MESSAGE-INTEGRITY (HMAC-SHA1, both short-term and long-term keys)
//   - FINGERPRINT (CRC-32 XOR 0x5354554e)
//   - XOR-MAPPED-ADDRESS / MAPPED-ADDRESS / XOR-PEER-ADDRESS /
//     XOR-RELAYED-ADDRESS for IPv4 and IPv6
//   - USERNAME, PRIORITY, ICE-CONTROLLING, ICE-CONTROLLED, USE-CANDIDATE,
//     ERROR-CODE, REALM, NONCE, SOFTWARE, REQUESTED-TRANSPORT, DATA, LIFETIME
//   - binding request / indication / success / error builders & parsers
//   - TURN Allocate / Refresh / CreatePermission / ChannelBind / Send / Data
//     builders and Allocate response parsing
//
// No external packages are used; crypto comes from `webrtc_crypto.dart`.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'webrtc_crypto.dart';

class StunException implements Exception {
  final String message;
  const StunException(this.message);

  @override
  String toString() => 'StunException: $message';
}

const int stunMagicCookie = 0x2112a442;
const int stunHeaderLength = 20;
const int stunTransactionIdLength = 12;
const int stunFingerprintXor = 0x5354554e;

/// STUN message classes (the two class bits C0/C1 in the message type).
enum StunClass {
  request,
  indication,
  successResponse,
  errorResponse,
}

/// STUN methods and attribute type registry.
abstract final class Stun {
  // Methods.
  static const int methodBinding = 0x001;
  static const int methodAllocate = 0x003;
  static const int methodRefresh = 0x004;
  static const int methodSend = 0x006;
  static const int methodData = 0x007;
  static const int methodCreatePermission = 0x008;
  static const int methodChannelBind = 0x009;

  // Attribute types.
  static const int attrMappedAddress = 0x0001;
  static const int attrUsername = 0x0006;
  static const int attrMessageIntegrity = 0x0008;
  static const int attrErrorCode = 0x0009;
  static const int attrUnknownAttributes = 0x000a;
  static const int attrChannelNumber = 0x000c;
  static const int attrLifetime = 0x000d;
  static const int attrXorPeerAddress = 0x0012;
  static const int attrData = 0x0013;
  static const int attrRealm = 0x0014;
  static const int attrNonce = 0x0015;
  static const int attrXorRelayedAddress = 0x0016;
  static const int attrRequestedTransport = 0x0019;
  static const int attrXorMappedAddress = 0x0020;
  static const int attrPriority = 0x0024;
  static const int attrUseCandidate = 0x0025;
  static const int attrPadding = 0x0026;
  static const int attrResponsePort = 0x0027;
  static const int attrSoftware = 0x8022;
  static const int attrAlternateServer = 0x8023;
  static const int attrFingerprint = 0x8028;
  static const int attrIceControlled = 0x8029;
  static const int attrIceControlling = 0x802a;
  static const int attrResponseOrigin = 0x802b;
  static const int attrOtherAddress = 0x802c;

  // TURN transport protocol numbers.
  static const int transportUdp = 17;

  /// Encodes a method + class into the 14-bit STUN message type field.
  static int encodeType(int method, StunClass cls) {
    final c = cls.index;
    return (method & 0x000f) |
        ((method & 0x0070) << 1) |
        ((method & 0x0f80) << 2) |
        ((c & 0x1) << 4) |
        ((c & 0x2) << 7);
  }

  /// Decodes the STUN message type field into (method, class).
  static int decodeMethod(int type) =>
      (type & 0x000f) | ((type & 0x00e0) >> 1) | ((type & 0x3e00) >> 2);

  static StunClass decodeClass(int type) {
    final c = ((type >> 4) & 0x1) | ((type >> 7) & 0x2);
    return StunClass.values[c & 0x3];
  }
}

/// A host/port pair used in STUN address attributes and ICE candidates.
class StunAddress {
  final String host;
  final int port;

  const StunAddress(this.host, this.port);

  InternetAddress get internetAddress {
    final addr = InternetAddress.tryParse(host);
    if (addr == null) {
      throw StunException('not an IP literal: $host');
    }
    return addr;
  }

  bool get isIpv6 => internetAddress.type == InternetAddressType.IPv6;

  @override
  bool operator ==(Object other) =>
      other is StunAddress && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => '$host:$port';
}

/// A single STUN TLV attribute.
class StunAttribute {
  final int type;
  final Uint8List value;

  StunAttribute(this.type, List<int> value) : value = Uint8List.fromList(value);

  int get intValue {
    if (value.length < 4) {
      throw StunException('attribute 0x${type.toRadixString(16)} is shorter '
          'than 4 bytes');
    }
    return readU32(value, 0);
  }

  String get textValue => utf8.decode(value, allowMalformed: false);

  @override
  String toString() =>
      'StunAttribute(0x${type.toRadixString(16)}, ${value.length} bytes)';
}

/// Error code + reason phrase in an ERROR-CODE attribute.
class StunErrorCode {
  final int code;
  final String reason;

  const StunErrorCode(this.code, this.reason);

  int get errorClass => code ~/ 100;
  int get errorNumber => code % 100;

  @override
  String toString() => '$code $reason';
}

/// Parsed STUN message. Builders below create common ICE/TURN messages; use
/// [encode] to serialize with optional integrity and fingerprint protection.
class StunMessage {
  final int method;
  final StunClass cls;
  final Uint8List transactionId;
  final List<StunAttribute> attributes;

  StunMessage({
    required this.method,
    required this.cls,
    required List<int> transactionId,
    List<StunAttribute> attributes = const <StunAttribute>[],
  })  : transactionId = Uint8List.fromList(transactionId),
        attributes = List<StunAttribute>.unmodifiable(attributes) {
    if (this.transactionId.length != stunTransactionIdLength) {
      throw const StunException('STUN transaction ID must be 12 bytes');
    }
  }

  int get type => Stun.encodeType(method, cls);

  bool get isRequest => cls == StunClass.request;
  bool get isIndication => cls == StunClass.indication;
  bool get isSuccessResponse => cls == StunClass.successResponse;
  bool get isErrorResponse => cls == StunClass.errorResponse;

  Uint8List get rawTransactionId => Uint8List.fromList(transactionId);

  List<StunAttribute> attributesOfType(int type) =>
      attributes.where((a) => a.type == type).toList(growable: false);

  StunAttribute? firstAttribute(int type) {
    for (final a in attributes) {
      if (a.type == type) return a;
    }
    return null;
  }

  bool hasAttribute(int type) => firstAttribute(type) != null;

  // --- Convenience typed accessors ---------------------------------------

  String? get username => firstAttribute(Stun.attrUsername)?.textValue;
  String? get realm => firstAttribute(Stun.attrRealm)?.textValue;
  String? get nonce => firstAttribute(Stun.attrNonce)?.textValue;
  String? get software => firstAttribute(Stun.attrSoftware)?.textValue;

  int? get priority => firstAttribute(Stun.attrPriority)?.intValue;
  int? get lifetimeSeconds => firstAttribute(Stun.attrLifetime)?.intValue;
  int? get requestedTransport =>
      firstAttribute(Stun.attrRequestedTransport)?.value.isNotEmpty == true
          ? firstAttribute(Stun.attrRequestedTransport)!.value[0]
          : null;

  bool get useCandidate => hasAttribute(Stun.attrUseCandidate);

  int? get iceControlling {
    final a = firstAttribute(Stun.attrIceControlling);
    if (a == null) return null;
    if (a.value.length != 8) {
      throw const StunException('ICE-CONTROLLING must be 8 bytes');
    }
    return readU64(a.value, 0);
  }

  int? get iceControlled {
    final a = firstAttribute(Stun.attrIceControlled);
    if (a == null) return null;
    if (a.value.length != 8) {
      throw const StunException('ICE-CONTROLLED must be 8 bytes');
    }
    return readU64(a.value, 0);
  }

  StunErrorCode? get errorCode {
    final a = firstAttribute(Stun.attrErrorCode);
    if (a == null) return null;
    if (a.value.length < 4) {
      throw const StunException('ERROR-CODE must be at least 4 bytes');
    }
    final code = (a.value[2] & 0x7) * 100 + (a.value[3] & 0xff);
    final reason = utf8.decode(
      a.value.sublist(4),
      allowMalformed: true,
    );
    return StunErrorCode(code, reason);
  }

  StunAddress? get mappedAddress {
    final a = firstAttribute(Stun.attrMappedAddress);
    if (a == null) return null;
    return decodeAddress(a.value, xor: false);
  }

  StunAddress? get xorMappedAddress {
    final a = firstAttribute(Stun.attrXorMappedAddress);
    if (a == null) return null;
    return decodeAddress(a.value, xor: true);
  }

  StunAddress? get xorPeerAddress {
    final a = firstAttribute(Stun.attrXorPeerAddress);
    if (a == null) return null;
    return decodeAddress(a.value, xor: true);
  }

  StunAddress? get xorRelayedAddress {
    final a = firstAttribute(Stun.attrXorRelayedAddress);
    if (a == null) return null;
    return decodeAddress(a.value, xor: true);
  }

  StunAddress? get responseOrigin {
    final a = firstAttribute(Stun.attrResponseOrigin);
    if (a == null) return null;
    return decodeAddress(a.value, xor: true);
  }

  StunAddress? get otherAddress {
    final a = firstAttribute(Stun.attrOtherAddress);
    if (a == null) return null;
    return decodeAddress(a.value, xor: true);
  }

  /// XOR-MAPPED-ADDRESS if present, otherwise legacy MAPPED-ADDRESS.
  StunAddress? get reflexiveAddress => xorMappedAddress ?? mappedAddress;

  Uint8List? get data => firstAttribute(Stun.attrData)?.value;

  int? get channelNumber {
    final a = firstAttribute(Stun.attrChannelNumber);
    if (a == null) return null;
    if (a.value.length < 4) {
      throw const StunException('CHANNEL-NUMBER must be 4 bytes');
    }
    return readU16(a.value, 0);
  }

  bool get hasMessageIntegrity => hasAttribute(Stun.attrMessageIntegrity);
  bool get hasFingerprint => hasAttribute(Stun.attrFingerprint);

  // --- Address codec ------------------------------------------------------

  /// Encodes [address] as a STUN address attribute value.
  /// [xor] selects XOR-MAPPED-ADDRESS style obfuscation using the message
  /// magic cookie and transaction ID.
  Uint8List encodeAddressValue(StunAddress address, {bool xor = false}) {
    final raw = address.internetAddress.rawAddress;
    final out = Uint8List(4 + raw.length);
    out[0] = 0;
    out[1] = raw.length == 4 ? 0x01 : 0x02;
    var port = address.port & 0xffff;
    if (xor) port ^= (stunMagicCookie >> 16) & 0xffff;
    writeU16(out, 2, port);
    if (xor) {
      if (raw.length == 4) {
        out[4] = raw[0] ^ 0x21;
        out[5] = raw[1] ^ 0x12;
        out[6] = raw[2] ^ 0xa4;
        out[7] = raw[3] ^ 0x42;
      } else {
        final mask = concatBytes(<List<int>>[
          be32(stunMagicCookie),
          transactionId,
        ]);
        for (var i = 0; i < 16; i++) {
          out[4 + i] = raw[i] ^ mask[i];
        }
      }
    } else {
      out.setRange(4, 4 + raw.length, raw);
    }
    return out;
  }

  /// Decodes a MAPPED-ADDRESS or XOR-MAPPED-ADDRESS attribute value.
  StunAddress decodeAddress(List<int> value, {required bool xor}) {
    if (value.length < 8) {
      throw const StunException('address attribute too short');
    }
    final family = value[1];
    final expected = family == 0x01 ? 4 : (family == 0x02 ? 16 : -1);
    if (expected < 0 || value.length < 4 + expected) {
      throw const StunException('invalid address family or length');
    }
    var port = readU16(value, 2);
    if (xor) port ^= (stunMagicCookie >> 16) & 0xffff;
    final raw = Uint8List(expected);
    if (xor) {
      if (expected == 4) {
        raw[0] = value[4] ^ 0x21;
        raw[1] = value[5] ^ 0x12;
        raw[2] = value[6] ^ 0xa4;
        raw[3] = value[7] ^ 0x42;
      } else {
        final mask = concatBytes(<List<int>>[
          be32(stunMagicCookie),
          transactionId,
        ]);
        for (var i = 0; i < 16; i++) {
          raw[i] = value[4 + i] ^ mask[i];
        }
      }
    } else {
      raw.setRange(0, expected, value, 4);
    }
    final addr = InternetAddress.fromRawAddress(raw).address;
    return StunAddress(addr, port);
  }

  // --- Encoders -----------------------------------------------------------

  /// Serializes the message.
  ///
  /// If [integrityKey] is supplied a MESSAGE-INTEGRITY attribute is appended
  /// using HMAC-SHA1. If [fingerprint] is true a FINGERPRINT attribute is
  /// appended (after MESSAGE-INTEGRITY when both are requested).
  Uint8List encode({List<int>? integrityKey, bool fingerprint = false}) {
    if (integrityKey == null && !fingerprint) {
      // Preserve any parsed attributes (including existing MI/FINGERPRINT).
      return _encodeRaw(attributes, integrityKey: null, fingerprint: false);
    }

    final filtered = <StunAttribute>[];
    for (final a in attributes) {
      if (a.type == Stun.attrMessageIntegrity && integrityKey != null) continue;
      if (a.type == Stun.attrFingerprint && fingerprint) continue;
      filtered.add(a);
    }
    final attrsBytes = _encodeAttributes(filtered);
    final miLen = integrityKey != null ? 24 : 0;
    final fpLen = fingerprint ? 8 : 0;

    // Header length for MESSAGE-INTEGRITY excludes a trailing FINGERPRINT
    // (RFC 5389 Section 15.4): length points at the end of MI.
    final lengthForIntegrity = attrsBytes.length + miLen;
    final miAttr = integrityKey != null
        ? _buildIntegrityAttribute(
            attrsBytes,
            integrityKey,
            lengthForIntegrity,
          )
        : null;

    final fullLength = attrsBytes.length + miLen + fpLen;
    final header = Uint8List(stunHeaderLength);
    writeU16(header, 0, type);
    writeU16(header, 2, fullLength);
    writeU32(header, 4, stunMagicCookie);
    header.setRange(8, 20, transactionId);

    final preFingerprint = concatBytes(<List<int>>[
      header,
      attrsBytes,
      if (miAttr != null) miAttr,
    ]);

    if (!fingerprint) {
      return preFingerprint;
    }
    final crcInput = Uint8List.fromList(preFingerprint);
    writeU16(crcInput, 2, fullLength);
    final crc = crc32(crcInput) ^ stunFingerprintXor;
    final fp = Uint8List(8);
    writeU16(fp, 0, Stun.attrFingerprint);
    writeU16(fp, 2, 4);
    writeU32(fp, 4, crc);
    return concatBytes(<List<int>>[preFingerprint, fp]);
  }

  Uint8List _encodeRaw(
    List<StunAttribute> attrs, {
    List<int>? integrityKey,
    required bool fingerprint,
  }) {
    final attrsBytes = _encodeAttributes(attrs);
    if (integrityKey != null) {
      final miAttr = _buildIntegrityAttribute(
        attrsBytes,
        integrityKey,
        attrsBytes.length + 24,
      );
      final full = concatBytes(<List<int>>[attrsBytes, miAttr]);
      final header = Uint8List(stunHeaderLength);
      writeU16(header, 0, type);
      writeU16(header, 2, full.length);
      writeU32(header, 4, stunMagicCookie);
      header.setRange(8, 20, transactionId);
      final body = concatBytes(<List<int>>[header, full]);
      if (!fingerprint) return body;
      final crcInput = Uint8List.fromList(body);
      writeU16(crcInput, 2, full.length + 8);
      final crc = crc32(crcInput) ^ stunFingerprintXor;
      final fp = Uint8List(8);
      writeU16(fp, 0, Stun.attrFingerprint);
      writeU16(fp, 2, 4);
      writeU32(fp, 4, crc);
      final result = concatBytes(<List<int>>[body, fp]);
      writeU16(result, 2, full.length + 8);
      return result;
    }
    final header = Uint8List(stunHeaderLength);
    writeU16(header, 0, type);
    writeU16(header, 2, attrsBytes.length);
    writeU32(header, 4, stunMagicCookie);
    header.setRange(8, 20, transactionId);
    final body = concatBytes(<List<int>>[header, attrsBytes]);
    if (!fingerprint) return body;
    final crcInput = Uint8List.fromList(body);
    writeU16(crcInput, 2, attrsBytes.length + 8);
    final crc = crc32(crcInput) ^ stunFingerprintXor;
    final fp = Uint8List(8);
    writeU16(fp, 0, Stun.attrFingerprint);
    writeU16(fp, 2, 4);
    writeU32(fp, 4, crc);
    final result = concatBytes(<List<int>>[body, fp]);
    writeU16(result, 2, attrsBytes.length + 8);
    return result;
  }

  Uint8List _buildIntegrityAttribute(
    List<int> attrsBytes,
    List<int> key,
    int lengthInHeader,
  ) {
    final header = Uint8List(stunHeaderLength);
    writeU16(header, 0, type);
    writeU16(header, 2, lengthInHeader);
    writeU32(header, 4, stunMagicCookie);
    header.setRange(8, 20, transactionId);
    final mac = hmacSha1(key, concatBytes(<List<int>>[header, attrsBytes]));
    final attr = Uint8List(24);
    writeU16(attr, 0, Stun.attrMessageIntegrity);
    writeU16(attr, 2, 20);
    attr.setRange(4, 24, mac);
    return attr;
  }

  static Uint8List _encodeAttributes(List<StunAttribute> attrs) {
    final parts = <List<int>>[];
    for (final a in attrs) {
      final paddedLen = (a.value.length + 3) & ~3;
      final buf = Uint8List(4 + paddedLen);
      writeU16(buf, 0, a.type);
      writeU16(buf, 2, a.value.length);
      buf.setRange(4, 4 + a.value.length, a.value);
      parts.add(buf);
    }
    return concatBytes(parts);
  }

  // --- Decoder ------------------------------------------------------------

  /// Parses and validates a STUN message.
  ///
  /// If [integrityKey] is given, MESSAGE-INTEGRITY is required and verified.
  /// A present FINGERPRINT is always verified; [verifyFingerprint] additionally
  /// requires the attribute to be present.
  static StunMessage decode(
    List<int> data, {
    List<int>? integrityKey,
    bool verifyFingerprint = false,
  }) {
    if (data.length < stunHeaderLength) {
      throw const StunException('STUN message shorter than 20 bytes');
    }
    final type = readU16(data, 0);
    if ((type & 0xc000) != 0) {
      throw const StunException('top two message type bits must be zero');
    }
    final length = readU16(data, 2);
    if ((length & 0x3) != 0) {
      throw const StunException('STUN length is not a multiple of 4');
    }
    if (data.length != stunHeaderLength + length) {
      throw StunException('STUN length field ($length) does not match '
          'datagram size (${data.length - stunHeaderLength})');
    }
    if (readU32(data, 4) != stunMagicCookie) {
      throw const StunException('bad STUN magic cookie');
    }
    final txid = Uint8List.fromList(data.sublist(8, 20));
    final attrs = <StunAttribute>[];
    int? miOffset;
    int? fpOffset;
    int? fpValue;
    var offset = stunHeaderLength;
    final end = stunHeaderLength + length;
    while (offset < end) {
      if (offset + 4 > end) {
        throw const StunException('truncated STUN attribute header');
      }
      final attrType = readU16(data, offset);
      final attrLen = readU16(data, offset + 2);
      final padded = (attrLen + 3) & ~3;
      if (offset + 4 + padded > end) {
        throw const StunException('STUN attribute exceeds message bounds');
      }
      final value = Uint8List.fromList(
        data.sublist(offset + 4, offset + 4 + attrLen),
      );
      if (attrType == Stun.attrMessageIntegrity) {
        if (attrLen != 20) {
          throw const StunException('MESSAGE-INTEGRITY must be 20 bytes');
        }
        miOffset ??= offset;
      } else if (attrType == Stun.attrFingerprint) {
        if (attrLen != 4) {
          throw const StunException('FINGERPRINT must be 4 bytes');
        }
        fpOffset ??= offset;
        fpValue ??= readU32(value, 0);
      }
      attrs.add(StunAttribute(attrType, value));
      offset += 4 + padded;
    }

    if (fpOffset != null) {
      final crcInput = Uint8List.fromList(data.sublist(0, fpOffset));
      final expected = crc32(crcInput) ^ stunFingerprintXor;
      if (expected != fpValue) {
        throw const StunException('STUN fingerprint mismatch');
      }
    } else if (verifyFingerprint) {
      throw const StunException('STUN FINGERPRINT attribute missing');
    }

    if (integrityKey != null) {
      if (miOffset == null) {
        throw const StunException('STUN MESSAGE-INTEGRITY attribute missing');
      }
      final miAttr = attrs.firstWhere(
        (a) => a.type == Stun.attrMessageIntegrity,
      );
      final miEnd = miOffset + 24;
      final header = Uint8List.fromList(data.sublist(0, stunHeaderLength));
      writeU16(header, 2, miEnd - stunHeaderLength);
      final mac = hmacSha1(
        integrityKey,
        concatBytes(<List<int>>[
          header,
          data.sublist(stunHeaderLength, miOffset),
        ]),
      );
      if (!constantTimeEquals(mac, miAttr.value)) {
        throw const StunException('STUN MESSAGE-INTEGRITY mismatch');
      }
    }

    return StunMessage(
      method: Stun.decodeMethod(type),
      cls: Stun.decodeClass(type),
      transactionId: txid,
      attributes: attrs,
    );
  }

  // --- Short-term / long-term credential helpers -------------------------

  /// Short-term credential key: the UTF-8 password bytes.
  static List<int> shortTermCredentialKey(String password) =>
      Uint8List.fromList(utf8.encode(password));

  /// Long-term credential key (RFC 5389 Section 15.4):
  /// MD5(username ":" realm ":" password).
  static List<int> longTermCredentialKey({
    required String username,
    required String realm,
    required String password,
  }) =>
      md5(utf8.encode('$username:$realm:$password'));

  // --- Builders -----------------------------------------------------------

  /// Binding request, optionally carrying ICE connectivity-check attributes.
  factory StunMessage.bindingRequest({
    List<int>? transactionId,
    String? username,
    int? priority,
    int? iceControlling,
    int? iceControlled,
    bool useCandidate = false,
  }) {
    final attrs = <StunAttribute>[];
    if (username != null) {
      attrs.add(StunAttribute(Stun.attrUsername, utf8.encode(username)));
    }
    if (priority != null) {
      attrs.add(StunAttribute(Stun.attrPriority, be32(priority)));
    }
    if (iceControlling != null) {
      attrs.add(StunAttribute(Stun.attrIceControlling, _u64(iceControlling)));
    }
    if (iceControlled != null) {
      attrs.add(StunAttribute(Stun.attrIceControlled, _u64(iceControlled)));
    }
    if (useCandidate) {
      attrs.add(StunAttribute(Stun.attrUseCandidate, const <int>[]));
    }
    return StunMessage(
      method: Stun.methodBinding,
      cls: StunClass.request,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
      attributes: attrs,
    );
  }

  /// Binding indication (no response expected).
  factory StunMessage.bindingIndication({
    List<int>? transactionId,
    String? username,
    int? priority,
    int? iceControlling,
    int? iceControlled,
    bool useCandidate = false,
  }) {
    final attrs = <StunAttribute>[];
    if (username != null) {
      attrs.add(StunAttribute(Stun.attrUsername, utf8.encode(username)));
    }
    if (priority != null) {
      attrs.add(StunAttribute(Stun.attrPriority, be32(priority)));
    }
    if (iceControlling != null) {
      attrs.add(StunAttribute(Stun.attrIceControlling, _u64(iceControlling)));
    }
    if (iceControlled != null) {
      attrs.add(StunAttribute(Stun.attrIceControlled, _u64(iceControlled)));
    }
    if (useCandidate) {
      attrs.add(StunAttribute(Stun.attrUseCandidate, const <int>[]));
    }
    return StunMessage(
      method: Stun.methodBinding,
      cls: StunClass.indication,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
      attributes: attrs,
    );
  }

  /// Binding success response with XOR-MAPPED-ADDRESS (and optionally the
  /// legacy MAPPED-ADDRESS attribute for older peers).
  factory StunMessage.bindingResponse({
    required List<int> transactionId,
    required StunAddress mappedAddress,
    bool includeMappedAddress = false,
    int? iceControlling,
    int? iceControlled,
  }) {
    final draft = StunMessage(
      method: Stun.methodBinding,
      cls: StunClass.successResponse,
      transactionId: transactionId,
    );
    final attrs = <StunAttribute>[
      StunAttribute(
        Stun.attrXorMappedAddress,
        draft.encodeAddressValue(mappedAddress, xor: true),
      ),
      if (includeMappedAddress)
        StunAttribute(
          Stun.attrMappedAddress,
          draft.encodeAddressValue(mappedAddress, xor: false),
        ),
    ];
    if (iceControlling != null) {
      attrs.add(StunAttribute(Stun.attrIceControlling, _u64(iceControlling)));
    }
    if (iceControlled != null) {
      attrs.add(StunAttribute(Stun.attrIceControlled, _u64(iceControlled)));
    }
    return StunMessage(
      method: Stun.methodBinding,
      cls: StunClass.successResponse,
      transactionId: transactionId,
      attributes: attrs,
    );
  }

  /// Generic success/error response helper.
  factory StunMessage.response({
    required int method,
    required List<int> transactionId,
    required bool success,
    StunAddress? mappedAddress,
    int? errorCode,
    String? reason,
    String? realm,
    String? nonce,
    List<StunAttribute> extraAttributes = const <StunAttribute>[],
  }) {
    final attrs = <StunAttribute>[...extraAttributes];
    if (success && mappedAddress != null && method == Stun.methodBinding) {
      final draft = StunMessage(
        method: method,
        cls: StunClass.successResponse,
        transactionId: transactionId,
      );
      attrs.insert(
        0,
        StunAttribute(
          Stun.attrXorMappedAddress,
          draft.encodeAddressValue(mappedAddress, xor: true),
        ),
      );
    }
    if (!success) {
      final code = errorCode ?? 400;
      final value = <int>[
        0,
        0,
        (code ~/ 100) & 0x7,
        code % 100,
        ...utf8.encode(reason ?? _defaultReason(code)),
      ];
      attrs.add(StunAttribute(Stun.attrErrorCode, value));
    }
    if (realm != null) {
      attrs.add(StunAttribute(Stun.attrRealm, utf8.encode(realm)));
    }
    if (nonce != null) {
      attrs.add(StunAttribute(Stun.attrNonce, utf8.encode(nonce)));
    }
    return StunMessage(
      method: method,
      cls: success ? StunClass.successResponse : StunClass.errorResponse,
      transactionId: transactionId,
      attributes: attrs,
    );
  }

  factory StunMessage.bindingError({
    required List<int> transactionId,
    int code = 400,
    String? reason,
  }) =>
      StunMessage.response(
        method: Stun.methodBinding,
        transactionId: transactionId,
        success: false,
        errorCode: code,
        reason: reason,
      );

  // --- TURN builders (RFC 5766) ------------------------------------------

  factory StunMessage.allocateRequest({
    List<int>? transactionId,
    String? username,
    String? realm,
    String? nonce,
    int requestedTransport = Stun.transportUdp,
    bool dontFragment = false,
  }) {
    final attrs = <StunAttribute>[
      if (username != null)
        StunAttribute(Stun.attrUsername, utf8.encode(username)),
      if (realm != null) StunAttribute(Stun.attrRealm, utf8.encode(realm)),
      if (nonce != null) StunAttribute(Stun.attrNonce, utf8.encode(nonce)),
      StunAttribute(
        Stun.attrRequestedTransport,
        <int>[requestedTransport & 0xff, 0, 0, 0],
      ),
      if (dontFragment) StunAttribute(0x001a, const <int>[]),
    ];
    return StunMessage(
      method: Stun.methodAllocate,
      cls: StunClass.request,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
      attributes: attrs,
    );
  }

  factory StunMessage.refreshRequest({
    List<int>? transactionId,
    String? username,
    String? realm,
    String? nonce,
    int lifetimeSeconds = 600,
  }) {
    return StunMessage(
      method: Stun.methodRefresh,
      cls: StunClass.request,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
      attributes: <StunAttribute>[
        if (username != null)
          StunAttribute(Stun.attrUsername, utf8.encode(username)),
        if (realm != null) StunAttribute(Stun.attrRealm, utf8.encode(realm)),
        if (nonce != null) StunAttribute(Stun.attrNonce, utf8.encode(nonce)),
        StunAttribute(Stun.attrLifetime, be32(lifetimeSeconds)),
      ],
    );
  }

  factory StunMessage.createPermissionRequest({
    List<int>? transactionId,
    required StunAddress peerAddress,
    String? username,
    String? realm,
    String? nonce,
  }) {
    final draft = StunMessage(
      method: Stun.methodCreatePermission,
      cls: StunClass.request,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
    );
    return StunMessage(
      method: Stun.methodCreatePermission,
      cls: StunClass.request,
      transactionId: draft.transactionId,
      attributes: <StunAttribute>[
        if (username != null)
          StunAttribute(Stun.attrUsername, utf8.encode(username)),
        if (realm != null) StunAttribute(Stun.attrRealm, utf8.encode(realm)),
        if (nonce != null) StunAttribute(Stun.attrNonce, utf8.encode(nonce)),
        StunAttribute(
          Stun.attrXorPeerAddress,
          draft.encodeAddressValue(peerAddress, xor: true),
        ),
      ],
    );
  }

  factory StunMessage.channelBindRequest({
    List<int>? transactionId,
    required int channelNumber,
    required StunAddress peerAddress,
    String? username,
    String? realm,
    String? nonce,
  }) {
    final draft = StunMessage(
      method: Stun.methodChannelBind,
      cls: StunClass.request,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
    );
    final channel = be16(channelNumber & 0xffff);
    return StunMessage(
      method: Stun.methodChannelBind,
      cls: StunClass.request,
      transactionId: draft.transactionId,
      attributes: <StunAttribute>[
        if (username != null)
          StunAttribute(Stun.attrUsername, utf8.encode(username)),
        if (realm != null) StunAttribute(Stun.attrRealm, utf8.encode(realm)),
        if (nonce != null) StunAttribute(Stun.attrNonce, utf8.encode(nonce)),
        StunAttribute(
          Stun.attrChannelNumber,
          <int>[channel[0], channel[1], 0, 0],
        ),
        StunAttribute(
          Stun.attrXorPeerAddress,
          draft.encodeAddressValue(peerAddress, xor: true),
        ),
      ],
    );
  }

  factory StunMessage.sendIndication({
    List<int>? transactionId,
    required StunAddress peerAddress,
    required List<int> payload,
  }) {
    final draft = StunMessage(
      method: Stun.methodSend,
      cls: StunClass.indication,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
    );
    return StunMessage(
      method: Stun.methodSend,
      cls: StunClass.indication,
      transactionId: draft.transactionId,
      attributes: <StunAttribute>[
        StunAttribute(
          Stun.attrXorPeerAddress,
          draft.encodeAddressValue(peerAddress, xor: true),
        ),
        StunAttribute(Stun.attrData, payload),
      ],
    );
  }

  factory StunMessage.dataIndication({
    List<int>? transactionId,
    required StunAddress peerAddress,
    required List<int> payload,
  }) {
    final draft = StunMessage(
      method: Stun.methodData,
      cls: StunClass.indication,
      transactionId: transactionId ?? randomBytes(stunTransactionIdLength),
    );
    return StunMessage(
      method: Stun.methodData,
      cls: StunClass.indication,
      transactionId: draft.transactionId,
      attributes: <StunAttribute>[
        StunAttribute(
          Stun.attrXorPeerAddress,
          draft.encodeAddressValue(peerAddress, xor: true),
        ),
        StunAttribute(Stun.attrData, payload),
      ],
    );
  }

  static String _defaultReason(int code) {
    switch (code) {
      case 400:
        return 'Bad Request';
      case 401:
        return 'Unauthorized';
      case 403:
        return 'Forbidden';
      case 420:
        return 'Unknown Attribute';
      case 438:
        return 'Stale Nonce';
      case 487:
        return 'Role Conflict';
      case 500:
        return 'Server Error';
      default:
        return 'Error';
    }
  }
}

Uint8List _u64(int v) {
  final out = Uint8List(8);
  writeU64(out, 0, v);
  return out;
}

/// Parsed view of a TURN Allocate success/error response.
class TurnAllocateResponse {
  final bool success;
  final StunAddress? relayedAddress;
  final StunAddress? mappedAddress;
  final int? lifetimeSeconds;
  final int? errorCode;
  final String? errorReason;
  final String? realm;
  final String? nonce;

  const TurnAllocateResponse({
    required this.success,
    this.relayedAddress,
    this.mappedAddress,
    this.lifetimeSeconds,
    this.errorCode,
    this.errorReason,
    this.realm,
    this.nonce,
  });

  static TurnAllocateResponse fromMessage(StunMessage message) {
    if (message.method != Stun.methodAllocate) {
      throw const StunException('not a TURN Allocate response');
    }
    if (message.isSuccessResponse) {
      if (message.xorRelayedAddress == null) {
        throw const StunException('Allocate success lacks XOR-RELAYED-ADDRESS');
      }
      return TurnAllocateResponse(
        success: true,
        relayedAddress: message.xorRelayedAddress,
        mappedAddress: message.reflexiveAddress,
        lifetimeSeconds: message.lifetimeSeconds ?? 600,
      );
    }
    final err = message.errorCode;
    if (err == null) {
      throw const StunException('Allocate error response lacks ERROR-CODE');
    }
    return TurnAllocateResponse(
      success: false,
      errorCode: err.code,
      errorReason: err.reason,
      realm: message.realm,
      nonce: message.nonce,
    );
  }
}

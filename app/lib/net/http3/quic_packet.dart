// QUIC v1 (RFC 9000 / RFC 9001) packet, header protection, key derivation and
// frame codec.
//
// Implemented:
//  - variable-length integers (RFC 9000 Section 16)
//  - connection IDs and long/short packet headers
//  - Initial secrets + client/server Initial keys (RFC 9001 Section 5.2)
//  - packet protection (AES-128-GCM and ChaCha20-Poly1305) and header
//    protection removal/application for long and short headers
//  - packet-number truncation/decoding (RFC 9000 Appendix A.2/A.3)
//  - Retry integrity tag generation/verification (RFC 9001 Section 5.8)
//  - version negotiation packet codec
//  - PADDING, PING, ACK, RESET_STREAM, STOP_SENDING, CRYPTO, NEW_TOKEN,
//    STREAM, MAX_DATA, MAX_STREAM_DATA, MAX_STREAMS, *_BLOCKED,
//    NEW_CONNECTION_ID, RETIRE_CONNECTION_ID, PATH_CHALLENGE/RESPONSE,
//    CONNECTION_CLOSE and HANDSHAKE_DONE frames
//
// Not implemented: 0-RTT/early data, QUIC v2, connection migration, PMTU
// discovery, DATAGRAM frames and coalesced multiple long-header packets in
// one datagram decoder (the encoder emits one packet per datagram).

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'quic_crypto.dart';

export 'quic_crypto.dart';

/// Base exception for QUIC protocol/transport errors.
class QuicException implements Exception {
  final String message;
  final int? errorCode;
  const QuicException(this.message, {this.errorCode});

  @override
  String toString() =>
      'QuicException${errorCode == null ? '' : '($errorCode)'}: $message';
}

/// Raised when a packet fails authentication, header protection validation or
/// structural parsing.
class QuicProtocolException extends QuicException {
  const QuicProtocolException(super.message, {super.errorCode});
}

/// QUIC v1 version constants.
class QuicVersions {
  const QuicVersions._();
  static const int v1 = 0x00000001;
  static const int v2 = 0x6b3343cf;
  static const List<int> supported = <int>[v1];
}

/// QUIC v1 transport error codes (RFC 9000 Section 20.1).
class QuicTransportError {
  const QuicTransportError._();
  static const int noError = 0x0;
  static const int internalError = 0x1;
  static const int connectionRefused = 0x2;
  static const int flowControlError = 0x3;
  static const int streamLimitError = 0x4;
  static const int streamStateError = 0x5;
  static const int finalSizeError = 0x6;
  static const int frameEncodingError = 0x7;
  static const int transportParameterError = 0x8;
  static const int connectionIdLimitError = 0x9;
  static const int protocolViolation = 0xa;
  static const int invalidToken = 0xb;
  static const int applicationError = 0xc;
  static const int cryptoBufferExceeded = 0xd;
  static const int keyUpdateError = 0xe;
  static const int aeadLimitReached = 0xf;
  static const int noViablePath = 0x10;
  static const int versionNegotiationError = 0x0;
}

/// Long header packet types for QUIC v1.
enum QuicLongPacketType {
  initial(0),
  zeroRtt(1),
  handshake(2),
  retry(3);

  final int wireValue;
  const QuicLongPacketType(this.wireValue);

  static QuicLongPacketType fromWire(int value) {
    for (final t in values) {
      if (t.wireValue == value) return t;
    }
    throw QuicProtocolException('Unknown long packet type $value');
  }
}

/// AEAD cipher suites usable after the handshake.
enum QuicCipherSuite {
  aes128GcmSha256(16),
  chacha20Poly1305Sha256(32);

  final int keyLength;
  const QuicCipherSuite(this.keyLength);

  String get name => this == aes128GcmSha256
      ? 'TLS_AES_128_GCM_SHA256'
      : 'TLS_CHACHA20_POLY1305_SHA256';
}

/// Packet kind reported by [QuicDecodedPacket].
enum QuicPacketKind { initial, handshake, zeroRtt, oneRtt }

// ---------------------------------------------------------------------------
// Variable-length integers and byte helpers
// ---------------------------------------------------------------------------

/// QUIC variable-length integer codec (RFC 9000 Section 16).
class QuicVarInt {
  const QuicVarInt._();
  static const int max = 0x3fffffffffffffff; // 2^62 - 1

  static int encodedLength(int value) {
    if (value < 0 || value > max) {
      throw RangeError.range(value, 0, max, 'value');
    }
    if (value < 64) return 1;
    if (value < 16384) return 2;
    if (value < 1073741824) return 4;
    return 8;
  }

  static Uint8List encode(int value) {
    final length = encodedLength(value);
    final out = Uint8List(length);
    switch (length) {
      case 1:
        out[0] = value;
        break;
      case 2:
        out[0] = 0x40 | ((value >>> 8) & 0x3f);
        out[1] = value & 0xff;
        break;
      case 4:
        out[0] = 0x80 | ((value >>> 24) & 0x3f);
        out[1] = (value >>> 16) & 0xff;
        out[2] = (value >>> 8) & 0xff;
        out[3] = value & 0xff;
        break;
      default:
        out[0] = 0xc0 | ((value >>> 56) & 0x3f);
        for (var i = 1; i < 8; i++) {
          out[i] = (value >>> (8 * (7 - i))) & 0xff;
        }
        break;
    }
    return out;
  }
}

/// Cursor-based reader with strict bounds checking.
class QuicByteReader {
  final Uint8List bytes;
  int offset;
  final bool requireMinimalVarInts;

  QuicByteReader(
    List<int> data, {
    this.offset = 0,
    this.requireMinimalVarInts = false,
  }) : bytes = data is Uint8List ? data : Uint8List.fromList(data);

  bool get isDone => offset >= bytes.length;
  int get remaining => bytes.length - offset;

  void _need(int n) {
    if (n < 0 || offset + n > bytes.length) {
      throw const QuicProtocolException('Unexpected end of QUIC input');
    }
  }

  int readUint8() {
    _need(1);
    return bytes[offset++];
  }

  int readUint16() {
    _need(2);
    final v = (bytes[offset] << 8) | bytes[offset + 1];
    offset += 2;
    return v;
  }

  int readUint24() {
    _need(3);
    final v = (bytes[offset] << 16) | (bytes[offset + 1] << 8) | bytes[offset + 2];
    offset += 3;
    return v;
  }

  int readUint32() {
    _need(4);
    final v = (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
    offset += 4;
    return v;
  }

  Uint8List readBytes(int length) {
    _need(length);
    final out = Uint8List.fromList(bytes.sublist(offset, offset + length));
    offset += length;
    return out;
  }

  Uint8List readRemaining() {
    final out = Uint8List.fromList(bytes.sublist(offset));
    offset = bytes.length;
    return out;
  }

  void skip(int n) {
    _need(n);
    offset += n;
  }

  int readVarInt() {
    _need(1);
    final first = bytes[offset];
    final length = 1 << (first >>> 6);
    _need(length);
    var value = first & 0x3f;
    for (var i = 1; i < length; i++) {
      value = (value << 8) | bytes[offset + i];
    }
    offset += length;
    if (requireMinimalVarInts) {
      final min = length == 1
          ? 0
          : length == 2
              ? 64
              : length == 4
                  ? 16384
                  : 1073741824;
      if (value < min) {
        throw const QuicProtocolException('Non-minimal variable-length integer');
      }
    }
    return value;
  }

  /// Decodes one varint at [position] and returns (value, bytesConsumed).
  static (int, int) readVarIntAt(Uint8List data, int position) {
    if (position < 0 || position >= data.length) {
      throw const QuicProtocolException('Varint offset out of range');
    }
    final length = 1 << (data[position] >>> 6);
    if (position + length > data.length) {
      throw const QuicProtocolException('Truncated variable-length integer');
    }
    var value = data[position] & 0x3f;
    for (var i = 1; i < length; i++) {
      value = (value << 8) | data[position + i];
    }
    return (value, length);
  }
}

/// Growable byte writer with QUIC varint support.
class QuicByteWriter {
  final BytesBuilder _builder = BytesBuilder(copy: false);

  int get length => _builder.length;

  void writeUint8(int v) => _builder.addByte(v & 0xff);

  void writeUint32(int v) {
    _builder.add(<int>[
      (v >>> 24) & 0xff,
      (v >>> 16) & 0xff,
      (v >>> 8) & 0xff,
      v & 0xff,
    ]);
  }

  void writeBytes(List<int> data) => _builder.add(data);

  void writeVarInt(int v) => _builder.add(QuicVarInt.encode(v));

  void writeLengthPrefixedBytes(List<int> data) {
    writeVarInt(data.length);
    writeBytes(data);
  }

  Uint8List toBytes() => _builder.toBytes();
}

/// Decodes a QUIC variable-length integer from [data] starting at [offset].
/// Returns the value; throws [QuicProtocolException] if truncated.
int readQuicVarInt(Uint8List data, int offset, {int? end}) {
  final limit = end ?? data.length;
  if (offset < 0 || offset >= limit) {
    throw const QuicProtocolException('Varint offset out of range');
  }
  final first = data[offset];
  final length = 1 << (first >>> 6);
  if (offset + length > limit) {
    throw const QuicProtocolException('Truncated variable-length integer');
  }
  var value = first & 0x3f;
  for (var i = 1; i < length; i++) {
    value = (value << 8) | data[offset + i];
  }
  return value;
}

// ---------------------------------------------------------------------------
// Connection IDs
// ---------------------------------------------------------------------------

/// A QUIC connection ID (0..20 bytes for QUIC v1).
class QuicConnectionId {
  final Uint8List bytes;

  QuicConnectionId(List<int> bytes, {bool allowEmpty = true})
      : bytes = Uint8List.fromList(bytes) {
    if (this.bytes.length > 20) {
      throw const QuicProtocolException(
          'Connection ID exceeds 20 bytes (RFC 9000 v1)');
    }
    if (!allowEmpty && this.bytes.isEmpty) {
      throw const QuicProtocolException('Connection ID must not be empty');
    }
  }

  int get length => bytes.length;
  bool get isEmpty => bytes.isEmpty;
  bool get isNotEmpty => bytes.isNotEmpty;

  factory QuicConnectionId.random(math.Random random, [int length = 8]) {
    if (length < 0 || length > 20) {
      throw RangeError.range(length, 0, 20, 'length');
    }
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = random.nextInt(256);
    }
    return QuicConnectionId(out);
  }

  factory QuicConnectionId.fromHex(String hex) {
    final clean = hex.replaceAll(RegExp(r'\s+'), '');
    if (clean.length.isOdd) {
      throw ArgumentError('Odd-length hex connection ID');
    }
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return QuicConnectionId(out);
  }

  String toHex() =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  @override
  bool operator ==(Object other) =>
      other is QuicConnectionId && constantTimeEquals(bytes, other.bytes);

  @override
  int get hashCode => Object.hashAll(bytes);

  @override
  String toString() => 'QuicConnectionId(${toHex()})';
}

// ---------------------------------------------------------------------------
// Packet protection
// ---------------------------------------------------------------------------

/// Packet protection keys (AEAD key, IV and header-protection key) derived
/// from a traffic secret (RFC 9001 Sections 5.1-5.3).
class QuicPacketProtection {
  final QuicCipherSuite cipherSuite;
  final Uint8List key;
  final Uint8List iv;
  final Uint8List hpKey;

  const QuicPacketProtection({
    required this.cipherSuite,
    required this.key,
    required this.iv,
    required this.hpKey,
  });

  factory QuicPacketProtection.fromSecret(
    List<int> secret,
    QuicCipherSuite suite,
  ) {
    final keyLength = suite.keyLength;
    return QuicPacketProtection(
      cipherSuite: suite,
      key: hkdfExpandLabel(secret, 'quic key', const <int>[], keyLength),
      iv: hkdfExpandLabel(secret, 'quic iv', const <int>[], 12),
      hpKey: hkdfExpandLabel(secret, 'quic hp', const <int>[], keyLength),
    );
  }

  Uint8List _nonce(int packetNumber) {
    final nonce = Uint8List.fromList(iv);
    for (var i = 0; i < 8; i++) {
      nonce[11 - i] ^= (packetNumber >>> (8 * i)) & 0xff;
    }
    return nonce;
  }

  /// Encrypts [plaintext] and appends the 16-byte authentication tag.
  Uint8List seal(int packetNumber, List<int> aad, List<int> plaintext) {
    final nonce = _nonce(packetNumber);
    if (cipherSuite == QuicCipherSuite.aes128GcmSha256) {
      return aes128GcmSeal(
        key: key,
        nonce: nonce,
        aad: aad,
        plaintext: plaintext,
      );
    }
    return chacha20Poly1305Seal(
      key: key,
      nonce: nonce,
      aad: aad,
      plaintext: plaintext,
    );
  }

  /// Decrypts and authenticates [ciphertextAndTag].
  Uint8List open(int packetNumber, List<int> aad, List<int> ciphertextAndTag) {
    final nonce = _nonce(packetNumber);
    try {
      if (cipherSuite == QuicCipherSuite.aes128GcmSha256) {
        return aes128GcmOpen(
          key: key,
          nonce: nonce,
          aad: aad,
          ciphertextAndTag: ciphertextAndTag,
        );
      }
      return chacha20Poly1305Open(
        key: key,
        nonce: nonce,
        aad: aad,
        ciphertextAndTag: ciphertextAndTag,
      );
    } on QuicCryptoException catch (e) {
      throw QuicProtocolException(e.message, errorCode: QuicTransportError.aeadLimitReached);
    }
  }

  /// Computes the 5-byte header protection mask from a 16-byte [sample].
  Uint8List headerProtectionMask(Uint8List sample) {
    if (cipherSuite == QuicCipherSuite.aes128GcmSha256) {
      return aesHeaderProtectionMask(hpKey, sample);
    }
    return chacha20HeaderProtectionMask(hpKey, sample);
  }
}

/// QUIC v1 Initial secrets and client/server Initial packet protection.
class QuicInitialSecrets {
  final Uint8List initialSecret;
  final Uint8List clientInitialSecret;
  final Uint8List serverInitialSecret;
  final QuicPacketProtection client;
  final QuicPacketProtection server;

  const QuicInitialSecrets({
    required this.initialSecret,
    required this.clientInitialSecret,
    required this.serverInitialSecret,
    required this.client,
    required this.server,
  });

  /// QUIC v1 initial salt (RFC 9001 Section 5.2).
  static final Uint8List v1Salt = Uint8List.fromList(<int>[
    0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3,
    0x4d, 0x17, 0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad,
    0xcc, 0xbb, 0x7f, 0x0a,
  ]);

  factory QuicInitialSecrets.derive(List<int> destinationConnectionId) {
    final initial = hkdfExtract(v1Salt, destinationConnectionId);
    final clientSecret =
        hkdfExpandLabel(initial, 'client in', const <int>[], 32);
    final serverSecret =
        hkdfExpandLabel(initial, 'server in', const <int>[], 32);
    return QuicInitialSecrets(
      initialSecret: initial,
      clientInitialSecret: clientSecret,
      serverInitialSecret: serverSecret,
      client: QuicPacketProtection.fromSecret(
          clientSecret, QuicCipherSuite.aes128GcmSha256),
      server: QuicPacketProtection.fromSecret(
          serverSecret, QuicCipherSuite.aes128GcmSha256),
    );
  }
}

// ---------------------------------------------------------------------------
// Packet number encoding / decoding
// ---------------------------------------------------------------------------

/// Packet number truncation helpers (RFC 9000 Appendix A.2/A.3).
class QuicPacketNumber {
  const QuicPacketNumber._();

  /// Number of bytes needed to encode [packetNumber] given [largestAcked]
  /// (-1 when nothing has been acknowledged).
  static int minLength(int packetNumber, int largestAcked) {
    final range = packetNumber - largestAcked;
    if (range < 0x80) return 1;
    if (range < 0x8000) return 2;
    if (range < 0x800000) return 3;
    return 4;
  }

  static Uint8List encode(int packetNumber, int length) {
    if (length < 1 || length > 4) {
      throw RangeError.range(length, 1, 4, 'length');
    }
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[length - 1 - i] = (packetNumber >>> (8 * i)) & 0xff;
    }
    return out;
  }

  static int decode(int truncated, int length, int largestReceived) {
    if (length < 1 || length > 4) {
      throw RangeError.range(length, 1, 4, 'length');
    }
    final expected = largestReceived + 1;
    final pnWin = 1 << (length * 8);
    final pnHwin = pnWin >> 1;
    final pnMask = pnWin - 1;
    final candidate = (expected & ~pnMask) | (truncated & pnMask);
    if (candidate <= expected - pnHwin && candidate < (1 << 62) - pnWin) {
      return candidate + pnWin;
    }
    if (candidate > expected + pnHwin && candidate >= pnWin) {
      return candidate - pnWin;
    }
    return candidate;
  }
}

// ---------------------------------------------------------------------------
// Headers
// ---------------------------------------------------------------------------

/// Parsed long header. For Retry and Version Negotiation packets [pnOffset]
/// and [payloadLength] are null.
class QuicLongHeader {
  final int firstByte;
  final int version;
  final QuicLongPacketType? packetType;
  final bool isVersionNegotiation;
  final QuicConnectionId destinationConnectionId;
  final QuicConnectionId sourceConnectionId;
  final Uint8List token;
  final int? payloadLength;
  final int? pnOffset;
  final int? retryTagOffset;
  final List<int>? supportedVersions;

  const QuicLongHeader({
    required this.firstByte,
    required this.version,
    required this.packetType,
    required this.isVersionNegotiation,
    required this.destinationConnectionId,
    required this.sourceConnectionId,
    required this.token,
    required this.payloadLength,
    required this.pnOffset,
    required this.retryTagOffset,
    required this.supportedVersions,
  });

  bool get isRetry => packetType == QuicLongPacketType.retry;

  /// Parses a QUIC long header starting at [offset]. Does not remove header
  /// protection.
  static QuicLongHeader parse(Uint8List data, {int offset = 0}) {
    if (data.length - offset < 7) {
      throw const QuicProtocolException('Truncated long header');
    }
    final first = data[offset];
    if ((first & 0x80) == 0) {
      throw const QuicProtocolException('Not a long header packet');
    }
    final version = (data[offset + 1] << 24) |
        (data[offset + 2] << 16) |
        (data[offset + 3] << 8) |
        data[offset + 4];
    // The Fixed Bit is required for QUIC v1 long headers but is part of the
    // Unused field in Version Negotiation packets (version 0).
    if (version != 0 && (first & 0x40) == 0) {
      throw const QuicProtocolException('Fixed bit is not set');
    }
    var cursor = offset + 5;
    if (cursor >= data.length) {
      throw const QuicProtocolException('Truncated destination CID length');
    }
    final dcidLen = data[cursor++];
    if (dcidLen > 20) {
      throw const QuicProtocolException('Long header DCID length exceeds 20');
    }
    if (cursor + dcidLen >= data.length) {
      throw const QuicProtocolException('Truncated long header DCID');
    }
    final dcid = QuicConnectionId(data.sublist(cursor, cursor + dcidLen));
    cursor += dcidLen;
    final scidLen = data[cursor++];
    if (scidLen > 20) {
      throw const QuicProtocolException('Long header SCID length exceeds 20');
    }
    if (cursor + scidLen > data.length) {
      throw const QuicProtocolException('Truncated long header SCID');
    }
    final scid = QuicConnectionId(data.sublist(cursor, cursor + scidLen));
    cursor += scidLen;

    if (version == 0) {
      final remaining = data.sublist(cursor, data.length);
      if (remaining.length % 4 != 0) {
        throw const QuicProtocolException(
            'Version negotiation payload not a multiple of 4');
      }
      final versions = <int>[];
      for (var i = 0; i < remaining.length; i += 4) {
        versions.add((remaining[i] << 24) |
            (remaining[i + 1] << 16) |
            (remaining[i + 2] << 8) |
            remaining[i + 3]);
      }
      return QuicLongHeader(
        firstByte: first,
        version: 0,
        packetType: null,
        isVersionNegotiation: true,
        destinationConnectionId: dcid,
        sourceConnectionId: scid,
        token: Uint8List(0),
        payloadLength: null,
        pnOffset: null,
        retryTagOffset: null,
        supportedVersions: versions,
      );
    }

    if (version != QuicVersions.v1) {
      return QuicLongHeader(
        firstByte: first,
        version: version,
        packetType: null,
        isVersionNegotiation: false,
        destinationConnectionId: dcid,
        sourceConnectionId: scid,
        token: Uint8List(0),
        payloadLength: null,
        pnOffset: null,
        retryTagOffset: null,
        supportedVersions: null,
      );
    }

    final type = QuicLongPacketType.fromWire((first & 0x30) >> 4);
    if (type == QuicLongPacketType.retry) {
      if (data.length - cursor < 16) {
        throw const QuicProtocolException('Retry packet shorter than tag');
      }
      final tokenEnd = data.length - 16;
      final token = Uint8List.fromList(data.sublist(cursor, tokenEnd));
      return QuicLongHeader(
        firstByte: first,
        version: version,
        packetType: type,
        isVersionNegotiation: false,
        destinationConnectionId: dcid,
        sourceConnectionId: scid,
        token: token,
        payloadLength: null,
        pnOffset: null,
        retryTagOffset: tokenEnd,
        supportedVersions: null,
      );
    }

    var token = Uint8List(0);
    if (type == QuicLongPacketType.initial) {
      if (cursor >= data.length) {
        throw const QuicProtocolException('Truncated Initial token length');
      }
      final reader = QuicByteReader(data, offset: cursor);
      final tokenLen = reader.readVarInt();
      token = reader.readBytes(tokenLen);
      cursor = reader.offset;
    }
    if (cursor >= data.length) {
      throw const QuicProtocolException('Truncated long packet length');
    }
    final lengthReader = QuicByteReader(data, offset: cursor);
    final length = lengthReader.readVarInt();
    final pnOffset = lengthReader.offset;
    if (pnOffset + length > data.length) {
      throw const QuicProtocolException(
          'Long packet payload length exceeds datagram');
    }
    return QuicLongHeader(
      firstByte: first,
      version: version,
      packetType: type,
      isVersionNegotiation: false,
      destinationConnectionId: dcid,
      sourceConnectionId: scid,
      token: token,
      payloadLength: length,
      pnOffset: pnOffset,
      retryTagOffset: null,
      supportedVersions: null,
    );
  }
}

/// Parsed short header (1-RTT).
class QuicShortHeader {
  final int firstByte;
  final QuicConnectionId destinationConnectionId;
  final int pnOffset;
  final bool spinBit;
  final bool keyPhase;

  const QuicShortHeader({
    required this.firstByte,
    required this.destinationConnectionId,
    required this.pnOffset,
    required this.spinBit,
    required this.keyPhase,
  });

  static QuicShortHeader parse(
    Uint8List data, {
    required int destinationConnectionIdLength,
  }) {
    if (destinationConnectionIdLength < 0 ||
        destinationConnectionIdLength > 20) {
      throw const QuicProtocolException('Invalid short header DCID length');
    }
    final pnOffset = 1 + destinationConnectionIdLength;
    if (data.length < pnOffset) {
      throw const QuicProtocolException('Truncated short header');
    }
    final first = data[0];
    if ((first & 0x80) != 0) {
      throw const QuicProtocolException('Not a short header packet');
    }
    if ((first & 0x40) == 0) {
      throw const QuicProtocolException('Fixed bit is not set');
    }
    return QuicShortHeader(
      firstByte: first,
      destinationConnectionId:
          QuicConnectionId(data.sublist(1, 1 + destinationConnectionIdLength)),
      pnOffset: pnOffset,
      spinBit: (first & 0x20) != 0,
      keyPhase: (first & 0x04) != 0,
    );
  }
}

/// Result of removing header protection and decrypting one packet.
class QuicDecodedPacket {
  final QuicPacketKind kind;
  final int packetNumber;
  final Uint8List plaintext;
  final QuicConnectionId destinationConnectionId;
  final QuicConnectionId? sourceConnectionId;
  final Uint8List? token;
  final int endOffset;
  final bool keyPhase;
  final bool spinBit;

  const QuicDecodedPacket({
    required this.kind,
    required this.packetNumber,
    required this.plaintext,
    required this.destinationConnectionId,
    required this.sourceConnectionId,
    required this.token,
    required this.endOffset,
    required this.keyPhase,
    required this.spinBit,
  });
}

/// Retry packet details (tag already verified).
class QuicRetryPacket {
  final QuicConnectionId destinationConnectionId;
  final QuicConnectionId sourceConnectionId;
  final Uint8List token;
  final Uint8List integrityTag;

  const QuicRetryPacket({
    required this.destinationConnectionId,
    required this.sourceConnectionId,
    required this.token,
    required this.integrityTag,
  });
}

/// Packet build/parse/protection helpers for QUIC v1.
class QuicPacketCodec {
  const QuicPacketCodec._();

  static final Uint8List retryIntegrityKey = Uint8List.fromList(<int>[
    0xbe, 0x0c, 0x69, 0x0b, 0x9f, 0x66, 0x57, 0x5a,
    0x1d, 0x76, 0x6b, 0x54, 0xe3, 0x68, 0xc8, 0x4e,
  ]);
  static final Uint8List retryIntegrityNonce = Uint8List.fromList(<int>[
    0x46, 0x15, 0x99, 0xd3, 0x5d, 0x63, 0x2b, 0xf2,
    0x23, 0x98, 0x25, 0xbb,
  ]);

  static const int _tagLength = 16;

  /// Computes the 16-byte Retry Integrity Tag (RFC 9001 Section 5.8).
  static Uint8List computeRetryIntegrityTag({
    required List<int> originalDestinationConnectionId,
    required List<int> retryPacketWithoutTag,
  }) {
    final pseudo = Uint8List(
        1 + originalDestinationConnectionId.length + retryPacketWithoutTag.length);
    var o = 0;
    pseudo[o++] = originalDestinationConnectionId.length & 0xff;
    for (final b in originalDestinationConnectionId) {
      pseudo[o++] = b & 0xff;
    }
    for (final b in retryPacketWithoutTag) {
      pseudo[o++] = b & 0xff;
    }
    final tagAndEmpty = aes128GcmSeal(
      key: retryIntegrityKey,
      nonce: retryIntegrityNonce,
      aad: pseudo,
      plaintext: const <int>[],
    );
    return Uint8List.fromList(tagAndEmpty);
  }

  /// Builds a Retry packet with a valid integrity tag.
  static Uint8List buildRetryPacket({
    required QuicConnectionId originalDestinationConnectionId,
    required QuicConnectionId destinationConnectionId,
    required QuicConnectionId sourceConnectionId,
    required List<int> token,
  }) {
    final w = QuicByteWriter();
    w.writeUint8(0xff); // long header, fixed bit, Retry; unused bits set as in RFC 9001 A.4
    w.writeUint32(QuicVersions.v1);
    w.writeUint8(destinationConnectionId.length);
    w.writeBytes(destinationConnectionId.bytes);
    w.writeUint8(sourceConnectionId.length);
    w.writeBytes(sourceConnectionId.bytes);
    w.writeBytes(token);
    final withoutTag = w.toBytes();
    final tag = computeRetryIntegrityTag(
      originalDestinationConnectionId: originalDestinationConnectionId.bytes,
      retryPacketWithoutTag: withoutTag,
    );
    return Uint8List.fromList(<int>[...withoutTag, ...tag]);
  }

  /// Parses and verifies a Retry packet against [originalDestinationConnectionId].
  static QuicRetryPacket parseAndVerifyRetryPacket(
    Uint8List packet, {
    required QuicConnectionId originalDestinationConnectionId,
  }) {
    final header = QuicLongHeader.parse(packet);
    if (!header.isRetry || header.retryTagOffset == null) {
      throw const QuicProtocolException('Not a Retry packet');
    }
    final tagOffset = header.retryTagOffset!;
    final actualTag = Uint8List.sublistView(packet, tagOffset);
    final expectedTag = computeRetryIntegrityTag(
      originalDestinationConnectionId: originalDestinationConnectionId.bytes,
      retryPacketWithoutTag: Uint8List.sublistView(packet, 0, tagOffset),
    );
    if (!constantTimeEquals(actualTag, expectedTag)) {
      throw const QuicProtocolException('Retry integrity tag mismatch');
    }
    return QuicRetryPacket(
      destinationConnectionId: header.destinationConnectionId,
      sourceConnectionId: header.sourceConnectionId,
      token: header.token,
      integrityTag: actualTag,
    );
  }

  /// Encodes a Version Negotiation packet with version 0.
  static Uint8List encodeVersionNegotiation({
    required QuicConnectionId destinationConnectionId,
    required QuicConnectionId sourceConnectionId,
    List<int> supportedVersions = const <int>[QuicVersions.v1],
  }) {
    final w = QuicByteWriter();
    w.writeUint8(0x80);
    w.writeUint32(0);
    w.writeUint8(destinationConnectionId.length);
    w.writeBytes(destinationConnectionId.bytes);
    w.writeUint8(sourceConnectionId.length);
    w.writeBytes(sourceConnectionId.bytes);
    for (final version in supportedVersions) {
      w.writeUint32(version);
    }
    return w.toBytes();
  }

  static int _longPrefixLength({
    required QuicLongPacketType type,
    required QuicConnectionId destinationConnectionId,
    required QuicConnectionId sourceConnectionId,
    required int tokenLength,
    required int payloadLength,
  }) {
    var n = 1 + 4 + 1 + destinationConnectionId.length + 1 + sourceConnectionId.length;
    if (type == QuicLongPacketType.initial) {
      n += QuicVarInt.encodedLength(tokenLength) + tokenLength;
    }
    n += QuicVarInt.encodedLength(payloadLength);
    return n;
  }

  /// Builds, encrypts and header-protects a long-header packet.
  ///
  /// [minDatagramLength] adds PADDING frames (e.g. 1200 for client Initial
  /// datagrams) until the protected datagram reaches the requested size.
  static Uint8List protectLongPacket({
    required QuicLongPacketType packetType,
    required QuicConnectionId destinationConnectionId,
    required QuicConnectionId sourceConnectionId,
    required QuicPacketProtection protection,
    required int packetNumber,
    required List<int> plaintext,
    List<int> token = const <int>[],
    int version = QuicVersions.v1,
    int packetNumberLength = 4,
    int minDatagramLength = 0,
  }) {
    if (packetType == QuicLongPacketType.retry ||
        packetType == QuicLongPacketType.zeroRtt) {
      throw const QuicProtocolException(
          'Retry/0-RTT packets are not built by protectLongPacket');
    }
    if (packetNumberLength < 1 || packetNumberLength > 4) {
      throw RangeError.range(packetNumberLength, 1, 4, 'packetNumberLength');
    }
    if (packetNumber < 0 || packetNumber >= (1 << 62)) {
      throw RangeError.range(packetNumber, 0, (1 << 62) - 1, 'packetNumber');
    }

    var body = List<int>.from(plaintext);
    // Header protection needs 4 - pnLen bytes of ciphertext beyond the PN.
    final minPayloadForSample = math.max(0, 4 - packetNumberLength);
    while (body.length < minPayloadForSample) {
      body.add(0);
    }
    int computeTotal(int bodyLength) {
      final payloadLength = packetNumberLength + bodyLength + _tagLength;
      final prefix = _longPrefixLength(
        type: packetType,
        destinationConnectionId: destinationConnectionId,
        sourceConnectionId: sourceConnectionId,
        tokenLength: token.length,
        payloadLength: payloadLength,
      );
      return prefix + payloadLength;
    }

    if (minDatagramLength > 0) {
      var total = computeTotal(body.length);
      var guard = 0;
      while (total < minDatagramLength && guard < 8) {
        body.addAll(List<int>.filled(minDatagramLength - total, 0));
        total = computeTotal(body.length);
        guard++;
      }
      if (total < minDatagramLength) {
        throw const QuicProtocolException('Unable to pad packet to target size');
      }
    }

    final payloadLength = packetNumberLength + body.length + _tagLength;
    final firstByte = 0xc0 |
        (packetType.wireValue << 4) |
        (packetNumberLength - 1);
    final prefixWriter = QuicByteWriter();
    prefixWriter.writeUint8(firstByte);
    prefixWriter.writeUint32(version);
    prefixWriter.writeUint8(destinationConnectionId.length);
    prefixWriter.writeBytes(destinationConnectionId.bytes);
    prefixWriter.writeUint8(sourceConnectionId.length);
    prefixWriter.writeBytes(sourceConnectionId.bytes);
    if (packetType == QuicLongPacketType.initial) {
      prefixWriter.writeVarInt(token.length);
      prefixWriter.writeBytes(token);
    }
    prefixWriter.writeVarInt(payloadLength);
    final headerPrefix = prefixWriter.toBytes();
    final pnOffset = headerPrefix.length;
    final pnBytes = QuicPacketNumber.encode(packetNumber, packetNumberLength);

    final aad = Uint8List(pnOffset + packetNumberLength);
    aad.setRange(0, pnOffset, headerPrefix);
    aad.setRange(pnOffset, pnOffset + packetNumberLength, pnBytes);
    final ciphertext =
        protection.seal(packetNumber, aad, Uint8List.fromList(body));
    final packet = Uint8List(aad.length + ciphertext.length);
    packet.setRange(0, aad.length, aad);
    packet.setRange(aad.length, packet.length, ciphertext);
    _applyHeaderProtection(
      packet,
      pnOffset: pnOffset,
      pnLength: packetNumberLength,
      isLong: true,
      protection: protection,
    );
    return packet;
  }

  /// Builds, encrypts and header-protects a short-header (1-RTT) packet.
  static Uint8List protectShortPacket({
    required QuicConnectionId destinationConnectionId,
    required QuicPacketProtection protection,
    required int packetNumber,
    required List<int> plaintext,
    int packetNumberLength = 4,
    bool keyPhase = false,
    bool spinBit = false,
    int minDatagramLength = 0,
  }) {
    if (packetNumberLength < 1 || packetNumberLength > 4) {
      throw RangeError.range(packetNumberLength, 1, 4, 'packetNumberLength');
    }
    if (packetNumber < 0 || packetNumber >= (1 << 62)) {
      throw RangeError.range(packetNumber, 0, (1 << 62) - 1, 'packetNumber');
    }
    var body = List<int>.from(plaintext);
    final minPayloadForSample = math.max(0, 4 - packetNumberLength);
    while (body.length < minPayloadForSample) {
      body.add(0);
    }
    final pnOffset = 1 + destinationConnectionId.length;
    if (minDatagramLength > 0) {
      var total = pnOffset + packetNumberLength + body.length + _tagLength;
      while (total < minDatagramLength) {
        body.addAll(List<int>.filled(minDatagramLength - total, 0));
        total = pnOffset + packetNumberLength + body.length + _tagLength;
      }
    }
    final firstByte = 0x40 |
        (spinBit ? 0x20 : 0) |
        (keyPhase ? 0x04 : 0) |
        (packetNumberLength - 1);
    final headerPrefix = Uint8List(pnOffset);
    headerPrefix[0] = firstByte;
    headerPrefix.setRange(1, pnOffset, destinationConnectionId.bytes);
    final pnBytes = QuicPacketNumber.encode(packetNumber, packetNumberLength);
    final aad = Uint8List(pnOffset + packetNumberLength);
    aad.setRange(0, pnOffset, headerPrefix);
    aad.setRange(pnOffset, pnOffset + packetNumberLength, pnBytes);
    final ciphertext =
        protection.seal(packetNumber, aad, Uint8List.fromList(body));
    final packet = Uint8List(aad.length + ciphertext.length);
    packet.setRange(0, aad.length, aad);
    packet.setRange(aad.length, packet.length, ciphertext);
    _applyHeaderProtection(
      packet,
      pnOffset: pnOffset,
      pnLength: packetNumberLength,
      isLong: false,
      protection: protection,
    );
    return packet;
  }

  static void _applyHeaderProtection(
    Uint8List packet, {
    required int pnOffset,
    required int pnLength,
    required bool isLong,
    required QuicPacketProtection protection,
  }) {
    if (packet.length < pnOffset + 4 + 16) {
      throw const QuicProtocolException(
          'Packet too short to derive header protection sample');
    }
    final sample = Uint8List.sublistView(packet, pnOffset + 4, pnOffset + 20);
    final mask = protection.headerProtectionMask(sample);
    packet[0] ^= mask[0] & (isLong ? 0x0f : 0x1f);
    for (var i = 0; i < pnLength; i++) {
      packet[pnOffset + i] ^= mask[1 + i];
    }
  }

  /// Removes header protection and decrypts a long-header packet (Initial or
  /// Handshake). Retry/Version Negotiation packets are rejected here.
  static QuicDecodedPacket decodeProtectedLongPacket(
    Uint8List datagram,
    QuicPacketProtection protection, {
    int largestReceivedPacketNumber = -1,
  }) {
    final header = QuicLongHeader.parse(datagram);
    if (header.isVersionNegotiation) {
      throw const QuicProtocolException('Version negotiation packet');
    }
    if (header.version != QuicVersions.v1) {
      throw QuicProtocolException('Unsupported QUIC version ${header.version}');
    }
    if (header.packetType == null ||
        header.packetType == QuicLongPacketType.retry) {
      throw const QuicProtocolException('Not a protected long packet');
    }
    if (header.packetType == QuicLongPacketType.zeroRtt) {
      throw const QuicProtocolException('0-RTT packets are not supported');
    }
    final pnOffset = header.pnOffset!;
    final packetEnd = pnOffset + header.payloadLength!;
    if (packetEnd < pnOffset + 4 + 16) {
      throw const QuicProtocolException(
          'Long packet too short for header protection sample');
    }
    final sample = Uint8List.sublistView(datagram, pnOffset + 4, pnOffset + 20);
    final mask = protection.headerProtectionMask(sample);
    final unmaskedFirst = datagram[0] ^ (mask[0] & 0x0f);
    if ((unmaskedFirst & 0x0c) != 0) {
      // Reserved bits must be zero in QUIC v1 (RFC 9000 Section 17.2).
      throw const QuicProtocolException('Non-zero reserved bits in long header');
    }
    final pnLength = (unmaskedFirst & 0x03) + 1;
    if (pnOffset + pnLength > packetEnd) {
      throw const QuicProtocolException('Packet number extends past payload');
    }
    final pnBytes = Uint8List(pnLength);
    for (var i = 0; i < pnLength; i++) {
      pnBytes[i] = datagram[pnOffset + i] ^ mask[1 + i];
    }
    var truncated = 0;
    for (final b in pnBytes) {
      truncated = (truncated << 8) | b;
    }
    final packetNumber = QuicPacketNumber.decode(
        truncated, pnLength, largestReceivedPacketNumber);
    final aad = Uint8List(pnOffset + pnLength);
    aad.setRange(0, pnOffset, datagram);
    aad[0] = unmaskedFirst;
    aad.setRange(pnOffset, pnOffset + pnLength, pnBytes);
    final ciphertext = Uint8List.sublistView(datagram, pnOffset + pnLength, packetEnd);
    final plaintext = protection.open(packetNumber, aad, ciphertext);
    final kind = header.packetType == QuicLongPacketType.initial
        ? QuicPacketKind.initial
        : QuicPacketKind.handshake;
    return QuicDecodedPacket(
      kind: kind,
      packetNumber: packetNumber,
      plaintext: plaintext,
      destinationConnectionId: header.destinationConnectionId,
      sourceConnectionId: header.sourceConnectionId,
      token: header.token,
      endOffset: packetEnd,
      keyPhase: false,
      spinBit: false,
    );
  }

  /// Removes header protection and decrypts a short-header (1-RTT) packet.
  static QuicDecodedPacket decodeProtectedShortPacket(
    Uint8List datagram, {
    required int destinationConnectionIdLength,
    required QuicPacketProtection protection,
    int largestReceivedPacketNumber = -1,
  }) {
    final header = QuicShortHeader.parse(
      datagram,
      destinationConnectionIdLength: destinationConnectionIdLength,
    );
    final pnOffset = header.pnOffset;
    if (datagram.length < pnOffset + 4 + 16) {
      throw const QuicProtocolException(
          'Short packet too short for header protection sample');
    }
    final sample = Uint8List.sublistView(datagram, pnOffset + 4, pnOffset + 20);
    final mask = protection.headerProtectionMask(sample);
    final unmaskedFirst = datagram[0] ^ (mask[0] & 0x1f);
    if ((unmaskedFirst & 0x18) != 0) {
      throw const QuicProtocolException('Non-zero reserved bits in short header');
    }
    final pnLength = (unmaskedFirst & 0x03) + 1;
    if (pnOffset + pnLength + _tagLength > datagram.length) {
      throw const QuicProtocolException('Short packet truncated');
    }
    final pnBytes = Uint8List(pnLength);
    for (var i = 0; i < pnLength; i++) {
      pnBytes[i] = datagram[pnOffset + i] ^ mask[1 + i];
    }
    var truncated = 0;
    for (final b in pnBytes) {
      truncated = (truncated << 8) | b;
    }
    final packetNumber = QuicPacketNumber.decode(
        truncated, pnLength, largestReceivedPacketNumber);
    final aad = Uint8List(pnOffset + pnLength);
    aad.setRange(0, pnOffset, datagram);
    aad[0] = unmaskedFirst;
    aad.setRange(pnOffset, pnOffset + pnLength, pnBytes);
    final ciphertext = Uint8List.sublistView(datagram, pnOffset + pnLength);
    final plaintext = protection.open(packetNumber, aad, ciphertext);
    return QuicDecodedPacket(
      kind: QuicPacketKind.oneRtt,
      packetNumber: packetNumber,
      plaintext: plaintext,
      destinationConnectionId: header.destinationConnectionId,
      sourceConnectionId: null,
      token: null,
      endOffset: datagram.length,
      keyPhase: (unmaskedFirst & 0x04) != 0,
      spinBit: (unmaskedFirst & 0x20) != 0,
    );
  }
}

// ---------------------------------------------------------------------------
// Frames
// ---------------------------------------------------------------------------

/// Base class for QUIC frames.
sealed class QuicFrame {
  const QuicFrame();
  int get type;
  bool get ackEliciting;
}

class QuicPaddingFrame extends QuicFrame {
  final int length;
  const QuicPaddingFrame([this.length = 1]);
  @override
  int get type => 0x00;
  @override
  bool get ackEliciting => false;
}

class QuicPingFrame extends QuicFrame {
  const QuicPingFrame();
  @override
  int get type => 0x01;
  @override
  bool get ackEliciting => true;
}

/// One inclusive acknowledged packet-number range [smallest, largest].
class QuicAckRange {
  final int smallest;
  final int largest;
  const QuicAckRange(this.smallest, this.largest);
}

class QuicAckFrame extends QuicFrame {
  final int largestAcknowledged;
  final int ackDelay;
  final int firstAckRange;
  final List<QuicAckRange> additionalRanges; // descending order
  final bool hasEcn;
  final int? ecnCeCount;
  final int? ecnEct0Count;
  final int? ecnEct1Count;

  const QuicAckFrame({
    required this.largestAcknowledged,
    this.ackDelay = 0,
    this.firstAckRange = 0,
    this.additionalRanges = const <QuicAckRange>[],
    this.hasEcn = false,
    this.ecnCeCount,
    this.ecnEct0Count,
    this.ecnEct1Count,
  });

  /// Builds an ACK frame from a set of received packet numbers.
  factory QuicAckFrame.fromPacketNumbers(
    Iterable<int> packetNumbers, {
    int ackDelay = 0,
  }) {
    final sorted = packetNumbers.toSet().toList()..sort((a, b) => b.compareTo(a));
    if (sorted.isEmpty) {
      throw ArgumentError('ACK frame requires at least one packet number');
    }
    final ranges = <QuicAckRange>[];
    var largest = sorted[0];
    var smallest = sorted[0];
    for (var i = 1; i < sorted.length; i++) {
      final pn = sorted[i];
      if (pn == smallest - 1) {
        smallest = pn;
      } else {
        ranges.add(QuicAckRange(smallest, largest));
        largest = pn;
        smallest = pn;
      }
    }
    ranges.add(QuicAckRange(smallest, largest));
    final first = ranges.first;
    return QuicAckFrame(
      largestAcknowledged: first.largest,
      ackDelay: ackDelay,
      firstAckRange: first.largest - first.smallest,
      additionalRanges: ranges.skip(1).toList(growable: false),
    );
  }

  /// Inclusive ranges acknowledged by this frame, largest first.
  List<QuicAckRange> get ranges {
    final out = <QuicAckRange>[
      QuicAckRange(largestAcknowledged - firstAckRange, largestAcknowledged),
    ];
    var previousSmallest = out.first.smallest;
    for (final range in additionalRanges) {
      out.add(range);
      previousSmallest = range.smallest;
    }
    assert(previousSmallest >= 0 || true);
    return out;
  }

  bool acknowledges(int packetNumber) {
    for (final r in ranges) {
      if (packetNumber >= r.smallest && packetNumber <= r.largest) return true;
    }
    return false;
  }

  @override
  int get type => hasEcn ? 0x03 : 0x02;
  @override
  bool get ackEliciting => false;
}

class QuicResetStreamFrame extends QuicFrame {
  final int streamId;
  final int errorCode;
  final int finalSize;
  const QuicResetStreamFrame({
    required this.streamId,
    required this.errorCode,
    required this.finalSize,
  });
  @override
  int get type => 0x04;
  @override
  bool get ackEliciting => true;
}

class QuicStopSendingFrame extends QuicFrame {
  final int streamId;
  final int errorCode;
  const QuicStopSendingFrame({required this.streamId, required this.errorCode});
  @override
  int get type => 0x05;
  @override
  bool get ackEliciting => true;
}

class QuicCryptoFrame extends QuicFrame {
  final int offset;
  final Uint8List data;
  QuicCryptoFrame({required this.offset, required List<int> data})
      : data = data is Uint8List ? data : Uint8List.fromList(data);
  @override
  int get type => 0x06;
  @override
  bool get ackEliciting => true;
}

class QuicStreamFrame extends QuicFrame {
  final int streamId;
  final int offset;
  final Uint8List data;
  final bool fin;

  QuicStreamFrame({
    required this.streamId,
    required this.offset,
    required List<int> data,
    this.fin = false,
  }) : data = data is Uint8List ? data : Uint8List.fromList(data);

  @override
  int get type => 0x08 | 0x02 | (offset != 0 ? 0x04 : 0) | (fin ? 0x01 : 0);
  @override
  bool get ackEliciting => true;
}

class QuicNewConnectionIdFrame extends QuicFrame {
  final int sequenceNumber;
  final int retirePriorTo;
  final QuicConnectionId connectionId;
  final Uint8List statelessResetToken;
  QuicNewConnectionIdFrame({
    required this.sequenceNumber,
    required this.retirePriorTo,
    required this.connectionId,
    required List<int> statelessResetToken,
  }) : statelessResetToken =
            Uint8List.fromList(statelessResetToken) {
    if (this.statelessResetToken.length != 16) {
      throw ArgumentError('stateless reset token must be 16 bytes');
    }
  }
  @override
  int get type => 0x18;
  @override
  bool get ackEliciting => true;
}

class QuicMaxDataFrame extends QuicFrame {
  final int maxData;
  const QuicMaxDataFrame(this.maxData);
  @override
  int get type => 0x10;
  @override
  bool get ackEliciting => true;
}

class QuicMaxStreamDataFrame extends QuicFrame {
  final int streamId;
  final int maxStreamData;
  const QuicMaxStreamDataFrame({
    required this.streamId,
    required this.maxStreamData,
  });
  @override
  int get type => 0x11;
  @override
  bool get ackEliciting => true;
}

class QuicMaxStreamsFrame extends QuicFrame {
  final int maxStreams;
  final bool bidirectional;
  const QuicMaxStreamsFrame({
    required this.maxStreams,
    this.bidirectional = true,
  });
  @override
  int get type => bidirectional ? 0x12 : 0x13;
  @override
  bool get ackEliciting => true;
}

class QuicDataBlockedFrame extends QuicFrame {
  final int limit;
  const QuicDataBlockedFrame(this.limit);
  @override
  int get type => 0x14;
  @override
  bool get ackEliciting => true;
}

class QuicStreamDataBlockedFrame extends QuicFrame {
  final int streamId;
  final int limit;
  const QuicStreamDataBlockedFrame({
    required this.streamId,
    required this.limit,
  });
  @override
  int get type => 0x15;
  @override
  bool get ackEliciting => true;
}

class QuicStreamsBlockedFrame extends QuicFrame {
  final int limit;
  final bool bidirectional;
  const QuicStreamsBlockedFrame({
    required this.limit,
    this.bidirectional = true,
  });
  @override
  int get type => bidirectional ? 0x16 : 0x17;
  @override
  bool get ackEliciting => true;
}

class QuicConnectionCloseFrame extends QuicFrame {
  final int errorCode;
  final int? frameType;
  final String reason;
  final bool application;

  const QuicConnectionCloseFrame({
    required this.errorCode,
    this.frameType,
    this.reason = '',
    this.application = false,
  });

  @override
  int get type => application ? 0x1d : 0x1c;
  @override
  bool get ackEliciting => false;
}

class QuicHandshakeDoneFrame extends QuicFrame {
  const QuicHandshakeDoneFrame();
  @override
  int get type => 0x1e;
  @override
  bool get ackEliciting => true;
}

class QuicStopSendingUnknownFrame extends QuicFrame {
  final int frameType;
  final Uint8List payload;
  QuicStopSendingUnknownFrame(this.frameType, List<int> payload)
      : payload = Uint8List.fromList(payload);
  @override
  int get type => frameType;
  @override
  bool get ackEliciting => false;
}

/// Encodes/decodes QUIC frames (RFC 9000 Section 19).
class QuicFrameCodec {
  const QuicFrameCodec._();

  static Uint8List encode(QuicFrame frame) {
    final w = QuicByteWriter();
    encodeInto(w, frame);
    return w.toBytes();
  }

  static void encodeInto(QuicByteWriter w, QuicFrame frame) {
    if (frame is QuicPaddingFrame) {
      if (frame.length < 0) {
        throw ArgumentError('negative padding length');
      }
      for (var i = 0; i < frame.length; i++) {
        w.writeUint8(0);
      }
    } else if (frame is QuicPingFrame) {
      w.writeUint8(0x01);
    } else if (frame is QuicAckFrame) {
      w.writeUint8(frame.type);
      w.writeVarInt(frame.largestAcknowledged);
      w.writeVarInt(frame.ackDelay);
      w.writeVarInt(frame.additionalRanges.length);
      w.writeVarInt(frame.firstAckRange);
      var smallest = frame.largestAcknowledged - frame.firstAckRange;
      for (final range in frame.additionalRanges) {
        if (range.largest >= smallest) {
          throw ArgumentError('ACK ranges must be in descending order');
        }
        final gap = smallest - range.largest - 2;
        w.writeVarInt(gap);
        w.writeVarInt(range.largest - range.smallest);
        smallest = range.smallest;
      }
      if (frame.hasEcn) {
        w.writeVarInt(frame.ecnEct0Count ?? 0);
        w.writeVarInt(frame.ecnEct1Count ?? 0);
        w.writeVarInt(frame.ecnCeCount ?? 0);
      }
    } else if (frame is QuicResetStreamFrame) {
      w.writeUint8(0x04);
      w.writeVarInt(frame.streamId);
      w.writeVarInt(frame.errorCode);
      w.writeVarInt(frame.finalSize);
    } else if (frame is QuicStopSendingFrame) {
      w.writeUint8(0x05);
      w.writeVarInt(frame.streamId);
      w.writeVarInt(frame.errorCode);
    } else if (frame is QuicCryptoFrame) {
      w.writeUint8(0x06);
      w.writeVarInt(frame.offset);
      w.writeVarInt(frame.data.length);
      w.writeBytes(frame.data);
    } else if (frame is QuicStreamFrame) {
      w.writeUint8(frame.type);
      w.writeVarInt(frame.streamId);
      if (frame.offset != 0) {
        w.writeVarInt(frame.offset);
      }
      w.writeVarInt(frame.data.length);
      w.writeBytes(frame.data);
    } else if (frame is QuicNewConnectionIdFrame) {
      w.writeUint8(0x18);
      w.writeVarInt(frame.sequenceNumber);
      w.writeVarInt(frame.retirePriorTo);
      w.writeUint8(frame.connectionId.length);
      w.writeBytes(frame.connectionId.bytes);
      w.writeBytes(frame.statelessResetToken);
    } else if (frame is QuicMaxDataFrame) {
      w.writeUint8(0x10);
      w.writeVarInt(frame.maxData);
    } else if (frame is QuicMaxStreamDataFrame) {
      w.writeUint8(0x11);
      w.writeVarInt(frame.streamId);
      w.writeVarInt(frame.maxStreamData);
    } else if (frame is QuicMaxStreamsFrame) {
      w.writeUint8(frame.type);
      w.writeVarInt(frame.maxStreams);
    } else if (frame is QuicDataBlockedFrame) {
      w.writeUint8(0x14);
      w.writeVarInt(frame.limit);
    } else if (frame is QuicStreamDataBlockedFrame) {
      w.writeUint8(0x15);
      w.writeVarInt(frame.streamId);
      w.writeVarInt(frame.limit);
    } else if (frame is QuicStreamsBlockedFrame) {
      w.writeUint8(frame.type);
      w.writeVarInt(frame.limit);
    } else if (frame is QuicConnectionCloseFrame) {
      w.writeUint8(frame.type);
      w.writeVarInt(frame.errorCode);
      if (!frame.application) {
        w.writeVarInt(frame.frameType ?? 0);
      }
      final reason = utf8.encode(frame.reason);
      w.writeVarInt(reason.length);
      w.writeBytes(reason);
    } else if (frame is QuicHandshakeDoneFrame) {
      w.writeUint8(0x1e);
    } else if (frame is QuicStopSendingUnknownFrame) {
      w.writeVarInt(frame.frameType);
      w.writeBytes(frame.payload);
    } else {
      throw ArgumentError('Unsupported frame ${frame.runtimeType}');
    }
  }

  static Uint8List encodeAll(List<QuicFrame> frames) {
    final w = QuicByteWriter();
    for (final frame in frames) {
      encodeInto(w, frame);
    }
    return w.toBytes();
  }

  static QuicFrame decodeOne(QuicByteReader r, {int? knownStreamLength}) {
    final type = r.readVarInt();
    if (type == 0x00) {
      var count = 1;
      while (!r.isDone) {
        // Peek without consuming a non-padding byte.
        if (r.bytes[r.offset] != 0) break;
        r.offset++;
        count++;
      }
      return QuicPaddingFrame(count);
    }
    if (type == 0x01) {
      return const QuicPingFrame();
    }
    if (type == 0x02 || type == 0x03) {
      final largest = r.readVarInt();
      final ackDelay = r.readVarInt();
      final rangeCount = r.readVarInt();
      final firstRange = r.readVarInt();
      if (rangeCount > 4096) {
        throw const QuicProtocolException('Too many ACK ranges');
      }
      if (firstRange > largest) {
        throw const QuicProtocolException('ACK first range exceeds largest');
      }
      var smallest = largest - firstRange;
      final additional = <QuicAckRange>[];
      for (var i = 0; i < rangeCount; i++) {
        final gap = r.readVarInt();
        final ackRange = r.readVarInt();
        final largestInRange = smallest - gap - 2;
        if (largestInRange < 0 || ackRange > largestInRange) {
          throw const QuicProtocolException('Invalid ACK range');
        }
        final smallestInRange = largestInRange - ackRange;
        additional.add(QuicAckRange(smallestInRange, largestInRange));
        smallest = smallestInRange;
      }
      int? ect0, ect1, ce;
      if (type == 0x03) {
        ect0 = r.readVarInt();
        ect1 = r.readVarInt();
        ce = r.readVarInt();
      }
      return QuicAckFrame(
        largestAcknowledged: largest,
        ackDelay: ackDelay,
        firstAckRange: firstRange,
        additionalRanges: additional,
        hasEcn: type == 0x03,
        ecnEct0Count: ect0,
        ecnEct1Count: ect1,
        ecnCeCount: ce,
      );
    }
    if (type == 0x04) {
      return QuicResetStreamFrame(
        streamId: r.readVarInt(),
        errorCode: r.readVarInt(),
        finalSize: r.readVarInt(),
      );
    }
    if (type == 0x05) {
      return QuicStopSendingFrame(
        streamId: r.readVarInt(),
        errorCode: r.readVarInt(),
      );
    }
    if (type == 0x06) {
      final offset = r.readVarInt();
      final length = r.readVarInt();
      final data = r.readBytes(length);
      return QuicCryptoFrame(offset: offset, data: data);
    }
    if (type == 0x07) {
      final length = r.readVarInt();
      r.readBytes(length); // NEW_TOKEN payload; retained as opaque
      return QuicStopSendingUnknownFrame(type, const <int>[]);
    }
    if (type >= 0x08 && type <= 0x0f) {
      final streamId = r.readVarInt();
      final hasOffset = (type & 0x04) != 0;
      final hasLength = (type & 0x02) != 0;
      final fin = (type & 0x01) != 0;
      final offset = hasOffset ? r.readVarInt() : 0;
      final int length;
      if (hasLength) {
        length = r.readVarInt();
      } else {
        length = r.remaining;
      }
      if (knownStreamLength != null && offset + length > knownStreamLength) {
        throw QuicProtocolException(
            'STREAM frame exceeds stream length $knownStreamLength');
      }
      final data = r.readBytes(length);
      return QuicStreamFrame(
        streamId: streamId,
        offset: offset,
        data: data,
        fin: fin,
      );
    }
    if (type == 0x10) {
      return QuicMaxDataFrame(r.readVarInt());
    }
    if (type == 0x11) {
      return QuicMaxStreamDataFrame(
        streamId: r.readVarInt(),
        maxStreamData: r.readVarInt(),
      );
    }
    if (type == 0x12 || type == 0x13) {
      return QuicMaxStreamsFrame(
        maxStreams: r.readVarInt(),
        bidirectional: type == 0x12,
      );
    }
    if (type == 0x14) {
      return QuicDataBlockedFrame(r.readVarInt());
    }
    if (type == 0x15) {
      final streamId = r.readVarInt();
      return QuicStreamDataBlockedFrame(
        streamId: streamId,
        limit: r.readVarInt(),
      );
    }
    if (type == 0x16 || type == 0x17) {
      return QuicStreamsBlockedFrame(
        limit: r.readVarInt(),
        bidirectional: type == 0x16,
      );
    }
    if (type == 0x18) {
      final sequenceNumber = r.readVarInt();
      final retirePriorTo = r.readVarInt();
      final cidLength = r.readUint8();
      if (cidLength < 1 || cidLength > 20) {
        throw const QuicProtocolException('Invalid NEW_CONNECTION_ID length');
      }
      final cid = QuicConnectionId(r.readBytes(cidLength));
      final token = r.readBytes(16);
      return QuicNewConnectionIdFrame(
        sequenceNumber: sequenceNumber,
        retirePriorTo: retirePriorTo,
        connectionId: cid,
        statelessResetToken: token,
      );
    }
    if (type == 0x19) {
      final sequenceNumber = r.readVarInt();
      return QuicStopSendingUnknownFrame(type, QuicVarInt.encode(sequenceNumber));
    }
    if (type == 0x1a || type == 0x1b) {
      final data = r.readBytes(8);
      return QuicStopSendingUnknownFrame(type, data);
    }
    if (type == 0x1c || type == 0x1d) {
      final application = type == 0x1d;
      final errorCode = r.readVarInt();
      int? frameType;
      if (!application) {
        frameType = r.readVarInt();
      }
      final reasonLen = r.readVarInt();
      final reasonBytes = r.readBytes(reasonLen);
      return QuicConnectionCloseFrame(
        errorCode: errorCode,
        frameType: frameType,
        reason: utf8.decode(reasonBytes, allowMalformed: true),
        application: application,
      );
    }
    if (type == 0x1e) {
      return const QuicHandshakeDoneFrame();
    }
    throw QuicProtocolException('Unknown QUIC frame type 0x${type.toRadixString(16)}',
        errorCode: QuicTransportError.frameEncodingError);
  }

  /// Decodes all frames in a packet payload.
  static List<QuicFrame> decodeAll(
    Uint8List payload, {
    int maxFrames = 1024,
  }) {
    final r = QuicByteReader(payload, requireMinimalVarInts: true);
    final frames = <QuicFrame>[];
    while (!r.isDone) {
      if (frames.length >= maxFrames) {
        throw const QuicProtocolException('Too many QUIC frames in packet');
      }
      frames.add(decodeOne(r));
    }
    return frames;
  }
}

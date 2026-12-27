// Pure-Dart TLS 1.3 client handshake (RFC 8446) for QUIC v1 (RFC 9001).
//
// No external packages are used. Implemented here:
//  - X25519 scalar multiplication / Diffie-Hellman in pure Dart (RFC 7748)
//  - TLS 1.3 key schedule over the existing SHA-256 / HMAC / HKDF primitives
//    (early/handshake/master secrets, client/server handshake and application
//    traffic secrets, finished keys, traffic key/IV derivation)
//  - TLS 1.3 record protection (AES-128-GCM / ChaCha20-Poly1305) for
//    handshake/application data levels (used by TCP-style tests and exposed
//    for callers); QUIC mode carries raw handshake messages in CRYPTO frames
//    and uses QUIC packet protection from the exported traffic secrets
//  - ClientHello building/parsing (SNI, ALPN `h3`, supported_versions TLS 1.3,
//    X25519 key_share, signature_algorithms, QUIC transport parameters)
//  - ServerHello, EncryptedExtensions, Certificate, CertificateVerify and
//    Finished parsing, transcript hashing, Finished MAC verification, and
//    optional client Finished emission
//  - QUIC transport parameters (RFC 9000 Section 18) encode/parse/validation
//  - Pluggable certificate-chain and CertificateVerify signature verifiers,
//    with a built-in pure-Dart X.509/RSA/ECDSA/Ed25519 verifier
//    ([SystemCertificateVerifier] / [TlsCertificateVerifier]) wired as the
//    default policy for [Tls13QuicHandshakeProvider]. Explicit callbacks can
//    override it, and `enableBuiltInVerification: false` restores fail-closed
//    rejection. [Tls13QuicHandshakeProvider.insecure] remains an explicit
//    test-only escape hatch. Finished MAC verification and transcript
//    verification are always enforced.
//  - Tls13QuicHandshakeProvider / Tls13QuicHandshakeSession, a
//    QuicHandshakeProvider implementation that returns ALPN + application
//    traffic secrets (+ handshake traffic secrets for QUIC Handshake packet
//    protection) to quic_connection.dart.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'quic_connection.dart';
import 'certificate_verifier.dart';

export 'certificate_verifier.dart';

/// TLS 1.3 wire constants used by the client handshake.
class Tls13Constants {
  const Tls13Constants._();

  static const int legacyVersion = 0x0303;
  static const int tls13Version = 0x0304;

  static const int handshakeClientHello = 1;
  static const int handshakeServerHello = 2;
  static const int handshakeNewSessionTicket = 4;
  static const int handshakeEncryptedExtensions = 8;
  static const int handshakeCertificate = 11;
  static const int handshakeCertificateVerify = 15;
  static const int handshakeFinished = 20;

  static const int recordChangeCipherSpec = 20;
  static const int recordAlert = 21;
  static const int recordHandshake = 22;
  static const int recordApplicationData = 23;

  static const int extensionServerName = 0x0000;
  static const int extensionSupportedGroups = 0x000a;
  static const int extensionSignatureAlgorithms = 0x000d;
  static const int extensionAlpn = 0x0010;
  static const int extensionEarlyData = 0x002a;
  static const int extensionSupportedVersions = 0x002b;
  static const int extensionKeyShare = 0x0033;
  static const int extensionQuicTransportParameters = 0x0039;
  static const int extensionPreSharedKey = 0x0029;

  static const int groupX25519 = 0x001d;

  static const int signatureEcdsaSecp256r1Sha256 = 0x0403;
  static const int signatureRsaPkcs1Sha256 = 0x0401;
  static const int signatureRsaPssRsaeSha256 = 0x0804;
  static const int signatureEd25519 = 0x0807;

  static const int cipherSuiteAes128GcmSha256 = 0x1301;
  static const int cipherSuiteChacha20Poly1305Sha256 = 0x1303;

  static const int maxPlaintextRecordLength = 16384;
  static const int maxCiphertextRecordLength = 16384 + 256;
  static const int maxHandshakeMessageLength = 1024 * 1024;

  static int? cipherSuiteId(QuicCipherSuite suite) {
    switch (suite) {
      case QuicCipherSuite.aes128GcmSha256:
        return cipherSuiteAes128GcmSha256;
      case QuicCipherSuite.chacha20Poly1305Sha256:
        return cipherSuiteChacha20Poly1305Sha256;
    }
  }

  static QuicCipherSuite? cipherSuiteFromId(int id) {
    switch (id) {
      case cipherSuiteAes128GcmSha256:
        return QuicCipherSuite.aes128GcmSha256;
      case cipherSuiteChacha20Poly1305Sha256:
        return QuicCipherSuite.chacha20Poly1305Sha256;
      default:
        return null;
    }
  }
}

/// Base TLS 1.3 error.
class Tls13Exception implements Exception {
  final String message;
  final int? alertCode;
  const Tls13Exception(this.message, {this.alertCode});

  @override
  String toString() =>
      'Tls13Exception${alertCode == null ? '' : ' (alert $alertCode)'}: $message';
}

/// Handshake protocol / message parsing failure.
class Tls13HandshakeException extends Tls13Exception {
  const Tls13HandshakeException(super.message, {super.alertCode});
}

/// Certificate chain or CertificateVerify signature verification failure.
class Tls13CertificateException extends Tls13Exception {
  const Tls13CertificateException(super.message, {super.alertCode});
}

/// AEAD/record decryption failure.
class Tls13DecryptException extends Tls13Exception {
  const Tls13DecryptException(super.message);
}

Uint8List _concatBytes(List<List<int>> parts) {
  var total = 0;
  for (final p in parts) {
    total += p.length;
  }
  final out = Uint8List(total);
  var offset = 0;
  for (final p in parts) {
    out.setRange(offset, offset + p.length, p);
    offset += p.length;
  }
  return out;
}

bool _isAllZero(List<int> bytes) {
  var acc = 0;
  for (final b in bytes) {
    acc |= b & 0xff;
  }
  return acc == 0;
}

// ---------------------------------------------------------------------------
// X25519 (RFC 7748)
// ---------------------------------------------------------------------------

final BigInt _x25519P = (BigInt.one << 255) - BigInt.from(19);
final BigInt _x25519A24 = BigInt.from(121665);

BigInt _x25519DecodeScalarLittleEndian(List<int> bytes) {
  var value = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    value = (value << 8) | BigInt.from(bytes[i] & 0xff);
  }
  return value;
}

Uint8List _x25519EncodeLittleEndian(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  final mask = BigInt.from(0xff);
  for (var i = 0; i < length; i++) {
    out[i] = (v & mask).toInt();
    v = v >> 8;
  }
  return out;
}

BigInt _x25519ClampScalar(List<int> scalar) {
  if (scalar.length != 32) {
    throw const Tls13Exception('X25519 scalar must be 32 bytes');
  }
  final k = Uint8List.fromList(scalar);
  k[0] &= 248;
  k[31] &= 127;
  k[31] |= 64;
  return _x25519DecodeScalarLittleEndian(k);
}

/// X25519 scalar multiplication: returns the 32-byte u-coordinate of
/// [scalar] * [uCoordinate] (RFC 7748 Section 5).
Uint8List x25519(List<int> scalar, List<int> uCoordinate) {
  if (scalar.length != 32) {
    throw const Tls13Exception('X25519 scalar must be 32 bytes');
  }
  if (uCoordinate.length != 32) {
    throw const Tls13Exception('X25519 u-coordinate must be 32 bytes');
  }
  final k = _x25519ClampScalar(scalar);
  final uBytes = Uint8List.fromList(uCoordinate);
  uBytes[31] &= 127;
  final x1 = _x25519DecodeScalarLittleEndian(uBytes) % _x25519P;
  var x2 = BigInt.one;
  var z2 = BigInt.zero;
  var x3 = x1;
  var z3 = BigInt.one;
  var swap = 0;

  BigInt mod(BigInt v) => v % _x25519P;

  for (var t = 254; t >= 0; t--) {
    final kt = (k >> t) & BigInt.one;
    final bit = kt.toInt();
    swap ^= bit;
    if (swap == 1) {
      final tx = x2;
      x2 = x3;
      x3 = tx;
      final tz = z2;
      z2 = z3;
      z3 = tz;
    }
    swap = bit;
    final a = mod(x2 + z2);
    final aa = mod(a * a);
    final b = mod(x2 - z2);
    final bb = mod(b * b);
    final e = mod(aa - bb);
    final c = mod(x3 + z3);
    final d = mod(x3 - z3);
    final da = mod(d * a);
    final cb = mod(c * b);
    x3 = mod((da + cb) * (da + cb));
    z3 = mod(x1 * mod((da - cb) * (da - cb)));
    x2 = mod(aa * bb);
    z2 = mod(e * mod(aa + _x25519A24 * e));
  }
  if (swap == 1) {
    final tx = x2;
    x2 = x3;
    x3 = tx;
    final tz = z2;
    z2 = z3;
    z3 = tz;
  }
  final result = mod(x2 * z2.modPow(_x25519P - BigInt.from(2), _x25519P));
  return _x25519EncodeLittleEndian(result, 32);
}

/// Derives the X25519 public key for a 32-byte private scalar.
Uint8List x25519PublicKey(List<int> privateKey) {
  final basePoint = Uint8List(32);
  basePoint[0] = 9;
  return x25519(privateKey, basePoint);
}

/// Generates a random 32-byte X25519 private key.
Uint8List generateX25519PrivateKey([math.Random? random]) {
  final rng = random ?? math.Random.secure();
  final key = Uint8List(32);
  for (var i = 0; i < key.length; i++) {
    key[i] = rng.nextInt(256);
  }
  return key;
}

// ---------------------------------------------------------------------------
// Transcript, key schedule, Finished MAC
// ---------------------------------------------------------------------------

/// Incremental SHA-256 transcript hash over TLS handshake messages.
class Tls13TranscriptHash {
  final BytesBuilder _builder = BytesBuilder(copy: false);

  int get byteLength => _builder.length;

  void update(List<int> handshakeMessage) {
    _builder.add(handshakeMessage);
  }

  Uint8List digest() => sha256(_builder.toBytes());
}

/// RFC 8446 Section 7.1 key schedule helpers (SHA-256 suites only).
class Tls13KeySchedule {
  const Tls13KeySchedule._();

  static const int hashLength = 32;
  static final Uint8List _emptyHash = sha256(const <int>[]);
  static final Uint8List _zeroHash = Uint8List(hashLength);

  static Uint8List deriveSecret(
    List<int> secret,
    String label,
    List<int> transcriptHash,
  ) =>
      hkdfExpandLabel(secret, label, transcriptHash, hashLength);

  /// Early Secret = HKDF-Extract(0, PSK); no PSK means 32 zero bytes.
  static Uint8List deriveEarlySecret({List<int>? psk}) {
    final ikm = psk ?? _zeroHash;
    return hkdfExtract(_zeroHash, ikm);
  }

  static Uint8List deriveDerivedSecret(
    List<int> secret, {
    List<int>? transcriptHash,
  }) =>
      deriveSecret(
        secret,
        'derived',
        transcriptHash ?? _emptyHash,
      );

  static Uint8List deriveHandshakeSecret(
    List<int> earlySecret,
    List<int> sharedSecret,
  ) {
    final derived = deriveDerivedSecret(earlySecret);
    return hkdfExtract(derived, sharedSecret);
  }

  static Uint8List deriveMasterSecret(List<int> handshakeSecret) {
    final derived = deriveDerivedSecret(handshakeSecret);
    return hkdfExtract(derived, _zeroHash);
  }

  static Uint8List deriveTrafficSecret(
    List<int> baseSecret,
    String label,
    List<int> transcriptHash,
  ) =>
      deriveSecret(baseSecret, label, transcriptHash);

  static Uint8List deriveFinishedKey(List<int> trafficSecret) =>
      hkdfExpandLabel(trafficSecret, 'finished', const <int>[], hashLength);

  static Uint8List computeFinishedVerifyData(
    List<int> finishedKey,
    List<int> transcriptHash,
  ) =>
      hmacSha256(finishedKey, transcriptHash);

  static Uint8List deriveTrafficKey(
    List<int> trafficSecret,
    QuicCipherSuite suite,
  ) =>
      hkdfExpandLabel(trafficSecret, 'key', const <int>[], suite.keyLength);

  static Uint8List deriveTrafficIv(List<int> trafficSecret) =>
      hkdfExpandLabel(trafficSecret, 'iv', const <int>[], 12);
}

/// Handshake traffic secrets available immediately after ServerHello.
class Tls13HandshakeSecrets {
  final QuicCipherSuite cipherSuite;
  final Uint8List clientHandshakeTrafficSecret;
  final Uint8List serverHandshakeTrafficSecret;
  final Uint8List handshakeSecret;
  final Uint8List transcriptHash;

  Tls13HandshakeSecrets({
    required this.cipherSuite,
    required List<int> clientHandshakeTrafficSecret,
    required List<int> serverHandshakeTrafficSecret,
    required List<int> handshakeSecret,
    required List<int> transcriptHash,
  })  : clientHandshakeTrafficSecret =
            Uint8List.fromList(clientHandshakeTrafficSecret),
        serverHandshakeTrafficSecret =
            Uint8List.fromList(serverHandshakeTrafficSecret),
        handshakeSecret = Uint8List.fromList(handshakeSecret),
        transcriptHash = Uint8List.fromList(transcriptHash);

  Uint8List deriveKey(bool client) => Tls13KeySchedule.deriveTrafficKey(
        client
            ? clientHandshakeTrafficSecret
            : serverHandshakeTrafficSecret,
        cipherSuite,
      );

  Uint8List deriveIv(bool client) => Tls13KeySchedule.deriveTrafficIv(
        client
            ? clientHandshakeTrafficSecret
            : serverHandshakeTrafficSecret,
      );
}

/// Result of a completed TLS 1.3 client handshake.
class Tls13HandshakeResult {
  final String alpnProtocol;
  final QuicCipherSuite cipherSuite;
  final Uint8List clientHandshakeTrafficSecret;
  final Uint8List serverHandshakeTrafficSecret;
  final Uint8List clientApplicationTrafficSecret;
  final Uint8List serverApplicationTrafficSecret;
  final Uint8List masterSecret;
  final QuicTransportParameters? peerTransportParameters;
  final List<Uint8List> peerCertificates;
  final int? negotiatedSignatureScheme;

  Tls13HandshakeResult({
    required this.alpnProtocol,
    required this.cipherSuite,
    required List<int> clientHandshakeTrafficSecret,
    required List<int> serverHandshakeTrafficSecret,
    required List<int> clientApplicationTrafficSecret,
    required List<int> serverApplicationTrafficSecret,
    required List<int> masterSecret,
    this.peerTransportParameters,
    List<Uint8List> peerCertificates = const <Uint8List>[],
    this.negotiatedSignatureScheme,
  })  : clientHandshakeTrafficSecret =
            Uint8List.fromList(clientHandshakeTrafficSecret),
        serverHandshakeTrafficSecret =
            Uint8List.fromList(serverHandshakeTrafficSecret),
        clientApplicationTrafficSecret =
            Uint8List.fromList(clientApplicationTrafficSecret),
        serverApplicationTrafficSecret =
            Uint8List.fromList(serverApplicationTrafficSecret),
        masterSecret = Uint8List.fromList(masterSecret),
        peerCertificates = List<Uint8List>.unmodifiable(
          peerCertificates.map(Uint8List.fromList),
        );
}

// ---------------------------------------------------------------------------
// TLS record protection (RFC 8446 Section 5.2/5.3)
// ---------------------------------------------------------------------------

/// One decoded plaintext TLS record header+body (before protection).
class Tls13RawRecord {
  final int contentType;
  final int legacyVersion;
  final Uint8List fragment;
  final Uint8List raw;

  const Tls13RawRecord({
    required this.contentType,
    required this.legacyVersion,
    required this.fragment,
    required this.raw,
  });
}

/// Incremental TLS record splitter for TCP-style byte streams.
class Tls13RecordReader {
  final List<int> _buffer = <int>[];

  List<Tls13RawRecord> add(List<int> bytes) {
    _buffer.addAll(bytes);
    final out = <Tls13RawRecord>[];
    while (_buffer.length >= 5) {
      final type = _buffer[0];
      final version = (_buffer[1] << 8) | _buffer[2];
      final length = (_buffer[3] << 8) | _buffer[4];
      if (length > Tls13Constants.maxCiphertextRecordLength) {
        throw Tls13HandshakeException(
            'TLS record length $length exceeds maximum');
      }
      if (_buffer.length < 5 + length) break;
      final raw = Uint8List.fromList(_buffer.sublist(0, 5 + length));
      final fragment = Uint8List.fromList(_buffer.sublist(5, 5 + length));
      _buffer.removeRange(0, 5 + length);
      out.add(Tls13RawRecord(
        contentType: type,
        legacyVersion: version,
        fragment: fragment,
        raw: raw,
      ));
    }
    return out;
  }

  int get bufferedBytes => _buffer.length;
}

/// One opened encrypted TLS record.
class Tls13OpenedRecord {
  final int contentType;
  final Uint8List content;

  const Tls13OpenedRecord({required this.contentType, required this.content});
}

/// Encrypts/decrypts TLS 1.3 record-layer traffic for one direction and level.
class Tls13RecordCipher {
  final QuicCipherSuite cipherSuite;
  final Uint8List key;
  final Uint8List iv;
  int _sequenceNumber;

  Tls13RecordCipher({
    required this.cipherSuite,
    required List<int> key,
    required List<int> iv,
    int sequenceNumber = 0,
  })  : key = Uint8List.fromList(key),
        iv = Uint8List.fromList(iv),
        _sequenceNumber = sequenceNumber {
    if (this.key.length != cipherSuite.keyLength) {
      throw Tls13Exception(
          'TLS traffic key length ${this.key.length} != ${cipherSuite.keyLength}');
    }
    if (this.iv.length != 12) {
      throw const Tls13Exception('TLS traffic IV must be 12 bytes');
    }
  }

  factory Tls13RecordCipher.fromTrafficSecret(
    List<int> trafficSecret,
    QuicCipherSuite suite,
  ) =>
      Tls13RecordCipher(
        cipherSuite: suite,
        key: Tls13KeySchedule.deriveTrafficKey(trafficSecret, suite),
        iv: Tls13KeySchedule.deriveTrafficIv(trafficSecret),
      );

  int get sequenceNumber => _sequenceNumber;

  static Uint8List encodePlaintextRecord(
    int contentType,
    List<int> content, {
    int version = Tls13Constants.legacyVersion,
  }) {
    if (content.length > Tls13Constants.maxPlaintextRecordLength) {
      throw const Tls13Exception('TLS plaintext record too large');
    }
    final out = Uint8List(5 + content.length);
    out[0] = contentType & 0xff;
    out[1] = (version >>> 8) & 0xff;
    out[2] = version & 0xff;
    out[3] = (content.length >>> 8) & 0xff;
    out[4] = content.length & 0xff;
    out.setRange(5, out.length, content);
    return out;
  }

  Uint8List _nonce(int sequenceNumber) {
    final nonce = Uint8List.fromList(iv);
    for (var i = 0; i < 8; i++) {
      nonce[11 - i] ^= (sequenceNumber >>> (8 * i)) & 0xff;
    }
    return nonce;
  }

  Uint8List _sealBytes(int seq, List<int> aad, List<int> plaintext) {
    if (cipherSuite == QuicCipherSuite.aes128GcmSha256) {
      return aes128GcmSeal(
        key: key,
        nonce: _nonce(seq),
        aad: aad,
        plaintext: plaintext,
      );
    }
    return chacha20Poly1305Seal(
      key: key,
      nonce: _nonce(seq),
      aad: aad,
      plaintext: plaintext,
    );
  }

  Uint8List _openBytes(int seq, List<int> aad, List<int> ciphertext) {
    try {
      if (cipherSuite == QuicCipherSuite.aes128GcmSha256) {
        return aes128GcmOpen(
          key: key,
          nonce: _nonce(seq),
          aad: aad,
          ciphertextAndTag: ciphertext,
        );
      }
      return chacha20Poly1305Open(
        key: key,
        nonce: _nonce(seq),
        aad: aad,
        ciphertextAndTag: ciphertext,
      );
    } on QuicCryptoException catch (e) {
      throw Tls13DecryptException('TLS record authentication failed: ${e.message}');
    }
  }

  /// Protects [content] as a TLS 1.3 application_data record carrying inner
  /// content type [innerContentType] (default 23 for application data).
  Uint8List seal(
    List<int> content, {
    int innerContentType = Tls13Constants.recordApplicationData,
  }) {
    if (content.length + 1 > Tls13Constants.maxPlaintextRecordLength + 1) {
      throw const Tls13Exception('TLS record plaintext too large');
    }
    final inner = Uint8List(content.length + 1);
    inner.setRange(0, content.length, content);
    inner[content.length] = innerContentType & 0xff;
    final ciphertextLength = inner.length + 16;
    final header = Uint8List(5);
    header[0] = Tls13Constants.recordApplicationData;
    header[1] = 0x03;
    header[2] = 0x03;
    header[3] = (ciphertextLength >>> 8) & 0xff;
    header[4] = ciphertextLength & 0xff;
    final seq = _sequenceNumber++;
    final ciphertext = _sealBytes(seq, header, inner);
    return _concatBytes(<List<int>>[header, ciphertext]);
  }

  /// Decrypts one complete protected TLS 1.3 record (header+body).
  Tls13OpenedRecord open(List<int> recordBytes) {
    if (recordBytes.length < 5) {
      throw const Tls13DecryptException('TLS record too short');
    }
    final type = recordBytes[0];
    if (type != Tls13Constants.recordApplicationData) {
      throw Tls13DecryptException(
          'Unexpected TLS record outer content type $type');
    }
    final version = (recordBytes[1] << 8) | recordBytes[2];
    if (version != Tls13Constants.legacyVersion) {
      throw Tls13DecryptException(
          'Invalid TLS 1.3 record legacy_version 0x${version.toRadixString(16)}');
    }
    final length = (recordBytes[3] << 8) | recordBytes[4];
    if (length < 17 ||
        length > Tls13Constants.maxCiphertextRecordLength ||
        recordBytes.length != 5 + length) {
      throw const Tls13DecryptException('Invalid TLS record length');
    }
    final header = Uint8List.fromList(recordBytes.sublist(0, 5));
    final ciphertext = recordBytes.sublist(5);
    final seq = _sequenceNumber++;
    final plaintext = _openBytes(seq, header, ciphertext);
    var end = plaintext.length;
    while (end > 0 && plaintext[end - 1] == 0) {
      end--;
    }
    if (end == 0) {
      throw const Tls13DecryptException(
          'TLS inner plaintext contains no content type');
    }
    final innerType = plaintext[end - 1];
    final content = Uint8List.fromList(plaintext.sublist(0, end - 1));
    return Tls13OpenedRecord(contentType: innerType, content: content);
  }
}

// ---------------------------------------------------------------------------
// Byte reader/writer for TLS structures
// ---------------------------------------------------------------------------

class _TlsWriter {
  final BytesBuilder _builder = BytesBuilder(copy: false);

  int get length => _builder.length;

  void u8(int v) => _builder.addByte(v & 0xff);

  void u16(int v) {
    _builder.add(<int>[(v >>> 8) & 0xff, v & 0xff]);
  }

  void u24(int v) {
    _builder.add(<int>[(v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff]);
  }

  void u32(int v) {
    _builder.add(<int>[
      (v >>> 24) & 0xff,
      (v >>> 16) & 0xff,
      (v >>> 8) & 0xff,
      v & 0xff,
    ]);
  }

  void bytes(List<int> b) => _builder.add(b);

  void vector8(List<int> b) {
    if (b.length > 0xff) {
      throw const Tls13HandshakeException('TLS vector8 too long');
    }
    u8(b.length);
    bytes(b);
  }

  void vector16(List<int> b) {
    if (b.length > 0xffff) {
      throw const Tls13HandshakeException('TLS vector16 too long');
    }
    u16(b.length);
    bytes(b);
  }

  void vector24(List<int> b) {
    if (b.length > 0xffffff) {
      throw const Tls13HandshakeException('TLS vector24 too long');
    }
    u24(b.length);
    bytes(b);
  }

  Uint8List toBytes() => _builder.toBytes();
}

class _TlsReader {
  final Uint8List bytes;
  int offset = 0;

  _TlsReader(List<int> data)
      : bytes = data is Uint8List ? data : Uint8List.fromList(data);

  bool get isDone => offset >= bytes.length;
  int get remaining => bytes.length - offset;

  void _need(int n) {
    if (n < 0 || offset + n > bytes.length) {
      throw const Tls13HandshakeException('Truncated TLS handshake message');
    }
  }

  int u8() {
    _need(1);
    return bytes[offset++];
  }

  int u16() {
    _need(2);
    final v = (bytes[offset] << 8) | bytes[offset + 1];
    offset += 2;
    return v;
  }

  int u24() {
    _need(3);
    final v = (bytes[offset] << 16) |
        (bytes[offset + 1] << 8) |
        bytes[offset + 2];
    offset += 3;
    return v;
  }

  int u32() {
    _need(4);
    final v = (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
    offset += 4;
    return v;
  }

  Uint8List bytesN(int n) {
    _need(n);
    final out = Uint8List.fromList(bytes.sublist(offset, offset + n));
    offset += n;
    return out;
  }

  Uint8List vector8() => bytesN(u8());
  Uint8List vector16() => bytesN(u16());
  Uint8List vector24() => bytesN(u24());

  void expectDone() {
    if (!isDone) {
      throw Tls13HandshakeException(
          'Unexpected ${remaining} trailing bytes in TLS message');
    }
  }
}

Uint8List encodeTls13HandshakeMessage(int type, List<int> body) {
  if (body.length > Tls13Constants.maxHandshakeMessageLength) {
    throw const Tls13HandshakeException('TLS handshake message too large');
  }
  final out = Uint8List(4 + body.length);
  out[0] = type & 0xff;
  out[1] = (body.length >>> 16) & 0xff;
  out[2] = (body.length >>> 8) & 0xff;
  out[3] = body.length & 0xff;
  out.setRange(4, out.length, body);
  return out;
}

// ---------------------------------------------------------------------------
// QUIC transport parameters (RFC 9000 Section 18)
// ---------------------------------------------------------------------------

class QuicTransportParameterId {
  const QuicTransportParameterId._();
  static const int originalDestinationConnectionId = 0x00;
  static const int maxIdleTimeout = 0x01;
  static const int statelessResetToken = 0x02;
  static const int maxUdpPayloadSize = 0x03;
  static const int initialMaxData = 0x04;
  static const int initialMaxStreamDataBidiLocal = 0x05;
  static const int initialMaxStreamDataBidiRemote = 0x06;
  static const int initialMaxStreamDataUni = 0x07;
  static const int initialMaxStreamsBidi = 0x08;
  static const int initialMaxStreamsUni = 0x09;
  static const int ackDelayExponent = 0x0a;
  static const int maxAckDelay = 0x0b;
  static const int disableActiveMigration = 0x0c;
  static const int preferredAddress = 0x0d;
  static const int activeConnectionIdLimit = 0x0e;
  static const int initialSourceConnectionId = 0x0f;
  static const int retrySourceConnectionId = 0x10;
}

/// Parsed/encoded QUIC transport parameters carried in TLS extension 0x0039.
class QuicTransportParameters {
  final Uint8List? originalDestinationConnectionId;
  final int? maxIdleTimeoutMs;
  final Uint8List? statelessResetToken;
  final int maxUdpPayloadSize;
  final int initialMaxData;
  final int initialMaxStreamDataBidiLocal;
  final int initialMaxStreamDataBidiRemote;
  final int initialMaxStreamDataUni;
  final int initialMaxStreamsBidi;
  final int initialMaxStreamsUni;
  final int ackDelayExponent;
  final int maxAckDelayMs;
  final bool disableActiveMigration;
  final int? activeConnectionIdLimit;
  final Uint8List? initialSourceConnectionId;
  final Uint8List? retrySourceConnectionId;
  final Uint8List? preferredAddress;

  QuicTransportParameters({
    this.originalDestinationConnectionId,
    this.maxIdleTimeoutMs,
    this.statelessResetToken,
    this.maxUdpPayloadSize = 1200,
    this.initialMaxData = 1024 * 1024,
    this.initialMaxStreamDataBidiLocal = 256 * 1024,
    this.initialMaxStreamDataBidiRemote = 256 * 1024,
    this.initialMaxStreamDataUni = 256 * 1024,
    this.initialMaxStreamsBidi = 100,
    this.initialMaxStreamsUni = 100,
    this.ackDelayExponent = 3,
    this.maxAckDelayMs = 25,
    this.disableActiveMigration = false,
    this.activeConnectionIdLimit = 2,
    this.initialSourceConnectionId,
    this.retrySourceConnectionId,
    this.preferredAddress,
  });

  /// Builds the transport parameters sent by a QUIC client in its
  /// ClientHello `quic_transport_parameters` extension.
  factory QuicTransportParameters.client({
    required List<int> initialSourceConnectionId,
    int maxIdleTimeoutMs = 30000,
    int maxUdpPayloadSize = 1350,
    int initialMaxData = 1024 * 1024,
    int initialMaxStreamDataBidiLocal = 256 * 1024,
    int initialMaxStreamDataBidiRemote = 256 * 1024,
    int initialMaxStreamDataUni = 256 * 1024,
    int initialMaxStreamsBidi = 100,
    int initialMaxStreamsUni = 100,
    bool disableActiveMigration = true,
  }) =>
      QuicTransportParameters(
        maxIdleTimeoutMs: maxIdleTimeoutMs,
        maxUdpPayloadSize: maxUdpPayloadSize,
        initialMaxData: initialMaxData,
        initialMaxStreamDataBidiLocal: initialMaxStreamDataBidiLocal,
        initialMaxStreamDataBidiRemote: initialMaxStreamDataBidiRemote,
        initialMaxStreamDataUni: initialMaxStreamDataUni,
        initialMaxStreamsBidi: initialMaxStreamsBidi,
        initialMaxStreamsUni: initialMaxStreamsUni,
        disableActiveMigration: disableActiveMigration,
        activeConnectionIdLimit: 2,
        initialSourceConnectionId: Uint8List.fromList(initialSourceConnectionId),
      );

  Uint8List encode() {
    final out = _TlsWriter();
    void param(int id, List<int> value) {
      out.bytes(QuicVarInt.encode(id));
      out.bytes(QuicVarInt.encode(value.length));
      out.bytes(value);
    }

    void intParam(int id, int value) => param(id, QuicVarInt.encode(value));

    if (originalDestinationConnectionId != null) {
      param(QuicTransportParameterId.originalDestinationConnectionId,
          originalDestinationConnectionId!);
    }
    if (maxIdleTimeoutMs != null) {
      intParam(QuicTransportParameterId.maxIdleTimeout, maxIdleTimeoutMs!);
    }
    if (statelessResetToken != null) {
      if (statelessResetToken!.length != 16) {
        throw const Tls13HandshakeException(
            'QUIC stateless_reset_token must be 16 bytes');
      }
      param(QuicTransportParameterId.statelessResetToken,
          statelessResetToken!);
    }
    intParam(QuicTransportParameterId.maxUdpPayloadSize, maxUdpPayloadSize);
    intParam(QuicTransportParameterId.initialMaxData, initialMaxData);
    intParam(QuicTransportParameterId.initialMaxStreamDataBidiLocal,
        initialMaxStreamDataBidiLocal);
    intParam(QuicTransportParameterId.initialMaxStreamDataBidiRemote,
        initialMaxStreamDataBidiRemote);
    intParam(QuicTransportParameterId.initialMaxStreamDataUni,
        initialMaxStreamDataUni);
    intParam(QuicTransportParameterId.initialMaxStreamsBidi,
        initialMaxStreamsBidi);
    intParam(QuicTransportParameterId.initialMaxStreamsUni,
        initialMaxStreamsUni);
    intParam(QuicTransportParameterId.ackDelayExponent, ackDelayExponent);
    intParam(QuicTransportParameterId.maxAckDelay, maxAckDelayMs);
    if (disableActiveMigration) {
      param(QuicTransportParameterId.disableActiveMigration, const <int>[]);
    }
    if (activeConnectionIdLimit != null) {
      intParam(QuicTransportParameterId.activeConnectionIdLimit,
          activeConnectionIdLimit!);
    }
    if (initialSourceConnectionId != null) {
      param(QuicTransportParameterId.initialSourceConnectionId,
          initialSourceConnectionId!);
    }
    if (retrySourceConnectionId != null) {
      param(QuicTransportParameterId.retrySourceConnectionId,
          retrySourceConnectionId!);
    }
    if (preferredAddress != null) {
      param(QuicTransportParameterId.preferredAddress, preferredAddress!);
    }
    return out.toBytes();
  }

  static int _readIntParam(Uint8List value, String name) {
    if (value.isEmpty) {
      throw Tls13HandshakeException(
          'QUIC transport parameter $name has empty varint value');
    }
    try {
      final reader = QuicByteReader(value, requireMinimalVarInts: true);
      final result = reader.readVarInt();
      if (!reader.isDone) {
        throw Tls13HandshakeException(
            'QUIC transport parameter $name has trailing bytes');
      }
      return result;
    } on QuicProtocolException catch (e) {
      throw Tls13HandshakeException(
          'QUIC transport parameter $name invalid: ${e.message}');
    }
  }

  /// Parses a `quic_transport_parameters` extension body and applies basic
  /// RFC 9000 Section 18/7.4 validation.
  factory QuicTransportParameters.parse(
    List<int> raw, {
    bool fromServer = false,
    List<int>? expectedOriginalDestinationConnectionId,
  }) {
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    final reader = QuicByteReader(bytes);
    final seen = <int>{};
    Uint8List? odcid;
    int? maxIdle;
    Uint8List? token;
    int? maxUdp;
    int? maxData;
    int? bidiLocal;
    int? bidiRemote;
    int? uniData;
    int? bidiStreams;
    int? uniStreams;
    int? ackExp;
    int? maxAck;
    var disableMigration = false;
    int? activeCidLimit;
    Uint8List? iscid;
    Uint8List? rscid;
    Uint8List? preferred;

    try {
      while (!reader.isDone) {
        final id = reader.readVarInt();
        if (!seen.add(id)) {
          throw Tls13HandshakeException(
              'Duplicate QUIC transport parameter 0x${id.toRadixString(16)}');
        }
        final length = reader.readVarInt();
        final value = reader.readBytes(length);
        switch (id) {
          case QuicTransportParameterId.originalDestinationConnectionId:
            odcid = value;
          case QuicTransportParameterId.maxIdleTimeout:
            maxIdle = _readIntParam(value, 'max_idle_timeout');
          case QuicTransportParameterId.statelessResetToken:
            if (value.length != 16) {
              throw const Tls13HandshakeException(
                  'QUIC stateless_reset_token must be 16 bytes');
            }
            token = value;
          case QuicTransportParameterId.maxUdpPayloadSize:
            maxUdp = _readIntParam(value, 'max_udp_payload_size');
          case QuicTransportParameterId.initialMaxData:
            maxData = _readIntParam(value, 'initial_max_data');
          case QuicTransportParameterId.initialMaxStreamDataBidiLocal:
            bidiLocal = _readIntParam(value, 'initial_max_stream_data_bidi_local');
          case QuicTransportParameterId.initialMaxStreamDataBidiRemote:
            bidiRemote =
                _readIntParam(value, 'initial_max_stream_data_bidi_remote');
          case QuicTransportParameterId.initialMaxStreamDataUni:
            uniData = _readIntParam(value, 'initial_max_stream_data_uni');
          case QuicTransportParameterId.initialMaxStreamsBidi:
            bidiStreams = _readIntParam(value, 'initial_max_streams_bidi');
          case QuicTransportParameterId.initialMaxStreamsUni:
            uniStreams = _readIntParam(value, 'initial_max_streams_uni');
          case QuicTransportParameterId.ackDelayExponent:
            ackExp = _readIntParam(value, 'ack_delay_exponent');
          case QuicTransportParameterId.maxAckDelay:
            maxAck = _readIntParam(value, 'max_ack_delay');
          case QuicTransportParameterId.disableActiveMigration:
            if (value.isNotEmpty) {
              throw const Tls13HandshakeException(
                  'QUIC disable_active_migration must be empty');
            }
            disableMigration = true;
          case QuicTransportParameterId.preferredAddress:
            preferred = value;
          case QuicTransportParameterId.activeConnectionIdLimit:
            activeCidLimit =
                _readIntParam(value, 'active_connection_id_limit');
          case QuicTransportParameterId.initialSourceConnectionId:
            iscid = value;
          case QuicTransportParameterId.retrySourceConnectionId:
            rscid = value;
          default:
            // Unknown transport parameters are ignored for forward
            // compatibility (RFC 9000 Section 18.1).
            break;
        }
      }
    } on QuicProtocolException catch (e) {
      throw Tls13HandshakeException(
          'Malformed QUIC transport parameters: ${e.message}');
    }

    if (fromServer) {
      if (odcid == null || odcid.isEmpty) {
        throw const Tls13HandshakeException(
            'Server transport parameters missing original_destination_connection_id');
      }
      if (iscid == null || iscid.isEmpty) {
        throw const Tls13HandshakeException(
            'Server transport parameters missing initial_source_connection_id');
      }
      if (expectedOriginalDestinationConnectionId != null &&
          !constantTimeEquals(odcid, expectedOriginalDestinationConnectionId)) {
        throw const Tls13HandshakeException(
            'Server original_destination_connection_id does not match client DCID');
      }
    } else {
      if (odcid != null ||
          token != null ||
          preferred != null ||
          rscid != null) {
        throw const Tls13HandshakeException(
            'Client transport parameters contain server-only parameters');
      }
      if (iscid == null || iscid.isEmpty) {
        throw const Tls13HandshakeException(
            'Client transport parameters missing initial_source_connection_id');
      }
    }

    if (maxUdp != null && maxUdp < 1200) {
      throw const Tls13HandshakeException(
          'max_udp_payload_size must be at least 1200');
    }
    if (ackExp != null && ackExp > 20) {
      throw const Tls13HandshakeException('ack_delay_exponent exceeds 20');
    }
    if (maxAck != null && maxAck >= (1 << 14)) {
      throw const Tls13HandshakeException('max_ack_delay must be < 2^14 ms');
    }
    if (activeCidLimit != null && activeCidLimit < 2) {
      throw const Tls13HandshakeException(
          'active_connection_id_limit must be at least 2');
    }

    return QuicTransportParameters(
      originalDestinationConnectionId: odcid,
      maxIdleTimeoutMs: maxIdle,
      statelessResetToken: token,
      maxUdpPayloadSize: maxUdp ?? 1200,
      initialMaxData: maxData ?? 0,
      initialMaxStreamDataBidiLocal: bidiLocal ?? 0,
      initialMaxStreamDataBidiRemote: bidiRemote ?? 0,
      initialMaxStreamDataUni: uniData ?? 0,
      initialMaxStreamsBidi: bidiStreams ?? 0,
      initialMaxStreamsUni: uniStreams ?? 0,
      ackDelayExponent: ackExp ?? 3,
      maxAckDelayMs: maxAck ?? 25,
      disableActiveMigration: disableMigration,
      activeConnectionIdLimit: activeCidLimit,
      initialSourceConnectionId: iscid,
      retrySourceConnectionId: rscid,
      preferredAddress: preferred,
    );
  }
}

// ---------------------------------------------------------------------------
// TLS 1.3 handshake message codecs
// ---------------------------------------------------------------------------

const List<int> kTls13DefaultSignatureAlgorithms = <int>[
  Tls13Constants.signatureEcdsaSecp256r1Sha256,
  Tls13Constants.signatureRsaPssRsaeSha256,
  Tls13Constants.signatureEd25519,
  Tls13Constants.signatureRsaPkcs1Sha256,
];

Map<int, Uint8List> _parseExtensionMap(_TlsReader reader) {
  final list = reader.vector16();
  final extReader = _TlsReader(list);
  final out = <int, Uint8List>{};
  while (!extReader.isDone) {
    final type = extReader.u16();
    final data = extReader.vector16();
    if (out.containsKey(type)) {
      throw Tls13HandshakeException(
          'Duplicate TLS extension 0x${type.toRadixString(16)}');
    }
    out[type] = data;
  }
  return out;
}

/// ClientHello message (RFC 8446 Section 4.1.2).
class Tls13ClientHello {
  final int legacyVersion;
  final Uint8List random;
  final Uint8List legacySessionId;
  final List<int> cipherSuites;
  final List<int> compressionMethods;
  final List<int> supportedVersions;
  final List<int> supportedGroups;
  final List<int> signatureAlgorithms;
  final String serverName;
  final List<String> alpnProtocols;
  final int? keyShareGroup;
  final Uint8List? keySharePublicKey;
  final Uint8List? transportParametersBytes;
  final QuicTransportParameters? transportParameters;
  final List<int> extensionTypes;

  Tls13ClientHello({
    this.legacyVersion = Tls13Constants.legacyVersion,
    required List<int> random,
    List<int> legacySessionId = const <int>[],
    required List<int> cipherSuites,
    List<int> compressionMethods = const <int>[0],
    List<int> supportedVersions = const <int>[Tls13Constants.tls13Version],
    List<int> supportedGroups = const <int>[Tls13Constants.groupX25519],
    List<int> signatureAlgorithms = kTls13DefaultSignatureAlgorithms,
    required this.serverName,
    required List<String> alpnProtocols,
    required int keyShareGroup,
    required List<int> keySharePublicKey,
    this.transportParameters,
    Uint8List? transportParametersBytes,
    List<int>? extensionTypes,
  })  : random = Uint8List.fromList(random),
        legacySessionId = Uint8List.fromList(legacySessionId),
        cipherSuites = List<int>.unmodifiable(cipherSuites),
        compressionMethods = List<int>.unmodifiable(compressionMethods),
        supportedVersions = List<int>.unmodifiable(supportedVersions),
        supportedGroups = List<int>.unmodifiable(supportedGroups),
        signatureAlgorithms = List<int>.unmodifiable(signatureAlgorithms),
        alpnProtocols = List<String>.unmodifiable(alpnProtocols),
        keyShareGroup = keyShareGroup,
        keySharePublicKey = Uint8List.fromList(keySharePublicKey),
        transportParametersBytes = transportParametersBytes == null
            ? transportParameters?.encode()
            : Uint8List.fromList(transportParametersBytes),
        extensionTypes = List<int>.unmodifiable(extensionTypes ?? const <int>[]) {
    if (random.length != 32) {
      throw ArgumentError.value(random.length, 'random', 'Must be 32 bytes');
    }
    if (legacySessionId.length > 32) {
      throw ArgumentError.value(
          legacySessionId.length, 'legacySessionId', 'Must be <= 32 bytes');
    }
    if (cipherSuites.isEmpty || cipherSuites.length.isOdd) {
      throw ArgumentError('cipherSuites must be a non-empty even-length list');
    }
    if (signatureAlgorithms.isEmpty || signatureAlgorithms.length.isOdd) {
      throw ArgumentError(
          'signatureAlgorithms must be a non-empty even-length list');
    }
    if (keySharePublicKey.length != 32) {
      throw ArgumentError(
          'X25519 key_share must be 32 bytes (got ${keySharePublicKey.length})');
    }
    if (alpnProtocols.isEmpty) {
      throw ArgumentError('ClientHello must offer at least one ALPN protocol');
    }
  }

  static bool _isIpLiteral(String host) {
    if (host.contains(':')) return true;
    return RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);
  }

  Uint8List encodeBody() {
    final extensionsWriter = _TlsWriter();
    final types = <int>[];

    void addExtension(int type, List<int> data) {
      extensionsWriter.u16(type);
      extensionsWriter.vector16(data);
      types.add(type);
    }

    if (serverName.isNotEmpty && !_isIpLiteral(serverName)) {
      final hostBytes = utf8.encode(serverName);
      if (hostBytes.length > 255) {
        throw const Tls13HandshakeException('SNI host name too long');
      }
      final entry = _TlsWriter()
        ..u8(0) // host_name
        ..vector16(hostBytes);
      final data = _TlsWriter()..vector16(entry.toBytes());
      addExtension(Tls13Constants.extensionServerName, data.toBytes());
    }

    final versions = _TlsWriter();
    final versionBytes = <int>[];
    for (final v in supportedVersions) {
      versionBytes.add((v >>> 8) & 0xff);
      versionBytes.add(v & 0xff);
    }
    versions.vector8(versionBytes);
    addExtension(Tls13Constants.extensionSupportedVersions, versions.toBytes());

    final groups = _TlsWriter();
    final groupBytes = <int>[];
    for (final g in supportedGroups) {
      groupBytes.add((g >>> 8) & 0xff);
      groupBytes.add(g & 0xff);
    }
    groups.vector16(groupBytes);
    addExtension(Tls13Constants.extensionSupportedGroups, groups.toBytes());

    final sigs = _TlsWriter();
    final sigBytes = <int>[];
    for (final s in signatureAlgorithms) {
      sigBytes.add((s >>> 8) & 0xff);
      sigBytes.add(s & 0xff);
    }
    sigs.vector16(sigBytes);
    addExtension(Tls13Constants.extensionSignatureAlgorithms, sigs.toBytes());

    final keyShare = _TlsWriter();
    final share = _TlsWriter()
      ..u16(keyShareGroup ?? Tls13Constants.groupX25519)
      ..vector16(keySharePublicKey!);
    keyShare.vector16(share.toBytes());
    addExtension(Tls13Constants.extensionKeyShare, keyShare.toBytes());

    final alpn = _TlsWriter();
    final protocols = _TlsWriter();
    for (final protocol in alpnProtocols) {
      final bytes = utf8.encode(protocol);
      if (bytes.isEmpty || bytes.length > 255) {
        throw const Tls13HandshakeException('Invalid ALPN protocol length');
      }
      protocols.vector8(bytes);
    }
    alpn.vector16(protocols.toBytes());
    addExtension(Tls13Constants.extensionAlpn, alpn.toBytes());

    if (transportParametersBytes != null) {
      addExtension(Tls13Constants.extensionQuicTransportParameters,
          transportParametersBytes!);
    }

    final w = _TlsWriter();
    w.u16(legacyVersion);
    w.bytes(random);
    w.vector8(legacySessionId);
    final suites = _TlsWriter();
    for (final s in cipherSuites) {
      suites.u16(s);
    }
    w.vector16(suites.toBytes());
    w.vector8(compressionMethods);
    w.vector16(extensionsWriter.toBytes());
    _parsedExtensionTypes = types;
    return w.toBytes();
  }

  List<int>? _parsedExtensionTypes;

  /// The extension ids present in this ClientHello (in wire order).
  List<int> get wireExtensionTypes =>
      _parsedExtensionTypes ??
      (extensionTypes.isNotEmpty ? extensionTypes : _computeExtensionTypes());

  List<int> _computeExtensionTypes() {
    final types = <int>[];
    if (serverName.isNotEmpty && !_isIpLiteral(serverName)) {
      types.add(Tls13Constants.extensionServerName);
    }
    types.add(Tls13Constants.extensionSupportedVersions);
    types.add(Tls13Constants.extensionSupportedGroups);
    types.add(Tls13Constants.extensionSignatureAlgorithms);
    types.add(Tls13Constants.extensionKeyShare);
    types.add(Tls13Constants.extensionAlpn);
    if (transportParametersBytes != null) {
      types.add(Tls13Constants.extensionQuicTransportParameters);
    }
    return types;
  }

  Uint8List encodeHandshakeMessage() =>
      encodeTls13HandshakeMessage(Tls13Constants.handshakeClientHello, encodeBody());

  static Tls13ClientHello parseHandshakeMessage(List<int> message) {
    final outer = _TlsReader(message);
    final type = outer.u8();
    if (type != Tls13Constants.handshakeClientHello) {
      throw Tls13HandshakeException(
          'Expected ClientHello handshake type 1, got $type');
    }
    final body = outer.vector24();
    outer.expectDone();
    return parseBody(body);
  }

  static Tls13ClientHello parseBody(List<int> body) {
    final reader = _TlsReader(body);
    final legacyVersion = reader.u16();
    final random = reader.bytesN(32);
    final sessionId = reader.vector8();
    final suitesBytes = reader.vector16();
    final suitesReader = _TlsReader(suitesBytes);
    final suites = <int>[];
    while (!suitesReader.isDone) {
      suites.add(suitesReader.u16());
    }
    final compression = reader.vector8();
    final extensions = _parseExtensionMap(reader);
    reader.expectDone();

    var serverName = '';
    List<int> supportedVersions = <int>[];
    List<int> supportedGroups = <int>[];
    List<int> signatureAlgorithms = <int>[];
    var keyShareGroup = Tls13Constants.groupX25519;
    Uint8List? keyShareKey;
    final alpnProtocols = <String>[];
    Uint8List? tpBytes;
    QuicTransportParameters? tp;

    for (final entry in extensions.entries) {
      final extReader = _TlsReader(entry.value);
      switch (entry.key) {
        case Tls13Constants.extensionServerName:
          final list = extReader.vector16();
          extReader.expectDone();
          final lr = _TlsReader(list);
          var found = false;
          while (!lr.isDone) {
            final nameType = lr.u8();
            final name = lr.vector16();
            if (nameType == 0 && !found) {
              serverName = utf8.decode(name, allowMalformed: false);
              found = true;
            }
          }
          break;
        case Tls13Constants.extensionSupportedVersions:
          final list = extReader.vector8();
          extReader.expectDone();
          final vr = _TlsReader(list);
          while (!vr.isDone) {
            supportedVersions.add(vr.u16());
          }
          break;
        case Tls13Constants.extensionSupportedGroups:
          final list = extReader.vector16();
          extReader.expectDone();
          final gr = _TlsReader(list);
          while (!gr.isDone) {
            supportedGroups.add(gr.u16());
          }
          break;
        case Tls13Constants.extensionSignatureAlgorithms:
          final list = extReader.vector16();
          extReader.expectDone();
          final sr = _TlsReader(list);
          while (!sr.isDone) {
            signatureAlgorithms.add(sr.u16());
          }
          break;
        case Tls13Constants.extensionKeyShare:
          final shares = extReader.vector16();
          extReader.expectDone();
          final kr = _TlsReader(shares);
          if (!kr.isDone) {
            keyShareGroup = kr.u16();
            keyShareKey = kr.vector16();
          }
          while (!kr.isDone) {
            kr.u16();
            kr.vector16();
          }
          break;
        case Tls13Constants.extensionAlpn:
          final list = extReader.vector16();
          extReader.expectDone();
          final ar = _TlsReader(list);
          while (!ar.isDone) {
            final p = ar.vector8();
            alpnProtocols.add(utf8.decode(p, allowMalformed: true));
          }
          break;
        case Tls13Constants.extensionQuicTransportParameters:
          tpBytes = extReader.bytesN(extReader.remaining);
          tp = QuicTransportParameters.parse(tpBytes, fromServer: false);
          break;
        default:
          // Preserve/ignore unknown extensions.
          break;
      }
    }

    if (keyShareKey == null || keyShareKey.length != 32) {
      throw const Tls13HandshakeException(
          'ClientHello missing 32-byte X25519 key_share');
    }
    return Tls13ClientHello(
      legacyVersion: legacyVersion,
      random: random,
      legacySessionId: sessionId,
      cipherSuites: suites,
      compressionMethods: compression,
      supportedVersions: supportedVersions,
      supportedGroups: supportedGroups,
      signatureAlgorithms: signatureAlgorithms,
      serverName: serverName,
      alpnProtocols: alpnProtocols,
      keyShareGroup: keyShareGroup,
      keySharePublicKey: keyShareKey,
      transportParameters: tp,
      transportParametersBytes: tpBytes,
      extensionTypes: extensions.keys.toList(growable: false),
    );
  }
}

class Tls13ServerHello {
  final int legacyVersion;
  final Uint8List random;
  final Uint8List legacySessionId;
  final int cipherSuiteId;
  final int compressionMethod;
  final Map<int, Uint8List> extensions;

  Tls13ServerHello({
    required this.legacyVersion,
    required List<int> random,
    required List<int> legacySessionId,
    required this.cipherSuiteId,
    required this.compressionMethod,
    required Map<int, Uint8List> extensions,
  })  : random = Uint8List.fromList(random),
        legacySessionId = Uint8List.fromList(legacySessionId),
        extensions = Map<int, Uint8List>.unmodifiable(extensions);

  static Tls13ServerHello parseHandshakeMessage(List<int> message) {
    final outer = _TlsReader(message);
    final type = outer.u8();
    if (type != Tls13Constants.handshakeServerHello) {
      throw Tls13HandshakeException(
          'Expected ServerHello handshake type 2, got $type');
    }
    final body = outer.vector24();
    outer.expectDone();
    return parseBody(body);
  }

  static Tls13ServerHello parseBody(List<int> body) {
    final reader = _TlsReader(body);
    final legacyVersion = reader.u16();
    final random = reader.bytesN(32);
    final sessionId = reader.vector8();
    final cipherSuite = reader.u16();
    final compression = reader.u8();
    final extensions = _parseExtensionMap(reader);
    reader.expectDone();
    return Tls13ServerHello(
      legacyVersion: legacyVersion,
      random: random,
      legacySessionId: sessionId,
      cipherSuiteId: cipherSuite,
      compressionMethod: compression,
      extensions: extensions,
    );
  }
}

class Tls13EncryptedExtensions {
  final Map<int, Uint8List> extensions;

  Tls13EncryptedExtensions({required Map<int, Uint8List> extensions})
      : extensions = Map<int, Uint8List>.unmodifiable(extensions);

  static Tls13EncryptedExtensions parseHandshakeMessage(List<int> message) {
    final outer = _TlsReader(message);
    final type = outer.u8();
    if (type != Tls13Constants.handshakeEncryptedExtensions) {
      throw Tls13HandshakeException(
          'Expected EncryptedExtensions handshake type 8, got $type');
    }
    final body = outer.vector24();
    outer.expectDone();
    return parseBody(body);
  }

  static Tls13EncryptedExtensions parseBody(List<int> body) {
    final reader = _TlsReader(body);
    final extensions = _parseExtensionMap(reader);
    reader.expectDone();
    return Tls13EncryptedExtensions(extensions: extensions);
  }
}

class Tls13CertificateMessage {
  final Uint8List requestContext;
  final List<Uint8List> certificateList;
  final List<Uint8List> entryExtensions;

  Tls13CertificateMessage({
    required List<int> requestContext,
    required List<Uint8List> certificateList,
    required List<Uint8List> entryExtensions,
  })  : requestContext = Uint8List.fromList(requestContext),
        certificateList =
            List<Uint8List>.unmodifiable(certificateList.map(Uint8List.fromList)),
        entryExtensions =
            List<Uint8List>.unmodifiable(entryExtensions.map(Uint8List.fromList));

  static Tls13CertificateMessage parseHandshakeMessage(List<int> message) {
    final outer = _TlsReader(message);
    final type = outer.u8();
    if (type != Tls13Constants.handshakeCertificate) {
      throw Tls13HandshakeException(
          'Expected Certificate handshake type 11, got $type');
    }
    final body = outer.vector24();
    outer.expectDone();
    return parseBody(body);
  }

  static Tls13CertificateMessage parseBody(List<int> body) {
    final reader = _TlsReader(body);
    final requestContext = reader.vector8();
    if (requestContext.isNotEmpty) {
      throw const Tls13HandshakeException(
          'Server Certificate request_context must be empty');
    }
    final listBytes = reader.vector24();
    reader.expectDone();
    final lr = _TlsReader(listBytes);
    final certs = <Uint8List>[];
    final extensions = <Uint8List>[];
    var totalBytes = 0;
    while (!lr.isDone) {
      final cert = lr.vector24();
      if (cert.isEmpty) {
        throw const Tls13HandshakeException('Empty certificate entry');
      }
      totalBytes += cert.length;
      if (totalBytes > Tls13Constants.maxHandshakeMessageLength) {
        throw const Tls13HandshakeException('Certificate chain too large');
      }
      final ext = lr.vector16();
      certs.add(cert);
      extensions.add(ext);
      if (certs.length > 16) {
        throw const Tls13HandshakeException('Certificate chain too long');
      }
    }
    if (certs.isEmpty) {
      throw const Tls13HandshakeException(
          'Server sent an empty certificate chain');
    }
    return Tls13CertificateMessage(
      requestContext: requestContext,
      certificateList: certs,
      entryExtensions: extensions,
    );
  }
}

class Tls13CertificateVerifyMessage {
  final int signatureScheme;
  final Uint8List signature;

  Tls13CertificateVerifyMessage({
    required this.signatureScheme,
    required List<int> signature,
  }) : signature = Uint8List.fromList(signature);

  static Tls13CertificateVerifyMessage parseHandshakeMessage(
      List<int> message) {
    final outer = _TlsReader(message);
    final type = outer.u8();
    if (type != Tls13Constants.handshakeCertificateVerify) {
      throw Tls13HandshakeException(
          'Expected CertificateVerify handshake type 15, got $type');
    }
    final body = outer.vector24();
    outer.expectDone();
    return parseBody(body);
  }

  static Tls13CertificateVerifyMessage parseBody(List<int> body) {
    final reader = _TlsReader(body);
    final scheme = reader.u16();
    final signature = reader.vector16();
    reader.expectDone();
    if (signature.isEmpty || signature.length > 16 * 1024) {
      throw const Tls13HandshakeException(
          'Invalid CertificateVerify signature length');
    }
    return Tls13CertificateVerifyMessage(
      signatureScheme: scheme,
      signature: signature,
    );
  }
}

class Tls13FinishedMessage {
  final Uint8List verifyData;

  Tls13FinishedMessage({required List<int> verifyData})
      : verifyData = Uint8List.fromList(verifyData);

  static Tls13FinishedMessage parseHandshakeMessage(List<int> message) {
    final outer = _TlsReader(message);
    final type = outer.u8();
    if (type != Tls13Constants.handshakeFinished) {
      throw Tls13HandshakeException(
          'Expected Finished handshake type 20, got $type');
    }
    final body = outer.vector24();
    outer.expectDone();
    return parseBody(body);
  }

  static Tls13FinishedMessage parseBody(List<int> body) {
    if (body.length != Tls13KeySchedule.hashLength) {
      throw Tls13HandshakeException(
          'Finished verify_data must be ${Tls13KeySchedule.hashLength} bytes');
    }
    return Tls13FinishedMessage(verifyData: body);
  }
}

// ---------------------------------------------------------------------------
// Pluggable certificate chain / CertificateVerify verification
// ---------------------------------------------------------------------------

class Tls13CertificateInfo {
  final String serverName;
  final List<Uint8List> certificateChain;
  final List<Uint8List> entryExtensions;

  Tls13CertificateInfo({
    required this.serverName,
    required List<Uint8List> certificateChain,
    List<Uint8List> entryExtensions = const <Uint8List>[],
  })  : certificateChain =
            List<Uint8List>.unmodifiable(certificateChain.map(Uint8List.fromList)),
        entryExtensions =
            List<Uint8List>.unmodifiable(entryExtensions.map(Uint8List.fromList));

  Uint8List get leafCertificate => certificateChain.first;
}

class Tls13CertificateVerifyInfo {
  final String serverName;
  final int signatureScheme;
  final Uint8List signature;
  final Uint8List signedContent;
  final List<Uint8List> certificateChain;

  Tls13CertificateVerifyInfo({
    required this.serverName,
    required this.signatureScheme,
    required List<int> signature,
    required List<int> signedContent,
    required List<Uint8List> certificateChain,
  })  : signature = Uint8List.fromList(signature),
        signedContent = Uint8List.fromList(signedContent),
        certificateChain =
            List<Uint8List>.unmodifiable(certificateChain.map(Uint8List.fromList));
}

typedef Tls13CertificateValidator = Future<void> Function(
    Tls13CertificateInfo info);
typedef Tls13SignatureVerifier = Future<bool> Function(
    Tls13CertificateVerifyInfo info);

Future<void> _rejectCertificate(Tls13CertificateInfo info) async {
  throw const Tls13CertificateException(
      'No TLS certificate chain verifier configured; refusing unverified '
      'certificate (fail closed)');
}

Future<bool> _rejectSignature(Tls13CertificateVerifyInfo info) async {
  throw const Tls13CertificateException(
      'No TLS CertificateVerify signature verifier configured; refusing '
      'unverified CertificateVerify (fail closed)');
}

Future<void> tls13AcceptAnyCertificateForTests(
        Tls13CertificateInfo info) async {}

Future<bool> tls13AcceptAnySignatureForTests(
        Tls13CertificateVerifyInfo info) async =>
    true;

// ---------------------------------------------------------------------------
// TLS 1.3 client handshake state machine (QUIC mode and raw-message mode)
// ---------------------------------------------------------------------------

enum _Tls13HandshakeState {
  waitServerHello,
  waitEncryptedExtensions,
  waitCertificate,
  waitCertificateVerify,
  waitFinished,
  validating,
  complete,
  failed,
}

/// Pure-Dart TLS 1.3 client handshake.
///
/// In QUIC mode ([quicMode] true) handshake messages are exchanged as raw
/// TLS handshake messages in QUIC CRYPTO frames (no TLS record layer) and the
/// ClientHello carries the QUIC transport parameters extension. In record
/// mode the same message engine can be driven by a caller that encrypts /
/// decrypts TLS records with [Tls13RecordCipher] using the handshake
/// traffic secrets exposed by [handshakeTrafficSecrets].
class Tls13ClientHandshake {
  final String serverName;
  final List<String> alpnProtocols;
  final List<QuicCipherSuite> cipherSuites;
  final bool quicMode;
  final QuicTransportParameters? clientTransportParameters;
  final List<int>? expectedOriginalDestinationConnectionId;
  final Tls13CertificateValidator _certificateValidator;
  final Tls13SignatureVerifier _signatureVerifier;
  final bool insecureSkipVerification;
  final List<int> signatureAlgorithms;

  late final Uint8List clientPrivateKey;
  late final Uint8List clientPublicKey;
  late final Uint8List clientRandom;
  late final Uint8List legacySessionId;
  late final List<int> _offeredCipherSuiteIds;

  final Tls13TranscriptHash _transcript = Tls13TranscriptHash();
  final StreamController<Uint8List> _outbound =
      StreamController<Uint8List>();
  final Completer<Tls13HandshakeResult> _result =
      Completer<Tls13HandshakeResult>();
  final List<int> _inbound = <int>[];

  late final Uint8List _clientHelloMessage;
  Uint8List? _clientFinishedMessage;

  _Tls13HandshakeState _state = _Tls13HandshakeState.waitServerHello;
  bool _closed = false;

  QuicCipherSuite? _cipherSuite;
  int? _signatureScheme;
  Uint8List? _earlySecret;
  Uint8List? _handshakeSecret;
  Uint8List? _masterSecret;
  Uint8List? _clientHandshakeTrafficSecret;
  Uint8List? _serverHandshakeTrafficSecret;
  Uint8List? _clientApplicationTrafficSecret;
  Uint8List? _serverApplicationTrafficSecret;
  Uint8List? _serverFinishedKey;
  QuicTransportParameters? _peerTransportParameters;
  List<Uint8List> _peerCertificates = const <Uint8List>[];
  Tls13CertificateVerifyInfo? _certificateVerifyInfo;
  String? _selectedAlpn;

  Tls13ClientHandshake({
    required this.serverName,
    List<String> alpnProtocols = const <String>['h3'],
    List<QuicCipherSuite> cipherSuites = const <QuicCipherSuite>[
      QuicCipherSuite.aes128GcmSha256,
      QuicCipherSuite.chacha20Poly1305Sha256,
    ],
    this.quicMode = true,
    this.clientTransportParameters,
    List<int>? expectedOriginalDestinationConnectionId,
    Tls13CertificateValidator? certificateValidator,
    Tls13SignatureVerifier? signatureVerifier,
    this.insecureSkipVerification = false,
    List<int> signatureAlgorithms = kTls13DefaultSignatureAlgorithms,
    math.Random? random,
    List<int>? clientPrivateKey,
    List<int>? clientRandom,
    List<int>? legacySessionId,
  })  : alpnProtocols = List<String>.unmodifiable(alpnProtocols),
        cipherSuites = List<QuicCipherSuite>.unmodifiable(cipherSuites),
        expectedOriginalDestinationConnectionId =
            expectedOriginalDestinationConnectionId == null
                ? null
                : Uint8List.fromList(expectedOriginalDestinationConnectionId),
        _certificateValidator = certificateValidator ?? _rejectCertificate,
        _signatureVerifier = signatureVerifier ?? _rejectSignature,
        signatureAlgorithms =
            List<int>.unmodifiable(signatureAlgorithms) {
    if (this.serverName.trim().isEmpty) {
      throw ArgumentError('TLS serverName must not be empty');
    }
    if (this.alpnProtocols.isEmpty) {
      throw ArgumentError('TLS ALPN protocol list must not be empty');
    }
    if (this.cipherSuites.isEmpty) {
      throw ArgumentError('TLS cipher suite list must not be empty');
    }
    if (quicMode && this.clientTransportParameters == null) {
      throw ArgumentError(
          'QUIC mode requires clientTransportParameters in ClientHello');
    }
    if (this.signatureAlgorithms.isEmpty ||
        this.signatureAlgorithms.length.isOdd) {
      throw ArgumentError('signatureAlgorithms must be non-empty and even');
    }
    _offeredCipherSuiteIds = <int>[
      for (final suite in this.cipherSuites)
        Tls13Constants.cipherSuiteId(suite)!,
    ];
    if (clientPrivateKey != null) {
      if (clientPrivateKey.length != 32) {
        throw ArgumentError('X25519 private key must be 32 bytes');
      }
      this.clientPrivateKey = Uint8List.fromList(clientPrivateKey);
    } else {
      this.clientPrivateKey = generateX25519PrivateKey(random);
    }
    this.clientPublicKey = x25519PublicKey(this.clientPrivateKey);
    if (clientRandom != null) {
      if (clientRandom.length != 32) {
        throw ArgumentError('ClientHello random must be 32 bytes');
      }
      this.clientRandom = Uint8List.fromList(clientRandom);
    } else {
      final rng = random ?? math.Random.secure();
      final bytes = Uint8List(32);
      for (var i = 0; i < 32; i++) {
        bytes[i] = rng.nextInt(256);
      }
      this.clientRandom = bytes;
    }
    if (legacySessionId != null) {
      if (legacySessionId.length > 32) {
        throw ArgumentError('legacy_session_id must be <= 32 bytes');
      }
      this.legacySessionId = Uint8List.fromList(legacySessionId);
    } else if (quicMode) {
      this.legacySessionId = Uint8List(0);
    } else {
      final rng = random ?? math.Random.secure();
      final bytes = Uint8List(32);
      for (var i = 0; i < 32; i++) {
        bytes[i] = rng.nextInt(256);
      }
      this.legacySessionId = bytes;
    }

    final hello = Tls13ClientHello(
      random: this.clientRandom,
      legacySessionId: this.legacySessionId,
      cipherSuites: _offeredCipherSuiteIds,
      signatureAlgorithms: this.signatureAlgorithms,
      serverName: this.serverName,
      alpnProtocols: this.alpnProtocols,
      keyShareGroup: Tls13Constants.groupX25519,
      keySharePublicKey: this.clientPublicKey,
      transportParameters: quicMode ? this.clientTransportParameters : null,
    );
    _clientHelloMessage = hello.encodeHandshakeMessage();
    _transcript.update(_clientHelloMessage);
    _outbound.add(Uint8List.fromList(_clientHelloMessage));
  }

  Stream<Uint8List> get outbound => _outbound.stream;
  Future<Tls13HandshakeResult> get result => _result.future;
  Uint8List get clientHelloMessage => Uint8List.fromList(_clientHelloMessage);
  Uint8List? get clientFinishedMessage => _clientFinishedMessage == null
      ? null
      : Uint8List.fromList(_clientFinishedMessage!);
  QuicCipherSuite? get negotiatedCipherSuite => _cipherSuite;
  String? get selectedAlpnProtocol => _selectedAlpn;
  QuicTransportParameters? get peerTransportParameters =>
      _peerTransportParameters;
  List<Uint8List> get peerCertificates => _peerCertificates;
  int? get negotiatedSignatureScheme => _signatureScheme;

  /// Handshake traffic secrets exposed synchronously once ServerHello has
  /// been processed (used by QUIC Handshake packet protection).
  Tls13HandshakeSecrets? get handshakeTrafficSecrets {
    final suite = _cipherSuite;
    final clientSecret = _clientHandshakeTrafficSecret;
    final serverSecret = _serverHandshakeTrafficSecret;
    final handshakeSecret = _handshakeSecret;
    if (suite == null ||
        clientSecret == null ||
        serverSecret == null ||
        handshakeSecret == null) {
      return null;
    }
    return Tls13HandshakeSecrets(
      cipherSuite: suite,
      clientHandshakeTrafficSecret: clientSecret,
      serverHandshakeTrafficSecret: serverSecret,
      handshakeSecret: handshakeSecret,
      transcriptHash: _transcript.digest(),
    );
  }

  /// Feeds inbound handshake message bytes (raw TLS handshake messages, or
  /// decrypted TLS record contents in record mode).
  void addInbound(Uint8List data) {
    if (_closed || _state == _Tls13HandshakeState.failed) return;
    if (_state == _Tls13HandshakeState.validating ||
        _state == _Tls13HandshakeState.complete) {
      return;
    }
    if (data.isEmpty) return;
    _inbound.addAll(data);
    try {
      _processBufferedMessages();
    } catch (e, st) {
      _fail(e, st);
    }
  }

  void _processBufferedMessages() {
    while (true) {
      if (_state == _Tls13HandshakeState.validating ||
          _state == _Tls13HandshakeState.complete ||
          _state == _Tls13HandshakeState.failed) {
        return;
      }
      if (_inbound.length < 4) return;
      final type = _inbound[0];
      final length = (_inbound[1] << 16) | (_inbound[2] << 8) | _inbound[3];
      if (length > Tls13Constants.maxHandshakeMessageLength) {
        throw Tls13HandshakeException(
            'TLS handshake message length $length exceeds limit');
      }
      if (_inbound.length < 4 + length) return;
      final raw = Uint8List.fromList(_inbound.sublist(0, 4 + length));
      final body = Uint8List.fromList(_inbound.sublist(4, 4 + length));
      _inbound.removeRange(0, 4 + length);
      _handleMessage(type, body, raw);
    }
  }

  void _handleMessage(int type, Uint8List body, Uint8List raw) {
    switch (_state) {
      case _Tls13HandshakeState.waitServerHello:
        if (type != Tls13Constants.handshakeServerHello) {
          throw Tls13HandshakeException(
              'Expected ServerHello (2), got handshake type $type');
        }
        _onServerHello(body, raw);
        break;
      case _Tls13HandshakeState.waitEncryptedExtensions:
        if (type != Tls13Constants.handshakeEncryptedExtensions) {
          throw Tls13HandshakeException(
              'Expected EncryptedExtensions (8), got handshake type $type');
        }
        _onEncryptedExtensions(body, raw);
        break;
      case _Tls13HandshakeState.waitCertificate:
        if (type != Tls13Constants.handshakeCertificate) {
          throw Tls13HandshakeException(
              'Expected Certificate (11), got handshake type $type');
        }
        _onCertificate(body, raw);
        break;
      case _Tls13HandshakeState.waitCertificateVerify:
        if (type != Tls13Constants.handshakeCertificateVerify) {
          throw Tls13HandshakeException(
              'Expected CertificateVerify (15), got handshake type $type');
        }
        _onCertificateVerify(body, raw);
        break;
      case _Tls13HandshakeState.waitFinished:
        if (type != Tls13Constants.handshakeFinished) {
          throw Tls13HandshakeException(
              'Expected Finished (20), got handshake type $type');
        }
        _onFinished(body, raw);
        break;
      case _Tls13HandshakeState.validating:
      case _Tls13HandshakeState.complete:
      case _Tls13HandshakeState.failed:
        break;
    }
  }

  void _onServerHello(Uint8List body, Uint8List raw) {
    final hello = Tls13ServerHello.parseBody(body);
    if (hello.legacyVersion != Tls13Constants.legacyVersion) {
      throw Tls13HandshakeException(
          'ServerHello legacy_version 0x${hello.legacyVersion.toRadixString(16)}');
    }
    if (!constantTimeEquals(hello.legacySessionId, legacySessionId)) {
      throw const Tls13HandshakeException(
          'ServerHello legacy_session_id_echo mismatch');
    }
    final suite = Tls13Constants.cipherSuiteFromId(hello.cipherSuiteId);
    if (suite == null || !cipherSuites.contains(suite)) {
      throw Tls13HandshakeException(
          'ServerHello selected unoffered cipher suite 0x${hello.cipherSuiteId.toRadixString(16)}');
    }
    if (hello.compressionMethod != 0) {
      throw const Tls13HandshakeException(
          'ServerHello compression_method must be 0');
    }
    final versionExt = hello.extensions[Tls13Constants.extensionSupportedVersions];
    if (versionExt == null || versionExt.length != 2) {
      throw const Tls13HandshakeException(
          'ServerHello missing supported_versions extension');
    }
    final selectedVersion = (versionExt[0] << 8) | versionExt[1];
    if (selectedVersion != Tls13Constants.tls13Version) {
      throw Tls13HandshakeException(
          'Server negotiated unsupported version 0x${selectedVersion.toRadixString(16)}');
    }
    if (hello.extensions.containsKey(Tls13Constants.extensionPreSharedKey)) {
      throw const Tls13HandshakeException(
          'ServerHello selected a PSK that was not offered');
    }
    final keyShareExt = hello.extensions[Tls13Constants.extensionKeyShare];
    if (keyShareExt == null) {
      throw const Tls13HandshakeException(
          'ServerHello missing key_share extension');
    }
    final kr = _TlsReader(keyShareExt);
    final group = kr.u16();
    final serverKey = kr.vector16();
    kr.expectDone();
    if (group != Tls13Constants.groupX25519 || serverKey.length != 32) {
      throw const Tls13HandshakeException(
          'ServerHello key_share is not a 32-byte X25519 key');
    }

    _transcript.update(raw);
    _cipherSuite = suite;
    final shared = x25519(clientPrivateKey, serverKey);
    if (_isAllZero(shared)) {
      throw const Tls13HandshakeException(
          'X25519 key exchange produced an all-zero shared secret');
    }
    _earlySecret = Tls13KeySchedule.deriveEarlySecret();
    _handshakeSecret =
        Tls13KeySchedule.deriveHandshakeSecret(_earlySecret!, shared);
    final transcriptHash = _transcript.digest();
    _clientHandshakeTrafficSecret = Tls13KeySchedule.deriveTrafficSecret(
        _handshakeSecret!, 'c hs traffic', transcriptHash);
    _serverHandshakeTrafficSecret = Tls13KeySchedule.deriveTrafficSecret(
        _handshakeSecret!, 's hs traffic', transcriptHash);
    _state = _Tls13HandshakeState.waitEncryptedExtensions;
  }

  void _onEncryptedExtensions(Uint8List body, Uint8List raw) {
    final ee = Tls13EncryptedExtensions.parseBody(body);
    if (ee.extensions.containsKey(Tls13Constants.extensionEarlyData)) {
      throw const Tls13HandshakeException(
          'Server sent early_data extension that was not offered');
    }
    final alpnExt = ee.extensions[Tls13Constants.extensionAlpn];
    if (alpnExt == null) {
      throw const Tls13HandshakeException(
          'EncryptedExtensions missing ALPN extension');
    }
    final ar = _TlsReader(alpnExt);
    final list = ar.vector16();
    ar.expectDone();
    final lr = _TlsReader(list);
    final protocolBytes = lr.vector8();
    lr.expectDone();
    final selected = utf8.decode(protocolBytes, allowMalformed: true);
    if (!alpnProtocols.contains(selected)) {
      throw Tls13HandshakeException(
          'Server selected unoffered ALPN protocol "$selected"');
    }
    _selectedAlpn = selected;

    if (quicMode) {
      final tpExt =
          ee.extensions[Tls13Constants.extensionQuicTransportParameters];
      if (tpExt == null) {
        throw const Tls13HandshakeException(
            'EncryptedExtensions missing quic_transport_parameters');
      }
      _peerTransportParameters = QuicTransportParameters.parse(
        tpExt,
        fromServer: true,
        expectedOriginalDestinationConnectionId:
            expectedOriginalDestinationConnectionId,
      );
    } else if (ee.extensions
        .containsKey(Tls13Constants.extensionQuicTransportParameters)) {
      throw const Tls13HandshakeException(
          'Unexpected quic_transport_parameters extension in non-QUIC mode');
    }
    _transcript.update(raw);
    _state = _Tls13HandshakeState.waitCertificate;
  }

  void _onCertificate(Uint8List body, Uint8List raw) {
    final cert = Tls13CertificateMessage.parseBody(body);
    _peerCertificates = cert.certificateList;
    _transcript.update(raw);
    _state = _Tls13HandshakeState.waitCertificateVerify;
  }

  void _onCertificateVerify(Uint8List body, Uint8List raw) {
    final cv = Tls13CertificateVerifyMessage.parseBody(body);
    if (!signatureAlgorithms.contains(cv.signatureScheme)) {
      throw Tls13HandshakeException(
          'Server CertificateVerify used unoffered signature scheme '
          '0x${cv.signatureScheme.toRadixString(16)}');
    }
    const context = 'TLS 1.3, server CertificateVerify';
    final contextBytes = utf8.encode(context);
    final transcriptHash = _transcript.digest();
    final signedContent = Uint8List(64 + contextBytes.length + 1 + 32);
    signedContent.fillRange(0, 64, 0x20);
    signedContent.setRange(64, 64 + contextBytes.length, contextBytes);
    signedContent[64 + contextBytes.length] = 0;
    signedContent.setRange(
        64 + contextBytes.length + 1, signedContent.length, transcriptHash);
    _signatureScheme = cv.signatureScheme;
    _certificateVerifyInfo = Tls13CertificateVerifyInfo(
      serverName: serverName,
      signatureScheme: cv.signatureScheme,
      signature: cv.signature,
      signedContent: signedContent,
      certificateChain: _peerCertificates,
    );
    _transcript.update(raw);
    _state = _Tls13HandshakeState.waitFinished;
  }

  void _onFinished(Uint8List body, Uint8List raw) {
    final finished = Tls13FinishedMessage.parseBody(body);
    final serverSecret = _serverHandshakeTrafficSecret!;
    _serverFinishedKey = Tls13KeySchedule.deriveFinishedKey(serverSecret);
    final expected = Tls13KeySchedule.computeFinishedVerifyData(
      _serverFinishedKey!,
      _transcript.digest(),
    );
    if (!constantTimeEquals(finished.verifyData, expected)) {
      throw const Tls13HandshakeException(
          'Server Finished verify_data MAC verification failed');
    }
    _transcript.update(raw);

    _masterSecret = Tls13KeySchedule.deriveMasterSecret(_handshakeSecret!);
    final transcriptAfterServerFinished = _transcript.digest();
    _clientApplicationTrafficSecret = Tls13KeySchedule.deriveTrafficSecret(
        _masterSecret!, 'c ap traffic', transcriptAfterServerFinished);
    _serverApplicationTrafficSecret = Tls13KeySchedule.deriveTrafficSecret(
        _masterSecret!, 's ap traffic', transcriptAfterServerFinished);

    final clientFinishedKey = Tls13KeySchedule.deriveFinishedKey(
        _clientHandshakeTrafficSecret!);
    final clientVerifyData = Tls13KeySchedule.computeFinishedVerifyData(
      clientFinishedKey,
      _transcript.digest(),
    );
    _clientFinishedMessage = encodeTls13HandshakeMessage(
        Tls13Constants.handshakeFinished, clientVerifyData);
    _transcript.update(_clientFinishedMessage!);

    _state = _Tls13HandshakeState.validating;
    unawaited(_validateAndComplete());
  }

  Future<void> _validateAndComplete() async {
    try {
      if (!insecureSkipVerification) {
        if (_peerCertificates.isEmpty) {
          throw const Tls13CertificateException(
              'Server sent no certificate chain');
        }
        await _certificateValidator(Tls13CertificateInfo(
          serverName: serverName,
          certificateChain: _peerCertificates,
        ));
        final cvInfo = _certificateVerifyInfo;
        if (cvInfo == null) {
          throw const Tls13CertificateException(
              'Server did not send CertificateVerify');
        }
        final ok = await _signatureVerifier(cvInfo);
        if (!ok) {
          throw const Tls13CertificateException(
              'CertificateVerify signature verification failed');
        }
      }
      if (_state != _Tls13HandshakeState.validating) return;
      final result = Tls13HandshakeResult(
        alpnProtocol: _selectedAlpn!,
        cipherSuite: _cipherSuite!,
        clientHandshakeTrafficSecret: _clientHandshakeTrafficSecret!,
        serverHandshakeTrafficSecret: _serverHandshakeTrafficSecret!,
        clientApplicationTrafficSecret: _clientApplicationTrafficSecret!,
        serverApplicationTrafficSecret: _serverApplicationTrafficSecret!,
        masterSecret: _masterSecret!,
        peerTransportParameters: _peerTransportParameters,
        peerCertificates: _peerCertificates,
        negotiatedSignatureScheme: _signatureScheme,
      );
      _state = _Tls13HandshakeState.complete;
      _outbound.add(Uint8List.fromList(_clientFinishedMessage!));
      if (!_outbound.isClosed) await _outbound.close();
      if (!_result.isCompleted) _result.complete(result);
    } catch (e, st) {
      _fail(e, st);
    }
  }

  void _fail(Object error, StackTrace stackTrace) {
    if (_state == _Tls13HandshakeState.failed) return;
    _state = _Tls13HandshakeState.failed;
    if (!_outbound.isClosed) {
      unawaited(_outbound.close());
    }
    if (!_result.isCompleted) {
      _result.completeError(error, stackTrace);
    }
  }

  /// Closes the handshake and fails the pending result if not complete.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_state != _Tls13HandshakeState.complete &&
        _state != _Tls13HandshakeState.failed) {
      _fail(const Tls13Exception('TLS handshake closed before completion'),
          StackTrace.current);
    }
    if (!_outbound.isClosed) {
      try {
        await _outbound.close();
      } catch (_) {}
    }
  }
}

// ---------------------------------------------------------------------------
// QuicHandshakeProvider implementation
// ---------------------------------------------------------------------------

/// Handshake provider that runs the pure-Dart TLS 1.3 client handshake.
///
/// By default certificate-chain and CertificateVerify verification use the
/// built-in pure-Dart [SystemCertificateVerifier] (system CA bundle, SAN
/// hostname, validity, chain building, RSA/ECDSA/Ed25519 signatures). Callers
/// can inject explicit callbacks or a [certificateVerifier], or pass
/// `enableBuiltInVerification: false` to fail closed without the built-in
/// verifier. [Tls13QuicHandshakeProvider.insecure] is an explicit test/local
/// escape hatch. Finished MAC and transcript checks are always enforced.
class Tls13QuicHandshakeProvider implements QuicHandshakeProvider {
  final TlsCertificateVerifier? certificateVerifier;
  final Tls13CertificateValidator certificateValidator;
  final Tls13SignatureVerifier signatureVerifier;
  final bool insecureSkipVerification;
  final List<QuicCipherSuite> cipherSuites;
  final List<int> signatureAlgorithms;
  final math.Random? random;
  final int maxIdleTimeoutMs;
  final int maxUdpPayloadSize;
  final int initialMaxData;
  final int initialMaxStreamDataBidiLocal;
  final int initialMaxStreamDataBidiRemote;
  final int initialMaxStreamDataUni;
  final int initialMaxStreamsBidi;
  final int initialMaxStreamsUni;

  Tls13QuicHandshakeProvider({
    TlsCertificateVerifier? certificateVerifier,
    Tls13CertificateValidator? certificateValidator,
    Tls13SignatureVerifier? signatureVerifier,
    bool enableBuiltInVerification = true,
    List<QuicCipherSuite> cipherSuites = const <QuicCipherSuite>[
      QuicCipherSuite.aes128GcmSha256,
      QuicCipherSuite.chacha20Poly1305Sha256,
    ],
    List<int> signatureAlgorithms = kTls13DefaultSignatureAlgorithms,
    this.random,
    this.maxIdleTimeoutMs = 30000,
    this.maxUdpPayloadSize = 1350,
    this.initialMaxData = 1024 * 1024,
    this.initialMaxStreamDataBidiLocal = 256 * 1024,
    this.initialMaxStreamDataBidiRemote = 256 * 1024,
    this.initialMaxStreamDataUni = 256 * 1024,
    this.initialMaxStreamsBidi = 100,
    this.initialMaxStreamsUni = 100,
  })  : certificateVerifier = enableBuiltInVerification
            ? (certificateVerifier ?? SystemCertificateVerifier.defaultInstance)
            : certificateVerifier,
        certificateValidator = certificateValidator ??
            (enableBuiltInVerification
                ? (certificateVerifier ??
                        SystemCertificateVerifier.defaultInstance)
                    .validateCertificate
                : _rejectCertificate),
        signatureVerifier = signatureVerifier ??
            (enableBuiltInVerification
                ? (certificateVerifier ??
                        SystemCertificateVerifier.defaultInstance)
                    .verifyCertificateVerify
                : _rejectSignature),
        insecureSkipVerification = false,
        cipherSuites = List<QuicCipherSuite>.unmodifiable(cipherSuites),
        signatureAlgorithms = List<int>.unmodifiable(signatureAlgorithms) {
    if (this.cipherSuites.isEmpty) {
      throw ArgumentError('TLS 1.3 provider needs at least one cipher suite');
    }
  }

  /// Explicit opt-in for tests/local loopback: skips certificate chain and
  /// CertificateVerify signature verification. Never use for live browsing.
  Tls13QuicHandshakeProvider.insecure({
    List<QuicCipherSuite> cipherSuites = const <QuicCipherSuite>[
      QuicCipherSuite.aes128GcmSha256,
      QuicCipherSuite.chacha20Poly1305Sha256,
    ],
    List<int> signatureAlgorithms = kTls13DefaultSignatureAlgorithms,
    this.random,
    this.maxIdleTimeoutMs = 30000,
    this.maxUdpPayloadSize = 1350,
    this.initialMaxData = 1024 * 1024,
    this.initialMaxStreamDataBidiLocal = 256 * 1024,
    this.initialMaxStreamDataBidiRemote = 256 * 1024,
    this.initialMaxStreamDataUni = 256 * 1024,
    this.initialMaxStreamsBidi = 100,
    this.initialMaxStreamsUni = 100,
  })  : certificateVerifier = null,
        certificateValidator = tls13AcceptAnyCertificateForTests,
        signatureVerifier = tls13AcceptAnySignatureForTests,
        insecureSkipVerification = true,
        cipherSuites = List<QuicCipherSuite>.unmodifiable(cipherSuites),
        signatureAlgorithms = List<int>.unmodifiable(signatureAlgorithms) {
    if (this.cipherSuites.isEmpty) {
      throw ArgumentError('TLS 1.3 provider needs at least one cipher suite');
    }
  }

  @override
  Future<QuicHandshakeSession> start(QuicHandshakeContext context) async {
    return Tls13QuicHandshakeSession(this, context);
  }
}

/// QUIC handshake session backed by [Tls13ClientHandshake].
class Tls13QuicHandshakeSession implements QuicHandshakeSession {
  final Tls13QuicHandshakeProvider provider;
  final QuicHandshakeContext context;
  final Tls13ClientHandshake _handshake;
  final StreamController<Uint8List> _outbound =
      StreamController<Uint8List>();
  final Completer<QuicHandshakeResult> _result =
      Completer<QuicHandshakeResult>();
  StreamSubscription<Uint8List>? _outboundSubscription;
  bool _closed = false;

  Tls13QuicHandshakeSession(this.provider, this.context)
      : _handshake = Tls13ClientHandshake(
          serverName: context.serverName,
          alpnProtocols: context.alpnProtocols,
          cipherSuites: provider.cipherSuites,
          quicMode: true,
          clientTransportParameters: QuicTransportParameters.client(
            initialSourceConnectionId: context.localConnectionId,
            maxIdleTimeoutMs: provider.maxIdleTimeoutMs,
            maxUdpPayloadSize: provider.maxUdpPayloadSize,
            initialMaxData: provider.initialMaxData,
            initialMaxStreamDataBidiLocal:
                provider.initialMaxStreamDataBidiLocal,
            initialMaxStreamDataBidiRemote:
                provider.initialMaxStreamDataBidiRemote,
            initialMaxStreamDataUni: provider.initialMaxStreamDataUni,
            initialMaxStreamsBidi: provider.initialMaxStreamsBidi,
            initialMaxStreamsUni: provider.initialMaxStreamsUni,
          ),
          expectedOriginalDestinationConnectionId:
              context.destinationConnectionId,
          certificateValidator: provider.certificateValidator,
          signatureVerifier: provider.signatureVerifier,
          insecureSkipVerification: provider.insecureSkipVerification,
          signatureAlgorithms: provider.signatureAlgorithms,
          random: provider.random,
        ) {
    _outboundSubscription = _handshake.outbound.listen(
      (data) {
        if (!_outbound.isClosed) _outbound.add(data);
      },
      onDone: () {
        if (!_outbound.isClosed) {
          unawaited(_outbound.close());
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        _completeError(error, stackTrace);
      },
    );
    _handshake.result.then(
      (result) {
        if (_result.isCompleted) return;
        final peer = result.peerTransportParameters;
        _result.complete(QuicHandshakeResult(
          alpnProtocol: result.alpnProtocol,
          trafficSecrets: QuicTrafficSecrets(
            clientApplicationSecret: result.clientApplicationTrafficSecret,
            serverApplicationSecret: result.serverApplicationTrafficSecret,
            cipherSuite: result.cipherSuite,
          ),
          peerMaxData: peer?.initialMaxData ?? 1024 * 1024,
          peerMaxStreamData: peer?.initialMaxStreamDataBidiRemote ??
              peer?.initialMaxStreamDataBidiLocal ??
              256 * 1024,
          peerMaxStreamsBidi: peer?.initialMaxStreamsBidi ?? 100,
          peerMaxStreamsUni: peer?.initialMaxStreamsUni ?? 100,
        ));
      },
      onError: (Object error, StackTrace stackTrace) {
        _completeError(error, stackTrace);
      },
    );
  }

  void _completeError(Object error, StackTrace stackTrace) {
    if (!_result.isCompleted) {
      _result.completeError(error, stackTrace);
    }
  }

  QuicTransportParameters? get peerTransportParameters =>
      _handshake.peerTransportParameters;
  List<Uint8List> get peerCertificates => _handshake.peerCertificates;
  Tls13ClientHandshake get handshake => _handshake;

  @override
  Stream<Uint8List> get outbound => _outbound.stream;

  @override
  void addInbound(Uint8List data) {
    if (_closed) return;
    _handshake.addInbound(data);
  }

  @override
  QuicHandshakeTrafficKeys? get handshakeTrafficKeys {
    final secrets = _handshake.handshakeTrafficSecrets;
    if (secrets == null) return null;
    return QuicHandshakeTrafficKeys(
      clientHandshakeSecret: secrets.clientHandshakeTrafficSecret,
      serverHandshakeSecret: secrets.serverHandshakeTrafficSecret,
      cipherSuite: secrets.cipherSuite,
    );
  }

  @override
  Future<QuicHandshakeResult> get result => _result.future;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_result.isCompleted) {
      _completeError(const Tls13Exception('TLS handshake session closed'),
          StackTrace.current);
    }
    await _outboundSubscription?.cancel();
    _outboundSubscription = null;
    await _handshake.close();
    if (!_outbound.isClosed) {
      try {
        await _outbound.close();
      } catch (_) {}
    }
  }
}

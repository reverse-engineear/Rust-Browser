// DTLS 1.2 handshake engine, record protection and session wiring.
//
// Implements the RFC 6347 / RFC 5246 handshake with:
//   - HelloVerifyRequest stateless cookie exchange
//   - ECDHE over P-256 (secp256r1), ECDSA P-256 SHA-256 certificate
//     signatures, CertificateVerify (when the server requests a client cert)
//   - TLS 1.2 PRF-SHA256 master secret, key expansion, Finished and RFC 5705
//     exporter, plus RFC 7627 extended master secret when negotiated
//   - CBC record protection: AES-128-CBC + HMAC-SHA256/SHA1, explicit IV,
//     PKCS#7 padding, DTLS epoch/sequence MAC and per-epoch replay windows
//   - DTLS handshake fragmentation/reassembly (via `dtls_record.dart`),
//     retransmission timers for the last flight, duplicate detection and
//     overall handshake timeout
//   - `use_srtp` extension negotiation and SRTP keying export
//   - injectable in-memory datagram transport for `DtlsSession`
//
// Supported cipher suites: TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256 (0xc02b,
// preferred), TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA256 (0xc023) and
// TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA (0xc009). AES-256-GCM/SHA384 and
// ECDHE_RSA suites are recognized as constants but not negotiated/supported
// by this engine (see docs/webrtc.md).

import 'dart:async';
import 'dart:typed_data';

import 'dtls_crypto.dart';
import 'dtls_record.dart';
import 'webrtc_crypto.dart';

// ---------------------------------------------------------------------------
// Cipher suites
// ---------------------------------------------------------------------------

class DtlsCipherSuite {
  final int id;
  final String name;
  final int macKeyLength;
  final bool hmacSha256;
  final bool supported;
  final bool isGcm;
  final int encryptionKeyLength;

  const DtlsCipherSuite({
    required this.id,
    required this.name,
    required this.macKeyLength,
    required this.hmacSha256,
    required this.supported,
    this.isGcm = false,
    this.encryptionKeyLength = 16,
  });

  static const DtlsCipherSuite ecdheEcdsaAes128CbcSha256 = DtlsCipherSuite(
    id: 0xc023,
    name: 'TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA256',
    macKeyLength: 32,
    hmacSha256: true,
    supported: true,
  );
  static const DtlsCipherSuite ecdheEcdsaAes128CbcSha = DtlsCipherSuite(
    id: 0xc009,
    name: 'TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA',
    macKeyLength: 20,
    hmacSha256: false,
    supported: true,
  );
  static const DtlsCipherSuite ecdheRsaAes128CbcSha256 = DtlsCipherSuite(
    id: 0xc027,
    name: 'TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256',
    macKeyLength: 32,
    hmacSha256: true,
    supported: false,
  );
  static const DtlsCipherSuite ecdheRsaAes128CbcSha = DtlsCipherSuite(
    id: 0xc013,
    name: 'TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA',
    macKeyLength: 20,
    hmacSha256: false,
    supported: false,
  );
  static const DtlsCipherSuite ecdheEcdsaAes128GcmSha256 = DtlsCipherSuite(
    id: 0xc02b,
    name: 'TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256',
    macKeyLength: 0,
    hmacSha256: true,
    supported: true,
    isGcm: true,
    encryptionKeyLength: 16,
  );
  static const DtlsCipherSuite ecdheEcdsaAes256GcmSha384 = DtlsCipherSuite(
    id: 0xc02c,
    name: 'TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384',
    macKeyLength: 0,
    hmacSha256: false,
    supported: false,
    isGcm: true,
    encryptionKeyLength: 32,
  );
  static const DtlsCipherSuite ecdheRsaAes128GcmSha256 = DtlsCipherSuite(
    id: 0xc02f,
    name: 'TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256',
    macKeyLength: 0,
    hmacSha256: true,
    supported: false,
    isGcm: true,
    encryptionKeyLength: 16,
  );
  static const DtlsCipherSuite rsaAes128GcmSha256 = DtlsCipherSuite(
    id: 0x009c,
    name: 'TLS_RSA_WITH_AES_128_GCM_SHA256',
    macKeyLength: 0,
    hmacSha256: true,
    supported: false,
    isGcm: true,
    encryptionKeyLength: 16,
  );

  static const List<DtlsCipherSuite> all = <DtlsCipherSuite>[
    ecdheEcdsaAes128GcmSha256,
    ecdheEcdsaAes128CbcSha256,
    ecdheEcdsaAes128CbcSha,
    ecdheEcdsaAes256GcmSha384,
    ecdheRsaAes128CbcSha256,
    ecdheRsaAes128CbcSha,
    ecdheRsaAes128GcmSha256,
    rsaAes128GcmSha256,
  ];

  static DtlsCipherSuite? byId(int id) {
    for (final suite in all) {
      if (suite.id == id) return suite;
    }
    return null;
  }
}

/// Preferred order: ECDSA P-256 AES-128-GCM, then AES-128-CBC-SHA256 and
/// AES-128-CBC-SHA fallback for peers that do not offer GCM.
const List<int> defaultDtlsCipherSuites = <int>[0xc02b, 0xc023, 0xc009];
const int srtpProfileAesCm128HmacSha1_80 = 0x0001;
const int srtpProfileAeadAes128Gcm = 0x0007;
const int srtpProfileAeadAes256Gcm = 0x0008;
const List<int> defaultSrtpProfiles = <int>[
  srtpProfileAeadAes128Gcm,
  srtpProfileAeadAes256Gcm,
  srtpProfileAesCm128HmacSha1_80,
];

// ---------------------------------------------------------------------------
// Extension identifiers
// ---------------------------------------------------------------------------

abstract final class DtlsExtensionType {
  static const int supportedGroups = 0x000a;
  static const int ecPointFormats = 0x000b;
  static const int signatureAlgorithms = 0x000d;
  static const int useSrtp = 0x000e;
  static const int extendedMasterSecret = 0x0017;
  static const int renegotiationInfo = 0xff01;
}

const int signatureSchemeEcdsaP256Sha256 = 0x0403;
const int namedCurveSecp256r1 = 0x0017;

// ---------------------------------------------------------------------------
// Record protection (AES-128-CBC + HMAC-SHA256/SHA1, DTLS 1.2)
// ---------------------------------------------------------------------------

/// Stateless DTLS 1.2 record cipher for one direction/key set.
/// Supports AES-128/256-CBC + HMAC-SHA256/SHA1 and AES-128-GCM
/// (RFC 5288 explicit nonce + AEAD AAD).
class DtlsRecordCipher {
  final DtlsCipherSuite suite;
  final Uint8List macKey;
  final Uint8List encryptionKey;
  final Uint8List fixedIv;

  DtlsRecordCipher({
    required this.suite,
    required List<int> macKey,
    required List<int> encryptionKey,
    List<int> fixedIv = const <int>[],
  })  : macKey = Uint8List.fromList(macKey),
        encryptionKey = Uint8List.fromList(encryptionKey),
        fixedIv = Uint8List.fromList(fixedIv) {
    if (!suite.supported) {
      throw DtlsException('unsupported record cipher suite: ${suite.name}');
    }
    if (suite.isGcm) {
      if (this.macKey.isNotEmpty) {
        throw const DtlsException('GCM cipher suites do not use MAC keys');
      }
      if (this.encryptionKey.length != suite.encryptionKeyLength) {
        throw DtlsException(
          'encryption key must be ${suite.encryptionKeyLength} bytes for '
          '${suite.name}',
        );
      }
      if (this.fixedIv.length != 4) {
        throw const DtlsException(
          'DTLS GCM fixed IV must be 4 bytes',
        );
      }
      return;
    }
    if (suite.macKeyLength == 0) {
      throw DtlsException('unsupported record cipher suite: ${suite.name}');
    }
    if (this.macKey.length != suite.macKeyLength) {
      throw DtlsException(
        'MAC key must be ${suite.macKeyLength} bytes for ${suite.name}',
      );
    }
    if (this.encryptionKey.length != suite.encryptionKeyLength) {
      throw DtlsException(
        'AES key must be ${suite.encryptionKeyLength} bytes',
      );
    }
  }

  Uint8List _mac(List<int> data) =>
      suite.hmacSha256 ? hmacSha256(macKey, data) : hmacSha1(macKey, data);

  static Uint8List _sequenceBytes(int epoch, int sequenceNumber) {
    final out = Uint8List(8);
    writeU16(out, 0, epoch);
    writeU48(out, 2, sequenceNumber);
    return out;
  }

  Uint8List _computeMac({
    required int contentType,
    required int version,
    required int epoch,
    required int sequenceNumber,
    required List<int> plaintext,
  }) {
    final input = concatBytes(<List<int>>[
      _sequenceBytes(epoch, sequenceNumber),
      <int>[contentType & 0xff],
      be16(version),
      be16(plaintext.length),
      plaintext,
    ]);
    return _mac(input);
  }

  /// Encrypts [plaintext] into a TLSCiphertext fragment (explicit IV ||
  /// AES-CBC(plaintext || MAC || padding)).
  Uint8List encryptFragment({
    required int contentType,
    required int version,
    required int epoch,
    required int sequenceNumber,
    required List<int> plaintext,
    Uint8List? explicitIv,
  }) {
    if (epoch <= 0) {
      throw const DtlsException('encrypted records require epoch > 0');
    }
    if (plaintext.length > Dtls.maxPlaintextFragment) {
      throw const DtlsException('DTLS plaintext fragment too large');
    }
    if (suite.isGcm) {
      // DTLS 1.2 AES-GCM (RFC 5288): explicit_nonce(8) || ciphertext || tag.
      final explicitNonce = _sequenceBytes(epoch, sequenceNumber);
      final nonce = Uint8List(12);
      nonce.setRange(0, 4, fixedIv);
      nonce.setRange(4, 12, explicitNonce);
      final aad = concatBytes(<List<int>>[
        _sequenceBytes(epoch, sequenceNumber),
        <int>[contentType & 0xff],
        be16(version),
        be16(plaintext.length),
      ]);
      final cipherAndTag = aesGcmEncrypt(
        key: encryptionKey,
        nonce: nonce,
        aad: aad,
        plaintext: plaintext,
      );
      return concatBytes(<List<int>>[explicitNonce, cipherAndTag]);
    }
    final mac = _computeMac(
      contentType: contentType,
      version: version,
      epoch: epoch,
      sequenceNumber: sequenceNumber,
      plaintext: plaintext,
    );
    final innerLength = plaintext.length + mac.length;
    // At least one padding byte (PKCS#7, TLS 1.2 block padding).
    final padLength = (16 - ((innerLength + 1) % 16)) % 16;
    final padded = Uint8List(innerLength + 1 + padLength);
    padded.setRange(0, plaintext.length, plaintext);
    padded.setRange(plaintext.length, innerLength, mac);
    for (var i = innerLength; i < padded.length; i++) {
      padded[i] = padLength & 0xff;
    }
    final iv =
        explicitIv == null ? randomBytes(16) : Uint8List.fromList(explicitIv);
    if (iv.length != 16) {
      throw const DtlsException('explicit IV must be 16 bytes');
    }
    final ciphertext = aes128CbcEncrypt(encryptionKey, iv, padded);
    return concatBytes(<List<int>>[iv, ciphertext]);
  }

  /// Decrypts and authenticates a TLSCiphertext fragment, returning plaintext.
  Uint8List decryptFragment({
    required int contentType,
    required int version,
    required int epoch,
    required int sequenceNumber,
    required List<int> fragment,
  }) {
    if (epoch <= 0) {
      throw const DtlsException('encrypted records require epoch > 0');
    }
    if (suite.isGcm) {
      if (fragment.length < 8 + 16) {
        throw const DtlsException('malformed DTLS GCM ciphertext length');
      }
      final explicitNonce = fragment.sublist(0, 8);
      final cipherAndTag = fragment.sublist(8);
      final plaintextLength = cipherAndTag.length - 16;
      final nonce = Uint8List(12);
      nonce.setRange(0, 4, fixedIv);
      nonce.setRange(4, 12, explicitNonce);
      final aad = concatBytes(<List<int>>[
        _sequenceBytes(epoch, sequenceNumber),
        <int>[contentType & 0xff],
        be16(version),
        be16(plaintextLength),
      ]);
      try {
        return aesGcmDecrypt(
          key: encryptionKey,
          nonce: nonce,
          aad: aad,
          ciphertextAndTag: cipherAndTag,
        );
      } on WebRtcProtocolException catch (error) {
        throw DtlsException(
          'DTLS record authentication failed: ${error.message}',
        );
      }
    }
    if (fragment.length < 16 + 16 || (fragment.length - 16) % 16 != 0) {
      throw const DtlsException('malformed DTLS CBC ciphertext length');
    }
    final iv = Uint8List.fromList(fragment.sublist(0, 16));
    final ciphertext = fragment.sublist(16);
    final decrypted = aes128CbcDecrypt(encryptionKey, iv, ciphertext);
    final padLength = decrypted[decrypted.length - 1];
    if (padLength + 1 > decrypted.length) {
      throw const DtlsException('invalid DTLS CBC padding');
    }
    var badPadding = 0;
    for (var i = decrypted.length - 1;
        i >= decrypted.length - 1 - padLength;
        i--) {
      badPadding |= decrypted[i] ^ padLength;
    }
    if (badPadding != 0) {
      throw const DtlsException('invalid DTLS CBC padding');
    }
    final inner = decrypted.sublist(0, decrypted.length - 1 - padLength);
    if (inner.length < macKey.length) {
      throw const DtlsException('DTLS record shorter than MAC');
    }
    final plaintext = inner.sublist(0, inner.length - macKey.length);
    final receivedMac = inner.sublist(inner.length - macKey.length);
    final expectedMac = _computeMac(
      contentType: contentType,
      version: version,
      epoch: epoch,
      sequenceNumber: sequenceNumber,
      plaintext: plaintext,
    );
    if (!constantTimeEquals(receivedMac, expectedMac)) {
      throw const DtlsException('DTLS record MAC verification failed');
    }
    return plaintext;
  }
}

/// Sliding replay window used per DTLS epoch.
class DtlsRecordReplayWindow {
  final int windowSize;
  int _highest = -1;
  BigInt _mask = BigInt.zero;
  late final BigInt _windowMask = (BigInt.one << windowSize) - BigInt.one;

  DtlsRecordReplayWindow({this.windowSize = 64});

  int get highest => _highest;

  bool check(int sequenceNumber) {
    if (sequenceNumber < 0) return false;
    if (_highest < 0) return true;
    if (sequenceNumber > _highest) return true;
    final diff = _highest - sequenceNumber;
    if (diff >= windowSize) return false;
    return ((_mask >> diff) & BigInt.one) == BigInt.zero;
  }

  void accept(int sequenceNumber) {
    if (sequenceNumber < 0) return;
    if (_highest < 0) {
      _highest = sequenceNumber;
      _mask = BigInt.one;
      return;
    }
    if (sequenceNumber > _highest) {
      final shift = sequenceNumber - _highest;
      if (shift >= windowSize) {
        _mask = BigInt.one;
      } else {
        _mask = ((_mask << shift) | BigInt.one) & _windowMask;
      }
      _highest = sequenceNumber;
    } else {
      final diff = _highest - sequenceNumber;
      if (diff < windowSize) {
        _mask |= BigInt.one << diff;
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Handshake message codecs beyond the hello messages in dtls_record.dart
// ---------------------------------------------------------------------------

/// TLS/DTLS Certificate message (3-byte list length, each cert 3-byte length).
class DtlsCertificateMessage {
  final List<Uint8List> certificates;

  DtlsCertificateMessage(List<List<int>> certificates)
      : certificates = <Uint8List>[
          for (final c in certificates) Uint8List.fromList(c),
        ];

  factory DtlsCertificateMessage.fromDer(DtlsCertificate certificate) =>
      DtlsCertificateMessage(<List<int>>[certificate.der]);

  Uint8List encodeBody() {
    var total = 0;
    for (final c in certificates) {
      total += 3 + c.length;
    }
    final out = Uint8List(3 + total);
    writeU24(out, 0, total);
    var offset = 3;
    for (final c in certificates) {
      writeU24(out, offset, c.length);
      offset += 3;
      out.setRange(offset, offset + c.length, c);
      offset += c.length;
    }
    return out;
  }

  static DtlsCertificateMessage decodeBody(List<int> body) {
    if (body.length < 3) {
      throw const DtlsException('Certificate message too short');
    }
    final total = readU24(body, 0);
    if (3 + total != body.length) {
      throw const DtlsException('Certificate list length mismatch');
    }
    final certs = <Uint8List>[];
    var offset = 3;
    while (offset < body.length) {
      if (offset + 3 > body.length) {
        throw const DtlsException('truncated certificate length');
      }
      final len = readU24(body, offset);
      offset += 3;
      if (offset + len > body.length) {
        throw const DtlsException('truncated certificate DER');
      }
      certs.add(Uint8List.fromList(body.sublist(offset, offset + len)));
      offset += len;
    }
    return DtlsCertificateMessage(<List<int>>[for (final c in certs) c]);
  }
}

/// DTLS ServerKeyExchange for ECDHE (named_curve + signed params).
class DtlsServerKeyExchangeMessage {
  final int curveType;
  final int namedCurve;
  final Uint8List publicKey;
  final int signatureAlgorithm;
  final Uint8List signature;

  DtlsServerKeyExchangeMessage({
    this.curveType = 3,
    this.namedCurve = namedCurveSecp256r1,
    required List<int> publicKey,
    this.signatureAlgorithm = signatureSchemeEcdsaP256Sha256,
    required List<int> signature,
  })  : publicKey = Uint8List.fromList(publicKey),
        signature = Uint8List.fromList(signature);

  Uint8List encodeSignedParams() => concatBytes(<List<int>>[
        <int>[curveType & 0xff],
        be16(namedCurve),
        <int>[publicKey.length & 0xff],
        publicKey,
      ]);

  Uint8List encodeBody() {
    final params = encodeSignedParams();
    final out = Uint8List(
      params.length + 2 + 2 + signature.length,
    );
    var o = 0;
    out.setRange(o, o + params.length, params);
    o += params.length;
    writeU16(out, o, signatureAlgorithm);
    o += 2;
    writeU16(out, o, signature.length);
    o += 2;
    out.setRange(o, o + signature.length, signature);
    return out;
  }

  static DtlsServerKeyExchangeMessage decodeBody(List<int> body) {
    if (body.length < 1 + 2 + 1) {
      throw const DtlsException('ServerKeyExchange too short');
    }
    final curveType = body[0];
    final namedCurve = readU16(body, 1);
    final keyLen = body[3];
    var o = 4;
    if (o + keyLen + 4 > body.length) {
      throw const DtlsException('ServerKeyExchange truncated');
    }
    final publicKey = Uint8List.fromList(body.sublist(o, o + keyLen));
    o += keyLen;
    final sigAlg = readU16(body, o);
    o += 2;
    final sigLen = readU16(body, o);
    o += 2;
    if (o + sigLen != body.length) {
      throw const DtlsException('ServerKeyExchange signature length mismatch');
    }
    return DtlsServerKeyExchangeMessage(
      curveType: curveType,
      namedCurve: namedCurve,
      publicKey: publicKey,
      signatureAlgorithm: sigAlg,
      signature: body.sublist(o, o + sigLen),
    );
  }
}

class DtlsClientKeyExchangeMessage {
  final Uint8List publicKey;

  DtlsClientKeyExchangeMessage(List<int> publicKey)
      : publicKey = Uint8List.fromList(publicKey) {
    if (this.publicKey.isEmpty || this.publicKey.length > 255) {
      throw const DtlsException('ClientKeyExchange EC point length invalid');
    }
  }

  Uint8List encodeBody() => concatBytes(<List<int>>[
        <int>[publicKey.length],
        publicKey,
      ]);

  static DtlsClientKeyExchangeMessage decodeBody(List<int> body) {
    if (body.isEmpty) {
      throw const DtlsException('ClientKeyExchange too short');
    }
    final len = body[0];
    if (1 + len != body.length) {
      throw const DtlsException('ClientKeyExchange EC point truncated');
    }
    return DtlsClientKeyExchangeMessage(body.sublist(1));
  }
}

class DtlsCertificateRequestMessage {
  final List<int> certificateTypes;
  final List<int> signatureAlgorithms;
  final List<Uint8List> certificateAuthorities;

  DtlsCertificateRequestMessage({
    List<int> certificateTypes = const <int>[64],
    List<int> signatureAlgorithms = const <int>[signatureSchemeEcdsaP256Sha256],
    List<List<int>> certificateAuthorities = const <List<int>>[],
  })  : certificateTypes = List<int>.from(certificateTypes),
        signatureAlgorithms = List<int>.from(signatureAlgorithms),
        certificateAuthorities = <Uint8List>[
          for (final a in certificateAuthorities) Uint8List.fromList(a),
        ];

  Uint8List encodeBody() {
    final algBytes = Uint8List(signatureAlgorithms.length * 2);
    for (var i = 0; i < signatureAlgorithms.length; i++) {
      writeU16(algBytes, i * 2, signatureAlgorithms[i]);
    }
    var caTotal = 0;
    for (final ca in certificateAuthorities) {
      caTotal += 2 + ca.length;
    }
    final out = Uint8List(
      1 + certificateTypes.length + 2 + algBytes.length + 2 + caTotal,
    );
    var o = 0;
    out[o++] = certificateTypes.length;
    out.setRange(o, o + certificateTypes.length, certificateTypes);
    o += certificateTypes.length;
    writeU16(out, o, algBytes.length);
    o += 2;
    out.setRange(o, o + algBytes.length, algBytes);
    o += algBytes.length;
    writeU16(out, o, caTotal);
    o += 2;
    for (final ca in certificateAuthorities) {
      writeU16(out, o, ca.length);
      o += 2;
      out.setRange(o, o + ca.length, ca);
      o += ca.length;
    }
    return out;
  }

  static DtlsCertificateRequestMessage decodeBody(List<int> body) {
    if (body.length < 1) {
      throw const DtlsException('CertificateRequest truncated');
    }
    final typeLen = body[0];
    var o = 1;
    if (o + typeLen + 2 > body.length) {
      throw const DtlsException('CertificateRequest types truncated');
    }
    final types = body.sublist(o, o + typeLen);
    o += typeLen;
    final algLen = readU16(body, o);
    o += 2;
    if (algLen.isOdd || o + algLen + 2 > body.length) {
      throw const DtlsException('CertificateRequest algorithms invalid');
    }
    final algs = <int>[];
    for (var i = 0; i < algLen; i += 2) {
      algs.add(readU16(body, o + i));
    }
    o += algLen;
    final caLen = readU16(body, o);
    o += 2;
    if (o + caLen != body.length) {
      throw const DtlsException('CertificateRequest authorities truncated');
    }
    final cas = <List<int>>[];
    while (o < body.length) {
      if (o + 2 > body.length) {
        throw const DtlsException('CertificateRequest CA truncated');
      }
      final len = readU16(body, o);
      o += 2;
      if (o + len > body.length) {
        throw const DtlsException('CertificateRequest CA value truncated');
      }
      cas.add(body.sublist(o, o + len));
      o += len;
    }
    return DtlsCertificateRequestMessage(
      certificateTypes: types,
      signatureAlgorithms: algs,
      certificateAuthorities: cas,
    );
  }
}

class DtlsCertificateVerifyMessage {
  final int signatureAlgorithm;
  final Uint8List signature;

  DtlsCertificateVerifyMessage({
    this.signatureAlgorithm = signatureSchemeEcdsaP256Sha256,
    required List<int> signature,
  }) : signature = Uint8List.fromList(signature);

  Uint8List encodeBody() {
    final out = Uint8List(4 + signature.length);
    writeU16(out, 0, signatureAlgorithm);
    writeU16(out, 2, signature.length);
    out.setRange(4, out.length, signature);
    return out;
  }

  static DtlsCertificateVerifyMessage decodeBody(List<int> body) {
    if (body.length < 4) {
      throw const DtlsException('CertificateVerify too short');
    }
    final alg = readU16(body, 0);
    final len = readU16(body, 2);
    if (4 + len != body.length) {
      throw const DtlsException('CertificateVerify signature length mismatch');
    }
    return DtlsCertificateVerifyMessage(
      signatureAlgorithm: alg,
      signature: body.sublist(4),
    );
  }
}

// ---------------------------------------------------------------------------
// Configuration, stats and verifier wiring
// ---------------------------------------------------------------------------

class DtlsHandshakeConfig {
  final List<int> cipherSuites;
  final List<int> srtpProfiles;
  final bool requireCookie;
  final bool requireSrtp;
  final bool offerExtendedMasterSecret;
  final bool requestClientCertificate;
  final int maxHandshakeFragmentSize;
  final Duration flightRetransmitInterval;
  final int maxFlightRetransmits;
  final Duration overallTimeout;
  final List<int>? cookieSecret;
  final int cookieLength;
  final List<int> peerAddressBytes;

  const DtlsHandshakeConfig({
    this.cipherSuites = defaultDtlsCipherSuites,
    this.srtpProfiles = defaultSrtpProfiles,
    this.requireCookie = true,
    this.requireSrtp = true,
    this.offerExtendedMasterSecret = true,
    this.requestClientCertificate = false,
    this.maxHandshakeFragmentSize = 1200,
    this.flightRetransmitInterval = const Duration(milliseconds: 250),
    this.maxFlightRetransmits = 4,
    this.overallTimeout = const Duration(seconds: 30),
    this.cookieSecret,
    this.cookieLength = 16,
    this.peerAddressBytes = const <int>[],
  });
}

class DtlsHandshakeStats {
  DateTime? startedAt;
  DateTime? completedAt;
  int handshakeMessagesSent = 0;
  int handshakeMessagesReceived = 0;
  int recordsSent = 0;
  int recordsReceived = 0;
  int retransmissions = 0;
  int encryptedRecordsSent = 0;
  int encryptedRecordsReceived = 0;

  Duration? get duration {
    final start = startedAt;
    final end = completedAt;
    if (start == null || end == null) return null;
    return end.difference(start);
  }

  @override
  String toString() =>
      'DtlsHandshakeStats(msgs=$handshakeMessagesSent/$handshakeMessagesReceived '
      'records=$recordsSent/$recordsReceived encrypted=$encryptedRecordsSent/'
      '$encryptedRecordsReceived retransmissions=$retransmissions '
      'duration=$duration)';
}

class _FlightItem {
  final bool isChangeCipherSpec;
  final int msgType;
  final int messageSeq;
  final Uint8List body;
  final int epoch;

  _FlightItem.ccs()
      : isChangeCipherSpec = true,
        msgType = 0,
        messageSeq = 0,
        body = Uint8List(0),
        epoch = 0;

  _FlightItem.handshake({
    required this.msgType,
    required this.messageSeq,
    required List<int> body,
    this.epoch = 0,
  })  : isChangeCipherSpec = false,
        body = Uint8List.fromList(body);
}

// ---------------------------------------------------------------------------
// DTLS 1.2 handshake engine
// ---------------------------------------------------------------------------

/// Pure-Dart DTLS 1.2 handshake/media-security engine implementing
/// [DtlsHandshakeProvider].
class DtlsHandshakeEngine implements DtlsHandshakeProvider {
  @override
  final DtlsRole role;
  final DtlsCertificate? certificate;
  final DtlsCertificateVerifier verifier;
  final DtlsCertificateVerifier? clientCertificateVerifier;
  final DtlsHandshakeConfig config;

  final DtlsHandshakeStats stats = DtlsHandshakeStats();

  DtlsHandshakeState _state = DtlsHandshakeState.idle;

  final StreamController<DtlsRecord> _outbound =
      StreamController<DtlsRecord>.broadcast();
  final StreamController<Uint8List> _applicationData =
      StreamController<Uint8List>.broadcast();
  final Completer<void> _completed = Completer<void>();

  void Function(DtlsHandshakeState state)? onStateChange;
  void Function(Object error)? onError;
  void Function(DtlsPeerCertificate certificate)? onPeerCertificate;
  void Function(Uint8List data)? onApplicationData;

  final DtlsHandshakeReassembler _reassembler = DtlsHandshakeReassembler();
  final Map<int, DtlsHandshakeMessage> _completedMessages =
      <int, DtlsHandshakeMessage>{};
  final Map<int, DtlsRecordReplayWindow> _replay =
      <int, DtlsRecordReplayWindow>{
    0: DtlsRecordReplayWindow(),
    1: DtlsRecordReplayWindow(),
  };
  final Map<int, int> _writeSeq = <int, int>{0: 0, 1: 0};

  late BytesBuilder _transcript = BytesBuilder(copy: false);
  final Uint8List _cookieSecret;
  late Uint8List _clientRandom;
  Uint8List? _serverRandom;
  Uint8List _cookie = Uint8List(0);
  int _localMsgSeq = 0;
  int _peerExpectedSeq = 0;
  int _readEpoch = 0;
  int _retransmitCount = 0;
  Timer? _retransmitTimer;
  Timer? _overallTimer;
  List<_FlightItem> _lastFlight = <_FlightItem>[];

  bool _gotServerHello = false;
  bool _gotCertificate = false;
  bool _gotServerKeyExchange = false;
  bool _gotServerHelloDone = false;
  bool _serverFlightSent = false;
  bool _clientCertRequested = false;
  bool _gotClientCertificate = false;
  bool _gotClientKeyExchange = false;
  bool _gotCertificateVerify = false;
  bool _gotClientCcs = false;
  bool _gotServerCcs = false;
  bool _sentClientFlight = false;
  bool _sentServerFinalFlight = false;
  bool _extendedMasterSecret = false;

  DtlsCipherSuite? _selectedSuite;
  int? _negotiatedSrtpProfile;
  DtlsPeerCertificate? _peerCertificate;
  EcP256KeyPair? _localEcdhe;
  EcP256Point? _peerEcdhePublic;
  Uint8List? _masterSecret;
  DtlsRecordCipher? _writeCipherEpoch1;
  DtlsRecordCipher? _readCipherEpoch1;
  String? _lastError;

  DtlsHandshakeEngine({
    required this.role,
    this.certificate,
    this.verifier = const DtlsRejectAllCertificateVerifier(),
    this.clientCertificateVerifier,
    this.config = const DtlsHandshakeConfig(),
    this.onStateChange,
    this.onError,
  }) : _cookieSecret = Uint8List.fromList(
          config.cookieSecret ?? randomBytes(32),
        ) {
    _transcript = BytesBuilder(copy: false);
  }

  @override
  DtlsHandshakeState get state => _state;

  @override
  Stream<DtlsRecord> get outboundRecords => _outbound.stream;

  Stream<Uint8List> get applicationData => _applicationData.stream;

  /// Completes when the handshake finishes (connected, failed or closed).
  Future<void> get completed => _completed.future;

  bool get isConnected => _state == DtlsHandshakeState.connected;
  DtlsPeerCertificate? get peerCertificate => _peerCertificate;
  String? get peerFingerprint => _peerCertificate?.fingerprintSha256;
  DtlsCipherSuite? get selectedCipherSuite => _selectedSuite;
  int? get negotiatedSrtpProfile => _negotiatedSrtpProfile;
  bool get extendedMasterSecretNegotiated => _extendedMasterSecret;
  String? get lastError => _lastError;
  DateTime? get completedAt => stats.completedAt;

  void _setState(DtlsHandshakeState next) {
    if (_state == next) return;
    _state = next;
    onStateChange?.call(next);
  }

  void _appendTranscript(int msgType, int messageSeq, List<int> body) {
    final raw = Uint8List(12 + body.length);
    raw[0] = msgType & 0xff;
    writeU24(raw, 1, body.length);
    writeU16(raw, 4, messageSeq);
    writeU24(raw, 6, 0);
    writeU24(raw, 9, body.length);
    raw.setRange(12, raw.length, body);
    _transcript.add(raw);
  }

  Uint8List _transcriptHash() => sha256(_transcript.toBytes());

  _FlightItem _buildHandshakeItem(
    int msgType,
    List<int> body, {
    int epoch = 0,
    bool appendTranscript = true,
  }) {
    final seq = _localMsgSeq++;
    if (appendTranscript) _appendTranscript(msgType, seq, body);
    return _FlightItem.handshake(
      msgType: msgType,
      messageSeq: seq,
      body: body,
      epoch: epoch,
    );
  }

  @override
  Future<void> start() async {
    if (_state != DtlsHandshakeState.idle) return;
    if (role == DtlsRole.server && certificate == null) {
      final error = const DtlsException(
        'server DTLS engine requires a local certificate',
      );
      _fail(error);
      throw error;
    }
    stats.startedAt = DateTime.now();
    _setState(DtlsHandshakeState.negotiating);
    _overallTimer?.cancel();
    if (config.overallTimeout > Duration.zero) {
      _overallTimer = Timer(config.overallTimeout, () {
        if (_state == DtlsHandshakeState.negotiating) {
          _fail(const DtlsException('DTLS handshake overall timeout'));
        }
      });
    }
    if (role == DtlsRole.client) {
      _clientRandom = randomBytes(32);
      final hello = _buildClientHello(Uint8List(0));
      final item = _buildHandshakeItem(Dtls.clientHello, hello.encodeBody());
      _lastFlight = <_FlightItem>[item];
      _transmitFlight(_lastFlight);
      _scheduleRetransmit();
    }
  }

  DtlsClientHello _buildClientHello(Uint8List cookie) {
    final extensions = <DtlsExtension>[
      DtlsUseSrtpExtension(
        protectionProfiles: config.srtpProfiles,
        mki: const <int>[],
      ).toExtension(),
      if (config.offerExtendedMasterSecret)
        DtlsExtension(
          type: DtlsExtensionType.extendedMasterSecret,
          data: const <int>[],
        ),
      DtlsExtension(
        type: DtlsExtensionType.renegotiationInfo,
        data: const <int>[0],
      ),
      DtlsExtension(
        type: DtlsExtensionType.signatureAlgorithms,
        data: concatBytes(<List<int>>[
          be16(2),
          be16(signatureSchemeEcdsaP256Sha256),
        ]),
      ),
      DtlsExtension(
        type: DtlsExtensionType.supportedGroups,
        data: concatBytes(<List<int>>[
          be16(2),
          be16(namedCurveSecp256r1),
        ]),
      ),
      DtlsExtension(
        type: DtlsExtensionType.ecPointFormats,
        data: const <int>[1, 0],
      ),
    ];
    return DtlsClientHello(
      version: Dtls.version12,
      random: _clientRandom,
      cookie: cookie,
      cipherSuites: config.cipherSuites,
      compressionMethods: const <int>[0],
      extensions: extensions,
    );
  }

  // -------------------------------------------------------------------------
  // Outbound record/flight transmission
  // -------------------------------------------------------------------------

  void _writeRecord({
    required int contentType,
    required int epoch,
    required Uint8List fragment,
  }) {
    final seq = _writeSeq[epoch] ?? 0;
    _writeSeq[epoch] = seq + 1;
    DtlsRecord record;
    if (epoch == 0) {
      record = DtlsRecord(
        contentType: contentType,
        version: Dtls.version12,
        epoch: 0,
        sequenceNumber: seq,
        fragment: fragment,
      );
    } else {
      final cipher = _writeCipherEpoch1;
      if (cipher == null) {
        throw const DtlsException(
          'attempted to send encrypted record before keys installed',
        );
      }
      final encrypted = cipher.encryptFragment(
        contentType: contentType,
        version: Dtls.version12,
        epoch: epoch,
        sequenceNumber: seq,
        plaintext: fragment,
      );
      record = DtlsRecord(
        contentType: contentType,
        version: Dtls.version12,
        epoch: epoch,
        sequenceNumber: seq,
        fragment: encrypted,
      );
      stats.encryptedRecordsSent++;
    }
    stats.recordsSent++;
    if (!_outbound.isClosed) _outbound.add(record);
  }

  void _transmitFlightItem(_FlightItem item) {
    if (item.isChangeCipherSpec) {
      _writeRecord(
        contentType: Dtls.changeCipherSpec,
        epoch: 0,
        fragment: Uint8List.fromList(<int>[1]),
      );
      return;
    }
    final message = DtlsHandshakeMessage(
      msgType: item.msgType,
      messageSeq: item.messageSeq,
      body: item.body,
    );
    final fragments = message.fragment(config.maxHandshakeFragmentSize);
    for (final fragment in fragments) {
      _writeRecord(
        contentType: Dtls.handshake,
        epoch: item.epoch,
        fragment: fragment.encode(),
      );
    }
  }

  void _transmitFlight(List<_FlightItem> items, {bool retransmit = false}) {
    _lastFlight = List<_FlightItem>.from(items);
    if (retransmit) {
      stats.retransmissions++;
    } else {
      for (final item in items) {
        if (!item.isChangeCipherSpec) stats.handshakeMessagesSent++;
      }
    }
    for (final item in items) {
      _transmitFlightItem(item);
    }
  }

  void _resendLastFlight() {
    if (_lastFlight.isEmpty) return;
    if (_state == DtlsHandshakeState.failed ||
        _state == DtlsHandshakeState.closed) {
      return;
    }
    _transmitFlight(_lastFlight, retransmit: true);
  }

  void _cancelRetransmitTimer() {
    _retransmitTimer?.cancel();
    _retransmitTimer = null;
  }

  void _scheduleRetransmit() {
    _cancelRetransmitTimer();
    if (_state != DtlsHandshakeState.negotiating) return;
    if (config.flightRetransmitInterval <= Duration.zero ||
        config.maxFlightRetransmits <= 0) {
      return;
    }
    final shift = _retransmitCount > 3 ? 3 : _retransmitCount;
    final delay = config.flightRetransmitInterval * (1 << shift);
    _retransmitTimer = Timer(delay, _onRetransmitTimer);
  }

  void _onRetransmitTimer() {
    if (_state != DtlsHandshakeState.negotiating) return;
    if (_retransmitCount >= config.maxFlightRetransmits) {
      _fail(const DtlsException('DTLS handshake retransmission limit reached'));
      return;
    }
    _retransmitCount++;
    if (_lastFlight.isNotEmpty) {
      _transmitFlight(_lastFlight, retransmit: true);
    }
    _scheduleRetransmit();
  }

  void _cancelTimers() {
    _cancelRetransmitTimer();
    _overallTimer?.cancel();
    _overallTimer = null;
  }

  void _completeHandshake() {
    if (_state == DtlsHandshakeState.connected) return;
    _cancelTimers();
    stats.completedAt = DateTime.now();
    _setState(DtlsHandshakeState.connected);
    if (!_completed.isCompleted) _completed.complete();
  }

  void _fail(DtlsException error, {int alertDescription = 40}) {
    if (_state == DtlsHandshakeState.failed ||
        _state == DtlsHandshakeState.closed) {
      return;
    }
    _lastError = error.message;
    _cancelTimers();
    _setState(DtlsHandshakeState.failed);
    try {
      _sendAlert(2, alertDescription);
    } on Object {
      // Best-effort alert; ignore failures while already failing.
    }
    onError?.call(error);
    if (!_completed.isCompleted) _completed.complete();
  }

  void _sendAlert(int level, int description) {
    if (_outbound.isClosed) return;
    final epoch = _writeCipherEpoch1 != null && _readEpoch == 1 ? 1 : 0;
    _writeRecord(
      contentType: Dtls.alert,
      epoch: epoch,
      fragment: Uint8List.fromList(<int>[level & 0xff, description & 0xff]),
    );
  }

  // -------------------------------------------------------------------------
  // Inbound record handling
  // -------------------------------------------------------------------------

  @override
  Future<void> handleDatagram(List<int> datagram) async {
    if (_state == DtlsHandshakeState.failed ||
        _state == DtlsHandshakeState.closed) {
      return;
    }
    List<DtlsRecord> records;
    try {
      records = DtlsRecord.decodeDatagram(datagram);
    } on DtlsException catch (error) {
      _fail(error, alertDescription: 50);
      rethrow;
    } on WebRtcProtocolException catch (error) {
      final ex = DtlsException(error.message);
      _fail(ex, alertDescription: 50);
      throw ex;
    }
    for (final record in records) {
      await handleRecord(record);
      if (_state == DtlsHandshakeState.failed ||
          _state == DtlsHandshakeState.closed) {
        break;
      }
    }
  }

  @override
  Future<void> handleRecord(DtlsRecord record) async {
    if (_state == DtlsHandshakeState.failed ||
        _state == DtlsHandshakeState.closed) {
      return;
    }
    try {
      stats.recordsReceived++;
      _processRecord(record);
    } on DtlsException catch (error) {
      _fail(error);
      rethrow;
    } on WebRtcProtocolException catch (error) {
      final ex = DtlsException(error.message);
      _fail(ex);
      throw ex;
    }
  }

  void _processRecord(DtlsRecord record) {
    if (record.epoch == 0) {
      if (_readEpoch > 0) return; // Old-epoch retransmission; ignore.
      final replay = _replay[0]!;
      if (!replay.check(record.sequenceNumber)) {
        throw const DtlsException('DTLS replay detected (epoch 0)');
      }
      replay.accept(record.sequenceNumber);
      switch (record.contentType) {
        case Dtls.handshake:
          _handleHandshakePayload(record.fragment);
          break;
        case Dtls.changeCipherSpec:
          _handleChangeCipherSpec(record.fragment);
          break;
        case Dtls.alert:
          _handleAlert(record.fragment);
          break;
        case Dtls.applicationData:
          throw const DtlsException(
            'unexpected application data before ChangeCipherSpec',
          );
        default:
          throw const DtlsException('unsupported DTLS record content type');
      }
      return;
    }
    if (record.epoch == 1) {
      if (_readEpoch < 1 || _readCipherEpoch1 == null) {
        throw const DtlsException(
          'unexpected encrypted record before ChangeCipherSpec',
        );
      }
      final replay = _replay[1]!;
      if (!replay.check(record.sequenceNumber)) {
        throw const DtlsException('DTLS replay detected (epoch 1)');
      }
      final plaintext = _readCipherEpoch1!.decryptFragment(
        contentType: record.contentType,
        version: record.version,
        epoch: record.epoch,
        sequenceNumber: record.sequenceNumber,
        fragment: record.fragment,
      );
      replay.accept(record.sequenceNumber);
      stats.encryptedRecordsReceived++;
      switch (record.contentType) {
        case Dtls.handshake:
          _handleHandshakePayload(plaintext);
          break;
        case Dtls.applicationData:
          if (_state != DtlsHandshakeState.connected) {
            throw const DtlsException(
              'application data before handshake completion',
            );
          }
          final data = Uint8List.fromList(plaintext);
          onApplicationData?.call(data);
          if (!_applicationData.isClosed) _applicationData.add(data);
          break;
        case Dtls.alert:
          _handleAlert(plaintext);
          break;
        default:
          throw const DtlsException(
            'unsupported encrypted DTLS content type',
          );
      }
      return;
    }
    throw DtlsException('unsupported DTLS epoch: ${record.epoch}');
  }

  void _handleAlert(List<int> body) {
    if (body.length < 2) {
      throw const DtlsException('truncated DTLS alert');
    }
    final level = body[0];
    final description = body[1];
    if (description == 0) {
      // close_notify
      _cancelTimers();
      _setState(DtlsHandshakeState.closed);
      if (!_completed.isCompleted) _completed.complete();
      return;
    }
    throw DtlsException(
      'DTLS alert received (level=$level description=$description)',
    );
  }

  void _handleChangeCipherSpec(List<int> fragment) {
    if (fragment.length != 1 || fragment[0] != 1) {
      throw const DtlsException('invalid ChangeCipherSpec payload');
    }
    if (_readEpoch >= 1 && _gotClientCcs && _gotServerCcs) {
      return; // duplicate CCS after switch; ignore
    }
    if (_masterSecret == null) {
      // Keys may be derived on the same call as the CCS in tests; otherwise
      // receiving CCS before key derivation is a protocol error.
      throw const DtlsException(
        'ChangeCipherSpec received before master secret derived',
      );
    }
    _installReadCipher();
    if (role == DtlsRole.client) {
      _gotServerCcs = true;
    } else {
      _gotClientCcs = true;
      _cancelRetransmitTimer();
    }
  }

  void _handleHandshakePayload(List<int> payload) {
    final fragments = DtlsHandshakeFragment.decodeAll(payload);
    for (final fragment in fragments) {
      if (fragment.messageSeq < _peerExpectedSeq) {
        if (fragment.fragmentOffset == 0) _handleDuplicateHandshake();
        continue;
      }
      final message = _reassembler.addFragment(fragment);
      if (message != null) {
        _completedMessages[message.messageSeq] = message;
      }
    }
    while (_completedMessages.containsKey(_peerExpectedSeq)) {
      final message = _completedMessages.remove(_peerExpectedSeq)!;
      // A new expected message acknowledges our previous flight.
      _cancelRetransmitTimer();
      _retransmitCount = 0;
      stats.handshakeMessagesReceived++;
      _processHandshakeMessage(message);
      _peerExpectedSeq++;
    }
  }

  void _handleDuplicateHandshake() {
    if (_state == DtlsHandshakeState.connected) {
      // The server keeps its final flight so it can answer a client that
      // retransmits its last flight because our Finished was lost.
      if (role == DtlsRole.server && _sentServerFinalFlight) {
        _resendLastFlight();
      }
      return;
    }
    if (_lastFlight.isNotEmpty) _resendLastFlight();
  }

  // -------------------------------------------------------------------------
  // Handshake message processing
  // -------------------------------------------------------------------------

  void _processHandshakeMessage(DtlsHandshakeMessage message) {
    switch (message.msgType) {
      case Dtls.clientHello:
        _handleClientHello(message);
        break;
      case Dtls.helloVerifyRequest:
        _handleHelloVerifyRequest(message);
        break;
      case Dtls.serverHello:
        _handleServerHello(message);
        break;
      case Dtls.certificate:
        _handleCertificate(message);
        break;
      case Dtls.serverKeyExchange:
        _handleServerKeyExchange(message);
        break;
      case Dtls.certificateRequest:
        _handleCertificateRequest(message);
        break;
      case Dtls.serverHelloDone:
        _handleServerHelloDone(message);
        break;
      case Dtls.clientKeyExchange:
        _handleClientKeyExchange(message);
        break;
      case Dtls.certificateVerify:
        _handleCertificateVerify(message);
        break;
      case Dtls.finished:
        _handleFinished(message);
        break;
      case Dtls.helloRequest:
        throw const DtlsException('renegotiation is not supported');
      default:
        throw DtlsException(
            'unexpected DTLS handshake message ${message.msgType}');
    }
  }

  // ClientHello (server side) -------------------------------------------------

  Uint8List _cookieFor(Uint8List clientRandom) => DtlsCookie.generate(
        secret: _cookieSecret,
        peerAddressBytes: config.peerAddressBytes,
        clientRandom: clientRandom,
        length: config.cookieLength,
      );

  void _handleClientHello(DtlsHandshakeMessage message) {
    if (role != DtlsRole.server) {
      throw const DtlsException('server-only ClientHello received');
    }
    if (_serverFlightSent) {
      // New handshake attempt after a completed flight is not supported.
      throw const DtlsException('unexpected ClientHello after server flight');
    }
    final hello = DtlsClientHello.decodeBody(message.body);
    if (hello.version != Dtls.version12) {
      throw const DtlsException('ClientHello version is not DTLS 1.2');
    }
    if (!hello.compressionMethods.contains(0)) {
      throw const DtlsException('ClientHello does not offer null compression');
    }
    if (hello.cipherSuites.isEmpty) {
      throw const DtlsException('ClientHello has no cipher suites');
    }
    _clientRandom = hello.random;

    if (config.requireCookie) {
      final expectedCookie = _cookieFor(hello.random);
      final cookieValid = hello.cookie.isNotEmpty &&
          constantTimeEquals(hello.cookie, expectedCookie);
      if (!cookieValid) {
        final hvr = DtlsHelloVerifyRequest(
          version: Dtls.version12,
          cookie: expectedCookie,
        );
        final hvrItem = _buildHandshakeItem(
          Dtls.helloVerifyRequest,
          hvr.encodeBody(),
          appendTranscript: false,
        );
        _lastFlight = <_FlightItem>[hvrItem];
        _transmitFlight(_lastFlight);
        _scheduleRetransmit();
        return;
      }
      _cookie = Uint8List.fromList(hello.cookie);
    }

    // Verified ClientHello: reset transcript (CH1 without cookie excluded).
    _transcript = BytesBuilder(copy: false);
    _transcript
        .add(_rawHandshake(message.msgType, message.messageSeq, message.body));
    _gotServerHello = false;
    _gotCertificate = false;
    _gotServerKeyExchange = false;
    _gotServerHelloDone = false;

    // Cipher suite selection (server preference order, GCM preferred).
    DtlsCipherSuite? selected;
    for (final configured in config.cipherSuites) {
      final suite = DtlsCipherSuite.byId(configured);
      if (suite != null &&
          suite.supported &&
          hello.cipherSuites.contains(configured)) {
        selected = suite;
        break;
      }
    }
    if (selected == null) {
      throw const DtlsException(
        'no mutually supported DTLS cipher suite',
      );
    }
    _selectedSuite = selected;

    // SRTP profile negotiation (RFC 5764 / RFC 7714).
    int? selectedSrtp;
    final srtpExt = _findExtension(hello.extensions, DtlsExtensionType.useSrtp);
    if (srtpExt != null) {
      final parsed = DtlsUseSrtpExtension.decode(srtpExt.data);
      for (final desired in config.srtpProfiles) {
        if (_knownSrtpProfile(desired) &&
            parsed.protectionProfiles.contains(desired)) {
          selectedSrtp = desired;
          break;
        }
      }
    }
    if (selectedSrtp == null && config.requireSrtp) {
      throw const DtlsException('no mutually supported use_srtp profile');
    }
    _negotiatedSrtpProfile = selectedSrtp;

    _extendedMasterSecret = config.offerExtendedMasterSecret &&
        _findExtension(
              hello.extensions,
              DtlsExtensionType.extendedMasterSecret,
            ) !=
            null;

    _clientCertRequested = config.requestClientCertificate;
    _serverRandom = randomBytes(32);
    _localEcdhe = EcP256.generateKeyPair();
    _sendServerFlight();
  }

  void _sendServerFlight() {
    final cert = certificate;
    if (cert == null) {
      throw const DtlsException('server has no certificate');
    }
    final suite = _selectedSuite!;
    final serverRandom = _serverRandom!;
    final cookie = _cookie;
    final extensions = <DtlsExtension>[
      if (_negotiatedSrtpProfile != null)
        DtlsUseSrtpExtension(
          protectionProfiles: <int>[_negotiatedSrtpProfile!],
        ).toExtension(),
      if (_extendedMasterSecret)
        DtlsExtension(
          type: DtlsExtensionType.extendedMasterSecret,
          data: const <int>[],
        ),
      DtlsExtension(
        type: DtlsExtensionType.renegotiationInfo,
        data: const <int>[0],
      ),
    ];
    final serverHello = DtlsServerHello(
      version: Dtls.version12,
      random: serverRandom,
      cookie: cookie,
      cipherSuite: suite.id,
      compressionMethod: 0,
      extensions: extensions,
    );
    final items = <_FlightItem>[];
    items.add(
      _buildHandshakeItem(Dtls.serverHello, serverHello.encodeBody()),
    );

    items.add(
      _buildHandshakeItem(
        Dtls.certificate,
        DtlsCertificateMessage(<List<int>>[cert.der]).encodeBody(),
      ),
    );

    final params = _PeerParams(
      curveType: 3,
      namedCurve: namedCurveSecp256r1,
      publicKey: _localEcdhe!.publicKey.toUncompressed(),
    );
    final signedData = concatBytes(<List<int>>[
      _clientRandom,
      serverRandom,
      params.encode(),
    ]);
    final signature = cert.sign(signedData);
    final ske = DtlsServerKeyExchangeMessage(
      curveType: params.curveType,
      namedCurve: params.namedCurve,
      publicKey: params.publicKey,
      signatureAlgorithm: signatureSchemeEcdsaP256Sha256,
      signature: signature,
    );
    items.add(
      _buildHandshakeItem(Dtls.serverKeyExchange, ske.encodeBody()),
    );

    if (config.requestClientCertificate) {
      final request = DtlsCertificateRequestMessage();
      items.add(
        _buildHandshakeItem(Dtls.certificateRequest, request.encodeBody()),
      );
    }

    items.add(
      _buildHandshakeItem(Dtls.serverHelloDone, const <int>[]),
    );
    _serverFlightSent = true;
    _lastFlight = items;
    _transmitFlight(items);
    _scheduleRetransmit();
  }

  // HelloVerifyRequest (client side) -----------------------------------------

  void _handleHelloVerifyRequest(DtlsHandshakeMessage message) {
    if (role != DtlsRole.client) {
      throw const DtlsException('client-only HelloVerifyRequest received');
    }
    if (_gotServerHello) {
      throw const DtlsException(
          'unexpected HelloVerifyRequest after ServerHello');
    }
    final hvr = DtlsHelloVerifyRequest.decodeBody(message.body);
    if (hvr.cookie.isEmpty) {
      throw const DtlsException('HelloVerifyRequest cookie is empty');
    }
    _cookie = Uint8List.fromList(hvr.cookie);
    _transcript = BytesBuilder(copy: false);
    // Build the second ClientHello with the cookie; message_seq increments.
    final hello = _buildClientHello(_cookie);
    final item = _buildHandshakeItem(Dtls.clientHello, hello.encodeBody());
    _lastFlight = <_FlightItem>[item];
    _transmitFlight(_lastFlight);
    _scheduleRetransmit();
  }

  // ServerHello (client side) -------------------------------------------------

  void _handleServerHello(DtlsHandshakeMessage message) {
    if (role != DtlsRole.client) {
      throw const DtlsException('client-only ServerHello received');
    }
    if (_gotServerHello) {
      throw const DtlsException('duplicate ServerHello');
    }
    final hello = DtlsServerHello.decodeBody(message.body);
    if (hello.version != Dtls.version12) {
      throw const DtlsException('ServerHello version is not DTLS 1.2');
    }
    if (hello.compressionMethod != 0) {
      throw const DtlsException('server selected non-null compression');
    }
    if (!config.cipherSuites.contains(hello.cipherSuite)) {
      throw const DtlsException('server selected an unoffered cipher suite');
    }
    final suite = DtlsCipherSuite.byId(hello.cipherSuite);
    if (suite == null || !suite.supported) {
      throw const DtlsException('server selected an unsupported cipher suite');
    }
    if (_cookie.isNotEmpty && !constantTimeEquals(hello.cookie, _cookie)) {
      throw const DtlsException('ServerHello cookie mismatch');
    }
    _selectedSuite = suite;
    _serverRandom = Uint8List.fromList(hello.random);

    final srtpExt = _findExtension(hello.extensions, DtlsExtensionType.useSrtp);
    int? selectedSrtp;
    if (srtpExt != null) {
      final parsed = DtlsUseSrtpExtension.decode(srtpExt.data);
      selectedSrtp = parsed.protectionProfiles.isEmpty
          ? null
          : parsed.protectionProfiles.first;
    }
    if (selectedSrtp != null &&
        (!_knownSrtpProfile(selectedSrtp) ||
            !config.srtpProfiles.contains(selectedSrtp))) {
      throw const DtlsException('server selected an invalid use_srtp profile');
    }
    if (config.requireSrtp && selectedSrtp == null) {
      throw const DtlsException('server did not select a use_srtp profile');
    }
    _negotiatedSrtpProfile = selectedSrtp;

    _extendedMasterSecret = config.offerExtendedMasterSecret &&
        _findExtension(
              hello.extensions,
              DtlsExtensionType.extendedMasterSecret,
            ) !=
            null;
    _gotServerHello = true;
    _appendTranscript(message.msgType, message.messageSeq, message.body);
  }

  // Certificate (both sides) --------------------------------------------------

  void _handleCertificate(DtlsHandshakeMessage message) {
    if (role == DtlsRole.client) {
      if (!_gotServerHello) {
        throw const DtlsException('Certificate received before ServerHello');
      }
      if (_gotCertificate) {
        throw const DtlsException('duplicate server Certificate');
      }
    } else {
      if (!_clientCertRequested) {
        throw const DtlsException('unexpected client Certificate');
      }
      if (_gotClientCertificate) {
        throw const DtlsException('duplicate client Certificate');
      }
    }
    final certMessage = DtlsCertificateMessage.decodeBody(message.body);
    if (certMessage.certificates.isEmpty) {
      throw const DtlsException('empty Certificate message');
    }
    final peer = DtlsPeerCertificate.parseChain(certMessage.certificates);
    final policy = role == DtlsRole.server
        ? (clientCertificateVerifier ?? verifier)
        : verifier;
    if (!policy.verify(peer, role: role)) {
      throw const DtlsException('DTLS peer certificate verification failed');
    }
    _peerCertificate = peer;
    onPeerCertificate?.call(peer);
    if (role == DtlsRole.client) {
      _gotCertificate = true;
    } else {
      _gotClientCertificate = true;
    }
    _appendTranscript(message.msgType, message.messageSeq, message.body);
  }

  // ServerKeyExchange (client side) ------------------------------------------

  void _handleServerKeyExchange(DtlsHandshakeMessage message) {
    if (role != DtlsRole.client) {
      throw const DtlsException('client-only ServerKeyExchange received');
    }
    if (!_gotCertificate || _peerCertificate == null) {
      throw const DtlsException('ServerKeyExchange without certificate');
    }
    if (_peerCertificate!.chain.isEmpty) {
      throw const DtlsException('server certificate missing');
    }
    final ske = DtlsServerKeyExchangeMessage.decodeBody(message.body);
    if (ske.curveType != 3 || ske.namedCurve != namedCurveSecp256r1) {
      throw const DtlsException('ServerKeyExchange uses an unsupported curve');
    }
    if (ske.signatureAlgorithm != signatureSchemeEcdsaP256Sha256) {
      throw const DtlsException(
        'ServerKeyExchange uses an unsupported signature algorithm',
      );
    }
    final peerPoint = EcP256Point.fromUncompressed(ske.publicKey);
    final signedData = concatBytes(<List<int>>[
      _clientRandom,
      _serverRandom!,
      ske.encodeSignedParams(),
    ]);
    final digest = sha256(signedData);
    if (!EcP256.verifyDigest(
      digest,
      ske.signature,
      _peerCertificate!.ecPublicKey,
    )) {
      throw const DtlsException(
        'ServerKeyExchange signature verification failed',
      );
    }
    _peerEcdhePublic = peerPoint;
    _gotServerKeyExchange = true;
    _appendTranscript(message.msgType, message.messageSeq, message.body);
  }

  // CertificateRequest (client side) -----------------------------------------

  void _handleCertificateRequest(DtlsHandshakeMessage message) {
    if (role != DtlsRole.client) {
      throw const DtlsException('client-only CertificateRequest received');
    }
    final request = DtlsCertificateRequestMessage.decodeBody(message.body);
    if (!request.certificateTypes.contains(64)) {
      throw const DtlsException(
        'CertificateRequest does not allow ECDSA client certificates',
      );
    }
    if (!request.signatureAlgorithms.contains(signatureSchemeEcdsaP256Sha256)) {
      throw const DtlsException(
        'CertificateRequest does not allow ecdsa_secp256r1_sha256',
      );
    }
    _clientCertRequested = true;
    _appendTranscript(message.msgType, message.messageSeq, message.body);
  }

  // ServerHelloDone (client side) --------------------------------------------

  void _handleServerHelloDone(DtlsHandshakeMessage message) {
    if (role != DtlsRole.client) {
      throw const DtlsException('client-only ServerHelloDone received');
    }
    if (!_gotServerHello ||
        !_gotCertificate ||
        !_gotServerKeyExchange ||
        _peerEcdhePublic == null) {
      throw const DtlsException(
          'incomplete server flight before ServerHelloDone');
    }
    if (_gotServerHelloDone) {
      throw const DtlsException('duplicate ServerHelloDone');
    }
    _gotServerHelloDone = true;
    _appendTranscript(message.msgType, message.messageSeq, message.body);
    _sendClientFlight();
  }

  void _sendClientFlight() {
    final items = <_FlightItem>[];
    if (_clientCertRequested) {
      final cert = certificate;
      if (cert == null) {
        throw const DtlsException(
          'server requested a client certificate but none is configured',
        );
      }
      items.add(
        _buildHandshakeItem(
          Dtls.certificate,
          DtlsCertificateMessage(<List<int>>[cert.der]).encodeBody(),
        ),
      );
    }

    _localEcdhe = EcP256.generateKeyPair();
    final premaster = EcP256.computeSharedSecret(
      _localEcdhe!.privateKey,
      _peerEcdhePublic!,
    );
    final cke = DtlsClientKeyExchangeMessage(
      _localEcdhe!.publicKey.toUncompressed(),
    );
    // Append ClientKeyExchange before computing EMS session hash.
    final ckeItem = _buildHandshakeItem(
      Dtls.clientKeyExchange,
      cke.encodeBody(),
    );
    items.add(ckeItem);
    _deriveMasterSecret(premaster);

    if (_clientCertRequested) {
      final cert = certificate!;
      final digest = _transcriptHash();
      final signature = cert.signDigest(digest);
      final certVerify = DtlsCertificateVerifyMessage(
        signatureAlgorithm: signatureSchemeEcdsaP256Sha256,
        signature: signature,
      );
      items.add(
        _buildHandshakeItem(
          Dtls.certificateVerify,
          certVerify.encodeBody(),
        ),
      );
    }

    // ChangeCipherSpec then encrypted Finished.
    items.add(_FlightItem.ccs());
    final verifyData = tlsPrf(
      _masterSecret!,
      'client finished',
      _transcriptHash(),
      12,
    );
    final finishedItem = _buildHandshakeItem(
      Dtls.finished,
      verifyData,
      epoch: 1,
    );
    items.add(finishedItem);
    _sentClientFlight = true;
    _lastFlight = items;
    _transmitFlight(items);
    _scheduleRetransmit();
  }

  // ClientKeyExchange (server side) ------------------------------------------

  void _handleClientKeyExchange(DtlsHandshakeMessage message) {
    if (role != DtlsRole.server) {
      throw const DtlsException('client-only ClientKeyExchange received');
    }
    if (!_serverFlightSent || _localEcdhe == null) {
      throw const DtlsException(
        'ClientKeyExchange received before server flight',
      );
    }
    if (_gotClientKeyExchange) {
      throw const DtlsException('duplicate ClientKeyExchange');
    }
    if (_clientCertRequested && !_gotClientCertificate) {
      throw const DtlsException(
        'client Certificate missing before ClientKeyExchange',
      );
    }
    final cke = DtlsClientKeyExchangeMessage.decodeBody(message.body);
    final peerPoint = EcP256Point.fromUncompressed(cke.publicKey);
    final premaster = EcP256.computeSharedSecret(
      _localEcdhe!.privateKey,
      peerPoint,
    );
    _gotClientKeyExchange = true;
    // Append CKE before computing EMS session hash.
    _appendTranscript(message.msgType, message.messageSeq, message.body);
    _deriveMasterSecret(premaster);
  }

  // CertificateVerify (server side) ------------------------------------------

  void _handleCertificateVerify(DtlsHandshakeMessage message) {
    if (role != DtlsRole.server) {
      throw const DtlsException('server-only CertificateVerify received');
    }
    if (!_gotClientKeyExchange) {
      throw const DtlsException(
        'CertificateVerify received before ClientKeyExchange',
      );
    }
    final peerCert = _peerCertificate;
    if (peerCert == null || !_gotClientCertificate) {
      throw const DtlsException(
        'CertificateVerify received without client certificate',
      );
    }
    final cv = DtlsCertificateVerifyMessage.decodeBody(message.body);
    if (cv.signatureAlgorithm != signatureSchemeEcdsaP256Sha256) {
      throw const DtlsException(
        'CertificateVerify uses an unsupported signature algorithm',
      );
    }
    final digest = _transcriptHash();
    if (!EcP256.verifyDigest(digest, cv.signature, peerCert.ecPublicKey)) {
      throw const DtlsException(
        'CertificateVerify signature verification failed',
      );
    }
    _gotCertificateVerify = true;
    _appendTranscript(message.msgType, message.messageSeq, message.body);
  }

  // Finished (both sides) -----------------------------------------------------

  void _handleFinished(DtlsHandshakeMessage message) {
    if (message.body.length != 12) {
      throw const DtlsException('Finished verify_data must be 12 bytes');
    }
    final secret = _masterSecret;
    if (secret == null) {
      throw const DtlsException('Finished received before master secret');
    }
    if (role == DtlsRole.client) {
      if (!_sentClientFlight) {
        throw const DtlsException('server Finished before client flight');
      }
      final expected = tlsPrf(
        secret,
        'server finished',
        _transcriptHash(),
        12,
      );
      if (!constantTimeEquals(message.body, expected)) {
        throw const DtlsException('server Finished verify_data mismatch');
      }
      _appendTranscript(message.msgType, message.messageSeq, message.body);
      _completeHandshake();
    } else {
      if (!_gotClientKeyExchange) {
        throw const DtlsException('client Finished before ClientKeyExchange');
      }
      if (_clientCertRequested && !_gotCertificateVerify) {
        throw const DtlsException(
          'client Finished without CertificateVerify',
        );
      }
      final expected = tlsPrf(
        secret,
        'client finished',
        _transcriptHash(),
        12,
      );
      if (!constantTimeEquals(message.body, expected)) {
        throw const DtlsException('client Finished verify_data mismatch');
      }
      _appendTranscript(message.msgType, message.messageSeq, message.body);
      _sendServerFinalFlight();
    }
  }

  void _sendServerFinalFlight() {
    if (_sentServerFinalFlight) return;
    final items = <_FlightItem>[_FlightItem.ccs()];
    final verifyData = tlsPrf(
      _masterSecret!,
      'server finished',
      _transcriptHash(),
      12,
    );
    final finishedItem = _buildHandshakeItem(
      Dtls.finished,
      verifyData,
      epoch: 1,
    );
    items.add(finishedItem);
    _sentServerFinalFlight = true;
    _lastFlight = items;
    _transmitFlight(items);
    _completeHandshake();
  }

  // -------------------------------------------------------------------------
  // Key schedule and cipher installation
  // -------------------------------------------------------------------------

  void _deriveMasterSecret(Uint8List premaster) {
    if (_masterSecret != null) return;
    final seed = _extendedMasterSecret
        ? _transcriptHash()
        : concatBytes(<List<int>>[_clientRandom, _serverRandom!]);
    _masterSecret = tlsPrf(
      premaster,
      _extendedMasterSecret ? 'extended master secret' : 'master secret',
      seed,
      48,
    );
    // Key block: CBC = client MAC, server MAC, client key, server key;
    // GCM = client key, server key, client fixed IV, server fixed IV.
    final suite = _selectedSuite!;
    final macLen = suite.isGcm ? 0 : suite.macKeyLength;
    final keyLen = suite.encryptionKeyLength;
    final fixedIvLen = suite.isGcm ? 4 : 0;
    final keyBlock = tlsPrf(
      _masterSecret!,
      'key expansion',
      concatBytes(<List<int>>[_serverRandom!, _clientRandom]),
      2 * macLen + 2 * keyLen + 2 * fixedIvLen,
    );
    var o = 0;
    final clientMac = keyBlock.sublist(o, o += macLen);
    final serverMac = keyBlock.sublist(o, o += macLen);
    final clientKey = keyBlock.sublist(o, o += keyLen);
    final serverKey = keyBlock.sublist(o, o += keyLen);
    final clientFixedIv =
        fixedIvLen == 0 ? const <int>[] : keyBlock.sublist(o, o += fixedIvLen);
    final serverFixedIv =
        fixedIvLen == 0 ? const <int>[] : keyBlock.sublist(o, o += fixedIvLen);
    final clientCipher = DtlsRecordCipher(
      suite: suite,
      macKey: clientMac,
      encryptionKey: clientKey,
      fixedIv: clientFixedIv,
    );
    final serverCipher = DtlsRecordCipher(
      suite: suite,
      macKey: serverMac,
      encryptionKey: serverKey,
      fixedIv: serverFixedIv,
    );
    if (role == DtlsRole.client) {
      _writeCipherEpoch1 = clientCipher;
      _readCipherEpoch1 = serverCipher;
    } else {
      _writeCipherEpoch1 = serverCipher;
      _readCipherEpoch1 = clientCipher;
    }
  }

  void _installReadCipher() {
    if (_readCipherEpoch1 == null) {
      throw const DtlsException('read cipher keys are not derived');
    }
    _readEpoch = 1;
  }

  // -------------------------------------------------------------------------
  // Application data, exporter, close
  // -------------------------------------------------------------------------

  Future<void> sendApplicationData(List<int> data) async {
    if (_state != DtlsHandshakeState.connected) {
      throw const DtlsException('DTLS handshake is not connected');
    }
    if (data.isEmpty) return;
    var offset = 0;
    while (offset < data.length) {
      final end = (offset + Dtls.maxPlaintextFragment) < data.length
          ? offset + Dtls.maxPlaintextFragment
          : data.length;
      _writeRecord(
        contentType: Dtls.applicationData,
        epoch: 1,
        fragment: Uint8List.fromList(data.sublist(offset, end)),
      );
      offset = end;
    }
  }

  Uint8List exportKeyingMaterialSync(
    String label,
    List<int> context,
    int length,
  ) {
    if (_state != DtlsHandshakeState.connected || _masterSecret == null) {
      throw const DtlsException('DTLS handshake is not connected');
    }
    if (length < 0) {
      throw const DtlsException('exporter length must be non-negative');
    }
    final seedParts = <List<int>>[_clientRandom, _serverRandom!];
    if (context.isNotEmpty) {
      seedParts.add(be16(context.length));
      seedParts.add(context);
    }
    return tlsPrf(_masterSecret!, label, concatBytes(seedParts), length);
  }

  @override
  Future<Uint8List> exportKeyingMaterial(
    String label,
    List<int> context,
    int length,
  ) async {
    if (_state != DtlsHandshakeState.connected) {
      if (_state == DtlsHandshakeState.failed) {
        throw DtlsException(
          'DTLS handshake failed: ${_lastError ?? 'unknown error'}',
        );
      }
      if (_state == DtlsHandshakeState.closed) {
        throw const DtlsException('DTLS session is closed');
      }
      await _completed.future;
    }
    if (_state != DtlsHandshakeState.connected) {
      throw DtlsException(
        'DTLS handshake failed: ${_lastError ?? 'unknown error'}',
      );
    }
    return exportKeyingMaterialSync(label, context, length);
  }

  @override
  Future<void> close() async {
    if (_state == DtlsHandshakeState.closed) return;
    _cancelTimers();
    if (_state == DtlsHandshakeState.connected) {
      try {
        _sendAlert(1, 0);
      } on Object {
        // Best-effort close_notify.
      }
    }
    _setState(DtlsHandshakeState.closed);
    if (!_completed.isCompleted) _completed.complete();
    if (!_outbound.isClosed) await _outbound.close();
    if (!_applicationData.isClosed) await _applicationData.close();
  }
}

class _PeerParams {
  final int curveType;
  final int namedCurve;
  final Uint8List publicKey;

  _PeerParams({
    required this.curveType,
    required this.namedCurve,
    required List<int> publicKey,
  }) : publicKey = Uint8List.fromList(publicKey);

  Uint8List encode() => concatBytes(<List<int>>[
        <int>[curveType & 0xff],
        be16(namedCurve),
        <int>[publicKey.length & 0xff],
        publicKey,
      ]);
}

bool _knownSrtpProfile(int profile) =>
    profile == srtpProfileAesCm128HmacSha1_80 ||
    profile == srtpProfileAeadAes128Gcm ||
    profile == srtpProfileAeadAes256Gcm;

DtlsExtension? _findExtension(List<DtlsExtension> extensions, int type) {
  for (final e in extensions) {
    if (e.type == type) return e;
  }
  return null;
}

Uint8List _rawHandshake(int msgType, int messageSeq, List<int> body) {
  final raw = Uint8List(12 + body.length);
  raw[0] = msgType & 0xff;
  writeU24(raw, 1, body.length);
  writeU16(raw, 4, messageSeq);
  writeU24(raw, 6, 0);
  writeU24(raw, 9, body.length);
  raw.setRange(12, raw.length, body);
  return raw;
}

// ---------------------------------------------------------------------------
// Injectable datagram transport and convenience session wrapper
// ---------------------------------------------------------------------------

/// Minimal datagram transport boundary for a DTLS session. Tests can use
/// [DtlsInMemoryTransport]; a UDP adapter wraps `IceDatagramTransport` in the
/// application/tests.
abstract class DtlsDatagramTransport {
  Stream<List<int>> get inbound;
  Future<void> send(List<int> datagram);
  Future<void> close();
}

/// Broadcast in-memory datagram endpoint; connect two endpoints with
/// [DtlsInMemoryTransport.pair].
class DtlsInMemoryTransport implements DtlsDatagramTransport {
  final StreamController<List<int>> _inbound =
      StreamController<List<int>>.broadcast();
  DtlsInMemoryTransport? _peer;
  bool _closed = false;

  /// Creates two linked endpoints whose [send] delivers to the other's
  /// [inbound] stream.
  static (DtlsInMemoryTransport, DtlsInMemoryTransport) pair() {
    final a = DtlsInMemoryTransport();
    final b = DtlsInMemoryTransport();
    a._peer = b;
    b._peer = a;
    return (a, b);
  }

  @override
  Stream<List<int>> get inbound => _inbound.stream;

  @override
  Future<void> send(List<int> datagram) async {
    if (_closed) return;
    final peer = _peer;
    if (peer == null || peer._closed) return;
    if (!peer._inbound.isClosed) {
      peer._inbound.add(Uint8List.fromList(datagram));
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _peer = null;
    if (!_inbound.isClosed) await _inbound.close();
  }
}

/// Wires a [DtlsHandshakeEngine] to a [DtlsDatagramTransport]: outbound DTLS
/// records are sent as datagrams and inbound datagrams are fed to the engine.
class DtlsSession {
  final DtlsHandshakeEngine engine;
  final DtlsDatagramTransport transport;
  final bool closeTransport;
  StreamSubscription<List<int>>? _inboundSub;
  StreamSubscription<DtlsRecord>? _outboundSub;
  bool _started = false;
  bool _closed = false;
  Object? _error;

  DtlsSession({
    required this.engine,
    required this.transport,
    this.closeTransport = true,
  });

  DtlsRole get role => engine.role;
  DtlsHandshakeState get state => engine.state;
  DtlsHandshakeStats get stats => engine.stats;
  DtlsPeerCertificate? get peerCertificate => engine.peerCertificate;
  String? get peerFingerprint => engine.peerFingerprint;
  DtlsCipherSuite? get selectedCipherSuite => engine.selectedCipherSuite;
  int? get negotiatedSrtpProfile => engine.negotiatedSrtpProfile;
  Object? get lastError => _error ?? engine.lastError;
  Future<void> get completed => engine.completed;
  Stream<Uint8List> get applicationData => engine.applicationData;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    _inboundSub = transport.inbound.listen((datagram) {
      engine.handleDatagram(datagram).catchError((Object e) {
        _error = e;
      });
    });
    _outboundSub = engine.outboundRecords.listen((record) {
      transport.send(record.encode()).catchError((Object e) {
        _error = e;
      });
    });
    await engine.start();
  }

  Future<void> sendApplicationData(List<int> data) =>
      engine.sendApplicationData(data);

  Future<Uint8List> exportKeyingMaterial(
    String label,
    List<int> context,
    int length,
  ) =>
      engine.exportKeyingMaterial(label, context, length);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _inboundSub?.cancel();
    _inboundSub = null;
    await _outboundSub?.cancel();
    _outboundSub = null;
    await engine.close();
    if (closeTransport) await transport.close();
  }
}

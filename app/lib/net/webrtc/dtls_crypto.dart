// Cryptographic primitives and X.509 helpers for the DTLS 1.2 handshake.
//
// Everything here is pure Dart and built on the primitives in
// `webrtc_crypto.dart` (SHA-256, HMAC, AES-128 already live there):
//   - TLS 1.2 PRF (RFC 5246 Section 5, P_SHA256)
//   - NIST P-256 (secp256r1) arithmetic in Jacobian coordinates, ECDH and
//     ECDSA sign/verify (SHA-256, DER-encoded signatures)
//   - a compact X.509 DER builder/parser sufficient for self-signed ECDSA
//     P-256 WebRTC certificates (CN + SubjectPublicKeyInfo + signature)
//   - pluggable certificate verifiers: fail-closed default, SDP SHA-256
//     fingerprint pinning (the WebRTC model), and an explicit insecure
//     accept-any verifier for tests
//
// Not implemented: RSA private key generation/signing (RSA public-key parsing
// and PKCS#1 v1.5 SHA-256 verification are provided for certificate
// inspection), certificate chains/PKI path validation, CRLs/OCSP, ECDSA
// curves other than P-256, SHA-384, and DTLS 1.3.

import 'dart:typed_data';

import 'dtls_record.dart';
import 'webrtc_crypto.dart';

// ---------------------------------------------------------------------------
// TLS 1.2 PRF (P_SHA256)
// ---------------------------------------------------------------------------

/// TLS 1.2 pseudorandom function using HMAC-SHA-256 (RFC 5246 Section 5).
Uint8List tlsPrf(
  List<int> secret,
  String label,
  List<int> seed,
  int length,
) {
  if (length < 0) {
    throw const DtlsException('PRF length must be non-negative');
  }
  final labelBytes = Uint8List.fromList(label.codeUnits);
  final labelSeed = concatBytes(<List<int>>[labelBytes, seed]);
  final out = BytesBuilder(copy: false);
  var a = hmacSha256(secret, labelSeed);
  while (out.length < length) {
    final chunk = hmacSha256(
      secret,
      concatBytes(<List<int>>[a, labelSeed]),
    );
    out.add(chunk);
    a = hmacSha256(secret, a);
  }
  final bytes = out.toBytes();
  return Uint8List.fromList(bytes.sublist(0, length));
}

// ---------------------------------------------------------------------------
// P-256 (secp256r1) elliptic curve arithmetic
// ---------------------------------------------------------------------------

BigInt _bigIntFromBytes(List<int> bytes, {bool littleEndian = false}) {
  var result = BigInt.zero;
  if (littleEndian) {
    for (var i = bytes.length - 1; i >= 0; i--) {
      result = (result << 8) | BigInt.from(bytes[i] & 0xff);
    }
  } else {
    for (final b in bytes) {
      result = (result << 8) | BigInt.from(b & 0xff);
    }
  }
  return result;
}

Uint8List _bigIntToBytes(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v = v >> 8;
  }
  if (v != BigInt.zero) {
    throw const DtlsException('integer does not fit in requested byte length');
  }
  return out;
}

/// Affine point on P-256. `infinity` represents the point at infinity.
class EcP256Point {
  final BigInt x;
  final BigInt y;
  final bool infinity;

  EcP256Point(this.x, this.y) : infinity = false;
  EcP256Point.infinity()
      : x = BigInt.zero,
        y = BigInt.zero,
        infinity = true;

  /// Uncompressed SEC1 encoding: 0x04 || X(32) || Y(32).
  Uint8List toUncompressed() {
    if (infinity) {
      throw const DtlsException('cannot encode point at infinity');
    }
    return concatBytes(<List<int>>[
      <int>[0x04],
      _bigIntToBytes(x, 32),
      _bigIntToBytes(y, 32),
    ]);
  }

  static EcP256Point fromUncompressed(List<int> bytes) {
    if (bytes.length != 65 || bytes[0] != 0x04) {
      throw const DtlsException('only uncompressed 65-byte P-256 points work');
    }
    final x = _bigIntFromBytes(bytes.sublist(1, 33));
    final y = _bigIntFromBytes(bytes.sublist(33, 65));
    final point = EcP256Point(x, y);
    if (!EcP256.isOnCurve(point)) {
      throw const DtlsException('point is not on P-256');
    }
    return point;
  }

  @override
  bool operator ==(Object other) =>
      other is EcP256Point &&
      infinity == other.infinity &&
      x == other.x &&
      y == other.y;

  @override
  int get hashCode => Object.hash(x, y, infinity);
}

class _JacPoint {
  final BigInt x;
  final BigInt y;
  final BigInt z;

  const _JacPoint(this.x, this.y, this.z);

  static final _JacPoint infinity =
      _JacPoint(BigInt.zero, BigInt.zero, BigInt.zero);

  bool get isInfinity => z == BigInt.zero;
}

abstract final class EcP256 {
  static final BigInt p = BigInt.parse(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
    radix: 16,
  );
  static final BigInt a = p - BigInt.from(3);
  static final BigInt b = BigInt.parse(
    '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
    radix: 16,
  );
  static final BigInt n = BigInt.parse(
    'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
    radix: 16,
  );
  static final EcP256Point generator = EcP256Point(
    BigInt.parse(
      '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
      radix: 16,
    ),
    BigInt.parse(
      '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
      radix: 16,
    ),
  );

  static bool isOnCurve(EcP256Point q) {
    if (q.infinity) return false;
    if (q.x.isNegative || q.x >= p || q.y.isNegative || q.y >= p) {
      return false;
    }
    final lhs = (q.y * q.y) % p;
    final rhs = (q.x * q.x * q.x + a * q.x + b) % p;
    return lhs == rhs;
  }

  static _JacPoint _toJac(EcP256Point q) =>
      q.infinity ? _JacPoint.infinity : _JacPoint(q.x, q.y, BigInt.one);

  static EcP256Point _fromJac(_JacPoint q) {
    if (q.isInfinity) return EcP256Point.infinity();
    final zInv = q.z.modInverse(p);
    final zInv2 = (zInv * zInv) % p;
    final zInv3 = (zInv2 * zInv) % p;
    return EcP256Point((q.x * zInv2) % p, (q.y * zInv3) % p);
  }

  static _JacPoint _double(_JacPoint q) {
    if (q.isInfinity) return q;
    final y = q.y;
    if (y == BigInt.zero) return _JacPoint.infinity;
    final z2 = (q.z * q.z) % p;
    final gamma = (y * y) % p;
    final beta = (q.x * gamma) % p;
    // alpha = 3 * (X^2 - Z^4) = 3 * (X - Z^2) * (X + Z^2) for a = -3.
    final xMinus = (q.x - z2) % p;
    final xPlus = (q.x + z2) % p;
    final alpha = (BigInt.from(3) * ((xMinus * xPlus) % p)) % p;
    final beta2 = (beta * BigInt.two) % p;
    final beta4 = (beta2 * BigInt.two) % p;
    final beta8 = (beta4 * BigInt.two) % p;
    final x3 = (((alpha * alpha) % p) - beta8) % p;
    final yPlusZ = (y + q.z) % p;
    final z3 = ((yPlusZ * yPlusZ) % p - gamma - z2) % p;
    final gamma2 = (gamma * gamma) % p;
    final gamma2x8 = (((gamma2 * BigInt.two) % p) * BigInt.from(4)) % p;
    final y3 = ((alpha * ((beta4 - x3) % p)) - gamma2x8) % p;
    return _JacPoint(x3, y3, z3);
  }

  static _JacPoint _add(_JacPoint p1, _JacPoint p2) {
    if (p1.isInfinity) return p2;
    if (p2.isInfinity) return p1;
    final z1z1 = (p1.z * p1.z) % p;
    final z2z2 = (p2.z * p2.z) % p;
    final u1 = (p1.x * z2z2) % p;
    final u2 = (p2.x * z1z1) % p;
    final s1 = (p1.y * ((p2.z * z2z2) % p)) % p;
    final s2 = (p2.y * ((p1.z * z1z1) % p)) % p;
    if (u1 == u2) {
      if (s1 == s2) return _double(p1);
      return _JacPoint.infinity;
    }
    final h = (u2 - u1) % p;
    final h2 = (h * h) % p;
    final i = (BigInt.from(4) * h2) % p;
    final j = (h * i) % p;
    final r = (BigInt.two * ((s2 - s1) % p)) % p;
    final v = (u1 * i) % p;
    final x3 = (((r * r) % p) - j - BigInt.two * v) % p;
    final y3 = ((r * ((v - x3) % p)) - BigInt.two * s1 * j) % p;
    final zSum = (p1.z + p2.z) % p;
    final z3 = ((zSum * zSum) % p - z1z1 - z2z2) % p;
    final z3h = (z3 * h) % p;
    return _JacPoint(x3, y3, z3h);
  }

  static EcP256Point multiply(EcP256Point point, BigInt scalar) {
    if (scalar.isNegative) {
      return multiply(EcP256Point(point.x, (p - point.y) % p), -scalar);
    }
    var k = scalar;
    if (k == BigInt.zero || point.infinity) {
      return EcP256Point.infinity();
    }
    var result = _JacPoint.infinity;
    var addend = _toJac(point);
    while (k > BigInt.zero) {
      if ((k & BigInt.one) == BigInt.one) {
        result = _add(result, addend);
      }
      addend = _double(addend);
      k = k >> 1;
    }
    return _fromJac(result);
  }

  static EcP256Point add(EcP256Point p1, EcP256Point p2) =>
      _fromJac(_add(_toJac(p1), _toJac(p2)));

  /// Generates a private scalar in [1, n-1] and its public point.
  static EcP256KeyPair generateKeyPair({Uint8List? privateKey}) {
    BigInt d;
    if (privateKey != null) {
      if (privateKey.length != 32) {
        throw const DtlsException('P-256 private key must be 32 bytes');
      }
      d = _bigIntFromBytes(privateKey);
      if (d <= BigInt.zero || d >= n) {
        throw const DtlsException('P-256 private scalar out of range');
      }
    } else {
      while (true) {
        final candidate = _bigIntFromBytes(randomBytes(32));
        if (candidate > BigInt.zero && candidate < n) {
          d = candidate;
          break;
        }
      }
    }
    return EcP256KeyPair(d, multiply(generator, d));
  }

  /// ECDSA P-256 SHA-256 signature of a precomputed 32-byte digest, DER
  /// encoded (used by TLS CertificateVerify which signs the handshake hash).
  static Uint8List signDigest(List<int> digest, BigInt privateKey) {
    if (privateKey <= BigInt.zero || privateKey >= n) {
      throw const DtlsException('P-256 private scalar out of range');
    }
    if (digest.isEmpty) {
      throw const DtlsException('digest must not be empty');
    }
    final z =
        _bigIntFromBytes(digest.length > 32 ? digest.sublist(0, 32) : digest);
    return _signZ(z, privateKey);
  }

  static bool verifyDigest(
    List<int> digest,
    List<int> derSignature,
    EcP256Point publicKey,
  ) {
    if (!isOnCurve(publicKey) || digest.isEmpty) return false;
    final z =
        _bigIntFromBytes(digest.length > 32 ? digest.sublist(0, 32) : digest);
    return _verifyZ(z, derSignature, publicKey);
  }

  /// ECDSA P-256 SHA-256 signature, DER encoded.
  static Uint8List sign(List<int> message, BigInt privateKey) =>
      signDigest(sha256(message), privateKey);

  static bool verify(
    List<int> message,
    List<int> derSignature,
    EcP256Point publicKey,
  ) =>
      verifyDigest(sha256(message), derSignature, publicKey);

  static Uint8List _signZ(BigInt z, BigInt privateKey) {
    while (true) {
      BigInt k;
      while (true) {
        final candidate = _bigIntFromBytes(randomBytes(32));
        if (candidate > BigInt.zero && candidate < n) {
          k = candidate;
          break;
        }
      }
      final rPoint = multiply(generator, k);
      final r = rPoint.x % n;
      if (r == BigInt.zero) continue;
      final s = ((z + r * privateKey) % n) * k.modInverse(n) % n;
      if (s == BigInt.zero) continue;
      return _encodeEcdsaDer(r, s);
    }
  }

  static bool _verifyZ(
    BigInt z,
    List<int> derSignature,
    EcP256Point publicKey,
  ) {
    if (!isOnCurve(publicKey)) return false;
    BigInt r;
    BigInt s;
    try {
      final parsed = _decodeEcdsaDer(derSignature);
      r = parsed.$1;
      s = parsed.$2;
    } on DtlsException {
      return false;
    }
    if (r <= BigInt.zero || r >= n || s <= BigInt.zero || s >= n) {
      return false;
    }
    final w = s.modInverse(n);
    final u1 = (z * w) % n;
    final u2 = (r * w) % n;
    final p1 = multiply(generator, u1);
    final p2 = multiply(publicKey, u2);
    final sum = add(p1, p2);
    if (sum.infinity) return false;
    return sum.x % n == r;
  }

  /// ECDH shared secret: 32-byte big-endian X coordinate.
  static Uint8List computeSharedSecret(
      BigInt privateKey, EcP256Point peerPublic) {
    if (!isOnCurve(peerPublic)) {
      throw const DtlsException('invalid ECDH peer public key');
    }
    final shared = multiply(peerPublic, privateKey);
    if (shared.infinity) {
      throw const DtlsException('ECDH produced point at infinity');
    }
    return _bigIntToBytes(shared.x, 32);
  }

  static Uint8List _encodeEcdsaDer(BigInt r, BigInt s) {
    final rb = _derIntegerBytes(r);
    final sb = _derIntegerBytes(s);
    final body = concatBytes(<List<int>>[_derTlv(0x02, rb), _derTlv(0x02, sb)]);
    return _derTlv(0x30, body);
  }

  static (BigInt, BigInt) _decodeEcdsaDer(List<int> der) {
    final outer = _derRead(der, 0);
    if (outer.tag != 0x30 || outer.end != der.length) {
      throw const DtlsException('invalid ECDSA signature sequence');
    }
    final first = _derRead(der, outer.valueStart);
    if (first.tag != 0x02) {
      throw const DtlsException('invalid ECDSA r INTEGER');
    }
    final second = _derRead(der, first.end);
    if (second.tag != 0x02 || second.end != outer.end) {
      throw const DtlsException('invalid ECDSA s INTEGER');
    }
    final r = _bigIntFromBytes(
      der.sublist(first.valueStart, first.end),
    );
    final s = _bigIntFromBytes(
      der.sublist(second.valueStart, second.end),
    );
    return (r, s);
  }
}

class EcP256KeyPair {
  final BigInt privateKey;
  final EcP256Point publicKey;

  EcP256KeyPair(this.privateKey, this.publicKey);
}

// ---------------------------------------------------------------------------
// Minimal DER helpers and self-signed X.509 ECDSA P-256 certificates
// ---------------------------------------------------------------------------

class _DerElement {
  final int tag;
  final int headerStart;
  final int valueStart;
  final int end;

  const _DerElement(this.tag, this.headerStart, this.valueStart, this.end);

  Uint8List raw(List<int> buffer) =>
      Uint8List.fromList(buffer.sublist(headerStart, end));

  Uint8List value(List<int> buffer) =>
      Uint8List.fromList(buffer.sublist(valueStart, end));
}

Uint8List _derLength(int length) {
  if (length < 0x80) return Uint8List.fromList(<int>[length]);
  if (length <= 0xff) return Uint8List.fromList(<int>[0x81, length]);
  if (length <= 0xffff) {
    return Uint8List.fromList(<int>[0x82, (length >> 8) & 0xff, length & 0xff]);
  }
  if (length <= 0xffffff) {
    return Uint8List.fromList(<int>[
      0x83,
      (length >> 16) & 0xff,
      (length >> 8) & 0xff,
      length & 0xff,
    ]);
  }
  throw const DtlsException('DER length too large');
}

Uint8List _derTlv(int tag, List<int> value) {
  final len = _derLength(value.length);
  final out = Uint8List(1 + len.length + value.length);
  out[0] = tag & 0xff;
  out.setRange(1, 1 + len.length, len);
  out.setRange(1 + len.length, out.length, value);
  return out;
}

Uint8List _derIntegerBytes(BigInt value) {
  if (value.isNegative) {
    throw const DtlsException('negative DER INTEGER not supported');
  }
  if (value == BigInt.zero) return Uint8List.fromList(<int>[0]);
  var bytes = <int>[];
  var v = value;
  while (v > BigInt.zero) {
    bytes.add((v & BigInt.from(0xff)).toInt());
    v = v >> 8;
  }
  final be = bytes.reversed.toList();
  if ((be.first & 0x80) != 0) {
    return Uint8List.fromList(<int>[0, ...be]);
  }
  return Uint8List.fromList(be);
}

Uint8List _derInteger(BigInt value) => _derTlv(0x02, _derIntegerBytes(value));

Uint8List _derOid(List<int> encoded) => _derTlv(0x06, encoded);

_DerElement _derRead(List<int> data, int offset) {
  if (offset + 2 > data.length) {
    throw const DtlsException('truncated DER element');
  }
  final tag = data[offset] & 0xff;
  var length = data[offset + 1] & 0xff;
  var pos = offset + 2;
  if ((length & 0x80) != 0) {
    final count = length & 0x7f;
    if (count == 0 || count > 4 || pos + count > data.length) {
      throw const DtlsException('invalid DER length');
    }
    length = 0;
    for (var i = 0; i < count; i++) {
      length = (length << 8) | (data[pos + i] & 0xff);
    }
    pos += count;
  }
  final end = pos + length;
  if (end > data.length) {
    throw const DtlsException('truncated DER value');
  }
  return _DerElement(tag, offset, pos, end);
}

List<_DerElement> _derChildren(List<int> data, _DerElement parent) {
  final out = <_DerElement>[];
  var offset = parent.valueStart;
  while (offset < parent.end) {
    final child = _derRead(data, offset);
    out.add(child);
    offset = child.end;
  }
  if (offset != parent.end) {
    throw const DtlsException('DER child overflow');
  }
  return out;
}

const List<int> _oidEcdsaWithSha256 = <int>[
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x04,
  0x03,
  0x02,
];
const List<int> _oidEcPublicKey = <int>[
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x02,
  0x01,
];
const List<int> _oidPrime256v1 = <int>[
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x03,
  0x01,
  0x07,
];
const List<int> _oidCommonName = <int>[0x55, 0x04, 0x03];
const List<int> _oidRsaEncryption = <int>[
  0x2a,
  0x86,
  0x48,
  0x86,
  0xf7,
  0x0d,
  0x01,
  0x01,
  0x01,
];
const List<int> _oidSha256WithRsa = <int>[
  0x2a,
  0x86,
  0x48,
  0x86,
  0xf7,
  0x0d,
  0x01,
  0x01,
  0x0b,
];

/// RSA public key parsed from an X.509 SubjectPublicKeyInfo.
///
/// Provides PKCS#1 v1.5 SHA-256 signature verification (used to validate
/// RSA-signed X.509 certificates). RSA key generation and signing are not
/// implemented.
class RsaPublicKey {
  final BigInt modulus;
  final BigInt exponent;

  const RsaPublicKey(this.modulus, this.exponent);

  int get modulusLengthBytes => (modulus.bitLength + 7) >> 3;

  /// PKCS#1 v1.5 SHA-256 verify of [message] with [signature].
  bool verifyPkcs1Sha256(List<int> message, List<int> signature) =>
      verifyPkcs1Digest(sha256(message), signature);

  /// PKCS#1 v1.5 verify of a precomputed SHA-256 [digest].
  bool verifyPkcs1Digest(List<int> digest, List<int> signature) {
    if (digest.length != 32) return false;
    if (exponent <= BigInt.from(3) ||
        (exponent & BigInt.one) == BigInt.zero ||
        modulus <= BigInt.zero) {
      return false;
    }
    final k = modulusLengthBytes;
    if (signature.length != k) return false;
    var s = _bigIntFromBytes(signature);
    if (s >= modulus) return false;
    final m = s.modPow(exponent, modulus);
    final em = _bigIntToBytes(m, k);
    // DigestInfo prefix for SHA-256 (RFC 8017 Section 9.2 notes).
    const prefix = <int>[
      0x30,
      0x31,
      0x30,
      0x0d,
      0x06,
      0x09,
      0x60,
      0x86,
      0x48,
      0x01,
      0x65,
      0x03,
      0x04,
      0x02,
      0x01,
      0x05,
      0x00,
      0x04,
      0x20,
    ];
    final tLen = prefix.length + digest.length;
    if (k < tLen + 11) return false;
    final expected = Uint8List(k);
    expected[0] = 0x00;
    expected[1] = 0x01;
    for (var i = 2; i < k - tLen - 1; i++) {
      expected[i] = 0xff;
    }
    expected[k - tLen - 1] = 0x00;
    expected.setRange(k - tLen, k - digest.length, prefix);
    expected.setRange(k - digest.length, k, digest);
    return constantTimeEquals(em, expected);
  }
}

bool _listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// A generated self-signed ECDSA P-256 certificate and its private key.
class DtlsCertificate {
  final Uint8List der;
  final BigInt privateKey;
  final EcP256Point publicKey;
  final String commonName;

  DtlsCertificate._({
    required this.der,
    required this.privateKey,
    required this.publicKey,
    required this.commonName,
  });

  /// SHA-256 fingerprint formatted for SDP (`sha-256 AA:BB:...`).
  String get fingerprintSha256 => formatDtlsFingerprint(sha256(der));

  /// Generates a self-signed ECDSA P-256 certificate valid 2026-2036.
  ///
  /// [privateKey] may be supplied (32 bytes) for deterministic test fixtures.
  factory DtlsCertificate.generateSelfSigned({
    String commonName = 'rust-browser-webrtc',
    Uint8List? privateKey,
    int serial = 1,
  }) {
    final keyPair = EcP256.generateKeyPair(privateKey: privateKey);
    final signatureAlgorithm = _derTlv(
      0x30,
      _derOid(_oidEcdsaWithSha256),
    );
    final name = _derTlv(
      0x30,
      _derTlv(
        0x31,
        _derTlv(
          0x30,
          concatBytes(<List<int>>[
            _derOid(_oidCommonName),
            _derTlv(0x0c, Uint8List.fromList(commonName.codeUnits)),
          ]),
        ),
      ),
    );
    final validity = _derTlv(
      0x30,
      concatBytes(<List<int>>[
        _derTlv(0x17, Uint8List.fromList('260101000000Z'.codeUnits)),
        _derTlv(0x17, Uint8List.fromList('360101000000Z'.codeUnits)),
      ]),
    );
    final spki = _derTlv(
      0x30,
      concatBytes(<List<int>>[
        _derTlv(
          0x30,
          concatBytes(<List<int>>[
            _derOid(_oidEcPublicKey),
            _derOid(_oidPrime256v1),
          ]),
        ),
        _derTlv(
          0x03,
          concatBytes(<List<int>>[
            <int>[0x00],
            keyPair.publicKey.toUncompressed(),
          ]),
        ),
      ]),
    );
    final tbs = _derTlv(
      0x30,
      concatBytes(<List<int>>[
        _derTlv(0xa0, _derInteger(BigInt.from(2))), // version v3
        _derInteger(BigInt.from(serial)),
        signatureAlgorithm,
        name, // issuer
        validity,
        name, // subject
        spki,
      ]),
    );
    final signature = EcP256.sign(tbs, keyPair.privateKey);
    final signatureValue = _derTlv(
      0x03,
      concatBytes(<List<int>>[
        <int>[0x00],
        signature
      ]),
    );
    final cert = _derTlv(
      0x30,
      concatBytes(<List<int>>[tbs, signatureAlgorithm, signatureValue]),
    );
    return DtlsCertificate._(
      der: cert,
      privateKey: keyPair.privateKey,
      publicKey: keyPair.publicKey,
      commonName: commonName,
    );
  }

  /// Signs a message (used for ServerKeyExchange).
  Uint8List sign(List<int> message) => EcP256.sign(message, privateKey);

  /// Signs a precomputed digest (used for CertificateVerify).
  Uint8List signDigest(List<int> digest) =>
      EcP256.signDigest(digest, privateKey);
}

/// Parsed peer certificate from a DTLS Certificate message.
class DtlsPeerCertificate {
  final List<Uint8List> chain;

  /// P-256 public key for ECDSA certificates (null for RSA certificates).
  final EcP256Point? publicKey;

  /// RSA public key for RSA certificates (null for ECDSA certificates).
  final RsaPublicKey? rsaPublicKey;
  final String? commonName;
  final bool selfSignedSignatureValid;

  DtlsPeerCertificate._({
    required this.chain,
    required this.publicKey,
    required this.rsaPublicKey,
    required this.commonName,
    required this.selfSignedSignatureValid,
  });

  EcP256Point get ecPublicKey {
    final key = publicKey;
    if (key == null) {
      throw const DtlsException(
          'peer certificate does not contain a P-256 key');
    }
    return key;
  }

  bool get isRsa => rsaPublicKey != null;

  Uint8List get der => chain.first;

  String get fingerprintSha256 => formatDtlsFingerprint(sha256(der));

  /// Parses a DER X.509 certificate chain. The leaf must be ECDSA P-256 or
  /// RSA (rsaEncryption) with an ecdsa-with-SHA256 or sha256WithRSAEncryption
  /// self-signature.
  static DtlsPeerCertificate parseChain(List<Uint8List> chain) {
    if (chain.isEmpty) {
      throw const DtlsException('empty certificate chain');
    }
    final parsed = _parseX509(chain.first);
    return DtlsPeerCertificate._(
      chain: <Uint8List>[for (final c in chain) Uint8List.fromList(c)],
      publicKey: parsed.publicKey,
      rsaPublicKey: parsed.rsaPublicKey,
      commonName: parsed.commonName,
      selfSignedSignatureValid: parsed.signatureValid,
    );
  }

  static DtlsPeerCertificate parseDer(List<int> der) {
    final bytes = Uint8List.fromList(der);
    return parseChain(<Uint8List>[bytes]);
  }
}

class _ParsedX509 {
  final EcP256Point? publicKey;
  final RsaPublicKey? rsaPublicKey;
  final String? commonName;
  final bool signatureValid;

  _ParsedX509(
    this.publicKey,
    this.rsaPublicKey,
    this.commonName,
    this.signatureValid,
  );
}

_ParsedX509 _parseX509(Uint8List der) {
  final outer = _derRead(der, 0);
  if (outer.tag != 0x30 || outer.end != der.length) {
    throw const DtlsException('certificate is not a single DER SEQUENCE');
  }
  final top = _derChildren(der, outer);
  if (top.length != 3) {
    throw const DtlsException('certificate must have 3 top-level fields');
  }
  final tbsEl = top[0];
  final sigAlgEl = top[1];
  final sigValEl = top[2];
  if (tbsEl.tag != 0x30 || sigAlgEl.tag != 0x30 || sigValEl.tag != 0x03) {
    throw const DtlsException('malformed certificate structure');
  }
  final sigAlgChildren = _derChildren(der, sigAlgEl);
  if (sigAlgChildren.isEmpty || sigAlgChildren[0].tag != 0x06) {
    throw const DtlsException('malformed certificate signature algorithm');
  }
  final sigAlgOid = sigAlgChildren[0].value(der);
  final bool isEcdsaSig;
  if (_listEquals(sigAlgOid, _oidEcdsaWithSha256)) {
    isEcdsaSig = true;
  } else if (_listEquals(sigAlgOid, _oidSha256WithRsa)) {
    isEcdsaSig = false;
  } else {
    throw const DtlsException(
      'only ecdsa-with-SHA256 and sha256WithRSAEncryption certificates '
      'are supported',
    );
  }
  final sigVal = sigValEl.value(der);
  if (sigVal.length < 2 || sigVal[0] != 0) {
    throw const DtlsException('invalid certificate signature BIT STRING');
  }
  final signatureBytes = sigVal.sublist(1);

  final tbsChildren = _derChildren(der, tbsEl);
  var idx = 0;
  if (tbsChildren.isNotEmpty && tbsChildren[0].tag == 0xa0) {
    idx = 1; // explicit version
  }
  if (tbsChildren.length < idx + 6) {
    throw const DtlsException('truncated TBSCertificate');
  }
  final serialEl = tbsChildren[idx++];
  final tbsSigAlgEl = tbsChildren[idx++];
  final issuerEl = tbsChildren[idx++];
  final validityEl = tbsChildren[idx++];
  final subjectEl = tbsChildren[idx++];
  final spkiEl = tbsChildren[idx];
  if (serialEl.tag != 0x02 ||
      tbsSigAlgEl.tag != 0x30 ||
      issuerEl.tag != 0x30 ||
      validityEl.tag != 0x30 ||
      subjectEl.tag != 0x30 ||
      spkiEl.tag != 0x30) {
    throw const DtlsException('malformed TBSCertificate fields');
  }
  final serialSubjectCn = _extractCommonName(der, subjectEl);

  final spkiChildren = _derChildren(der, spkiEl);
  if (spkiChildren.length != 2 ||
      spkiChildren[0].tag != 0x30 ||
      spkiChildren[1].tag != 0x03) {
    throw const DtlsException('malformed SubjectPublicKeyInfo');
  }
  final algChildren = _derChildren(der, spkiChildren[0]);
  if (algChildren.isEmpty || algChildren[0].tag != 0x06) {
    throw const DtlsException('malformed SubjectPublicKeyInfo algorithm');
  }
  final keyAlgOid = algChildren[0].value(der);
  final pointBits = spkiChildren[1].value(der);
  if (pointBits.isEmpty || pointBits[0] != 0) {
    throw const DtlsException('invalid public key BIT STRING');
  }
  EcP256Point? publicKey;
  RsaPublicKey? rsaPublicKey;
  bool signatureValid;
  if (_listEquals(keyAlgOid, _oidEcPublicKey)) {
    if (!isEcdsaSig ||
        algChildren.length != 2 ||
        algChildren[1].tag != 0x06 ||
        !_listEquals(algChildren[1].value(der), _oidPrime256v1)) {
      throw const DtlsException('only P-256 EC public keys are supported');
    }
    publicKey = EcP256Point.fromUncompressed(pointBits.sublist(1));
    final tbsRaw = tbsEl.raw(der);
    signatureValid = EcP256.verify(tbsRaw, signatureBytes, publicKey);
  } else if (_listEquals(keyAlgOid, _oidRsaEncryption)) {
    if (isEcdsaSig) {
      throw const DtlsException(
        'RSA public key with ECDSA certificate signature is invalid',
      );
    }
    if (algChildren.length > 2 ||
        (algChildren.length == 2 &&
            !(algChildren[1].tag == 0x05 &&
                algChildren[1].value(der).isEmpty))) {
      throw const DtlsException('malformed RSA algorithm identifier');
    }
    rsaPublicKey = _parseRsaPublicKey(pointBits.sublist(1));
    final tbsRaw = tbsEl.raw(der);
    signatureValid = rsaPublicKey.verifyPkcs1Sha256(tbsRaw, signatureBytes);
  } else {
    throw const DtlsException(
      'only P-256 EC and RSA public keys are supported',
    );
  }
  return _ParsedX509(
    publicKey,
    rsaPublicKey,
    serialSubjectCn,
    signatureValid,
  );
}

RsaPublicKey _parseRsaPublicKey(List<int> derBytes) {
  final outer = _derRead(derBytes, 0);
  if (outer.tag != 0x30 || outer.end != derBytes.length) {
    throw const DtlsException('malformed RSAPublicKey sequence');
  }
  final parts = _derChildren(derBytes, outer);
  if (parts.length != 2 || parts[0].tag != 0x02 || parts[1].tag != 0x02) {
    throw const DtlsException('malformed RSAPublicKey fields');
  }
  final modulus = _bigIntFromBytes(parts[0].value(derBytes));
  final exponent = _bigIntFromBytes(parts[1].value(derBytes));
  if (modulus <= BigInt.zero || exponent <= BigInt.zero) {
    throw const DtlsException('invalid RSA public key values');
  }
  return RsaPublicKey(modulus, exponent);
}

String? _extractCommonName(Uint8List der, _DerElement name) {
  for (final rdnSet in _derChildren(der, name)) {
    if (rdnSet.tag != 0x31) continue;
    for (final atv in _derChildren(der, rdnSet)) {
      if (atv.tag != 0x30) continue;
      final parts = _derChildren(der, atv);
      if (parts.length != 2) continue;
      if (parts[0].tag == 0x06 &&
          _listEquals(parts[0].value(der), _oidCommonName) &&
          (parts[1].tag == 0x0c || parts[1].tag == 0x13)) {
        return String.fromCharCodes(parts[1].value(der));
      }
    }
  }
  return null;
}

/// Formats 32 hash bytes as an SDP-compatible fingerprint
/// (`sha-256 AA:BB:...`).
String formatDtlsFingerprint(List<int> hash) {
  final hex = bytesToHex(hash).toUpperCase();
  final parts = <String>[];
  for (var i = 0; i < hex.length; i += 2) {
    parts.add(hex.substring(i, i + 2));
  }
  return 'sha-256 ${parts.join(':')}';
}

/// Extracts the uppercase colon-separated hex from either a raw fingerprint
/// value or a full SDP attribute value (`sha-256 AA:BB...`).
String normalizeDtlsFingerprint(String fingerprint) {
  var value = fingerprint.trim();
  final space = value.lastIndexOf(' ');
  if (space >= 0) value = value.substring(space + 1);
  value = value.replaceAll(':', '').replaceAll(' ', '').toUpperCase();
  return value;
}

// ---------------------------------------------------------------------------
// Pluggable certificate verification
// ---------------------------------------------------------------------------

/// Certificate verification policy for the DTLS handshake peer.
///
/// The engine calls [verify] with the parsed peer certificate before
/// verifying ServerKeyExchange / CertificateVerify signatures and Finished.
abstract class DtlsCertificateVerifier {
  const DtlsCertificateVerifier();

  bool verify(DtlsPeerCertificate certificate, {required DtlsRole role});
}

/// Default fail-closed verifier: rejects every peer certificate.
class DtlsRejectAllCertificateVerifier extends DtlsCertificateVerifier {
  const DtlsRejectAllCertificateVerifier();

  @override
  bool verify(DtlsPeerCertificate certificate, {required DtlsRole role}) =>
      false;
}

/// WebRTC-style certificate pinning: checks the certificate's SHA-256
/// fingerprint against an expected SDP `a=fingerprint:sha-256 ...` value and
/// verifies the self-signature (for self-signed test certificates).
class DtlsFingerprintCertificateVerifier extends DtlsCertificateVerifier {
  final String expectedFingerprint;
  final bool requireSelfSignature;

  const DtlsFingerprintCertificateVerifier(
    this.expectedFingerprint, {
    this.requireSelfSignature = true,
  });

  @override
  bool verify(DtlsPeerCertificate certificate, {required DtlsRole role}) {
    final expected = normalizeDtlsFingerprint(expectedFingerprint);
    final actual = normalizeDtlsFingerprint(certificate.fingerprintSha256);
    if (expected.length != actual.length) return false;
    if (!constantTimeEquals(
      expected.codeUnits,
      actual.codeUnits,
    )) {
      return false;
    }
    if (requireSelfSignature && !certificate.selfSignedSignatureValid) {
      return false;
    }
    return true;
  }
}

/// Explicit insecure test opt-in: accepts any parseable certificate.
/// Never use in production; kept distinct so the default remains fail-closed.
class DtlsInsecureAcceptAnyCertificateVerifier extends DtlsCertificateVerifier {
  const DtlsInsecureAcceptAnyCertificateVerifier();

  @override
  bool verify(DtlsPeerCertificate certificate, {required DtlsRole role}) =>
      true;
}

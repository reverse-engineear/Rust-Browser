// Pure-Dart X.509 certificate parsing, signature verification and TLS 1.3
// certificate chain / CertificateVerify verification.
//
// Implemented without any external packages:
//  - Minimal DER reader and X.509 v1/v3 parser: version, serial, signature
//    algorithm OID, issuer/subject, validity, SubjectPublicKeyInfo
//    (RSA, ECDSA P-256/P-384, Ed25519), extensions basicConstraints,
//    keyUsage, extKeyUsage, subjectAltName (DNS/IP), SKI/AKI.
//  - SHA-384/SHA-512 (SHA-256 comes from quic_crypto.dart).
//  - RSA PKCS#1 v1.5 (SHA-256/384/512), RSA-PSS (SHA-256), ECDSA P-256/P-384
//    over BigInt elliptic-curve arithmetic, and Ed25519 (RFC 8032) over
//    BigInt Edwards curve arithmetic.
//  - PEM/system trust store loading (/etc/ssl/certs/ca-certificates.crt),
//    injectable roots, hostname verification against SAN DNS/IP, chain
//    building leaf -> intermediate -> root with validity, basic constraints,
//    key usage and path-length checks. Fails closed.
//
// This file is exported from tls13_client.dart; it intentionally imports
// tls13_client.dart only for the TLS 1.3 verifier adapter types (the import
// cycle is legal in Dart and all top-level state is lazily initialized).

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'quic_crypto.dart' show constantTimeEquals, sha256;
import 'tls13_client.dart';

// ---------------------------------------------------------------------------
// SHA-384 / SHA-512
// ---------------------------------------------------------------------------

const List<int> _sha512K = <int>[
  0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
  0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
  0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
  0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
  0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
  0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
  0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
  0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
  0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
  0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
  0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
  0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
  0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
  0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
  0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
  0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
  0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
  0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
  0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
  0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
];

const List<int> _sha512Iv = <int>[
  0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b,
  0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f,
  0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
];

const List<int> _sha384Iv = <int>[
  0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17,
  0x152fecd8f70e5939, 0x67332667ffc00b31, 0x8eb44a8768581511,
  0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4,
];

int _rotr64(int x, int n) => (x >>> n) | (x << (64 - n));

Uint8List _sha512Core(List<int> data, List<int> iv, int outputLength) {
  final h = List<int>.from(iv);
  final bitLength = BigInt.from(data.length) * BigInt.from(8);
  final padLength = ((112 - (data.length + 1) % 128) + 128) % 128;
  final total = data.length + 1 + padLength + 16;
  final msg = Uint8List(total);
  msg.setRange(0, data.length, data);
  msg[data.length] = 0x80;
  final lowMask = (BigInt.one << 64) - BigInt.one;
  final low = bitLength & lowMask;
  for (var i = 0; i < 8; i++) {
    msg[total - 1 - i] =
        ((low >> (8 * i)) & BigInt.from(0xff)).toInt();
  }
  // High 64 bits of the 128-bit length are zero for in-memory inputs.
  final w = List<int>.filled(80, 0);
  for (var off = 0; off < total; off += 128) {
    for (var i = 0; i < 16; i++) {
      final o = off + i * 8;
      w[i] = (msg[o] << 56) |
          (msg[o + 1] << 48) |
          (msg[o + 2] << 40) |
          (msg[o + 3] << 32) |
          (msg[o + 4] << 24) |
          (msg[o + 5] << 16) |
          (msg[o + 6] << 8) |
          msg[o + 7];
    }
    for (var i = 16; i < 80; i++) {
      final s0 = _rotr64(w[i - 15], 1) ^
          _rotr64(w[i - 15], 8) ^
          (w[i - 15] >>> 7);
      final s1 = _rotr64(w[i - 2], 19) ^
          _rotr64(w[i - 2], 61) ^
          (w[i - 2] >>> 6);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1);
    }
    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];
    for (var i = 0; i < 80; i++) {
      final s1 = _rotr64(e, 14) ^ _rotr64(e, 18) ^ _rotr64(e, 41);
      final ch = (e & f) ^ ((~e) & g);
      final temp1 = hh + s1 + ch + _sha512K[i] + w[i];
      final s0 = _rotr64(a, 28) ^ _rotr64(a, 34) ^ _rotr64(a, 39);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = s0 + maj;
      hh = g;
      g = f;
      f = e;
      e = d + temp1;
      d = c;
      c = b;
      b = a;
      a = temp1 + temp2;
    }
    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
    h[5] += f;
    h[6] += g;
    h[7] += hh;
  }
  final out = Uint8List(outputLength);
  for (var i = 0; i < 8 && i * 8 < outputLength; i++) {
    final word = h[i];
    for (var j = 0; j < 8 && i * 8 + j < outputLength; j++) {
      out[i * 8 + j] = (word >>> (56 - 8 * j)) & 0xff;
    }
  }
  return out;
}

/// Pure-Dart SHA-512.
Uint8List sha512Hash(List<int> data) => _sha512Core(data, _sha512Iv, 64);

/// Pure-Dart SHA-384.
Uint8List sha384Hash(List<int> data) => _sha512Core(data, _sha384Iv, 48);

// ---------------------------------------------------------------------------
// BigInt helpers
// ---------------------------------------------------------------------------

BigInt _mod(BigInt a, BigInt m) {
  final r = a % m;
  return r.isNegative ? r + m : r;
}

BigInt _modInv(BigInt a, BigInt m) {
  var t = BigInt.zero;
  var newT = BigInt.one;
  var r = m;
  var newR = _mod(a, m);
  while (newR != BigInt.zero) {
    final q = r ~/ newR;
    final tmpT = t - q * newT;
    t = newT;
    newT = tmpT;
    final tmpR = r - q * newR;
    r = newR;
    newR = tmpR;
  }
  if (r != BigInt.one) {
    throw const FormatException('Value is not invertible');
  }
  return _mod(t, m);
}

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b & 0xff);
  }
  return result;
}

BigInt _leBytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    result = (result << 8) | BigInt.from(bytes[i] & 0xff);
  }
  return result;
}

Uint8List _bigIntToFixedBytes(BigInt value, int length) {
  if (value.isNegative) throw const FormatException('Negative integer');
  final out = Uint8List(length);
  var v = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v >>= 8;
  }
  if (v != BigInt.zero) {
    throw const FormatException('Integer does not fit in requested length');
  }
  return out;
}

// ---------------------------------------------------------------------------
// Minimal DER parser
// ---------------------------------------------------------------------------

class _DerElement {
  final int tag;
  final Uint8List value;
  final Uint8List raw;
  const _DerElement(this.tag, this.value, this.raw);

  bool get isConstructed => (tag & 0x20) != 0;
  _DerReader get reader => _DerReader(value);
}

class _DerReader {
  final Uint8List _data;
  int _offset = 0;

  _DerReader(this._data);

  bool get isDone => _offset >= _data.length;
  int get remaining => _data.length - _offset;
  Uint8List get bytes => _data;
  int get offset => _offset;

  _DerElement readElement() {
    if (_offset >= _data.length) {
      throw const FormatException('DER: unexpected end of input');
    }
    final start = _offset;
    var tag = _data[_offset++];
    if ((tag & 0x1f) == 0x1f) {
      // High-tag-number form (rare in X.509).
      var high = 0;
      var b = 0;
      do {
        if (_offset >= _data.length) {
          throw const FormatException('DER: truncated high tag');
        }
        b = _data[_offset++];
        high = (high << 7) | (b & 0x7f);
        if (high > 0x3fffffff) {
          throw const FormatException('DER: tag too large');
        }
      } while ((b & 0x80) != 0);
      tag = (tag & 0xe0) | 0x1f;
    }
    if (_offset >= _data.length) {
      throw const FormatException('DER: missing length');
    }
    final lengthByte = _data[_offset++];
    int length;
    if ((lengthByte & 0x80) == 0) {
      length = lengthByte;
    } else {
      final count = lengthByte & 0x7f;
      if (count == 0 || count > 4) {
        throw const FormatException('DER: unsupported length encoding');
      }
      if (_offset + count > _data.length) {
        throw const FormatException('DER: truncated length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | _data[_offset++];
      }
      if (length < 0x80) {
        throw const FormatException('DER: non-minimal length');
      }
    }
    if (length < 0 || _offset + length > _data.length) {
      throw const FormatException('DER: length exceeds input');
    }
    final value = Uint8List.fromList(_data.sublist(_offset, _offset + length));
    _offset += length;
    final raw = Uint8List.fromList(_data.sublist(start, _offset));
    return _DerElement(tag, value, raw);
  }

  List<_DerElement> readAll() {
    final out = <_DerElement>[];
    while (!isDone) {
      out.add(readElement());
    }
    return out;
  }

  void expectDone() {
    if (!isDone) {
      throw const FormatException('DER: trailing data');
    }
  }
}

String _decodeOid(Uint8List bytes) {
  if (bytes.isEmpty) {
    throw const FormatException('DER: empty OID');
  }
  final parts = <int>[];
  var value = 0;
  var started = false;
  for (final b in bytes) {
    if (!started && b == 0x80) {
      throw const FormatException('DER: non-minimal OID subidentifier');
    }
    started = true;
    value = (value << 7) | (b & 0x7f);
    if ((b & 0x80) == 0) {
      parts.add(value);
      value = 0;
      started = false;
    }
  }
  if (started) {
    throw const FormatException('DER: truncated OID');
  }
  if (parts.isEmpty) {
    throw const FormatException('DER: empty OID');
  }
  final first = parts.first;
  final out = <String>[];
  if (first < 40) {
    out.add('0');
    out.add('$first');
  } else if (first < 80) {
    out.add('1');
    out.add('${first - 40}');
  } else {
    out.add('2');
    out.add('${first - 80}');
  }
  for (var i = 1; i < parts.length; i++) {
    out.add('${parts[i]}');
  }
  return out.join('.');
}

BigInt _decodeDerInteger(_DerElement element, {bool allowNegative = false}) {
  if (element.tag != 0x02 || element.value.isEmpty) {
    throw const FormatException('DER: expected INTEGER');
  }
  if (!allowNegative && (element.value[0] & 0x80) != 0) {
    throw const FormatException('DER: negative INTEGER where positive expected');
  }
  return _bytesToBigInt(element.value);
}

String _decodeDirectoryString(_DerElement el) {
  switch (el.tag) {
    case 0x0c: // UTF8String
    case 0x13: // PrintableString
    case 0x16: // IA5String
    case 0x1a: // VisibleString
      return utf8.decode(el.value, allowMalformed: true);
    case 0x14: // TeletexString
    case 0x1e: // BMPString (not decoded; fallback)
      return latin1.decode(el.value, allowInvalid: true);
    default:
      return latin1.decode(el.value, allowInvalid: true);
  }
}

// ---------------------------------------------------------------------------
// X.509 names
// ---------------------------------------------------------------------------

class X509Name {
  final Uint8List raw;
  final Map<String, List<String>> attributes;
  final String formatted;

  const X509Name({
    required this.raw,
    required this.attributes,
    required this.formatted,
  });

  String? get commonName {
    final values = attributes['CN'] ?? attributes['2.5.4.3'];
    return values == null || values.isEmpty ? null : values.first;
  }

  String? get organization {
    final values = attributes['O'] ?? attributes['2.5.4.10'];
    return values == null || values.isEmpty ? null : values.first;
  }

  bool matches(X509Name other) {
    if (constantTimeEquals(raw, other.raw)) return true;
    return formatted.toLowerCase() == other.formatted.toLowerCase();
  }

  static X509Name parse(_DerElement element) {
    if (element.tag != 0x30) {
      throw const FormatException('X.509 name is not a SEQUENCE');
    }
    final attributes = <String, List<String>>{};
    final display = <String>[];
    final reader = element.reader;
    while (!reader.isDone) {
      final rdn = reader.readElement();
      if (rdn.tag != 0x31) {
        throw const FormatException('X.509 RDN is not a SET');
      }
      final rdnReader = rdn.reader;
      while (!rdnReader.isDone) {
        final atv = rdnReader.readElement();
        if (atv.tag != 0x30) {
          throw const FormatException('X.509 attribute is not a SEQUENCE');
        }
        final atvReader = atv.reader;
        final oidEl = atvReader.readElement();
        if (oidEl.tag != 0x06) {
          throw const FormatException('X.509 attribute type is not an OID');
        }
        final oid = _decodeOid(oidEl.value);
        final valueEl = atvReader.readElement();
        atvReader.expectDone();
        final value = _decodeDirectoryString(valueEl);
        attributes.putIfAbsent(oid, () => <String>[]).add(value);
        final short = _nameShortName(oid);
        display.add('$short=$value');
      }
    }
    return X509Name(
      raw: Uint8List.fromList(element.raw),
      attributes: attributes,
      formatted: display.join(', '),
    );
  }

  static String _nameShortName(String oid) {
    switch (oid) {
      case '2.5.4.3':
        return 'CN';
      case '2.5.4.6':
        return 'C';
      case '2.5.4.7':
        return 'L';
      case '2.5.4.8':
        return 'ST';
      case '2.5.4.10':
        return 'O';
      case '2.5.4.11':
        return 'OU';
      default:
        return oid;
    }
  }
}

// ---------------------------------------------------------------------------
// Public keys and signature algorithms
// ---------------------------------------------------------------------------

enum X509PublicKeyType { rsa, ecP256, ecP384, ed25519, unsupported }

class X509PublicKey {
  final X509PublicKeyType type;
  final BigInt? rsaModulus;
  final BigInt? rsaExponent;
  final BigInt? ecX;
  final BigInt? ecY;
  final Uint8List? rawKey;

  /// Raw DER SubjectPublicKeyInfo when this key was parsed from DER/PEM.
  final Uint8List? spkiDer;

  const X509PublicKey({
    required this.type,
    this.rsaModulus,
    this.rsaExponent,
    this.ecX,
    this.ecY,
    this.rawKey,
    this.spkiDer,
  });

  int? get rsaModulusBits => rsaModulus?.bitLength;
}

enum X509SignatureAlgorithm {
  rsaPkcs1Sha256,
  rsaPkcs1Sha384,
  rsaPkcs1Sha512,
  ecdsaSha256,
  ecdsaSha384,
  ecdsaSha512,
  ed25519,
  unknown,
}

const String _oidRsaEncryption = '1.2.840.113549.1.1.1';
const String _oidEcPublicKey = '1.2.840.10045.2.1';
const String _oidCurveP256 = '1.2.840.10045.3.1.7';
const String _oidCurveP384 = '1.3.132.0.34';
const String _oidEd25519 = '1.3.101.112';

const String oidServerAuth = '1.3.6.1.5.5.7.3.1';
const String oidAnyExtendedKeyUsage = '2.5.29.37.0';

const String _oidBasicConstraints = '2.5.29.19';
const String _oidKeyUsage = '2.5.29.15';
const String _oidExtKeyUsage = '2.5.29.37';
const String _oidSubjectAltName = '2.5.29.17';
const String _oidSubjectKeyIdentifier = '2.5.29.14';
const String _oidAuthorityKeyIdentifier = '2.5.29.35';

X509SignatureAlgorithm _signatureAlgorithmFromOid(String oid) {
  switch (oid) {
    case '1.2.840.113549.1.1.11':
      return X509SignatureAlgorithm.rsaPkcs1Sha256;
    case '1.2.840.113549.1.1.12':
      return X509SignatureAlgorithm.rsaPkcs1Sha384;
    case '1.2.840.113549.1.1.13':
      return X509SignatureAlgorithm.rsaPkcs1Sha512;
    case '1.2.840.10045.4.3.2':
      return X509SignatureAlgorithm.ecdsaSha256;
    case '1.2.840.10045.4.3.3':
      return X509SignatureAlgorithm.ecdsaSha384;
    case '1.2.840.10045.4.3.4':
      return X509SignatureAlgorithm.ecdsaSha512;
    case _oidEd25519:
      return X509SignatureAlgorithm.ed25519;
    default:
      return X509SignatureAlgorithm.unknown;
  }
}

Uint8List _digestForAlgorithm(
  X509SignatureAlgorithm alg,
  List<int> message,
) {
  switch (alg) {
    case X509SignatureAlgorithm.rsaPkcs1Sha256:
    case X509SignatureAlgorithm.ecdsaSha256:
      return sha256(message);
    case X509SignatureAlgorithm.rsaPkcs1Sha384:
    case X509SignatureAlgorithm.ecdsaSha384:
      return sha384Hash(message);
    case X509SignatureAlgorithm.rsaPkcs1Sha512:
    case X509SignatureAlgorithm.ecdsaSha512:
      return sha512Hash(message);
    case X509SignatureAlgorithm.ed25519:
      return Uint8List(0);
    case X509SignatureAlgorithm.unknown:
      throw const FormatException('Unsupported certificate signature algorithm');
  }
}

// DigestInfo prefixes (RFC 8017).
const List<int> _sha256DigestInfoPrefix = <int>[
  0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03,
  0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
];
const List<int> _sha384DigestInfoPrefix = <int>[
  0x30, 0x41, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03,
  0x04, 0x02, 0x02, 0x05, 0x00, 0x04, 0x30,
];
const List<int> _sha512DigestInfoPrefix = <int>[
  0x30, 0x51, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03,
  0x04, 0x02, 0x03, 0x05, 0x00, 0x04, 0x40,
];

bool _rsaPkcs1Verify(
  BigInt n,
  BigInt e,
  Uint8List digest,
  List<int> digestInfoPrefix,
  List<int> signature,
) {
  if (signature.isEmpty) return false;
  final k = (n.bitLength + 7) ~/ 8;
  if (k < 64 || signature.length > k) return false;
  final s = _bytesToBigInt(signature);
  if (s >= n) return false;
  final m = s.modPow(e, n);
  final em = _bigIntToFixedBytes(m, k);
  final t = <int>[...digestInfoPrefix, ...digest];
  final psLength = k - t.length - 3;
  if (psLength < 8) return false;
  final expected = Uint8List(k);
  expected[0] = 0x00;
  expected[1] = 0x01;
  expected.fillRange(2, 2 + psLength, 0xff);
  expected[2 + psLength] = 0x00;
  expected.setRange(3 + psLength, k, t);
  return constantTimeEquals(em, expected);
}

Uint8List _mgf1(
  Uint8List seed,
  int length,
  Uint8List Function(List<int>) hash,
  int hashLength,
) {
  final out = Uint8List(length);
  var offset = 0;
  var counter = 0;
  while (offset < length) {
    final input = Uint8List(seed.length + 4);
    input.setRange(0, seed.length, seed);
    input[seed.length] = (counter >>> 24) & 0xff;
    input[seed.length + 1] = (counter >>> 16) & 0xff;
    input[seed.length + 2] = (counter >>> 8) & 0xff;
    input[seed.length + 3] = counter & 0xff;
    final block = hash(input);
    final take = math.min(hashLength, length - offset);
    out.setRange(offset, offset + take, block);
    offset += take;
    counter++;
  }
  return out;
}

bool _rsaPssSha256Verify(
  BigInt n,
  BigInt e,
  Uint8List message,
  List<int> signature, {
  int saltLength = 32,
}) {
  try {
    if (signature.isEmpty) return false;
    final modBits = n.bitLength;
    if (modBits < 512) return false;
    final k = (modBits + 7) ~/ 8;
    if (signature.length > k) return false;
    final s = _bytesToBigInt(signature);
    if (s >= n) return false;
    final m = s.modPow(e, n);
    final emBits = modBits - 1;
    final emLen = (emBits + 7) ~/ 8;
    final em = _bigIntToFixedBytes(m, emLen);
    final hLen = 32;
    if (emLen < hLen + saltLength + 2) return false;
    if (em[emLen - 1] != 0xbc) return false;
    final dbLen = emLen - hLen - 1;
    final maskedDb = em.sublist(0, dbLen);
    final h = em.sublist(dbLen, dbLen + hLen);
    final unusedBits = 8 * emLen - emBits;
    if (unusedBits > 0) {
      final mask = 0xff >>> unusedBits;
      if ((maskedDb[0] & (~mask & 0xff)) != 0) return false;
    }
    final dbMask = _mgf1(h, dbLen, sha256, hLen);
    for (var i = 0; i < dbLen; i++) {
      maskedDb[i] ^= dbMask[i];
    }
    if (unusedBits > 0) {
      maskedDb[0] &= 0xff >>> unusedBits;
    }
    final psLength = dbLen - saltLength - 1;
    for (var i = 0; i < psLength; i++) {
      if (maskedDb[i] != 0) return false;
    }
    if (maskedDb[psLength] != 0x01) return false;
    final salt = maskedDb.sublist(psLength + 1);
    final mHash = sha256(message);
    final mPrime = Uint8List(8 + hLen + saltLength);
    mPrime.setRange(8, 8 + hLen, mHash);
    mPrime.setRange(8 + hLen, 8 + hLen + saltLength, salt);
    final hPrime = sha256(mPrime);
    return constantTimeEquals(h, hPrime);
  } catch (_) {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Elliptic curves: ECDSA P-256 / P-384
// ---------------------------------------------------------------------------

class _EcCurve {
  final BigInt p;
  final BigInt a;
  final BigInt b;
  final BigInt n;
  final BigInt gx;
  final BigInt gy;
  final int byteLength;

  const _EcCurve({
    required this.p,
    required this.a,
    required this.b,
    required this.n,
    required this.gx,
    required this.gy,
    required this.byteLength,
  });
}

final _EcCurve _p256 = _EcCurve(
  p: BigInt.parse(
      'FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF',
      radix: 16),
  a: BigInt.parse(
          'FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC',
          radix: 16),
  b: BigInt.parse(
      '5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B',
      radix: 16),
  n: BigInt.parse(
      'FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551',
      radix: 16),
  gx: BigInt.parse(
      '6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296',
      radix: 16),
  gy: BigInt.parse(
      '4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5',
      radix: 16),
  byteLength: 32,
);

final _EcCurve _p384 = _EcCurve(
  p: BigInt.parse(
      'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFE'
      'FFFFFFFF0000000000000000FFFFFFFF',
      radix: 16),
  a: BigInt.parse(
          'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFE'
          'FFFFFFFF0000000000000000FFFFFFFC',
          radix: 16),
  b: BigInt.parse(
      'B3312FA7E23EE7E4988E056BE3F82D19181D9C6EFE8141120314088F5013875A'
      'C656398D8A2ED19D2A85C8EDD3EC2AEF',
      radix: 16),
  n: BigInt.parse(
      'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFC7634D81F4372DDF'
      '581A0DB248B0A77AECEC196ACCC52973',
      radix: 16),
  gx: BigInt.parse(
      'AA87CA22BE8B05378EB1C71EF320AD746E1D3B628BA79B9859F741E082542A38'
      '5502F25DBF55296C3A545E3872760AB7',
      radix: 16),
  gy: BigInt.parse(
      '3617DE4A96262C6F5D9E98BF9292DC29F8F41DBD289A147CE9DA3113B5F0B8C0'
      '0A60B1CE1D7E819D7A431D7C90EA0C',
      radix: 16),
  byteLength: 48,
);

class _EcPoint {
  final BigInt x;
  final BigInt y;
  const _EcPoint(this.x, this.y);
}

_EcPoint? _ecAdd(_EcCurve c, _EcPoint? p1, _EcPoint? p2) {
  if (p1 == null) return p2;
  if (p2 == null) return p1;
  if (p1.x == p2.x) {
    if (_mod(p1.y + p2.y, c.p) == BigInt.zero) return null;
    final numerator = _mod(BigInt.from(3) * p1.x * p1.x + c.a, c.p);
    final denominator = _mod(BigInt.two * p1.y, c.p);
    final lambda = _mod(numerator * _modInv(denominator, c.p), c.p);
    final x3 = _mod(lambda * lambda - BigInt.two * p1.x, c.p);
    final y3 = _mod(lambda * (p1.x - x3) - p1.y, c.p);
    return _EcPoint(x3, y3);
  }
  final numerator = _mod(p2.y - p1.y, c.p);
  final denominator = _mod(p2.x - p1.x, c.p);
  final lambda = _mod(numerator * _modInv(denominator, c.p), c.p);
  final x3 = _mod(lambda * lambda - p1.x - p2.x, c.p);
  final y3 = _mod(lambda * (p1.x - x3) - p1.y, c.p);
  return _EcPoint(x3, y3);
}

_EcPoint? _ecMul(_EcCurve c, BigInt scalar, _EcPoint? point) {
  if (point == null) return null;
  var k = _mod(scalar, c.n);
  if (k == BigInt.zero) return null;
  _EcPoint? result;
  _EcPoint? addend = point;
  while (k > BigInt.zero) {
    if (k.isOdd) result = _ecAdd(c, result, addend);
    addend = _ecAdd(c, addend, addend);
    k >>= 1;
  }
  return result;
}

bool _ecPointOnCurve(_EcCurve c, BigInt x, BigInt y) {
  if (x.isNegative || y.isNegative || x >= c.p || y >= c.p) return false;
  final left = _mod(y * y, c.p);
  final right = _mod(x * x * x + c.a * x + c.b, c.p);
  return left == right;
}

(BigInt, BigInt) _decodeEcdsaSignature(Uint8List der) {
  final root = _DerReader(der).readElement();
  if (!_derReaderIsDone(der, root)) {
    throw const FormatException('ECDSA signature has trailing data');
  }
  if (root.tag != 0x30) {
    throw const FormatException('ECDSA signature is not a SEQUENCE');
  }
  final reader = root.reader;
  final rEl = reader.readElement();
  final sEl = reader.readElement();
  reader.expectDone();
  final r = _decodeDerInteger(rEl);
  final s = _decodeDerInteger(sEl);
  return (r, s);
}

bool _derReaderIsDone(Uint8List der, _DerElement root) => root.raw.length == der.length;

bool _ecdsaVerify(
  _EcCurve curve,
  Uint8List digest,
  Uint8List signatureDer,
  BigInt qx,
  BigInt qy,
) {
  try {
    final (r, s) = _decodeEcdsaSignature(signatureDer);
    if (r <= BigInt.zero || r >= curve.n) return false;
    if (s <= BigInt.zero || s >= curve.n) return false;
    if (!_ecPointOnCurve(curve, qx, qy)) return false;
    var z = _bytesToBigInt(digest);
    final excess = digest.length - curve.byteLength;
    if (excess > 0) {
      z >>= 8 * excess;
    }
    final w = _modInv(s, curve.n);
    final u1 = _mod(z * w, curve.n);
    final u2 = _mod(r * w, curve.n);
    final p1 = _ecMul(curve, u1, _EcPoint(curve.gx, curve.gy));
    final p2 = _ecMul(curve, u2, _EcPoint(qx, qy));
    final sum = _ecAdd(curve, p1, p2);
    if (sum == null) return false;
    return _mod(sum.x, curve.n) == r;
  } catch (_) {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Ed25519 (RFC 8032)
// ---------------------------------------------------------------------------

final BigInt _edP = (BigInt.one << 255) - BigInt.from(19);
final BigInt _edL = (BigInt.one << 252) +
    BigInt.parse('27742317777372353535851937790883648493');
final BigInt _edD =
    _mod(-BigInt.from(121665) * _modInv(BigInt.from(121666), _edP), _edP);

final BigInt _edBaseX = BigInt.parse(
    '15112221349535400772501151409588531511454012693041857206046113283949847762202');
final BigInt _edBaseY = BigInt.parse(
    '46316835694926478169428394003475163141307993866256225615783033603165251855960');

class _EdPoint {
  final BigInt x;
  final BigInt y;
  final BigInt z;
  final BigInt t;
  const _EdPoint(this.x, this.y, this.z, this.t);
}

final _EdPoint _edIdentity =
    _EdPoint(BigInt.zero, BigInt.one, BigInt.one, BigInt.zero);
final _EdPoint _edBasePoint =
    _EdPoint(_edBaseX, _edBaseY, BigInt.one, _mod(_edBaseX * _edBaseY, _edP));

_EdPoint _edAdd(_EdPoint p1, _EdPoint p2) {
  final a = _mod((p1.y - p1.x) * (p2.y - p2.x), _edP);
  final b = _mod((p1.y + p1.x) * (p2.y + p2.x), _edP);
  final c = _mod(BigInt.two * _edD * p1.t * p2.t, _edP);
  final d = _mod(BigInt.two * p1.z * p2.z, _edP);
  final e = _mod(b - a, _edP);
  final f = _mod(d - c, _edP);
  final g = _mod(d + c, _edP);
  final h = _mod(b + a, _edP);
  return _EdPoint(
    _mod(e * f, _edP),
    _mod(g * h, _edP),
    _mod(f * g, _edP),
    _mod(e * h, _edP),
  );
}

_EdPoint _edMul(BigInt scalar, _EdPoint point) {
  var result = _edIdentity;
  var addend = point;
  var k = scalar;
  while (k > BigInt.zero) {
    if (k.isOdd) result = _edAdd(result, addend);
    addend = _edAdd(addend, addend);
    k >>= 1;
  }
  return result;
}

bool _edEquals(_EdPoint p1, _EdPoint p2) {
  return _mod(p1.x * p2.z, _edP) == _mod(p2.x * p1.z, _edP) &&
      _mod(p1.y * p2.z, _edP) == _mod(p2.y * p1.z, _edP);
}

_EdPoint? _edDecodePoint(Uint8List bytes) {
  if (bytes.length != 32) return null;
  final sign = (bytes[31] >> 7) & 1;
  final yBytes = Uint8List.fromList(bytes);
  yBytes[31] &= 0x7f;
  final y = _leBytesToBigInt(yBytes);
  if (y >= _edP) return null;
  final y2 = _mod(y * y, _edP);
  final u = _mod(y2 - BigInt.one, _edP);
  final v = _mod(_edD * y2 + BigInt.one, _edP);
  final x2 = _mod(u * _modInv(v, _edP), _edP);
  BigInt x = x2.modPow((_edP + BigInt.from(3)) >> 3, _edP);
  if (_mod(x * x, _edP) != x2) {
    final sqrtMinusOne = BigInt.two.modPow((_edP - BigInt.one) >> 2, _edP);
    x = _mod(x * sqrtMinusOne, _edP);
    if (_mod(x * x, _edP) != x2) return null;
  }
  if (x == BigInt.zero && sign == 1) return null;
  if ((x & BigInt.one).toInt() != sign) {
    x = _edP - x;
  }
  return _EdPoint(x, y, BigInt.one, _mod(x * y, _edP));
}

bool _ed25519Verify(
  Uint8List publicKey,
  List<int> signature,
  List<int> message,
) {
  try {
    if (publicKey.length != 32 || signature.length != 64) return false;
    final a = _edDecodePoint(publicKey);
    if (a == null) return false;
    final rBytes = Uint8List.fromList(signature.sublist(0, 32));
    final r = _edDecodePoint(rBytes);
    if (r == null) return false;
    final s = _leBytesToBigInt(signature.sublist(32, 64));
    if (s >= _edL) return false;
    final hBytes = sha512Hash(<int>[
      ...rBytes,
      ...publicKey,
      ...message,
    ]);
    final h = _leBytesToBigInt(hBytes) % _edL;
    final lhs = _edMul(s, _edBasePoint);
    final rhs = _edAdd(r, _edMul(h, a));
    return _edEquals(lhs, rhs);
  } catch (_) {
    return false;
  }
}

// ---------------------------------------------------------------------------
// X.509 certificate
// ---------------------------------------------------------------------------

class X509Certificate {
  final Uint8List der;
  final int version;
  final List<int> serialNumber;
  final String signatureAlgorithmOid;
  final X509SignatureAlgorithm signatureAlgorithm;
  final X509Name issuer;
  final X509Name subject;
  final DateTime notBefore;
  final DateTime notAfter;
  final X509PublicKey publicKey;
  final bool hasBasicConstraints;
  final bool isCertificateAuthority;
  final int? pathLengthConstraint;
  final Set<String> keyUsage;
  final Set<String> extendedKeyUsage;
  final List<String> dnsNames;
  final List<String> ipAddresses;
  final Uint8List? subjectKeyIdentifier;
  final Uint8List? authorityKeyIdentifier;
  final Uint8List tbsCertificate;
  final Uint8List signatureValue;
  final List<String> criticalExtensions;

  /// Raw DER SubjectPublicKeyInfo (`SEQUENCE`) from the certificate.
  final Uint8List subjectPublicKeyInfo;

  /// Raw public key bits from the SubjectPublicKeyInfo BIT STRING (without
  /// the unused-bits prefix byte). OCSP CertID issuerKeyHash hashes this.
  final Uint8List subjectPublicKey;

  X509Certificate._({
    required this.der,
    required this.version,
    required this.serialNumber,
    required this.signatureAlgorithmOid,
    required this.signatureAlgorithm,
    required this.issuer,
    required this.subject,
    required this.notBefore,
    required this.notAfter,
    required this.publicKey,
    required this.hasBasicConstraints,
    required this.isCertificateAuthority,
    required this.pathLengthConstraint,
    required this.keyUsage,
    required this.extendedKeyUsage,
    required this.dnsNames,
    required this.ipAddresses,
    required this.subjectKeyIdentifier,
    required this.authorityKeyIdentifier,
    required this.tbsCertificate,
    required this.signatureValue,
    required this.criticalExtensions,
    required this.subjectPublicKeyInfo,
    required this.subjectPublicKey,
  });

  bool get hasKeyUsage => keyUsage.isNotEmpty;
  bool get hasExtendedKeyUsage => extendedKeyUsage.isNotEmpty;

  String get serialNumberHex =>
      serialNumber.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  bool isValidAt(DateTime now, {Duration skew = Duration.zero}) {
    return !now.isBefore(notBefore.subtract(skew)) &&
        !now.isAfter(notAfter.add(skew));
  }

  /// Verifies this certificate's signature using [issuer]'s public key.
  bool verifySignatureBy(X509Certificate issuer) {
    return _verifyWithPublicKey(
      issuer.publicKey,
      signatureAlgorithm,
      tbsCertificate,
      signatureValue,
    );
  }

  /// Checks whether [host] is authorized by a subjectAltName dNSName or
  /// iPAddress entry. IP literals require an IP SAN; DNS names support a
  /// single left-most wildcard label (`*.example.com`).
  bool matchesHostname(String host) {
    var normalized = host.trim().toLowerCase();
    if (normalized.startsWith('[') && normalized.endsWith(']')) {
      normalized = normalized.substring(1, normalized.length - 1);
    }
    if (normalized.endsWith('.')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.isEmpty) return false;
    final parsedIp = InternetAddress.tryParse(normalized);
    if (parsedIp != null) {
      final canonical = parsedIp.address.toLowerCase();
      for (final ip in ipAddresses) {
        if (ip.toLowerCase() == canonical) return true;
      }
      return false;
    }
    for (final dns in dnsNames) {
      if (_dnsNameMatches(dns.toLowerCase(), normalized)) return true;
    }
    return false;
  }

  static bool _dnsNameMatches(String pattern, String host) {
    if (pattern.isEmpty || host.isEmpty) return false;
    if (pattern.endsWith('.')) {
      pattern = pattern.substring(0, pattern.length - 1);
    }
    if (!pattern.contains('*')) {
      return pattern == host;
    }
    if (!pattern.startsWith('*.') || pattern.indexOf('*', 1) != -1) {
      return false;
    }
    final suffix = pattern.substring(1); // ".example.com"
    if (!host.endsWith(suffix)) return false;
    if (host.length <= suffix.length) return false;
    final label = host.substring(0, host.length - suffix.length);
    return label.isNotEmpty && !label.contains('.');
  }

  static X509Certificate parse(List<int> derBytes) {
    final der = Uint8List.fromList(derBytes);
    final top = _DerReader(der).readElement();
    if (top.raw.length != der.length) {
      throw const FormatException('X.509 certificate has trailing data');
    }
    if (top.tag != 0x30) {
      throw const FormatException('X.509 certificate is not a SEQUENCE');
    }
    final outer = top.reader;
    final tbsEl = outer.readElement();
    final sigAlgEl = outer.readElement();
    final sigValEl = outer.readElement();
    outer.expectDone();
    if (tbsEl.tag != 0x30) {
      throw const FormatException('TBSCertificate is not a SEQUENCE');
    }
    if (sigAlgEl.tag != 0x30) {
      throw const FormatException('signatureAlgorithm is not a SEQUENCE');
    }
    if (sigValEl.tag != 0x03 || sigValEl.value.isEmpty) {
      throw const FormatException('signatureValue is not a BIT STRING');
    }
    final unusedBits = sigValEl.value[0];
    if (unusedBits > 7) {
      throw const FormatException('Invalid signature BIT STRING padding');
    }
    final signatureValue = Uint8List.fromList(sigValEl.value.sublist(1));

    final algReader = sigAlgEl.reader;
    final algOidEl = algReader.readElement();
    if (algOidEl.tag != 0x06) {
      throw const FormatException('signatureAlgorithm OID missing');
    }
    final signatureAlgorithmOid = _decodeOid(algOidEl.value);

    final tbsReader = tbsEl.reader;
    var version = 1;
    if (!tbsReader.isDone && tbsReader.bytes.isNotEmpty) {
      // Peek version tag [0] EXPLICIT (0xA0).
      if (tbsReader.bytes[tbsReader.offset] == 0xa0) {
        final versionEl = tbsReader.readElement();
        final vr = versionEl.reader;
        final vEl = vr.readElement();
        vr.expectDone();
        final v = _decodeDerInteger(vEl);
        version = v.toInt() + 1;
      }
    }
    final serialEl = tbsReader.readElement();
    if (serialEl.tag != 0x02 || serialEl.value.isEmpty) {
      throw const FormatException('serialNumber missing');
    }
    var serial = serialEl.value;
    if (serial.length > 1 && serial[0] == 0) {
      serial = serial.sublist(1);
    }
    final serialNumber = List<int>.unmodifiable(serial);

    final tbsSigAlgEl = tbsReader.readElement();
    if (tbsSigAlgEl.tag != 0x30) {
      throw const FormatException('TBSCertificate signature missing');
    }
    final tbsSigReader = tbsSigAlgEl.reader;
    final tbsSigOidEl = tbsSigReader.readElement();
    if (tbsSigOidEl.tag != 0x06) {
      throw const FormatException('TBSCertificate signature OID missing');
    }
    final tbsSigOid = _decodeOid(tbsSigOidEl.value);
    if (tbsSigOid != signatureAlgorithmOid) {
      throw const FormatException(
          'TBSCertificate signature algorithm does not match outer algorithm');
    }

    final issuerEl = tbsReader.readElement();
    final issuer = X509Name.parse(issuerEl);

    final validityEl = tbsReader.readElement();
    if (validityEl.tag != 0x30) {
      throw const FormatException('validity is not a SEQUENCE');
    }
    final validityReader = validityEl.reader;
    final notBeforeEl = validityReader.readElement();
    final notAfterEl = validityReader.readElement();
    validityReader.expectDone();
    final notBefore = _parseX509Time(notBeforeEl);
    final notAfter = _parseX509Time(notAfterEl);

    final subjectEl = tbsReader.readElement();
    final subject = X509Name.parse(subjectEl);

    final spkiEl = tbsReader.readElement();
    if (spkiEl.tag != 0x30) {
      throw const FormatException('subjectPublicKeyInfo is not a SEQUENCE');
    }
    final publicKey = _parseSubjectPublicKeyInfo(spkiEl);
    Uint8List subjectPublicKeyBits = Uint8List(0);
    {
      final spkiReader = spkiEl.reader;
      spkiReader.readElement(); // AlgorithmIdentifier
      final keyEl = spkiReader.readElement();
      if (keyEl.tag == 0x03 && keyEl.value.isNotEmpty) {
        subjectPublicKeyBits = Uint8List.fromList(keyEl.value.sublist(1));
      }
    }

    var hasBasicConstraints = false;
    var isCa = false;
    int? pathLen;
    final keyUsage = <String>{};
    final extKeyUsage = <String>{};
    final dnsNames = <String>[];
    final ipAddresses = <String>[];
    Uint8List? ski;
    Uint8List? aki;
    final criticalExtensions = <String>[];

    while (!tbsReader.isDone) {
      final el = tbsReader.readElement();
      if (el.tag == 0x81 || el.tag == 0x82) {
        // issuerUniqueID / subjectUniqueID
        continue;
      }
      if (el.tag == 0xa3) {
        final extSeqEl = el.reader.readElement();
        if (extSeqEl.tag != 0x30) {
          throw const FormatException('extensions is not a SEQUENCE');
        }
        final extReader = extSeqEl.reader;
        while (!extReader.isDone) {
          final extEl = extReader.readElement();
          if (extEl.tag != 0x30) {
            throw const FormatException('Extension is not a SEQUENCE');
          }
          final r = extEl.reader;
          final oidEl = r.readElement();
          if (oidEl.tag != 0x06) {
            throw const FormatException('Extension OID missing');
          }
          final oid = _decodeOid(oidEl.value);
          var critical = false;
          var next = r.readElement();
          if (next.tag == 0x01) {
            critical = next.value.isNotEmpty && next.value[0] != 0;
            next = r.readElement();
          }
          if (next.tag != 0x04) {
            throw const FormatException('Extension value is not an OCTET STRING');
          }
          r.expectDone();
          if (critical) criticalExtensions.add(oid);
          final extValue = Uint8List.fromList(next.value);
          if (oid == _oidBasicConstraints) {
            hasBasicConstraints = true;
            final bc = _DerReader(extValue).readElement();
            if (bc.tag != 0x30) {
              throw const FormatException('basicConstraints is not a SEQUENCE');
            }
            final br = bc.reader;
            if (!br.isDone && br.bytes.isNotEmpty && br.bytes[br.offset] == 0x01) {
              final caEl = br.readElement();
              isCa = caEl.value.isNotEmpty && caEl.value[0] != 0;
            }
            if (!br.isDone) {
              final pathEl = br.readElement();
              pathLen = _decodeDerInteger(pathEl).toInt();
            }
            br.expectDone();
          } else if (oid == _oidKeyUsage) {
            final bs = _DerReader(extValue).readElement();
            if (bs.tag != 0x03 || bs.value.isEmpty) {
              throw const FormatException('keyUsage is not a BIT STRING');
            }
            final bits = bs.value.sublist(1);
            const names = <String>[
              'digitalSignature',
              'nonRepudiation',
              'keyEncipherment',
              'dataEncipherment',
              'keyAgreement',
              'keyCertSign',
              'cRLSign',
              'encipherOnly',
              'decipherOnly',
            ];
            for (var i = 0; i < names.length; i++) {
              final byteIndex = i >> 3;
              if (byteIndex >= bits.length) break;
              final mask = 0x80 >> (i & 7);
              if ((bits[byteIndex] & mask) != 0) {
                keyUsage.add(names[i]);
              }
            }
          } else if (oid == _oidExtKeyUsage) {
            final seq = _DerReader(extValue).readElement();
            if (seq.tag != 0x30) {
              throw const FormatException('extKeyUsage is not a SEQUENCE');
            }
            final er = seq.reader;
            while (!er.isDone) {
              final o = er.readElement();
              if (o.tag != 0x06) {
                throw const FormatException('extKeyUsage entry is not an OID');
              }
              extKeyUsage.add(_decodeOid(o.value));
            }
          } else if (oid == _oidSubjectAltName) {
            final seq = _DerReader(extValue).readElement();
            if (seq.tag != 0x30) {
              throw const FormatException('subjectAltName is not a SEQUENCE');
            }
            final sr = seq.reader;
            while (!sr.isDone) {
              final gn = sr.readElement();
              if (gn.tag == 0x82) {
                dnsNames.add(utf8.decode(gn.value, allowMalformed: true));
              } else if (gn.tag == 0x87) {
                if (gn.value.length == 4) {
                  ipAddresses.add(InternetAddress.fromRawAddress(
                    gn.value,
                    type: InternetAddressType.IPv4,
                  ).address);
                } else if (gn.value.length == 16) {
                  ipAddresses.add(InternetAddress.fromRawAddress(
                    gn.value,
                    type: InternetAddressType.IPv6,
                  ).address);
                }
              }
            }
          } else if (oid == _oidSubjectKeyIdentifier) {
            final octet = _DerReader(extValue).readElement();
            if (octet.tag != 0x04) {
              throw const FormatException('SKI is not an OCTET STRING');
            }
            ski = Uint8List.fromList(octet.value);
          } else if (oid == _oidAuthorityKeyIdentifier) {
            final seq = _DerReader(extValue).readElement();
            if (seq.tag != 0x30) {
              throw const FormatException('AKI is not a SEQUENCE');
            }
            final ar = seq.reader;
            while (!ar.isDone) {
              final child = ar.readElement();
              if (child.tag == 0x80) {
                aki = Uint8List.fromList(child.value);
              }
            }
          }
        }
      }
    }

    final signatureAlgorithm = _signatureAlgorithmFromOid(signatureAlgorithmOid);
    return X509Certificate._(
      der: der,
      version: version,
      serialNumber: serialNumber,
      signatureAlgorithmOid: signatureAlgorithmOid,
      signatureAlgorithm: signatureAlgorithm,
      issuer: issuer,
      subject: subject,
      notBefore: notBefore,
      notAfter: notAfter,
      publicKey: publicKey,
      hasBasicConstraints: hasBasicConstraints,
      isCertificateAuthority: isCa,
      pathLengthConstraint: pathLen,
      keyUsage: Set<String>.unmodifiable(keyUsage),
      extendedKeyUsage: Set<String>.unmodifiable(extKeyUsage),
      dnsNames: List<String>.unmodifiable(dnsNames),
      ipAddresses: List<String>.unmodifiable(ipAddresses),
      subjectKeyIdentifier: ski,
      authorityKeyIdentifier: aki,
      tbsCertificate: Uint8List.fromList(tbsEl.raw),
      signatureValue: signatureValue,
      criticalExtensions: List<String>.unmodifiable(criticalExtensions),
      subjectPublicKeyInfo: Uint8List.fromList(spkiEl.raw),
      subjectPublicKey: subjectPublicKeyBits,
    );
  }

  static List<X509Certificate> parsePem(String pem) {
    final out = <X509Certificate>[];
    final re = RegExp(
      r'-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----',
    );
    for (final match in re.allMatches(pem)) {
      final body = match.group(1)!.replaceAll(RegExp(r'\s+'), '');
      if (body.isEmpty) continue;
      out.add(X509Certificate.parse(base64Decode(body)));
    }
    return out;
  }

  static DateTime _parseX509Time(_DerElement el) {
    final text = latin1.decode(el.value).trim();
    if (el.tag == 0x17) {
      final m = RegExp(r'^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
          .firstMatch(text);
      if (m == null) {
        throw FormatException('Invalid UTCTime "$text"');
      }
      var year = int.parse(m.group(1)!);
      year += year >= 50 ? 1900 : 2000;
      return DateTime.utc(
        year,
        int.parse(m.group(2)!),
        int.parse(m.group(3)!),
        int.parse(m.group(4)!),
        int.parse(m.group(5)!),
        int.parse(m.group(6)!),
      );
    }
    if (el.tag == 0x18) {
      final m = RegExp(r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})'
              r'(?:\.(\d+))?Z$')
          .firstMatch(text);
      if (m == null) {
        throw FormatException('Invalid GeneralizedTime "$text"');
      }
      return DateTime.utc(
        int.parse(m.group(1)!),
        int.parse(m.group(2)!),
        int.parse(m.group(3)!),
        int.parse(m.group(4)!),
        int.parse(m.group(5)!),
        int.parse(m.group(6)!),
      );
    }
    throw const FormatException('Time is neither UTCTime nor GeneralizedTime');
  }

  static X509PublicKey _parseSubjectPublicKeyInfo(_DerElement spki) {
    final r = spki.reader;
    final algEl = r.readElement();
    final keyEl = r.readElement();
    r.expectDone();
    if (algEl.tag != 0x30) {
      throw const FormatException('SubjectPublicKeyInfo algorithm invalid');
    }
    if (keyEl.tag != 0x03 || keyEl.value.isEmpty) {
      throw const FormatException('SubjectPublicKeyInfo key invalid');
    }
    final algReader = algEl.reader;
    final oidEl = algReader.readElement();
    if (oidEl.tag != 0x06) {
      throw const FormatException('SubjectPublicKeyInfo algorithm OID missing');
    }
    final oid = _decodeOid(oidEl.value);
    _DerElement? params;
    if (!algReader.isDone) {
      params = algReader.readElement();
    }
    final keyBits = keyEl.value.sublist(1);
    if (oid == _oidRsaEncryption) {
      final rs = _DerReader(keyBits).readElement();
      if (rs.tag != 0x30) {
        throw const FormatException('RSAPublicKey is not a SEQUENCE');
      }
      final rr = rs.reader;
      final nEl = rr.readElement();
      final eEl = rr.readElement();
      rr.expectDone();
      final n = _decodeDerInteger(nEl);
      final e = _decodeDerInteger(eEl);
      if (n <= BigInt.zero || e <= BigInt.one) {
        throw const FormatException('Invalid RSA public key');
      }
      return X509PublicKey(
        type: X509PublicKeyType.rsa,
        rsaModulus: n,
        rsaExponent: e,
        spkiDer: Uint8List.fromList(spki.raw),
      );
    }
    if (oid == _oidEcPublicKey) {
      if (params == null || params.tag != 0x06) {
        return X509PublicKey(
          type: X509PublicKeyType.unsupported,
          rawKey: Uint8List.fromList(keyBits),
          spkiDer: Uint8List.fromList(spki.raw),
        );
      }
      final curveOid = _decodeOid(params.value);
      X509PublicKeyType type;
      int coordinateLength;
      if (curveOid == _oidCurveP256) {
        type = X509PublicKeyType.ecP256;
        coordinateLength = 32;
      } else if (curveOid == _oidCurveP384) {
        type = X509PublicKeyType.ecP384;
        coordinateLength = 48;
      } else {
        return X509PublicKey(
          type: X509PublicKeyType.unsupported,
          rawKey: Uint8List.fromList(keyBits),
          spkiDer: Uint8List.fromList(spki.raw),
        );
      }
      if (keyBits.length != 1 + 2 * coordinateLength || keyBits[0] != 0x04) {
        throw const FormatException('Unsupported EC point encoding');
      }
      final x = _bytesToBigInt(keyBits.sublist(1, 1 + coordinateLength));
      final y = _bytesToBigInt(
          keyBits.sublist(1 + coordinateLength, 1 + 2 * coordinateLength));
      return X509PublicKey(
        type: type,
        ecX: x,
        ecY: y,
        rawKey: Uint8List.fromList(keyBits),
        spkiDer: Uint8List.fromList(spki.raw),
      );
    }
    if (oid == _oidEd25519) {
      if (keyBits.length != 32) {
        throw const FormatException('Invalid Ed25519 public key length');
      }
      return X509PublicKey(
        type: X509PublicKeyType.ed25519,
        rawKey: Uint8List.fromList(keyBits),
        spkiDer: Uint8List.fromList(spki.raw),
      );
    }
    return X509PublicKey(
      type: X509PublicKeyType.unsupported,
      rawKey: Uint8List.fromList(keyBits),
      spkiDer: Uint8List.fromList(spki.raw),
    );
  }
}

bool _verifyWithPublicKey(
  X509PublicKey key,
  X509SignatureAlgorithm alg,
  Uint8List message,
  Uint8List signature,
) {
  try {
    if (alg == X509SignatureAlgorithm.unknown) return false;
    if (alg == X509SignatureAlgorithm.ed25519) {
      if (key.type != X509PublicKeyType.ed25519 || key.rawKey == null) {
        return false;
      }
      return _ed25519Verify(key.rawKey!, signature, message);
    }
    final digest = _digestForAlgorithm(alg, message);
    switch (alg) {
      case X509SignatureAlgorithm.rsaPkcs1Sha256:
        if (key.type != X509PublicKeyType.rsa) return false;
        return _rsaPkcs1Verify(key.rsaModulus!, key.rsaExponent!, digest,
            _sha256DigestInfoPrefix, signature);
      case X509SignatureAlgorithm.rsaPkcs1Sha384:
        if (key.type != X509PublicKeyType.rsa) return false;
        return _rsaPkcs1Verify(key.rsaModulus!, key.rsaExponent!, digest,
            _sha384DigestInfoPrefix, signature);
      case X509SignatureAlgorithm.rsaPkcs1Sha512:
        if (key.type != X509PublicKeyType.rsa) return false;
        return _rsaPkcs1Verify(key.rsaModulus!, key.rsaExponent!, digest,
            _sha512DigestInfoPrefix, signature);
      case X509SignatureAlgorithm.ecdsaSha256:
        if (key.type == X509PublicKeyType.ecP256) {
          return _ecdsaVerify(
              _p256, digest, signature, key.ecX!, key.ecY!);
        }
        if (key.type == X509PublicKeyType.ecP384) {
          return _ecdsaVerify(
              _p384, digest, signature, key.ecX!, key.ecY!);
        }
        return false;
      case X509SignatureAlgorithm.ecdsaSha384:
        if (key.type == X509PublicKeyType.ecP256) {
          return _ecdsaVerify(
              _p256, digest, signature, key.ecX!, key.ecY!);
        }
        if (key.type == X509PublicKeyType.ecP384) {
          return _ecdsaVerify(
              _p384, digest, signature, key.ecX!, key.ecY!);
        }
        return false;
      case X509SignatureAlgorithm.ecdsaSha512:
        if (key.type == X509PublicKeyType.ecP256) {
          return _ecdsaVerify(
              _p256, digest, signature, key.ecX!, key.ecY!);
        }
        if (key.type == X509PublicKeyType.ecP384) {
          return _ecdsaVerify(
              _p384, digest, signature, key.ecX!, key.ecY!);
        }
        return false;
      default:
        return false;
    }
  } catch (_) {
    return false;
  }
}

/// Parses a DER-encoded SubjectPublicKeyInfo (for example from a CT log key
/// or OCSP responder key). Throws [FormatException] when malformed.
X509PublicKey parseX509PublicKeyFromSpki(List<int> spkiDer) {
  final der = Uint8List.fromList(spkiDer);
  final top = _DerReader(der).readElement();
  if (top.tag != 0x30 || top.raw.length != der.length) {
    throw const FormatException('Invalid SubjectPublicKeyInfo DER');
  }
  return X509Certificate._parseSubjectPublicKeyInfo(top);
}

/// Parses a PEM `PUBLIC KEY` (SubjectPublicKeyInfo) block.
X509PublicKey parseX509PublicKeyPem(String pem) {
  final re = RegExp(
    r'-----BEGIN PUBLIC KEY-----([\s\S]*?)-----END PUBLIC KEY-----',
  );
  final match = re.firstMatch(pem);
  if (match == null) {
    throw const FormatException('PEM PUBLIC KEY block not found');
  }
  final body = match.group(1)!.replaceAll(RegExp(r'\s+'), '');
  if (body.isEmpty) {
    throw const FormatException('Empty PEM PUBLIC KEY block');
  }
  return parseX509PublicKeyFromSpki(base64Decode(body));
}

/// Verifies [signature] over [message] with [key] using [algorithm]. Never
/// throws for malformed signatures; returns false instead.
bool verifyX509SignatureWithAlgorithm(
  X509PublicKey key,
  X509SignatureAlgorithm algorithm,
  List<int> message,
  List<int> signature,
) {
  return _verifyWithPublicKey(
    key,
    algorithm,
    Uint8List.fromList(message),
    Uint8List.fromList(signature),
  );
}

/// Verifies [signature] over [message] with [key] using the signature
/// algorithm identified by [algorithmOid] (for example
/// `1.2.840.113549.1.1.11` for sha256WithRSAEncryption). Returns false for
/// unknown algorithms or invalid signatures.
bool verifyX509Signature(
  X509PublicKey key,
  String algorithmOid,
  List<int> message,
  List<int> signature,
) {
  final algorithm = _signatureAlgorithmFromOid(algorithmOid);
  if (algorithm == X509SignatureAlgorithm.unknown) return false;
  return verifyX509SignatureWithAlgorithm(
    key,
    algorithm,
    message,
    signature,
  );
}

// ---------------------------------------------------------------------------
// Trust store
// ---------------------------------------------------------------------------

class X509TrustStore {
  final List<X509Certificate> roots;
  final Map<String, List<X509Certificate>> _bySubject;
  final Set<String> _derKeys;

  X509TrustStore(Iterable<X509Certificate> certificates)
      : roots = List<X509Certificate>.unmodifiable(certificates),
        _bySubject = <String, List<X509Certificate>>{},
        _derKeys = <String>{} {
    final bySubject = <String, List<X509Certificate>>{};
    final derKeys = <String>{};
    for (final cert in roots) {
      final subjectKey = base64Encode(cert.subject.raw);
      bySubject.putIfAbsent(subjectKey, () => <X509Certificate>[]).add(cert);
      derKeys.add(base64Encode(cert.der));
    }
    _bySubject.addAll(bySubject);
    _derKeys.addAll(derKeys);
  }

  /// Parses PEM-encoded certificates. When [ignoreInvalid] is true malformed
  /// or unsupported entries are skipped (used for large system bundles).
  factory X509TrustStore.fromPem(String pem, {bool ignoreInvalid = false}) {
    final re = RegExp(
      r'-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----',
    );
    final certs = <X509Certificate>[];
    for (final match in re.allMatches(pem)) {
      final body = match.group(1)!.replaceAll(RegExp(r'\s+'), '');
      if (body.isEmpty) continue;
      try {
        certs.add(X509Certificate.parse(base64Decode(body)));
      } catch (_) {
        if (!ignoreInvalid) rethrow;
      }
    }
    return X509TrustStore(certs);
  }

  factory X509TrustStore.fromDerList(Iterable<List<int>> ders) {
    return X509TrustStore(ders.map(X509Certificate.parse));
  }

  /// Loads the system trust store from [path] (Debian/Ubuntu bundle format).
  factory X509TrustStore.system({
    String path = '/etc/ssl/certs/ca-certificates.crt',
  }) {
    final file = File(path);
    if (!file.existsSync()) {
      return X509TrustStore(const <X509Certificate>[]);
    }
    return X509TrustStore.fromPem(file.readAsStringSync(), ignoreInvalid: true);
  }

  bool containsDer(List<int> der) => _derKeys.contains(base64Encode(der));

  bool containsCertificate(X509Certificate cert) =>
      _derKeys.contains(base64Encode(cert.der));

  List<X509Certificate> findBySubject(X509Name name) {
    final exact = _bySubject[base64Encode(name.raw)];
    if (exact != null) return exact;
    return roots.where((c) => c.subject.formatted == name.formatted).toList();
  }
}

// ---------------------------------------------------------------------------
// TLS 1.3 certificate / CertificateVerify verifier
// ---------------------------------------------------------------------------

const int _tls13RsaPkcs1Sha256 = 0x0401;
const int _tls13EcdsaSecp256r1Sha256 = 0x0403;
const int _tls13EcdsaSecp384r1Sha384 = 0x0503;
const int _tls13RsaPssRsaeSha256 = 0x0804;
const int _tls13Ed25519 = 0x0807;

/// Pure-Dart verifier for TLS 1.3 certificate chains and CertificateVerify.
///
/// The verifier fails closed: any parse, hostname, validity, chain, key usage
/// or signature failure throws [Tls13CertificateException] (chain validation)
/// or returns false (CertificateVerify / raw signature checks).
class TlsCertificateVerifier {
  static const String defaultTrustStorePath =
      '/etc/ssl/certs/ca-certificates.crt';

  final X509TrustStore? _trustStore;
  X509TrustStore? _resolvedTrustStore;
  final String trustStorePath;
  final DateTime Function() clock;
  final Duration validitySkew;
  final int maxChainDepth;

  TlsCertificateVerifier({
    X509TrustStore? trustStore,
    List<X509Certificate>? roots,
    this.trustStorePath = defaultTrustStorePath,
    DateTime Function()? clock,
    this.validitySkew = Duration.zero,
    this.maxChainDepth = 8,
  })  : assert(trustStore == null || roots == null,
            'Specify either trustStore or roots, not both'),
        _trustStore =
            trustStore ?? (roots != null ? X509TrustStore(roots) : null),
        clock = clock ?? DateTime.now;

  /// Loads the system trust store and behaves like [SystemCertificateVerifier].
  factory TlsCertificateVerifier.system({
    X509TrustStore? trustStore,
    List<X509Certificate>? roots,
    String trustStorePath = defaultTrustStorePath,
    DateTime Function()? clock,
    Duration validitySkew = Duration.zero,
    int maxChainDepth = 8,
  }) =>
      SystemCertificateVerifier(
        trustStore: trustStore,
        roots: roots,
        trustStorePath: trustStorePath,
        clock: clock,
        validitySkew: validitySkew,
        maxChainDepth: maxChainDepth,
      );

  /// Loads roots from [trustStorePath] (default system CA bundle) on demand.
  X509TrustStore get trustStore {
    final explicit = _trustStore;
    if (explicit != null) return explicit;
    final cached = _resolvedTrustStore;
    if (cached != null) return cached;
    final loaded = trustStorePath == defaultTrustStorePath
        ? _SystemTrustCache.load(trustStorePath)
        : X509TrustStore.system(path: trustStorePath);
    _resolvedTrustStore = loaded;
    return loaded;
  }

  /// Validates [certificateChain] (leaf first) for [serverName] against the
  /// trust store. Returns the parsed leaf certificate.
  X509Certificate validateChain(
    String serverName,
    List<Uint8List> certificateChain, {
    DateTime? now,
  }) {
    if (certificateChain.isEmpty) {
      throw const Tls13CertificateException(
          'Certificate validation failed: server sent no certificate');
    }
    final parsed = <X509Certificate>[];
    for (var i = 0; i < certificateChain.length; i++) {
      try {
        parsed.add(X509Certificate.parse(certificateChain[i]));
      } catch (e) {
        throw Tls13CertificateException(
            'Certificate validation failed: malformed X.509 certificate at '
            'index $i: $e');
      }
    }
    final leaf = parsed.first;
    final at = now ?? clock();
    if (!leaf.matchesHostname(serverName)) {
      throw Tls13CertificateException(
          'Certificate hostname mismatch: "${leaf.subject.formatted}" is not '
          'valid for "$serverName"');
    }
    _checkValidity(leaf, at, 'leaf certificate');
    if (leaf.keyUsage.isNotEmpty && !leaf.keyUsage.contains('digitalSignature')) {
      throw Tls13CertificateException(
          'Certificate validation failed: leaf keyUsage does not permit '
          'digitalSignature');
    }
    if (leaf.extendedKeyUsage.isNotEmpty &&
        !leaf.extendedKeyUsage.contains(oidServerAuth) &&
        !leaf.extendedKeyUsage.contains(oidAnyExtendedKeyUsage)) {
      throw const Tls13CertificateException(
          'Certificate validation failed: leaf extKeyUsage does not permit '
          'serverAuth');
    }
    if (parsed.length > maxChainDepth + 1) {
      throw Tls13CertificateException(
          'Certificate validation failed: chain depth exceeds $maxChainDepth');
    }
    final store = trustStore;
    final path = _buildPath(
      current: leaf,
      intermediates: parsed.sublist(1),
      store: store,
      at: at,
      path: <X509Certificate>[leaf],
      depth: 0,
    );
    if (path == null) {
      throw Tls13CertificateException(
          'Certificate validation failed: no trusted issuer chain found for '
          '"${leaf.subject.formatted}"');
    }
    return leaf;
  }

  void _checkValidity(X509Certificate cert, DateTime now, String label) {
    if (now.isBefore(cert.notBefore.subtract(validitySkew))) {
      throw Tls13CertificateException(
          'Certificate validation failed: $label not valid before '
          '${cert.notBefore.toIso8601String()}');
    }
    if (now.isAfter(cert.notAfter.add(validitySkew))) {
      throw Tls13CertificateException(
          'Certificate validation failed: $label expired at '
          '${cert.notAfter.toIso8601String()}');
    }
  }

  bool _issuerMatches(X509Certificate child, X509Certificate issuer) {
    if (!child.issuer.matches(issuer.subject)) return false;
    final aki = child.authorityKeyIdentifier;
    final ski = issuer.subjectKeyIdentifier;
    if (aki != null && ski != null && !constantTimeEquals(aki, ski)) {
      return false;
    }
    return true;
  }

  bool _canIssue(X509Certificate candidate, int intermediatesBelow) {
    if (!candidate.hasBasicConstraints || !candidate.isCertificateAuthority) {
      return false;
    }
    if (candidate.keyUsage.isNotEmpty &&
        !candidate.keyUsage.contains('keyCertSign')) {
      return false;
    }
    final pathLen = candidate.pathLengthConstraint;
    if (pathLen != null && intermediatesBelow > pathLen) {
      return false;
    }
    return true;
  }

  List<X509Certificate>? _buildPath({
    required X509Certificate current,
    required List<X509Certificate> intermediates,
    required X509TrustStore store,
    required DateTime at,
    required List<X509Certificate> path,
    required int depth,
  }) {
    if (depth > maxChainDepth) return null;
    // Leaf itself is a trust anchor (exact DER).
    if (depth == 0 && store.containsCertificate(current)) {
      return path;
    }
    final seen = <String>{for (final c in path) base64Encode(c.der)};
    final candidates = <X509Certificate>[];
    final candidateKeys = <String>{};
    for (final cert in intermediates) {
      final key = base64Encode(cert.der);
      if (seen.contains(key) || candidateKeys.contains(key)) continue;
      if (_issuerMatches(current, cert)) {
        candidates.add(cert);
        candidateKeys.add(key);
      }
    }
    for (final root in store.findBySubject(current.issuer)) {
      final key = base64Encode(root.der);
      if (seen.contains(key) || candidateKeys.contains(key)) continue;
      if (_issuerMatches(current, root)) {
        candidates.add(root);
        candidateKeys.add(key);
      }
    }
    for (final candidate in candidates) {
      try {
        _checkValidity(candidate, at, 'issuer certificate');
      } catch (_) {
        continue;
      }
      final intermediatesBelow = path.length - 1;
      if (!_canIssue(candidate, intermediatesBelow)) continue;
      if (!current.verifySignatureBy(candidate)) continue;
      final nextPath = <X509Certificate>[...path, candidate];
      if (store.containsCertificate(candidate)) {
        return nextPath;
      }
      final remaining = intermediates
          .where((c) => !constantTimeEquals(c.der, candidate.der))
          .toList(growable: false);
      final result = _buildPath(
        current: candidate,
        intermediates: remaining,
        store: store,
        at: at,
        path: nextPath,
        depth: depth + 1,
      );
      if (result != null) return result;
    }
    return null;
  }

  /// Validates the TLS 1.3 Certificate message's chain.
  Future<void> validateCertificate(Tls13CertificateInfo info) async {
    try {
      validateChain(info.serverName, info.certificateChain);
    } on Tls13CertificateException {
      rethrow;
    } catch (e) {
      throw Tls13CertificateException(
          'Certificate validation failed: $e');
    }
  }

  /// Verifies a CertificateVerify signature against the leaf certificate.
  bool verifyCertificateVerifySignature({
    required int signatureScheme,
    required List<int> signature,
    required List<int> signedContent,
    required List<Uint8List> certificateChain,
  }) {
    if (certificateChain.isEmpty) return false;
    try {
      final leaf = X509Certificate.parse(certificateChain.first);
      return verifySignatureWithLeaf(
        publicKey: leaf.publicKey,
        signatureScheme: signatureScheme,
        signature: signature,
        signedContent: signedContent,
      );
    } catch (_) {
      return false;
    }
  }

  bool verifySignatureWithLeaf({
    required X509PublicKey publicKey,
    required int signatureScheme,
    required List<int> signature,
    required List<int> signedContent,
  }) {
    try {
      final sig = Uint8List.fromList(signature);
      switch (signatureScheme) {
        case _tls13EcdsaSecp256r1Sha256:
          if (publicKey.type != X509PublicKeyType.ecP256) return false;
          final digest = sha256(signedContent);
          return _ecdsaVerify(
              _p256, digest, sig, publicKey.ecX!, publicKey.ecY!);
        case _tls13EcdsaSecp384r1Sha384:
          if (publicKey.type != X509PublicKeyType.ecP384) return false;
          final digest = sha384Hash(signedContent);
          return _ecdsaVerify(
              _p384, digest, sig, publicKey.ecX!, publicKey.ecY!);
        case _tls13RsaPssRsaeSha256:
          if (publicKey.type != X509PublicKeyType.rsa) return false;
          return _rsaPssSha256Verify(publicKey.rsaModulus!,
              publicKey.rsaExponent!, Uint8List.fromList(signedContent), sig);
        case _tls13RsaPkcs1Sha256:
          if (publicKey.type != X509PublicKeyType.rsa) return false;
          final digest = sha256(signedContent);
          return _rsaPkcs1Verify(publicKey.rsaModulus!, publicKey.rsaExponent!,
              digest, _sha256DigestInfoPrefix, sig);
        case _tls13Ed25519:
          if (publicKey.type != X509PublicKeyType.ed25519 ||
              publicKey.rawKey == null) {
            return false;
          }
          return _ed25519Verify(publicKey.rawKey!, sig, signedContent);
        default:
          return false;
      }
    } catch (_) {
      return false;
    }
  }

  /// Convenience: verifies a signature using a leaf DER certificate.
  bool verifySignature({
    required int signatureScheme,
    required List<int> signature,
    required List<int> signedContent,
    required List<int> leafCertificateDer,
  }) {
    try {
      final leaf = X509Certificate.parse(leafCertificateDer);
      return verifySignatureWithLeaf(
        publicKey: leaf.publicKey,
        signatureScheme: signatureScheme,
        signature: signature,
        signedContent: signedContent,
      );
    } catch (_) {
      return false;
    }
  }

  /// Signature verifier adapter matching [Tls13SignatureVerifier].
  Future<bool> verifyCertificateVerify(Tls13CertificateVerifyInfo info) async {
    return verifyCertificateVerifySignature(
      signatureScheme: info.signatureScheme,
      signature: info.signature,
      signedContent: info.signedContent,
      certificateChain: info.certificateChain,
    );
  }
}

/// Verifier that loads system roots from `/etc/ssl/certs/ca-certificates.crt`
/// (or an injected [trustStore] / path). This is the default verifier wired
/// into [Tls13QuicHandshakeProvider].
class SystemCertificateVerifier extends TlsCertificateVerifier {
  static const String defaultTrustStorePath =
      TlsCertificateVerifier.defaultTrustStorePath;

  SystemCertificateVerifier({
    super.trustStore,
    super.roots,
    super.trustStorePath,
    super.clock,
    super.validitySkew,
    super.maxChainDepth,
  });

  static final SystemCertificateVerifier defaultInstance =
      SystemCertificateVerifier();
}

class _SystemTrustCache {
  static X509TrustStore? _cached;
  static String? _cachedPath;

  static X509TrustStore load(String path) {
    if (_cached != null && _cachedPath == path) return _cached!;
    final store = X509TrustStore.system(path: path);
    _cached = store;
    _cachedPath = path;
    return store;
  }
}


// Self-contained cryptographic primitives for the WebRTC transport stack.
//
// Nothing here imports the HTTP/3 crypto implementation so the WebRTC
// subsystem can evolve and be tested independently. Implemented:
//   - SHA-1 (FIPS 180-4) and HMAC-SHA-1 (RFC 2104)
//   - SHA-256 (FIPS 180-4) and HMAC-SHA-256 (RFC 4231)
//   - MD5 (RFC 1321), used only for STUN long-term credential keys
//   - CRC-32 (IEEE 802.3), used by STUN FINGERPRINT
//   - AES-128 block encryption/decryption (FIPS-197), raw AES-128 counter
//     mode, and AES-128-CBC encrypt/decrypt
//   - constant-time comparison and small byte-buffer helpers about which
//     STUN / ICE / SDP / SRTP / DTLS are built
//
// The primitives are verified against published vectors (RFC 2202, RFC 4231,
// FIPS 180-4, RFC 1321, FIPS-197, NIST SP 800-38A, RFC 3711 Appendix B) in
// `test/webrtc_transport_test.dart` and `test/dtls_handshake_test.dart`.

import 'dart:math';
import 'dart:typed_data';

/// Error thrown for malformed binary input to a WebRTC protocol codec.
class WebRtcProtocolException implements Exception {
  final String message;
  const WebRtcProtocolException(this.message);

  @override
  String toString() => 'WebRtcProtocolException: $message';
}

/// Constant-time comparison of two byte sequences.
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= (a[i] ^ b[i]) & 0xff;
  }
  return diff == 0;
}

Uint8List concatBytes(List<List<int>> parts) {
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

int readU16(List<int> b, int o) => ((b[o] & 0xff) << 8) | (b[o + 1] & 0xff);

int readU16Le(List<int> b, int o) => (b[o] & 0xff) | ((b[o + 1] & 0xff) << 8);

int readU24(List<int> b, int o) =>
    ((b[o] & 0xff) << 16) | ((b[o + 1] & 0xff) << 8) | (b[o + 2] & 0xff);

int readU32(List<int> b, int o) =>
    ((b[o] & 0xff) << 24) |
    ((b[o + 1] & 0xff) << 16) |
    ((b[o + 2] & 0xff) << 8) |
    (b[o + 3] & 0xff);

int readU32Le(List<int> b, int o) =>
    (b[o] & 0xff) |
    ((b[o + 1] & 0xff) << 8) |
    ((b[o + 2] & 0xff) << 16) |
    ((b[o + 3] & 0xff) << 24);

int readU48(List<int> b, int o) =>
    readU16(b, o) * 0x100000000 + readU32(b, o + 2);

int readU64(List<int> b, int o) =>
    readU32(b, o) * 0x100000000 + readU32(b, o + 4);

void writeU16(Uint8List b, int o, int v) {
  b[o] = (v >>> 8) & 0xff;
  b[o + 1] = v & 0xff;
}

void writeU16Le(Uint8List b, int o, int v) {
  b[o] = v & 0xff;
  b[o + 1] = (v >>> 8) & 0xff;
}

void writeU24(Uint8List b, int o, int v) {
  b[o] = (v >>> 16) & 0xff;
  b[o + 1] = (v >>> 8) & 0xff;
  b[o + 2] = v & 0xff;
}

void writeU32(Uint8List b, int o, int v) {
  b[o] = (v >>> 24) & 0xff;
  b[o + 1] = (v >>> 16) & 0xff;
  b[o + 2] = (v >>> 8) & 0xff;
  b[o + 3] = v & 0xff;
}

void writeU32Le(Uint8List b, int o, int v) {
  b[o] = v & 0xff;
  b[o + 1] = (v >>> 8) & 0xff;
  b[o + 2] = (v >>> 16) & 0xff;
  b[o + 3] = (v >>> 24) & 0xff;
}

void writeU48(Uint8List b, int o, int v) {
  writeU32(b, o, (v ~/ 0x10000) & 0xffffffff);
  writeU16(b, o + 4, v & 0xffff);
}

void writeU64(Uint8List b, int o, int v) {
  writeU32(b, o, (v ~/ 0x100000000) & 0xffffffff);
  writeU32(b, o + 4, v & 0xffffffff);
}

Uint8List be16(int v) {
  final out = Uint8List(2);
  writeU16(out, 0, v);
  return out;
}

Uint8List be24(int v) {
  final out = Uint8List(3);
  writeU24(out, 0, v);
  return out;
}

Uint8List be32(int v) {
  final out = Uint8List(4);
  writeU32(out, 0, v);
  return out;
}

String bytesToHex(List<int> data) {
  final sb = StringBuffer();
  for (final b in data) {
    sb.write(((b & 0xff) | 0x100).toRadixString(16).substring(1));
  }
  return sb.toString();
}

Uint8List hexToBytes(String hex) {
  var cleaned = hex.trim().replaceAll(RegExp(r'[\s:,\-]'), '');
  if (cleaned.length.isOdd) {
    throw const WebRtcProtocolException('hex string must have even length');
  }
  final out = Uint8List(cleaned.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final value = int.tryParse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
    if (value == null) {
      throw WebRtcProtocolException('invalid hex string: $hex');
    }
    out[i] = value;
  }
  return out;
}

final Random _secureRandom = Random.secure();

Uint8List randomBytes(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _secureRandom.nextInt(256);
  }
  return out;
}

/// Deterministic byte generator for tests and reproducible identifiers.
Uint8List deterministicBytes(int length, int seed) {
  final out = Uint8List(length);
  var state = (seed & 0xffffffff) == 0 ? 0x9e3779b9 : seed & 0xffffffff;
  for (var i = 0; i < length; i++) {
    // xorshift32
    state ^= (state << 13) & 0xffffffff;
    state ^= state >>> 17;
    state ^= (state << 5) & 0xffffffff;
    out[i] = state & 0xff;
  }
  return out;
}

int _rotl32(int x, int n) {
  final v = x & 0xffffffff;
  if (n == 0) return v;
  return ((v << n) | (v >>> (32 - n))) & 0xffffffff;
}

// ---------------------------------------------------------------------------
// SHA-1
// ---------------------------------------------------------------------------

final int _sha1Mask = 0xffffffff;

Uint8List sha1(List<int> data) {
  var h0 = 0x67452301;
  var h1 = 0xefcdab89;
  var h2 = 0x98badcfe;
  var h3 = 0x10325476;
  var h4 = 0xc3d2e1f0;

  final bitLength = data.length * 8;
  final rem = data.length % 64;
  final padZero = rem < 56 ? 55 - rem : 119 - rem;
  final padded = Uint8List(data.length + 1 + padZero + 8);
  padded.setRange(0, data.length, data);
  padded[data.length] = 0x80;
  final lenOffset = padded.length - 8;
  for (var i = 0; i < 8; i++) {
    padded[lenOffset + i] = (bitLength >>> (56 - 8 * i)) & 0xff;
  }

  final w = List<int>.filled(80, 0);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = readU32(padded, offset + i * 4);
    }
    for (var i = 16; i < 80; i++) {
      w[i] = _rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    for (var i = 0; i < 80; i++) {
      int f;
      int k;
      if (i < 20) {
        f = (b & c) | ((~b & _sha1Mask) & d);
        k = 0x5a827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = 0x6ed9eba1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = 0x8f1bbcdc;
      } else {
        f = b ^ c ^ d;
        k = 0xca62c1d6;
      }
      final temp = (_rotl32(a, 5) + f + e + k + w[i]) & _sha1Mask;
      e = d;
      d = c;
      c = _rotl32(b, 30);
      b = a;
      a = temp;
    }
    h0 = (h0 + a) & _sha1Mask;
    h1 = (h1 + b) & _sha1Mask;
    h2 = (h2 + c) & _sha1Mask;
    h3 = (h3 + d) & _sha1Mask;
    h4 = (h4 + e) & _sha1Mask;
  }

  final out = Uint8List(20);
  writeU32(out, 0, h0);
  writeU32(out, 4, h1);
  writeU32(out, 8, h2);
  writeU32(out, 12, h3);
  writeU32(out, 16, h4);
  return out;
}

Uint8List hmacSha1(List<int> key, List<int> data) {
  var k = key.length > 64 ? sha1(key) : Uint8List.fromList(key);
  final block = Uint8List(64);
  block.setRange(0, k.length, k);
  final inner = Uint8List(64 + data.length);
  final outer = Uint8List(64 + 20);
  for (var i = 0; i < 64; i++) {
    inner[i] = block[i] ^ 0x36;
    outer[i] = block[i] ^ 0x5c;
  }
  inner.setRange(64, 64 + data.length, data);
  outer.setRange(64, 84, sha1(inner));
  return sha1(outer);
}

// ---------------------------------------------------------------------------
// SHA-256 (FIPS 180-4)
// ---------------------------------------------------------------------------

const List<int> _sha256K = <int>[
  0x428a2f98,
  0x71374491,
  0xb5c0fbcf,
  0xe9b5dba5,
  0x3956c25b,
  0x59f111f1,
  0x923f82a4,
  0xab1c5ed5,
  0xd807aa98,
  0x12835b01,
  0x243185be,
  0x550c7dc3,
  0x72be5d74,
  0x80deb1fe,
  0x9bdc06a7,
  0xc19bf174,
  0xe49b69c1,
  0xefbe4786,
  0x0fc19dc6,
  0x240ca1cc,
  0x2de92c6f,
  0x4a7484aa,
  0x5cb0a9dc,
  0x76f988da,
  0x983e5152,
  0xa831c66d,
  0xb00327c8,
  0xbf597fc7,
  0xc6e00bf3,
  0xd5a79147,
  0x06ca6351,
  0x14292967,
  0x27b70a85,
  0x2e1b2138,
  0x4d2c6dfc,
  0x53380d13,
  0x650a7354,
  0x766a0abb,
  0x81c2c92e,
  0x92722c85,
  0xa2bfe8a1,
  0xa81a664b,
  0xc24b8b70,
  0xc76c51a3,
  0xd192e819,
  0xd6990624,
  0xf40e3585,
  0x106aa070,
  0x19a4c116,
  0x1e376c08,
  0x2748774c,
  0x34b0bcb5,
  0x391c0cb3,
  0x4ed8aa4a,
  0x5b9cca4f,
  0x682e6ff3,
  0x748f82ee,
  0x78a5636f,
  0x84c87814,
  0x8cc70208,
  0x90befffa,
  0xa4506ceb,
  0xbef9a3f7,
  0xc67178f2,
];

int _rotr32(int x, int n) =>
    ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

Uint8List sha256(List<int> data) {
  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;

  final bitLength = data.length * 8;
  final rem = data.length % 64;
  final padZero = rem < 56 ? 55 - rem : 119 - rem;
  final padded = Uint8List(data.length + 1 + padZero + 8);
  padded.setRange(0, data.length, data);
  padded[data.length] = 0x80;
  final lenOffset = padded.length - 8;
  // 64-bit big-endian bit length (upper 32 bits zero for in-memory data).
  writeU32(padded, lenOffset, (bitLength ~/ 0x100000000) & 0xffffffff);
  writeU32(padded, lenOffset + 4, bitLength & 0xffffffff);

  final w = List<int>.filled(64, 0);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = readU32(padded, offset + i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final s0 =
          _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 =
          _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + _sha256K[i] + w[i]) & 0xffffffff;
      final s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final out = Uint8List(32);
  writeU32(out, 0, h0);
  writeU32(out, 4, h1);
  writeU32(out, 8, h2);
  writeU32(out, 12, h3);
  writeU32(out, 16, h4);
  writeU32(out, 20, h5);
  writeU32(out, 24, h6);
  writeU32(out, 28, h7);
  return out;
}

Uint8List hmacSha256(List<int> key, List<int> data) {
  final k = key.length > 64 ? sha256(key) : Uint8List.fromList(key);
  final block = Uint8List(64);
  block.setRange(0, k.length, k);
  final inner = Uint8List(64 + data.length);
  final outer = Uint8List(64 + 32);
  for (var i = 0; i < 64; i++) {
    inner[i] = block[i] ^ 0x36;
    outer[i] = block[i] ^ 0x5c;
  }
  inner.setRange(64, 64 + data.length, data);
  outer.setRange(64, 96, sha256(inner));
  return sha256(outer);
}

// ---------------------------------------------------------------------------
// CRC-32 (IEEE 802.3)
// ---------------------------------------------------------------------------

final List<int> _crc32Table = () {
  final table = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c & 0xffffffff;
  }
  return table;
}();

int crc32(List<int> data, {int initial = 0xffffffff}) {
  var c = initial & 0xffffffff;
  for (final byte in data) {
    c = _crc32Table[(c ^ byte) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

// ---------------------------------------------------------------------------
// MD5 (only for STUN long-term credential keys, RFC 5389 Section 15.4)
// ---------------------------------------------------------------------------

const List<int> _md5K = <int>[
  0xd76aa478,
  0xe8c7b756,
  0x242070db,
  0xc1bdceee,
  0xf57c0faf,
  0x4787c62a,
  0xa8304613,
  0xfd469501,
  0x698098d8,
  0x8b44f7af,
  0xffff5bb1,
  0x895cd7be,
  0x6b901122,
  0xfd987193,
  0xa679438e,
  0x49b40821,
  0xf61e2562,
  0xc040b340,
  0x265e5a51,
  0xe9b6c7aa,
  0xd62f105d,
  0x02441453,
  0xd8a1e681,
  0xe7d3fbc8,
  0x21e1cde6,
  0xc33707d6,
  0xf4d50d87,
  0x455a14ed,
  0xa9e3e905,
  0xfcefa3f8,
  0x676f02d9,
  0x8d2a4c8a,
  0xfffa3942,
  0x8771f681,
  0x6d9d6122,
  0xfde5380c,
  0xa4beea44,
  0x4bdecfa9,
  0xf6bb4b60,
  0xbebfbc70,
  0x289b7ec6,
  0xeaa127fa,
  0xd4ef3085,
  0x04881d05,
  0xd9d4d039,
  0xe6db99e5,
  0x1fa27cf8,
  0xc4ac5665,
  0xf4292244,
  0x432aff97,
  0xab9423a7,
  0xfc93a039,
  0x655b59c3,
  0x8f0ccc92,
  0xffeff47d,
  0x85845dd1,
  0x6fa87e4f,
  0xfe2ce6e0,
  0xa3014314,
  0x4e0811a1,
  0xf7537e82,
  0xbd3af235,
  0x2ad7d2bb,
  0xeb86d391,
];

const List<int> _md5S = <int>[
  7,
  12,
  17,
  22,
  7,
  12,
  17,
  22,
  7,
  12,
  17,
  22,
  7,
  12,
  17,
  22,
  5,
  9,
  14,
  20,
  5,
  9,
  14,
  20,
  5,
  9,
  14,
  20,
  5,
  9,
  14,
  20,
  4,
  11,
  16,
  23,
  4,
  11,
  16,
  23,
  4,
  11,
  16,
  23,
  4,
  11,
  16,
  23,
  6,
  10,
  15,
  21,
  6,
  10,
  15,
  21,
  6,
  10,
  15,
  21,
  6,
  10,
  15,
  21,
];

Uint8List md5(List<int> data) {
  var a0 = 0x67452301;
  var b0 = 0xefcdab89;
  var c0 = 0x98badcfe;
  var d0 = 0x10325476;

  final bitLength = data.length * 8;
  final rem = data.length % 64;
  final padZero = rem < 56 ? 55 - rem : 119 - rem;
  final padded = Uint8List(data.length + 1 + padZero + 8);
  padded.setRange(0, data.length, data);
  padded[data.length] = 0x80;
  final lenOffset = padded.length - 8;
  // MD5 length is little-endian.
  writeU32Le(padded, lenOffset, bitLength & 0xffffffff);
  writeU32Le(padded, lenOffset + 4, (bitLength ~/ 0x100000000) & 0xffffffff);

  final m = List<int>.filled(16, 0);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      m[i] = readU32Le(padded, offset + i * 4);
    }
    var a = a0;
    var b = b0;
    var c = c0;
    var d = d0;
    for (var i = 0; i < 64; i++) {
      int f;
      int g;
      if (i < 16) {
        f = (b & c) | ((~b & 0xffffffff) & d);
        g = i;
      } else if (i < 32) {
        f = (d & b) | ((~d & 0xffffffff) & c);
        g = (5 * i + 1) % 16;
      } else if (i < 48) {
        f = b ^ c ^ d;
        g = (3 * i + 5) % 16;
      } else {
        f = c ^ (b | ((~d) & 0xffffffff));
        g = (7 * i) % 16;
      }
      final temp = d;
      d = c;
      c = b;
      final sum = (a + f + _md5K[i] + m[g]) & 0xffffffff;
      b = (b + _rotl32(sum, _md5S[i])) & 0xffffffff;
      a = temp;
    }
    a0 = (a0 + a) & 0xffffffff;
    b0 = (b0 + b) & 0xffffffff;
    c0 = (c0 + c) & 0xffffffff;
    d0 = (d0 + d) & 0xffffffff;
  }

  final out = Uint8List(16);
  writeU32Le(out, 0, a0);
  writeU32Le(out, 4, b0);
  writeU32Le(out, 8, c0);
  writeU32Le(out, 12, d0);
  return out;
}

// ---------------------------------------------------------------------------
// AES-128 (encryption direction) and AES-CTR
// ---------------------------------------------------------------------------

int _gfMul(int a, int b) {
  var aa = a & 0xff;
  var bb = b & 0xff;
  var p = 0;
  for (var i = 0; i < 8; i++) {
    if ((bb & 1) != 0) p ^= aa;
    final hi = aa & 0x80;
    aa = (aa << 1) & 0xff;
    if (hi != 0) aa ^= 0x1b;
    bb >>>= 1;
  }
  return p;
}

int _rotl8(int x, int n) => ((x << n) | (x >>> (8 - n))) & 0xff;

final List<int> _aesSbox = () {
  final table = List<int>.filled(256, 0);
  for (var a = 0; a < 256; a++) {
    var inv = 0;
    if (a != 0) {
      var r = 1;
      for (var i = 0; i < 254; i++) {
        r = _gfMul(r, a);
      }
      inv = r;
    }
    table[a] = inv ^
        _rotl8(inv, 1) ^
        _rotl8(inv, 2) ^
        _rotl8(inv, 3) ^
        _rotl8(inv, 4) ^
        0x63;
  }
  return table;
}();

final List<int> _aesInvSbox = () {
  final table = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    table[_aesSbox[i]] = i;
  }
  return table;
}();

/// AES-128-CBC encryption. [plaintext] length must be a multiple of 16.
Uint8List aes128CbcEncrypt(List<int> key, List<int> iv, List<int> plaintext) {
  if (iv.length != 16) {
    throw const WebRtcProtocolException('AES-CBC IV must be 16 bytes');
  }
  if (plaintext.length % 16 != 0) {
    throw const WebRtcProtocolException(
      'AES-CBC plaintext must be a multiple of 16 bytes',
    );
  }
  final aes = Aes128(key);
  final out = Uint8List(plaintext.length);
  var previous = Uint8List.fromList(iv);
  final block = Uint8List(16);
  for (var offset = 0; offset < plaintext.length; offset += 16) {
    for (var i = 0; i < 16; i++) {
      block[i] = plaintext[offset + i] ^ previous[i];
    }
    final encrypted = aes.encryptBlock(block);
    out.setRange(offset, offset + 16, encrypted);
    previous = encrypted;
  }
  return out;
}

/// AES-128-CBC decryption. [ciphertext] length must be a multiple of 16.
Uint8List aes128CbcDecrypt(List<int> key, List<int> iv, List<int> ciphertext) {
  if (iv.length != 16) {
    throw const WebRtcProtocolException('AES-CBC IV must be 16 bytes');
  }
  if (ciphertext.length % 16 != 0) {
    throw const WebRtcProtocolException(
      'AES-CBC ciphertext must be a multiple of 16 bytes',
    );
  }
  final aes = Aes128(key);
  final out = Uint8List(ciphertext.length);
  var previous = Uint8List.fromList(iv);
  final current = Uint8List(16);
  for (var offset = 0; offset < ciphertext.length; offset += 16) {
    current.setRange(0, 16, ciphertext, offset);
    final decrypted = aes.decryptBlock(current);
    for (var i = 0; i < 16; i++) {
      out[offset + i] = decrypted[i] ^ previous[i];
    }
    previous = Uint8List.fromList(current);
  }
  return out;
}

const List<int> _aesRcon = <int>[
  0x00,
  0x01,
  0x02,
  0x04,
  0x08,
  0x10,
  0x20,
  0x40,
  0x80,
  0x1b,
  0x36,
];

/// AES block cipher supporting 128-bit and 256-bit keys.
class AesBlockCipher {
  final Uint8List _roundKeys;
  final int rounds;

  AesBlockCipher(List<int> key)
      : rounds = key.length == 16 ? 10 : (key.length == 32 ? 14 : 0),
        _roundKeys = Uint8List(key.length == 32 ? 240 : 176) {
    if (key.length != 16 && key.length != 32) {
      throw const WebRtcProtocolException(
        'AES key must be 16 or 32 bytes',
      );
    }
    final totalBytes = 16 * (rounds + 1);
    final w = _roundKeys;
    w.setRange(0, key.length, key);
    var bytesGenerated = key.length;
    var rconIndex = 1;
    final temp = Uint8List(4);
    while (bytesGenerated < totalBytes) {
      temp.setRange(0, 4, w, bytesGenerated - 4);
      if (bytesGenerated % key.length == 0) {
        final t0 = temp[0];
        temp[0] = _aesSbox[temp[1]] ^ _aesRcon[rconIndex];
        temp[1] = _aesSbox[temp[2]];
        temp[2] = _aesSbox[temp[3]];
        temp[3] = _aesSbox[t0];
        rconIndex++;
      } else if (key.length == 32 && bytesGenerated % 32 == 16) {
        for (var i = 0; i < 4; i++) {
          temp[i] = _aesSbox[temp[i]];
        }
      }
      for (var i = 0; i < 4; i++) {
        w[bytesGenerated + i] =
            (w[bytesGenerated - key.length + i] ^ temp[i]) & 0xff;
      }
      bytesGenerated += 4;
    }
  }

  Uint8List encryptBlock(List<int> input) {
    if (input.length != 16) {
      throw const WebRtcProtocolException('AES block must be 16 bytes');
    }
    final s = Uint8List.fromList(input);
    _addRoundKey(s, 0);
    for (var round = 1; round <= rounds; round++) {
      _subBytes(s);
      _shiftRows(s);
      if (round != rounds) _mixColumns(s);
      _addRoundKey(s, round);
    }
    return s;
  }

  /// Inverse AES block decryption (FIPS-197 InvCipher).
  Uint8List decryptBlock(List<int> input) {
    if (input.length != 16) {
      throw const WebRtcProtocolException('AES block must be 16 bytes');
    }
    final s = Uint8List.fromList(input);
    _addRoundKey(s, rounds);
    for (var round = rounds - 1; round >= 1; round--) {
      _invShiftRows(s);
      _invSubBytes(s);
      _addRoundKey(s, round);
      _invMixColumns(s);
    }
    _invShiftRows(s);
    _invSubBytes(s);
    _addRoundKey(s, 0);
    return s;
  }

  static void _invSubBytes(Uint8List s) {
    for (var i = 0; i < 16; i++) {
      s[i] = _aesInvSbox[s[i]];
    }
  }

  static void _invShiftRows(Uint8List s) {
    final tmp = Uint8List.fromList(s);
    for (var row = 1; row < 4; row++) {
      for (var col = 0; col < 4; col++) {
        s[col * 4 + row] = tmp[((col - row + 4) % 4) * 4 + row];
      }
    }
  }

  static void _invMixColumns(Uint8List s) {
    for (var col = 0; col < 4; col++) {
      final o = col * 4;
      final a0 = s[o], a1 = s[o + 1], a2 = s[o + 2], a3 = s[o + 3];
      s[o] = _gfMul(a0, 14) ^ _gfMul(a1, 11) ^ _gfMul(a2, 13) ^ _gfMul(a3, 9);
      s[o + 1] =
          _gfMul(a0, 9) ^ _gfMul(a1, 14) ^ _gfMul(a2, 11) ^ _gfMul(a3, 13);
      s[o + 2] =
          _gfMul(a0, 13) ^ _gfMul(a1, 9) ^ _gfMul(a2, 14) ^ _gfMul(a3, 11);
      s[o + 3] =
          _gfMul(a0, 11) ^ _gfMul(a1, 13) ^ _gfMul(a2, 9) ^ _gfMul(a3, 14);
    }
  }

  void _addRoundKey(Uint8List s, int round) {
    final base = round * 16;
    for (var i = 0; i < 16; i++) {
      s[i] ^= _roundKeys[base + i];
    }
  }

  static void _subBytes(Uint8List s) {
    for (var i = 0; i < 16; i++) {
      s[i] = _aesSbox[s[i]];
    }
  }

  static void _shiftRows(Uint8List s) {
    final tmp = Uint8List.fromList(s);
    for (var row = 1; row < 4; row++) {
      for (var col = 0; col < 4; col++) {
        s[col * 4 + row] = tmp[((col + row) % 4) * 4 + row];
      }
    }
  }

  static void _mixColumns(Uint8List s) {
    for (var col = 0; col < 4; col++) {
      final o = col * 4;
      final a0 = s[o], a1 = s[o + 1], a2 = s[o + 2], a3 = s[o + 3];
      s[o] = _gfMul(a0, 2) ^ _gfMul(a1, 3) ^ a2 ^ a3;
      s[o + 1] = a0 ^ _gfMul(a1, 2) ^ _gfMul(a2, 3) ^ a3;
      s[o + 2] = a0 ^ a1 ^ _gfMul(a2, 2) ^ _gfMul(a3, 3);
      s[o + 3] = _gfMul(a0, 3) ^ a1 ^ a2 ^ _gfMul(a3, 2);
    }
  }
}

/// AES-128 block cipher (backwards-compatible wrapper).
class Aes128 {
  final AesBlockCipher _core;

  Aes128(List<int> key)
      : _core = AesBlockCipher(
          key.length == 16
              ? key
              : throw const WebRtcProtocolException(
                  'AES-128 key must be 16 bytes',
                ),
        );

  Uint8List encryptBlock(List<int> input) => _core.encryptBlock(input);

  Uint8List decryptBlock(List<int> input) => _core.decryptBlock(input);
}

/// Increments a 128-bit big-endian counter block in place (mod 2^128).
void incrementCounter(Uint8List counter) {
  for (var i = counter.length - 1; i >= 0; i--) {
    counter[i] = (counter[i] + 1) & 0xff;
    if (counter[i] != 0) break;
  }
}

/// Raw AES-CTR keystream XOR starting at a full 16-byte counter block.
///
/// [key] must be 16 (AES-128) or 32 (AES-256) bytes. The counter block is
/// incremented as a big-endian 128-bit integer after each keystream block.
/// Returns a new buffer; [input] is not modified.
Uint8List aesCtrXorRaw(
  List<int> key,
  List<int> initialCounter,
  List<int> input,
) {
  if (initialCounter.length != 16) {
    throw const WebRtcProtocolException('AES-CTR counter must be 16 bytes');
  }
  final out = Uint8List.fromList(input);
  final aes = AesBlockCipher(key);
  final counter = Uint8List.fromList(initialCounter);
  for (var offset = 0; offset < out.length; offset += 16) {
    final stream = aes.encryptBlock(counter);
    final n = (out.length - offset) < 16 ? out.length - offset : 16;
    for (var i = 0; i < n; i++) {
      out[offset + i] ^= stream[i];
    }
    incrementCounter(counter);
  }
  return out;
}

/// Raw AES-128-CTR keystream XOR (backwards-compatible wrapper).
Uint8List aes128CtrXorRaw(
  List<int> key,
  List<int> initialCounter,
  List<int> input,
) {
  if (key.length != 16) {
    throw const WebRtcProtocolException('AES-128 key must be 16 bytes');
  }
  return aesCtrXorRaw(key, initialCounter, input);
}

// ---------------------------------------------------------------------------
// AES-GCM (NIST SP 800-38D / RFC 5116) and GHASH
// ---------------------------------------------------------------------------

/// 128-bit GHASH accumulator over GF(2^128) with big-endian bit ordering.
class _GHash {
  final Uint8List _h;
  final Uint8List _x = Uint8List(16);

  _GHash(List<int> h) : _h = Uint8List.fromList(h) {
    if (_h.length != 16) {
      throw const WebRtcProtocolException('GHASH key must be 16 bytes');
    }
  }

  void addBlock(List<int> block) {
    for (var i = 0; i < 16; i++) {
      final byte = i < block.length ? (block[i] & 0xff) : 0;
      _x[i] ^= byte;
    }
    _multiplyByH();
  }

  void _multiplyByH() {
    final z = <int>[0, 0, 0, 0];
    final v = <int>[
      readU32(_h, 0),
      readU32(_h, 4),
      readU32(_h, 8),
      readU32(_h, 12),
    ];
    final xw = <int>[
      readU32(_x, 0),
      readU32(_x, 4),
      readU32(_x, 8),
      readU32(_x, 12),
    ];
    for (var i = 0; i < 128; i++) {
      final bit = (xw[i >> 5] >>> (31 - (i & 31))) & 1;
      if (bit == 1) {
        z[0] ^= v[0];
        z[1] ^= v[1];
        z[2] ^= v[2];
        z[3] ^= v[3];
      }
      final lsb = v[3] & 1;
      v[3] = (v[3] >>> 1) | ((v[2] & 1) << 31);
      v[2] = (v[2] >>> 1) | ((v[1] & 1) << 31);
      v[1] = (v[1] >>> 1) | ((v[0] & 1) << 31);
      v[0] = v[0] >>> 1;
      if (lsb == 1) {
        v[0] ^= 0xe1000000;
      }
    }
    writeU32(_x, 0, z[0]);
    writeU32(_x, 4, z[1]);
    writeU32(_x, 8, z[2]);
    writeU32(_x, 12, z[3]);
  }

  Uint8List digest() => Uint8List.fromList(_x);
}

void _ghashAbsorbPadded(_GHash ghash, List<int> data) {
  var offset = 0;
  while (offset < data.length) {
    final end = offset + 16 < data.length ? offset + 16 : data.length;
    final block = Uint8List(16);
    block.setRange(0, end - offset, data, offset);
    ghash.addBlock(block);
    offset += 16;
  }
}

Uint8List _ghash(
    String? tag, List<int> h, List<int> aad, List<int> ciphertext) {
  final g = _GHash(h);
  _ghashAbsorbPadded(g, aad);
  _ghashAbsorbPadded(g, ciphertext);
  final lengths = Uint8List(16);
  writeU32(lengths, 0, (aad.length * 8) ~/ 0x100000000);
  writeU32(lengths, 4, (aad.length * 8) & 0xffffffff);
  writeU32(lengths, 8, (ciphertext.length * 8) ~/ 0x100000000);
  writeU32(lengths, 12, (ciphertext.length * 8) & 0xffffffff);
  g.addBlock(lengths);
  return g.digest();
}

void _inc32(Uint8List counter) {
  final last = (readU32(counter, 12) + 1) & 0xffffffff;
  writeU32(counter, 12, last);
}

Uint8List _gctr(AesBlockCipher aes, Uint8List j0, List<int> input) {
  final out = Uint8List(input.length);
  final counter = Uint8List.fromList(j0);
  for (var offset = 0; offset < input.length; offset += 16) {
    _inc32(counter);
    final stream = aes.encryptBlock(counter);
    final n = (input.length - offset) < 16 ? input.length - offset : 16;
    for (var i = 0; i < n; i++) {
      out[offset + i] = input[offset + i] ^ stream[i];
    }
  }
  return out;
}

/// AES-GCM authenticated encryption (RFC 5116 AEAD). [nonce] must be 12
/// bytes, [key] 16 or 32 bytes. Returns ciphertext || tag (16-byte tag).
Uint8List aesGcmEncrypt({
  required List<int> key,
  required List<int> nonce,
  required List<int> aad,
  required List<int> plaintext,
}) {
  if (nonce.length != 12) {
    throw const WebRtcProtocolException('AES-GCM nonce must be 12 bytes');
  }
  final aes = AesBlockCipher(key);
  final h = aes.encryptBlock(Uint8List(16));
  final j0 = Uint8List(16);
  j0.setRange(0, 12, nonce);
  j0[15] = 1;
  final ciphertext = _gctr(aes, j0, plaintext);
  final s = _ghash(null, h, aad, ciphertext);
  final e0 = aes.encryptBlock(j0);
  final tag = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    tag[i] = s[i] ^ e0[i];
  }
  return concatBytes(<List<int>>[ciphertext, tag]);
}

/// AES-GCM authenticated decryption. [ciphertextAndTag] is ciphertext || tag.
/// Verifies the tag before returning plaintext; throws on authentication
/// failure. Supports 16-byte tags.
Uint8List aesGcmDecrypt({
  required List<int> key,
  required List<int> nonce,
  required List<int> aad,
  required List<int> ciphertextAndTag,
}) {
  if (nonce.length != 12) {
    throw const WebRtcProtocolException('AES-GCM nonce must be 12 bytes');
  }
  if (ciphertextAndTag.length < 16) {
    throw const WebRtcProtocolException('AES-GCM ciphertext too short');
  }
  final aes = AesBlockCipher(key);
  final h = aes.encryptBlock(Uint8List(16));
  final j0 = Uint8List(16);
  j0.setRange(0, 12, nonce);
  j0[15] = 1;
  final split = ciphertextAndTag.length - 16;
  final ciphertext = ciphertextAndTag.sublist(0, split);
  final receivedTag = ciphertextAndTag.sublist(split);
  final s = _ghash(null, h, aad, ciphertext);
  final e0 = aes.encryptBlock(j0);
  final expectedTag = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    expectedTag[i] = s[i] ^ e0[i];
  }
  if (!constantTimeEquals(receivedTag, expectedTag)) {
    throw const WebRtcProtocolException('AES-GCM authentication failed');
  }
  return _gctr(aes, j0, ciphertext);
}

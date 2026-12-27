// Pure-Dart cryptographic primitives for QUIC v1 / HTTP/3.
//
// No external packages are used. Implemented here:
//  - SHA-256, HMAC-SHA-256, HKDF-Extract / HKDF-Expand (RFC 5869) and the
//    TLS 1.3 HKDF-Expand-Label helper used by QUIC (RFC 9001 Section 5.1)
//  - AES-128 block cipher (FIPS-197) and AES-128-GCM (NIST SP 800-38D)
//  - AES-ECB header-protection mask (RFC 9001 Section 5.4.3)
//  - ChaCha20, Poly1305 and ChaCha20-Poly1305 AEAD (RFC 8439)
//  - ChaCha20 header-protection mask (RFC 9001 Section 5.4.4)
//  - constant-time byte comparison
//
// These primitives are exercised with NIST / RFC test vectors in
// `test/http3_quic_test.dart`.

import 'dart:convert';
import 'dart:typed_data';

/// Thrown for cryptographic failures (invalid key/nonce length, AEAD tag
/// mismatch, truncated input).
class QuicCryptoException implements Exception {
  final String message;
  const QuicCryptoException(this.message);

  @override
  String toString() => 'QuicCryptoException: $message';
}

/// Constant-time comparison of two byte sequences (length is not secret).
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= (a[i] ^ b[i]) & 0xff;
  }
  return diff == 0;
}

Uint8List _concat(List<List<int>> parts) {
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

int _rotl32(int x, int n) {
  final v = x & 0xffffffff;
  return ((v << n) | (v >>> (32 - n))) & 0xffffffff;
}

int _rotr32(int x, int n) {
  final v = x & 0xffffffff;
  return ((v >>> n) | (v << (32 - n))) & 0xffffffff;
}

Uint8List _u32be(int v) => Uint8List.fromList(<int>[
      (v >>> 24) & 0xff,
      (v >>> 16) & 0xff,
      (v >>> 8) & 0xff,
      v & 0xff,
    ]);

Uint8List _u64be(int v) => Uint8List.fromList(<int>[
      for (var i = 7; i >= 0; i--) (v >>> (8 * i)) & 0xff,
    ]);

Uint8List _u64le(int v) => Uint8List.fromList(<int>[
      for (var i = 0; i < 8; i++) (v >>> (8 * i)) & 0xff,
    ]);

int _readU32be(List<int> b, int o) =>
    ((b[o] & 0xff) << 24) |
    ((b[o + 1] & 0xff) << 16) |
    ((b[o + 2] & 0xff) << 8) |
    (b[o + 3] & 0xff);

int _readU32le(List<int> b, int o) =>
    (b[o] & 0xff) |
    ((b[o + 1] & 0xff) << 8) |
    ((b[o + 2] & 0xff) << 16) |
    ((b[o + 3] & 0xff) << 24);

// ---------------------------------------------------------------------------
// SHA-256
// ---------------------------------------------------------------------------

const List<int> _sha256K = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// One-shot SHA-256 digest.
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
  for (var i = 0; i < 8; i++) {
    padded[lenOffset + i] = (bitLength >>> (56 - 8 * i)) & 0xff;
  }

  final w = List<int>.filled(64, 0);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = _readU32be(padded, offset + i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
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
  final hs = <int>[h0, h1, h2, h3, h4, h5, h6, h7];
  for (var i = 0; i < 8; i++) {
    out.setRange(i * 4, i * 4 + 4, _u32be(hs[i]));
  }
  return out;
}

/// HMAC-SHA-256 (RFC 2104).
Uint8List hmacSha256(List<int> key, List<int> data) {
  var k = key.length > 64 ? sha256(key) : key;
  final block = Uint8List(64);
  block.setRange(0, k.length, k);
  final ipad = Uint8List(64 + data.length);
  for (var i = 0; i < 64; i++) {
    ipad[i] = block[i] ^ 0x36;
  }
  ipad.setRange(64, 64 + data.length, data);
  final inner = sha256(ipad);
  final opad = Uint8List(64 + 32);
  for (var i = 0; i < 64; i++) {
    opad[i] = block[i] ^ 0x5c;
  }
  opad.setRange(64, 96, inner);
  return sha256(opad);
}

/// HKDF-Extract (RFC 5869 Section 2.2).
Uint8List hkdfExtract(List<int> salt, List<int> ikm) {
  final s = salt.isEmpty ? Uint8List(32) : salt;
  return hmacSha256(s, ikm);
}

/// HKDF-Expand (RFC 5869 Section 2.3). [length] must be <= 255 * 32.
Uint8List hkdfExpand(List<int> prk, List<int> info, int length) {
  if (length < 0 || length > 255 * 32) {
    throw ArgumentError.value(length, 'length', 'HKDF-Expand out of range');
  }
  final out = Uint8List(length);
  var offset = 0;
  var counter = 1;
  var previous = Uint8List(0);
  while (offset < length) {
    final input = _concat(<List<int>>[
      previous,
      info,
      <int>[counter & 0xff],
    ]);
    final t = hmacSha256(prk, input);
    final take = (length - offset) < t.length ? (length - offset) : t.length;
    out.setRange(offset, offset + take, t);
    offset += take;
    previous = t;
    counter++;
  }
  return out;
}

/// TLS 1.3 HKDF-Expand-Label (RFC 8446 Section 7.1) with the QUIC v1
/// `tls13 ` label prefix (RFC 9001 Section 5.1).
Uint8List hkdfExpandLabel(
  List<int> secret,
  String label,
  List<int> context,
  int length,
) {
  final fullLabel = utf8.encode('tls13 $label');
  if (fullLabel.length > 255 || context.length > 255) {
    throw const QuicCryptoException('HKDF-Expand-Label label/context too long');
  }
  final info = _concat(<List<int>>[
    <int>[(length >>> 8) & 0xff, length & 0xff],
    <int>[fullLabel.length],
    fullLabel,
    <int>[context.length],
    context,
  ]);
  return hkdfExpand(secret, info, length);
}

// ---------------------------------------------------------------------------
// AES-128 (FIPS-197)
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
      // a^254 = a^-1 in GF(2^8)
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

final List<int> _aesRcon = <int>[
  0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36,
];

/// AES-128 block cipher (encryption only; GCM and header protection only need
/// the forward direction).
class Aes128 {
  final Uint8List _roundKeys; // 11 * 16 bytes

  Aes128(List<int> key) : _roundKeys = Uint8List(176) {
    if (key.length != 16) {
      throw const QuicCryptoException('AES-128 key must be 16 bytes');
    }
    final w = Uint8List(176);
    w.setRange(0, 16, key);
    var bytesGenerated = 16;
    var rconIndex = 1;
    final temp = Uint8List(4);
    while (bytesGenerated < 176) {
      temp.setRange(0, 4, w, bytesGenerated - 4);
      if (bytesGenerated % 16 == 0) {
        // RotWord + SubWord + Rcon
        final t0 = temp[0];
        temp[0] = _aesSbox[temp[1]] ^ _aesRcon[rconIndex];
        temp[1] = _aesSbox[temp[2]];
        temp[2] = _aesSbox[temp[3]];
        temp[3] = _aesSbox[t0];
        rconIndex++;
      }
      for (var i = 0; i < 4; i++) {
        w[bytesGenerated + i] =
            (w[bytesGenerated - 16 + i] ^ temp[i]) & 0xff;
      }
      bytesGenerated += 4;
    }
    _roundKeys.setRange(0, 176, w);
  }

  Uint8List encryptBlock(List<int> input) {
    if (input.length != 16) {
      throw const QuicCryptoException('AES block must be 16 bytes');
    }
    final s = Uint8List.fromList(input);
    _addRoundKey(s, 0);
    for (var round = 1; round <= 10; round++) {
      _subBytes(s);
      _shiftRows(s);
      if (round != 10) {
        _mixColumns(s);
      }
      _addRoundKey(s, round);
    }
    return s;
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
    // State is column-major: index = col * 4 + row.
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

/// Single-block AES-128 ECB encryption, used by QUIC AES header protection
/// (RFC 9001 Section 5.4.3) and available for test vectors.
Uint8List aes128EcbEncryptBlock(List<int> key, List<int> block) =>
    Aes128(key).encryptBlock(block);

// ---------------------------------------------------------------------------
// AES-128-GCM (NIST SP 800-38D)
// ---------------------------------------------------------------------------

final BigInt _gcmR = BigInt.parse('e1000000000000000000000000000000', radix: 16);
final BigInt _gcmMask128 = (BigInt.one << 128) - BigInt.one;

BigInt _bytesToBigIntBe(List<int> bytes, int offset, int length) {
  var v = BigInt.zero;
  for (var i = 0; i < length; i++) {
    v = (v << 8) | BigInt.from(bytes[offset + i] & 0xff);
  }
  return v;
}

Uint8List _bigIntToBytesBe(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v = v >> 8;
  }
  return out;
}

BigInt _ghashMul(BigInt x, BigInt y) {
  var z = BigInt.zero;
  var v = y & _gcmMask128;
  for (var i = 0; i < 128; i++) {
    if (((x >> (127 - i)) & BigInt.one) != BigInt.zero) {
      z ^= v;
    }
    final lsb = v & BigInt.one;
    v = v >> 1;
    if (lsb != BigInt.zero) {
      v ^= _gcmR;
    }
  }
  return z & _gcmMask128;
}

BigInt _ghash(Aes128 aes, List<int> aad, List<int> ciphertext) {
  final h = _bytesToBigIntBe(aes.encryptBlock(Uint8List(16)), 0, 16);
  var y = BigInt.zero;
  void absorbPadded(List<int> data) {
    for (var offset = 0; offset < data.length; offset += 16) {
      final block = Uint8List(16);
      final take = (data.length - offset) < 16 ? (data.length - offset) : 16;
      block.setRange(0, take, data, offset);
      y = _ghashMul(y ^ _bytesToBigIntBe(block, 0, 16), h);
    }
  }

  absorbPadded(aad);
  absorbPadded(ciphertext);
  final lenBlock = Uint8List(16);
  lenBlock.setRange(0, 8, _u64be(aad.length * 8));
  lenBlock.setRange(8, 16, _u64be(ciphertext.length * 8));
  y = _ghashMul(y ^ _bytesToBigIntBe(lenBlock, 0, 16), h);
  return y;
}

void _inc32(Uint8List counter) {
  var v = _readU32be(counter, 12);
  v = (v + 1) & 0xffffffff;
  counter[12] = (v >>> 24) & 0xff;
  counter[13] = (v >>> 16) & 0xff;
  counter[14] = (v >>> 8) & 0xff;
  counter[15] = v & 0xff;
}

Uint8List _gcmCtrCrypt(Aes128 aes, List<int> nonce, List<int> input) {
  final counter = Uint8List(16);
  counter.setRange(0, 12, nonce);
  counter[15] = 1; // J0
  final out = Uint8List(input.length);
  for (var offset = 0; offset < input.length; offset += 16) {
    _inc32(counter);
    final ks = aes.encryptBlock(counter);
    final take = (input.length - offset) < 16 ? (input.length - offset) : 16;
    for (var i = 0; i < take; i++) {
      out[offset + i] = input[offset + i] ^ ks[i];
    }
  }
  return out;
}

Uint8List _gcmTag(
  Aes128 aes,
  List<int> nonce,
  List<int> aad,
  List<int> ciphertext,
) {
  final j0 = Uint8List(16);
  j0.setRange(0, 12, nonce);
  j0[15] = 1;
  final s = aes.encryptBlock(j0);
  final ghash = _ghash(aes, aad, ciphertext);
  final ghashBytes = _bigIntToBytesBe(ghash, 16);
  final tag = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    tag[i] = s[i] ^ ghashBytes[i];
  }
  return tag;
}

void _checkNonce(List<int> nonce) {
  if (nonce.length != 12) {
    throw const QuicCryptoException('AES-GCM nonce must be 12 bytes');
  }
}

/// AES-128-GCM authenticated encryption. Returns ciphertext || 16-byte tag.
Uint8List aes128GcmSeal({
  required List<int> key,
  required List<int> nonce,
  required List<int> aad,
  required List<int> plaintext,
}) {
  _checkNonce(nonce);
  final aes = Aes128(key);
  final ciphertext = _gcmCtrCrypt(aes, nonce, plaintext);
  final tag = _gcmTag(aes, nonce, aad, ciphertext);
  return _concat(<List<int>>[ciphertext, tag]);
}

/// AES-128-GCM authenticated decryption. [ciphertextAndTag] is ciphertext
/// followed by the 16-byte tag. Throws [QuicCryptoException] on tag mismatch.
Uint8List aes128GcmOpen({
  required List<int> key,
  required List<int> nonce,
  required List<int> aad,
  required List<int> ciphertextAndTag,
}) {
  _checkNonce(nonce);
  if (ciphertextAndTag.length < 16) {
    throw const QuicCryptoException('AES-GCM input shorter than tag');
  }
  final aes = Aes128(key);
  final input = ciphertextAndTag is Uint8List
      ? ciphertextAndTag
      : Uint8List.fromList(ciphertextAndTag);
  final ctLength = input.length - 16;
  final ciphertext = Uint8List.sublistView(input, 0, ctLength);
  final tag = Uint8List.sublistView(input, ctLength);
  final expected = _gcmTag(aes, nonce, aad, ciphertext);
  if (!constantTimeEquals(tag, expected)) {
    throw const QuicCryptoException('AES-GCM authentication failed');
  }
  return _gcmCtrCrypt(aes, nonce, ciphertext);
}

/// QUIC AES header-protection mask: AES-ECB(hpKey, sample)[0..5].
Uint8List aesHeaderProtectionMask(List<int> hpKey, List<int> sample) {
  if (sample.length < 16) {
    throw const QuicCryptoException('Header protection sample too short');
  }
  final aes = Aes128(hpKey);
  final s = sample is Uint8List ? sample : Uint8List.fromList(sample);
  final block = aes.encryptBlock(Uint8List.sublistView(s, 0, 16));
  return Uint8List.sublistView(block, 0, 5);
}

// ---------------------------------------------------------------------------
// ChaCha20 / Poly1305 / ChaCha20-Poly1305 (RFC 8439)
// ---------------------------------------------------------------------------

void _chachaQr(Uint32List s, int a, int b, int c, int d) {
  s[a] = (s[a] + s[b]) & 0xffffffff;
  s[d] = _rotl32(s[d] ^ s[a], 16);
  s[c] = (s[c] + s[d]) & 0xffffffff;
  s[b] = _rotl32(s[b] ^ s[c], 12);
  s[a] = (s[a] + s[b]) & 0xffffffff;
  s[d] = _rotl32(s[d] ^ s[a], 8);
  s[c] = (s[c] + s[d]) & 0xffffffff;
  s[b] = _rotl32(s[b] ^ s[c], 7);
}

/// One 64-byte ChaCha20 block (RFC 8439 Section 2.3).
Uint8List chacha20Block(List<int> key, int counter, List<int> nonce) {
  if (key.length != 32) {
    throw const QuicCryptoException('ChaCha20 key must be 32 bytes');
  }
  if (nonce.length != 12) {
    throw const QuicCryptoException('ChaCha20 nonce must be 12 bytes');
  }
  final initial = Uint32List(16);
  initial[0] = 0x61707865;
  initial[1] = 0x3320646e;
  initial[2] = 0x79622d32;
  initial[3] = 0x6b206574;
  for (var i = 0; i < 8; i++) {
    initial[4 + i] = _readU32le(key, i * 4);
  }
  initial[12] = counter & 0xffffffff;
  initial[13] = _readU32le(nonce, 0);
  initial[14] = _readU32le(nonce, 4);
  initial[15] = _readU32le(nonce, 8);

  final state = Uint32List.fromList(initial);
  for (var i = 0; i < 10; i++) {
    _chachaQr(state, 0, 4, 8, 12);
    _chachaQr(state, 1, 5, 9, 13);
    _chachaQr(state, 2, 6, 10, 14);
    _chachaQr(state, 3, 7, 11, 15);
    _chachaQr(state, 0, 5, 10, 15);
    _chachaQr(state, 1, 6, 11, 12);
    _chachaQr(state, 2, 7, 8, 13);
    _chachaQr(state, 3, 4, 9, 14);
  }
  final out = Uint8List(64);
  for (var i = 0; i < 16; i++) {
    final v = (state[i] + initial[i]) & 0xffffffff;
    out[i * 4] = v & 0xff;
    out[i * 4 + 1] = (v >>> 8) & 0xff;
    out[i * 4 + 2] = (v >>> 16) & 0xff;
    out[i * 4 + 3] = (v >>> 24) & 0xff;
  }
  return out;
}

/// XOR [input] with the ChaCha20 keystream starting at [counter].
Uint8List chacha20Xor(
  List<int> key,
  int counter,
  List<int> nonce,
  List<int> input,
) {
  final out = Uint8List(input.length);
  var offset = 0;
  var ctr = counter;
  while (offset < input.length) {
    final block = chacha20Block(key, ctr & 0xffffffff, nonce);
    final take = (input.length - offset) < 64 ? (input.length - offset) : 64;
    for (var i = 0; i < take; i++) {
      out[offset + i] = input[offset + i] ^ block[i];
    }
    offset += take;
    ctr++;
  }
  return out;
}

BigInt _leBytesToBigInt(List<int> bytes) {
  var v = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    v = (v << 8) | BigInt.from(bytes[i] & 0xff);
  }
  return v;
}

Uint8List _bigIntToLeBytes(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  for (var i = 0; i < length; i++) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v = v >> 8;
  }
  return out;
}

final BigInt _poly1305Clamp =
    BigInt.parse('0ffffffc0ffffffc0ffffffc0fffffff', radix: 16);
final BigInt _poly1305Prime = (BigInt.one << 130) - BigInt.from(5);

/// Poly1305 MAC (RFC 8439 Section 2.5). Returns a 16-byte tag.
Uint8List poly1305(List<int> key, List<int> message) {
  if (key.length != 32) {
    throw const QuicCryptoException('Poly1305 key must be 32 bytes');
  }
  final r = _leBytesToBigInt(key.sublist(0, 16)) & _poly1305Clamp;
  final s = _leBytesToBigInt(key.sublist(16, 32));
  var acc = BigInt.zero;
  for (var offset = 0; offset < message.length; offset += 16) {
    final take =
        (message.length - offset) < 16 ? (message.length - offset) : 16;
    final chunk = message.sublist(offset, offset + take);
    final n = _leBytesToBigInt(chunk) + (BigInt.one << (8 * take));
    acc = ((acc + n) * r) % _poly1305Prime;
  }
  final tag = (acc + s) & ((BigInt.one << 128) - BigInt.one);
  return _bigIntToLeBytes(tag, 16);
}

Uint8List _pad16(List<int> data) {
  final rem = data.length % 16;
  return rem == 0 ? Uint8List(0) : Uint8List(16 - rem);
}

Uint8List _poly1305AeadInput(List<int> aad, List<int> ciphertext) {
  return _concat(<List<int>>[
    aad,
    _pad16(aad),
    ciphertext,
    _pad16(ciphertext),
    _u64le(aad.length),
    _u64le(ciphertext.length),
  ]);
}

/// ChaCha20-Poly1305 AEAD encryption. Returns ciphertext || 16-byte tag.
Uint8List chacha20Poly1305Seal({
  required List<int> key,
  required List<int> nonce,
  required List<int> aad,
  required List<int> plaintext,
}) {
  if (key.length != 32) {
    throw const QuicCryptoException('ChaCha20-Poly1305 key must be 32 bytes');
  }
  _checkNonce(nonce);
  final otk = Uint8List.sublistView(chacha20Block(key, 0, nonce), 0, 32);
  final ciphertext = chacha20Xor(key, 1, nonce, plaintext);
  final tag = poly1305(otk, _poly1305AeadInput(aad, ciphertext));
  return _concat(<List<int>>[ciphertext, tag]);
}

/// ChaCha20-Poly1305 AEAD decryption. Throws [QuicCryptoException] on failure.
Uint8List chacha20Poly1305Open({
  required List<int> key,
  required List<int> nonce,
  required List<int> aad,
  required List<int> ciphertextAndTag,
}) {
  if (key.length != 32) {
    throw const QuicCryptoException('ChaCha20-Poly1305 key must be 32 bytes');
  }
  _checkNonce(nonce);
  if (ciphertextAndTag.length < 16) {
    throw const QuicCryptoException(
        'ChaCha20-Poly1305 input shorter than tag');
  }
  final input = ciphertextAndTag is Uint8List
      ? ciphertextAndTag
      : Uint8List.fromList(ciphertextAndTag);
  final ctLength = input.length - 16;
  final ciphertext = Uint8List.sublistView(input, 0, ctLength);
  final tag = Uint8List.sublistView(input, ctLength);
  final otk = Uint8List.sublistView(chacha20Block(key, 0, nonce), 0, 32);
  final expected = poly1305(otk, _poly1305AeadInput(aad, ciphertext));
  if (!constantTimeEquals(tag, expected)) {
    throw const QuicCryptoException('ChaCha20-Poly1305 authentication failed');
  }
  return chacha20Xor(key, 1, nonce, ciphertext);
}

/// QUIC ChaCha20 header-protection mask (RFC 9001 Section 5.4.4).
Uint8List chacha20HeaderProtectionMask(List<int> hpKey, List<int> sample) {
  if (hpKey.length != 32) {
    throw const QuicCryptoException('ChaCha20 hp key must be 32 bytes');
  }
  if (sample.length < 16) {
    throw const QuicCryptoException('Header protection sample too short');
  }
  final counter = _readU32le(sample, 0);
  final s = sample is Uint8List ? sample : Uint8List.fromList(sample);
  final nonce = Uint8List.sublistView(s, 4, 16);
  final block = chacha20Block(hpKey, counter, nonce);
  return Uint8List.sublistView(block, 0, 5);
}

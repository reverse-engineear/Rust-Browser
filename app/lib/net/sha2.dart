// Pure-Dart SHA-2 implementations (SHA-256, SHA-384, SHA-512).
//
// No external `crypto` package is used. The classes support streaming input
// via [add] and return the digest bytes from [close]. Top-level helpers
// [sha256], [sha384] and [sha512] hash a whole buffer in one call.

import 'dart:typed_data';

abstract class _BufferedHash {
  final Uint8List _pending;
  int _pendingLength = 0;
  int _totalBytes = 0;

  _BufferedHash(int blockSize) : _pending = Uint8List(blockSize);

  int get blockSize;
  int get lengthFieldBytes;
  int get digestLength;

  void _processBlock(Uint8List data, int offset);

  void _appendLength(Uint8List tail, int offset) {
    final bits = BigInt.from(_totalBytes) * BigInt.from(8);
    for (var i = 0; i < lengthFieldBytes; i++) {
      final shift = 8 * (lengthFieldBytes - 1 - i);
      tail[offset + i] = ((bits >> shift) & BigInt.from(0xff)).toInt();
    }
  }

  void add(List<int> data) {
    if (data.isEmpty) return;
    _totalBytes += data.length;
    var offset = 0;
    if (_pendingLength > 0) {
      final need = blockSize - _pendingLength;
      final take = data.length < need ? data.length : need;
      _pending.setRange(_pendingLength, _pendingLength + take, data, offset);
      _pendingLength += take;
      offset += take;
      if (_pendingLength == blockSize) {
        _processBlock(_pending, 0);
        _pendingLength = 0;
      }
    }
    while (offset + blockSize <= data.length) {
      if (data is Uint8List) {
        _processBlock(data, offset);
      } else {
        final block = Uint8List(blockSize);
        block.setRange(0, blockSize, data, offset);
        _processBlock(block, 0);
      }
      offset += blockSize;
    }
    if (offset < data.length) {
      final remaining = data.length - offset;
      _pending.setRange(0, remaining, data, offset);
      _pendingLength = remaining;
    }
  }

  Uint8List close() {
    final totalTail =
        ((_pendingLength + 1 + lengthFieldBytes + blockSize - 1) ~/ blockSize) *
            blockSize;
    final tail = Uint8List(totalTail);
    if (_pendingLength > 0) {
      tail.setRange(0, _pendingLength, _pending);
    }
    tail[_pendingLength] = 0x80;
    _appendLength(tail, totalTail - lengthFieldBytes);
    for (var offset = 0; offset < totalTail; offset += blockSize) {
      _processBlock(tail, offset);
    }
    final out = Uint8List(digestLength);
    _writeDigest(out);
    return out;
  }

  void _writeDigest(Uint8List out);
}

int _rotr32(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

int _rotr64(int x, int n) => ((x >>> n) | (x << (64 - n)));

const List<int> _k256 = <int>[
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

class Sha256 extends _BufferedHash {
  final List<int> _h = <int>[
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
  ];

  Sha256() : super(64);

  @override
  int get blockSize => 64;

  @override
  int get lengthFieldBytes => 8;

  @override
  int get digestLength => 32;

  @override
  void _processBlock(Uint8List data, int offset) {
    final w = List<int>.filled(64, 0);
    for (var i = 0; i < 16; i++) {
      final p = offset + i * 4;
      w[i] = ((data[p] << 24) |
              (data[p + 1] << 16) |
              (data[p + 2] << 8) |
              data[p + 3]) &
          0xffffffff;
    }
    for (var i = 16; i < 64; i++) {
      final x = w[i - 15];
      final y = w[i - 2];
      final s0 = _rotr32(x, 7) ^ _rotr32(x, 18) ^ (x >>> 3);
      final s1 = _rotr32(y, 17) ^ _rotr32(y, 19) ^ (y >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + _k256[i] + w[i]) & 0xffffffff;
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
    _h[0] = (_h[0] + a) & 0xffffffff;
    _h[1] = (_h[1] + b) & 0xffffffff;
    _h[2] = (_h[2] + c) & 0xffffffff;
    _h[3] = (_h[3] + d) & 0xffffffff;
    _h[4] = (_h[4] + e) & 0xffffffff;
    _h[5] = (_h[5] + f) & 0xffffffff;
    _h[6] = (_h[6] + g) & 0xffffffff;
    _h[7] = (_h[7] + h) & 0xffffffff;
  }

  @override
  void _writeDigest(Uint8List out) {
    for (var i = 0; i < 8; i++) {
      final v = _h[i];
      out[i * 4] = (v >>> 24) & 0xff;
      out[i * 4 + 1] = (v >>> 16) & 0xff;
      out[i * 4 + 2] = (v >>> 8) & 0xff;
      out[i * 4 + 3] = v & 0xff;
    }
  }
}

const List<int> _k512 = <int>[
  0x428a2f98d728ae22,
  0x7137449123ef65cd,
  0xb5c0fbcfec4d3b2f,
  0xe9b5dba58189dbbc,
  0x3956c25bf348b538,
  0x59f111f1b605d019,
  0x923f82a4af194f9b,
  0xab1c5ed5da6d8118,
  0xd807aa98a3030242,
  0x12835b0145706fbe,
  0x243185be4ee4b28c,
  0x550c7dc3d5ffb4e2,
  0x72be5d74f27b896f,
  0x80deb1fe3b1696b1,
  0x9bdc06a725c71235,
  0xc19bf174cf692694,
  0xe49b69c19ef14ad2,
  0xefbe4786384f25e3,
  0x0fc19dc68b8cd5b5,
  0x240ca1cc77ac9c65,
  0x2de92c6f592b0275,
  0x4a7484aa6ea6e483,
  0x5cb0a9dcbd41fbd4,
  0x76f988da831153b5,
  0x983e5152ee66dfab,
  0xa831c66d2db43210,
  0xb00327c898fb213f,
  0xbf597fc7beef0ee4,
  0xc6e00bf33da88fc2,
  0xd5a79147930aa725,
  0x06ca6351e003826f,
  0x142929670a0e6e70,
  0x27b70a8546d22ffc,
  0x2e1b21385c26c926,
  0x4d2c6dfc5ac42aed,
  0x53380d139d95b3df,
  0x650a73548baf63de,
  0x766a0abb3c77b2a8,
  0x81c2c92e47edaee6,
  0x92722c851482353b,
  0xa2bfe8a14cf10364,
  0xa81a664bbc423001,
  0xc24b8b70d0f89791,
  0xc76c51a30654be30,
  0xd192e819d6ef5218,
  0xd69906245565a910,
  0xf40e35855771202a,
  0x106aa07032bbd1b8,
  0x19a4c116b8d2d0c8,
  0x1e376c085141ab53,
  0x2748774cdf8eeb99,
  0x34b0bcb5e19b48a8,
  0x391c0cb3c5c95a63,
  0x4ed8aa4ae3418acb,
  0x5b9cca4f7763e373,
  0x682e6ff3d6b2b8a3,
  0x748f82ee5defb2fc,
  0x78a5636f43172f60,
  0x84c87814a1f0ab72,
  0x8cc702081a6439ec,
  0x90befffa23631e28,
  0xa4506cebde82bde9,
  0xbef9a3f7b2c67915,
  0xc67178f2e372532b,
  0xca273eceea26619c,
  0xd186b8c721c0c207,
  0xeada7dd6cde0eb1e,
  0xf57d4f7fee6ed178,
  0x06f067aa72176fba,
  0x0a637dc5a2c898a6,
  0x113f9804bef90dae,
  0x1b710b35131c471b,
  0x28db77f523047d84,
  0x32caab7b40c72493,
  0x3c9ebe0a15c9bebc,
  0x431d67c49c100d4c,
  0x4cc5d4becb3e42b6,
  0x597f299cfc657e2a,
  0x5fcb6fab3ad6faec,
  0x6c44198c4a475817,
];

abstract class _Sha512Base extends _BufferedHash {
  final List<int> _h = List<int>.filled(8, 0);

  _Sha512Base(List<int> iv) : super(128) {
    for (var i = 0; i < 8; i++) {
      _h[i] = iv[i];
    }
  }

  @override
  int get blockSize => 128;

  @override
  int get lengthFieldBytes => 16;

  @override
  void _processBlock(Uint8List data, int offset) {
    final w = List<int>.filled(80, 0);
    for (var i = 0; i < 16; i++) {
      final p = offset + i * 8;
      var value = 0;
      for (var j = 0; j < 8; j++) {
        value = (value << 8) | data[p + j];
      }
      w[i] = value;
    }
    for (var i = 16; i < 80; i++) {
      final x = w[i - 15];
      final y = w[i - 2];
      final s0 = _rotr64(x, 1) ^ _rotr64(x, 8) ^ (x >>> 7);
      final s1 = _rotr64(y, 19) ^ _rotr64(y, 61) ^ (y >>> 6);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];
    for (var i = 0; i < 80; i++) {
      final s1 = _rotr64(e, 14) ^ _rotr64(e, 18) ^ _rotr64(e, 41);
      final ch = (e & f) ^ ((~e) & g);
      final temp1 = h + s1 + ch + _k512[i] + w[i];
      final s0 = _rotr64(a, 28) ^ _rotr64(a, 34) ^ _rotr64(a, 39);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = s0 + maj;
      h = g;
      g = f;
      f = e;
      e = d + temp1;
      d = c;
      c = b;
      b = a;
      a = temp1 + temp2;
    }
    _h[0] = _h[0] + a;
    _h[1] = _h[1] + b;
    _h[2] = _h[2] + c;
    _h[3] = _h[3] + d;
    _h[4] = _h[4] + e;
    _h[5] = _h[5] + f;
    _h[6] = _h[6] + g;
    _h[7] = _h[7] + h;
  }

  @override
  void _writeDigest(Uint8List out) {
    final words = digestLength ~/ 8;
    for (var i = 0; i < words; i++) {
      final v = _h[i];
      for (var j = 0; j < 8; j++) {
        out[i * 8 + j] = (v >>> (56 - j * 8)) & 0xff;
      }
    }
  }
}

class Sha384 extends _Sha512Base {
  Sha384()
      : super(const <int>[
          0xcbbb9d5dc1059ed8,
          0x629a292a367cd507,
          0x9159015a3070dd17,
          0x152fecd8f70e5939,
          0x67332667ffc00b31,
          0x8eb44a8768581511,
          0xdb0c2e0d64f98fa7,
          0x47b5481dbefa4fa4,
        ]);

  @override
  int get digestLength => 48;
}

class Sha512 extends _Sha512Base {
  Sha512()
      : super(const <int>[
          0x6a09e667f3bcc908,
          0xbb67ae8584caa73b,
          0x3c6ef372fe94f82b,
          0xa54ff53a5f1d36f1,
          0x510e527fade682d1,
          0x9b05688c2b3e6c1f,
          0x1f83d9abfb41bd6b,
          0x5be0cd19137e2179,
        ]);

  @override
  int get digestLength => 64;
}

Uint8List sha256(List<int> data) => (Sha256()..add(data)).close();
Uint8List sha384(List<int> data) => (Sha384()..add(data)).close();
Uint8List sha512(List<int> data) => (Sha512()..add(data)).close();

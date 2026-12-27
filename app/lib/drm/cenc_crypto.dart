// Pure-Dart AES + CENC sample decryption primitives.
//
// Used by the DRM downloader for encrypted MP4-wrapped subtitle tracks
// (`wvtt`/`stpp`) so subtitle samples can be decrypted without an FFmpeg
// round-trip. Supports AES-128/192/256, CENC/CENS AES-CTR, CBCS pattern
// AES-CBC and CBC1 AES-CBC (with PKCS#7 unpadding per subsample).
//
// This file has no Flutter/FFI dependencies so it is directly unit-testable.

import 'dart:math' as math;
import 'dart:typed_data';

/// One CENC subsample entry: `clearBytes` of clear data followed by
/// `encryptedBytes` of protected data.
class CencSubsample {
  final int clearBytes;
  final int encryptedBytes;

  const CencSubsample(this.clearBytes, this.encryptedBytes);

  @override
  String toString() => 'CencSubsample(clear=$clearBytes, encrypted=$encryptedBytes)';
}

Uint8List hexToBytes(String hex) {
  var t = hex.trim().replaceFirst(RegExp(r'^0[xX]'), '');
  if (t.length.isOdd) t = '0$t';
  final out = Uint8List(t.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(t.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String bytesToHex(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write((b & 0xff).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

// ---------------------------------------------------------------------------
// AES block cipher (FIPS-197)
// ---------------------------------------------------------------------------

class AesBlockCipher {
  static List<int>? _sboxCache;
  static List<int>? _invSboxCache;

  final List<Uint8List> _roundKeys;
  final int rounds;

  AesBlockCipher(List<int> key) : this._(key, _expandKey(key));
  AesBlockCipher._(List<int> key, this._roundKeys) : rounds = _roundKeys.length - 1;

  static List<int> get _sbox => _sboxCache ??= _buildSbox();
  static List<int> get _invSbox => _invSboxCache ??= _buildInvSbox(_sbox);

  static int _xtime(int x) => ((x << 1) ^ ((x & 0x80) != 0 ? 0x1b : 0)) & 0xff;

  static int _gmul(int a, int b) {
    var p = 0;
    var x = a & 0xff;
    var y = b & 0xff;
    for (var i = 0; i < 8; i++) {
      if ((y & 1) != 0) p ^= x;
      final hi = x & 0x80;
      x = (x << 1) & 0xff;
      if (hi != 0) x ^= 0x1b;
      y >>= 1;
    }
    return p;
  }

  static int _gpow(int a, int n) {
    var r = 1;
    var base = a & 0xff;
    var e = n;
    while (e > 0) {
      if ((e & 1) != 0) r = _gmul(r, base);
      base = _gmul(base, base);
      e >>= 1;
    }
    return r;
  }

  static int _rotl8(int x, int n) => ((x << n) | (x >> (8 - n))) & 0xff;

  static List<int> _buildSbox() {
    final s = List<int>.filled(256, 0);
    for (var x = 0; x < 256; x++) {
      final inv = x == 0 ? 0 : _gpow(x, 254);
      s[x] = inv ^
          _rotl8(inv, 1) ^
          _rotl8(inv, 2) ^
          _rotl8(inv, 3) ^
          _rotl8(inv, 4) ^
          0x63;
    }
    return s;
  }

  static List<int> _buildInvSbox(List<int> sbox) {
    final inv = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      inv[sbox[i]] = i;
    }
    return inv;
  }

  static List<Uint8List> _expandKey(List<int> key) {
    if (key.length != 16 && key.length != 24 && key.length != 32) {
      throw ArgumentError('AES key must be 16, 24 or 32 bytes (got ${key.length})');
    }
    final nk = key.length ~/ 4;
    final nr = nk + 6;
    final totalWords = 4 * (nr + 1);
    final w = List<int>.filled(totalWords * 4, 0);
    for (var i = 0; i < key.length; i++) {
      w[i] = key[i] & 0xff;
    }
    final sbox = _sbox;
    var rcon = 1;
    for (var i = nk; i < totalWords; i++) {
      var t0 = w[(i - 1) * 4];
      var t1 = w[(i - 1) * 4 + 1];
      var t2 = w[(i - 1) * 4 + 2];
      var t3 = w[(i - 1) * 4 + 3];
      if (i % nk == 0) {
        // RotWord + SubWord + Rcon
        final tmp = t0;
        t0 = sbox[t1] ^ rcon;
        t1 = sbox[t2];
        t2 = sbox[t3];
        t3 = sbox[tmp];
        rcon = _xtime(rcon);
      } else if (nk > 6 && i % nk == 4) {
        t0 = sbox[t0];
        t1 = sbox[t1];
        t2 = sbox[t2];
        t3 = sbox[t3];
      }
      final prev = (i - nk) * 4;
      w[i * 4] = w[prev] ^ t0;
      w[i * 4 + 1] = w[prev + 1] ^ t1;
      w[i * 4 + 2] = w[prev + 2] ^ t2;
      w[i * 4 + 3] = w[prev + 3] ^ t3;
    }
    return List<Uint8List>.generate(
      nr + 1,
      (r) => Uint8List.fromList(w.sublist(r * 16, (r + 1) * 16)),
    );
  }

  static int _idx(int r, int c) => r + 4 * c;

  void _addRoundKey(List<int> state, Uint8List rk) {
    for (var i = 0; i < 16; i++) {
      state[i] ^= rk[i];
    }
  }

  void _subBytes(List<int> state, List<int> box) {
    for (var i = 0; i < 16; i++) {
      state[i] = box[state[i]];
    }
  }

  void _shiftRows(List<int> state, {required bool inverse}) {
    final copy = List<int>.from(state);
    for (var r = 1; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        final srcCol = inverse ? (c - r + 4) % 4 : (c + r) % 4;
        state[_idx(r, c)] = copy[_idx(r, srcCol)];
      }
    }
  }

  void _mixColumns(List<int> state, {required bool inverse}) {
    for (var c = 0; c < 4; c++) {
      final a0 = state[_idx(0, c)];
      final a1 = state[_idx(1, c)];
      final a2 = state[_idx(2, c)];
      final a3 = state[_idx(3, c)];
      if (!inverse) {
        state[_idx(0, c)] = _xtime(a0) ^ (_xtime(a1) ^ a1) ^ a2 ^ a3;
        state[_idx(1, c)] = a0 ^ _xtime(a1) ^ (_xtime(a2) ^ a2) ^ a3;
        state[_idx(2, c)] = a0 ^ a1 ^ _xtime(a2) ^ (_xtime(a3) ^ a3);
        state[_idx(3, c)] = (_xtime(a0) ^ a0) ^ a1 ^ a2 ^ _xtime(a3);
      } else {
        state[_idx(0, c)] = _gmul(a0, 14) ^ _gmul(a1, 11) ^ _gmul(a2, 13) ^ _gmul(a3, 9);
        state[_idx(1, c)] = _gmul(a0, 9) ^ _gmul(a1, 14) ^ _gmul(a2, 11) ^ _gmul(a3, 13);
        state[_idx(2, c)] = _gmul(a0, 13) ^ _gmul(a1, 9) ^ _gmul(a2, 14) ^ _gmul(a3, 11);
        state[_idx(3, c)] = _gmul(a0, 11) ^ _gmul(a1, 13) ^ _gmul(a2, 9) ^ _gmul(a3, 14);
      }
    }
  }

  Uint8List encryptBlock(List<int> input) {
    if (input.length != 16) throw ArgumentError('AES block must be 16 bytes');
    final state = List<int>.filled(16, 0);
    for (var i = 0; i < 16; i++) {
      state[i] = input[i] & 0xff;
    }
    _addRoundKey(state, _roundKeys[0]);
    for (var round = 1; round < rounds; round++) {
      _subBytes(state, _sbox);
      _shiftRows(state, inverse: false);
      _mixColumns(state, inverse: false);
      _addRoundKey(state, _roundKeys[round]);
    }
    _subBytes(state, _sbox);
    _shiftRows(state, inverse: false);
    _addRoundKey(state, _roundKeys[rounds]);
    return Uint8List.fromList(state);
  }

  Uint8List decryptBlock(List<int> input) {
    if (input.length != 16) throw ArgumentError('AES block must be 16 bytes');
    final state = List<int>.filled(16, 0);
    for (var i = 0; i < 16; i++) {
      state[i] = input[i] & 0xff;
    }
    _addRoundKey(state, _roundKeys[rounds]);
    for (var round = rounds - 1; round >= 1; round--) {
      _shiftRows(state, inverse: true);
      _subBytes(state, _invSbox);
      _addRoundKey(state, _roundKeys[round]);
      _mixColumns(state, inverse: true);
    }
    _shiftRows(state, inverse: true);
    _subBytes(state, _invSbox);
    _addRoundKey(state, _roundKeys[0]);
    return Uint8List.fromList(state);
  }
}

// ---------------------------------------------------------------------------
// AES-CTR / mode helpers
// ---------------------------------------------------------------------------

/// Normalize a CENC IV into a 16-byte initial counter block.
/// 8-byte IVs are the most-significant 64 bits (padded with 8 zero bytes);
/// 16-byte IVs are used verbatim.
Uint8List cencCounterBlock(List<int> iv) {
  final block = Uint8List(16);
  if (iv.length == 8) {
    block.setAll(0, iv);
  } else if (iv.length == 16) {
    block.setAll(0, iv);
  } else if (iv.length < 16) {
    block.setAll(0, iv);
  } else {
    block.setAll(0, iv.sublist(0, 16));
  }
  return block;
}

class _CtrKeystream {
  final AesBlockCipher _aes;
  final Uint8List _counter;
  Uint8List _block = Uint8List(0);
  int _pos = 16;

  _CtrKeystream(List<int> key, List<int> iv)
      : _aes = AesBlockCipher(key),
        _counter = cencCounterBlock(iv);

  void _nextBlock() {
    _block = _aes.encryptBlock(_counter);
    _pos = 0;
    for (var i = 15; i >= 0; i--) {
      _counter[i] = (_counter[i] + 1) & 0xff;
      if (_counter[i] != 0) break;
    }
  }

  void xorInto(Uint8List target, int start, int length) {
    var written = 0;
    while (written < length) {
      if (_pos >= 16) _nextBlock();
      final n = math.min(16 - _pos, length - written);
      for (var i = 0; i < n; i++) {
        target[start + written + i] ^= _block[_pos + i];
      }
      _pos += n;
      written += n;
    }
  }
}

/// AES-CTR XOR (symmetric). [iv] may be 8 or 16 bytes; CENC uses an 8-byte
/// IV as the high 64 bits of the 128-bit counter block.
Uint8List aesCtrCrypt(List<int> key, List<int> iv, Uint8List data) {
  final out = Uint8List.fromList(data);
  final stream = _CtrKeystream(key, iv);
  stream.xorInto(out, 0, out.length);
  return out;
}

/// AES-CBC decrypt/encrypt without padding. Optionally applies a cbcs pattern
/// (`cryptBlocks` encrypted blocks followed by `skipBlocks` clear blocks).
/// Blocks outside the pattern (and any trailing partial block) are copied
/// unchanged. CBC chaining only advances on encrypted blocks.
Uint8List aesCbcCryptNoPadding(
  List<int> key,
  List<int> iv,
  Uint8List data, {
  required bool encrypt,
  int cryptBlocks = 0,
  int skipBlocks = 0,
}) {
  if (iv.length != 16) {
    throw ArgumentError('AES-CBC IV must be 16 bytes (got ${iv.length})');
  }
  final aes = AesBlockCipher(key);
  final out = Uint8List.fromList(data);
  final fullBlocks = data.length ~/ 16;
  final usePattern = cryptBlocks > 0;
  final cycle = usePattern ? cryptBlocks + skipBlocks : 0;
  var prev = Uint8List.fromList(iv);
  for (var b = 0; b < fullBlocks; b++) {
    final isEncrypted = !usePattern || (b % cycle) < cryptBlocks;
    if (!isEncrypted) continue;
    final off = b * 16;
    final ct = Uint8List.sublistView(out, off, off + 16);
    if (encrypt) {
      final xored = Uint8List(16);
      for (var i = 0; i < 16; i++) {
        xored[i] = data[off + i] ^ prev[i];
      }
      final encrypted = aes.encryptBlock(xored);
      out.setAll(off, encrypted);
      prev = encrypted;
    } else {
      final cipherBlock = Uint8List.fromList(ct);
      final dec = aes.decryptBlock(cipherBlock);
      for (var i = 0; i < 16; i++) {
        out[off + i] = dec[i] ^ prev[i];
      }
      prev = cipherBlock;
    }
  }
  return out;
}

Uint8List aesCbcEncryptNoPadding(
  List<int> key,
  List<int> iv,
  Uint8List data, {
  int cryptBlocks = 0,
  int skipBlocks = 0,
}) =>
    aesCbcCryptNoPadding(key, iv, data,
        encrypt: true, cryptBlocks: cryptBlocks, skipBlocks: skipBlocks);

Uint8List aesCbcDecryptNoPadding(
  List<int> key,
  List<int> iv,
  Uint8List data, {
  int cryptBlocks = 0,
  int skipBlocks = 0,
}) =>
    aesCbcCryptNoPadding(key, iv, data,
        encrypt: false, cryptBlocks: cryptBlocks, skipBlocks: skipBlocks);

Uint8List _stripPkcs7(Uint8List data) {
  if (data.isEmpty) return data;
  final pad = data.last;
  if (pad < 1 || pad > 16 || pad > data.length) return data;
  for (var i = data.length - pad; i < data.length; i++) {
    if (data[i] != pad) return data;
  }
  return Uint8List.sublistView(data, 0, data.length - pad);
}

/// Decrypt one CENC/CENS/CBCS/CBC1 sample. [subsamples] describes clear and
/// encrypted byte ranges; an empty list means the whole sample is encrypted.
/// [iv] may be the per-sample IV or the constant IV from `tenc`.
Uint8List cencDecryptSample({
  required List<int> key,
  required List<int> iv,
  required Uint8List data,
  String scheme = 'cenc',
  List<CencSubsample> subsamples = const [],
  int cryptBlocks = 0,
  int skipBlocks = 0,
}) {
  final s = scheme.toLowerCase();
  final out = Uint8List.fromList(data);
  final ranges = subsamples.isEmpty
      ? [CencSubsample(0, data.length)]
      : subsamples;
  var cursor = 0;
  if (s == 'cenc' || s == 'cens') {
    _CtrKeystream? stream;
    for (final sub in ranges) {
      final clear = sub.clearBytes;
      final enc = sub.encryptedBytes;
      if (cursor + clear + enc > out.length) {
        throw ArgumentError('CENC subsample exceeds sample length');
      }
      cursor += clear;
      if (enc > 0) {
        if (s == 'cens' && cryptBlocks > 0) {
          // Pattern AES-CTR: encrypt cryptBlocks 16-byte blocks, skip
          // skipBlocks blocks. Keystream is consumed only on encrypted bytes.
          stream ??= _CtrKeystream(key, iv);
          var remaining = enc;
          var blockIdx = 0;
          final cycle = cryptBlocks + skipBlocks;
          while (remaining > 0) {
            final take = math.min(16, remaining);
            final crypted = (blockIdx % cycle) < cryptBlocks;
            if (crypted) stream.xorInto(out, cursor, take);
            cursor += take;
            remaining -= take;
            blockIdx++;
          }
        } else {
          stream ??= _CtrKeystream(key, iv);
          stream.xorInto(out, cursor, enc);
          cursor += enc;
        }
      } else {
        cursor += enc;
      }
    }
    return out;
  }
  if (s == 'cbcs') {
    for (final sub in ranges) {
      final clear = sub.clearBytes;
      final enc = sub.encryptedBytes;
      if (cursor + clear + enc > out.length) {
        throw ArgumentError('CBCS subsample exceeds sample length');
      }
      cursor += clear;
      if (enc > 0) {
        final region = Uint8List.sublistView(out, cursor, cursor + enc);
        final dec = aesCbcCryptNoPadding(
          key,
          iv,
          region,
          encrypt: false,
          cryptBlocks: cryptBlocks,
          skipBlocks: skipBlocks,
        );
        out.setAll(cursor, dec);
        cursor += enc;
      }
    }
    return out;
  }
  if (s == 'cbc1') {
    for (final sub in ranges) {
      final clear = sub.clearBytes;
      final enc = sub.encryptedBytes;
      if (cursor + clear + enc > out.length) {
        throw ArgumentError('CBC1 subsample exceeds sample length');
      }
      cursor += clear;
      if (enc > 0) {
        final region = Uint8List.sublistView(out, cursor, cursor + enc);
        var dec = aesCbcCryptNoPadding(key, iv, region, encrypt: false);
        if (subsamples.isEmpty) {
          dec = _stripPkcs7(dec);
        } else {
          dec = _stripPkcs7(dec);
        }
        // CBC1 can shrink by the padding length; splice it in and adjust the
        // output buffer length.
        final rebuilt = BytesBuilder(copy: false)
          ..add(out.sublist(0, cursor))
          ..add(dec)
          ..add(out.sublist(cursor + enc));
        return rebuilt.takeBytes();
      }
    }
    return out;
  }
  throw ArgumentError('Unsupported CENC scheme "$scheme"');
}

/// Encrypt one sample with the same scheme semantics (used by tests and
/// synthetic fixtures). CBCS/CBC1 input must be block-aligned for cbc1.
Uint8List cencEncryptSample({
  required List<int> key,
  required List<int> iv,
  required Uint8List data,
  String scheme = 'cenc',
  List<CencSubsample> subsamples = const [],
  int cryptBlocks = 0,
  int skipBlocks = 0,
}) {
  final s = scheme.toLowerCase();
  final out = Uint8List.fromList(data);
  final ranges = subsamples.isEmpty ? [CencSubsample(0, data.length)] : subsamples;
  var cursor = 0;
  if (s == 'cenc' || s == 'cens') {
    _CtrKeystream? stream;
    for (final sub in ranges) {
      cursor += sub.clearBytes;
      final enc = sub.encryptedBytes;
      if (enc > 0) {
        stream ??= _CtrKeystream(key, iv);
        stream.xorInto(out, cursor, enc);
        cursor += enc;
      }
    }
    return out;
  }
  if (s == 'cbcs') {
    for (final sub in ranges) {
      cursor += sub.clearBytes;
      final enc = sub.encryptedBytes;
      if (enc > 0) {
        final region = Uint8List.sublistView(out, cursor, cursor + enc);
        // Copy first so encryption reads plaintext, not overwritten bytes.
        final plain = Uint8List.fromList(region);
        final encrypted = aesCbcCryptNoPadding(
          key,
          iv,
          plain,
          encrypt: true,
          cryptBlocks: cryptBlocks,
          skipBlocks: skipBlocks,
        );
        out.setAll(cursor, encrypted);
        cursor += enc;
      }
    }
    return out;
  }
  if (s == 'cbc1') {
    for (final sub in ranges) {
      cursor += sub.clearBytes;
      final enc = sub.encryptedBytes;
      if (enc > 0) {
        final region = Uint8List.fromList(out.sublist(cursor, cursor + enc));
        final encrypted = aesCbcCryptNoPadding(key, iv, region, encrypt: true);
        out.setAll(cursor, encrypted);
        cursor += enc;
      }
    }
    return out;
  }
  throw ArgumentError('Unsupported CENC scheme "$scheme"');
}

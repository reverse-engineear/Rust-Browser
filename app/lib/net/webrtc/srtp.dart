// SRTP / SRTCP (RFC 3711, RFC 7714) with AES-CM and AES-GCM profiles.
//
// Implemented:
//   - SRTP AES-CM PRF key derivation (RFC 3711 Section 4.3.1 / 4.3.3),
//     labels 0x00..0x05, optional key_derivation_rate, AES-128 and AES-256
//     master keys (RFC 6188 / RFC 7714 Section 11)
//   - AES_CM_128_HMAC_SHA1_80 (0x0001): AES-128-CTR payload encryption,
//     HMAC-SHA1-80 authentication
//   - AEAD_AES_128_GCM (0x0007) and AEAD_AES_256_GCM (0x0008):
//     RFC 7714 GCM nonce formation (RTP: 0x0000 || SSRC || ROC || SEQ;
//     RTCP: 0x0000 || SSRC || 0x0000 || 0+index), RTP header AAD, SRTCP
//     header+ESRTCP AAD, 16-byte tag verification and replay protection
//   - implicit packet index estimation, ROC / s_l update (RFC 3711
//     Appendix A), sender rollover handling across sequence wrap
//   - sliding-window replay protection (default 64 packets)
//   - SRTCP: E-bit and explicit 31-bit index, separate key labels 3/4/5,
//     separate replay window, optional encryption bypass
//   - optional Master Key Identifier (MKI) on SRTP/SRTCP packets
//
// Verified with RFC 3711 Appendix B vectors, RFC 7714 Section 16/17 vectors
// and roundtrip/tamper tests.

import 'dart:typed_data';

import 'webrtc_crypto.dart';

class SrtpException implements Exception {
  final String message;
  const SrtpException(this.message);

  @override
  String toString() => 'SrtpException: $message';
}

enum SrtpProtectionProfile {
  aesCm128HmacSha1_80(
    sdpName: 'AES_CM_128_HMAC_SHA1_80',
    masterKeyLength: 16,
    masterSaltLength: 14,
    authTagLength: 10,
    ianaId: 0x0001,
    isAead: false,
  ),
  aeadAes128Gcm(
    sdpName: 'AEAD_AES_128_GCM',
    masterKeyLength: 16,
    masterSaltLength: 12,
    authTagLength: 16,
    ianaId: 0x0007,
    isAead: true,
  ),
  aeadAes256Gcm(
    sdpName: 'AEAD_AES_256_GCM',
    masterKeyLength: 32,
    masterSaltLength: 12,
    authTagLength: 16,
    ianaId: 0x0008,
    isAead: true,
  );

  final String sdpName;
  final int masterKeyLength;
  final int masterSaltLength;
  final int authTagLength;
  final int ianaId;
  final bool isAead;

  const SrtpProtectionProfile({
    required this.sdpName,
    required this.masterKeyLength,
    required this.masterSaltLength,
    required this.authTagLength,
    required this.ianaId,
    required this.isAead,
  });

  static SrtpProtectionProfile? byIanaId(int id) {
    for (final profile in values) {
      if (profile.ianaId == id) return profile;
    }
    return null;
  }

  static SrtpProtectionProfile? bySdpName(String name) {
    final normalized = name.trim().toUpperCase();
    for (final profile in values) {
      if (profile.sdpName.toUpperCase() == normalized) return profile;
    }
    return null;
  }
}

/// Derived SRTP/SRTCP session keys for one key-derivation epoch.
class SrtpSessionKeys {
  final Uint8List encryptionKey;
  final Uint8List authenticationKey;
  final Uint8List salt;

  SrtpSessionKeys({
    required List<int> encryptionKey,
    required List<int> authenticationKey,
    required List<int> salt,
  })  : encryptionKey = Uint8List.fromList(encryptionKey),
        authenticationKey = Uint8List.fromList(authenticationKey),
        salt = Uint8List.fromList(salt);
}

/// Low-level RFC 3711 key derivation helpers.
class SrtpKeyDerivation {
  static const int labelSrtpEncryption = 0x00;
  static const int labelSrtpAuth = 0x01;
  static const int labelSrtpSalt = 0x02;
  static const int labelRtcpEncryption = 0x03;
  static const int labelRtcpAuth = 0x04;
  static const int labelRtcpSalt = 0x05;

  /// Derives [length] bytes with the AES-CM PRF:
  /// `x = (label || r) XOR master_salt` right-aligned, `IV = x * 2^16`.
  static Uint8List deriveKey({
    required List<int> masterKey,
    required List<int> masterSalt,
    required int label,
    required int length,
    int index = 0,
    int keyDerivationRate = 0,
  }) {
    if (masterKey.length != 16 && masterKey.length != 32) {
      throw const SrtpException('AES-CM master key must be 16 or 32 bytes');
    }
    if (masterSalt.length != 14 && masterSalt.length != 12) {
      throw const SrtpException('AES-CM master salt must be 12 or 14 bytes');
    }
    if (keyDerivationRate < 0 ||
        (keyDerivationRate != 0 &&
            (keyDerivationRate & (keyDerivationRate - 1)) != 0)) {
      throw const SrtpException(
          'key derivation rate must be 0 or a power of 2');
    }
    // AEAD profiles use a 96-bit master salt; the legacy CTR-mode KDF
    // consumes a 112-bit salt, so right-pad with two zero bytes (RFC 7714
    // Section 11 / libsrtp behavior).
    final x = Uint8List(14);
    x.setRange(0, masterSalt.length, masterSalt);
    // label occupies byte 7 when the 8-bit label + 48-bit r are right-aligned
    // against the 14-byte padded master salt.
    x[7] ^= label & 0xff;
    if (keyDerivationRate != 0) {
      final r = index ~/ keyDerivationRate;
      for (var i = 0; i < 6; i++) {
        x[8 + i] ^= (r >> (8 * (5 - i))) & 0xff;
      }
    }
    final counter = Uint8List(16);
    counter.setRange(0, 14, x);
    // Counter block is x * 2^16: two zero bytes at the end.
    return aesCtrXorRaw(masterKey, counter, Uint8List(length));
  }

  /// Derives the three SRTP session keys (encryption, auth, salt).
  static SrtpSessionKeys deriveSrtpKeys({
    required List<int> masterKey,
    required List<int> masterSalt,
    int masterKeyLength = 16,
    int authKeyLength = 20,
    int saltLength = 14,
    int index = 0,
    int keyDerivationRate = 0,
  }) {
    return SrtpSessionKeys(
      encryptionKey: deriveKey(
        masterKey: masterKey,
        masterSalt: masterSalt,
        label: labelSrtpEncryption,
        length: masterKeyLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      ),
      authenticationKey: deriveKey(
        masterKey: masterKey,
        masterSalt: masterSalt,
        label: labelSrtpAuth,
        length: authKeyLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      ),
      salt: deriveKey(
        masterKey: masterKey,
        masterSalt: masterSalt,
        label: labelSrtpSalt,
        length: saltLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      ),
    );
  }

  /// Derives the three SRTCP session keys (labels 0x03..0x05).
  static SrtpSessionKeys deriveRtcpKeys({
    required List<int> masterKey,
    required List<int> masterSalt,
    int masterKeyLength = 16,
    int authKeyLength = 20,
    int saltLength = 14,
    int index = 0,
    int keyDerivationRate = 0,
  }) {
    return SrtpSessionKeys(
      encryptionKey: deriveKey(
        masterKey: masterKey,
        masterSalt: masterSalt,
        label: labelRtcpEncryption,
        length: masterKeyLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      ),
      authenticationKey: deriveKey(
        masterKey: masterKey,
        masterSalt: masterSalt,
        label: labelRtcpAuth,
        length: authKeyLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      ),
      salt: deriveKey(
        masterKey: masterKey,
        masterSalt: masterSalt,
        label: labelRtcpSalt,
        length: saltLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      ),
    );
  }
}

/// Sliding-window replay protection (RFC 3711 Section 3.3.2).
class SrtpReplayWindow {
  final int windowSize;
  int _highest = -1;
  BigInt _mask = BigInt.zero;
  late final BigInt _windowMask = (BigInt.one << windowSize) - BigInt.one;

  SrtpReplayWindow({this.windowSize = 64}) {
    if (windowSize < 1 || windowSize > 1024) {
      throw const SrtpException('replay window must be between 1 and 1024');
    }
  }

  int get highestIndex => _highest;

  /// Returns true when [index] is fresh and can be accepted (not replayed,
  /// not older than the window).
  bool check(int index) {
    if (index < 0) return false;
    if (_highest < 0) return true;
    if (index > _highest) return true;
    final diff = _highest - index;
    if (diff >= windowSize) return false;
    return ((_mask >> diff) & BigInt.one) == BigInt.zero;
  }

  /// Marks [index] as received and advances the window when needed.
  void accept(int index) {
    if (index < 0) return;
    if (_highest < 0) {
      _highest = index;
      _mask = BigInt.one;
      return;
    }
    if (index > _highest) {
      final shift = index - _highest;
      if (shift >= windowSize) {
        _mask = BigInt.one;
      } else {
        _mask = ((_mask << shift) | BigInt.one) & _windowMask;
      }
      _highest = index;
    } else {
      final diff = _highest - index;
      if (diff < windowSize) {
        _mask |= BigInt.one << diff;
      }
    }
  }
}

int rtpHeaderLength(List<int> packet) {
  if (packet.length < 12) {
    throw const SrtpException('RTP packet shorter than 12 bytes');
  }
  if ((packet[0] & 0xc0) != 0x80) {
    throw const SrtpException('RTP version must be 2');
  }
  final cc = packet[0] & 0x0f;
  var header = 12 + cc * 4;
  if (header > packet.length) {
    throw const SrtpException('RTP CSRC list exceeds packet length');
  }
  if ((packet[0] & 0x10) != 0) {
    if (header + 4 > packet.length) {
      throw const SrtpException('RTP extension header truncated');
    }
    final words = readU16(packet, header + 2);
    header += 4 + words * 4;
    if (header > packet.length) {
      throw const SrtpException('RTP extension exceeds packet length');
    }
  }
  return header;
}

/// One SRTP/SRTCP cryptographic context (master key + salt, per SSRC pair).
class SrtpSession {
  final Uint8List masterKey;
  final Uint8List masterSalt;
  final SrtpProtectionProfile profile;
  final int keyDerivationRate;
  final int replayWindowSize;
  final Uint8List mki;
  final bool replayProtection;

  late final SrtpSessionKeys _initialRtpKeys;
  late final SrtpSessionKeys _initialRtcpKeys;

  // Sender state.
  int _senderRoc = 0;
  int _senderLastSeq = -1;
  bool _senderStarted = false;
  int _rtcpSenderIndex = 0;

  // Receiver state.
  int _rxRoc = 0;
  int _rxSl = 0;
  bool _rxStarted = false;
  late final SrtpReplayWindow _rtpReplay;
  late final SrtpReplayWindow _rtcpReplay;

  SrtpSession({
    required List<int> masterKey,
    required List<int> masterSalt,
    this.profile = SrtpProtectionProfile.aesCm128HmacSha1_80,
    this.keyDerivationRate = 0,
    this.replayWindowSize = 64,
    List<int>? mki,
    this.replayProtection = true,
  })  : masterKey = Uint8List.fromList(masterKey),
        masterSalt = Uint8List.fromList(masterSalt),
        mki = Uint8List.fromList(mki ?? const <int>[]) {
    if (this.masterKey.length != profile.masterKeyLength) {
      throw SrtpException(
        'master key must be ${profile.masterKeyLength} bytes for ${profile.name}',
      );
    }
    if (this.masterSalt.length != profile.masterSaltLength) {
      throw SrtpException(
        'master salt must be ${profile.masterSaltLength} bytes for ${profile.name}',
      );
    }
    _initialRtpKeys = _deriveRtpKeys(0);
    _initialRtcpKeys = _deriveRtcpKeys(0);
    _rtpReplay = SrtpReplayWindow(windowSize: replayWindowSize);
    _rtcpReplay = SrtpReplayWindow(windowSize: replayWindowSize);
  }

  int get authenticationTagLength => profile.authTagLength;
  int get senderRoc => _senderRoc;
  int get receiverRoc => _rxRoc;
  int get receiverHighestSeq => _rxSl;

  SrtpSessionKeys _deriveRtpKeys(int index) => SrtpKeyDerivation.deriveSrtpKeys(
        masterKey: masterKey,
        masterSalt: masterSalt,
        masterKeyLength: profile.masterKeyLength,
        authKeyLength: profile.isAead ? 0 : 20,
        saltLength: profile.masterSaltLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      );

  SrtpSessionKeys _deriveRtcpKeys(int index) =>
      SrtpKeyDerivation.deriveRtcpKeys(
        masterKey: masterKey,
        masterSalt: masterSalt,
        masterKeyLength: profile.masterKeyLength,
        authKeyLength: profile.isAead ? 0 : 20,
        saltLength: profile.masterSaltLength,
        index: index,
        keyDerivationRate: keyDerivationRate,
      );

  SrtpSessionKeys _rtpKeys(int index) =>
      keyDerivationRate == 0 ? _initialRtpKeys : _deriveRtpKeys(index);

  SrtpSessionKeys _rtcpKeys(int index) =>
      keyDerivationRate == 0 ? _initialRtcpKeys : _deriveRtcpKeys(index);

  static Uint8List _buildIv(List<int> salt, int ssrc, int index) {
    final iv = Uint8List(16);
    iv.setRange(0, 14, salt);
    writeU32(iv, 4, readU32(iv, 4) ^ (ssrc & 0xffffffff));
    for (var i = 0; i < 6; i++) {
      iv[8 + i] ^= (index >> (8 * (5 - i))) & 0xff;
    }
    return iv;
  }

  /// RFC 7714 Section 8.1 nonce for SRTP AES-GCM:
  /// `(0x0000 || SSRC || ROC || SEQ) XOR salt`.
  static Uint8List gcmRtpNonce(
    List<int> salt,
    int ssrc,
    int roc,
    int seq,
  ) {
    if (salt.length != 12) {
      throw const SrtpException('AES-GCM SRTP salt must be 12 bytes');
    }
    final nonce = Uint8List.fromList(salt.sublist(0, 12));
    final mask = Uint8List(12);
    writeU32(mask, 2, ssrc & 0xffffffff);
    writeU32(mask, 6, roc & 0xffffffff);
    writeU16(mask, 10, seq & 0xffff);
    for (var i = 0; i < 12; i++) {
      nonce[i] ^= mask[i];
    }
    return nonce;
  }

  /// RFC 7714 Section 9.1 nonce for SRTCP AES-GCM:
  /// `(0x0000 || SSRC || 0x0000 || 0+index) XOR salt`.
  static Uint8List gcmRtcpNonce(List<int> salt, int ssrc, int index) {
    if (salt.length != 12) {
      throw const SrtpException('AES-GCM SRTCP salt must be 12 bytes');
    }
    final nonce = Uint8List.fromList(salt.sublist(0, 12));
    final mask = Uint8List(12);
    writeU32(mask, 2, ssrc & 0xffffffff);
    writeU32(mask, 8, index & 0x7fffffff);
    for (var i = 0; i < 12; i++) {
      nonce[i] ^= mask[i];
    }
    return nonce;
  }

  Uint8List _truncatedTag(SrtpSessionKeys keys, List<int> authenticated) {
    final full = hmacSha1(keys.authenticationKey, authenticated);
    return Uint8List.fromList(full.sublist(0, profile.authTagLength));
  }

  /// Protects an RTP packet, returning an SRTP packet.
  Uint8List protectRtp(List<int> rtpPacket) {
    final headerLen = rtpHeaderLength(rtpPacket);
    final seq = readU16(rtpPacket, 2);
    final ssrc = readU32(rtpPacket, 8);
    if (_senderStarted &&
        seq < _senderLastSeq &&
        _senderLastSeq - seq > 0x8000) {
      _senderRoc = (_senderRoc + 1) & 0xffffffff;
    }
    _senderLastSeq = seq;
    _senderStarted = true;
    final index = _senderRoc * 0x10000 + seq;
    final keys = _rtpKeys(index);
    final header = rtpPacket.sublist(0, headerLen);
    final payload = rtpPacket.sublist(headerLen);
    if (profile.isAead) {
      final nonce = gcmRtpNonce(keys.salt, ssrc, _senderRoc, seq);
      final cipherAndTag = aesGcmEncrypt(
        key: keys.encryptionKey,
        nonce: nonce,
        aad: header,
        plaintext: payload,
      );
      return concatBytes(<List<int>>[
        header,
        cipherAndTag,
        if (mki.isNotEmpty) mki,
      ]);
    }
    final iv = _buildIv(keys.salt, ssrc, index);
    final ciphertext = aes128CtrXorRaw(keys.encryptionKey, iv, payload);
    final authenticated = concatBytes(<List<int>>[header, ciphertext]);
    final tag = _truncatedTag(keys, authenticated);
    return concatBytes(<List<int>>[
      authenticated,
      if (mki.isNotEmpty) mki,
      tag,
    ]);
  }

  /// Result of unprotecting a single SRTP packet.
  Uint8List unprotectRtp(List<int> srtpPacket) {
    if (profile.isAead) {
      return _unprotectRtpGcm(srtpPacket);
    }
    final minimum = 12 + mki.length + profile.authTagLength;
    if (srtpPacket.length < minimum) {
      throw const SrtpException('SRTP packet too short');
    }
    final tagOffset = srtpPacket.length - profile.authTagLength;
    final tag = srtpPacket.sublist(tagOffset);
    final body = srtpPacket.sublist(0, tagOffset);
    final mkiOffset = body.length - mki.length;
    if (mkiOffset < 12) {
      throw const SrtpException('SRTP packet shorter than RTP header + MKI');
    }
    if (mki.isNotEmpty && !constantTimeEquals(body.sublist(mkiOffset), mki)) {
      throw const SrtpException('SRTP MKI mismatch');
    }
    final authenticated = body.sublist(0, mkiOffset);
    final headerLen = rtpHeaderLength(authenticated);
    final seq = readU16(authenticated, 2);
    final ssrc = readU32(authenticated, 8);

    final estimate = _estimateReceiverIndex(seq);
    final index = estimate.index;
    final v = estimate.roc;

    if (replayProtection && !_rtpReplay.check(index)) {
      throw const SrtpException('SRTP replay detected');
    }

    final keys = _rtpKeys(index);
    final expectedTag = _truncatedTag(keys, authenticated);
    if (!constantTimeEquals(tag, expectedTag)) {
      throw const SrtpException('SRTP authentication failed');
    }

    final iv = _buildIv(keys.salt, ssrc, index);
    final ciphertext = authenticated.sublist(headerLen);
    final plaintext = aes128CtrXorRaw(keys.encryptionKey, iv, ciphertext);
    final rtp = concatBytes(<List<int>>[
      authenticated.sublist(0, headerLen),
      plaintext,
    ]);

    _updateReceiverIndex(seq, v);
    if (replayProtection) _rtpReplay.accept(index);
    return rtp;
  }

  Uint8List _unprotectRtpGcm(List<int> srtpPacket) {
    final minimum = 12 + mki.length + 16;
    if (srtpPacket.length < minimum) {
      throw const SrtpException('SRTP AEAD packet too short');
    }
    var bodyEnd = srtpPacket.length;
    if (mki.isNotEmpty) {
      final mkiOffset = srtpPacket.length - mki.length;
      if (mkiOffset < 12 + 16) {
        throw const SrtpException('SRTP AEAD packet shorter than MKI');
      }
      if (!constantTimeEquals(
        srtpPacket.sublist(mkiOffset),
        mki,
      )) {
        throw const SrtpException('SRTP MKI mismatch');
      }
      bodyEnd = mkiOffset;
    }
    final body = srtpPacket.sublist(0, bodyEnd);
    final headerLen = rtpHeaderLength(body);
    if (body.length < headerLen + 16) {
      throw const SrtpException('SRTP AEAD ciphertext truncated');
    }
    final seq = readU16(body, 2);
    final ssrc = readU32(body, 8);
    final estimate = _estimateReceiverIndex(seq);
    final index = estimate.index;
    final v = estimate.roc;
    final keys = _rtpKeys(index);
    final header = body.sublist(0, headerLen);
    final cipherAndTag = body.sublist(headerLen);
    final nonce = gcmRtpNonce(keys.salt, ssrc, v, seq);
    Uint8List plaintext;
    try {
      plaintext = aesGcmDecrypt(
        key: keys.encryptionKey,
        nonce: nonce,
        aad: header,
        ciphertextAndTag: cipherAndTag,
      );
    } on WebRtcProtocolException catch (error) {
      throw SrtpException('SRTP AEAD authentication failed: ${error.message}');
    }
    if (replayProtection && !_rtpReplay.check(index)) {
      throw const SrtpException('SRTP replay detected');
    }
    _updateReceiverIndex(seq, v);
    if (replayProtection) _rtpReplay.accept(index);
    return concatBytes(<List<int>>[header, plaintext]);
  }

  ({int roc, int index}) _estimateReceiverIndex(int seq) {
    if (!_rxStarted) {
      return (roc: _rxRoc, index: _rxRoc * 0x10000 + seq);
    }
    int v;
    if (_rxSl < 32768) {
      if (seq - _rxSl > 32768) {
        v = (_rxRoc - 1) & 0xffffffff;
      } else {
        v = _rxRoc;
      }
    } else {
      if (_rxSl - 32768 > seq) {
        v = (_rxRoc + 1) & 0xffffffff;
      } else {
        v = _rxRoc;
      }
    }
    return (roc: v, index: v * 0x10000 + seq);
  }

  void _updateReceiverIndex(int seq, int v) {
    if (!_rxStarted) {
      _rxStarted = true;
      _rxRoc = v;
      _rxSl = seq;
      return;
    }
    if (v == ((_rxRoc - 1) & 0xffffffff)) {
      // Older packet from the previous ROC: no update.
      return;
    }
    if (v == _rxRoc) {
      if (seq > _rxSl) _rxSl = seq;
      return;
    }
    if (v == ((_rxRoc + 1) & 0xffffffff)) {
      _rxRoc = v;
      _rxSl = seq;
    }
  }

  /// Protects an RTCP packet, returning an SRTCP packet.
  Uint8List protectRtcp(List<int> rtcpPacket, {bool encrypt = true}) {
    if (rtcpPacket.length < 8) {
      throw const SrtpException('RTCP packet shorter than 8 bytes');
    }
    if ((rtcpPacket[0] & 0xc0) != 0x80) {
      throw const SrtpException('RTCP version must be 2');
    }
    final ssrc = readU32(rtcpPacket, 4);
    final index = _rtcpSenderIndex;
    _rtcpSenderIndex = (_rtcpSenderIndex + 1) & 0x7fffffff;
    final keys = _rtcpKeys(index);
    final header = rtcpPacket.sublist(0, 8);
    final payload = rtcpPacket.sublist(8);
    final eIndex = ((encrypt ? 1 : 0) << 31) | index;
    final eIndexBytes = be32(eIndex);
    if (profile.isAead) {
      final nonce = gcmRtcpNonce(keys.salt, ssrc, index);
      if (encrypt) {
        final cipherAndTag = aesGcmEncrypt(
          key: keys.encryptionKey,
          nonce: nonce,
          aad: concatBytes(<List<int>>[header, eIndexBytes]),
          plaintext: payload,
        );
        return concatBytes(<List<int>>[
          header,
          cipherAndTag,
          eIndexBytes,
          if (mki.isNotEmpty) mki,
        ]);
      }
      final tag = aesGcmEncrypt(
        key: keys.encryptionKey,
        nonce: nonce,
        aad: concatBytes(<List<int>>[rtcpPacket, eIndexBytes]),
        plaintext: const <int>[],
      );
      return concatBytes(<List<int>>[
        rtcpPacket,
        tag,
        eIndexBytes,
        if (mki.isNotEmpty) mki,
      ]);
    }
    List<int> bodyPayload;
    if (encrypt) {
      final iv = _buildIv(keys.salt, ssrc, index);
      bodyPayload = aes128CtrXorRaw(keys.encryptionKey, iv, payload);
    } else {
      bodyPayload = payload;
    }
    final authenticated = concatBytes(<List<int>>[
      header,
      bodyPayload,
      eIndexBytes,
    ]);
    final tag = _truncatedTag(keys, authenticated);
    return concatBytes(<List<int>>[
      authenticated,
      if (mki.isNotEmpty) mki,
      tag,
    ]);
  }

  /// Unprotects an SRTCP packet, returning the plaintext RTCP packet.
  Uint8List unprotectRtcp(List<int> srtcpPacket) {
    if (profile.isAead) {
      return _unprotectRtcpGcm(srtcpPacket);
    }
    final minimum = 8 + 4 + profile.authTagLength;
    if (srtcpPacket.length < minimum) {
      throw const SrtpException('SRTCP packet too short');
    }
    final tagOffset = srtcpPacket.length - profile.authTagLength;
    final tag = srtcpPacket.sublist(tagOffset);
    final body = srtcpPacket.sublist(0, tagOffset);
    final eIndexOffset = body.length - 4;
    final eIndex = readU32(body, eIndexOffset);
    final encrypted = ((eIndex >>> 31) & 0x1) == 1;
    final index = eIndex & 0x7fffffff;
    final ssrc = readU32(body, 4);

    final keys = _rtcpKeys(index);
    final expectedTag = _truncatedTag(keys, body);
    if (!constantTimeEquals(tag, expectedTag)) {
      throw const SrtpException('SRTCP authentication failed');
    }
    if (replayProtection && !_rtcpReplay.check(index)) {
      throw const SrtpException('SRTCP replay detected');
    }

    final header = body.sublist(0, 8);
    List<int> payload = body.sublist(8, eIndexOffset);
    if (encrypted) {
      final iv = _buildIv(keys.salt, ssrc, index);
      payload = aes128CtrXorRaw(keys.encryptionKey, iv, payload);
    }
    if (replayProtection) _rtcpReplay.accept(index);
    return concatBytes(<List<int>>[header, payload]);
  }

  Uint8List _unprotectRtcpGcm(List<int> srtcpPacket) {
    final minimum = 8 + 16 + 4 + mki.length;
    if (srtcpPacket.length < minimum) {
      throw const SrtpException('SRTCP AEAD packet too short');
    }
    var bodyEnd = srtcpPacket.length;
    if (mki.isNotEmpty) {
      final mkiOffset = srtcpPacket.length - mki.length;
      if (mkiOffset < 8 + 16 + 4) {
        throw const SrtpException('SRTCP AEAD packet shorter than MKI');
      }
      if (!constantTimeEquals(srtcpPacket.sublist(mkiOffset), mki)) {
        throw const SrtpException('SRTCP MKI mismatch');
      }
      bodyEnd = mkiOffset;
    }
    final body = srtcpPacket.sublist(0, bodyEnd);
    final eIndexOffset = body.length - 4;
    final eIndexBytes = body.sublist(eIndexOffset);
    final eIndex = readU32(body, eIndexOffset);
    final encrypted = ((eIndex >>> 31) & 0x1) == 1;
    final index = eIndex & 0x7fffffff;
    final before = body.sublist(0, eIndexOffset);
    if (before.length < 8 + 16) {
      throw const SrtpException('SRTCP AEAD body truncated');
    }
    if ((before[0] & 0xc0) != 0x80) {
      throw const SrtpException('SRTCP version must be 2');
    }
    final header = before.sublist(0, 8);
    final ssrc = readU32(header, 4);
    final keys = _rtcpKeys(index);
    final nonce = gcmRtcpNonce(keys.salt, ssrc, index);
    if (encrypted) {
      final cipherAndTag = before.sublist(8);
      final aad = concatBytes(<List<int>>[header, eIndexBytes]);
      Uint8List payload;
      try {
        payload = aesGcmDecrypt(
          key: keys.encryptionKey,
          nonce: nonce,
          aad: aad,
          ciphertextAndTag: cipherAndTag,
        );
      } on WebRtcProtocolException catch (error) {
        throw SrtpException(
          'SRTCP AEAD authentication failed: ${error.message}',
        );
      }
      if (replayProtection && !_rtcpReplay.check(index)) {
        throw const SrtpException('SRTCP replay detected');
      }
      if (replayProtection) _rtcpReplay.accept(index);
      return concatBytes(<List<int>>[header, payload]);
    }
    final original = before.sublist(0, before.length - 16);
    final tag = before.sublist(before.length - 16);
    if (original.length < 8) {
      throw const SrtpException('SRTCP packet shorter than 8 bytes');
    }
    if ((original[0] & 0xc0) != 0x80) {
      throw const SrtpException('SRTCP version must be 2');
    }
    final aad = concatBytes(<List<int>>[original, eIndexBytes]);
    try {
      aesGcmDecrypt(
        key: keys.encryptionKey,
        nonce: nonce,
        aad: aad,
        ciphertextAndTag: tag,
      );
    } on WebRtcProtocolException catch (error) {
      throw SrtpException(
        'SRTCP AEAD authentication failed: ${error.message}',
      );
    }
    if (replayProtection && !_rtcpReplay.check(index)) {
      throw const SrtpException('SRTCP replay detected');
    }
    if (replayProtection) _rtcpReplay.accept(index);
    return Uint8List.fromList(original);
  }

  /// Resets sender/receiver packet counters (useful for tests; not for reuse
  /// of a key in production).
  void resetForTesting() {
    _senderRoc = 0;
    _senderLastSeq = -1;
    _senderStarted = false;
    _rtcpSenderIndex = 0;
    _rxRoc = 0;
    _rxSl = 0;
    _rxStarted = false;
  }
}

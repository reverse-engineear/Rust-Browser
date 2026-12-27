// DTLS 1.2 record layer, handshake framing, minimal hello messages and
// DTLS-SRTP exporter hooks (RFC 6347 / RFC 5764).
//
// Implemented deterministically:
//   - 13-byte DTLS record header encode/decode, multiple records per datagram
//   - plaintext handshake header encode/decode, fragmentation and out-of-order
//     reassembly with overlap/conflict validation
//   - ClientHello, ServerHello and HelloVerifyRequest build/parse, including
//     DTLS cookies and the `use_srtp` extension (RFC 5764)
//   - HelloVerifyRequest cookie generation/verification helper
//   - pluggable [DtlsHandshakeProvider] interface for a handshake engine
//   - DTLS-SRTP exporter label hook (`EXTRACTOR-dtls_srtp`) and key-material
//     splitting for AES_CM_128_HMAC_SHA1_80 and AEAD AES-GCM profiles
//
// A complete cryptographic handshake engine (ECDHE P-256, ECDSA P-256
// certificates, AES-128-GCM and AES-128-CBC record protection, Finished,
// cookies, retransmissions, RFC 7627 EMS, exporter and SRTP negotiation) lives
// in `dtls_handshake.dart`, with crypto/X.509 helpers in `dtls_crypto.dart`.
// DTLS 1.3 and renegotiation are not implemented.

import 'dart:async';
import 'dart:typed_data';

import 'srtp.dart';
import 'webrtc_crypto.dart';

class DtlsException implements Exception {
  final String message;
  const DtlsException(this.message);

  @override
  String toString() => 'DtlsException: $message';
}

abstract final class Dtls {
  static const int version10 = 0xfeff;
  static const int version12 = 0xfefd;

  // Content types.
  static const int changeCipherSpec = 20;
  static const int alert = 21;
  static const int handshake = 22;
  static const int applicationData = 23;
  static const int heartbeat = 24;

  // Handshake message types.
  static const int helloRequest = 0;
  static const int clientHello = 1;
  static const int serverHello = 2;
  static const int helloVerifyRequest = 3;
  static const int certificate = 11;
  static const int serverKeyExchange = 12;
  static const int certificateRequest = 13;
  static const int serverHelloDone = 14;
  static const int certificateVerify = 15;
  static const int clientKeyExchange = 16;
  static const int finished = 20;

  // Extensions.
  static const int extensionUseSrtp = 14;

  static const int maxPlaintextFragment = 16384;
  static const int maxCiphertextFragment = 16384 + 2048;
}

/// A single DTLS record (DTLSPlaintext / TLSCiphertext framing is identical
/// in the 13-byte header; epoch/sequence numbers are explicit).
class DtlsRecord {
  final int contentType;
  final int version;
  final int epoch;
  final int sequenceNumber;
  final Uint8List fragment;

  DtlsRecord({
    required this.contentType,
    this.version = Dtls.version12,
    this.epoch = 0,
    required this.sequenceNumber,
    required List<int> fragment,
  }) : fragment = Uint8List.fromList(fragment) {
    if (epoch < 0 || epoch > 0xffff) {
      throw const DtlsException('DTLS epoch out of range');
    }
    if (sequenceNumber < 0 || sequenceNumber >= 0x1000000000000) {
      throw const DtlsException('DTLS sequence number out of 48-bit range');
    }
    if (this.fragment.length > Dtls.maxCiphertextFragment) {
      throw const DtlsException('DTLS record fragment too large');
    }
  }

  static const int headerLength = 13;

  Uint8List encode() {
    final out = Uint8List(headerLength + fragment.length);
    out[0] = contentType & 0xff;
    writeU16(out, 1, version & 0xffff);
    writeU16(out, 3, epoch & 0xffff);
    writeU48(out, 5, sequenceNumber);
    writeU16(out, 11, fragment.length);
    out.setRange(headerLength, headerLength + fragment.length, fragment);
    return out;
  }

  /// Decodes exactly one record; throws if the buffer contains extra bytes.
  static DtlsRecord decode(List<int> data) {
    final records = decodeDatagram(data);
    if (records.length != 1) {
      throw DtlsException(
        'expected a single DTLS record, found ${records.length}',
      );
    }
    return records.single;
  }

  /// Decodes one or more concatenated DTLS records from a datagram.
  static List<DtlsRecord> decodeDatagram(List<int> data) {
    if (data.isEmpty) {
      throw const DtlsException('empty DTLS datagram');
    }
    final out = <DtlsRecord>[];
    var offset = 0;
    while (offset < data.length) {
      if (offset + headerLength > data.length) {
        throw const DtlsException('truncated DTLS record header');
      }
      final contentType = data[offset] & 0xff;
      final version = readU16(data, offset + 1);
      final epoch = readU16(data, offset + 3);
      final seq = readU48(data, offset + 5);
      final length = readU16(data, offset + 11);
      if (contentType < 20 || contentType > 24) {
        throw DtlsException('invalid DTLS content type: $contentType');
      }
      if (version != Dtls.version12 && version != Dtls.version10) {
        throw DtlsException(
          'unsupported DTLS version: 0x${version.toRadixString(16)}',
        );
      }
      if (length > Dtls.maxCiphertextFragment) {
        throw DtlsException('DTLS record length too large: $length');
      }
      final start = offset + headerLength;
      final end = start + length;
      if (end > data.length) {
        throw const DtlsException('truncated DTLS record fragment');
      }
      out.add(
        DtlsRecord(
          contentType: contentType,
          version: version,
          epoch: epoch,
          sequenceNumber: seq,
          fragment: data.sublist(start, end),
        ),
      );
      offset = end;
    }
    return out;
  }

  @override
  String toString() =>
      'DtlsRecord(type=$contentType v=0x${version.toRadixString(16)} '
      'epoch=$epoch seq=$sequenceNumber len=${fragment.length})';
}

/// A handshake message fragment as carried in a DTLS handshake record.
class DtlsHandshakeFragment {
  final int msgType;
  final int totalLength;
  final int messageSeq;
  final int fragmentOffset;
  final Uint8List fragment;

  DtlsHandshakeFragment({
    required this.msgType,
    required this.totalLength,
    required this.messageSeq,
    required this.fragmentOffset,
    required List<int> fragment,
  }) : fragment = Uint8List.fromList(fragment) {
    if (msgType < 0 || msgType > 0xff) {
      throw const DtlsException('handshake msg_type out of range');
    }
    if (totalLength < 0 || totalLength > 0xffffff) {
      throw const DtlsException('handshake total length out of range');
    }
    if (messageSeq < 0 || messageSeq > 0xffff) {
      throw const DtlsException('handshake message_seq out of range');
    }
    if (fragmentOffset < 0 || fragmentOffset > 0xffffff) {
      throw const DtlsException('handshake fragment offset out of range');
    }
    if (fragmentOffset + this.fragment.length > totalLength) {
      throw const DtlsException('handshake fragment exceeds message length');
    }
  }

  static const int headerLength = 12;
  int get fragmentLength => fragment.length;
  bool get isComplete => fragmentOffset == 0 && fragment.length == totalLength;

  Uint8List encode() {
    final out = Uint8List(headerLength + fragment.length);
    out[0] = msgType & 0xff;
    writeU24(out, 1, totalLength);
    writeU16(out, 4, messageSeq);
    writeU24(out, 6, fragmentOffset);
    writeU24(out, 9, fragment.length);
    out.setRange(headerLength, headerLength + fragment.length, fragment);
    return out;
  }

  static DtlsHandshakeFragment decodeExact(List<int> data) {
    if (data.length < headerLength) {
      throw const DtlsException('truncated DTLS handshake header');
    }
    final msgType = data[0] & 0xff;
    final totalLength = readU24(data, 1);
    final messageSeq = readU16(data, 4);
    final fragmentOffset = readU24(data, 6);
    final fragmentLength = readU24(data, 9);
    if (headerLength + fragmentLength != data.length) {
      throw const DtlsException(
        'DTLS handshake fragment length does not match buffer',
      );
    }
    return DtlsHandshakeFragment(
      msgType: msgType,
      totalLength: totalLength,
      messageSeq: messageSeq,
      fragmentOffset: fragmentOffset,
      fragment: data.sublist(headerLength, headerLength + fragmentLength),
    );
  }

  /// Decodes all handshake fragments/messages packed into one record payload.
  static List<DtlsHandshakeFragment> decodeAll(List<int> data) {
    final out = <DtlsHandshakeFragment>[];
    var offset = 0;
    while (offset < data.length) {
      if (offset + headerLength > data.length) {
        throw const DtlsException('truncated DTLS handshake header');
      }
      final fragmentLength = readU24(data, offset + 9);
      final end = offset + headerLength + fragmentLength;
      if (end > data.length) {
        throw const DtlsException('truncated DTLS handshake fragment');
      }
      out.add(decodeExact(data.sublist(offset, end)));
      offset = end;
    }
    return out;
  }
}

/// Complete (reassembled or unfragmented) DTLS handshake message.
class DtlsHandshakeMessage {
  final int msgType;
  final int messageSeq;
  final Uint8List body;

  DtlsHandshakeMessage({
    required this.msgType,
    this.messageSeq = 0,
    required List<int> body,
  }) : body = Uint8List.fromList(body) {
    if (body.length > 0xffffff) {
      throw const DtlsException('handshake body exceeds 24-bit length');
    }
  }

  /// Splits the body into fragments no larger than [maxFragmentSize].
  List<DtlsHandshakeFragment> fragment(int maxFragmentSize) {
    if (maxFragmentSize <= 0) {
      throw const DtlsException('maxFragmentSize must be positive');
    }
    final out = <DtlsHandshakeFragment>[];
    var offset = 0;
    do {
      final end = (offset + maxFragmentSize) < body.length
          ? offset + maxFragmentSize
          : body.length;
      out.add(
        DtlsHandshakeFragment(
          msgType: msgType,
          totalLength: body.length,
          messageSeq: messageSeq,
          fragmentOffset: offset,
          fragment: body.sublist(offset, end),
        ),
      );
      offset = end;
    } while (offset < body.length);
    return out;
  }

  /// Encodes as one unfragmented handshake message.
  Uint8List encode() =>
      fragment(body.length == 0 ? 1 : body.length).first.encode();

  static DtlsHandshakeMessage decodeExact(List<int> data) {
    final frag = DtlsHandshakeFragment.decodeExact(data);
    if (!frag.isComplete) {
      throw const DtlsException('handshake message is fragmented');
    }
    return DtlsHandshakeMessage(
      msgType: frag.msgType,
      messageSeq: frag.messageSeq,
      body: frag.fragment,
    );
  }

  @override
  String toString() =>
      'DtlsHandshakeMessage(type=$msgType seq=$messageSeq len=${body.length})';
}

/// Reassembles fragmented DTLS handshake messages (out-of-order supported).
class DtlsHandshakeReassembler {
  final int maxMessageLength;
  final Map<String, _ReassemblyState> _states = <String, _ReassemblyState>{};
  final Set<String> _completed = <String>{};

  DtlsHandshakeReassembler({this.maxMessageLength = 1 << 20});

  String _key(int msgType, int messageSeq) => '$msgType:$messageSeq';

  /// Adds one fragment; returns the complete message once all bytes arrived.
  DtlsHandshakeMessage? addFragment(DtlsHandshakeFragment fragment) {
    if (fragment.totalLength > maxMessageLength) {
      throw DtlsException(
        'handshake message exceeds limit: ${fragment.totalLength}',
      );
    }
    final key = _key(fragment.msgType, fragment.messageSeq);
    if (_completed.contains(key)) return null;
    final state = _states.putIfAbsent(
      key,
      () => _ReassemblyState(fragment.msgType, fragment.totalLength),
    );
    if (state.totalLength != fragment.totalLength) {
      throw const DtlsException(
          'conflicting total length for handshake message');
    }
    for (var i = 0; i < fragment.fragment.length; i++) {
      final pos = fragment.fragmentOffset + i;
      final byte = fragment.fragment[i];
      if (state.received[pos]) {
        if (state.buffer[pos] != byte) {
          throw const DtlsException(
              'conflicting overlapping handshake fragment');
        }
        continue;
      }
      state.buffer[pos] = byte;
      state.received[pos] = true;
      state.receivedCount++;
    }
    if (state.receivedCount == state.totalLength) {
      _states.remove(key);
      _completed.add(key);
      return DtlsHandshakeMessage(
        msgType: state.msgType,
        messageSeq: fragment.messageSeq,
        body: state.buffer,
      );
    }
    return null;
  }

  /// Parses all fragments in a handshake record payload and adds them.
  List<DtlsHandshakeMessage> addRecordPayload(List<int> payload) {
    final out = <DtlsHandshakeMessage>[];
    for (final frag in DtlsHandshakeFragment.decodeAll(payload)) {
      final msg = addFragment(frag);
      if (msg != null) out.add(msg);
    }
    return out;
  }
}

class _ReassemblyState {
  final int msgType;
  final int totalLength;
  final Uint8List buffer;
  final List<bool> received;
  int receivedCount = 0;

  _ReassemblyState(this.msgType, this.totalLength)
      : buffer = Uint8List(totalLength),
        received = List<bool>.filled(totalLength, false);
}

/// Generic DTLS extension TLV (`type:u16`, `length:u16`, data).
class DtlsExtension {
  final int type;
  final Uint8List data;

  DtlsExtension({required this.type, List<int> data = const <int>[]})
      : data = Uint8List.fromList(data);

  Uint8List encode() {
    final out = Uint8List(4 + data.length);
    writeU16(out, 0, type);
    writeU16(out, 2, data.length);
    out.setRange(4, 4 + data.length, data);
    return out;
  }

  static List<DtlsExtension> decodeAll(List<int> bytes) {
    final out = <DtlsExtension>[];
    var offset = 0;
    while (offset < bytes.length) {
      if (offset + 4 > bytes.length) {
        throw const DtlsException('truncated DTLS extension header');
      }
      final type = readU16(bytes, offset);
      final len = readU16(bytes, offset + 2);
      if (offset + 4 + len > bytes.length) {
        throw const DtlsException('truncated DTLS extension body');
      }
      out.add(
        DtlsExtension(
          type: type,
          data: bytes.sublist(offset + 4, offset + 4 + len),
        ),
      );
      offset += 4 + len;
    }
    return out;
  }

  static Uint8List encodeAll(List<DtlsExtension> extensions) {
    if (extensions.isEmpty) return Uint8List(0);
    final parts = <List<int>>[
      for (final e in extensions) e.encode(),
    ];
    final body = concatBytes(parts);
    final out = Uint8List(2 + body.length);
    writeU16(out, 0, body.length);
    out.setRange(2, 2 + body.length, body);
    return out;
  }

  static List<DtlsExtension> decodeAllWithLengthPrefix(
    List<int> bytes,
    int offset,
  ) {
    if (offset == bytes.length) return const <DtlsExtension>[];
    if (offset + 2 > bytes.length) {
      throw const DtlsException('truncated DTLS extensions length');
    }
    final len = readU16(bytes, offset);
    final end = offset + 2 + len;
    if (end > bytes.length) {
      throw const DtlsException('DTLS extensions exceed message length');
    }
    return decodeAll(bytes.sublist(offset + 2, end));
  }
}

/// Decoded `use_srtp` extension payload (RFC 5764 Section 4.1.1).
class DtlsUseSrtpExtension {
  final List<int> protectionProfiles;
  final Uint8List mki;

  DtlsUseSrtpExtension({
    required List<int> protectionProfiles,
    List<int> mki = const <int>[],
  })  : protectionProfiles = List<int>.from(protectionProfiles),
        mki = Uint8List.fromList(mki);

  factory DtlsUseSrtpExtension.decode(List<int> data) {
    if (data.length < 3) {
      throw const DtlsException('use_srtp extension too short');
    }
    final len = readU16(data, 0);
    if (len.isOdd || 2 + len + 1 > data.length) {
      throw const DtlsException('invalid use_srtp protection profile list');
    }
    final profiles = <int>[];
    for (var i = 0; i < len; i += 2) {
      profiles.add(readU16(data, 2 + i));
    }
    final mkiLen = data[2 + len];
    if (3 + len + mkiLen > data.length) {
      throw const DtlsException('invalid use_srtp MKI length');
    }
    return DtlsUseSrtpExtension(
      protectionProfiles: profiles,
      mki: data.sublist(3 + len, 3 + len + mkiLen),
    );
  }

  Uint8List encode() {
    if (protectionProfiles.length > 0x7fff) {
      throw const DtlsException('too many SRTP protection profiles');
    }
    final profilesLen = protectionProfiles.length * 2;
    final out = Uint8List(2 + profilesLen + 1 + mki.length);
    writeU16(out, 0, profilesLen);
    var o = 2;
    for (final p in protectionProfiles) {
      writeU16(out, o, p & 0xffff);
      o += 2;
    }
    out[o++] = mki.length & 0xff;
    out.setRange(o, o + mki.length, mki);
    return out;
  }

  DtlsExtension toExtension() =>
      DtlsExtension(type: Dtls.extensionUseSrtp, data: encode());
}

/// Minimal DTLS 1.2 ClientHello.
class DtlsClientHello {
  final int version;
  final Uint8List random;
  final Uint8List cookie;
  final List<int> cipherSuites;
  final List<int> compressionMethods;
  final List<DtlsExtension> extensions;

  DtlsClientHello({
    this.version = Dtls.version12,
    required List<int> random,
    List<int> cookie = const <int>[],
    List<int> cipherSuites = const <int>[0xc02b, 0xc02f, 0x009c],
    List<int> compressionMethods = const <int>[0],
    List<DtlsExtension> extensions = const <DtlsExtension>[],
  })  : random = Uint8List.fromList(random),
        cookie = Uint8List.fromList(cookie),
        cipherSuites = List<int>.from(cipherSuites),
        compressionMethods = List<int>.from(compressionMethods),
        extensions = List<DtlsExtension>.from(extensions) {
    if (this.random.length != 32) {
      throw const DtlsException('ClientHello random must be 32 bytes');
    }
    if (this.cookie.length > 255) {
      throw const DtlsException('ClientHello cookie too long');
    }
  }

  Uint8List encodeBody() {
    final suitesBytes = Uint8List(cipherSuites.length * 2);
    for (var i = 0; i < cipherSuites.length; i++) {
      writeU16(suitesBytes, i * 2, cipherSuites[i]);
    }
    final extBytes = DtlsExtension.encodeAll(extensions);
    final out = Uint8List(
      2 +
          32 +
          1 +
          cookie.length +
          2 +
          suitesBytes.length +
          1 +
          compressionMethods.length +
          extBytes.length,
    );
    var o = 0;
    writeU16(out, o, version);
    o += 2;
    out.setRange(o, o + 32, random);
    o += 32;
    out[o++] = cookie.length;
    out.setRange(o, o + cookie.length, cookie);
    o += cookie.length;
    writeU16(out, o, suitesBytes.length);
    o += 2;
    out.setRange(o, o + suitesBytes.length, suitesBytes);
    o += suitesBytes.length;
    if (compressionMethods.isEmpty || compressionMethods.length > 255) {
      throw const DtlsException('ClientHello compression methods invalid');
    }
    out[o++] = compressionMethods.length;
    out.setRange(o, o + compressionMethods.length, compressionMethods);
    o += compressionMethods.length;
    out.setRange(o, o + extBytes.length, extBytes);
    return out;
  }

  DtlsHandshakeMessage toHandshakeMessage({int messageSeq = 0}) =>
      DtlsHandshakeMessage(
        msgType: Dtls.clientHello,
        messageSeq: messageSeq,
        body: encodeBody(),
      );

  static DtlsClientHello decodeBody(List<int> body) {
    if (body.length < 2 + 32 + 1 + 2 + 1) {
      throw const DtlsException('ClientHello body too short');
    }
    final version = readU16(body, 0);
    final random = body.sublist(2, 34);
    var o = 34;
    final cookieLen = body[o++];
    if (o + cookieLen > body.length) {
      throw const DtlsException('ClientHello cookie truncated');
    }
    final cookie = body.sublist(o, o + cookieLen);
    o += cookieLen;
    if (o + 2 > body.length) {
      throw const DtlsException('ClientHello cipher suites truncated');
    }
    final suitesLen = readU16(body, o);
    o += 2;
    if (suitesLen.isOdd || o + suitesLen > body.length) {
      throw const DtlsException('ClientHello cipher suites invalid');
    }
    final suites = <int>[];
    for (var i = 0; i < suitesLen; i += 2) {
      suites.add(readU16(body, o + i));
    }
    o += suitesLen;
    if (o >= body.length) {
      throw const DtlsException('ClientHello compression methods missing');
    }
    final compLen = body[o++];
    if (compLen == 0 || o + compLen > body.length) {
      throw const DtlsException('ClientHello compression methods invalid');
    }
    final comp = body.sublist(o, o + compLen);
    o += compLen;
    final exts = DtlsExtension.decodeAllWithLengthPrefix(body, o);
    return DtlsClientHello(
      version: version,
      random: random,
      cookie: cookie,
      cipherSuites: suites,
      compressionMethods: comp,
      extensions: exts,
    );
  }

  static DtlsClientHello fromMessage(DtlsHandshakeMessage message) {
    if (message.msgType != Dtls.clientHello) {
      throw const DtlsException('handshake message is not ClientHello');
    }
    return decodeBody(message.body);
  }

  DtlsExtension? extension(int type) {
    for (final e in extensions) {
      if (e.type == type) return e;
    }
    return null;
  }
}

/// Minimal DTLS 1.2 ServerHello.
class DtlsServerHello {
  final int version;
  final Uint8List random;
  final Uint8List cookie;
  final int cipherSuite;
  final int compressionMethod;
  final List<DtlsExtension> extensions;

  DtlsServerHello({
    this.version = Dtls.version12,
    required List<int> random,
    List<int> cookie = const <int>[],
    required this.cipherSuite,
    this.compressionMethod = 0,
    List<DtlsExtension> extensions = const <DtlsExtension>[],
  })  : random = Uint8List.fromList(random),
        cookie = Uint8List.fromList(cookie),
        extensions = List<DtlsExtension>.from(extensions) {
    if (this.random.length != 32) {
      throw const DtlsException('ServerHello random must be 32 bytes');
    }
    if (this.cookie.length > 255) {
      throw const DtlsException('ServerHello cookie too long');
    }
  }

  Uint8List encodeBody() {
    final extBytes = DtlsExtension.encodeAll(extensions);
    final out = Uint8List(
      2 + 32 + 1 + cookie.length + 2 + 1 + extBytes.length,
    );
    var o = 0;
    writeU16(out, o, version);
    o += 2;
    out.setRange(o, o + 32, random);
    o += 32;
    out[o++] = cookie.length;
    out.setRange(o, o + cookie.length, cookie);
    o += cookie.length;
    writeU16(out, o, cipherSuite);
    o += 2;
    out[o++] = compressionMethod;
    out.setRange(o, o + extBytes.length, extBytes);
    return out;
  }

  DtlsHandshakeMessage toHandshakeMessage({int messageSeq = 0}) =>
      DtlsHandshakeMessage(
        msgType: Dtls.serverHello,
        messageSeq: messageSeq,
        body: encodeBody(),
      );

  static DtlsServerHello decodeBody(List<int> body) {
    if (body.length < 2 + 32 + 1 + 2 + 1) {
      throw const DtlsException('ServerHello body too short');
    }
    final version = readU16(body, 0);
    final random = body.sublist(2, 34);
    var o = 34;
    final cookieLen = body[o++];
    if (o + cookieLen > body.length) {
      throw const DtlsException('ServerHello cookie truncated');
    }
    final cookie = body.sublist(o, o + cookieLen);
    o += cookieLen;
    if (o + 3 > body.length) {
      throw const DtlsException('ServerHello cipher/compression truncated');
    }
    final cipher = readU16(body, o);
    o += 2;
    final compression = body[o++];
    final exts = DtlsExtension.decodeAllWithLengthPrefix(body, o);
    return DtlsServerHello(
      version: version,
      random: random,
      cookie: cookie,
      cipherSuite: cipher,
      compressionMethod: compression,
      extensions: exts,
    );
  }

  static DtlsServerHello fromMessage(DtlsHandshakeMessage message) {
    if (message.msgType != Dtls.serverHello) {
      throw const DtlsException('handshake message is not ServerHello');
    }
    return decodeBody(message.body);
  }

  DtlsExtension? extension(int type) {
    for (final e in extensions) {
      if (e.type == type) return e;
    }
    return null;
  }
}

/// DTLS HelloVerifyRequest (stateless cookie exchange).
class DtlsHelloVerifyRequest {
  final int version;
  final Uint8List cookie;

  DtlsHelloVerifyRequest({
    this.version = Dtls.version12,
    required List<int> cookie,
  }) : cookie = Uint8List.fromList(cookie) {
    if (this.cookie.length > 255) {
      throw const DtlsException('HelloVerifyRequest cookie too long');
    }
  }

  Uint8List encodeBody() {
    final out = Uint8List(3 + cookie.length);
    writeU16(out, 0, version);
    out[2] = cookie.length;
    out.setRange(3, 3 + cookie.length, cookie);
    return out;
  }

  DtlsHandshakeMessage toHandshakeMessage({int messageSeq = 0}) =>
      DtlsHandshakeMessage(
        msgType: Dtls.helloVerifyRequest,
        messageSeq: messageSeq,
        body: encodeBody(),
      );

  static DtlsHelloVerifyRequest decodeBody(List<int> body) {
    if (body.length < 3) {
      throw const DtlsException('HelloVerifyRequest too short');
    }
    final version = readU16(body, 0);
    final len = body[2];
    if (3 + len > body.length) {
      throw const DtlsException('HelloVerifyRequest cookie truncated');
    }
    return DtlsHelloVerifyRequest(
      version: version,
      cookie: body.sublist(3, 3 + len),
    );
  }

  static DtlsHelloVerifyRequest fromMessage(DtlsHandshakeMessage message) {
    if (message.msgType != Dtls.helloVerifyRequest) {
      throw const DtlsException('handshake message is not HelloVerifyRequest');
    }
    return decodeBody(message.body);
  }
}

/// Stateless DTLS cookie helper (HMAC-SHA1 over address || client random).
abstract final class DtlsCookie {
  static Uint8List generate({
    required List<int> secret,
    required List<int> peerAddressBytes,
    required List<int> clientRandom,
    int length = 16,
  }) {
    if (length < 8 || length > 32) {
      throw const DtlsException('cookie length must be 8..32 bytes');
    }
    final mac = hmacSha1(
      secret,
      concatBytes(<List<int>>[peerAddressBytes, clientRandom]),
    );
    return Uint8List.fromList(mac.sublist(0, length));
  }

  static bool verify({
    required List<int> secret,
    required List<int> peerAddressBytes,
    required List<int> clientRandom,
    required List<int> cookie,
  }) {
    final expected = generate(
      secret: secret,
      peerAddressBytes: peerAddressBytes,
      clientRandom: clientRandom,
      length: cookie.length,
    );
    return constantTimeEquals(expected, cookie);
  }
}

/// Exporter callback matching RFC 5705 / DTLS 1.2 exporter semantics.
typedef DtlsExporterCallback = Uint8List Function(
  String label,
  List<int> context,
  int length,
);

const String dtlsSrtpExporterLabel = 'EXTRACTOR-dtls_srtp';

/// DTLS-SRTP keying material exported from the DTLS handshake (RFC 5764).
class DtlsSrtpKeyMaterial {
  final Uint8List clientWriteMasterKey;
  final Uint8List serverWriteMasterKey;
  final Uint8List clientWriteSalt;
  final Uint8List serverWriteSalt;

  DtlsSrtpKeyMaterial({
    required List<int> clientWriteMasterKey,
    required List<int> serverWriteMasterKey,
    required List<int> clientWriteSalt,
    required List<int> serverWriteSalt,
  })  : clientWriteMasterKey = Uint8List.fromList(clientWriteMasterKey),
        serverWriteMasterKey = Uint8List.fromList(serverWriteMasterKey),
        clientWriteSalt = Uint8List.fromList(clientWriteSalt),
        serverWriteSalt = Uint8List.fromList(serverWriteSalt);
}

abstract final class DtlsSrtpExporter {
  /// Calls [exporter] with label `EXTRACTOR-dtls_srtp` and an empty context,
  /// then splits the output as client key, server key, client salt, server
  /// salt (RFC 5764 Section 4.2).
  static DtlsSrtpKeyMaterial export({
    required DtlsExporterCallback exporter,
    SrtpProtectionProfile profile = SrtpProtectionProfile.aesCm128HmacSha1_80,
  }) {
    final keyLen = profile.masterKeyLength;
    final saltLen = profile.masterSaltLength;
    final total = 2 * keyLen + 2 * saltLen;
    final material = exporter(dtlsSrtpExporterLabel, const <int>[], total);
    if (material.length < total) {
      throw DtlsException(
        'exporter returned ${material.length} bytes, need $total',
      );
    }
    var o = 0;
    final clientKey = material.sublist(o, o += keyLen);
    final serverKey = material.sublist(o, o += keyLen);
    final clientSalt = material.sublist(o, o += saltLen);
    final serverSalt = material.sublist(o, o += saltLen);
    return DtlsSrtpKeyMaterial(
      clientWriteMasterKey: clientKey,
      serverWriteMasterKey: serverKey,
      clientWriteSalt: clientSalt,
      serverWriteSalt: serverSalt,
    );
  }
}

enum DtlsRole { client, server }

enum DtlsHandshakeState { idle, negotiating, connected, failed, closed }

/// Pluggable boundary for a DTLS handshake engine. [DtlsHandshakeEngine] in
/// `dtls_handshake.dart` implements the full DTLS 1.2 handshake; tests and
/// callers can also supply custom/fake implementations.
abstract class DtlsHandshakeProvider {
  DtlsRole get role;
  DtlsHandshakeState get state;

  /// Records the provider wants to send to the peer.
  Stream<DtlsRecord> get outboundRecords;

  Future<void> start();

  Future<void> handleRecord(DtlsRecord record);

  /// Convenience: decode a datagram that may hold multiple records.
  Future<void> handleDatagram(List<int> datagram) async {
    for (final record in DtlsRecord.decodeDatagram(datagram)) {
      await handleRecord(record);
    }
  }

  /// RFC 5705 exporter hook; DTLS-SRTP uses [dtlsSrtpExporterLabel].
  Future<Uint8List> exportKeyingMaterial(
    String label,
    List<int> context,
    int length,
  );

  Future<void> close();
}

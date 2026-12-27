// Minimal SCTP (RFC 4960) + DCEP (RFC 8832) + WebRTC DataChannel layer.
//
// Scope: a practical subset sufficient for WebRTC data channels over
// DTLS-encrypted application datagrams:
//   - CRC-32c (Castagnoli), common header, chunk framing/padding
//   - INIT / INIT_ACK (with state cookie parameter) / COOKIE_ECHO /
//     COOKIE_ACK four-way association establishment
//   - DATA with fragmentation (B/E flags), TSN/SSN tracking, reassembly,
//     SACK generation and gap blocks, HEARTBEAT/HEARTBEAT_ACK, SHUTDOWN /
//     SHUTDOWN_ACK / SHUTDOWN_COMPLETE, ABORT, and a minimal RE-CONFIG
//     stream reset request/response for data channel close
//   - DCEP DATA_CHANNEL_OPEN / DATA_CHANNEL_ACK codec (channel type,
//     priority, reliability parameter, label, protocol)
//   - [DataChannel] send/receive/open/close callbacks and message stream
//   - basic flow control: peer rwnd, in-flight chunk cap, SACK-driven queue
//
// Not implemented: full congestion control (cwnd/slow start), retransmission
// timers/fast retransmit, partial reliability expiry, stream scheduler,
// AUTH chunks, and full RFC 6525 re-configuration state machines.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'webrtc_crypto.dart';

class SctpException implements Exception {
  final String message;
  const SctpException(this.message);

  @override
  String toString() => 'SctpException: $message';
}

// ---------------------------------------------------------------------------
// CRC-32c (Castagnoli, reflected polynomial 0x82F63B78)
// ---------------------------------------------------------------------------

final List<int> _crc32cTable = () {
  final table = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0x82f63b78 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c & 0xffffffff;
  }
  return table;
}();

int crc32c(List<int> data, {int initial = 0xffffffff}) {
  var c = initial & 0xffffffff;
  for (final byte in data) {
    c = _crc32cTable[(c ^ byte) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

// ---------------------------------------------------------------------------
// SCTP chunks
// ---------------------------------------------------------------------------

abstract class SctpChunk {
  int get type;
  int get flags;

  Uint8List encodeBody();

  Uint8List encode() {
    final body = encodeBody();
    final length = 4 + body.length;
    final padded = (length + 3) & ~3;
    final out = Uint8List(padded);
    out[0] = type & 0xff;
    out[1] = flags & 0xff;
    writeU16(out, 2, length);
    out.setRange(4, 4 + body.length, body);
    return out;
  }

  static SctpChunk parse(int type, int flags, List<int> body) {
    switch (type) {
      case 0:
        return SctpDataChunk.decodeBody(flags, body);
      case 1:
        return SctpInitChunk.decodeBody(flags, body);
      case 2:
        return SctpInitAckChunk.decodeBody(flags, body);
      case 3:
        return SctpSackChunk.decodeBody(flags, body);
      case 4:
        return SctpHeartbeatChunk.decodeBody(flags, body, ack: false);
      case 5:
        return SctpHeartbeatChunk.decodeBody(flags, body, ack: true);
      case 6:
        return SctpAbortChunk.decodeBody(flags, body);
      case 7:
        return SctpShutdownChunk.decodeBody(flags, body);
      case 8:
        return SctpShutdownAckChunk.decodeBody(flags, body);
      case 10:
        return SctpCookieEchoChunk.decodeBody(flags, body);
      case 11:
        return SctpCookieAckChunk.decodeBody(flags, body);
      case 14:
        return SctpShutdownCompleteChunk.decodeBody(flags, body);
      case 130:
        return SctpReconfigChunk.decodeBody(flags, body);
      default:
        return SctpUnknownChunk(type, flags, body);
    }
  }
}

class SctpUnknownChunk extends SctpChunk {
  @override
  final int type;
  @override
  final int flags;
  final Uint8List body;

  SctpUnknownChunk(this.type, this.flags, List<int> body)
      : body = Uint8List.fromList(body);

  @override
  Uint8List encodeBody() => Uint8List.fromList(body);
}

class SctpInitChunk extends SctpChunk {
  final int initiateTag;
  final int aRwnd;
  final int outboundStreams;
  final int inboundStreams;
  final int initialTsn;
  final Uint8List parameters;

  SctpInitChunk({
    required this.initiateTag,
    required this.aRwnd,
    this.outboundStreams = 1024,
    this.inboundStreams = 1024,
    required this.initialTsn,
    List<int> parameters = const <int>[],
  }) : parameters = Uint8List.fromList(parameters);

  @override
  int get type => 1;
  @override
  int get flags => 0;

  Uint8List _fixed() {
    final out = Uint8List(20);
    writeU32(out, 0, initiateTag & 0xffffffff);
    writeU32(out, 4, aRwnd & 0xffffffff);
    writeU16(out, 8, outboundStreams & 0xffff);
    writeU16(out, 10, inboundStreams & 0xffff);
    writeU32(out, 12, initialTsn & 0xffffffff);
    return out;
  }

  @override
  Uint8List encodeBody() => concatBytes(<List<int>>[_fixed(), parameters]);

  static SctpInitChunk decodeBody(int flags, List<int> body) {
    if (body.length < 20) {
      throw const SctpException('INIT chunk too short');
    }
    final tag = readU32(body, 0);
    if (tag == 0) {
      throw const SctpException('INIT initiate tag must be non-zero');
    }
    return SctpInitChunk(
      initiateTag: tag,
      aRwnd: readU32(body, 4),
      outboundStreams: readU16(body, 8),
      inboundStreams: readU16(body, 10),
      initialTsn: readU32(body, 12),
      parameters: body.length > 20 ? body.sublist(20) : const <int>[],
    );
  }
}

class SctpInitAckChunk extends SctpChunk {
  final int initiateTag;
  final int aRwnd;
  final int outboundStreams;
  final int inboundStreams;
  final int initialTsn;
  final Uint8List stateCookie;
  final Uint8List parameters;

  SctpInitAckChunk({
    required this.initiateTag,
    required this.aRwnd,
    this.outboundStreams = 1024,
    this.inboundStreams = 1024,
    required this.initialTsn,
    required List<int> stateCookie,
    List<int> parameters = const <int>[],
  })  : stateCookie = Uint8List.fromList(stateCookie),
        parameters = Uint8List.fromList(parameters);

  @override
  int get type => 2;
  @override
  int get flags => 0;

  static const int stateCookieParamType = 7;

  @override
  Uint8List encodeBody() {
    final fixed = Uint8List(20);
    writeU32(fixed, 0, initiateTag & 0xffffffff);
    writeU32(fixed, 4, aRwnd & 0xffffffff);
    writeU16(fixed, 8, outboundStreams & 0xffff);
    writeU16(fixed, 10, inboundStreams & 0xffff);
    writeU32(fixed, 12, initialTsn & 0xffffffff);
    final cookieParamLen = 4 + stateCookie.length;
    final cookieParamPadded = (cookieParamLen + 3) & ~3;
    final cookieParam = Uint8List(cookieParamPadded);
    writeU16(cookieParam, 0, stateCookieParamType);
    writeU16(cookieParam, 2, cookieParamLen);
    cookieParam.setRange(4, 4 + stateCookie.length, stateCookie);
    return concatBytes(<List<int>>[fixed, cookieParam, parameters]);
  }

  static SctpInitAckChunk decodeBody(int flags, List<int> body) {
    if (body.length < 20) {
      throw const SctpException('INIT_ACK chunk too short');
    }
    final tag = readU32(body, 0);
    if (tag == 0) {
      throw const SctpException('INIT_ACK initiate tag must be non-zero');
    }
    var cookie = Uint8List(0);
    final extra = <int>[];
    var offset = 20;
    while (offset + 4 <= body.length) {
      final pType = readU16(body, offset);
      final pLen = readU16(body, offset + 2);
      if (pLen < 4 || offset + pLen > body.length) {
        throw const SctpException('INIT_ACK parameter malformed');
      }
      final value = body.sublist(offset + 4, offset + pLen);
      if (pType == stateCookieParamType) {
        cookie = Uint8List.fromList(value);
      } else {
        extra.addAll(body.sublist(offset, offset + pLen));
      }
      offset += (pLen + 3) & ~3;
    }
    return SctpInitAckChunk(
      initiateTag: tag,
      aRwnd: readU32(body, 4),
      outboundStreams: readU16(body, 8),
      inboundStreams: readU16(body, 10),
      initialTsn: readU32(body, 12),
      stateCookie: cookie,
      parameters: extra,
    );
  }
}

class SctpCookieEchoChunk extends SctpChunk {
  final Uint8List cookie;

  SctpCookieEchoChunk(List<int> cookie) : cookie = Uint8List.fromList(cookie);

  @override
  int get type => 10;
  @override
  int get flags => 0;
  @override
  Uint8List encodeBody() => Uint8List.fromList(cookie);

  static SctpCookieEchoChunk decodeBody(int flags, List<int> body) {
    if (body.isEmpty) {
      throw const SctpException('COOKIE_ECHO cookie is empty');
    }
    return SctpCookieEchoChunk(body);
  }
}

class SctpCookieAckChunk extends SctpChunk {
  @override
  int get type => 11;
  @override
  int get flags => 0;
  @override
  Uint8List encodeBody() => Uint8List(0);

  static SctpCookieAckChunk decodeBody(int flags, List<int> body) {
    if (body.isNotEmpty) {
      throw const SctpException('COOKIE_ACK must be empty');
    }
    return SctpCookieAckChunk();
  }
}

class SctpDataChunk extends SctpChunk {
  static const int flagEnding = 0x01;
  static const int flagBeginning = 0x02;
  static const int flagUnordered = 0x04;
  static const int flagImmediateSack = 0x08;

  final int tsn;
  final int streamId;
  final int streamSequence;
  final int ppid;
  final Uint8List userData;

  SctpDataChunk({
    required this.tsn,
    required this.streamId,
    required this.streamSequence,
    required this.ppid,
    required List<int> userData,
    this.flags = 0,
  }) : userData = Uint8List.fromList(userData);

  @override
  final int flags;

  @override
  int get type => 0;

  bool get isBeginning => (flags & flagBeginning) != 0;
  bool get isEnding => (flags & flagEnding) != 0;
  bool get isUnordered => (flags & flagUnordered) != 0;

  @override
  Uint8List encodeBody() {
    final out = Uint8List(16 + userData.length);
    writeU32(out, 0, tsn & 0xffffffff);
    writeU16(out, 4, streamId & 0xffff);
    writeU16(out, 6, streamSequence & 0xffff);
    writeU32(out, 8, ppid & 0xffffffff);
    out.setRange(16, 16 + userData.length, userData);
    return out;
  }

  static SctpDataChunk decodeBody(int flags, List<int> body) {
    if (body.length < 16) {
      throw const SctpException('DATA chunk too short');
    }
    return SctpDataChunk(
      flags: flags,
      tsn: readU32(body, 0),
      streamId: readU16(body, 4),
      streamSequence: readU16(body, 6),
      ppid: readU32(body, 8),
      userData: body.sublist(16),
    );
  }
}

class SctpGapBlock {
  final int start;
  final int end;
  const SctpGapBlock(this.start, this.end);
}

class SctpSackChunk extends SctpChunk {
  final int cumulativeTsnAck;
  final int aRwnd;
  final List<SctpGapBlock> gapBlocks;
  final List<int> duplicateTsns;

  SctpSackChunk({
    required this.cumulativeTsnAck,
    required this.aRwnd,
    List<SctpGapBlock> gapBlocks = const <SctpGapBlock>[],
    List<int> duplicateTsns = const <int>[],
  })  : gapBlocks = List<SctpGapBlock>.from(gapBlocks),
        duplicateTsns = List<int>.from(duplicateTsns);

  @override
  int get type => 3;
  @override
  int get flags => 0;

  @override
  Uint8List encodeBody() {
    final out = Uint8List(
      12 + gapBlocks.length * 4 + duplicateTsns.length * 4,
    );
    writeU32(out, 0, cumulativeTsnAck & 0xffffffff);
    writeU32(out, 4, aRwnd & 0xffffffff);
    writeU16(out, 8, gapBlocks.length);
    writeU16(out, 10, duplicateTsns.length);
    var o = 12;
    for (final gap in gapBlocks) {
      writeU16(out, o, gap.start & 0xffff);
      writeU16(out, o + 2, gap.end & 0xffff);
      o += 4;
    }
    for (final dup in duplicateTsns) {
      writeU32(out, o, dup & 0xffffffff);
      o += 4;
    }
    return out;
  }

  static SctpSackChunk decodeBody(int flags, List<int> body) {
    if (body.length < 12) {
      throw const SctpException('SACK chunk too short');
    }
    final gapCount = readU16(body, 8);
    final dupCount = readU16(body, 10);
    final expected = 12 + gapCount * 4 + dupCount * 4;
    if (body.length < expected) {
      throw const SctpException('SACK chunk truncated');
    }
    final gaps = <SctpGapBlock>[];
    var o = 12;
    for (var i = 0; i < gapCount; i++) {
      gaps.add(SctpGapBlock(readU16(body, o), readU16(body, o + 2)));
      o += 4;
    }
    final dups = <int>[];
    for (var i = 0; i < dupCount; i++) {
      dups.add(readU32(body, o));
      o += 4;
    }
    return SctpSackChunk(
      cumulativeTsnAck: readU32(body, 0),
      aRwnd: readU32(body, 4),
      gapBlocks: gaps,
      duplicateTsns: dups,
    );
  }
}

class SctpHeartbeatChunk extends SctpChunk {
  final Uint8List info;
  final bool ack;

  SctpHeartbeatChunk(List<int> info, {this.ack = false})
      : info = Uint8List.fromList(info);

  @override
  int get type => ack ? 5 : 4;
  @override
  int get flags => 0;
  @override
  Uint8List encodeBody() => Uint8List.fromList(info);

  static SctpHeartbeatChunk decodeBody(
    int flags,
    List<int> body, {
    required bool ack,
  }) =>
      SctpHeartbeatChunk(body, ack: ack);
}

class SctpAbortChunk extends SctpChunk {
  final Uint8List reason;
  SctpAbortChunk([List<int> reason = const <int>[]])
      : reason = Uint8List.fromList(reason);

  @override
  int get type => 6;
  @override
  int get flags => 0;
  @override
  Uint8List encodeBody() => Uint8List.fromList(reason);

  static SctpAbortChunk decodeBody(int flags, List<int> body) =>
      SctpAbortChunk(body);
}

class SctpShutdownChunk extends SctpChunk {
  final int cumulativeTsnAck;
  SctpShutdownChunk(this.cumulativeTsnAck);

  @override
  int get type => 7;
  @override
  int get flags => 0;

  @override
  Uint8List encodeBody() => be32(cumulativeTsnAck & 0xffffffff);

  static SctpShutdownChunk decodeBody(int flags, List<int> body) {
    if (body.length < 4) {
      throw const SctpException('SHUTDOWN chunk too short');
    }
    return SctpShutdownChunk(readU32(body, 0));
  }
}

class SctpShutdownAckChunk extends SctpChunk {
  @override
  int get type => 8;
  @override
  int get flags => 0;
  @override
  Uint8List encodeBody() => Uint8List(0);

  static SctpShutdownAckChunk decodeBody(int flags, List<int> body) {
    if (body.isNotEmpty) {
      throw const SctpException('SHUTDOWN_ACK must be empty');
    }
    return SctpShutdownAckChunk();
  }
}

class SctpShutdownCompleteChunk extends SctpChunk {
  @override
  int get type => 14;
  @override
  int get flags => 0;
  @override
  Uint8List encodeBody() => Uint8List(0);

  static SctpShutdownCompleteChunk decodeBody(int flags, List<int> body) {
    if (body.isNotEmpty) {
      throw const SctpException('SHUTDOWN_COMPLETE must be empty');
    }
    return SctpShutdownCompleteChunk();
  }
}

class SctpReconfigParam {
  final int type;
  final Uint8List value;

  SctpReconfigParam(this.type, List<int> value)
      : value = Uint8List.fromList(value) {
    if (type < 0 || type > 0xffff) {
      throw const SctpException('RE-CONFIG parameter type out of range');
    }
  }

  static const int outgoingResetRequest = 0x0006;
  static const int incomingResetRequest = 0x0007;
  static const int reconfigResponse = 0x0010;

  factory SctpReconfigParam.outgoingReset({
    required int requestSequence,
    int responseSequence = 0,
    required int senderLastTsn,
    required List<int> streams,
  }) {
    final value = Uint8List(12 + streams.length * 2);
    writeU32(value, 0, requestSequence & 0xffffffff);
    writeU32(value, 4, responseSequence & 0xffffffff);
    writeU32(value, 8, senderLastTsn & 0xffffffff);
    for (var i = 0; i < streams.length; i++) {
      writeU16(value, 12 + i * 2, streams[i] & 0xffff);
    }
    return SctpReconfigParam(outgoingResetRequest, value);
  }

  factory SctpReconfigParam.response(int responseSequence) =>
      SctpReconfigParam(reconfigResponse, be32(responseSequence & 0xffffffff));

  Uint8List encode() {
    final length = 4 + value.length;
    final padded = (length + 3) & ~3;
    final out = Uint8List(padded);
    writeU16(out, 0, type);
    writeU16(out, 2, length);
    out.setRange(4, 4 + value.length, value);
    return out;
  }

  static List<SctpReconfigParam> decodeAll(List<int> data) {
    final out = <SctpReconfigParam>[];
    var offset = 0;
    while (offset + 4 <= data.length) {
      final type = readU16(data, offset);
      final length = readU16(data, offset + 2);
      if (length < 4 || offset + length > data.length) {
        throw const SctpException('RE-CONFIG parameter malformed');
      }
      out.add(
        SctpReconfigParam(type, data.sublist(offset + 4, offset + length)),
      );
      final next = offset + ((length + 3) & ~3);
      if (next <= offset) break;
      offset = next;
    }
    return out;
  }
}

class SctpReconfigChunk extends SctpChunk {
  final List<SctpReconfigParam> params;

  SctpReconfigChunk(List<SctpReconfigParam> params)
      : params = List<SctpReconfigParam>.from(params);

  @override
  int get type => 130;
  @override
  int get flags => 0;

  @override
  Uint8List encodeBody() => concatBytes(<List<int>>[
        for (final p in params) p.encode(),
      ]);

  static SctpReconfigChunk decodeBody(int flags, List<int> body) =>
      SctpReconfigChunk(SctpReconfigParam.decodeAll(body));
}

// ---------------------------------------------------------------------------
// Common header / packet codec
// ---------------------------------------------------------------------------

class SctpPacket {
  final int sourcePort;
  final int destinationPort;
  final int verificationTag;
  final List<SctpChunk> chunks;

  SctpPacket({
    required this.sourcePort,
    required this.destinationPort,
    required this.verificationTag,
    required this.chunks,
  });

  static const int headerLength = 12;

  Uint8List encode() {
    final chunkBytes = concatBytes(<List<int>>[
      for (final c in chunks) c.encode(),
    ]);
    final out = Uint8List(headerLength + chunkBytes.length);
    writeU16(out, 0, sourcePort & 0xffff);
    writeU16(out, 2, destinationPort & 0xffff);
    writeU32(out, 4, verificationTag & 0xffffffff);
    // checksum (bytes 8..11) starts at zero for CRC computation.
    out.setRange(headerLength, out.length, chunkBytes);
    final checksum = crc32c(out);
    // SCTP transmits the CRC-32c in little-endian byte order.
    writeU32Le(out, 8, checksum);
    return out;
  }

  static SctpPacket decode(List<int> data, {bool verifyChecksum = true}) {
    if (data.length < headerLength) {
      throw const SctpException('SCTP packet shorter than common header');
    }
    if (verifyChecksum) {
      final copy = Uint8List.fromList(data);
      final expected = readU32Le(copy, 8);
      writeU32Le(copy, 8, 0);
      final actual = crc32c(copy);
      if (actual != expected) {
        throw SctpException(
          'SCTP checksum mismatch: expected 0x${expected.toRadixString(16)} '
          'got 0x${actual.toRadixString(16)}',
        );
      }
    }
    final chunks = <SctpChunk>[];
    var offset = headerLength;
    while (offset < data.length) {
      if (offset + 4 > data.length) {
        throw const SctpException('truncated SCTP chunk header');
      }
      final type = data[offset] & 0xff;
      final flags = data[offset + 1] & 0xff;
      final length = readU16(data, offset + 2);
      if (length < 4) {
        throw SctpException('invalid SCTP chunk length: $length');
      }
      final end = offset + length;
      if (end > data.length) {
        throw const SctpException('truncated SCTP chunk body');
      }
      chunks.add(
        SctpChunk.parse(
          type,
          flags,
          data.sublist(offset + 4, end),
        ),
      );
      final next = offset + ((length + 3) & ~3);
      offset = next > data.length ? data.length : next;
    }
    return SctpPacket(
      sourcePort: readU16(data, 0),
      destinationPort: readU16(data, 2),
      verificationTag: readU32(data, 4),
      chunks: chunks,
    );
  }
}

// ---------------------------------------------------------------------------
// DCEP (RFC 8832)
// ---------------------------------------------------------------------------

const int dcepPpid = 50;
const int webrtcStringPpid = 51;
const int webrtcBinaryPpid = 53;
const int webrtcStringEmptyPpid = 56;
const int webrtcBinaryEmptyPpid = 57;

class DcepOpenMessage {
  final int channelType;
  final int priority;
  final int reliabilityParameter;
  final String label;
  final String protocol;

  DcepOpenMessage({
    required this.channelType,
    this.priority = 0,
    this.reliabilityParameter = 0,
    required this.label,
    this.protocol = '',
  });

  static const int messageType = 0x03;

  Uint8List encode() {
    final labelBytes = utf8.encode(label);
    final protocolBytes = utf8.encode(protocol);
    final out = Uint8List(
      12 + labelBytes.length + protocolBytes.length,
    );
    out[0] = messageType;
    out[1] = channelType & 0xff;
    writeU16(out, 2, priority & 0xffff);
    writeU32(out, 4, reliabilityParameter & 0xffffffff);
    writeU16(out, 8, labelBytes.length);
    writeU16(out, 10, protocolBytes.length);
    out.setRange(12, 12 + labelBytes.length, labelBytes);
    out.setRange(
      12 + labelBytes.length,
      out.length,
      protocolBytes,
    );
    return out;
  }

  static DcepOpenMessage decode(List<int> data) {
    if (data.length < 12) {
      throw const SctpException('DCEP OPEN message too short');
    }
    if (data[0] != messageType) {
      throw SctpException('unexpected DCEP message type: ${data[0]}');
    }
    final channelType = data[1];
    final priority = readU16(data, 2);
    final reliability = readU32(data, 4);
    final labelLen = readU16(data, 8);
    final protocolLen = readU16(data, 10);
    if (12 + labelLen + protocolLen != data.length) {
      throw const SctpException('DCEP OPEN label/protocol length mismatch');
    }
    return DcepOpenMessage(
      channelType: channelType,
      priority: priority,
      reliabilityParameter: reliability,
      label: utf8.decode(data.sublist(12, 12 + labelLen)),
      protocol: utf8.decode(data.sublist(12 + labelLen)),
    );
  }
}

class DcepAckMessage {
  static const int messageType = 0x02;

  const DcepAckMessage();

  Uint8List encode() => Uint8List.fromList(<int>[messageType]);

  static DcepAckMessage decode(List<int> data) {
    if (data.length != 1 || data[0] != messageType) {
      throw const SctpException('invalid DCEP ACK message');
    }
    return const DcepAckMessage();
  }
}

// ---------------------------------------------------------------------------
// DataChannel
// ---------------------------------------------------------------------------

enum DataChannelState { connecting, open, closing, closed }

class DataChannel {
  final int id;
  final String label;
  final String protocol;
  final bool ordered;
  final int? maxPacketLifeTime;
  final int? maxRetransmits;
  final int priority;
  final int channelType;
  final int reliabilityParameter;
  final bool isLocal;

  DataChannelState _state = DataChannelState.connecting;
  SctpAssociation? _association;
  bool _openNotified = false;

  void Function()? onOpen;
  void Function(Object message)? onMessage;
  void Function()? onClose;

  final StreamController<Object> _messages =
      StreamController<Object>.broadcast();

  DataChannel._({
    required this.id,
    required this.label,
    required this.protocol,
    required this.ordered,
    required this.maxPacketLifeTime,
    required this.maxRetransmits,
    required this.priority,
    required this.channelType,
    required this.reliabilityParameter,
    required this.isLocal,
  });

  DataChannelState get state => _state;
  bool get isOpen => _state == DataChannelState.open;
  Stream<Object> get messages => _messages.stream;

  void send(Object message) {
    if (_state != DataChannelState.open) {
      throw const SctpException('data channel is not open');
    }
    final association = _association;
    if (association == null) {
      throw const SctpException('data channel is not attached');
    }
    if (message is String) {
      association.sendString(this, message);
    } else if (message is List<int>) {
      association.sendBytes(this, message);
    } else {
      throw SctpException(
        'unsupported data channel message type: ${message.runtimeType}',
      );
    }
  }

  void sendString(String text) => send(text);

  void sendBytes(List<int> bytes) => send(bytes);

  void close() {
    final association = _association;
    if (association == null) {
      _markClosed();
      return;
    }
    association.closeDataChannel(this);
  }

  void _markOpen() {
    if (_state == DataChannelState.closed) return;
    _state = DataChannelState.open;
    if (_openNotified) return;
    _openNotified = true;
    onOpen?.call();
  }

  bool _notifyOpenIfNeeded() {
    if (_state != DataChannelState.open || _openNotified) return false;
    _openNotified = true;
    onOpen?.call();
    return true;
  }

  void _deliver(Object message) {
    if (_state == DataChannelState.closed) return;
    onMessage?.call(message);
    if (!_messages.isClosed) _messages.add(message);
  }

  void _markClosed() {
    if (_state == DataChannelState.closed) return;
    _state = DataChannelState.closed;
    onClose?.call();
    if (!_messages.isClosed) {
      _messages.close();
    }
  }
}

// ---------------------------------------------------------------------------
// SCTP association
// ---------------------------------------------------------------------------

enum SctpState {
  closed,
  cookieWait,
  cookieEchoed,
  established,
  shutdownPending,
  shutdownReceived,
  shutdownAckSent,
  shutdownComplete,
}

class _FragmentMessage {
  final List<int> chunks = <int>[];
  final int ppid;
  _FragmentMessage(this.ppid);
}

class SctpAssociation {
  final bool isClient;
  final int localPort;
  final int remotePort;
  final int maxDataChunkSize;
  final int advertisedReceiverWindow;
  final int maxInFlightChunks;
  final void Function(Uint8List packet)? onSend;
  void Function(DataChannel channel)? onDataChannel;

  final int localVerificationTag;
  final int localInitialTsn;
  int remoteVerificationTag = 0;
  int remoteInitialTsn = 0;
  int peerRwnd;
  int _nextTsn;
  int _nextStreamId;
  int _nextReconfigRequestSequence = 1;
  Uint8List _stateCookie = Uint8List(0);

  SctpState _state = SctpState.closed;

  final Map<int, DataChannel> _channels = <int, DataChannel>{};
  final Map<int, SctpDataChunk> _unacked = <int, SctpDataChunk>{};
  final List<SctpDataChunk> _sendQueue = <SctpDataChunk>[];
  final Map<int, SctpDataChunk> _receivedTsns = <int, SctpDataChunk>{};
  final Map<int, _FragmentMessage> _fragments = <int, _FragmentMessage>{};
  final Map<int, int> _localStreamSequences = <int, int>{};
  final Map<int, DataChannel> _pendingResetRequests = <int, DataChannel>{};
  final List<DataChannel> _pendingOpenChannels = <DataChannel>[];

  int _outstandingBytes = 0;
  int _expectedPeerTsn = 0;
  int _cumulativeTsnAck = 0;
  bool _peerStateInitialized = false;

  SctpAssociation({
    required this.isClient,
    this.localPort = 5000,
    this.remotePort = 5000,
    this.maxDataChunkSize = 1024,
    this.advertisedReceiverWindow = 65536,
    this.maxInFlightChunks = 32,
    int? localVerificationTag,
    int? localInitialTsn,
    int? initialStreamId,
    this.onSend,
    this.onDataChannel,
  })  : localVerificationTag = _nonZeroTag(localVerificationTag),
        localInitialTsn =
            (localInitialTsn ?? readU32(randomBytes(4), 0)) & 0xffffffff,
        peerRwnd = advertisedReceiverWindow,
        _nextTsn = 0,
        _nextStreamId = initialStreamId ?? (isClient ? 0 : 1) {
    _nextTsn = this.localInitialTsn;
  }

  static int _nonZeroTag(int? supplied) {
    if (supplied != null) {
      if (supplied == 0) {
        throw const SctpException('verification tag must be non-zero');
      }
      return supplied & 0xffffffff;
    }
    var tag = readU32(randomBytes(4), 0) & 0xffffffff;
    if (tag == 0) tag = 0x52574252;
    return tag;
  }

  SctpState get state => _state;
  bool get isEstablished => _state == SctpState.established;
  List<DataChannel> get dataChannels =>
      List<DataChannel>.unmodifiable(_channels.values);
  DataChannel? channel(int id) => _channels[id];
  int get unackedChunks => _unacked.length;
  int get queuedChunks => _sendQueue.length;
  int get nextTsn => _nextTsn;

  /// Starts the SCTP client handshake by sending INIT. No-op on the server.
  void start() {
    if (!isClient || _state != SctpState.closed) return;
    _state = SctpState.cookieWait;
    final init = SctpInitChunk(
      initiateTag: localVerificationTag,
      aRwnd: advertisedReceiverWindow,
      initialTsn: localInitialTsn,
    );
    _sendPacket(0, <SctpChunk>[init]);
  }

  void _sendPacket(int verificationTag, List<SctpChunk> chunks) {
    final packet = SctpPacket(
      sourcePort: localPort,
      destinationPort: remotePort,
      verificationTag: verificationTag,
      chunks: chunks,
    );
    onSend?.call(packet.encode());
  }

  void _onEstablished() {
    if (_state == SctpState.established) {
      _flushPendingOpens();
      _flushSendQueue();
    }
  }

  void _flushPendingOpens() {
    if (_pendingOpenChannels.isEmpty) return;
    final pending = List<DataChannel>.from(_pendingOpenChannels);
    _pendingOpenChannels.clear();
    for (final channel in pending) {
      if (channel._state == DataChannelState.closed) continue;
      _sendDcepOpen(channel);
    }
  }

  void _sendDcepOpen(DataChannel channel) {
    final open = DcepOpenMessage(
      channelType: channel.channelType,
      priority: channel.priority,
      reliabilityParameter: channel.reliabilityParameter,
      label: channel.label,
      protocol: channel.protocol,
    );
    _sendMessageOnStream(
      channel.id,
      open.encode(),
      dcepPpid,
      ordered: true,
    );
  }

  void _sendDcepAck(int streamId) {
    _sendMessageOnStream(
      streamId,
      const DcepAckMessage().encode(),
      dcepPpid,
      ordered: true,
    );
  }

  DataChannel createDataChannel({
    required String label,
    String protocol = '',
    bool ordered = true,
    int? maxPacketLifeTime,
    int? maxRetransmits,
    int priority = 0,
    int? streamId,
  }) {
    if (_state == SctpState.closed) {
      // A channel can be pre-created before start/DTLS completion.
    }
    final id = streamId ?? _nextStreamId;
    if (streamId != null) {
      _nextStreamId = (streamId + 2) & 0xfffe;
    } else {
      _nextStreamId = (_nextStreamId + 2) & 0xfffe;
    }
    if (_channels.containsKey(id)) {
      throw SctpException('stream $id already has a data channel');
    }
    late int channelType;
    late int reliability;
    if (maxRetransmits != null) {
      channelType = ordered ? 0x01 : 0x81;
      reliability = maxRetransmits;
    } else if (maxPacketLifeTime != null) {
      channelType = ordered ? 0x02 : 0x82;
      reliability = maxPacketLifeTime;
    } else {
      channelType = ordered ? 0x00 : 0x80;
      reliability = 0;
    }
    final channel = DataChannel._(
      id: id,
      label: label,
      protocol: protocol,
      ordered: ordered,
      maxPacketLifeTime: maxPacketLifeTime,
      maxRetransmits: maxRetransmits,
      priority: priority,
      channelType: channelType,
      reliabilityParameter: reliability,
      isLocal: true,
    );
    channel._association = this;
    _channels[id] = channel;
    if (_state == SctpState.established) {
      _sendDcepOpen(channel);
    } else {
      _pendingOpenChannels.add(channel);
    }
    return channel;
  }

  void closeDataChannel(DataChannel channel) {
    if (channel._state == DataChannelState.closed ||
        channel._state == DataChannelState.closing) {
      return;
    }
    if (_state != SctpState.established || channel._association != this) {
      _channels.remove(channel.id);
      channel._markClosed();
      return;
    }
    channel._state = DataChannelState.closing;
    final requestSequence = _nextReconfigRequestSequence++;
    _pendingResetRequests[requestSequence] = channel;
    final param = SctpReconfigParam.outgoingReset(
      requestSequence: requestSequence,
      senderLastTsn: (_nextTsn - 1) & 0xffffffff,
      streams: <int>[channel.id],
    );
    _sendPacket(
      remoteVerificationTag,
      <SctpChunk>[
        SctpReconfigChunk(<SctpReconfigParam>[param])
      ],
    );
  }

  void close() {
    if (_state == SctpState.closed || _state == SctpState.shutdownComplete) {
      return;
    }
    if (_state == SctpState.established) {
      _state = SctpState.shutdownPending;
      _sendPacket(
        remoteVerificationTag,
        <SctpChunk>[
          SctpShutdownChunk(
            _peerStateInitialized ? _cumulativeTsnAck : remoteInitialTsn,
          ),
        ],
      );
    } else {
      _state = SctpState.closed;
    }
    _closeAllChannels();
  }

  void _closeAllChannels() {
    final channels = List<DataChannel>.from(_channels.values);
    _channels.clear();
    for (final channel in channels) {
      channel._markClosed();
    }
    _pendingOpenChannels.clear();
    _pendingResetRequests.clear();
  }

  /// Handles one complete SCTP packet received from the DTLS application
  /// data channel.
  void handlePacket(List<int> data) {
    final packet = SctpPacket.decode(data);
    if (packet.destinationPort != localPort ||
        packet.sourcePort != remotePort) {
      throw SctpException(
        'SCTP port mismatch: ${packet.sourcePort}->${packet.destinationPort}',
      );
    }
    final hasInit = packet.chunks.any((c) => c is SctpInitChunk);
    if (hasInit) {
      if (packet.verificationTag != 0) {
        throw const SctpException('INIT verification tag must be zero');
      }
    } else if (packet.verificationTag != localVerificationTag) {
      throw SctpException(
        'SCTP verification tag mismatch: expected '
        '0x${localVerificationTag.toRadixString(16)}',
      );
    }
    for (final chunk in packet.chunks) {
      switch (chunk) {
        case SctpInitChunk():
          _handleInit(chunk);
          break;
        case SctpInitAckChunk():
          _handleInitAck(chunk);
          break;
        case SctpCookieEchoChunk():
          _handleCookieEcho(chunk);
          break;
        case SctpCookieAckChunk():
          _handleCookieAck();
          break;
        case SctpDataChunk():
          _handleData(chunk);
          break;
        case SctpSackChunk():
          _handleSack(chunk);
          break;
        case SctpHeartbeatChunk():
          if (!chunk.ack) {
            _sendPacket(
              remoteVerificationTag,
              <SctpChunk>[SctpHeartbeatChunk(chunk.info, ack: true)],
            );
          }
          break;
        case SctpShutdownChunk():
          _handleShutdown(chunk);
          break;
        case SctpShutdownAckChunk():
          if (_state == SctpState.shutdownPending) {
            _state = SctpState.shutdownAckSent;
            _sendPacket(
              remoteVerificationTag,
              <SctpChunk>[SctpShutdownCompleteChunk()],
            );
            _state = SctpState.shutdownComplete;
          }
          break;
        case SctpShutdownCompleteChunk():
          _state = SctpState.shutdownComplete;
          _closeAllChannels();
          break;
        case SctpAbortChunk():
          _state = SctpState.closed;
          _closeAllChannels();
          break;
        case SctpReconfigChunk():
          _handleReconfig(chunk);
          break;
        default:
          // Unknown chunks are ignored (report action would be optional).
          break;
      }
    }
  }

  void _initPeerState(int initialTsn) {
    remoteInitialTsn = initialTsn;
    _expectedPeerTsn = initialTsn;
    _cumulativeTsnAck = (initialTsn - 1) & 0xffffffff;
    _receivedTsns.clear();
    _fragments.clear();
    _peerStateInitialized = true;
  }

  void _handleInit(SctpInitChunk chunk) {
    if (isClient) {
      throw const SctpException('client received INIT');
    }
    remoteVerificationTag = chunk.initiateTag;
    peerRwnd = chunk.aRwnd;
    _initPeerState(chunk.initialTsn);
    _stateCookie = randomBytes(16);
    final ack = SctpInitAckChunk(
      initiateTag: localVerificationTag,
      aRwnd: advertisedReceiverWindow,
      initialTsn: localInitialTsn,
      stateCookie: _stateCookie,
    );
    _state = SctpState.cookieEchoed;
    _sendPacket(remoteVerificationTag, <SctpChunk>[ack]);
  }

  void _handleInitAck(SctpInitAckChunk chunk) {
    if (!isClient) {
      throw const SctpException('server received INIT_ACK');
    }
    if (_state != SctpState.cookieWait) {
      return; // duplicate INIT_ACK
    }
    remoteVerificationTag = chunk.initiateTag;
    peerRwnd = chunk.aRwnd;
    _initPeerState(chunk.initialTsn);
    _state = SctpState.cookieEchoed;
    _sendPacket(
      remoteVerificationTag,
      <SctpChunk>[SctpCookieEchoChunk(chunk.stateCookie)],
    );
  }

  void _handleCookieEcho(SctpCookieEchoChunk chunk) {
    if (isClient) {
      throw const SctpException('client received COOKIE_ECHO');
    }
    if (_stateCookie.isEmpty ||
        !constantTimeEquals(chunk.cookie, _stateCookie)) {
      throw const SctpException('COOKIE_ECHO state cookie mismatch');
    }
    _sendPacket(
      remoteVerificationTag,
      <SctpChunk>[SctpCookieAckChunk()],
    );
    _state = SctpState.established;
    _onEstablished();
  }

  void _handleCookieAck() {
    if (!isClient) {
      throw const SctpException('server received COOKIE_ACK');
    }
    if (_state != SctpState.cookieEchoed) return;
    _state = SctpState.established;
    _onEstablished();
  }

  void _handleShutdown(SctpShutdownChunk chunk) {
    _state = SctpState.shutdownReceived;
    _sendPacket(
      remoteVerificationTag,
      <SctpChunk>[SctpShutdownAckChunk()],
    );
    _state = SctpState.shutdownAckSent;
    _closeAllChannels();
  }

  // -------------------------------------------------------------------------
  // DATA / SACK / reassembly / flow control
  // -------------------------------------------------------------------------

  void _handleData(SctpDataChunk chunk) {
    if (_state != SctpState.established &&
        _state != SctpState.shutdownPending) {
      // Ignore data outside an established association.
      return;
    }
    if (!_peerStateInitialized) return;
    if (_receivedTsns.containsKey(chunk.tsn) ||
        _tsnLessOrEqual(chunk.tsn, _cumulativeTsnAck)) {
      // Duplicate; re-advertise SACK.
      _sendSack();
      return;
    }
    _receivedTsns[chunk.tsn] = chunk;
    while (_receivedTsns.containsKey(_expectedPeerTsn)) {
      final inOrder = _receivedTsns.remove(_expectedPeerTsn)!;
      _cumulativeTsnAck = _expectedPeerTsn;
      _expectedPeerTsn = (_expectedPeerTsn + 1) & 0xffffffff;
      _deliverDataChunk(inOrder);
    }
    _sendSack();
  }

  bool _tsnLessOrEqual(int a, int b) {
    if (a == b) return true;
    final diff = (b - a) & 0xffffffff;
    return diff > 0 && diff < 0x80000000;
  }

  void _sendSack() {
    if (remoteVerificationTag == 0) return;
    final offsets = <int>[];
    for (final tsn in _receivedTsns.keys) {
      final diff = (tsn - _cumulativeTsnAck) & 0xffffffff;
      if (diff > 0 && diff < 0xffff) offsets.add(diff);
    }
    offsets.sort();
    final gaps = <SctpGapBlock>[];
    if (offsets.isNotEmpty) {
      var start = offsets.first;
      var end = offsets.first;
      for (var i = 1; i < offsets.length; i++) {
        if (offsets[i] == end + 1) {
          end = offsets[i];
        } else {
          gaps.add(SctpGapBlock(start, end));
          start = offsets[i];
          end = offsets[i];
        }
      }
      gaps.add(SctpGapBlock(start, end));
    }
    _sendPacket(
      remoteVerificationTag,
      <SctpChunk>[
        SctpSackChunk(
          cumulativeTsnAck: _cumulativeTsnAck,
          aRwnd: advertisedReceiverWindow,
          gapBlocks: gaps,
        ),
      ],
    );
  }

  void _deliverDataChunk(SctpDataChunk chunk) {
    if (chunk.ppid == dcepPpid) {
      _handleDcep(chunk.streamId, chunk.userData);
      return;
    }
    final isString = chunk.ppid == webrtcStringPpid ||
        chunk.ppid == webrtcStringEmptyPpid ||
        chunk.ppid == 52;
    final isBinary = chunk.ppid == webrtcBinaryPpid ||
        chunk.ppid == webrtcBinaryEmptyPpid ||
        chunk.ppid == 54;
    if (!isString && !isBinary) return;
    if (chunk.ppid == webrtcStringEmptyPpid) {
      _deliverUserMessage(chunk.streamId, '');
      return;
    }
    if (chunk.ppid == webrtcBinaryEmptyPpid) {
      _deliverUserMessage(chunk.streamId, Uint8List(0));
      return;
    }
    // Ordered fragments share an SSN; fragments are delivered in TSN order
    // and grouped per stream in this minimal single-assembly-per-stream model.
    if (chunk.isBeginning) {
      final buffer = _FragmentMessage(chunk.ppid)
        ..chunks.addAll(chunk.userData);
      if (chunk.isEnding) {
        _completeUserMessage(chunk.streamId, buffer);
      } else {
        _fragments[chunk.streamId] = buffer;
      }
      return;
    }
    final active = _fragments[chunk.streamId];
    if (active == null) {
      // Orphan continuation fragment; ignore.
      return;
    }
    active.chunks.addAll(chunk.userData);
    if (chunk.isEnding) {
      _fragments.remove(chunk.streamId);
      _completeUserMessage(chunk.streamId, active);
    }
  }

  void _completeUserMessage(int streamId, _FragmentMessage message) {
    final bytes = Uint8List.fromList(message.chunks);
    final isString = message.ppid == webrtcStringPpid ||
        message.ppid == webrtcStringEmptyPpid ||
        message.ppid == 52;
    if (isString) {
      _deliverUserMessage(streamId, utf8.decode(bytes, allowMalformed: true));
    } else {
      _deliverUserMessage(streamId, bytes);
    }
  }

  void _deliverUserMessage(int streamId, Object message) {
    final channel = _channels[streamId];
    if (channel == null) return;
    channel._deliver(message);
  }

  void _handleDcep(int streamId, List<int> payload) {
    if (payload.isEmpty) return;
    final messageType = payload[0];
    if (messageType == DcepOpenMessage.messageType) {
      final open = DcepOpenMessage.decode(payload);
      var channel = _channels[streamId];
      if (channel == null) {
        final ordered = (open.channelType & 0x80) == 0;
        final isPartialRexmit = (open.channelType & 0x7f) == 0x01;
        final isPartialTimed = (open.channelType & 0x7f) == 0x02;
        channel = DataChannel._(
          id: streamId,
          label: open.label,
          protocol: open.protocol,
          ordered: ordered,
          maxPacketLifeTime: isPartialTimed ? open.reliabilityParameter : null,
          maxRetransmits: isPartialRexmit ? open.reliabilityParameter : null,
          priority: open.priority,
          channelType: open.channelType,
          reliabilityParameter: open.reliabilityParameter,
          isLocal: false,
        );
        channel._association = this;
        _channels[streamId] = channel;
        _sendDcepAck(streamId);
        channel._state = DataChannelState.open;
        onDataChannel?.call(channel);
        channel._notifyOpenIfNeeded();
      } else {
        _sendDcepAck(streamId);
      }
      return;
    }
    if (messageType == DcepAckMessage.messageType) {
      DcepAckMessage.decode(payload);
      final channel = _channels[streamId];
      if (channel != null) {
        channel._markOpen();
      }
      return;
    }
    throw SctpException('unknown DCEP message type: $messageType');
  }

  void _handleSack(SctpSackChunk sack) {
    peerRwnd = sack.aRwnd;
    final acked = <int>[];
    for (final entry in _unacked.entries) {
      if (_tsnLessOrEqual(entry.key, sack.cumulativeTsnAck)) {
        acked.add(entry.key);
      }
    }
    for (final tsn in acked) {
      final chunk = _unacked.remove(tsn)!;
      _outstandingBytes -= chunk.userData.length + 16;
    }
    if (_outstandingBytes < 0) _outstandingBytes = 0;
    _flushSendQueue();
  }

  void sendString(DataChannel channel, String text) {
    if (text.isEmpty) {
      _sendMessageOnStream(
        channel.id,
        const <int>[],
        webrtcStringEmptyPpid,
        ordered: channel.ordered,
      );
      return;
    }
    _sendMessageOnStream(
      channel.id,
      utf8.encode(text),
      webrtcStringPpid,
      ordered: channel.ordered,
    );
  }

  void sendBytes(DataChannel channel, List<int> bytes) {
    if (bytes.isEmpty) {
      _sendMessageOnStream(
        channel.id,
        const <int>[],
        webrtcBinaryEmptyPpid,
        ordered: channel.ordered,
      );
      return;
    }
    _sendMessageOnStream(
      channel.id,
      bytes,
      webrtcBinaryPpid,
      ordered: channel.ordered,
    );
  }

  void _sendMessageOnStream(
    int streamId,
    List<int> data,
    int ppid, {
    required bool ordered,
  }) {
    if (_state != SctpState.established) {
      throw const SctpException('SCTP association is not established');
    }
    final ssn = _localStreamSequences[streamId] ?? 0;
    _localStreamSequences[streamId] = (ssn + 1) & 0xffff;
    final maxChunk = maxDataChunkSize <= 0 ? 1024 : maxDataChunkSize;
    final total = data.length;
    if (total == 0) {
      final chunk = SctpDataChunk(
        flags: (ordered ? 0 : SctpDataChunk.flagUnordered) |
            SctpDataChunk.flagBeginning |
            SctpDataChunk.flagEnding,
        tsn: _nextTsn,
        streamId: streamId,
        streamSequence: ssn,
        ppid: ppid,
        userData: const <int>[],
      );
      _nextTsn = (_nextTsn + 1) & 0xffffffff;
      _enqueueDataChunk(chunk);
      return;
    }
    var offset = 0;
    while (offset < total) {
      final end = (offset + maxChunk) < total ? offset + maxChunk : total;
      var flags = ordered ? 0 : SctpDataChunk.flagUnordered;
      if (offset == 0) flags |= SctpDataChunk.flagBeginning;
      if (end == total) flags |= SctpDataChunk.flagEnding;
      final chunk = SctpDataChunk(
        flags: flags,
        tsn: _nextTsn,
        streamId: streamId,
        streamSequence: ssn,
        ppid: ppid,
        userData: data.sublist(offset, end),
      );
      _nextTsn = (_nextTsn + 1) & 0xffffffff;
      _enqueueDataChunk(chunk);
      offset = end;
    }
  }

  void _enqueueDataChunk(SctpDataChunk chunk) {
    if (_sendQueue.isEmpty && _canSend(chunk)) {
      _transmitDataChunk(chunk);
      return;
    }
    _sendQueue.add(chunk);
    _flushSendQueue();
  }

  bool _canSend(SctpDataChunk chunk) {
    if (_unacked.length >= maxInFlightChunks) return false;
    final size = chunk.userData.length + 16;
    if (_unacked.isNotEmpty && _outstandingBytes + size > peerRwnd) {
      return false;
    }
    return true;
  }

  void _flushSendQueue() {
    while (_sendQueue.isNotEmpty) {
      final next = _sendQueue.first;
      if (!_canSend(next)) break;
      _sendQueue.removeAt(0);
      _transmitDataChunk(next);
    }
  }

  void _transmitDataChunk(SctpDataChunk chunk) {
    _unacked[chunk.tsn] = chunk;
    _outstandingBytes += chunk.userData.length + 16;
    _sendPacket(remoteVerificationTag, <SctpChunk>[chunk]);
  }

  void _handleReconfig(SctpReconfigChunk chunk) {
    final responses = <SctpReconfigParam>[];
    for (final param in chunk.params) {
      if (param.type == SctpReconfigParam.outgoingResetRequest) {
        if (param.value.length < 12) continue;
        final requestSequence = readU32(param.value, 0);
        final streams = <int>[];
        for (var o = 12; o + 2 <= param.value.length; o += 2) {
          streams.add(readU16(param.value, o));
        }
        for (final id in streams) {
          final channel = _channels.remove(id);
          channel?._markClosed();
        }
        responses.add(SctpReconfigParam.response(requestSequence));
      } else if (param.type == SctpReconfigParam.reconfigResponse) {
        if (param.value.length < 4) continue;
        final responseSequence = readU32(param.value, 0);
        final channel = _pendingResetRequests.remove(responseSequence);
        if (channel != null) {
          _channels.remove(channel.id);
          channel._markClosed();
        }
      }
    }
    if (responses.isNotEmpty) {
      _sendPacket(
        remoteVerificationTag,
        <SctpChunk>[SctpReconfigChunk(responses)],
      );
    }
  }
}

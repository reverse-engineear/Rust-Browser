// Pure-Dart DNS wire-format encoder/decoder (RFC 1035) plus TTL-aware cache
// and a small resolver abstraction used by the DoH/DoT clients.
//
// Supported RR types with typed decoding/encoding: A, AAAA, CNAME, NS, PTR,
// TXT, SVCB/HTTPS (priority, target and SvcParams including alpn/port/IP
// hints/ECH). Other record types are preserved as raw RDATA.

import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

class DnsRecordType {
  static const int a = 1;
  static const int ns = 2;
  static const int cname = 5;
  static const int soa = 6;
  static const int ptr = 12;
  static const int mx = 15;
  static const int txt = 16;
  static const int aaaa = 28;
  static const int srv = 33;
  static const int opt = 41;
  static const int svcb = 64;
  static const int https = 65;
  static const int any = 255;

  static String name(int type) {
    switch (type) {
      case a:
        return 'A';
      case ns:
        return 'NS';
      case cname:
        return 'CNAME';
      case soa:
        return 'SOA';
      case ptr:
        return 'PTR';
      case mx:
        return 'MX';
      case txt:
        return 'TXT';
      case aaaa:
        return 'AAAA';
      case srv:
        return 'SRV';
      case opt:
        return 'OPT';
      case svcb:
        return 'SVCB';
      case https:
        return 'HTTPS';
      case any:
        return 'ANY';
      default:
        return 'TYPE$type';
    }
  }
}

class DnsClass {
  static const int internet = 1;
  static const int chaos = 3;
  static const int any = 255;
}

class DnsResponseCode {
  static const int noError = 0;
  static const int formatError = 1;
  static const int serverFailure = 2;
  static const int nameError = 3;
  static const int notImplemented = 4;
  static const int refused = 5;

  static String name(int code) {
    switch (code) {
      case noError:
        return 'NOERROR';
      case formatError:
        return 'FORMERR';
      case serverFailure:
        return 'SERVFAIL';
      case nameError:
        return 'NXDOMAIN';
      case notImplemented:
        return 'NOTIMP';
      case refused:
        return 'REFUSED';
      default:
        return 'RCODE$code';
    }
  }
}

String _normalizeDnsName(String name) {
  var value = name.trim();
  if (value.isEmpty || value == '.') return '.';
  while (value.endsWith('.')) {
    value = value.substring(0, value.length - 1);
  }
  return value.isEmpty ? '.' : value;
}

List<int> _encodeDnsName(String name) {
  final normalized = _normalizeDnsName(name);
  if (normalized == '.') return const <int>[0];
  final out = <int>[];
  var total = 1; // terminating root label
  for (final label in normalized.split('.')) {
    if (label.isEmpty) {
      throw FormatException('Invalid DNS name "$name": empty label');
    }
    final bytes = utf8.encode(label);
    if (bytes.length > 63) {
      throw FormatException('DNS label too long in "$name"');
    }
    total += bytes.length + 1;
    if (total > 255) {
      throw FormatException('DNS name too long: "$name"');
    }
    out.add(bytes.length);
    out.addAll(bytes);
  }
  out.add(0);
  return out;
}

class _WireReader {
  final Uint8List bytes;
  int offset;
  final int end;

  _WireReader(this.bytes, {this.offset = 0, int? end})
      : end = end ?? bytes.length {
    final resolvedEnd = this.end;
    if (offset < 0 ||
        offset > bytes.length ||
        resolvedEnd < offset ||
        resolvedEnd > bytes.length) {
      throw const FormatException('Invalid DNS buffer range');
    }
  }

  int get remaining => end - offset;
  bool get isDone => offset >= end;

  void _require(int count) {
    if (count < 0 || offset + count > end) {
      throw const FormatException('Truncated DNS message');
    }
  }

  int readUint8() {
    _require(1);
    return bytes[offset++];
  }

  int readUint16() {
    _require(2);
    final value = (bytes[offset] << 8) | bytes[offset + 1];
    offset += 2;
    return value;
  }

  int readUint32() {
    _require(4);
    final value = (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
    offset += 4;
    return value;
  }

  Uint8List readBytes(int count) {
    _require(count);
    final out = Uint8List.fromList(bytes.sublist(offset, offset + count));
    offset += count;
    return out;
  }

  /// Decodes a (possibly compressed) DNS name. The returned `next` offset is
  /// the position immediately after the name in the current stream (pointer
  /// jumps do not move it).
  ({String name, int next}) readName() {
    var pos = offset;
    var nextOffset = offset;
    var jumped = false;
    final labels = <String>[];
    var totalLength = 1;
    var jumps = 0;
    final visited = <int>{};

    while (true) {
      final limit = jumped ? bytes.length : end;
      if (pos >= limit) {
        throw const FormatException('Truncated DNS name');
      }
      final len = bytes[pos];
      if (len == 0) {
        if (!jumped) nextOffset = pos + 1;
        break;
      }
      if ((len & 0xc0) == 0xc0) {
        if (pos + 1 >= limit) {
          throw const FormatException('Truncated DNS compression pointer');
        }
        final pointer = ((len & 0x3f) << 8) | bytes[pos + 1];
        if (!jumped) nextOffset = pos + 2;
        if (pointer >= bytes.length) {
          throw const FormatException('DNS compression pointer out of range');
        }
        if (!visited.add(pointer)) {
          throw const FormatException('DNS compression pointer loop');
        }
        jumps++;
        if (jumps > 128) {
          throw const FormatException('Too many DNS compression pointers');
        }
        pos = pointer;
        jumped = true;
        continue;
      }
      if ((len & 0xc0) != 0) {
        throw const FormatException('Reserved DNS label type');
      }
      if (len > 63) {
        throw const FormatException('DNS label exceeds 63 bytes');
      }
      if (pos + 1 + len > limit) {
        throw const FormatException('Truncated DNS label');
      }
      totalLength += len + 1;
      if (totalLength > 255) {
        throw const FormatException('DNS name exceeds 255 bytes');
      }
      labels.add(utf8.decode(bytes.sublist(pos + 1, pos + 1 + len),
          allowMalformed: true));
      pos += 1 + len;
    }
    offset = nextOffset;
    return (name: labels.isEmpty ? '.' : labels.join('.'), next: nextOffset);
  }

  String readNameString() => readName().name;
}

void _writeUint16(BytesBuilder out, int value) {
  if (value < 0 || value > 0xffff) {
    throw ArgumentError.value(value, 'value', 'not a uint16');
  }
  out.addByte((value >> 8) & 0xff);
  out.addByte(value & 0xff);
}

void _writeUint32(BytesBuilder out, int value) {
  if (value < 0 || value > 0xffffffff) {
    throw ArgumentError.value(value, 'value', 'not a uint32');
  }
  out.addByte((value >> 24) & 0xff);
  out.addByte((value >> 16) & 0xff);
  out.addByte((value >> 8) & 0xff);
  out.addByte(value & 0xff);
}

class DnsQuestion {
  final String name;
  final int type;
  final int qclass;

  DnsQuestion(String name, {this.type = DnsRecordType.a, this.qclass = 1})
      : name = _normalizeDnsName(name);

  /// Canonical cache key (case-insensitive name, type and class).
  String get cacheKey => '${name.toLowerCase()}|${type}|$qclass';

  void encode(BytesBuilder out) {
    out.add(_encodeDnsName(name));
    _writeUint16(out, type);
    _writeUint16(out, qclass);
  }

  @override
  String toString() => 'DnsQuestion($name, ${DnsRecordType.name(type)})';
}

class DnsSvcParam {
  final int key;
  final Uint8List value;

  DnsSvcParam(this.key, List<int> value)
      : value = Uint8List.fromList(value);

  static const int keyMandatory = 0;
  static const int keyAlpn = 1;
  static const int keyNoDefaultAlpn = 2;
  static const int keyPort = 3;
  static const int keyIpv4Hint = 4;
  static const int keyEch = 5;
  static const int keyIpv6Hint = 6;

  void encode(BytesBuilder out) {
    _writeUint16(out, key);
    _writeUint16(out, value.length);
    out.add(value);
  }

  @override
  String toString() => 'DnsSvcParam(key=$key, len=${value.length})';
}

/// Parsed SVCB/HTTPS record RDATA (RFC 9460).
class DnsHttpsRecord {
  final int priority;
  final String target;
  final List<DnsSvcParam> params;

  DnsHttpsRecord({
    this.priority = 1,
    String target = '.',
    List<DnsSvcParam> params = const [],
  })  : target = _normalizeDnsName(target),
        params = List<DnsSvcParam>.unmodifiable(params);

  static DnsHttpsRecord parse(List<int> bytes) {
    final raw = Uint8List.fromList(bytes);
    final reader = _WireReader(raw);
    final priority = reader.readUint16();
    final target = reader.readNameString();
    final params = <DnsSvcParam>[];
    while (!reader.isDone) {
      final key = reader.readUint16();
      final len = reader.readUint16();
      final value = reader.readBytes(len);
      params.add(DnsSvcParam(key, value));
    }
    return DnsHttpsRecord(
      priority: priority,
      target: target,
      params: params,
    );
  }

  factory DnsHttpsRecord._fromReader(_WireReader reader) {
    final priority = reader.readUint16();
    final target = reader.readNameString();
    final params = <DnsSvcParam>[];
    while (!reader.isDone) {
      final key = reader.readUint16();
      final len = reader.readUint16();
      final value = reader.readBytes(len);
      params.add(DnsSvcParam(key, value));
    }
    return DnsHttpsRecord(
      priority: priority,
      target: target,
      params: params,
    );
  }

  Uint8List encode() {
    final out = BytesBuilder(copy: false);
    _writeUint16(out, priority);
    out.add(_encodeDnsName(target));
    for (final param in params) {
      param.encode(out);
    }
    return out.takeBytes();
  }

  DnsSvcParam? param(int key) {
    for (final p in params) {
      if (p.key == key) return p;
    }
    return null;
  }

  List<String>? get alpn {
    final p = param(DnsSvcParam.keyAlpn);
    if (p == null) return null;
    final value = p.value;
    final out = <String>[];
    var offset = 0;
    while (offset < value.length) {
      final len = value[offset++];
      if (len == 0 || offset + len > value.length) return null;
      out.add(utf8.decode(value.sublist(offset, offset + len),
          allowMalformed: true));
      offset += len;
    }
    return out;
  }

  bool get noDefaultAlpn =>
      param(DnsSvcParam.keyNoDefaultAlpn) != null;

  int? get port {
    final p = param(DnsSvcParam.keyPort);
    if (p == null || p.value.length != 2) return null;
    return (p.value[0] << 8) | p.value[1];
  }

  List<InternetAddress> get ipv4Hints {
    final p = param(DnsSvcParam.keyIpv4Hint);
    if (p == null || p.value.length % 4 != 0) return const [];
    final out = <InternetAddress>[];
    for (var i = 0; i + 4 <= p.value.length; i += 4) {
      out.add(InternetAddress.fromRawAddress(
        p.value.sublist(i, i + 4),
        type: InternetAddressType.IPv4,
      ));
    }
    return out;
  }

  List<InternetAddress> get ipv6Hints {
    final p = param(DnsSvcParam.keyIpv6Hint);
    if (p == null || p.value.length % 16 != 0) return const [];
    final out = <InternetAddress>[];
    for (var i = 0; i + 16 <= p.value.length; i += 16) {
      out.add(InternetAddress.fromRawAddress(
        p.value.sublist(i, i + 16),
        type: InternetAddressType.IPv6,
      ));
    }
    return out;
  }

  Uint8List? get ech => param(DnsSvcParam.keyEch)?.value;

  @override
  String toString() =>
      'DnsHttpsRecord(priority=$priority, target=$target, params=${params.length})';
}

class DnsRecord {
  final String name;
  final int type;
  final int rclass;
  final int ttl;

  /// Raw RDATA as received (used for unknown types).
  final Uint8List rawData;

  /// Decoded CNAME/NS/PTR target name.
  final String? domainName;

  /// Decoded A/AAAA address.
  final InternetAddress? address;

  /// Decoded TXT character strings.
  final List<String>? textChunks;

  /// Decoded SVCB/HTTPS RDATA.
  final DnsHttpsRecord? https;

  DnsRecord._({
    required String name,
    required this.type,
    this.rclass = 1,
    this.ttl = 0,
    List<int> rawData = const [],
    this.domainName,
    this.address,
    List<String>? textChunks,
    this.https,
  })  : name = _normalizeDnsName(name),
        rawData = Uint8List.fromList(rawData),
        textChunks =
            textChunks == null ? null : List<String>.unmodifiable(textChunks);

  factory DnsRecord.a(String name, String address, {int ttl = 300}) {
    final ip = InternetAddress.tryParse(address);
    if (ip == null || ip.type != InternetAddressType.IPv4) {
      throw ArgumentError.value(address, 'address', 'not an IPv4 address');
    }
    return DnsRecord._(
      name: name,
      type: DnsRecordType.a,
      ttl: ttl,
      address: ip,
    );
  }

  factory DnsRecord.aaaa(String name, String address, {int ttl = 300}) {
    final ip = InternetAddress.tryParse(address);
    if (ip == null || ip.type != InternetAddressType.IPv6) {
      throw ArgumentError.value(address, 'address', 'not an IPv6 address');
    }
    return DnsRecord._(
      name: name,
      type: DnsRecordType.aaaa,
      ttl: ttl,
      address: ip,
    );
  }

  factory DnsRecord.cname(String name, String target, {int ttl = 300}) =>
      DnsRecord._(
        name: name,
        type: DnsRecordType.cname,
        ttl: ttl,
        domainName: target,
      );

  factory DnsRecord.ns(String name, String target, {int ttl = 300}) =>
      DnsRecord._(
        name: name,
        type: DnsRecordType.ns,
        ttl: ttl,
        domainName: target,
      );

  factory DnsRecord.ptr(String name, String target, {int ttl = 300}) =>
      DnsRecord._(
        name: name,
        type: DnsRecordType.ptr,
        ttl: ttl,
        domainName: target,
      );

  factory DnsRecord.txt(
    String name,
    List<String> values, {
    int ttl = 300,
  }) {
    for (final value in values) {
      if (utf8.encode(value).length > 255) {
        throw ArgumentError.value(
            value, 'values', 'TXT character-string exceeds 255 bytes');
      }
    }
    return DnsRecord._(
      name: name,
      type: DnsRecordType.txt,
      ttl: ttl,
      textChunks: values,
    );
  }

  factory DnsRecord.https(
    String name,
    DnsHttpsRecord record, {
    int ttl = 300,
  }) =>
      DnsRecord._(
        name: name,
        type: DnsRecordType.https,
        ttl: ttl,
        https: record,
      );

  factory DnsRecord.svcb(
    String name,
    DnsHttpsRecord record, {
    int ttl = 300,
  }) =>
      DnsRecord._(
        name: name,
        type: DnsRecordType.svcb,
        ttl: ttl,
        https: record,
      );

  factory DnsRecord.raw(
    String name,
    int type,
    List<int> rdata, {
    int rclass = 1,
    int ttl = 0,
  }) =>
      DnsRecord._(
        name: name,
        type: type,
        rclass: rclass,
        ttl: ttl,
        rawData: rdata,
      );

  Uint8List _encodeRdata() {
    switch (type) {
      case DnsRecordType.a:
        if (address != null && address!.type == InternetAddressType.IPv4) {
          return Uint8List.fromList(address!.rawAddress);
        }
        break;
      case DnsRecordType.aaaa:
        if (address != null && address!.type == InternetAddressType.IPv6) {
          return Uint8List.fromList(address!.rawAddress);
        }
        break;
      case DnsRecordType.cname:
      case DnsRecordType.ns:
      case DnsRecordType.ptr:
        if (domainName != null) {
          return Uint8List.fromList(_encodeDnsName(domainName!));
        }
        break;
      case DnsRecordType.txt:
        if (textChunks != null) {
          final out = BytesBuilder(copy: false);
          for (final chunk in textChunks!) {
            final encoded = utf8.encode(chunk);
            if (encoded.length > 255) {
              throw FormatException('TXT character-string exceeds 255 bytes');
            }
            out.addByte(encoded.length);
            out.add(encoded);
          }
          return out.takeBytes();
        }
        break;
      case DnsRecordType.https:
      case DnsRecordType.svcb:
        if (https != null) return https!.encode();
        break;
    }
    return Uint8List.fromList(rawData);
  }

  void encode(BytesBuilder out) {
    out.add(_encodeDnsName(name));
    _writeUint16(out, type);
    _writeUint16(out, rclass);
    _writeUint32(out, ttl);
    final rdata = _encodeRdata();
    if (rdata.length > 0xffff) {
      throw FormatException('Record RDATA exceeds 65535 bytes');
    }
    _writeUint16(out, rdata.length);
    out.add(rdata);
  }

  static DnsRecord _parse(
    _WireReader messageReader,
    String name,
    int type,
    int rclass,
    int ttl,
    int rdlength,
  ) {
    final start = messageReader.offset;
    final end = start + rdlength;
    final raw = messageReader.readBytes(rdlength);
    final rdataReader = _WireReader(messageReader.bytes, offset: start, end: end);
    String? domainName;
    InternetAddress? address;
    List<String>? textChunks;
    DnsHttpsRecord? https;
    if (type == DnsRecordType.a) {
      if (rdlength != 4) {
        throw const FormatException('Invalid A record length');
      }
      address = InternetAddress.fromRawAddress(
        raw,
        type: InternetAddressType.IPv4,
      );
    } else if (type == DnsRecordType.aaaa) {
      if (rdlength != 16) {
        throw const FormatException('Invalid AAAA record length');
      }
      address = InternetAddress.fromRawAddress(
        raw,
        type: InternetAddressType.IPv6,
      );
    } else if (type == DnsRecordType.cname ||
        type == DnsRecordType.ns ||
        type == DnsRecordType.ptr) {
      domainName = rdataReader.readNameString();
      if (!rdataReader.isDone) {
        throw const FormatException('Trailing bytes in name RDATA');
      }
    } else if (type == DnsRecordType.txt) {
      final chunks = <String>[];
      while (!rdataReader.isDone) {
        final len = rdataReader.readUint8();
        final bytes = rdataReader.readBytes(len);
        chunks.add(utf8.decode(bytes, allowMalformed: true));
      }
      textChunks = chunks;
    } else if (type == DnsRecordType.https ||
        type == DnsRecordType.svcb) {
      https = DnsHttpsRecord._fromReader(rdataReader);
    }
    return DnsRecord._(
      name: name,
      type: type,
      rclass: rclass,
      ttl: ttl,
      rawData: raw,
      domainName: domainName,
      address: address,
      textChunks: textChunks,
      https: https,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'type': DnsRecordType.name(type),
        'class': rclass,
        'ttl': ttl,
        if (address != null) 'address': address!.address,
        if (domainName != null) 'target': domainName,
        if (textChunks != null) 'text': textChunks,
      };

  @override
  String toString() => 'DnsRecord($name ${DnsRecordType.name(type)} '
      '${address?.address ?? domainName ?? textChunks ?? rawData.length} '
      'ttl=$ttl)';
}

class DnsMessage {
  final int id;
  final bool isResponse;
  final int opcode;
  final bool authoritative;
  final bool truncated;
  final bool recursionDesired;
  final bool recursionAvailable;
  final bool authenticatedData;
  final bool checkingDisabled;
  final int rcode;
  final List<DnsQuestion> questions;
  final List<DnsRecord> answers;
  final List<DnsRecord> authorities;
  final List<DnsRecord> additionals;

  DnsMessage({
    this.id = 0,
    this.isResponse = false,
    this.opcode = 0,
    this.authoritative = false,
    this.truncated = false,
    this.recursionDesired = true,
    this.recursionAvailable = false,
    this.authenticatedData = false,
    this.checkingDisabled = false,
    this.rcode = 0,
    List<DnsQuestion> questions = const [],
    List<DnsRecord> answers = const [],
    List<DnsRecord> authorities = const [],
    List<DnsRecord> additionals = const [],
  })  : questions = List<DnsQuestion>.unmodifiable(questions),
        answers = List<DnsRecord>.unmodifiable(answers),
        authorities = List<DnsRecord>.unmodifiable(authorities),
        additionals = List<DnsRecord>.unmodifiable(additionals);

  /// Builds a recursive query for [name].
  factory DnsMessage.query(
    String name, {
    int type = DnsRecordType.a,
    int qclass = DnsClass.internet,
    int id = 0,
    bool recursionDesired = true,
    int? ednsUdpSize,
  }) {
    return DnsMessage(
      id: id & 0xffff,
      recursionDesired: recursionDesired,
      questions: [DnsQuestion(name, type: type, qclass: qclass)],
      additionals: ednsUdpSize == null
          ? const []
          : [
              DnsRecord.raw(
                '.',
                DnsRecordType.opt,
                const [],
                rclass: ednsUdpSize,
                ttl: 0,
              ),
            ],
    );
  }

  /// Builds a response echoing [query]'s id/questions.
  factory DnsMessage.response(
    DnsMessage query, {
    List<DnsRecord> answers = const [],
    List<DnsRecord> authorities = const [],
    List<DnsRecord> additionals = const [],
    int rcode = DnsResponseCode.noError,
    bool authoritative = false,
    bool recursionAvailable = true,
    bool truncated = false,
  }) {
    return DnsMessage(
      id: query.id,
      isResponse: true,
      opcode: query.opcode,
      authoritative: authoritative,
      truncated: truncated,
      recursionDesired: query.recursionDesired,
      recursionAvailable: recursionAvailable,
      rcode: rcode,
      questions: query.questions,
      answers: answers,
      authorities: authorities,
      additionals: additionals,
    );
  }

  List<DnsRecord> recordsOfType(int type) =>
      answers.where((r) => r.type == type).toList(growable: false);

  /// Minimum TTL among answer records, or null when there are no answers.
  int? get minAnswerTtl {
    if (answers.isEmpty) return null;
    var min = answers.first.ttl;
    for (final record in answers.skip(1)) {
      if (record.ttl < min) min = record.ttl;
    }
    return min < 0 ? 0 : min;
  }

  Uint8List encode() {
    if (questions.length > 0xffff ||
        answers.length > 0xffff ||
        authorities.length > 0xffff ||
        additionals.length > 0xffff) {
      throw const FormatException('Too many DNS sections entries');
    }
    final out = BytesBuilder(copy: false);
    _writeUint16(out, id & 0xffff);
    var flags = 0;
    if (isResponse) flags |= 0x8000;
    flags |= (opcode & 0x0f) << 11;
    if (authoritative) flags |= 0x0400;
    if (truncated) flags |= 0x0200;
    if (recursionDesired) flags |= 0x0100;
    if (recursionAvailable) flags |= 0x0080;
    if (authenticatedData) flags |= 0x0020;
    if (checkingDisabled) flags |= 0x0010;
    flags |= rcode & 0x0f;
    _writeUint16(out, flags);
    _writeUint16(out, questions.length);
    _writeUint16(out, answers.length);
    _writeUint16(out, authorities.length);
    _writeUint16(out, additionals.length);
    for (final q in questions) {
      q.encode(out);
    }
    for (final r in answers) {
      r.encode(out);
    }
    for (final r in authorities) {
      r.encode(out);
    }
    for (final r in additionals) {
      r.encode(out);
    }
    final bytes = out.takeBytes();
    if (bytes.length > 0xffff) {
      throw const FormatException('DNS message exceeds 65535 bytes');
    }
    return bytes;
  }

  static DnsMessage decode(List<int> input) {
    if (input.length < 12) {
      throw const FormatException('DNS message shorter than 12-byte header');
    }
    if (input.length > 0xffff) {
      throw const FormatException('DNS message exceeds 65535 bytes');
    }
    final bytes = input is Uint8List ? input : Uint8List.fromList(input);
    final reader = _WireReader(bytes);
    final id = reader.readUint16();
    final flags = reader.readUint16();
    final qd = reader.readUint16();
    final an = reader.readUint16();
    final ns = reader.readUint16();
    final ar = reader.readUint16();
    if (qd + an + ns + ar > reader.remaining) {
      throw const FormatException('DNS header counts exceed message length');
    }
    final questions = <DnsQuestion>[];
    for (var i = 0; i < qd; i++) {
      final name = reader.readNameString();
      final type = reader.readUint16();
      final qclass = reader.readUint16();
      questions.add(DnsQuestion(name, type: type, qclass: qclass));
    }
    List<DnsRecord> readRecords(int count) {
      final out = <DnsRecord>[];
      for (var i = 0; i < count; i++) {
        final name = reader.readNameString();
        final type = reader.readUint16();
        final rclass = reader.readUint16();
        final ttl = reader.readUint32();
        final rdlength = reader.readUint16();
        out.add(DnsRecord._parse(
          reader,
          name,
          type,
          rclass,
          ttl,
          rdlength,
        ));
      }
      return out;
    }

    final answers = readRecords(an);
    final authorities = readRecords(ns);
    final additionals = readRecords(ar);
    if (!reader.isDone) {
      throw const FormatException('Trailing bytes after DNS message');
    }
    return DnsMessage(
      id: id,
      isResponse: (flags & 0x8000) != 0,
      opcode: (flags >> 11) & 0x0f,
      authoritative: (flags & 0x0400) != 0,
      truncated: (flags & 0x0200) != 0,
      recursionDesired: (flags & 0x0100) != 0,
      recursionAvailable: (flags & 0x0080) != 0,
      authenticatedData: (flags & 0x0020) != 0,
      checkingDisabled: (flags & 0x0010) != 0,
      rcode: flags & 0x0f,
      questions: questions,
      answers: answers,
      authorities: authorities,
      additionals: additionals,
    );
  }

  @override
  String toString() =>
      'DnsMessage(id=$id, response=$isResponse, rcode=${DnsResponseCode.name(rcode)}, '
      'q=${questions.length}, a=${answers.length})';
}

// ---------------------------------------------------------------------------
// TTL cache and resolver abstraction
// ---------------------------------------------------------------------------

/// TTL-aware DNS response cache with bounded size (LRU eviction), keyed by
/// question name/type/class. Clock is injectable for tests.
class DnsCache {
  final int maxEntries;
  final Duration maxTtl;
  final Duration minTtl;
  final DateTime Function() _now;
  final LinkedHashMap<String, _DnsCacheEntry> _entries =
      LinkedHashMap<String, _DnsCacheEntry>();

  DnsCache({
    this.maxEntries = 256,
    this.maxTtl = const Duration(hours: 1),
    this.minTtl = Duration.zero,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now {
    if (maxEntries <= 0) {
      throw ArgumentError.value(maxEntries, 'maxEntries', 'must be > 0');
    }
  }

  int get length => _entries.length;

  void clear() => _entries.clear();

  DnsMessage? get(String key) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (!_now().toUtc().isBefore(entry.expiresAt)) {
      _entries.remove(key);
      return null;
    }
    // LRU touch.
    _entries.remove(key);
    _entries[key] = entry;
    return entry.message;
  }

  DnsMessage? getForQuestion(DnsQuestion question) => get(question.cacheKey);

  void put(String key, DnsMessage message, {Duration? ttl}) {
    if (message.rcode != DnsResponseCode.noError) return;
    if (message.answers.isEmpty) return;
    var effective = ttl;
    if (effective == null) {
      final seconds = message.minAnswerTtl;
      if (seconds == null) return;
      effective = Duration(seconds: seconds);
    }
    if (effective < minTtl) effective = minTtl;
    if (effective > maxTtl) effective = maxTtl;
    if (effective <= Duration.zero) return;
    final expiresAt = _now().toUtc().add(effective);
    _entries.remove(key);
    _entries[key] = _DnsCacheEntry(message, expiresAt);
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void putForQuestion(DnsQuestion question, DnsMessage message,
      {Duration? ttl}) {
    put(question.cacheKey, message, ttl: ttl);
  }

  /// Convenience: answer records converted to addresses (A/AAAA).
  static List<InternetAddress> addressesFromMessage(DnsMessage message) {
    final out = <InternetAddress>[];
    for (final record in message.answers) {
      if ((record.type == DnsRecordType.a ||
              record.type == DnsRecordType.aaaa) &&
          record.address != null) {
        out.add(record.address!);
      }
    }
    return out;
  }
}

class _DnsCacheEntry {
  final DnsMessage message;
  final DateTime expiresAt;

  _DnsCacheEntry(this.message, this.expiresAt);
}

/// Minimal resolver interface shared by DoH/DoT and system resolution.
abstract class DnsResolver {
  Future<List<InternetAddress>> lookup(String host);

  void close() {}
}

/// System resolver using [InternetAddress.lookup].
class SystemDnsResolver implements DnsResolver {
  const SystemDnsResolver();

  @override
  Future<List<InternetAddress>> lookup(String host) =>
      InternetAddress.lookup(host);

  @override
  void close() {}
}

/// Random uint16 for DNS message ids.
int randomDnsId([math.Random? random]) {
  final rng = random ?? math.Random.secure();
  return rng.nextInt(0x10000);
}

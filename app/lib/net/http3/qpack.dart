// Pure-Dart QPACK (RFC 9204) encoder/decoder for HTTP/3.
//
// Implemented:
//  - full static table (RFC 9204 Appendix A, indices 0..99)
//  - prefixed integer coding (4/5/6/7/8-bit prefixes, multi-byte)
//  - field section prefix (Required Insert Count / Delta Base) for the
//    static-table-only case (Required Insert Count = 0, Base = 0)
//  - indexed field line, literal field line with static name reference,
//    literal field line with literal name (with/without Huffman via the
//    RFC 7541 Appendix B table shared with HPACK)
//  - encoder that chooses exact static matches, static name references and
//    never-index literals for sensitive headers
//  - decoder that is strict about truncated input, invalid static indices,
//    dynamic-table references when dynamic table support is disabled, output
//    limits and Huffman errors
//
// Dynamic table insertion/eviction and post-base indices are intentionally
// not implemented: the encoder always advertises QPACK_MAX_TABLE_CAPACITY=0
// and the decoder rejects dynamic references with a clear [QpackException].
// This is a valid QPACK configuration (RFC 9204 Section 3.2.3 permits a
// maximum capacity of zero).

import 'dart:convert';
import 'dart:typed_data';

import '../hpack.dart' show HpackHuffman, HpackException;
import 'quic_packet.dart' show QuicByteReader, QuicByteWriter, QuicException;

/// QPACK compression error (maps to H3_QPACK_DECOMPRESSION_FAILED).
class QpackException implements Exception {
  final String message;
  final int? http3ErrorCode;
  const QpackException(this.message, {this.http3ErrorCode});

  @override
  String toString() => 'QpackException: $message';
}

/// One HTTP header field.
class Http3Header {
  final String name;
  final String value;
  const Http3Header(this.name, this.value);

  @override
  String toString() => '$name: $value';

  @override
  bool operator ==(Object other) =>
      other is Http3Header && other.name == name && other.value == value;

  @override
  int get hashCode => Object.hash(name, value);
}

/// RFC 9204 Appendix A static table (0-based indices 0..99).
class QpackStaticTable {
  const QpackStaticTable._();

  static const List<Http3Header> entries = <Http3Header>[
    Http3Header(':authority', ''),
    Http3Header(':path', '/'),
    Http3Header('age', '0'),
    Http3Header('content-disposition', ''),
    Http3Header('content-length', '0'),
    Http3Header('cookie', ''),
    Http3Header('date', ''),
    Http3Header('etag', ''),
    Http3Header('if-modified-since', ''),
    Http3Header('if-none-match', ''),
    Http3Header('last-modified', ''),
    Http3Header('link', ''),
    Http3Header('location', ''),
    Http3Header('referer', ''),
    Http3Header('set-cookie', ''),
    Http3Header(':method', 'CONNECT'),
    Http3Header(':method', 'DELETE'),
    Http3Header(':method', 'GET'),
    Http3Header(':method', 'HEAD'),
    Http3Header(':method', 'OPTIONS'),
    Http3Header(':method', 'POST'),
    Http3Header(':method', 'PUT'),
    Http3Header(':scheme', 'http'),
    Http3Header(':scheme', 'https'),
    Http3Header(':status', '103'),
    Http3Header(':status', '200'),
    Http3Header(':status', '304'),
    Http3Header(':status', '404'),
    Http3Header(':status', '503'),
    Http3Header('accept', '*/*'),
    Http3Header('accept', 'application/dns-message'),
    Http3Header('accept-encoding', 'gzip, deflate, br'),
    Http3Header('accept-ranges', 'bytes'),
    Http3Header('access-control-allow-headers', 'cache-control'),
    Http3Header('access-control-allow-headers', 'content-type'),
    Http3Header('access-control-allow-origin', '*'),
    Http3Header('cache-control', 'max-age=0'),
    Http3Header('cache-control', 'max-age=max-age, must-revalidate'),
    Http3Header('cache-control', 'max-age=604800'),
    Http3Header('cache-control', 'max-age=2592000'),
    Http3Header('cache-control', 'max-age=31536000'),
    Http3Header('cache-control', 'no-cache'),
    Http3Header('cache-control', 'no-store'),
    Http3Header('cache-control', 'public, max-age=31536000'),
    Http3Header('content-encoding', 'br'),
    Http3Header('content-encoding', 'gzip'),
    Http3Header('content-type', 'application/dns-message'),
    Http3Header('content-type', 'application/javascript'),
    Http3Header('content-type', 'application/json'),
    Http3Header('content-type', 'application/x-www-form-urlencoded'),
    Http3Header('content-type', 'image/gif'),
    Http3Header('content-type', 'image/jpeg'),
    Http3Header('content-type', 'image/png'),
    Http3Header('content-type', 'text/css'),
    Http3Header('content-type', 'text/html; charset=utf-8'),
    Http3Header('content-type', 'text/plain'),
    Http3Header('content-type', 'text/plain;charset=utf-8'),
    Http3Header('range', 'bytes=0-'),
    Http3Header('strict-transport-security', 'max-age=31536000'),
    Http3Header(
        'strict-transport-security', 'max-age=31536000; includesubdomains'),
    Http3Header('strict-transport-security',
        'max-age=31536000; includesubdomains; preload'),
    Http3Header('vary', 'accept-encoding'),
    Http3Header('vary', 'origin'),
    Http3Header('x-content-type-options', 'nosniff'),
    Http3Header('x-xss-protection', '1; mode=block'),
    Http3Header(':status', '100'),
    Http3Header(':status', '204'),
    Http3Header(':status', '206'),
    Http3Header(':status', '302'),
    Http3Header(':status', '400'),
    Http3Header(':status', '403'),
    Http3Header(':status', '421'),
    Http3Header(':status', '425'),
    Http3Header(':status', '500'),
    Http3Header('accept-language', ''),
    Http3Header('access-control-allow-credentials', 'FALSE'),
    Http3Header('access-control-allow-credentials', 'TRUE'),
    Http3Header('access-control-allow-headers', '*'),
    Http3Header('access-control-allow-methods', 'get'),
    Http3Header('access-control-allow-methods', 'get, post, options'),
    Http3Header('access-control-allow-methods', 'options'),
    Http3Header('access-control-expose-headers', 'content-length'),
    Http3Header('access-control-request-headers', 'content-type'),
    Http3Header('access-control-request-method', 'get'),
    Http3Header('access-control-request-method', 'post'),
    Http3Header('alt-svc', 'clear'),
    Http3Header('authorization', ''),
    Http3Header('content-security-policy', "script-src 'self'"),
    Http3Header('early-data', '1'),
    Http3Header('expect-ct', ''),
    Http3Header('forwarded', ''),
    Http3Header('if-range', ''),
    Http3Header('origin', ''),
    Http3Header('purpose', 'prefetch'),
    Http3Header('server', ''),
    Http3Header('timing-allow-origin', '*'),
    Http3Header('upgrade-insecure-requests', '1'),
    Http3Header('user-agent', ''),
    Http3Header('x-frame-options', 'deny'),
    Http3Header('x-frame-options', 'sameorigin'),
  ];

  static int get length => entries.length;

  static Http3Header at(int index) {
    if (index < 0 || index >= entries.length) {
      throw QpackException('Invalid static table index $index');
    }
    return entries[index];
  }

  static int? findExact(String name, String value) {
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (e.name == name && e.value == value) return i;
    }
    return null;
  }

  static int? findName(String name) {
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].name == name) return i;
    }
    return null;
  }
}

/// QPACK prefixed integer coding (RFC 9204 Section 4.1.1, same algorithm as
/// HPACK Section 5.1).
class QpackInteger {
  const QpackInteger._();

  static Uint8List encode(int value, int prefixBits, {int highBits = 0}) {
    if (value < 0) {
      throw ArgumentError.value(value, 'value', 'must be non-negative');
    }
    if (prefixBits < 1 || prefixBits > 8) {
      throw RangeError.range(prefixBits, 1, 8, 'prefixBits');
    }
    final max = (1 << prefixBits) - 1;
    final out = <int>[];
    final base = highBits & (0xff << prefixBits);
    if (value < max) {
      out.add((base | value) & 0xff);
      return Uint8List.fromList(out);
    }
    out.add((base | max) & 0xff);
    var v = value - max;
    while (v >= 128) {
      out.add((v & 0x7f) | 0x80);
      v >>>= 7;
    }
    out.add(v);
    return Uint8List.fromList(out);
  }

  /// Reads a prefixed integer whose first byte has already been read as
  /// [firstByte].
  static int decodeFromFirst(QuicByteReader reader, int prefixBits, int firstByte) {
    if (prefixBits < 1 || prefixBits > 8) {
      throw RangeError.range(prefixBits, 1, 8, 'prefixBits');
    }
    final max = (1 << prefixBits) - 1;
    var value = firstByte & max;
    if (value < max) return value;
    var shift = 0;
    while (true) {
      final b = reader.readUint8();
      final chunk = b & 0x7f;
      if (shift > 56) {
        throw const QpackException('QPACK integer overflow');
      }
      value += chunk << shift;
      if (value > 0x3fffffffffffffff) {
        throw const QpackException('QPACK integer exceeds 2^62-1');
      }
      if ((b & 0x80) == 0) return value;
      shift += 7;
      if (reader.isDone) {
        throw const QpackException('Truncated QPACK integer');
      }
    }
  }
}

void _writeString(
  QuicByteWriter w,
  String value, {
  required int prefixBits,
  required int highBits,
  bool huffman = false,
}) {
  final raw = utf8.encode(value);
  final data = huffman ? HpackHuffman.encode(raw) : raw;
  final first = QpackInteger.encode(
    data.length,
    prefixBits,
    highBits: highBits | (huffman ? (1 << prefixBits) : 0),
  );
  w.writeBytes(first);
  w.writeBytes(data);
}

String _readString(
  QuicByteReader r,
  int prefixBits,
  int firstByte, {
  bool huffmanFlagInFirst = true,
}) {
  final huffman = huffmanFlagInFirst ? ((firstByte & (1 << prefixBits)) != 0) : false;
  final length = QpackInteger.decodeFromFirst(r, prefixBits, firstByte);
  if (length > 16 * 1024 * 1024) {
    throw QpackException('QPACK string too long ($length bytes)');
  }
  final bytes = r.readBytes(length);
  if (huffman) {
    try {
      return utf8.decode(HpackHuffman.decode(bytes), allowMalformed: true);
    } on HpackException catch (e) {
      throw QpackException('Invalid QPACK Huffman string: ${e.message}');
    }
  }
  return utf8.decode(bytes, allowMalformed: true);
}

/// QPACK field-section encoder (static table only, dynamic table capacity 0).
class QpackEncoder {
  final bool useHuffman;
  final int maxTableCapacity;

  const QpackEncoder({this.useHuffman = false, this.maxTableCapacity = 0});

  static const Set<String> sensitiveHeaders = <String>{
    'authorization',
    'cookie',
    'set-cookie',
    'proxy-authorization',
  };

  /// Encodes a complete QPACK field section including the two-byte prefix
  /// (Required Insert Count = 0, Delta Base = 0).
  Uint8List encodeFieldSection(List<Http3Header> headers) {
    final w = QuicByteWriter();
    w.writeUint8(0x00); // Required Insert Count = 0 (no dynamic table)
    w.writeUint8(0x00); // Delta Base = 0, S = 0
    for (final header in headers) {
      _encodeFieldLine(w, header);
    }
    return w.toBytes();
  }

  void _encodeFieldLine(QuicByteWriter w, Http3Header header) {
    final name = header.name;
    final value = header.value;
    final sensitive = sensitiveHeaders.contains(name);
    if (!sensitive) {
      final exact = QpackStaticTable.findExact(name, value);
      if (exact != null) {
        // 1Txxxxxx, T=1 static, 6-bit prefix index.
        w.writeBytes(QpackInteger.encode(exact, 6, highBits: 0xc0));
        return;
      }
    }
    final nameIndex = QpackStaticTable.findName(name);
    if (nameIndex != null) {
      // 01NTxxxx, N = never-index (0x20), T = 1 static (0x10), 4-bit prefix.
      final nBit = sensitive ? 0x20 : 0x00;
      final high = 0x40 | 0x10 | nBit;
      w.writeBytes(QpackInteger.encode(nameIndex, 4, highBits: high));
      _writeString(
        w,
        value,
        prefixBits: 7,
        highBits: 0x00,
        huffman: useHuffman,
      );
      return;
    }
    // 001NHxxx, N = never-index, H = name Huffman, 3-bit prefix name length.
    final huffmanName = useHuffman;
    final nBit = sensitive ? 0x10 : 0x00;
    final high = 0x20 | nBit | (huffmanName ? 0x08 : 0x00);
    _writeString(
      w,
      name,
      prefixBits: 3,
      highBits: high,
      huffman: huffmanName,
    );
    _writeString(
      w,
      value,
      prefixBits: 7,
      highBits: 0x00,
      huffman: useHuffman,
    );
  }
}

/// QPACK field-section decoder.
///
/// Dynamic table is disabled unless [allowDynamicTable] is explicitly set,
/// and even then dynamic field lines are rejected with a clear error because
/// this implementation does not maintain a dynamic table. The HTTP/3 client
/// always advertises QPACK_MAX_TABLE_CAPACITY=0, so a conforming peer never
/// emits dynamic references.
class QpackDecoder {
  final int maxTableCapacity;
  final int maxFieldSectionSize;
  final int maxFieldCount;
  final int maxFieldListSize;

  const QpackDecoder({
    this.maxTableCapacity = 0,
    this.maxFieldSectionSize = 65536,
    this.maxFieldCount = 256,
    this.maxFieldListSize = 131072,
  });

  List<Http3Header> decodeFieldSection(Uint8List data) {
    if (data.length > maxFieldSectionSize) {
      throw QpackException(
          'QPACK field section exceeds limit (${data.length} > $maxFieldSectionSize)');
    }
    try {
      return _decodeFieldSection(data);
    } on QpackException {
      rethrow;
    } on QuicException catch (e) {
      throw QpackException('Truncated QPACK field section: ${e.message}');
    }
  }

  List<Http3Header> _decodeFieldSection(Uint8List data) {
    final r = QuicByteReader(data);
    final requiredInsertCount =
        QpackInteger.decodeFromFirst(r, 8, r.readUint8());
    final deltaBaseFirst = r.readUint8();
    final sign = (deltaBaseFirst & 0x80) != 0;
    final deltaBaseValue =
        QpackInteger.decodeFromFirst(r, 7, deltaBaseFirst & 0x7f);
    if (requiredInsertCount != 0) {
      if (maxTableCapacity == 0) {
        throw const QpackException(
            'QPACK dynamic table reference but maximum table capacity is 0');
      }
      throw const QpackException(
          'QPACK dynamic table is not implemented by this decoder');
    }
    if (deltaBaseFirst != 0x00) {
      // With Required Insert Count 0, Base must be 0 (S=0, delta=0);
      // RFC 9204 Section 4.5.1.2 allows Delta Base to be 0; a non-zero
      // value cannot reference a valid Base without dynamic inserts.
      if (sign || deltaBaseValue != 0) {
        throw const QpackException(
            'QPACK Delta Base must be 0 when Required Insert Count is 0');
      }
    }

    final headers = <Http3Header>[];
    var listSize = 0;
    while (!r.isDone) {
      if (headers.length >= maxFieldCount) {
        throw QpackException('QPACK field count exceeds $maxFieldCount');
      }
      final first = r.readUint8();
      if ((first & 0x80) != 0) {
        // Indexed Field Line: 1Txxxxxx
        final isStatic = (first & 0x40) != 0;
        final index = QpackInteger.decodeFromFirst(r, 6, first);
        if (!isStatic) {
          throw QpackException(
              'QPACK dynamic table reference (index $index) is not supported');
        }
        if (index >= QpackStaticTable.length) {
          throw QpackException('Invalid QPACK static index $index');
        }
        headers.add(QpackStaticTable.at(index));
      } else if ((first & 0x40) != 0) {
        // Literal Field Line With Name Reference: 01NTxxxx
        final isStatic = (first & 0x10) != 0;
        final index = QpackInteger.decodeFromFirst(r, 4, first);
        if (!isStatic) {
          throw QpackException(
              'QPACK dynamic name reference (index $index) is not supported');
        }
        if (index >= QpackStaticTable.length) {
          throw QpackException('Invalid QPACK static name index $index');
        }
        final name = QpackStaticTable.at(index).name;
        if (r.isDone) {
          throw const QpackException('Truncated QPACK literal value');
        }
        final firstValueByte = r.readUint8();
        final value = _readString(r, 7, firstValueByte);
        headers.add(Http3Header(name, value));
      } else if ((first & 0x20) != 0) {
        // Literal Field Line With Literal Name: 001NHxxx
        final huffmanName = (first & 0x08) != 0;
        final nameLength = QpackInteger.decodeFromFirst(r, 3, first & 0x07);
        if (nameLength > 16 * 1024 * 1024) {
          throw const QpackException('QPACK name too long');
        }
        final nameBytes = r.readBytes(nameLength);
        final String name;
        if (huffmanName) {
          try {
            name = utf8.decode(HpackHuffman.decode(nameBytes), allowMalformed: true);
          } on HpackException catch (e) {
            throw QpackException('Invalid QPACK Huffman name: ${e.message}');
          }
        } else {
          name = utf8.decode(nameBytes, allowMalformed: true);
        }
        if (r.isDone) {
          throw const QpackException('Truncated QPACK literal value');
        }
        final firstValueByte = r.readUint8();
        final value = _readString(r, 7, firstValueByte);
        headers.add(Http3Header(name, value));
      } else if ((first & 0x10) != 0) {
        // Indexed Field Line With Post-Base Index: 0001xxxx
        throw const QpackException(
            'QPACK post-base dynamic index is not supported');
      } else {
        // Literal Field Line With Post-Base Name Reference: 0000Nxxx
        throw const QpackException(
            'QPACK post-base dynamic name reference is not supported');
      }
      final last = headers.last;
      listSize += last.name.length + last.value.length + 32;
      if (listSize > maxFieldListSize) {
        throw QpackException('QPACK field list exceeds $maxFieldListSize bytes');
      }
    }
    return headers;
  }
}

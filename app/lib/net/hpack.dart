// Pure-Dart HPACK (RFC 7541) encoder/decoder for the HTTP/2 client.
//
// Implements:
//  - the static table (RFC 7541 Appendix A)
//  - dynamic table with size accounting and eviction (Section 4)
//  - integer prefix coding (Section 5.1)
//  - string literals with/without Huffman coding (Section 5.2)
//  - indexed, literal with incremental indexing, literal without indexing,
//    never-indexed, and dynamic table size update representations
//  - the full RFC 7541 Appendix B Huffman code table for encode + decode
//
// The decoder is intentionally strict about malformed input (truncated
// integers/strings, Huffman EOS symbols or invalid padding, dynamic table
// size updates beyond the negotiated limit, size updates after a header
// field, and header list size limits). Errors are reported as
// [HpackException] and translated to HTTP/2 COMPRESSION_ERROR by the client.

import 'dart:convert';
import 'dart:typed_data';

/// Compression error raised while encoding/decoding HPACK header blocks.
class HpackException implements Exception {
  final String message;

  const HpackException(this.message);

  @override
  String toString() => 'HpackException: $message';
}

/// A single decoded/encoded header field (name/value strings).
class HpackHeader {
  final String name;
  final String value;

  const HpackHeader(this.name, this.value);

  @override
  String toString() => '$name: $value';
}

/// RFC 7541 Appendix A static table (1-based indices 1..61).
class HpackStaticTable {
  const HpackStaticTable._();

  static const List<HpackHeader> entries = <HpackHeader>[
    HpackHeader(':authority', ''),
    HpackHeader(':method', 'GET'),
    HpackHeader(':method', 'POST'),
    HpackHeader(':path', '/'),
    HpackHeader(':path', '/index.html'),
    HpackHeader(':scheme', 'http'),
    HpackHeader(':scheme', 'https'),
    HpackHeader(':status', '200'),
    HpackHeader(':status', '204'),
    HpackHeader(':status', '206'),
    HpackHeader(':status', '304'),
    HpackHeader(':status', '400'),
    HpackHeader(':status', '404'),
    HpackHeader(':status', '500'),
    HpackHeader('accept-charset', ''),
    HpackHeader('accept-encoding', 'gzip, deflate'),
    HpackHeader('accept-language', ''),
    HpackHeader('accept-ranges', ''),
    HpackHeader('accept', ''),
    HpackHeader('access-control-allow-origin', ''),
    HpackHeader('age', ''),
    HpackHeader('allow', ''),
    HpackHeader('authorization', ''),
    HpackHeader('cache-control', ''),
    HpackHeader('content-disposition', ''),
    HpackHeader('content-encoding', ''),
    HpackHeader('content-language', ''),
    HpackHeader('content-length', ''),
    HpackHeader('content-location', ''),
    HpackHeader('content-range', ''),
    HpackHeader('content-type', ''),
    HpackHeader('cookie', ''),
    HpackHeader('date', ''),
    HpackHeader('etag', ''),
    HpackHeader('expect', ''),
    HpackHeader('expires', ''),
    HpackHeader('from', ''),
    HpackHeader('host', ''),
    HpackHeader('if-match', ''),
    HpackHeader('if-modified-since', ''),
    HpackHeader('if-none-match', ''),
    HpackHeader('if-range', ''),
    HpackHeader('if-unmodified-since', ''),
    HpackHeader('last-modified', ''),
    HpackHeader('link', ''),
    HpackHeader('location', ''),
    HpackHeader('max-forwards', ''),
    HpackHeader('proxy-authenticate', ''),
    HpackHeader('proxy-authorization', ''),
    HpackHeader('range', ''),
    HpackHeader('referer', ''),
    HpackHeader('refresh', ''),
    HpackHeader('retry-after', ''),
    HpackHeader('server', ''),
    HpackHeader('set-cookie', ''),
    HpackHeader('strict-transport-security', ''),
    HpackHeader('transfer-encoding', ''),
    HpackHeader('user-agent', ''),
    HpackHeader('vary', ''),
    HpackHeader('via', ''),
    HpackHeader('www-authenticate', ''),
  ];

  static int get length => entries.length;

  /// Returns the static entry for the 1-based [index], or `null`.
  static HpackHeader? entryAt(int index) {
    if (index < 1 || index > entries.length) return null;
    return entries[index - 1];
  }

  /// First static index with [name], or `null`.
  static int? indexOfName(String name) {
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].name == name) return i + 1;
    }
    return null;
  }

  /// First exact static index for [name]/[value], or `null`.
  static int? indexOf(String name, String value) {
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (e.name == name && e.value == value) return i + 1;
    }
    return null;
  }
}

int _entrySize(HpackHeader header) =>
    utf8.encode(header.name).length + utf8.encode(header.value).length + 32;

/// HPACK dynamic table with FIFO insertion (newest at the front) and
/// byte-size accounting per RFC 7541 Section 4.1.
class HpackDynamicTable {
  final List<HpackHeader> _entries = <HpackHeader>[];
  int _size = 0;
  int _maxSize;

  HpackDynamicTable({int maxSize = 4096}) : _maxSize = maxSize < 0 ? 0 : maxSize;

  int get size => _size;
  int get maxSize => _maxSize;
  int get length => _entries.length;
  bool get isEmpty => _entries.isEmpty;

  List<HpackHeader> get entries =>
      List<HpackHeader>.unmodifiable(_entries);

  /// Dynamic entry at 0-based position [offset] (0 is newest, index 62).
  HpackHeader? entryAtOffset(int offset) {
    if (offset < 0 || offset >= _entries.length) return null;
    return _entries[offset];
  }

  void _evict() {
    while (_size > _maxSize && _entries.isNotEmpty) {
      final removed = _entries.removeLast();
      _size -= _entrySize(removed);
      if (_size < 0) _size = 0;
    }
  }

  void setMaxSize(int newMaxSize) {
    if (newMaxSize < 0) {
      throw const HpackException('Negative dynamic table size');
    }
    _maxSize = newMaxSize;
    _evict();
  }

  void add(HpackHeader header) {
    final entrySize = _entrySize(header);
    if (entrySize > _maxSize) {
      // An entry larger than the maximum size empties the table and is not
      // inserted (RFC 7541 Section 4.4).
      _entries.clear();
      _size = 0;
      return;
    }
    while (_entries.isNotEmpty && _size + entrySize > _maxSize) {
      final removed = _entries.removeLast();
      _size -= _entrySize(removed);
    }
    _entries.insert(0, header);
    _size += entrySize;
  }

  void clear() {
    _entries.clear();
    _size = 0;
  }
}

const List<int> kHuffmanCodes = <int>[
  0x1ff8, 0x7fffd8, 0xfffffe2, 0xfffffe3, 0xfffffe4, 0xfffffe5, 0xfffffe6, 0xfffffe7,
  0xfffffe8, 0xffffea, 0x3ffffffc, 0xfffffe9, 0xfffffea, 0x3ffffffd, 0xfffffeb, 0xfffffec,
  0xfffffed, 0xfffffee, 0xfffffef, 0xffffff0, 0xffffff1, 0xffffff2, 0x3ffffffe, 0xffffff3,
  0xffffff4, 0xffffff5, 0xffffff6, 0xffffff7, 0xffffff8, 0xffffff9, 0xffffffa, 0xffffffb,
  0x14, 0x3f8, 0x3f9, 0xffa, 0x1ff9, 0x15, 0xf8, 0x7fa,
  0x3fa, 0x3fb, 0xf9, 0x7fb, 0xfa, 0x16, 0x17, 0x18,
  0x0, 0x1, 0x2, 0x19, 0x1a, 0x1b, 0x1c, 0x1d,
  0x1e, 0x1f, 0x5c, 0xfb, 0x7ffc, 0x20, 0xffb, 0x3fc,
  0x1ffa, 0x21, 0x5d, 0x5e, 0x5f, 0x60, 0x61, 0x62,
  0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a,
  0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70, 0x71, 0x72,
  0xfc, 0x73, 0xfd, 0x1ffb, 0x7fff0, 0x1ffc, 0x3ffc, 0x22,
  0x7ffd, 0x3, 0x23, 0x4, 0x24, 0x5, 0x25, 0x26,
  0x27, 0x6, 0x74, 0x75, 0x28, 0x29, 0x2a, 0x7,
  0x2b, 0x76, 0x2c, 0x8, 0x9, 0x2d, 0x77, 0x78,
  0x79, 0x7a, 0x7b, 0x7ffe, 0x7fc, 0x3ffd, 0x1ffd, 0xffffffc,
  0xfffe6, 0x3fffd2, 0xfffe7, 0xfffe8, 0x3fffd3, 0x3fffd4, 0x3fffd5, 0x7fffd9,
  0x3fffd6, 0x7fffda, 0x7fffdb, 0x7fffdc, 0x7fffdd, 0x7fffde, 0xffffeb, 0x7fffdf,
  0xffffec, 0xffffed, 0x3fffd7, 0x7fffe0, 0xffffee, 0x7fffe1, 0x7fffe2, 0x7fffe3,
  0x7fffe4, 0x1fffdc, 0x3fffd8, 0x7fffe5, 0x3fffd9, 0x7fffe6, 0x7fffe7, 0xffffef,
  0x3fffda, 0x1fffdd, 0xfffe9, 0x3fffdb, 0x3fffdc, 0x7fffe8, 0x7fffe9, 0x1fffde,
  0x7fffea, 0x3fffdd, 0x3fffde, 0xfffff0, 0x1fffdf, 0x3fffdf, 0x7fffeb, 0x7fffec,
  0x1fffe0, 0x1fffe1, 0x3fffe0, 0x1fffe2, 0x7fffed, 0x3fffe1, 0x7fffee, 0x7fffef,
  0xfffea, 0x3fffe2, 0x3fffe3, 0x3fffe4, 0x7ffff0, 0x3fffe5, 0x3fffe6, 0x7ffff1,
  0x3ffffe0, 0x3ffffe1, 0xfffeb, 0x7fff1, 0x3fffe7, 0x7ffff2, 0x3fffe8, 0x1ffffec,
  0x3ffffe2, 0x3ffffe3, 0x3ffffe4, 0x7ffffde, 0x7ffffdf, 0x3ffffe5, 0xfffff1, 0x1ffffed,
  0x7fff2, 0x1fffe3, 0x3ffffe6, 0x7ffffe0, 0x7ffffe1, 0x3ffffe7, 0x7ffffe2, 0xfffff2,
  0x1fffe4, 0x1fffe5, 0x3ffffe8, 0x3ffffe9, 0xffffffd, 0x7ffffe3, 0x7ffffe4, 0x7ffffe5,
  0xfffec, 0xfffff3, 0xfffed, 0x1fffe6, 0x3fffe9, 0x1fffe7, 0x1fffe8, 0x7ffff3,
  0x3fffea, 0x3fffeb, 0x1ffffee, 0x1ffffef, 0xfffff4, 0xfffff5, 0x3ffffea, 0x7ffff4,
  0x3ffffeb, 0x7ffffe6, 0x3ffffec, 0x3ffffed, 0x7ffffe7, 0x7ffffe8, 0x7ffffe9, 0x7ffffea,
  0x7ffffeb, 0xffffffe, 0x7ffffec, 0x7ffffed, 0x7ffffee, 0x7ffffef, 0x7fffff0, 0x3ffffee,
  0x3fffffff,
];

const List<int> kHuffmanCodeLengths = <int>[
  13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28,
  28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28,
  6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6,
  5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10,
  13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
  7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
  15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5,
  6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28,
  20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
  24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
  22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23,
  21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
  26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25,
  19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27,
  20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
  26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
  30,
];

class _HuffmanNode {
  _HuffmanNode? zero;
  _HuffmanNode? one;
  int? symbol;
}

_HuffmanNode? _huffmanRoot;

_HuffmanNode _buildHuffmanTree() {
  final root = _HuffmanNode();
  for (var sym = 0; sym < kHuffmanCodes.length; sym++) {
    final code = kHuffmanCodes[sym];
    final len = kHuffmanCodeLengths[sym];
    var node = root;
    for (var i = len - 1; i >= 0; i--) {
      final bit = (code >> i) & 1;
      if (bit == 0) {
        node = node.zero ??= _HuffmanNode();
      } else {
        node = node.one ??= _HuffmanNode();
      }
    }
    if (node.symbol != null) {
      throw StateError('Duplicate HPACK Huffman code');
    }
    node.symbol = sym;
  }
  return root;
}

/// RFC 7541 Appendix B Huffman encoder/decoder.
class HpackHuffman {
  const HpackHuffman._();

  /// Encodes raw octets with HPACK Huffman coding, padding with EOS prefix
  /// ones to the next octet boundary.
  static Uint8List encode(List<int> bytes) {
    final out = BytesBuilder(copy: false);
    var bitBuffer = 0;
    var bitCount = 0;
    for (final b in bytes) {
      if (b < 0 || b > 255) {
        throw ArgumentError.value(b, 'byte', 'Not an octet');
      }
      final code = kHuffmanCodes[b];
      final len = kHuffmanCodeLengths[b];
      for (var i = len - 1; i >= 0; i--) {
        bitBuffer = (bitBuffer << 1) | ((code >> i) & 1);
        bitCount++;
        if (bitCount == 8) {
          out.addByte(bitBuffer & 0xff);
          bitBuffer = 0;
          bitCount = 0;
        }
      }
    }
    if (bitCount > 0) {
      final pad = 8 - bitCount;
      bitBuffer = (bitBuffer << pad) | ((1 << pad) - 1);
      out.addByte(bitBuffer & 0xff);
    }
    return out.takeBytes();
  }

  /// Decodes a Huffman-coded octet sequence. Rejects explicit EOS symbols
  /// and incomplete padding longer than 7 bits or containing any zero bit.
  static Uint8List decode(List<int> encoded) {
    final root = _huffmanRoot ??= _buildHuffmanTree();
    final out = <int>[];
    var node = root;
    var paddingBits = 0;
    var paddingAllOnes = true;
    for (final rawByte in encoded) {
      if (rawByte < 0 || rawByte > 255) {
        throw const HpackException('Huffman input is not octet-aligned');
      }
      for (var bitIndex = 7; bitIndex >= 0; bitIndex--) {
        final bit = (rawByte >> bitIndex) & 1;
        if (node.symbol != null) {
          // Defensive: leaf nodes should never have children.
          throw const HpackException('Invalid Huffman code tree state');
        }
        final next = bit == 0 ? node.zero : node.one;
        if (next == null) {
          throw const HpackException('Invalid Huffman code');
        }
        node = next;
        paddingBits++;
        if (bit == 0) paddingAllOnes = false;
        final symbol = node.symbol;
        if (symbol != null) {
          if (symbol == 256) {
            throw const HpackException('Huffman EOS symbol in string');
          }
          out.add(symbol);
          node = root;
          paddingBits = 0;
          paddingAllOnes = true;
        }
      }
    }
    if (node != root) {
      if (paddingBits > 7 || !paddingAllOnes) {
        throw const HpackException('Invalid Huffman padding');
      }
    }
    return Uint8List.fromList(out);
  }

  static Uint8List encodeString(String value) =>
      encode(utf8.encode(value));

  static String decodeString(List<int> encoded) =>
      utf8.decode(decode(encoded));
}

class _IntResult {
  final int value;
  final int offset;
  const _IntResult(this.value, this.offset);
}

_IntResult _readInt(
  Uint8List bytes,
  int offset,
  int prefixBits,
  int maxValue, {
  required String context,
}) {
  if (offset >= bytes.length) {
    throw HpackException('Truncated integer while decoding $context');
  }
  final mask = (1 << prefixBits) - 1;
  var value = bytes[offset] & mask;
  var cursor = offset + 1;
  if (value < mask) return _IntResult(value, cursor);
  var shift = 0;
  while (true) {
    if (cursor >= bytes.length) {
      throw HpackException('Truncated integer continuation in $context');
    }
    final b = bytes[cursor++];
    if (shift > 28) {
      throw HpackException('Integer overflow while decoding $context');
    }
    value += (b & 0x7f) << shift;
    if (value > maxValue) {
      throw HpackException('Integer out of range while decoding $context');
    }
    if ((b & 0x80) == 0) break;
    shift += 7;
  }
  return _IntResult(value, cursor);
}

void _writeInt(
  BytesBuilder out,
  int value,
  int prefixBits,
  int prefixMask,
) {
  if (value < 0) throw ArgumentError.value(value, 'value', 'Negative int');
  final maxPrefix = (1 << prefixBits) - 1;
  if (value < maxPrefix) {
    out.addByte(prefixMask | value);
    return;
  }
  out.addByte(prefixMask | maxPrefix);
  var remaining = value - maxPrefix;
  while (remaining >= 128) {
    out.addByte((remaining & 0x7f) | 0x80);
    remaining >>= 7;
  }
  out.addByte(remaining & 0x7f);
}

int _writeString(BytesBuilder out, String value, {required bool huffman}) {
  final raw = utf8.encode(value);
  if (huffman) {
    final encoded = HpackHuffman.encode(raw);
    _writeInt(out, encoded.length, 7, 0x80);
    out.add(encoded);
    return encoded.length + 1;
  }
  _writeInt(out, raw.length, 7, 0x00);
  out.add(raw);
  return raw.length + 1;
}

/// Public helpers for RFC 7541 Section 5.1 integer representation tests and
/// callers.
class HpackInteger {
  const HpackInteger._();

  /// Encodes [value] with [prefixBits] (1..8) and [prefixMask] in the high
  /// bits of the first octet.
  static Uint8List encode(
    int value, {
    required int prefixBits,
    int prefixMask = 0,
  }) {
    if (prefixBits < 1 || prefixBits > 8) {
      throw ArgumentError.value(prefixBits, 'prefixBits');
    }
    final out = BytesBuilder();
    _writeInt(out, value, prefixBits, prefixMask);
    return out.takeBytes();
  }

  /// Decodes an integer starting at [offset] using [prefixBits] of the first
  /// octet, returning the value and next offset.
  static ({int value, int offset}) decode(
    List<int> bytes,
    int offset, {
    required int prefixBits,
    int maxValue = 0x7fffffff,
  }) {
    if (prefixBits < 1 || prefixBits > 8) {
      throw ArgumentError.value(prefixBits, 'prefixBits');
    }
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final result = _readInt(
      data,
      offset,
      prefixBits,
      maxValue,
      context: 'integer',
    );
    return (value: result.value, offset: result.offset);
  }
}

/// HPACK decoder with a persistent dynamic table for one HTTP/2 connection.
class HpackDecoder {
  final HpackDynamicTable dynamicTable;
  int maxAllowedTableSize;
  int maxHeaderListSize;
  int _currentHeaderListSize = 0;

  HpackDecoder({
    int maxTableSize = 4096,
    this.maxAllowedTableSize = 4096,
    this.maxHeaderListSize = 128 * 1024,
  })  : dynamicTable = HpackDynamicTable(maxSize: maxTableSize),
        assert(maxAllowedTableSize >= 0);

  /// Updates the maximum dynamic table size this decoder permits (normally
  /// our advertised SETTINGS_HEADER_TABLE_SIZE). Shrinks the table if needed.
  void setMaxAllowedTableSize(int size) {
    if (size < 0) {
      throw const HpackException('Negative maximum table size');
    }
    maxAllowedTableSize = size;
    if (dynamicTable.maxSize > size) {
      dynamicTable.setMaxSize(size);
    }
  }

  HpackHeader? _lookup(int index) {
    if (index <= 0) {
      throw const HpackException('Index 0 is invalid');
    }
    if (index <= HpackStaticTable.length) {
      return HpackStaticTable.entryAt(index);
    }
    final dynamicIndex = index - HpackStaticTable.length - 1;
    final entry = dynamicTable.entryAtOffset(dynamicIndex);
    if (entry == null) {
      throw HpackException('Index $index out of range');
    }
    return entry;
  }

  /// Decodes a complete HPACK header block (all HEADERS + CONTINUATION bytes
  /// concatenated). Throws [HpackException] on malformed input.
  List<HpackHeader> decode(List<int> data, {int? maxHeaderListSize}) {
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    final limit = maxHeaderListSize ?? this.maxHeaderListSize;
    final headers = <HpackHeader>[];
    _currentHeaderListSize = 0;
    var offset = 0;
    var allowTableSizeUpdate = true;

    void addHeader(HpackHeader header) {
      headers.add(header);
      _currentHeaderListSize += _entrySize(header);
      if (_currentHeaderListSize > limit) {
        throw HpackException(
          'Header list size exceeds limit of $limit octets',
        );
      }
    }

    while (offset < bytes.length) {
      final first = bytes[offset];
      if ((first & 0x80) != 0) {
        // Indexed Header Field Representation.
        allowTableSizeUpdate = false;
        final r = _readInt(bytes, offset, 7, 1 << 30, context: 'indexed');
        offset = r.offset;
        final entry = _lookup(r.value);
        if (entry == null) {
          throw HpackException('Indexed header index ${r.value} invalid');
        }
        addHeader(entry);
      } else if ((first & 0x40) != 0) {
        // Literal Header Field with Incremental Indexing.
        allowTableSizeUpdate = false;
        final r = _readInt(bytes, offset, 6, 1 << 30, context: 'literal name');
        offset = r.offset;
        String name;
        if (r.value == 0) {
          if (offset >= bytes.length) {
            throw const HpackException('Truncated literal header name');
          }
          final nameResult = _readInt(bytes, offset, 7, bytes.length,
              context: 'literal header name length');
          final huffman = (bytes[offset] & 0x80) != 0;
          offset = nameResult.offset;
          final end = offset + nameResult.value;
          if (end > bytes.length) {
            throw const HpackException('Truncated literal header name');
          }
          final raw = Uint8List.sublistView(bytes, offset, end);
          name = huffman
              ? utf8.decode(HpackHuffman.decode(raw), allowMalformed: true)
              : utf8.decode(raw, allowMalformed: true);
          offset = end;
        } else {
          final named = _lookup(r.value);
          if (named == null) {
            throw HpackException('Literal name index ${r.value} invalid');
          }
          name = named.name;
        }
        if (offset >= bytes.length) {
          throw const HpackException('Truncated literal header value');
        }
        final valueResult = _readInt(bytes, offset, 7, bytes.length,
            context: 'literal header value length');
        final valueHuffman = (bytes[offset] & 0x80) != 0;
        offset = valueResult.offset;
        final end = offset + valueResult.value;
        if (end > bytes.length) {
          throw const HpackException('Truncated literal header value');
        }
        final rawValue = Uint8List.sublistView(bytes, offset, end);
        final value = valueHuffman
            ? utf8.decode(HpackHuffman.decode(rawValue), allowMalformed: true)
            : utf8.decode(rawValue, allowMalformed: true);
        offset = end;
        final header = HpackHeader(name, value);
        addHeader(header);
        dynamicTable.add(header);
      } else if ((first & 0x20) != 0) {
        // Dynamic Table Size Update.
        if (!allowTableSizeUpdate) {
          throw const HpackException(
            'Dynamic table size update after header field',
          );
        }
        final r = _readInt(bytes, offset, 5, 1 << 30,
            context: 'dynamic table size update');
        offset = r.offset;
        if (r.value > maxAllowedTableSize) {
          throw HpackException(
            'Dynamic table size update ${r.value} exceeds maximum '
            '$maxAllowedTableSize',
          );
        }
        dynamicTable.setMaxSize(r.value);
      } else {
        // Literal Header Field without Indexing (0000) or Never Indexed
        // (0001).
        allowTableSizeUpdate = false;
        final r = _readInt(bytes, offset, 4, 1 << 30, context: 'literal name');
        offset = r.offset;
        String name;
        if (r.value == 0) {
          if (offset >= bytes.length) {
            throw const HpackException('Truncated literal header name');
          }
          final nameResult = _readInt(bytes, offset, 7, bytes.length,
              context: 'literal header name length');
          final huffman = (bytes[offset] & 0x80) != 0;
          offset = nameResult.offset;
          final end = offset + nameResult.value;
          if (end > bytes.length) {
            throw const HpackException('Truncated literal header name');
          }
          final raw = Uint8List.sublistView(bytes, offset, end);
          name = huffman
              ? utf8.decode(HpackHuffman.decode(raw), allowMalformed: true)
              : utf8.decode(raw, allowMalformed: true);
          offset = end;
        } else {
          final named = _lookup(r.value);
          if (named == null) {
            throw HpackException('Literal name index ${r.value} invalid');
          }
          name = named.name;
        }
        if (offset >= bytes.length) {
          throw const HpackException('Truncated literal header value');
        }
        final valueResult = _readInt(bytes, offset, 7, bytes.length,
            context: 'literal header value length');
        final valueHuffman = (bytes[offset] & 0x80) != 0;
        offset = valueResult.offset;
        final end = offset + valueResult.value;
        if (end > bytes.length) {
          throw const HpackException('Truncated literal header value');
        }
        final rawValue = Uint8List.sublistView(bytes, offset, end);
        final value = valueHuffman
            ? utf8.decode(HpackHuffman.decode(rawValue), allowMalformed: true)
            : utf8.decode(rawValue, allowMalformed: true);
        offset = end;
        // Neither representation updates the dynamic table.
        addHeader(HpackHeader(name, value));
      }
    }
    return headers;
  }
}

/// HPACK encoder with optional Huffman coding and sensitive-header
/// never-indexed handling.
class HpackEncoder {
  final HpackDynamicTable dynamicTable;
  bool useHuffman;
  int? _pendingTableSizeUpdate;

  HpackEncoder({int maxTableSize = 4096, this.useHuffman = false})
      : dynamicTable = HpackDynamicTable(maxSize: maxTableSize);

  /// Schedules a dynamic table size update at the beginning of the next
  /// encoded header block.
  void setMaxTableSize(int size) {
    if (size < 0) throw ArgumentError.value(size, 'size');
    _pendingTableSizeUpdate = size;
  }

  int? _findExactIndex(String name, String value) {
    final staticIndex = HpackStaticTable.indexOf(name, value);
    if (staticIndex != null) return staticIndex;
    final entries = dynamicTable.entries;
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].name == name && entries[i].value == value) {
        return HpackStaticTable.length + 1 + i;
      }
    }
    return null;
  }

  int? _findNameIndex(String name) {
    final staticIndex = HpackStaticTable.indexOfName(name);
    if (staticIndex != null) return staticIndex;
    final entries = dynamicTable.entries;
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].name == name) {
        return HpackStaticTable.length + 1 + i;
      }
    }
    return null;
  }

  /// Encodes [headers]. Names equal to an entry in [sensitiveNames]
  /// (lowercase) use the never-indexed representation instead of adding to
  /// the dynamic table.
  Uint8List encode(
    List<HpackHeader> headers, {
    Set<String> sensitiveNames = const <String>{},
  }) {
    final out = BytesBuilder(copy: false);
    final pendingSize = _pendingTableSizeUpdate;
    if (pendingSize != null) {
      _writeInt(out, pendingSize, 5, 0x20);
      dynamicTable.setMaxSize(pendingSize);
      _pendingTableSizeUpdate = null;
    }
    for (final header in headers) {
      final name = header.name;
      final value = header.value;
      if (name != name.toLowerCase()) {
        throw HpackException('Header name must be lowercase: "$name"');
      }
      if (sensitiveNames.contains(name)) {
        final nameIndex = _findNameIndex(name);
        if (nameIndex != null) {
          _writeInt(out, nameIndex, 4, 0x10);
        } else {
          _writeInt(out, 0, 4, 0x10);
          _writeString(out, name, huffman: useHuffman);
        }
        _writeString(out, value, huffman: useHuffman);
        continue;
      }
      final exactIndex = _findExactIndex(name, value);
      if (exactIndex != null) {
        _writeInt(out, exactIndex, 7, 0x80);
        continue;
      }
      final nameIndex = _findNameIndex(name);
      if (nameIndex != null) {
        _writeInt(out, nameIndex, 6, 0x40);
      } else {
        _writeInt(out, 0, 6, 0x40);
        _writeString(out, name, huffman: useHuffman);
      }
      _writeString(out, value, huffman: useHuffman);
      dynamicTable.add(HpackHeader(name, value));
    }
    return out.takeBytes();
  }
}

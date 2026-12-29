// Minimal pure-Dart ASN.1 DER reader/writer used by the PKI helpers
// (OCSP request/response parsing and encoding).
//
// Only definite-length DER is accepted. Constructed elements expose their
// content bytes through [Asn1Element.reader]; primitive elements expose the
// payload through [Asn1Element.value]. The helper functions encode canonical
// DER for the small subset needed by OCSP.

import 'dart:typed_data';

/// One parsed DER Tag-Length-Value element.
class Asn1Element {
  /// Raw tag byte (including class/constructed bits).
  final int tag;

  /// Content bytes (without tag and length).
  final Uint8List value;

  /// Full raw TLV bytes.
  final Uint8List raw;

  const Asn1Element({
    required this.tag,
    required this.value,
    required this.raw,
  });

  bool get isConstructed => (tag & 0x20) != 0;

  /// Tag class (0 = universal, 1 = application, 2 = context-specific, 3 =
  /// private).
  int get tagClass => (tag >> 6) & 0x03;

  /// Tag number (low 5 bits for short-form tags).
  int get tagNumber => tag & 0x1f;

  Asn1Reader get reader => Asn1Reader(value);

  @override
  String toString() =>
      'Asn1Element(tag=0x${tag.toRadixString(16)}, len=${value.length})';
}

class Asn1Reader {
  final Uint8List _bytes;
  int _offset = 0;

  Asn1Reader(List<int> bytes)
      : _bytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

  int get offset => _offset;
  int get length => _bytes.length;
  int get remaining => _bytes.length - _offset;
  bool get isDone => _offset >= _bytes.length;

  /// Tag byte of the next element without consuming it, or null at end.
  int? get peekTag => isDone ? null : _bytes[_offset];

  Asn1Element readElement() {
    final start = _offset;
    if (remaining < 1) {
      throw const FormatException('DER: unexpected end of input');
    }
    final tag = _bytes[_offset++];
    if ((tag & 0x1f) == 0x1f) {
      throw const FormatException('DER: high-tag-number form is unsupported');
    }
    if (remaining < 1) {
      throw const FormatException('DER: missing length');
    }
    final firstLength = _bytes[_offset++];
    int length;
    if (firstLength < 0x80) {
      length = firstLength;
    } else if (firstLength == 0x80) {
      throw const FormatException('DER: indefinite length is not allowed');
    } else {
      final count = firstLength & 0x7f;
      if (count > 4) {
        throw const FormatException('DER: unsupported length encoding');
      }
      if (remaining < count) {
        throw const FormatException('DER: truncated length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | _bytes[_offset++];
      }
      if (length < 0x80) {
        throw const FormatException('DER: non-minimal length encoding');
      }
    }
    if (length > remaining) {
      throw const FormatException('DER: length exceeds input');
    }
    final valueStart = _offset;
    _offset += length;
    return Asn1Element(
      tag: tag,
      value: Uint8List.sublistView(_bytes, valueStart, _offset),
      raw: Uint8List.sublistView(_bytes, start, _offset),
    );
  }

  void expectDone() {
    if (!isDone) {
      throw FormatException('DER: trailing data (${remaining} bytes)');
    }
  }
}

/// Reads a single top-level DER element and rejects trailing bytes.
Asn1Element decodeDer(List<int> bytes) {
  final reader = Asn1Reader(bytes);
  final element = reader.readElement();
  reader.expectDone();
  return element;
}

// ---------------------------------------------------------------------------
// Decoding helpers
// ---------------------------------------------------------------------------

String decodeAsn1Oid(List<int> bytes) {
  if (bytes.isEmpty) {
    throw const FormatException('DER: empty OID');
  }
  final values = <int>[];
  var value = 0;
  var inSubIdentifier = false;
  for (final byte in bytes) {
    if (!inSubIdentifier && byte == 0x80) {
      throw const FormatException('DER: non-minimal OID subidentifier');
    }
    inSubIdentifier = true;
    value = (value << 7) | (byte & 0x7f);
    if ((byte & 0x80) == 0) {
      values.add(value);
      value = 0;
      inSubIdentifier = false;
    }
  }
  if (inSubIdentifier) {
    throw const FormatException('DER: truncated OID');
  }
  if (values.isEmpty) {
    throw const FormatException('DER: empty OID');
  }
  final first = values.first;
  final int root;
  final int second;
  if (first < 40) {
    root = 0;
    second = first;
  } else if (first < 80) {
    root = 1;
    second = first - 40;
  } else {
    root = 2;
    second = first - 80;
  }
  final out = StringBuffer('$root.$second');
  for (var i = 1; i < values.length; i++) {
    out.write('.${values[i]}');
  }
  return out.toString();
}

BigInt decodeAsn1Integer(Asn1Element element, {bool allowNegative = false}) {
  if (element.tag != 0x02) {
    throw const FormatException('DER: expected INTEGER');
  }
  if (element.value.isEmpty) {
    throw const FormatException('DER: empty INTEGER');
  }
  final negative = (element.value[0] & 0x80) != 0;
  if (negative) {
    if (!allowNegative) {
      throw const FormatException('DER: negative INTEGER where positive expected');
    }
    var value = BigInt.from(-1);
    for (final byte in element.value) {
      value = (value << 8) | BigInt.from(byte);
    }
    return value;
  }
  var value = BigInt.zero;
  for (final byte in element.value) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

/// Unsigned integer bytes with any DER sign-padding zero removed.
Uint8List decodeAsn1UnsignedBytes(Asn1Element element) {
  if (element.tag != 0x02 || element.value.isEmpty) {
    throw const FormatException('DER: expected non-empty INTEGER');
  }
  if ((element.value[0] & 0x80) != 0) {
    throw const FormatException('DER: negative INTEGER where positive expected');
  }
  var bytes = element.value;
  while (bytes.length > 1 && bytes[0] == 0) {
    bytes = bytes.sublist(1);
  }
  return Uint8List.fromList(bytes);
}

bool decodeAsn1Boolean(Asn1Element element) {
  if (element.tag != 0x01) {
    throw const FormatException('DER: expected BOOLEAN');
  }
  if (element.value.length != 1) {
    throw const FormatException('DER: invalid BOOLEAN length');
  }
  return element.value[0] != 0;
}

Uint8List decodeAsn1BitString(Asn1Element element) {
  if (element.tag != 0x03 || element.value.isEmpty) {
    throw const FormatException('DER: expected BIT STRING');
  }
  final unused = element.value[0];
  if (unused > 7) {
    throw const FormatException('DER: invalid BIT STRING padding');
  }
  if (unused > 0 && element.value.length == 1) {
    throw const FormatException('DER: invalid empty BIT STRING');
  }
  return Uint8List.fromList(element.value.sublist(1));
}

Uint8List decodeAsn1OctetString(Asn1Element element) {
  if (element.tag != 0x04) {
    throw const FormatException('DER: expected OCTET STRING');
  }
  return Uint8List.fromList(element.value);
}

DateTime decodeAsn1Time(Asn1Element element) {
  final text = String.fromCharCodes(element.value).trim();
  if (element.tag == 0x17) {
    final m = RegExp(r'^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
        .firstMatch(text);
    if (m == null) {
      throw FormatException('DER: invalid UTCTime "$text"');
    }
    var year = int.parse(m.group(1)!);
    year += year >= 50 ? 1900 : 2000;
    return DateTime.utc(
      year,
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
      int.parse(m.group(6)!),
    );
  }
  if (element.tag == 0x18) {
    final m = RegExp(r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})'
            r'(?:\.(\d+))?Z$')
        .firstMatch(text);
    if (m == null) {
      throw FormatException('DER: invalid GeneralizedTime "$text"');
    }
    return DateTime.utc(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
      int.parse(m.group(6)!),
    );
  }
  throw const FormatException('DER: expected UTCTime or GeneralizedTime');
}

// ---------------------------------------------------------------------------
// Encoding helpers
// ---------------------------------------------------------------------------

Uint8List _encodeLength(int length) {
  if (length < 0) throw ArgumentError.value(length, 'length');
  if (length < 0x80) return Uint8List.fromList([length]);
  var value = length;
  final bytes = <int>[];
  while (value > 0) {
    bytes.insert(0, value & 0xff);
    value >>= 8;
  }
  if (bytes.length > 4) {
    throw ArgumentError.value(length, 'length', 'DER length too large');
  }
  return Uint8List.fromList([0x80 | bytes.length, ...bytes]);
}

/// Encodes one DER element with [tag] and [content].
Uint8List encodeAsn1(int tag, List<int> content) {
  final len = _encodeLength(content.length);
  final out = Uint8List(1 + len.length + content.length);
  out[0] = tag & 0xff;
  out.setRange(1, 1 + len.length, len);
  out.setRange(1 + len.length, out.length, content);
  return out;
}

Uint8List concatBytes(Iterable<List<int>> parts) {
  var total = 0;
  for (final part in parts) {
    total += part.length;
  }
  final out = Uint8List(total);
  var offset = 0;
  for (final part in parts) {
    out.setRange(offset, offset + part.length, part);
    offset += part.length;
  }
  return out;
}

Uint8List encodeAsn1Sequence(Iterable<List<int>> elements) =>
    encodeAsn1(0x30, concatBytes(elements));

Uint8List encodeAsn1Set(Iterable<List<int>> elements) =>
    encodeAsn1(0x31, concatBytes(elements));

Uint8List encodeAsn1Oid(String oid) {
  final parts = oid.split('.');
  if (parts.length < 2) {
    throw FormatException('Invalid OID "$oid"');
  }
  final numbers = parts.map(int.parse).toList();
  if (numbers[0] < 0 || numbers[0] > 2 || numbers[1] < 0) {
    throw FormatException('Invalid OID "$oid"');
  }
  if (numbers[0] < 2 && numbers[1] > 39) {
    throw FormatException('Invalid OID "$oid"');
  }
  final out = <int>[];
  void writeSubIdentifier(int value) {
    final enc = <int>[value & 0x7f];
    value >>= 7;
    while (value > 0) {
      enc.insert(0, 0x80 | (value & 0x7f));
      value >>= 7;
    }
    out.addAll(enc);
  }

  writeSubIdentifier(numbers[0] * 40 + numbers[1]);
  for (var i = 2; i < numbers.length; i++) {
    writeSubIdentifier(numbers[i]);
  }
  return encodeAsn1(0x06, Uint8List.fromList(out));
}

Uint8List encodeAsn1Integer(BigInt value) {
  if (value < BigInt.zero) {
    throw ArgumentError.value(value, 'value', 'negative INTEGER');
  }
  var bytes = <int>[];
  var v = value;
  if (v == BigInt.zero) {
    bytes = [0];
  } else {
    while (v > BigInt.zero) {
      bytes.insert(0, (v & BigInt.from(0xff)).toInt());
      v >>= 8;
    }
    if ((bytes[0] & 0x80) != 0) bytes.insert(0, 0);
  }
  return encodeAsn1(0x02, bytes);
}

Uint8List encodeAsn1UnsignedIntegerBytes(List<int> bytes) {
  var start = 0;
  while (start < bytes.length - 1 && bytes[start] == 0) {
    start++;
  }
  var trimmed = bytes.sublist(start);
  if (trimmed.isEmpty) trimmed = [0];
  if ((trimmed[0] & 0x80) != 0) trimmed = [0, ...trimmed];
  return encodeAsn1(0x02, trimmed);
}

Uint8List encodeAsn1OctetString(List<int> bytes) => encodeAsn1(0x04, bytes);

Uint8List encodeAsn1BitString(List<int> bytes, {int unusedBits = 0}) {
  if (unusedBits < 0 || unusedBits > 7) {
    throw ArgumentError.value(unusedBits, 'unusedBits');
  }
  return encodeAsn1(0x03, [unusedBits, ...bytes]);
}

Uint8List encodeAsn1Boolean(bool value) => encodeAsn1(0x01, [value ? 0xff : 0]);

Uint8List encodeAsn1Null() => encodeAsn1(0x05, const []);

Uint8List encodeAsn1Enumerated(int value) =>
    encodeAsn1(0x0a, [value & 0xff]);

Uint8List encodeAsn1GeneralizedTime(DateTime time) {
  final utc = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final text = '${utc.year.toString().padLeft(4, '0')}'
      '${two(utc.month)}${two(utc.day)}${two(utc.hour)}'
      '${two(utc.minute)}${two(utc.second)}Z';
  return encodeAsn1(0x18, text.codeUnits);
}

Uint8List encodeAsn1UtcTime(DateTime time) {
  final utc = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final text = '${two(utc.year % 100)}'
      '${two(utc.month)}${two(utc.day)}${two(utc.hour)}'
      '${two(utc.minute)}${two(utc.second)}Z';
  return encodeAsn1(0x17, text.codeUnits);
}

Uint8List encodeAsn1Utf8String(String text) =>
    encodeAsn1(0x0c, Uint8List.fromList(text.codeUnits));

/// Context-specific EXPLICIT constructed tag `[tagNumber]`.
Uint8List encodeAsn1Explicit(int tagNumber, List<int> content) {
  if (tagNumber < 0 || tagNumber > 30) {
    throw ArgumentError.value(tagNumber, 'tagNumber');
  }
  return encodeAsn1(0xa0 | tagNumber, content);
}

/// Context-specific IMPLICIT primitive tag `[tagNumber]`.
Uint8List encodeAsn1ImplicitPrimitive(int tagNumber, List<int> content) {
  if (tagNumber < 0 || tagNumber > 30) {
    throw ArgumentError.value(tagNumber, 'tagNumber');
  }
  return encodeAsn1(0x80 | tagNumber, content);
}

/// Context-specific IMPLICIT constructed tag `[tagNumber]`.
Uint8List encodeAsn1ImplicitConstructed(int tagNumber, List<int> content) {
  if (tagNumber < 0 || tagNumber > 30) {
    throw ArgumentError.value(tagNumber, 'tagNumber');
  }
  return encodeAsn1(0xa0 | tagNumber, content);
}

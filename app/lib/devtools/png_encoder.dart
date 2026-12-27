// Minimal pure-Dart RGB PNG encoder used by the in-app MCP screenshot tool.
//
// The Flutter shell already captures page pixels as raw RGB triples
// (`CapturedPage`). Encoding them to PNG here keeps the MCP bridge free of
// extra pub packages and free of any Flutter dependency.

import 'dart:io' show zlib;
import 'dart:typed_data';

const List<int> _pngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];

List<int>? _crcTable;

List<int> _crc32Table() {
  final cached = _crcTable;
  if (cached != null) return cached;
  final table = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1);
    }
    table[n] = c & 0xFFFFFFFF;
  }
  _crcTable = table;
  return table;
}

int _crc32(List<int> bytes, int start, int end) {
  final table = _crc32Table();
  var c = 0xFFFFFFFF;
  for (var i = start; i < end; i++) {
    c = table[(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

void _writeU32(BytesBuilder out, int value) {
  out.addByte((value >> 24) & 0xFF);
  out.addByte((value >> 16) & 0xFF);
  out.addByte((value >> 8) & 0xFF);
  out.addByte(value & 0xFF);
}

void _addChunk(BytesBuilder out, String type, List<int> data) {
  final typeBytes = type.codeUnits;
  _writeU32(out, data.length);
  final body = BytesBuilder(copy: false)..add(typeBytes)..add(data);
  final bodyBytes = body.takeBytes();
  out.add(bodyBytes);
  _writeU32(out, _crc32(bodyBytes, 0, bodyBytes.length));
}

/// Encodes tightly packed `width * height * 3` RGB bytes as a PNG image.
Uint8List encodeRgbPng(int width, int height, Uint8List rgb) {
  if (width <= 0 || height <= 0) {
    throw ArgumentError('PNG dimensions must be positive');
  }
  final expected = width * height * 3;
  if (rgb.length < expected) {
    throw ArgumentError(
        'RGB buffer too small: expected $expected bytes, got ${rgb.length}');
  }
  final raw = Uint8List(height * (1 + width * 3));
  var dst = 0;
  var src = 0;
  for (var y = 0; y < height; y++) {
    raw[dst++] = 0; // filter type: None
    raw.setRange(dst, dst + width * 3, rgb, src);
    dst += width * 3;
    src += width * 3;
  }
  final compressed = zlib.encode(raw);

  final ihdr = BytesBuilder(copy: false);
  _writeU32(ihdr, width);
  _writeU32(ihdr, height);
  ihdr.addByte(8); // bit depth
  ihdr.addByte(2); // color type: truecolor RGB
  ihdr.addByte(0); // compression method
  ihdr.addByte(0); // filter method
  ihdr.addByte(0); // interlace method

  final out = BytesBuilder(copy: false);
  out.add(_pngSignature);
  _addChunk(out, 'IHDR', ihdr.takeBytes());
  _addChunk(out, 'IDAT', compressed);
  _addChunk(out, 'IEND', const <int>[]);
  return out.takeBytes();
}

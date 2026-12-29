// HTTP `Content-Encoding` helpers shared by PageLoader transports.
//
// Supports gzip / x-gzip and deflate (both zlib-wrapped and raw DEFLATE).
// Unknown encodings are left untouched to preserve legacy payload behavior;
// corrupt gzip/deflate bodies throw [ContentDecodingException].

import 'dart:io';
import 'dart:typed_data';

/// Default `Accept-Encoding` value advertised by PageLoader HTTP requests.
const String kDefaultAcceptEncoding = 'gzip, deflate';

/// Thrown when a response body cannot be decoded for its declared encoding.
class ContentDecodingException implements Exception {
  final String encoding;
  final Object cause;

  const ContentDecodingException(this.encoding, this.cause);

  @override
  String toString() =>
      'ContentDecodingException($encoding): $cause';
}

/// Decodes [bytes] according to [contentEncoding].
///
/// Multiple comma-separated encodings are applied in reverse order. `identity`
/// entries are ignored. If any listed encoding is unsupported (for example
/// `br`), the original [bytes] are returned unchanged. Empty input is returned
/// unchanged.
Uint8List decodeContentEncodingBytes(
  List<int> bytes,
  String? contentEncoding,
) {
  final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  if (contentEncoding == null || contentEncoding.trim().isEmpty) return input;
  final encodings = contentEncoding
      .split(',')
      .map((part) => part.trim().toLowerCase())
      .where((part) => part.isNotEmpty && part != 'identity')
      .toList(growable: false);
  if (encodings.isEmpty) return input;

  for (final encoding in encodings) {
    if (encoding != 'gzip' &&
        encoding != 'x-gzip' &&
        encoding != 'deflate') {
      // Unsupported encoding: do not partially decode; callers get the raw
      // payload (matching prior PageLoader behavior for e.g. `br`).
      return input;
    }
  }
  if (input.isEmpty) return input;

  var decoded = input;
  for (final encoding in encodings.reversed) {
    try {
      if (encoding == 'gzip' || encoding == 'x-gzip') {
        decoded = Uint8List.fromList(gzip.decode(decoded));
      } else {
        decoded = _decodeDeflate(decoded);
      }
    } catch (error) {
      throw ContentDecodingException(encoding, error);
    }
  }
  return decoded;
}

Uint8List _decodeDeflate(Uint8List bytes) {
  try {
    // Most servers send zlib-wrapped deflate (RFC 1950).
    return Uint8List.fromList(zlib.decode(bytes));
  } catch (_) {
    // Some legacy servers send raw DEFLATE without the zlib header/trailer
    // (RFC 1951); fall back to a raw decoder.
    final decoded = Uint8List.fromList(ZLibDecoder(raw: true).convert(bytes));
    // Dart's raw decoder is lenient with some malformed streams and yields an
    // empty result instead of throwing. Treat non-empty garbage as corrupt;
    // only the canonical empty fixed-Huffman stream (`[3, 0]`) is accepted.
    if (decoded.isEmpty &&
        bytes.isNotEmpty &&
        !(bytes.length == 2 && bytes[0] == 3 && bytes[1] == 0)) {
      throw const FormatException('Invalid raw deflate stream');
    }
    return decoded;
  }
}

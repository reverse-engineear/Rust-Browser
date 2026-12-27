// Subresource Integrity (SRI) parsing, hashing and verification helpers.
//
// Pure Dart: SHA-2 primitives live in `sha2.dart`; base64 encoding/decoding is
// implemented here so SRI verification has no dependency on additional
// packages. Supports `sha256-...`, `sha384-...` and `sha512-...` tokens.

import 'dart:typed_data';

import 'sha2.dart';

export 'sha2.dart' show Sha256, Sha384, Sha512, sha256, sha384, sha512;

const String _b64Alphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

const Map<String, int> _b64Values = <String, int>{
  'A': 0,
  'B': 1,
  'C': 2,
  'D': 3,
  'E': 4,
  'F': 5,
  'G': 6,
  'H': 7,
  'I': 8,
  'J': 9,
  'K': 10,
  'L': 11,
  'M': 12,
  'N': 13,
  'O': 14,
  'P': 15,
  'Q': 16,
  'R': 17,
  'S': 18,
  'T': 19,
  'U': 20,
  'V': 21,
  'W': 22,
  'X': 23,
  'Y': 24,
  'Z': 25,
  'a': 26,
  'b': 27,
  'c': 28,
  'd': 29,
  'e': 30,
  'f': 31,
  'g': 32,
  'h': 33,
  'i': 34,
  'j': 35,
  'k': 36,
  'l': 37,
  'm': 38,
  'n': 39,
  'o': 40,
  'p': 41,
  'q': 42,
  'r': 43,
  's': 44,
  't': 45,
  'u': 46,
  'v': 47,
  'w': 48,
  'x': 49,
  'y': 50,
  'z': 51,
  '0': 52,
  '1': 53,
  '2': 54,
  '3': 55,
  '4': 56,
  '5': 57,
  '6': 58,
  '7': 59,
  '8': 60,
  '9': 61,
  '+': 62,
  '/': 63,
  '-': 62,
  '_': 63,
};

/// Encodes [bytes] as standard Base64 with `=` padding.
String base64EncodeBytes(List<int> bytes) {
  if (bytes.isEmpty) return '';
  final out = StringBuffer();
  var i = 0;
  final len = bytes.length;
  while (i + 3 <= len) {
    final n = ((bytes[i] & 0xff) << 16) |
        ((bytes[i + 1] & 0xff) << 8) |
        (bytes[i + 2] & 0xff);
    out.write(_b64Alphabet[(n >>> 18) & 63]);
    out.write(_b64Alphabet[(n >>> 12) & 63]);
    out.write(_b64Alphabet[(n >>> 6) & 63]);
    out.write(_b64Alphabet[n & 63]);
    i += 3;
  }
  final remaining = len - i;
  if (remaining == 1) {
    final n = (bytes[i] & 0xff) << 16;
    out.write(_b64Alphabet[(n >>> 18) & 63]);
    out.write(_b64Alphabet[(n >>> 12) & 63]);
    out.write('==');
  } else if (remaining == 2) {
    final n = ((bytes[i] & 0xff) << 16) | ((bytes[i + 1] & 0xff) << 8);
    out.write(_b64Alphabet[(n >>> 18) & 63]);
    out.write(_b64Alphabet[(n >>> 12) & 63]);
    out.write(_b64Alphabet[(n >>> 6) & 63]);
    out.write('=');
  }
  return out.toString();
}

/// Decodes standard or URL-safe Base64. Padding is optional. Throws
/// [FormatException] for malformed input.
Uint8List base64DecodeBytes(String input) {
  var s = input.trim();
  if (s.isEmpty) return Uint8List(0);
  var pad = 0;
  while (s.endsWith('=')) {
    pad++;
    s = s.substring(0, s.length - 1);
    if (pad > 2) throw const FormatException('Invalid base64 padding');
  }
  if (s.contains('=')) {
    throw const FormatException('Invalid base64 padding placement');
  }
  if (s.length % 4 == 1) {
    throw const FormatException('Invalid base64 length');
  }
  if (pad > 0) {
    final expectedPad = (4 - (s.length % 4)) % 4;
    if (pad != expectedPad) {
      throw const FormatException('Invalid base64 padding');
    }
  }
  final values = <int>[];
  for (var i = 0; i < s.length; i++) {
    final v = _b64Values[s[i]];
    if (v == null) throw FormatException('Invalid base64 character');
    values.add(v);
  }
  final out = <int>[];
  var i = 0;
  while (i + 4 <= values.length) {
    final n = (values[i] << 18) |
        (values[i + 1] << 12) |
        (values[i + 2] << 6) |
        values[i + 3];
    out.add((n >>> 16) & 0xff);
    out.add((n >>> 8) & 0xff);
    out.add(n & 0xff);
    i += 4;
  }
  final rem = values.length - i;
  if (rem == 2) {
    final n = (values[i] << 18) | (values[i + 1] << 12);
    if ((values[i + 1] & 0x0f) != 0) {
      throw const FormatException('Non-zero base64 padding bits');
    }
    out.add((n >>> 16) & 0xff);
  } else if (rem == 3) {
    final n = (values[i] << 18) | (values[i + 1] << 12) | (values[i + 2] << 6);
    if ((values[i + 2] & 0x03) != 0) {
      throw const FormatException('Non-zero base64 padding bits');
    }
    out.add((n >>> 16) & 0xff);
    out.add((n >>> 8) & 0xff);
  }
  return Uint8List.fromList(out);
}

/// One parsed, supported SRI hash token.
class SriHash {
  /// Canonical lowercase algorithm name (`sha256`, `sha384`, `sha512`).
  final String algorithm;

  /// Raw decoded digest bytes.
  final Uint8List digest;

  /// Base64-encoded digest without trailing `=` padding.
  final String digestBase64;

  const SriHash({
    required this.algorithm,
    required this.digest,
    required this.digestBase64,
  });

  int get strength {
    switch (algorithm) {
      case 'sha512':
        return 3;
      case 'sha384':
        return 2;
      case 'sha256':
        return 1;
      default:
        return 0;
    }
  }

  /// Re-serialized SRI token (`algorithm-base64`).
  String get token => '$algorithm-$digestBase64';

  @override
  String toString() => token;
}

/// Backwards-friendly alias for [SriHash].
typedef SriDigest = SriHash;

/// Parses the supported hash tokens from an `integrity` header/attribute.
///
/// Whitespace-separated tokens may include options after `?` and URL-safe
/// base64 characters. Unsupported algorithms and malformed tokens are ignored.
List<SriHash> parseSri(String? integrity) {
  if (integrity == null) return const [];
  final out = <SriHash>[];
  for (final rawToken in integrity.trim().split(RegExp(r'\s+'))) {
    if (rawToken.isEmpty) continue;
    var token = rawToken;
    final question = token.indexOf('?');
    if (question >= 0) token = token.substring(0, question);
    final dash = token.indexOf('-');
    if (dash <= 0 || dash >= token.length - 1) continue;
    final algorithm = token.substring(0, dash).toLowerCase();
    final expectedLength = switch (algorithm) {
      'sha256' => 32,
      'sha384' => 48,
      'sha512' => 64,
      _ => 0,
    };
    if (expectedLength == 0) continue;
    final encoded = token.substring(dash + 1);
    Uint8List digest;
    try {
      digest = base64DecodeBytes(encoded);
    } catch (_) {
      continue;
    }
    if (digest.length != expectedLength) continue;
    final normalized = base64EncodeBytes(digest).replaceAll('=', '');
    out.add(SriHash(
      algorithm: algorithm,
      digest: digest,
      digestBase64: normalized,
    ));
  }
  return out;
}

/// Alias for [parseSri] with an explicit name.
List<SriHash> parseSriIntegrity(String? integrity) => parseSri(integrity);

/// Result of checking bytes against an SRI header.
class SriVerificationResult {
  final bool ok;
  final String? error;
  final SriHash? matched;

  /// Strongest supported algorithm that was evaluated.
  final String? algorithm;

  const SriVerificationResult({
    required this.ok,
    this.error,
    this.matched,
    this.algorithm,
  });

  const SriVerificationResult.allowed({this.algorithm})
      : ok = true,
        error = null,
        matched = null;

  const SriVerificationResult.blocked(this.error, {this.algorithm})
      : ok = false,
        matched = null;

  bool get blocked => !ok;
}

Uint8List _digestForAlgorithm(List<int> bytes, String algorithm) {
  switch (algorithm) {
    case 'sha256':
      return sha256(bytes);
    case 'sha384':
      return sha384(bytes);
    case 'sha512':
      return sha512(bytes);
    default:
      throw ArgumentError.value(algorithm, 'algorithm', 'Unsupported SRI hash');
  }
}

bool _digestsEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Verifies [bytes] against [integrity].
///
/// A null/empty header is treated as "no integrity metadata" and succeeds.
/// Otherwise the strongest supported algorithm present is used; multiple
/// tokens of that algorithm are OR-ed (any matching digest succeeds). An
/// integrity value containing only unsupported/invalid tokens fails closed.
SriVerificationResult verifySri(List<int> bytes, String? integrity) {
  final header = integrity?.trim() ?? '';
  if (header.isEmpty) return const SriVerificationResult.allowed();
  final tokens = parseSri(header);
  if (tokens.isEmpty) {
    return const SriVerificationResult.blocked(
      'unsupported or invalid integrity metadata',
    );
  }
  var strongest = tokens.first;
  for (final token in tokens) {
    if (token.strength > strongest.strength) strongest = token;
  }
  final algorithm = strongest.algorithm;
  final digest = _digestForAlgorithm(bytes, algorithm);
  for (final token in tokens) {
    if (token.algorithm != algorithm) continue;
    if (_digestsEqual(digest, token.digest)) {
      return SriVerificationResult(
        ok: true,
        matched: token,
        algorithm: algorithm,
      );
    }
  }
  return SriVerificationResult.blocked(
    'integrity mismatch for $algorithm',
    algorithm: algorithm,
  );
}

/// Computes one SRI token for [bytes], e.g. `sha384-...`.
String sriHashForBytes(List<int> bytes, [String algorithm = 'sha384']) {
  final canonical = algorithm.toLowerCase();
  if (canonical != 'sha256' && canonical != 'sha384' && canonical != 'sha512') {
    throw ArgumentError.value(algorithm, 'algorithm', 'Unsupported SRI hash');
  }
  final digest = _digestForAlgorithm(bytes, canonical);
  return '$canonical-${base64EncodeBytes(digest).replaceAll('=', '')}';
}

/// Builds an `integrity` attribute value from [bytes] for each requested hash.
///
/// Defaults to a single `sha384` token (matching common SRI practice).
String computeSri(
  List<int> bytes, {
  List<String> algorithms = const <String>['sha384'],
}) {
  if (algorithms.isEmpty) {
    throw ArgumentError.value(algorithms, 'algorithms', 'Must not be empty');
  }
  return algorithms.map((a) => sriHashForBytes(bytes, a)).join(' ');
}

/// Returns the strongest valid SRI token in [integrity], if any.
String? strongestIntegrityToken(String? integrity) {
  final tokens = parseSri(integrity);
  if (tokens.isEmpty) return null;
  var best = tokens.first;
  for (final token in tokens) {
    if (token.strength > best.strength) best = token;
  }
  return best.token;
}

String _resolveIntegrityKey(String raw, Uri? baseUri) {
  final key = raw.trim();
  if (key.isEmpty) return key;
  if (key.startsWith('http://') ||
      key.startsWith('https://') ||
      key.startsWith('//')) {
    if (key.startsWith('//') && baseUri != null) {
      try {
        return baseUri.resolve(key).toString();
      } catch (_) {
        return key;
      }
    }
    return key;
  }
  if (baseUri != null &&
      (key.startsWith('/') || key.startsWith('./') || key.startsWith('../'))) {
    try {
      return baseUri.resolve(key).toString();
    } catch (_) {
      return key;
    }
  }
  return key;
}

/// Normalizes an import-map `integrity` object (URL -> SRI metadata string)
/// into a plain `Map<String, String>` with relative URL keys resolved against
/// [baseUri]. Invalid or empty entries are dropped.
Map<String, String> normalizeIntegrityMetadata(dynamic raw, {Uri? baseUri}) {
  final out = <String, String>{};
  if (raw is! Map) return out;
  raw.forEach((key, value) {
    if (key is! String || value is! String) return;
    final resolved = _resolveIntegrityKey(key, baseUri);
    final metadata = value.trim();
    if (resolved.isEmpty || metadata.isEmpty) return;
    out[resolved] = metadata;
  });
  return out;
}

/// Merges normalized integrity metadata into [into] and returns it.
Map<String, String> mergeIntegrityMetadata(
  Map<String, String> into,
  dynamic raw, {
  Uri? baseUri,
}) {
  into.addAll(normalizeIntegrityMetadata(raw, baseUri: baseUri));
  return into;
}

/// Returns a copy of an import-map JSON document with its `integrity` object
/// normalized against [baseUri] and optionally merged with [integrity].
Map<String, dynamic> applyIntegrityMetadata(
  Map<String, dynamic> document, {
  dynamic integrity,
  Uri? baseUri,
}) {
  final out = Map<String, dynamic>.from(document);
  final merged = <String, String>{
    ...normalizeIntegrityMetadata(document['integrity'], baseUri: baseUri),
    ...normalizeIntegrityMetadata(integrity, baseUri: baseUri),
  };
  out['integrity'] = merged;
  return out;
}

/// Looks up integrity metadata for a resolved module [url]. Checks the exact
/// URL first, then the URL without a fragment.
String? lookupIntegrityForUrl(Map<String, String> integrity, String url) {
  if (integrity.isEmpty) return null;
  final exact = integrity[url];
  if (exact != null && exact.trim().isNotEmpty) return exact.trim();
  final hash = url.indexOf('#');
  if (hash >= 0) {
    final noFragment = url.substring(0, hash);
    final match = integrity[noFragment];
    if (match != null && match.trim().isNotEmpty) return match.trim();
  }
  return null;
}

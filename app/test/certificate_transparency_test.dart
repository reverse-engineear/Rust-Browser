import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/certificate_transparency.dart';

List<int> _u16(int value) => [(value >> 8) & 0xff, value & 0xff];

List<int> _u64(int value) {
  final out = <int>[];
  for (var shift = 56; shift >= 0; shift -= 8) {
    out.add((value >> shift) & 0xff);
  }
  return out;
}

List<int> _buildSct({
  int version = 0,
  List<int>? logId,
  int timestampMs = 1700000000123,
  List<int> extensions = const [],
  int hashAlgorithm = 4,
  int signatureAlgorithm = 3,
  List<int> signature = const [1, 2, 3, 4],
}) {
  final id = logId ?? List<int>.generate(32, (i) => i + 1);
  return [
    version,
    ...id,
    ..._u64(timestampMs),
    ..._u16(extensions.length),
    ...extensions,
    hashAlgorithm,
    signatureAlgorithm,
    ..._u16(signature.length),
    ...signature,
  ];
}

List<int> _buildList(List<List<int>> scts) {
  final body = <int>[];
  for (final sct in scts) {
    body.addAll(_u16(sct.length));
    body.addAll(sct);
  }
  return [..._u16(body.length), ...body];
}

void main() {
  group('parseSctList', () {
    test('parses multiple v1 SCTs and exposes decoded fields', () {
      final first = _buildSct(
        timestampMs: 1700000000123,
        extensions: const [0xaa, 0xbb],
        hashAlgorithm: 5,
        signatureAlgorithm: 1,
        signature: const [9, 8, 7],
      );
      final second = _buildSct(
        logId: List<int>.generate(32, (i) => 255 - i),
        timestampMs: 1800000000456,
        hashAlgorithm: 6,
        signatureAlgorithm: 3,
        signature: const [5, 4, 3, 2, 1],
      );
      final raw = _buildList([first, second]);
      final parsed = parseSctList(raw);
      expect(parsed, hasLength(2));

      final sct = parsed.first;
      expect(sct.version, 0);
      expect(sct.logId, List<int>.generate(32, (i) => i + 1));
      expect(sct.logIdHex, hasLength(64));
      expect(sct.timestampMs, 1700000000123);
      expect(
        sct.timestamp,
        DateTime.fromMillisecondsSinceEpoch(1700000000123, isUtc: true),
      );
      expect(sct.timestamp.isUtc, isTrue);
      expect(sct.extensions, [0xaa, 0xbb]);
      expect(sct.hashAlgorithm, 5);
      expect(sct.hashAlgorithmName, 'sha384');
      expect(sct.signatureAlgorithm, 1);
      expect(sct.signatureAlgorithmName, 'rsa');
      expect(sct.signature, [9, 8, 7]);
      expect(sct.toJson()['logId'], sct.logIdHex);
      expect(sct.toString(), contains('sha384/rsa'));

      final secondParsed = parsed[1];
      expect(secondParsed.logId.first, 255);
      expect(secondParsed.timestampMs, 1800000000456);
      expect(secondParsed.hashAlgorithmName, 'sha512');
      expect(secondParsed.signatureAlgorithmName, 'ecdsa');
      expect(secondParsed.signature, [5, 4, 3, 2, 1]);

      // Alias and base64 entry points parse identically.
      expect(parseCertificateTransparencySctList(raw), hasLength(2));
      final b64 = parseSctListBase64(base64Encode(raw));
      expect(b64, hasLength(2));
      expect(b64.first.logIdHex, sct.logIdHex);
    });

    test('accepts an empty SCT list', () {
      expect(parseSctList([0, 0]), isEmpty);
    });

    test('rejects malformed, truncated and invalid SCT data', () {
      expect(() => parseSctList(const []), throwsFormatException);
      expect(() => parseSctList([0]), throwsFormatException);

      // Declared list length does not match available bytes.
      final valid = _buildSct();
      final badLength = [0, 99, ..._u16(valid.length), ...valid];
      expect(() => parseSctList(badLength), throwsFormatException);

      // Truncated SCT entry body.
      final truncated = _buildList([valid]);
      expect(
        () => parseSctList(truncated.sublist(0, truncated.length - 1)),
        throwsFormatException,
      );

      // Empty SCT entry (length 0).
      expect(() => parseSctList([0, 2, 0, 0]), throwsFormatException);

      // Unsupported version.
      expect(
        () => parseSctList(_buildList([_buildSct(version: 1)])),
        throwsFormatException,
      );

      // All-zero log id.
      expect(
        () => parseSctList(
          _buildList([_buildSct(logId: List<int>.filled(32, 0))]),
        ),
        throwsFormatException,
      );

      // Unsupported hash / signature algorithm.
      expect(
        () => parseSctList(_buildList([_buildSct(hashAlgorithm: 9)])),
        throwsFormatException,
      );
      expect(
        () => parseSctList(_buildList([_buildSct(signatureAlgorithm: 9)])),
        throwsFormatException,
      );

      // Empty signature and trailing bytes.
      expect(
        () => parseSctList(
          _buildList([_buildSct(signature: const [])]),
        ),
        throwsFormatException,
      );
      final entryWithTrailing = [..._buildSct(), 0x00];
      expect(
        () => parseSctList(_buildList([entryWithTrailing])),
        throwsFormatException,
      );

      // Invalid base64 input.
      expect(() => parseSctListBase64(''), throwsFormatException);
      expect(() => parseSctListBase64('%%%'), throwsFormatException);
    });
  });
}

// Pure-Dart parser for RFC 6962 Certificate Transparency Signed Certificate
// Timestamp (SCT) lists as carried in the X.509 SCT extension or TLS
// extension (`SignedCertificateTimestampList`).
//
// Wire format:
//   SignedCertificateTimestampList:
//     uint16 list_length
//     repeated:
//       uint16 sct_length
//       SerializedSCT (version=0, 32-byte log id, uint64 timestamp,
//                      uint16 extensions, DigitallySigned signature)

import 'dart:convert';
import 'dart:typed_data';

/// One parsed Certificate Transparency Signed Certificate Timestamp (v1).
class SignedCertificateTimestamp {
  /// SCT version (`0` for RFC 6962 v1).
  final int version;

  /// 32-byte log identifier.
  final Uint8List logId;

  /// Timestamp in milliseconds since the Unix epoch (UTC).
  final int timestampMs;

  /// Raw SCT extensions bytes.
  final Uint8List extensions;

  /// TLS hash algorithm id (for example 4 = sha256, 5 = sha384, 6 = sha512).
  final int hashAlgorithm;

  /// TLS signature algorithm id (for example 1 = rsa, 3 = ecdsa).
  final int signatureAlgorithm;

  /// Raw signature bytes.
  final Uint8List signature;

  SignedCertificateTimestamp({
    required this.version,
    required this.logId,
    required this.timestampMs,
    required this.extensions,
    required this.hashAlgorithm,
    required this.signatureAlgorithm,
    required this.signature,
  });

  /// UTC timestamp for [timestampMs].
  DateTime get timestamp =>
      DateTime.fromMillisecondsSinceEpoch(timestampMs, isUtc: true);

  /// Lower-case hexadecimal representation of [logId].
  String get logIdHex {
    final out = StringBuffer();
    for (final byte in logId) {
      out.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return out.toString();
  }

  String get hashAlgorithmName => switch (hashAlgorithm) {
        0 => 'none',
        1 => 'md5',
        2 => 'sha1',
        3 => 'sha224',
        4 => 'sha256',
        5 => 'sha384',
        6 => 'sha512',
        _ => 'unknown($hashAlgorithm)',
      };

  String get signatureAlgorithmName => switch (signatureAlgorithm) {
        0 => 'anonymous',
        1 => 'rsa',
        2 => 'dsa',
        3 => 'ecdsa',
        _ => 'unknown($signatureAlgorithm)',
      };

  Map<String, dynamic> toJson() => <String, dynamic>{
        'version': version,
        'logId': logIdHex,
        'timestampMs': timestampMs,
        'extensions': base64Encode(extensions),
        'hashAlgorithm': hashAlgorithmName,
        'signatureAlgorithm': signatureAlgorithmName,
        'signature': base64Encode(signature),
      };

  @override
  String toString() =>
      'SignedCertificateTimestamp(v$version, log=$logIdHex, '
      'timestamp=$timestampMs, $hashAlgorithmName/$signatureAlgorithmName)';
}

class _ByteReader {
  final Uint8List _bytes;
  int _offset = 0;

  _ByteReader(List<int> bytes)
      : _bytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

  int get remaining => _bytes.length - _offset;
  bool get isDone => _offset >= _bytes.length;

  int readUint8(String what) {
    if (remaining < 1) {
      throw FormatException('Truncated SCT $what');
    }
    return _bytes[_offset++];
  }

  Uint8List readBytes(int length, String what) {
    if (length < 0 || remaining < length) {
      throw FormatException('Truncated SCT $what');
    }
    final out = Uint8List.sublistView(_bytes, _offset, _offset + length);
    _offset += length;
    return Uint8List.fromList(out);
  }

  int readUint16(String what) {
    if (remaining < 2) {
      throw FormatException('Truncated SCT $what');
    }
    final value = (_bytes[_offset] << 8) | _bytes[_offset + 1];
    _offset += 2;
    return value;
  }

  int readUint64(String what) {
    if (remaining < 8) {
      throw FormatException('Truncated SCT $what');
    }
    var value = 0;
    for (var i = 0; i < 8; i++) {
      value = (value << 8) | _bytes[_offset + i];
    }
    _offset += 8;
    return value;
  }
}

/// Parses a serialized RFC 6962 `SignedCertificateTimestampList`.
///
/// Throws [FormatException] for malformed/truncated input, invalid list
/// lengths, unknown SCT versions, invalid log ids or algorithm identifiers.
List<SignedCertificateTimestamp> parseSctList(List<int> bytes) {
  final reader = _ByteReader(bytes);
  if (reader.remaining == 0) {
    throw const FormatException('Empty SCT list');
  }
  final listLength = reader.readUint16('list length');
  if (listLength != reader.remaining) {
    throw FormatException(
      'Invalid SCT list length: declared $listLength, '
      'remaining ${reader.remaining}',
    );
  }
  if (listLength == 0) return const <SignedCertificateTimestamp>[];
  final listReader = _ByteReader(reader.readBytes(listLength, 'list body'));
  final out = <SignedCertificateTimestamp>[];
  while (!listReader.isDone) {
    final sctLength = listReader.readUint16('entry length');
    if (sctLength == 0) {
      throw const FormatException('Empty SCT entry');
    }
    final entryBytes = listReader.readBytes(sctLength, 'entry body');
    out.add(_parseSingleSct(entryBytes));
  }
  return List<SignedCertificateTimestamp>.unmodifiable(out);
}

/// Alias with a descriptive name for extension callers.
List<SignedCertificateTimestamp> parseCertificateTransparencySctList(
  List<int> bytes,
) =>
    parseSctList(bytes);

/// Parses a base64-encoded SCT list (standard or URL-safe base64).
List<SignedCertificateTimestamp> parseSctListBase64(String base64Text) {
  final trimmed = base64Text.trim();
  if (trimmed.isEmpty) {
    throw const FormatException('Empty base64 SCT list');
  }
  final normalized = base64.normalize(trimmed);
  return parseSctList(base64.decode(normalized));
}

SignedCertificateTimestamp _parseSingleSct(Uint8List bytes) {
  final reader = _ByteReader(bytes);
  final version = reader.readUint8('version');
  if (version != 0) {
    throw FormatException('Unsupported SCT version: $version');
  }
  final logId = reader.readBytes(32, 'log id');
  if (logId.every((b) => b == 0)) {
    throw const FormatException('Invalid all-zero SCT log id');
  }
  final timestampMs = reader.readUint64('timestamp');
  final extensionsLength = reader.readUint16('extensions length');
  final extensions = reader.readBytes(extensionsLength, 'extensions');
  final hashAlgorithm = reader.readUint8('hash algorithm');
  if (hashAlgorithm > 6) {
    throw FormatException('Unsupported SCT hash algorithm: $hashAlgorithm');
  }
  final signatureAlgorithm = reader.readUint8('signature algorithm');
  if (signatureAlgorithm > 3) {
    throw FormatException(
      'Unsupported SCT signature algorithm: $signatureAlgorithm',
    );
  }
  final signatureLength = reader.readUint16('signature length');
  if (signatureLength == 0) {
    throw const FormatException('Empty SCT signature');
  }
  final signature = reader.readBytes(signatureLength, 'signature');
  if (!reader.isDone) {
    throw FormatException(
      'Trailing bytes after SCT entry: ${reader.remaining}',
    );
  }
  return SignedCertificateTimestamp(
    version: version,
    logId: logId,
    timestampMs: timestampMs,
    extensions: extensions,
    hashAlgorithm: hashAlgorithm,
    signatureAlgorithm: signatureAlgorithm,
    signature: signature,
  );
}

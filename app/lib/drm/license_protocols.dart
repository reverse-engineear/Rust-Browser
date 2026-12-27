// Shared transport, error and crypto helpers for the protocol-level FairPlay
// and PlayReady license exchange codecs.
//
// This file contains no Flutter/FFI dependencies. It intentionally implements
// only transport-level HTTP and small primitives (hex/base64 normalization,
// SHA-1, AES-ECB) that both protocol codecs need. It does NOT implement a
// platform CDM or device certificate store.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cenc_crypto.dart';

/// Error raised by the protocol layer. [code] is a stable machine-readable
/// identifier, [numericCode] holds a protocol/HRESULT/custom numeric code when
/// available, and [httpStatus] is set when an HTTP response caused the error.
class LicenseProtocolException implements Exception {
  final String code;
  final String message;
  final int? httpStatus;
  final int? numericCode;
  final bool retryable;

  const LicenseProtocolException(
    this.code,
    this.message, {
    this.httpStatus,
    this.numericCode,
    this.retryable = false,
  });

  @override
  String toString() {
    final parts = <String>[code];
    if (httpStatus != null) parts.add('HTTP $httpStatus');
    if (numericCode != null) {
      parts.add('0x${numericCode!.toRadixString(16).toUpperCase()}');
    }
    return 'LicenseProtocolException(${parts.join(', ')}): $message';
  }
}

/// A single HTTP request produced by a license client. The body is always bytes
/// so binary FairPlay SPC/CKC and text PlayReady SOAP payloads share one path.
class LicenseHttpRequest {
  final Uri uri;
  final String method;
  final Map<String, String> headers;
  final Uint8List body;
  final Duration timeout;

  const LicenseHttpRequest({
    required this.uri,
    this.method = 'POST',
    this.headers = const {},
    required this.body,
    this.timeout = const Duration(seconds: 20),
  });

  String? header(String name) {
    final lower = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }
}

class LicenseHttpResponse {
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List body;

  const LicenseHttpResponse({
    required this.statusCode,
    this.headers = const {},
    required this.body,
  });

  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  String get bodyText => utf8.decode(body, allowMalformed: true);

  String? header(String name) {
    final lower = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }
}

/// Injectable HTTP transport. Tests and platform integrations can supply a
/// deterministic implementation; the default [IoSocketLicenseHttpTransport]
/// performs a real `dart:io` HTTP(S) POST with a hard timeout and body cap.
abstract class LicenseHttpTransport {
  Future<LicenseHttpResponse> send(LicenseHttpRequest request);
}

class IoSocketLicenseHttpTransport implements LicenseHttpTransport {
  final int maxResponseBytes;
  final bool followRedirects;

  const IoSocketLicenseHttpTransport({
    this.maxResponseBytes = 16 * 1024 * 1024,
    this.followRedirects = true,
  });

  @override
  Future<LicenseHttpResponse> send(LicenseHttpRequest request) async {
    final client = HttpClient()
      ..connectionTimeout = request.timeout
      ..userAgent = 'rust_browser-drm/1.0';
    try {
      return await _send(client, request).timeout(request.timeout);
    } on TimeoutException {
      throw LicenseProtocolException(
        'timeout',
        'License request to ${request.uri} timed out after '
            '${request.timeout.inMilliseconds} ms',
        retryable: true,
      );
    } on LicenseProtocolException {
      rethrow;
    } on SocketException catch (e) {
      throw LicenseProtocolException(
        'network',
        'License request to ${request.uri} failed: ${e.message}',
        retryable: true,
      );
    } on HandshakeException catch (e) {
      throw LicenseProtocolException(
        'tls',
        'TLS handshake with ${request.uri} failed: ${e.message}',
        retryable: false,
      );
    } on HttpException catch (e) {
      throw LicenseProtocolException(
        'http',
        'HTTP error talking to ${request.uri}: ${e.message}',
        retryable: true,
      );
    } catch (e) {
      throw LicenseProtocolException(
        'network',
        'License request to ${request.uri} failed: $e',
        retryable: true,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<LicenseHttpResponse> _send(
      HttpClient client, LicenseHttpRequest request) async {
    final uri = request.uri;
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw LicenseProtocolException(
        'invalidUrl',
        'License URL must be http(s): $uri',
      );
    }
    final req = await client.openUrl(request.method, uri);
    req.followRedirects = followRedirects;
    final lowerHeaders = <String>{};
    request.headers.forEach((name, value) {
      final lower = name.toLowerCase();
      if (lower == 'content-length' || lower == 'host') return;
      lowerHeaders.add(lower);
      req.headers.set(name, value, preserveHeaderCase: true);
    });
    if (!lowerHeaders.contains('content-type')) {
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    }
    req.contentLength = request.body.length;
    if (request.body.isNotEmpty) req.add(request.body);
    final response = await req.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (builder.length + chunk.length > maxResponseBytes) {
        throw LicenseProtocolException(
          'responseTooLarge',
          'License response exceeded $maxResponseBytes bytes',
        );
      }
      builder.add(chunk);
    }
    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(',');
    });
    return LicenseHttpResponse(
      statusCode: response.statusCode,
      headers: headers,
      body: builder.takeBytes(),
    );
  }
}

/// Lenient base64 decoding for protocol fields that may contain whitespace,
/// URL-safe alphabet, or missing padding. Returns null on invalid input.
Uint8List? decodeBase64Lenient(String input) {
  var t = input.replaceAll(RegExp(r'\s+'), '');
  if (t.isEmpty) return Uint8List(0);
  t = t.replaceAll('-', '+').replaceAll('_', '/');
  while (t.length % 4 != 0) {
    t += '=';
  }
  try {
    return Uint8List.fromList(base64Decode(t));
  } catch (_) {
    return null;
  }
}

/// Strict base64 decode that throws a [LicenseProtocolException] on malformed
/// input (used by license codecs where silent garbage is unacceptable).
Uint8List decodeBase64Strict(String input, {String field = 'base64'}) {
  final decoded = decodeBase64Lenient(input);
  if (decoded == null) {
    throw LicenseProtocolException('invalidBase64', 'Malformed $field value');
  }
  return decoded;
}

Uint8List? tryHexToBytes(String input) {
  var t = input.trim().replaceFirst(RegExp(r'^0[xX]'), '');
  t = t.replaceAll(RegExp(r'[\s:-]'), '');
  if (t.isEmpty || t.length.isOdd || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(t)) {
    return null;
  }
  return hexToBytes(t);
}

String licenseBytesToHex(List<int> bytes) => bytesToHex(bytes);

/// Normalize a content key supplied as hex (32/48/64 chars) or base64
/// (16/24/32 bytes). Returns lowercase hex or null when invalid.
String? normalizeContentKeyHex(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final hex = tryHexToBytes(trimmed);
  if (hex != null && (hex.length == 16 || hex.length == 24 || hex.length == 32)) {
    return bytesToHex(hex);
  }
  final b64 = decodeBase64Lenient(trimmed);
  if (b64 != null && (b64.length == 16 || b64.length == 24 || b64.length == 32)) {
    return bytesToHex(b64);
  }
  return null;
}

/// Normalize a KID given as 32 hex digits, dashed GUID or (optionally) 16-byte
/// base64. Returns lowercase 32-char hex or null.
String? normalizeKidHexValue(String value, {bool base64LittleEndianGuid = false}) {
  var t = value.trim();
  if (t.isEmpty) return null;
  final hex = tryHexToBytes(t);
  if (hex != null && hex.length == 16) return bytesToHex(hex);
  final b64 = decodeBase64Lenient(t);
  if (b64 != null && b64.length == 16) {
    return bytesToHex(
        base64LittleEndianGuid ? playReadyGuidToKidBytes(b64) : b64);
  }
  return null;
}

/// PlayReady stores GUID KIDs as (DWORD, WORD, WORD, 8 bytes) little-endian.
/// Convert those 16 bytes to a canonical CENC big-endian KID byte array.
Uint8List playReadyGuidToKidBytes(List<int> guidBytes) {
  if (guidBytes.length != 16) {
    throw ArgumentError('PlayReady GUID must be 16 bytes');
  }
  return Uint8List.fromList(<int>[
    guidBytes[3], guidBytes[2], guidBytes[1], guidBytes[0],
    guidBytes[5], guidBytes[4],
    guidBytes[7], guidBytes[6],
    ...guidBytes.sublist(8),
  ]);
}

/// Inverse of [playReadyGuidToKidBytes]: canonical KID bytes -> PlayReady LE
/// GUID bytes suitable for base64 encoding in a WRMHEADER `KID VALUE`.
Uint8List kidBytesToPlayReadyGuid(List<int> kidBytes) {
  if (kidBytes.length != 16) {
    throw ArgumentError('KID must be 16 bytes');
  }
  return Uint8List.fromList(<int>[
    kidBytes[3], kidBytes[2], kidBytes[1], kidBytes[0],
    kidBytes[5], kidBytes[4],
    kidBytes[7], kidBytes[6],
    ...kidBytes.sublist(8),
  ]);
}

// ---------------------------------------------------------------------------
// SHA-1 (RFC 3174) - used by the FairPlay CKC anti-replay wrap key derivation.
// ---------------------------------------------------------------------------

/// Pure-Dart SHA-1 digest. Used only for the FairPlay anti-replay key
/// derivation (`wrapKey = AES-ECB(SHA1(R1)[:16], antiReplaySeed)`), not for
/// signatures.
Uint8List sha1Digest(List<int> data) {
  final msg = Uint8List.fromList(data);
  final bitLen = msg.length * 8;
  final padLen = ((56 - (msg.length + 1) % 64) + 64) % 64;
  final padded = Uint8List(msg.length + 1 + padLen + 8);
  padded.setAll(0, msg);
  padded[msg.length] = 0x80;
  final bd = ByteData.sublistView(padded);
  final lenHigh = (bitLen ~/ 0x100000000) & 0xffffffff;
  final lenLow = bitLen & 0xffffffff;
  bd.setUint32(padded.length - 8, lenHigh);
  bd.setUint32(padded.length - 4, lenLow);

  var h0 = 0x67452301;
  var h1 = 0xefcdab89;
  var h2 = 0x98badcfe;
  var h3 = 0x10325476;
  var h4 = 0xc3d2e1f0;
  final w = Uint32List(80);

  int rotl(int v, int n) => ((v << n) | (v >> (32 - n))) & 0xffffffff;

  for (var off = 0; off < padded.length; off += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bd.getUint32(off + i * 4);
    }
    for (var i = 16; i < 80; i++) {
      w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4;
    for (var i = 0; i < 80; i++) {
      int f, k;
      if (i < 20) {
        f = (b & c) | ((~b & 0xffffffff) & d);
        k = 0x5a827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = 0x6ed9eba1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = 0x8f1bbcdc;
      } else {
        f = b ^ c ^ d;
        k = 0xca62c1d6;
      }
      final temp = (rotl(a, 5) + f + e + k + w[i]) & 0xffffffff;
      e = d;
      d = c;
      c = rotl(b, 30);
      b = a;
      a = temp;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
  }
  final out = Uint8List(20);
  final obd = ByteData.sublistView(out);
  obd.setUint32(0, h0);
  obd.setUint32(4, h1);
  obd.setUint32(8, h2);
  obd.setUint32(12, h3);
  obd.setUint32(16, h4);
  return out;
}

// ---------------------------------------------------------------------------
// AES-ECB helpers (single/multi block, no padding).
// ---------------------------------------------------------------------------

Uint8List aesEcbCrypt(List<int> key, List<int> data, {required bool encrypt}) {
  if (key.length != 16 && key.length != 24 && key.length != 32) {
    throw ArgumentError('AES key must be 16, 24 or 32 bytes');
  }
  if (data.length % 16 != 0) {
    throw ArgumentError('AES-ECB data must be a multiple of 16 bytes');
  }
  final aes = AesBlockCipher(key);
  final out = Uint8List(data.length);
  for (var off = 0; off < data.length; off += 16) {
    final block = Uint8List.fromList(data.sublist(off, off + 16));
    final result = encrypt ? aes.encryptBlock(block) : aes.decryptBlock(block);
    out.setAll(off, result);
  }
  return out;
}

Uint8List aesEcbEncrypt(List<int> key, List<int> data) =>
    aesEcbCrypt(key, data, encrypt: true);

Uint8List aesEcbDecrypt(List<int> key, List<int> data) =>
    aesEcbCrypt(key, data, encrypt: false);

String errorCodeHex(int code) =>
    '0x${code.toUnsigned(32).toRadixString(16).toUpperCase()}';

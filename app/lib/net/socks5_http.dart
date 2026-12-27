// Minimal HTTP/1.1 client over a real SOCKS5 tunnel.
//
// Dart's `HttpClient` cannot route through SOCKS proxies. This transport
// performs the SOCKS5 CONNECT handshake, optionally upgrades the tunnel to
// TLS using `SecureSocket.secure` (with an explicit peer certificate
// callback), sends a single HTTP/1.1 request, and parses the response:
//   - Content-Length, chunked transfer encoding, and read-to-EOF bodies
//   - gzip/deflate content decoding
//   - 1xx interim responses
//   - response size limits and end-to-end timeouts
// Redirects, cookies, caching and HSTS are handled by PageLoader on top.
// Each request uses one tunnel (Connection: close) rather than a keep-alive
// pool.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'socks5.dart';

/// Non-retryable/retryable HTTP error from the tunnel transport.
class TunnelHttpException extends HttpException {
  final bool retryable;

  const TunnelHttpException(
    super.message, {
    super.uri,
    this.retryable = false,
  });

  @override
  String toString() => 'TunnelHttpException: $message';
}

/// Response from a single HTTP/1.1 exchange over a SOCKS5 tunnel.
class Socks5HttpResponse {
  final int statusCode;
  final String reasonPhrase;
  final Map<String, List<String>> headerValues;
  final Map<String, String> headers;
  final Uint8List body;
  final String protocolVersion;
  final String? alpnProtocol;
  final X509Certificate? certificate;

  const Socks5HttpResponse({
    required this.statusCode,
    required this.reasonPhrase,
    required this.headerValues,
    required this.headers,
    required this.body,
    required this.protocolVersion,
    this.alpnProtocol,
    this.certificate,
  });
}

class Socks5HttpClient {
  const Socks5HttpClient();

  /// Sends one HTTP request for [uri] through [proxy].
  Future<Socks5HttpResponse> send({
    required Socks5Endpoint proxy,
    required Uri uri,
    String method = 'GET',
    Map<String, String> headers = const {},
    Uint8List? bodyBytes,
    String? contentType,
    String? accept,
    int maxBytes = 25 * 1024 * 1024,
    Duration timeout = const Duration(seconds: 30),
    bool Function(X509Certificate certificate, String host, int port)?
        onBadCertificate,
    List<String> supportedProtocols = const ['http/1.1'],
  }) async {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw TunnelHttpException('Unsupported scheme "${uri.scheme}" for $uri',
          uri: uri);
    }
    if (uri.host.isEmpty) {
      throw TunnelHttpException('No host in URI $uri', uri: uri);
    }
    final upperMethod = method.toUpperCase();
    final targetPort = proxyEffectivePortForUri(uri);
    final stopwatch = Stopwatch()..start();

    Duration remaining() {
      final left = timeout - stopwatch.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException(
          'SOCKS HTTP request timed out after ${timeout.inMilliseconds}ms '
          'for $uri',
          timeout,
        );
      }
      return left;
    }

    Socket? rawSocket;
    Socks5Tunnel? tunnel;
    Socket? activeSocket;
    BufferedSocketReader? reader;
    X509Certificate? observedCert;
    SecureSocket? secureSocket;
    try {
      tunnel = await const Socks5Client().connect(
        proxy: proxy,
        targetHost: uri.host,
        targetPort: targetPort,
        timeout: remaining(),
      );
      rawSocket = tunnel.socket;
      if (scheme == 'https') {
        if (tunnel.reader.bufferedBytes != 0) {
          throw TunnelHttpException(
            'Unexpected bytes buffered before TLS upgrade for $uri',
            uri: uri,
          );
        }
        tunnel.reader.detach();
        final upgradeTimeout = remaining();
        secureSocket = await SecureSocket.secure(
          tunnel.socket,
          host: uri.host,
          supportedProtocols: supportedProtocols,
          onBadCertificate: (cert) {
            observedCert = cert;
            final callback = onBadCertificate;
            if (callback == null) return false;
            return callback(cert, uri.host, targetPort);
          },
        ).timeout(upgradeTimeout);
        observedCert ??= secureSocket.peerCertificate;
        activeSocket = secureSocket;
        reader = BufferedSocketReader(secureSocket);
      } else {
        activeSocket = tunnel.socket;
        reader = tunnel.reader;
      }

      final outHeaders = <String, String>{};
      for (final entry in headers.entries) {
        final name = entry.key.trim();
        if (name.isEmpty) continue;
        final lower = name.toLowerCase();
        if (lower == 'host' ||
            lower == 'connection' ||
            lower == 'content-length' ||
            lower == 'transfer-encoding' ||
            lower == 'accept-encoding' ||
            lower == 'upgrade') {
          continue;
        }
        outHeaders[name] = _sanitizeHeaderValue(entry.value);
      }
      final defaultPort = scheme == 'https' ? 443 : 80;
      final hostHeader = uri.host.contains(':') && !uri.host.startsWith('[')
          ? '[${uri.host}]${targetPort == defaultPort ? '' : ':$targetPort'}'
          : '${uri.host}${targetPort == defaultPort ? '' : ':$targetPort'}';
      outHeaders['Host'] = hostHeader;
      outHeaders['Connection'] = 'close';
      outHeaders['Accept-Encoding'] = 'gzip, deflate';
      if (!outHeaders.keys.any((k) => k.toLowerCase() == 'user-agent')) {
        outHeaders['User-Agent'] = 'RustBrowser/0.1';
      }
      final payload = bodyBytes ?? Uint8List(0);
      final hasBody = bodyBytes != null ||
          upperMethod == 'POST' ||
          upperMethod == 'PUT' ||
          upperMethod == 'PATCH';
      if (hasBody) {
        outHeaders['Content-Length'] = '${payload.length}';
        if (contentType != null &&
            contentType.trim().isNotEmpty &&
            !outHeaders.keys.any((k) => k.toLowerCase() == 'content-type')) {
          outHeaders['Content-Type'] = _sanitizeHeaderValue(contentType.trim());
        } else if (!outHeaders.keys
            .any((k) => k.toLowerCase() == 'content-type')) {
          outHeaders['Content-Type'] = 'application/x-www-form-urlencoded';
        }
      } else if (accept != null && accept.isNotEmpty) {
        outHeaders.removeWhere((k, _) => k.toLowerCase() == 'accept');
        outHeaders['Accept'] = _sanitizeHeaderValue(accept);
      }
      final path = uri.path.isEmpty ? '/' : uri.path;
      final target = uri.hasQuery ? '$path?${uri.query}' : path;
      final head = StringBuffer()
        ..write('$upperMethod $target HTTP/1.1\r\n');
      outHeaders.forEach((name, value) {
        head.write('$name: $value\r\n');
      });
      head.write('\r\n');
      activeSocket.add(utf8.encode(head.toString()));
      if (hasBody && payload.isNotEmpty) activeSocket.add(payload);
      await activeSocket.flush().timeout(remaining());

      // Parse response headers, skipping any 1xx interim responses.
      ResponseHead responseHead;
      var interimCount = 0;
      while (true) {
        final headerBytes = await reader.readUntil(
          const [13, 10, 13, 10],
          maxBytes: 64 * 1024,
          timeout: remaining(),
        );
        responseHead = _parseResponseHead(headerBytes, uri);
        if (responseHead.statusCode >= 100 &&
            responseHead.statusCode < 200 &&
            responseHead.statusCode != 101) {
          interimCount++;
          if (interimCount > 5) {
            throw TunnelHttpException('Too many 1xx interim responses for $uri',
                uri: uri);
          }
          continue;
        }
        break;
      }

      final status = responseHead.statusCode;
      final transferEncoding =
          responseHead.headers['transfer-encoding']?.toLowerCase() ?? '';
      final contentLengthRaw = responseHead.headers['content-length'];
      Uint8List body;
      if (upperMethod == 'HEAD' || status == 204 || status == 304) {
        body = Uint8List(0);
      } else if (transferEncoding.contains('chunked')) {
        body = await _readChunkedBody(reader, maxBytes, remaining);
      } else if (contentLengthRaw != null) {
        final length = int.tryParse(contentLengthRaw.trim());
        if (length == null || length < 0) {
          throw TunnelHttpException(
              'Invalid Content-Length "$contentLengthRaw" for $uri',
              uri: uri);
        }
        if (length > maxBytes) {
          throw TunnelHttpException(
            'Response body exceeds $maxBytes bytes for $uri',
            uri: uri,
          );
        }
        body = length == 0 ? Uint8List(0) : await reader.readExact(length, remaining());
      } else if (status == 101) {
        body = Uint8List(0);
      } else {
        body = await _readToEnd(reader, maxBytes, remaining, uri);
      }

      body = _decodeContentEncoding(body, responseHead.headers, maxBytes, uri);

      return Socks5HttpResponse(
        statusCode: status,
        reasonPhrase: responseHead.reasonPhrase,
        headerValues: responseHead.headerValues,
        headers: responseHead.headers,
        body: body,
        protocolVersion: responseHead.protocolVersion,
        alpnProtocol: secureSocket?.selectedProtocol,
        certificate: observedCert,
      );
    } on TimeoutException {
      throw TimeoutException(
        'SOCKS HTTP request timed out after ${timeout.inMilliseconds}ms '
        'for $uri',
        timeout,
      );
    } finally {
      try {
        reader?.detach();
      } catch (_) {}
      if (secureSocket != null) {
        try {
          secureSocket.destroy();
        } catch (_) {}
      } else if (rawSocket != null) {
        try {
          rawSocket.destroy();
        } catch (_) {}
      } else {
        tunnel?.close();
      }
    }
  }

  static String _sanitizeHeaderValue(String value) =>
      value.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();

  static ResponseHead _parseResponseHead(Uint8List bytes, Uri uri) {
    final text = latin1.decode(bytes, allowInvalid: true);
    final lines = text.split('\n');
    if (lines.isEmpty || lines.first.trim().isEmpty) {
      throw TunnelHttpException('Empty HTTP response for $uri', uri: uri);
    }
    final statusLine = lines.first.replaceAll('\r', '').trim();
    final match = RegExp(r'^HTTP/(\d+\.\d+)\s+(\d{3})(?:\s+(.*))?$')
        .firstMatch(statusLine);
    if (match == null) {
      throw TunnelHttpException(
          'Malformed HTTP status line "$statusLine" for $uri',
          uri: uri);
    }
    final protocolVersion = match.group(1)!;
    final status = int.parse(match.group(2)!);
    final reason = (match.group(3) ?? '').trim();
    final headerValues = <String, List<String>>{};
    String? lastName;
    for (var i = 1; i < lines.length; i++) {
      var line = lines[i];
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      if (line.isEmpty) continue;
      if ((line.startsWith(' ') || line.startsWith('\t')) &&
          lastName != null) {
        final values = headerValues[lastName]!;
        values[values.length - 1] =
            '${values.last} ${line.trim()}';
        continue;
      }
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim().toLowerCase();
      final value = line.substring(colon + 1).trim();
      if (name.isEmpty) continue;
      headerValues.putIfAbsent(name, () => <String>[]).add(value);
      lastName = name;
    }
    final headers = <String, String>{};
    headerValues.forEach((name, values) {
      headers[name] = values.join(', ');
    });
    return ResponseHead(
      protocolVersion: protocolVersion,
      statusCode: status,
      reasonPhrase: reason,
      headerValues: headerValues,
      headers: headers,
    );
  }

  static Future<Uint8List> _readChunkedBody(
    BufferedSocketReader reader,
    int maxBytes,
    Duration Function() remaining,
  ) async {
    final builder = BytesBuilder(copy: false);
    while (true) {
      final lineBytes = await reader.readUntil(
        const [13, 10],
        maxBytes: 8 * 1024,
        timeout: remaining(),
      );
      final line = latin1.decode(lineBytes, allowInvalid: true).trim();
      if (line.isEmpty) continue;
      final sizePart = line.split(';').first.trim();
      final size = int.tryParse(sizePart, radix: 16);
      if (size == null || size < 0) {
        throw TunnelHttpException('Invalid chunk size "$line"');
      }
      if (size == 0) {
        // Consume optional trailer headers until the blank line.
        var trailerBytes = 0;
        while (true) {
          final trailer = await reader.readUntil(
            const [13, 10],
            maxBytes: 8 * 1024,
            timeout: remaining(),
          );
          trailerBytes += trailer.length;
          if (trailer.isEmpty || trailerBytes > 64 * 1024) break;
        }
        break;
      }
      if (builder.length + size > maxBytes) {
        throw const TunnelHttpException('Response body exceeds size limit');
      }
      final chunk = await reader.readExact(size, remaining());
      builder.add(chunk);
      final crlf = await reader.readExact(2, remaining());
      if (crlf[0] != 13 || crlf[1] != 10) {
        throw const TunnelHttpException('Malformed chunk terminator');
      }
    }
    return builder.takeBytes();
  }

  static Future<Uint8List> _readToEnd(
    BufferedSocketReader reader,
    int maxBytes,
    Duration Function() remaining,
    Uri uri,
  ) async {
    final builder = BytesBuilder(copy: false);
    while (true) {
      final chunk = await reader.readChunk(remaining());
      if (chunk == null) break;
      if (builder.length + chunk.length > maxBytes) {
        throw TunnelHttpException(
          'Response body exceeds $maxBytes bytes for $uri',
          uri: uri,
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static Uint8List _decodeContentEncoding(
    Uint8List body,
    Map<String, String> headers,
    int maxBytes,
    Uri uri,
  ) {
    final raw = headers['content-encoding'];
    if (raw == null || raw.trim().isEmpty || body.isEmpty) return body;
    final encodings = raw
        .split(',')
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty && e != 'identity')
        .toList();
    if (encodings.isEmpty) return body;
    var decoded = body;
    for (final encoding in encodings.reversed) {
      try {
        if (encoding == 'gzip' || encoding == 'x-gzip') {
          decoded = Uint8List.fromList(gzip.decode(decoded));
        } else if (encoding == 'deflate') {
          try {
            decoded = Uint8List.fromList(zlib.decode(decoded));
          } catch (_) {
            decoded = Uint8List.fromList(
                ZLibDecoder(raw: true).convert(decoded));
          }
        } else {
          throw TunnelHttpException(
              'Unsupported Content-Encoding "$encoding" for $uri',
              uri: uri);
        }
      } on TunnelHttpException {
        rethrow;
      } catch (error) {
        throw TunnelHttpException(
          'Failed to decode $encoding response body for $uri: $error',
          uri: uri,
        );
      }
      if (decoded.length > maxBytes) {
        throw TunnelHttpException(
          'Decoded response body exceeds $maxBytes bytes for $uri',
          uri: uri,
        );
      }
    }
    return decoded;
  }
}

class ResponseHead {
  final String protocolVersion;
  final int statusCode;
  final String reasonPhrase;
  final Map<String, List<String>> headerValues;
  final Map<String, String> headers;

  const ResponseHead({
    required this.protocolVersion,
    required this.statusCode,
    required this.reasonPhrase,
    required this.headerValues,
    required this.headers,
  });
}

int proxyEffectivePortForUri(Uri uri) {
  if (uri.hasPort) return uri.port;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https' || scheme == 'wss') return 443;
  return 80;
}

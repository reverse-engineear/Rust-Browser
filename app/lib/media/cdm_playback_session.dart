// License transport/provider layer for EME → native CDM / MSE playback.
//
// The bridge can obtain license responses from:
//   1. `onLicenseRequest` (sync or async callback; highest precedence),
//   2. an [EmeLicenseTransport] (for example [HttpEmeLicenseTransport]),
//   3. static external keys / key map / externalKeyProvider (FFmpeg CENC path).
//
// A transport is intentionally small and testable: it receives the EME host
// request and returns an [EmeLicenseResponse] (or a raw value normalized by the
// caller). HTTP failures are mapped to an error response instead of throwing so
// the bridge can report an honest `jsEmeError` and/or fall back.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'platform_cdm.dart';

/// Backend labels exposed in EME status snapshots.
class EmeCdmBackend {
  static const String native = 'native';
  static const String external = 'external';
  static const String clear = 'clear';

  EmeCdmBackend._();
}

/// Builds the HTTP body for a license request.
typedef EmeLicenseBodyBuilder = FutureOr<List<int>> Function(
    EmeHostRequest request);

/// Builds HTTP headers for a license request.
typedef EmeLicenseHeadersBuilder = FutureOr<Map<String, String>> Function(
    EmeHostRequest request);

/// Resolves a license server URL for a request.
typedef EmeLicenseUrlResolver = FutureOr<String?> Function(
    EmeHostRequest request);

/// Custom parser for a successful HTTP license response body.
typedef EmeLicenseHttpResponseParser = EmeLicenseResponse Function(
  int statusCode,
  Map<String, String> headers,
  Uint8List body,
  EmeHostRequest request,
);

/// Interface for license servers / host license providers.
///
/// Implementations return an [EmeLicenseResponse] with license bytes, external
/// keys, host messages and/or an `error`. They should not throw for expected
/// server failures; returning `EmeLicenseResponse.error(...)` keeps error
/// mapping deterministic.
abstract class EmeLicenseTransport {
  const EmeLicenseTransport();

  Future<EmeLicenseResponse> requestLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  });

  /// Releases any transport resources (HTTP client pools etc).
  Future<void> close() async {}
}

/// Adapts an `onLicenseRequest` callback (sync or async) into a transport.
class CallbackEmeLicenseTransport extends EmeLicenseTransport {
  final EmeLicenseRequestCallback callback;

  const CallbackEmeLicenseTransport(this.callback);

  @override
  Future<EmeLicenseResponse> requestLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  }) async {
    final raw = await Future<Object?>.sync(() => callback(request));
    final normalized = normalizeEmeLicenseResponse(raw, request);
    if (normalized == null) {
      return EmeLicenseResponse.error(
        'License callback returned no response for ${request.keySystem}',
      );
    }
    return normalized;
  }
}

/// HTTP license server transport (`POST` by default).
///
/// Request defaults:
/// - URL: [url] or [urlResolver].
/// - Headers: [headers] merged with [headersBuilder] and per-call headers.
/// - Body: explicit `body` argument, else [bodyBuilder], else
///   `request.dataHex` bytes when non-empty, else `request.initDataHex` bytes.
///
/// Response mapping:
/// - `2xx`: [responseParser] when supplied; otherwise JSON body is decoded via
///   [normalizeEmeLicenseResponse] (supporting `licenseHex`, `licenseBase64`,
///   `keys`/`keyMap`, `messages`, `status`, `error`), and non-JSON body bytes
///   become raw license bytes.
/// - non-`2xx`: `EmeLicenseResponse.error('License server HTTP <code>: ...')`
///   with JSON `error`/`message` extracted when available.
/// - network/timeout errors: `EmeLicenseResponse.error(...)`.
class HttpEmeLicenseTransport implements EmeLicenseTransport {
  final String? url;
  final EmeLicenseUrlResolver? urlResolver;
  final String method;
  final Map<String, String> headers;
  final EmeLicenseHeadersBuilder? headersBuilder;
  final EmeLicenseBodyBuilder? bodyBuilder;
  final EmeLicenseHttpResponseParser? responseParser;
  final Duration timeout;
  final HttpClient? _injectedClient;
  final bool _ownsClient;
  HttpClient? _ownedClient;
  final bool followRedirects;
  final int maxRedirects;

  HttpEmeLicenseTransport({
    this.url,
    this.urlResolver,
    this.method = 'POST',
    Map<String, String> headers = const <String, String>{},
    this.headersBuilder,
    this.bodyBuilder,
    this.responseParser,
    this.timeout = const Duration(seconds: 15),
    HttpClient? client,
    this.followRedirects = true,
    this.maxRedirects = 5,
  })  : headers = Map<String, String>.unmodifiable(headers),
        _injectedClient = client,
        _ownsClient = client == null;

  HttpClient _client() =>
      _injectedClient ?? (_ownedClient ??= HttpClient());

  Future<EmeLicenseResponse> requestLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  }) async {
    String resolvedUrl = '';
    if (url != null && url.trim().isNotEmpty) {
      resolvedUrl = url.trim();
    } else if (urlResolver != null) {
      try {
        resolvedUrl = (await Future<String?>.sync(() => urlResolver!(request)))
                ?.trim() ??
            '';
      } catch (e) {
        return EmeLicenseResponse.error('License URL resolver failed: $e');
      }
    }
    if (resolvedUrl.isEmpty) {
      resolvedUrl = (this.url ?? '').trim();
    }
    if (resolvedUrl.isEmpty) {
      return EmeLicenseResponse.error(
        'License transport URL is not configured for ${request.keySystem}',
      );
    }
    final Uri uri;
    try {
      uri = Uri.parse(resolvedUrl);
      if (!uri.hasScheme || (uri.scheme != 'http' && uri.scheme != 'https')) {
        return EmeLicenseResponse.error(
          'License transport URL must be http(s): $resolvedUrl',
        );
      }
    } catch (e) {
      return EmeLicenseResponse.error('Invalid license server URL: $e');
    }

    final mergedHeaders = <String, String>{...this.headers};
    if (headersBuilder != null) {
      try {
        final extra =
            await Future<Map<String, String>>.sync(() => headersBuilder!(request));
        extra.forEach((k, v) {
          if (k.trim().isNotEmpty) mergedHeaders[k] = v;
        });
      } catch (e) {
        return EmeLicenseResponse.error('License headers builder failed: $e');
      }
    }
    if (headers != null) {
      headers.forEach((k, v) {
        if (k.trim().isNotEmpty) mergedHeaders[k] = v;
      });
    }

    Uint8List bodyBytes;
    try {
      bodyBytes = await _encodeBody(request, body);
    } catch (e) {
      return EmeLicenseResponse.error('License body encoding failed: $e');
    }

    final client = _client();
    HttpClientRequest? httpRequest;
    try {
      httpRequest = await client.openUrl(method.toUpperCase(), uri);
      httpRequest.followRedirects = followRedirects;
      httpRequest.maxRedirects = maxRedirects;
      mergedHeaders.forEach((k, v) {
        httpRequest!.headers.set(k, v, preserveHeaderCase: false);
      });
      if (mergedHeaders.keys.every((k) => k.toLowerCase() != 'content-type')) {
        httpRequest.headers.set(
          HttpHeaders.contentTypeHeader,
          request.dataBytes.isNotEmpty || bodyBytes.isNotEmpty
              ? 'application/octet-stream'
              : 'application/json',
          preserveHeaderCase: false,
        );
      }
      httpRequest.contentLength = bodyBytes.length;
      if (bodyBytes.isNotEmpty) httpRequest.add(bodyBytes);
      final response = await httpRequest.close().timeout(timeout);
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name.toLowerCase()] = values.join(', ');
      });
      final builder = BytesBuilder(copy: false);
      await response.listen(builder.add).asFuture<void>().timeout(timeout);
      final responseBytes = builder.takeBytes();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final detail = _extractErrorDetail(
          responseBytes,
          responseHeaders['content-type'] ?? '',
        );
        return EmeLicenseResponse.error(
          'License server HTTP ${response.statusCode}'
          '${detail.isEmpty ? '' : ': $detail'}',
        );
      }
      if (responseParser != null) {
        try {
          return responseParser!(
            response.statusCode,
            responseHeaders,
            responseBytes,
            request,
          );
        } catch (e) {
          return EmeLicenseResponse.error(
            'License response parser failed: $e',
          );
        }
      }
      return _parseSuccessBody(
        response.statusCode,
        responseHeaders,
        responseBytes,
        request,
      );
    } on TimeoutException {
      return EmeLicenseResponse.error(
        'License server request timed out after ${timeout.inMilliseconds}ms',
      );
    } on SocketException catch (e) {
      return EmeLicenseResponse.error('License server connection failed: $e');
    } on HandshakeException catch (e) {
      return EmeLicenseResponse.error('License server TLS failed: $e');
    } on HttpException catch (e) {
      return EmeLicenseResponse.error('License server HTTP error: $e');
    } catch (e) {
      return EmeLicenseResponse.error('License server request failed: $e');
    } finally {
      // Nothing to do for injected clients; owned clients stay open across
      // requests and are closed in close().
    }
  }

  Future<Uint8List> _encodeBody(EmeHostRequest request, Object? body) async {
    if (body != null) return _coerceBody(body);
    if (bodyBuilder != null) {
      final out = await Future<List<int>>.sync(() => bodyBuilder!(request));
      return _coerceBody(out);
    }
    if (request.dataBytes.isNotEmpty) return request.dataBytes;
    return request.initDataBytes;
  }

  Uint8List _coerceBody(Object body) {
    if (body is Uint8List) return Uint8List.fromList(body);
    if (body is List<int>) return Uint8List.fromList(body);
    if (body is ByteData) {
      return Uint8List.fromList(body.buffer
          .asUint8List(body.offsetInBytes, body.lengthInBytes));
    }
    if (body is Map || body is List) {
      return Uint8List.fromList(utf8.encode(jsonEncode(body)));
    }
    if (body is String) {
      return Uint8List.fromList(utf8.encode(body));
    }
    return Uint8List.fromList(utf8.encode('$body'));
  }

  EmeLicenseResponse _parseSuccessBody(
    int statusCode,
    Map<String, String> headers,
    Uint8List body,
    EmeHostRequest request,
  ) {
    if (body.isEmpty) {
      return EmeLicenseResponse.error(
        'License server returned an empty response (HTTP $statusCode)',
      );
    }
    final contentType = headers['content-type']?.toLowerCase() ?? '';
    final looksJson = body.first == 0x7b ||
        body.first == 0x5b ||
        contentType.contains('json');
    if (looksJson) {
      try {
        final decoded = jsonDecode(utf8.decode(body));
        final parsed = normalizeEmeLicenseResponse(decoded, request);
        if (parsed != null) return parsed;
      } catch (_) {
        // Not valid JSON despite the hint; fall through to raw bytes.
      }
    }
    return EmeLicenseResponse(
      licenseBytes: Uint8List.fromList(body),
      status: 'usable',
    );
  }

  String _extractErrorDetail(Uint8List body, String contentType) {
    if (body.isEmpty) return '';
    final text = utf8.decode(body, allowMalformed: true).trim();
    if (text.isEmpty) return '';
    final looksJson = text.startsWith('{') ||
        text.startsWith('[') ||
        contentType.toLowerCase().contains('json');
    if (looksJson) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          for (final key in const <String>[
            'error',
            'message',
            'detail',
            'title',
            'reason',
          ]) {
            final value = decoded[key];
            if (value != null) {
              final s = value is String ? value.trim() : '$value'.trim();
              if (s.isNotEmpty) return s;
            }
          }
        }
      } catch (_) {}
    }
    if (text.length > 300) return '${text.substring(0, 300)}…';
    return text;
  }

  @override
  Future<void> close() async {
    if (_ownsClient) {
      _ownedClient?.close(force: true);
      _ownedClient = null;
    }
  }
}

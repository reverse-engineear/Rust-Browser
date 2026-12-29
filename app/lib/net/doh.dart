// Pure-Dart DNS-over-HTTPS (RFC 8484) and DNS-over-TLS (RFC 7858) clients.
//
// DoH uses Dart's [HttpClient] (injectable for tests/custom TLS/proxy
// configuration) with POST or GET (`?dns=<base64url>`), validates HTTP status
// and `application/dns-message` media type, enforces timeouts and response
// size limits, and caches positive answers according to their minimum TTL.
//
// DoT frames DNS messages with the RFC 1035 2-byte length prefix over a TLS
// connection. The connector and connection abstraction are injectable so unit
// tests can run over in-memory full-duplex streams without network access.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'dns.dart';
import 'net_config.dart';

class DohException implements Exception {
  final String message;
  final int? httpStatus;
  final int? rcode;
  final Uri? endpoint;

  const DohException(
    this.message, {
    this.httpStatus,
    this.rcode,
    this.endpoint,
  });

  @override
  String toString() {
    final parts = <String>[message];
    if (httpStatus != null) parts.add('HTTP $httpStatus');
    if (rcode != null) parts.add('rcode=${DnsResponseCode.name(rcode!)}');
    return 'DohException(${parts.join(', ')})';
  }
}

bool _isLoopbackHost(String host) {
  if (host.toLowerCase() == 'localhost') return true;
  final address = InternetAddress.tryParse(host);
  return address != null && address.isLoopback;
}

bool _validateEndpoint(Uri endpoint, bool allowInsecure) {
  final scheme = endpoint.scheme.toLowerCase();
  if (scheme == 'https') return true;
  if (scheme == 'http') {
    return allowInsecure || _isLoopbackHost(endpoint.host);
  }
  return false;
}

/// RFC 8484 DNS-over-HTTPS client.
class DohClient implements DnsResolver {
  final Uri endpoint;
  final Duration timeout;
  final DnsCache cache;
  final bool preferGet;
  final bool allowInsecure;
  final int maxResponseBytes;
  final bool ownsHttpClient;
  final HttpClient httpClient;

  factory DohClient({
    required Uri endpoint,
    HttpClient? httpClient,
    Duration timeout = const Duration(seconds: 5),
    DnsCache? cache,
    bool preferGet = false,
    bool allowInsecure = false,
    int maxResponseBytes = 65535,
  }) {
    if (!_validateEndpoint(endpoint, allowInsecure)) {
      throw ArgumentError.value(
        endpoint.toString(),
        'endpoint',
        'DoH endpoint must be https:// (http:// is allowed only for loopback '
            'or when allowInsecure is true)',
      );
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(maxResponseBytes, 'maxResponseBytes');
    }
    final client = httpClient ?? (HttpClient()..connectionTimeout = timeout);
    return DohClient._(
      endpoint: endpoint,
      httpClient: client,
      ownsHttpClient: httpClient == null,
      timeout: timeout,
      cache: cache ?? DnsCache(),
      preferGet: preferGet,
      allowInsecure: allowInsecure,
      maxResponseBytes: maxResponseBytes,
    );
  }

  DohClient._({
    required this.endpoint,
    required this.httpClient,
    required this.ownsHttpClient,
    required this.timeout,
    required this.cache,
    required this.preferGet,
    required this.allowInsecure,
    required this.maxResponseBytes,
  });

  Future<DnsMessage> query(
    DnsQuestion question, {
    bool useCache = true,
    Duration? timeoutOverride,
    bool throwOnRcode = true,
  }) async {
    if (useCache) {
      final cached = cache.getForQuestion(question);
      if (cached != null) return cached;
    }
    final effectiveTimeout = timeoutOverride ?? timeout;
    final request = DnsMessage.query(
      question.name,
      type: question.type,
      qclass: question.qclass,
      id: 0,
    );
    final wire = request.encode();
    final body = await _send(wire, effectiveTimeout);
    DnsMessage response;
    try {
      response = DnsMessage.decode(body);
    } on FormatException catch (e) {
      throw DohException(
        'Invalid DNS response: ${e.message}',
        endpoint: endpoint,
      );
    }
    _validateResponse(request, response, throwOnRcode: throwOnRcode);
    if (response.rcode == DnsResponseCode.noError) {
      cache.putForQuestion(question, response);
    }
    return response;
  }

  Future<DnsMessage> lookupMessage(
    String name, {
    int type = DnsRecordType.a,
    bool useCache = true,
  }) =>
      query(DnsQuestion(name, type: type), useCache: useCache);

  Future<Uint8List> _send(Uint8List wire, Duration effectiveTimeout) async {
    final bool get = preferGet;
    Uri uri = endpoint;
    if (get) {
      final params = Map<String, String>.from(endpoint.queryParameters);
      params['dns'] = base64Url.encode(wire).replaceAll('=', '');
      uri = endpoint.replace(queryParameters: params);
    }
    HttpClientRequest? request;
    try {
      final open = get
          ? httpClient.getUrl(uri)
          : httpClient.postUrl(endpoint);
      request = await open.timeout(effectiveTimeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/dns-message');
      if (get) {
        request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      } else {
        request.headers.contentType =
            ContentType('application', 'dns-message');
        request.contentLength = wire.length;
        request.add(wire);
      }
      final response = await request.close().timeout(effectiveTimeout);
      final status = response.statusCode;
      final contentType = response.headers.value(
            HttpHeaders.contentTypeHeader,
          ) ??
          '';
      final mediaType = contentType.split(';').first.trim().toLowerCase();
      final builder = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in response.timeout(effectiveTimeout)) {
        total += chunk.length;
        if (total > maxResponseBytes) {
          throw DohException(
            'DoH response exceeds $maxResponseBytes bytes',
            endpoint: uri,
          );
        }
        builder.add(chunk);
      }
      final body = builder.takeBytes();
      if (status != HttpStatus.ok) {
        final snippet = utf8.decode(
          body.length > 200 ? body.sublist(0, 200) : body,
          allowMalformed: true,
        );
        throw DohException(
          'DoH server returned HTTP $status'
          '${snippet.isEmpty ? '' : ': $snippet'}',
          httpStatus: status,
          endpoint: uri,
        );
      }
      if (mediaType != 'application/dns-message') {
        throw DohException(
          'Unexpected DoH content-type "$contentType"',
          httpStatus: status,
          endpoint: uri,
        );
      }
      return body;
    } on DohException {
      rethrow;
    } on TimeoutException {
      try {
        request?.abort();
      } catch (_) {}
      throw DohException(
        'DoH request timed out after ${effectiveTimeout.inMilliseconds} ms',
        endpoint: uri,
      );
    } on SocketException catch (e) {
      throw DohException(
        'DoH transport error: ${e.message}',
        endpoint: uri,
      );
    } on HandshakeException catch (e) {
      throw DohException(
        'DoH TLS error: ${e.message}',
        endpoint: uri,
      );
    } on HttpException catch (e) {
      throw DohException(
        'DoH HTTP error: ${e.message}',
        endpoint: uri,
      );
    }
  }

  void _validateResponse(
    DnsMessage request,
    DnsMessage response, {
    required bool throwOnRcode,
  }) {
    if (!response.isResponse) {
      throw DohException(
        'DoH response is not marked as a DNS response',
        endpoint: endpoint,
      );
    }
    if (response.id != request.id) {
      throw DohException(
        'DNS response id ${response.id} does not match query id ${request.id}',
        endpoint: endpoint,
      );
    }
    if (response.questions.isNotEmpty) {
      final expected = request.questions.first;
      final actual = response.questions.first;
      if (actual.name.toLowerCase() != expected.name.toLowerCase() ||
          actual.type != expected.type) {
        throw DohException(
          'DNS response question mismatch',
          endpoint: endpoint,
        );
      }
    }
    if (response.truncated) {
      throw DohException(
        'DoH DNS response is truncated (TC=1)',
        endpoint: endpoint,
      );
    }
    if (throwOnRcode && response.rcode != DnsResponseCode.noError) {
      throw DohException(
        'DoH DNS lookup failed with ${DnsResponseCode.name(response.rcode)}',
        rcode: response.rcode,
        endpoint: endpoint,
      );
    }
  }

  @override
  Future<List<InternetAddress>> lookup(String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return [literal];
    final out = <InternetAddress>[];
    Object? firstError;
    for (final type in [DnsRecordType.a, DnsRecordType.aaaa]) {
      try {
        final message = await query(
          DnsQuestion(host, type: type),
          throwOnRcode: false,
        );
        if (message.rcode == DnsResponseCode.noError) {
          out.addAll(DnsCache.addressesFromMessage(message));
        } else {
          firstError ??= DohException(
            'DNS lookup failed with ${DnsResponseCode.name(message.rcode)}',
            rcode: message.rcode,
            endpoint: endpoint,
          );
        }
      } catch (e) {
        firstError ??= e;
      }
    }
    if (out.isNotEmpty) return out;
    if (firstError != null) throw firstError;
    throw DohException('No A/AAAA records for $host', endpoint: endpoint);
  }

  @override
  void close() {
    if (ownsHttpClient) {
      httpClient.close(force: true);
    }
  }
}

// ---------------------------------------------------------------------------
// DNS-over-TLS (RFC 7858)
// ---------------------------------------------------------------------------

/// Abstract full-duplex byte stream used by [DotClient] so tests can provide
/// in-memory transports. The default implementation wraps a [Socket].
abstract class DotConnection {
  Stream<List<int>> get stream;
  void add(List<int> data);
  Future<void> close();
}

class _SocketDotConnection implements DotConnection {
  final Socket _socket;

  _SocketDotConnection(this._socket);

  @override
  Stream<List<int>> get stream => _socket;

  @override
  void add(List<int> data) => _socket.add(data);

  @override
  Future<void> close() async {
    try {
      await _socket.close();
    } catch (_) {}
    try {
      _socket.destroy();
    } catch (_) {}
  }
}

typedef DotConnector = Future<DotConnection> Function(
  String host,
  int port,
  Duration timeout,
  bool Function(X509Certificate)? onBadCertificate,
);

Future<DotConnection> defaultDotConnector(
  String host,
  int port,
  Duration timeout,
  bool Function(X509Certificate)? onBadCertificate,
) async {
  final socket = await SecureSocket.connect(
    host,
    port,
    timeout: timeout,
    onBadCertificate: onBadCertificate,
  );
  return _SocketDotConnection(socket);
}

class DotException implements Exception {
  final String message;
  final Object? cause;

  const DotException(this.message, {this.cause});

  @override
  String toString() => 'DotException($message)';
}

/// RFC 7858 DNS-over-TLS client.
class DotClient implements DnsResolver {
  final String host;
  final int port;
  final Duration timeout;
  final DnsCache cache;
  final DotConnector connector;
  final bool Function(X509Certificate)? onBadCertificate;
  final int maxResponseBytes;

  factory DotClient({
    required String host,
    int port = 853,
    Duration timeout = const Duration(seconds: 5),
    DnsCache? cache,
    DotConnector? connector,
    bool Function(X509Certificate)? onBadCertificate,
    int maxResponseBytes = 65535,
  }) {
    if (host.trim().isEmpty) {
      throw ArgumentError.value(host, 'host', 'must not be empty');
    }
    if (port <= 0 || port > 65535) {
      throw ArgumentError.value(port, 'port');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    if (maxResponseBytes < 12 || maxResponseBytes > 65535) {
      throw ArgumentError.value(maxResponseBytes, 'maxResponseBytes');
    }
    return DotClient._(
      host: host,
      port: port,
      timeout: timeout,
      cache: cache ?? DnsCache(),
      connector: connector ?? defaultDotConnector,
      onBadCertificate: onBadCertificate,
      maxResponseBytes: maxResponseBytes,
    );
  }

  DotClient._({
    required this.host,
    required this.port,
    required this.timeout,
    required this.cache,
    required this.connector,
    required this.onBadCertificate,
    required this.maxResponseBytes,
  });

  Future<DnsMessage> query(
    DnsQuestion question, {
    bool useCache = true,
    Duration? timeoutOverride,
    bool throwOnRcode = true,
  }) async {
    if (useCache) {
      final cached = cache.getForQuestion(question);
      if (cached != null) return cached;
    }
    final effectiveTimeout = timeoutOverride ?? timeout;
    final id = randomDnsId();
    final request = DnsMessage.query(
      question.name,
      type: question.type,
      qclass: question.qclass,
      id: id,
    );
    final wire = request.encode();
    DotConnection? connection;
    try {
      connection = await connector(
        host,
        port,
        effectiveTimeout,
        onBadCertificate,
      ).timeout(effectiveTimeout);
      final responseBytes =
          await _exchange(connection, wire, effectiveTimeout)
              .timeout(effectiveTimeout);
      final response = DnsMessage.decode(responseBytes);
      if (!response.isResponse) {
        throw const DotException('DoT response is not marked as a response');
      }
      if (response.id != id) {
        throw DotException(
          'DoT response id ${response.id} does not match query id $id',
        );
      }
      if (response.truncated) {
        throw const DotException('DoT DNS response is truncated (TC=1)');
      }
      if (response.questions.isNotEmpty) {
        final actual = response.questions.first;
        if (actual.name.toLowerCase() != question.name.toLowerCase() ||
            actual.type != question.type) {
          throw const DotException('DoT response question mismatch');
        }
      }
      if (throwOnRcode && response.rcode != DnsResponseCode.noError) {
        throw DotException(
          'DoT DNS lookup failed with ${DnsResponseCode.name(response.rcode)}',
        );
      }
      if (response.rcode == DnsResponseCode.noError) {
        cache.putForQuestion(question, response);
      }
      return response;
    } on TimeoutException {
      throw DotException(
        'DoT query timed out after ${effectiveTimeout.inMilliseconds} ms',
      );
    } on DotException {
      rethrow;
    } on SocketException catch (e) {
      throw DotException('DoT transport error: ${e.message}', cause: e);
    } on HandshakeException catch (e) {
      throw DotException('DoT TLS error: ${e.message}', cause: e);
    } on FormatException catch (e) {
      throw DotException('DoT DNS decode error: ${e.message}', cause: e);
    } finally {
      if (connection != null) {
        try {
          await connection.close();
        } catch (_) {}
      }
    }
  }

  Future<Uint8List> _exchange(
    DotConnection connection,
    Uint8List query,
    Duration effectiveTimeout,
  ) {
    final completer = Completer<Uint8List>();
    final pending = <int>[];
    int? frameLength;
    final payload = <int>[];
    late StreamSubscription<List<int>> subscription;

    void fail(Object error) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
      unawaited(subscription.cancel().catchError((_) {}));
    }

    subscription = connection.stream.listen(
      (chunk) {
        if (completer.isCompleted) return;
        try {
          pending.addAll(chunk);
          if (frameLength == null && pending.length >= 2) {
            frameLength = (pending[0] << 8) | pending[1];
            pending.removeRange(0, 2);
            if (frameLength! < 12) {
              fail(const DotException('Invalid DoT frame length'));
              return;
            }
            if (frameLength! > maxResponseBytes) {
              fail(DotException(
                'DoT response length $frameLength exceeds maxResponseBytes '
                '$maxResponseBytes',
              ));
              return;
            }
          }
          if (frameLength != null) {
            payload.addAll(pending);
            pending.clear();
            if (payload.length > frameLength!) {
              fail(const DotException('DoT response exceeds frame length'));
              return;
            }
            if (payload.length == frameLength) {
              if (!completer.isCompleted) {
                completer.complete(Uint8List.fromList(payload));
              }
              unawaited(subscription.cancel().catchError((_) {}));
            }
          }
        } catch (e) {
          fail(e);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) {
          completer.completeError(
            DotException('DoT stream error: $error', cause: error),
            stack,
          );
        }
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.completeError(
            const DotException('DoT connection closed before full response'),
          );
        }
      },
      cancelOnError: true,
    );

    final framed = Uint8List(2 + query.length);
    framed[0] = (query.length >> 8) & 0xff;
    framed[1] = query.length & 0xff;
    framed.setRange(2, framed.length, query);
    try {
      connection.add(framed);
    } catch (e) {
      fail(DotException('DoT write failed: $e', cause: e));
    }
    return completer.future;
  }

  @override
  Future<List<InternetAddress>> lookup(String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return [literal];
    final out = <InternetAddress>[];
    Object? firstError;
    for (final type in [DnsRecordType.a, DnsRecordType.aaaa]) {
      try {
        final message = await query(
          DnsQuestion(host, type: type),
          throwOnRcode: false,
        );
        if (message.rcode == DnsResponseCode.noError) {
          out.addAll(DnsCache.addressesFromMessage(message));
        } else {
          firstError ??= DotException(
            'DNS lookup failed with ${DnsResponseCode.name(message.rcode)}',
          );
        }
      } catch (e) {
        firstError ??= e;
      }
    }
    if (out.isNotEmpty) return out;
    if (firstError != null) throw firstError;
    throw DotException('No A/AAAA records for $host');
  }

  @override
  void close() {}
}

/// Builds a DoH or DoT resolver from [config], or null when secure DNS is not
/// configured. Used by PageLoader/net_config hooks.
DnsResolver? createSecureDnsResolver(
  SecureDnsConfig config, {
  HttpClient? httpClient,
  DotConnector? dotConnector,
  DnsCache? cache,
}) {
  final endpoint = config.dohEndpoint;
  if (endpoint != null) {
    return DohClient(
      endpoint: endpoint,
      httpClient: httpClient,
      timeout: config.timeout,
      cache: cache,
      preferGet: config.dohPreferGet,
      allowInsecure: config.allowInsecure,
    );
  }
  if (config.dotHost != null) {
    return DotClient(
      host: config.dotHost!,
      port: config.dotPort,
      timeout: config.timeout,
      cache: cache,
      connector: dotConnector,
    );
  }
  return null;
}

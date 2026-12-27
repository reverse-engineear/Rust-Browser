// HTTP/3 Alt-Svc routing manager + factory abstraction used by PageLoader.
//
// Wraps the in-memory (and optionally disk-persisted) [AltSvcH3Cache] that
// parses RFC 7838 `Alt-Svc: h3="host:port"` headers, tracks per-origin
// connection-failure backoff marks, and decides whether an https request
// should be routed over HTTP/3 or fall back to HTTP/2 / HTTP/1.1.
//
// Eligibility rules:
//  - `enabled` flag must be true (PageLoader.http3Enabled: opt-in)
//  - request URI must be https (QUIC/TLS 1.3; no h3c)
//  - connection must be direct (no HTTP/SOCKS proxy)
//  - a handshake provider must be available
//  - an unexpired h3 Alt-Svc alternative must exist for the origin and the
//    origin must not be in failure backoff
//
// Plain http origins are never routed to h3. The Alt-Svc header parser still
// accepts them for inspection/caching (see AltSvcH3Parser), matching existing
// protocol_capabilities behavior.

import 'dart:convert';
import 'dart:io';

import 'http3_client.dart';

/// Routing decision produced by [Http3RouteManager.decide].
class Http3RouteDecision {
  final bool useHttp3;
  final String reason;
  final Uri? connectUri;
  final String? serverName;
  final AltSvcH3Alternative? alternative;

  const Http3RouteDecision._({
    required this.useHttp3,
    required this.reason,
    this.connectUri,
    this.serverName,
    this.alternative,
  });

  const Http3RouteDecision.fallback(this.reason)
      : useHttp3 = false,
        connectUri = null,
        serverName = null,
        alternative = null;

  @override
  String toString() =>
      'Http3RouteDecision(${useHttp3 ? 'h3' : 'fallback'}: $reason'
      '${connectUri == null ? '' : ' -> $connectUri'})';
}

/// Per-origin failure backoff entry.
class Http3FailureMark {
  final DateTime until;
  final String reason;

  const Http3FailureMark({required this.until, this.reason = ''});

  Map<String, dynamic> toJson() => <String, dynamic>{
        'until': until.toUtc().millisecondsSinceEpoch,
        'reason': reason,
      };

  static Http3FailureMark? fromJson(dynamic value) {
    if (value is! Map) return null;
    final until = value['until'];
    if (until is! num) return null;
    return Http3FailureMark(
      until: DateTime.fromMillisecondsSinceEpoch(until.toInt(), isUtc: true),
      reason: value['reason'] is String ? value['reason'] as String : '',
    );
  }
}

/// Parses/stores Alt-Svc h3 alternatives and makes routing decisions with
/// failure backoff and optional disk persistence.
class Http3RouteManager {
  static const String fileName = 'alt_svc_h3.json';

  final AltSvcH3Cache cache;
  final DateTime Function() _clock;
  final Duration failureBackoff;
  final String Function()? directoryProvider;
  String? directoryOverride;

  final Map<String, Http3FailureMark> _failures =
      <String, Http3FailureMark>{};
  String? _loadedPath;

  static DateTime _defaultClock() => DateTime.now();

  Http3RouteManager({
    DateTime Function()? clock,
    AltSvcH3Cache? cache,
    this.failureBackoff = const Duration(seconds: 30),
    this.directoryProvider,
    this.directoryOverride,
  })  : _clock = clock ?? _defaultClock,
        cache = cache ??
            AltSvcH3Cache(clock: clock ?? _defaultClock);

  DateTime now() => _clock();

  String? get _directory {
    final override = directoryOverride;
    if (override != null && override.isNotEmpty) return override;
    final provider = directoryProvider;
    if (provider != null) {
      final value = provider();
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  String? get filePath {
    final dir = _directory;
    if (dir == null) return null;
    return '$dir/$fileName';
  }

  void _ensureLoaded() {
    final path = filePath;
    if (path == null || _loadedPath == path) return;
    _loadedPath = path;
    cache.clear();
    _failures.clear();
    final file = File(path);
    try {
      if (!file.existsSync()) return;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final entries = decoded['entries'];
      if (entries is Map) {
        cache.restoreFromJson(<String, dynamic>{
          'entries': <String, dynamic>{
            for (final e in entries.entries)
              e.key.toString(): e.value,
          },
        });
      }
      final failures = decoded['failures'];
      if (failures is Map) {
        failures.forEach((key, value) {
          final mark = Http3FailureMark.fromJson(value);
          if (mark != null && key is String) _failures[key] = mark;
        });
      }
    } catch (_) {
      cache.clear();
      _failures.clear();
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }

  void _persist() {
    final path = filePath;
    if (path == null) return;
    try {
      final dir = Directory(_directory!);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final encoded = jsonEncode(<String, dynamic>{
        'version': 1,
        'entries': cache.toJson()['entries'],
        'failures': <String, dynamic>{
          for (final e in _failures.entries) e.key: e.value.toJson(),
        },
      });
      final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.tmp');
      tmp.writeAsStringSync(encoded, flush: true);
      tmp.renameSync(path);
    } catch (_) {
      // Best-effort persistence; routing must still work in memory.
    }
  }

  /// Applies an `Alt-Svc` response header for [origin]. `clear` removes
  /// cached h3 alternatives for that origin. Non-h3 alternatives do not create
  /// h3 routes (and an h3-free Alt-Svc header replaces prior h3 entries per
  /// RFC 7838).
  void applyAltSvcHeader(Uri origin, String? header) {
    _ensureLoaded();
    if (header == null || header.trim().isEmpty) return;
    cache.applyHeader(origin, header, now: _clock());
    _persist();
  }

  /// Marks [origin] as failed so requests fall back to HTTP/2/1.1 until the
  /// backoff expires.
  void markFailure(Uri origin, {String reason = '', DateTime? at}) {
    _ensureLoaded();
    final current = at ?? _clock();
    _failures[AltSvcH3Cache.originKey(origin)] = Http3FailureMark(
      until: current.add(failureBackoff),
      reason: reason,
    );
    _persist();
  }

  /// Clears any failure backoff mark for [origin] after a successful h3
  /// request.
  void markSuccess(Uri origin) {
    _ensureLoaded();
    if (_failures.remove(AltSvcH3Cache.originKey(origin)) != null) {
      _persist();
    }
  }

  /// Returns the active failure mark for [origin], or null if none/expired.
  Http3FailureMark? failureMarkFor(Uri origin, {DateTime? now}) {
    _ensureLoaded();
    final current = now ?? _clock();
    final key = AltSvcH3Cache.originKey(origin);
    final mark = _failures[key];
    if (mark == null) return null;
    if (!mark.until.isAfter(current)) {
      _failures.remove(key);
      return null;
    }
    return mark;
  }

  bool isFailureBackedOff(Uri origin, {DateTime? now}) =>
      failureMarkFor(origin, now: now) != null;

  AltSvcH3Alternative? alternativeFor(Uri origin, {DateTime? now}) {
    _ensureLoaded();
    return cache.lookup(origin, now: now ?? _clock());
  }

  /// Decides whether [uri] should use HTTP/3 and which authority to connect
  /// to. [serverName] is the origin host used for TLS SNI/certificate
  /// validation even when the Alt-Svc authority differs.
  Http3RouteDecision decide(
    Uri uri, {
    required bool enabled,
    required bool direct,
    required bool hasHandshakeProvider,
    DateTime? now,
  }) {
    _ensureLoaded();
    final current = now ?? _clock();
    if (!enabled) return const Http3RouteDecision.fallback('http3-disabled');
    if (uri.scheme.toLowerCase() != 'https') {
      return const Http3RouteDecision.fallback('non-https');
    }
    if (uri.host.isEmpty) {
      return const Http3RouteDecision.fallback('uri-missing-host');
    }
    if (!direct) return const Http3RouteDecision.fallback('proxy');
    if (!hasHandshakeProvider) {
      return const Http3RouteDecision.fallback('no-handshake-provider');
    }
    final mark = failureMarkFor(uri, now: current);
    if (mark != null) {
      return const Http3RouteDecision.fallback('failure-backoff');
    }
    final alt = cache.lookup(uri, now: current);
    if (alt == null) {
      return const Http3RouteDecision.fallback('no-alt-h3');
    }
    final connectUri = Uri(
      scheme: 'https',
      host: alt.host,
      port: alt.port,
    );
    return Http3RouteDecision._(
      useHttp3: true,
      reason: 'alt-svc-h3',
      connectUri: connectUri,
      serverName: uri.host,
      alternative: alt,
    );
  }

  /// Clears cached alternatives and failure marks (and the persisted file by
  /// default).
  void clearSync({bool deleteFile = true}) {
    cache.clear();
    _failures.clear();
    final path = filePath;
    if (deleteFile && path != null) {
      try {
        final file = File(path);
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
      try {
        final dir = Directory(_directory!);
        if (dir.existsSync()) {
          for (final entity in dir.listSync()) {
            if (entity is File &&
                entity.path.endsWith('.tmp') &&
                entity.uri.pathSegments.last.startsWith('$fileName.')) {
              try {
                entity.deleteSync();
              } catch (_) {}
            }
          }
        }
      } catch (_) {}
    }
    _loadedPath = path;
  }

  Future<void> clear() async => clearSync();

  int get length => cache.length;
  bool get isEmpty => cache.isEmpty;

  Map<String, dynamic> snapshot({DateTime? now}) => <String, dynamic>{
        'origins': cache.toJson()['entries'],
        'failed': <String, String>{
          for (final e in _failures.entries)
            if (e.value.until.isAfter(now ?? _clock())) e.key: e.value.reason,
        },
      };
}

/// Transport-agnostic HTTP/3 request client used by PageLoader/tests.
abstract class Http3RouteClient {
  Future<Http3Response> send(Http3Request request);
  Future<void> close();

  /// Whether the underlying connection/transport is already closed and must
  /// not be reused from a keep-alive pool.
  bool get isClosed => false;
}

/// Adapter around the real [Http3Client].
class Http3ClientRouteAdapter implements Http3RouteClient {
  final Http3Client client;

  Http3ClientRouteAdapter(this.client);

  @override
  bool get isClosed => client.isClosed;

  @override
  Future<Http3Response> send(Http3Request request) => client.send(request);

  @override
  Future<void> close() => client.close();
}

/// Factory used by PageLoader to create an HTTP/3 route client. Tests can
/// inject a fake client/transport; the default opens a real QUIC/UDP
/// connection to [connectUri] while validating TLS for [originUri].host.
typedef Http3RouteClientFactory = Future<Http3RouteClient> Function(
  Uri connectUri,
  Uri originUri, {
  required QuicHandshakeProvider handshakeProvider,
  required Duration timeout,
  required int maxBodyBytes,
});

Future<Http3RouteClient> defaultHttp3RouteClientFactory(
  Uri connectUri,
  Uri originUri, {
  required QuicHandshakeProvider handshakeProvider,
  required Duration timeout,
  required int maxBodyBytes,
}) async {
  final config = QuicTransportConfig(
    handshakeTimeout: timeout,
    requestTimeout: timeout,
  );
  final client = await Http3Client.connect(
    connectUri,
    handshakeProvider: handshakeProvider,
    serverName: originUri.host,
    config: config,
    requestTimeout: timeout,
    maxBodySize: maxBodyBytes,
  );
  return Http3ClientRouteAdapter(client);
}

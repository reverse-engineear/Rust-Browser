// Local mock license server for FairPlay, PlayReady, Widevine and ClearKey
// development/tests.
//
// HONEST BOUNDARY: this server synthesizes protocol-valid responses for local
// and test use. It does NOT hold Apple/Google/Microsoft production keys,
// device certificates, or a sealed CDM:
//   * FairPlay responses are real-layout CKC messages built with
//     [buildSyntheticFairPlayCkc] using session materials supplied by a
//     synthetic SPC provider (the SPC itself is AES-encrypted with a configured
//     synthetic SPCK, not RSA-wrapped to an Apple certificate).
//   * PlayReady responses use the real SOAP AcquireLicense/ACK envelope with a
//     clear-key JSON license blob (parsed by [parsePlayReadyLicenseBlob]); no
//     sealed XMR/device-certificate license is produced.
//   * Widevine/ClearKey responses are clear-key JSON (external keys) rather
//     than a Widevine CDM-signed protobuf license.
//
// The server implements real HTTP endpoints, challenge parsing, policies,
// expiration, key rotation, revocation, auth/header checks, failure injection,
// response delays, CORS headers, request logs and metrics so the client side
// (`DrmLicenseService`, protocol transports and the EME bridge) can be tested
// end-to-end over localhost.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cenc_crypto.dart' show bytesToHex;
import 'fairplay.dart' show fairPlaySystemId;
import 'fairplay_binary.dart';
import 'license_protocols.dart';
import 'persistent_license_store.dart';
import 'playready.dart' show parsePsshBox, playReadySystemId;
import 'playready_soap.dart';

// ---------------------------------------------------------------------------
// Configuration models
// ---------------------------------------------------------------------------

String? _normalizeMockKid(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  if (text.isEmpty) return null;
  final hex = tryHexToBytes(text);
  if (hex != null && hex.length == 16) return bytesToHex(hex);
  // ClearKey/W3C style base64url 16-byte key id.
  final decoded = decodeBase64Lenient(text);
  if (decoded != null && decoded.length == 16) return bytesToHex(decoded);
  return null;
}

String? _normalizeMockKey(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  if (text.isEmpty) return null;
  final hex = normalizeContentKeyHex(text);
  if (hex != null) return hex;
  return null;
}

Uint8List? _decodeMockBytes(Object? value, {bool preferHex = true}) {
  if (value == null) return null;
  if (value is Uint8List) return Uint8List.fromList(value);
  if (value is List<int>) return Uint8List.fromList(value);
  final text = value.toString().trim();
  if (text.isEmpty) return null;
  if (preferHex) {
    final hex = tryHexToBytes(text);
    if (hex != null && hex.isNotEmpty) return hex;
  }
  final b64 = decodeBase64Lenient(text);
  if (b64 != null && b64.isNotEmpty) return b64;
  final hex = tryHexToBytes(text);
  if (hex != null && hex.isNotEmpty) return hex;
  return null;
}

String _base64UrlNoPad(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

bool _looksLikeJson(Uint8List body) {
  for (final byte in body) {
    if (byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d) continue;
    return byte == 0x7b || byte == 0x5b;
  }
  return false;
}

/// Per-key/server license policy returned to clients.
class MockLicensePolicy {
  final Duration? ttl;
  final DateTime? expiresAt;
  final Duration? renewalDelay;
  final Duration? playbackDuration;
  final Duration? rentalDuration;
  final bool? persistable;
  final String? outputProtection;

  const MockLicensePolicy({
    this.ttl,
    this.expiresAt,
    this.renewalDelay,
    this.playbackDuration,
    this.rentalDuration,
    this.persistable,
    this.outputProtection,
  });

  MockLicensePolicy copyWith({
    Duration? ttl,
    DateTime? expiresAt,
    Duration? renewalDelay,
    Duration? playbackDuration,
    Duration? rentalDuration,
    bool? persistable,
    String? outputProtection,
  }) =>
      MockLicensePolicy(
        ttl: ttl ?? this.ttl,
        expiresAt: expiresAt ?? this.expiresAt,
        renewalDelay: renewalDelay ?? this.renewalDelay,
        playbackDuration: playbackDuration ?? this.playbackDuration,
        rentalDuration: rentalDuration ?? this.rentalDuration,
        persistable: persistable ?? this.persistable,
        outputProtection: outputProtection ?? this.outputProtection,
      );

  DateTime? resolveExpiresAt(DateTime now) {
    if (expiresAt != null) return expiresAt!.toUtc();
    if (ttl != null) return now.toUtc().add(ttl!);
    return null;
  }

  StoredLicensePolicy toStoredPolicy(DateTime now) {
    final exp = resolveExpiresAt(now);
    return StoredLicensePolicy(
      expiresAt: exp,
      licenseDuration: ttl,
      playbackDuration: playbackDuration,
      rentalDuration: rentalDuration,
      renewalDelay: renewalDelay,
      outputProtection: outputProtection,
      persistable: persistable,
    );
  }

  Map<String, dynamic> toJson(DateTime now) {
    final exp = resolveExpiresAt(now);
    return <String, dynamic>{
      if (exp != null) 'expiresAt': exp.toUtc().toIso8601String(),
      if (exp != null) 'expiration': exp.toUtc().toIso8601String(),
      if (ttl != null) 'licenseDurationSeconds': ttl!.inMilliseconds / 1000.0,
      if (ttl != null) 'licenseDurationMs': ttl!.inMilliseconds,
      if (renewalDelay != null)
        'renewalDelaySeconds': renewalDelay!.inMilliseconds / 1000.0,
      if (renewalDelay != null) 'renewalDelayMs': renewalDelay!.inMilliseconds,
      if (playbackDuration != null)
        'playbackDurationSeconds': playbackDuration!.inMilliseconds / 1000.0,
      if (playbackDuration != null)
        'playbackDurationMs': playbackDuration!.inMilliseconds,
      if (rentalDuration != null)
        'rentalDurationSeconds': rentalDuration!.inMilliseconds / 1000.0,
      if (rentalDuration != null) 'rentalDurationMs': rentalDuration!.inMilliseconds,
      if (persistable != null) 'persistable': persistable,
      if (outputProtection != null) 'outputProtection': outputProtection,
    };
  }
}

/// One content key served by [MockLicenseServer].
class MockLicenseKey {
  final String kid; // lowercase 32-char hex
  final String key; // lowercase hex content key
  final String? assetId;
  final String type;
  final MockLicensePolicy? policy;

  MockLicenseKey({
    required String kid,
    required String key,
    this.assetId,
    this.type = 'CONTENT',
    this.policy,
  })  : kid = _normalizeMockKid(kid) ??
            (throw ArgumentError.value(kid, 'kid', 'Expected 16-byte KID')),
        key = _normalizeMockKey(key) ??
            (throw ArgumentError.value(key, 'key', 'Expected 16/24/32-byte key'));

  MockLicenseKey copyWith({
    String? kid,
    String? key,
    String? assetId,
    String? type,
    MockLicensePolicy? policy,
  }) =>
      MockLicenseKey(
        kid: kid ?? this.kid,
        key: key ?? this.key,
        assetId: assetId ?? this.assetId,
        type: type ?? this.type,
        policy: policy ?? this.policy,
      );

  @override
  String toString() => 'MockLicenseKey(kid=$kid, asset=${assetId ?? "-"}, '
      'version=${policy == null ? "default" : "custom"})';
}

/// One HTTP request handled by [MockLicenseServer].
class MockLicenseRequestRecord {
  final int sequence;
  final DateTime timestamp;
  final String method;
  final String path;
  final String keySystem;
  final int statusCode;
  final bool success;
  final String? error;
  final String? code;
  final String? kidHex;
  final String? assetId;
  final int? keyVersion;
  final bool revoked;
  final Map<String, String> requestHeaders;
  final Map<String, String> responseHeaders;
  final Uint8List requestBody;
  final Uint8List responseBody;
  final Duration elapsed;

  MockLicenseRequestRecord({
    required this.sequence,
    required this.timestamp,
    required this.method,
    required this.path,
    required this.keySystem,
    required this.statusCode,
    required this.success,
    this.error,
    this.code,
    this.kidHex,
    this.assetId,
    this.keyVersion,
    this.revoked = false,
    required this.requestHeaders,
    required this.responseHeaders,
    required this.requestBody,
    required this.responseBody,
    required this.elapsed,
  });

  String get responseText => utf8.decode(responseBody, allowMalformed: true);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'sequence': sequence,
        'timestamp': timestamp.toUtc().toIso8601String(),
        'method': method,
        'path': path,
        'keySystem': keySystem,
        'statusCode': statusCode,
        'success': success,
        if (error != null) 'error': error,
        if (code != null) 'code': code,
        if (kidHex != null) 'kid': kidHex,
        if (assetId != null) 'assetId': assetId,
        if (keyVersion != null) 'keyVersion': keyVersion,
        'revoked': revoked,
        'requestHeaders': requestHeaders,
        'responseHeaders': responseHeaders,
        'requestBytes': requestBody.length,
        'responseBytes': responseBody.length,
        'elapsedMs': elapsed.inMilliseconds,
      };

  @override
  String toString() =>
      'MockLicenseRequestRecord(#$sequence $keySystem $method $path -> '
      '$statusCode${kidHex == null ? '' : ' kid=$kidHex'})';
}

/// Request counters exposed by [MockLicenseServer.metrics].
class MockLicenseServerMetrics {
  int totalRequests = 0;
  int licenseRequests = 0;
  int successfulRequests = 0;
  int failedRequests = 0;
  int fairPlayRequests = 0;
  int playReadyRequests = 0;
  int widevineRequests = 0;
  int clearKeyRequests = 0;
  int unauthorizedRequests = 0;
  int revokedRequests = 0;
  int delayedRequests = 0;
  int optionsRequests = 0;
  int healthRequests = 0;
  int metricsRequests = 0;
  int retryableErrors = 0;
  int keyNotFoundRequests = 0;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'totalRequests': totalRequests,
        'licenseRequests': licenseRequests,
        'successfulRequests': successfulRequests,
        'failedRequests': failedRequests,
        'fairPlayRequests': fairPlayRequests,
        'playReadyRequests': playReadyRequests,
        'widevineRequests': widevineRequests,
        'clearKeyRequests': clearKeyRequests,
        'unauthorizedRequests': unauthorizedRequests,
        'revokedRequests': revokedRequests,
        'delayedRequests': delayedRequests,
        'optionsRequests': optionsRequests,
        'healthRequests': healthRequests,
        'metricsRequests': metricsRequests,
        'retryableErrors': retryableErrors,
        'keyNotFoundRequests': keyNotFoundRequests,
      };
}

class _MockResponse {
  final int status;
  final String contentType;
  final Uint8List body;
  final Map<String, String> headers;
  final String keySystem;
  final String? kidHex;
  final String? assetId;
  final int? keyVersion;
  final bool revoked;
  final String? error;
  final String? code;

  _MockResponse({
    required this.status,
    required this.contentType,
    required this.body,
    Map<String, String> headers = const <String, String>{},
    this.keySystem = '',
    this.kidHex,
    this.assetId,
    this.keyVersion,
    this.revoked = false,
    this.error,
    this.code,
  }) : headers = Map<String, String>.unmodifiable(headers);

  bool get isSuccess => status >= 200 && status < 300;
}

class _MockFailure {
  final int status;
  final String message;
  final String? code;
  final bool revoked;

  const _MockFailure({
    required this.status,
    required this.message,
    this.code,
    this.revoked = false,
  });
}

// ---------------------------------------------------------------------------
// Mock server
// ---------------------------------------------------------------------------

class MockLicenseServer {
  static const int _maxRequestBodyBytes = 16 * 1024 * 1024;
  static const List<int> _defaultFairPlaySpck = <int>[
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
    0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
  ];
  static const List<int> _defaultFairPlaySessionKey = <int>[
    0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
    0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f,
  ];

  final InternetAddress address;
  final int requestedPort;
  final List<int> fairPlaySpck;
  final List<int> fairPlaySessionKey;
  final DateTime Function() _clock;
  final String corsOrigin;
  final bool allowAdminEndpoints;
  final int maxRequestLogEntries;

  /// Default policy applied to keys without a per-key [MockLicenseKey.policy].
  MockLicensePolicy policy;

  /// Artificial latency added before generating a license response.
  Duration responseDelay;

  /// Bearer token required on license endpoints (`Authorization: Bearer ...`).
  String? requiredBearerToken;

  /// Additional exact request headers required on license endpoints
  /// (case-insensitive names, exact values).
  Map<String, String> requiredHeaders;

  HttpServer? _http;
  StreamSubscription<HttpRequest>? _subscription;
  bool _closed = false;

  final Map<String, MockLicenseKey> _keys = <String, MockLicenseKey>{};
  final Map<String, String> _assetToKid = <String, String>{};
  final Map<String, String> _rotatedAliases = <String, String>{};
  final Set<String> _revokedKids = <String>{};
  final List<MockLicenseRequestRecord> _requestLog = <MockLicenseRequestRecord>[];
  final MockLicenseServerMetrics _metrics = MockLicenseServerMetrics();
  final DateTime _startedAt;

  int _keyVersion = 1;
  int _licenseSequence = 0;
  int _requestSequence = 0;

  // Failure injection state.
  bool _failAll = false;
  int _failAllStatus = 500;
  String _failAllMessage = 'Injected mock license server failure';
  String? _failAllCode;
  bool _failAllRevoked = false;
  int _failNextRemaining = 0;
  int _failNextStatus = 500;
  String _failNextMessage = 'Injected mock license server failure';
  String? _failNextCode;
  bool _failNextRevoked = false;

  MockLicenseServer({
    InternetAddress? address,
    int port = 0,
    int? requestedPort,
    Iterable<MockLicenseKey> keys = const <MockLicenseKey>[],
    this.policy = const MockLicensePolicy(),
    this.responseDelay = Duration.zero,
    this.requiredBearerToken,
    Map<String, String> requiredHeaders = const <String, String>{},
    List<int>? fairPlaySpck,
    List<int>? fairPlaySessionKey,
    DateTime Function()? clock,
    this.corsOrigin = '*',
    this.allowAdminEndpoints = true,
    this.maxRequestLogEntries = 1000,
  })  : address = address ?? InternetAddress.loopbackIPv4,
        requestedPort = requestedPort ?? port,
        fairPlaySpck = List<int>.unmodifiable(fairPlaySpck ?? _defaultFairPlaySpck),
        fairPlaySessionKey = List<int>.unmodifiable(
            fairPlaySessionKey ?? _defaultFairPlaySessionKey),
        requiredHeaders = Map<String, String>.unmodifiable(requiredHeaders),
        _clock = clock ?? DateTime.now,
        _startedAt = (clock ?? DateTime.now)().toUtc() {
    if (this.fairPlaySpck.length != 16) {
      throw ArgumentError.value(fairPlaySpck, 'fairPlaySpck', 'Must be 16 bytes');
    }
    if (this.fairPlaySessionKey.length != 16) {
      throw ArgumentError.value(
          fairPlaySessionKey, 'fairPlaySessionKey', 'Must be 16 bytes');
    }
    addKeys(keys);
  }

  /// Creates and binds a server in one step:
  /// `final server = await MockLicenseServer.launch(keys: [...]);`
  static Future<MockLicenseServer> launch({
    InternetAddress? address,
    int port = 0,
    Iterable<MockLicenseKey> keys = const <MockLicenseKey>[],
    MockLicensePolicy policy = const MockLicensePolicy(),
    Duration responseDelay = Duration.zero,
    String? requiredBearerToken,
    Map<String, String> requiredHeaders = const <String, String>{},
    List<int>? fairPlaySpck,
    List<int>? fairPlaySessionKey,
    DateTime Function()? clock,
    String corsOrigin = '*',
    bool allowAdminEndpoints = true,
    int maxRequestLogEntries = 1000,
  }) async {
    final server = MockLicenseServer(
      address: address,
      requestedPort: port,
      keys: keys,
      policy: policy,
      responseDelay: responseDelay,
      requiredBearerToken: requiredBearerToken,
      requiredHeaders: requiredHeaders,
      fairPlaySpck: fairPlaySpck,
      fairPlaySessionKey: fairPlaySessionKey,
      clock: clock,
      corsOrigin: corsOrigin,
      allowAdminEndpoints: allowAdminEndpoints,
      maxRequestLogEntries: maxRequestLogEntries,
    );
    await server.start();
    return server;
  }

  /// Binds the HTTP server and starts listening. Idempotent.
  Future<MockLicenseServer> start() async {
    if (_http != null) return this;
    if (_closed) {
      throw StateError('MockLicenseServer was closed; create a new instance');
    }
    final server = await HttpServer.bind(address, requestedPort);
    server.autoCompress = true;
    _http = server;
    _subscription = server.listen(
      (request) {
        unawaited(_handleRequest(request));
      },
      onError: (_) {},
    );
    return this;
  }

  bool get isRunning => _http != null && !_closed;
  bool get isClosed => _closed;
  int get port => _http?.port ?? requestedPort;
  DateTime get now => _clock().toUtc();
  int get keyVersion => _keyVersion;
  int get licenseCount => _licenseSequence;
  List<MockLicenseKey> get keys =>
      List<MockLicenseKey>.unmodifiable(_keys.values);
  Set<String> get revokedKids => Set<String>.unmodifiable(_revokedKids);
  List<MockLicenseRequestRecord> get requestLog =>
      List<MockLicenseRequestRecord>.unmodifiable(_requestLog);
  List<MockLicenseRequestRecord> get requests => requestLog;
  MockLicenseRequestRecord? get lastRequest =>
      _requestLog.isEmpty ? null : _requestLog.last;
  MockLicenseServerMetrics get metrics => _metrics;
  Map<String, dynamic> get metricsJson => _metrics.toJson();

  Uri uri(String path) {
    final p = path.startsWith('/') ? path : '/$path';
    return Uri(scheme: 'http', host: address.address, port: port, path: p);
  }

  Uri get baseUrl => Uri(scheme: 'http', host: address.address, port: port);
  Uri get licenseUrl => uri('/license');
  Uri get fairPlayUrl => uri('/fairplay');
  Uri get playReadyUrl => uri('/playready');
  Uri get widevineUrl => uri('/widevine');
  Uri get clearKeyUrl => uri('/clearkey');

  Uri endpointFor(String keySystem) {
    final normalized = normalizeStoredLicenseKeySystem(keySystem);
    switch (normalized) {
      case 'com.apple.fps':
        return fairPlayUrl;
      case 'com.microsoft.playready':
        return playReadyUrl;
      case 'com.widevine.alpha':
        return widevineUrl;
      case 'org.w3.clearkey':
        return clearKeyUrl;
      default:
        return licenseUrl;
    }
  }

  // ---- key / policy / revocation configuration ---------------------------

  void addKeys(Iterable<MockLicenseKey> keys) {
    for (final key in keys) {
      setKey(
        kid: key.kid,
        key: key.key,
        assetId: key.assetId,
        type: key.type,
        policy: key.policy,
      );
    }
  }

  void setKey({
    required String kid,
    required String key,
    String? assetId,
    String type = 'CONTENT',
    MockLicensePolicy? policy,
  }) {
    final entry = MockLicenseKey(
      kid: kid,
      key: key,
      assetId: assetId,
      type: type,
      policy: policy,
    );
    _keys[entry.kid] = entry;
    _rotatedAliases.remove(entry.kid);
    if (assetId != null && assetId.trim().isNotEmpty) {
      _assetToKid[assetId.trim().toLowerCase()] = entry.kid;
    }
  }

  bool removeKey(String kidOrAsset) {
    final kid = _resolveKid(kidOrAsset);
    if (kid == null) return false;
    final removed = _keys.remove(kid);
    _revokedKids.remove(kid);
    _assetToKid.removeWhere((_, v) => v == kid);
    _rotatedAliases.removeWhere((k, v) => k == kid || v == kid);
    return removed != null;
  }

  void clearKeys() {
    _keys.clear();
    _assetToKid.clear();
    _rotatedAliases.clear();
    _revokedKids.clear();
  }

  /// Replaces the key for [kidOrAsset] (same KID by default) and returns the
  /// new key entry. Increments [keyVersion] included in subsequent responses.
  /// When [newKid] differs, requests using the old KID are aliased to the new
  /// KID so rotation can be exercised with an unchanged client request.
  MockLicenseKey rotateKey({
    required String kidOrAsset,
    required String newKey,
    String? newKid,
    String? assetId,
  }) {
    final oldKid = _resolveKid(kidOrAsset);
    if (oldKid == null) {
      throw StateError('Unknown key/KID for rotation: $kidOrAsset');
    }
    final old = _keys[oldKid]!;
    final targetKid = newKid == null || newKid.trim().isEmpty
        ? old.kid
        : (_normalizeMockKid(newKid) ??
            (throw ArgumentError.value(newKid, 'newKid', 'Invalid KID')));
    final targetAsset = assetId ?? old.assetId;
    final rotated = MockLicenseKey(
      kid: targetKid,
      key: newKey,
      assetId: targetAsset,
      type: old.type,
      policy: old.policy,
    );
    _keys.remove(oldKid);
    _keys[rotated.kid] = rotated;
    _revokedKids.remove(oldKid);
    _revokedKids.remove(rotated.kid);
    _assetToKid.removeWhere((_, v) => v == oldKid);
    if (targetAsset != null && targetAsset.trim().isNotEmpty) {
      _assetToKid[targetAsset.trim().toLowerCase()] = rotated.kid;
    }
    if (targetKid != oldKid) {
      _rotatedAliases[oldKid] = targetKid;
    } else {
      _rotatedAliases.remove(oldKid);
    }
    _keyVersion++;
    return rotated;
  }

  void revokeKey(String kidOrAsset, {bool revoked = true}) {
    final kid = _resolveKid(kidOrAsset);
    if (kid == null) {
      throw StateError('Unknown key/KID to revoke: $kidOrAsset');
    }
    if (revoked) {
      _revokedKids.add(kid);
    } else {
      _revokedKids.remove(kid);
    }
  }

  void unrevokeKey(String kidOrAsset) => revokeKey(kidOrAsset, revoked: false);

  void revoke(String kidOrAsset, {bool revoked = true}) =>
      revokeKey(kidOrAsset, revoked: revoked);

  void unrevoke(String kidOrAsset) => revokeKey(kidOrAsset, revoked: false);

  void setPolicy(MockLicensePolicy policy, {String? kidOrAsset}) {
    if (kidOrAsset == null || kidOrAsset.trim().isEmpty) {
      this.policy = policy;
      return;
    }
    final kid = _resolveKid(kidOrAsset);
    if (kid == null) {
      throw StateError('Unknown key/KID for policy: $kidOrAsset');
    }
    final old = _keys[kid]!;
    _keys[kid] = old.copyWith(policy: policy);
  }

  // ---- failure injection --------------------------------------------------

  /// Fails the next [count] license requests with [status] and [message].
  void failNextRequests({
    int count = 1,
    int status = 500,
    String message = 'Injected mock license server failure',
    String? code,
    bool revoked = false,
  }) {
    _failNextRemaining = count;
    _failNextStatus = status;
    _failNextMessage = message;
    _failNextCode = code;
    _failNextRevoked = revoked;
  }

  /// Fails every license request until [clearFailures].
  void failAllRequests({
    int status = 500,
    String message = 'Injected mock license server failure',
    String? code,
    bool revoked = false,
  }) {
    _failAll = true;
    _failAllStatus = status;
    _failAllMessage = message;
    _failAllCode = code;
    _failAllRevoked = revoked;
  }

  void clearFailures() {
    _failAll = false;
    _failNextRemaining = 0;
    _failNextRevoked = false;
    _failAllRevoked = false;
  }

  bool get hasInjectedFailure => _failAll || _failNextRemaining > 0;
  int get failNextRemaining => _failNextRemaining;

  _MockFailure? _consumeFailure() {
    if (_failNextRemaining > 0) {
      _failNextRemaining--;
      return _MockFailure(
        status: _failNextStatus,
        message: _failNextMessage,
        code: _failNextCode,
        revoked: _failNextRevoked,
      );
    }
    if (_failAll) {
      return _MockFailure(
        status: _failAllStatus,
        message: _failAllMessage,
        code: _failAllCode,
        revoked: _failAllRevoked,
      );
    }
    return null;
  }

  // ---- metrics / cleanup --------------------------------------------------

  void resetMetrics() {
    _metrics
      ..totalRequests = 0
      ..licenseRequests = 0
      ..successfulRequests = 0
      ..failedRequests = 0
      ..fairPlayRequests = 0
      ..playReadyRequests = 0
      ..widevineRequests = 0
      ..clearKeyRequests = 0
      ..unauthorizedRequests = 0
      ..revokedRequests = 0
      ..delayedRequests = 0
      ..optionsRequests = 0
      ..healthRequests = 0
      ..metricsRequests = 0
      ..retryableErrors = 0
      ..keyNotFoundRequests = 0;
  }

  void clearRequestLog() => _requestLog.clear();

  Future<void> close({bool force = true}) async {
    if (_closed) return;
    _closed = true;
    final sub = _subscription;
    _subscription = null;
    final http = _http;
    _http = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (http != null) {
      try {
        await http.close(force: force);
      } catch (_) {}
    }
  }

  Future<void> dispose() => close();

  // ---- request handling ---------------------------------------------------

  Future<void> _handleRequest(HttpRequest request) async {
    final watch = Stopwatch()..start();
    final startedAt = now;
    _metrics.totalRequests++;
    _requestSequence++;
    final sequence = _requestSequence;
    final method = request.method.toUpperCase();
    final path = request.uri.path.isEmpty ? '/' : request.uri.path;
    final lowerPath = path.toLowerCase();
    final requestHeaders = _headersToMap(request.headers);

    Uint8List responseBody = Uint8List(0);
    int status = 200;
    String contentType = 'application/json; charset=utf-8';
    Map<String, String> responseHeaders = const <String, String>{};
    String keySystem = '';
    String? kidHex;
    String? assetId;
    int? keyVersion;
    bool revoked = false;
    String? errorText;
    String? errorCode;
    bool licenseRequest = false;
    Uint8List requestBody = Uint8List(0);

    try {
      if (method == 'OPTIONS') {
        _metrics.optionsRequests++;
        await _send(
          request,
          status: 204,
          contentType: 'text/plain; charset=utf-8',
          body: Uint8List(0),
          extraHeaders: const <String, String>{'x-mock-license-server': 'synthetic'},
        );
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: 'options',
          status: status,
          success: true,
          requestHeaders: requestHeaders,
          responseHeaders: _corsHeaders(
              const <String, String>{'x-mock-license-server': 'synthetic'}),
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      if (method == 'GET' && lowerPath == '/health') {
        _metrics.healthRequests++;
        final payload = <String, dynamic>{
          'status': 'ok',
          'service': 'mock-license-server',
          'synthetic': true,
          'keyVersion': _keyVersion,
          'keyCount': _keys.length,
          'revokedCount': _revokedKids.length,
          'licenseCount': _licenseSequence,
          'startedAt': _startedAt.toIso8601String(),
          'now': now.toIso8601String(),
        };
        final bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
        responseBody = bytes;
        final headers = <String, String>{'x-mock-license-server': 'synthetic'};
        responseHeaders = _corsHeaders(headers);
        await _send(
          request,
          status: 200,
          contentType: contentType,
          body: bytes,
          extraHeaders: headers,
        );
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: 'health',
          status: 200,
          success: true,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      if (method == 'GET' &&
          allowAdminEndpoints &&
          lowerPath == '/metrics') {
        _metrics.metricsRequests++;
        final payload = <String, dynamic>{
          ..._metrics.toJson(),
          'keyVersion': _keyVersion,
          'keyCount': _keys.length,
          'revokedCount': _revokedKids.length,
          'licenseCount': _licenseSequence,
          'logEntries': _requestLog.length,
        };
        final bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
        responseBody = bytes;
        final headers = <String, String>{'x-mock-license-server': 'synthetic'};
        responseHeaders = _corsHeaders(headers);
        await _send(
          request,
          status: 200,
          contentType: contentType,
          body: bytes,
          extraHeaders: headers,
        );
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: 'metrics',
          status: 200,
          success: true,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      if (method == 'GET' &&
          allowAdminEndpoints &&
          lowerPath == '/requests') {
        final payload = <String, dynamic>{
          'requests': _requestLog.map((r) => r.toJson()).toList(growable: false),
        };
        final bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
        responseBody = bytes;
        final headers = <String, String>{'x-mock-license-server': 'synthetic'};
        responseHeaders = _corsHeaders(headers);
        await _send(
          request,
          status: 200,
          contentType: contentType,
          body: bytes,
          extraHeaders: headers,
        );
        return;
      }

      if (method != 'POST') {
        status = 405;
        errorText = 'Method not allowed';
        errorCode = 'method_not_allowed';
        final resp = _jsonErrorResponse(
          status: status,
          system: '',
          message: errorText,
          code: errorCode,
        );
        responseBody = resp.body;
        contentType = resp.contentType;
        responseHeaders = _corsHeaders(resp.headers);
        await _send(request, status: status, contentType: contentType,
            body: responseBody, extraHeaders: resp.headers);
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: keySystem,
          status: status,
          success: false,
          error: errorText,
          code: errorCode,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      try {
        requestBody = await _readBody(request);
      } catch (e) {
        status = 413;
        errorText = 'Request body error: $e';
        errorCode = 'invalid_request';
        final resp = _jsonErrorResponse(
          status: status,
          system: '',
          message: errorText,
          code: errorCode,
        );
        responseBody = resp.body;
        contentType = resp.contentType;
        responseHeaders = _corsHeaders(resp.headers);
        await _send(request, status: status, contentType: contentType,
            body: responseBody, extraHeaders: resp.headers);
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: keySystem,
          status: status,
          success: false,
          error: errorText,
          code: errorCode,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      final isLicenseEndpoint = _isLicensePath(lowerPath);
      if (!isLicenseEndpoint) {
        status = 404;
        errorText = 'Not found: $path';
        errorCode = 'not_found';
        final resp = _jsonErrorResponse(
          status: status,
          system: '',
          message: errorText,
          code: errorCode,
        );
        responseBody = resp.body;
        contentType = resp.contentType;
        responseHeaders = _corsHeaders(resp.headers);
        await _send(request, status: status, contentType: contentType,
            body: responseBody, extraHeaders: resp.headers);
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: keySystem,
          status: status,
          success: false,
          error: errorText,
          code: errorCode,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      licenseRequest = true;
      _metrics.licenseRequests++;
      keySystem = _detectKeySystem(
        path: lowerPath,
        query: request.uri.queryParameters,
        body: requestBody,
      );
      _incrementSystemMetric(keySystem);

      if (!_isAuthorized(request)) {
        _metrics.unauthorizedRequests++;
        _metrics.failedRequests++;
        status = 401;
        errorText = 'Unauthorized: missing or invalid credentials';
        errorCode = 'license.unauthorized';
        final resp = _jsonErrorResponse(
          status: status,
          system: keySystem,
          message: errorText,
          code: errorCode,
        );
        responseBody = resp.body;
        contentType = resp.contentType;
        responseHeaders = _corsHeaders(resp.headers);
        await _send(request, status: status, contentType: contentType,
            body: responseBody, extraHeaders: resp.headers);
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: keySystem,
          status: status,
          success: false,
          error: errorText,
          code: errorCode,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      final injected = _consumeFailure();
      if (injected != null) {
        if (injected.status == 408 ||
            injected.status == 429 ||
            injected.status >= 500) {
          _metrics.retryableErrors++;
        }
        status = injected.status;
        errorText = injected.message;
        errorCode = injected.code ?? 'license.serverError';
        revoked = injected.revoked ||
            (errorCode.toLowerCase().contains('revok'));
        if (revoked) _metrics.revokedRequests++;
        _metrics.failedRequests++;
        final resp = _errorResponse(
          system: keySystem,
          status: status,
          message: injected.message,
          code: errorCode,
          revoked: revoked,
          soap12: false,
        );
        responseBody = resp.body;
        contentType = resp.contentType;
        responseHeaders = _corsHeaders(resp.headers);
        await _send(request, status: status, contentType: contentType,
            body: responseBody, extraHeaders: resp.headers);
        _record(
          sequence: sequence,
          timestamp: startedAt,
          method: method,
          path: path,
          keySystem: keySystem,
          status: status,
          success: false,
          error: errorText,
          code: errorCode,
          revoked: revoked,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeaders,
          requestBody: requestBody,
          responseBody: responseBody,
          elapsed: watch.elapsed,
        );
        return;
      }

      if (responseDelay > Duration.zero) {
        _metrics.delayedRequests++;
        await Future<void>.delayed(responseDelay);
      }

      _MockResponse response;
      switch (keySystem) {
        case 'fairplay':
          response = _handleFairPlay(request, requestBody);
          break;
        case 'playready':
          response = _handlePlayReady(request, requestBody);
          break;
        case 'clearkey':
          response = _handleJsonDrm(request, requestBody, 'clearkey');
          break;
        case 'widevine':
        default:
          response = _handleJsonDrm(request, requestBody, 'widevine');
          break;
      }

      status = response.status;
      contentType = response.contentType;
      responseBody = response.body;
      kidHex = response.kidHex;
      assetId = response.assetId;
      keyVersion = response.keyVersion;
      revoked = response.revoked;
      errorText = response.error;
      errorCode = response.code;
      final headers = <String, String>{
        'x-mock-license-server': 'synthetic',
        if (response.keySystem.isNotEmpty)
          'x-mock-key-system': response.keySystem,
        if (keyVersion != null) 'x-mock-key-version': '$keyVersion',
        if (revoked) 'x-mock-revoked': 'true',
        if (response.code != null) 'x-mock-license-code': response.code!,
        ...response.headers,
      };
      responseHeaders = _corsHeaders(headers);
      if (!response.isSuccess) {
        _metrics.failedRequests++;
        if (revoked) _metrics.revokedRequests++;
        if (response.code == 'license.keyNotFound') _metrics.keyNotFoundRequests++;
      } else {
        _metrics.successfulRequests++;
      }
      await _send(
        request,
        status: status,
        contentType: contentType,
        body: responseBody,
        extraHeaders: headers,
      );
    } catch (e) {
      status = 500;
      errorText = 'Mock server error: $e';
      errorCode = 'serverError';
      _metrics.failedRequests++;
      try {
        final resp = _jsonErrorResponse(
          status: 500,
          system: keySystem,
          message: errorText,
          code: errorCode,
        );
        responseBody = resp.body;
        contentType = resp.contentType;
        responseHeaders = _corsHeaders(resp.headers);
        await _send(request, status: 500, contentType: contentType,
            body: responseBody, extraHeaders: resp.headers);
      } catch (_) {}
    }

    if (licenseRequest) {
      _record(
        sequence: sequence,
        timestamp: startedAt,
        method: method,
        path: path,
        keySystem: keySystem,
        status: status,
        success: status >= 200 && status < 300,
        error: errorText,
        code: errorCode,
        kidHex: kidHex,
        assetId: assetId,
        keyVersion: keyVersion,
        revoked: revoked,
        requestHeaders: requestHeaders,
        responseHeaders: responseHeaders,
        requestBody: requestBody,
        responseBody: responseBody,
        elapsed: watch.elapsed,
      );
    }
  }

  void _record({
    required int sequence,
    required DateTime timestamp,
    required String method,
    required String path,
    required String keySystem,
    required int status,
    required bool success,
    String? error,
    String? code,
    String? kidHex,
    String? assetId,
    int? keyVersion,
    bool revoked = false,
    required Map<String, String> requestHeaders,
    required Map<String, String> responseHeaders,
    required Uint8List requestBody,
    required Uint8List responseBody,
    required Duration elapsed,
  }) {
    _requestLog.add(MockLicenseRequestRecord(
      sequence: sequence,
      timestamp: timestamp,
      method: method,
      path: path,
      keySystem: keySystem,
      statusCode: status,
      success: success,
      error: error,
      code: code,
      kidHex: kidHex,
      assetId: assetId,
      keyVersion: keyVersion,
      revoked: revoked,
      requestHeaders: requestHeaders,
      responseHeaders: responseHeaders,
      requestBody: Uint8List.fromList(requestBody),
      responseBody: Uint8List.fromList(responseBody),
      elapsed: elapsed,
    ));
    while (_requestLog.length > maxRequestLogEntries) {
      _requestLog.removeAt(0);
    }
  }

  Map<String, String> _headersToMap(HttpHeaders headers) {
    final out = <String, String>{};
    headers.forEach((name, values) {
      out[name.toLowerCase()] = values.join(', ');
    });
    return Map<String, String>.unmodifiable(out);
  }

  Map<String, String> _corsHeaders(Map<String, String> extra) {
    return <String, String>{
      'access-control-allow-origin': corsOrigin,
      'access-control-allow-methods': 'GET, POST, OPTIONS',
      'access-control-allow-headers':
          'Authorization, Content-Type, SOAPAction, Range, X-Requested-With, *',
      'access-control-expose-headers': '*',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
      ...extra,
    };
  }

  Future<Uint8List> _readBody(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      if (builder.length + chunk.length > _maxRequestBodyBytes) {
        throw StateError('request body exceeds $_maxRequestBodyBytes bytes');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<void> _send(
    HttpRequest request, {
    required int status,
    required String contentType,
    required Uint8List body,
    Map<String, String> extraHeaders = const <String, String>{},
  }) async {
    try {
      final response = request.response;
      response.statusCode = status;
      response.headers.set(HttpHeaders.contentTypeHeader, contentType,
          preserveHeaderCase: false);
      final headers = _corsHeaders(extraHeaders);
      headers.forEach((name, value) {
        if (name.toLowerCase() == 'content-type' ||
            name.toLowerCase() == 'content-length') {
          return;
        }
        response.headers.set(name, value, preserveHeaderCase: false);
      });
      if (status == 204) {
        response.contentLength = 0;
      } else {
        response.contentLength = body.length;
        if (body.isNotEmpty) response.add(body);
      }
      await response.close();
    } catch (_) {
      // Client disconnected or server closed while responding: ignore.
    }
  }

  bool _isAuthorized(HttpRequest request) {
    final token = requiredBearerToken;
    if (token != null && token.isNotEmpty) {
      final auth = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
      final expected = 'Bearer $token';
      if (auth.trim() != expected) {
        // Accept case-insensitive scheme.
        final parts = auth.trim().split(RegExp(r'\s+'));
        if (parts.length != 2 ||
            parts[0].toLowerCase() != 'bearer' ||
            parts[1] != token) {
          return false;
        }
      }
    }
    if (requiredHeaders.isNotEmpty) {
      for (final entry in requiredHeaders.entries) {
        final actual = request.headers.value(entry.key);
        if (actual != entry.value) return false;
      }
    }
    return true;
  }

  bool _isLicensePath(String lowerPath) {
    const exact = <String>{
      '/license',
      '/fairplay',
      '/fairplay/key',
      '/fairplay/spcp',
      '/fps',
      '/fps/key',
      '/fp',
      '/playready',
      '/playready/license',
      '/pr',
      '/widevine',
      '/widevine/license',
      '/wv',
      '/clearkey',
      '/clearkey/license',
      '/clear-key',
      '/ck',
    };
    if (exact.contains(lowerPath)) return true;
    return lowerPath.startsWith('/license/') ||
        lowerPath.contains('/fairplay') ||
        lowerPath.contains('/playready') ||
        lowerPath.contains('/widevine') ||
        lowerPath.contains('/clearkey');
  }

  String _detectKeySystem({
    required String path,
    required Map<String, String> query,
    required Uint8List body,
  }) {
    String? hint = query['key_system'] ??
        query['keySystem'] ??
        query['system'] ??
        query['drm'];
    if (hint != null && hint.trim().isNotEmpty) {
      final normalized = normalizeStoredLicenseKeySystem(hint);
      if (normalized.isNotEmpty) return _shortSystem(normalized);
    }
    if (path.contains('fairplay') || path.contains('/fps') || path.endsWith('/fp')) {
      return 'fairplay';
    }
    if (path.contains('playready') || path.endsWith('/pr')) return 'playready';
    if (path.contains('widevine')) return 'widevine';
    if (path.contains('clearkey') || path.contains('clear-key') || path.endsWith('/ck')) {
      return 'clearkey';
    }

    if (_looksLikeJson(body)) {
      try {
        final decoded = jsonDecode(utf8.decode(body));
        if (decoded is Map) {
          final map = Map<String, dynamic>.from(decoded);
          final raw = map['key_system'] ?? map['keySystem'] ?? map['system'];
          if (raw is String && raw.trim().isNotEmpty) {
            return _shortSystem(normalizeStoredLicenseKeySystem(raw));
          }
          if (map.containsKey('spc')) return 'fairplay';
          if (map.containsKey('challenge') ||
              map.containsKey('wrmheader') ||
              map.containsKey('wrmHeader')) {
            return 'playready';
          }
          if (map.containsKey('kids') ||
              map.containsKey('key_ids') ||
              map.containsKey('keys') ||
              map.containsKey('keyMap')) {
            return 'clearkey';
          }
        }
      } catch (_) {
        // Auto-detection falls through to binary heuristics below.
      }
    }
    if (body.length >= 4) {
      if (body[0] == 0x53 &&
          body[1] == 0x50 &&
          body[2] == 0x43 &&
          body[3] == 0x50) {
        return 'fairplay';
      }
      final version = (body[0] << 24) | (body[1] << 16) | (body[2] << 8) | body[3];
      if (version == 1 || version == 2) return 'fairplay';
      if (body.length >= 8 &&
          String.fromCharCodes(body.sublist(4, 8)) == 'pssh') {
        try {
          final box = parsePsshBox(body);
          if (box.systemId.toLowerCase() == playReadySystemId.toLowerCase()) {
            return 'playready';
          }
          if (box.systemId.toLowerCase() == fairPlaySystemId.toLowerCase()) {
            return 'fairplay';
          }
        } catch (_) {}
        return 'widevine';
      }
    }
    String text = '';
    try {
      text = decodePlayReadyText(body);
    } catch (_) {
      try {
        text = utf8.decode(body, allowMalformed: true);
      } catch (_) {}
    }
    if (text.contains('WRMHEADER') ||
        text.contains('PlayReadyKeyMessage') ||
        text.contains('AcquireLicense')) {
      return 'playready';
    }
    if (text.toLowerCase().contains('skd://')) return 'fairplay';
    return 'widevine';
  }

  String _shortSystem(String normalizedKeySystem) {
    switch (normalizedKeySystem) {
      case 'com.apple.fps':
        return 'fairplay';
      case 'com.microsoft.playready':
        return 'playready';
      case 'org.w3.clearkey':
        return 'clearkey';
      case 'com.widevine.alpha':
      default:
        return 'widevine';
    }
  }

  void _incrementSystemMetric(String keySystem) {
    switch (keySystem) {
      case 'fairplay':
        _metrics.fairPlayRequests++;
        break;
      case 'playready':
        _metrics.playReadyRequests++;
        break;
      case 'clearkey':
        _metrics.clearKeyRequests++;
        break;
      case 'widevine':
      default:
        _metrics.widevineRequests++;
        break;
    }
  }

  // ---- key resolution -----------------------------------------------------

  String? _resolveKid(String? kidOrAsset) {
    if (kidOrAsset == null || kidOrAsset.trim().isEmpty) return null;
    final raw = kidOrAsset.trim();
    final normalized = _normalizeMockKid(raw);
    if (normalized != null) {
      var current = normalized;
      for (var i = 0; i < 8; i++) {
        if (_keys.containsKey(current)) return current;
        final alias = _rotatedAliases[current];
        if (alias == null) break;
        current = alias;
      }
      if (_keys.containsKey(current)) return current;
      if (_revokedKids.contains(normalized)) return normalized;
    }
    final byAsset = _assetToKid[raw.toLowerCase()];
    if (byAsset != null) {
      return _resolveKid(byAsset);
    }
    return null;
  }

  ({MockLicenseKey key, bool revoked})? _resolveKeyEntry({
    String? kid,
    String? assetId,
  }) {
    String? resolved = _resolveKid(kid);
    if (resolved == null && assetId != null && assetId.trim().isNotEmpty) {
      resolved = _resolveKid(assetId);
    }
    if (resolved == null) {
      if (_keys.length == 1) {
        resolved = _keys.keys.first;
      } else {
        // If only one asset matches uniquely.
        if (assetId != null) {
          final alias = _assetToKid[assetId.trim().toLowerCase()];
          if (alias != null) resolved = _resolveKid(alias);
        }
        if (resolved == null && kid != null) {
          final alias = _rotatedAliases[_normalizeMockKid(kid) ?? ''];
          if (alias != null) resolved = _resolveKid(alias);
        }
      }
    }
    if (resolved == null) return null;
    final revoked = _revokedKids.contains(resolved);
    final key = _keys[resolved];
    if (key == null) return null;
    return (key: key, revoked: revoked);
  }

  bool _isRevokedKey(MockLicenseKey key) {
    final resolved = _resolveKid(key.kid) ?? key.kid;
    return _revokedKids.contains(key.kid) ||
        _revokedKids.contains(resolved) ||
        _revokedKids.any((r) => _resolveKid(r) == key.kid);
  }

  MockLicensePolicy _effectivePolicy(MockLicenseKey key) =>
      key.policy ?? policy;

  List<int> _hexBytes(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  Uint8List _derive16(String label, {String? salt}) {
    final digest = sha1Digest(utf8.encode(
      '$label|${salt ?? ''}|$_keyVersion',
    ));
    return Uint8List.fromList(digest.sublist(0, 16));
  }

  // ---- response builders --------------------------------------------------

  _MockResponse _jsonResponse({
    required int status,
    required Map<String, dynamic> payload,
    String keySystem = '',
    String? kidHex,
    String? assetId,
    int? keyVersion,
    bool revoked = false,
    String? error,
    String? code,
  }) {
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    return _MockResponse(
      status: status,
      contentType: 'application/json; charset=utf-8',
      body: bytes,
      keySystem: keySystem,
      kidHex: kidHex,
      assetId: assetId,
      keyVersion: keyVersion,
      revoked: revoked,
      error: error,
      code: code,
    );
  }

  _MockResponse _jsonErrorResponse({
    required int status,
    required String system,
    required String message,
    String? code,
    bool revoked = false,
  }) {
    return _jsonResponse(
      status: status,
      keySystem: system,
      error: message,
      code: code,
      revoked: revoked,
      payload: <String, dynamic>{
        'error': message,
        if (code != null) 'code': code,
        'revoked': revoked,
        'key_system': system,
        'synthetic': true,
      },
    );
  }

  _MockResponse _errorResponse({
    required String system,
    required int status,
    required String message,
    String? code,
    bool revoked = false,
    bool soap12 = false,
  }) {
    if (system == 'playready' && (revoked || status == 401 || status == 404)) {
      if (revoked) {
        final errorCode = 0x8004C065; // DRM_E_DEVCERT_REVOKED
        final xml = buildPlayReadySoapResponse(
          errorCode: errorCode,
          errorMessage: message,
          asSoapFault: true,
          soap12: soap12,
        );
        return _MockResponse(
          status: status == 200 ? 403 : status,
          contentType: 'text/xml; charset=utf-8',
          body: Uint8List.fromList(utf8.encode(xml)),
          keySystem: system,
          revoked: true,
          error: message,
          code: code ?? 'license.revoked',
          headers: const <String, String>{'x-mock-revoked': 'true'},
        );
      }
    }
    return _jsonErrorResponse(
      status: status,
      system: system,
      message: message,
      code: code,
      revoked: revoked,
    );
  }

  _MockResponse _revocationResponse({
    required String system,
    required String message,
    required String kidHex,
    required String? assetId,
    String? code,
  }) {
    final effectiveCode = code ?? 'license.revoked';
    if (system == 'playready') {
      final xml = buildPlayReadySoapResponse(
        errorCode: 0x8004C065,
        errorMessage: message,
        asSoapFault: true,
        soap12: false,
      );
      return _MockResponse(
        status: 403,
        contentType: 'text/xml; charset=utf-8',
        body: Uint8List.fromList(utf8.encode(xml)),
        keySystem: system,
        kidHex: kidHex,
        assetId: assetId,
        keyVersion: _keyVersion,
        revoked: true,
        error: message,
        code: effectiveCode,
      );
    }
    return _jsonErrorResponse(
      status: 403,
      system: system,
      message: message,
      code: effectiveCode,
      revoked: true,
    );
  }

  // ---- FairPlay -----------------------------------------------------------

  _MockResponse _handleFairPlay(HttpRequest request, Uint8List body) {
    Map<String, dynamic> json = <String, dynamic>{};
    Uint8List? spc;
    String? requestedFormat;
    if (_looksLikeJson(body)) {
      try {
        final decoded = jsonDecode(utf8.decode(body));
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (e) {
        return _jsonErrorResponse(
          status: 400,
          system: 'fairplay',
          message: 'Malformed FairPlay JSON request: $e',
          code: 'fairplay.invalidRequest',
        );
      }
      final spcRaw = json['spc'];
      if (spcRaw is String) {
        spc = _decodeMockBytes(spcRaw, preferHex: false);
      } else if (spcRaw is List<int>) {
        spc = Uint8List.fromList(spcRaw);
      }
      requestedFormat = (json['format'] ??
              json['response_format'] ??
              request.uri.queryParameters['format'])
          ?.toString()
          .trim()
          .toLowerCase();
    } else {
      spc = body;
      requestedFormat =
          request.uri.queryParameters['format']?.trim().toLowerCase();
    }
    if (spc == null || spc.isEmpty) {
      return _jsonErrorResponse(
        status: 400,
        system: 'fairplay',
        message: 'FairPlay request has no SPC payload',
        code: 'fairplay.spcRequired',
      );
    }

    FairPlaySpcContainer container;
    try {
      container = FairPlaySpcContainer.parse(spc);
    } catch (e) {
      return _jsonErrorResponse(
        status: 400,
        system: 'fairplay',
        message: 'Malformed FairPlay SPC: $e',
        code: 'fairplay.spcParseFailed',
      );
    }

    String? assetId;
    Uint8List? r1;
    Uint8List? antiReplaySeed;
    try {
      final blocks = container.parsePayloadTllvs(fairPlaySpck);
      final info = parseFairPlaySpcTllvInfo(blocks);
      assetId = info.assetId;
      r1 = info.sessionKeyR1 == null
          ? null
          : Uint8List.fromList(info.sessionKeyR1!);
      antiReplaySeed = info.antiReplaySeed == null
          ? null
          : Uint8List.fromList(info.antiReplaySeed!);
    } catch (_) {
      // Fallback to explicit JSON session fields (useful with real/opaque SPCs).
    }

    String? jsonAsset = json['asset_id'] ??
        json['assetId'] ??
        request.uri.queryParameters['asset_id'] ??
        request.uri.queryParameters['assetId'];
    assetId ??= jsonAsset?.toString();
    final jsonR1 = json['r1'] ?? json['R1'];
    if (r1 == null && jsonR1 != null) {
      r1 = _decodeMockBytes(jsonR1);
    }
    final jsonSeed = json['anti_replay_seed'] ?? json['antiReplaySeed'] ?? json['seed'];
    if (antiReplaySeed == null && jsonSeed != null) {
      antiReplaySeed = _decodeMockBytes(jsonSeed);
    }
    if (r1 == null ||
        r1.isEmpty ||
        antiReplaySeed == null ||
        antiReplaySeed.length != 16) {
      return _jsonErrorResponse(
        status: 400,
        system: 'fairplay',
        message:
            'FairPlay SPC session materials could not be recovered (need R1 and '
            '16-byte anti-replay seed via SPCK decrypt or r1/anti_replay_seed fields)',
        code: 'fairplay.spcParseFailed',
      );
    }
    final jsonSessionKey =
        json['session_key'] ?? json['sessionKey'] ?? json['sk'];
    Uint8List? sessionKey;
    if (jsonSessionKey != null) {
      sessionKey = _decodeMockBytes(jsonSessionKey);
    }
    sessionKey ??= Uint8List.fromList(fairPlaySessionKey);
    if (sessionKey.length != 16) {
      return _jsonErrorResponse(
        status: 400,
        system: 'fairplay',
        message: 'FairPlay session key must be 16 bytes',
        code: 'fairplay.invalidRequest',
      );
    }

    final requestedKid = (json['kid'] ??
            json['key_id'] ??
            json['keyId'] ??
            request.uri.queryParameters['kid'])
        ?.toString();
    final entry = _resolveKeyEntry(kid: requestedKid, assetId: assetId);
    if (entry == null) {
      return _jsonErrorResponse(
        status: 404,
        system: 'fairplay',
        message: 'No FairPlay key configured for ${requestedKid ?? assetId ?? "request"}',
        code: 'license.keyNotFound',
      );
    }
    if (entry.revoked) {
      return _revocationResponse(
        system: 'fairplay',
        message: 'FairPlay key ${entry.key.kid} has been revoked',
        kidHex: entry.key.kid,
        assetId: assetId,
      );
    }
    final keyBytes = _hexBytes(entry.key.key);
    if (keyBytes.length != 16) {
      return _jsonErrorResponse(
        status: 500,
        system: 'fairplay',
        message: 'FairPlay requires a 16-byte AES-128 content key',
        code: 'license.invalidKey',
      );
    }
    final effectivePolicy = _effectivePolicy(entry.key);
    final issuedAt = now;
    final expiresAt = effectivePolicy.resolveExpiresAt(issuedAt);
    final leaseSeconds = expiresAt == null
        ? 0
        : (expiresAt.difference(issuedAt).inSeconds < 0
            ? 0
            : expiresAt.difference(issuedAt).inSeconds);
    final contentIv = _derive16('content-iv', salt: '${entry.key.kid}:${entry.key.key}');
    final ckcIv = _derive16('ckc-iv', salt: '${entry.key.kid}:${entry.key.key}');
    final ckc = buildSyntheticFairPlayCkc(
      contentKey: keyBytes,
      contentIv: contentIv,
      r1: r1,
      antiReplaySeed: antiReplaySeed,
      sessionKey: sessionKey,
      ckcIv: ckcIv,
      includeDuration: expiresAt != null,
      leaseDurationSeconds: leaseSeconds,
    );
    _licenseSequence++;

    final format = requestedFormat ??
        (request.headers.value('x-mock-response-format') ?? '').toLowerCase();
    if (format == 'spcp') {
      final envelope = FairPlaySpcpMessage.encode(
        type: FairPlaySpcpMessageType.licenseResponse,
        requestId: _licenseSequence,
        payload: ckc,
      );
      return _MockResponse(
        status: 200,
        contentType: 'application/octet-stream',
        body: Uint8List.fromList(envelope),
        keySystem: 'fairplay',
        kidHex: entry.key.kid,
        assetId: assetId,
        keyVersion: _keyVersion,
        headers: const <String, String>{
          'x-mock-synthetic': 'true',
          'x-mock-response-format': 'spcp',
        },
      );
    }
    if (format == 'raw' || format == 'ckc') {
      return _MockResponse(
        status: 200,
        contentType: 'application/octet-stream',
        body: Uint8List.fromList(ckc),
        keySystem: 'fairplay',
        kidHex: entry.key.kid,
        assetId: assetId,
        keyVersion: _keyVersion,
        headers: const <String, String>{
          'x-mock-synthetic': 'true',
          'x-mock-response-format': 'raw-ckc',
        },
      );
    }

    final policyJson = effectivePolicy.toJson(issuedAt);
    final payload = <String, dynamic>{
      'ckc': base64Encode(ckc),
      'kid': entry.key.kid,
      'key_id': entry.key.kid,
      if (assetId != null) 'asset_id': assetId,
      'key_version': _keyVersion,
      'rotation': _keyVersion,
      'type': effectivePolicy.persistable == false
          ? 'temporary'
          : 'persistent',
      if (expiresAt != null) 'expires_at': expiresAt.toUtc().toIso8601String(),
      if (expiresAt != null) 'expiration': expiresAt.toUtc().toIso8601String(),
      'policy': policyJson,
      'synthetic': true,
      'format': 'fairplay-synthetic-ckc',
      'warning':
          'Synthetic CKC layout for local/mock use; not an Apple device certificate license',
    };
    return _jsonResponse(
      status: 200,
      keySystem: 'fairplay',
      kidHex: entry.key.kid,
      assetId: assetId,
      keyVersion: _keyVersion,
      payload: payload,
      code: null,
    );
  }

  // ---- PlayReady ----------------------------------------------------------

  _MockResponse _handlePlayReady(HttpRequest request, Uint8List body) {
    String? wrmHeaderXml;
    String? requestedKid;
    String? assetId;
    String? customData;
    String? licenseNonce;
    String? transactionId;
    bool soap12 = false;
    Map<String, dynamic> json = <String, dynamic>{};

    if (_looksLikeJson(body)) {
      try {
        final decoded = jsonDecode(utf8.decode(body));
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (e) {
        return _jsonErrorResponse(
          status: 400,
          system: 'playready',
          message: 'Malformed PlayReady JSON request: $e',
          code: 'playready.invalidRequest',
        );
      }
      requestedKid = (json['kid'] ?? json['key_id'] ?? json['keyId'])?.toString();
      assetId = (json['asset_id'] ?? json['assetId'])?.toString();
      customData = json['custom_data']?.toString() ?? json['customData']?.toString();
      licenseNonce = json['license_nonce']?.toString();
      transactionId = json['transaction_id']?.toString();
      final wrm = json['wrm_header'] ?? json['wrmHeader'] ?? json['wrm_header_xml'];
      if (wrm is String) wrmHeaderXml = wrm;
      final challenge = json['challenge'];
      if (challenge is String) {
        final decodedChallenge = _decodeMockBytes(challenge, preferHex: false);
        if (decodedChallenge != null && decodedChallenge.isNotEmpty) {
          body = decodedChallenge;
        }
      }
    }

    if (wrmHeaderXml == null) {
      String? text;
      try {
        text = decodePlayReadyText(body);
      } catch (_) {
        text = null;
      }
      if (text != null && text.trim().isNotEmpty) {
        final trimmed = text.trim();
        soap12 = trimmed.contains('soap12:') ||
            trimmed.contains(playReadySoap12Namespace) ||
            (request.headers.contentType?.mimeType
                    .toLowerCase()
                    .contains('application/soap+xml') ??
                false);
        String? challengeXml;
        try {
          if (trimmed.contains('PlayReadyKeyMessage')) {
            final km = PlayReadyKeyMessage.parse(trimmed);
            customData ??= km.customData;
            challengeXml = decodePlayReadyText(km.challenge);
            if (km.pro != null && km.pro!.isNotEmpty) {
              try {
                final pro = parsePlayReadyPro(km.pro!);
                requestedKid ??= pro.primaryKid;
                wrmHeaderXml ??= pro.headerXml;
              } catch (_) {}
            }
          } else if (trimmed.contains('Envelope')) {
            final soapAction = request.headers.value('soapaction');
            final soapRequest = PlayReadySoapRequest.parse(
              trimmed,
              headers: <String, String>{
                if (soapAction != null) 'SOAPAction': soapAction,
              },
            );
            challengeXml = soapRequest.challengeXml;
          } else if (trimmed.contains('Challenge')) {
            challengeXml = trimmed;
          }
        } catch (_) {
          challengeXml = null;
        }
        final txMatch = RegExp(
          r'<(?:[A-Za-z0-9_.-]+:)?TransactionID\b[^>]*>([^<]+)</',
          caseSensitive: false,
        ).firstMatch(trimmed);
        transactionId ??= txMatch?.group(1)?.trim();
        if (challengeXml != null && challengeXml.trim().isNotEmpty) {
          try {
            final challenge = PlayReadyChallengeXml.parse(challengeXml);
            customData ??= challenge.customData;
            licenseNonce ??= challenge.licenseNonce;
            wrmHeaderXml ??= challenge.wrmHeaderXml;
            requestedKid ??= parsePlayReadyWrmHeaderXml(challenge.wrmHeaderXml)
                .primaryKid;
          } catch (_) {
            final wrmMatch = RegExp(
              r'<(?:[A-Za-z0-9_.-]+:)?WRMHEADER\b[\s\S]*?</(?:[A-Za-z0-9_.-]+:)?WRMHEADER\s*>',
              caseSensitive: false,
            ).firstMatch(challengeXml);
            if (wrmMatch != null) {
              wrmHeaderXml ??= wrmMatch.group(0);
              try {
                requestedKid ??= parsePlayReadyWrmHeaderXml(wrmMatch.group(0)!)
                    .primaryKid;
              } catch (_) {}
            }
          }
        }
        if (requestedKid == null && wrmHeaderXml == null) {
          // Extract a raw WRMHEADER if the SOAP wrapping was too custom.
          final wrmMatch = RegExp(
            r'<(?:[A-Za-z0-9_.-]+:)?WRMHEADER\b[\s\S]*?</(?:[A-Za-z0-9_.-]+:)?WRMHEADER\s*>',
            caseSensitive: false,
          ).firstMatch(trimmed);
          if (wrmMatch != null) {
            wrmHeaderXml ??= wrmMatch.group(0);
            try {
              requestedKid ??= parsePlayReadyWrmHeaderXml(wrmMatch.group(0)!)
                  .primaryKid;
            } catch (_) {}
          }
        }
        if (requestedKid == null) {
          final proMatch = RegExp(
            r'<(?:[A-Za-z0-9_.-]+:)?Pro\b[^>]*>([^<]+)</',
            caseSensitive: false,
          ).firstMatch(trimmed);
          if (proMatch != null) {
            try {
              final proBytes = decodeBase64Lenient(proMatch.group(1)!);
              if (proBytes != null && proBytes.isNotEmpty) {
                final pro = parsePlayReadyPro(proBytes);
                requestedKid ??= pro.primaryKid;
                wrmHeaderXml ??= pro.headerXml;
              }
            } catch (_) {}
          }
        }
      } else if (body.isNotEmpty) {
        try {
          final box = parsePlayReadyPsshBox(body);
          requestedKid ??= box.keyIds.isEmpty ? null : box.keyIds.first;
        } catch (_) {
          try {
            final pro = parsePlayReadyPro(body);
            requestedKid ??= pro.primaryKid;
            wrmHeaderXml ??= pro.headerXml;
          } catch (_) {}
        }
      }
    }

    if (wrmHeaderXml != null && requestedKid == null) {
      try {
        requestedKid = parsePlayReadyWrmHeaderXml(wrmHeaderXml).primaryKid;
      } catch (_) {}
    }
    final queryKid = request.uri.queryParameters['kid'];
    if (requestedKid == null && queryKid != null && queryKid.isNotEmpty) {
      requestedKid = queryKid;
    }
    assetId ??= request.uri.queryParameters['asset_id'];

    final entry = _resolveKeyEntry(kid: requestedKid, assetId: assetId);
    if (entry == null) {
      return _errorResponse(
        system: 'playready',
        status: 400,
        message:
            'PlayReady request has no usable KID/WRMHEADER for configured keys',
        code: 'playready.invalidChallenge',
        soap12: soap12,
      );
    }
    if (entry.revoked) {
      final errorXml = buildPlayReadySoapResponse(
        errorCode: 0x8004C065,
        errorMessage: 'PlayReady key ${entry.key.kid} has been revoked',
        asSoapFault: true,
        soap12: soap12,
      );
      return _MockResponse(
        status: 403,
        contentType: 'text/xml; charset=utf-8',
        body: Uint8List.fromList(utf8.encode(errorXml)),
        keySystem: 'playready',
        kidHex: entry.key.kid,
        assetId: assetId,
        keyVersion: _keyVersion,
        revoked: true,
        error: 'PlayReady key ${entry.key.kid} has been revoked',
        code: 'license.revoked',
      );
    }

    final effectivePolicy = _effectivePolicy(entry.key);
    final issuedAt = now;
    final expiresAt = effectivePolicy.resolveExpiresAt(issuedAt);
    final policyJson = effectivePolicy.toJson(issuedAt);
    final licenseJson = <String, dynamic>{
      'version': 1,
      'keys': <Map<String, dynamic>>[
        <String, dynamic>{
          'kid': entry.key.kid,
          'key': entry.key.key,
          'type': entry.key.type,
        },
      ],
      if (expiresAt != null) 'expiration': expiresAt.toUtc().toIso8601String(),
      if (expiresAt != null) 'expiresAt': expiresAt.toUtc().toIso8601String(),
      'policy': policyJson,
      if (customData != null) 'customData': customData,
      'key_version': _keyVersion,
      'synthetic': true,
      'format': 'playready-clear-key-json',
    };
    final licenseBlob = Uint8List.fromList(utf8.encode(jsonEncode(licenseJson)));
    _licenseSequence++;
    final tx = (transactionId == null || transactionId.isEmpty)
        ? 'mock-pr-tx-$_licenseSequence'
        : transactionId;
    final responseXml = buildPlayReadySoapResponse(
      licenses: <Uint8List>[licenseBlob],
      transactionId: tx,
      customData: customData,
      licenseNonce: licenseNonce,
      responseId: 'mock-pr-resp-$_licenseSequence',
      expiration: expiresAt,
      soap12: soap12,
    );
    return _MockResponse(
      status: 200,
      contentType: soap12
          ? 'application/soap+xml; charset=utf-8'
          : 'text/xml; charset=utf-8',
      body: Uint8List.fromList(utf8.encode(responseXml)),
      keySystem: 'playready',
      kidHex: entry.key.kid,
      assetId: assetId,
      keyVersion: _keyVersion,
      headers: <String, String>{
        'x-mock-synthetic': 'true',
        'x-mock-response-format': 'playready-soap-clear-key-json',
        if (soap12)
          'content-type': 'application/soap+xml; charset=utf-8'
        else
          'SOAPAction': '"$playReadySoapActionAcquireLicense"',
      },
    );
  }

  // ---- Widevine / ClearKey ------------------------------------------------

  _MockResponse _handleJsonDrm(
    HttpRequest request,
    Uint8List body,
    String system,
  ) {
    Map<String, dynamic> json = <String, dynamic>{};
    final requestedKids = <String>[];
    void addKid(Object? raw) {
      final normalized = _normalizeMockKid(raw);
      if (normalized != null && !requestedKids.contains(normalized)) {
        requestedKids.add(normalized);
      }
    }

    void collectKids(Object? raw) {
      if (raw == null) return;
      if (raw is String) {
        if (raw.contains(',')) {
          for (final part in raw.split(',')) {
            collectKids(part.trim());
          }
          return;
        }
        addKid(raw);
        return;
      }
      if (raw is List) {
        for (final item in raw) {
          collectKids(item);
        }
        return;
      }
      if (raw is Map) {
        raw.forEach((k, v) {
          addKid(k);
          if (v is Map) {
            collectKids(v['kid'] ?? v['keyId'] ?? v['key_id']);
          }
        });
      }
    }

    String? initDataType;
    String? sessionType;
    if (_looksLikeJson(body)) {
      try {
        final decoded = jsonDecode(utf8.decode(body));
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (e) {
        return _jsonErrorResponse(
          status: 400,
          system: system,
          message: 'Malformed $system JSON request: $e',
          code: 'license.invalidRequest',
        );
      }
      collectKids(json['kids']);
      collectKids(json['key_ids'] ?? json['keyIds']);
      collectKids(json['kid'] ?? json['key_id'] ?? json['keyId']);
      initDataType = json['init_data_type']?.toString();
      sessionType = json['session_type']?.toString();
      for (final field in const <String>['pssh', 'init_data', 'initData']) {
        final raw = json[field];
        if (raw is String) {
          final bytes = _decodeMockBytes(raw, preferHex: raw.length % 2 == 0 &&
                  RegExp(r'^[0-9a-fA-F]+$').hasMatch(raw));
          if (bytes != null && bytes.isNotEmpty) {
            for (final kid in _extractKidsFromInitData(bytes)) {
              addKid(kid);
            }
          }
        }
      }
    } else if (body.isNotEmpty) {
      for (final kid in _extractKidsFromInitData(body)) {
        addKid(kid);
      }
      if (body.every((b) => b >= 0x20 && b < 0x7f)) {
        final text = utf8.decode(body, allowMalformed: true);
        for (final match in RegExp(r'[0-9a-fA-F]{32}').allMatches(text)) {
          addKid(match.group(0));
        }
      }
    }
    for (final queryKey in const <String>['kid', 'kids', 'key_id']) {
      final q = request.uri.queryParameters[queryKey];
      if (q != null) collectKids(q);
    }

    final selected = <MockLicenseKey>[];
    if (requestedKids.isNotEmpty) {
      for (final kid in requestedKids) {
        final resolved = _resolveKid(kid);
        if (resolved == null) continue;
        final key = _keys[resolved];
        if (key == null) continue;
        if (!selected.any((k) => k.kid == key.kid)) selected.add(key);
      }
      if (selected.isEmpty) {
        return _jsonErrorResponse(
          status: 404,
          system: system,
          message: 'No license key for requested KID(s): ${requestedKids.join(",")}',
          code: 'license.keyNotFound',
        );
      }
    } else {
      final asset = json['asset_id'] ?? json['assetId'];
      if (asset != null) {
        final resolved = _resolveKid(asset.toString());
        if (resolved != null && _keys[resolved] != null) {
          selected.add(_keys[resolved]!);
        }
      }
      if (selected.isEmpty) {
        if (_keys.length == 1) {
          selected.add(_keys.values.first);
        } else if (_keys.isNotEmpty) {
          // Return all active keys when no KID filter was supplied.
          selected.addAll(_keys.values);
        }
      }
      if (selected.isEmpty) {
        return _jsonErrorResponse(
          status: 404,
          system: system,
          message: 'Mock server has no configured content keys',
          code: 'license.keyNotFound',
        );
      }
    }

    final revokedKeys = selected.where(_isRevokedKey).toList();
    if (revokedKeys.isNotEmpty) {
      final first = revokedKeys.first;
      return _revocationResponse(
        system: system,
        message: '$system key ${first.kid} has been revoked',
        kidHex: first.kid,
        assetId: first.assetId,
      );
    }

    final effectivePolicy = _effectivePolicy(selected.first);
    final issuedAt = now;
    final expiresAt = effectivePolicy.resolveExpiresAt(issuedAt);
    final policyJson = effectivePolicy.toJson(issuedAt);
    final keyMaps = <Map<String, dynamic>>[];
    for (final key in selected) {
      final kidBytes = _hexBytes(key.kid);
      final keyBytes = _hexBytes(key.key);
      if (system == 'clearkey') {
        keyMaps.add(<String, dynamic>{
          'kty': 'oct',
          'kid': _base64UrlNoPad(kidBytes),
          'k': _base64UrlNoPad(keyBytes),
          'kidHex': key.kid,
          'keyHex': key.key,
          'type': key.type,
        });
      } else {
        keyMaps.add(<String, dynamic>{
          'kty': 'oct',
          'kid': key.kid,
          'key': key.key,
          'kidHex': key.kid,
          'keyHex': key.key,
          'kid_b64': _base64UrlNoPad(kidBytes),
          'k_b64': _base64UrlNoPad(keyBytes),
          'type': key.type,
        });
      }
    }
    _licenseSequence++;
    final payload = <String, dynamic>{
      'format': system == 'clearkey'
          ? 'clearkey-json'
          : 'widevine-clear-external',
      'key_system': system == 'clearkey'
          ? 'org.w3.clearkey'
          : 'com.widevine.alpha',
      'keys': keyMaps,
      'keyMap': <String, String>{
        for (final key in selected) key.kid: key.key,
      },
      if (selected.length == 1) 'kid': selected.first.kid,
      if (selected.length == 1) 'key': selected.first.key,
      if (selected.length == 1) 'key_id': selected.first.kid,
      'keyIds': selected.map((k) => k.kid).toList(growable: false),
      'key_version': _keyVersion,
      'rotation': _keyVersion,
      'expires_at': expiresAt?.toUtc().toIso8601String(),
      'expiration': expiresAt?.toUtc().toIso8601String(),
      'policy': policyJson,
      if (initDataType != null) 'init_data_type': initDataType,
      'type': (effectivePolicy.persistable == false ||
              sessionType == 'temporary')
          ? 'temporary'
          : 'persistent',
      'synthetic': true,
      'warning': system == 'clearkey'
          ? 'ClearKey JSON response generated by local mock server'
          : 'Synthetic Widevine external-key JSON for local/mock use; not a Widevine CDM-signed license',
    };
    return _jsonResponse(
      status: 200,
      keySystem: system,
      kidHex: selected.length == 1 ? selected.first.kid : null,
      assetId: selected.length == 1 ? selected.first.assetId : null,
      keyVersion: _keyVersion,
      payload: payload,
    );
  }

  List<String> _extractKidsFromInitData(Uint8List data) {
    final out = <String>[];
    void add(String kid) {
      final normalized = _normalizeMockKid(kid);
      if (normalized != null && !out.contains(normalized)) out.add(normalized);
    }

    if (data.isEmpty) return out;
    // Raw 16-byte KID list (keyids init data).
    if (data.length % 16 == 0 && data.length <= 256) {
      final allText = data.every((b) => b >= 0x20 && b < 0x7f);
      if (!allText) {
        for (var off = 0; off + 16 <= data.length; off += 16) {
          add(bytesToHex(data.sublist(off, off + 16)));
        }
        if (out.isNotEmpty) return out;
      }
    }
    // pssh box(es).
    try {
      final box = parsePsshBox(data);
      for (final kid in box.keyIds) {
        add(kid);
      }
      if (out.isNotEmpty) return out;
    } catch (_) {}
    // Widevine PSSH init data is protobuf; field 2 repeated bytes KIDs.
    for (var i = 0; i + 18 <= data.length; i++) {
      if (data[i] == 0x12 && data[i + 1] == 0x10) {
        add(bytesToHex(data.sublist(i + 2, i + 18)));
        i += 17;
      }
    }
    if (out.isNotEmpty) return out;
    // Hex text anywhere in the body.
    final text = utf8.decode(data, allowMalformed: true);
    for (final match in RegExp(r'[0-9a-fA-F]{32}').allMatches(text)) {
      add(match.group(0)!);
    }
    return out;
  }
}

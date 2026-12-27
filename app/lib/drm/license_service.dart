// High-level DRM license service coordinating FairPlay, PlayReady and
// external-key (ClearKey/Widevine) license exchanges with:
//   * local or real HTTP license servers
//   * retries/backoff, auth headers and request signing hooks
//   * [PersistentLicenseStore] caching, expiration, renewal, rotation and
//     revocation cleanup
//   * offline fallback to a still-usable cached license
//   * audit events, cancellation and disposal
//   * EME bridge / PlatformCdmAdapter integration (`EmeLicenseTransport` and
//     [EmeLicenseServiceLike])
//
// HONEST BOUNDARY: this service is the orchestration layer. Producing a real
// Apple SPC/CKC exchange still requires a platform FairPlay CDM + Apple
// certificate; a real PlayReady sealed challenge/XMR still requires a platform
// PlayReady CDM/device certificate; real Widevine licenses require a Widevine
// CDM. This layer wires injected providers/transports and parses clear-key JSON
// (including mock-server responses) into [DrmKey]s for FFmpeg/MSE external-key
// playback.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;
import '../media/cdm_playback_session.dart'
    show EmeLicenseBodyBuilder, EmeLicenseTransport;
import '../media/media_capabilities.dart' show MediaDrmKey;
import '../media/native_cdm_channel.dart'
    show
        kCdmKeySystemFairPlay,
        kCdmKeySystemPlayReady,
        normalizeNativeCdmKeySystem;
import '../media/platform_cdm.dart';
import 'fairplay.dart';
import 'fairplay_binary.dart';
import 'license_protocols.dart';
import 'persistent_license_codecs.dart';
import 'persistent_license_store.dart';
import 'playready_soap.dart';

// ---------------------------------------------------------------------------
// Errors, audit events, signer/auth hooks and cancellation
// ---------------------------------------------------------------------------

/// High-level error raised by [DrmLicenseService]. [code] is stable and
/// canonical (`license.unauthorized`, `license.revoked`, `license.expired`,
/// `license.network`, `license.timeout`, `license.serverError`,
/// `license.notFound`, `license.sealedCdmRequired`, `license.cancelled`,
/// `license.disposed`, ...); [protocolCode] preserves the underlying
/// FairPlay/PlayReady protocol error code when available.
class DrmLicenseException implements Exception {
  final String code;
  final String message;
  final String? keySystem;
  final String? sessionId;
  final String? protocolCode;
  final int? httpStatus;
  final bool retryable;
  final bool revoked;
  final Object? cause;

  const DrmLicenseException(
    this.code,
    this.message, {
    this.keySystem,
    this.sessionId,
    this.protocolCode,
    this.httpStatus,
    this.retryable = false,
    this.revoked = false,
    this.cause,
  });

  String get originalCode => protocolCode ?? code;

  DrmLicenseException withContext({String? keySystem, String? sessionId}) {
    return DrmLicenseException(
      code,
      message,
      keySystem: this.keySystem ?? keySystem,
      sessionId: this.sessionId ?? sessionId,
      protocolCode: protocolCode,
      httpStatus: httpStatus,
      retryable: retryable,
      revoked: revoked,
      cause: cause,
    );
  }

  @override
  String toString() {
    final parts = <String>[code];
    if (keySystem != null && keySystem!.isNotEmpty) parts.add(keySystem!);
    if (sessionId != null && sessionId!.isNotEmpty) parts.add(sessionId!);
    if (httpStatus != null) parts.add('HTTP $httpStatus');
    if (protocolCode != null && protocolCode != code) parts.add(protocolCode!);
    return 'DrmLicenseException(${parts.join(', ')}): $message';
  }
}

enum DrmLicenseAuditType {
  request,
  response,
  retry,
  cacheHit,
  cacheExpired,
  cacheRevoked,
  revoked,
  removed,
  persisted,
  renewed,
  rotated,
  offlineFallback,
  grant,
  error,
  cancelled,
  disposed,
}

class DrmLicenseAuditEvent {
  final DrmLicenseAuditType type;
  final String keySystem;
  final String? sessionId;
  final String? kidHex;
  final String? url;
  final int? statusCode;
  final String? code;
  final String? message;
  final bool success;
  final DateTime timestamp;
  final int? attempt;
  final Map<String, dynamic> details;

  const DrmLicenseAuditEvent({
    required this.type,
    required this.keySystem,
    this.sessionId,
    this.kidHex,
    this.url,
    this.statusCode,
    this.code,
    this.message,
    this.success = true,
    required this.timestamp,
    this.attempt,
    this.details = const <String, dynamic>{},
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type.name,
        'keySystem': keySystem,
        if (sessionId != null && sessionId!.isNotEmpty) 'sessionId': sessionId,
        if (kidHex != null && kidHex!.isNotEmpty) 'kid': kidHex,
        if (url != null) 'url': url,
        if (statusCode != null) 'statusCode': statusCode,
        if (code != null) 'code': code,
        if (message != null) 'message': message,
        'success': success,
        'timestamp': timestamp.toUtc().toIso8601String(),
        if (attempt != null) 'attempt': attempt,
        if (details.isNotEmpty) 'details': details,
      };

  @override
  String toString() =>
      'DrmLicenseAuditEvent(${type.name}, $keySystem'
      '${sessionId == null || sessionId!.isEmpty ? '' : ' $sessionId'}'
      '${statusCode == null ? '' : ' HTTP $statusCode'}'
      '${code == null ? '' : ' $code'})';
}

/// Observer for license audit/telemetry events.
typedef DrmLicenseAuditCallback = void Function(DrmLicenseAuditEvent event);

/// Context supplied to a [DrmLicenseRequestSigner].
class DrmLicenseSigningContext {
  final String keySystem;
  final Uri uri;
  final String method;
  final Map<String, String> headers;
  final Uint8List body;
  final String? sessionId;
  final String? kidHex;
  final DateTime timestamp;
  final int attempt;

  const DrmLicenseSigningContext({
    required this.keySystem,
    required this.uri,
    required this.method,
    required this.headers,
    required this.body,
    this.sessionId,
    this.kidHex,
    required this.timestamp,
    this.attempt = 1,
  });

  String get bodyText => utf8.decode(body, allowMalformed: true);
}

/// Returns additional/signed headers to merge into the outgoing license
/// request. The hook may be synchronous or asynchronous.
typedef DrmLicenseRequestSigner = FutureOr<Map<String, String>> Function(
    DrmLicenseSigningContext context);

/// Cooperative cancellation token for one or more license operations.
class DrmLicenseCancellationToken {
  final Completer<void> _completer = Completer<void>();
  final String cancelCode;
  final String cancelMessage;

  DrmLicenseCancellationToken({
    this.cancelCode = 'license.cancelled',
    this.cancelMessage = 'License request was cancelled',
  });

  bool get isCancelled => _completer.isCompleted;
  Future<void> get whenCancelled => _completer.future;

  void cancel() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

// ---------------------------------------------------------------------------
// License grant model
// ---------------------------------------------------------------------------

/// Result of a successful license acquisition or cache load.
class DrmLicenseGrant {
  final String keySystem;
  final String sessionId;
  final String? keySetId;
  final String? assetId;
  final List<DrmKey> keys;
  final Uint8List? licenseBytes;
  final StoredLicensePolicy? policy;
  final DateTime? issuedAt;
  final DateTime? expiresAt;
  final String? serverUrl;
  final bool fromCache;
  final bool offlineFallback;
  final bool renewalDeferred;
  final bool renewed;
  final bool keyRotated;
  final List<DrmKey> replacedKeys;
  final String? storedLicenseId;
  final List<EmeHostMessage> messages;
  final Map<String, dynamic> metadata;

  const DrmLicenseGrant({
    required this.keySystem,
    required this.sessionId,
    this.keySetId,
    this.assetId,
    required this.keys,
    this.licenseBytes,
    this.policy,
    this.issuedAt,
    this.expiresAt,
    this.serverUrl,
    this.fromCache = false,
    this.offlineFallback = false,
    this.renewalDeferred = false,
    this.renewed = false,
    this.keyRotated = false,
    this.replacedKeys = const <DrmKey>[],
    this.storedLicenseId,
    this.messages = const <EmeHostMessage>[],
    this.metadata = const <String, dynamic>{},
  });

  bool get hasKeys => keys.isNotEmpty;
  String? get licenseHex =>
      licenseBytes == null ? null : _bytesToHexLocal(licenseBytes!);
  String? get keyHex => keys.isEmpty ? null : keys.first.key;
  String? get kidHex => keys.isEmpty ? null : keys.first.kid;
  int? get keyVersion {
    final v = metadata['keyVersion'] ?? metadata['key_version'];
    if (v is num) return v.toInt();
    return int.tryParse('${v ?? ''}');
  }

  bool get needsRenewal {
    if (renewalDeferred) return true;
    final p = policy;
    if (p == null) return false;
    final at = expiresAt;
    if (at != null && _nowUtc().isBefore(at)) {
      if (p.renewalDelay == null) return false;
      final renewal = (issuedAt ?? at).add(p.renewalDelay!);
      return !_nowUtc().isBefore(renewal);
    }
    if (at != null && !_nowUtc().isBefore(at)) return true;
    if (p.renewalDelay != null && issuedAt != null) {
      return !_nowUtc().isBefore(issuedAt!.add(p.renewalDelay!));
    }
    return false;
  }

  bool get isExpired {
    final at = expiresAt;
    if (at == null) return false;
    return !_nowUtc().isBefore(at);
  }

  static DateTime _nowUtc() => DateTime.now().toUtc();

  List<MediaDrmKey> get mediaKeys => _mediaKeys(fallbackKid: null);

  List<MediaDrmKey> _mediaKeys({String? fallbackKid}) {
    final out = <MediaDrmKey>[];
    final seen = <String>{};
    final fallback = _normalizeDrmKid(fallbackKid);
    for (final key in keys) {
      final kid = _normalizeDrmKid(key.kid) ?? fallback;
      final contentKey = normalizeContentKeyHex(key.key);
      if (kid == null || contentKey == null || contentKey.length != 32) {
        continue;
      }
      if (!seen.add(kid)) continue;
      try {
        out.add(MediaDrmKey.parse(kid, contentKey));
      } catch (_) {
        // Skip malformed/non-AES-128 keys; grant.keys still exposes raw keys.
      }
    }
    return List<MediaDrmKey>.unmodifiable(out);
  }

  Map<String, String> get keyStatuses => <String, String>{
        for (final key in mediaKeys) key.kidHex: 'usable',
      };

  /// Converts this grant to the EME bridge/CDM response model.
  EmeLicenseResponse toEmeResponse({String? fallbackKid}) {
    final media = _mediaKeys(fallbackKid: fallbackKid);
    final statuses = <String, String>{
      for (final key in media) key.kidHex: 'usable',
    };
    return EmeLicenseResponse(
      licenseHex: licenseHex,
      licenseBytes: licenseBytes == null
          ? null
          : Uint8List.fromList(licenseBytes!),
      keys: media,
      messages: messages,
      status: media.isNotEmpty || licensesResponseHasBytes
          ? 'usable'
          : 'license-acquired',
      keyStatuses: statuses,
      serverUrl: serverUrl,
      licensePolicy: policy,
      keySetId: keySetId,
      persistentSessionId: keySetId ??
          (sessionId.trim().isNotEmpty ? sessionId.trim() : null),
    );
  }

  bool get licensesResponseHasBytes =>
      licenseBytes != null && licenseBytes!.isNotEmpty;

  @override
  String toString() => 'DrmLicenseGrant($keySystem session=$sessionId '
      'keys=${keys.length} fromCache=$fromCache '
      'offlineFallback=$offlineFallback renewed=$renewed)';
}

// ---------------------------------------------------------------------------
// Internal fresh license result / helpers
// ---------------------------------------------------------------------------

class _FreshLicense {
  final List<DrmKey> keys;
  final Uint8List? opaqueLicense;
  final StoredLicensePolicy policy;
  final String? keySetId;
  final String? assetId;
  final String? serverUrl;
  final Map<String, dynamic> metadata;

  const _FreshLicense({
    required this.keys,
    required this.opaqueLicense,
    required this.policy,
    this.keySetId,
    this.assetId,
    this.serverUrl,
    this.metadata = const <String, dynamic>{},
  });

  _FreshLicense copyWith({StoredLicensePolicy? policy}) => _FreshLicense(
        keys: keys,
        opaqueLicense: opaqueLicense,
        policy: policy ?? this.policy,
        keySetId: keySetId,
        assetId: assetId,
        serverUrl: serverUrl,
        metadata: metadata,
      );
}

const String _hexChars = '0123456789abcdef';

String _bytesToHexLocal(List<int> bytes) {
  final buf = StringBuffer();
  for (final b in bytes) {
    final v = b & 0xff;
    buf.write(_hexChars[v >> 4]);
    buf.write(_hexChars[v & 0x0f]);
  }
  return buf.toString();
}

Uint8List _hexToBytesLocal(String hex) {
  var clean = hex.trim();
  if (clean.startsWith('0x') || clean.startsWith('0X')) clean = clean.substring(2);
  if (clean.length.isOdd) clean = '0$clean';
  if (clean.isEmpty || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(clean)) {
    return Uint8List(0);
  }
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uri? _coerceUri(Object? raw) {
  if (raw == null) return null;
  if (raw is Uri) return raw;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  return Uri.tryParse(text);
}

String? _normalizeDrmKid(Object? raw) {
  if (raw == null) return null;
  if (raw is Uint8List) {
    return raw.length == 16 ? _bytesToHexLocal(raw) : null;
  }
  if (raw is List<int>) {
    return raw.length == 16 ? _bytesToHexLocal(raw) : null;
  }
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  final hex = tryHexToBytes(text);
  if (hex != null && hex.length == 16) return _bytesToHexLocal(hex);
  final b64 = decodeBase64Lenient(text);
  if (b64 != null && b64.length == 16) return _bytesToHexLocal(b64);
  return null;
}

String? _normalizeDrmContentKey(Object? raw) {
  if (raw == null) return null;
  if (raw is Uint8List) {
    return raw.length == 16 || raw.length == 24 || raw.length == 32
        ? _bytesToHexLocal(raw)
        : null;
  }
  if (raw is List<int>) {
    return raw.length == 16 || raw.length == 24 || raw.length == 32
        ? _bytesToHexLocal(raw)
        : null;
  }
  return normalizeContentKeyHex(raw.toString());
}

DateTime? _parseDateLenient(Object? value) {
  if (value == null) return null;
  if (value is DateTime) return value.toUtc();
  if (value is num) {
    final n = value.toInt();
    if (n.abs() < 100000000000) {
      return DateTime.fromMillisecondsSinceEpoch(n * 1000, isUtc: true);
    }
    return DateTime.fromMillisecondsSinceEpoch(n, isUtc: true);
  }
  final text = value.toString().trim();
  if (text.isEmpty) return null;
  final asInt = int.tryParse(text);
  if (asInt != null) return _parseDateLenient(asInt);
  return DateTime.tryParse(text)?.toUtc();
}

bool _isPersistentEmeSession(String sessionType) {
  final t = sessionType.trim().toLowerCase();
  return t == 'persistent-license' ||
      t == 'persistent' ||
      t == 'persistent_license' ||
      t == 'offline';
}

bool _sameKeyList(List<DrmKey> a, List<DrmKey> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if ((a[i].kid.toLowerCase() != b[i].kid.toLowerCase()) ||
        (a[i].key.toLowerCase() != b[i].key.toLowerCase())) {
      return false;
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

class DrmLicenseService implements EmeLicenseTransport, EmeLicenseServiceLike {
  final PersistentLicenseStore? store;
  final LicenseHttpTransport _httpTransport;
  final Duration timeout;
  final int maxAttempts;
  final Duration retryBaseDelay;
  final DateTime Function() _clock;
  final String? authToken;
  final String authScheme;
  final FutureOr<String?> Function()? tokenProvider;
  final Map<String, String> defaultHeaders;
  final DrmLicenseRequestSigner? signer;
  final FairPlayCertificateProvider? fairPlayCertificateProvider;
  final FairPlaySpcProvider? fairPlaySpcProvider;
  final Uint8List? fairPlayCertificateBytes;
  final FairPlayLicenseTransport Function(
      Uri endpoint, Map<String, String> headers)? fairPlayTransportFactory;
  final bool offlineFallback;
  final DrmLicenseAuditCallback? onAudit;
  final EmeLicenseBodyBuilder? emeBodyBuilder;

  Uri? licenseUrl;
  final Map<String, Uri> _licenseUrls = <String, Uri>{};

  final StreamController<DrmLicenseAuditEvent> _events =
      StreamController<DrmLicenseAuditEvent>.broadcast(sync: true);
  final List<DrmLicenseAuditEvent> _auditLog = <DrmLicenseAuditEvent>[];

  DrmLicenseCancellationToken _cancelToken = DrmLicenseCancellationToken();
  bool _disposed = false;

  DrmLicenseService({
    this.store,
    Object? licenseUrl,
    String? serverUrl,
    Map<String, String>? licenseUrls,
    LicenseHttpTransport? httpTransport,
    this.timeout = const Duration(seconds: 20),
    this.maxAttempts = 3,
    this.retryBaseDelay = const Duration(milliseconds: 50),
    DateTime Function()? clock,
    this.authToken,
    this.authScheme = 'Bearer',
    this.tokenProvider,
    Map<String, String> defaultHeaders = const <String, String>{},
    this.signer,
    this.fairPlayCertificateProvider,
    this.fairPlaySpcProvider,
    this.fairPlayCertificateBytes,
    this.fairPlayTransportFactory,
    this.offlineFallback = true,
    this.onAudit,
    this.emeBodyBuilder,
  })  : _httpTransport = httpTransport ?? const IoSocketLicenseHttpTransport(),
        _clock = clock ?? DateTime.now,
        defaultHeaders = Map<String, String>.unmodifiable(defaultHeaders),
        licenseUrl = _coerceUri(licenseUrl) ??
            _coerceUri(serverUrl) {
    if (licenseUrls != null) {
      licenseUrls.forEach((keySystem, url) {
        final uri = Uri.tryParse(url.trim());
        if (uri != null) {
          _licenseUrls[normalizeStoredLicenseKeySystem(keySystem)] = uri;
        }
      });
    }
    if (maxAttempts < 1) {
      throw ArgumentError.value(maxAttempts, 'maxAttempts', 'Must be >= 1');
    }
  }

  DateTime _now() => _clock().toUtc();
  bool get isDisposed => _disposed;
  Stream<DrmLicenseAuditEvent> get events => _events.stream;
  List<DrmLicenseAuditEvent> get auditEvents =>
      List<DrmLicenseAuditEvent>.unmodifiable(_auditLog);
  Map<String, Uri> get licenseUrls => Map<String, Uri>.unmodifiable(_licenseUrls);
  int get attemptCount => maxAttempts;

  /// Registers/overrides the license endpoint for [keySystem].
  void registerServerUrl(String keySystem, String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme) {
      throw ArgumentError.value(url, 'url', 'Invalid license server URL');
    }
    _licenseUrls[normalizeStoredLicenseKeySystem(keySystem)] = uri;
  }

  /// Cancels all in-flight license requests with `license.cancelled` without
  /// permanently disposing the service. New requests use a fresh token.
  void cancelPending() {
    final token = _cancelToken;
    _cancelToken = DrmLicenseCancellationToken();
    token.cancel();
    _emit(DrmLicenseAuditEvent(
      type: DrmLicenseAuditType.cancelled,
      keySystem: '',
      message: 'Pending license operations cancelled',
      timestamp: _now(),
    ));
  }

  /// Cancels in-flight work and prevents further requests.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final token = _cancelToken;
    _cancelToken = DrmLicenseCancellationToken(
      cancelCode: 'license.disposed',
      cancelMessage: 'DrmLicenseService has been disposed',
    );
    token.cancel();
    _emit(DrmLicenseAuditEvent(
      type: DrmLicenseAuditType.disposed,
      keySystem: '',
      message: 'DrmLicenseService disposed',
      timestamp: _now(),
    ));
    try {
      await _events.close();
    } catch (_) {}
  }

  @override
  Future<void> close() => dispose();

  void _ensureReady() {
    if (_disposed) {
      throw DrmLicenseException(
        'license.disposed',
        'DrmLicenseService has been disposed',
      );
    }
  }

  DrmLicenseException _cancelException(DrmLicenseCancellationToken token) {
    return DrmLicenseException(
      token.cancelCode,
      token.cancelMessage,
      retryable: false,
    );
  }

  Future<T> _race<T>(
    Future<T> future,
    DrmLicenseCancellationToken? requestToken,
  ) {
    final tokens = <DrmLicenseCancellationToken>[
      _cancelToken,
      if (requestToken != null) requestToken,
    ];
    for (final token in tokens) {
      if (token.isCancelled) {
        return Future<T>.error(_cancelException(token));
      }
    }
    final cancelFutures = tokens.map<Future<T>>((token) {
      return token.whenCancelled.then<T>((_) {
        throw _cancelException(token);
      });
    });
    return Future.any<T>(<Future<T>>[future, ...cancelFutures]);
  }

  void _checkCancelled(DrmLicenseCancellationToken? requestToken) {
    if (_disposed) _ensureReady();
    if (_cancelToken.isCancelled) throw _cancelException(_cancelToken);
    if (requestToken != null && requestToken.isCancelled) {
      throw _cancelException(requestToken);
    }
  }

  void _emit(DrmLicenseAuditEvent event) {
    if (_events.isClosed) return;
    _auditLog.add(event);
    if (_auditLog.length > 512) _auditLog.removeAt(0);
    try {
      _events.add(event);
    } catch (_) {}
    try {
      onAudit?.call(event);
    } catch (_) {}
  }

  DrmLicenseAuditEvent _event({
    required DrmLicenseAuditType type,
    required String keySystem,
    String? sessionId,
    String? kidHex,
    String? url,
    int? statusCode,
    String? code,
    String? message,
    bool success = true,
    int? attempt,
    Map<String, dynamic> details = const <String, dynamic>{},
  }) =>
      DrmLicenseAuditEvent(
        type: type,
        keySystem: normalizeStoredLicenseKeySystem(keySystem),
        sessionId: sessionId,
        kidHex: kidHex,
        url: url,
        statusCode: statusCode,
        code: code,
        message: message,
        success: success,
        timestamp: _now(),
        attempt: attempt,
        details: details,
      );

  // ---- headers / auth / signing ------------------------------------------

  void _setHeader(Map<String, String> headers, String name, String value) {
    final lower = name.toLowerCase();
    final existing = headers.keys
        .where((k) => k.toLowerCase() == lower)
        .toList(growable: false);
    for (final key in existing) {
      headers.remove(key);
    }
    headers[name] = value;
  }

  void _mergeHeaders(Map<String, String> target, Map<String, String> extra) {
    extra.forEach((k, v) => _setHeader(target, k, v));
  }

  bool _hasHeader(Map<String, String> headers, String name) {
    final lower = name.toLowerCase();
    return headers.keys.any((k) => k.toLowerCase() == lower);
  }

  Future<Map<String, String>> _prepareHeaders({
    required String keySystem,
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List body,
    String? sessionId,
    String? kidHex,
    int attempt = 1,
  }) async {
    final merged = <String, String>{};
    _mergeHeaders(merged, defaultHeaders);
    _mergeHeaders(merged, headers);
    if (!_hasHeader(merged, 'authorization')) {
      String? token = authToken;
      if (tokenProvider != null) {
        try {
          token = await Future<Object?>.sync(() => tokenProvider!()) as String?;
        } catch (e) {
          throw DrmLicenseException(
            'license.authFailed',
            'License token provider failed: $e',
            keySystem: keySystem,
            sessionId: sessionId,
            cause: e,
          );
        }
      }
      if (token != null && token.trim().isNotEmpty) {
        final scheme = authScheme.trim().isEmpty ? 'Bearer' : authScheme.trim();
        _setHeader(merged, 'Authorization', '$scheme ${token.trim()}');
      }
    }
    final hook = signer;
    if (hook != null) {
      try {
        final context = DrmLicenseSigningContext(
          keySystem: normalizeStoredLicenseKeySystem(keySystem),
          uri: uri,
          method: method,
          headers: Map<String, String>.unmodifiable(merged),
          body: Uint8List.fromList(body),
          sessionId: sessionId,
          kidHex: kidHex,
          timestamp: _now(),
          attempt: attempt,
        );
        final extra = await Future<Object?>.sync(() => hook(context));
        if (extra is Map) {
          extra.forEach((k, v) {
            if (k != null && v != null) {
              _setHeader(merged, '$k', '$v');
            }
          });
        }
      } on DrmLicenseException {
        rethrow;
      } catch (e) {
        throw DrmLicenseException(
          'license.signingFailed',
          'License request signer failed: $e',
          keySystem: keySystem,
          sessionId: sessionId,
          cause: e,
        );
      }
    }
    return merged;
  }

  // ---- endpoint resolution ------------------------------------------------

  Uri _validateUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      throw DrmLicenseException(
        'license.invalidUrl',
        'Invalid license server URL: $raw',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw DrmLicenseException(
        'license.invalidUrl',
        'License server URL must be http(s): $raw',
      );
    }
    return uri;
  }

  Uri _resolveEndpoint(
    String keySystem, {
    Uri? overrideUrl,
    String? requestUrl,
  }) {
    if (overrideUrl != null) return _validateUrl(overrideUrl.toString());
    final raw = requestUrl?.trim() ?? '';
    if (raw.isNotEmpty) return _validateUrl(raw);
    final ks = normalizeStoredLicenseKeySystem(keySystem);
    final mapped = _licenseUrls[ks];
    if (mapped != null) return _validateUrl(mapped.toString());
    final fallback = licenseUrl;
    if (fallback != null) return _validateUrl(fallback.toString());
    throw DrmLicenseException(
      'license.missingUrl',
      'No license server URL configured for $ks',
      keySystem: ks,
    );
  }

  // ---- error mapping / retry ----------------------------------------------

  bool _isRetryableError(Object error) {
    if (error is DrmLicenseException) return error.retryable;
    if (error is LicenseProtocolException) {
      if (error.retryable) return true;
      final lower = error.code.toLowerCase();
      if (lower.contains('timeout') ||
          lower.contains('network') ||
          lower.contains('ratelimited') ||
          lower.contains('throttled') ||
          lower.contains('servererror') ||
          lower.contains('serverinternal') ||
          lower.contains('transport')) {
        return true;
      }
      return false;
    }
    if (error is TimeoutException) return true;
    if (error is SocketException) return true;
    if (error is HttpException) return true;
    return false;
  }

  bool _isOfflineishError(Object raw, DrmLicenseException mapped) {
    if (mapped.code == 'license.network' ||
        mapped.code == 'license.timeout' ||
        mapped.code == 'license.serverError' ||
        mapped.code == 'license.rateLimited') {
      return true;
    }
    return raw is SocketException ||
        raw is TimeoutException ||
        raw is HttpException ||
        raw is HandshakeException ||
        (raw is LicenseProtocolException &&
            (raw.code.contains('network') ||
                raw.code.contains('timeout') ||
                raw.code.contains('serverError') ||
                raw.code.contains('rateLimited')));
  }

  DrmLicenseException _mapError(
    Object error, {
    String? keySystem,
    String? sessionId,
    String? protocolCode,
    int? httpStatus,
  }) {
    if (error is DrmLicenseException) {
      return error.withContext(keySystem: keySystem, sessionId: sessionId);
    }
    if (error is LicenseProtocolException) {
      final rawCode = error.code;
      final lower = rawCode.toLowerCase();
      String code;
      var revoked = false;
      var retryable = error.retryable;
      if (lower.contains('revok')) {
        code = 'license.revoked';
        revoked = true;
        retryable = false;
      } else if (lower.contains('unauthorized') ||
          lower.contains('forbidden') ||
          lower.contains('auth')) {
        code = 'license.unauthorized';
        retryable = false;
      } else if (lower.contains('sealedcdm') ||
          lower.contains('cdmrequired')) {
        code = 'license.sealedCdmRequired';
        retryable = false;
      } else if (lower.contains('timeout')) {
        code = 'license.timeout';
        retryable = true;
      } else if (lower.contains('network') ||
          lower.contains('transport') ||
          lower.contains('tls') ||
          lower.contains('socket')) {
        code = 'license.network';
        retryable = true;
      } else if (lower.contains('ratelimit') ||
          lower.contains('throttl')) {
        code = 'license.rateLimited';
        retryable = true;
      } else if (lower.contains('server') ||
          lower.contains('internal') ||
          lower.contains('serviceunavailable')) {
        code = 'license.serverError';
        retryable = error.retryable ||
            lower.contains('servererror') ||
            lower.contains('serverinternal');
      } else if (lower.contains('notfound') ||
          lower.contains('assetnotfound') ||
          lower.contains('keynotfound')) {
        code = 'license.notFound';
      } else if (lower.contains('expired')) {
        code = 'license.expired';
      } else if (lower.contains('invalidrequest') ||
          lower.contains('invalidargument') ||
          lower.contains('invalidxml') ||
          lower.contains('invalidchallenge')) {
        code = 'license.invalidRequest';
      } else if (lower.contains('no')) {
        code = 'license.invalidRequest';
      } else {
        code = 'license.protocolError';
      }
      return DrmLicenseException(
        code,
        error.message,
        keySystem: keySystem,
        sessionId: sessionId,
        protocolCode: error.code,
        httpStatus: error.httpStatus ?? httpStatus,
        retryable: retryable,
        revoked: revoked,
        cause: error,
      );
    }
    if (error is TimeoutException) {
      return DrmLicenseException(
        'license.timeout',
        'License request timed out: $error',
        keySystem: keySystem,
        sessionId: sessionId,
        retryable: true,
        cause: error,
      );
    }
    if (error is SocketException || error is HttpException) {
      return DrmLicenseException(
        'license.network',
        'License network request failed: $error',
        keySystem: keySystem,
        sessionId: sessionId,
        retryable: true,
        cause: error,
      );
    }
    if (error is HandshakeException) {
      return DrmLicenseException(
        'license.network',
        'License TLS handshake failed: $error',
        keySystem: keySystem,
        sessionId: sessionId,
        retryable: false,
        cause: error,
      );
    }
    if (error is FormatException) {
      return DrmLicenseException(
        'license.invalidResponse',
        'Malformed license response: $error',
        keySystem: keySystem,
        sessionId: sessionId,
        protocolCode: protocolCode,
        httpStatus: httpStatus,
        cause: error,
      );
    }
    return DrmLicenseException(
      'license.error',
      'License operation failed: $error',
      keySystem: keySystem,
      sessionId: sessionId,
      protocolCode: protocolCode,
      httpStatus: httpStatus,
      cause: error,
    );
  }

  Future<T> _retryOperation<T>({
    required String keySystem,
    String? sessionId,
    String? kidHex,
    required Future<T> Function(int attempt) operation,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
    String? url,
  }) async {
    final attempts = maxAttemptsOverride ?? maxAttempts;
    final total = attempts < 1 ? 1 : attempts;
    Object? lastError;
    for (var attempt = 1; attempt <= total; attempt++) {
      _checkCancelled(cancelToken);
      try {
        final result = await _race(operation(attempt), cancelToken);
        _ensureReady();
        _checkCancelled(cancelToken);
        return result;
      } catch (e) {
        if (e is DrmLicenseException &&
            (e.code == 'license.cancelled' || e.code == 'license.disposed')) {
          rethrow;
        }
        lastError = e;
        final retryable = _isRetryableError(e);
        if (!retryable || attempt >= total) rethrow;
        final millis = retryBaseDelay.inMilliseconds *
            (1 << (attempt - 1).clamp(0, 6));
        final delay = Duration(milliseconds: millis > 10000 ? 10000 : millis);
        _emit(_event(
          type: DrmLicenseAuditType.retry,
          keySystem: keySystem,
          sessionId: sessionId,
          kidHex: kidHex,
          url: url,
          code: e is LicenseProtocolException
              ? e.code
              : e is DrmLicenseException
                  ? e.code
                  : null,
          message: 'Retrying license request after error: $e',
          success: false,
          attempt: attempt,
          details: <String, dynamic>{
            'nextAttempt': attempt + 1,
            'delayMs': delay.inMilliseconds,
          },
        ));
        await _race(Future<void>.delayed(delay), cancelToken);
      }
    }
    throw lastError ?? StateError('License retry operation failed');
  }

  // ---- HTTP send helpers --------------------------------------------------

  Future<LicenseHttpResponse> _sendHttpOnce({
    required String keySystem,
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List body,
    String? sessionId,
    String? kidHex,
    int attempt = 1,
    DrmLicenseCancellationToken? cancelToken,
    Duration? timeoutOverride,
  }) async {
    _ensureReady();
    _checkCancelled(cancelToken);
    final effectiveTimeout = timeoutOverride ?? timeout;
    final prepared = await _race(
      _prepareHeaders(
        keySystem: keySystem,
        uri: uri,
        method: method,
        headers: headers,
        body: body,
        sessionId: sessionId,
        kidHex: kidHex,
        attempt: attempt,
      ),
      cancelToken,
    );
    _ensureReady();
    final request = LicenseHttpRequest(
      uri: uri,
      method: method,
      headers: Map<String, String>.unmodifiable(prepared),
      body: Uint8List.fromList(body),
      timeout: effectiveTimeout,
    );
    _emit(_event(
      type: DrmLicenseAuditType.request,
      keySystem: keySystem,
      sessionId: sessionId,
      kidHex: kidHex,
      url: uri.toString(),
      attempt: attempt,
      details: <String, dynamic>{
        'method': method,
        'bodyBytes': body.length,
        'headerNames': prepared.keys.toList(growable: false),
        'signed': signer != null,
      },
    ));
    try {
      final response = await _race(
        _httpTransport.send(request).timeout(effectiveTimeout),
        cancelToken,
      );
      _ensureReady();
      _emit(_event(
        type: DrmLicenseAuditType.response,
        keySystem: keySystem,
        sessionId: sessionId,
        kidHex: kidHex,
        url: uri.toString(),
        statusCode: response.statusCode,
        success: response.isSuccess,
        code: response.isSuccess ? null : 'http_${response.statusCode}',
        attempt: attempt,
        details: <String, dynamic>{
          'responseBytes': response.body.length,
          'contentType': response.header('content-type'),
        },
      ));
      return response;
    } catch (e) {
      if (e is DrmLicenseException &&
          (e.code == 'license.cancelled' || e.code == 'license.disposed')) {
        rethrow;
      }
      throw _mapError(e, keySystem: keySystem, sessionId: sessionId);
    }
  }

  // ---- persistent store helpers ------------------------------------------

  bool _storedMatches(
    StoredLicense license, {
    String? sessionId,
    List<String> keyIds = const <String>[],
    String? assetId,
  }) {
    final sid = sessionId?.trim() ?? '';
    if (sid.isNotEmpty) {
      if (license.sessionId == sid ||
          license.id == sid ||
          license.keySetId == sid ||
          license.metadata['nativeSessionId'] == sid ||
          license.metadata['requestedSessionId'] == sid ||
          license.metadata['persistentSessionId'] == sid) {
        return true;
      }
    }
    final asset = assetId?.trim() ?? '';
    if (asset.isNotEmpty) {
      final storedAsset = license.metadata['assetId']?.toString() ?? '';
      if (storedAsset.isNotEmpty && storedAsset == asset) return true;
      if (license.sessionId == asset || license.id == asset) return true;
    }
    if (keyIds.isNotEmpty) {
      for (final raw in keyIds) {
        final kid = _normalizeDrmKid(raw);
        if (kid != null && license.keyIds.contains(kid)) return true;
      }
    }
    return false;
  }

  Future<List<StoredLicense>> _matchingStored(
    String keySystem, {
    String? sessionId,
    List<String> keyIds = const <String>[],
    String? assetId,
    DateTime? now,
  }) async {
    final s = store;
    if (s == null) return const <StoredLicense>[];
    final all = await s.list(
      keySystem: keySystem,
      includeExpired: true,
      includeRevoked: true,
      now: now,
    );
    return all
        .where((l) => _storedMatches(
              l,
              sessionId: sessionId,
              keyIds: keyIds,
              assetId: assetId,
            ))
        .toList(growable: false);
  }

  StoredLicense _preferStored(
    List<StoredLicense> records, {
    String? sessionId,
    List<String> keyIds = const <String>[],
    String? assetId,
  }) {
    final sid = sessionId?.trim() ?? '';
    if (sid.isNotEmpty) {
      for (final l in records) {
        if (l.sessionId == sid || l.id == sid || l.keySetId == sid) return l;
      }
    }
    final asset = assetId?.trim() ?? '';
    if (asset.isNotEmpty) {
      for (final l in records) {
        if (l.metadata['assetId']?.toString() == asset) return l;
      }
    }
    for (final raw in keyIds) {
      final kid = _normalizeDrmKid(raw);
      if (kid == null) continue;
      for (final l in records) {
        if (l.keyIds.contains(kid)) return l;
      }
    }
    return records.first;
  }

  StoredLicensePolicy _policyFromMap(
    Map<String, dynamic> source,
    DateTime issuedAt,
  ) {
    final Map<String, dynamic> policyMap;
    final nested = source['policy'];
    if (nested is Map) {
      policyMap = Map<String, dynamic>.from(nested);
    } else {
      policyMap = Map<String, dynamic>.from(source);
    }
    final normalized = <String, dynamic>{...policyMap};
    // Aliases not understood by StoredLicensePolicy.fromJson.
    final exp = _parseDateLenient(
      policyMap['expiresAt'] ??
          policyMap['expires_at'] ??
          policyMap['expiration'] ??
          policyMap['expires'] ??
          policyMap['expirationDate'],
    );
    if (exp != null && normalized['expiresAt'] == null) {
      normalized['expiresAt'] = exp.toIso8601String();
    }
    void durationAlias(String targetSecondsKey, List<String> aliases) {
      if (normalized[targetSecondsKey] != null) return;
      for (final alias in aliases) {
        final raw = policyMap[alias];
        if (raw is num) {
          normalized[targetSecondsKey] = raw;
          return;
        }
        if (raw is String) {
          final parsed = num.tryParse(raw.trim());
          if (parsed != null) {
            normalized[targetSecondsKey] = parsed;
            return;
          }
        }
      }
    }

    durationAlias('licenseDurationSeconds', const <String>[
      'licenseDuration',
      'durationSeconds',
      'ttlSeconds',
      'ttl',
      'license_duration_seconds',
    ]);
    durationAlias('renewalDelaySeconds', const <String>[
      'renewalDelay',
      'renewalSeconds',
      'renewal_delay_seconds',
    ]);
    durationAlias('playbackDurationSeconds', const <String>[
      'playbackDuration',
      'playback_duration_seconds',
    ]);
    durationAlias('rentalDurationSeconds', const <String>[
      'rentalDuration',
      'rental_duration_seconds',
    ]);
    // expiresInSeconds -> absolute expiry.
    if (normalized['expiresAt'] == null) {
      for (final alias in const <String>[
        'expiresInSeconds',
        'expires_in_seconds',
        'ttlSeconds',
        'ttl',
      ]) {
        final raw = policyMap[alias];
        final seconds = raw is num ? raw.toDouble() : double.tryParse('$raw');
        if (seconds != null) {
          normalized['expiresAt'] =
              issuedAt.add(Duration(milliseconds: (seconds * 1000).round()))
                  .toIso8601String();
          break;
        }
      }
    }
    final parsed = StoredLicensePolicy.fromJson(normalized);
    var expiresAt = exp ?? parsed.expiresAt;
    final licenseDuration = parsed.licenseDuration;
    if (expiresAt == null && licenseDuration != null) {
      expiresAt = issuedAt.add(licenseDuration);
    }
    return StoredLicensePolicy(
      expiresAt: expiresAt,
      playbackExpiresAt: parsed.playbackExpiresAt,
      licenseDuration: licenseDuration,
      playbackDuration: parsed.playbackDuration,
      rentalDuration: parsed.rentalDuration,
      renewalDelay: parsed.renewalDelay,
      outputProtection: parsed.outputProtection,
      persistable: parsed.persistable,
      extra: parsed.extra,
    );
  }

  StoredLicensePolicy _mergePolicy(
    StoredLicensePolicy fresh,
    StoredLicensePolicy? override,
  ) {
    if (override == null) return fresh;
    return StoredLicensePolicy(
      expiresAt: override.expiresAt ?? fresh.expiresAt,
      playbackExpiresAt: override.playbackExpiresAt ?? fresh.playbackExpiresAt,
      licenseDuration: override.licenseDuration ?? fresh.licenseDuration,
      playbackDuration: override.playbackDuration ?? fresh.playbackDuration,
      rentalDuration: override.rentalDuration ?? fresh.rentalDuration,
      renewalDelay: override.renewalDelay ?? fresh.renewalDelay,
      outputProtection: override.outputProtection ?? fresh.outputProtection,
      persistable: override.persistable ?? fresh.persistable,
      extra: <String, dynamic>{...fresh.extra, ...override.extra},
    );
  }

  DrmLicenseGrant _grantFromStored(
    StoredLicense license, {
    required String keySystem,
    bool fromCache = false,
    bool offlineFallback = false,
    bool renewalDeferred = false,
    bool renewed = false,
    bool keyRotated = false,
    List<DrmKey> replacedKeys = const <DrmKey>[],
    List<EmeHostMessage> messages = const <EmeHostMessage>[],
  }) {
    final keys = drmKeysFromStoredLicense(license);
    return DrmLicenseGrant(
      keySystem: license.keySystem.isEmpty ? keySystem : license.keySystem,
      sessionId: license.sessionId,
      keySetId: license.keySetId,
      assetId: license.metadata['assetId']?.toString(),
      keys: keys,
      licenseBytes: license.opaqueLicense == null
          ? null
          : Uint8List.fromList(license.opaqueLicense!),
      policy: license.policy,
      issuedAt: license.issuedAt,
      expiresAt: license.expiresAt,
      serverUrl: license.serverUrl.isEmpty ? null : license.serverUrl,
      fromCache: fromCache,
      offlineFallback: offlineFallback,
      renewalDeferred: renewalDeferred,
      renewed: renewed,
      keyRotated: keyRotated,
      replacedKeys: List<DrmKey>.unmodifiable(replacedKeys),
      storedLicenseId: license.id,
      messages: List<EmeHostMessage>.unmodifiable(messages),
      metadata: Map<String, dynamic>.from(license.metadata),
    );
  }

  DrmLicenseGrant _grantFromFresh(
    _FreshLicense fresh, {
    required String keySystem,
    required String sessionId,
    required String? assetId,
    bool renewed = false,
    bool keyRotated = false,
    List<DrmKey> replacedKeys = const <DrmKey>[],
    String? storedLicenseId,
  }) {
    return DrmLicenseGrant(
      keySystem: keySystem,
      sessionId: sessionId,
      keySetId: fresh.keySetId,
      assetId: fresh.assetId ?? assetId,
      keys: List<DrmKey>.unmodifiable(fresh.keys),
      licenseBytes: fresh.opaqueLicense == null
          ? null
          : Uint8List.fromList(fresh.opaqueLicense!),
      policy: fresh.policy,
      issuedAt: _now(),
      expiresAt: fresh.policy.expiresAt,
      serverUrl: fresh.serverUrl,
      fromCache: false,
      renewed: renewed,
      keyRotated: keyRotated,
      replacedKeys: List<DrmKey>.unmodifiable(replacedKeys),
      storedLicenseId: storedLicenseId,
      metadata: Map<String, dynamic>.from(fresh.metadata),
    );
  }

  Future<StoredLicense?> _persistFresh({
    required String keySystem,
    required String sessionId,
    required _FreshLicense fresh,
    StoredLicense? refreshTarget,
    String? assetId,
    List<String> keyIds = const <String>[],
  }) async {
    final s = store;
    if (s == null) return null;
    final now = _now();
    final sid = sessionId.trim();
    final firstKid = fresh.keys
        .map((k) => _normalizeDrmKid(k.kid))
        .firstWhere((k) => k != null, orElse: () => null);
    final keySetId = fresh.keySetId?.trim() ?? '';
    final resolvedSession = sid.isNotEmpty
        ? sid
        : (keySetId.isNotEmpty
            ? keySetId
            : (firstKid != null && firstKid.isNotEmpty ? firstKid : 'default'));
    final id = '$keySystem::$resolvedSession';
    var existing = refreshTarget;
    if (existing == null) {
      final direct = await s.get(id);
      if (direct != null) {
        existing = direct;
      } else if (sid.isNotEmpty) {
        existing = await s.findBySession(
          keySystem: keySystem,
          sessionId: sid,
          usableOnly: false,
        );
      }
      if (existing == null && keySetId.isNotEmpty) {
        existing = await s.findBySession(
          keySystem: keySystem,
          sessionId: keySetId,
          usableOnly: false,
        );
      }
      if (existing == null && keyIds.isNotEmpty) {
        final matches = await _matchingStored(
          keySystem,
          sessionId: sid.isEmpty ? null : sid,
          keyIds: keyIds,
          assetId: assetId,
        );
        if (matches.isNotEmpty) existing = matches.first;
      }
    }
    final storedKeys = storedKeysFromDrmKeys(fresh.keys);
    final keyIdsList = <String>[];
    for (final k in fresh.keys) {
      final kid = _normalizeDrmKid(k.kid);
      if (kid != null && !keyIdsList.contains(kid)) keyIdsList.add(kid);
    }
    final meta = <String, dynamic>{
      ...fresh.metadata,
      'format': fresh.metadata['format']?.toString() ?? 'license-service',
      if (fresh.assetId != null) 'assetId': fresh.assetId,
      if (keyIdsList.isNotEmpty) 'keyIds': keyIdsList,
      if (fresh.metadata['keyVersion'] != null)
        'keyVersion': fresh.metadata['keyVersion'],
      'service': 'DrmLicenseService',
    };
    if (existing != null) {
      final renewed = await s.renew(
        existing.id,
        keys: storedKeys,
        replaceKeys: false,
        opaqueLicense: fresh.opaqueLicense,
        policy: fresh.policy,
        expiresAt: fresh.policy.expiresAt,
        serverUrl: fresh.serverUrl,
        metadata: meta,
        issuedAt: now,
        now: now,
      );
      if (renewed != null) {
        _emit(_event(
          type: DrmLicenseAuditType.renewed,
          keySystem: keySystem,
          sessionId: sid.isEmpty ? existing.sessionId : sid,
          kidHex: firstKid,
          url: fresh.serverUrl,
          message:
              'Renewed stored license ${renewed.id} (renewal #${renewed.renewalCount})',
          details: <String, dynamic>{
            'licenseId': renewed.id,
            'renewalCount': renewed.renewalCount,
            'keyCount': storedKeys.length,
          },
        ));
        return renewed;
      }
    }
    final saved = await s.save(StoredLicense(
      id: id,
      keySystem: keySystem,
      sessionId: resolvedSession,
      keySetId: keySetId.isNotEmpty ? keySetId : null,
      serverUrl: (fresh.serverUrl ?? '').trim(),
      origin: persistentLicenseOriginFromUrl(fresh.serverUrl),
      licenseType: StoredLicense.licenseTypePersistent,
      keys: storedKeys,
      policy: fresh.policy,
      issuedAt: now,
      opaqueLicense: fresh.opaqueLicense,
      metadata: meta,
    ));
    _emit(_event(
      type: DrmLicenseAuditType.persisted,
      keySystem: keySystem,
      sessionId: resolvedSession,
      kidHex: firstKid,
      url: fresh.serverUrl,
      message: 'Persisted license ${saved.id}',
      details: <String, dynamic>{
        'licenseId': saved.id,
        'keyCount': storedKeys.length,
      },
    ));
    return saved;
  }

  Future<void> _removeStoredIds(Iterable<StoredLicense> records) async {
    final s = store;
    if (s == null) return;
    for (final record in records) {
      try {
        final removed = await s.remove(record.id);
        if (removed) {
          _emit(_event(
            type: DrmLicenseAuditType.removed,
            keySystem: record.keySystem,
            sessionId: record.sessionId,
            url: record.serverUrl,
            message: 'Removed stored license ${record.id}',
          ));
        }
      } catch (_) {}
    }
  }

  Future<void> _removeMatchingStored({
    required String keySystem,
    String? sessionId,
    List<String> keyIds = const <String>[],
    String? assetId,
  }) async {
    if (store == null) return;
    final records = await _matchingStored(
      keySystem,
      sessionId: sessionId,
      keyIds: keyIds,
      assetId: assetId,
    );
    await _removeStoredIds(records);
  }

  // ---- unified cached acquire flow ---------------------------------------

  Future<DrmLicenseGrant> _acquireWithCache({
    required String keySystem,
    required String sessionId,
    List<String> keyIds = const <String>[],
    String? assetId,
    required Future<_FreshLicense> Function(int attempt) fetch,
    bool allowCache = true,
    bool forceRefresh = false,
    bool persistent = true,
    StoredLicensePolicy? policyOverride,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
  }) async {
    _ensureReady();
    _checkCancelled(cancelToken);
    final ks = normalizeStoredLicenseKeySystem(keySystem);
    final now = _now();
    StoredLicense? cached;
    StoredLicense? refreshTarget;

    if (store != null && allowCache) {
      final records = await _matchingStored(
        ks,
        sessionId: sessionId,
        keyIds: keyIds,
        assetId: assetId,
        now: now,
      );
      final revokedRecords = records.where((r) => r.isRevoked).toList();
      if (revokedRecords.isNotEmpty) {
        await _removeStoredIds(revokedRecords);
        _emit(_event(
          type: DrmLicenseAuditType.cacheRevoked,
          keySystem: ks,
          sessionId: sessionId,
          kidHex: keyIds.isEmpty ? null : keyIds.first,
          message: 'Removed revoked stored license(s) for $sessionId',
          details: <String, dynamic>{
            'count': revokedRecords.length,
            'licenseIds': revokedRecords.map((r) => r.id).toList(),
          },
        ));
      }
      final live = records.where((r) => !r.isRevoked).toList();
      final usable = live.where((r) => r.isUsable(now)).toList();
      final expired = live
          .where((r) => r.isExpired(now) && r.status != storedLicenseStatusReleased)
          .toList();
      if (usable.isNotEmpty) {
        cached = _preferStored(usable,
            sessionId: sessionId, keyIds: keyIds, assetId: assetId);
        final usableCached = cached;
        if (!forceRefresh && !usableCached.needsRenewal(now)) {
          final s = store!;
          StoredLicense used = usableCached;
          try {
            used = await s.markUsed(used.id, at: now) ?? used;
          } catch (_) {}
          _emit(_event(
            type: DrmLicenseAuditType.cacheHit,
            keySystem: ks,
            sessionId: sessionId,
            kidHex: keyIds.isEmpty ? null : keyIds.first,
            url: used.serverUrl.isEmpty ? null : used.serverUrl,
            message: 'Using cached license ${used.id} (skipping server)',
            details: <String, dynamic>{
              'licenseId': used.id,
              'expiresAt': used.expiresAt?.toIso8601String(),
            },
          ));
          return _grantFromStored(used, keySystem: ks, fromCache: true);
        }
        refreshTarget = usableCached;
        if (usableCached.needsRenewal(now)) {
          _emit(_event(
            type: DrmLicenseAuditType.cacheHit,
            keySystem: ks,
            sessionId: sessionId,
            kidHex: keyIds.isEmpty ? null : keyIds.first,
            message: 'Cached license ${usableCached.id} is due for renewal',
            details: <String, dynamic>{
              'licenseId': usableCached.id,
              'needsRenewal': true,
            },
          ));
        }
      } else if (expired.isNotEmpty) {
        final expiredRecord = _preferStored(expired,
            sessionId: sessionId, keyIds: keyIds, assetId: assetId);
        refreshTarget = expiredRecord;
        try {
          final updated = await store!.updateStatus(
            expiredRecord.id,
            storedLicenseStatusExpired,
            persistNow: true,
          );
          if (updated != null) refreshTarget = updated;
        } catch (_) {}
        _emit(_event(
          type: DrmLicenseAuditType.cacheExpired,
          keySystem: ks,
          sessionId: sessionId,
          message: 'Cached license ${expiredRecord.id} expired; refreshing',
          details: <String, dynamic>{'licenseId': expiredRecord.id},
        ));
      }
    }

    try {
      _checkCancelled(cancelToken);
      final fresh = await _retryOperation<_FreshLicense>(
        keySystem: ks,
        sessionId: sessionId,
        kidHex: keyIds.isEmpty ? null : keyIds.first,
        cancelToken: cancelToken,
        maxAttemptsOverride: maxAttemptsOverride,
        operation: (attempt) => fetch(attempt),
      );
      _ensureReady();
      final effectivePolicy = _mergePolicy(fresh.policy, policyOverride);
      final freshWithPolicy = fresh.copyWith(policy: effectivePolicy);
      final previousRecord = refreshTarget ?? cached;
      final previousKeys = previousRecord == null
          ? const <DrmKey>[]
          : drmKeysFromStoredLicense(previousRecord);
      final keyRotated = previousKeys.isNotEmpty &&
          !_sameKeyList(previousKeys, freshWithPolicy.keys);
      final replaced = <DrmKey>[];
      if (keyRotated) {
        for (final oldKey in previousKeys) {
          final match = freshWithPolicy.keys.where((k) =>
              k.kid.toLowerCase() == oldKey.kid.toLowerCase());
          if (match.isEmpty ||
              match.first.key.toLowerCase() != oldKey.key.toLowerCase()) {
            replaced.add(oldKey);
          }
        }
      }
      StoredLicense? stored;
      if (store != null && persistent) {
        stored = await _persistFresh(
          keySystem: ks,
          sessionId: sessionId,
          fresh: freshWithPolicy,
          refreshTarget: refreshTarget,
          assetId: assetId,
          keyIds: keyIds,
        );
      }
      if (keyRotated) {
        _emit(_event(
          type: DrmLicenseAuditType.rotated,
          keySystem: ks,
          sessionId: sessionId,
          kidHex: freshWithPolicy.keys.isEmpty
              ? null
              : _normalizeDrmKid(freshWithPolicy.keys.first.kid),
          url: freshWithPolicy.serverUrl,
          message: 'License key material rotated/updated',
          details: <String, dynamic>{
            'newKeys': freshWithPolicy.keys.length,
            'replacedKeys': replaced.length,
          },
        ));
      }
      final grant = stored != null
          ? _grantFromStored(
              stored,
              keySystem: ks,
              fromCache: false,
              renewed: refreshTarget != null,
              keyRotated: keyRotated,
              replacedKeys: replaced,
            )
          : _grantFromFresh(
              freshWithPolicy,
              keySystem: ks,
              sessionId: sessionId,
              assetId: assetId,
              renewed: refreshTarget != null,
              keyRotated: keyRotated,
              replacedKeys: replaced,
            );
      _emit(_event(
        type: DrmLicenseAuditType.grant,
        keySystem: ks,
        sessionId: sessionId,
        kidHex: freshWithPolicy.keys.isEmpty
            ? null
            : _normalizeDrmKid(freshWithPolicy.keys.first.kid),
        url: freshWithPolicy.serverUrl,
        message: 'License granted with ${freshWithPolicy.keys.length} key(s)',
        details: <String, dynamic>{
          'renewed': grant.renewed,
          'keyRotated': grant.keyRotated,
          'expiresAt': grant.expiresAt?.toIso8601String(),
        },
      ));
      return grant;
    } catch (e) {
      final mapped = _mapError(
        e,
        keySystem: ks,
        sessionId: sessionId,
      );
      if (mapped.code == 'license.cancelled' ||
          mapped.code == 'license.disposed') {
        _emit(_event(
          type: DrmLicenseAuditType.cancelled,
          keySystem: ks,
          sessionId: sessionId,
          code: mapped.code,
          message: mapped.message,
          success: false,
        ));
        rethrow;
      }
      if (mapped.revoked) {
        await _removeMatchingStored(
          keySystem: ks,
          sessionId: sessionId,
          keyIds: keyIds,
          assetId: assetId,
        );
        _emit(_event(
          type: DrmLicenseAuditType.revoked,
          keySystem: ks,
          sessionId: sessionId,
          kidHex: keyIds.isEmpty ? null : keyIds.first,
          code: mapped.code,
          message: mapped.message,
          success: false,
        ));
        throw mapped;
      }
      final usableCached = cached != null && cached.isUsable(now)
          ? cached
          : (refreshTarget != null && refreshTarget.isUsable(now)
              ? refreshTarget
              : null);
      if (offlineFallback &&
          usableCached != null &&
          _isOfflineishError(e, mapped)) {
        final s = store!;
        StoredLicense used = usableCached;
        try {
          used = await s.markUsed(used.id, at: now) ?? used;
        } catch (_) {}
        final due = used.needsRenewal(now);
        _emit(_event(
          type: DrmLicenseAuditType.offlineFallback,
          keySystem: ks,
          sessionId: sessionId,
          kidHex: keyIds.isEmpty ? null : keyIds.first,
          url: used.serverUrl.isEmpty ? null : used.serverUrl,
          code: mapped.code,
          message:
              'License server unavailable (${mapped.code}); using usable cached '
              'license ${used.id}${due ? ' (renewal deferred)' : ''}',
          details: <String, dynamic>{
            'licenseId': used.id,
            'renewalDeferred': due,
          },
        ));
        return _grantFromStored(
          used,
          keySystem: ks,
          fromCache: true,
          offlineFallback: true,
          renewalDeferred: due,
        );
      }
      if (offlineFallback &&
          refreshTarget != null &&
          refreshTarget.isExpired(now) &&
          _isOfflineishError(e, mapped)) {
        _emit(_event(
          type: DrmLicenseAuditType.error,
          keySystem: ks,
          sessionId: sessionId,
          code: 'license.expired',
          message:
              'Cached license expired and refresh failed (${mapped.code})',
          success: false,
        ));
        throw DrmLicenseException(
          'license.expired',
          'Cached license expired and refresh failed: ${mapped.message}',
          keySystem: ks,
          sessionId: sessionId,
          protocolCode: mapped.protocolCode,
          httpStatus: mapped.httpStatus,
          retryable: mapped.retryable,
          cause: mapped,
        );
      }
      _emit(_event(
        type: DrmLicenseAuditType.error,
        keySystem: ks,
        sessionId: sessionId,
        kidHex: keyIds.isEmpty ? null : keyIds.first,
        code: mapped.code,
        message: mapped.message,
        success: false,
      ));
      throw mapped;
    }
  }

  // ---- FairPlay -----------------------------------------------------------

  Future<DrmLicenseGrant> acquireFairPlay({
    required FairPlayKeyRequest keyRequest,
    required String sessionId,
    Uri? licenseUrl,
    String? serverUrl,
    Map<String, String>? headers,
    bool persistent = true,
    bool allowCache = true,
    bool forceRefresh = false,
    StoredLicensePolicy? policyOverride,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
  }) async {
    const ks = kFairPlayPersistentKeySystem;
    final keyIds = <String>[
      if (keyRequest.keyId != null && keyRequest.keyId!.isNotEmpty)
        keyRequest.keyId!,
    ];
    final assetId = keyRequest.assetId;
    final requestHeaders = <String, String>{...?headers};

    return _acquireWithCache(
      keySystem: ks,
      sessionId: sessionId,
      keyIds: keyIds,
      assetId: assetId,
      persistent: persistent,
      allowCache: allowCache,
      forceRefresh: forceRefresh,
      policyOverride: policyOverride,
      cancelToken: cancelToken,
      maxAttemptsOverride: maxAttemptsOverride,
      fetch: (attempt) => _fetchFairPlay(
        keyRequest: keyRequest,
        sessionId: sessionId,
        attempt: attempt,
        licenseUrlOverride: licenseUrl,
        serverUrl: serverUrl,
        headers: requestHeaders,
        cancelToken: cancelToken,
      ),
    );
  }

  Future<_FreshLicense> _fetchFairPlay({
    required FairPlayKeyRequest keyRequest,
    required String sessionId,
    required int attempt,
    Uri? licenseUrlOverride,
    String? serverUrl,
    required Map<String, String> headers,
    DrmLicenseCancellationToken? cancelToken,
  }) async {
    const ks = kFairPlayPersistentKeySystem;
    final endpoint = _resolveEndpoint(
      ks,
      overrideUrl: licenseUrlOverride,
      requestUrl: serverUrl,
    );
    final captured = <String, dynamic>{};
    final transport = fairPlayTransportFactory != null
        ? fairPlayTransportFactory!(endpoint, headers)
        : _ServiceFairPlayTransport(
            service: this,
            endpoint: endpoint,
            sessionId: sessionId,
            kidHex: keyRequest.keyId,
            attempt: attempt,
            headers: headers,
            cancelToken: cancelToken,
            onJsonResponse: (map) {
              captured
                ..clear()
                ..addAll(map);
            },
          );
    FairPlayCertificateProvider? certProvider = fairPlayCertificateProvider;
    if (fairPlayCertificateBytes != null && fairPlayCertificateBytes!.isNotEmpty) {
      final bytes = Uint8List.fromList(fairPlayCertificateBytes!);
      certProvider = FairPlayCallbackCertificateProvider((_) async => bytes);
    }
    final exchange = FairPlayKeyExchange(
      keyRequest: keyRequest,
      certificate: keyRequest.certificate,
      certificateProvider: certProvider,
      spcProvider: fairPlaySpcProvider,
      licenseTransport: transport,
      timeout: timeout,
    );
    final keys = await exchange.exchange();
    final now = _now();
    final policy = _policyFromMap(captured, now);
    final keyVersion = captured['key_version'] ?? captured['rotation'];
    return _FreshLicense(
      keys: List<DrmKey>.unmodifiable(keys),
      opaqueLicense: exchange.ckcBytes == null
          ? null
          : Uint8List.fromList(exchange.ckcBytes!),
      policy: policy,
      assetId: keyRequest.assetId,
      serverUrl: endpoint.toString(),
      metadata: <String, dynamic>{
        'format': 'fairplay-ckc',
        if (keyRequest.assetId != null) 'assetId': keyRequest.assetId,
        if (keyRequest.keyId != null) 'keyId': keyRequest.keyId,
        if (keyVersion != null) 'keyVersion': keyVersion,
        if (captured['synthetic'] == true) 'synthetic': true,
        if (captured['type'] != null) 'licenseType': captured['type'],
        if (exchange.spcContainer != null)
          'spcVersion': exchange.spcContainer!.version,
      },
    );
  }

  // ---- PlayReady ----------------------------------------------------------

  Future<DrmLicenseGrant> acquirePlayReady({
    PlayReadyPro? pro,
    Uint8List? proBytes,
    String? wrmHeaderXml,
    String? customData,
    Uint8List? platformChallenge,
    String sessionId = '',
    List<String> keyIds = const <String>[],
    String? kid,
    bool soap12 = false,
    Uri? licenseUrl,
    String? serverUrl,
    Map<String, String>? headers,
    bool persistent = true,
    bool allowCache = true,
    bool forceRefresh = false,
    StoredLicensePolicy? policyOverride,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
  }) async {
    const ks = kPlayReadyPersistentKeySystem;
    final allKids = <String>[];
    void addKid(Object? raw) {
      final normalized = _normalizeDrmKid(raw);
      if (normalized != null && !allKids.contains(normalized)) {
        allKids.add(normalized);
      }
    }

    if (kid != null) addKid(kid);
    for (final k in keyIds) {
      addKid(k);
    }
    if (pro != null) {
      for (final k in pro.keyIds) {
        addKid(k);
      }
    }
    PlayReadyPro? resolvedPro = pro;
    if (resolvedPro == null && proBytes != null && proBytes.isNotEmpty) {
      try {
        resolvedPro = parsePlayReadyPro(proBytes);
        for (final k in resolvedPro.keyIds) {
          addKid(k);
        }
      } catch (_) {}
    }
    String? resolvedWrmHeader = wrmHeaderXml;
    if (resolvedWrmHeader == null && resolvedPro?.headerXml != null) {
      resolvedWrmHeader = resolvedPro!.headerXml;
    }
    if (resolvedWrmHeader != null) {
      try {
        for (final k in parsePlayReadyWrmHeaderXml(resolvedWrmHeader).keyIds) {
          addKid(k);
        }
      } catch (_) {}
    }
    final requestHeaders = <String, String>{...?headers};
    return _acquireWithCache(
      keySystem: ks,
      sessionId: sessionId,
      keyIds: allKids,
      persistent: persistent,
      allowCache: allowCache,
      forceRefresh: forceRefresh,
      policyOverride: policyOverride,
      cancelToken: cancelToken,
      maxAttemptsOverride: maxAttemptsOverride,
      fetch: (attempt) => _fetchPlayReady(
        pro: resolvedPro,
        proBytes: proBytes,
        wrmHeaderXml: resolvedWrmHeader,
        customData: customData,
        platformChallenge: platformChallenge,
        soap12: soap12,
        sessionId: sessionId,
        kidHex: allKids.isEmpty ? null : allKids.first,
        attempt: attempt,
        licenseUrlOverride: licenseUrl,
        serverUrl: serverUrl,
        headers: requestHeaders,
        cancelToken: cancelToken,
      ),
    );
  }

  Future<_FreshLicense> _fetchPlayReady({
    required PlayReadyPro? pro,
    required Uint8List? proBytes,
    required String? wrmHeaderXml,
    required String? customData,
    required Uint8List? platformChallenge,
    required bool soap12,
    required String sessionId,
    required String? kidHex,
    required int attempt,
    Uri? licenseUrlOverride,
    String? serverUrl,
    required Map<String, String> headers,
    DrmLicenseCancellationToken? cancelToken,
  }) async {
    const ks = kPlayReadyPersistentKeySystem;
    final endpoint = _resolveEndpoint(
      ks,
      overrideUrl: licenseUrlOverride,
      requestUrl: serverUrl,
    );
    final transport = _ServiceHttpTransport(
      service: this,
      keySystem: ks,
      sessionId: sessionId,
      kidHex: kidHex,
      attempt: attempt,
      cancelToken: cancelToken,
    );
    final client = PlayReadyLicenseClient(
      licenseUrl: endpoint,
      httpTransport: transport,
      timeout: timeout,
      defaultHeaders: headers,
      soap12: soap12,
    );
    final result = await client.acquireLicense(
      pro: pro,
      proBytes: proBytes,
      wrmHeaderXml: wrmHeaderXml,
      customData: customData,
      platformChallenge: platformChallenge,
      extraHeaders: headers.isEmpty ? null : headers,
      requireKeys: true,
    );
    final now = _now();
    final policy = _policyFromPlayReadyResult(result, now);
    Uint8List? opaque;
    if (result.licenseBlobs.isNotEmpty) {
      opaque = Uint8List.fromList(result.licenseBlobs.first);
    } else if (result.rawResponseXml != null &&
        result.rawResponseXml!.trim().isNotEmpty) {
      opaque = Uint8List.fromList(utf8.encode(result.rawResponseXml!));
    }
    // Keep the request header so renew(previousGrant) can rebuild a SOAP
    int? keyVersion;
    var synthetic = false;
    for (final blob in result.licenseBlobs) {
      try {
        final text = utf8.decode(blob).trim();
        if (!text.startsWith('{')) continue;
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          synthetic = synthetic || decoded['synthetic'] == true;
          keyVersion = (decoded['key_version'] ?? decoded['rotation']) is num
              ? ((decoded['key_version'] ?? decoded['rotation']) as num).toInt()
              : int.tryParse(
                  '${decoded['key_version'] ?? decoded['rotation'] ?? ''}');
          if (keyVersion != null && synthetic) break;
        }
      } catch (_) {}
    }
    return _FreshLicense(
      keys: List<DrmKey>.unmodifiable(result.keys),
      opaqueLicense: opaque,
      policy: policy,
      serverUrl: endpoint.toString(),
      metadata: <String, dynamic>{
        'format': 'playready-soap',
        if (result.transactionId != null)
          'transactionId': result.transactionId,
        if (result.licenseNonce != null) 'licenseNonce': result.licenseNonce,
        if (result.responseId != null) 'responseId': result.responseId,
        if (result.customData != null) 'customData': result.customData,
        if (result.httpStatus != null) 'httpStatus': result.httpStatus,
        if (keyVersion != null) 'keyVersion': keyVersion,
        if (synthetic) 'synthetic': true,
        if (wrmHeaderXml != null && wrmHeaderXml.trim().isNotEmpty)
          'wrmHeaderXml': wrmHeaderXml,
        'sealedCdmDetected': result.sealedCdmDetected,
        'licenseBlobCount': result.licenseBlobs.length,
      },
    );
  }

  StoredLicensePolicy _policyFromPlayReadyResult(
    PlayReadyLicenseResult result,
    DateTime issuedAt,
  ) {
    final combined = <String, dynamic>{};
    for (final blob in result.licenseBlobs) {
      try {
        final text = utf8.decode(blob).trim();
        if (!text.startsWith('{')) continue;
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          combined.addAll(Map<String, dynamic>.from(decoded));
          if (combined['policy'] is Map) break;
        }
      } catch (_) {}
    }
    if (result.expiration != null) {
      combined['expiration'] = result.expiration!.toUtc().toIso8601String();
    }
    if (result.customData != null && combined['customData'] == null) {
      combined['customData'] = result.customData;
    }
    return _policyFromMap(combined, issuedAt);
  }

  // ---- External keys: ClearKey / Widevine / generic -----------------------

  Future<DrmLicenseGrant> acquireClearKey({
    required String sessionId,
    List<String> keyIds = const <String>[],
    String? kid,
    Uint8List? requestData,
    String? requestDataType,
    Map<String, dynamic>? extraBody,
    Uri? licenseUrl,
    String? serverUrl,
    Map<String, String>? headers,
    bool persistent = true,
    bool allowCache = true,
    bool forceRefresh = false,
    StoredLicensePolicy? policyOverride,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
  }) =>
      acquireExternal(
        keySystem: 'org.w3.clearkey',
        sessionId: sessionId,
        keyIds: keyIds,
        kid: kid,
        requestData: requestData,
        requestDataType: requestDataType,
        extraBody: extraBody,
        licenseUrl: licenseUrl,
        serverUrl: serverUrl,
        headers: headers,
        persistent: persistent,
        allowCache: allowCache,
        forceRefresh: forceRefresh,
        policyOverride: policyOverride,
        cancelToken: cancelToken,
        maxAttemptsOverride: maxAttemptsOverride,
      );

  Future<DrmLicenseGrant> acquireWidevine({
    required String sessionId,
    List<String> keyIds = const <String>[],
    String? kid,
    Uint8List? requestData,
    String? requestDataType,
    Map<String, dynamic>? extraBody,
    Uri? licenseUrl,
    String? serverUrl,
    Map<String, String>? headers,
    bool persistent = true,
    bool allowCache = true,
    bool forceRefresh = false,
    StoredLicensePolicy? policyOverride,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
  }) =>
      acquireExternal(
        keySystem: 'com.widevine.alpha',
        sessionId: sessionId,
        keyIds: keyIds,
        kid: kid,
        requestData: requestData,
        requestDataType: requestDataType,
        extraBody: extraBody,
        licenseUrl: licenseUrl,
        serverUrl: serverUrl,
        headers: headers,
        persistent: persistent,
        allowCache: allowCache,
        forceRefresh: forceRefresh,
        policyOverride: policyOverride,
        cancelToken: cancelToken,
        maxAttemptsOverride: maxAttemptsOverride,
      );

  Future<DrmLicenseGrant> acquireExternal({
    required String keySystem,
    required String sessionId,
    List<String> keyIds = const <String>[],
    String? kid,
    Uint8List? requestData,
    String? requestDataType,
    String? sessionType,
    Map<String, dynamic>? extraBody,
    Uint8List? bodyOverride,
    EmeHostRequest? emeRequest,
    Uri? licenseUrl,
    String? serverUrl,
    Map<String, String>? headers,
    bool persistent = true,
    bool allowCache = true,
    bool forceRefresh = false,
    StoredLicensePolicy? policyOverride,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
  }) async {
    final ks = normalizeStoredLicenseKeySystem(keySystem);
    final normalizedKids = <String>[];
    void addKid(Object? raw) {
      final normalized = _normalizeDrmKid(raw);
      if (normalized != null && !normalizedKids.contains(normalized)) {
        normalizedKids.add(normalized);
      }
    }

    if (kid != null) addKid(kid);
    for (final k in keyIds) {
      addKid(k);
    }
    final requestHeaders = <String, String>{...?headers};
    return _acquireWithCache(
      keySystem: ks,
      sessionId: sessionId,
      keyIds: normalizedKids,
      persistent: persistent,
      allowCache: allowCache,
      forceRefresh: forceRefresh,
      policyOverride: policyOverride,
      cancelToken: cancelToken,
      maxAttemptsOverride: maxAttemptsOverride,
      fetch: (attempt) => _fetchExternal(
        keySystem: ks,
        sessionId: sessionId,
        keyIds: normalizedKids,
        requestData: requestData,
        requestDataType: requestDataType,
        sessionType: sessionType,
        extraBody: extraBody,
        bodyOverride: bodyOverride,
        emeRequest: emeRequest,
        attempt: attempt,
        licenseUrlOverride: licenseUrl,
        serverUrl: serverUrl,
        headers: requestHeaders,
        cancelToken: cancelToken,
      ),
    );
  }

  Future<_FreshLicense> _fetchExternal({
    required String keySystem,
    required String sessionId,
    required List<String> keyIds,
    Uint8List? requestData,
    String? requestDataType,
    String? sessionType,
    Map<String, dynamic>? extraBody,
    Uint8List? bodyOverride,
    EmeHostRequest? emeRequest,
    required int attempt,
    Uri? licenseUrlOverride,
    String? serverUrl,
    required Map<String, String> headers,
    DrmLicenseCancellationToken? cancelToken,
  }) async {
    final endpoint = _resolveEndpoint(
      keySystem,
      overrideUrl: licenseUrlOverride,
      requestUrl: serverUrl,
    );
    Uint8List body;
    if (bodyOverride != null) {
      body = Uint8List.fromList(bodyOverride);
    } else if (emeBodyBuilder != null && emeRequest != null) {
      try {
        final built = await Future<List<int>>.sync(() => emeBodyBuilder!(emeRequest));
        body = Uint8List.fromList(built);
      } catch (e) {
        throw DrmLicenseException(
          'license.requestBuildFailed',
          'EME license body builder failed: $e',
          keySystem: keySystem,
          sessionId: sessionId,
          cause: e,
        );
      }
    } else {
      final bodyMap = <String, dynamic>{
        'key_system': keySystem,
        'keySystem': keySystem,
        'session_id': sessionId,
        if (requestDataType != null) 'init_data_type': requestDataType,
        if (sessionType != null) 'session_type': sessionType,
        'kids': keyIds,
        'key_ids': keyIds,
        if (keyIds.isNotEmpty) 'kid': keyIds.first,
        if (requestData != null && requestData.isNotEmpty) ...<String, dynamic>{
          'init_data_hex': _bytesToHexLocal(requestData),
          'init_data': base64Encode(requestData),
        },
        ...?extraBody,
      };
      body = Uint8List.fromList(utf8.encode(jsonEncode(bodyMap)));
    }
    final requestHeaders = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      'Accept': 'application/json, application/octet-stream',
      ...headers,
    };
    final response = await _sendHttpOnce(
      keySystem: keySystem,
      uri: endpoint,
      method: 'POST',
      headers: requestHeaders,
      body: body,
      sessionId: sessionId,
      kidHex: keyIds.isEmpty ? null : keyIds.first,
      attempt: attempt,
      cancelToken: cancelToken,
    );
    if (!response.isSuccess) {
      Map<String, dynamic> errorMap = <String, dynamic>{};
      try {
        if (response.body.isNotEmpty && response.body.first == 0x7b) {
          final decoded = jsonDecode(utf8.decode(response.body));
          if (decoded is Map) {
            errorMap = Map<String, dynamic>.from(decoded);
          }
        }
      } catch (_) {}
      final message =
          (errorMap['error'] ?? errorMap['message'] ?? response.bodyText).toString();
      final rawCode = errorMap['code']?.toString();
      final revoked = errorMap['revoked'] == true ||
          (rawCode?.toLowerCase().contains('revok') ?? false) ||
          (rawCode == 'license.revoked');
      if (revoked) {
        throw DrmLicenseException(
          'license.revoked',
          message.isEmpty ? 'License has been revoked' : message,
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode ?? 'license.revoked',
          httpStatus: response.statusCode,
          revoked: true,
        );
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw DrmLicenseException(
          'license.unauthorized',
          message.isEmpty
              ? 'License server HTTP ${response.statusCode}'
              : message,
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode,
          httpStatus: response.statusCode,
          retryable: false,
        );
      }
      if (response.statusCode == 404) {
        throw DrmLicenseException(
          'license.notFound',
          message.isEmpty ? 'License not found' : message,
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode ?? 'license.keyNotFound',
          httpStatus: response.statusCode,
        );
      }
      if (response.statusCode == 408 || response.statusCode == 504) {
        throw DrmLicenseException(
          'license.timeout',
          message.isEmpty ? 'License server timeout' : message,
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode,
          httpStatus: response.statusCode,
          retryable: true,
        );
      }
      if (response.statusCode == 429) {
        throw DrmLicenseException(
          'license.rateLimited',
          message.isEmpty ? 'License server throttled request' : message,
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode,
          httpStatus: response.statusCode,
          retryable: true,
        );
      }
      if (response.statusCode >= 500) {
        throw DrmLicenseException(
          'license.serverError',
          message.isEmpty
              ? 'License server HTTP ${response.statusCode}'
              : message,
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode,
          httpStatus: response.statusCode,
          retryable: true,
        );
      }
      throw DrmLicenseException(
        'license.httpError',
        message.isEmpty
            ? 'License server HTTP ${response.statusCode}'
            : message,
        keySystem: keySystem,
        sessionId: sessionId,
        protocolCode: rawCode,
        httpStatus: response.statusCode,
      );
    }

    final now = _now();
    final contentType = response.header('content-type')?.toLowerCase() ?? '';
    Map<String, dynamic>? decoded;
    if (response.body.isNotEmpty &&
        (response.body.first == 0x7b ||
            response.body.first == 0x5b ||
            contentType.contains('json'))) {
      try {
        final raw = jsonDecode(utf8.decode(response.body));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (e) {
        throw DrmLicenseException(
          'license.invalidResponse',
          'Malformed JSON license response: $e',
          keySystem: keySystem,
          sessionId: sessionId,
          httpStatus: response.statusCode,
          cause: e,
        );
      }
    }
    if (decoded != null) {
      final err = decoded['error'];
      if (err != null &&
          ((err is String && err.trim().isNotEmpty) || err == true)) {
        final rawCode = decoded['code']?.toString();
        final revoked = decoded['revoked'] == true ||
            (rawCode?.toLowerCase().contains('revok') ?? false);
        throw DrmLicenseException(
          revoked ? 'license.revoked' : 'license.serverError',
          err is String ? err : 'License response returned an error',
          keySystem: keySystem,
          sessionId: sessionId,
          protocolCode: rawCode,
          httpStatus: response.statusCode,
          revoked: revoked,
        );
      }
      return _parseExternalJsonResponse(
        decoded,
        responseBody: response.body,
        keySystem: keySystem,
        requestedKids: keyIds,
        issuedAt: now,
        serverUrl: endpoint.toString(),
      );
    }
    // Non-JSON binary response: keep as opaque license (native CDM path or
    // custom parser) but no extractable external keys unless a parser hook was
    // injected via emeBodyBuilder/transport.
    return _FreshLicense(
      keys: const <DrmKey>[],
      opaqueLicense: Uint8List.fromList(response.body),
      policy: const StoredLicensePolicy(),
      serverUrl: endpoint.toString(),
      metadata: const <String, dynamic>{
        'format': 'opaque-license',
        'synthetic': true,
      },
    );
  }

  _FreshLicense _parseExternalJsonResponse(
    Map<String, dynamic> map, {
    required Uint8List responseBody,
    required String keySystem,
    required List<String> requestedKids,
    required DateTime issuedAt,
    required String serverUrl,
  }) {
    final parsedKeys = <DrmKey>[];
    final seen = <String>{};

    void addKey(DrmKey key) {
      final kid = _normalizeDrmKid(key.kid) ?? key.kid;
      final contentKey = _normalizeDrmContentKey(key.key);
      if (contentKey == null) return;
      final sig = '$kid:${contentKey.toLowerCase()}:${key.type}';
      if (!seen.add(sig)) return;
      parsedKeys.add(DrmKey(
        kid: kid.toLowerCase(),
        key: contentKey,
        type: key.type.trim().isEmpty ? 'CONTENT' : key.type,
      ));
    }

    DrmKey? parseEntry(Map<dynamic, dynamic> entry, {String? fallbackKid}) {
      final e = Map<String, dynamic>.from(entry);
      final rawKid = e['kidHex'] ??
          e['kid_hex'] ??
          e['keyIdHex'] ??
          e['key_id_hex'] ??
          e['kid_b64'] ??
          e['kidB64'] ??
          e['kid'] ??
          e['keyId'] ??
          e['key_id'] ??
          e['KID'] ??
          fallbackKid;
      final rawKey = e['keyHex'] ??
          e['key_hex'] ??
          e['contentKeyHex'] ??
          e['content_key'] ??
          e['key'] ??
          e['contentKey'] ??
          e['k'] ??
          e['KEY'] ??
          e['value'];
      if (rawKey == null) return null;
      final kid = _normalizeDrmKid(rawKid) ?? '';
      final contentKey = _normalizeDrmContentKey(rawKey);
      if (contentKey == null) {
        throw DrmLicenseException(
          'license.invalidResponse',
          'License key entry has invalid key material for KID ${rawKid ?? "?"}',
          keySystem: keySystem,
        );
      }
      return DrmKey(
        kid: kid,
        key: contentKey,
        type: (e['type'] ?? e['keyType'] ?? 'CONTENT').toString().isEmpty
            ? 'CONTENT'
            : (e['type'] ?? e['keyType'] ?? 'CONTENT').toString(),
      );
    }

    void collect(dynamic raw) {
      if (raw == null) return;
      if (raw is Map) {
        final m = Map<String, dynamic>.from(raw);
        final looksSingle = m.keys.any((k) =>
            const <String>{
              'kid',
              'kidHex',
              'kid_hex',
              'kid_b64',
              'keyId',
              'key_id',
              'key',
              'keyHex',
              'key_hex',
              'k',
              'contentKey',
            }.contains(k));
        if (looksSingle) {
          final key = parseEntry(m);
          if (key != null) addKey(key);
          return;
        }
        m.forEach((kid, value) {
          if (value is Map) {
            final key = parseEntry(Map<String, dynamic>.from(value),
                fallbackKid: kid);
            if (key != null) addKey(key);
          } else if (value is String) {
            final key = parseEntry(<String, dynamic>{'kid': kid, 'key': value});
            if (key != null) addKey(key);
          }
        });
        return;
      }
      if (raw is List) {
        for (final item in raw) {
          collect(item);
        }
      }
    }

    for (final field in const <String>[
      'keys',
      'keyMap',
      'key_map',
      'keymap',
      'contentKeys',
      'content_keys',
      'externalKeys',
      'external_keys',
    ]) {
      collect(map[field]);
    }
    if (parsedKeys.isEmpty &&
        (map.containsKey('kid') || map.containsKey('key') || map.containsKey('k'))) {
      final key = parseEntry(map);
      if (key != null) addKey(key);
    }
    // Support nested `license` JSON/map/base64-JSON.
    final nestedLicense = map['license'] ?? map['licenseResponse'];
    if (parsedKeys.isEmpty && nestedLicense != null) {
      if (nestedLicense is Map) {
        final nested = _parseExternalJsonResponse(
          Map<String, dynamic>.from(nestedLicense),
          responseBody: responseBody,
          keySystem: keySystem,
          requestedKids: requestedKids,
          issuedAt: issuedAt,
          serverUrl: serverUrl,
        );
        return nested;
      }
      if (nestedLicense is String) {
        dynamic decodedNested;
        try {
          final trimmed = nestedLicense.trim();
          if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
            decodedNested = jsonDecode(trimmed);
          } else {
            final bytes = decodeBase64Lenient(trimmed);
            if (bytes != null && bytes.isNotEmpty && bytes.first == 0x7b) {
              decodedNested = jsonDecode(utf8.decode(bytes));
            }
          }
        } catch (_) {}
        if (decodedNested is Map) {
          return _parseExternalJsonResponse(
            Map<String, dynamic>.from(decodedNested),
            responseBody: responseBody,
            keySystem: keySystem,
            requestedKids: requestedKids,
            issuedAt: issuedAt,
            serverUrl: serverUrl,
          );
        }
      }
    }

    var keys = parsedKeys;
    final wanted = requestedKids
        .map(_normalizeDrmKid)
        .whereType<String>()
        .toSet();
    if (wanted.isNotEmpty && keys.isNotEmpty) {
      final matching =
          keys.where((k) => wanted.contains(k.kid.toLowerCase())).toList();
      if (matching.isNotEmpty) keys = matching;
    }
    if (keys.isEmpty) {
      final opaqueMaybe = map['licenseHex'] ??
          map['license_hex'] ??
          map['licenseBase64'] ??
          map['license_base64'];
      if (opaqueMaybe == null) {
        throw DrmLicenseException(
          'license.invalidResponse',
          'License JSON response contained no usable keys',
          keySystem: keySystem,
        );
      }
    }
    final policy = _policyFromMap(map, issuedAt);
    final keySetId = (map['keySetId'] ??
            map['key_set_id'] ??
            map['keySetIdHex'] ??
            map['key_set_id_hex'])
        ?.toString()
        .trim();
    final keyVersion = map['key_version'] ?? map['keyVersion'] ?? map['rotation'];
    return _FreshLicense(
      keys: List<DrmKey>.unmodifiable(keys),
      opaqueLicense: Uint8List.fromList(responseBody),
      policy: policy,
      keySetId: keySetId == null || keySetId.isEmpty ? null : keySetId,
      serverUrl: serverUrl,
      metadata: <String, dynamic>{
        'format': map['format']?.toString() ?? 'external-json',
        if (map['synthetic'] == true) 'synthetic': true,
        if (keyVersion != null) 'keyVersion': keyVersion,
        if (map['type'] != null) 'licenseType': map['type'],
        if (map['keyIds'] is List) 'keyIds': map['keyIds'],
      },
    );
  }

  // ---- EME bridge / adapter integration -----------------------------------

  Future<DrmLicenseGrant> acquireForEme(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  }) async {
    _ensureReady();
    final ks = normalizeNativeCdmKeySystem(request.keySystem);
    if (ks.isEmpty) {
      throw DrmLicenseException(
        'license.invalidRequest',
        'EME license request has no key system',
        sessionId: request.sessionId,
      );
    }
    final sessionId = request.sessionId;
    final keyIds = request.keyIds;
    final persistent = _isPersistentEmeSession(request.sessionType);
    final extraHeaders = headers == null
        ? null
        : Map<String, String>.from(headers);
    final bodyBytes = _coerceBodyBytes(body);

    if (ks == kCdmKeySystemFairPlay) {
      final dataBytes =
          request.dataBytes.isNotEmpty ? request.dataBytes : request.initDataBytes;
      FairPlayKeyRequest? keyRequest;
      if (dataBytes.isNotEmpty) {
        final text = utf8.decode(dataBytes, allowMalformed: true).trim();
        if (text.toLowerCase().startsWith('skd://')) {
          try {
            keyRequest = FairPlayKeyRequest.fromSkdUri(text);
          } catch (_) {}
        }
      }
      if (keyRequest == null) {
        final asset = keyIds.isNotEmpty ? keyIds.first : sessionId;
        final kid = keyIds.isNotEmpty ? keyIds.first : null;
        final uri = kid == null
            ? 'skd://${Uri.encodeComponent(asset.isEmpty ? "asset" : asset)}'
            : 'skd://${Uri.encodeComponent(asset)}?kid=$kid';
        keyRequest = FairPlayKeyRequest.fromSkdUri(uri);
      }
      return acquireFairPlay(
        keyRequest: keyRequest,
        sessionId: sessionId,
        serverUrl: url,
        headers: extraHeaders,
        persistent: persistent,
        cancelToken: null,
      );
    }

    if (ks == kCdmKeySystemPlayReady) {
      Uint8List? challenge;
      PlayReadyPro? pro;
      String? wrmHeaderXml;
      final dataBytes = request.dataBytes;
      if (dataBytes.isNotEmpty) {
        String? text;
        try {
          text = decodePlayReadyText(dataBytes);
        } catch (_) {
          text = null;
        }
        if (text != null &&
            (text.contains('PlayReadyKeyMessage') ||
                text.contains('Envelope') ||
                text.contains('Challenge') ||
                text.contains('WRMHEADER'))) {
          challenge = dataBytes;
        }
      }
      if (challenge == null) {
        final initData =
            request.initDataBytes.isNotEmpty ? request.initDataBytes : dataBytes;
        if (initData.isNotEmpty) {
          try {
            final pssh = parsePlayReadyPsshBox(initData);
            pro = pssh.pro;
            if (pro == null && pssh.initData.isNotEmpty) {
              try {
                pro = parsePlayReadyPro(pssh.initData);
              } catch (_) {}
            }
          } catch (_) {
            try {
              pro = parsePlayReadyPro(initData);
            } catch (_) {
              try {
                final text = decodePlayReadyText(initData);
                if (text.contains('WRMHEADER')) wrmHeaderXml = text;
              } catch (_) {}
            }
          }
        }
      }
      if (challenge == null && pro == null && wrmHeaderXml == null) {
        final effectiveKids = <String>[...keyIds];
        if (effectiveKids.isEmpty) {
          throw DrmLicenseException(
            'license.invalidRequest',
            'PlayReady EME request has no challenge, PSSH/PRO or KID list',
            keySystem: ks,
            sessionId: sessionId,
          );
        }
        wrmHeaderXml = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0',
          keyIds: effectiveKids,
          licenseRequested: true,
        );
      }
      return acquirePlayReady(
        pro: pro,
        platformChallenge: challenge,
        wrmHeaderXml: wrmHeaderXml,
        sessionId: sessionId,
        keyIds: keyIds,
        serverUrl: url,
        headers: extraHeaders,
        persistent: persistent,
      );
    }

    // Widevine / ClearKey / custom external-key JSON systems.
    final requestData =
        request.dataBytes.isNotEmpty ? request.dataBytes : request.initDataBytes;
    return acquireExternal(
      keySystem: ks,
      sessionId: sessionId,
      keyIds: keyIds,
      requestData: requestData,
      requestDataType: request.initDataType,
      sessionType: request.sessionType,
      emeRequest: request,
      bodyOverride: bodyBytes,
      serverUrl: url,
      headers: extraHeaders,
      persistent: persistent,
      extraBody: <String, dynamic>{
        if (request.initDataType.isNotEmpty)
          'init_data_type': request.initDataType,
        if (request.sessionType.isNotEmpty) 'session_type': request.sessionType,
        if (request.id != 0) 'request_id': request.id,
      },
    );
  }

  @override
  Future<EmeLicenseResponse> requestEmeLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  }) =>
      requestLicense(request, url: url, headers: headers, body: body);

  @override
  Future<EmeLicenseResponse> requestLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  }) async {
    try {
      final grant = await acquireForEme(
        request,
        url: url,
        headers: headers,
        body: body,
      );
      final fallbackKid = request.keyIds.isEmpty ? null : request.keyIds.first;
      return grant.toEmeResponse(fallbackKid: fallbackKid);
    } on DrmLicenseException catch (e) {
      return EmeLicenseResponse.error(e.toString(), code: e.code);
    } on LicenseProtocolException catch (e) {
      final mapped = _mapError(
        e,
        keySystem: normalizeStoredLicenseKeySystem(request.keySystem),
        sessionId: request.sessionId,
      );
      return EmeLicenseResponse.error(mapped.toString(), code: mapped.code);
    } catch (e) {
      return EmeLicenseResponse.error('License service failed: $e',
          code: 'license.error');
    }
  }

  Uint8List? _coerceBodyBytes(Object? body) {
    if (body == null) return null;
    if (body is Uint8List) return Uint8List.fromList(body);
    if (body is List<int>) return Uint8List.fromList(body);
    if (body is String) return Uint8List.fromList(utf8.encode(body));
    if (body is Map || body is List) {
      return Uint8List.fromList(utf8.encode(jsonEncode(body)));
    }
    return Uint8List.fromList(utf8.encode('$body'));
  }

  // ---- cache / renewal / removal helpers ----------------------------------

  Future<DrmLicenseGrant?> getCachedLicense({
    required String keySystem,
    String? sessionId,
    List<String> keyIds = const <String>[],
    String? assetId,
    bool touch = true,
  }) async {
    _ensureReady();
    final s = store;
    if (s == null) return null;
    final ks = normalizeStoredLicenseKeySystem(keySystem);
    final now = _now();
    final records = await _matchingStored(
      ks,
      sessionId: sessionId,
      keyIds: keyIds,
      assetId: assetId,
      now: now,
    );
    final revoked = records.where((r) => r.isRevoked).toList();
    if (revoked.isNotEmpty) await _removeStoredIds(revoked);
    final usable =
        records.where((r) => !r.isRevoked && r.isUsable(now)).toList();
    if (usable.isEmpty) return null;
    var chosen = _preferStored(usable,
        sessionId: sessionId, keyIds: keyIds, assetId: assetId);
    if (touch) {
      try {
        chosen = await s.markUsed(chosen.id, at: now) ?? chosen;
      } catch (_) {}
    }
    final due = chosen.needsRenewal(now);
    _emit(_event(
      type: DrmLicenseAuditType.cacheHit,
      keySystem: ks,
      sessionId: sessionId ?? chosen.sessionId,
      url: chosen.serverUrl.isEmpty ? null : chosen.serverUrl,
      message: 'Loaded cached license ${chosen.id}',
      details: <String, dynamic>{'needsRenewal': due},
    ));
    return _grantFromStored(
      chosen,
      keySystem: ks,
      fromCache: true,
      renewalDeferred: due,
    );
  }

  /// Re-fetches a new license for an existing [previous] grant (forces a
  /// server exchange and renews/updates the stored record).
  Future<DrmLicenseGrant> renew(
    DrmLicenseGrant previous, {
    Map<String, String>? headers,
    DrmLicenseCancellationToken? cancelToken,
    int? maxAttemptsOverride,
    bool persistent = true,
  }) async {
    final ks = normalizeStoredLicenseKeySystem(previous.keySystem);
    final sessionId = previous.sessionId;
    if (ks == kFairPlayPersistentKeySystem) {
      final asset = previous.assetId ??
          previous.metadata['assetId']?.toString() ??
          (sessionId.isNotEmpty ? sessionId : 'asset');
      final kid = previous.keys
          .map((k) => _normalizeDrmKid(k.kid))
          .whereType<String>()
          .firstOrNull;
      final uri = kid == null
          ? 'skd://${Uri.encodeComponent(asset)}'
          : 'skd://${Uri.encodeComponent(asset)}?kid=$kid';
      return acquireFairPlay(
        keyRequest: FairPlayKeyRequest.fromSkdUri(uri),
        sessionId: sessionId,
        headers: headers,
        cancelToken: cancelToken,
        maxAttemptsOverride: maxAttemptsOverride,
        persistent: persistent,
        forceRefresh: true,
      );
    }
    if (ks == kPlayReadyPersistentKeySystem) {
      String? wrmHeader = previous.metadata['wrmHeaderXml']?.toString();
      final kids = previous.keys
          .map((k) => _normalizeDrmKid(k.kid))
          .whereType<String>()
          .toList(growable: false);
      if (wrmHeader == null && kids.isNotEmpty) {
        wrmHeader = buildPlayReadyWrmHeaderXml(
          version: '4.2.0.0',
          keyIds: kids,
          licenseRequested: true,
        );
      }
      return acquirePlayReady(
        wrmHeaderXml: wrmHeader,
        sessionId: sessionId,
        keyIds: kids,
        headers: headers,
        cancelToken: cancelToken,
        maxAttemptsOverride: maxAttemptsOverride,
        persistent: persistent,
        forceRefresh: true,
      );
    }
    final kids = previous.keys
        .map((k) => _normalizeDrmKid(k.kid))
        .whereType<String>()
        .toList(growable: false);
    return acquireExternal(
      keySystem: ks,
      sessionId: sessionId,
      keyIds: kids,
      requestDataType: 'keyids',
      requestData: kids.isEmpty
          ? null
          : Uint8List.fromList(<int>[
              for (final k in kids) ..._hexToBytesLocal(k),
            ]),
      headers: headers,
      cancelToken: cancelToken,
      maxAttemptsOverride: maxAttemptsOverride,
      persistent: persistent,
      forceRefresh: true,
    );
  }

  /// Removes stored license record(s) and emits audit events.
  Future<int> removeStoredLicense({
    String? id,
    String? keySystem,
    String? sessionId,
    String? assetId,
  }) async {
    final s = store;
    if (s == null) return 0;
    if (id != null && id.trim().isNotEmpty) {
      final removed = await s.remove(id.trim());
      if (removed) {
        _emit(_event(
          type: DrmLicenseAuditType.removed,
          keySystem: keySystem ?? '',
          sessionId: sessionId,
          message: 'Removed stored license $id',
        ));
      }
      return removed ? 1 : 0;
    }
    if (keySystem == null || keySystem.trim().isEmpty) return 0;
    final records = await _matchingStored(
      normalizeStoredLicenseKeySystem(keySystem),
      sessionId: sessionId,
      assetId: assetId,
    );
    await _removeStoredIds(records);
    return records.length;
  }
}

// ---------------------------------------------------------------------------
// Transport adapters used internally by DrmLicenseService
// ---------------------------------------------------------------------------

class _ServiceHttpTransport implements LicenseHttpTransport {
  final DrmLicenseService service;
  final String keySystem;
  final String? sessionId;
  final String? kidHex;
  final int attempt;
  final DrmLicenseCancellationToken? cancelToken;

  const _ServiceHttpTransport({
    required this.service,
    required this.keySystem,
    required this.sessionId,
    required this.kidHex,
    required this.attempt,
    required this.cancelToken,
  });

  @override
  Future<LicenseHttpResponse> send(LicenseHttpRequest request) {
    return service._sendHttpOnce(
      keySystem: keySystem,
      uri: request.uri,
      method: request.method,
      headers: request.headers,
      body: request.body,
      sessionId: sessionId,
      kidHex: kidHex,
      attempt: attempt,
      cancelToken: cancelToken,
      timeoutOverride: request.timeout,
    );
  }
}

class _ServiceFairPlayTransport implements FairPlayLicenseTransport {
  final DrmLicenseService service;
  final Uri endpoint;
  final String sessionId;
  final String? kidHex;
  final int attempt;
  final Map<String, String> headers;
  final DrmLicenseCancellationToken? cancelToken;
  final void Function(Map<String, dynamic> map)? onJsonResponse;

  const _ServiceFairPlayTransport({
    required this.service,
    required this.endpoint,
    required this.sessionId,
    required this.kidHex,
    required this.attempt,
    required this.headers,
    required this.cancelToken,
    this.onJsonResponse,
  });

  @override
  Future<Uint8List> sendKeyRequest(FairPlayKeyExchangeRequest request) async {
    const keySystem = kFairPlayPersistentKeySystem;
    final bodyMap = <String, dynamic>{
      'spc': base64Encode(request.spc),
      if (request.assetId != null) 'asset_id': request.assetId,
      if (request.keyId != null) 'kid': request.keyId,
    };
    final body = Uint8List.fromList(utf8.encode(jsonEncode(bodyMap)));
    final response = await service._sendHttpOnce(
      keySystem: keySystem,
      uri: endpoint,
      method: 'POST',
      headers: <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        ...headers,
      },
      body: body,
      sessionId: sessionId,
      kidHex: request.keyId ?? kidHex,
      attempt: attempt,
      cancelToken: cancelToken,
    );
    String? bodyText;
    if (response.body.isNotEmpty) {
      try {
        bodyText = utf8.decode(response.body).trim();
      } catch (_) {
        bodyText = null;
      }
    }
    Map<String, dynamic>? json;
    if (bodyText != null && bodyText.startsWith('{')) {
      try {
        final decoded = jsonDecode(bodyText);
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    bool revoked = false;
    String? bodyCode;
    String? bodyError;
    if (json != null) {
      bodyCode = json['code']?.toString();
      bodyError = (json['error'] ?? json['message'])?.toString();
      revoked = json['revoked'] == true ||
          (bodyCode?.toLowerCase().contains('revok') ?? false);
    }
    if (!response.isSuccess) {
      final code = revoked
          ? 'fairplay.revoked'
          : switch (response.statusCode) {
              400 => 'fairplay.invalidRequest',
              401 || 403 => 'fairplay.unauthorized',
              404 => 'fairplay.assetNotFound',
              408 || 504 => 'fairplay.timeout',
              429 => 'fairplay.rateLimited',
              >= 500 => 'fairplay.serverError',
              _ => 'fairplay.httpError',
            };
      final snippet = (bodyError ?? bodyText ?? '').trim();
      throw LicenseProtocolException(
        code,
        'FairPlay key server HTTP ${response.statusCode}'
            '${snippet.isEmpty ? '' : ': ${snippet.length > 300 ? snippet.substring(0, 300) : snippet}'}',
        httpStatus: response.statusCode,
        numericCode: response.statusCode,
        retryable: response.statusCode == 408 ||
            response.statusCode == 429 ||
            response.statusCode >= 500,
      );
    }
    if (revoked) {
      throw LicenseProtocolException(
        'fairplay.revoked',
        bodyError ??
            'FairPlay license ${bodyCode ?? "revoked"} has been revoked',
        httpStatus: response.statusCode,
        numericCode: response.statusCode,
      );
    }
    if (json != null) onJsonResponse?.call(json);
    return response.body;
  }
}

extension<T> on Iterable<T> {
  T? get firstOrNull {
    final it = iterator;
    if (it.moveNext()) return it.current;
    return null;
  }
}

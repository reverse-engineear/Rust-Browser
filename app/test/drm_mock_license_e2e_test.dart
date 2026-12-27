import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/cenc_crypto.dart' show bytesToHex;
import 'package:rust_browser/drm/fairplay.dart';
import 'package:rust_browser/drm/fairplay_binary.dart';
import 'package:rust_browser/drm/license_protocols.dart';
import 'package:rust_browser/drm/license_service.dart';
import 'package:rust_browser/drm/mock_license_server.dart';
import 'package:rust_browser/drm/persistent_license_store.dart';
import 'package:rust_browser/drm/playready_soap.dart';
import 'package:rust_browser/media/eme_mse_bridge.dart';
import 'package:rust_browser/media/mse_player.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _key = '00112233445566778899aabbccddeeff';
const String _kid2 = '11112222333344445555666677778888';
const String _key2 = 'ffeeddccbbaa99887766554433221100';

// ---------------------------------------------------------------------------
// Minimal fake EME/MSE engine + controller for bridge integration tests
// ---------------------------------------------------------------------------

class _FakeEmeMseEngine {
  bool supportsEmeMseApis = true;
  final List<Map<String, dynamic>> mseRequests = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> emeRequests = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> licenses = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> errors = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> keyStatuses = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[];
  final List<String> keystoreChanges = <String>[];
  int drainEmeCalls = 0;

  String jsDrainMseRequests() {
    final out = jsonEncode(mseRequests);
    mseRequests.clear();
    return out;
  }

  String jsTakeMseChunks() => '[]';

  int jsMseEvent(int mediaSourceId, int sourceBufferId, String kind,
          {String detail = ''}) =>
      0;

  String jsMseState(int mediaSourceId) => '';

  String jsDrainEmeRequests() {
    drainEmeCalls++;
    final out = jsonEncode(emeRequests);
    emeRequests.clear();
    return out;
  }

  int jsEmeLicense(int id, Object license) {
    licenses.add(<String, dynamic>{
      'id': id,
      'license': license is Uint8List
          ? emeBytesToHex(license)
          : license is List<int>
              ? emeBytesToHex(license)
              : '$license',
    });
    return 0;
  }

  int jsEmeError(int id, String message) {
    errors.add(<String, dynamic>{'id': id, 'message': message});
    return 0;
  }

  int jsEmeKeyStatus(String sessionId, String keyIdHex, String status) {
    keyStatuses.add(<String, dynamic>{
      'sessionId': sessionId,
      'keyIdHex': keyIdHex,
      'status': status,
    });
    return 0;
  }

  int jsEmeMessage(String sessionId, String messageType, Object message) {
    messages.add(<String, dynamic>{
      'sessionId': sessionId,
      'type': messageType,
      'message': '$message',
    });
    return 0;
  }

  int jsEmeKeystorechange(String sessionId) {
    keystoreChanges.add(sessionId);
    return 0;
  }

  int jsEmeEncrypted(int domId, String initDataType, Object initData) => 0;
}

class _FakeMseController implements MseControllerLike {
  @override
  final String mime;
  @override
  bool supported = true;
  @override
  bool sessionReady = true;
  @override
  String? error;
  @override
  bool isClosed = false;
  @override
  bool supportsEncrypted = true;
  @override
  bool encrypted = false;
  @override
  int keyCount = 0;
  @override
  int? sessionId = 1;
  @override
  double durationMs = 0;
  @override
  String? tempPath = '/tmp/fake-mse.mp4';
  final List<Map<String, dynamic>> addKeyCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> addSourceBufferCalls =
      <Map<String, dynamic>>[];
  bool disposed = false;

  _FakeMseController()
      : mime = 'video/mp4; codecs="avc1.42E01E"';

  @override
  MseState? get state => null;

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    addKeyCalls.add(<String, dynamic>{'kid': kidHex, 'key': keyHex});
    keyCount++;
    encrypted = true;
  }

  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {
    addSourceBufferCalls
        .add(<String, dynamic>{'id': sourceBufferId, 'mime': mime});
  }

  @override
  Future<void> appendBuffer(Uint8List data,
      {String? mime, int? sourceBufferId}) async {}

  @override
  Future<void> removeRange(double startSec, double endSec,
      {int? sourceBufferId}) async {}

  @override
  Future<void> abort({int? sourceBufferId}) async {}

  @override
  Future<void> changeType(String mime, {int? sourceBufferId}) async {}

  @override
  Future<void> setDuration(double seconds) async {}

  @override
  Future<void> endOfStream({String? error}) async {}

  @override
  Future<void> close() async {
    isClosed = true;
  }

  @override
  void dispose() {
    disposed = true;
  }
}

Map<String, dynamic> _emeRequest({
  required int id,
  required String type,
  String keySystem = 'com.widevine.alpha',
  String sessionId = 'eme-session',
  String sessionType = 'persistent-license',
  String initDataType = 'keyids',
  String initDataHex = _kid,
  String dataHex = '',
}) =>
    <String, dynamic>{
      'id': id,
      'type': type,
      'keySystem': keySystem,
      'sessionId': sessionId,
      'initDataType': initDataType,
      'initDataHex': initDataHex,
      'sessionType': sessionType,
      'dataHex': dataHex,
    };

Map<String, dynamic> _addSourceBufferRequest() => <String, dynamic>{
      'id': 1,
      'type': 'addSourceBuffer',
      'mediaSourceId': 1,
      'sourceBufferId': 1,
      'mime': 'video/mp4; codecs="avc1.42E01E"; encrypted',
      'detail': '',
    };

FairPlaySpcArtifact _fairPlayArtifact({
  required MockLicenseServer server,
  required Uint8List certBytes,
  required String assetId,
  required Uint8List r1,
  required Uint8List antiReplaySeed,
}) {
  final spck = Uint8List.fromList(server.fairPlaySpck);
  final sessionKey = Uint8List.fromList(server.fairPlaySessionKey);
  return FairPlaySpcArtifact.synthetic(
    spck: spck,
    dataIv: Uint8List.fromList(List<int>.filled(16, 0x44)),
    wrappedKey: List<int>.filled(256, 0x45),
    certHash: fairPlayCertificateHashSha1(certBytes),
    r1: r1,
    antiReplaySeed: antiReplaySeed,
    sessionKey: sessionKey,
    assetId: assetId,
  );
}

DrmLicenseService _fairPlayService({
  required MockLicenseServer server,
  required PersistentLicenseStore store,
  required Uint8List certBytes,
  required FairPlaySpcArtifact artifact,
  DateTime Function()? clock,
  Map<String, String>? headers,
  String? authToken,
  DrmLicenseRequestSigner? signer,
}) =>
    DrmLicenseService(
      store: store,
      licenseUrls: <String, String>{
        'com.apple.fps': server.fairPlayUrl.toString(),
      },
      clock: clock,
      fairPlayCertificateBytes: certBytes,
      fairPlaySpcProvider: FairPlayCallbackSpcProvider(
        ({required keyRequest, required certificate}) async => artifact,
      ),
      defaultHeaders: headers ?? const <String, String>{},
      authToken: authToken,
      signer: signer,
      maxAttempts: 3,
      retryBaseDelay: const Duration(milliseconds: 2),
      timeout: const Duration(seconds: 5),
    );

void main() {
  group('Mock license server end-to-end', () {
    test('FairPlay HTTP SPC -> synthetic CKC -> keys + persistent cache',
        () async {
      final clock = DateTime.utc(2026, 8, 1, 12);
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(
            kid: _kid,
            key: _key,
            assetId: 'asset-fp',
            policy: const MockLicensePolicy(
              ttl: Duration(hours: 2),
              renewalDelay: Duration(minutes: 30),
            ),
          ),
        ],
        clock: () => clock,
      );
      addTearDown(server.close);
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        clock: () => clock,
      );
      await store.init();
      final certBytes = buildSyntheticFairPlayCertificateDer();
      final r1 = Uint8List.fromList(List<int>.generate(44, (i) => 0x30 + i));
      final antiReplaySeed = Uint8List.fromList(List<int>.filled(16, 0x51));
      final artifact = _fairPlayArtifact(
        server: server,
        certBytes: certBytes,
        assetId: 'asset-fp',
        r1: r1,
        antiReplaySeed: antiReplaySeed,
      );
      final service = _fairPlayService(
        server: server,
        store: store,
        certBytes: certBytes,
        artifact: artifact,
        clock: () => clock,
      );
      addTearDown(service.dispose);

      final request = FairPlayKeyRequest.fromSkdUri('skd://asset-fp?kid=$_kid');
      final grant = await service.acquireFairPlay(
        keyRequest: request,
        sessionId: 'fp-session-1',
      );
      expect(grant.keySystem, 'com.apple.fps');
      expect(grant.keys.single.kid, _kid);
      expect(grant.keys.single.key, _key);
      expect(grant.fromCache, isFalse);
      expect(grant.licenseBytes, isNotNull);
      expect(grant.expiresAt, clock.add(const Duration(hours: 2)));
      expect(grant.keyVersion, 1);
      expect(server.metrics.fairPlayRequests, 1);
      expect(server.metrics.successfulRequests, 1);
      expect(server.lastRequest!.statusCode, 200);
      expect(server.lastRequest!.kidHex, _kid);
      expect(server.lastRequest!.responseHeaders['access-control-allow-origin'],
          '*');
      expect(
        (server.lastRequest!.requestHeaders['content-type'] ?? '')
            .contains('application/json'),
        isTrue,
      );

      final stored = await store.list(keySystem: 'com.apple.fps');
      expect(stored, hasLength(1));
      expect(stored.single.keys.single.kid, _kid);
      expect(stored.single.keys.single.key, _key);
      expect(stored.single.serverUrl, server.fairPlayUrl.toString());
      expect(stored.single.policy.expiresAt, clock.add(const Duration(hours: 2)));

      // Second service/store instance (same backend) uses cache without HTTP.
      final store2 = PersistentLicenseStore(
        backend: store.backend,
        clock: () => clock,
      );
      await store2.init();
      final service2 = _fairPlayService(
        server: server,
        store: store2,
        certBytes: certBytes,
        artifact: artifact,
        clock: () => clock,
      );
      addTearDown(service2.dispose);
      final cached = await service2.acquireFairPlay(
        keyRequest: request,
        sessionId: 'fp-session-1',
      );
      expect(cached.fromCache, isTrue);
      expect(cached.keys.single.key, _key);
      expect(server.metrics.fairPlayRequests, 1,
          reason: 'cache hit must skip server');
      expect(
        service2.auditEvents.any((e) => e.type == DrmLicenseAuditType.cacheHit),
        isTrue,
      );
    });

    test('PlayReady SOAP clear-key license, ACK and cache; revocation removes',
        () async {
      final clock = DateTime.utc(2026, 8, 2, 9);
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(
            kid: _kid,
            key: _key,
            policy: const MockLicensePolicy(ttl: Duration(hours: 1)),
          ),
        ],
        clock: () => clock,
      );
      addTearDown(server.close);
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        clock: () => clock,
      );
      await store.init();
      final service = DrmLicenseService(
        store: store,
        licenseUrls: <String, String>{
          'com.microsoft.playready': server.playReadyUrl.toString(),
        },
        clock: () => clock,
        maxAttempts: 2,
        retryBaseDelay: const Duration(milliseconds: 2),
      );
      addTearDown(service.dispose);

      final wrm = buildPlayReadyWrmHeaderXml(
        version: '4.2.0.0',
        keyIds: <String>[_kid],
        laUrl: server.playReadyUrl.toString(),
      );
      final pro = parsePlayReadyPro(buildPlayReadyPro(headerXml: wrm));
      final grant = await service.acquirePlayReady(
        pro: pro,
        sessionId: 'pr-session-1',
        customData: 'entitlement=abc',
      );
      expect(grant.keySystem, 'com.microsoft.playready');
      expect(grant.keys.single.kid, _kid);
      expect(grant.keys.single.key, _key);
      expect(grant.expiresAt, clock.add(const Duration(hours: 1)));
      expect(grant.metadata['transactionId'], isNotNull);
      expect(grant.metadata['synthetic'], isTrue);
      expect(server.metrics.playReadyRequests, 1);
      expect(server.lastRequest!.statusCode, 200);
      expect(server.lastRequest!.responseText, contains('AcquireLicenseResponse'));
      expect(server.lastRequest!.responseText, contains('Acknowledgement'));
      expect(server.lastRequest!.responseText, contains('TransactionID'));

      final stored = await store.list(keySystem: 'com.microsoft.playready');
      expect(stored, hasLength(1));
      expect(stored.single.keys.single.key, _key);
      expect(stored.single.policy.expiresAt, clock.add(const Duration(hours: 1)));

      // Cache hit.
      final cached = await service.acquirePlayReady(
        pro: pro,
        sessionId: 'pr-session-1',
        customData: 'entitlement=abc',
      );
      expect(cached.fromCache, isTrue);
      expect(server.metrics.playReadyRequests, 1);

      // Server-side revocation: force refresh receives SOAP HRESULT 0x8004C065.
      server.revokeKey(_kid);
      await expectLater(
        service.acquirePlayReady(
          pro: pro,
          sessionId: 'pr-session-1',
          forceRefresh: true,
          maxAttemptsOverride: 1,
        ),
        throwsA(predicate((e) =>
            e is DrmLicenseException &&
            e.code == 'license.revoked' &&
            e.revoked &&
            !e.retryable)),
      );
      expect(server.metrics.revokedRequests, greaterThanOrEqualTo(1));
      expect(await store.list(keySystem: 'com.microsoft.playready'), isEmpty);
    });

    test('ClearKey and Widevine external-key JSON normalization + policy',
        () async {
      final clock = DateTime.utc(2026, 8, 3, 10);
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(
            kid: _kid,
            key: _key,
            policy: const MockLicensePolicy(
              ttl: Duration(minutes: 45),
              renewalDelay: Duration(minutes: 15),
              persistable: true,
            ),
          ),
        ],
        clock: () => clock,
      );
      addTearDown(server.close);
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        clock: () => clock,
      );
      await store.init();
      final service = DrmLicenseService(
        store: store,
        licenseUrl: server.licenseUrl,
        clock: () => clock,
      );
      addTearDown(service.dispose);

      final ck = await service.acquireClearKey(
        sessionId: 'ck-1',
        keyIds: const <String>[_kid],
      );
      expect(ck.keySystem, 'org.w3.clearkey');
      expect(ck.keys.single.kid, _kid);
      expect(ck.keys.single.key, _key);
      expect(ck.mediaKeys.single.kidHex, _kid);
      expect(ck.mediaKeys.single.keyHex, _key);
      expect(ck.expiresAt, clock.add(const Duration(minutes: 45)));
      expect(ck.policy!.renewalDelay, const Duration(minutes: 15));
      expect(ck.licenseBytes, isNotNull);
      final serverResponse = jsonDecode(
        utf8.decode(server.lastRequest!.responseBody),
      ) as Map<String, dynamic>;
      expect(serverResponse['format'], 'clearkey-json');
      final keyEntry =
          (serverResponse['keys'] as List).cast<Map<String, dynamic>>().single;
      expect(keyEntry['kty'], 'oct');
      final decodedKid = decodeBase64Lenient(keyEntry['kid'] as String);
      expect(bytesToHex(decodedKid!), _kid);
      expect(server.metrics.clearKeyRequests, 1);

      // Reacquire through Widevine endpoint with the same key/mock server.
      final wv = await service.acquireWidevine(
        sessionId: 'wv-1',
        keyIds: const <String>[_kid],
      );
      expect(wv.keySystem, 'com.widevine.alpha');
      expect(wv.keys.single.key, _key);
      expect(wv.fromCache, isFalse);
      expect(server.metrics.widevineRequests, 1);
      expect(server.lastRequest!.keySystem, 'widevine');

      final eme = wv.toEmeResponse();
      expect(eme.keys.single.kidHex, _kid);
      expect(eme.keys.single.keyHex, _key);
      expect(eme.status, 'usable');
      expect(eme.resolvedLicenseHex, isNotNull);

      // Cached on second call, server request count unchanged.
      final wvCached = await service.acquireWidevine(
        sessionId: 'wv-1',
        keyIds: const <String>[_kid],
      );
      expect(wvCached.fromCache, isTrue);
      expect(server.metrics.widevineRequests, 1);

      // Unknown KID maps to license.notFound and is not retried.
      await expectLater(
        service.acquireClearKey(
          sessionId: 'ck-missing',
          keyIds: const <String>[_kid2],
        ),
        throwsA(predicate(
            (e) => e is DrmLicenseException && e.code == 'license.notFound')),
      );
      expect(server.metrics.keyNotFoundRequests, 1);
    });

    test('expiry refresh, key rotation, offline fallback, retry, auth/signer',
        () async {
      var now = DateTime.utc(2026, 8, 4, 12);
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(
            kid: _kid,
            key: _key,
            policy: const MockLicensePolicy(
              ttl: Duration(hours: 2),
              renewalDelay: Duration(minutes: 30),
            ),
          ),
        ],
        requiredBearerToken: 'secret-token',
        clock: () => now,
      );
      addTearDown(server.close);
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        clock: () => now,
      );
      await store.init();

      var signerCalls = 0;
      Map<String, String> signer(DrmLicenseSigningContext context) {
        signerCalls++;
        final sig = base64Encode(sha1Digest(context.body));
        return <String, String>{
          'X-Signature': sig,
          'X-Signature-Timestamp': '${context.timestamp.millisecondsSinceEpoch}',
          'X-Signature-Attempt': '${context.attempt}',
        };
      }

      final service = DrmLicenseService(
        store: store,
        licenseUrls: <String, String>{'clearkey': server.clearKeyUrl.toString()},
        clock: () => now,
        authToken: 'secret-token',
        defaultHeaders: const <String, String>{'X-Client': 'drm-e2e'},
        signer: signer,
        maxAttempts: 3,
        retryBaseDelay: const Duration(milliseconds: 1),
      );
      addTearDown(service.dispose);

      final first = await service.acquireClearKey(
        sessionId: 'ck-life',
        keyIds: const <String>[_kid],
      );
      expect(first.keys.single.key, _key);
      expect(first.fromCache, isFalse);
      expect(signerCalls, 1);
      final firstReq = server.lastRequest!;
      expect(firstReq.requestHeaders['authorization'], 'Bearer secret-token');
      expect(firstReq.requestHeaders['x-client'], 'drm-e2e');
      expect(firstReq.requestHeaders['x-signature'], isNotNull);
      expect(firstReq.requestHeaders['x-signature-timestamp'], isNotNull);

      // Cached valid license skips server and signer.
      final cached = await service.acquireClearKey(
        sessionId: 'ck-life',
        keyIds: const <String>[_kid],
      );
      expect(cached.fromCache, isTrue);
      expect(server.metrics.licenseRequests, 1);
      expect(signerCalls, 1);

      // Advance clock into renewal-due window; server unavailable -> offline
      // fallback uses the still-usable cached license and reports deferral.
      now = now.add(const Duration(minutes: 40));
      server.failAllRequests(
        status: 503,
        message: 'maintenance',
        code: 'license.serverError',
      );
      final offline = await service.acquireClearKey(
        sessionId: 'ck-life',
        keyIds: const <String>[_kid],
      );
      expect(offline.fromCache, isTrue);
      expect(offline.offlineFallback, isTrue);
      expect(offline.renewalDeferred, isTrue);
      expect(offline.keys.single.key, _key);
      // 3 attempts (initial + 2 retries) on the renewal fetch.
      expect(server.metrics.failedRequests, 3);
      expect(
        service.auditEvents.where((e) => e.type == DrmLicenseAuditType.retry),
        hasLength(2),
      );
      expect(
        service.auditEvents
            .any((e) => e.type == DrmLicenseAuditType.offlineFallback),
        isTrue,
      );
      server.clearFailures();

      // Clear server request log/metrics to count the next exchanges cleanly.
      server.resetMetrics();
      server.clearRequestLog();

      // Rotation: server key changes for the same KID; forced refresh picks it
      // up, updates the store and flags keyRotated.
      server.rotateKey(kidOrAsset: _kid, newKey: _key2);
      final rotated = await service.acquireClearKey(
        sessionId: 'ck-life',
        keyIds: const <String>[_kid],
        forceRefresh: true,
      );
      expect(rotated.keys.single.key, _key2);
      expect(rotated.keyRotated, isTrue);
      expect(rotated.renewed, isTrue);
      expect(rotated.keyVersion, 2);
      expect(rotated.replacedKeys.single.key, _key);
      expect(
        service.auditEvents
            .any((e) => e.type == DrmLicenseAuditType.rotated),
        isTrue,
      );
      final storedAfterRotate = await store.get(
        'org.w3.clearkey::ck-life',
      );
      expect(storedAfterRotate?.keys.single.key, _key2);

      // Retry: first server request fails 500, second succeeds.
      server.resetMetrics();
      server.failNextRequests(count: 1, status: 500, message: 'transient');
      final retried = await service.acquireClearKey(
        sessionId: 'ck-retry',
        keyIds: const <String>[_kid],
        allowCache: false,
      );
      expect(retried.keys.single.key, _key2);
      expect(server.metrics.licenseRequests, 2);
      expect(server.metrics.failedRequests, 1);
      expect(server.metrics.successfulRequests, 1);
      expect(
        service.auditEvents.where((e) => e.type == DrmLicenseAuditType.retry),
        isNotEmpty,
      );

      // Expiry: advance past ttl -> cached expired -> refresh renews record.
      // First re-establish a cached record at current time via a request.
      now = now.add(const Duration(hours: 3));
      final refreshed = await service.acquireClearKey(
        sessionId: 'ck-life',
        keyIds: const <String>[_kid],
      );
      expect(refreshed.keys.single.key, _key2);
      expect(refreshed.fromCache, isFalse);
      expect(refreshed.renewed, isTrue);
      expect(refreshed.expiresAt, now.add(const Duration(hours: 2)));
      expect(
        service.auditEvents
            .any((e) => e.type == DrmLicenseAuditType.cacheExpired),
        isTrue,
      );
      final storedRenewed =
          await store.get('org.w3.clearkey::ck-life');
      expect(storedRenewed?.isUsable(now), isTrue);
      expect(storedRenewed?.renewalCount, greaterThanOrEqualTo(1));

      // Expired + offline must never return stale keys.
      now = now.add(const Duration(hours: 3));
      server.failAllRequests(status: 503, message: 'offline');
      await expectLater(
        service.acquireClearKey(
          sessionId: 'ck-life',
          keyIds: const <String>[_kid],
          maxAttemptsOverride: 1,
        ),
        throwsA(predicate(
            (e) => e is DrmLicenseException && e.code == 'license.expired')),
      );
      server.clearFailures();

      // Wrong auth token maps to license.unauthorized without retries.
      final badAuth = DrmLicenseService(
        store: store,
        licenseUrl: server.licenseUrl,
        clock: () => now,
        authToken: 'wrong-token',
        maxAttempts: 3,
        retryBaseDelay: const Duration(milliseconds: 1),
      );
      addTearDown(badAuth.dispose);
      final beforeUnauthorized = server.metrics.unauthorizedRequests;
      final beforeLicenseRequests = server.metrics.licenseRequests;
      await expectLater(
        badAuth.acquireClearKey(
          sessionId: 'ck-auth-fail',
          keyIds: const <String>[_kid],
          allowCache: false,
        ),
        throwsA(predicate((e) =>
            e is DrmLicenseException &&
            e.code == 'license.unauthorized' &&
            !e.retryable)),
      );
      expect(server.metrics.unauthorizedRequests, beforeUnauthorized + 1);
      expect(server.metrics.licenseRequests, beforeLicenseRequests + 1);

      // Signer error maps to license.signingFailed and does not reach server.
      var signingCalls = 0;
      final badSigner = DrmLicenseService(
        store: store,
        licenseUrl: server.licenseUrl,
        clock: () => now,
        authToken: 'secret-token',
        signer: (_) {
          signingCalls++;
          throw StateError('HSM unavailable');
        },
      );
      addTearDown(badSigner.dispose);
      final beforeSigning = server.metrics.licenseRequests;
      await expectLater(
        badSigner.acquireClearKey(
          sessionId: 'ck-sign-fail',
          keyIds: const <String>[_kid],
          allowCache: false,
        ),
        throwsA(predicate((e) =>
            e is DrmLicenseException && e.code == 'license.signingFailed')),
      );
      expect(signingCalls, 1);
      expect(server.metrics.licenseRequests, beforeSigning);
    });

    test('mock server parses raw SPC/SPCP, PlayReadyKeyMessage UTF-16, raw ClearKey',
        () async {
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(kid: _kid, key: _key, assetId: 'asset-formats'),
        ],
      );
      addTearDown(server.close);
      final certBytes = buildSyntheticFairPlayCertificateDer();
      final r1 = Uint8List.fromList(List<int>.generate(44, (i) => 0x60 + i));
      final antiReplaySeed = Uint8List.fromList(List<int>.filled(16, 0x71));
      final artifact = _fairPlayArtifact(
        server: server,
        certBytes: certBytes,
        assetId: 'asset-formats',
        r1: r1,
        antiReplaySeed: antiReplaySeed,
      );
      final cert = parseFairPlayCertificate(certBytes);
      final keyRequest =
          FairPlayKeyRequest.fromSkdUri('skd://asset-formats?kid=$_kid');

      for (final format in const <String>['raw', 'spcp']) {
        final exchange = FairPlayKeyExchange(
          keyRequest: keyRequest,
          certificate: cert,
          spcProvider: FairPlayCallbackSpcProvider(
            ({required keyRequest, required certificate}) async => artifact,
          ),
          licenseTransport: FairPlayHttpLicenseTransport(
            endpoint: server.fairPlayUrl.replace(
              queryParameters: <String, String>{'format': format},
            ),
            jsonBody: format == 'spcp',
            timeout: const Duration(seconds: 5),
          ),
        );
        final keys = await exchange.exchange();
        expect(keys.single.key, _key, reason: 'FairPlay format=$format');
        expect(keys.single.kid, _kid);
      }

      // PlayReadyKeyMessage UTF-16LE wrapper around a Challenge XML.
      final wrm = buildPlayReadyWrmHeaderXml(
        version: '4.2.0.0',
        keyIds: <String>[_kid],
      );
      final challenge = buildPlayReadyChallengeXml(
        wrmHeaderXml: wrm,
        customData: 'fmt-test',
      );
      final keyMessage = PlayReadyKeyMessage(
        challenge: Uint8List.fromList(utf8.encode(challenge)),
        action: playReadySoapActionAcquireLicense,
      );
      final client = HttpClient();
      try {
        final prReq = await client.postUrl(server.playReadyUrl);
        prReq.headers.contentType = ContentType('application', 'octet-stream');
        final prBody = keyMessage.toUtf16LeBytes(bom: true);
        prReq.contentLength = prBody.length;
        prReq.add(prBody);
        final prRes = await prReq.close();
        final prBytes = await prRes.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        expect(prRes.statusCode, 200);
        final soap = PlayReadySoapResponse.parseBytes(Uint8List.fromList(prBytes));
        expect(soap.hasError, isFalse);
        expect(soap.licenseBlobs, hasLength(1));
        final parsed = parsePlayReadyLicenseBlob(soap.licenseBlobs.single);
        expect(parsed.keys.single.kid, _kid);
        expect(parsed.keys.single.key, _key);

        // ClearKey standard JSON request with base64url KID.
        final ckReq = await client.postUrl(server.clearKeyUrl);
        ckReq.headers.contentType = ContentType.json;
        final kidBytes = <int>[
          for (var i = 0; i < _kid.length; i += 2)
            int.parse(_kid.substring(i, i + 2), radix: 16),
        ];
        final ckBody = utf8.encode(jsonEncode(<String, dynamic>{
          'kids': <String>[
            base64UrlEncode(kidBytes).replaceAll('=', ''),
          ],
          'type': 'temporary',
        }));
        ckReq.contentLength = ckBody.length;
        ckReq.add(ckBody);
        final ckRes = await ckReq.close();
        final ckMap = jsonDecode(
          await utf8.decoder.bind(ckRes).join(),
        ) as Map<String, dynamic>;
        expect(ckRes.statusCode, 200);
        expect(ckMap['key_system'], 'org.w3.clearkey');
        final ckEntry =
            (ckMap['keys'] as List).cast<Map<String, dynamic>>().single;
        expect(ckEntry['kidHex'], _kid);
        expect(ckEntry['keyHex'], _key);
        expect(
          bytesToHex(decodeBase64Lenient(ckEntry['k'] as String)!),
          _key,
        );

        // Raw 16-byte KID body against /widevine.
        final wvReq = await client.postUrl(server.widevineUrl);
        wvReq.headers.contentType = ContentType.binary;
        wvReq.contentLength = kidBytes.length;
        wvReq.add(kidBytes);
        final wvRes = await wvReq.close();
        final wvMap = jsonDecode(
          await utf8.decoder.bind(wvRes).join(),
        ) as Map<String, dynamic>;
        expect(wvRes.statusCode, 200);
        expect(wvMap['keys'], isA<List>());
        expect(wvMap['keyIds'], contains(_kid));
      } finally {
        client.close(force: true);
      }
    });

    test('cancellation, dispose and server request logging/metrics', () async {
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[MockLicenseKey(kid: _kid, key: _key)],
        responseDelay: const Duration(milliseconds: 150),
      );
      addTearDown(server.close);
      final service = DrmLicenseService(
        licenseUrl: server.licenseUrl,
        timeout: const Duration(seconds: 5),
      );

      final token = DrmLicenseCancellationToken();
      final pending = service.acquireClearKey(
        sessionId: 'ck-cancel',
        keyIds: const <String>[_kid],
        cancelToken: token,
      );
      Timer(const Duration(milliseconds: 20), token.cancel);
      await expectLater(
        pending,
        throwsA(predicate((e) =>
            e is DrmLicenseException && e.code == 'license.cancelled')),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      await service.dispose();
      await expectLater(
        service.acquireClearKey(
          sessionId: 'ck-disposed',
          keyIds: const <String>[_kid],
        ),
        throwsA(predicate((e) =>
            e is DrmLicenseException && e.code == 'license.disposed')),
      );

      // Health/metrics/requests + OPTIONS CORS endpoints work.
      final client = HttpClient();
      try {
        final opt = await client.openUrl(
            'OPTIONS', server.uri('/license'));
        final optRes = await opt.close();
        expect(optRes.statusCode, 204);
        expect(optRes.headers.value('access-control-allow-origin'), '*');
        await optRes.drain<void>();

        final health = await (await client.getUrl(server.uri('/health')))
            .close();
        final healthBody = await utf8.decoder.bind(health).join();
        expect(health.statusCode, 200);
        expect(jsonDecode(healthBody)['synthetic'], isTrue);
        expect(jsonDecode(healthBody)['keyCount'], 1);

        final metricsRes =
            await (await client.getUrl(server.uri('/metrics'))).close();
        final metricsMap = jsonDecode(
          await utf8.decoder.bind(metricsRes).join(),
        ) as Map<String, dynamic>;
        expect(metricsMap['clearKeyRequests'], greaterThanOrEqualTo(1));
        expect(metricsMap['optionsRequests'], 1);
        expect(metricsMap['healthRequests'], 1);

        final requestsRes =
            await (await client.getUrl(server.uri('/requests'))).close();
        final requestsMap = jsonDecode(
          await utf8.decoder.bind(requestsRes).join(),
        ) as Map<String, dynamic>;
        expect(requestsMap['requests'], isA<List>());
      } finally {
        client.close(force: true);
      }
    });

    test('persistent store reload across new store/service instances (file)',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('drm_e2e_');
      addTearDown(() {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final storePath = '${tempDir.path}/licenses.json';
      final clock = DateTime.utc(2026, 8, 5, 8);
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(
            kid: _kid,
            key: _key,
            policy: const MockLicensePolicy(ttl: Duration(hours: 4)),
          ),
        ],
        clock: () => clock,
      );
      addTearDown(server.close);

      final store1 = PersistentLicenseStore(
        filePath: storePath,
        clock: () => clock,
      );
      await store1.init();
      final service1 = DrmLicenseService(
        store: store1,
        licenseUrls: <String, String>{
          'com.widevine.alpha': server.widevineUrl.toString(),
        },
        clock: () => clock,
      );
      final grant1 = await service1.acquireWidevine(
        sessionId: 'reload-session',
        keyIds: const <String>[_kid],
      );
      expect(grant1.keys.single.key, _key);
      await store1.close();
      await service1.dispose();

      final store2 = PersistentLicenseStore(
        filePath: storePath,
        clock: () => clock,
      );
      await store2.init();
      final service2 = DrmLicenseService(
        store: store2,
        licenseUrls: <String, String>{
          'com.widevine.alpha': server.widevineUrl.toString(),
        },
        clock: () => clock,
      );
      addTearDown(() async {
        await service2.dispose();
        await store2.close();
      });
      final grant2 = await service2.acquireWidevine(
        sessionId: 'reload-session',
        keyIds: const <String>[_kid],
      );
      expect(grant2.fromCache, isTrue);
      expect(grant2.keys.single.key, _key);
      expect(grant2.expiresAt, clock.add(const Duration(hours: 4)));
      expect(server.metrics.widevineRequests, 1);
      final cached = await service2.getCachedLicense(
        keySystem: 'com.widevine.alpha',
        sessionId: 'reload-session',
        keyIds: const <String>[_kid],
      );
      expect(cached, isNotNull);
      expect(cached!.keys.single.key, _key);
      final removed = await service2.removeStoredLicense(
        keySystem: 'com.widevine.alpha',
        sessionId: 'reload-session',
      );
      expect(removed, 1);
      expect(
        await service2.getCachedLicense(
          keySystem: 'com.widevine.alpha',
          sessionId: 'reload-session',
          keyIds: const <String>[_kid],
        ),
        isNull,
      );
    });
  });

  group('EME bridge + PlatformCdmAdapter licenseService integration', () {
    test('generateRequest -> licenseService -> keys -> cache/update/remove',
        () async {
      var now = DateTime.utc(2026, 8, 6, 12);
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[
          MockLicenseKey(
            kid: _kid,
            key: _key,
            policy: const MockLicensePolicy(
              ttl: Duration(hours: 1),
              renewalDelay: Duration(minutes: 10),
            ),
          ),
        ],
        clock: () => now,
      );
      addTearDown(server.close);
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        clock: () => now,
      );
      await store.init();
      final service = DrmLicenseService(
        store: store,
        licenseUrls: <String, String>{
          'com.widevine.alpha': server.widevineUrl.toString(),
        },
        clock: () => now,
      );
      addTearDown(service.dispose);

      final engine = _FakeEmeMseEngine();
      final controller = _FakeMseController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(
          platform: 'linux',
          licenseStore: store,
        ),
        controllerFactory:
            ({required String mime, required int sourceBufferId}) => controller,
        licenseService: service,
        licenseStore: store,
      );
      addTearDown(bridge.dispose);
      engine.mseRequests.add(_addSourceBufferRequest());
      engine.emeRequests.add(_emeRequest(
        id: 10,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        sessionId: 'eme-persist-1',
      ));
      await bridge.pumpOnce();

      expect(engine.errors, isEmpty);
      expect(server.metrics.widevineRequests, 1);
      expect(server.lastRequest!.statusCode, 200);
      expect(engine.licenses.single['id'], 10);
      expect(controller.addKeyCalls.single['kid'], _kid);
      expect(controller.addKeyCalls.single['key'], _key);
      expect(bridge.status.state, 'usable');
      expect(bridge.status.hasUsableKeys, isTrue);
      expect(bridge.status.keyStatuses[_kid], 'usable');
      final stored = await store.list(keySystem: 'com.widevine.alpha');
      expect(stored, hasLength(1));
      expect(stored.single.keys.single.key, _key);
      expect(stored.single.sessionId, 'eme-persist-1');

      // A second bridge with the same store loads the cached license without a
      // new server request.
      final engine2 = _FakeEmeMseEngine();
      final controller2 = _FakeMseController();
      final bridge2 = EmeMsePlaybackBridge(
        engine: engine2,
        cdmAdapter: NoPlatformCdmAdapter(
          platform: 'linux',
          licenseStore: store,
        ),
        controllerFactory:
            ({required String mime, required int sourceBufferId}) => controller2,
        licenseService: service,
        licenseStore: store,
      );
      addTearDown(bridge2.dispose);
      engine2.mseRequests.add(_addSourceBufferRequest());
      engine2.emeRequests.add(_emeRequest(
        id: 11,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        sessionId: 'eme-persist-1',
      ));
      await bridge2.pumpOnce();
      expect(engine2.errors, isEmpty);
      expect(server.metrics.widevineRequests, 1);
      expect(controller2.addKeyCalls.single['key'], _key);
      expect(engine2.licenses.single['license'], isNotEmpty);

      // update(): JSON license with rotated key is applied and persisted.
      engine2.emeRequests.add(_emeRequest(
        id: 12,
        type: 'update',
        keySystem: 'com.widevine.alpha',
        sessionId: 'eme-persist-1',
        dataHex: emeBytesToHex(
          utf8.encode(jsonEncode(<String, dynamic>{
            'keys': <Map<String, String>>[
              <String, String>{'kid': _kid, 'key': _key2},
            ],
            'status': 'usable',
          })),
        ),
      ));
      await bridge2.pumpOnce();
      expect(engine2.errors, isEmpty);
      expect(controller2.addKeyCalls.last['key'], _key2);
      final updated = await store.get('com.widevine.alpha::eme-persist-1');
      expect(updated, isNotNull);
      expect(updated!.keys.single.key, _key2);

      // Advance past renewal delay and rotate server key -> bridge request
      // bypasses aging cache, service renews through the server and installs
      // the new key.
      server.setKey(kid: _kid, key: _key);
      now = now.add(const Duration(minutes: 20));
      server.rotateKey(kidOrAsset: _kid, newKey: _key2);
      final beforeRenewalRequests = server.metrics.widevineRequests;
      final engine3 = _FakeEmeMseEngine();
      final controller3 = _FakeMseController();
      final bridge3 = EmeMsePlaybackBridge(
        engine: engine3,
        cdmAdapter: NoPlatformCdmAdapter(
          platform: 'linux',
          licenseStore: store,
        ),
        controllerFactory:
            ({required String mime, required int sourceBufferId}) => controller3,
        licenseService: service,
        licenseStore: store,
      );
      addTearDown(bridge3.dispose);
      engine3.mseRequests.add(_addSourceBufferRequest());
      engine3.emeRequests.add(_emeRequest(
        id: 13,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        sessionId: 'eme-persist-1',
      ));
      await bridge3.pumpOnce();
      expect(engine3.errors, isEmpty);
      expect(server.metrics.widevineRequests, beforeRenewalRequests + 1);
      expect(controller3.addKeyCalls.single['kid'], _kid);
      expect(controller3.addKeyCalls.single['key'], _key2);
      final renewed = await store.get('com.widevine.alpha::eme-persist-1');
      expect(renewed!.keys.single.key, _key2);
      expect(renewed.renewalCount, greaterThanOrEqualTo(1));

      // remove() deletes persisted license and releases keys.
      engine3.emeRequests.add(_emeRequest(
        id: 14,
        type: 'remove',
        keySystem: 'com.widevine.alpha',
        sessionId: 'eme-persist-1',
      ));
      await bridge3.pumpOnce();
      expect(await store.list(keySystem: 'com.widevine.alpha'), isEmpty);
      expect(bridge3.status.state, 'closed');
      expect(
        engine3.keyStatuses.any((e) =>
            e['keyIdHex'] == _kid && e['status'] == 'released'),
        isTrue,
      );
    });

    test('PlatformCdmAdapter accepts licenseService directly', () async {
      final server = await MockLicenseServer.launch(
        keys: <MockLicenseKey>[MockLicenseKey(kid: _kid, key: _key)],
      );
      addTearDown(server.close);
      final service = DrmLicenseService(
        licenseUrl: server.licenseUrl,
      );
      addTearDown(service.dispose);
      final adapter = NoPlatformCdmAdapter(
        platform: 'linux',
        licenseService: service,
      );
      final request = EmeHostRequest(
        id: 1,
        type: 'generateRequest',
        keySystem: 'org.w3.clearkey',
        sessionId: 'adapter-clearkey',
        initDataType: 'keyids',
        initDataHex: _kid,
        sessionType: 'temporary',
      );
      final response = await adapter.acquireLicense(request);
      expect(response, isNotNull);
      expect(response!.error, isNull);
      expect(response.keys.single.kidHex, _kid);
      expect(response.keys.single.keyHex, _key);
      expect(server.metrics.clearKeyRequests, 1);
    });
  });
}

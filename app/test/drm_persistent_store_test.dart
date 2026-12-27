import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/fairplay_binary.dart';
import 'package:rust_browser/drm/persistent_license_codecs.dart';
import 'package:rust_browser/drm/persistent_license_store.dart';
import 'package:rust_browser/drm/playready_soap.dart';
import 'package:rust_browser/media/eme_mse_bridge.dart';
import 'package:rust_browser/media/media_capabilities.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/media/native_cdm_channel.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _kid2 = '11112222333344445555666677778888';
const String _key = '00112233445566778899aabbccddeeff';
const String _key2 = 'ffeeddccbbaa99887766554433221100';
const String _mime = 'video/mp4; codecs="avc1.42E01E"; encrypted';

StoredLicense _license({
  required String id,
  String keySystem = 'com.widevine.alpha',
  String sessionId = '',
  String keySetId = '',
  String serverUrl = '',
  String? origin,
  String licenseType = StoredLicense.licenseTypePersistent,
  List<StoredKey> keys = const <StoredKey>[],
  StoredLicensePolicy policy = const StoredLicensePolicy(),
  DateTime? expiresAt,
  DateTime? issuedAt,
  Map<String, dynamic> metadata = const <String, dynamic>{},
  Uint8List? opaqueLicense,
}) {
  return StoredLicense(
    id: id,
    keySystem: keySystem,
    sessionId: sessionId,
    keySetId: keySetId.isEmpty ? null : keySetId,
    serverUrl: serverUrl,
    origin: origin,
    licenseType: licenseType,
    keys: keys,
    policy: policy,
    expiresAt: expiresAt,
    issuedAt: issuedAt,
    metadata: metadata,
    opaqueLicense: opaqueLicense,
  );
}

// ---------------------------------------------------------------------------
// Bridge/native CDM fakes
// ---------------------------------------------------------------------------

class _FakeEngine {
  bool supportsEmeMseApis = true;
  final List<Map<String, dynamic>> emeRequests = [];
  final List<Map<String, dynamic>> mseRequests = [];
  final List<Map<String, dynamic>> emeLicenses = [];
  final List<Map<String, dynamic>> emeErrors = [];
  final List<Map<String, dynamic>> keyStatuses = [];
  final List<Map<String, dynamic>> messages = [];
  final List<String> keystoreChanges = [];

  void queueAddSourceBuffer({int id = 1, int mediaSourceId = 1}) {
    mseRequests.add(<String, dynamic>{
      'id': id,
      'type': 'addSourceBuffer',
      'mediaSourceId': mediaSourceId,
      'sourceBufferId': 1,
      'mime': _mime,
      'start': 0,
      'end': 0,
      'detail': '',
    });
  }

  void queueEmeRequest(Map<String, dynamic> req) => emeRequests.add(req);

  String jsDrainMseRequests() {
    final out = jsonEncode(mseRequests);
    mseRequests.clear();
    return out;
  }

  String jsTakeMseChunks() => '[]';

  int jsMseEvent(int mediaSourceId, int sourceBufferId, String kind,
          {String detail = ''}) =>
      0;

  String jsMseState(int mediaSourceId) => '{}';

  String jsDrainEmeRequests() {
    final out = jsonEncode(emeRequests);
    emeRequests.clear();
    return out;
  }

  int jsEmeLicense(int id, Object license) {
    emeLicenses.add(<String, dynamic>{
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
    emeErrors.add(<String, dynamic>{'id': id, 'message': message});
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
      'message': message is Uint8List
          ? emeBytesToHex(message)
          : message is List<int>
              ? emeBytesToHex(message)
              : '$message',
    });
    return 0;
  }

  int jsEmeKeystorechange(String sessionId) {
    keystoreChanges.add(sessionId);
    return 0;
  }

  int jsEmeEncrypted(int domId, String initDataType, Object initData) => 0;
}

class _FakeController implements MseControllerLike {
  @override
  final String mime = _mime;
  final List<Map<String, String>> addKeyCalls = <Map<String, String>>[];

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
  String? tempPath = '/tmp/fake.mp4';
  @override
  MseState? get state => null;

  @override
  Future<void> appendBuffer(Uint8List data,
      {String? mime, int? sourceBufferId}) async {}

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    addKeyCalls.add(<String, String>{'kid': kidHex, 'key': keyHex});
    keyCount++;
    encrypted = true;
  }

  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {}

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
    isClosed = true;
  }
}

class _FakeNativeChannel extends NativeCdmChannel {
  _FakeNativeChannel()
      : super(
          channel: const MethodChannel('rust_browser/test_persist_cdm'),
          listenEvents: false,
        );

  final StreamController<NativeCdmEvent> _events =
      StreamController<NativeCdmEvent>.broadcast();
  final List<Map<String, Object?>> openSessionCalls = [];
  final List<Map<String, Object?>> generateRequestCalls = [];
  final List<Map<String, Object?>> updateLicenseCalls = [];
  final List<String> closeSessionCalls = [];
  final List<String> getKeyStatusCalls = [];

  String Function(String? requested)? sessionIdBuilder;
  NativeCdmException? openSessionError;
  NativeCdmException? updateLicenseError;
  Map<String, String> keyStatuses = <String, String>{};
  String? updateKeySetId;

  bool get hasEventListener => _events.hasListener;

  @override
  Stream<NativeCdmEvent> get events => _events.stream;

  void emitEvent(NativeCdmEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  String _sessionIdFor(String? requested) {
    final builder = sessionIdBuilder;
    if (builder != null) return builder(requested);
    return requested ?? 'native-${openSessionCalls.length}';
  }

  @override
  Future<NativeCdmSession> openSession({
    required String keySystem,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String sessionType = 'temporary',
    String? sessionId,
  }) async {
    openSessionCalls.add(<String, Object?>{
      'keySystem': keySystem,
      'initDataHex': initDataHex,
      'initDataType': initDataType,
      'mime': mime,
      'sessionType': sessionType,
      'sessionId': sessionId,
    });
    if (openSessionError != null) throw openSessionError!;
    return NativeCdmSession(
      sessionId: _sessionIdFor(sessionId),
      keySystem: normalizeNativeCdmKeySystem(keySystem),
      sessionType: sessionType,
      mime: mime,
    );
  }

  @override
  Future<NativeCdmSession> createSession({
    required String keySystem,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String sessionType = 'temporary',
    String? sessionId,
  }) async {
    openSessionCalls.add(<String, Object?>{
      'keySystem': keySystem,
      'initDataHex': initDataHex,
      'initDataType': initDataType,
      'mime': mime,
      'sessionType': sessionType,
      'sessionId': sessionId,
      'createSession': true,
    });
    if (openSessionError != null) throw openSessionError!;
    return NativeCdmSession(
      sessionId: _sessionIdFor(sessionId),
      keySystem: normalizeNativeCdmKeySystem(keySystem),
      sessionType: sessionType,
      mime: mime,
    );
  }

  @override
  Future<NativeCdmKeyRequest> generateRequest({
    required String sessionId,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String keyType = '',
    Object? scope,
    String? scopeHex,
  }) async {
    generateRequestCalls.add(<String, Object?>{
      'sessionId': sessionId,
      'keyType': keyType,
    });
    return NativeCdmKeyRequest(
      sessionId: sessionId,
      requestHex: '0a0b',
      requestBytes: Uint8List.fromList(<int>[10, 11]),
    );
  }

  @override
  Future<NativeCdmLicenseResult> updateLicense({
    required String sessionId,
    Object? response,
    String? responseHex,
    String? operationName,
  }) async {
    updateLicenseCalls.add(<String, Object?>{
      'sessionId': sessionId,
      'responseHex': responseHex,
    });
    if (updateLicenseError != null) throw updateLicenseError!;
    return NativeCdmLicenseResult(
      sessionId: sessionId,
      ok: true,
      keySetIdHex: updateKeySetId,
      keyStatuses: Map<String, String>.from(keyStatuses),
      keys: <Map<String, Object?>>[
        for (final entry in keyStatuses.entries)
          <String, Object?>{'keyIdHex': entry.key, 'status': entry.value},
      ],
    );
  }

  @override
  Future<NativeCdmKeyStatus> getKeyStatus(String sessionId) async {
    getKeyStatusCalls.add(sessionId);
    return NativeCdmKeyStatus(
      sessionId: sessionId,
      statuses: Map<String, String>.from(keyStatuses),
      keys: <Map<String, Object?>>[
        for (final entry in keyStatuses.entries)
          <String, Object?>{'keyIdHex': entry.key, 'status': entry.value},
      ],
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closeSessionCalls.add(sessionId);
  }

  @override
  Future<void> release() async {}

  @override
  Future<void> dispose() async {
    if (!_events.isClosed) await _events.close();
    await super.dispose();
  }
}

NativeCdmCapabilities _probe({bool available = true}) {
  return NativeCdmCapabilities.fromMap(<String, Object?>{
    'platform': 'android',
    'backend': 'android_mediadrm',
    'available': available,
    'platformDetected': true,
    'platformCdm': available,
    'supportsPlatformCdm': available,
    'keySystems': available ? <String>[kCdmKeySystemWidevine] : <String>[],
    'systems': available
        ? <String, Object?>{
            kCdmKeySystemWidevine: <String, Object?>{'available': true},
          }
        : <String, Object?>{},
    'supportsExternalKeys': true,
    'externalKeyFallback': true,
    'supportsEncryptedMse': true,
    'notes': available ? 'mock persistent native CDM' : 'unavailable',
  });
}

NativePlatformCdmAdapter _nativeAdapter(
  NativeCdmChannel channel,
  PersistentLicenseStore store,
) {
  return PlatformCdmRegistry.androidAdapter(
    platform: 'android',
    environment: const <String, String>{},
    nativeProbe: _probe(),
    channel: channel,
    licenseStore: store,
  );
}

Map<String, dynamic> _generateRequest({
  required int id,
  required String sessionId,
  String keySystem = 'com.widevine.alpha',
  String initDataHex = _kid,
  String sessionType = 'persistent-license',
}) {
  return <String, dynamic>{
    'id': id,
    'type': 'generateRequest',
    'keySystem': keySystem,
    'sessionId': sessionId,
    'initDataType': 'keyids',
    'initDataHex': initDataHex,
    'sessionType': sessionType,
    'dataHex': '',
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PlatformCdmRegistry.resetForTesting();
  });

  tearDown(() {
    PlatformCdmRegistry.resetForTesting();
  });

  group('StoredLicense model', () {
    test('JSON roundtrip, schema version, policy and opaque base64', () {
      final issued = DateTime.utc(2026, 1, 2, 3, 4, 5);
      final expires = DateTime.utc(2026, 2, 1);
      final license = StoredLicense(
        id: 'lic-1',
        keySystem: 'fairplay',
        sessionId: 'sess-1',
        keySetId: 'ks-1',
        serverUrl: 'https://lic.example:8443/fps/license',
        licenseType: 'persistent-license',
        keys: const <StoredKey>[
          StoredKey(kid: _kid, key: _key, iv: '00112233445566778899aabbccddeeff'),
          StoredKey(kid: _kid2, key: _key2, type: 'content'),
        ],
        policy: StoredLicensePolicy(
          expiresAt: expires,
          licenseDuration: const Duration(hours: 12),
          playbackDuration: const Duration(hours: 2),
          renewalDelay: const Duration(minutes: 30),
          outputProtection: 'HDCP-1',
          persistable: true,
          extra: const <String, dynamic>{'provider': 'mock'},
        ),
        issuedAt: issued,
        metadata: const <String, dynamic>{
          'assetId': 'asset-1',
          'nested': <String, dynamic>{'a': 1},
        },
        opaqueLicense: Uint8List.fromList(<int>[1, 2, 3, 4]),
      );

      expect(license.keySystem, 'com.apple.fps');
      expect(license.licenseType, StoredLicense.licenseTypePersistent);
      expect(license.origin, 'https://lic.example:8443');
      expect(license.expiresAt, expires);
      expect(license.isUsable(issued.add(const Duration(minutes: 30))), isTrue);
      expect(license.isUsable(expires.add(const Duration(seconds: 1))), isFalse);
      expect(license.playbackExpiresAt,
          issued.add(const Duration(hours: 2)));

      final json = license.toJson();
      expect(json['schemaVersion'], persistentLicenseSchemaVersion);
      final decoded = StoredLicense.fromJson(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(json)) as Map),
      );
      expect(decoded.id, 'lic-1');
      expect(decoded.keySystem, 'com.apple.fps');
      expect(decoded.sessionId, 'sess-1');
      expect(decoded.keySetId, 'ks-1');
      expect(decoded.serverUrl, 'https://lic.example:8443/fps/license');
      expect(decoded.origin, 'https://lic.example:8443');
      expect(decoded.licenseType, 'persistent');
      expect(decoded.keys, hasLength(2));
      expect(decoded.keys.first.kid, _kid);
      expect(decoded.keys.first.key, _key);
      expect(decoded.keys.first.iv, '00112233445566778899aabbccddeeff');
      expect(decoded.keys[1].type, 'CONTENT');
      expect(decoded.policy.expiresAt, expires);
      expect(decoded.policy.licenseDuration, const Duration(hours: 12));
      expect(decoded.policy.playbackDuration, const Duration(hours: 2));
      expect(decoded.policy.renewalDelay, const Duration(minutes: 30));
      expect(decoded.policy.outputProtection, 'HDCP-1');
      expect(decoded.policy.persistable, isTrue);
      expect(decoded.policy.extra['provider'], 'mock');
      expect(decoded.issuedAt, issued);
      expect(decoded.metadata['assetId'], 'asset-1');
      expect(decoded.opaqueLicense, <int>[1, 2, 3, 4]);
      expect(decoded.opaqueLicenseBase64, base64Encode(<int>[1, 2, 3, 4]));

      // Derived expiration from issuedAt + licenseDuration.
      final derived = StoredLicense(
        id: 'derived',
        keySystem: 'com.microsoft.playready',
        issuedAt: issued,
        licenseType: 'temporary',
        policy: const StoredLicensePolicy(
          licenseDuration: Duration(hours: 1),
        ),
      );
      expect(derived.licenseType, 'temporary');
      expect(derived.expiresAt, issued.add(const Duration(hours: 1)));
      expect(derived.isExpired(issued.add(const Duration(minutes: 30))), isFalse);
      expect(derived.isExpired(issued.add(const Duration(hours: 2))), isTrue);

      // Unsupported schema version fails safely.
      final bad = Map<String, dynamic>.from(json)..['schemaVersion'] = 99;
      expect(() => StoredLicense.fromJson(bad), throwsFormatException);
    });
  });

  group('PersistentLicenseStore memory backend', () {
    test('multi key-system/origin lookup, usage, revocation and clear',
        () async {
      final now = DateTime.utc(2026, 3, 1, 12);
      final backend = MemoryLicenseStoreBackend();
      final store = PersistentLicenseStore(
        backend: backend,
        clock: () => now,
      );
      await store.init();

      final wv = _license(
        id: 'wv-a',
        sessionId: 'sess-wv',
        serverUrl: 'https://a.example:8443/wv/license',
        keys: const <StoredKey>[StoredKey(kid: _kid, key: _key)],
        expiresAt: now.add(const Duration(hours: 2)),
      );
      final fp = _license(
        id: 'fp-b',
        keySystem: 'fairplay',
        sessionId: 'sess-fp',
        serverUrl: 'https://b.example/fps',
        keys: const <StoredKey>[StoredKey(kid: _kid2, key: _key2)],
        expiresAt: now.add(const Duration(hours: 2)),
      );
      final pr = _license(
        id: 'pr-c',
        keySystem: 'playready',
        sessionId: 'sess-pr',
        serverUrl: 'https://b.example/playready',
        expiresAt: now.add(const Duration(hours: 2)),
        metadata: const <String, dynamic>{'keyIds': <String>[_kid]},
      );
      await Future.wait(<Future<StoredLicense>>[
        store.save(wv),
        store.save(fp),
        store.save(pr),
      ]);
      await store.flush();

      expect(store.length, 3);
      expect(store.writeCount, greaterThanOrEqualTo(3));
      final rawDoc = jsonDecode(backend.data!) as Map<String, dynamic>;
      expect(rawDoc['schemaVersion'], persistentLicenseSchemaVersion);
      expect((rawDoc['licenses'] as List), hasLength(3));

      expect((await store.findByKeySystem('fairplay')).single.id, 'fp-b');
      expect(
        (await store.findByOrigin('https://a.example:8443')).single.id,
        'wv-a',
      );
      expect(
        (await store.findByOrigin('https://b.example')).map((l) => l.id),
        containsAll(<String>['fp-b', 'pr-c']),
      );
      expect(
        (await store.findByOrigin('https://b.example',
                keySystem: 'com.microsoft.playready'))
            .single
            .id,
        'pr-c',
      );
      expect(
        (await store.findBySession(
          keySystem: 'widevine',
          sessionId: 'sess-wv',
        ))
            ?.id,
        'wv-a',
      );
      expect(
        await store.findBySession(
          keySystem: 'widevine',
          sessionId: 'sess-unknown',
        ),
        isNull,
      );
      // Match by requested KID when the session id differs.
      expect(
        (await store.findMatching(
          keySystem: 'com.widevine.alpha',
          sessionId: 'new-session',
          keyIds: const <String>[_kid],
        ))
            ?.id,
        'wv-a',
      );
      expect(
        await store.findMatching(
          keySystem: 'com.widevine.alpha',
          sessionId: 'new-session',
          keyIds: const <String>[
            '99999999999999999999999999999999',
          ],
        ),
        isNull,
      );

      final used = await store.markUsed('wv-a');
      expect(used, isNotNull);
      expect(used!.usageCount, 1);
      expect(used.lastUsedAt, now);

      final revoked = await store.revoke('wv-a', reason: 'superseded');
      expect(revoked, isNotNull);
      expect(revoked!.isRevoked, isTrue);
      expect(revoked.status, storedLicenseStatusRevoked);
      expect(revoked.revocationReason, 'superseded');
      expect(await store.get('wv-a'), isNotNull);
      expect(await store.findBySession(
        keySystem: 'widevine',
        sessionId: 'sess-wv',
      ), isNull);
      expect(
        await store.list(includeRevoked: false),
        hasLength(2),
      );

      expect(await store.remove('fp-b'), isTrue);
      expect(await store.remove('fp-b'), isFalse);
      expect(store.length, 2);
      await store.clear();
      expect(store.length, 0);
      expect((await store.list()), isEmpty);
      await store.close();
    });

    test('expiration, renewal, revocation and prune behaviour', () async {
      final now = DateTime.utc(2026, 4, 1, 0, 0, 0);
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        clock: () => now,
      );
      await store.init();

      final expired = _license(
        id: 'expired',
        sessionId: 's-exp',
        expiresAt: now.subtract(const Duration(seconds: 1)),
        policy: const StoredLicensePolicy(renewalDelay: Duration(hours: 1)),
        keys: const <StoredKey>[StoredKey(kid: _kid, key: _key)],
      );
      final active = _license(
        id: 'active',
        sessionId: 's-active',
        issuedAt: now,
        expiresAt: now.add(const Duration(minutes: 10)),
        policy: const StoredLicensePolicy(renewalDelay: Duration(seconds: 1)),
        keys: const <StoredKey>[StoredKey(kid: _kid2, key: _key2)],
      );
      final liveRevoked = _license(
        id: 'revoked',
        sessionId: 's-revoked',
        expiresAt: now.add(const Duration(hours: 1)),
      );
      await store.save(expired);
      await store.save(active);
      await store.save(liveRevoked);
      await store.revoke('revoked', reason: 'user');

      expect(await store.get('expired'), isNotNull);
      expect((await store.get('expired'))!.isUsable(now), isFalse);
      expect((await store.list(usable: true)).map((l) => l.id), ['active']);
      expect(
        await store.findBySession(
          keySystem: 'com.widevine.alpha',
          sessionId: 's-exp',
        ),
        isNull,
      );
      expect(
        (await store.findBySession(
          keySystem: 'com.widevine.alpha',
          sessionId: 's-exp',
          usableOnly: false,
        ))
            ?.id,
        'expired',
      );
      expect(await store.findUsable(keySystem: 'widevine'), hasLength(1));

      // Active license with renewal delay elapsed needs renewal but is usable.
      final activeLic = (await store.get('active'))!;
      expect(activeLic.isUsable(now), isTrue);
      expect(activeLic.needsRenewal(now), isFalse);
      expect(activeLic.needsRenewal(now.add(const Duration(seconds: 2))), isTrue);
      expect(activeLic.needsRenewal(now, const Duration(seconds: 2)), isFalse);
      expect(
        activeLic.needsRenewal(
          now.add(const Duration(minutes: 9)),
          const Duration(minutes: 2),
        ),
        isTrue,
      );

      // Renewal clears revocation and expired status, increments counter.
      final renewed = await store.renew(
        'revoked',
        keys: const <StoredKey>[
          StoredKey(kid: _kid, key: _key2, iv: 'aa'),
        ],
        expiresAt: now.add(const Duration(hours: 3)),
        metadata: const <String, dynamic>{'renewedBy': 'test'},
      );
      expect(renewed, isNotNull);
      expect(renewed!.isUsable(now), isTrue);
      expect(renewed.renewalCount, 1);
      expect(renewed.revokedAt, isNull);
      expect(renewed.revocationReason, isNull);
      expect(renewed.status, storedLicenseStatusActive);
      expect(renewed.keys.single.key, _key2);
      expect(renewed.expiresAt, now.add(const Duration(hours: 3)));
      expect(renewed.metadata['renewedBy'], 'test');

      final pruned = await store.pruneExpired(now: now);
      expect(pruned, 1);
      expect(await store.get('expired'), isNull);
      expect(await store.get('active'), isNotNull);
      expect(await store.get('revoked'), isNotNull);

      await store.revoke('active', reason: 'test');
      final prunedRevoked = await store.prune(now: now, removeRevoked: true);
      expect(prunedRevoked, 1);
      expect(await store.get('active'), isNull);
    });
  });

  group('PersistentLicenseStore file backend', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('drm_store_test_');
    });

    tearDown(() {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('atomic write, flush, debounce cancellation and 0600 permissions',
        () async {
      final path = '${tempDir.path}/licenses.json';
      final license = _license(
        id: 'file-1',
        sessionId: 'file-session',
        keys: const <StoredKey>[StoredKey(kid: _kid, key: _key)],
        opaqueLicense: Uint8List.fromList(<int>[9, 8, 7]),
      );

      // Debounced write is cancelled by close(flush: false).
      final debounced = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(path),
        writeDebounce: const Duration(milliseconds: 80),
      );
      await debounced.save(license);
      expect(File(path).existsSync(), isFalse);
      expect(debounced.hasPendingWrites, isTrue);
      await debounced.close(flush: false);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(File(path).existsSync(), isFalse);

      // save + flush persists atomically with no temp leftovers.
      final store = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(path),
        writeDebounce: const Duration(milliseconds: 80),
      );
      await store.save(license);
      await store.flush();
      expect(store.hasPendingWrites, isFalse);
      expect(File(path).existsSync(), isTrue);
      final doc = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
      expect(doc['schemaVersion'], persistentLicenseSchemaVersion);
      expect((doc['licenses'] as List), hasLength(1));
      final leftovers = tempDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.tmp.'))
          .toList();
      expect(leftovers, isEmpty);

      if (!Platform.isWindows) {
        var result = Process.runSync('stat', <String>['-c', '%a', path]);
        if (result.exitCode != 0) {
          result = Process.runSync('stat', <String>['-f', '%Lp', path]);
        }
        expect(result.exitCode, 0);
        expect((result.stdout as String).trim(), '600');
      }

      // cancelPendingWrite prevents a scheduled debounce write.
      final cancelStore = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(path),
        writeDebounce: const Duration(milliseconds: 60),
      );
      await cancelStore.save(_license(id: 'cancel-me', sessionId: 'c'));
      await cancelStore.cancelPendingWrite();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final afterCancel = jsonDecode(File(path).readAsStringSync()) as Map;
      expect((afterCancel['licenses'] as List), hasLength(1));
      await cancelStore.close(flush: false);
      await store.close();
    });

    test('concurrent writes serialize without corruption or lost entries',
        () async {
      final path = '${tempDir.path}/concurrent.json';
      final store = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(path),
      );
      await store.init();
      final futures = <Future<StoredLicense>>[];
      for (var i = 0; i < 24; i++) {
        futures.add(store.save(_license(
          id: 'lic-$i',
          sessionId: 's-$i',
          keys: <StoredKey>[
            StoredKey(
              kid: i.toRadixString(16).padLeft(32, '0'),
              key: _key,
            ),
          ],
          metadata: <String, dynamic>{'index': i},
        )));
      }
      await Future.wait(futures);
      await store.flush();
      await store.close();

      final reloaded = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(path),
      );
      await reloaded.init();
      final all = await reloaded.list();
      expect(all, hasLength(24));
      expect(all.map((l) => l.id).toSet().length, 24);
      expect(reloaded.lastQuarantinePath, isNull);
      await reloaded.close();
    });

    test('corrupted file is quarantined/recovered; bad schema quarantined',
        () async {
      final path = '${tempDir.path}/corrupt.json';
      const corrupt = '{"schemaVersion":1,"licenses":[{"id":';
      File(path).writeAsStringSync(corrupt);
      final store = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(path),
      );
      await store.init();
      expect(await store.list(), isEmpty);
      expect(store.lastRecoveryError, contains('Corrupt license store'));
      expect(store.lastQuarantinePath, isNotNull);
      final quarantined = File(store.lastQuarantinePath!);
      expect(quarantined.existsSync(), isTrue);
      expect(quarantined.readAsStringSync(), corrupt);
      // Primary path recovered to a fresh valid document.
      final recovered = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
      expect(recovered['schemaVersion'], persistentLicenseSchemaVersion);
      expect(recovered['licenses'], isEmpty);
      await store.close();

      // Unsupported schema version is quarantined as well.
      final schemaPath = '${tempDir.path}/schema.json';
      File(schemaPath).writeAsStringSync(jsonEncode(<String, dynamic>{
        'schemaVersion': 99,
        'licenses': <dynamic>[],
      }));
      final schemaStore = PersistentLicenseStore(
        backend: FileLicenseStoreBackend(schemaPath),
      );
      await schemaStore.init();
      expect(schemaStore.lastRecoveryError, contains('schemaVersion'));
      expect(schemaStore.lastQuarantinePath, isNotNull);
      await schemaStore.close();
    });
  });

  group('PersistentLicenseStore limits, rotation and schema persistence', () {
    test('entry/opaque/size caps reject writes without corrupting state',
        () async {
      final backend = MemoryLicenseStoreBackend();
      final store = PersistentLicenseStore(
        backend: backend,
        maxEntries: 2,
        maxOpaqueLicenseBytes: 8,
        maxTotalBytes: 4096,
      );
      await store.init();
      await store.save(_license(id: 'a', sessionId: 'a'));
      await store.save(_license(id: 'b', sessionId: 'b'));
      await expectLater(
        store.save(_license(id: 'c', sessionId: 'c')),
        throwsA(isA<LicenseStoreLimitException>()),
      );
      expect(store.length, 2);
      expect((await store.list()).map((l) => l.id), ['a', 'b']);

      await expectLater(
        store.save(_license(
          id: 'a',
          sessionId: 'a',
          opaqueLicense: Uint8List(9),
        )),
        throwsA(isA<LicenseStoreLimitException>()),
      );
      expect((await store.get('a'))!.opaqueLicense, isNull);

      final small = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
        maxTotalBytes: 320,
      );
      await small.init();
      await expectLater(
        small.save(_license(
          id: 'big',
          sessionId: 'big',
          metadata: <String, dynamic>{'blob': 'x' * 600},
        )),
        throwsA(isA<LicenseStoreLimitException>()),
      );
      expect(await small.get('big'), isNull);
      await small.close();
      await store.close();
    });

    test('key rotation merge/replace, renewal update and persistence roundtrip',
        () async {
      final backend = MemoryLicenseStoreBackend();
      final store = PersistentLicenseStore(backend: backend);
      await store.init();
      await store.save(_license(
        id: 'rot',
        sessionId: 'rot-session',
        serverUrl: 'https://rot.example/license',
        keys: const <StoredKey>[
          StoredKey(kid: _kid, key: _key, iv: '0011'),
          StoredKey(kid: _kid2, key: _key2),
        ],
        metadata: const <String, dynamic>{'initial': true},
      ));

      final rotated = await store.updateKeys(
        'rot',
        const <StoredKey>[
          StoredKey(kid: _kid, key: _key2, iv: '2233'),
          StoredKey(
            kid: '22223333444455556666777788889999',
            key: '1234567890abcdef1234567890abcdef',
          ),
        ],
      );
      expect(rotated, isNotNull);
      expect(rotated!.keys, hasLength(3));
      final replaced = rotated.keys.firstWhere((k) => k.kid == _kid);
      expect(replaced.key, _key2);
      expect(replaced.iv, '2233');
      expect(rotated.keys.any((k) => k.kid == _kid2), isTrue);

      final replacedAll = await store.updateKeys(
        'rot',
        const <StoredKey>[StoredKey(kid: _kid2, key: _key2)],
        replaceAll: true,
        opaqueLicense: Uint8List.fromList(<int>[7, 7]),
        expiresAt: DateTime.utc(2030, 1, 1),
        metadata: const <String, dynamic>{'rotated': 'all'},
      );
      expect(replacedAll!.keys, hasLength(1));
      expect(replacedAll.keys.single.kid, _kid2);
      expect(replacedAll.opaqueLicense, <int>[7, 7]);
      expect(replacedAll.expiresAt, DateTime.utc(2030, 1, 1));
      expect(replacedAll.metadata['initial'], isTrue);
      expect(replacedAll.metadata['rotated'], 'all');
      await store.close();

      final reloaded = PersistentLicenseStore(backend: backend);
      await reloaded.init();
      final loaded = await reloaded.get('rot');
      expect(loaded, isNotNull);
      expect(loaded!.keys.single.kid, _kid2);
      expect(loaded.opaqueLicense, <int>[7, 7]);
      expect(loaded.metadata['rotated'], 'all');
      await reloaded.close();
    });

    test('memory backend corrupt data quarantine + recovery', () async {
      final backend = MemoryLicenseStoreBackend()..data = '{not json';
      final store = PersistentLicenseStore(backend: backend);
      await store.init();
      expect(await store.list(), isEmpty);
      expect(backend.quarantined, hasLength(1));
      expect(backend.quarantined.single, '{not json');
      expect(jsonDecode(backend.data!)['licenses'], isEmpty);
      await store.close();
    });
  });

  group('FairPlay/PlayReady persistent codec adapters', () {
    test('FairPlay CKC-derived keys store/reload with metadata', () async {
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
      );
      final adapter = FairPlayPersistentLicenseAdapter(
        store,
        defaultServerUrl: 'https://fp.example/license',
      );
      final keyBytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final kidHex = emeBytesToHex(keyBytes);
      final contentIv = Uint8List.fromList(List<int>.filled(16, 0x99));
      final r1 = Uint8List.fromList(List<int>.filled(44, 0x61));
      final antiReplay =
          Uint8List.fromList(List<int>.generate(16, (i) => i + 5));
      final sessionKey =
          Uint8List.fromList(List<int>.generate(16, (i) => 0x70 + i));
      final ckcIv = Uint8List.fromList(List<int>.generate(16, (i) => i + 9));
      final ckc = buildSyntheticFairPlayCkc(
        contentKey: keyBytes,
        contentIv: contentIv,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        ckcIv: ckcIv,
        includeDuration: true,
        leaseDurationSeconds: 3600,
      );
      final result = unwrapFairPlayCkc(
        ckc,
        r1: r1,
        antiReplaySeed: antiReplay,
        sessionKey: sessionKey,
        kid: kidHex,
      );
      final stored = await adapter.storeCkcResult(
        result,
        sessionId: 'fp-session',
        assetId: 'asset-1',
        ckcBytes: ckc,
        expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      expect(stored.keySystem, 'com.apple.fps');
      expect(stored.licenseType, 'persistent');
      expect(stored.keys.single.kid, kidHex);
      expect(stored.keys.single.key, emeBytesToHex(keyBytes));
      expect(stored.keys.single.iv, emeBytesToHex(contentIv));
      expect(stored.opaqueLicense, ckc);
      expect(stored.metadata['format'], 'fairplay-ckc');
      expect(stored.metadata['assetId'], 'asset-1');
      expect(stored.metadata['hasEncryptedCk'], isTrue);
      expect(stored.origin, 'https://fp.example');

      final keys = await adapter.reloadKeys(sessionId: 'fp-session');
      expect(keys, hasLength(1));
      expect(keys.single.kid, kidHex);
      expect(keys.single.key, emeBytesToHex(keyBytes));
      expect(keys.single.type, 'CONTENT');
      final byKid = await adapter.reloadKeys(kid: kidHex);
      expect(byKid, hasLength(1));
      expect(await adapter.reloadKeys(sessionId: 'missing'), isEmpty);
      await store.close();
    });

    test('PlayReady SOAP clear-key license store/reload with expiration',
        () async {
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
      );
      final adapter = PlayReadyPersistentLicenseAdapter(
        store,
        defaultServerUrl: 'https://pr.example/license',
      );
      final jsonPayload = Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
        'keys': <Map<String, dynamic>>[
          <String, dynamic>{'kid': _kid, 'key': _key, 'type': 'CONTENT'},
        ],
        'expiration': '2030-05-01T12:00:00Z',
      })));
      final responseXml = buildPlayReadySoapResponse(
        licenses: <Uint8List>[jsonPayload],
        transactionId: 'tx-123',
        licenseNonce: 'nonce-abc',
        responseId: 'rid-456',
        expiration: DateTime.utc(2031, 1, 1),
      );
      final soap = PlayReadySoapResponse.parse(responseXml);
      final stored = await adapter.storeSoapResponse(
        soap,
        sessionId: 'pr-session',
      );
      expect(stored.keySystem, 'com.microsoft.playready');
      expect(stored.keys.single.kid, _kid);
      expect(stored.keys.single.key, _key);
      expect(stored.policy.expiresAt, DateTime.utc(2030, 5, 1, 12));
      expect(stored.opaqueLicense, jsonPayload);
      expect(stored.metadata['format'], 'playready-soap');
      expect(stored.metadata['transactionId'], 'tx-123');
      expect(stored.metadata['licenseNonce'], 'nonce-abc');
      expect(stored.metadata['responseId'], 'rid-456');
      expect(stored.metadata['sealedCdmDetected'], isFalse);
      expect(stored.origin, 'https://pr.example');

      final keys = await adapter.reloadKeys(sessionId: 'pr-session');
      expect(keys.single.kid, _kid);
      expect(keys.single.key, _key);
      final byKid = await adapter.reloadKeys(kid: _kid);
      expect(byKid, hasLength(1));

      // Sealed-only SOAP response is stored honestly with no fabricated keys.
      final xmr = Uint8List.fromList(<int>[0x58, 0x4d, 0x52, 0x00, 1, 2, 3]);
      final sealedXml = buildPlayReadySoapResponse(
        licenses: <Uint8List>[xmr],
        transactionId: 'tx-sealed',
      );
      final sealed = await adapter.storeSoapResponse(
        PlayReadySoapResponse.parse(sealedXml),
        sessionId: 'pr-sealed',
      );
      expect(sealed.keys, isEmpty);
      expect(sealed.metadata['sealedCdmDetected'], isTrue);
      expect(await adapter.reloadKeys(sessionId: 'pr-sealed'), isEmpty);
      await store.close();
    });
  });

  group('EME bridge + native CDM persistent integration', () {
    test(
        'persistent generateRequest saves license, load/generateRequest restores session+keys, update renews, remove deletes',
        () async {
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
      );
      await store.init();
      final channel = _FakeNativeChannel();
      channel.sessionIdBuilder = (requested) => 'native-$requested';
      channel.keyStatuses = <String, String>{_kid: 'usable'};
      channel.updateKeySetId = 'keyset-1';
      addTearDown(channel.dispose);

      final engine = _FakeEngine()..queueAddSourceBuffer();
      final controller = _FakeController();
      final adapter = _nativeAdapter(channel, store);
      final licensePolicy = StoredLicensePolicy(
        expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        renewalDelay: Duration.zero,
      );
      var responderCalls = 0;
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: adapter,
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            controller,
        onLicenseRequest: (req) async {
          responderCalls++;
          return EmeLicenseResponse(
            licenseHex: 'deadbeef',
            keys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
            status: 'usable',
            serverUrl: 'https://lic.example/wv',
            licensePolicy: licensePolicy,
            keySetId: 'keyset-1',
          );
        },
      );
      addTearDown(bridge.dispose);

      engine.queueEmeRequest(_generateRequest(id: 1, sessionId: 'persist-s'));
      await bridge.pumpOnce();
      expect(responderCalls, 1);
      expect(engine.emeErrors, isEmpty);
      expect(controller.addKeyCalls, hasLength(1));
      expect(controller.addKeyCalls.single['kid'], _kid);
      expect(bridge.status.backend, EmeCdmBackend.native);
      expect(bridge.status.persistentSessionId, 'keyset-1');
      expect(bridge.status.persistentLicenseId, isNotEmpty);

      final saved = await store.list();
      expect(saved, hasLength(1));
      final lic = saved.single;
      expect(lic.keySystem, 'com.widevine.alpha');
      expect(lic.sessionId, 'persist-s');
      expect(lic.keySetId, 'keyset-1');
      expect(lic.licenseType, 'persistent');
      expect(lic.keys.single.kid, _kid);
      expect(lic.keys.single.key, _key);
      expect(lic.opaqueLicense, <int>[0xde, 0xad, 0xbe, 0xef]);
      expect(lic.serverUrl, 'https://lic.example/wv');
      expect(lic.origin, 'https://lic.example');
      expect(lic.renewalCount, 0);
      expect(lic.metadata['nativeSessionId'], 'native-persist-s');
      expect(lic.metadata['keyStatuses'][_kid], 'usable');

      // A fresh bridge with a throwing responder must restore from the store.
      final engine2 = _FakeEngine()..queueAddSourceBuffer();
      final controller2 = _FakeController();
      final bridge2 = EmeMsePlaybackBridge(
        engine: engine2,
        cdmAdapter: adapter,
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            controller2,
        onLicenseRequest: (req) async {
          fail('Stored persistent license should be reused without a license request');
        },
      );
      addTearDown(bridge2.dispose);
      engine2.queueEmeRequest(_generateRequest(id: 2, sessionId: 'persist-s'));
      await bridge2.pumpOnce();
      expect(engine2.emeErrors, isEmpty);
      expect(engine2.emeLicenses.single['license'], 'deadbeef');
      expect(controller2.addKeyCalls.single['kid'], _kid);
      expect(controller2.addKeyCalls.single['key'], _key);
      expect(bridge2.status.backend, EmeCdmBackend.native);
      expect(bridge2.status.persistentSessionId, 'keyset-1');
      expect(bridge2.status.hasUsableKeys, isTrue);
      // Renewal-due stored license emits a license-renewal host message.
      expect(
        engine2.messages.any((m) => m['type'] == 'license-renewal'),
        isTrue,
      );
      // Native load hook requested the persisted key set id.
      expect(
        channel.openSessionCalls.any((c) =>
            c['sessionId'] == 'keyset-1' &&
            c['sessionType'] == 'persistent-license'),
        isTrue,
      );
      // Usage tracking incremented.
      expect((await store.get(lic.id))!.usageCount, greaterThanOrEqualTo(1));

      // Native key status expiration updates stored license status.
      channel.emitEvent(const NativeCdmEvent(
        type: 'keyStatus',
        sessionId: 'native-keyset-1',
        keyIdHex: _kid,
        status: 'expired',
      ));
      // Poll until the async store update lands.
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (true) {
        final current = await store.get(lic.id);
        if (current?.status == storedLicenseStatusExpired) break;
        if (DateTime.now().isAfter(deadline)) {
          fail('stored license status was not updated to expired');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      // update() forwards license bytes to native session, renews stored
      // license material/status and resets expiry revocation.
      engine2.queueEmeRequest(<String, dynamic>{
        'id': 3,
        'type': 'update',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'persist-s',
        'sessionType': 'persistent-license',
        'dataHex': 'cafebabe',
      });
      await bridge2.pumpOnce();
      expect(engine2.emeLicenses.last['id'], 3);
      expect(engine2.emeLicenses.last['license'], 'cafebabe');
      final renewed = await store.get(lic.id);
      expect(renewed, isNotNull);
      expect(renewed!.status, storedLicenseStatusActive);
      expect(renewed.opaqueLicense, <int>[0xca, 0xfe, 0xba, 0xbe]);
      expect(renewed.renewalCount, 1);
      expect(renewed.keys.single.kid, _kid);
      expect(renewed.metadata['keyStatuses'][_kid], 'usable');

      // remove() deletes the stored license and closes the native session.
      engine2.queueEmeRequest(<String, dynamic>{
        'id': 4,
        'type': 'remove',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'persist-s',
        'sessionType': 'persistent-license',
      });
      await bridge2.pumpOnce();
      expect(await store.list(), isEmpty);
      expect(channel.closeSessionCalls, isNotEmpty);
      expect(bridge2.status.state, 'closed');
    });

    test('native adapter direct load/update/persistentSessionIds/remove hooks',
        () async {
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
      );
      await store.init();
      final channel = _FakeNativeChannel();
      channel.sessionIdBuilder = (requested) => 'native-$requested';
      channel.keyStatuses = <String, String>{_kid: 'usable'};
      channel.updateKeySetId = 'ks-direct';
      addTearDown(channel.dispose);
      final adapter = _nativeAdapter(channel, store);

      final session = await adapter.openOrCreateSession(
        keySystem: 'com.widevine.alpha',
        sessionType: 'persistent-license',
        sessionId: 'direct-s',
      );
      expect(session.sessionId, 'native-direct-s');
      await adapter.updateLicense(
        sessionId: session.sessionId,
        responseHex: '010203',
      );
      final stored = await store.list();
      expect(stored, hasLength(1));
      expect(stored.single.sessionId, 'direct-s');
      expect(stored.single.keySetId, 'ks-direct');
      expect(stored.single.opaqueLicense, <int>[1, 2, 3]);
      expect(stored.single.metadata['nativeSessionId'], 'native-direct-s');
      expect(stored.single.metadata['keyStatuses'][_kid], 'usable');
      expect(
        await adapter.persistentSessionIds(keySystem: 'com.widevine.alpha'),
        <String>['ks-direct'],
      );
      expect(
        await adapter.isStoredLicenseUsable(
          keySystem: 'com.widevine.alpha',
          sessionId: 'direct-s',
        ),
        isTrue,
      );

      // Load hook reopens the persisted key-set id and touches usage.
      final loaded = await adapter.loadPersistentSession(
        keySystem: 'com.widevine.alpha',
        sessionId: 'direct-s',
      );
      expect(loaded, isNotNull);
      expect(loaded!.sessionId, 'native-ks-direct');
      expect((await store.get(stored.single.id))!.usageCount, 1);

      // Remove hook deletes the stored record and closes the native session.
      final removed = await adapter.removeSession(
        session.sessionId,
        keySystem: 'com.widevine.alpha',
        requestedSessionId: 'direct-s',
      );
      expect(removed, 1);
      expect(await store.list(), isEmpty);
      expect(channel.closeSessionCalls, contains(session.sessionId));
      expect(
        await adapter.isStoredLicenseUsable(
          keySystem: 'com.widevine.alpha',
          sessionId: 'direct-s',
        ),
        isFalse,
      );
    });

    test('external-key fallback still works and persists/reloads keys', () async {
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
      );
      await store.init();
      final engine = _FakeEngine()..queueAddSourceBuffer();
      final controller = _FakeController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(
          platform: 'linux',
          licenseStore: store,
        ),
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            controller,
        onLicenseRequest: (req) async => EmeLicenseResponse(
          licenseHex: 'abcd',
          keys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
          status: 'usable',
          serverUrl: 'https://fallback.example/license',
        ),
      );
      addTearDown(bridge.dispose);
      engine.queueEmeRequest(_generateRequest(id: 10, sessionId: 'ext-persist'));
      await bridge.pumpOnce();
      expect(engine.emeErrors, isEmpty);
      expect(controller.addKeyCalls.single['kid'], _kid);
      expect(bridge.status.backend, EmeCdmBackend.external);
      final stored = await store.list();
      expect(stored, hasLength(1));
      expect(stored.single.keys.single.key, _key);
      expect(stored.single.opaqueLicense, <int>[0xab, 0xcd]);

      final engine2 = _FakeEngine()..queueAddSourceBuffer();
      final controller2 = _FakeController();
      final bridge2 = EmeMsePlaybackBridge(
        engine: engine2,
        cdmAdapter: NoPlatformCdmAdapter(
          platform: 'linux',
          licenseStore: store,
        ),
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            controller2,
        onLicenseRequest: (req) async {
          fail('Stored external-key license should be reused');
        },
      );
      addTearDown(bridge2.dispose);
      engine2.queueEmeRequest(_generateRequest(id: 11, sessionId: 'ext-persist'));
      await bridge2.pumpOnce();
      expect(engine2.emeErrors, isEmpty);
      expect(engine2.emeLicenses.single['license'], 'abcd');
      expect(controller2.addKeyCalls.single['kid'], _kid);
      expect(controller2.addKeyCalls.single['key'], _key);
      expect(bridge2.status.backend, EmeCdmBackend.external);
      expect(bridge2.status.hasUsableKeys, isTrue);

      engine2.queueEmeRequest(<String, dynamic>{
        'id': 12,
        'type': 'remove',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'ext-persist',
        'sessionType': 'persistent-license',
      });
      await bridge2.pumpOnce();
      expect(await store.list(), isEmpty);
    });

    test('native UNSUPPORTED falls back to external keys and persists them',
        () async {
      final store = PersistentLicenseStore(
        backend: MemoryLicenseStoreBackend(),
      );
      await store.init();
      final channel = _FakeNativeChannel();
      channel.openSessionError = const NativeCdmException(
        operation: 'openSession',
        code: 'UNSUPPORTED',
        message: 'native CDM platform session not available',
        fallbackAvailable: true,
      );
      addTearDown(channel.dispose);
      final engine = _FakeEngine()..queueAddSourceBuffer();
      final controller = _FakeController();
      final adapter = _nativeAdapter(channel, store);
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: adapter,
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            controller,
        externalKeys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
        onLicenseRequest: (req) async => EmeLicenseResponse(
          licenseHex: 'feedface',
          status: 'usable',
        ),
      );
      addTearDown(bridge.dispose);
      engine.queueEmeRequest(_generateRequest(id: 20, sessionId: 'native-fb'));
      await bridge.pumpOnce();
      expect(engine.emeErrors, isEmpty);
      expect(controller.addKeyCalls.single['kid'], _kid);
      expect(controller.addKeyCalls.single['key'], _key);
      expect(bridge.status.backend, EmeCdmBackend.external);
      expect(bridge.status.fallbackUsed, isTrue);
      expect(bridge.status.fallbackReason, contains('UNSUPPORTED'));
      final stored = await store.list();
      expect(stored, hasLength(1));
      expect(stored.single.keys.single.kid, _kid);
      expect(stored.single.keys.single.key, _key);
      expect(stored.single.opaqueLicense, <int>[0xfe, 0xed, 0xfa, 0xce]);
      expect(stored.single.metadata['fallbackCode'], 'UNSUPPORTED');
    });
  });
}

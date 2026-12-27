import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/eme_mse_bridge.dart';
import 'package:rust_browser/media/media_capabilities.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/media/native_cdm_channel.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _kid2 = '11112222333344445555666677778888';
const String _key = '00112233445566778899aabbccddeeff';
const String _mime = 'video/mp4; codecs="avc1.42E01E"; encrypted';

class _FakeEngine {
  bool supportsEmeMseApis = true;
  final List<Map<String, dynamic>> mseRequests = [];
  final List<Map<String, dynamic>> mseChunks = [];
  final List<Map<String, dynamic>> emeRequests = [];
  final List<Map<String, dynamic>> mseEvents = [];
  final List<Map<String, dynamic>> emeLicenses = [];
  final List<Map<String, dynamic>> emeErrors = [];
  final List<Map<String, dynamic>> keyStatuses = [];
  final List<Map<String, dynamic>> messages = [];
  final List<String> keystoreChanges = [];
  int drainCalls = 0;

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

  String jsTakeMseChunks() {
    final out = jsonEncode(mseChunks);
    mseChunks.clear();
    return out;
  }

  int jsMseEvent(int mediaSourceId, int sourceBufferId, String kind,
      {String detail = ''}) {
    mseEvents.add(<String, dynamic>{
      'mediaSourceId': mediaSourceId,
      'sourceBufferId': sourceBufferId,
      'kind': kind,
      'detail': detail,
    });
    return 0;
  }

  String jsMseState(int mediaSourceId) => '{}';

  String jsDrainEmeRequests() {
    drainCalls++;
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
  bool failAddKey = false;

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
    if (failAddKey) {
      failAddKey = false;
      throw StateError('addKey failed');
    }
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
          channel: const MethodChannel('rust_browser/test_cdm_unused'),
          listenEvents: false,
        );

  final StreamController<NativeCdmEvent> _events =
      StreamController<NativeCdmEvent>.broadcast();
  final List<Map<String, Object?>> openSessionCalls = [];
  final List<Map<String, Object?>> createSessionCalls = [];
  final List<Map<String, Object?>> generateRequestCalls = [];
  final List<Map<String, Object?>> updateLicenseCalls = [];
  final List<String> getKeyStatusCalls = [];
  final List<String> closeSessionCalls = [];
  bool releaseCalled = false;

  String Function(String? requested)? sessionIdBuilder;
  NativeCdmException? openSessionError;
  NativeCdmException? createSessionError;
  NativeCdmException? generateRequestError;
  NativeCdmException? updateLicenseError;
  NativeCdmException? getKeyStatusError;
  NativeCdmException? closeSessionError;
  Map<String, String> keyStatuses = <String, String>{};
  String updateState = 'license-acquired';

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

  Map<String, Object?> _record(String keySystem, String? initDataHex,
      String initDataType, String mime, String sessionType, String? sessionId) {
    return <String, Object?>{
      'keySystem': keySystem,
      'initDataHex': initDataHex,
      'initDataType': initDataType,
      'mime': mime,
      'sessionType': sessionType,
      'sessionId': sessionId,
    };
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
    openSessionCalls.add(_record(keySystem, initDataHex, initDataType, mime,
        sessionType, sessionId));
    if (openSessionError != null) throw openSessionError!;
    final id = _sessionIdFor(sessionId);
    return NativeCdmSession(
      sessionId: id,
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
    createSessionCalls.add(_record(keySystem, initDataHex, initDataType, mime,
        sessionType, sessionId));
    if (createSessionError != null) throw createSessionError!;
    final id = _sessionIdFor(sessionId);
    return NativeCdmSession(
      sessionId: id,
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
      'initDataHex': initDataHex,
      'initDataType': initDataType,
      'mime': mime,
      'keyType': keyType,
    });
    if (generateRequestError != null) throw generateRequestError!;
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
      'operationName': operationName,
    });
    if (updateLicenseError != null) throw updateLicenseError!;
    return NativeCdmLicenseResult(
      sessionId: sessionId,
      ok: true,
      keyStatuses: Map<String, String>.from(keyStatuses),
      keys: <Map<String, Object?>>[
        for (final entry in keyStatuses.entries)
          <String, Object?>{'keyIdHex': entry.key, 'status': entry.value},
      ],
      state: updateState,
    );
  }

  @override
  Future<NativeCdmKeyStatus> getKeyStatus(String sessionId) async {
    getKeyStatusCalls.add(sessionId);
    if (getKeyStatusError != null) throw getKeyStatusError!;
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
    if (closeSessionError != null) throw closeSessionError!;
  }

  @override
  Future<void> release() async {
    releaseCalled = true;
  }

  @override
  Future<void> dispose() async {
    if (!_events.isClosed) await _events.close();
    await super.dispose();
  }
}

class _FakeTransport extends EmeLicenseTransport {
  _FakeTransport(this.response);
  final EmeLicenseResponse Function(EmeHostRequest request) response;
  final List<EmeHostRequest> requests = [];
  int closeCalls = 0;

  @override
  Future<EmeLicenseResponse> requestLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  }) async {
    requests.add(request);
    return response(request);
  }

  @override
  Future<void> close() async {
    closeCalls++;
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
    'notes': available ? 'mock native CDM' : 'mock native unavailable',
  });
}

NativePlatformCdmAdapter _nativeAdapter(
  NativeCdmChannel channel, {
  bool available = true,
}) {
  return PlatformCdmRegistry.androidAdapter(
    platform: 'android',
    environment: const <String, String>{},
    nativeProbe: _probe(available: available),
    channel: channel,
  );
}

Map<String, dynamic> _generateRequest({
  required int id,
  required String sessionId,
  String keySystem = 'com.widevine.alpha',
  String initDataHex = _kid,
  String sessionType = 'temporary',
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

class _RealHttpOverrides extends HttpOverrides {}

Future<void> _waitFor(bool Function() condition,
    {Duration timeout = const Duration(seconds: 2)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PlatformCdmRegistry.resetForTesting();
  });

  tearDown(() {
    PlatformCdmRegistry.resetForTesting();
  });

  test(
      'native license flow opens session, generates request, updates license, maps keys/status/messages and closes',
      () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.sessionIdBuilder = (requested) => 'native-${requested ?? '1'}';
    channel.keyStatuses = <String, String>{_kid: 'usable'};
    addTearDown(channel.dispose);
    final adapter = _nativeAdapter(channel);
    final controller = _FakeController();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: adapter,
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          controller,
      externalKeys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
      onLicenseRequest: (req) async => EmeLicenseResponse(
        licenseHex: 'deadbeef',
        status: 'usable',
        messages: <EmeHostMessage>[
          EmeHostMessage(
            type: 'license-renewal',
            bytes: Uint8List.fromList(<int>[1, 2]),
          ),
        ],
      ),
    );
    addTearDown(bridge.dispose);

    expect(bridge.listeningToNativeCdm, isTrue);
    expect(channel.hasEventListener, isTrue);
    engine.queueAddSourceBuffer();
    engine.queueEmeRequest(_generateRequest(id: 1, sessionId: 'eme-native-1'));
    await bridge.pumpOnce();

    expect(channel.openSessionCalls, hasLength(1));
    expect(channel.openSessionCalls.single['keySystem'],
        kCdmKeySystemWidevine);
    expect(channel.openSessionCalls.single['initDataHex'], _kid);
    expect(channel.generateRequestCalls.single['sessionId'],
        'native-eme-native-1');
    expect(
        channel.updateLicenseCalls.single['sessionId'], 'native-eme-native-1');
    expect(channel.updateLicenseCalls.single['responseHex'], 'deadbeef');
    expect(channel.getKeyStatusCalls, contains('native-eme-native-1'));

    expect(engine.emeLicenses.single['id'], 1);
    expect(engine.emeLicenses.single['license'], 'deadbeef');
    expect(controller.addKeyCalls, hasLength(1));
    expect(controller.addKeyCalls.single['kid'], _kid);
    expect(controller.addKeyCalls.single['key'], _key);
    expect(engine.keyStatuses.single['status'], 'usable');
    expect(engine.messages.single, <String, dynamic>{
      'sessionId': 'eme-native-1',
      'type': 'license-renewal',
      'message': '0102',
    });
    expect(engine.keystoreChanges, contains('eme-native-1'));

    final status = bridge.status;
    expect(status.backend, EmeCdmBackend.native);
    expect(status.hasNativeBackend, isTrue);
    expect(status.nativeSessionId, 'native-eme-native-1');
    expect(status.fallbackUsed, isFalse);
    expect(status.state, 'usable');
    expect(status.keyStatuses[_kid], 'usable');
    expect(status.hasUsableKeys, isTrue);
    expect(status.licenseCount, 1);
    expect(bridge.keyStatuses.last.backend, EmeCdmBackend.native);

    engine.queueEmeRequest(<String, dynamic>{
      'id': 2,
      'type': 'close',
      'keySystem': 'com.widevine.alpha',
      'sessionId': 'eme-native-1',
    });
    await bridge.pumpOnce();
    expect(channel.closeSessionCalls, contains('native-eme-native-1'));
    expect(bridge.status.state, 'closed');
    expect(bridge.status.keyStatuses[_kid], 'released');
  });

  test('licenseTransport is used for native session when callback absent, callback wins when both provided', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.keyStatuses = <String, String>{_kid: 'usable'};
    addTearDown(channel.dispose);
    final adapter = _nativeAdapter(channel);
    final transport = _FakeTransport(
      (req) => EmeLicenseResponse(licenseHex: '0a0b0c', status: 'usable'),
    );
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: adapter,
      licenseTransport: transport,
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          _FakeController(),
    );
    addTearDown(bridge.dispose);
    engine.queueEmeRequest(_generateRequest(id: 1, sessionId: 't1'));
    await bridge.pumpOnce();
    expect(transport.requests.single.sessionId, 't1');
    expect(channel.updateLicenseCalls.single['responseHex'], '0a0b0c');
    expect(bridge.status.backend, EmeCdmBackend.native);

    final engine2 = _FakeEngine();
    final channel2 = _FakeNativeChannel();
    channel2.keyStatuses = <String, String>{_kid: 'usable'};
    addTearDown(channel2.dispose);
    final transport2 = _FakeTransport(
      (req) => EmeLicenseResponse(licenseHex: 'badbad'),
    );
    var callbackCalls = 0;
    final bridge2 = EmeMsePlaybackBridge(
      engine: engine2,
      cdmAdapter: _nativeAdapter(channel2),
      licenseTransport: transport2,
      onLicenseRequest: (req) {
        callbackCalls++;
        return EmeLicenseResponse(licenseHex: '010203'); // sync callback
      },
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          _FakeController(),
    );
    addTearDown(bridge2.dispose);
    engine2.queueEmeRequest(_generateRequest(id: 2, sessionId: 't2'));
    await bridge2.pumpOnce();
    expect(callbackCalls, 1);
    expect(transport2.requests, isEmpty);
    expect(channel2.updateLicenseCalls.single['responseHex'], '010203');
  });

  test('native CDM events route keyStatus/key rotation/message/licenseRenewal/error/sessionClosed', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.sessionIdBuilder = (requested) => 'native-events';
    channel.keyStatuses = <String, String>{_kid: 'usable'};
    addTearDown(channel.dispose);
    final controller = _FakeController();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: _nativeAdapter(channel),
      onLicenseRequest: (req) async =>
          EmeLicenseResponse(licenseHex: 'aa', status: 'usable'),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          controller,
    );
    addTearDown(bridge.dispose);
    engine.queueEmeRequest(_generateRequest(id: 7, sessionId: 'eme-events'));
    await bridge.pumpOnce();
    expect(bridge.status.nativeSessionId, 'native-events');
    final baseStatusCount = engine.keyStatuses.length;

    channel.emitEvent(const NativeCdmEvent(
      type: 'keyStatus',
      sessionId: 'native-events',
      keyIdHex: _kid,
      status: 'expired',
    ));
    await _waitFor(() =>
        engine.keyStatuses.length > baseStatusCount &&
        engine.keyStatuses.last['status'] == 'expired');
    expect(bridge.status.keyStatuses[_kid], 'expired');
    expect(engine.keystoreChanges, contains('eme-events'));

    channel.emitEvent(const NativeCdmEvent(
      type: 'keyStatus',
      sessionId: 'native-events',
      keyIdHex: _kid2,
      status: 'usable',
    ));
    await _waitFor(() => bridge.status.keyStatuses[_kid2] == 'usable');
    expect(engine.keyStatuses.last['keyIdHex'], _kid2);
    expect(bridge.status.state, 'usable');

    channel.emitEvent(const NativeCdmEvent(
      type: 'keyMessage',
      sessionId: 'native-events',
      requestHex: '0a0b',
      message: 'challenge',
    ));
    await _waitFor(() =>
        engine.messages.any((m) => m['message'] == '0a0b'));
    final challenge =
        engine.messages.lastWhere((m) => m['message'] == '0a0b');
    expect(challenge['type'], 'license-request');

    channel.emitEvent(const NativeCdmEvent(
      type: 'licenseRenewal',
      sessionId: 'native-events',
      requestHex: 'ccdd',
    ));
    await _waitFor(() =>
        engine.messages.any((m) => m['message'] == 'ccdd'));
    final renewal = engine.messages.lastWhere((m) => m['message'] == 'ccdd');
    expect(renewal['type'], 'license-renewal');

    channel.emitEvent(const NativeCdmEvent(
      type: 'error',
      sessionId: 'native-events',
      message: 'native key error',
      code: 'MEDIA_DRM_ERROR',
    ));
    await _waitFor(() => engine.emeErrors.isNotEmpty);
    expect(engine.emeErrors.last['id'], 7);
    expect('${engine.emeErrors.last['message']}', contains('native key error'));
    expect(bridge.status.state, 'error');

    channel.emitEvent(const NativeCdmEvent(
      type: 'sessionClosed',
      sessionId: 'native-events',
    ));
    await _waitFor(() => bridge.status.state == 'closed');
    expect(bridge.status.state, 'closed');
  });

  test('native session UNSUPPORTED falls back to external keys with honest status', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.openSessionError = const NativeCdmException(
      operation: 'openSession',
      code: 'UNSUPPORTED',
      message: 'GStreamer CDM decryptor not bundled',
      fallbackAvailable: true,
    );
    channel.createSessionError = channel.openSessionError;
    addTearDown(channel.dispose);
    final controller = _FakeController();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: _nativeAdapter(channel),
      externalKeys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
      onLicenseRequest: (req) async =>
          EmeLicenseResponse(licenseHex: 'feedface', status: 'usable'),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          controller,
    );
    addTearDown(bridge.dispose);
    engine.queueAddSourceBuffer();
    engine.queueEmeRequest(_generateRequest(id: 11, sessionId: 'fallback-1'));
    await bridge.pumpOnce();

    expect(channel.openSessionCalls, hasLength(1));
    expect(channel.createSessionCalls, hasLength(1)); // openSession fallback
    expect(controller.addKeyCalls.single['kid'], _kid);
    expect(controller.addKeyCalls.single['key'], _key);
    expect(engine.emeErrors, isEmpty);
    expect(engine.emeLicenses.single['license'], 'feedface');
    final status = bridge.status;
    expect(status.backend, EmeCdmBackend.external);
    expect(status.hasExternalBackend, isTrue);
    expect(status.nativeSessionId, isEmpty);
    expect(status.fallbackUsed, isTrue);
    expect(status.fallbackReason, contains('UNSUPPORTED'));
    expect(status.state, 'usable');
    expect(status.hasUsableKeys, isTrue);
  });

  test('unavailable native adapter falls back to responder/license transport without touching native sessions', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    addTearDown(channel.dispose);
    final adapter = _nativeAdapter(channel, available: false);
    final controller = _FakeController();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: adapter,
      externalKeys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
      onLicenseRequest: (req) async =>
          EmeLicenseResponse(licenseHex: '0102', status: 'usable'),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          controller,
    );
    addTearDown(bridge.dispose);
    engine.queueAddSourceBuffer();
    engine.queueEmeRequest(_generateRequest(id: 12, sessionId: 'fallback-2'));
    await bridge.pumpOnce();

    expect(channel.openSessionCalls, isEmpty);
    expect(channel.createSessionCalls, isEmpty);
    expect(controller.addKeyCalls.single['kid'], _kid);
    expect(engine.emeLicenses.single['license'], '0102');
    final status = bridge.status;
    expect(status.backend, EmeCdmBackend.external);
    expect(status.fallbackUsed, isTrue);
    expect(status.fallbackReason, contains('unavailable'));
    expect(status.state, 'usable');
    expect(engine.emeErrors, isEmpty);
  });

  test('native UNSUPPORTED without external keys surfaces honest error (never fake success)', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.updateLicenseError = const NativeCdmException(
      operation: 'updateLicense',
      code: 'UNAVAILABLE',
      message: 'CDM session unavailable',
      fallbackAvailable: true,
    );
    addTearDown(channel.dispose);
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: _nativeAdapter(channel),
      onLicenseRequest: (req) async => EmeLicenseResponse(licenseHex: '0909'),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          _FakeController(),
    );
    addTearDown(bridge.dispose);
    engine.queueEmeRequest(_generateRequest(id: 13, sessionId: 'fallback-3'));
    await bridge.pumpOnce();
    expect(engine.emeErrors, hasLength(1));
    expect(engine.emeErrors.single['id'], 13);
    expect('${engine.emeErrors.single['message']}',
        contains('Native CDM session failed'));
    expect(bridge.status.state, 'error');
    expect(bridge.status.hasError, isTrue);
    expect(bridge.status.hasUsableKeys, isFalse);
    expect(channel.closeSessionCalls, contains('fallback-3'));
  });

  test('external-key/keyMap path and ClearKey backend remain unchanged', () async {
    final engine = _FakeEngine();
    final controller = _FakeController();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: ExternalKeyCdmAdapter(
        codecCapabilities: MediaCodecCapabilities.fallback(),
        platform: 'linux',
      ),
      keyMap: <String, String>{_kid: _key},
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          controller,
    );
    addTearDown(bridge.dispose);
    engine.queueAddSourceBuffer();
    engine.queueEmeRequest(_generateRequest(
      id: 14,
      sessionId: 'clear-1',
      keySystem: 'org.w3.clearkey',
    ));
    await bridge.pumpOnce();
    expect(controller.addKeyCalls.single['kid'], _kid);
    expect(engine.emeLicenses.single['license'], '');
    expect(engine.keyStatuses.single['status'], 'usable');
    expect(bridge.status.backend, EmeCdmBackend.clear);
    expect(bridge.status.hasClearBackend, isTrue);
    expect(bridge.listeningToNativeCdm, isFalse);
  });

  test('load/update/multiple sessions/remove/close wire native session lifecycle', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.sessionIdBuilder = (requested) => 'native-$requested';
    channel.keyStatuses = <String, String>{_kid: 'usable'};
    addTearDown(channel.dispose);
    final controller = _FakeController();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: _nativeAdapter(channel),
      onLicenseRequest: (req) async =>
          EmeLicenseResponse(licenseHex: 'abcd', status: 'usable'),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          controller,
    );
    addTearDown(bridge.dispose);

    engine.queueEmeRequest(_generateRequest(id: 1, sessionId: 'sess-a'));
    engine.queueEmeRequest(_generateRequest(id: 2, sessionId: 'sess-b'));
    await bridge.pumpOnce();
    expect(channel.updateLicenseCalls.map((c) => c['sessionId']).toList(),
        <String>['native-sess-a', 'native-sess-b']);
    expect(bridge.status.sessionId, 'sess-b');

    // Native keyStatus event for the older session still routes by mapping.
    channel.emitEvent(const NativeCdmEvent(
      type: 'keyStatus',
      sessionId: 'native-sess-a',
      keyIdHex: _kid2,
      status: 'usable',
    ));
    await _waitFor(() =>
        engine.keyStatuses.any((e) => e['sessionId'] == 'sess-a' &&
            e['keyIdHex'] == _kid2));

    // update() forwarded to the bound native session.
    engine.queueEmeRequest(<String, dynamic>{
      'id': 3,
      'type': 'update',
      'keySystem': 'com.widevine.alpha',
      'sessionId': 'sess-b',
      'dataHex': 'cafe',
    });
    await bridge.pumpOnce();
    expect(channel.updateLicenseCalls.last['sessionId'], 'native-sess-b');
    expect(channel.updateLicenseCalls.last['responseHex'], 'cafe');
    expect(engine.emeLicenses.last['id'], 3);
    expect(engine.emeLicenses.last['license'], 'cafe');

    // load() opens persistent session and queries key status.
    engine.queueEmeRequest(<String, dynamic>{
      'id': 4,
      'type': 'load',
      'keySystem': 'com.widevine.alpha',
      'sessionId': 'sess-load',
      'sessionType': 'persistent-license',
    });
    await bridge.pumpOnce();
    expect(
      channel.openSessionCalls.any((c) =>
          c['sessionId'] == 'sess-load' &&
          c['sessionType'] == 'persistent-license'),
      isTrue,
    );
    expect(engine.emeLicenses.last['id'], 4);
    expect(bridge.status.backend, EmeCdmBackend.native);

    // remove() closes native session.
    engine.queueEmeRequest(<String, dynamic>{
      'id': 5,
      'type': 'remove',
      'keySystem': 'com.widevine.alpha',
      'sessionId': 'sess-a',
    });
    await bridge.pumpOnce();
    expect(channel.closeSessionCalls, contains('native-sess-a'));

    // close() on remaining session closes native session.
    engine.queueEmeRequest(<String, dynamic>{
      'id': 6,
      'type': 'close',
      'keySystem': 'com.widevine.alpha',
      'sessionId': 'sess-b',
    });
    await bridge.pumpOnce();
    expect(channel.closeSessionCalls, contains('native-sess-b'));
  });

  test('dispose cancels native event subscription, closes native sessions/transport, and stops polling', () async {
    final engine = _FakeEngine();
    final channel = _FakeNativeChannel();
    channel.keyStatuses = <String, String>{_kid: 'usable'};
    addTearDown(channel.dispose);
    final transport = _FakeTransport(
      (req) => EmeLicenseResponse(licenseHex: '0102', status: 'usable'),
    );
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      cdmAdapter: _nativeAdapter(channel),
      licenseTransport: transport,
      pollInterval: const Duration(milliseconds: 5),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          _FakeController(),
    );
    bridge.start();
    expect(bridge.isPolling, isTrue);
    expect(bridge.listeningToNativeCdm, isTrue);
    expect(channel.hasEventListener, isTrue);
    engine.queueEmeRequest(_generateRequest(id: 1, sessionId: 'dispose-1'));
    await _waitFor(() => engine.emeLicenses.isNotEmpty);
    await _waitFor(() => channel.getKeyStatusCalls.isNotEmpty);

    bridge.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bridge.isDisposed, isTrue);
    expect(bridge.isPolling, isFalse);
    expect(bridge.listeningToNativeCdm, isFalse);
    expect(channel.hasEventListener, isFalse);
    expect(transport.closeCalls, 1);
    expect(channel.closeSessionCalls, contains('dispose-1'));
  });

  test('HttpEmeLicenseTransport sends headers/body and maps bytes, JSON and HTTP errors', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final requests = <Map<String, Object?>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
      });
      server.listen((request) async {
        final body = <int>[];
        await for (final chunk in request) {
          body.addAll(chunk);
        }
        requests.add(<String, Object?>{
          'path': request.uri.path,
          'method': request.method,
          'x-test': request.headers.value('x-test'),
          'contentType': request.headers.value('content-type'),
          'bodyHex': emeBytesToHex(body),
        });
        final response = request.response;
        if (request.uri.path == '/ok') {
          response.statusCode = 200;
          response.headers.contentType = ContentType.binary;
          response.add(<int>[1, 2, 3]);
        } else if (request.uri.path == '/json') {
          response.statusCode = 200;
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode(<String, dynamic>{
            'licenseHex': '0a0b',
            'keyMap': <String, String>{_kid: _key},
            'status': 'usable',
            'messages': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'license-renewal', 'dataHex': '0102'},
            ],
          }));
        } else {
          response.statusCode = 403;
          response.headers.contentType = ContentType.json;
          response
              .write(jsonEncode(<String, dynamic>{'error': 'entitlement denied'}));
        }
        await response.close();
      });

      final base = 'http://127.0.0.1:${server.port}';
      final transport = HttpEmeLicenseTransport(
        url: '$base/ok',
        headers: const <String, String>{'x-test': 'bridge'},
        headersBuilder: (req) => <String, String>{
          'x-session': req.sessionId,
        },
      );
      addTearDown(transport.close);

      final req = EmeHostRequest(
        id: 1,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        sessionId: 'sess-http',
        initDataType: 'keyids',
        initDataHex: 'aabbcc',
      );
      final ok = await transport.requestLicense(req);
      expect(ok.error, isNull);
      expect(ok.resolvedLicenseHex, '010203');
      final okReq = requests.firstWhere((r) => r['path'] == '/ok');
      expect(okReq['method'], 'POST');
      expect(okReq['x-test'], 'bridge');
      expect(okReq['bodyHex'], 'aabbcc');

      final jsonResp =
          await transport.requestLicense(req, url: '$base/json');
      expect(jsonResp.error, isNull);
      expect(jsonResp.resolvedLicenseHex, '0a0b');
      expect(jsonResp.keys.single.kidHex, _kid);
      expect(jsonResp.keys.single.keyHex, _key);
      expect(jsonResp.messages.single.type, 'license-renewal');

      final errResp =
          await transport.requestLicense(req, url: '$base/denied');
      expect(errResp.error, contains('403'));
      expect(errResp.error, contains('entitlement denied'));

      final missingUrl = HttpEmeLicenseTransport();
      final missing = await missingUrl.requestLicense(req);
      expect(missing.error, contains('not configured'));
      await missingUrl.close();
    }, _RealHttpOverrides());
  });

  test('mock MethodChannel registry selection wires real NativeCdmChannel into bridge', () async {
    const channel = MethodChannel(kNativeCdmChannelName);
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final args = call.arguments is Map
          ? Map<String, Object?>.from(call.arguments as Map)
          : <String, Object?>{};
      switch (call.method) {
        case 'probeCapabilities':
          return <String, Object?>{
            'protocolVersion': kNativeCdmProtocolVersion,
            'platform': 'android',
            'backend': 'android_mediadrm',
            'available': true,
            'platformDetected': true,
            'platformCdm': true,
            'supportsPlatformCdm': true,
            'keySystems': <String>[kCdmKeySystemWidevine],
            'systems': <String, Object?>{
              kCdmKeySystemWidevine: <String, Object?>{'available': true},
            },
            'supportsExternalKeys': true,
            'externalKeyFallback': true,
            'supportsEncryptedMse': true,
            'notes': 'mock method channel CDM',
          };
        case 'openSession':
          return <String, Object?>{
            'sessionId': 'mc-${args['sessionId'] ?? '1'}',
          };
        case 'createSession':
          return <String, Object?>{
            'sessionId': 'mc-${args['sessionId'] ?? '1'}',
          };
        case 'generateRequest':
          return <String, Object?>{
            'sessionId': args['sessionId'],
            'requestHex': '0a0b',
          };
        case 'updateLicense':
          return <String, Object?>{
            'ok': true,
            'sessionId': args['sessionId'],
            'keyStatuses': <String, Object?>{_kid: 'usable'},
          };
        case 'getKeyStatus':
          return <String, Object?>{
            'sessionId': args['sessionId'],
            'statuses': <String, Object?>{_kid: 'usable'},
          };
        case 'closeSession':
          return <String, Object?>{'closed': true};
        default:
          throw MissingPluginException('unexpected ${call.method}');
      }
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final realChannel = NativeCdmChannel(channel: channel);
    addTearDown(realChannel.dispose);
    final selected = await PlatformCdmRegistry.selectNative(
      platform: 'android',
      environment: const <String, String>{},
      nativeChannel: realChannel,
      refresh: true,
    );
    expect(selected, isA<NativePlatformCdmAdapter>());
    expect(selected.supportsPlatformCdm, isTrue);

    final engine = _FakeEngine();
    final bridge = EmeMsePlaybackBridge(
      engine: engine,
      // Omit cdmAdapter: bridge uses PlatformCdmRegistry.current().
      onLicenseRequest: (req) async => EmeLicenseResponse(licenseHex: 'beef'),
      controllerFactory: ({required String mime, required int sourceBufferId}) =>
          _FakeController(),
    );
    addTearDown(bridge.dispose);
    engine.queueEmeRequest(_generateRequest(id: 9, sessionId: 'mc-sess'));
    await bridge.pumpOnce();

    expect(calls.map((c) => c.method), contains('openSession'));
    expect(calls.map((c) => c.method), contains('generateRequest'));
    expect(calls.map((c) => c.method), contains('updateLicense'));
    expect(calls.map((c) => c.method), contains('getKeyStatus'));
    expect(engine.emeLicenses.single['license'], 'beef');
    expect(engine.keyStatuses.single['keyIdHex'], _kid);
    expect(bridge.status.backend, EmeCdmBackend.native);
    expect(bridge.status.nativeSessionId, 'mc-mc-sess');
    expect(bridge.status.state, 'usable');
  });
}

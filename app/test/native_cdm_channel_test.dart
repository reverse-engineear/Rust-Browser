import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/media_capabilities.dart';
import 'package:rust_browser/media/native_cdm_channel.dart';
import 'package:rust_browser/media/platform_cdm.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _key = '00112233445566778899aabbccddeeff';

MediaCodecCapabilities _ffmpegCaps() {
  return MediaCodecCapabilities.fromJsonString(jsonEncode(<String, Object?>{
    'backend': 'ffmpeg',
    'ffmpegAvailable': true,
    'video': <String, bool>{
      'h264': true,
      'hevc': true,
      'vp9': true,
      'av1': true,
    },
    'audio': <String, bool>{
      'aac': true,
      'opus': true,
      'mp3': true,
      'ac3': true,
      'eac3': true,
      'flac': true,
    },
    'containers': <String, bool>{
      'mp4': true,
      'webm': true,
      'mkv': true,
      'hls': true,
      'dash': true,
    },
    'drm': <String, Object?>{
      'widevine': <String, Object?>{
        'available': true,
        'mode': 'external_keys',
        'externalKeys': true,
        'decrypt': true,
        'platformCdm': false,
      },
    },
    'platformCdm': <String, Object?>{
      'available': false,
      'systems': <String>[],
      'note': 'external keys only',
    },
    'supportsEncryptedMse': true,
  }));
}

Map<String, Object?> _probeMap({
  required String platform,
  required String backend,
  bool available = true,
  List<String> keySystems = const <String>['com.widevine.alpha'],
  Map<String, Object?>? systems,
  bool supportsExternalKeys = false,
  bool externalKeyFallback = true,
  String notes = 'mock native probe',
}) {
  return <String, Object?>{
    'protocolVersion': kNativeCdmProtocolVersion,
    'platform': platform,
    'backend': backend,
    'available': available,
    'platformDetected': available || externalKeyFallback,
    'platformCdm': available,
    'supportsPlatformCdm': available,
    'keySystems': keySystems,
    'systems': systems ??
        <String, Object?>{
          for (final ks in keySystems)
            ks: <String, Object?>{'available': true},
        },
    'supportsExternalKeys': supportsExternalKeys,
    'externalKeyFallback': externalKeyFallback,
    'supportsEncryptedMse': available,
    'notes': notes,
  };
}

class _CdmMock {
  _CdmMock({required this.channel});
  final MethodChannel channel;
  final List<MethodCall> calls = <MethodCall>[];
  final Map<String, FutureOr<Object?> Function(MethodCall call)> handlers =
      <String, FutureOr<Object?> Function(MethodCall call)>{};

  void on(String method, FutureOr<Object?> Function(MethodCall call) handler) {
    handlers[method] = handler;
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final handler = handlers[call.method];
      if (handler == null) {
        throw MissingPluginException('No mock handler for ${call.method}');
      }
      return await handler(call);
    });
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  List<String> get methods => calls.map((c) => c.method).toList();
}

Map<String, Object?> _args(MethodCall call) {
  return Map<String, Object?>.from(call.arguments as Map);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(kNativeCdmChannelName);
  late _CdmMock mock;

  setUp(() {
    PlatformCdmRegistry.resetForTesting();
    mock = _CdmMock(channel: channel);
  });

  tearDown(() async {
    mock.uninstall();
    PlatformCdmRegistry.resetForTesting();
  });

  group('NativeCdmCapabilities normalization', () {
    test('normalizes camel/snake aliases, key systems and byte fields', () {
      final caps = NativeCdmCapabilities.fromMap(<String, Object?>{
        'platform': 'Android',
        'backend': 'android_mediadrm',
        'platformCdm': true,
        'drmKeySystem': 'widevine',
        'drmKeySystems': <String>['com.microsoft.playready.recommendation'],
        'systems': <String, Object?>{
          'com.widevine.alpha': <String, Object?>{
            'supported': true,
            'security_level': 'L3',
          },
          'org.w3.clearkey': <String, Object?>{
            'available': false,
            'reason': 'not supported',
          },
        },
        'supports_external_keys': false,
        'external_key_fallback': true,
        'runTime': 'x',
        'runtime_version': '1.2.3',
        'note': 'probe note',
      });
      expect(caps.available, isTrue);
      expect(caps.supportsPlatformCdm, isTrue);
      expect(caps.platform, 'android');
      expect(caps.backend, 'android_mediadrm');
      expect(caps.platformDetected, isTrue);
      expect(
        caps.keySystems,
        containsAll(<String>[
          kCdmKeySystemWidevine,
          kCdmKeySystemPlayReady,
        ]),
      );
      expect(caps.systems[kCdmKeySystemWidevine]?.securityLevel, 'L3');
      expect(caps.systems[kCdmKeySystemClearKey]?.available, isFalse);
      expect(caps.supportsKeySystem('widevine'), isTrue);
      expect(caps.supportsKeySystem('playready'), isTrue);
      expect(caps.supportsKeySystem('clearkey'), isFalse);
      expect(caps.primaryKeySystem, kCdmKeySystemWidevine);
      expect(caps.externalKeyFallback, isTrue);
      expect(caps.runtimeVersion, '1.2.3');
      expect(caps.notes, 'probe note');
      expect(caps.toJson()['protocolVersion'], kNativeCdmProtocolVersion);

      expect(nativeCdmNormalizeHex('0xDeAd BeEf'), 'deadbeef');
      expect(nativeCdmDecodeBytes('0102ff'), <int>[1, 2, 255]);
      expect(
        nativeCdmDecodeBytes(Uint8List.fromList(<int>[9, 8])),
        <int>[9, 8],
      );
      expect(
        nativeCdmBytesToHex(<int>[0, 15, 255]),
        '000fff',
      );
    });

    test('unavailable defaults are honest', () {
      final caps = NativeCdmCapabilities.unavailable(platform: 'linux');
      expect(caps.available, isFalse);
      expect(caps.supportsPlatformCdm, isFalse);
      expect(caps.keySystems, isEmpty);
      expect(caps.missingPlugin, isFalse);
      expect(caps.platform, 'linux');
      expect(caps.toJson()['available'], isFalse);
    });
  });

  group('NativeCdmChannel probe and protocol', () {
    test('probeCapabilities returns normalized native results', () async {
      mock.on('probeCapabilities', (call) {
        expect(_args(call)['protocolVersion'], kNativeCdmProtocolVersion);
        return _probeMap(
          platform: 'android',
          backend: 'android_mediadrm',
          keySystems: <String>[
            'widevine',
            'com.microsoft.playready.recommendation',
          ],
          systems: <String, Object?>{
            'com.widevine.alpha': <String, Object?>{
              'available': true,
              'securityLevel': 'L3',
            },
            'com.microsoft.playready': <String, Object?>{'available': true},
            'org.w3.clearkey': <String, Object?>{'available': false},
          },
        );
      });
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);

      final caps = await cdm.probeCapabilities();
      expect(caps.available, isTrue);
      expect(caps.platform, 'android');
      expect(caps.backend, 'android_mediadrm');
      expect(caps.keySystems, contains(kCdmKeySystemWidevine));
      expect(caps.supportsKeySystem('org.w3.clearkey'), isFalse);
      expect(caps.systems[kCdmKeySystemWidevine]?.securityLevel, 'L3');
      expect(mock.methods, <String>['probeCapabilities']);

      await cdm.probeCapabilities(refresh: true);
      expect(mock.calls.last.method, 'probeCapabilities');
      expect(_args(mock.calls.last)['forceRefresh'], isTrue);
    });

    test('MissingPluginException degrades to unavailable capabilities',
        () async {
      mock.uninstall();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);

      final caps = await cdm.probeCapabilities();
      expect(caps.available, isFalse);
      expect(caps.missingPlugin, isTrue);
      expect(caps.keySystems, isEmpty);
      expect(caps.notes.toLowerCase(), contains('not registered'));
      expect(caps.externalKeyFallback, isTrue);

      await expectLater(
        cdm.createSession(keySystem: kCdmKeySystemWidevine),
        throwsA(isA<NativeCdmException>()
            .having((e) => e.code, 'code', 'MISSING_PLUGIN')
            .having((e) => e.missingPlugin, 'missingPlugin', isTrue)
            .having((e) => e.fallbackAvailable, 'fallbackAvailable', isTrue)),
      );
    });

    test('PlatformException probe becomes unavailable map', () async {
      mock.on('probeCapabilities', (_) {
        throw PlatformException(
          code: 'MEDIA_DRM_ERROR',
          message: 'probe failed',
        );
      });
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final caps = await cdm.probeCapabilities();
      expect(caps.available, isFalse);
      expect(caps.backend, 'error');
      expect(caps.notes, contains('MEDIA_DRM_ERROR'));
    });

    test('session lifecycle methods normalize requests and responses',
        () async {
      final initBytes = Uint8List.fromList(<int>[0xaa, 0xbb]);
      mock.on('createSession', (call) {
        final args = _args(call);
        expect(args['protocolVersion'], kNativeCdmProtocolVersion);
        expect(args['keySystem'], kCdmKeySystemWidevine);
        expect(args['initDataHex'], 'aabb');
        expect(args['initData'], <int>[0xaa, 0xbb]);
        expect(args['mime'], 'video/mp4');
        expect(args['sessionType'], 'temporary');
        return <String, Object?>{
          'sessionId': 'sess-1',
          'keySystem': 'widevine',
          'sessionType': 'temporary',
          'state': 'created',
          'mime': 'video/mp4',
          'securityLevel': 'L3',
        };
      });
      mock.on('openSession', (call) => 'sess-open');
      mock.on('generateRequest', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'sess-1');
        expect(args['initDataType'], 'cenc');
        expect(args['mime'], 'video/mp4');
        expect(args['keyType'], 'streaming');
        expect(args['scopeHex'], '0102');
        return <String, Object?>{
          'sessionId': 'sess-1',
          'requestBytes': Uint8List.fromList(<int>[1, 2, 3]),
          'requestHex': '010203',
          'requestType': 1,
          'defaultUrl': 'https://license.example/widevine',
        };
      });
      mock.on('updateLicense', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'sess-1');
        expect(args['responseHex'], '090807');
        expect(args['responseBytes'], <int>[9, 8, 7]);
        expect(args['licenseHex'], '090807');
        return <String, Object?>{
          'ok': true,
          'sessionId': 'sess-1',
          'keySetIdHex': '0xAABB',
          'keyStatuses': <String, Object?>{'AABBCCDDEEFF00112233445566778899': '0'},
          'keys': <Object?>[
            <String, Object?>{
              'keyIdHex': 'AABBCCDDEEFF00112233445566778899',
              'status': 0,
            },
          ],
          'state': 'license-acquired',
        };
      });
      mock.on('getKeyStatus', (call) {
        expect(_args(call)['sessionId'], 'sess-1');
        return <String, Object?>{
          'sessionId': 'sess-1',
          'statuses': <String, Object?>{_kid: 'usable'},
          'keys': <Object?>[
            <String, Object?>{'kid': _kid, 'keyStatus': 'usable'},
          ],
          'state': 'usable',
        };
      });
      mock.on('closeSession', (call) {
        expect(_args(call)['sessionId'], 'sess-1');
        return <String, Object?>{'ok': true, 'closed': true};
      });
      mock.on('release', (_) => <String, Object?>{'ok': true});
      mock.install();

      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);

      final session = await cdm.createSession(
        keySystem: 'com.widevine.alpha',
        initData: initBytes,
        initDataType: 'cenc',
        mime: 'video/mp4',
        sessionId: 'sess-1',
      );
      expect(session.sessionId, 'sess-1');
      expect(session.keySystem, kCdmKeySystemWidevine);
      expect(session.securityLevel, 'L3');

      final opened = await cdm.openSession(keySystem: 'widevine');
      expect(opened.sessionId, 'sess-open');

      final request = await cdm.generateRequest(
        sessionId: 'sess-1',
        initDataHex: '0xAA BB',
        initDataType: 'cenc',
        mime: 'video/mp4',
        keyType: 'streaming',
        scopeHex: '0102',
      );
      expect(request.requestHex, '010203');
      expect(request.requestBytes, <int>[1, 2, 3]);
      expect(request.requestType, '1');
      expect(request.defaultUrl, 'https://license.example/widevine');

      final update = await cdm.updateLicense(
        sessionId: 'sess-1',
        response: <int>[9, 8, 7],
      );
      expect(update.ok, isTrue);
      expect(update.keySetIdHex, 'aabb');
      expect(update.keyStatuses[_kid], 'usable');
      expect(update.keys.single['keyIdHex'], _kid);
      expect(update.keys.single['status'], 'usable');

      final status = await cdm.getKeyStatus('sess-1');
      expect(status.hasUsableKey, isTrue);
      expect(status.overallStatus, 'usable');
      expect(status.statuses[_kid], 'usable');
      expect(status.keys.single['keyIdHex'], _kid);

      await cdm.closeSession('sess-1');
      await cdm.release();
      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'createSession',
          'openSession',
          'generateRequest',
          'updateLicense',
          'getKeyStatus',
          'closeSession',
          'release',
        ]),
      );
    });

    test('openSession falls back to createSession on NOT_IMPLEMENTED',
        () async {
      mock.on('openSession', (_) {
        throw PlatformException(code: 'NOT_IMPLEMENTED', message: 'old plugin');
      });
      mock.on('createSession', (_) => <String, Object?>{'sessionId': 's-2'});
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final opened = await cdm.openSession(keySystem: 'widevine');
      expect(opened.sessionId, 's-2');
      expect(mock.methods, <String>['openSession', 'createSession']);
    });

    test('byte/hex payload aliases normalize from strings and base64', () async {
      mock.on('createSession', (_) => 's-bytes');
      mock.on('generateRequest', (_) => <String, Object?>{
            'request': 'base64:AQID',
          });
      mock.on('getKeyStatus', (_) => <String, Object?>{
            'keys': <Object?>[
              <String, Object?>{
                'keyIdHex': '0xABCDEF',
                'status': 'output-not-allowed',
              },
            ],
          });
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final session = await cdm.createSession(
        keySystem: 'widevine',
        initDataHex: 'aabb',
      );
      expect(session.sessionId, 's-bytes');
      final request = await cdm.generateRequest(sessionId: 's-bytes');
      expect(request.requestBytes, <int>[1, 2, 3]);
      expect(request.requestHex, '010203');
      final status = await cdm.getKeyStatus('s-bytes');
      expect(status.statuses['abcdef'], 'output-not-allowed');
      expect(status.overallStatus, 'output-not-allowed');
    });

    test('protocol errors map to NativeCdmException with fallback signal',
        () async {
      mock.on('createSession', (_) {
        throw PlatformException(
          code: 'NOT_PROVISIONED',
          message: 'provision failed',
          details: <String, Object?>{
            'fallback': 'ffmpeg_external_keys',
            'ffmpegExternalKeys': true,
          },
        );
      });
      mock.on('generateRequest', (_) {
        throw PlatformException(code: 'MEDIA_DRM_ERROR', message: 'boom');
      });
      mock.on('updateLicense', (_) {
        return <String, Object?>{'ok': false, 'error': 'license denied'};
      });
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);

      await expectLater(
        cdm.createSession(keySystem: 'widevine'),
        throwsA(isA<NativeCdmException>()
            .having((e) => e.code, 'code', 'NOT_PROVISIONED')
            .having((e) => e.fallbackAvailable, 'fallback', isTrue)
            .having((e) => e.details, 'details', contains('ffmpegExternalKeys'))),
      );
      await expectLater(
        cdm.generateRequest(sessionId: 's1'),
        throwsA(isA<NativeCdmException>()
            .having((e) => e.code, 'code', 'MEDIA_DRM_ERROR')),
      );
      await expectLater(
        cdm.updateLicense(sessionId: 's1', responseHex: '00'),
        throwsA(isA<NativeCdmException>()
            .having((e) => e.code, 'code', 'LICENSE_REJECTED')
            .having((e) => e.message, 'message', contains('license denied'))),
      );
      await expectLater(
        cdm.generateRequest(sessionId: 's1', initDataHex: 'zz'),
        throwsA(isA<NativeCdmException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
    });

    test('events normalize cdmEvents notifications and ignore other calls',
        () async {
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final future = cdm.events.first;
      const codec = StandardMethodCodec();

      Future<void> platformEvent(String method, Object? args) async {
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
          kNativeCdmChannelName,
          codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
      }

      await platformEvent('onUnknownNativeCall', <String, Object?>{'x': 1});
      await platformEvent('cdmEvents', <String, Object?>{
        'protocolVersion': kNativeCdmProtocolVersion,
        'type': 'key-status',
        'sessionId': 'sess-1',
        'keyId': 'AABBCCDDEEFF00112233445566778899',
        'status': 'usable',
      });
      final event = await future.timeout(const Duration(seconds: 2));
      expect(event.type, 'keyStatus');
      expect(event.sessionId, 'sess-1');
      expect(event.keyIdHex, _kid);
      expect(event.status, 'usable');

      final messageFuture = cdm.events.first;
      await platformEvent('cdmEvents', <String, Object?>{
        'type': 'keymessage',
        'sessionId': 'sess-1',
        'requestHex': '0x0102',
        'message': 'license request',
        'defaultUrl': 'https://license.example',
      });
      final message = await messageFuture.timeout(const Duration(seconds: 2));
      expect(message.type, 'keyMessage');
      expect(message.requestHex, '0102');
      expect(message.message, 'license request');
    });
  });

  group('PlatformCdmRegistry native integration', () {
    test('native probe feeds adapter capabilities and key systems', () async {
      final probe = NativeCdmCapabilities.fromMap(_probeMap(
        platform: 'android',
        backend: 'android_mediadrm',
        keySystems: <String>['com.widevine.alpha', 'com.microsoft.playready'],
        systems: <String, Object?>{
          'com.widevine.alpha': <String, Object?>{
            'available': true,
            'securityLevel': 'L3',
          },
          'com.microsoft.playready': <String, Object?>{'available': true},
        },
      ));
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = PlatformCdmRegistry.androidAdapter(
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: probe,
        channel: cdm,
      );
      expect(adapter.available, isTrue);
      expect(adapter.supportsPlatformCdm, isTrue);
      expect(adapter.mode, 'platform_cdm');
      expect(adapter.platform, 'android');
      expect(adapter.platformDetected, isTrue);
      expect(adapter.keySystems, contains(kCdmKeySystemWidevine));
      expect(adapter.keySystems, contains(kCdmKeySystemPlayReady));
      expect(adapter.supportsKeySystem('widevine'), isTrue);
      expect(adapter.nativeSessionsAvailable, isTrue);
      expect(adapter.notes, 'mock native probe');
      expect(adapter.nativeProbe, same(probe));
    });

    test('native probe unavailable falls back to external-key adapter', () async {
      final caps = _ffmpegCaps();
      final probe = NativeCdmCapabilities.fromMap(_probeMap(
        platform: 'android',
        backend: 'android_mediadrm',
        available: false,
        keySystems: const <String>[],
        externalKeyFallback: true,
        notes: 'No MediaDrm supported; FFmpeg external keys fallback applies',
      ));
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = PlatformCdmRegistry.androidAdapter(
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: probe,
        channel: cdm,
      );
      expect(adapter.available, isFalse);
      expect(adapter.supportsPlatformCdm, isFalse);
      expect(adapter.supportsExternalKeys, isTrue);
      expect(adapter.mode, 'external_keys');
      expect(adapter.keySystems, isEmpty);

      final selected = PlatformCdmRegistry.select(
        capabilities: caps,
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: probe,
        nativeChannel: cdm,
      );
      expect(selected, isA<ExternalKeyCdmAdapter>());
      expect(selected.id, 'ffmpeg_external_keys');
    });

    test('select prefers available native CDM adapter over external keys', () {
      final caps = _ffmpegCaps();
      final probe = NativeCdmCapabilities.fromMap(_probeMap(
        platform: 'android',
        backend: 'android_mediadrm',
      ));
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final selected = PlatformCdmRegistry.select(
        capabilities: caps,
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: probe,
        nativeChannel: cdm,
      );
      expect(selected, isA<NativePlatformCdmAdapter>());
      expect(selected.id, 'android_mediadrm');
      expect(selected.available, isTrue);
      expect(selected.supportsPlatformCdm, isTrue);
      expect(selected.mode, 'platform_cdm');
      expect((selected as NativePlatformCdmAdapter).channel, same(cdm));
      final current = PlatformCdmRegistry.current(
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: probe,
        nativeChannel: cdm,
      );
      expect(current, isA<NativePlatformCdmAdapter>());
      expect(current.id, 'android_mediadrm');
      expect(current.available, isTrue);
    });

    test('windows and linux probes map honestly', () {
      final windowsProbe = NativeCdmCapabilities.fromMap(_probeMap(
        platform: 'windows',
        backend: 'windows_media_foundation',
        keySystems: <String>['com.microsoft.playready'],
      ));
      final windows = PlatformCdmRegistry.windowsAdapter(
        platform: 'windows',
        environment: const <String, String>{},
        nativeProbe: windowsProbe,
      );
      expect(windows.available, isTrue);
      expect(windows.mode, 'platform_cdm');
      expect(windows.keySystems, <String>[kCdmKeySystemPlayReady]);

      final linuxProbe = NativeCdmCapabilities.fromMap(<String, Object?>{
        'platform': 'linux',
        'backend': 'linux_gstreamer',
        'available': false,
        'platformDetected': true,
        'platformCdm': false,
        'keySystems': <String>[],
        'supportsExternalKeys': true,
        'externalKeyFallback': true,
        'supportsEncryptedMse': true,
        'gstreamerAvailable': true,
        'ffmpegExternalKeys': true,
        'notes': 'GStreamer present; FFmpeg libavcodec detected; no platform '
            'CDM bundled; FFmpeg external keys fallback',
      });
      final linux = PlatformCdmRegistry.gstreamerAdapter(
        platform: 'linux',
        environment: const <String, String>{},
        nativeProbe: linuxProbe,
      );
      expect(linux.available, isFalse);
      expect(linux.supportsPlatformCdm, isFalse);
      expect(linux.supportsExternalKeys, isTrue);
      expect(linux.supportsEncryptedMse, isTrue);
      expect(linux.mode, 'external_keys');
      expect(linux.keySystems, isEmpty);
      expect(linux.notes.toLowerCase(), contains('ffmpeg'));
      expect(linux.platformDetected, isTrue);
    });

    test('probeNativeCapabilities caches and respects refresh', () async {
      mock.on('probeCapabilities', (call) {
        final refresh = _args(call)['forceRefresh'] == true;
        return _probeMap(
          platform: 'android',
          backend: 'android_mediadrm',
          notes: refresh ? 'refreshed' : 'cached',
        );
      });
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final first = await PlatformCdmRegistry.probeNativeCapabilities(
        channel: cdm,
        platform: 'android',
        refresh: true,
      );
      expect(first.available, isTrue);
      expect(first.notes, 'refreshed');
      final second = await PlatformCdmRegistry.probeNativeCapabilities(
        channel: cdm,
        platform: 'android',
      );
      expect(second.notes, 'refreshed');
      expect(mock.methods, <String>['probeCapabilities']);
      final third = await PlatformCdmRegistry.probeNativeCapabilities(
        channel: cdm,
        platform: 'android',
        refresh: true,
      );
      expect(third.notes, 'refreshed');
      expect(mock.methods, <String>['probeCapabilities', 'probeCapabilities']);
    });

    test('selectNative falls back to FFmpeg when plugin is missing', () async {
      mock.uninstall();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final selected = await PlatformCdmRegistry.selectNative(
        capabilities: _ffmpegCaps(),
        platform: 'android',
        environment: const <String, String>{},
        nativeChannel: cdm,
        refresh: true,
      );
      expect(selected, isA<ExternalKeyCdmAdapter>());
      expect(selected.available, isTrue);
      expect(selected.supportsPlatformCdm, isFalse);
    });

    test('selectNative picks mock native probe and describeAllNative reflects it',
        () async {
      mock.on('probeCapabilities', (_) => _probeMap(
            platform: 'windows',
            backend: 'windows_media_foundation',
            keySystems: <String>['com.microsoft.playready'],
          ));
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final all = await PlatformCdmRegistry.describeAllNative(
        capabilities: _ffmpegCaps(),
        platform: 'windows',
        environment: const <String, String>{},
        nativeChannel: cdm,
        refresh: true,
      );
      final windows =
          all.firstWhere((a) => a.id == 'windows_media_foundation');
      expect(windows.available, isTrue);
      expect(windows.keySystems, contains(kCdmKeySystemPlayReady));
      final android = all.firstWhere((a) => a.id == 'android_mediadrm');
      expect(android.platformSupported, isFalse);
      expect(android.available, isFalse);
      // Android adapter must ignore the Windows probe.
      expect(android.keySystems, const <String>['com.widevine.alpha']);

      final selected = await PlatformCdmRegistry.selectNative(
        capabilities: _ffmpegCaps(),
        platform: 'windows',
        environment: const <String, String>{},
        nativeChannel: cdm,
        refresh: true,
      );
      expect(selected, isA<NativePlatformCdmAdapter>());
      expect(selected.id, 'windows_media_foundation');
    });
  });

  group('NativePlatformCdmAdapter session operations and licensing', () {
    NativePlatformCdmAdapter androidAdapterWithChannel(
      NativeCdmChannel cdm,
      Map<String, Object?> probeMap,
    ) {
      return PlatformCdmRegistry.androidAdapter(
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: NativeCdmCapabilities.fromMap(probeMap),
        channel: cdm,
      );
    }

    test('exposes session operations through the native channel', () async {
      mock.on('createSession', (_) => <String, Object?>{'sessionId': 's-1'});
      mock.on('openSession', (_) => <String, Object?>{'sessionId': 's-open'});
      mock.on('generateRequest', (_) => <String, Object?>{
            'requestHex': '0a0b',
            'requestBytes': Uint8List.fromList(<int>[10, 11]),
          });
      mock.on('updateLicense', (_) => <String, Object?>{
            'ok': true,
            'keyStatuses': <String, Object?>{_kid: 'usable'},
          });
      mock.on('getKeyStatus', (_) => <String, Object?>{
            'keyStatuses': <String, Object?>{_kid: 'usable'},
          });
      mock.on('closeSession', (_) => <String, Object?>{'closed': true});
      mock.on('release', (_) => <String, Object?>{'ok': true});
      mock.install();

      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = androidAdapterWithChannel(
        cdm,
        _probeMap(platform: 'android', backend: 'android_mediadrm'),
      );

      final s = await adapter.createSession(
        keySystem: kCdmKeySystemWidevine,
        initDataHex: _kid,
        mime: 'video/mp4',
      );
      expect(s.sessionId, 's-1');
      final opened = await adapter.openSession(keySystem: 'widevine');
      expect(opened.sessionId, 's-open');
      final req = await adapter.generateRequest(sessionId: 's-1');
      expect(req.requestHex, '0a0b');
      final lic = await adapter.updateLicense(
        sessionId: 's-1',
        responseHex: '0c0d',
      );
      expect(lic.ok, isTrue);
      expect(lic.keyStatuses[_kid], 'usable');
      final status = await adapter.getKeyStatus('s-1');
      expect(status.hasUsableKey, isTrue);
      await adapter.closeSession('s-1');
      await adapter.release();
      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'createSession',
          'openSession',
          'generateRequest',
          'updateLicense',
          'getKeyStatus',
          'closeSession',
          'release',
        ]),
      );
      final stream = adapter.events;
      expect(stream, isNotNull);
    });

    test('session operations throw MISSING_PLUGIN without channel', () async {
      final adapter = PlatformCdmRegistry.androidAdapter(
        platform: 'android',
        environment: const <String, String>{},
        nativeProbe: NativeCdmCapabilities.fromMap(
          _probeMap(platform: 'android', backend: 'android_mediadrm'),
        ),
      );
      await expectLater(
        adapter.createSession(keySystem: 'widevine'),
        throwsA(isA<NativeCdmException>()
            .having((e) => e.code, 'code', 'MISSING_PLUGIN')),
      );
      final probes = await adapter.probeCapabilities();
      expect(probes.available, isFalse);
      expect(probes.missingPlugin, isTrue);
    });

    test('acquireLicense drives native session and returns license status',
        () async {
      mock.on('createSession', (_) => <String, Object?>{'sessionId': 'sess-1'});
      mock.on('generateRequest', (_) => <String, Object?>{
            'requestHex': '0102',
            'requestBytes': Uint8List.fromList(<int>[1, 2]),
          });
      mock.on('updateLicense', (_) => <String, Object?>{
            'ok': true,
            'keyStatuses': <String, Object?>{_kid: 'usable'},
          });
      mock.on('getKeyStatus', (_) => <String, Object?>{
            'statuses': <String, Object?>{_kid: 'usable'},
          });
      mock.on('closeSession', (_) => <String, Object?>{'closed': true});
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = androidAdapterWithChannel(
        cdm,
        _probeMap(platform: 'android', backend: 'android_mediadrm'),
      );
      var responderCalls = 0;
      final request = EmeHostRequest(
        id: 7,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        sessionId: 'sess-1',
        initDataType: 'cenc',
        initDataHex: _kid,
      );
      final response = await adapter.acquireLicense(
        request,
        responder: (req) async {
          responderCalls++;
          expect(req.id, 7);
          return <String, Object?>{'licenseHex': '090807'};
        },
      );
      expect(responderCalls, 1);
      expect(response, isNotNull);
      expect(response!.resolvedLicenseHex, '090807');
      expect(response.status, 'usable');
      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'createSession',
          'generateRequest',
          'updateLicense',
          'getKeyStatus',
        ]),
      );
      final createArgs = _args(mock.calls.first);
      expect(createArgs['initDataHex'], _kid);
      expect(createArgs['keySystem'], kCdmKeySystemWidevine);
      final updateArgs = _args(
        mock.calls.firstWhere((c) => c.method == 'updateLicense'),
      );
      expect(updateArgs['responseHex'], '090807');
      expect(updateArgs['responseBytes'], <int>[9, 8, 7]);
    });

    test('acquireLicense returns responder external keys without native session',
        () async {
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = androidAdapterWithChannel(
        cdm,
        _probeMap(platform: 'android', backend: 'android_mediadrm'),
      );
      final request = EmeHostRequest(
        id: 8,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        initDataHex: _kid,
      );
      final response = await adapter.acquireLicense(
        request,
        responder: (req) => <String, Object?>{
          'keyMap': <String, String>{_kid: _key},
        },
      );
      expect(response, isNotNull);
      expect(response!.keys.single.kidHex, _kid);
      expect(response.keys.single.keyHex, _key);
      expect(mock.calls, isEmpty);
    });

    test('acquireLicense falls back to external keys when native update fails',
        () async {
      mock.on('createSession', (_) => <String, Object?>{'sessionId': 'sess-f'});
      mock.on('generateRequest', (_) => <String, Object?>{'requestHex': '01'});
      mock.on('updateLicense', (_) {
        throw PlatformException(code: 'LICENSE_REJECTED', message: 'denied');
      });
      mock.on('closeSession', (_) => <String, Object?>{'closed': true});
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = androidAdapterWithChannel(
        cdm,
        _probeMap(platform: 'android', backend: 'android_mediadrm'),
      );
      final request = EmeHostRequest(
        id: 9,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        initDataType: 'keyids',
        initDataHex: _kid,
      );
      final fallback = await adapter.acquireLicense(
        request,
        responder: (req) => <String, Object?>{'licenseHex': '090807'},
        externalKeys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
      );
      expect(fallback, isNotNull);
      expect(fallback!.keys.single.kidHex, _kid);
      expect(fallback.keys.single.keyHex, _key);
      expect(mock.methods.contains('closeSession'), isTrue);

      mock.handlers['closeSession'] = (_) => <String, Object?>{'closed': true};
      final errorResponse = await adapter.acquireLicense(
        request,
        responder: (req) => <String, Object?>{'licenseHex': '090807'},
      );
      expect(errorResponse, isNotNull);
      expect(errorResponse!.error, contains('Native CDM session failed'));
    });

    test('acquireLicense without responder uses external key fallback',
        () async {
      mock.install();
      final cdm = NativeCdmChannel(channel: channel);
      addTearDown(cdm.dispose);
      final adapter = androidAdapterWithChannel(
        cdm,
        _probeMap(platform: 'android', backend: 'android_mediadrm'),
      );
      final request = EmeHostRequest(
        id: 10,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        initDataHex: _kid,
      );
      final response = await adapter.acquireLicense(
        request,
        externalKeys: <MediaDrmKey>[MediaDrmKey.parse(_kid, _key)],
      );
      expect(response, isNotNull);
      expect(response!.keys.single.kidHex, _kid);
      expect(mock.calls, isEmpty);
    });

    test('unavailable native adapter acquisition is null', () async {
      final unavailable = NativePlatformCdmAdapter(
        const CdmCapabilities(
          id: 'android_mediadrm',
          displayName: 'Android MediaDrm / Media3',
          platform: 'android',
          mode: 'none',
          available: false,
          platformSupported: true,
          supportsPlatformCdm: false,
          supportsExternalKeys: true,
        ),
      );
      expect(
        await unavailable.acquireLicense(
          const EmeHostRequest(id: 1, type: 'generateRequest'),
          responder: (req) => <String, Object?>{'licenseHex': '00'},
        ),
        isNull,
      );
    });
  });
}

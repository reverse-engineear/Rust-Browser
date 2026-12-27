import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/media/native_mse_channel.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _key = '00112233445566778899aabbccddeeff';
const String _mime = defaultMseMime;

class _LinuxMseMock {
  _LinuxMseMock({required this.channel});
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
  if (call.arguments is! Map) return <String, Object?>{};
  return Map<String, Object?>.from(call.arguments as Map);
}

Map<String, Object?> _linuxProbeMap({
  bool available = true,
  bool supportsEncrypted = false,
  bool ffmpegFound = true,
  String notes =
      'Linux GStreamer MSE backend available: temp-file SourceBuffer storage '
      '+ playbin pipeline playback attempted via dlopen; FFmpeg external-key '
      'MSE fallback detected; no GStreamer CDM decryptor bundled',
  String? reason,
}) {
  return <String, Object?>{
    'protocolVersion': kNativeMseProtocolVersion,
    'platform': 'linux',
    'backend': 'linux_gstreamer',
    'available': available,
    'platformDetected': true,
    'supportsSourceBuffer': available,
    'supportsPlayback': available,
    'supportsSeek': available,
    'supportsPositionEvents': available,
    'supportsEncrypted': supportsEncrypted,
    'encryptedFallback': true,
    'externalKeyFallback': true,
    'fallbackAvailable': true,
    'supportsExternalKeys': ffmpegFound,
    'supportsEncryptedMse': false,
    'supportsMediaDrm': false,
    'supportsVideoSurface': false,
    'media3Available': false,
    'exoPlayerAvailable': false,
    'maxAppendBytes': kNativeMseDefaultMaxAppendBytes,
    'maxSessionBytes': kNativeMseDefaultMaxSessionBytes,
    'maxSourceBuffers': kNativeMseDefaultMaxSourceBuffers,
    'maxSessions': 8,
    'supportedMimeTypes': available
        ? <String>[
            'video/mp4; codecs="avc1.42E01E"',
            'video/mp4; codecs="avc1.42E01E, mp4a.40.2"',
            'audio/mp4; codecs="mp4a.40.2"',
            'video/webm; codecs="vp9, opus"',
            'audio/webm; codecs="opus"',
          ]
        : <String>[],
    'codecs': <String, Object?>{
      'video.h264': available,
      'video.vp9': available,
      'audio.aac': available,
      'audio.opus': available,
    },
    'gstreamerAvailable': available,
    'gstreamerPlayback': available,
    'gstreamerAppAvailable': true,
    'gstreamerPbUtilsAvailable': true,
    'gstreamerLaunch': true,
    'gstreamerDecryptor': false,
    'ffmpegAvailable': ffmpegFound,
    'libavcodecAvailable': ffmpegFound,
    'ffmpegCli': ffmpegFound,
    'ffplayCli': false,
    'ffmpegExternalKeys': ffmpegFound,
    'tempFileAccumulation': true,
    'appsrcAvailable': true,
    'playbackSurfaceAttached': false,
    'notes': notes,
    if (reason != null) 'reason': reason,
  };
}

Map<String, Object?> _linuxStateMap({
  String sessionId = 'mse-linux-1',
  String readyState = 'open',
  double durationMs = 1000.0,
  int bytesWritten = 0,
  int chunks = 0,
  bool encrypted = false,
  int keyCount = 0,
}) {
  return <String, Object?>{
    'protocolVersion': kNativeMseProtocolVersion,
    'ok': true,
    'backend': 'linux_gstreamer',
    'sessionId': sessionId,
    'mime': _mime,
    'readyState': readyState,
    'duration': durationMs / 1000.0,
    'durationMs': durationMs,
    'error': null,
    'encrypted': encrypted,
    'keyCount': keyCount,
    'decrypted': false,
    'decoding': false,
    'width': 0,
    'height': 0,
    'bytesWritten': bytesWritten,
    'chunks': chunks,
    'buffered': <Object?>[
      <Object?>[0.0, durationMs / 1000.0],
    ],
    'sourceBuffers': <Object?>[
      <String, Object?>{
        'id': 1,
        'mime': _mime,
        'path': '',
        'bytes': bytesWritten,
        'chunks': chunks,
        'removed': false,
        'updating': false,
        'encrypted': encrypted,
      },
    ],
    'ended': readyState == 'ended',
    'closed': readyState == 'closed',
    'state': 'idle',
    'playbackState': 'idle',
    'playing': false,
    'positionMs': 0.0,
    'tempPath': '',
    'pipelineState': 'unavailable',
    'playbackAvailable': true,
    'gstreamerDecryptor': false,
    'ffmpegExternalKeys': true,
  };
}

void _installLinuxHandlers(_LinuxMseMock mock, {bool available = true}) {
  mock.on('probeCapabilities', (_) => _linuxProbeMap(available: available));
  mock.on('createSession', (_) => <String, Object?>{
        'protocolVersion': kNativeMseProtocolVersion,
        'ok': true,
        'sessionId': 'mse-linux-1',
        'mime': _mime,
        'state': 'open',
        'readyState': 'open',
        'backend': 'linux_gstreamer',
        'playbackAvailable': available,
        'ffmpegExternalKeys': true,
      });
  mock.on('createSourceBuffer', (call) => <String, Object?>{
        'ok': true,
        'sessionId': 'mse-linux-1',
        'sourceBufferId': _args(call)['sourceBufferId'] ?? 1,
        'mime': _mime,
        'encrypted': false,
      });
  mock.on('appendBuffer', (call) => <String, Object?>{
        ..._linuxStateMap(
          bytesWritten: _args(call)['byteLength'] as int? ?? 0,
          chunks: 1,
        ),
      });
  mock.on('addKey', (_) => <String, Object?>{
        'protocolVersion': kNativeMseProtocolVersion,
        'ok': true,
        'stored': true,
        'injected': false,
        'keyCount': 1,
        'encrypted': true,
        'decrypted': false,
        'decryptorAvailable': false,
        'fallback': 'ffmpeg_external_keys',
        'ffmpegExternalKeys': true,
        'externalKeyFallback': true,
        'fallbackAvailable': true,
        'reason':
            'GStreamer CDM decryptor unavailable; parsed key stored for '
            'FFmpeg external-key MSE fallback',
      });
  mock.on('getState', (_) => _linuxStateMap());
  mock.on('play', (_) => <String, Object?>{
        'ok': true,
        'backend': 'linux_gstreamer',
        'sessionId': 'mse-linux-1',
        'playing': true,
        'playbackState': 'playing',
        'state': 'playing',
        'positionMs': 0.0,
        'durationMs': 1000.0,
        'readyState': 'open',
        'pipelineState': 'playing',
      });
  mock.on('pause', (_) => <String, Object?>{
        'ok': true,
        'playing': false,
        'playbackState': 'paused',
        'state': 'paused',
      });
  mock.on('seek', (call) => <String, Object?>{
        'ok': true,
        'positionMs': _args(call)['positionMs'],
        'durationMs': 1000.0,
        'seekApplied': true,
      });
  mock.on('getPosition', (_) => <String, Object?>{
        'ok': true,
        'positionMs': 250.0,
        'durationMs': 1000.0,
        'state': 'playing',
        'playing': true,
      });
  mock.on('closeSession', (_) => <String, Object?>{
        'ok': true,
        'sessionId': 'mse-linux-1',
        'closed': true,
      });
  mock.on('release', (_) => <String, Object?>{
        'ok': true,
        'released': 1,
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(kNativeMseChannelName);
  late _LinuxMseMock mock;

  setUp(() {
    mock = _LinuxMseMock(channel: channel);
  });

  tearDown(() async {
    mock.uninstall();
  });

  group('Linux MSE capability normalization', () {
    test('normalizes linux_gstreamer capabilities and fallback signals', () {
      final caps = NativeMseCapabilities.fromMap(_linuxProbeMap());
      expect(caps.protocolVersion, kNativeMseProtocolVersion);
      expect(caps.platform, 'linux');
      expect(caps.backend, 'linux_gstreamer');
      expect(caps.available, isTrue);
      expect(caps.supportsSourceBuffer, isTrue);
      expect(caps.supportsPlayback, isTrue);
      expect(caps.supportsSeek, isTrue);
      expect(caps.supportsPositionEvents, isTrue);
      expect(caps.supportsEncrypted, isFalse);
      expect(caps.encryptedFallback, isTrue);
      expect(caps.fallbackAvailable, isTrue);
      expect(caps.supportsMediaDrm, isFalse);
      expect(caps.supportsVideoSurface, isFalse);
      expect(caps.maxAppendBytes, kNativeMseDefaultMaxAppendBytes);
      expect(caps.maxSessionBytes, kNativeMseDefaultMaxSessionBytes);
      expect(caps.maxSourceBuffers, kNativeMseDefaultMaxSourceBuffers);
      expect(caps.notes.toLowerCase(), contains('gstreamer'));
      expect(caps.notes.toLowerCase(), contains('ffmpeg'));
      expect(caps.codecs['video.h264'], isTrue);
      expect(caps.codecs['audio.opus'], isTrue);
      expect(
        caps.isTypeSupported('VIDEO/MP4; CODECS="AVC1.42e01e"'),
        isTrue,
      );
      expect(caps.isTypeSupported('video/webm; codecs="vp9, opus"'), isTrue);
      expect(caps.isTypeSupported('video/unknown'), isFalse);
      expect(caps.raw['gstreamerDecryptor'], isFalse);
      expect(caps.raw['ffmpegExternalKeys'], isTrue);
      expect(caps.raw['supportsVideoSurface'], isFalse);
      final json = caps.toJson();
      expect(json['platform'], 'linux');
      expect(json['backend'], 'linux_gstreamer');
      expect(json['supportsEncrypted'], isFalse);
      expect(json['fallbackAvailable'], isTrue);
    });

    test('defaults missing linux backend and preserves honest unavailable map',
        () {
      final defaulted = NativeMseCapabilities.fromMap(<String, Object?>{
        'platform': 'linux',
        'available': true,
      });
      expect(defaulted.backend, 'linux_gstreamer');

      final unavailable = NativeMseCapabilities.fromMap(<String, Object?>{
        'platform': 'linux',
        'backend': 'linux_gstreamer',
        'available': false,
        'supportsSourceBuffer': false,
        'supportsPlayback': false,
        'supportsSeek': false,
        'supportsPositionEvents': false,
        'encryptedFallback': true,
        'externalKeyFallback': true,
        'fallbackAvailable': true,
        'ffmpegExternalKeys': true,
        'notes': 'GStreamer playbin symbols unavailable; FFmpeg fallback applies',
        'reason': 'GStreamer playbin symbols unavailable',
      });
      expect(unavailable.available, isFalse);
      expect(unavailable.backend, 'linux_gstreamer');
      expect(unavailable.platform, 'linux');
      expect(unavailable.encryptedFallback, isTrue);
      expect(unavailable.fallbackAvailable, isTrue);
      expect(unavailable.notes.toLowerCase(), contains('fallback'));
      expect(unavailable.reason, contains('playbin'));
      expect(unavailable.isTypeSupported(_mime), isFalse);
    });

    test('boolean probe reports linux_gstreamer backend on Linux', () async {
      if (!Platform.isLinux) {
        return;
      }
      mock.on('probeCapabilities', (_) => true);
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);
      final caps = await mse.probeCapabilities();
      expect(caps.available, isTrue);
      expect(caps.platform, 'linux');
      expect(caps.backend, 'linux_gstreamer');
    });
  });

  group('Linux MSE channel protocol', () {
    test('normalizes linux append/addKey/state/close responses', () async {
      _installLinuxHandlers(mock);
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final session = await mse.createSession(mime: _mime, autoPlay: false);
      expect(session.sessionId, 'mse-linux-1');
      final sb = await mse.createSourceBuffer(
        sessionId: session.sessionId,
        mime: _mime,
        sourceBufferId: 1,
      );
      expect(sb.id, 1);

      final bytes = Uint8List.fromList(<int>[0, 1, 2, 3]);
      final appended = await mse.appendBuffer(
        sessionId: session.sessionId,
        sourceBufferId: sb.id,
        bytes: bytes,
        mime: _mime,
      );
      expect(appended['ok'], isTrue);
      expect(appended['bytesWritten'], 4);

      final key = await mse.addKey(
        sessionId: session.sessionId,
        keyIdHex: _kid,
        keyHex: _key,
        ivHex: '0102030405060708',
      );
      expect(key['ok'], isTrue);
      expect(key['stored'], isTrue);
      expect(key['injected'], isFalse);
      expect(key['fallback'], 'ffmpeg_external_keys');
      expect(key['ffmpegExternalKeys'], isTrue);

      final state = await mse.getState(
        sessionId: session.sessionId,
        numericId: 3,
      );
      expect(state.id, 3);
      expect(state.readyState, 'open');
      expect(state.durationMs, 1000.0);
      expect(state.rawTempPath, isEmpty);

      final closed = await mse.closeSession(session.sessionId);
      expect(closed['closed'], isTrue);
      final released = await mse.release();
      expect(released['ok'], isTrue);
      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'createSession',
          'createSourceBuffer',
          'appendBuffer',
          'addKey',
          'getState',
          'closeSession',
          'release',
        ]),
      );
    });
  });

  group('Linux NativeMsePlayerController', () {
    test('uses native linux backend and surfaces key fallback honesty',
        () async {
      _installLinuxHandlers(mock);
      mock.install();
      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final controller = NativeMsePlayerController(
        channel: nativeChannel,
        mime: _mime,
        autoPlay: false,
      );
      addTearDown(controller.dispose);
      await controller.ready;

      expect(controller.usingFallback, isFalse);
      expect(controller.backend, 'native');
      expect(controller.platformBackend, 'linux_gstreamer');
      expect(controller.capabilities?.platform, 'linux');
      expect(controller.capabilities?.backend, 'linux_gstreamer');
      expect(controller.supported, isTrue);
      expect(controller.sessionReady, isTrue);
      expect(controller.supportsEncrypted, isFalse);
      expect(controller.error, isNull);

      await controller.appendBuffer(Uint8List.fromList(<int>[1, 2, 3, 4]));
      expect(controller.state?.bytesWritten, 4);

      await expectLater(
        controller.addKey(_kid, _key),
        throwsA(isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('FFmpeg external-key fallback'),
        )),
      );
      expect(controller.error, contains('GStreamer CDM decryptor'));
      expect(controller.encrypted, isFalse);

      await controller.play();
      expect(controller.playing, isTrue);
      await controller.pause();
      expect(controller.playing, isFalse);
      await controller.seek(500.0);
      expect(controller.positionMs, 500.0);
      final pos = await controller.getPosition();
      expect(pos.positionMs, 250.0);
      await controller.close();
      expect(controller.isClosed, isTrue);
    });

    test('unavailable Linux probe falls back honestly / disables fallback',
        () async {
      final unavailableNotes =
          'GStreamer playbin symbols unavailable; FFmpeg MSE fallback applies';
      mock.on('probeCapabilities', (_) => _linuxProbeMap(
            available: false,
            notes: unavailableNotes,
            reason: 'GStreamer playbin symbols unavailable',
          ));
      mock.install();

      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final noFallback = NativeMsePlayerController(
        channel: nativeChannel,
        mime: _mime,
        autoPlay: false,
        allowFallback: false,
      );
      addTearDown(noFallback.dispose);
      await noFallback.ready;
      expect(noFallback.usingFallback, isFalse);
      expect(noFallback.supported, isFalse);
      expect(noFallback.error, contains('GStreamer playbin'));

      // createMseControllerAsync probes native Linux first; when unavailable it
      // returns a concrete FFmpeg MsePlayerController.
      final fallback = await createMseControllerAsync(
        mime: _mime,
        autoPlay: false,
        channel: nativeChannel,
      );
      addTearDown(fallback.dispose);
      expect(fallback, isA<MsePlayerController>());
    });

    test('createMseControllerAsync selects native controller when Linux ready',
        () async {
      _installLinuxHandlers(mock);
      mock.install();
      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final controller = await createMseControllerAsync(
        mime: _mime,
        autoPlay: false,
        channel: nativeChannel,
      );
      addTearDown(controller.dispose);
      expect(controller, isA<NativeMsePlayerController>());
      final native = controller as NativeMsePlayerController;
      await native.ready;
      expect(native.usingFallback, isFalse);
      expect(native.platformBackend, 'linux_gstreamer');
      expect(native.capabilities?.backend, 'linux_gstreamer');
    });
  });
}

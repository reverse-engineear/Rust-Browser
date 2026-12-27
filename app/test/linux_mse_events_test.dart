import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/media/native_mse_channel.dart';

const String _mime = defaultMseMime;

class _MseEventsMock {
  _MseEventsMock(this.channel);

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

Future<void> _platformEvent(String method, Object? args) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    kNativeMseChannelName,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
    (_) {},
  );
}

Map<String, Object?> _probeMap({
  bool available = true,
  bool frameBridge = true,
  bool eventPump = true,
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
    'supportsEncrypted': false,
    'encryptedFallback': true,
    'externalKeyFallback': true,
    'fallbackAvailable': true,
    'supportsExternalKeys': true,
    'supportsVideoSurface': false,
    'frameBridge': frameBridge,
    'supportsVideoFrameBridge': frameBridge,
    'videoSink': frameBridge ? 'appsink' : 'none',
    'gstreamerAppsink': frameBridge,
    'eventPump': eventPump,
    'supportsVolume': available,
    'gstreamerAvailable': available,
    'gstreamerPlayback': available,
    'gstreamerAppAvailable': true,
    'gstreamerPbUtilsAvailable': true,
    'gstreamerLaunch': true,
    'gstreamerDecryptor': false,
    'ffmpegAvailable': true,
    'ffmpegExternalKeys': true,
    'tempFileAccumulation': true,
    'playbackSurfaceAttached': false,
    'maxAppendBytes': kNativeMseDefaultMaxAppendBytes,
    'maxSessionBytes': kNativeMseDefaultMaxSessionBytes,
    'maxSourceBuffers': kNativeMseDefaultMaxSourceBuffers,
    'maxSessions': 8,
    'supportedMimeTypes': <String>[
      'video/mp4; codecs="avc1.42E01E"',
      'video/mp4; codecs="avc1.42E01E, mp4a.40.2"',
    ],
    'codecs': <String, Object?>{
      'video.h264': true,
      'audio.aac': true,
    },
    'notes': 'Linux GStreamer MSE backend available',
  };
}

Map<String, Object?> _stateMap({
  String sessionId = 'mse-linux-events-1',
  String readyState = 'open',
  double durationMs = 1000.0,
  double positionMs = 0.0,
  double volume = 1.0,
  bool muted = false,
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
    'encrypted': false,
    'keyCount': 0,
    'decrypted': false,
    'decoding': false,
    'width': 0,
    'height': 0,
    'volume': volume,
    'muted': muted,
    'bytesWritten': 0,
    'chunks': 0,
    'buffered': <Object?>[
      <Object?>[0.0, durationMs / 1000.0],
    ],
    'sourceBuffers': <Object?>[
      <String, Object?>{
        'id': 1,
        'mime': _mime,
        'path': '',
        'bytes': 0,
        'chunks': 0,
        'removed': false,
        'updating': false,
        'encrypted': false,
      },
    ],
    'ended': readyState == 'ended',
    'closed': readyState == 'closed',
    'state': 'idle',
    'playbackState': 'idle',
    'playing': false,
    'positionMs': positionMs,
    'tempPath': '',
    'pipelineState': 'unavailable',
    'playbackAvailable': true,
    'gstreamerDecryptor': false,
    'ffmpegExternalKeys': true,
    'frameBridge': true,
    'hasVideoFrame': false,
    'frameSerial': 0,
  };
}

Uint8List _rgbaBytes(int width, int height) {
  final out = Uint8List(width * height * 4);
  for (var i = 0; i < out.length; i++) {
    out[i] = i & 0xff;
  }
  return out;
}

Map<String, Object?> _rgbaFrameResponse({
  int width = 2,
  int height = 2,
  int serial = 1,
  String format = 'RGBA',
  Uint8List? bytes,
  double ptsMs = 42.5,
  double durationMs = 33.3,
}) {
  final payload = bytes ?? _rgbaBytes(width, height);
  return <String, Object?>{
    'protocolVersion': kNativeMseProtocolVersion,
    'ok': true,
    'available': true,
    'hasFrame': true,
    'frameBridge': true,
    'sessionId': 'mse-linux-events-1',
    'width': width,
    'height': height,
    'format': format,
    'byteLength': payload.length,
    'bytesBase64': base64Encode(payload),
    'ptsMs': ptsMs,
    'durationMs': durationMs,
    'frameSerial': serial,
  };
}

void _installSessionHandlers(
  _MseEventsMock mock, {
  bool frameBridge = true,
  Map<String, Object?>? Function()? frameProvider,
}) {
  mock.on('probeCapabilities',
      (_) => _probeMap(frameBridge: frameBridge, eventPump: true));
  mock.on('createSession', (_) => <String, Object?>{
        'ok': true,
        'sessionId': 'mse-linux-events-1',
        'mime': _mime,
        'state': 'open',
        'readyState': 'open',
        'backend': 'linux_gstreamer',
      });
  mock.on('createSourceBuffer', (call) => <String, Object?>{
        'ok': true,
        'sessionId': 'mse-linux-events-1',
        'sourceBufferId': _args(call)['sourceBufferId'] ?? 1,
        'mime': _mime,
        'encrypted': false,
      });
  mock.on('getState', (_) => _stateMap());
  mock.on('play', (_) => <String, Object?>{
        ..._stateMap(),
        'playing': true,
        'playbackState': 'playing',
        'state': 'playing',
        'pipelineState': 'playing',
      });
  mock.on('pause', (_) => <String, Object?>{
        ..._stateMap(),
        'playing': false,
        'playbackState': 'paused',
        'state': 'paused',
      });
  mock.on('seek', (call) => <String, Object?>{
        ..._stateMap(),
        'positionMs': _args(call)['positionMs'],
        'seekApplied': true,
      });
  mock.on('getPosition', (_) => <String, Object?>{
        'ok': true,
        'positionMs': 250.0,
        'durationMs': 1000.0,
        'state': 'playing',
        'playing': true,
      });
  mock.on('takeVideoFrame', (call) {
    final args = _args(call);
    final provider = frameProvider;
    final frame = provider?.call();
    if (frame != null) return frame;
    return <String, Object?>{
      'protocolVersion': kNativeMseProtocolVersion,
      'ok': true,
      'available': false,
      'hasFrame': false,
      'frameBridge': frameBridge,
      'sessionId': args['sessionId'],
      'reason': frameBridge
          ? 'No decoded video frame available yet'
          : 'GStreamer appsink symbols unavailable; frame bridge disabled',
    };
  });
  mock.on('setVolume', (call) {
    final args = _args(call);
    return <String, Object?>{
      ..._stateMap(),
      'volume': args['volume'],
    };
  });
  mock.on('mute', (call) {
    final args = _args(call);
    return <String, Object?>{
      ..._stateMap(),
      'muted': args['muted'],
    };
  });
  mock.on('closeSession', (_) => <String, Object?>{
        'ok': true,
        'sessionId': 'mse-linux-events-1',
        'closed': true,
      });
  mock.on('release', (_) => <String, Object?>{'ok': true, 'released': 1});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(kNativeMseChannelName);
  late _MseEventsMock mock;

  setUp(() {
    mock = _MseEventsMock(channel);
  });

  tearDown(() {
    mock.uninstall();
  });

  group('Linux MSE event capabilities and normalization', () {
    test('normalizes frameBridge/eventPump/supportsVolume capabilities', () {
      final caps = NativeMseCapabilities.fromMap(_probeMap());
      expect(caps.platform, 'linux');
      expect(caps.backend, 'linux_gstreamer');
      expect(caps.available, isTrue);
      expect(caps.supportsVideoSurface, isFalse);
      expect(caps.frameBridge, isTrue);
      expect(caps.eventPump, isTrue);
      expect(caps.supportsVolume, isTrue);
      expect(caps.raw['videoSink'], 'appsink');
      expect(caps.raw['gstreamerAppsink'], isTrue);
      expect(caps.toJson()['frameBridge'], isTrue);
      expect(caps.toJson()['eventPump'], isTrue);
    });

    test('reports frameBridge false honestly when appsink is unavailable', () {
      final caps = NativeMseCapabilities.fromMap(
        _probeMap(frameBridge: false, eventPump: false),
      );
      expect(caps.available, isTrue);
      expect(caps.frameBridge, isFalse);
      expect(caps.eventPump, isFalse);
      expect(caps.raw['videoSink'], 'none');
      expect(caps.toJson()['frameBridge'], isFalse);
    });

    test('normalizes durationChanged/streamStart/ended/error event maps', () {
      final duration = NativeMseEvent.fromMap(<String, Object?>{
        'type': 'duration_changed',
        'sessionId': 'mse-linux-events-1',
        'durationMs': 4321.0,
      });
      expect(duration.type, 'durationChanged');
      expect(duration.durationMs, 4321.0);

      final stream = NativeMseEvent.fromMap(<String, Object?>{
        'eventType': 'stream-start',
        'sessionId': 'mse-linux-events-1',
        'pipelineState': 'playing',
      });
      expect(stream.type, 'streamStart');

      final ended = NativeMseEvent.fromMap(<String, Object?>{
        'type': 'ended',
        'sessionId': 'mse-linux-events-1',
        'readyState': 'ended',
      });
      expect(ended.type, 'ended');
      expect(ended.readyState, 'ended');

      final error = NativeMseEvent.fromMap(<String, Object?>{
        'type': 'error',
        'code': 'GSTREAMER_ERROR',
        'message': 'sink failed',
      });
      expect(error.isError, isTrue);
      expect(error.code, 'GSTREAMER_ERROR');
      expect(error.message, 'sink failed');
    });

    test('dispatches updateend/ended/error through the events map', () async {
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final updateFuture = mse.eventsFor('updateend').first;
      final endedFuture = mse.eventsFor('ended').first;
      final errorFuture = mse.eventsFor('error').first;
      final allFuture = mse.eventsFor('*').take(3).toList();

      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'updateend',
        'sessionId': 'mse-linux-events-1',
        'sourceBufferId': 1,
        'readyState': 'open',
      });
      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'ended',
        'sessionId': 'mse-linux-events-1',
        'readyState': 'ended',
        'positionMs': 1000.0,
      });
      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'error',
        'sessionId': 'mse-linux-events-1',
        'code': 'GSTREAMER_ERROR',
        'message': 'bus error',
      });

      expect((await updateFuture.timeout(const Duration(seconds: 2))).type,
          'updateend');
      expect((await endedFuture.timeout(const Duration(seconds: 2))).type,
          'ended');
      final error = await errorFuture.timeout(const Duration(seconds: 2));
      expect(error.type, 'error');
      expect(error.message, 'bus error');
      final all = await allFuture.timeout(const Duration(seconds: 2));
      expect(all.map((e) => e.type), <String>['updateend', 'ended', 'error']);
    });
  });

  group('NativeMseFrame payload validation', () {
    test('parses valid RGBA and I420 frames', () {
      final rgba = NativeMseFrame.fromResponse(_rgbaFrameResponse(serial: 7));
      expect(rgba.sessionId, 'mse-linux-events-1');
      expect(rgba.width, 2);
      expect(rgba.height, 2);
      expect(rgba.format, 'RGBA');
      expect(rgba.isRgba, isTrue);
      expect(rgba.isValid, isTrue);
      expect(rgba.bytes.length, 16);
      expect(rgba.bytes, _rgbaBytes(2, 2));
      expect(rgba.ptsMs, 42.5);
      expect(rgba.durationMs, 33.3);
      expect(rgba.frameSerial, 7);

      final i420Bytes = Uint8List(2 * 2 * 3 ~/ 2);
      i420Bytes.fillRange(0, i420Bytes.length, 0x80);
      final i420 = NativeMseFrame.fromResponse(<String, Object?>{
        ..._rgbaFrameResponse(
          width: 2,
          height: 2,
          format: 'I420',
          bytes: i420Bytes,
          serial: 8,
        ),
      });
      expect(i420.format, 'I420');
      expect(i420.isI420, isTrue);
      expect(i420.isValid, isTrue);
      expect(i420.bytes.length, 6);
    });

    test('returns null for honest unavailable/hasFrame=false responses', () {
      expect(
        NativeMseFrame.tryParse(<String, Object?>{
          'ok': true,
          'available': false,
          'hasFrame': false,
          'frameBridge': false,
          'reason': 'appsink unavailable',
        }),
        isNull,
      );
      expect(
        NativeMseFrame.tryParse(<String, Object?>{
          'ok': true,
          'available': true,
          'hasFrame': false,
        }),
        isNull,
      );
      expect(NativeMseFrame.tryParse(null), isNull);
    });

    test('rejects malformed dimensions, formats and payload lengths', () {
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ..._rgbaFrameResponse(),
          'width': 0,
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ..._rgbaFrameResponse(),
          'format': 'YUY2',
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ..._rgbaFrameResponse(),
          'width': 3,
          'height': 3,
          'format': 'I420',
          'bytesBase64': base64Encode(Uint8List(13)),
          'byteLength': 13,
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ..._rgbaFrameResponse(),
          'bytesBase64': base64Encode(Uint8List(8)),
          'byteLength': 8,
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ..._rgbaFrameResponse(),
          'bytesBase64': 'not-base64!!',
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(
          _rgbaFrameResponse(width: 4, height: 4),
          maxBytes: 16,
        ),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ..._rgbaFrameResponse(),
          'byteLength': 15,
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
    });

    test('rejects frame temp paths outside the secure rust_browser_mse dir',
        () {
      final base = <String, Object?>{
        ..._rgbaFrameResponse(),
      }..remove('bytesBase64');
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ...base,
          'bytesBase64': '',
          'path': '/tmp/evil/frame.rgba',
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(
        () => NativeMseFrame.fromResponse(<String, Object?>{
          ...base,
          'bytesBase64': '',
          'path': '/tmp/rust_browser_mse/../evil.rgba',
        }),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
    });
  });

  group('Linux MSE channel frame and volume protocol', () {
    test('invokes takeVideoFrame and parses frame payload', () async {
      _installSessionHandlers(
        mock,
        frameProvider: () => _rgbaFrameResponse(serial: 3),
      );
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final frame = await mse.takeVideoFrame(
        sessionId: 'mse-linux-events-1',
        consume: false,
      );
      expect(frame, isNotNull);
      expect(frame!.width, 2);
      expect(frame.height, 2);
      expect(frame.format, 'RGBA');
      expect(frame.bytes.length, 16);
      expect(frame.frameSerial, 3);
      final call = mock.calls.firstWhere((c) => c.method == 'takeVideoFrame');
      final args = _args(call);
      expect(args['sessionId'], 'mse-linux-events-1');
      expect(args['consume'], isFalse);
      expect(args['protocolVersion'], kNativeMseProtocolVersion);
    });

    test('reports no frame without throwing when frameBridge is false',
        () async {
      _installSessionHandlers(mock, frameBridge: false);
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final frame = await mse.takeVideoFrame(sessionId: 'mse-linux-events-1');
      expect(frame, isNull);
    });

    test('validates and invokes setVolume/mute', () async {
      _installSessionHandlers(mock);
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final volume = await mse.setVolume(
        sessionId: 'mse-linux-events-1',
        volume: 0.25,
      );
      expect(volume['volume'], 0.25);
      final muted = await mse.mute(
        sessionId: 'mse-linux-events-1',
        muted: true,
      );
      expect(muted['muted'], isTrue);
      expect(mock.methods, containsAllInOrder(<String>['setVolume', 'mute']));

      await expectLater(
        mse.setVolume(sessionId: 'mse-linux-events-1', volume: 2.0),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.setVolume(sessionId: 'mse-linux-events-1', volume: double.nan),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.takeVideoFrame(sessionId: ''),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
    });
  });

  group('NativeMsePlayerController Linux events and frames', () {
    test('handles durationChanged/ended/error events and frame stream',
        () async {
      _installSessionHandlers(
        mock,
        frameProvider: () => _rgbaFrameResponse(serial: 5),
      );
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
      expect(controller.platformBackend, 'linux_gstreamer');
      expect(controller.frameBridge, isTrue);
      expect(controller.lastFrame, isNull);

      final frames = <NativeMseFrame>[];
      final sub = controller.frameStream.listen(frames.add);
      addTearDown(sub.cancel);
      final frame = await controller.takeVideoFrame();
      expect(frame, isNotNull);
      expect(frame!.frameSerial, 5);
      expect(controller.lastFrame?.frameSerial, 5);
      expect(controller.frameCount, 1);
      expect(controller.frameSerial, 5);
      await Future<void>.delayed(Duration.zero);
      expect(frames.length, 1);
      expect(frames.single.bytes.length, 16);

      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'durationChanged',
        'sessionId': 'mse-linux-events-1',
        'durationMs': 2500.0,
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.durationMs, 2500.0);

      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'position',
        'sessionId': 'mse-linux-events-1',
        'positionMs': 500.0,
        'durationMs': 2500.0,
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.positionMs, 500.0);

      await controller.setVolume(0.5);
      expect(controller.volume, 0.5);
      await controller.setMuted(true);
      expect(controller.muted, isTrue);

      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'ended',
        'sessionId': 'mse-linux-events-1',
        'readyState': 'ended',
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.readyState, 'ended');
      expect(controller.playing, isFalse);

      await _platformEvent('mseEvents', <String, Object?>{
        'type': 'error',
        'sessionId': 'mse-linux-events-1',
        'code': 'GSTREAMER_ERROR',
        'message': 'bus decode error',
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.readyState, 'error');
      expect(controller.error, contains('bus decode error'));
      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'probeCapabilities',
          'createSession',
          'createSourceBuffer',
          'setVolume',
          'mute',
        ]),
      );
    });

    test('skips frame polling when frameBridge capability is false', () async {
      _installSessionHandlers(mock, frameBridge: false);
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

      expect(controller.frameBridge, isFalse);
      final frame = await controller.takeVideoFrame();
      expect(frame, isNull);
      expect(mock.methods, isNot(contains('takeVideoFrame')));
      controller.startFramePolling(interval: const Duration(milliseconds: 5));
      expect(controller.framePolling, isTrue);
      controller.stopFramePolling();
      expect(controller.framePolling, isFalse);
    });

    test('polling emits frames and stops cleanly', () async {
      var serial = 10;
      _installSessionHandlers(
        mock,
        frameProvider: () => _rgbaFrameResponse(serial: serial++),
      );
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

      final frames = <NativeMseFrame>[];
      final sub = controller.frameStream.listen(frames.add);
      addTearDown(sub.cancel);
      controller.startFramePolling(interval: const Duration(milliseconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      controller.stopFramePolling();
      expect(controller.framePolling, isFalse);
      expect(frames, isNotEmpty);
      expect(controller.lastFrame, isNotNull);
      expect(controller.frameCount, greaterThanOrEqualTo(1));
    });

    test('createMseControllerAsync still selects native Linux controller',
        () async {
      _installSessionHandlers(mock);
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
      expect(native.frameBridge, isTrue);
    });
  });
}

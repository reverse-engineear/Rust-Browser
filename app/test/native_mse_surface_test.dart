import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/media/native_mse_channel.dart';
import 'package:rust_browser/media/native_mse_surface.dart';
import 'package:rust_browser/ui/mse_player_ui.dart';

class _FakeNativeMseSource extends ChangeNotifier
    implements NativeMseSurfaceSource {
  @override
  bool frameBridge = true;
  @override
  bool usingFallback = false;
  @override
  bool supported = true;
  @override
  bool sessionReady = true;
  @override
  bool isInitialized = true;
  @override
  bool isClosed = false;
  @override
  String readyState = 'open';
  @override
  String? error;
  @override
  bool playing = false;
  @override
  double positionMs = 0;
  @override
  double durationMs = 10000;
  @override
  double volume = 0.5;
  @override
  bool muted = false;
  @override
  NativeMseFrame? lastFrame;

  final StreamController<NativeMseFrame> _frames =
      StreamController<NativeMseFrame>.broadcast();
  final List<String> calls = <String>[];
  final List<double> seekCalls = <double>[];
  final List<double> volumeCalls = <double>[];
  final List<bool> mutedCalls = <bool>[];
  int playCalls = 0;
  int pauseCalls = 0;
  int takeFrameCalls = 0;
  NativeMseFrame? nextPolledFrame;

  @override
  Stream<NativeMseFrame> get frameStream => _frames.stream;

  void emitFrame(NativeMseFrame frame) {
    lastFrame = frame;
    _frames.add(frame);
  }

  @override
  Future<NativeMseFrame?> takeVideoFrame({bool consume = true}) async {
    takeFrameCalls++;
    final frame = nextPolledFrame;
    nextPolledFrame = null;
    if (frame != null) {
      lastFrame = frame;
      _frames.add(frame);
    }
    return frame;
  }

  @override
  Future<void> play() async {
    playCalls++;
    calls.add('play');
    playing = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    calls.add('pause');
    playing = false;
    notifyListeners();
  }

  @override
  Future<void> togglePlay() async {
    calls.add('togglePlay');
    if (playing) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  Future<void> seek(double positionMs) async {
    seekCalls.add(positionMs);
    calls.add('seek');
    this.positionMs = positionMs;
    notifyListeners();
  }

  @override
  Future<void> setVolume(double volume) async {
    volumeCalls.add(volume);
    calls.add('setVolume');
    this.volume = volume;
    notifyListeners();
  }

  @override
  Future<void> setMuted(bool muted) async {
    mutedCalls.add(muted);
    calls.add('setMuted');
    this.muted = muted;
    notifyListeners();
  }

  @override
  Future<void> toggleMuted() async {
    calls.add('toggleMuted');
    await setMuted(!muted);
  }

  @override
  void startFramePolling({Duration interval = const Duration(milliseconds: 50)}) {
    calls.add('startFramePolling');
  }

  @override
  void stopFramePolling() {
    calls.add('stopFramePolling');
  }

  @override
  void dispose() {
    unawaited(_frames.close());
    super.dispose();
  }
}

class _FakeNativeMseChannel extends NativeMseChannel {
  _FakeNativeMseChannel() : super(listenEvents: false);

  final StreamController<NativeMseEvent> _events =
      StreamController<NativeMseEvent>.broadcast();
  final List<String> calls = <String>[];
  NativeMseFrame? nextFrame;
  double? lastSeekMs;
  double? lastVolume;
  bool? lastMuted;

  @override
  Stream<NativeMseEvent> get events => _events.stream;

  @override
  Future<NativeMseCapabilities> probeCapabilities({bool refresh = false}) async {
    calls.add('probeCapabilities');
    return NativeMseCapabilities(
      available: true,
      platform: 'linux',
      backend: 'linux_gstreamer',
      supportsSourceBuffer: true,
      supportsPlayback: true,
      supportsSeek: true,
      supportsPositionEvents: true,
      supportsVolume: true,
      frameBridge: true,
      eventPump: true,
      supportedMimeTypes: const <String>[defaultMseMime],
    );
  }

  @override
  Future<NativeMseSession> createSession({
    String mime = '',
    bool autoPlay = true,
    String? sessionId,
  }) async {
    calls.add('createSession');
    return NativeMseSession(
      sessionId: 'mse-native-surface-1',
      mime: mime,
      state: 'open',
    );
  }

  @override
  Future<NativeMseSourceBuffer> createSourceBuffer({
    required String sessionId,
    required String mime,
    bool encrypted = false,
    int? sourceBufferId,
  }) async {
    calls.add('createSourceBuffer');
    return NativeMseSourceBuffer(
      id: sourceBufferId ?? 1,
      mime: mime,
      encrypted: encrypted,
    );
  }

  @override
  Future<MseState> getState({
    required String sessionId,
    int numericId = 1,
    MseState? previous,
    String fallbackReadyState = 'open',
    bool? fallbackEncrypted,
    int? fallbackKeyCount,
  }) async {
    calls.add('getState');
    return MseState(
      id: numericId,
      readyState: 'open',
      duration: 10.0,
      durationMs: 10000.0,
      error: null,
      tempPath: '',
      decoding: false,
      width: 4,
      height: 2,
      bytesWritten: 0,
      chunks: 0,
      buffered: const <List<double>>[
        <double>[0.0, 10.0],
      ],
      sourceBuffers: const <MseSourceBufferState>[],
      ended: false,
      closed: false,
    );
  }

  @override
  Future<NativeMseFrame?> takeVideoFrame({
    required String sessionId,
    bool consume = true,
    int maxBytes = kNativeMseDefaultMaxVideoFrameBytes,
  }) async {
    calls.add('takeVideoFrame');
    final frame = nextFrame;
    nextFrame = null;
    return frame;
  }

  @override
  Future<Map<String, Object?>> play({required String sessionId}) async {
    calls.add('play');
    return <String, Object?>{'ok': true, 'playing': true, 'state': 'playing'};
  }

  @override
  Future<Map<String, Object?>> pause({required String sessionId}) async {
    calls.add('pause');
    return <String, Object?>{'ok': true, 'playing': false, 'state': 'paused'};
  }

  @override
  Future<Map<String, Object?>> seek({
    required String sessionId,
    required double positionMs,
  }) async {
    calls.add('seek');
    lastSeekMs = positionMs;
    return <String, Object?>{'ok': true, 'positionMs': positionMs};
  }

  @override
  Future<Map<String, Object?>> setVolume({
    required String sessionId,
    required double volume,
  }) async {
    calls.add('setVolume');
    lastVolume = volume;
    return <String, Object?>{'ok': true, 'volume': volume};
  }

  @override
  Future<Map<String, Object?>> mute({
    required String sessionId,
    required bool muted,
  }) async {
    calls.add('mute');
    lastMuted = muted;
    return <String, Object?>{'ok': true, 'muted': muted};
  }

  @override
  Future<void> dispose() async {
    await _events.close();
    await super.dispose();
  }
}

Uint8List _solidI420(int y, int u, int v, int width, int height) {
  final ySize = width * height;
  final chroma = (width ~/ 2) * (height ~/ 2);
  return Uint8List(ySize + chroma * 2)
    ..fillRange(0, ySize, y)
    ..fillRange(ySize, ySize + chroma, u)
    ..fillRange(ySize + chroma, ySize + chroma * 2, v);
}

Uint8List _solidYv12(int y, int u, int v, int width, int height) {
  final ySize = width * height;
  final chroma = (width ~/ 2) * (height ~/ 2);
  return Uint8List(ySize + chroma * 2)
    ..fillRange(0, ySize, y)
    ..fillRange(ySize, ySize + chroma, v)
    ..fillRange(ySize + chroma, ySize + chroma * 2, u);
}

Uint8List _solidNv12(int y, int u, int v, int width, int height) {
  final ySize = width * height;
  final out = Uint8List(ySize + (width ~/ 2) * (height ~/ 2) * 2);
  out.fillRange(0, ySize, y);
  for (var i = ySize; i < out.length; i += 2) {
    out[i] = u;
    out[i + 1] = v;
  }
  return out;
}

NativeMseFrame _rgbaFrame({
  int width = 2,
  int height = 2,
  int serial = 1,
  int seed = 10,
}) {
  final bytes = Uint8List(width * height * 4);
  for (var i = 0; i < bytes.length; i += 4) {
    bytes[i] = (seed + i) & 0xff;
    bytes[i + 1] = (seed + i + 1) & 0xff;
    bytes[i + 2] = (seed + i + 2) & 0xff;
    bytes[i + 3] = 255;
  }
  return NativeMseFrame(
    sessionId: 'native-test',
    width: width,
    height: height,
    format: 'RGBA',
    bytes: bytes,
    frameSerial: serial,
    ptsMs: 100.0,
  );
}

void _expectPixel(Uint8List rgba, int pixelIndex, int r, int g, int b) {
  final o = pixelIndex * 4;
  expect(rgba[o], r, reason: 'pixel $pixelIndex red');
  expect(rgba[o + 1], g, reason: 'pixel $pixelIndex green');
  expect(rgba[o + 2], b, reason: 'pixel $pixelIndex blue');
  expect(rgba[o + 3], 255, reason: 'pixel $pixelIndex alpha');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('nativeMseBytesToRgba direct pixel formats', () {
    test('RGBA passes through as a copy', () {
      final input = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
      final out = nativeMseBytesToRgba(input, 2, 1, 'RGBA');
      expect(out, orderedEquals(input));
      expect(identical(out, input), isFalse);
    });

    test('BGRA swaps red and blue', () {
      final input = Uint8List.fromList(<int>[10, 20, 30, 40, 50, 60, 70, 80]);
      final out = nativeMseBytesToRgba(input, 2, 1, 'BGRA');
      expect(out, orderedEquals(<int>[30, 20, 10, 40, 70, 60, 50, 80]));
    });

    test('ARGB moves alpha to the end', () {
      final input = Uint8List.fromList(<int>[40, 10, 20, 30, 80, 50, 60, 70]);
      final out = nativeMseBytesToRgba(input, 2, 1, 'ARGB');
      expect(out, orderedEquals(<int>[10, 20, 30, 40, 50, 60, 70, 80]));
    });

    test('ABGR reverses channels and moves alpha to the end', () {
      final input = Uint8List.fromList(<int>[40, 30, 20, 10, 80, 70, 60, 50]);
      final out = nativeMseBytesToRgba(input, 2, 1, 'ABGR');
      expect(out, orderedEquals(<int>[10, 20, 30, 40, 50, 60, 70, 80]));
    });

    test('format aliases are normalized', () {
      final input = Uint8List.fromList(<int>[10, 20, 30, 40]);
      expect(
        nativeMseBytesToRgba(input, 1, 1, 'bgra').isNotEmpty,
        isTrue,
      );
      expect(
        nativeMseBytesToRgba(
          Uint8List.fromList(<int>[1, 2, 3, 4]),
          1,
          1,
          'rgba',
        ),
        orderedEquals(<int>[1, 2, 3, 4]),
      );
    });
  });

  group('nativeMseBytesToRgba YUV420 conversion', () {
    test('known BT.601 limited-range colors in I420/YV12/NV12', () {
      final cases = <String, List<int>>{
        'black': <int>[16, 128, 128, 0, 0, 0],
        'white': <int>[235, 128, 128, 255, 255, 255],
        'red': <int>[81, 90, 240, 255, 0, 0],
        'green': <int>[145, 34, 34, 0, 255, 0],
        'blue': <int>[41, 240, 110, 0, 0, 255],
      };
      for (final entry in cases.entries) {
        final y = entry.value[0];
        final u = entry.value[1];
        final v = entry.value[2];
        final r = entry.value[3];
        final g = entry.value[4];
        final b = entry.value[5];
        for (final format in const <String>['I420', 'YV12', 'NV12']) {
          final bytes = format == 'I420'
              ? _solidI420(y, u, v, 2, 2)
              : (format == 'YV12'
                  ? _solidYv12(y, u, v, 2, 2)
                  : _solidNv12(y, u, v, 2, 2));
          final rgba = nativeMseBytesToRgba(bytes, 2, 2, format);
          expect(rgba.length, 16);
          for (var p = 0; p < 4; p++) {
            _expectPixel(rgba, p, r, g, b);
          }
        }
      }
    });

    test('I420/YV12/NV12 plane layouts map chroma samples correctly', () {
      // 4x2: left 2 columns red (Y=81,U=90,V=240), right 2 columns blue
      // (Y=41,U=240,V=110).
      const yRow = <int>[81, 81, 41, 41, 81, 81, 41, 41];
      const uPlane = <int>[90, 240];
      const vPlane = <int>[240, 110];
      final i420 = Uint8List.fromList(<int>[
        ...yRow,
        ...uPlane,
        ...vPlane,
      ]);
      final yv12 = Uint8List.fromList(<int>[
        ...yRow,
        ...vPlane,
        ...uPlane,
      ]);
      final nv12 = Uint8List.fromList(<int>[
        ...yRow,
        90, 240, 240, 110,
      ]);
      for (final entry in <String, Uint8List>{
        'I420': i420,
        'YV12': yv12,
        'NV12': nv12,
      }.entries) {
        final rgba = nativeMseBytesToRgba(entry.value, 4, 2, entry.key);
        for (var row = 0; row < 2; row++) {
          final base = row * 4;
          _expectPixel(rgba, base, 255, 0, 0);
          _expectPixel(rgba, base + 1, 255, 0, 0);
          _expectPixel(rgba, base + 2, 0, 0, 255);
          _expectPixel(rgba, base + 3, 0, 0, 255);
        }
      }
    });
  });

  group('nativeMseBytesToRgba validation', () {
    test('rejects invalid dimensions, odd YUV, bad lengths and formats', () {
      expect(
        () => nativeMseBytesToRgba(Uint8List(4), 0, 1, 'RGBA'),
        throwsFormatException,
      );
      expect(
        () => nativeMseBytesToRgba(Uint8List(4), 1, 0, 'RGBA'),
        throwsFormatException,
      );
      expect(
        () => nativeMseBytesToRgba(
            Uint8List(4), kNativeMseMaxVideoFrameDimension + 1, 1, 'RGBA'),
        throwsFormatException,
      );
      expect(
        () => nativeMseBytesToRgba(Uint8List(12), 3, 2, 'I420'),
        throwsFormatException,
      );
      expect(
        () => nativeMseBytesToRgba(Uint8List(15), 2, 2, 'RGBA'),
        throwsFormatException,
      );
      expect(
        () => nativeMseBytesToRgba(Uint8List(16), 2, 2, 'YUY2'),
        throwsFormatException,
      );
      expect(
        () => nativeMseBytesToRgba(Uint8List(16), 2, 2, ''),
        throwsFormatException,
      );
    });

    test('NativeMseFrame conversion validates and converts', () {
      final valid = _rgbaFrame(width: 2, height: 2, serial: 4);
      expect(nativeMseFrameToRgba(valid).length, 16);
      final invalid = NativeMseFrame(
        width: 3,
        height: 2,
        format: 'I420',
        bytes: Uint8List(12),
      );
      expect(() => nativeMseFrameToRgba(invalid), throwsFormatException);
    });
  });

  group('NativeMseVideoSurface', () {
    testWidgets('shows placeholder when no frame and bridge unavailable',
        (tester) async {
      final source = _FakeNativeMseSource()
        ..frameBridge = false
        ..supported = false
        ..sessionReady = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoSurface(source: source),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('native_mse_surface')), findsOneWidget);
      expect(find.byKey(const ValueKey('native_mse_placeholder')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('native_mse_bridge_unavailable')),
        findsOneWidget,
      );
      expect(find.byType(RawImage), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('shows loading placeholder before first frame', (tester) async {
      final source = _FakeNativeMseSource();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoSurface(
                source: source,
                pollInterval: const Duration(milliseconds: 20),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('native_mse_placeholder')), findsOneWidget);
      expect(find.byKey(const ValueKey('native_mse_loading')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.byType(RawImage), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('stream frame decodes to RawImage', (tester) async {
      final source = _FakeNativeMseSource();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoSurface(
                source: source,
                pollInterval: const Duration(milliseconds: 20),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      source.emitFrame(_rgbaFrame(width: 2, height: 2, serial: 1));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
        if (find.byKey(const ValueKey('native_mse_image')).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(const ValueKey('native_mse_image')), findsOneWidget);
      final raw = tester.widget<RawImage>(
        find.byKey(const ValueKey('native_mse_image')),
      );
      expect(raw.image, isNotNull);
      expect(raw.image!.width, 2);
      expect(raw.image!.height, 2);
      expect(raw.fit, BoxFit.contain);
      expect(find.byKey(const ValueKey('native_mse_placeholder')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('polls takeVideoFrame and renders returned frame',
        (tester) async {
      final source = _FakeNativeMseSource()
        ..nextPolledFrame = _rgbaFrame(width: 4, height: 2, serial: 7);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoSurface(
                source: source,
                fit: BoxFit.cover,
                pollInterval: const Duration(milliseconds: 25),
              ),
            ),
          ),
        ),
      );
      expect(source.takeFrameCalls, greaterThanOrEqualTo(1));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
        if (find.byKey(const ValueKey('native_mse_image')).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(const ValueKey('native_mse_image')), findsOneWidget);
      final raw = tester.widget<RawImage>(
        find.byKey(const ValueKey('native_mse_image')),
      );
      expect(raw.image!.width, 4);
      expect(raw.image!.height, 2);
      expect(raw.fit, BoxFit.cover);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('shows error and ended states', (tester) async {
      final source = _FakeNativeMseSource()..readyState = 'ended';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoSurface(
                source: source,
                pollInterval: const Duration(seconds: 1),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('native_mse_ended')), findsOneWidget);
      expect(find.text('Playback ended'), findsOneWidget);

      source
        ..readyState = 'error'
        ..error = 'GStreamer bus error'
        ..notifyListeners();
      await tester.pump();
      expect(find.byKey(const ValueKey('native_mse_error')), findsOneWidget);
      expect(find.text('GStreamer bus error'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('dispose cancels frame polling', (tester) async {
      final source = _FakeNativeMseSource();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoSurface(
                source: source,
                pollInterval: const Duration(milliseconds: 20),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 75));
      final beforeDispose = source.takeFrameCalls;
      expect(beforeDispose, greaterThan(0));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      expect(source.takeFrameCalls, beforeDispose);
    });

    testWidgets('image controller keeps only latest pending frame',
        (tester) async {
      final source = _FakeNativeMseSource();
      final pending = Completer<ui.Image>();
      var decoderCalls = 0;
      final controller = NativeMseSurfaceImageController(
        source: source,
        pollInterval: const Duration(milliseconds: 20),
        decoder: (rgba, width, height) {
          decoderCalls++;
          return pending.future;
        },
      )..start();
      addTearDown(controller.dispose);
      await tester.pump(const Duration(milliseconds: 20));

      source.emitFrame(_rgbaFrame(serial: 1));
      await tester.pump();
      expect(decoderCalls, 1);
      source.emitFrame(_rgbaFrame(serial: 2));
      await tester.pump();
      source.emitFrame(_rgbaFrame(serial: 3));
      await tester.pump();
      expect(decoderCalls, 1);
      expect(controller.framesDropped, greaterThanOrEqualTo(1));
      expect(controller.framesDecoded, 0);
      expect(controller.image, isNull);

      controller.dispose();
      expect(controller.isDisposed, isTrue);
      expect(controller.isPolling, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('MseVideoCard native selection', () {
    testWidgets('forController renders NativeMsePlayerController frames/controls',
        (tester) async {
      final channel = _FakeNativeMseChannel();
      final controller = NativeMsePlayerController(
        channel: channel,
        mime: defaultMseMime,
        autoPlay: false,
      );
      channel.nextFrame = _rgbaFrame(width: 4, height: 2, serial: 11);
      await tester.runAsync(() => controller.ready);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 320,
              child: MseVideoCard.forController(
                controller: controller,
                showControls: true,
              ),
            ),
          ),
        ),
      );
      expect(find.byType(NativeMseVideoCard), findsOneWidget);
      expect(find.byType(NativeMseVideoSurface), findsOneWidget);

      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 10));
        if (find.byKey(const ValueKey('native_mse_image'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(const ValueKey('native_mse_image')), findsOneWidget);
      expect(channel.calls, contains('takeVideoFrame'));

      await tester.tap(find.byKey(const ValueKey('native_mse_play_pause')));
      await tester.pump();
      expect(channel.calls, contains('play'));
      expect(controller.playing, isTrue);

      await tester.tap(find.byKey(const ValueKey('native_mse_play_pause')));
      await tester.pump();
      expect(channel.calls, contains('pause'));
      expect(controller.playing, isFalse);

      final seekSlider = tester.widget<Slider>(
        find.byKey(const ValueKey('native_mse_seek')),
      );
      seekSlider.onChanged!(2500);
      await tester.pump();
      expect(channel.lastSeekMs, closeTo(2500, 0.001));

      final volumeSlider = tester.widget<Slider>(
        find.byKey(const ValueKey('native_mse_volume')),
      );
      volumeSlider.onChanged!(0.4);
      await tester.pump();
      expect(channel.lastVolume, closeTo(0.4, 0.001));

      await tester.tap(find.byKey(const ValueKey('native_mse_mute')));
      await tester.pump();
      expect(channel.lastMuted, isTrue);
      expect(controller.muted, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
      await channel.dispose();
    });
  });

  group('NativeMseVideoCard controls', () {
    testWidgets('play/pause/seek/volume/mute call controller methods',
        (tester) async {
      final source = _FakeNativeMseSource()
        ..positionMs = 1000
        ..durationMs = 10000
        ..volume = 0.5;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 320,
                child: NativeMseVideoCard(
                  source: source,
                  pollInterval: const Duration(seconds: 1),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('native_mse_surface')), findsOneWidget);
      expect(find.byKey(const ValueKey('native_mse_time')), findsOneWidget);
      expect(find.textContaining('00:01 / 00:10'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('native_mse_play_pause')));
      await tester.pump();
      expect(source.playCalls, 1);
      expect(source.playing, isTrue);

      await tester.tap(find.byKey(const ValueKey('native_mse_play_pause')));
      await tester.pump();
      expect(source.pauseCalls, 1);
      expect(source.playing, isFalse);

      final seekSlider = tester.widget<Slider>(
        find.byKey(const ValueKey('native_mse_seek')),
      );
      seekSlider.onChanged!(5000);
      await tester.pump();
      expect(source.seekCalls, isNotEmpty);
      expect(source.seekCalls.last, closeTo(5000, 0.001));
      expect(source.positionMs, closeTo(5000, 0.001));

      final volumeSlider = tester.widget<Slider>(
        find.byKey(const ValueKey('native_mse_volume')),
      );
      volumeSlider.onChanged!(0.25);
      await tester.pump();
      expect(source.volumeCalls, isNotEmpty);
      expect(source.volumeCalls.last, closeTo(0.25, 0.001));
      expect(source.volume, closeTo(0.25, 0.001));

      await tester.tap(find.byKey(const ValueKey('native_mse_mute')));
      await tester.pump();
      expect(source.mutedCalls, isNotEmpty);
      expect(source.mutedCalls.last, isTrue);
      expect(source.muted, isTrue);

      await tester.tap(find.byKey(const ValueKey('native_mse_mute')));
      await tester.pump();
      expect(source.mutedCalls.last, isFalse);
      expect(source.muted, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('card shows loading/error/ended indicators', (tester) async {
      final source = _FakeNativeMseSource()
        ..isInitialized = false
        ..sessionReady = false
        ..frameBridge = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: NativeMseVideoCard(
                source: source,
                pollInterval: const Duration(seconds: 1),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('native_mse_state_loading')),
        findsOneWidget,
      );

      source
        ..isInitialized = true
        ..sessionReady = true
        ..frameBridge = true
        ..readyState = 'ended'
        ..playing = false
        ..notifyListeners();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('native_mse_state_ended')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('native_mse_ended')), findsOneWidget);

      source
        ..readyState = 'error'
        ..error = 'decode failed'
        ..notifyListeners();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('native_mse_state_error')),
        findsOneWidget,
      );
      expect(find.text('decode failed'), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/platform/gpu_surface.dart';

class _MockGpuChannel {
  final MethodChannel channel = const MethodChannel(kGpuSurfaceChannelName);
  final List<MethodCall> calls = <MethodCall>[];
  final Map<String, FutureOr<Object?> Function(MethodCall call)> handlers =
      <String, FutureOr<Object?> Function(MethodCall call)>{};
  bool throwMissingPlugin = false;

  void on(String method, FutureOr<Object?> Function(MethodCall call) handler) {
    handlers[method] = handler;
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (throwMissingPlugin) {
        throw MissingPluginException('No plugin for ${call.method}');
      }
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

  Map<String, Object?> args(MethodCall call) {
    return Map<String, Object?>.from(call.arguments as Map);
  }
}

class _FakeGpuSurfaceHost implements GpuSurfaceHost {
  _FakeGpuSurfaceHost({
    this.caps = const GpuSurfaceCapabilities(
      available: true,
      textureEmbedding: true,
      zeroCopy: true,
      platform: 'linux',
      backend: 'fake-texture',
      reason: null,
      maxDimension: 4096,
    ),
  });

  GpuSurfaceCapabilities caps;
  final List<String> calls = <String>[];
  final List<Map<String, Object?>> createRequests = <Map<String, Object?>>[];
  final List<Map<String, Object?>> presentRequests = <Map<String, Object?>>[];
  final List<Map<String, Object?>> resizeRequests = <Map<String, Object?>>[];
  int disposeCalls = 0;
  int recoverCalls = 0;
  int setVisibleCalls = 0;
  bool failPresent = false;
  bool failResize = false;
  bool failRecover = false;
  bool failDispose = false;
  bool failNativeCreate = false;
  Completer<void>? presentGate;
  Completer<void>? createGate;

  @override
  Future<GpuSurfaceCapabilities> capabilities() async {
    calls.add('capabilities');
    return caps;
  }

  @override
  Future<GpuSurfaceHandle> createSurface({
    required int width,
    required int height,
    required double scaleFactor,
    required String label,
    required GpuSurfaceKind mode,
  }) async {
    calls.add('createSurface:${mode.wireName}');
    createRequests.add(<String, Object?>{
      'width': width,
      'height': height,
      'scaleFactor': scaleFactor,
      'label': label,
      'mode': mode.wireName,
    });
    final gate = createGate;
    if (gate != null) await gate.future;
    if (failNativeCreate && mode == GpuSurfaceKind.nativeTexture) {
      throw GpuSurfaceException('native create failed');
    }
    return GpuSurfaceHandle(
      surfaceId: 'surface-${createRequests.length}',
      textureId: mode == GpuSurfaceKind.nativeTexture ? 42 : null,
    );
  }

  @override
  Future<void> resizeSurface(
    String surfaceId, {
    required int width,
    required int height,
    required double scaleFactor,
  }) async {
    calls.add('resizeSurface:$surfaceId');
    resizeRequests.add(<String, Object?>{
      'surfaceId': surfaceId,
      'width': width,
      'height': height,
      'scaleFactor': scaleFactor,
    });
    if (failResize) throw GpuSurfaceException('resize exploded');
  }

  @override
  Future<void> presentFrame(
    String surfaceId, {
    required int width,
    required int height,
    required Uint8List bytes,
    String format = kGpuSurfaceFormatRgba8888,
    required int sequence,
  }) async {
    calls.add('presentFrame:$surfaceId:$sequence');
    presentRequests.add(<String, Object?>{
      'surfaceId': surfaceId,
      'width': width,
      'height': height,
      'bytes': bytes,
      'format': format,
      'sequence': sequence,
    });
    final gate = presentGate;
    if (gate != null) await gate.future;
    if (failPresent) throw GpuSurfaceException('present exploded');
  }

  @override
  Future<void> setVisible(String surfaceId, bool visible) async {
    calls.add('setVisible:$surfaceId:$visible');
    setVisibleCalls++;
  }

  @override
  Future<void> recoverDevice(String surfaceId) async {
    calls.add('recoverDevice:$surfaceId');
    recoverCalls++;
    if (failRecover) throw GpuSurfaceException('recover exploded');
  }

  @override
  Future<void> disposeSurface(String surfaceId) async {
    calls.add('disposeSurface:$surfaceId');
    disposeCalls++;
    if (failDispose) throw GpuSurfaceException('dispose exploded');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GpuSurfaceCapabilities normalization', () {
    test('normalizes loosely typed map values', () {
      final caps = GpuSurfaceCapabilities.fromMap(<String, Object?>{
        'available': 1,
        'textureEmbedding': 'true',
        'zeroCopy': '1',
        'platform': ' linux ',
        'backend': ' flutter-texture ',
        'reason': '   ',
        'maxDimension': '4096',
      });
      expect(caps.available, isTrue);
      expect(caps.textureEmbedding, isTrue);
      expect(caps.zeroCopy, isTrue);
      expect(caps.platform, 'linux');
      expect(caps.backend, 'flutter-texture');
      expect(caps.reason, isNull);
      expect(caps.maxDimension, 4096);
      expect(caps.isZeroCopyVerified, isTrue);

      final mapped = caps.toMap();
      expect(GpuSurfaceCapabilities.fromMap(mapped), caps);
    });

    test('accepts snake_case aliases and demotes zero-copy without embedding', () {
      final caps = GpuSurfaceCapabilities.fromMap(<String, Object?>{
        'available': true,
        'texture_embedding': false,
        'zero_copy': true,
        'platform': '',
        'backend': null,
        'reason': null,
        'max_dimension': 2048,
      }, defaultPlatform: 'linux');
      expect(caps.available, isTrue);
      expect(caps.textureEmbedding, isFalse);
      expect(caps.zeroCopy, isFalse);
      expect(caps.isZeroCopyVerified, isFalse);
      expect(caps.platform, 'linux');
      expect(caps.backend, 'native');
      expect(caps.maxDimension, 2048);
    });

    test('malformed and null maps degrade to unavailable with a reason', () {
      final fromNull = GpuSurfaceCapabilities.fromMap(null, defaultPlatform: 'linux');
      expect(fromNull.available, isFalse);
      expect(fromNull.textureEmbedding, isFalse);
      expect(fromNull.zeroCopy, isFalse);
      expect(fromNull.platform, 'linux');
      expect(fromNull.backend, 'unavailable');
      expect(fromNull.reason, isNotNull);
      expect(fromNull.maxDimension, 0);

      final fromString = GpuSurfaceCapabilities.fromMap('not-a-map');
      expect(fromString.available, isFalse);
      expect(fromString.reason, isNotNull);

      final noReason = GpuSurfaceCapabilities.fromMap(<String, Object?>{
        'available': false,
        'reason': '   ',
        'maxDimension': 1024,
      });
      expect(noReason.reason, 'gpu surface unavailable');

      final zeroMax = GpuSurfaceCapabilities.fromMap(<String, Object?>{
        'available': true,
        'textureEmbedding': true,
        'zeroCopy': true,
        'maxDimension': 0,
      });
      expect(zeroMax.available, isFalse);
      expect(zeroMax.zeroCopy, isFalse);
      expect(zeroMax.reason, contains('maxDimension'));

      final negative = GpuSurfaceCapabilities.fromMap(<String, Object?>{
        'available': true,
        'textureEmbedding': true,
        'zeroCopy': true,
        'maxDimension': -5,
      });
      expect(negative.maxDimension, 0);
      expect(negative.available, isFalse);
    });

    test('unavailable factory is honest', () {
      final caps = GpuSurfaceCapabilities.unavailable(
        platform: 'linux',
        backend: 'unavailable',
        reason: 'plugin missing',
      );
      expect(caps.available, isFalse);
      expect(caps.textureEmbedding, isFalse);
      expect(caps.zeroCopy, isFalse);
      expect(caps.isZeroCopyVerified, isFalse);
      expect(caps.maxDimension, 0);
      expect(caps.reason, 'plugin missing');
    });

    test('GpuSurfaceKind parses wire aliases tolerantly', () {
      expect(GpuSurfaceKind.parse('nativeTexture'), GpuSurfaceKind.nativeTexture);
      expect(GpuSurfaceKind.parse('native_texture'), GpuSurfaceKind.nativeTexture);
      expect(GpuSurfaceKind.parse('Native-Texture'), GpuSurfaceKind.nativeTexture);
      expect(GpuSurfaceKind.parse('offscreen'), GpuSurfaceKind.offscreenReadback);
      expect(
        GpuSurfaceKind.parse('offscreen_readback'),
        GpuSurfaceKind.offscreenReadback,
      );
      expect(GpuSurfaceKind.parse('bogus'), GpuSurfaceKind.offscreenReadback);
      expect(
        GpuSurfaceKind.parse(null, fallback: GpuSurfaceKind.nativeTexture),
        GpuSurfaceKind.nativeTexture,
      );
      expect(GpuSurfaceKind.nativeTexture.wireName, 'nativeTexture');
      expect(GpuSurfaceKind.offscreenReadback.wireName, 'offscreenReadback');
    });
  });

  group('PlatformGpuSurfaceCapabilities probe', () {
    late _MockGpuChannel mock;
    setUp(() {
      mock = _MockGpuChannel()..install();
    });
    tearDown(() {
      mock.uninstall();
    });

    test('probe normalizes native capability response', () async {
      mock.on('capabilities', (_) {
        return <String, Object?>{
          'available': true,
          'textureEmbedding': true,
          'zeroCopy': false,
          'platform': 'linux',
          'backend': 'flutter-texture',
          'reason': null,
          'maxDimension': 8192,
        };
      });
      final caps = await PlatformGpuSurfaceCapabilities.probe(channel: mock.channel);
      expect(caps.available, isTrue);
      expect(caps.textureEmbedding, isTrue);
      expect(caps.zeroCopy, isFalse);
      expect(caps.backend, 'flutter-texture');
      expect(caps.maxDimension, 8192);
      expect(mock.methods, ['capabilities']);
      expect(mock.args(mock.calls.single)['protocolVersion'], kGpuSurfaceProtocolVersion);
    });

    test('probe degrades gracefully on malformed or failing responses', () async {
      mock.on('capabilities', (_) => 'broken');
      final malformed = await PlatformGpuSurfaceCapabilities.probe(channel: mock.channel);
      expect(malformed.available, isFalse);
      expect(malformed.reason, contains('malformed'));

      mock.on('capabilities', (_) {
        throw PlatformException(code: 'UNAVAILABLE', message: 'no render node');
      });
      final failed = await PlatformGpuSurfaceCapabilities.probe(channel: mock.channel);
      expect(failed.available, isFalse);
      expect(failed.reason, contains('no render node'));

      mock.on('capabilities', (_) {
        throw MissingPluginException('absent');
      });
      final missing = await PlatformGpuSurfaceCapabilities.probe(channel: mock.channel);
      expect(missing.available, isFalse);
      expect(missing.reason, contains('MissingPluginException'));
    });
  });

  group('MethodChannelGpuSurfaceHost protocol', () {
    late _MockGpuChannel mock;
    late MethodChannelGpuSurfaceHost host;

    setUp(() {
      mock = _MockGpuChannel()..install();
      host = MethodChannelGpuSurfaceHost(channel: mock.channel);
    });
    tearDown(() {
      mock.uninstall();
    });

    test('full lifecycle sends exact method names and payloads', () async {
      mock.on('capabilities', (_) => <String, Object?>{
            'available': true,
            'textureEmbedding': true,
            'zeroCopy': true,
            'platform': 'linux',
            'backend': 'flutter-texture',
            'reason': null,
            'maxDimension': 8192,
          });
      mock.on('createSurface', (_) => <String, Object?>{
            'surfaceId': 'surf-1',
            'textureId': 17,
          });
      mock.on('resizeSurface', (_) => <String, Object?>{'ok': true});
      mock.on('presentFrame', (_) => <String, Object?>{'ok': true});
      mock.on('setVisible', (_) => null);
      mock.on('recoverDevice', (_) => <String, Object?>{'ok': true});
      mock.on('disposeSurface', (_) => <String, Object?>{'ok': true});

      final caps = await host.capabilities();
      expect(caps.available, isTrue);
      expect(caps.zeroCopy, isTrue);

      final handle = await host.createSurface(
        width: 640,
        height: 360,
        scaleFactor: 1.5,
        label: 'main',
        mode: GpuSurfaceKind.nativeTexture,
      );
      expect(handle.surfaceId, 'surf-1');
      expect(handle.textureId, 17);

      await host.resizeSurface('surf-1', width: 800, height: 600, scaleFactor: 2.0);

      final bytes = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);
      await host.presentFrame(
        'surf-1',
        width: 2,
        height: 2,
        bytes: bytes,
        sequence: 3,
      );
      await host.setVisible('surf-1', false);
      await host.recoverDevice('surf-1');
      await host.disposeSurface('surf-1');

      expect(mock.methods, <String>[
        'capabilities',
        'createSurface',
        'resizeSurface',
        'presentFrame',
        'setVisible',
        'recoverDevice',
        'disposeSurface',
      ]);

      final createArgs = mock.args(mock.calls[1]);
      expect(createArgs['protocolVersion'], 1);
      expect(createArgs['width'], 640);
      expect(createArgs['height'], 360);
      expect(createArgs['scaleFactor'], 1.5);
      expect(createArgs['label'], 'main');
      expect(createArgs['mode'], 'nativeTexture');

      final resizeArgs = mock.args(mock.calls[2]);
      expect(resizeArgs['protocolVersion'], 1);
      expect(resizeArgs['surfaceId'], 'surf-1');
      expect(resizeArgs['width'], 800);
      expect(resizeArgs['height'], 600);
      expect(resizeArgs['scaleFactor'], 2.0);

      final presentArgs = mock.args(mock.calls[3]);
      expect(presentArgs['protocolVersion'], 1);
      expect(presentArgs['surfaceId'], 'surf-1');
      expect(presentArgs['width'], 2);
      expect(presentArgs['height'], 2);
      expect(presentArgs['format'], 'rgba8888');
      expect(presentArgs['sequence'], 3);
      expect(presentArgs['bytes'], isA<Uint8List>());
      expect(presentArgs['bytes'], equals(bytes));

      final visibleArgs = mock.args(mock.calls[4]);
      expect(visibleArgs['surfaceId'], 'surf-1');
      expect(visibleArgs['visible'], isFalse);

      expect(mock.args(mock.calls[5]), <String, Object?>{
        'protocolVersion': 1,
        'surfaceId': 'surf-1',
      });
      expect(mock.args(mock.calls[6]), <String, Object?>{
        'protocolVersion': 1,
        'surfaceId': 'surf-1',
      });
    });

    test('createSurface normalizes offscreen handle', () async {
      mock.on('createSurface', (_) => <String, Object?>{
            'surfaceId': 'offscreen-1',
            'textureId': null,
          });
      final handle = await host.createSurface(
        width: 16,
        height: 16,
        scaleFactor: 1.0,
        label: 'offscreen',
        mode: GpuSurfaceKind.offscreenReadback,
      );
      expect(handle.surfaceId, 'offscreen-1');
      expect(handle.textureId, isNull);
      expect(mock.args(mock.calls.single)['mode'], 'offscreenReadback');
    });

    test('missing plugin degrades capabilities and throws typed unavailable', () async {
      mock.throwMissingPlugin = true;
      final caps = await host.capabilities();
      expect(caps.available, isFalse);
      expect(caps.zeroCopy, isFalse);
      expect(caps.reason, contains('MissingPluginException'));

      await expectLater(
        host.createSurface(
          width: 16,
          height: 16,
          scaleFactor: 1.0,
          label: 'main',
          mode: GpuSurfaceKind.nativeTexture,
        ),
        throwsA(isA<GpuSurfaceUnavailableException>()),
      );
      await expectLater(
        host.resizeSurface('s', width: 1, height: 1, scaleFactor: 1.0),
        throwsA(isA<GpuSurfaceUnavailableException>()),
      );
      await expectLater(
        host.presentFrame(
          's',
          width: 1,
          height: 1,
          bytes: Uint8List(4),
          sequence: 0,
        ),
        throwsA(isA<GpuSurfaceUnavailableException>()),
      );
      await expectLater(host.setVisible('s', true), throwsA(isA<GpuSurfaceUnavailableException>()));
      await expectLater(host.recoverDevice('s'), throwsA(isA<GpuSurfaceUnavailableException>()));
      await expectLater(host.disposeSurface('s'), throwsA(isA<GpuSurfaceUnavailableException>()));
    });

    test('unsupported platform errors map to unavailable and other errors typed', () async {
      mock.on('createSurface', (_) {
        throw PlatformException(code: 'UNSUPPORTED', message: 'no GL embedding');
      });
      await expectLater(
        host.createSurface(
          width: 16,
          height: 16,
          scaleFactor: 1.0,
          label: 'main',
          mode: GpuSurfaceKind.nativeTexture,
        ),
        throwsA(
          isA<GpuSurfaceUnavailableException>().having(
            (e) => e.message,
            'message',
            contains('no GL embedding'),
          ),
        ),
      );

      mock.on('resizeSurface', (_) {
        throw PlatformException(code: 'BAD_SIZE', message: 'invalid');
      });
      await expectLater(
        host.resizeSurface('s', width: 1, height: 1, scaleFactor: 1.0),
        throwsA(
          isA<GpuSurfaceException>()
              .having((e) => e is GpuSurfaceUnavailableException, 'unavailable', isFalse)
              .having((e) => e.code, 'code', 'BAD_SIZE'),
        ),
      );

      mock.on('presentFrame', (_) => <String, Object?>{
            'ok': false,
            'reason': 'frame rejected',
          });
      await expectLater(
        host.presentFrame(
          's',
          width: 1,
          height: 1,
          bytes: Uint8List(4),
          sequence: 0,
        ),
        throwsA(
          isA<GpuSurfaceException>().having(
            (e) => e.message,
            'message',
            'frame rejected',
          ),
        ),
      );
    });

    test('validates method payloads before hitting the channel', () async {
      await expectLater(
        host.createSurface(width: 0, height: 10, scaleFactor: 1.0, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsArgumentError,
      );
      await expectLater(
        host.createSurface(width: 10, height: -1, scaleFactor: 1.0, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsArgumentError,
      );
      await expectLater(
        host.createSurface(width: 10, height: 10, scaleFactor: double.nan, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsArgumentError,
      );
      await expectLater(
        host.createSurface(width: 10, height: 10, scaleFactor: 0.0, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsArgumentError,
      );
      await expectLater(
        host.createSurface(width: 10, height: 10, scaleFactor: 1.0, label: '   ', mode: GpuSurfaceKind.nativeTexture),
        throwsArgumentError,
      );
      await expectLater(
        host.resizeSurface('s', width: 0, height: 10, scaleFactor: 1.0),
        throwsArgumentError,
      );
      await expectLater(
        host.resizeSurface('s', width: 10, height: 10, scaleFactor: double.infinity),
        throwsArgumentError,
      );
      await expectLater(
        host.resizeSurface('', width: 10, height: 10, scaleFactor: 1.0),
        throwsArgumentError,
      );
      await expectLater(
        host.presentFrame('s', width: 2, height: 2, bytes: Uint8List(15), sequence: 1),
        throwsArgumentError,
      );
      await expectLater(
        host.presentFrame('s', width: 2, height: 2, bytes: Uint8List(16), format: 'bgra8888', sequence: 1),
        throwsArgumentError,
      );
      await expectLater(
        host.presentFrame('s', width: 2, height: 2, bytes: Uint8List(16), sequence: -1),
        throwsArgumentError,
      );
      await expectLater(
        host.presentFrame('  ', width: 2, height: 2, bytes: Uint8List(16), sequence: 1),
        throwsArgumentError,
      );
      await expectLater(host.setVisible('', true), throwsArgumentError);
      await expectLater(host.recoverDevice(''), throwsArgumentError);
      await expectLater(host.disposeSurface(''), throwsArgumentError);
      expect(mock.calls, isEmpty);
    });

    test('malformed createSurface responses throw protocol exceptions', () async {
      mock.on('createSurface', (_) => 'nope');
      await expectLater(
        host.createSurface(width: 2, height: 2, scaleFactor: 1.0, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsA(isA<GpuSurfaceProtocolException>()),
      );
      mock.on('createSurface', (_) => <String, Object?>{'textureId': 3});
      await expectLater(
        host.createSurface(width: 2, height: 2, scaleFactor: 1.0, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsA(isA<GpuSurfaceProtocolException>()),
      );
      mock.on('createSurface', (_) => <String, Object?>{'surfaceId': 's', 'textureId': -3});
      await expectLater(
        host.createSurface(width: 2, height: 2, scaleFactor: 1.0, label: 'x', mode: GpuSurfaceKind.nativeTexture),
        throwsA(isA<GpuSurfaceProtocolException>()),
      );
    });
  });

  group('GpuSurfaceController with MethodChannel host', () {
    late _MockGpuChannel mock;
    late GpuSurfaceController controller;

    setUp(() {
      mock = _MockGpuChannel()..install();
      controller = GpuSurfaceController(
        host: MethodChannelGpuSurfaceHost(channel: mock.channel),
      );
    });
    tearDown(() async {
      await controller.close();
      mock.uninstall();
    });

    test('initializes native, presents frames with sequence, recovers and disposes', () async {
      mock.on('capabilities', (_) => <String, Object?>{
            'available': true,
            'textureEmbedding': true,
            'zeroCopy': true,
            'platform': 'linux',
            'backend': 'flutter-texture',
            'reason': null,
            'maxDimension': 8192,
          });
      mock.on('createSurface', (_) => <String, Object?>{
            'surfaceId': 'surf-9',
            'textureId': 5,
          });
      mock.on('resizeSurface', (_) => true);
      mock.on('presentFrame', (_) => true);
      mock.on('setVisible', (_) => true);
      mock.on('recoverDevice', (_) => true);
      mock.on('disposeSurface', (_) => true);

      final states = <GpuSurfaceState>[];
      final sub = controller.stateStream.listen(states.add);

      final ok = await controller.initialize(
        width: 320,
        height: 180,
        scaleFactor: 1.25,
        label: 'browser',
      );
      expect(ok, isTrue);
      expect(controller.status, GpuSurfaceStatus.ready);
      expect(controller.mode, GpuSurfaceKind.nativeTexture);
      expect(controller.surfaceId, 'surf-9');
      expect(controller.textureId, 5);
      expect(controller.fallbackReason, isNull);
      expect(states.map((s) => s.status), containsAll(<GpuSurfaceStatus>[
        GpuSurfaceStatus.initializing,
        GpuSurfaceStatus.ready,
      ]));

      await controller.resize(width: 640, height: 360, scaleFactor: 2.0);
      expect(controller.width, 640);
      expect(controller.height, 360);
      expect(controller.scaleFactor, 2.0);

      final frame1 = Uint8List.fromList(List<int>.generate(16, (i) => i));
      final frame2 = Uint8List.fromList(List<int>.generate(16, (i) => 255 - i));
      await controller.presentFrame(width: 2, height: 2, bytes: frame1);
      await controller.presentFrame(width: 2, height: 2, bytes: frame2);
      expect(controller.presentedFrames, 2);
      expect(controller.lastSequence, 2);
      await controller.setVisible(false);
      expect(controller.visible, isFalse);

      await controller.recoverDevice();
      expect(controller.status, GpuSurfaceStatus.ready);
      await controller.dispose();
      expect(controller.status, GpuSurfaceStatus.disposed);
      expect(controller.surfaceId, isNull);
      await sub.cancel();

      expect(mock.methods, <String>[
        'capabilities',
        'createSurface',
        'resizeSurface',
        'presentFrame',
        'presentFrame',
        'setVisible',
        'recoverDevice',
        'disposeSurface',
      ]);
      final presentCalls =
          mock.calls.where((c) => c.method == 'presentFrame').toList();
      expect(presentCalls.length, 2);
      final p1 = mock.args(presentCalls[0]);
      final p2 = mock.args(presentCalls[1]);
      expect(p1['sequence'], 1);
      expect(p2['sequence'], 2);
      expect(p1['format'], 'rgba8888');
      expect(p1['bytes'], equals(frame1));
      expect(p2['bytes'], equals(frame2));
      expect(p1['bytes'], isA<Uint8List>());
    });

    test('missing plugin falls back to unsupported without throwing', () async {
      mock.throwMissingPlugin = true;
      final ok = await controller.initialize(
        width: 320,
        height: 180,
        scaleFactor: 1.0,
      );
      expect(ok, isFalse);
      expect(controller.status, GpuSurfaceStatus.unsupported);
      expect(controller.mode, isNull);
      expect(controller.fallbackReason, contains('MissingPluginException'));
      expect(controller.capabilities?.available, isFalse);
      expect(
        () => controller.presentFrame(width: 1, height: 1, bytes: Uint8List(4)),
        throwsStateError,
      );
      await controller.dispose();
      expect(controller.status, GpuSurfaceStatus.disposed);
    });

    test('platform unsupported error during create maps to unsupported', () async {
      mock.on('capabilities', (_) => <String, Object?>{
            'available': true,
            'textureEmbedding': true,
            'zeroCopy': true,
            'platform': 'linux',
            'backend': 'flutter-texture',
            'reason': null,
            'maxDimension': 8192,
          });
      mock.on('createSurface', (_) {
        throw PlatformException(code: 'UNSUPPORTED', message: 'no texture embedding yet');
      });
      final ok = await controller.initialize(
        width: 320,
        height: 180,
        scaleFactor: 1.0,
      );
      expect(ok, isFalse);
      expect(controller.status, GpuSurfaceStatus.unsupported);
      expect(controller.fallbackReason, contains('no texture embedding yet'));
    });
  });

  group('GpuSurfaceController with fake host', () {
    test('drops intermediate pending frames under backpressure', () async {
      final host = _FakeGpuSurfaceHost();
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });
      expect(
        await controller.initialize(width: 2, height: 2, scaleFactor: 1.0),
        isTrue,
      );
      expect(controller.mode, GpuSurfaceKind.nativeTexture);
      expect(controller.textureId, 42);

      host.presentGate = Completer<void>();
      final f1 = Uint8List.fromList(List<int>.filled(16, 1));
      final f2 = Uint8List.fromList(List<int>.filled(16, 2));
      final f3 = Uint8List.fromList(List<int>.filled(16, 3));
      final f4 = Uint8List.fromList(List<int>.filled(16, 4));

      final p1 = controller.presentFrame(width: 2, height: 2, bytes: f1);
      // First call is in flight immediately on the host.
      expect(controller.inFlight, isTrue);
      expect(host.calls.where((c) => c.startsWith('presentFrame')).length, 1);

      final p2 = controller.presentFrame(width: 2, height: 2, bytes: f2);
      final p3 = controller.presentFrame(width: 2, height: 2, bytes: f3);
      final p4 = controller.presentFrame(width: 2, height: 2, bytes: f4);

      expect(controller.hasPendingFrame, isTrue);
      expect(controller.droppedFrames, 2);
      expect(controller.presentedFrames, 0);
      expect(
        host.calls.where((c) => c.startsWith('presentFrame')).length,
        1,
      );

      host.presentGate!.complete();
      await Future.wait(<Future<void>>[p1, p2, p3, p4]);

      expect(controller.inFlight, isFalse);
      expect(controller.hasPendingFrame, isFalse);
      expect(controller.droppedFrames, 2);
      expect(controller.presentedFrames, 2);
      expect(controller.lastSequence, 4);
      expect(
        host.calls.where((c) => c.startsWith('presentFrame')).toList(),
        <String>['presentFrame:surface-1:1', 'presentFrame:surface-1:4'],
      );
      expect(host.presentRequests.map((r) => r['sequence']).toList(), <int>[1, 4]);
      expect(host.presentRequests[1]['bytes'], equals(f4));

      // Next frame continues sequence monotonically.
      host.presentGate = null;
      await controller.presentFrame(width: 2, height: 2, bytes: f1);
      expect(controller.lastSequence, 5);
      expect(controller.presentedFrames, 3);
    });

    test('falls back to offscreen readback when native embedding is absent', () async {
      final host = _FakeGpuSurfaceHost(
        caps: const GpuSurfaceCapabilities(
          available: true,
          textureEmbedding: false,
          zeroCopy: false,
          platform: 'linux',
          backend: 'offscreen-only',
          reason: 'no GL texture bridge',
          maxDimension: 4096,
        ),
      );
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });
      final ok = await controller.initialize(width: 4, height: 4, scaleFactor: 1.0);
      expect(ok, isTrue);
      expect(controller.status, GpuSurfaceStatus.ready);
      expect(controller.mode, GpuSurfaceKind.offscreenReadback);
      expect(controller.textureId, isNull);
      expect(controller.fallbackReason, contains('no GL texture bridge'));
      expect(controller.fallbackReason, contains('offscreen'));
      expect(host.createRequests.single['mode'], 'offscreenReadback');
    });

    test('falls back to offscreen when native create fails and is recoverable', () async {
      final host = _FakeGpuSurfaceHost()..failNativeCreate = true;
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });
      final ok = await controller.initialize(width: 4, height: 4, scaleFactor: 1.0);
      expect(ok, isTrue);
      expect(controller.mode, GpuSurfaceKind.offscreenReadback);
      expect(controller.fallbackReason, contains('native create failed'));
      expect(host.calls.contains('createSurface:offscreenReadback'), isTrue);
    });

    test('reports unsupported with reason when capabilities unavailable', () async {
      final host = _FakeGpuSurfaceHost(
        caps: GpuSurfaceCapabilities.unavailable(
          platform: 'linux',
          backend: 'unavailable',
          reason: 'no GPU adapter',
        ),
      );
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });
      final states = <GpuSurfaceState>[];
      final sub = controller.stateStream.listen(states.add);
      final ok = await controller.initialize(width: 4, height: 4, scaleFactor: 1.0);
      await sub.cancel();
      expect(ok, isFalse);
      expect(controller.status, GpuSurfaceStatus.unsupported);
      expect(controller.fallbackReason, 'no GPU adapter');
      expect(controller.error, isNull);
      expect(host.createRequests, isEmpty);
      expect(states.last.status, GpuSurfaceStatus.unsupported);
    });

    test('present failure sets error status and recover restores ready', () async {
      final host = _FakeGpuSurfaceHost()..failPresent = true;
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });
      final states = <GpuSurfaceState>[];
      final sub = controller.stateStream.listen(states.add);
      expect(await controller.initialize(width: 2, height: 2, scaleFactor: 1.0), isTrue);

      await expectLater(
        controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16)),
        throwsA(isA<GpuSurfaceException>()),
      );
      expect(controller.status, GpuSurfaceStatus.error);
      expect(controller.error, contains('present exploded'));
      expect(controller.inFlight, isFalse);
      expect(states.last.status, GpuSurfaceStatus.error);
      // Presenting while in error is a state error.
      expect(
        () => controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16)),
        throwsStateError,
      );
      // Resize while in error is also a state error.
      await expectLater(
        controller.resize(width: 4, height: 4, scaleFactor: 1.0),
        throwsStateError,
      );

      host.failPresent = false;
      await controller.recoverDevice();
      expect(controller.status, GpuSurfaceStatus.ready);
      expect(controller.error, isNull);
      await controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16));
      expect(controller.presentedFrames, 1);
      expect(controller.lastSequence, 2);
      await sub.cancel();
      expect(states.map((s) => s.status), contains(GpuSurfaceStatus.recovering));
    });

    test('lifecycle state errors and pending drops on resize/recover/dispose', () async {
      final host = _FakeGpuSurfaceHost();
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });

      expect(
        () => controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16)),
        throwsStateError,
      );
      await expectLater(
        controller.resize(width: 2, height: 2, scaleFactor: 1.0),
        throwsStateError,
      );
      await expectLater(controller.setVisible(true), throwsStateError);
      await expectLater(controller.recoverDevice(), throwsStateError);
      await expectLater(
        controller.initialize(width: 0, height: 2, scaleFactor: 1.0),
        throwsArgumentError,
      );
      expect(controller.status, GpuSurfaceStatus.idle);

      expect(await controller.initialize(width: 2, height: 2, scaleFactor: 1.0), isTrue);
      await expectLater(
        controller.initialize(width: 2, height: 2, scaleFactor: 1.0),
        throwsStateError,
      );

      // Invalid frame payloads are rejected while staying ready.
      expect(
        () => controller.presentFrame(width: 2, height: 2, bytes: Uint8List(15)),
        throwsArgumentError,
      );
      expect(
        () => controller.presentFrame(
          width: 2,
          height: 2,
          bytes: Uint8List(16),
          format: 'bgra8888',
        ),
        throwsArgumentError,
      );
      expect(
        () => controller.presentFrame(
          width: 2,
          height: 2,
          bytes: Uint8List(16),
          sequence: -1,
        ),
        throwsArgumentError,
      );
      expect(controller.status, GpuSurfaceStatus.ready);
      expect(controller.presentedFrames, 0);

      // A pending frame is dropped when resizing clears the queue.
      host.presentGate = Completer<void>();
      final p1 = controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16));
      final p2 = controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16));
      expect(controller.hasPendingFrame, isTrue);
      await controller.resize(width: 4, height: 4, scaleFactor: 1.5);
      expect(controller.hasPendingFrame, isFalse);
      expect(controller.droppedFrames, 1);
      host.presentGate!.complete();
      await Future.wait(<Future<void>>[p1, p2]);
      expect(controller.width, 4);

      // Resize failure records error status.
      host.failResize = true;
      await expectLater(
        controller.resize(width: 8, height: 8, scaleFactor: 1.5),
        throwsA(isA<GpuSurfaceException>()),
      );
      expect(controller.status, GpuSurfaceStatus.error);
      expect(controller.error, contains('resize exploded'));
      host.failResize = false;
      await controller.recoverDevice();

      // Recover failure records error status.
      host.failRecover = true;
      await expectLater(controller.recoverDevice(), throwsA(isA<GpuSurfaceException>()));
      expect(controller.status, GpuSurfaceStatus.error);
      expect(controller.error, contains('recover exploded'));
      host.failRecover = false;
      await controller.recoverDevice();
      expect(controller.status, GpuSurfaceStatus.ready);

      // Dispose is idempotent and terminal; dispose host errors are recorded.
      host.failDispose = true;
      await controller.dispose();
      expect(controller.status, GpuSurfaceStatus.disposed);
      expect(controller.error, contains('dispose exploded'));
      expect(host.disposeCalls, 1);
      await controller.dispose();
      expect(host.disposeCalls, 1);
      expect(
        () => controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16)),
        throwsStateError,
      );
      await expectLater(
        controller.resize(width: 2, height: 2, scaleFactor: 1.0),
        throwsStateError,
      );
      await expectLater(
        controller.initialize(width: 2, height: 2, scaleFactor: 1.0),
        throwsStateError,
      );
      await expectLater(controller.recoverDevice(), throwsStateError);
      await expectLater(controller.setVisible(true), throwsStateError);
    });

    test('explicit sequence values are honored and advanced past after use', () async {
      final host = _FakeGpuSurfaceHost();
      final controller = GpuSurfaceController(host: host);
      addTearDown(() async {
        await controller.close();
      });
      expect(await controller.initialize(width: 2, height: 2, scaleFactor: 1.0), isTrue);
      await controller.presentFrame(
        width: 2,
        height: 2,
        bytes: Uint8List(16),
        sequence: 10,
      );
      await controller.presentFrame(width: 2, height: 2, bytes: Uint8List(16));
      expect(host.presentRequests.map((r) => r['sequence']).toList(), <int>[10, 11]);
      expect(controller.lastSequence, 11);
    });
  });
}

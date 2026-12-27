import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/platform/engine_mode.dart';
import 'package:rust_browser/platform/webview_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(kWebViewChannelName);
  final calls = <MethodCall>[];

  void setHandler(Future<dynamic> Function(MethodCall call)? handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);
  }

  tearDown(() {
    setHandler(null);
    calls.clear();
  });

  group('Linux texture capability probing', () {
    test('isAvailable reports textureEmbedding capability', () async {
      setHandler((call) async {
        calls.add(call);
        expect(call.method, 'isAvailable');
        return {
          'available': true,
          'reason': 'WebKitGTK loaded via dlopen',
          'textureEmbedding': true,
        };
      });

      final caps = await MethodChannelWebViewHost.probeCapabilities(
        PlatformWebViewKind.linuxWebKitGTK,
        channel: channel,
      );
      expect(caps.available, isTrue);
      expect(caps.textureEmbedding, isTrue);
      expect(caps.reason, contains('WebKitGTK'));
      final args = Map<String, dynamic>.from(calls.single.arguments as Map);
      expect(args['protocolVersion'], kWebViewProtocolVersion);
      expect(args['kind'], 'linux_webkitgtk');
    });

    test('textureEmbedding false is reported honestly when unavailable',
        () async {
      setHandler((call) async {
        calls.add(call);
        return {
          'available': true,
          'reason': 'snapshot symbols unavailable',
          'textureEmbedding': false,
        };
      });

      final caps = await MethodChannelWebViewHost.probeKindCapabilities(
        'linux_webkitgtk',
        channel: channel,
      );
      expect(caps.available, isTrue);
      expect(caps.textureEmbedding, isFalse);
      expect(caps.embeddedTexture, isFalse);
      expect(caps.reason, 'snapshot symbols unavailable');
    });

    test('missing plugin probe falls back to unavailable capabilities',
        () async {
      setHandler(null);
      final caps = await MethodChannelWebViewHost.probeCapabilities(
        PlatformWebViewKind.linuxWebKitGTK,
        channel: channel,
      );
      expect(caps.available, isFalse);
      expect(caps.textureEmbedding, isFalse);
    });
  });

  group('MethodChannelWebViewHost texture mode', () {
    test('create requests texture mode and parses textureId', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return {
              'available': true,
              'textureEmbedding': true,
              'textureMode': true,
              'textureId': 42,
            };
          default:
            return null;
        }
      });

      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'tex-1',
        textureMode: true,
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(host.isAvailable, isTrue);
      expect(host.textureEmbeddingSupported, isTrue);
      expect(host.usesTexture, isTrue);
      expect(host.textureId, 42);
      expect(host.textureFallbackReason, isNull);

      final create = calls.singleWhere((c) => c.method == 'create');
      final args = Map<String, dynamic>.from(create.arguments as Map);
      expect(args['protocolVersion'], kWebViewProtocolVersion);
      expect(args['kind'], 'linux_webkitgtk');
      expect(args['viewId'], 'tex-1');
      expect(args['textureMode'], isTrue);
      await host.dispose();
    });

    test('create falls back to overlay with honest texture fallback reason',
        () async {
      setHandler((call) async {
        calls.add(call);
        if (call.method == 'create') {
          return {
            'available': true,
            'textureEmbedding': false,
            'textureMode': false,
            'reason': 'WebKitGTK snapshot symbols are unavailable',
          };
        }
        return null;
      });

      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'fallback-1',
        textureMode: true,
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(host.isAvailable, isTrue);
      expect(host.usesTexture, isFalse);
      expect(host.embeddedTexture, isFalse);
      expect(host.textureId, isNull);
      expect(host.textureEmbeddingSupported, isFalse);
      expect(
        host.textureFallbackReason,
        'WebKitGTK snapshot symbols are unavailable',
      );
      await host.dispose();
      expect(calls.map((c) => c.method), contains('dispose'));
    });

    test('setTextureMode enables and disables texture embedding', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return {'available': true, 'textureEmbedding': true};
          case 'setTextureMode':
            final args = Map<String, dynamic>.from(call.arguments as Map);
            if (args['enabled'] == true) {
              return {
                'enabled': true,
                'textureEmbedding': true,
                'textureMode': true,
                'textureId': 7,
              };
            }
            return {
              'enabled': false,
              'textureEmbedding': true,
              'textureMode': false,
            };
          default:
            return null;
        }
      });

      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'toggle-1',
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(host.textureEmbeddingSupported, isTrue);
      expect(host.usesTexture, isFalse);

      expect(await host.setTextureMode(true), isTrue);
      expect(host.usesTexture, isTrue);
      expect(host.textureId, 7);
      final enableCall =
          calls.singleWhere((c) => c.method == 'setTextureMode');
      final enableArgs =
          Map<String, dynamic>.from(enableCall.arguments as Map);
      expect(enableArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(enableArgs['kind'], 'linux_webkitgtk');
      expect(enableArgs['viewId'], 'toggle-1');
      expect(enableArgs['enabled'], isTrue);

      expect(await host.setTextureMode(false), isTrue);
      expect(host.usesTexture, isFalse);
      expect(host.textureId, isNull);
      final modeCalls =
          calls.where((c) => c.method == 'setTextureMode').toList();
      expect(modeCalls, hasLength(2));
      final disableArgs =
          Map<String, dynamic>.from(modeCalls.last.arguments as Map);
      expect(disableArgs['enabled'], isFalse);
      // Host stays usable after toggling back to the native overlay path.
      expect(host.isAvailable, isTrue);
      await host.dispose();
    });

    test('setTextureMode unsupported/missing returns false safely', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setTextureMode':
            throw PlatformException(
              code: 'NOT_IMPLEMENTED',
              message: 'texture mode unsupported',
            );
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'unsupported-1',
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(await host.setTextureMode(true), isFalse);
      expect(host.isAvailable, isTrue);
      expect(host.usesTexture, isFalse);
      await host.dispose();

      setHandler(null);
      final missing = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'missing-1',
        channel: channel,
      );
      expect(await missing.setTextureMode(true), isFalse);
      expect(missing.isAvailable, isFalse);
    });

    test('setTextureMode surfaces non-optional platform errors', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setTextureMode':
            throw PlatformException(code: 'INTERNAL_ERROR', message: 'boom');
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'error-1',
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      await expectLater(
        host.setTextureMode(true),
        throwsA(
          isA<WebViewChannelException>()
              .having((e) => e.operation, 'operation', 'setTextureMode')
              .having((e) => e.code, 'code', 'INTERNAL_ERROR'),
        ),
      );
      await host.dispose();
    });
  });

  group('MethodChannelWebViewHost texture input forwarding', () {
    test('sendPointer forwards protocol v1 pointer events', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return {
              'available': true,
              'textureEmbedding': true,
              'textureMode': true,
              'textureId': 3,
            };
          case 'sendPointer':
          case 'sendKey':
            return true;
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'input-1',
        textureMode: true,
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(
        await host.sendPointer(
          type: 'down',
          x: 12.5,
          y: 24.0,
          button: 1,
          modifiers: 1,
        ),
        isTrue,
      );
      expect(
        await host.sendPointer(
          type: 'wheel',
          x: 10,
          y: 20,
          deltaX: 0.5,
          deltaY: -2.0,
        ),
        isTrue,
      );
      final pointerCalls =
          calls.where((c) => c.method == 'sendPointer').toList();
      expect(pointerCalls, hasLength(2));
      final downArgs =
          Map<String, dynamic>.from(pointerCalls.first.arguments as Map);
      expect(downArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(downArgs['kind'], 'linux_webkitgtk');
      expect(downArgs['viewId'], 'input-1');
      expect(downArgs['type'], 'down');
      expect(downArgs['x'], 12.5);
      expect(downArgs['y'], 24.0);
      expect(downArgs['button'], 1);
      expect(downArgs['deltaX'], 0.0);
      expect(downArgs['deltaY'], 0.0);
      expect(downArgs['modifiers'], 1);
      final wheelArgs =
          Map<String, dynamic>.from(pointerCalls.last.arguments as Map);
      expect(wheelArgs['type'], 'wheel');
      expect(wheelArgs['deltaX'], 0.5);
      expect(wheelArgs['deltaY'], -2.0);

      expect(await host.sendPointer(type: 'move', x: 1, y: 2), isTrue);
      expect(await host.sendPointer(type: 'up', x: 1, y: 2), isTrue);

      // Invalid pointer payloads are rejected without channel calls.
      final beforeInvalid = calls.length;
      await expectLater(
        host.sendPointer(type: 'tap', x: 0, y: 0),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        host.sendPointer(type: 'down', x: double.nan, y: 0),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        host.sendPointer(type: 'down', x: 0, y: 0, button: 0),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        host.sendPointer(type: 'wheel', x: 0, y: 0, deltaY: double.infinity),
        throwsA(isA<ArgumentError>()),
      );
      expect(calls.length, beforeInvalid);
      await host.dispose();
    });

    test('sendKey forwards keyboard events and validates input', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return {
              'available': true,
              'textureEmbedding': true,
              'textureMode': true,
              'textureId': 4,
            };
          case 'sendKey':
            return true;
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'key-1',
        textureMode: true,
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(await host.sendKey(key: 'a'), isTrue);
      expect(
        await host.sendKey(key: 'Enter', type: 'up', modifiers: 2),
        isTrue,
      );
      final keyCalls = calls.where((c) => c.method == 'sendKey').toList();
      expect(keyCalls, hasLength(2));
      final downArgs =
          Map<String, dynamic>.from(keyCalls.first.arguments as Map);
      expect(downArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(downArgs['kind'], 'linux_webkitgtk');
      expect(downArgs['viewId'], 'key-1');
      expect(downArgs['key'], 'a');
      expect(downArgs['type'], 'down');
      expect(downArgs['modifiers'], 0);
      final upArgs =
          Map<String, dynamic>.from(keyCalls.last.arguments as Map);
      expect(upArgs['key'], 'Enter');
      expect(upArgs['type'], 'up');
      expect(upArgs['modifiers'], 2);

      final beforeInvalid = calls.length;
      await expectLater(
        host.sendKey(key: ''),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        host.sendKey(key: 'a', type: 'press'),
        throwsA(isA<ArgumentError>()),
      );
      expect(calls.length, beforeInvalid);
      await host.dispose();
    });

    test('pointer/key optional methods fall back without disabling host',
        () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'sendPointer':
            throw PlatformException(
              code: 'UNSUPPORTED',
              message: 'pointer forwarding unsupported',
            );
          case 'sendKey':
            throw PlatformException(
              code: 'NOT_IMPLEMENTED',
              message: 'key forwarding unsupported',
            );
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'input-unsupported',
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      expect(await host.sendPointer(type: 'down', x: 1, y: 2), isFalse);
      expect(await host.sendKey(key: 'a'), isFalse);
      expect(await host.sendKey(key: 'a', type: 'up'), isFalse);
      expect(host.isAvailable, isTrue);
      await host.loadUrl('https://example.com');
      expect(calls.map((c) => c.method), contains('loadUrl'));
      await host.dispose();
    });

    test('missing plugin returns false for pointer/key forwarding', () async {
      setHandler(null);
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'input-missing',
        channel: channel,
      );
      expect(await host.initialize(), isFalse);
      expect(await host.sendPointer(type: 'down', x: 1, y: 2), isFalse);
      expect(await host.sendKey(key: 'a'), isFalse);
    });

    test('non-optional pointer/key platform errors surface', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'sendPointer':
            throw PlatformException(code: 'INVALID_ARGS', message: 'bad coords');
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'input-error',
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      await expectLater(
        host.sendPointer(type: 'down', x: 1, y: 2),
        throwsA(
          isA<WebViewChannelException>()
              .having((e) => e.operation, 'operation', 'sendPointer')
              .having((e) => e.code, 'code', 'INVALID_ARGS'),
        ),
      );
      await host.dispose();
    });
  });

  group('HybridEngineHost texture forwarding', () {
    test('forwards texture mode and input helpers to active host', () async {
      final caps = const PlatformWebViewCapabilities(
        platform: HostPlatform.linux,
        supportedKinds: [PlatformWebViewKind.linuxWebKitGTK],
        availableKinds: [PlatformWebViewKind.linuxWebKitGTK],
      );
      final policy = EngineModePolicy(capabilities: caps);
      final fakeHost = _TextureFakeHost(PlatformWebViewKind.linuxWebKitGTK);
      final hybrid = HybridEngineHost(
        policy: policy,
        capabilities: caps,
        webViewHostFactory: (_) => fakeHost,
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async => ProcessResult(0, 0, '', ''),
        ),
      );
      final session = await hybrid.openUrl('https://www.youtube.com/watch?v=1');
      expect(session.activeMode, EngineMode.platformWebView);

      expect(await hybrid.setWebViewTextureMode(true), isTrue);
      expect(fakeHost.textureModeCalls, [true]);
      expect(await hybrid.sendWebViewPointer(type: 'down', x: 3, y: 4), isTrue);
      expect(fakeHost.pointerTypes, ['down']);
      expect(await hybrid.sendWebViewKey(key: 'Enter'), isTrue);
      expect(fakeHost.keys, ['Enter']);
      await hybrid.dispose();
    });
  });
}

class _TextureFakeHost extends WebViewHost {
  _TextureFakeHost(this.kind);

  @override
  final PlatformWebViewKind kind;

  final List<bool> textureModeCalls = [];
  final List<String> pointerTypes = [];
  final List<String> keys = [];

  @override
  Future<void> loadUrl(
    String url, {
    Map<String, String>? headers,
    List<WebViewCookie>? cookies,
  }) async {}

  @override
  Future<String?> evaluateJavascript(String script) async => null;

  @override
  Future<bool> goBack() async => false;

  @override
  Future<bool> goForward() async => false;

  @override
  Future<void> reload() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<void> postMessage(String channel, Object? payload) async {}

  @override
  Future<void> injectCookies(List<WebViewCookie> cookies) async {}

  @override
  Future<void> setHeaders(Map<String, String> headers) async {}

  @override
  Future<bool> setTextureMode(bool enabled) async {
    textureModeCalls.add(enabled);
    return true;
  }

  @override
  Future<bool> sendPointer({
    required String type,
    required double x,
    required double y,
    int button = 1,
    double deltaX = 0,
    double deltaY = 0,
    int modifiers = 0,
  }) async {
    pointerTypes.add(type);
    return true;
  }

  @override
  Future<bool> sendKey({
    required String key,
    String type = 'down',
    int modifiers = 0,
  }) async {
    keys.add(key);
    return true;
  }
}

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/platform/engine_mode.dart';
import 'package:rust_browser/platform/webview_bridge.dart';

class _EmbedFakeHost extends WebViewHost {
  _EmbedFakeHost(this.kind);

  @override
  final PlatformWebViewKind kind;

  final List<String> loaded = [];
  final List<Map<String, Object?>> boundsCalls = [];
  final List<bool> visibleCalls = [];
  bool disposed = false;

  @override
  Future<void> loadUrl(
    String url, {
    Map<String, String>? headers,
    List<WebViewCookie>? cookies,
  }) async {
    loaded.add(url);
  }

  @override
  Future<String?> evaluateJavascript(String script) async => null;

  @override
  Future<bool> goBack() async => false;

  @override
  Future<bool> goForward() async => false;

  @override
  Future<void> reload() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
  }

  @override
  Future<void> postMessage(String channel, Object? payload) async {}

  @override
  Future<void> injectCookies(List<WebViewCookie> cookies) async {}

  @override
  Future<void> setHeaders(Map<String, String> headers) async {}

  @override
  Future<bool> setBounds({
    required double x,
    required double y,
    required double width,
    required double height,
    bool? visible,
  }) async {
    boundsCalls.add({
      'x': x,
      'y': y,
      'width': width,
      'height': height,
      'visible': visible,
    });
    return true;
  }

  @override
  Future<bool> setVisible(bool visible) async {
    visibleCalls.add(visible);
    return true;
  }
}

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

  group('MethodChannelWebViewHost embedded bounds', () {
    test('sends protocol v1 setBounds/setVisible payloads', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setBounds':
          case 'setVisible':
            return true;
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'embed-1',
      );
      expect(await host.initialize(), isTrue);

      expect(
        await host.setBounds(
          x: 12.5,
          y: 24.0,
          width: 320.0,
          height: 240.0,
          visible: false,
        ),
        isTrue,
      );
      final boundsCall = calls.singleWhere((c) => c.method == 'setBounds');
      final args = Map<String, dynamic>.from(boundsCall.arguments as Map);
      expect(args['protocolVersion'], kWebViewProtocolVersion);
      expect(args['kind'], 'linux_webkitgtk');
      expect(args['viewId'], 'embed-1');
      expect(args['x'], 12.5);
      expect(args['y'], 24.0);
      expect(args['width'], 320.0);
      expect(args['height'], 240.0);
      expect(args['visible'], isFalse);

      expect(
        await host.setBounds(x: 0, y: 0, width: 100, height: 50),
        isTrue,
      );
      final boundsCalls =
          calls.where((c) => c.method == 'setBounds').toList();
      expect(boundsCalls, hasLength(2));
      final secondArgs =
          Map<String, dynamic>.from(boundsCalls.last.arguments as Map);
      expect(secondArgs.containsKey('visible'), isFalse);

      expect(await host.setVisible(true), isTrue);
      final visibleCall = calls.singleWhere((c) => c.method == 'setVisible');
      final visibleArgs =
          Map<String, dynamic>.from(visibleCall.arguments as Map);
      expect(visibleArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(visibleArgs['kind'], 'linux_webkitgtk');
      expect(visibleArgs['viewId'], 'embed-1');
      expect(visibleArgs['visible'], isTrue);

      // Invalid geometry is rejected locally without a channel call.
      final beforeInvalid = calls.length;
      await expectLater(
        host.setBounds(x: 0, y: 0, width: -1, height: 10),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        host.setBounds(x: double.nan, y: 0, width: 1, height: 1),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        host.setBounds(x: 0, y: 0, width: 1, height: double.infinity),
        throwsA(isA<ArgumentError>()),
      );
      expect(calls.length, beforeInvalid);

      await host.dispose();
      await expectLater(
        host.setBounds(x: 0, y: 0, width: 1, height: 1),
        throwsA(isA<StateError>()),
      );
      await expectLater(host.setVisible(false), throwsA(isA<StateError>()));
    });

    test('auto-initializes before applying bounds when needed', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setBounds':
            return true;
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.macosWKWebView,
        viewId: 'mac-embed',
      );
      expect(
        await host.setBounds(x: 1, y: 2, width: 300, height: 200),
        isTrue,
      );
      expect(calls.map((c) => c.method).toList(), ['create', 'setBounds']);
      expect(host.isAvailable, isTrue);
      final args = Map<String, dynamic>.from(calls.last.arguments as Map);
      expect(args['kind'], 'macos_wkwebview');
      expect(args['protocolVersion'], kWebViewProtocolVersion);
      expect(args['viewId'], 'mac-embed');
      await host.dispose();
    });

    test('unimplemented optional methods return false without disabling host',
        () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'loadUrl':
            return null;
          case 'setBounds':
            throw PlatformException(
              code: 'NOT_IMPLEMENTED',
              message: 'embedded bounds not supported',
            );
          case 'setVisible':
            throw PlatformException(
              code: 'UNSUPPORTED',
              message: 'embedded visibility not supported',
            );
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.androidWebView,
        viewId: 'legacy-host',
      );
      expect(await host.initialize(), isTrue);
      expect(await host.setBounds(x: 0, y: 0, width: 10, height: 10), isFalse);
      expect(await host.setVisible(false), isFalse);
      // Optional method failures must not mark the WebView unavailable.
      expect(host.isAvailable, isTrue);
      await host.loadUrl('https://example.com');
      expect(calls.map((c) => c.method), contains('loadUrl'));
      await host.dispose();
      expect(calls.map((c) => c.method), contains('dispose'));
    });

    test('non-optional platform errors surface as WebViewChannelException',
        () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setBounds':
            throw PlatformException(code: 'INTERNAL_ERROR', message: 'boom');
          default:
            return null;
        }
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'error-host',
      );
      expect(await host.initialize(), isTrue);
      await expectLater(
        host.setBounds(x: 0, y: 0, width: 10, height: 10),
        throwsA(
          isA<WebViewChannelException>()
              .having((e) => e.operation, 'operation', 'setBounds')
              .having((e) => e.code, 'code', 'INTERNAL_ERROR')
              .having((e) => e.message, 'message', 'boom'),
        ),
      );
      await host.dispose();
    });

    test('missing plugin returns false for optional methods and stays safe',
        () async {
      setHandler(null);
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.macosWKWebView,
        viewId: 'no-plugin',
      );
      expect(await host.initialize(), isFalse);
      expect(host.isAvailable, isFalse);
      expect(await host.setBounds(x: 0, y: 0, width: 10, height: 10), isFalse);
      expect(await host.setVisible(true), isFalse);
      await expectLater(
        host.loadUrl('https://example.com'),
        throwsA(isA<WebViewUnsupportedException>()),
      );

      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.macOS,
        environment: const {},
        channel: channel,
      );
      expect(caps.supportedKinds, [PlatformWebViewKind.macosWKWebView]);
      expect(caps.availableKinds, isEmpty);
      expect(caps.hasNativeWebView, isFalse);
      expect(caps.reason, contains('No native WebView plugin'));
    });

    test('detects macOS WKWebView availability through isAvailable probe',
        () async {
      setHandler((call) async {
        calls.add(call);
        if (call.method == 'isAvailable') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          return args['kind'] == 'macos_wkwebview';
        }
        return null;
      });
      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.macOS,
        environment: const {},
        channel: channel,
      );
      expect(caps.supportedKinds, [PlatformWebViewKind.macosWKWebView]);
      expect(caps.availableKinds, [PlatformWebViewKind.macosWKWebView]);
      expect(caps.hasNativeWebView, isTrue);
      expect(calls.map((c) => c.method), ['isAvailable']);
      final probeArgs = Map<String, dynamic>.from(calls.single.arguments as Map);
      expect(probeArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(probeArgs['kind'], 'macos_wkwebview');
    });

    test('HybridEngineHost forwards embedded bounds methods to active host',
        () async {
      final caps = const PlatformWebViewCapabilities(
        platform: HostPlatform.linux,
        supportedKinds: [PlatformWebViewKind.linuxWebKitGTK],
        availableKinds: [PlatformWebViewKind.linuxWebKitGTK],
      );
      final policy = EngineModePolicy(capabilities: caps);
      final fakeHost = _EmbedFakeHost(PlatformWebViewKind.linuxWebKitGTK);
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
      expect(
        await hybrid.setWebViewBounds(
          x: 4,
          y: 5,
          width: 600,
          height: 400,
          visible: false,
        ),
        isTrue,
      );
      expect(await hybrid.setWebViewVisible(true), isTrue);
      expect(fakeHost.boundsCalls.single['x'], 4.0);
      expect(fakeHost.boundsCalls.single['y'], 5.0);
      expect(fakeHost.boundsCalls.single['width'], 600.0);
      expect(fakeHost.boundsCalls.single['height'], 400.0);
      expect(fakeHost.boundsCalls.single['visible'], isFalse);
      expect(fakeHost.visibleCalls, [true]);
      await hybrid.dispose();
      expect(fakeHost.disposed, isTrue);
    });
  });
}

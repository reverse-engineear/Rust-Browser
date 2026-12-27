import 'dart:convert';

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

  Future<void> platformEvent(String method, Map<String, Object?> args) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      kWebViewChannelName,
      channel.codec.encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );
  }

  tearDown(() {
    setHandler(null);
    calls.clear();
  });

  group('Apple platform detection', () {
    test('macOS WKWebView capability detection probes macos_wkwebview',
        () async {
      setHandler((call) async {
        calls.add(call);
        if (call.method == 'isAvailable') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (args['kind'] == 'macos_wkwebview') {
            return {
              'available': true,
              'reason': 'WKWebView (WebKit) available',
            };
          }
          return {'available': false, 'reason': 'unsupported kind'};
        }
        return null;
      });

      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.macOS,
        environment: const {},
        channel: channel,
      );
      expect(caps.platform, HostPlatform.macOS);
      expect(caps.supportedKinds, [PlatformWebViewKind.macosWKWebView]);
      expect(caps.availableKinds, [PlatformWebViewKind.macosWKWebView]);
      expect(caps.hasNativeWebView, isTrue);
      expect(caps.preferredKind, PlatformWebViewKind.macosWKWebView);
      expect(calls, hasLength(1));
      final probeArgs = Map<String, dynamic>.from(calls.single.arguments as Map);
      expect(calls.single.method, 'isAvailable');
      expect(probeArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(probeArgs['kind'], 'macos_wkwebview');
    });

    test('macOS availability false response yields no available kind',
        () async {
      setHandler((call) async {
        calls.add(call);
        return {'available': false, 'reason': 'WKWebView disabled'};
      });
      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.macOS,
        environment: const {},
        channel: channel,
      );
      expect(caps.supportedKinds, [PlatformWebViewKind.macosWKWebView]);
      expect(caps.availableKinds, isEmpty);
      expect(caps.reason, contains('No native WebView plugin'));
      expect(caps.reason, isNot(contains('iOS')));
    });

    test('iOS probe uses ios_wkwebview kind and protocol v1', () async {
      setHandler((call) async {
        calls.add(call);
        if (call.method == 'isAvailable') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (args['kind'] == kIOSWebViewKindId) {
            return {
              'available': true,
              'reason': 'WKWebView (WebKit) available',
            };
          }
          return {'available': false, 'reason': 'unsupported kind'};
        }
        return null;
      });

      expect(kIOSWebViewKindId, 'ios_wkwebview');
      expect(
        await MethodChannelWebViewHost.probeKindIdAvailability(
          'IOS_WKWEBVIEW',
          channel: channel,
        ),
        isTrue,
      );
      expect(
        await MethodChannelWebViewHost.probeIOSWKWebViewAvailability(
          channel: channel,
        ),
        isTrue,
      );
      expect(calls, hasLength(2));
      for (final call in calls) {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        expect(call.method, 'isAvailable');
        expect(args['protocolVersion'], kWebViewProtocolVersion);
        expect(args['kind'], 'ios_wkwebview');
      }
    });

    test('iOS probe gracefully reports false for missing/unsupported plugin',
        () async {
      setHandler(null);
      expect(
        await MethodChannelWebViewHost.probeIOSWKWebViewAvailability(
          channel: channel,
        ),
        isFalse,
      );
      expect(
        await MethodChannelWebViewHost.probeKindIdAvailability(
          '  ',
          channel: channel,
        ),
        isFalse,
      );

      setHandler((call) async {
        throw PlatformException(code: 'UNSUPPORTED', message: 'no iOS plugin');
      });
      expect(
        await MethodChannelWebViewHost.probeIOSWKWebViewAvailability(
          channel: channel,
        ),
        isFalse,
      );
    });

    test('detectCapabilities still reports no kinds for HostPlatform.iOS',
        () async {
      // PlatformWebViewKind has no iOS value yet (engine_mode.dart is out of
      // scope for this change); the raw-kind probe above is the iOS path.
      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.iOS,
        environment: const {},
        channel: channel,
      );
      expect(caps.supportedKinds, isEmpty);
      expect(caps.availableKinds, isEmpty);
      expect(caps.hasNativeWebView, isFalse);
      expect(caps.reason, contains('iOS'));
    });
  });

  group('macOS WKWebView host protocol', () {
    test('sends v1 payloads and handles optional bounds/visibility', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setBounds':
          case 'setVisible':
            return true;
          case 'evaluateJavascript':
            return '42';
          case 'goBack':
            return true;
          case 'goForward':
            return false;
          default:
            return null;
        }
      });

      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.macosWKWebView,
        viewId: 'mac-1',
      );
      expect(host.protocolKindId, 'macos_wkwebview');
      expect(await host.initialize(), isTrue);
      expect(host.isAvailable, isTrue);

      final create = calls.singleWhere((c) => c.method == 'create');
      final createArgs = Map<String, dynamic>.from(create.arguments as Map);
      expect(createArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(createArgs['kind'], 'macos_wkwebview');
      expect(createArgs['viewId'], 'mac-1');
      expect(createArgs['javascriptEnabled'], isTrue);

      expect(
        await host.setBounds(
          x: 10,
          y: 20,
          width: 640,
          height: 480,
          visible: true,
        ),
        isTrue,
      );
      final boundsCall = calls.singleWhere((c) => c.method == 'setBounds');
      final boundsArgs = Map<String, dynamic>.from(boundsCall.arguments as Map);
      expect(boundsArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(boundsArgs['kind'], 'macos_wkwebview');
      expect(boundsArgs['viewId'], 'mac-1');
      expect(boundsArgs['x'], 10.0);
      expect(boundsArgs['y'], 20.0);
      expect(boundsArgs['width'], 640.0);
      expect(boundsArgs['height'], 480.0);
      expect(boundsArgs['visible'], isTrue);

      expect(await host.setVisible(false), isTrue);
      final visibleCall = calls.singleWhere((c) => c.method == 'setVisible');
      final visibleArgs = Map<String, dynamic>.from(visibleCall.arguments as Map);
      expect(visibleArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(visibleArgs['kind'], 'macos_wkwebview');
      expect(visibleArgs['viewId'], 'mac-1');
      expect(visibleArgs['visible'], isFalse);

      await host.loadUrl(
        'https://example.com/',
        headers: const {'X-Test': '1'},
        cookies: const [
          WebViewCookie(name: 'sid', value: 'abc', domain: 'example.com'),
        ],
      );
      await host.setHeaders(const {'X-Updated': '2'});
      expect(await host.evaluateJavascript('21 * 2'), '42');
      expect(await host.goBack(), isTrue);
      expect(await host.goForward(), isFalse);
      await host.reload();
      await host.postMessage('rustBrowser', {'ping': true});
      await host.injectCookies(const [
        WebViewCookie(name: 'theme', value: 'dark', domain: 'example.com'),
      ]);

      final post = calls.singleWhere((c) => c.method == 'postMessage');
      final postArgs = Map<String, dynamic>.from(post.arguments as Map);
      expect(postArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(postArgs['kind'], 'macos_wkwebview');
      expect(postArgs['channel'], 'rustBrowser');
      expect(jsonDecode(postArgs['payload'] as String), {'ping': true});

      await host.dispose();
      expect(calls.map((c) => c.method), contains('dispose'));
    });

    test('dispatches all six native events for macOS host', () async {
      setHandler((call) async {
        if (call.method == 'create') return true;
        return null;
      });
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.macosWKWebView,
        viewId: 'mac-events',
      );
      expect(await host.initialize(), isTrue);

      final events = <String>[];
      final errors = <WebViewError>[];
      final messages = <WebViewMessage>[];
      host.onPageStarted = (url) => events.add('start:$url');
      host.onPageFinished = (url) => events.add('finish:$url');
      host.onTitleChanged = (title) => events.add('title:$title');
      host.onUrlChanged = (url) => events.add('url:$url');
      host.onError = errors.add;
      host.onMessage = messages.add;

      await platformEvent('onPageStarted', {
        'viewId': 'mac-events',
        'url': 'https://example.com/',
      });
      await platformEvent('onPageFinished', {
        'viewId': 'mac-events',
        'url': 'https://example.com/',
      });
      await platformEvent('onTitleChanged', {
        'viewId': 'mac-events',
        'title': 'Example',
      });
      await platformEvent('onUrlChanged', {
        'viewId': 'mac-events',
        'url': 'https://example.com/next',
      });
      await platformEvent('onError', {
        'viewId': 'mac-events',
        'code': -10,
        'description': 'Blocked non-http(s) navigation',
        'url': 'file:///etc/passwd',
        'isMainFrame': true,
      });
      await platformEvent('onMessage', {
        'viewId': 'mac-events',
        'channel': 'rustBrowser',
        'payload': jsonEncode({'pong': true}),
        'origin': 'https://example.com',
      });

      expect(events, [
        'start:https://example.com/',
        'finish:https://example.com/',
        'title:Example',
        'url:https://example.com/next',
      ]);
      expect(errors, hasLength(1));
      expect(errors.single.code, -10);
      expect(errors.single.isMainFrame, isTrue);
      expect(messages, hasLength(1));
      expect(messages.single.channel, 'rustBrowser');
      expect(messages.single.payload, {'pong': true});
      expect(messages.single.origin, 'https://example.com');
      await host.dispose();
    });
  });

  group('iOS WKWebView host protocol', () {
    test('iosWKWebView factory sends ios_wkwebview wire kind', () async {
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

      final host = MethodChannelWebViewHost.iosWKWebView(
        viewId: 'ios-1',
        channel: channel,
      );
      // Placeholder Dart kind; wire kind is ios_wkwebview.
      expect(host.kind, PlatformWebViewKind.macosWKWebView);
      expect(host.protocolKindId, kIOSWebViewKindId);
      expect(await host.initialize(), isTrue);

      final createArgs =
          Map<String, dynamic>.from(calls.first.arguments as Map);
      expect(createArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(createArgs['kind'], 'ios_wkwebview');
      expect(createArgs['viewId'], 'ios-1');

      expect(
        await host.setBounds(
          x: 0,
          y: 44,
          width: 390,
          height: 700,
          visible: false,
        ),
        isTrue,
      );
      final boundsArgs =
          Map<String, dynamic>.from(calls.last.arguments as Map);
      expect(calls.last.method, 'setBounds');
      expect(boundsArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(boundsArgs['kind'], 'ios_wkwebview');
      expect(boundsArgs['viewId'], 'ios-1');
      expect(boundsArgs['x'], 0.0);
      expect(boundsArgs['y'], 44.0);
      expect(boundsArgs['width'], 390.0);
      expect(boundsArgs['height'], 700.0);
      expect(boundsArgs['visible'], isFalse);

      expect(await host.setVisible(true), isTrue);
      final visibleArgs =
          Map<String, dynamic>.from(calls.last.arguments as Map);
      expect(calls.last.method, 'setVisible');
      expect(visibleArgs['kind'], 'ios_wkwebview');
      expect(visibleArgs['visible'], isTrue);

      await host.loadUrl('https://example.com/ios');
      final loadArgs = Map<String, dynamic>.from(
        calls.singleWhere((c) => c.method == 'loadUrl').arguments as Map,
      );
      expect(loadArgs['kind'], 'ios_wkwebview');
      expect(loadArgs['viewId'], 'ios-1');
      await host.dispose();
      expect(calls.map((c) => c.method), contains('dispose'));
    });

    test('iOS optional methods auto-init and preserve availability', () async {
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setBounds':
            return true;
          case 'setVisible':
            throw PlatformException(
              code: 'NOT_IMPLEMENTED',
              message: 'visibility not supported',
            );
          default:
            return null;
        }
      });

      final host = MethodChannelWebViewHost.iosWKWebView(
        viewId: 'ios-auto',
        channel: channel,
      );
      expect(
        await host.setBounds(x: 1, y: 2, width: 300, height: 200),
        isTrue,
      );
      expect(calls.map((c) => c.method).toList(), ['create', 'setBounds']);
      expect(await host.initialize(), isTrue);
      expect(host.isAvailable, isTrue);
      // Optional NOT_IMPLEMENTED resolves to false without disabling host.
      expect(await host.setVisible(false), isFalse);
      expect(host.isAvailable, isTrue);
      await host.loadUrl('https://example.com/');
      expect(calls.map((c) => c.method), contains('loadUrl'));
      await host.dispose();
    });

    test('iOS optional methods gracefully handle missing plugin and errors',
        () async {
      setHandler(null);
      final host = MethodChannelWebViewHost.iosWKWebView(
        viewId: 'ios-missing',
        channel: channel,
      );
      expect(await host.initialize(), isFalse);
      expect(host.isAvailable, isFalse);
      expect(await host.setBounds(x: 0, y: 0, width: 10, height: 10), isFalse);
      expect(await host.setVisible(true), isFalse);
      await expectLater(
        host.loadUrl('https://example.com/'),
        throwsA(isA<WebViewUnsupportedException>()),
      );

      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
            return true;
          case 'setBounds':
            throw PlatformException(code: 'INTERNAL_ERROR', message: 'boom');
          case 'setVisible':
            throw PlatformException(code: 'UNSUPPORTED', message: 'nope');
          default:
            return null;
        }
      });
      final errorHost = MethodChannelWebViewHost.iosWKWebView(
        viewId: 'ios-error',
        channel: channel,
      );
      expect(await errorHost.initialize(), isTrue);
      expect(await errorHost.setVisible(true), isFalse);
      expect(errorHost.isAvailable, isTrue);
      await expectLater(
        errorHost.setBounds(x: 0, y: 0, width: 10, height: 10),
        throwsA(
          isA<WebViewChannelException>()
              .having((e) => e.operation, 'operation', 'setBounds')
              .having((e) => e.code, 'code', 'INTERNAL_ERROR'),
        ),
      );
      await errorHost.dispose();
    });

    test('native events work for iOS host viewId filtering', () async {
      setHandler((call) async {
        if (call.method == 'create') return true;
        return null;
      });
      final host = MethodChannelWebViewHost.iosWKWebView(
        viewId: 'ios-events',
        channel: channel,
      );
      expect(await host.initialize(), isTrue);
      final titles = <String>[];
      host.onTitleChanged = titles.add;
      await platformEvent('onTitleChanged', {
        'viewId': 'ios-events',
        'title': 'iOS Title',
      });
      await platformEvent('onTitleChanged', {
        'viewId': 'other-view',
        'title': 'Ignored',
      });
      expect(titles, ['iOS Title']);
      await host.dispose();
    });
  });
}

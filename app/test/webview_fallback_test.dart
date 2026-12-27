import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/platform/engine_mode.dart';
import 'package:rust_browser/platform/webview_bridge.dart';
import 'package:rust_browser/ui/engine_mode_sheet.dart';

PlatformWebViewCapabilities _linuxCapsAvailable() {
  return const PlatformWebViewCapabilities(
    platform: HostPlatform.linux,
    supportedKinds: [
      PlatformWebViewKind.linuxWebKitGTK,
      PlatformWebViewKind.linuxCEF,
    ],
    availableKinds: [PlatformWebViewKind.linuxWebKitGTK],
  );
}

ProcessResult _exit(int code, [String out = '', String err = '']) =>
    ProcessResult(0, code, out, err);

class _FakeWebViewHost extends WebViewHost {
  _FakeWebViewHost({
    required this.kind,
    this.available = true,
    this.throwUnsupportedOnLoad = false,
  });

  @override
  final PlatformWebViewKind kind;
  bool available;
  bool throwUnsupportedOnLoad;
  bool initialized = false;
  bool disposed = false;
  final List<String> loadedUrls = [];
  final List<String> scripts = [];
  Map<String, String>? lastHeaders;
  List<WebViewCookie>? lastCookies;
  final List<String> posted = [];
  final List<WebViewCookie> injected = [];
  Map<String, String>? setHeaderCalls;
  int backCalls = 0;
  int forwardCalls = 0;
  int reloadCalls = 0;

  @override
  bool get isAvailable => available && !disposed;

  @override
  Future<bool> initialize() async {
    initialized = true;
    return available;
  }

  @override
  Future<void> loadUrl(
    String url, {
    Map<String, String>? headers,
    List<WebViewCookie>? cookies,
  }) async {
    if (throwUnsupportedOnLoad) {
      throw WebViewUnsupportedException(
        kind: kind,
        operation: 'loadUrl',
        message: 'fake unsupported',
      );
    }
    loadedUrls.add(url);
    lastHeaders = headers;
    lastCookies = cookies;
  }

  @override
  Future<String?> evaluateJavascript(String script) async {
    scripts.add(script);
    return 'result:$script';
  }

  @override
  Future<bool> goBack() async {
    backCalls++;
    return true;
  }

  @override
  Future<bool> goForward() async {
    forwardCalls++;
    return false;
  }

  @override
  Future<void> reload() async {
    reloadCalls++;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }

  @override
  Future<void> postMessage(String channel, Object? payload) async {
    posted.add('$channel:${jsonEncode(payload)}');
  }

  @override
  Future<void> injectCookies(List<WebViewCookie> cookies) async {
    injected.addAll(cookies);
  }

  @override
  Future<void> setHeaders(Map<String, String> headers) async {
    setHeaderCalls = Map.of(headers);
  }

  void emitPageFinished(String url) => onPageFinished?.call(url);
  void emitMessage(String channel, Object? payload) =>
      onMessage?.call(WebViewMessage(channel: channel, payload: payload));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EngineModePolicy rules and priority', () {
    test('exact, wildcard, glob and URL patterns match correctly', () {
      final policy = EngineModePolicy(
        clock: () => DateTime.utc(2026, 1, 1),
        capabilities: _linuxCapsAvailable(),
      );
      policy.setSiteRule('example.com', EngineMode.systemBrowser);
      policy.setSiteRule('*.example.org', EngineMode.platformWebView);
      policy.setSiteRule('www.*.example.net', EngineMode.systemBrowser);
      policy.setSiteRule('https://example.com/app/*', EngineMode.platformWebView);

      expect(policy.ruleForUrl('https://example.com')?.mode,
          EngineMode.systemBrowser);
      expect(policy.ruleForUrl('https://EXAMPLE.com/path')?.mode,
          EngineMode.systemBrowser);
      expect(policy.ruleForUrl('https://example.com:8443/x')?.mode,
          EngineMode.systemBrowser);
      expect(policy.ruleForUrl('https://sub.example.org/x')?.mode,
          EngineMode.platformWebView);
      expect(policy.ruleForUrl('https://a.b.example.org/x')?.mode,
          EngineMode.platformWebView);
      // *.domain does not match the apex.
      expect(policy.ruleForUrl('https://example.org/x'), isNull);
      expect(policy.ruleForUrl('https://www.foo.example.net/x')?.mode,
          EngineMode.systemBrowser);
      expect(policy.ruleForUrl('https://foo.example.net/x'), isNull);
      expect(policy.ruleForUrl('https://example.com/app/page')?.pattern,
          'https://example.com/app/*');
      expect(policy.ruleForUrl('https://example.com/other')?.pattern,
          'example.com');
      expect(policy.ruleForUrl('engine://home'), isNull);
    });

    test('longest / most specific rule wins', () {
      final policy = EngineModePolicy(
        clock: () => DateTime.utc(2026, 1, 1),
        capabilities: _linuxCapsAvailable(),
      );
      policy.setSiteRule('example.com', EngineMode.systemBrowser);
      policy.setSiteRule('*.example.com', EngineMode.platformWebView);
      policy.setSiteRule('www.example.com', EngineMode.rustEngine);
      policy.setSiteRule('*.sub.example.com', EngineMode.systemBrowser);

      expect(
        policy.decide('https://example.com').mode,
        EngineMode.systemBrowser,
      );
      expect(
        policy.decide('https://api.example.com').mode,
        EngineMode.platformWebView,
      );
      expect(
        policy.decide('https://api.example.com').rulePattern,
        '*.example.com',
      );
      expect(
        policy.decide('https://www.example.com').mode,
        EngineMode.rustEngine,
      );
      expect(
        policy.decide('https://a.sub.example.com').mode,
        EngineMode.systemBrowser,
      );
      // Exact `www.example.com` does not match `www.sub.example.com`.
      expect(
        policy.decide('https://www.sub.example.com').rulePattern,
        '*.sub.example.com',
      );
    });

    test('explicit user choice beats automatic fallback signals and cooldown',
        () {
      final now = DateTime.utc(2026, 1, 1, 12);
      final policy = EngineModePolicy(
        clock: () => now,
        failureThreshold: 1,
        capabilities: _linuxCapsAvailable(),
      );
      policy.setSiteModeForUrl('https://docs.google.com/document/1',
          EngineMode.rustEngine,
          reason: 'Keep in Rust engine');
      policy.recordFailure('docs.google.com', reason: 'boom');
      expect(policy.isInCooldown('docs.google.com'), isTrue);

      final decision = policy.decide(
        'https://docs.google.com/document/1',
        statusCode: 403,
        title: 'Just a moment...',
        jsError: 'Unsupported JS: WebAssembly',
        htmlLength: 0,
        forceFailure: true,
      );
      expect(decision.mode, EngineMode.rustEngine);
      expect(decision.fallback, isFalse);
      expect(decision.isExplicitRule, isTrue);
      expect(decision.reason, 'Keep in Rust engine');
      expect(decision.rulePattern, 'docs.google.com');

      policy.switchMode('https://docs.google.com/document/1',
          EngineMode.systemBrowser);
      final switched = policy.decide('https://docs.google.com/document/1',
          forceFailure: true);
      expect(switched.mode, EngineMode.systemBrowser);
      expect(switched.fallback, isFalse);
      expect(switched.kind, isNull);
    });

    test('manual switch, automatic clear and global auto-fallback toggle', () {
      final policy = EngineModePolicy(
        clock: () => DateTime.utc(2026, 1, 1),
        capabilities: _linuxCapsAvailable(),
      );
      expect(
        policy.decide('https://example.com').mode,
        EngineMode.rustEngine,
      );

      final rule = policy.switchMode(
        'https://example.com/page',
        EngineMode.platformWebView,
        reason: 'Need modern JS',
      );
      expect(rule.pattern, 'example.com');
      expect(policy.rules, hasLength(1));
      var decision = policy.decide('https://example.com/other');
      expect(decision.mode, EngineMode.platformWebView);
      expect(decision.kind, PlatformWebViewKind.linuxWebKitGTK);
      expect(decision.fallback, isFalse);

      expect(policy.useAutomaticFallbackForUrl('https://example.com/page'),
          isTrue);
      expect(policy.rules, isEmpty);
      expect(policy.decide('https://example.com/page').mode,
          EngineMode.rustEngine);

      // Global automatic fallback off -> signals do nothing.
      policy.automaticFallbackEnabled = false;
      decision = policy.decide(
        'https://www.youtube.com/watch?v=1',
        statusCode: 403,
        forceFailure: true,
      );
      expect(decision.mode, EngineMode.rustEngine);
      expect(decision.fallback, isFalse);
      expect(decision.reason, contains('disabled'));

      // Explicit rule still wins when automatic fallback is off.
      policy.setSiteModeForUrl(
          'https://www.youtube.com/watch?v=1', EngineMode.systemBrowser);
      expect(
        policy.decide('https://www.youtube.com/watch?v=1').mode,
        EngineMode.systemBrowser,
      );
    });

    test('rule update preserves createdAt and advances updatedAt', () {
      var now = DateTime.utc(2026, 1, 1, 8);
      final policy = EngineModePolicy(clock: () => now);
      final first = policy.setSiteRule('example.com', EngineMode.rustEngine);
      now = DateTime.utc(2026, 1, 2, 9);
      final second = policy.setSiteRule(
        'EXAMPLE.COM',
        EngineMode.platformWebView,
        webViewKind: PlatformWebViewKind.linuxCEF,
      );
      expect(second.createdAt, first.createdAt);
      expect(second.updatedAt.isAfter(first.updatedAt), isTrue);
      expect(policy.rules, hasLength(1));
      expect(policy.ruleForPattern('example.com')?.mode,
          EngineMode.platformWebView);
      expect(policy.ruleForPattern('example.com')?.webViewKind,
          PlatformWebViewKind.linuxCEF);
    });
  });

  group('Automatic fallback signals and cooldown', () {
    test('shouldFallback detects status, title, JS error, HTML and SPA', () {
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());
      expect(policy.shouldFallback(403, 'Example', null, 5000), isTrue);
      expect(policy.shouldFallback(200, 'Example', null, 5000), isFalse);

      expect(
        policy.shouldFallback(200, 'Just a moment...', null, 5000),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'Attention Required! | Cloudflare', null, 5000),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'reCAPTCHA verification', null, 5000),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'Normal page', 'Unsupported JS feature: WebAssembly', 5000),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'Normal page', 'SyntaxError: Unexpected token', 5000),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'Normal page', 'ReferenceError: x is not defined', 5000),
        isFalse,
      );
      expect(policy.shouldFallback(200, 'Blank', null, 0), isTrue);
      expect(policy.shouldFallback(200, 'Blank', null, 12), isTrue);
      expect(policy.shouldFallback(200, 'Real', null, 2048), isFalse);

      expect(
        policy.shouldFallback(200, 'Docs', null, 50000,
            url: 'https://docs.google.com/document/d/abc'),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'YouTube', null, 50000,
            url: 'https://m.youtube.com/watch?v=abc'),
        isTrue,
      );
      expect(
        policy.shouldFallback(200, 'Example', null, 50000,
            url: 'https://example.com/text'),
        isFalse,
      );

      final assessment = policy.assessFallback(
        statusCode: 200,
        title: 'Checking your browser before accessing',
        jsError: null,
        htmlLength: 1000,
      );
      expect(assessment.shouldFallback, isTrue);
      expect(assessment.trigger, FallbackTrigger.challengeTitle);
    });

    test('decide maps automatic signals to platformWebView fallback decision', () {
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());
      final decision = policy.decide(
        'https://example.com/page',
        statusCode: 403,
      );
      expect(decision.mode, EngineMode.platformWebView);
      expect(decision.fallback, isTrue);
      expect(decision.kind, PlatformWebViewKind.linuxWebKitGTK);
      expect(decision.trigger, FallbackTrigger.cloudflareChallenge);
      expect(decision.host, 'example.com');
      expect(decision.isExplicitRule, isFalse);

      final forced = policy.decide(
        'https://example.com/page',
        forceFailure: true,
      );
      expect(forced.mode, EngineMode.platformWebView);
      expect(forced.fallback, isTrue);
      expect(forced.trigger, FallbackTrigger.engineFailure);

      final spa = policy.decide('https://www.youtube.com/watch?v=1');
      expect(spa.mode, EngineMode.platformWebView);
      expect(spa.fallback, isTrue);
      expect(spa.trigger, FallbackTrigger.knownSpaHost);

      final noSpaPolicy = EngineModePolicy(
        capabilities: _linuxCapsAvailable(),
        spaHostsTriggerFallback: false,
      );
      expect(
        noSpaPolicy.decide('https://www.youtube.com/watch?v=1').mode,
        EngineMode.rustEngine,
      );
    });

    test('failure counter triggers cooldown and expires cleanly', () {
      var now = DateTime.utc(2026, 1, 1, 12);
      final policy = EngineModePolicy(
        clock: () => now,
        failureThreshold: 2,
        cooldownDuration: const Duration(minutes: 10),
        capabilities: _linuxCapsAvailable(),
      );

      final first = policy.recordFailure(
          'https://example.com/page', reason: 'layout failed');
      expect(first.count, 1);
      expect(policy.failureCountFor('example.com'), 1);
      expect(policy.isInCooldown('example.com'), isFalse);
      expect(policy.cooldownUntilFor('example.com'), isNull);
      expect(policy.decide('https://example.com/page').mode,
          EngineMode.rustEngine);

      final second = policy.recordFailure('example.com', reason: 'again');
      expect(second.count, 2);
      expect(policy.isInCooldown('example.com'), isTrue);
      expect(
        policy.cooldownUntilFor('example.com'),
        now.add(const Duration(minutes: 10)),
      );

      var decision = policy.decide('https://example.com/page');
      expect(decision.mode, EngineMode.platformWebView);
      expect(decision.fallback, isTrue);
      expect(decision.trigger, FallbackTrigger.repeatedFailures);
      expect(decision.reason, contains('2 times'));

      final preview = policy.previewAutomaticFor('https://example.com/page');
      expect(preview.shouldFallback, isTrue);
      expect(preview.trigger, FallbackTrigger.repeatedFailures);

      now = now.add(const Duration(minutes: 9));
      expect(policy.isInCooldown('example.com'), isTrue);
      expect(policy.decide('https://example.com/page').mode,
          EngineMode.platformWebView);

      now = now.add(const Duration(minutes: 2));
      expect(policy.isInCooldown('example.com'), isFalse);
      expect(policy.failureCountFor('example.com'), 0);
      decision = policy.decide('https://example.com/page');
      expect(decision.mode, EngineMode.rustEngine);
      expect(decision.fallback, isFalse);
    });

    test('recordSuccess and explicit rules override cooldown', () {
      final now = DateTime.utc(2026, 1, 1, 12);
      final policy = EngineModePolicy(
        clock: () => now,
        failureThreshold: 1,
        capabilities: _linuxCapsAvailable(),
      );
      policy.recordFailure('example.com');
      expect(policy.isInCooldown('example.com'), isTrue);
      policy.recordSuccess('https://example.com/ok');
      expect(policy.isInCooldown('example.com'), isFalse);
      expect(policy.failureCountFor('example.com'), 0);

      policy.recordFailure('example.com');
      policy.setSiteRule('example.com', EngineMode.rustEngine);
      final decision = policy.decide('https://example.com');
      expect(decision.mode, EngineMode.rustEngine);
      expect(decision.fallback, isFalse);
      expect(decision.isExplicitRule, isTrue);
    });
  });

  group('Policy JSON persistence and decisions', () {
    test('policy serializes/deserializes rules, toggle and failures', () {
      var now = DateTime.utc(2026, 1, 1, 12);
      final policy = EngineModePolicy(
        clock: () => now,
        failureThreshold: 3,
        cooldownDuration: const Duration(minutes: 5),
        capabilities: _linuxCapsAvailable(),
      );
      policy.setSiteRule(
        '*.example.com',
        EngineMode.platformWebView,
        reason: 'Complex SPA',
        webViewKind: PlatformWebViewKind.linuxCEF,
      );
      policy.setSiteRule('docs.google.com', EngineMode.systemBrowser);
      policy.automaticFallbackEnabled = false;
      policy.recordFailure('fail.example', reason: 'layout crash');

      final json = policy.toJson();
      expect(json['version'], 1);
      expect(json['automaticFallbackEnabled'], isFalse);
      expect(json['failureThreshold'], 3);
      expect(json['cooldownSeconds'], 300);
      expect((json['rules'] as List), hasLength(2));
      final encoded = policy.toJsonString(pretty: true);
      expect(encoded, contains('*.example.com'));

      final restored = EngineModePolicy.fromJsonString(
        encoded,
        clock: () => now,
        capabilities: _linuxCapsAvailable(),
      );
      expect(restored.automaticFallbackEnabled, isFalse);
      expect(restored.failureThreshold, 3);
      expect(restored.cooldownDuration, const Duration(minutes: 5));
      expect(restored.rules, hasLength(2));
      final rule = restored.ruleForPattern('*.example.com')!;
      expect(rule.mode, EngineMode.platformWebView);
      expect(rule.reason, 'Complex SPA');
      expect(rule.webViewKind, PlatformWebViewKind.linuxCEF);
      expect(rule.createdAt, DateTime.utc(2026, 1, 1, 12));
      expect(restored.failureCountFor('fail.example'), 1);
      expect(restored.rules.map((r) => r.pattern).toSet(),
          {'*.example.com', 'docs.google.com'});

      restored.automaticFallbackEnabled = true;
      expect(restored.decide('https://app.example.com').mode,
          EngineMode.platformWebView);
      expect(restored.decide('https://app.example.com').kind,
          PlatformWebViewKind.linuxCEF);
      expect(restored.decide('https://docs.google.com').mode,
          EngineMode.systemBrowser);
    });

    test('EngineModeDecision JSON round-trips', () {
      const decision = EngineModeDecision(
        mode: EngineMode.platformWebView,
        kind: PlatformWebViewKind.androidGeckoView,
        reason: 'Just a moment...',
        fallback: true,
        host: 'example.com',
        trigger: FallbackTrigger.challengeTitle,
      );
      final restored = EngineModeDecision.fromJson(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(decision.toJson()))),
      );
      expect(restored.mode, EngineMode.platformWebView);
      expect(restored.kind, PlatformWebViewKind.androidGeckoView);
      expect(restored.reason, 'Just a moment...');
      expect(restored.fallback, isTrue);
      expect(restored.host, 'example.com');
      expect(restored.trigger, FallbackTrigger.challengeTitle);

      expect(EngineMode.parse('rust_engine'), EngineMode.rustEngine);
      expect(EngineMode.parse('platformWebView'), EngineMode.platformWebView);
      expect(() => EngineMode.parse('bogus'), throwsFormatException);
      expect(PlatformWebViewKind.tryParse('linux_webkitgtk'),
          PlatformWebViewKind.linuxWebKitGTK);
      expect(() => SiteEngineRule.fromJson({'pattern': 'a.com', 'mode': 'x'}),
          throwsFormatException);
    });
  });

  group('PlatformWebViewCapabilities', () {
    test('maps platforms to supported and recommended kinds', () {
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.android,
          environment: const {},
        ),
        [
          PlatformWebViewKind.androidWebView,
          PlatformWebViewKind.androidGeckoView,
        ],
      );
      expect(
        PlatformWebViewCapabilities.recommendedKindFor(
          HostPlatform.android,
          environment: const {},
        ),
        PlatformWebViewKind.androidWebView,
      );
      expect(
        PlatformWebViewCapabilities.recommendedKindFor(
          HostPlatform.android,
          environment: const {'RUST_BROWSER_ANDROID_WEBVIEW': 'geckoview'},
        ),
        PlatformWebViewKind.androidGeckoView,
      );
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.windows,
          environment: const {},
        ),
        [PlatformWebViewKind.windowsWebView2],
      );
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.linux,
          environment: const {},
        ),
        [
          PlatformWebViewKind.linuxWebKitGTK,
          PlatformWebViewKind.linuxCEF,
        ],
      );
      expect(
        PlatformWebViewCapabilities.recommendedKindFor(
          HostPlatform.linux,
          environment: const {},
        ),
        PlatformWebViewKind.linuxWebKitGTK,
      );
      expect(
        PlatformWebViewCapabilities.recommendedKindFor(
          HostPlatform.linux,
          environment: const {'RUST_BROWSER_LINUX_WEBVIEW': 'cef'},
        ),
        PlatformWebViewKind.linuxCEF,
      );
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.macOS,
          environment: const {},
        ),
        [PlatformWebViewKind.macosWKWebView],
      );
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.iOS,
          environment: const {},
        ),
        isEmpty,
      );
      expect(
        PlatformWebViewCapabilities.recommendedKindFor(HostPlatform.other),
        isNull,
      );
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.linux,
          environment: const {'RUST_BROWSER_WEBVIEW_DISABLED_KINDS': 'linux_cef'},
        ),
        [PlatformWebViewKind.linuxWebKitGTK],
      );
      expect(
        PlatformWebViewCapabilities.supportedKindsFor(
          HostPlatform.linux,
          environment: const {'RUST_BROWSER_DISABLE_WEBVIEW': '1'},
        ),
        isEmpty,
      );
    });

    test('availability is false by default and honors hints and probes',
        () async {
      final linux = PlatformWebViewCapabilities.forPlatform(
        HostPlatform.linux,
        environment: const {},
      );
      expect(linux.supportedKinds, hasLength(2));
      expect(linux.availableKinds, isEmpty);
      expect(linux.hasNativeWebView, isFalse);
      expect(linux.preferredKind, isNull);
      expect(linux.recommendedKind(), PlatformWebViewKind.linuxWebKitGTK);
      expect(linux.availableKind(requested: PlatformWebViewKind.linuxCEF),
          isNull);
      expect(linux.reason, contains('No native WebView plugin'));

      final hinted = PlatformWebViewCapabilities.forPlatform(
        HostPlatform.linux,
        environment: const {'RUST_BROWSER_WEBVIEW_RUNTIME': '1'},
      );
      expect(hinted.hasNativeWebView, isTrue);
      expect(hinted.availableKinds, [
        PlatformWebViewKind.linuxWebKitGTK,
        PlatformWebViewKind.linuxCEF,
      ]);
      expect(hinted.preferredKind, PlatformWebViewKind.linuxWebKitGTK);

      final probed = await PlatformWebViewCapabilities.detect(
        platform: HostPlatform.linux,
        environment: const {},
        probe: (kind) async => kind == PlatformWebViewKind.linuxCEF,
      );
      expect(probed.availableKinds, [PlatformWebViewKind.linuxCEF]);
      expect(probed.preferredKind, PlatformWebViewKind.linuxCEF);
      expect(probed.availableKind(requested: PlatformWebViewKind.linuxWebKitGTK),
          PlatformWebViewKind.linuxCEF);
      expect(probed.availableKind(requested: PlatformWebViewKind.linuxCEF),
          PlatformWebViewKind.linuxCEF);

      final throwingProbe = await PlatformWebViewCapabilities.detect(
        platform: HostPlatform.linux,
        environment: const {},
        probe: (_) => throw StateError('probe failed'),
      );
      expect(throwingProbe.availableKinds, isEmpty);
      expect(throwingProbe.hasNativeWebView, isFalse);

      expect(HostPlatform.current(isWindows: true), HostPlatform.windows);
      expect(HostPlatform.current(isAndroid: true), HostPlatform.android);
      expect(
        HostPlatform.current(
          isAndroid: false,
          isWindows: false,
          isLinux: false,
          isMacOS: false,
          isIOS: false,
        ),
        HostPlatform.other,
      );
    });
  });

  group('MethodChannelWebViewHost', () {
    const channel = MethodChannel(kWebViewChannelName);
    final calls = <MethodCall>[];

    void setHandler(Future<dynamic> Function(MethodCall call)? handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, handler);
    }

    setUp(() {
      calls.clear();
      setHandler((call) async {
        calls.add(call);
        switch (call.method) {
          case 'create':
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
    });

    tearDown(() {
      setHandler(null);
    });

    test('sends documented method payloads and receives native events',
        () async {
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'tab-1',
        initialHeaders: const {'X-Initial': 'yes'},
        initialCookies: const [
          WebViewCookie(
            name: 'sid',
            value: 'abc',
            domain: 'example.com',
            httpOnly: true,
            secure: true,
            expiresAt: null,
          ),
        ],
      );
      final events = <String>[];
      final errors = <WebViewError>[];
      final messages = <WebViewMessage>[];
      host.onPageStarted = (url) => events.add('start:$url');
      host.onPageFinished = (url) => events.add('finish:$url');
      host.onTitleChanged = (title) => events.add('title:$title');
      host.onUrlChanged = (url) => events.add('url:$url');
      host.onError = errors.add;
      host.onMessage = messages.add;

      expect(await host.initialize(), isTrue);
      expect(host.isAvailable, isTrue);

      final create = calls.singleWhere((c) => c.method == 'create');
      final createArgs = Map<String, dynamic>.from(create.arguments as Map);
      expect(createArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(createArgs['kind'], 'linux_webkitgtk');
      expect(createArgs['viewId'], 'tab-1');
      expect(createArgs['javascriptEnabled'], isTrue);
      expect(createArgs['headers'], {'X-Initial': 'yes'});
      final createCookies = createArgs['cookies'] as List;
      expect(createCookies.single['name'], 'sid');
      expect(createCookies.single['domain'], 'example.com');
      expect(createCookies.single['httpOnly'], true);
      expect(createCookies.single['path'], '/');

      await host.loadUrl(
        'https://example.com/page',
        headers: const {'X-Request': '2'},
        cookies: const [
          WebViewCookie(name: 'theme', value: 'dark', domain: 'example.com'),
        ],
      );
      final load = calls.singleWhere((c) => c.method == 'loadUrl');
      final loadArgs = Map<String, dynamic>.from(load.arguments as Map);
      expect(loadArgs['protocolVersion'], kWebViewProtocolVersion);
      expect(loadArgs['kind'], 'linux_webkitgtk');
      expect(loadArgs['viewId'], 'tab-1');
      expect(loadArgs['url'], 'https://example.com/page');
      expect(loadArgs['headers'], {'X-Initial': 'yes', 'X-Request': '2'});
      final loadCookies = loadArgs['cookies'] as List;
      expect(loadCookies, hasLength(2));
      expect(loadCookies[1]['name'], 'theme');

      await host.setHeaders(const {'User-Agent': 'RustBrowser/1.0'});
      final setHeaders = calls.singleWhere((c) => c.method == 'setHeaders');
      expect(
        Map<String, dynamic>.from(setHeaders.arguments as Map)['headers'],
        {'User-Agent': 'RustBrowser/1.0'},
      );

      await host.injectCookies(const [
        WebViewCookie(name: 'lang', value: 'en', domain: 'example.com'),
      ]);
      final inject = calls.singleWhere((c) => c.method == 'injectCookies');
      expect(
        (Map<String, dynamic>.from(inject.arguments as Map)['cookies'] as List)
            .single['name'],
        'lang',
      );

      expect(await host.evaluateJavascript('21 * 2'), '42');
      final eval = calls.singleWhere((c) => c.method == 'evaluateJavascript');
      expect(
        Map<String, dynamic>.from(eval.arguments as Map)['script'],
        '21 * 2',
      );

      expect(await host.goBack(), isTrue);
      expect(await host.goForward(), isFalse);
      await host.reload();
      expect(calls.map((c) => c.method), containsAll([
        'goBack',
        'goForward',
        'reload',
      ]));

      await host.postMessage('rustBrowser', {'type': 'ping', 'n': 7});
      final post = calls.singleWhere((c) => c.method == 'postMessage');
      final postArgs = Map<String, dynamic>.from(post.arguments as Map);
      expect(postArgs['channel'], 'rustBrowser');
      expect(postArgs['payload'], isA<String>());
      expect(jsonDecode(postArgs['payload'] as String),
          {'type': 'ping', 'n': 7});

      // Native -> Dart events on the channel.
      Future<void> platformEvent(String method, Map<String, Object?> args) async {
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
          kWebViewChannelName,
          channel.codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
      }

      await platformEvent('onPageStarted', {
        'viewId': 'tab-1',
        'url': 'https://example.com/page',
      });
      await platformEvent('onPageFinished', {
        'viewId': 'tab-1',
        'url': 'https://example.com/page',
      });
      await platformEvent('onTitleChanged', {
        'viewId': 'tab-1',
        'title': 'Example',
      });
      await platformEvent('onUrlChanged', {
        'viewId': 'tab-1',
        'url': 'https://example.com/next',
      });
      await platformEvent('onError', {
        'viewId': 'tab-1',
        'code': -6,
        'description': 'net::ERR_CONNECTION_REFUSED',
        'url': 'https://example.com/fail',
      });
      await platformEvent('onMessage', {
        'viewId': 'tab-1',
        'channel': 'rustBrowser',
        'payload': jsonEncode({'pong': true}),
        'origin': 'https://example.com',
      });
      // Events for another view are ignored.
      await platformEvent('onTitleChanged', {
        'viewId': 'other-tab',
        'title': 'Ignored',
      });

      expect(events, [
        'start:https://example.com/page',
        'finish:https://example.com/page',
        'title:Example',
        'url:https://example.com/next',
      ]);
      expect(errors, hasLength(1));
      expect(errors.single.code, -6);
      expect(errors.single.description, contains('CONNECTION_REFUSED'));
      expect(messages, hasLength(1));
      expect(messages.single.channel, 'rustBrowser');
      expect(messages.single.payload, {'pong': true});
      expect(messages.single.origin, 'https://example.com');

      await host.dispose();
      expect(calls.map((c) => c.method), contains('dispose'));
      await expectLater(
        host.loadUrl('https://example.com/after-dispose'),
        throwsA(isA<StateError>()),
      );
    });

    test('MissingPluginException maps to unsupported and clean fallback',
        () async {
      setHandler(null);
      final host = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxCEF,
        viewId: 'missing-plugin',
      );
      expect(await host.initialize(), isFalse);
      expect(host.isAvailable, isFalse);
      expect(host.unsupportedReason, contains(kWebViewChannelName));
      expect(host.unsupportedReason, contains('MissingPluginException'));
      await expectLater(
        host.loadUrl('https://example.com'),
        throwsA(isA<WebViewUnsupportedException>()),
      );

      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.linux,
        environment: const {},
      );
      expect(caps.supportedKinds, hasLength(2));
      expect(caps.availableKinds, isEmpty);
      expect(caps.hasNativeWebView, isFalse);

      // A PlatformException with UNSUPPORTED also maps to unsupported.
      setHandler((call) async {
        throw PlatformException(code: 'UNSUPPORTED', message: 'no gtk');
      });
      final unsupportedHost = MethodChannelWebViewHost(
        kind: PlatformWebViewKind.linuxWebKitGTK,
        viewId: 'platform-error',
      );
      expect(await unsupportedHost.initialize(), isFalse);
      expect(unsupportedHost.isAvailable, isFalse);
      expect(unsupportedHost.unsupportedReason, contains('no gtk'));
    });

    test('detectCapabilities uses isAvailable probe payloads', () async {
      final probeCalls = <MethodCall>[];
      setHandler((call) async {
        probeCalls.add(call);
        if (call.method == 'isAvailable') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          return args['kind'] == 'linux_cef';
        }
        return null;
      });
      final caps = await MethodChannelWebViewHost.detectCapabilities(
        platform: HostPlatform.linux,
        environment: const {},
        channel: channel,
      );
      expect(caps.availableKinds, [PlatformWebViewKind.linuxCEF]);
      expect(caps.preferredKind, PlatformWebViewKind.linuxCEF);
      expect(probeCalls, hasLength(2));
      expect(
        probeCalls.map((c) => c.method).toSet(),
        {'isAvailable'},
      );
      expect(
        probeCalls
            .map((c) => (c.arguments as Map)['protocolVersion'])
            .toSet(),
        {kWebViewProtocolVersion},
      );
    });
  });

  group('SystemBrowserFallback', () {
    test('validates http/https URLs only', () {
      expect(SystemBrowserFallback.validateUrl('https://example.com'),
          isNull);
      expect(SystemBrowserFallback.validateUrl('http://example.com/a?b=1'),
          isNull);
      expect(SystemBrowserFallback.validateUrl(''), isNotNull);
      expect(SystemBrowserFallback.validateUrl('   '), isNotNull);
      expect(SystemBrowserFallback.validateUrl('example.com'), isNotNull);
      expect(SystemBrowserFallback.validateUrl('javascript:alert(1)'),
          isNotNull);
      expect(SystemBrowserFallback.validateUrl('file:///etc/passwd'),
          isNotNull);
      expect(SystemBrowserFallback.validateUrl('data:text/html,hi'),
          isNotNull);
      expect(SystemBrowserFallback.validateUrl('ftp://example.com/file'),
          isNotNull);
      expect(SystemBrowserFallback.validateUrl('https://'), isNotNull);
      expect(
        SystemBrowserFallback.validateUrl('https://example.com/\n--flag'),
        isNotNull,
      );
      expect(SystemBrowserFallback.validateUrl('https://example.com/a b'),
          isNotNull);
      expect(SystemBrowserFallback.isValidUrl('https://example.com'), isTrue);
    });

    test('selects platform-specific launch commands', () {
      final linux = SystemBrowserFallback.commandsFor(
          HostPlatform.linux, 'https://example.com');
      expect(linux.map((c) => c.display), [
        'xdg-open https://example.com',
        'gio open https://example.com',
        'sensible-browser https://example.com',
      ]);
      final windows = SystemBrowserFallback.commandsFor(
          HostPlatform.windows, 'https://example.com');
      expect(windows.single.executable, 'cmd');
      expect(windows.single.arguments,
          ['/c', 'start', '', 'https://example.com']);
      final mac = SystemBrowserFallback.commandsFor(
          HostPlatform.macOS, 'https://example.com');
      expect(mac.single.executable, 'open');
      expect(mac.single.arguments, ['https://example.com']);
      expect(
        SystemBrowserFallback.commandsFor(
            HostPlatform.android, 'https://example.com'),
        isEmpty,
      );
      expect(
        SystemBrowserFallback.commandsFor(
            HostPlatform.iOS, 'https://example.com'),
        isEmpty,
      );
    });

    test('falls through Linux launchers on error and captures attempts',
        () async {
      final calls = <String>[];
      final runner = (String executable, List<String> args) async {
        calls.add('$executable ${args.join(' ')}');
        if (executable == 'xdg-open') {
          return _exit(1, '', 'xdg-open: no method available');
        }
        if (executable == 'gio') {
          return _exit(0);
        }
        return _exit(1);
      };
      final browser = SystemBrowserFallback(
        platform: HostPlatform.linux,
        processRunner: runner,
      );
      final result =
          await browser.openUrl(' https://example.com/page?q=1 ');
      expect(result.launched, isTrue);
      expect(result.supportedPlatform, isTrue);
      expect(result.error, isNull);
      expect(result.url, 'https://example.com/page?q=1');
      expect(result.command?.executable, 'gio');
      expect(result.command?.arguments, ['open', 'https://example.com/page?q=1']);
      expect(result.attempts, hasLength(2));
      expect(result.attempts.first.exitCode, 1);
      expect(result.attempts.first.error, contains('exited with code 1'));
      expect(calls, [
        'xdg-open https://example.com/page?q=1',
        'gio open https://example.com/page?q=1',
      ]);
    });

    test('handles ProcessException, timeout and all-launchers-failing', () async {
      final calls = <String>[];
      final runner = (String executable, List<String> args) {
        calls.add(executable);
        if (executable == 'xdg-open') {
          throw ProcessException('xdg-open', args, 'not found', 2);
        }
        if (executable == 'gio') {
          return Completer<ProcessResult>().future;
        }
        return Future.value(_exit(0));
      };
      final browser = SystemBrowserFallback(
        platform: HostPlatform.linux,
        processRunner: runner,
        timeout: const Duration(milliseconds: 30),
      );
      final result = await browser.openUrl('https://example.com');
      expect(result.launched, isTrue);
      expect(result.command?.executable, 'sensible-browser');
      expect(result.attempts, hasLength(3));
      expect(result.attempts[0].error, contains('failed to start'));
      expect(result.attempts[1].error, contains('timed out'));
      expect(calls, ['xdg-open', 'gio', 'sensible-browser']);

      final failing = SystemBrowserFallback(
        platform: HostPlatform.linux,
        processRunner: (exe, args) async => _exit(3, '', 'nope'),
      );
      final failed = await failing.openUrl('https://example.com');
      expect(failed.launched, isFalse);
      expect(failed.supportedPlatform, isTrue);
      expect(failed.attempts, hasLength(3));
      expect(failed.error, contains('All system browser launchers failed'));
    });

    test('rejects invalid URLs and unsupported platforms without running',
        () async {
      var called = false;
      Future<ProcessResult> runner(String exe, List<String> args) async {
        called = true;
        return _exit(0);
      }

      final linux = SystemBrowserFallback(
        platform: HostPlatform.linux,
        processRunner: runner,
      );
      final invalid = await linux.openUrl('javascript:alert(1)');
      expect(invalid.launched, isFalse);
      expect(invalid.error, contains('Invalid URL'));
      expect(invalid.attempts, isEmpty);
      expect(called, isFalse);

      final android = SystemBrowserFallback(
        platform: HostPlatform.android,
        processRunner: runner,
      );
      final unsupported = await android.openUrl('https://example.com');
      expect(unsupported.launched, isFalse);
      expect(unsupported.supportedPlatform, isFalse);
      expect(unsupported.error, contains('not supported'));
      expect(called, isFalse);
    });
  });

  group('HybridEngineHost', () {
    test('default rustEngine decision does not touch webview or browser',
        () async {
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());
      var factoryCalled = false;
      var browserCalled = false;
      final hybrid = HybridEngineHost(
        policy: policy,
        capabilities: _linuxCapsAvailable(),
        webViewHostFactory: (kind) {
          factoryCalled = true;
          return _FakeWebViewHost(kind: kind);
        },
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async {
            browserCalled = true;
            return _exit(0);
          },
        ),
      );
      final session = await hybrid.openUrl('https://example.com');
      expect(session.activeMode, EngineMode.rustEngine);
      expect(session.requestedMode, EngineMode.rustEngine);
      expect(session.isRustEngine, isTrue);
      expect(session.success, isTrue);
      expect(session.kind, isNull);
      expect(factoryCalled, isFalse);
      expect(browserCalled, isFalse);
      expect(hybrid.currentUrl, 'https://example.com');
      expect(hybrid.activeMode, EngineMode.rustEngine);
      expect(hybrid.logs.single, contains('rustEngine'));
      await hybrid.dispose();
    });

    test('auto fallback selects available platform WebView and wires bridge',
        () async {
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());
      final hosts = <_FakeWebViewHost>[];
      final browserCalls = <String>[];
      final logs = <String>[];
      final hybrid = HybridEngineHost(
        policy: policy,
        capabilities: _linuxCapsAvailable(),
        webViewHostFactory: (kind) {
          final host = _FakeWebViewHost(kind: kind);
          hosts.add(host);
          return host;
        },
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async {
            browserCalls.add('$exe ${args.join(' ')}');
            return _exit(0);
          },
        ),
        onLog: logs.add,
      );
      final finished = <String>[];
      final messages = <WebViewMessage>[];
      hybrid.onPageFinished = finished.add;
      hybrid.onMessage = messages.add;

      final session = await hybrid.openUrl(
        'https://www.youtube.com/watch?v=1',
        headers: const {'X-Test': '1'},
      );
      expect(session.requestedMode, EngineMode.platformWebView);
      expect(session.activeMode, EngineMode.platformWebView);
      expect(session.kind, PlatformWebViewKind.linuxWebKitGTK);
      expect(session.decision.fallback, isTrue);
      expect(session.decision.trigger, FallbackTrigger.knownSpaHost);
      expect(session.success, isTrue);
      expect(session.error, isNull);
      expect(hosts, hasLength(1));
      expect(hosts.single.initialized, isTrue);
      expect(hosts.single.loadedUrls, ['https://www.youtube.com/watch?v=1']);
      expect(hosts.single.lastHeaders, {'X-Test': '1'});
      expect(browserCalls, isEmpty);
      expect(hybrid.hasActiveNativeWebView, isTrue);
      expect(hybrid.currentUrl, 'https://www.youtube.com/watch?v=1');
      expect(hybrid.activeKind, PlatformWebViewKind.linuxWebKitGTK);
      expect(logs.any((l) => l.contains('platformWebView/linux_webkitgtk')),
          isTrue);

      // Callback forwarding and bridge operations.
      hosts.single.emitPageFinished('https://www.youtube.com/watch?v=1');
      expect(finished, ['https://www.youtube.com/watch?v=1']);
      hosts.single.emitMessage('rustBrowser', {'type': 'pong'});
      expect(messages.single.payload, {'type': 'pong'});
      expect(await hybrid.evaluateJavascript('1+1'), 'result:1+1');
      await hybrid.postMessage('rustBrowser', {'x': 1});
      expect(hosts.single.posted.single, 'rustBrowser:{"x":1}');
      await hybrid.injectCookies(const [
        WebViewCookie(name: 'a', value: 'b', domain: 'youtube.com'),
      ]);
      expect(hosts.single.injected.single.name, 'a');
      await hybrid.setHeaders(const {'X-New': 'yes'});
      expect(hosts.single.setHeaderCalls, {'X-New': 'yes'});
      expect(await hybrid.goBack(), isTrue);
      expect(await hybrid.goForward(), isFalse);
      await hybrid.reload();
      expect(hosts.single.backCalls, 1);
      expect(hosts.single.forwardCalls, 1);
      expect(hosts.single.reloadCalls, 1);

      // Same URL reuses the existing host.
      await hybrid.openUrl('https://www.youtube.com/watch?v=1');
      expect(hosts, hasLength(1));
      expect(hosts.single.loadedUrls, hasLength(2));

      // Explicit systemBrowser rule uses the OS browser.
      policy.switchMode('https://example.org', EngineMode.systemBrowser);
      final systemSession = await hybrid.openUrl('https://example.org');
      expect(systemSession.activeMode, EngineMode.systemBrowser);
      expect(systemSession.requestedMode, EngineMode.systemBrowser);
      expect(systemSession.kind, isNull);
      expect(systemSession.success, isTrue);
      expect(systemSession.systemBrowserResult?.command?.executable, 'xdg-open');
      expect(browserCalls, ['xdg-open https://example.org']);
      expect(hybrid.hasActiveNativeWebView, isFalse);

      await hybrid.dispose();
      expect(hosts.single.disposed, isTrue);
      expect(hybrid.activeSession, isNull);
    });

    test('falls back to system browser when no native WebView is available',
        () async {
      final caps = PlatformWebViewCapabilities.forPlatform(
        HostPlatform.linux,
        environment: const {},
      );
      final policy = EngineModePolicy(capabilities: caps);
      var factoryCalled = false;
      final browserCalls = <String>[];
      final fallbackEvents = <String>[];
      final hybrid = HybridEngineHost(
        policy: policy,
        capabilities: caps,
        webViewHostFactory: (kind) {
          factoryCalled = true;
          return _FakeWebViewHost(kind: kind);
        },
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async {
            browserCalls.add('$exe ${args.join(' ')}');
            return _exit(0);
          },
        ),
      );
      hybrid.onFallbackDecision = (requested, effective) {
        fallbackEvents.add('${requested.mode.id}->${effective.mode.id}');
      };

      final planned = hybrid.plan('https://docs.google.com/document/1');
      expect(planned.mode, EngineMode.systemBrowser);
      expect(planned.fallback, isTrue);
      expect(planned.kind, isNull);
      expect(planned.reason, contains('unavailable'));

      final session = await hybrid.openUrl('https://docs.google.com/document/1');
      expect(session.requestedMode, EngineMode.platformWebView);
      expect(session.activeMode, EngineMode.systemBrowser);
      expect(session.kind, isNull);
      expect(session.decision.fallback, isTrue);
      expect(session.decision.reason, contains('unavailable'));
      expect(session.systemBrowserResult?.launched, isTrue);
      expect(session.success, isTrue);
      expect(factoryCalled, isFalse);
      expect(browserCalls, ['xdg-open https://docs.google.com/document/1']);
      expect(fallbackEvents, ['platform_webview->system_browser']);
      expect(hybrid.logs.any((l) => l.contains('downgraded')), isTrue);

      await hybrid.dispose();
      await expectLater(hybrid.openUrl('https://example.com'),
          throwsA(isA<StateError>()));
    });

    test('falls back when host initialize or load reports unsupported',
        () async {
      final hosts = <_FakeWebViewHost>[];
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());

      final initHybrid = HybridEngineHost(
        policy: policy,
        capabilities: _linuxCapsAvailable(),
        webViewHostFactory: (kind) {
          final host = _FakeWebViewHost(kind: kind, available: false);
          hosts.add(host);
          return host;
        },
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async => _exit(0),
        ),
      );
      final initSession = await initHybrid.openUrl('https://docs.google.com');
      expect(initSession.activeMode, EngineMode.systemBrowser);
      expect(initSession.success, isTrue);
      expect(hosts.single.initialized, isTrue);
      expect(hosts.single.disposed, isTrue);
      expect(initHybrid.logs.any((l) => l.contains('initialize')), isTrue);
      await initHybrid.dispose();

      final loadHybrid = HybridEngineHost(
        policy: policy,
        capabilities: _linuxCapsAvailable(),
        webViewHostFactory: (kind) => _FakeWebViewHost(
          kind: kind,
          throwUnsupportedOnLoad: true,
        ),
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async => _exit(0),
        ),
      );
      final loadSession = await loadHybrid.openUrl('https://docs.google.com');
      expect(loadSession.requestedMode, EngineMode.platformWebView);
      expect(loadSession.activeMode, EngineMode.systemBrowser);
      expect(loadSession.decision.reason, contains('unsupported'));
      expect(loadSession.success, isTrue);
      expect(loadHybrid.logs.any((l) => l.contains('unsupported')), isTrue);
      await loadHybrid.dispose();
    });

    test('reports system browser failure when all launchers fail', () async {
      final caps = PlatformWebViewCapabilities.forPlatform(
        HostPlatform.linux,
        environment: const {},
      );
      final policy = EngineModePolicy(capabilities: caps);
      final hybrid = HybridEngineHost(
        policy: policy,
        capabilities: caps,
        webViewHostFactory: (kind) => _FakeWebViewHost(kind: kind),
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async => _exit(1, '', 'failed'),
        ),
      );
      final session = await hybrid.openUrl('https://example.com',
          statusCode: 403);
      expect(session.activeMode, EngineMode.systemBrowser);
      expect(session.systemBrowserResult?.launched, isFalse);
      expect(session.success, isFalse);
      expect(session.error, contains('All system browser launchers failed'));
      await hybrid.dispose();
    });

    test('createWithRuntimeCapabilities detects missing plugin safely',
        () async {
      const channel = MethodChannel(kWebViewChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final policy = EngineModePolicy();
      final browserCalls = <String>[];
      final hybrid = await HybridEngineHost.createWithRuntimeCapabilities(
        policy: policy,
        environment: const {},
        systemBrowser: SystemBrowserFallback(
          platform: HostPlatform.linux,
          processRunner: (exe, args) async {
            browserCalls.add('$exe ${args.join(' ')}');
            return _exit(0);
          },
        ),
      );
      expect(hybrid.capabilities.hasNativeWebView, isFalse);
      expect(policy.capabilities?.hasNativeWebView, isFalse);
      final session = await hybrid.openUrl('https://www.youtube.com');
      expect(session.activeMode, EngineMode.systemBrowser);
      expect(browserCalls, ['xdg-open https://www.youtube.com']);
      await hybrid.dispose();
    });
  });

  group('EngineModeSheet', () {
    testWidgets('lets user pick a per-site mode and apply callback',
        (tester) async {
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());
      final applied = <EngineModeDecision>[];

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () {
                  showEngineModeSheet(
                    context,
                    currentUrl: 'https://example.com/page',
                    policy: policy,
                    capabilities: _linuxCapsAvailable(),
                    onApply: (decision) async {
                      applied.add(decision);
                    },
                  );
                },
                child: const Text('open sheet'),
              ),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('open sheet'));
      await tester.pumpAndSettle();

      expect(find.byType(EngineModeSheet), findsOneWidget);
      expect(find.byKey(const Key('engine_mode_host')), findsOneWidget);
      expect(find.text('example.com'), findsOneWidget);
      expect(find.byKey(const Key('engine_mode_option_platformWebView')),
          findsOneWidget);
      expect(find.byKey(const Key('engine_mode_auto_fallback_switch')),
          findsOneWidget);
      expect(find.text('Use automatic fallback'), findsOneWidget);
      expect(find.byKey(const Key('engine_mode_preview')), findsOneWidget);

      await tester.tap(find.byKey(const Key('engine_mode_option_platformWebView')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('engine_mode_apply')));
      await tester.tap(find.byKey(const Key('engine_mode_apply')));
      await tester.pumpAndSettle();

      expect(applied, hasLength(1));
      expect(applied.single.mode, EngineMode.platformWebView);
      expect(applied.single.kind, PlatformWebViewKind.linuxWebKitGTK);
      expect(applied.single.fallback, isFalse);
      expect(applied.single.rulePattern, 'example.com');
      expect(policy.ruleForUrl('https://example.com/page')?.mode,
          EngineMode.platformWebView);
      expect(find.byType(EngineModeSheet), findsNothing);
    });

    testWidgets('can toggle automatic fallback, choose system browser, and clear',
        (tester) async {
      final policy = EngineModePolicy(capabilities: _linuxCapsAvailable());
      final applied = <EngineModeDecision>[];

      Future<void> openSheet(WidgetTester tester) async {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showEngineModeSheet(
                      context,
                      currentUrl: 'https://docs.google.com/document/1',
                      policy: policy,
                      capabilities: _linuxCapsAvailable(),
                      onApply: (decision) async {
                        applied.add(decision);
                      },
                    );
                  },
                  child: const Text('open sheet'),
                ),
              ),
            ),
          ),
        ));
        await tester.tap(find.text('open sheet'));
        await tester.pumpAndSettle();
      }

      await openSheet(tester);
      // docs.google.com is a known SPA -> preview shows auto fallback.
      expect(find.textContaining('Would auto-switch now'), findsOneWidget);
      expect(find.text('Auto fallback'), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(const Key('engine_mode_auto_fallback_switch')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('engine_mode_auto_fallback_switch')),
      );
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(const Key('engine_mode_option_systemBrowser')),
      );
      await tester.tap(
        find.byKey(const Key('engine_mode_option_systemBrowser')),
      );
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('engine_mode_apply')));
      await tester.tap(find.byKey(const Key('engine_mode_apply')));
      await tester.pumpAndSettle();

      expect(applied, hasLength(1));
      expect(applied.single.mode, EngineMode.systemBrowser);
      expect(applied.single.fallback, isFalse);
      expect(policy.automaticFallbackEnabled, isFalse);
      expect(policy.ruleForUrl('https://docs.google.com/document/1')?.mode,
          EngineMode.systemBrowser);

      // Reopen, choose automatic (no override), apply.
      await openSheet(tester);
      await tester.ensureVisible(
        find.byKey(const Key('engine_mode_option_automatic')),
      );
      await tester.tap(find.byKey(const Key('engine_mode_option_automatic')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('engine_mode_apply')));
      await tester.pumpAndSettle();

      expect(applied, hasLength(2));
      expect(policy.ruleForUrl('https://docs.google.com/document/1'), isNull);
      // Automatic fallback still disabled, so decision is rustEngine.
      expect(applied.last.mode, EngineMode.rustEngine);
      expect(applied.last.fallback, isFalse);
    });
  });
}

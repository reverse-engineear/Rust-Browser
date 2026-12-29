import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/sandbox_engine_renderer.dart';
import 'package:rust_browser/security/sandbox_host.dart'
    show SandboxCommandResult;
import 'package:rust_browser/security/sandbox_policy.dart';
import 'package:rust_browser/security/sandbox_protocol.dart';
import 'package:rust_browser/security/sandbox_renderer.dart';
import 'package:rust_browser/security/sandbox_resources.dart';
import 'package:rust_browser/security/sandbox_site_host.dart';
import 'package:rust_browser/security/sandbox_supervisor.dart';
import 'package:rust_browser/security/sandbox_ui_controller.dart';
import 'package:rust_browser/ui/home_page.dart';

String _probeJson({
  bool seccomp = true,
  bool noNewPrivs = true,
  bool supervisor = true,
  int protocol = sandboxProtocolVersion,
  bool requireIsolation = true,
}) =>
    jsonEncode({
      'helper': 'sandbox_helper',
      'helper_version': '0.1.0',
      'arch': 'aarch64',
      'no_new_privs': noNewPrivs,
      'seccomp': seccomp,
      'supervisor': supervisor,
      'protocol_version': protocol,
      'require_isolation': requireIsolation,
      'seccomp_profiles': {'default': true, 'strict': seccomp, 'renderer': seccomp},
      'helper_capabilities': {
        'seccomp': seccomp,
        'requireIsolation': requireIsolation,
        'seccompProfiles': {
          'default': true,
          'strict': seccomp,
          'renderer': seccomp,
        },
      },
      'ok': true,
    });

String get _fakeRendererPath =>
    Platform.isWindows ? r'C:\Windows\System32\cmd.exe' : '/bin/sh';

SandboxSupervisor _fakeSupervisor({
  String Function()? stdout,
  Object? error,
  String helperPath = '/fake/sandbox_helper',
}) {
  return SandboxSupervisor(
    policy: SandboxPolicy.defaults(SandboxPlatform.linux),
    helperPath: helperPath,
    autoRestart: false,
    maxRestarts: 0,
    runner: (exe, args, timeout) async {
      if (error != null) throw error;
      return SandboxCommandResult(
        exitCode: 0,
        stdout: stdout?.call() ?? _probeJson(),
      );
    },
  );
}

Map<String, dynamic> _sceneMap({String text = 'Hello sandbox'}) => {
      'width': 390.0,
      'height': 220.0,
      'background': '#ffffff',
      'boxes': [
        {
          'id': 1,
          'domId': 1,
          'kind': 'text',
          'x': 0.0,
          'y': 0.0,
          'w': 200.0,
          'h': 24.0,
          'text': text,
        },
      ],
    };

class _FakeSandboxRenderer extends SandboxRenderer {
  int renderCalls = 0;
  int disposeCalls = 0;
  Map<String, dynamic>? lastExtra;
  Future<SandboxRendererCommandResult> Function(
    Map<String, dynamic> scene,
    Map<String, dynamic>? extra,
  )? onRender;

  _FakeSandboxRenderer({
    Map<String, dynamic>? isolation,
    Map<String, bool>? namespaces,
  }) : super(
          url: 'https://sandbox.example/',
          supervisor: SandboxSupervisor(
            helperPath: '/fake/sandbox_helper',
            autoRestart: false,
            maxRestarts: 0,
          ),
          command: const ['/bin/true'],
        ) {
    enforced = true;
    if (isolation != null) appliedIsolation = isolation;
    if (namespaces != null) appliedNamespaces = namespaces;
  }

  @override
  SandboxRendererState get state => SandboxRendererState.ready;

  @override
  bool get isReady => true;

  @override
  Future<SandboxRendererCommandResult> render(
    Map<String, dynamic> scene, {
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) {
    renderCalls++;
    lastExtra = extra;
    final handler = onRender;
    if (handler != null) return handler(scene, extra);
    return Future.value(_okRender(_sceneMap()));
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

SandboxRendererCommandResult _okRender(
  Map<String, dynamic> scene, {
  Map<String, dynamic>? payloadExtra,
}) =>
    SandboxRendererCommandResult(
      ok: true,
      enforced: true,
      id: 'render-1',
      method: 'render',
      payload: {
        'ok': true,
        'scene': scene,
        'width': scene['width'],
        'height': scene['height'],
        ...?payloadExtra,
      },
    );

class _Opened {
  final List<SandboxResourceLimits> resources = [];
  final List<String> urls = [];
  final List<bool> allowFallbacks = [];
}

SandboxUiEngineOpener _openerFor(
  _FakeSandboxRenderer fake,
  _Opened opened, {
  bool ok = true,
  bool fallback = false,
  String? error,
  String? code,
}) {
  return (
    SandboxSiteHost host, {
    required String url,
    required String? rendererPath,
    required SandboxResourceLimits resources,
    required Duration handshakeTimeout,
    required bool allowFallback,
  }) async {
    opened.resources.add(resources);
    opened.urls.add(url);
    opened.allowFallbacks.add(allowFallback);
    if (!ok) {
      return SandboxEngineRendererOpenResult(
        ok: false,
        fallback: fallback,
        enforced: false,
        fallbackReason: error ?? 'launch failed',
        error: error ?? 'launch failed',
        code: code ?? 'launch_failed',
      );
    }
    final engine = SandboxEngineRenderer(
      renderer: fake,
      host: host,
      binaryPath: rendererPath ?? _fakeRendererPath,
      fallback: fallback,
      fallbackReason: error,
    );
    return SandboxEngineRendererOpenResult(
      ok: true,
      renderer: engine,
      fallback: fallback,
      inProcessFallback: fallback,
      enforced: !fallback,
      binaryPath: rendererPath ?? _fakeRendererPath,
      fallbackReason: error,
    );
  };
}

class _FakeUiController extends SandboxUiController {
  SandboxUiStatus nextStatus;
  int probeCalls = 0;
  int disposeCalls = 0;

  _FakeUiController(
    this.nextStatus, {
    bool requireIsolation = false,
  }) : super(rendererPath: '/nonexistent', requireIsolation: requireIsolation);

  @override
  Future<SandboxUiStatus> probe({
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    probeCalls++;
    return nextStatus;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await super.dispose();
  }
}

void main() {
  group('SandboxUiController probe/status', () {
    test('missing renderer degrades honestly without throwing', () async {
      final controller = SandboxUiController(
        rendererPath: '/definitely/missing/sandbox_renderer',
        supervisor: _fakeSupervisor(),
      );
      addTearDown(controller.dispose);
      final status = await controller.probe();
      expect(status.probed, isTrue);
      expect(status.available, isFalse);
      expect(status.enforced, isFalse);
      expect(status.fallback, isTrue);
      expect(status.reason, contains('sandbox_renderer'));
      expect(status.helperPath, '/fake/sandbox_helper');
      expect(controller.currentStatus.available, isFalse);
      expect(controller.currentStatus.toJson()['fallback'], isTrue);
    });

    test('probe failure from supervisor is caught as fallback status', () async {
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(error: StateError('probe exploded')),
      );
      addTearDown(controller.dispose);
      final status = await controller.probe();
      expect(status.available, isFalse);
      expect(status.fallback, isTrue);
      expect(status.reason, contains('probe'));
      expect(status.reason, contains('exploded'));
    });

    test('probe reports unavailable when helper lacks seccomp/protocol', () async {
      final noSeccomp = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(
          stdout: () => _probeJson(seccomp: false),
        ),
      );
      addTearDown(noSeccomp.dispose);
      final s1 = await noSeccomp.probe();
      expect(s1.available, isFalse);
      expect(s1.fallback, isTrue);
      expect(s1.reason, contains('seccomp'));

      final oldProtocol = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(
          stdout: () => _probeJson(supervisor: false),
        ),
      );
      addTearDown(oldProtocol.dispose);
      final s2 = await oldProtocol.probe();
      expect(s2.available, isFalse);
      expect(s2.reason, contains('--supervise'));
    });

    test('probe success exposes capabilities and require-isolation check',
        () async {
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
      );
      addTearDown(controller.dispose);
      final status = await controller.probe();
      expect(status.available, isTrue);
      expect(status.enforced, isFalse);
      expect(status.fallback, isFalse);
      expect(status.reason, isNull);
      expect(status.helperPath, '/fake/sandbox_helper');
      expect(status.rendererPath, _fakeRendererPath);
      expect(status.capabilities['seccomp'], isTrue);
      expect(status.capabilities['requireIsolation'], isTrue);
      expect(status.capabilities['seccompProfiles'], isA<Map>());

      // Cached probe does not re-run the runner.
      final cached = await controller.probe();
      expect(identical(cached, status), isTrue);

      final strict = SandboxUiController(
        rendererPath: _fakeRendererPath,
        requireIsolation: true,
        supervisor: _fakeSupervisor(
          stdout: () => _probeJson(requireIsolation: false),
        ),
      );
      addTearDown(strict.dispose);
      final strictStatus = await strict.probe();
      expect(strictStatus.available, isFalse);
      expect(strictStatus.reason, contains('require-isolation'));
    });

    test('probe after dispose returns disposed fallback status', () async {
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
      );
      await controller.dispose();
      final status = await controller.probe();
      expect(status.available, isFalse);
      expect(status.fallback, isTrue);
      expect(status.reason, contains('disposed'));
      final afterRender =
          await controller.renderToScene('<p>x</p>', url: 'https://x.test/');
      expect(afterRender.scene, isNull);
      expect(afterRender.fallback, isTrue);
      expect(afterRender.code, 'disposed');
    });
  });

  group('SandboxUiController render', () {
    test('success renders with strict defaults and converts scene JSON',
        () async {
      final fake = _FakeSandboxRenderer(
        isolation: {
          'applied_namespaces': {'user': true, 'mount': true, 'net': true},
          'applied': ['noNewPrivs', 'seccomp', 'denyGpu'],
        },
        namespaces: const {'user': true, 'mount': true, 'net': true},
      );
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        requireIsolation: true,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
      );
      addTearDown(controller.dispose);

      final result = await controller.renderHtml(
        '<html><body><h1>Hello sandbox</h1></body></html>',
        url: 'https://sandbox.example/page',
        width: 390,
        viewportHeight: 844,
        css: 'h1 { color: red; }',
      );
      expect(result.ok, isTrue);
      expect(result.fallback, isFalse);
      expect(result.enforced, isTrue);
      expect(result.error, isNull);
      expect(result.fromCache, isFalse);
      expect(result.scene, isNotNull);
      expect(result.scene!.width, 390);
      expect(result.scene!.height, 220);
      expect(result.scene!.background, '#ffffff');
      expect(result.scene!.boxes, hasLength(1));
      expect(result.scene!.boxes.first.text, 'Hello sandbox');
      expect(result.appliedIsolation['applied_namespaces'], isA<Map>());

      expect(fake.renderCalls, 1);
      expect(fake.lastExtra?['url'], 'https://sandbox.example/page');
      expect(fake.lastExtra?['width'], 390);
      expect(fake.lastExtra?['height'], 844);
      expect(fake.lastExtra?['html'], contains('Hello sandbox'));
      final ops = fake.lastExtra?['ops'] as List?;
      expect(ops, hasLength(1));
      expect((ops!.first as Map)['op'], 'css');

      expect(opened.urls, ['https://sandbox.example/page']);
      expect(opened.allowFallbacks, [false]);
      final limits = opened.resources.single;
      expect(limits.netMode, SandboxNetMode.isolated);
      expect(limits.unshareNet, isTrue);
      expect(limits.denyNet, isTrue);
      expect(limits.denyGpu, isTrue);
      expect(limits.seccompProfile, SandboxSeccompProfile.strict);
      expect(limits.requireIsolation, isTrue);

      final status = controller.currentStatus;
      expect(status.available, isTrue);
      expect(status.enforced, isTrue);
      expect(status.fallback, isFalse);
      expect(status.appliedIsolation['applied_namespaces'], isA<Map>());
      expect(fake.disposeCalls, greaterThanOrEqualTo(1));
    });

    test('opener failure flags fallback and error', () async {
      final fake = _FakeSandboxRenderer();
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(
          fake,
          opened,
          ok: false,
          fallback: true,
          error: 'launch crashed',
          code: 'launch_failed',
        ),
      );
      addTearDown(controller.dispose);
      final result = await controller.renderToScene(
        '<p>Hi</p>',
        url: 'https://fail.example/',
      );
      expect(result.scene, isNull);
      expect(result.fallback, isTrue);
      expect(result.code, 'launch_failed');
      expect(result.error, contains('launch crashed'));
      expect(controller.currentStatus.available, isFalse);
      expect(controller.currentStatus.fallback, isTrue);
      expect(controller.currentStatus.reason, contains('launch crashed'));
      expect(fake.renderCalls, 0);
    });

    test('in-process/fallback engine is rejected rather than claimed', () async {
      final fake = _FakeSandboxRenderer();
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(
          fake,
          opened,
          fallback: true,
          error: 'helper unavailable; using in-process fallback',
        ),
      );
      addTearDown(controller.dispose);
      final result = await controller.renderToScene(
        '<p>Hi</p>',
        url: 'https://fallback.example/',
      );
      expect(result.scene, isNull);
      expect(result.fallback, isTrue);
      expect(result.code, 'fallback');
      expect(result.error, contains('in-process'));
      expect(fake.renderCalls, 0);
      expect(controller.currentStatus.enforced, isFalse);
    });

    test('render error and invalid scene JSON become fallback results',
        () async {
      final fake = _FakeSandboxRenderer();
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
      );
      addTearDown(controller.dispose);

      fake.onRender = (scene, extra) async => SandboxRendererCommandResult(
            ok: true,
            enforced: true,
            payload: const {
              'ok': false,
              'code': 'render_failed',
              'error': 'layout exploded',
            },
          );
      final failed = await controller.renderHtml(
        '<p>one</p>',
        url: 'https://err.example/',
      );
      expect(failed.scene, isNull);
      expect(failed.fallback, isTrue);
      expect(failed.code, 'render_failed');
      expect(failed.error, contains('layout exploded'));

      fake.onRender = (scene, extra) async =>
          _okRender(const {'width': 10, 'height': 10});
      final invalid = await controller.renderHtml(
        '<p>two</p>',
        url: 'https://err.example/2',
      );
      expect(invalid.scene, isNull);
      expect(invalid.fallback, isTrue);
      expect(invalid.code, 'invalid_scene');
      expect(invalid.error, contains('parse'));

      fake.onRender = (scene, extra) async => throw StateError('pipe broke');
      final thrown = await controller.renderHtml(
        '<p>three</p>',
        url: 'https://err.example/3',
      );
      expect(thrown.scene, isNull);
      expect(thrown.fallback, isTrue);
      expect(thrown.code, 'render_error');
      expect(thrown.error, contains('pipe broke'));
    });

    test('cache is bounded and returns cached scene', () async {
      final fake = _FakeSandboxRenderer();
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        cacheCapacity: 2,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
      );
      addTearDown(controller.dispose);

      Future<SandboxUiRenderResult> render(String html) =>
          controller.renderHtml(html, url: 'https://cache.example/$html');

      final a1 = await render('a');
      final a2 = await render('a');
      expect(a1.fromCache, isFalse);
      expect(a2.fromCache, isTrue);
      expect(a2.scene!.boxes.first.text, a1.scene!.boxes.first.text);
      expect(fake.renderCalls, 1);
      expect(controller.cacheSize, 1);

      await render('b');
      await render('c');
      expect(controller.cacheSize, 2);
      expect(fake.renderCalls, 3);

      final a3 = await render('a');
      expect(a3.fromCache, isFalse);
      expect(fake.renderCalls, 4);

      controller.clearCache();
      expect(controller.cacheSize, 0);
    });

    test('reuseRenderers keeps same-origin worker alive and evicts on dispose',
        () async {
      final fake = _FakeSandboxRenderer();
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
        reuseRenderers: true,
        maxReusableRenderers: 2,
      );
      addTearDown(controller.dispose);

      final first = await controller.renderHtml(
        '<html><body><p>one</p></body></html>',
        url: 'https://reuse.example/a',
      );
      expect(first.ok, isTrue);
      expect(opened.urls, ['https://reuse.example/a']);
      expect(controller.rendererPoolSize, 1);
      expect(fake.disposeCalls, 0);

      final second = await controller.renderHtml(
        '<html><body><p>two</p></body></html>',
        url: 'https://reuse.example/b',
      );
      expect(second.ok, isTrue);
      expect(opened.urls, hasLength(1), reason: 'same origin reuses worker');
      expect(fake.renderCalls, 2);
      expect(controller.rendererPoolSize, 1);
      expect(fake.disposeCalls, 0);

      final other = await controller.renderHtml(
        '<html><body><p>other</p></body></html>',
        url: 'https://other.example/c',
      );
      expect(other.ok, isTrue);
      expect(opened.urls, hasLength(2));
      expect(controller.rendererPoolSize, 2);

      final thirdOrigin = await controller.renderHtml(
        '<html><body><p>third</p></body></html>',
        url: 'https://third.example/d',
      );
      expect(thirdOrigin.ok, isTrue);
      expect(controller.rendererPoolSize, 2, reason: 'LRU pool is bounded');
      expect(fake.disposeCalls, greaterThanOrEqualTo(1));

      await controller.dispose();
      expect(controller.rendererPoolSize, 0);
    });

    test('cancel aborts in-flight render and disposes worker', () async {
      final fake = _FakeSandboxRenderer();
      final renderStarted = Completer<void>();
      final renderDone = Completer<SandboxRendererCommandResult>();
      fake.onRender = (scene, extra) {
        renderStarted.complete();
        return renderDone.future;
      };
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
      );
      addTearDown(controller.dispose);

      final pending = controller.renderToScene(
        '<p>slow</p>',
        url: 'https://cancel.example/',
      );
      await renderStarted.future;
      controller.cancel();
      renderDone.complete(_okRender(_sceneMap()));
      final result = await pending;
      expect(result.scene, isNull);
      expect(result.fallback, isTrue);
      expect(result.code, 'cancelled');
      expect(fake.disposeCalls, greaterThanOrEqualTo(1));
    });

    test('dispose cancels pending render and post-dispose calls do not throw',
        () async {
      final fake = _FakeSandboxRenderer();
      final renderStarted = Completer<void>();
      final renderDone = Completer<SandboxRendererCommandResult>();
      fake.onRender = (scene, extra) {
        renderStarted.complete();
        return renderDone.future;
      };
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
      );

      final pending = controller.renderToScene(
        '<p>slow</p>',
        url: 'https://dispose.example/',
      );
      await renderStarted.future;
      await controller.dispose();
      renderDone.complete(_okRender(_sceneMap()));
      final result = await pending;
      expect(result.scene, isNull);
      expect(result.fallback, isTrue);
      expect(result.code, 'disposed');
      expect(fake.disposeCalls, greaterThanOrEqualTo(1));
      expect(controller.isDisposed, isTrue);

      final after = await controller.renderToScene(
        '<p>after</p>',
        url: 'https://dispose.example/after',
      );
      expect(after.scene, isNull);
      expect(after.code, 'disposed');
      expect(after.fallback, isTrue);
      await controller.dispose();
    });

    test('host-bridge pages safely fall back without spawning worker',
        () async {
      final fake = _FakeSandboxRenderer();
      final opened = _Opened();
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
        engineOpener: _openerFor(fake, opened),
      );
      addTearDown(controller.dispose);

      expect(
        SandboxUiController.htmlRequiresHostBridge(
          '<html><body><script>fetch("/api")</script></body></html>',
        ),
        isTrue,
      );
      expect(
        SandboxUiController.htmlRequiresHostBridge(
          '<script src="app.js"></script>',
        ),
        isTrue,
      );
      expect(
        SandboxUiController.htmlRequiresHostBridge(
          '<script>setTimeout(() => {}, 1)</script>',
        ),
        isTrue,
      );
      expect(
        SandboxUiController.htmlRequiresHostBridge(
          '<h1>Static</h1><script>document.querySelector("h1").textContent="Ok"</script>',
        ),
        isFalse,
      );
      final result = await controller.renderToScene(
        '<script>fetch("/api")</script>',
        url: 'https://bridge.example/',
      );
      expect(result.scene, isNull);
      expect(result.fallback, isTrue);
      expect(result.code, 'host_bridge_required');
      expect(opened.urls, isEmpty);
      expect(fake.renderCalls, 0);
    });

    test('invalid arguments return fallback results', () async {
      final controller = SandboxUiController(
        rendererPath: _fakeRendererPath,
        supervisor: _fakeSupervisor(),
      );
      addTearDown(controller.dispose);
      final emptyUrl =
          await controller.renderHtml('<p>x</p>', url: '  ');
      expect(emptyUrl.fallback, isTrue);
      expect(emptyUrl.code, 'invalid_url');
      final badWidth = await controller.renderHtml(
        '<p>x</p>',
        url: 'https://x.example/',
        width: 0,
      );
      expect(badWidth.fallback, isTrue);
      expect(badWidth.code, 'invalid_width');
      final badHeight = await controller.renderHtml(
        '<p>x</p>',
        url: 'https://x.example/',
        viewportHeight: double.nan,
      );
      expect(badHeight.fallback, isTrue);
      expect(badHeight.code, 'invalid_height');
    });
  });

  group('SecureRendererSettingsSheet', () {
    testWidgets('shows status and persists enable/require-isolation toggles',
        (tester) async {
      final fake = _FakeUiController(
        const SandboxUiStatus(
          available: true,
          enforced: false,
          fallback: false,
          helperPath: '/fake/sandbox_helper',
          rendererPath: '/fake/sandbox_renderer',
          appliedIsolation: {'applied_namespaces': {'net': true}},
          capabilities: {'seccomp': true},
          probed: true,
        ),
      );
      var enabledOut = false;
      var requireOut = false;
      var changes = 0;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SecureRendererSettingsSheet(
            controller: fake,
            enabled: false,
            requireIsolation: false,
            onChanged: (enabled, requireIsolation) async {
              enabledOut = enabled;
              requireOut = requireIsolation;
              changes++;
            },
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Secure renderer sandbox'), findsOneWidget);
      expect(find.text('/fake/sandbox_helper'), findsOneWidget);
      expect(find.text('/fake/sandbox_renderer'), findsOneWidget);
      expect(find.text('Available'), findsWidgets);
      expect(fake.probeCalls, 1);

      await tester.tap(find.byKey(const ValueKey('sandbox-enabled-switch')));
      await tester.pump();
      expect(enabledOut, isTrue);
      expect(requireOut, isFalse);
      expect(changes, 1);

      await tester.tap(
          find.byKey(const ValueKey('sandbox-require-isolation-switch')));
      await tester.pumpAndSettle();
      expect(enabledOut, isTrue);
      expect(requireOut, isTrue);
      expect(changes, 2);

      await tester.tap(find.byTooltip('Re-probe sandbox capabilities'));
      await tester.pumpAndSettle();
      expect(fake.probeCalls, 2);
    });

    testWidgets('shows fallback status and reason when unavailable',
        (tester) async {
      final fake = _FakeUiController(
        const SandboxUiStatus(
          available: false,
          enforced: false,
          fallback: true,
          reason: 'sandbox_renderer binary not found',
          helperPath: '/fake/sandbox_helper',
          probed: true,
        ),
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SecureRendererSettingsSheet(
            controller: fake,
            enabled: true,
            requireIsolation: false,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Unavailable — using in-process renderer'),
          findsOneWidget);
      expect(find.text('sandbox_renderer binary not found'), findsOneWidget);
    });
  });
}

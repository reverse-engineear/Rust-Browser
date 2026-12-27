import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/dynamic_asset_loader.dart';
import 'package:rust_browser/net/page_loader.dart';

class _FakeDynamicEngine {
  _FakeDynamicEngine({this.currentUrl = ''});

  final List<Map<String, dynamic>> queue = [];
  final List<Map<String, dynamic>> resolved = [];
  final Map<String, String> modules = {};
  String currentUrl;

  void enqueue(Map<String, dynamic> item) => queue.add(item);

  dynamic jsDrainDynamicAssets() => jsonEncode(queue);

  int jsResolveDynamicAsset({
    required int id,
    required bool ok,
    String? finalUrl,
    String? source,
    String? error,
  }) {
    resolved.add({
      'id': id,
      'ok': ok,
      'finalUrl': finalUrl,
      'source': source,
      'error': error,
    });
    queue.removeWhere((e) => e['id'] == id);
    return 0;
  }

  void addModule(String url, String source) {
    modules[url] = source;
  }

  bool shouldBlock(String url, String kind) => false;
}

void main() {
  late Directory tempDir;
  late HttpServer mainServer;
  late HttpServer extServer;
  late String base;
  late String extBase;
  late Map<String, int> hits;

  Future<void> writeJs(HttpResponse res, String body) async {
    res.headers.contentType = ContentType('text', 'javascript');
    res.headers.set('Cache-Control', 'no-store');
    res.write(body);
  }

  Future<void> writeHtml(HttpResponse res, String html, {String? csp}) async {
    res.headers.contentType = ContentType.html;
    res.headers.set('Cache-Control', 'no-store');
    if (csp != null) res.headers.set('Content-Security-Policy', csp);
    res.write(html);
  }

  setUpAll(() async {
    hits = <String, int>{};
    tempDir = await Directory.systemTemp.createTemp('rb_dynamic_csp_');
    PageLoader.httpCacheDirOverride = tempDir.path;

    extServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    extBase = 'http://127.0.0.1:${extServer.port}';
    extServer.listen((req) async {
      final path = req.uri.path;
      hits['ext$path'] = (hits['ext$path'] ?? 0) + 1;
      final res = req.response;
      if (path == '/ext-trusted.js') {
        await writeJs(res, 'window.__extTrusted = 1;');
      } else if (path == '/ext-untrusted.js') {
        await writeJs(res, 'window.__extUntrusted = 1;');
      } else if (path == '/ext-dyn.js') {
        await writeJs(res, 'window.__extDyn = 1;');
      } else if (path == '/ext-dyn-trusted.js') {
        await writeJs(res, 'window.__extDynTrusted = 1;');
      } else if (path == '/ext-dyn-wrong.js') {
        await writeJs(res, 'window.__extDynWrong = 1;');
      } else if (path == '/ext-deny.js') {
        await writeJs(res, 'window.__extDenied = 1;');
      } else if (path == '/ext-dyn-mod.js') {
        await writeJs(
          res,
          "import { dep } from './ext-dep.js'; window.__extDynModule = dep;",
        );
      } else if (path == '/ext-dep.js') {
        await writeJs(res, "export const dep = 'dep-ok';");
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });

    mainServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${mainServer.port}';
    mainServer.listen((req) async {
      final path = req.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      final res = req.response;
      if (path == '/trusted.js') {
        await writeJs(res, 'window.__trustedRoot = 1;');
      } else if (path == '/direct-untrusted.js') {
        await writeJs(res, 'window.__directUntrusted = 1;');
      } else if (path == '/direct-wrong.js') {
        await writeJs(res, 'window.__directWrong = 1;');
      } else if (path == '/good.js') {
        await writeJs(res, 'window.__goodExternal = 1;');
      } else if (path == '/bad.js') {
        await writeJs(res, 'window.__badExternal = 1;');
      } else if (path == '/same.js') {
        await writeJs(res, 'window.__sameOrigin = 1;');
      } else if (path == '/dyn-same.js') {
        await writeJs(res, 'window.__dynSame = 1;');
      } else if (path == '/dyn-live.js') {
        await writeJs(res, 'window.__liveClassic = 42;');
      } else if (path == '/dyn-live-mod.js') {
        await writeJs(res, "window.__liveModule = 'ok';");
      } else if (path == '/strict') {
        await writeHtml(
          res,
          '<html><head><title>Strict</title></head><body>'
          '<script nonce="good" src="/trusted.js"></script>'
          '<script src="/direct-untrusted.js"></script>'
          '<script nonce="wrong" src="/direct-wrong.js"></script>'
          '<script nonce="good">window.__inlineNonce = true;</script>'
          '<script>window.__inlineNoNonce = true;</script>'
          '<p>strict</p></body></html>',
          csp: "default-src 'self'; "
              "script-src 'self' 'strict-dynamic' 'nonce-good'",
        );
      } else if (path == '/strict-meta') {
        await writeHtml(
          res,
          '<html><head><title>StrictMeta</title>'
          '<meta http-equiv="Content-Security-Policy" '
          'content="script-src \'strict-dynamic\' \'nonce-good\'">'
          '</head><body>'
          '<script nonce="good" src="/trusted.js"></script>'
          '<script src="/direct-untrusted.js"></script>'
          '</body></html>',
        );
      } else if (path == '/nonce') {
        await writeHtml(
          res,
          '<html><head><title>Nonce</title></head><body>'
          '<script nonce="good" src="/good.js"></script>'
          '<script nonce="bad" src="/bad.js"></script>'
          '<script nonce="good">window.__goodInline = 1;</script>'
          '<script nonce="bad">window.__badInline = 1;</script>'
          '</body></html>',
          csp: "script-src 'nonce-good'",
        );
      } else if (path == '/nonstrict') {
        await writeHtml(
          res,
          '<html><head><title>NonStrict</title></head><body>'
          '<script src="/same.js"></script>'
          '<script src="$extBase/ext-untrusted.js"></script>'
          '</body></html>',
          csp: "default-src 'self'; script-src 'self'",
        );
      } else if (path == '/live') {
        await writeHtml(
          res,
          '<html><head><title>Live</title></head><body>'
          '<script nonce="good">'
          'var s = document.createElement("script");'
          's.src = "/dyn-live.js";'
          'document.head.appendChild(s);'
          'var m = document.createElement("script");'
          'm.type = "module";'
          'm.src = "/dyn-live-mod.js";'
          'document.head.appendChild(m);'
          '</script><p>waiting</p></body></html>',
          csp: "default-src 'self'; "
              "script-src 'self' 'strict-dynamic' 'nonce-good'",
        );
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
  });

  tearDownAll(() async {
    await mainServer.close(force: true);
    await extServer.close(force: true);
    PageLoader.httpCacheDirOverride = null;
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    hits.clear();
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache();
  });

  tearDown(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache();
  });

  test('strict-dynamic allows nonce scripts and dynamic trusted loads only',
      () async {
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);

    final page = await PageLoader.fetch(engine, '$base/strict');
    expect(page.title, 'Strict');
    expect(page.html, contains('window.__trustedRoot = 1;'));
    expect(page.html, contains('window.__inlineNonce = true;'));
    expect(page.html, isNot(contains('window.__inlineNoNonce')));
    expect(page.html, isNot(contains('window.__directUntrusted')));
    expect(page.html, isNot(contains('window.__directWrong')));
    expect(hits['/trusted.js'], 1);
    expect(hits['/direct-untrusted.js'], isNull);
    expect(hits['/direct-wrong.js'], isNull);

    // A direct dynamic fetch without nonce/trust is blocked under
    // strict-dynamic even for a same-origin/allowlisted host.
    final blocked = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-dyn.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
    );
    expect(blocked.error, contains('CSP'));
    expect(blocked.source, isEmpty);
    expect(hits['ext/ext-dyn.js'], isNull);

    // Proper nonce metadata allows the dynamic script.
    final withNonce = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-dyn.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
      nonce: 'good',
    );
    expect(withNonce.error, isNull);
    expect(withNonce.source, contains('__extDyn'));
    expect(hits['ext/ext-dyn.js'], 1);

    // A trusted initiator propagates trust to dynamically appended scripts.
    final trusted = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-dyn-trusted.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
      initiatorTrusted: true,
    );
    expect(trusted.error, isNull);
    expect(trusted.source, contains('__extDynTrusted'));

    final wrongNonce = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-dyn-wrong.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
      nonce: 'wrong',
      initiatorTrusted: false,
    );
    expect(wrongNonce.error, contains('CSP'));
    expect(hits['ext/ext-dyn-wrong.js'], isNull);

    // Module graphs inherit trust only when the root request is trusted.
    final blockedModule = await PageLoader.fetchModuleGraphForWorker(
      '$extBase/ext-dyn-mod.js',
      engine: engine,
      pageUrl: page.finalUrl,
    );
    expect(blockedModule, isEmpty);
    expect(hits['ext/ext-dyn-mod.js'], isNull);

    final trustedModule = await PageLoader.fetchModuleGraphForWorker(
      '$extBase/ext-dyn-mod.js',
      engine: engine,
      pageUrl: page.finalUrl,
      initiatorTrusted: true,
    );
    expect(trustedModule.keys, contains('$extBase/ext-dyn-mod.js'));
    expect(trustedModule.keys, contains('$extBase/ext-dep.js'));
    expect(trustedModule['$extBase/ext-dep.js'], contains('dep-ok'));
  });

  test('nonce-only CSP allows matching scripts and blocks wrong nonces',
      () async {
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);

    final page = await PageLoader.fetch(engine, '$base/nonce');
    expect(page.html, contains('window.__goodExternal = 1;'));
    expect(page.html, contains('window.__goodInline = 1;'));
    expect(page.html, isNot(contains('window.__badExternal')));
    expect(page.html, isNot(contains('window.__badInline')));
    expect(hits['/good.js'], 1);
    expect(hits['/bad.js'], isNull);

    final good = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-dyn.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
      nonce: 'good',
    );
    expect(good.error, isNull);
    expect(good.source, contains('__extDyn'));

    // Without strict-dynamic, initiator trust does not bypass the policy.
    final wrong = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-dyn-wrong.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
      nonce: 'bad',
      initiatorTrusted: true,
    );
    expect(wrong.error, contains('CSP'));
    expect(hits['ext/ext-dyn-wrong.js'], isNull);
  });

  test('meta CSP strict-dynamic matches header enforcement', () async {
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);

    final page = await PageLoader.fetch(engine, '$base/strict-meta');
    expect(page.html, contains('window.__trustedRoot = 1;'));
    expect(page.html, isNot(contains('window.__directUntrusted')));
    expect(hits['/direct-untrusted.js'], isNull);
  });

  test('CSP without strict-dynamic still blocks untrusted dynamic network',
      () async {
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);

    final page = await PageLoader.fetch(engine, '$base/nonstrict');
    expect(page.html, contains('window.__sameOrigin = 1;'));
    expect(page.html, isNot(contains('window.__extUntrusted')));
    expect(hits['ext/ext-untrusted.js'], isNull);

    final blocked = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/ext-deny.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
      nonce: 'good',
      initiatorTrusted: true,
    );
    expect(blocked.error, contains('CSP'));
    expect(hits['ext/ext-deny.js'], isNull);

    final sameOrigin = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/dyn-same.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
    );
    expect(sameOrigin.error, isNull);
    expect(sameOrigin.source, contains('__dynSame'));
  });

  test('DynamicAssetLoader forwards metadata and uses PageLoader CSP path',
      () async {
    // Request metadata parsing/forwarding via custom fetch.
    final metaEngine = _FakeDynamicEngine();
    metaEngine.enqueue({
      'id': 1,
      'kind': 'script',
      'url': '/metadata.js',
      'nonce': 'abc123',
      'initiatorTrusted': false,
    });
    String? seenNonce;
    bool? seenTrusted;
    final metaLoader = DynamicAssetLoader(
      engine: metaEngine,
      pageUrl: 'https://example.test/page',
      fetch: (request, resolvedUrl, pageUrl) async {
        seenNonce = request.nonce;
        seenTrusted = request.initiatorTrusted;
        return DynamicAssetFetchResult(source: 'window.__meta = 1;');
      },
    );
    addTearDown(metaLoader.dispose);
    await metaLoader.pump();
    expect(seenNonce, 'abc123');
    expect(seenTrusted, isFalse);
    expect(metaLoader.resolved, 1);

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final strictPage = await PageLoader.fetch(engine, '$base/strict');

    final fake = _FakeDynamicEngine(currentUrl: strictPage.finalUrl);
    fake.enqueue(
        {'id': 10, 'kind': 'script', 'url': '$extBase/ext-dyn-trusted.js'});
    fake.enqueue({
      'id': 11,
      'kind': 'script',
      'url': '$extBase/ext-dyn-mod.js',
      'module': true,
    });
    fake.enqueue({
      'id': 12,
      'kind': 'script',
      'url': '$extBase/ext-deny.js',
      'initiatorTrusted': false,
    });
    fake.enqueue({
      'id': 13,
      'kind': 'script',
      'url': '$extBase/ext-dyn.js',
      'nonce': 'good',
      'initiatorTrusted': false,
    });
    final loader = DynamicAssetLoader(
      engine: fake,
      pageLoaderEngine: engine,
      pageUrl: strictPage.finalUrl,
      pollInterval: const Duration(hours: 1),
    );
    addTearDown(loader.dispose);
    await loader.pump();

    final byId = {
      for (final result in fake.resolved) result['id']: result,
    };
    expect(byId[10]!['ok'], isTrue);
    expect(byId[11]!['ok'], isTrue);
    expect(byId[12]!['ok'], isFalse);
    expect(byId[12]!['error'], isNotNull);
    expect(byId[13]!['ok'], isTrue);
    expect(loader.resolved, 3);
    expect(loader.failed, 1);
    expect(fake.modules['$extBase/ext-dep.js'], contains('dep-ok'));
    expect(hits['ext/ext-deny.js'], isNull);

    // Same loader path remains blocked by a policy without strict-dynamic.
    final nonStrictPage = await PageLoader.fetch(engine, '$base/nonstrict');
    final fake2 = _FakeDynamicEngine(currentUrl: nonStrictPage.finalUrl);
    fake2.enqueue({
      'id': 20,
      'kind': 'script',
      'url': '$extBase/ext-deny.js',
      'nonce': 'good',
      'initiatorTrusted': true,
    });
    final loader2 = DynamicAssetLoader(
      engine: fake2,
      pageLoaderEngine: engine,
      pageUrl: nonStrictPage.finalUrl,
      pollInterval: const Duration(hours: 1),
    );
    addTearDown(loader2.dispose);
    await loader2.pump();
    expect(fake2.resolved.single['ok'], isFalse);
    expect(loader2.failed, 1);
    expect(hits['ext/ext-deny.js'], isNull);
  });

  test('real engine executes dynamic script and module under strict-dynamic',
      () async {
    BrowserEngine engine;
    try {
      engine = BrowserEngine.open();
    } catch (_) {
      return;
    }
    addTearDown(engine.dispose);
    if (!engine.supportsDynamicAssets) return;
    engine.setViewport(390, 800);

    final page = await PageLoader.fetch(engine, '$base/live');
    expect(page.html, contains('dyn-live.js'));
    expect(page.html, contains('dyn-live-mod.js'));
    engine.setUrl(page.finalUrl);
    engine.loadHtml(page.html);
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: page.finalUrl,
      pollInterval: const Duration(hours: 1),
    );
    addTearDown(loader.dispose);
    await loader.pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await loader.pump();
    expect(loader.failed, 0,
        reason: 'logs=${engine.jsLogs()} err=${engine.jsLastError()}');
    expect(engine.jsEval('String(window.__liveClassic)'), '42');
    expect(engine.jsEval('String(window.__liveModule)'), 'ok');
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/dynamic_asset_loader.dart';
import 'package:rust_browser/net/integrity.dart';
import 'package:rust_browser/net/page_loader.dart';

class _FakeEngine {
  _FakeEngine({this.currentUrl = 'https://example.test/dir/page.html'});

  final List<Map<String, dynamic>> queue = [];
  final List<Map<String, dynamic>> resolved = [];
  final Map<String, String> modules = {};
  final Set<String> blocked = {};
  final List<String> blockChecks = [];
  String currentUrl;
  bool returnList = false;
  bool failDrain = false;
  bool failResolve = false;

  void enqueue(Map<String, dynamic> item) {
    queue.add(item);
  }

  dynamic jsDrainDynamicAssets() {
    if (failDrain) throw UnsupportedError('drain missing');
    if (returnList) {
      return queue.map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return jsonEncode(queue);
  }

  int jsResolveDynamicAsset({
    required int id,
    required bool ok,
    String? finalUrl,
    String? source,
    String? error,
  }) {
    if (failResolve) throw UnsupportedError('resolve missing');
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

  bool shouldBlock(String url, String kind) {
    blockChecks.add('$kind|$url');
    return blocked.contains('$kind|$url') || blocked.contains(url);
  }
}

class _NoDynamicEngine {
  String currentUrl = 'https://example.test/';
}

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 500 && !condition(); i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(condition(), isTrue, reason: 'condition not reached in time');
}

void main() {
  test('classic dynamic script is resolved with source and final URL', () async {
    final engine =
        _FakeEngine(currentUrl: 'https://example.test/dir/page.html');
    engine.enqueue({
      'id': 7,
      'kind': 'script',
      'url': '../js/app.js',
      'module': false,
      'async': true,
      'defer': false,
    });
    String? fetchedUrl;
    String? fetchedPage;
    final loader = DynamicAssetLoader(
      engine: engine,
      fetch: (request, resolvedUrl, pageUrl) async {
        fetchedUrl = resolvedUrl;
        fetchedPage = pageUrl;
        expect(request.kind, 'script');
        expect(request.async, isTrue);
        expect(request.module, isFalse);
        return DynamicAssetFetchResult(
          url: 'https://cdn.example.test/app.v2.js',
          source: 'window.__loaded = 42;',
        );
      },
    );
    addTearDown(loader.dispose);

    await loader.pump();

    expect(fetchedUrl, 'https://example.test/js/app.js');
    expect(fetchedPage, 'https://example.test/dir/page.html');
    expect(engine.resolved, hasLength(1));
    final result = engine.resolved.single;
    expect(result['id'], 7);
    expect(result['ok'], isTrue);
    expect(result['finalUrl'], 'https://cdn.example.test/app.v2.js');
    expect(result['source'], 'window.__loaded = 42;');
    expect(result['error'], isNull);
    expect(engine.blockChecks,
        contains('script|https://example.test/js/app.js'));
    expect(loader.fetched, 1);
    expect(loader.resolved, 1);
    expect(loader.failed, 0);
    expect(loader.stats.resolved, 1);
    expect(loader.pendingCount, 0);
    expect(loader.activeCount, 0);
  });

  test('module graph registers dependencies and resolves main source', () async {
    final engine = _FakeEngine();
    engine.enqueue({
      'id': 11,
      'kind': 'script',
      'url': '/js/main.js',
      'module': true,
      'async': false,
      'defer': false,
    });
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: 'https://example.test/dir/page.html',
      fetch: (request, resolvedUrl, pageUrl) async {
        expect(request.module, isTrue);
        return DynamicAssetFetchResult(
          url: resolvedUrl,
          source: 'import {dep} from "./dep.js"; console.log(dep);',
          moduleGraph: {
            resolvedUrl: 'import {dep} from "./dep.js"; console.log(dep);',
            'https://example.test/js/dep.js': 'export const dep = 1;',
            'https://example.test/js/nested.js': 'export const nested = 2;',
          },
        );
      },
    );
    addTearDown(loader.dispose);

    await loader.pump();

    expect(engine.modules.keys,
        containsAll(['https://example.test/js/dep.js',
          'https://example.test/js/nested.js']));
    expect(engine.modules.containsKey('https://example.test/js/main.js'),
        isFalse);
    expect(engine.modules['https://example.test/js/dep.js'],
        'export const dep = 1;');
    expect(engine.resolved, hasLength(1));
    final result = engine.resolved.single;
    expect(result['ok'], isTrue);
    expect(result['finalUrl'], 'https://example.test/js/main.js');
    expect(result['source'], contains('import {dep}'));
    expect(loader.resolved, 1);
  });

  test('error paths resolve ok false with bounded errors', () async {
    final engine = _FakeEngine();
    engine.blocked.add('https://example.test/blocked.js');
    engine.enqueue({'id': 1, 'kind': 'script', 'url': '/blocked.js'});
    engine.enqueue({'id': 2, 'kind': 'script', 'url': '/missing.js'});
    engine.enqueue({'id': 3, 'kind': 'script', 'url': '/throws.js'});
    engine.enqueue({'id': 4, 'kind': 'script', 'url': 'ftp://bad/x.js'});
    engine.enqueue({
      'id': 5,
      'kind': 'script',
      'url': '/sri.js',
      'integrity': sriHashForBytes(utf8.encode('expected body')),
    });
    var fetchCalls = 0;
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: 'https://example.test/dir/page.html',
      fetch: (request, resolvedUrl, pageUrl) async {
        fetchCalls++;
        if (resolvedUrl.endsWith('/missing.js')) return null;
        if (resolvedUrl.endsWith('/throws.js')) {
          throw StateError('network failure\n${'x' * 2048}');
        }
        if (resolvedUrl.endsWith('/sri.js')) {
          return DynamicAssetFetchResult(source: 'tampered body');
        }
        return DynamicAssetFetchResult(source: 'nope');
      },
    );
    addTearDown(loader.dispose);

    await loader.pump();

    expect(engine.resolved, hasLength(5));
    for (final result in engine.resolved) {
      expect(result['ok'], isFalse);
      expect(result['error'], isA<String>());
      expect((result['error'] as String).length,
          lessThanOrEqualTo(kDynamicAssetMaxErrorLength));
      expect(result['error'], isNot(contains('\n')));
    }
    final byId = {
      for (final result in engine.resolved) result['id']: result,
    };
    expect(byId[1]!['error'], contains('Blocked'));
    expect(byId[2]!['error'], contains('Failed to load'));
    expect(byId[3]!['error'], contains('Fetch failed'));
    expect(byId[4]!['error'], contains('Invalid or unsupported URL'));
    expect(byId[5]!['error'], contains('Integrity'));
    // Blocked and invalid URLs are rejected before fetching.
    expect(fetchCalls, 3);
    expect(loader.fetched, 0);
    expect(loader.resolved, 0);
    expect(loader.failed, 5);
  });

  test('deduplicates ids and enforces bounded concurrency', () async {
    final engine = _FakeEngine();
    engine.returnList = true;
    engine.enqueue({'id': 1, 'kind': 'script', 'url': '/a.js'});
    engine.enqueue({'id': 1, 'kind': 'script', 'url': '/a.js'});
    engine.enqueue({'id': 2, 'kind': 'script', 'url': '/b.js'});
    engine.enqueue({'id': 3, 'kind': 'script', 'url': '/c.js'});
    engine.enqueue({'id': 4, 'kind': 'script', 'url': '/d.js'});
    final gates = <String, Completer<DynamicAssetFetchResult?>>{};
    var active = 0;
    var maxActive = 0;
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: 'https://example.test/page',
      maxConcurrency: 2,
      fetch: (request, resolvedUrl, pageUrl) {
        active++;
        if (active > maxActive) maxActive = active;
        final gate = Completer<DynamicAssetFetchResult?>();
        gates[resolvedUrl] = gate;
        return gate.future.whenComplete(() {
          active--;
        });
      },
    );
    addTearDown(loader.dispose);

    final pumpFuture = loader.pump();
    await _waitFor(() => gates.length == 2);
    expect(active, 2);
    expect(maxActive, 2);

    gates['https://example.test/a.js']!
        .complete(DynamicAssetFetchResult(source: 'a'));
    await _waitFor(() => gates.length == 3);
    expect(maxActive, 2);

    gates['https://example.test/b.js']!
        .complete(DynamicAssetFetchResult(source: 'b'));
    await _waitFor(() => gates.length == 4);
    expect(maxActive, 2);

    gates['https://example.test/c.js']!
        .complete(DynamicAssetFetchResult(source: 'c'));
    gates['https://example.test/d.js']!
        .complete(DynamicAssetFetchResult(source: 'd'));
    await pumpFuture;

    expect(maxActive, 2);
    expect(gates.keys, hasLength(4));
    expect(engine.resolved, hasLength(4));
    expect(engine.resolved.map((r) => r['id']).toList()..sort(),
        [1, 2, 3, 4]);
    expect(loader.fetched, 4);
    expect(loader.resolved, 4);
    expect(loader.failed, 0);
  });

  test('cancel and dispose ignore in-flight completions', () async {
    final engine = _FakeEngine();
    engine.enqueue({'id': 20, 'kind': 'script', 'url': '/slow.js'});
    final gate = Completer<DynamicAssetFetchResult?>();
    var fetchStarted = false;
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: 'https://example.test/page',
      fetch: (request, resolvedUrl, pageUrl) {
        fetchStarted = true;
        return gate.future;
      },
    );

    final pumpFuture = loader.pump();
    await _waitFor(() => fetchStarted);
    loader.dispose();
    await pumpFuture.timeout(const Duration(seconds: 1));
    gate.complete(DynamicAssetFetchResult(source: 'late'));
    await Future<void>.delayed(Duration.zero);

    expect(engine.resolved, isEmpty);
    expect(loader.isDisposed, isTrue);
    expect(loader.activeCount, 0);

    // Timer-less loader started with timer: cancel stops timer.
    final engine2 = _FakeEngine();
    engine2.enqueue({'id': 21, 'kind': 'script', 'url': '/queued.js'});
    final loader2 = DynamicAssetLoader(
      engine: engine2,
      pageUrl: 'https://example.test/page',
      pollInterval: const Duration(milliseconds: 5),
      fetch: (request, resolvedUrl, pageUrl) async =>
          DynamicAssetFetchResult(source: 'queued'),
    );
    loader2.start();
    expect(loader2.isTimerActive, isTrue);
    loader2.cancel();
    expect(loader2.isTimerActive, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(engine2.resolved, isEmpty);
    loader2.dispose();
  });

  test('stylesheet requests fetch CSS and validate kind block rules', () async {
    final engine = _FakeEngine();
    engine.enqueue({
      'id': 31,
      'kind': 'stylesheet',
      'url': '/css/site.css',
    });
    engine.enqueue({
      'id': 32,
      'kind': 'stylesheet',
      'url': '/css/blocked.css',
    });
    engine.blocked.add('https://example.test/css/blocked.css');
    var fetchCount = 0;
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: 'https://example.test/dir/page.html',
      fetch: (request, resolvedUrl, pageUrl) async {
        fetchCount++;
        expect(request.kind, 'stylesheet');
        expect(resolvedUrl, 'https://example.test/css/site.css');
        return DynamicAssetFetchResult(source: 'body { color: #ff0000; }');
      },
    );
    addTearDown(loader.dispose);

    await loader.pump();

    expect(fetchCount, 1);
    expect(engine.blockChecks,
        contains('stylesheet|https://example.test/css/site.css'));
    expect(engine.resolved, hasLength(2));
    final byId = {
      for (final result in engine.resolved) result['id']: result,
    };
    expect(byId[31]!['ok'], isTrue);
    expect(byId[31]!['source'], 'body { color: #ff0000; }');
    expect(byId[31]!['finalUrl'], 'https://example.test/css/site.css');
    expect(byId[32]!['ok'], isFalse);
    expect(byId[32]!['error'], contains('Blocked'));
    expect(loader.fetched, 1);
    expect(loader.resolved, 1);
    expect(loader.failed, 1);
  });

  test('missing/unsupported engine methods degrade gracefully', () async {
    final noDynamic = DynamicAssetLoader(
      engine: _NoDynamicEngine(),
      pageUrl: 'https://example.test/',
      fetch: (request, resolvedUrl, pageUrl) async =>
          DynamicAssetFetchResult(source: 'x'),
    );
    addTearDown(noDynamic.dispose);
    await noDynamic.pump();
    expect(noDynamic.resolved, 0);
    expect(noDynamic.failed, 0);

    final engine = _FakeEngine()..failResolve = true;
    engine.enqueue({'id': 40, 'kind': 'script', 'url': '/a.js'});
    final loader = DynamicAssetLoader(
      engine: engine,
      pageUrl: 'https://example.test/',
      fetch: (request, resolvedUrl, pageUrl) async =>
          DynamicAssetFetchResult(source: 'x'),
    );
    addTearDown(loader.dispose);
    await loader.pump();
    expect(loader.fetched, 1);
    expect(loader.resolved, 0);
    expect(loader.failed, 1);
    expect(engine.resolved, isEmpty);
  });

  test('default fetch uses PageLoader for classic, module and stylesheet',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/dyn.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write('window.__dyn = 1;');
      } else if (req.uri.path == '/main.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write(
            'import {dep} from "./dep.js"; console.log(dep);');
      } else if (req.uri.path == '/dep.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write('export const dep = 7;');
      } else if (req.uri.path == '/site.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('h1 { color: #00ff00; }');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final browserEngine = BrowserEngine.open();
    addTearDown(browserEngine.dispose);
    browserEngine.setViewport(390, 800);

    final engine = _FakeEngine();
    engine.enqueue({'id': 50, 'kind': 'script', 'url': '/dyn.js'});
    engine.enqueue({
      'id': 51,
      'kind': 'script',
      'url': '/main.js',
      'module': true,
    });
    engine.enqueue({'id': 52, 'kind': 'stylesheet', 'url': '/site.css'});
    final loader = DynamicAssetLoader(
      engine: engine,
      pageLoaderEngine: browserEngine,
      pageUrl: '$base/page.html',
    );
    addTearDown(loader.dispose);

    await loader.pump();

    expect(loader.failed, 0);
    expect(loader.resolved, 3);
    final byId = {
      for (final result in engine.resolved) result['id']: result,
    };
    expect(byId[50]!['ok'], isTrue);
    expect(byId[50]!['source'], contains('window.__dyn = 1;'));
    expect(byId[51]!['ok'], isTrue);
    expect(byId[51]!['source'], contains('import {dep}'));
    expect(engine.modules['$base/dep.js'], 'export const dep = 7;');
    expect(byId[52]!['ok'], isTrue);
    expect(byId[52]!['source'], 'h1 { color: #00ff00; }');
  });

  test('real BrowserEngine dynamic asset bindings (guarded)', () async {
    BrowserEngine engine;
    try {
      engine = BrowserEngine.open();
    } catch (_) {
      return;
    }
    addTearDown(engine.dispose);
    expect(engine.jsDrainDynamicAssets(), isA<List<dynamic>>());
    expect(engine.jsDrainDynamicAssetsJson(), isA<String>());
    if (!engine.supportsDynamicAssets) {
      // Older engine libraries lack the dynamic-asset FFI symbols.
      return;
    }
    expect(engine.currentUrl, isEmpty);
    engine.setUrl('https://example.test/page');
    expect(engine.currentUrl, 'https://example.test/page');

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/dyn.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write(
            'window.__dynLoaded = 21 * 2; console.log("dyn-loaded", window.__dynLoaded);');
      } else if (req.uri.path == '/') {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write('''<!doctype html>
<html><head><title>Dyn</title></head><body>
<script>
  var s = document.createElement("script");
  s.src = "/dyn.js";
  document.head.appendChild(s);
</script>
<p>waiting</p></body></html>''');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final loaded = await PageLoader.fetch(engine, '$base/');
    engine.setViewport(390, 800);
    engine.setUrl(loaded.finalUrl);
    engine.loadHtml(loaded.html);
    final loader = DynamicAssetLoader(engine: engine, pageUrl: loaded.finalUrl);
    addTearDown(loader.dispose);

    await loader.pump();
    expect(engine.jsLogs(), contains('dyn-loaded 42'));
  });
}

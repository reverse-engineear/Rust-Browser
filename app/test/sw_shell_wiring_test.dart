import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/storage/web_storage_persistence.dart';

const _persistScript = '''
  const req = indexedDB.open('testdb', 1);
  req.onupgradeneeded = e => { e.target.result.createObjectStore('s', { keyPath: 'id' }); };
  req.onsuccess = e => {
    const tx = e.target.result.transaction('s', 'readwrite');
    tx.objectStore('s').put({ id: 'a', v: 'stored-value' });
  };
  caches.open('test-cache').then(c =>
    c.put('/cached', new Response('persisted-body', { status: 200, headers: { 'x-test': '1' } }))
  );
''';

const _readScript = '''
  window.__readOut = {};
  window.__readOut.c = 'missing';
  window.__readOut.v = 'missing';
  caches.open('test-cache').then(c => c.match('/cached')).then(r => {
    window.__readOut.c = r ? r._body : 'missing';
    window.__readOut.h = r ? r.headers.get('x-test') : 'none';
  });
  const open = indexedDB.open('testdb');
  open.onsuccess = ev => {
    const g = ev.target.result.transaction('s').objectStore('s').get('a');
    g.onsuccess = () => { window.__readOut.v = g.result ? g.result.v : 'missing'; };
  };
''';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rb_web_storage_');
    WebStoragePersistence.cacheDirOverride = temp.path;
    PageLoader.httpCacheDirOverride = null;
    await WebStoragePersistence.clear();
  });

  tearDown(() async {
    await WebStoragePersistence.clear();
    WebStoragePersistence.cacheDirOverride = null;
    PageLoader.httpCacheDirOverride = null;
    try {
      await temp.delete(recursive: true);
    } catch (_) {}
  });

  group('WebStoragePersistence', () {
    test('snapshot roundtrip persists IndexedDB and Cache API across engines',
        () async {
      final e1 = BrowserEngine.open();
      addTearDown(e1.dispose);
      expect(e1.supportsWebStorage, isTrue,
          reason: 'engine library must export web-storage FFI symbols');
      e1.setUrl('https://example.test/');
      e1.loadHtml(
          '<html><body><div id="out">0</div><script>$_persistScript</script></body></html>');
      final snapshot = e1.webStorageJson();
      expect(snapshot, contains('testdb'));
      expect(snapshot, contains('test-cache'));
      expect(snapshot, contains('persisted-body'));

      final saved = await WebStoragePersistence.save(e1);
      expect(saved, isTrue);
      final file = WebStoragePersistence.storageFile();
      expect(file.path, endsWith('web_storage.json'));
      expect(file.existsSync(), isTrue);

      final e2 = BrowserEngine.open();
      addTearDown(e2.dispose);
      final restored = await WebStoragePersistence.restore(e2);
      expect(restored, isTrue);
      e2.setUrl('https://example.test/');
      e2.loadHtml(
          '<html><body><div id="out">0</div><script>$_readScript</script></body></html>');
      final out = e2.jsEval('JSON.stringify(window.__readOut)');
      expect(out, contains('persisted-body'));
      expect(out, contains('stored-value'));
      expect(out, contains('"h":"1"'));

      expect(await WebStoragePersistence.restore(e2), isTrue);
      await WebStoragePersistence.clear();
      expect(file.existsSync(), isFalse);

      final e3 = BrowserEngine.open();
      addTearDown(e3.dispose);
      expect(await WebStoragePersistence.restore(e3), isFalse);
    });

    test('PageLoader auto-restores once and auto-saves via flush/throttle',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType = ContentType.html;
        req.response.write(
            '<html><head><title>Auto</title></head><body><p>Auto page</p></body></html>');
        await req.response.close();
      });

      final source = BrowserEngine.open();
      addTearDown(source.dispose);
      source.setUrl('https://example.test/');
      source.loadHtml(
          '<html><body><script>$_persistScript</script></body></html>');
      await PageLoader.flushWebStorage(source);
      final file = WebStoragePersistence.storageFile();
      expect(file.existsSync(), isTrue);

      // Auto-restore happens before the first PageLoader operation.
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final page = await PageLoader.fetch(engine, '$base/');
      expect(page.title, 'Auto');
      expect(engine.webStorageJson(), contains('test-cache'));
      expect(engine.webStorageJson(), contains('persisted-body'));

      // Auto-save after page fetch writes a fresh snapshot.
      await WebStoragePersistence.clear();
      final writer = BrowserEngine.open();
      addTearDown(writer.dispose);
      writer.setUrl('https://example.test/');
      writer.loadHtml(
          '<html><body><script>caches.open("auto-save-cache").then(c => c.put("/k", new Response("auto-saved")));</script></body></html>');
      await PageLoader.fetch(writer, '$base/');
      expect(file.existsSync(), isTrue,
          reason: 'fetch should trigger a throttled/leading-edge save');
      expect(file.readAsStringSync(), contains('auto-save-cache'));
      expect(file.readAsStringSync(), contains('auto-saved'));
    });
  });

  group('Service Worker shell wiring', () {
    test('intercepts documents, fetch/send, CSS and resources without network',
        () async {
      final hits = <String, int>{};
      const swSource = r'''
        self.addEventListener('fetch', e => {
          const u = new URL(e.request.url);
          if (u.pathname === '/sw-doc') {
            e.respondWith(new Response(
              '<!doctype html><html><head><title>From SW</title></head><body><h1>SW Document</h1></body></html>',
              { status: 200, headers: { 'content-type': 'text/html; charset=utf-8', 'x-sw': 'doc' } }
            ));
          } else if (u.pathname === '/api') {
            e.respondWith(new Response('sw-response', {
              status: 202,
              headers: { 'content-type': 'text/plain', 'x-sw': 'api' }
            }));
          } else if (u.pathname === '/style.css') {
            e.respondWith(new Response('.sw-from-sw { background-color: #123456; }', {
              status: 200,
              headers: { 'content-type': 'text/css' }
            }));
          } else if (u.pathname === '/img.bin') {
            e.respondWith(new Response('SW-BINARY', {
              status: 200,
              headers: { 'content-type': 'application/octet-stream' }
            }));
          }
        });
      ''';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        final path = req.uri.path;
        hits[path] = (hits[path] ?? 0) + 1;
        final res = req.response;
        if (path == '/') {
          res.headers.contentType = ContentType.html;
          res.write(
              '<html><head><title>Register</title></head><body><p>Root</p>'
              '<script>navigator.serviceWorker.register("/sw.js", { scope: "/" });</script>'
              '</body></html>');
        } else if (path == '/subpage') {
          res.headers.contentType = ContentType.html;
          res.write(
              '<html><head><title>Sub</title>'
              '<link rel="stylesheet" href="/style.css"></head>'
              '<body><p>Sub page</p></body></html>');
        } else if (path == '/sw.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write(swSource);
        } else {
          res.statusCode = 500;
          res.write('network should not be hit for $path');
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      expect(engine.supportsServiceWorker, isTrue,
          reason: 'engine library must export SW FFI symbols');
      expect(engine.swScript('$base/sw.js', swSource), isTrue);

      // First navigation registers the Service Worker in the page realm.
      final root = await PageLoader.fetch(engine, '$base/');
      expect(root.title, 'Register');
      expect(hits['/'] ?? 0, 1);
      engine.setUrl(root.finalUrl);
      engine.loadHtml(root.html);
      expect(engine.jsLastError(), isEmpty);
      expect(
        engine.jsEval(
            'window.__rb_sw_scope_probe ? window.__rb_sw_scope_probe() : -1'),
        '1',
      );

      // Direct binding parses the decision JSON.
      final direct = engine.swIntercept('$base/api', method: 'GET', mode: 'cors');
      expect(direct, isNotNull);
      expect(direct!.intercepted, isTrue);
      expect(direct.status, 202);
      expect(direct.headers['x-sw'], 'api');
      expect(direct.body, 'sw-response');

      // Intercepted document: synthetic response, server never hit.
      final swPage = await PageLoader.fetch(engine, '$base/sw-doc');
      expect(swPage.finalUrl, '$base/sw-doc');
      expect(swPage.statusCode, 200);
      expect(swPage.title, 'From SW');
      expect(swPage.html, contains('SW Document'));
      expect(swPage.css, isEmpty);
      expect(swPage.modules, isEmpty);
      expect(hits['/sw-doc'] ?? 0, 0);

      // Intercepted fetch()/send() synthetic response.
      final api = await PageLoader.send(engine, '$base/api');
      expect(api.status, 202);
      expect(api.body, 'sw-response');
      expect(api.url, '$base/api');
      expect(hits['/api'] ?? 0, 0);

      // Intercepted stylesheet subresource during document load.
      final sub = await PageLoader.fetch(engine, '$base/subpage');
      expect(sub.title, 'Sub');
      expect(sub.css, contains('.sw-from-sw'));
      expect(hits['/style.css'] ?? 0, 0);

      // Intercepted binary resource fetch.
      final img = await PageLoader.fetchResource(engine, '$base/img.bin',
          kind: 'image', referer: '$base/subpage');
      expect(img, isNotNull);
      expect(utf8.decode(img!), 'SW-BINARY');
      expect(hits['/img.bin'] ?? 0, 0);
    });
  });

  group('Import map wiring', () {
    test('FFI set/clear import map drives engine module resolution',
        () async {
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      expect(engine.supportsImportMap, isTrue,
          reason: 'engine library must export import-map FFI symbols');
      engine.setUrl('https://example.test/app/page');
      engine.loadHtml('<html><body><div id="out">0</div></body></html>');
      const map =
          '{"imports":{"@lib/":"https://example.test/lib/"},"scopes":{"https://example.test/app/":{"imports":{"@lib/":"https://example.test/app-lib/"}}}}';
      expect(engine.setImportMap(map), isTrue);
      expect(engine.setImportMap('{bad json'), isFalse);
      engine.addModule('https://example.test/app-lib/u.js',
          "export const v = 'scoped-wired';");
      engine.addModule(
          'https://example.test/app/mod.js',
          "import { v } from '@lib/u.js'; window.__mapWired = v;");
      engine.jsEval(
          "window.__rb_importModule(`https://example.test/app/mod.js`); 'ok';");
      expect(engine.jsEval('window.__mapWired'), 'scoped-wired');
      engine.clearImportMap();
    });

    test('PageLoader parses imports/scopes and wires them for loadHtml',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      const mapHtml =
          '<html><head><title>Map</title>'
          '<script type="importmap">'
          '{"imports":{"@lib/":"/lib/"},'
          '"scopes":{"/app/":{"imports":{"@lib/":"/app-assets/"}}}}'
          '</script></head><body><div id="out">map</div></body></html>';
      server.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/app/page.html') {
          res.headers.contentType = ContentType.html;
          res.write(mapHtml);
        } else if (req.uri.path == '/plain.html') {
          res.headers.contentType = ContentType.html;
          res.write('<html><body><p>No map</p></body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final pageUrl = '$base/app/page.html';
      final doc = PageLoader.parseImportMapDocument(mapHtml, pageUrl);
      final imports = doc['imports'] as Map;
      final scopes = doc['scopes'] as Map;
      expect(imports['@lib/'], '$base/lib/');
      expect((scopes['$base/app/'] as Map)['imports']['@lib/'],
          '$base/app-assets/');
      expect(PageLoader.parseImportMap(mapHtml, Uri.parse(pageUrl))['@lib/'],
          '$base/lib/');
      expect(
        PageLoader.parseImportMapDocument('<html></html>', pageUrl)['imports'],
        isEmpty,
      );

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final loaded = await PageLoader.fetch(engine, pageUrl);
      expect(loaded.title, 'Map');
      engine.addModule('$base/app-assets/u.js',
          "export const v = 'wired-scoped';");
      engine.addModule('$base/app/mod.js',
          "import { v } from '@lib/u.js'; window.__mapOut = v;");
      engine.setUrl(pageUrl);
      engine.loadHtml(
          '<html><body><script>window.__rb_importModule(`$base/app/mod.js`);</script></body></html>');
      expect(engine.jsEval('window.__mapOut'), 'wired-scoped');

      // A page without an import map clears the engine import map.
      await PageLoader.fetch(engine, '$base/plain.html');
      engine.addModule('$base/lib/u.js', "export const v = 'from-global';");
      engine.addModule('$base/plain-mod.js',
          "import { v } from '@lib/u.js'; window.__plainMap = v;");
      engine.jsEval(
          "window.__rb_importModule(`$base/plain-mod.js`); 'ok';");
      expect(engine.jsEval('typeof window.__plainMap'), 'undefined');
    });
  });
}

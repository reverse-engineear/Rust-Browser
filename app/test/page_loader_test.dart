import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/page_loader.dart';

void main() {
  test('PageLoader fetches and inlines external scripts, respecting block rules', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/app.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write('window.externalRan = 7;');
      } else if (req.uri.path == '/style.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('h1 { color: #00ff00; }');
      } else if (req.uri.path == '/blocked.js') {
        req.response.write('window.blockedRan = true;');
      } else {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write(
          '<html><head><title>Script test</title>'
          '<link rel="stylesheet" href="/style.css"></head><body>'
          '<h1 id="out">none</h1>'
          '<script src="/app.js"></script>'
          '<script src="/blocked.js"></script>'
          '<script>'
          'if (window.externalRan) {'
          '  document.getElementById("out").textContent = "Ext " + (window.externalRan * 2);'
          '}'
          'console.log("ran", !!window.externalRan, !!window.blockedRan);'
          '</script></body></html>',
        );
      }
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.addRule('*blocked.js', 'script', 'block');
    engine.setViewport(390, 800);
    final loaded = await PageLoader.fetch(engine, '$base/');
    expect(loaded.title, 'Script test');
    expect(loaded.css, contains('h1'));
    expect(loaded.html, contains('window.externalRan = 7;'));
    expect(loaded.html, isNot(contains('window.blockedRan =')));
    expect(loaded.html, isNot(contains('src="/app.js"')));

    engine.setUrl(loaded.finalUrl);
    final scene = engine.loadHtml(loaded.html);
    expect(scene.boxes.any((b) => b.text == 'Ext 14'), isTrue);
    expect(engine.jsLogs(), contains('ran true false'));
  });

  loadingSystemTests();
}

void loadingSystemTests() {
  test('handles charset, base href, recursive CSS imports, lazy images and error bodies', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/assets/css/main.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write(
            '@import "sub/extra.css";\nbody { background-image: url("../img/bg.png"); }');
      } else if (path == '/assets/css/sub/extra.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('h1 { color: #aa0000; }');
      } else if (path == '/dir/page') {
        req.response.headers.contentType = ContentType('text', 'html');
        final bytes = latin1.encode(
            '<html><head><meta charset="windows-1252">'
            '<base href="/assets/">'
            '<title>Caf\xe9</title>'
            '<link rel="stylesheet" href="css/main.css"></head>'
            '<body><h1>Caf\xe9 page</h1>'
            '<img src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==" data-src="lazy.png" alt="Lazy"></body></html>');
        req.response.add(bytes);
      } else if (path == '/missing') {
        req.response.statusCode = 404;
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write('<title>Gone</title><body><h1>Custom 404</h1></body>');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final loaded = await PageLoader.fetch(engine, '$base/dir/page');
    expect(loaded.title, 'Café');
    expect(loaded.baseUrl, '$base/assets/');
    expect(loaded.html, contains('src="lazy.png"'));
    expect(loaded.css, contains('h1 { color: #aa0000; }'));
    expect(loaded.css, contains('url("$base/assets/img/bg.png")'));

    final missing = await PageLoader.fetch(engine, '$base/missing');
    expect(missing.statusCode, 404);
    expect(missing.title, 'Gone');
    expect(missing.html, contains('Custom 404'));
  });

  test('fetchResource sends cookies and referer, and respects block rules', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    String? seenCookie;
    String? seenReferer;
    server.listen((req) async {
      if (req.uri.path == '/img.png') {
        seenCookie = req.headers.value('cookie');
        seenReferer = req.headers.value('referer');
        req.response.headers.contentType = ContentType('image', 'png');
        req.response.add([137, 80, 78, 71]);
      } else if (req.uri.path == '/blocked.png') {
        req.response.add([1, 2, 3]);
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.addRule('*blocked.png', 'image', 'block');
    engine.addCookie('$base/page', 'sid=abc; Path=/');
    final ok = await PageLoader.fetchResource(engine, '$base/img.png',
        kind: 'image', referer: '$base/page');
    expect(ok, [137, 80, 78, 71]);
    expect(seenCookie, contains('sid=abc'));
    expect(seenReferer, '$base/page');
    final blocked = await PageLoader.fetchResource(engine, '$base/blocked.png');
    expect(blocked, isNull);
  });

  httpCacheTests();
}

void httpCacheTests() {
  test('HTTP cache honours Cache-Control max-age and revalidates ETag 304', () async {
    PageLoader.clearHttpCache();
    addTearDown(PageLoader.clearHttpCache);
    var cssHits = 0;
    var etagHits = 0;
    var notModified = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/cached.css') {
        cssHits++;
        req.response.headers.set('Cache-Control', 'max-age=60');
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('.cached { color: #112233; }');
      } else if (path == '/etag.css') {
        etagHits++;
        if (req.headers.value('if-none-match') == '"v1"') {
          notModified++;
          req.response.statusCode = 304;
        } else {
          req.response.headers.set('Cache-Control', 'no-cache');
          req.response.headers.set('ETag', '"v1"');
          req.response.headers.contentType = ContentType('text', 'css');
          req.response.write('.etag { color: #445566; }');
        }
      } else if (path == '/cache.html') {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write(
            '<html><head><link rel="stylesheet" href="/cached.css"></head><body>Cache</body></html>');
      } else if (path == '/etag.html') {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write(
            '<html><head><link rel="stylesheet" href="/etag.css"></head><body>ETag</body></html>');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final a1 = await PageLoader.fetch(engine, '$base/cache.html');
    final a2 = await PageLoader.fetch(engine, '$base/cache.html');
    expect(a1.css, contains('#112233'));
    expect(a2.css, contains('#112233'));
    expect(cssHits, 1, reason: 'fresh max-age cache should avoid second network fetch');

    final e1 = await PageLoader.fetch(engine, '$base/etag.html');
    final e2 = await PageLoader.fetch(engine, '$base/etag.html');
    expect(e1.css, contains('#445566'));
    expect(e2.css, contains('#445566'));
    expect(etagHits, 2);
    expect(notModified, 1, reason: 'second conditional request should receive 304');
  });
}

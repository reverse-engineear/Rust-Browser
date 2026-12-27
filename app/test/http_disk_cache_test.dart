import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/page_loader.dart';

void main() {
  test('persistent disk cache reuses fresh entries and revalidates stale ETag',
      () async {
    final temp = await Directory.systemTemp.createTemp('rb_http_disk_cache_');
    PageLoader.httpCacheDirOverride = temp.path;
    PageLoader.clearHttpCache();
    addTearDown(() async {
      PageLoader.clearHttpCache();
      PageLoader.httpCacheDirOverride = null;
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    });

    var cssHits = 0;
    var etagHits = 0;
    var notModified = 0;
    var noStoreHits = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/cached.css') {
        cssHits++;
        req.response.headers.set('Cache-Control', 'max-age=300');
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
      } else if (path == '/nostore.css') {
        noStoreHits++;
        req.response.headers.set('Cache-Control', 'no-store');
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('.nostore { color: #778899; }');
      } else if (path == '/cache.html') {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write(
            '<html><head><link rel="stylesheet" href="/cached.css"></head><body>Cache</body></html>');
      } else if (path == '/etag.html') {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write(
            '<html><head><link rel="stylesheet" href="/etag.css"></head><body>ETag</body></html>');
      } else if (path == '/nostore.html') {
        req.response.headers.contentType = ContentType('text', 'html');
        req.response.write(
            '<html><head><link rel="stylesheet" href="/nostore.css"></head><body>NoStore</body></html>');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);

    final a1 = await PageLoader.fetch(engine, '$base/cache.html');
    expect(a1.css, contains('#112233'));
    expect(cssHits, 1);
    final diskFiles = temp
        .listSync()
        .whereType<File>()
        .map((f) => f.path)
        .toList();
    expect(diskFiles.any((p) => p.endsWith('.json')), isTrue,
        reason: 'cacheable response should be persisted to disk');
    expect(diskFiles.any((p) => p.endsWith('.bin')), isTrue,
        reason: 'cached body should be persisted to disk');

    // Drop only the in-memory cache; the second load must come from disk.
    PageLoader.clearHttpCache(disk: false);
    final a2 = await PageLoader.fetch(engine, '$base/cache.html');
    expect(a2.css, contains('#112233'));
    expect(cssHits, 1,
        reason: 'fresh persisted entry should be served without network');

    final e1 = await PageLoader.fetch(engine, '$base/etag.html');
    expect(e1.css, contains('#445566'));
    expect(etagHits, 1);

    PageLoader.clearHttpCache(disk: false);
    final e2 = await PageLoader.fetch(engine, '$base/etag.html');
    expect(e2.css, contains('#445566'));
    expect(etagHits, 2,
        reason: 'stale persisted entry should revalidate over the network');
    expect(notModified, 1,
        reason: 'revalidation from disk should send If-None-Match and get 304');

    final n1 = await PageLoader.fetch(engine, '$base/nostore.html');
    expect(n1.css, contains('#778899'));
    expect(noStoreHits, 1);
    PageLoader.clearHttpCache(disk: false);
    final n2 = await PageLoader.fetch(engine, '$base/nostore.html');
    expect(n2.css, contains('#778899'));
    expect(noStoreHits, 2, reason: 'no-store responses must not be persisted');
  });
}

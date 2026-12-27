import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/net_config.dart';
import 'package:rust_browser/net/page_loader.dart';

void main() {
  setUp(() {
    PageLoader.proxyOverride = null;
    PageLoader.requestTimeout = const Duration(seconds: 30);
    PageLoader.maxRetries = 1;
    PageLoader.httpCacheDirOverride = null;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
  });

  tearDown(() {
    PageLoader.closeHttpClients();
    PageLoader.proxyOverride = null;
    PageLoader.requestTimeout = const Duration(seconds: 30);
    PageLoader.maxRetries = 1;
    PageLoader.httpCacheDirOverride = null;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
  });

  group('CIDR NO_PROXY', () {
    test('matches IPv4 and IPv6 CIDR blocks', () {
      final rules = parseNoProxyRules(
        '10.0.0.0/8, 192.168.0.0/16, fd00::/8, 2001:db8::/32',
      );
      expect(rules.length, 4);
      expect(rules.every((r) => r.isCidr), isTrue);

      expect(
        shouldBypassProxy('10.0.0.0/8', Uri.parse('http://10.1.2.3/')),
        isTrue,
      );
      expect(
        shouldBypassProxy('10.0.0.0/8', Uri.parse('http://11.0.0.1/')),
        isFalse,
      );
      expect(
        shouldBypassProxy(
            '192.168.0.0/16', Uri.parse('http://192.168.1.5:8080/')),
        isTrue,
      );
      expect(
        shouldBypassProxy('192.168.0.0/16', Uri.parse('http://192.169.0.1/')),
        isFalse,
      );
      expect(
        shouldBypassProxy('fd00::/8', Uri.parse('http://[fd12::1]:8080/')),
        isTrue,
      );
      expect(
        shouldBypassProxy('fd00::/8', Uri.parse('http://[fe80::1]/')),
        isFalse,
      );
      expect(
        shouldBypassProxy(
            '2001:db8::/32', Uri.parse('http://[2001:db8:1::5]/')),
        isTrue,
      );
      expect(
        shouldBypassProxy('2001:db8::/32', Uri.parse('http://[2001:db9::1]/')),
        isFalse,
      );
      // Prefix boundaries (non-byte-aligned /25).
      expect(
        shouldBypassProxy('192.168.1.0/25', Uri.parse('http://192.168.1.127/')),
        isTrue,
      );
      expect(
        shouldBypassProxy('192.168.1.0/25', Uri.parse('http://192.168.1.128/')),
        isFalse,
      );
      // IPv4 CIDR must not match IPv6 or vice versa.
      expect(
        shouldBypassProxy('10.0.0.0/8', Uri.parse('http://[fd00::1]/')),
        isFalse,
      );
      // Malformed CIDR entries are ignored.
      expect(parseNoProxyRules('10.0.0.0/33, not-an-ip/8, /8, 10.0.0.0/'),
          isEmpty);
    });

    test('ProxyConfig.findProxy honors CIDR NO_PROXY', () {
      final config = ProxyConfig(
        httpProxy: 'http://proxy.local:8080',
        noProxy: '10.0.0.0/8, fd00::/8',
      );
      expect(config.findProxy(Uri.parse('http://10.20.30.40/x')), 'DIRECT');
      expect(config.findProxy(Uri.parse('http://[fd00::5]/x')), 'DIRECT');
      expect(config.findProxy(Uri.parse('http://93.184.216.34/x')),
          'PROXY proxy.local:8080');
      expect(
        config.findProxy(Uri.parse('http://[2001:4860:4860::8888]/x')),
        'PROXY proxy.local:8080',
      );
    });
  });

  group('SOCKS5 graceful handling', () {
    test('reports unsupported SOCKS proxies and falls back to DIRECT', () {
      final cfg = ProxyConfig(allProxy: 'socks5://127.0.0.1:1080');
      expect(cfg.socksProxyConfigured, isTrue);
      expect(cfg.unsupportedSocks, ['socks5://127.0.0.1:1080']);
      expect(cfg.endpointFor(Uri.parse('https://example.test/')), isNull);
      expect(cfg.findProxy(Uri.parse('https://example.test/')), 'DIRECT');
      expect(cfg.findProxy(Uri.parse('http://example.test/')), 'DIRECT');

      final envCfg = ProxyConfig.fromEnvironment(environment: {
        'HTTPS_PROXY': 'socks5h://proxy.local:1080',
      });
      expect(envCfg.socksProxyConfigured, isTrue);
      expect(envCfg.unsupportedSocks, ['socks5h://proxy.local:1080']);
      expect(envCfg.findProxy(Uri.parse('https://example.test/')), 'DIRECT');

      final httpCfg = ProxyConfig(httpProxy: 'http://proxy.local:8080');
      expect(httpCfg.socksProxyConfigured, isFalse);
      expect(httpCfg.unsupportedSocks, isEmpty);
      expect(httpCfg.findProxy(Uri.parse('http://example.test/')),
          'PROXY proxy.local:8080');
    });
  });

  group('Retry / backoff', () {
    test('retries idempotent GET on 503 and succeeds, POST is not retried',
        () async {
      PageLoader.maxRetries = 2;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      var cssHits = 0;
      var postHits = 0;
      server.listen((req) async {
        final path = req.uri.path;
        final res = req.response;
        if (path == '/flaky.css') {
          cssHits++;
          if (cssHits <= 1) {
            res.statusCode = 503;
            res.write('busy');
          } else {
            res.headers.contentType = ContentType('text', 'css');
            res.headers.set('Cache-Control', 'no-store');
            res.write('.ok { color: #123456; }');
          }
        } else if (path == '/page.html') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><link rel="stylesheet" '
              'href="/flaky.css"></head><body>retry</body></html>');
        } else if (path == '/post') {
          postHits++;
          res.statusCode = 503;
          res.write('busy');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      final loaded = await PageLoader.fetch(engine, '$base/page.html');
      expect(loaded.css, contains('#123456'));
      expect(cssHits, 2, reason: '503 subresource should be retried once');

      final post = await PageLoader.send(
        engine,
        '$base/post',
        method: 'POST',
        body: 'a=1',
      );
      expect(post.status, 503);
      expect(postHits, 1, reason: 'POST must never be retried');
    });

    test('retries GET fetchResource after 502 and respects maxRetries', () async {
      PageLoader.maxRetries = 1;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      var okHits = 0;
      var alwaysHits = 0;
      server.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/ok.png') {
          okHits++;
          if (okHits == 1) {
            res.statusCode = 502;
          } else {
            res.headers.contentType = ContentType('image', 'png');
            res.add([137, 80, 78, 71]);
          }
        } else if (req.uri.path == '/down.png') {
          alwaysHits++;
          res.statusCode = 503;
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final bytes = await PageLoader.fetchResource(engine, '$base/ok.png');
      expect(bytes, [137, 80, 78, 71]);
      expect(okHits, 2);

      final down = await PageLoader.fetchResource(engine, '$base/down.png');
      expect(down, isNull);
      expect(alwaysHits, 2, reason: 'initial request plus one retry');
    });
  });

  group('Disk cache integrity', () {
    test('corrupt, truncated or missing cache files are deleted and refetched',
        () async {
      final temp = await Directory.systemTemp.createTemp('rb_cache_integrity_');
      PageLoader.httpCacheDirOverride = temp.path;
      PageLoader.clearHttpCache();
      addTearDown(() async {
        PageLoader.clearHttpCache();
        PageLoader.httpCacheDirOverride = null;
        try {
          await temp.delete(recursive: true);
        } catch (_) {}
      });

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      var cssHits = 0;
      server.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/cached.css') {
          cssHits++;
          res.headers.set('Cache-Control', 'max-age=300');
          res.headers.contentType = ContentType('text', 'css');
          res.write('.cached { color: #112233; }');
        } else if (req.uri.path == '/page.html') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><link rel="stylesheet" '
              'href="/cached.css"></head><body>cache</body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      final first = await PageLoader.fetch(engine, '$base/page.html');
      expect(first.css, contains('#112233'));
      expect(cssHits, 1);

      File findCacheFile(String suffix) => temp
          .listSync()
          .whereType<File>()
          .firstWhere((f) =>
              RegExp(r'[0-9a-f]{16}\.(json|bin)$').hasMatch(f.path) &&
              f.path.endsWith(suffix));

      // 1. Truncated/extended body must not match metadata size.
      final bin = findCacheFile('.bin');
      final original = await bin.readAsBytes();
      await bin.writeAsBytes([...original, 1, 2, 3]);
      PageLoader.clearHttpCache(disk: false);
      final second = await PageLoader.fetch(engine, '$base/page.html');
      expect(second.css, contains('#112233'));
      expect(cssHits, 2, reason: 'size mismatch should force a refetch');

      // 2. Corrupt JSON metadata must be ignored/deleted and refetched.
      final jsonFile = findCacheFile('.json');
      await jsonFile.writeAsString('{not valid json');
      PageLoader.clearHttpCache(disk: false);
      final third = await PageLoader.fetch(engine, '$base/page.html');
      expect(third.css, contains('#112233'));
      expect(cssHits, 3, reason: 'corrupt metadata should force a refetch');

      // 3. Missing body file must be ignored/deleted and refetched.
      final bin2 = findCacheFile('.bin');
      await bin2.delete();
      PageLoader.clearHttpCache(disk: false);
      final fourth = await PageLoader.fetch(engine, '$base/page.html');
      expect(fourth.css, contains('#112233'));
      expect(cssHits, 4, reason: 'missing body should force a refetch');

      // Cache should be healthy again after refetching.
      PageLoader.clearHttpCache(disk: false);
      final fifth = await PageLoader.fetch(engine, '$base/page.html');
      expect(fifth.css, contains('#112233'));
      expect(cssHits, 4, reason: 'repaired disk cache should be reused');
    });
  });

  group('Cookie context FFI', () {
    test('cookieHeaderCtx/partitioned/details honor HttpOnly, SameSite, CHIPS',
        () {
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      const url = 'https://example.test/';
      engine.addCookie(url, 'strict=1; Path=/; SameSite=Strict; HttpOnly');
      engine.addCookie(url, 'lax=1; Path=/; SameSite=Lax');
      engine.addCookie(url, 'none=1; Path=/; SameSite=None; Secure');
      engine.addCookie(url, 'part=1; Path=/; Secure; Partitioned');

      final crossSub = engine.cookieHeaderCtx(
        url,
        site: 'cross-site',
        topLevel: false,
      );
      expect(crossSub, isNot(contains('strict=1')));
      expect(crossSub, isNot(contains('lax=1')));
      expect(crossSub, contains('none=1'));
      expect(crossSub, isNot(contains('part=1')));

      final crossTop = engine.cookieHeaderCtx(
        url,
        site: 'cross-site',
        topLevel: true,
      );
      expect(crossTop, isNot(contains('strict=1')));
      expect(crossTop, contains('lax=1'));
      expect(crossTop, contains('none=1'));

      final sameTop = engine.cookieHeaderCtx(
        url,
        site: 'same-site',
        topLevel: true,
      );
      expect(sameTop, contains('strict=1'));
      expect(sameTop, contains('lax=1'));
      expect(sameTop, isNot(contains('part=1')));

      final partitioned = engine.cookieHeaderPartitioned(
        url,
        site: 'same-site',
        topLevel: true,
        partitionKey: 'https://top.test',
      );
      expect(partitioned, contains('part=1'));
      expect(partitioned, contains('strict=1'));

      final noKey = engine.cookieHeaderPartitioned(
        url,
        site: 'same-site',
        topLevel: true,
      );
      expect(noKey, isNot(contains('part=1')));

      final details =
          (jsonDecode(engine.cookieDetailsJson()) as List).cast<Map>();
      expect(
        details.any((c) =>
            c['name'] == 'strict' &&
            c['httpOnly'] == true &&
            c['sameSite'] == 'Strict'),
        isTrue,
      );
      expect(
        details.any((c) => c['name'] == 'part' && c['partitioned'] == true),
        isTrue,
      );
    });

    test('send() uses pageUrl for cross-site cookie context', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      final seenCookies = <String?>[];
      server.listen((req) async {
        seenCookies.add(req.headers.value('cookie'));
        req.response.headers.set('Access-Control-Allow-Origin', '*');
        req.response.headers.contentType = ContentType.text;
        req.response.write('ok');
        await req.response.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      engine.addCookie('$base/', 'strict=1; Path=/; SameSite=Strict');
      engine.addCookie('$base/', 'plain=1; Path=/');

      final sameSite = await PageLoader.send(
        engine,
        '$base/cookie',
        pageUrl: '$base/page',
      );
      expect(sameSite.status, 200);
      expect(seenCookies.last, contains('strict=1'));
      expect(seenCookies.last, contains('plain=1'));

      final crossSite = await PageLoader.send(
        engine,
        '$base/cookie',
        pageUrl: 'http://other.test/page',
      );
      expect(crossSite.status, 200);
      expect(seenCookies.last ?? '', isNot(contains('strict=1')));
      expect(seenCookies.last ?? '', isNot(contains('plain=1')));
    });

    test('setActivePageContext tracks page URL and derived partition key', () {
      PageLoader.setActivePageContext('https://www.example.test/page');
      expect(PageLoader.activePageUrlForTest, 'https://www.example.test/page');
      expect(
          PageLoader.activePagePartitionKeyForTest, 'https://example.test');

      PageLoader.setActivePageContext(
        'https://app.example.test/frame',
        partitionKey: 'https://top.test',
      );
      expect(PageLoader.activePagePartitionKeyForTest, 'https://top.test');

      PageLoader.setActivePageContext('http://127.0.0.1:8080/');
      expect(
          PageLoader.activePagePartitionKeyForTest, 'http://127.0.0.1');

      PageLoader.setActivePageContext(null);
      expect(PageLoader.activePageUrlForTest, isNull);
      expect(PageLoader.activePagePartitionKeyForTest, isNull);
    });
  });
}

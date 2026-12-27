import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/security.dart';

void main() {
  setUp(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache();
  });
  tearDown(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache();
  });

  group('CSP parsing and enforcement', () {
    final page = Uri.parse('https://app.example/page');

    test('default-src fallback, self, wildcard, scheme and host sources', () {
      final policy = CspPolicy.parseHeader(
        "default-src 'self'; "
        "img-src *; "
        "connect-src https://api.example:8443; "
        "script-src https: *.cdn.test:8443 example.com",
        documentUri: page,
      )!;
      expect(policy.allows('https://app.example/a.css', 'style'), isTrue);
      expect(policy.allows('https://other.example/a.css', 'style'), isFalse);
      expect(policy.allows('https://anything.test/a.png', 'image'), isTrue);
      expect(policy.allows('https://api.example:8443/x', 'connect'), isTrue);
      expect(policy.allows('https://api.example/x', 'connect'), isFalse);
      expect(policy.allows('https://anything.test/a.js', 'script'), isTrue);
      expect(policy.allows('https://sub.cdn.test:8443/a.js', 'script'),
          isTrue);
      expect(policy.allows('http://cdn.test/a.js', 'script'), isFalse);
      expect(policy.allows('http://example.com/a.js', 'script'), isTrue);
      expect(policy.allows('http://example.com:9443/a.js', 'script'),
          isFalse);

      final portPolicy = CspPolicy.parseHeader(
        'script-src https://api.example:8443 *.cdn.test',
        documentUri: page,
      )!;
      expect(portPolicy.allows('https://api.example:8443/a.js', 'script'),
          isTrue);
      expect(portPolicy.allows('https://api.example/a.js', 'script'), isFalse);
      expect(portPolicy.allows('https://sub.cdn.test/a.js', 'script'), isTrue);
      expect(portPolicy.allows('https://sub.cdn.test:8443/a.js', 'script'),
          isFalse);
      expect(portPolicy.allows('https://cdn.test/a.js', 'script'), isFalse);

      final selfOnly = CspPolicy.parseHeader(
        "script-src 'self'; style-src 'none'",
        documentUri: page,
      )!;
      expect(selfOnly.allows('https://app.example:443/m.js', 'module'),
          isTrue);
      expect(selfOnly.allows('https://evil.example/m.js', 'module'), isFalse);
      expect(selfOnly.allows('https://app.example/a.css', 'stylesheet'),
          isFalse);
      // style-src is present, so default-src fallback is not used, but
      // script/style governed explicitly; image has neither -> allowed.
      expect(selfOnly.allows('https://evil.example/a.png', 'image'), isTrue);
    });

    test('missing policy, absent directives and combined policies', () {
      expect(CspPolicy.parseHeader(null), isNull);
      expect(CspPolicy.parseHeader('   '), isNull);
      expect(
        CspPolicy.parseHeader("frame-ancestors 'none'", documentUri: page),
        isNull,
      );

      final noDefault = CspPolicy.parseHeader(
        "img-src 'none'",
        documentUri: page,
      )!;
      expect(noDefault.allows('https://evil.example/a.js', 'script'), isTrue);
      expect(noDefault.allows('https://app.example/a.png', 'image'), isFalse);

      final header = CspPolicy.parseHeader(
        "default-src *",
        documentUri: page,
      );
      final meta = CspPolicy.parseHeader(
        "script-src 'self'",
        documentUri: page,
      );
      final combined = CspPolicy.combine([header, meta], documentUri: page)!;
      expect(combined.allows('https://app.example/a.js', 'script'), isTrue);
      expect(combined.allows('https://cdn.example/a.js', 'script'), isFalse);
      expect(combined.allows('https://cdn.example/a.css', 'style'), isTrue);
    });

    test('meta http-equiv CSP extraction', () {
      const html = '<html><head>'
          '<meta http-equiv="Content-Security-Policy" '
          'content="default-src \'self\'; img-src *">'
          '</head><body></body></html>';
      final policy = CspPolicy.fromHtmlMeta(html, documentUri: page)!;
      expect(policy.allows('https://app.example/a.js', 'script'), isTrue);
      expect(policy.allows('https://cdn.example/a.js', 'script'), isFalse);
      expect(policy.allows('https://cdn.example/a.png', 'image'), isTrue);
    });
  });

  group('mixed content', () {
    test('blocks http subresources from https pages only', () {
      expect(
        isMixedContentBlocked(
          'https://secure.example/page',
          'http://cdn.example/app.js',
        ),
        isTrue,
      );
      expect(
        isMixedContentBlocked(
          'https://secure.example/page',
          'http://cdn.example/style.css',
        ),
        isTrue,
      );
      expect(
        isMixedContentBlocked(
          'https://secure.example/page',
          'https://cdn.example/app.js',
        ),
        isFalse,
      );
      expect(
        isMixedContentBlocked(
          'http://plain.example/page',
          'http://cdn.example/app.js',
        ),
        isFalse,
      );
      expect(
        isMixedContentBlocked(
          'http://plain.example/page',
          'https://cdn.example/app.js',
        ),
        isFalse,
      );
      expect(
        mixedContentBlockReason(
          'https://secure.example/page',
          'http://cdn.example/x',
        ),
        isNotNull,
      );
    });
  });

  group('HSTS', () {
    test('parses Strict-Transport-Security headers', () {
      final policy = parseHstsHeader('max-age=31536000; includeSubDomains');
      expect(policy, isNotNull);
      expect(policy!.maxAgeSeconds, 31536000);
      expect(policy.includeSubDomains, isTrue);
      expect(parseHstsHeader('max-age=0'), isNull);
      expect(parseHstsHeader('max-age=-5'), isNull);
      expect(parseHstsHeader('includeSubDomains'), isNull);
      expect(parseHstsHeader(null), isNull);
      expect(HstsPolicy.parse('MAX-AGE=60')!.maxAgeSeconds, 60);
    });

    test('store upgrades known hosts, subdomains and expires entries', () {
      final store = HstsStore();
      final now = DateTime.utc(2026, 1, 1);
      final policy = parseHstsHeader('max-age=3600; includeSubDomains')!;
      store.record('Example.COM', policy, now: now);
      expect(store.shouldUpgrade('http://example.com/a', now: now), isTrue);
      expect(store.shouldUpgrade('http://cdn.example.com/a', now: now), isTrue);
      expect(store.shouldUpgrade('http://notexample.com/a', now: now), isFalse);
      expect(store.shouldUpgrade('https://example.com/a', now: now), isFalse);
      expect(store.upgradeUrl('http://example.com/a?x=1', now: now),
          'https://example.com/a?x=1');
      expect(
        store.shouldUpgrade(
          'http://example.com/a',
          now: now.add(const Duration(hours: 2)),
        ),
        isFalse,
      );

      final noSubdomains = HstsStore();
      noSubdomains.record(
        'example.com',
        parseHstsHeader('max-age=60')!,
        now: now,
      );
      expect(noSubdomains.shouldUpgrade('http://example.com', now: now),
          isTrue);
      expect(noSubdomains.shouldUpgrade('http://sub.example.com', now: now),
          isFalse);
    });

    test('PageLoader maintains an HSTS host store', () {
      PageLoader.recordHstsHeader(
        'hsts.test',
        'max-age=120; includeSubDomains',
      );
      expect(PageLoader.isHstsHostKnown('hsts.test'), isTrue);
      expect(PageLoader.isHstsHostKnown('cdn.hsts.test'), isTrue);
      expect(
        PageLoader.hstsUpgradeUrl('http://cdn.hsts.test/path'),
        'https://cdn.hsts.test/path',
      );
      PageLoader.recordHstsHeader('hsts.test', 'max-age=0');
      expect(PageLoader.isHstsHostKnown('hsts.test'), isFalse);
    });
  });

  group('CORS', () {
    const pageOrigin = 'https://app.example';
    const targetOrigin = 'https://api.example';

    test('same-origin and wildcard/exact origin responses', () {
      expect(corsAllows({}, pageOrigin, pageOrigin), isTrue);
      expect(corsBlockReason({}, targetOrigin, pageOrigin), isNotNull);
      expect(corsAllows({}, targetOrigin, pageOrigin), isFalse);
      expect(
        corsAllows(
          {'access-control-allow-origin': '*'},
          targetOrigin,
          pageOrigin,
        ),
        isTrue,
      );
      expect(
        corsAllows(
          {'Access-Control-Allow-Origin': pageOrigin},
          targetOrigin,
          pageOrigin,
        ),
        isTrue,
      );
      expect(
        corsAllows(
          {'access-control-allow-origin': 'https://evil.example'},
          targetOrigin,
          pageOrigin,
        ),
        isFalse,
      );
    });

    test('credentials disallow wildcard and require allow-credentials', () {
      expect(
        corsAllows(
          {'access-control-allow-origin': '*'},
          targetOrigin,
          pageOrigin,
          credentials: true,
        ),
        isFalse,
      );
      expect(
        corsAllows(
          {'access-control-allow-origin': pageOrigin},
          targetOrigin,
          pageOrigin,
          credentials: true,
        ),
        isFalse,
      );
      expect(
        corsAllows(
          {
            'access-control-allow-origin': pageOrigin,
            'access-control-allow-credentials': 'true',
          },
          targetOrigin,
          pageOrigin,
          credentials: true,
        ),
        isTrue,
      );
      expect(
        corsAllows(
          {
            'access-control-allow-origin': '*',
            'access-control-allow-credentials': 'true',
          },
          targetOrigin,
          pageOrigin,
          credentials: true,
        ),
        isFalse,
      );
    });
  });

  group('PageLoader integration', () {
    test('CSP header/meta blocks external script, CSS, module, image and fetch',
        () async {
      final extHits = <String>[];
      final extServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => extServer.close(force: true));
      extServer.listen((req) async {
        extHits.add(req.uri.path);
        final res = req.response;
        if (req.uri.path == '/ext.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.externalCspRan = true;');
        } else if (req.uri.path == '/ext-mod.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.externalModuleRan = true;');
        } else if (req.uri.path == '/ext.css') {
          res.headers.contentType = ContentType('text', 'css');
          res.write('body { color: red; }');
        } else if (req.uri.path == '/ext.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add([137, 80, 78, 71]);
        } else if (req.uri.path == '/ext.json') {
          res.headers.contentType = ContentType.json;
          res.write('{"ext":true}');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final extBase = 'http://127.0.0.1:${extServer.port}';

      final mainServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => mainServer.close(force: true));
      mainServer.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/ok.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.sameOriginRan = 7;');
        } else if (req.uri.path == '/ok.css') {
          res.headers.contentType = ContentType('text', 'css');
          res.write('.ok { color: #123456; }');
        } else if (req.uri.path == '/img.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add([137, 80, 78, 71]);
        } else if (req.uri.path == '/data.json') {
          res.headers.contentType = ContentType.json;
          res.write('{"ok":true}');
        } else if (req.uri.path == '/csp') {
          res.headers.set(
            'Content-Security-Policy',
            "default-src 'self'; script-src 'self'; style-src 'self'; "
            "img-src 'self'; connect-src 'self'",
          );
          res.headers.contentType = ContentType.html;
          res.write(
            '<html><head><title>CSP</title>'
            '<link rel="stylesheet" href="/ok.css">'
            '<link rel="stylesheet" href="$extBase/ext.css">'
            '</head><body><h1>CSP page</h1>'
            '<script src="/ok.js"></script>'
            '<script src="$extBase/ext.js"></script>'
            '<script type="module" src="$extBase/ext-mod.js"></script>'
            '</body></html>',
          );
        } else if (req.uri.path == '/meta') {
          res.headers.contentType = ContentType.html;
          res.write(
            '<html><head>'
            '<meta http-equiv="Content-Security-Policy" '
            'content="script-src \'self\'">'
            '</head><body>'
            '<script src="/ok.js"></script>'
            '<script src="$extBase/ext.js"></script>'
            '</body></html>',
          );
        } else if (req.uri.path == '/plain') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Plain</title></head>'
              '<body>plain</body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final base = 'http://127.0.0.1:${mainServer.port}';

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      engine.setViewport(390, 800);

      final loaded = await PageLoader.fetch(engine, '$base/csp');
      expect(loaded.title, 'CSP');
      expect(loaded.html, contains('window.sameOriginRan = 7;'));
      expect(loaded.html, isNot(contains('window.externalCspRan')));
      expect(loaded.html, isNot(contains('window.externalModuleRan')));
      expect(loaded.html, contains('<script></script>'));
      expect(loaded.css, contains('#123456'));
      expect(loaded.css, isNot(contains('color: red')));
      expect(extHits, isEmpty);

      // Same-origin image/fetch allowed; cross-origin blocked by active CSP.
      expect(
        await PageLoader.fetchResource(engine, '$base/img.png', kind: 'image'),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(engine, '$extBase/ext.png',
            kind: 'image'),
        isNull,
      );
      final sameData = await PageLoader.send(engine, '$base/data.json');
      expect(sameData.status, 200);
      expect(sameData.body, contains('"ok":true'));
      final extData = await PageLoader.send(engine, '$extBase/ext.json');
      expect(extData.status, 403);
      expect(extData.body, contains('CSP'));
      expect(extHits, isEmpty);

      // Meta CSP blocks the external script while allowing same-origin.
      final meta = await PageLoader.fetch(engine, '$base/meta');
      expect(meta.html, contains('window.sameOriginRan = 7;'));
      expect(meta.html, isNot(contains('window.externalCspRan')));
      expect(extHits, isEmpty);

      // A document without CSP clears the active policy.
      await PageLoader.fetch(engine, '$base/plain');
      expect(
        await PageLoader.fetchResource(engine, '$extBase/ext.png',
            kind: 'image'),
        isNotNull,
      );
      expect(extHits, contains('/ext.png'));
    });

    test('blocks mixed content fetchResource and send without network I/O',
        () async {
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits++;
        final res = req.response;
        if (req.uri.path == '/img.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add([137, 80, 78, 71]);
        } else if (req.uri.path == '/data.json') {
          res.headers.contentType = ContentType.json;
          res.write('{"ok":true}');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      final blockedImg = await PageLoader.fetchResource(
        engine,
        '$base/img.png',
        kind: 'image',
        referer: 'https://secure.example/page',
      );
      expect(blockedImg, isNull);
      final blockedSend = await PageLoader.send(
        engine,
        '$base/data.json',
        pageUrl: 'https://secure.example/page',
      );
      expect(blockedSend.status, 403);
      expect(blockedSend.body.toLowerCase(), contains('mixed'));
      expect(hits, 0);

      final allowedImg = await PageLoader.fetchResource(
        engine,
        '$base/img.png',
        kind: 'image',
        referer: 'http://plain.example/page',
      );
      expect(allowedImg, isNotNull);
      expect(hits, 1);
    });

    test('send enforces CORS on cross-origin responses', () async {
      final pageServer =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => pageServer.close(force: true));
      pageServer.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/page') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Page</title></head><body>ok</body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final pageBase = 'http://127.0.0.1:${pageServer.port}';

      final apiServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => apiServer.close(force: true));
      apiServer.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/no-cors') {
          res.headers.contentType = ContentType.json;
          res.write('{"secret":true}');
        } else if (req.uri.path == '/allowed') {
          res.headers.set('Access-Control-Allow-Origin', pageBase);
          res.headers.contentType = ContentType.json;
          res.write('{"allowed":true}');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final apiBase = 'http://127.0.0.1:${apiServer.port}';

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      await PageLoader.fetch(engine, '$pageBase/page');

      final blocked = await PageLoader.send(engine, '$apiBase/no-cors');
      expect(blocked.status, 403);
      expect(blocked.body, contains('CORS'));
      final allowed = await PageLoader.send(engine, '$apiBase/allowed');
      expect(allowed.status, 200);
      expect(allowed.body, contains('"allowed":true'));
    });
  });
}

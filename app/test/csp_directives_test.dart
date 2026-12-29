import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/integrity.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/security.dart';

void main() {
  final page = Uri.parse('https://app.example/dir/page');

  setUp(() {
    PageLoader.clearSecurityState();
    PageLoader.closeHttpClients();
  });
  tearDown(() {
    PageLoader.clearSecurityState();
    PageLoader.closeHttpClients();
  });

  group('CSP directive coverage', () {
    test('parses and enforces frame/child/worker/manifest/font/media/object',
        () {
      final policy = CspPolicy.parseHeader(
        "default-src 'self'; "
        "frame-src https://frames.example:8443/embed/ https://alt-frame.example; "
        "child-src 'none'; "
        "worker-src https://workers.example/w/; "
        "manifest-src 'self'; "
        "font-src https://fonts.example; "
        "media-src https://media.example:8443 media: data:; "
        "object-src 'none'; "
        "report-uri /csp-report https://report.example/r; "
        "report-to csp-endpoint",
        documentUri: page,
      )!;

      expect(policy.hasDirective('frame-src'), isTrue);
      expect(policy.hasDirective('worker-src'), isTrue);
      expect(policy.hasDirective('report-to'), isTrue);
      expect(
        policy.directiveNames,
        containsAll(<String>[
          'frame-src',
          'child-src',
          'worker-src',
          'manifest-src',
          'font-src',
          'media-src',
          'object-src',
          'report-uri',
          'report-to',
        ]),
      );
      expect(
        policy.reportUris,
        ['/csp-report', 'https://report.example/r'],
      );
      expect(policy.reportToGroups, ['csp-endpoint']);

      // frame-src with host, port and path prefix.
      expect(
        policy.allows('https://frames.example:8443/embed/a', 'frame'),
        isTrue,
      );
      expect(
        policy.allows('https://frames.example:8443/embed/a', 'iframe'),
        isTrue,
      );
      expect(
        policy.allows('https://frames.example:8443/other', 'frame'),
        isFalse,
      );
      expect(policy.allows('https://frames.example/embed/a', 'frame'),
          isFalse);
      expect(policy.allows('https://evil.example/embed/a', 'frame'), isFalse);
      expect(policy.allows('https://alt-frame.example/x', 'frame'), isTrue);

      // child-src is explicitly 'none'; it is also the frame-src fallback
      // when frame-src itself is absent.
      expect(policy.allows('https://alt-frame.example/x', 'child'), isFalse);
      final childOnly = CspPolicy.parseHeader(
        "default-src 'none'; child-src https://child.example/",
        documentUri: page,
      )!;
      expect(childOnly.allows('https://child.example/f', 'frame'), isTrue);
      expect(childOnly.allows('https://other.example/f', 'frame'), isFalse);
      expect(childOnly.allows('https://child.example/x', 'image'), isFalse);

      // worker-src path/port.
      expect(
        policy.allows('https://workers.example/w/a.js', 'worker'),
        isTrue,
      );
      expect(
        policy.allows('https://workers.example/other.js', 'worker'),
        isFalse,
      );
      expect(
        policy.allows('https://evil.example/w/a.js', 'worker'),
        isFalse,
      );

      // worker-src falls back to child-src then script-src then default-src.
      final workerFallback = CspPolicy.parseHeader(
        "default-src 'none'; script-src https://scripts.example;",
        documentUri: page,
      )!;
      expect(
        workerFallback.allows('https://scripts.example/w.js', 'worker'),
        isTrue,
      );
      expect(
        workerFallback.allows('https://evil.example/w.js', 'worker'),
        isFalse,
      );

      expect(policy.allows('https://app.example/app.webmanifest', 'manifest'),
          isTrue);
      expect(policy.allows('https://evil.example/app.webmanifest', 'manifest'),
          isFalse);

      expect(policy.allows('https://fonts.example/f.woff2', 'font'), isTrue);
      expect(policy.allows('https://fonts.example:8443/f.woff2', 'font'),
          isFalse);
      expect(policy.allows('https://evil.example/f.woff2', 'font'), isFalse);

      expect(
        policy.allows('https://media.example:8443/v.mp4', 'media'),
        isTrue,
      );
      expect(
        policy.allows('https://media.example:8443/v.mp4', 'video'),
        isTrue,
      );
      expect(
        policy.allows('data:audio/mpeg;base64,AAAA', 'audio'),
        isTrue,
      );
      expect(policy.allows('https://evil.example/v.mp4', 'media'), isFalse);

      expect(policy.allows('https://app.example/movie.swf', 'object'), isFalse);
      expect(policy.allows('https://app.example/movie.swf', 'embed'), isFalse);

      // Scheme/host/port/wildcard matching for new directives.
      final wildcard = CspPolicy.parseHeader(
        'font-src https:; media-src *; manifest-src *.cdn.example:8443 data:',
        documentUri: page,
      )!;
      expect(wildcard.allows('https://any.example/f.woff', 'font'), isTrue);
      expect(wildcard.allows('http://any.example/f.woff', 'font'), isFalse);
      expect(wildcard.allows('https://any.example/v.mp4', 'media'), isTrue);
      expect(
        wildcard.allows('https://sub.cdn.example:8443/m.json', 'manifest'),
        isTrue,
      );
      expect(
        wildcard.allows('https://cdn.example:8443/m.json', 'manifest'),
        isFalse,
      );
    });

    test('base-uri and form-action do not fall back to default-src', () {
      final policy = CspPolicy.parseHeader(
        "default-src 'self'; base-uri 'self'; "
        "form-action 'self' https://forms.example/submit",
        documentUri: page,
      )!;
      expect(policy.allowsBaseUri('https://app.example/base/', documentUri: page),
          isTrue);
      expect(policy.allowsBaseUri('https://evil.example/', documentUri: page),
          isFalse);
      expect(
        policy.allows('https://app.example/', 'base-uri', documentUri: page),
        isTrue,
      );
      expect(
        policy.allows('https://evil.example/', 'base-uri', documentUri: page),
        isFalse,
      );

      expect(
        policy.allowsFormAction('https://app.example/action', documentUri: page),
        isTrue,
      );
      expect(
        policy.allowsFormAction(
          'https://forms.example/submit',
          documentUri: page,
        ),
        isTrue,
      );
      expect(
        policy.allowsFormAction(
          'https://forms.example/other',
          documentUri: page,
        ),
        isFalse,
      );
      expect(
        policy.allowsFormAction('https://evil.example/x', documentUri: page),
        isFalse,
      );

      final defaultOnly = CspPolicy.parseHeader(
        "default-src 'none'",
        documentUri: page,
      )!;
      expect(
        defaultOnly.allowsFormAction('https://any.example/x', documentUri: page),
        isTrue,
      );
      expect(
        defaultOnly.allowsBaseUri('https://any.example/', documentUri: page),
        isTrue,
      );

      final explicitNone = CspPolicy.parseHeader(
        "default-src *; base-uri 'none'; form-action 'none'",
        documentUri: page,
      )!;
      expect(
        explicitNone.allowsBaseUri('https://app.example/', documentUri: page),
        isFalse,
      );
      expect(
        explicitNone.allowsFormAction(
          'https://app.example/action',
          documentUri: page,
        ),
        isFalse,
      );
    });

    test('frame-ancestors parsing works alongside fetch directives', () {
      final policy = CspPolicy.parseHeader(
        "default-src 'self'; frame-ancestors 'self' https://parent.example",
        documentUri: Uri.parse('https://app.example/page'),
      )!;
      expect(
        policy.allowsFrameAncestors(
          'https://parent.example/embed',
          pageUrl: 'https://app.example/page',
        ),
        isTrue,
      );
      expect(
        policy.allowsFrameAncestors(
          'https://app.example/embed',
          pageUrl: 'https://app.example/page',
        ),
        isTrue,
      );
      expect(
        policy.allowsFrameAncestors(
          'https://evil.example/embed',
          pageUrl: 'https://app.example/page',
        ),
        isFalse,
      );
      // Framing directives do not restrict subresource fetches.
      expect(policy.allows('https://app.example/a.js', 'script'), isTrue);

      final deny = CspPolicy.parseHeader(
        "default-src 'self'; frame-ancestors 'none'",
        documentUri: Uri.parse('https://app.example/page'),
      )!;
      expect(
        deny.allowsFrameAncestors(
          'https://app.example/embed',
          pageUrl: 'https://app.example/page',
        ),
        isFalse,
      );
    });

    test('host source path matching exact/prefix and nonce/hash matching', () {
      final pathPolicy = CspPolicy.parseHeader(
        'img-src https://cdn.example/assets/ https://cdn.example/exact.png',
        documentUri: page,
      )!;
      expect(pathPolicy.allows('https://cdn.example/assets/a.png', 'image'),
          isTrue);
      expect(
        pathPolicy.allows('https://cdn.example/assets/a.png?v=1', 'image'),
        isTrue,
      );
      expect(pathPolicy.allows('https://cdn.example/other/a.png', 'image'),
          isFalse);
      expect(pathPolicy.allows('https://cdn.example/exact.png', 'image'),
          isTrue);
      expect(pathPolicy.allows('https://cdn.example/exact.png?x=1', 'image'),
          isTrue);
      expect(pathPolicy.allows('https://cdn.example/exact.png/x', 'image'),
          isFalse);

      final body = utf8.encode('console.log("ok");');
      final hash = sriHashForBytes(body, 'sha256');
      final noncePolicy = CspPolicy.parseHeader(
        "script-src 'nonce-abc123' '$hash'; "
        "style-src 'nonce-style-1'",
        documentUri: page,
      )!;
      expect(
        noncePolicy.allows(
          'https://cdn.example/a.js',
          'script',
          documentUri: page,
          nonce: 'abc123',
        ),
        isTrue,
      );
      expect(
        noncePolicy.allows(
          'https://cdn.example/a.js',
          'script',
          documentUri: page,
          nonce: 'wrong',
        ),
        isFalse,
      );
      expect(
        noncePolicy.allows(
          'https://cdn.example/a.js',
          'script',
          documentUri: page,
          integrity: hash,
        ),
        isTrue,
      );
      expect(
        noncePolicy.allows(
          'https://cdn.example/a.js',
          'script',
          documentUri: page,
          contentBytes: body,
        ),
        isTrue,
      );
      expect(
        noncePolicy.allows(
          'https://cdn.example/a.css',
          'style',
          documentUri: page,
          nonce: 'style-1',
        ),
        isTrue,
      );
      expect(
        noncePolicy.allows(
          'https://cdn.example/a.css',
          'style',
          documentUri: page,
          nonce: 'nope',
        ),
        isFalse,
      );
    });

    test('meta CSP extracts newly supported directives', () {
      const html = '<html><head>'
          '<meta http-equiv="Content-Security-Policy" '
          'content="default-src \'self\'; font-src https://fonts.example; '
          'base-uri \'self\'; report-uri /meta-report">'
          '</head><body></body></html>';
      final policy = CspPolicy.fromHtmlMeta(html, documentUri: page)!;
      expect(policy.allows('https://fonts.example/a.woff2', 'font'), isTrue);
      expect(policy.allows('https://evil.example/a.woff2', 'font'), isFalse);
      expect(policy.allowsBaseUri('https://evil.example/', documentUri: page),
          isFalse);
      expect(policy.reportUris, ['/meta-report']);
    });
  });

  group('PageLoader CSP directive integration', () {
    test('base-uri blocks/permits <base href> and form-action helpers apply',
        () async {
      final ext = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => ext.close(force: true));
      final extBase = 'http://127.0.0.1:${ext.port}';
      ext.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/ext.css') {
          res.headers.contentType = ContentType('text', 'css');
          res.write('.ext { color: #aa0000; }');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final main = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => main.close(force: true));
      final mainBase = 'http://127.0.0.1:${main.port}';
      main.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/main.css') {
          res.headers.contentType = ContentType('text', 'css');
          res.write('.main { color: #001122; }');
        } else if (req.uri.path == '/blocked-base') {
          res.headers.set(
            'Content-Security-Policy',
            "default-src 'self'; base-uri 'self'; "
            "form-action 'self'; report-uri /csp-report",
          );
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Blocked base</title>'
              '<base href="$extBase/">'
              '<link rel="stylesheet" href="/ext.css">'
              '</head><body>base</body></html>');
        } else if (req.uri.path == '/allowed-base') {
          res.headers.set(
            'Content-Security-Policy',
            "default-src 'self' $extBase; base-uri $extBase; "
            "form-action 'self' $extBase",
          );
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Allowed base</title>'
              '<base href="$extBase/">'
              '<link rel="stylesheet" href="/ext.css">'
              '</head><body>base</body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      engine.setViewport(390, 800);

      final blocked = await PageLoader.fetch(engine, '$mainBase/blocked-base');
      expect(blocked.title, 'Blocked base');
      expect(blocked.baseUrl, '$mainBase/blocked-base');
      expect(blocked.css, isNot(contains('.ext')));

      expect(
        PageLoader.activeFormActionAllows('$mainBase/submit'),
        isTrue,
      );
      expect(PageLoader.activeFormActionAllows('$extBase/submit'), isFalse);
      expect(PageLoader.activeBaseUriAllows('$extBase/'), isFalse);
      expect(PageLoader.activeBaseUriAllows('$mainBase/'), isTrue);
      expect(
        PageLoader.activeCspPolicy?.reportUris.contains('/csp-report'),
        isTrue,
      );

      final allowed = await PageLoader.fetch(engine, '$mainBase/allowed-base');
      expect(allowed.title, 'Allowed base');
      expect(allowed.baseUrl, '$extBase/');
      expect(allowed.css, contains('.ext'));
      expect(PageLoader.activeFormActionAllows('$extBase/submit'), isTrue);
      expect(PageLoader.activeBaseUriAllows('$extBase/'), isTrue);
    });

    test('enforces font/media/manifest/frame/object/worker CSP for fetches',
        () async {
      final ext = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => ext.close(force: true));
      final extHits = <String>[];
      ext.listen((req) async {
        extHits.add(req.uri.path);
        final res = req.response;
        if (req.uri.path.endsWith('.woff2')) {
          res.headers.contentType = ContentType('font', 'woff2');
          res.add([1, 2, 3]);
        } else if (req.uri.path.endsWith('.mp4')) {
          res.headers.contentType = ContentType('video', 'mp4');
          res.add([4, 5, 6]);
        } else if (req.uri.path.endsWith('.webmanifest')) {
          res.headers.contentType = ContentType.json;
          res.write('{"name":"x"}');
        } else if (req.uri.path.startsWith('/frame')) {
          res.headers.contentType = ContentType.html;
          res.write('<p>frame</p>');
        } else if (req.uri.path == '/worker.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('self.onmessage = () => {};');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final extBase = 'http://127.0.0.1:${ext.port}';

      final main = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => main.close(force: true));
      final mainBase = 'http://127.0.0.1:${main.port}';
      main.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/page') {
          res.headers.set(
            'Content-Security-Policy',
            "default-src 'self'; font-src 'self'; media-src 'self'; "
            "manifest-src 'self'; frame-src 'self'; object-src 'none'; "
            "worker-src 'self'",
          );
          res.headers.contentType = ContentType.html;
          res.write(
            '<html><head><title>CSP kinds</title></head><body>ok</body></html>',
          );
        } else if (req.uri.path == '/page-allowing-ext') {
          res.headers.set(
            'Content-Security-Policy',
            "default-src 'self' $extBase; font-src $extBase; "
            "media-src $extBase; manifest-src $extBase; "
            "frame-src $extBase; object-src $extBase; worker-src $extBase",
          );
          res.headers.contentType = ContentType.html;
          res.write(
            '<html><head><title>CSP kinds ext</title></head><body>ok</body></html>',
          );
        } else if (req.uri.path.endsWith('.woff2')) {
          res.headers.contentType = ContentType('font', 'woff2');
          res.add([7, 8, 9]);
        } else if (req.uri.path.endsWith('.mp4')) {
          res.headers.contentType = ContentType('video', 'mp4');
          res.add([10, 11, 12]);
        } else if (req.uri.path.endsWith('.webmanifest')) {
          res.headers.contentType = ContentType.json;
          res.write('{"name":"main"}');
        } else if (req.uri.path.startsWith('/frame')) {
          res.headers.contentType = ContentType.html;
          res.write('<p>main frame</p>');
        } else if (req.uri.path == '/worker.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('self.onmessage = () => {};');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      await PageLoader.fetch(engine, '$mainBase/page');

      // Same-origin allowed kinds.
      expect(
        await PageLoader.fetchResource(
          engine,
          '$mainBase/font.woff2',
          kind: 'font',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$mainBase/video.mp4',
          kind: 'media',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$mainBase/app.webmanifest',
          kind: 'manifest',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$mainBase/frame.html',
          kind: 'frame',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchWorkerScript('$mainBase/worker.js', engine: engine),
        isNotNull,
      );

      // Cross-origin blocked by the new directives before hitting the server.
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/font.woff2',
          kind: 'font',
        ),
        isNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/video.mp4',
          kind: 'media',
        ),
        isNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/app.webmanifest',
          kind: 'manifest',
        ),
        isNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/frame.html',
          kind: 'frame',
        ),
        isNull,
      );
      expect(
        await PageLoader.fetchWorkerScript('$extBase/worker.js', engine: engine),
        isNull,
      );
      // object-src 'none' blocks even same-origin.
      expect(
        await PageLoader.fetchResource(
          engine,
          '$mainBase/object.bin',
          kind: 'object',
        ),
        isNull,
      );
      expect(extHits, isEmpty);

      // With directives allowing ext, the same fetches succeed.
      await PageLoader.fetch(engine, '$mainBase/page-allowing-ext');
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/font.woff2',
          kind: 'font',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/video.mp4',
          kind: 'media',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/app.webmanifest',
          kind: 'manifest',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/frame.html',
          kind: 'frame',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchWorkerScript('$extBase/worker.js', engine: engine),
        isNotNull,
      );
      expect(extHits, containsAll(<String>[
        '/font.woff2',
        '/video.mp4',
        '/app.webmanifest',
        '/frame.html',
        '/worker.js',
      ]));
    });
  });
}


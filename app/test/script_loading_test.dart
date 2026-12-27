import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/integrity.dart';
import 'package:rust_browser/net/page_loader.dart';

Future<HttpServer> _startServer(
  Future<void> Function(HttpRequest req, Map<String, int> hits) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final hits = <String, int>{};
  server.listen((req) async {
    final key = '${req.uri.path}?${req.uri.query}';
    hits[key] = (hits[key] ?? 0) + 1;
    hits[req.uri.path] = (hits[req.uri.path] ?? 0) + 1;
    try {
      await handler(req, hits);
    } catch (_) {
      try {
        req.response.statusCode = 500;
      } catch (_) {}
    }
    try {
      await req.response.close();
    } catch (_) {}
  });
  return server;
}

void main() {
  late Directory cacheDir;

  setUpAll(() {
    cacheDir = Directory.systemTemp.createTempSync('rb_script_loading_');
    PageLoader.httpCacheDirOverride = cacheDir.path;
  });

  tearDownAll(() {
    try {
      cacheDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
  });

  tearDown(() {
    PageLoader.clearSecurityState();
  });

  test('classic, defer, async, module and inline scripts execute in order',
      () async {
    final server = await _startServer((req, hits) async {
      final res = req.response;
      switch (req.uri.path) {
        case '/a.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("a");');
          break;
        case '/defer1.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("defer1");');
          break;
        case '/defer2.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("defer2");');
          break;
        case '/async1.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("async1");');
          break;
        case '/dep.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('export const label = "dep";');
          break;
        case '/mod.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write(
              'import { label } from "./dep.js"; window.order.push("mod:" + label);');
          break;
        case '/order.html':
          res.headers.contentType = ContentType.html;
          res.write('''
<html><head><title>Order</title></head><body><div id="out">0</div>
<script>window.order = ["inline1"];</script>
<script src="/a.js?v=1#frag"></script>
<script defer src="/defer1.js"></script>
<script>window.order.push("inline2");</script>
<script async src="/async1.js"></script>
<script type="module" src="/mod.js"></script>
<script defer src="/defer2.js"></script>
<script type="module">window.order.push("inline-module");</script>
<script>window.order.push("inline3");</script>
</body></html>
''');
          break;
        default:
          res.statusCode = 404;
      }
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final page = await PageLoader.fetch(engine, '$base/order.html');
    expect(page.modules.keys, contains('$base/mod.js'));
    expect(page.modules.keys, contains('$base/dep.js'));
    expect(page.html, isNot(contains('src="/a.js')));
    for (final entry in page.modules.entries) {
      engine.addModule(entry.key, entry.value);
    }
    engine.setUrl(page.finalUrl);
    engine.loadHtml(page.html);
    expect(
      engine.jsEval('window.order.join(",")'),
      'inline1,a,inline2,inline3,defer1,mod:dep,defer2,inline-module,async1',
      reason: 'logs=${engine.jsLogs()} err=${engine.jsLastError()} '
          'html=${page.html}',
    );
  });

  test(
      'non-JS types, nomodule, empty src, bad language, 404 and escaped source are handled safely',
      () async {
    final hits = <String, int>{};
    late HttpServer server;
    final portRef = <int>[0];
    server = await _startServer((req, h) async {
      hits.addAll(h);
      final res = req.response;
      switch (req.uri.path) {
        case '/assets/app.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("app");');
          break;
        case '/assets/params.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("params");');
          break;
        case '/assets/escape.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write(
              'window.escapedSource = "</script><div id=\\"injected\\">bad</div>";'
              'window.escapeOk = true;'
              'window.order.push("escape");');
          break;
        case '/proto.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("proto");');
          break;
        case '/assets/never-template.js':
        case '/assets/never-nomodule.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write('window.order.push("should-not-run");');
          break;
        case '/assets/missing.js':
          res.statusCode = 404;
          break;
        case '/dir/page.html':
          res.headers.contentType = ContentType.html;
          res.write('''
<html><head><title>Filter</title>
<!-- <base href="/wrong-comment/"> -->
<script>var ignoredBase = "<base href=/wrong-script/>";</script>
<template><base href="/wrong-template/"></template>
<base href="/assets/">
</head><body><div id="out">0</div>
<script>window.order = [];</script>
<script type="application/json" id="cfg">{"x":1}</script>
<script type="text/template"><div id="tmpl">Template</div></script>
<script type="text/template" src="/assets/never-template.js"></script>
<script nomodule>window.order.push("nomodule-inline");</script>
<script nomodule src="/assets/never-nomodule.js"></script>
<script type="text/javascript; charset=utf-8" src="params.js"></script>
<script language="vbscript">window.order.push("vbscript");</script>
<script src="">window.order.push("empty-src");</script>
<script src="missing.js"></script>
<script src="//127.0.0.1:${portRef[0]}/proto.js"></script>
<script src="/assets/app.js?v=2#frag"></script>
<script src="escape.js"></script>
<script>window.inlineEscaped = "<\\/script>"; window.inlineEscapedOk = true; window.order.push("after");</script>
<div id="after-body">Tail</div>
</body></html>
''');
          break;
        default:
          res.statusCode = 404;
      }
    });
    portRef[0] = server.port;
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final page = await PageLoader.fetch(engine, '$base/dir/page.html');
    expect(page.baseUrl, '$base/assets/');
    expect(page.html, isNot(contains('never-nomodule.js')));
    expect(page.html, isNot(contains('empty-src"')));
    expect(page.html, contains('<script></script>'));
    expect(page.html, contains(r'<\/script>'));
    expect(page.html, contains('type="application/json"'));
    expect(hits['/assets/never-template.js'] ?? 0, 0);
    expect(hits['/assets/never-nomodule.js'] ?? 0, 0);
    expect(hits['/assets/missing.js'] ?? 0, 1);
    // Query string was preserved on the request URL (fragment stripped).
    expect(hits['/assets/app.js?v=2'], 1);

    engine.setUrl(page.finalUrl);
    engine.loadHtml(page.html);
    expect(engine.jsEval('window.order.join(",")'), 'params,proto,app,escape,after',
        reason: 'logs=${engine.jsLogs()} err=${engine.jsLastError()}');
    expect(engine.jsEval('window.escapeOk'), 'true');
    expect(engine.jsEval('window.inlineEscapedOk'), 'true');
    expect(engine.jsEval('document.getElementById("injected") === null'), 'true');
    expect(engine.jsLogs(), isNot(contains('bad')));
  });

  test('CSP blocks cross-origin script and dynamic asset fetch', () async {
    final extHits = <String, int>{};
    final extServer = await _startServer((req, hits) async {
      extHits.addAll(hits);
      final res = req.response;
      if (req.uri.path == '/ext.js' || req.uri.path == '/dyn-ext.js') {
        res.headers.contentType = ContentType('text', 'javascript');
        res.write('window.extRan = true;');
      } else {
        res.statusCode = 404;
      }
    });
    addTearDown(() => extServer.close(force: true));
    final extBase = 'http://127.0.0.1:${extServer.port}';

    final server = await _startServer((req, hits) async {
      final res = req.response;
      if (req.uri.path == '/ok.js') {
        res.headers.contentType = ContentType('text', 'javascript');
        res.write('window.sameOriginRan = true;');
      } else if (req.uri.path == '/csp.html') {
        res.headers.set(
          'Content-Security-Policy',
          "default-src 'self'; script-src 'self'",
        );
        res.headers.contentType = ContentType.html;
        res.write(
          '<html><head><title>CSP</title></head><body>'
          '<script src="/ok.js"></script>'
          '<script src="$extBase/ext.js"></script>'
          '<script type="module" src="$extBase/ext-mod.js"></script>'
          '</body></html>',
        );
      } else {
        res.statusCode = 404;
      }
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final page = await PageLoader.fetch(engine, '$base/csp.html');
    expect(page.html, contains('sameOriginRan'));
    expect(page.html, isNot(contains('extRan')));
    expect(page.html, isNot(contains('src="$extBase/ext.js"')));
    expect(extHits, isEmpty);

    engine.setUrl(page.finalUrl);
    engine.loadHtml(page.html);
    expect(engine.jsEval('window.sameOriginRan'), 'true');
    expect(engine.jsEval('typeof window.extRan'), 'undefined');

    final blocked = await PageLoader.fetchDynamicAsset(
      Uri.parse('$extBase/dyn-ext.js'),
      documentUri: Uri.parse(page.finalUrl),
      engine: engine,
    );
    expect(blocked.error, isNotNull);
    expect(blocked.error, contains('CSP'));
    expect(blocked.source, isEmpty);
    expect(extHits, isEmpty);
  });

  test('SRI mismatch skips script without breaking page', () async {
    const goodJs = 'window.goodSri = 1;';
    const badJs = 'window.badSri = 2;';
    final goodSri = sriHashForBytes(utf8.encode(goodJs), 'sha384');
    final badSri = sriHashForBytes(utf8.encode('different content'), 'sha384');
    final server = await _startServer((req, hits) async {
      final res = req.response;
      if (req.uri.path == '/good.js') {
        res.headers.contentType = ContentType('text', 'javascript');
        res.write(goodJs);
      } else if (req.uri.path == '/bad.js') {
        res.headers.contentType = ContentType('text', 'javascript');
        res.write(badJs);
      } else if (req.uri.path == '/sri.html') {
        res.headers.contentType = ContentType.html;
        res.write(
          '<html><head><title>SRI</title></head><body>'
          '<script src="/good.js" integrity="$goodSri"></script>'
          '<script src="/bad.js" integrity="$badSri"></script>'
          '<script>window.afterSri = true;</script>'
          '</body></html>',
        );
      } else {
        res.statusCode = 404;
      }
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final page = await PageLoader.fetch(engine, '$base/sri.html');
    expect(page.html, contains(goodJs));
    expect(page.html, isNot(contains(badJs)));
    expect(page.html, isNot(contains('src="/bad.js"')));
    engine.setUrl(page.finalUrl);
    engine.loadHtml(page.html);
    expect(engine.jsEval('window.goodSri'), '1');
    expect(engine.jsEval('typeof window.badSri'), 'undefined');
    expect(engine.jsEval('window.afterSri'), 'true');
  });

  test('import map scripts are parsed before modules and multiple maps merge',
      () async {
    final server = await _startServer((req, hits) async {
      final res = req.response;
      switch (req.uri.path) {
        case '/lib-a/x.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write("export const a = 'A';");
          break;
        case '/lib-b/y.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write("export const b = 'B';");
          break;
        case '/maps/main.js':
          res.headers.contentType = ContentType('text', 'javascript');
          res.write(
              "import { a } from '@a/x.js'; import { b } from '@b/y.js'; "
              "window.__maps = a + ':' + b;");
          break;
        case '/maps.html':
          res.headers.contentType = ContentType.html;
          res.write('''
<html><head><title>Maps</title>
<script type="importmap">{"imports":{"@a/":"/lib-a/","@dup/":"/first/"}}</script>
<script type="importmap">{"imports":{"@b/":"/lib-b/","@dup/":"/second/"},
"scopes":{"/maps/":{"imports":{"@scoped/":"/lib-a/"}}}}</script>
</head><body>
<script type="module" src="/maps/main.js"></script>
</body></html>
''');
          break;
        default:
          res.statusCode = 404;
      }
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    const multiMap = '<html><head>'
        '<script type="importmap">{"imports":{"@a/":"/lib-a/"}}</script>'
        '<script type="importmap">{invalid json</script>'
        '<script type="importmap">{"imports":{"@b/":"/lib-b/",'
        '"@a/":"/wrong/"}}</script>'
        '</head></html>';
    final parsedDoc =
        PageLoader.parseImportMapDocument(multiMap, '$base/maps.html');
    final imports = parsedDoc['imports'] as Map;
    expect(imports['@a/'], '$base/lib-a/');
    expect(imports['@b/'], '$base/lib-b/');

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    final page = await PageLoader.fetch(engine, '$base/maps.html');
    expect(page.modules.keys, contains('$base/maps/main.js'));
    expect(page.modules.keys, contains('$base/lib-a/x.js'));
    expect(page.modules.keys, contains('$base/lib-b/y.js'));
    expect(page.modules['$base/lib-a/x.js'], contains("a = 'A'"));
    for (final entry in page.modules.entries) {
      engine.addModule(entry.key, entry.value);
    }
    engine.setUrl(page.finalUrl);
    engine.loadHtml(page.html);
    expect(engine.jsEval('window.__maps'), 'A:B',
        reason: 'logs=${engine.jsLogs()} err=${engine.jsLastError()} '
            'html=${page.html}');
  });

  test(
      'fetchDynamicAsset supports cookies, query/hash, SRI, errors, module graph and block rules',
      () async {
    final seen = <String, String>{};
    final server = await _startServer((req, hits) async {
      final res = req.response;
      if (req.uri.path == '/dyn.js') {
        seen['cookie'] = req.headers.value('cookie') ?? '';
        seen['referer'] = req.headers.value('referer') ?? '';
        res.headers.contentType = ContentType('text', 'javascript');
        res.write('window.dyn = "ok";');
      } else if (req.uri.path == '/mod/main.js') {
        seen['moduleCookie'] = req.headers.value('cookie') ?? '';
        res.headers.contentType = ContentType('text', 'javascript');
        res.write(
            "import { value } from './dep.js'; window.__dynMod = value;");
      } else if (req.uri.path == '/mod/dep.js') {
        res.headers.contentType = ContentType('text', 'javascript');
        res.write("export const value = 'from-dep';");
      } else if (req.uri.path == '/missing-dyn.js') {
        res.statusCode = 404;
      } else if (req.uri.path == '/page.html') {
        res.headers.contentType = ContentType.html;
        res.write('<html><body><p>Page</p></body></html>');
      } else {
        res.statusCode = 404;
      }
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final pageUri = Uri.parse('$base/page.html');

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    engine.addCookie('$base/page.html', 'sid=dyn; Path=/');
    engine.addRule('*blocked-dyn.js', 'script', 'block');

    final ok = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/dyn.js?v=1#frag'),
      documentUri: pageUri,
      engine: engine,
    );
    expect(ok.error, isNull);
    expect(ok.source, contains('window.dyn = "ok"'));
    expect(ok.url, startsWith('$base/dyn.js?v=1'));
    expect(seen['cookie'], contains('sid=dyn'));
    expect(seen['referer'], '$base/page.html');

    final goodSri = sriHashForBytes(utf8.encode('window.dyn = "ok";'), 'sha384');
    final sriOk = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/dyn.js?v=1'),
      integrity: goodSri,
      documentUri: pageUri,
      engine: engine,
    );
    expect(sriOk.error, isNull);
    final sriBad = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/dyn.js?v=1'),
      integrity: sriHashForBytes(utf8.encode('other'), 'sha384'),
      documentUri: pageUri,
      engine: engine,
    );
    expect(sriBad.error, contains('integrity'));
    expect(sriBad.source, isEmpty);

    final missing = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/missing-dyn.js'),
      documentUri: pageUri,
      engine: engine,
    );
    expect(missing.error, isNotNull);
    expect(missing.source, isEmpty);

    final blocked = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/blocked-dyn.js'),
      documentUri: pageUri,
      engine: engine,
    );
    expect(blocked.error, contains('blocked'));

    final moduleRes = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/mod/main.js'),
      module: true,
      documentUri: pageUri,
      engine: engine,
    );
    expect(moduleRes.error, isNull, reason: 'err=${moduleRes.error}');
    expect(moduleRes.source, contains('./dep.js'));
    expect(moduleRes.url, '$base/mod/main.js');
    expect(seen['moduleCookie'], contains('sid=dyn'));

    final moduleSriBad = await PageLoader.fetchDynamicAsset(
      Uri.parse('$base/mod/main.js'),
      module: true,
      integrity: sriHashForBytes(utf8.encode('other'), 'sha384'),
      documentUri: pageUri,
      engine: engine,
    );
    expect(moduleSriBad.error, contains('integrity'));

    await PageLoader.fetch(engine, '$base/page.html');
    engine.setUrl(pageUri.toString());
    engine.loadHtml(
      '<html><body><div id="out">0</div>'
      '<script>window.__rb_importModule(`$base/mod/main.js`);</script>'
      '</body></html>',
    );
    expect(engine.jsEval('window.__dynMod'), 'from-dep',
        reason: 'logs=${engine.jsLogs()} err=${engine.jsLastError()}');
  });
}

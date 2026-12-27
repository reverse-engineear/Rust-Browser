import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/net_config.dart';
import 'package:rust_browser/net/page_loader.dart';

void main() {
  setUp(() {
    PageLoader.proxyOverride = null;
    PageLoader.tlsStrict = true;
    PageLoader.tlsAllowBadCertHosts.clear();
    PageLoader.requestTimeout = const Duration(seconds: 30);
    PageLoader.maxRedirects = RedirectPolicy.defaultMaxRedirects;
    PageLoader.maxDocumentBytes = 25 * 1024 * 1024;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
  });

  tearDown(() {
    PageLoader.closeHttpClients();
    PageLoader.proxyOverride = null;
    PageLoader.tlsStrict = true;
    PageLoader.tlsAllowBadCertHosts.clear();
    PageLoader.requestTimeout = const Duration(seconds: 30);
    PageLoader.maxRedirects = RedirectPolicy.defaultMaxRedirects;
    PageLoader.maxDocumentBytes = 25 * 1024 * 1024;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
  });

  group('proxy parsing and NO_PROXY matching', () {
    test('parses proxy environment values and malformed inputs', () {
      final withCreds =
          parseProxyEndpoint('http://user:p%40ss@proxy.local:8080/path');
      expect(withCreds, isNotNull);
      expect(withCreds!.host, 'proxy.local');
      expect(withCreds.port, 8080);
      expect(withCreds.username, 'user');
      expect(withCreds.password, 'p@ss');
      expect(withCreds.proxyDirective, 'PROXY proxy.local:8080');
      expect(withCreds.credentials?.username, 'user');

      final bare = parseProxyEndpoint('proxy.local:3128');
      expect(bare?.host, 'proxy.local');
      expect(bare?.port, 3128);
      expect(bare?.username, isNull);

      expect(parseProxyEndpoint('proxy.local')?.port, 80);
      expect(parseProxyEndpoint('https://proxy.local')?.port, 443);
      expect(parseProxyEndpoint('[::1]:8080')?.host, '::1');
      expect(parseProxyEndpoint('[::1]:8080')?.proxyDirective,
          'PROXY [::1]:8080');

      expect(parseProxyEndpoint('socks5://proxy.local:1080'), isNull);
      expect(parseProxyEndpoint('   '), isNull);
      expect(parseProxyEndpoint(null), isNull);
      expect(parseProxyEndpoint('http://:bad'), isNull);
      expect(parseProxyEndpoint('http://proxy.local:99999'), isNull);
    });

    test('selects scheme-specific proxy with lower-case precedence and fallback',
        () {
      final config = ProxyConfig.fromEnvironment(environment: {
        'http_proxy': 'http://low-http:1',
        'HTTP_PROXY': 'http://upper-http:2',
        'HTTPS_PROXY': 'https://secure-proxy:8443',
        'ALL_PROXY': 'http://all-proxy:9',
        'NO_PROXY': 'localhost, .internal.test, 127.0.0.1:8080',
      });
      expect(config.findProxy(Uri.parse('http://public.test/')),
          'PROXY low-http:1');
      expect(config.findProxy(Uri.parse('https://public.test/')),
          'PROXY secure-proxy:8443');
      expect(config.findProxy(Uri.parse('http://localhost/')), 'DIRECT');
      expect(config.findProxy(Uri.parse('http://api.internal.test/')), 'DIRECT');
      expect(config.findProxy(Uri.parse('http://internal.test/')), 'DIRECT');
      expect(config.findProxy(Uri.parse('http://notinternal.test/')),
          'PROXY low-http:1');
      expect(config.findProxy(Uri.parse('http://127.0.0.1:8080/')), 'DIRECT');
      expect(config.findProxy(Uri.parse('http://127.0.0.1:9090/')),
          'PROXY low-http:1');

      final allOnly = ProxyConfig.fromEnvironment(environment: {
        'ALL_PROXY': 'http://all-only:3128',
      });
      expect(allOnly.findProxy(Uri.parse('http://a.test/')),
          'PROXY all-only:3128');
      expect(allOnly.findProxy(Uri.parse('https://a.test/')),
          'PROXY all-only:3128');

      final direct = ProxyConfig.fromEnvironment(environment: const {});
      expect(direct.findProxy(Uri.parse('https://a.test/')), 'DIRECT');
      expect(direct.hasProxy, isFalse);
    });

    test('NO_PROXY rules support wildcard, domain suffix, ports and IPv6', () {
      expect(parseNoProxyRules(''), isEmpty);
      expect(parseNoProxyRules('  , , '), isEmpty);

      final rules = parseNoProxyRules(
          'localhost, .example.com, *.sub.test, 10.0.0.1:3128, [::1]:8080, *');
      expect(rules.length, 6);

      expect(shouldBypassProxy('example.com', Uri.parse('http://example.com/')),
          isTrue);
      expect(
          shouldBypassProxy(
              'example.com', Uri.parse('http://cdn.example.com/')),
          isTrue);
      expect(
          shouldBypassProxy(
              'example.com', Uri.parse('http://badexample.com/')),
          isFalse);
      expect(shouldBypassProxy('*.sub.test', Uri.parse('http://a.sub.test/')),
          isTrue);
      expect(
          shouldBypassProxy('*.sub.test', Uri.parse('http://sub.test/')),
          isFalse);
      expect(
          shouldBypassProxy(
              '10.0.0.1:3128', Uri.parse('http://10.0.0.1:3128/')),
          isTrue);
      expect(
          shouldBypassProxy(
              '10.0.0.1:3128', Uri.parse('http://10.0.0.1:3129/')),
          isFalse);
      expect(shouldBypassProxy('[::1]:8080', Uri.parse('http://[::1]:8080/')),
          isTrue);
      expect(
          shouldBypassProxy('[::1]:8080', Uri.parse('http://[::1]:8081/')),
          isFalse);
      expect(
          shouldBypassProxy('*', Uri.parse('https://anything.example/')),
          isTrue);

      expect(
          shouldBypassProxy(
              'example.com', Uri.parse('https://cd.example.com:444/')),
          isTrue);
    });
  });

  group('TLS allowlist helper', () {
    test('allows only explicitly configured hosts/ports and respects strict mode',
        () {
      PageLoader.tlsAllowBadCertHosts.clear();
      expect(PageLoader.isTlsHostAllowed('example.test'), isFalse);

      PageLoader.tlsAllowBadCertHosts.add('Example.Test');
      expect(PageLoader.isTlsHostAllowed('example.test'), isTrue);

      PageLoader.tlsAllowBadCertHosts.add('port.test:8443');
      expect(PageLoader.isTlsHostAllowed('port.test', port: 8443), isTrue);
      expect(PageLoader.isTlsHostAllowed('port.test', port: 443), isFalse);

      PageLoader.tlsAllowBadCertHosts.add('*.wild.test');
      expect(PageLoader.isTlsHostAllowed('a.wild.test'), isTrue);
      expect(PageLoader.isTlsHostAllowed('wild.test'), isFalse);

      PageLoader.tlsStrict = false;
      expect(PageLoader.isTlsHostAllowed('any.test'), isTrue);
    });
  });

  group('redirect policy', () {
    test('resolves locations, stops loops, blocks downgrade and bad schemes',
        () {
      final base = Uri.parse('https://example.test/dir/page');
      expect(
        RedirectPolicy.resolveLocation(base, '/next', redirectCount: 1)
            .toString(),
        'https://example.test/next',
      );
      expect(
        RedirectPolicy.resolveLocation(base, '//cdn.test/a', redirectCount: 1)
            .toString(),
        'https://cdn.test/a',
      );
      expect(
        () => RedirectPolicy.resolveLocation(
            base, 'http://plain.test/', redirectCount: 1),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => RedirectPolicy.resolveLocation(
            base, 'javascript:alert(1)', redirectCount: 1),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => RedirectPolicy.resolveLocation(
            base, 'ftp://files.test/a', redirectCount: 1),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => RedirectPolicy.resolveLocation(
            base, '/loop', redirectCount: 11, maxRedirects: 10),
        throwsA(isA<HttpException>()),
      );
      expect(
        RedirectPolicy.resolveLocation(base, '/ok',
                redirectCount: 10, maxRedirects: 10)
            .path,
        '/ok',
      );
    });

    test('preserves method/body only for 307/308 and converts 301/302/303',
        () {
      expect(RedirectPolicy.methodAfterRedirect(301, 'POST'), 'GET');
      expect(RedirectPolicy.methodAfterRedirect(302, 'POST'), 'GET');
      expect(RedirectPolicy.methodAfterRedirect(303, 'PUT'), 'GET');
      expect(RedirectPolicy.methodAfterRedirect(301, 'HEAD'), 'HEAD');
      expect(RedirectPolicy.methodAfterRedirect(303, 'HEAD'), 'HEAD');
      expect(RedirectPolicy.methodAfterRedirect(307, 'POST'), 'POST');
      expect(RedirectPolicy.methodAfterRedirect(308, 'PUT'), 'PUT');
      expect(RedirectPolicy.preservesBody(307), isTrue);
      expect(RedirectPolicy.preservesBody(308), isTrue);
      expect(RedirectPolicy.preservesBody(302), isFalse);
    });
  });

  test('requests time out against hanging servers', () async {
    PageLoader.requestTimeout = const Duration(milliseconds: 250);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) {
      // Intentionally never complete the response.
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final stopwatch = Stopwatch()..start();
    await expectLater(
      PageLoader.send(engine, 'http://127.0.0.1:${server.port}/hang'),
      throwsA(isA<TimeoutException>()),
    );
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 3)));
  });

  test('document body size cap rejects oversized responses', () async {
    PageLoader.maxDocumentBytes = 512;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      req.response.headers.contentType = ContentType.html;
      req.response.write('<html><body>${'x' * 4096}</body></html>');
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    await expectLater(
      PageLoader.fetch(engine, '$base/'),
      throwsA(isA<HttpException>()),
    );
  });

  test('manual redirects enforce limits and method/body semantics', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    var loopHits = 0;
    String? echoMethod;
    String? echoBody;
    server.listen((req) async {
      final path = req.uri.path;
      final res = req.response;
      if (path == '/loop') {
        loopHits++;
        res.statusCode = 302;
        res.headers.set(HttpHeaders.locationHeader, '/loop');
      } else if (path == '/r301') {
        res.statusCode = 301;
        res.headers.set(HttpHeaders.locationHeader, '/echo');
      } else if (path == '/r303') {
        res.statusCode = 303;
        res.headers.set(HttpHeaders.locationHeader, '/echo');
      } else if (path == '/r307') {
        res.statusCode = 307;
        res.headers.set(HttpHeaders.locationHeader, '/echo');
      } else if (path == '/bad-scheme') {
        res.statusCode = 302;
        res.headers.set(HttpHeaders.locationHeader, 'ftp://example.test/x');
      } else if (path == '/echo') {
        echoMethod = req.method;
        echoBody = await utf8.decoder.bind(req).join();
        res.headers.contentType = ContentType.text;
        res.write('$echoMethod:$echoBody');
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    PageLoader.maxRedirects = 3;
    await expectLater(
      PageLoader.fetch(engine, '$base/loop'),
      throwsA(isA<HttpException>()),
    );
    expect(loopHits, 4, reason: 'initial request plus 3 followed redirects');
    PageLoader.maxRedirects = RedirectPolicy.defaultMaxRedirects;

    await expectLater(
      PageLoader.fetch(engine, '$base/bad-scheme'),
      throwsA(isA<HttpException>()),
    );

    final r301 = await PageLoader.send(
      engine,
      '$base/r301',
      method: 'POST',
      body: 'a=1',
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
    );
    expect(r301.status, 200);
    expect(echoMethod, 'GET');
    expect(echoBody, '');
    expect(r301.body, 'GET:');

    final r303 = await PageLoader.send(
      engine,
      '$base/r303',
      method: 'PUT',
      body: 'b=2',
    );
    expect(r303.status, 200);
    expect(echoMethod, 'GET');
    expect(echoBody, '');

    final r307 = await PageLoader.send(
      engine,
      '$base/r307',
      method: 'POST',
      body: 'c=3',
      headers: {'Content-Type': 'text/plain'},
    );
    expect(r307.status, 200);
    expect(echoMethod, 'POST');
    expect(echoBody, 'c=3');
    expect(r307.body, 'POST:c=3');
  });

  test('proxy override routes requests through local proxy and NO_PROXY bypass',
      () async {
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    var proxyHits = 0;
    proxy.listen((req) async {
      proxyHits++;
      req.response.headers.contentType = ContentType.html;
      req.response.write(
          '<html><head><title>Via Proxy</title></head><body>proxy</body></html>');
      await req.response.close();
    });

    final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => local.close(force: true));
    var localHits = 0;
    local.listen((req) async {
      localHits++;
      req.response.headers.contentType = ContentType.html;
      req.response.write(
          '<html><head><title>Direct</title></head><body>direct</body></html>');
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);

    PageLoader.proxyOverride = ProxyConfig(
      httpProxy: 'http://127.0.0.1:${proxy.port}',
      noProxy: '',
    );
    final proxied =
        await PageLoader.fetch(engine, 'http://proxy-target.invalid/page');
    expect(proxied.title, 'Via Proxy');
    expect(proxyHits, 1);
    expect(localHits, 0);

    PageLoader.closeHttpClients();
    PageLoader.proxyOverride = ProxyConfig(
      httpProxy: 'http://127.0.0.1:${proxy.port}',
      noProxy: '127.0.0.1',
    );
    final direct =
        await PageLoader.fetch(engine, 'http://127.0.0.1:${local.port}/');
    expect(direct.title, 'Direct');
    expect(localHits, 1);
    expect(proxyHits, 1, reason: 'NO_PROXY should bypass the proxy');
  });

  test('TLS rejects untrusted certificates by default and allows configured hosts',
      () async {
    final temp = await Directory.systemTemp.createTemp('rb_tls_cert_');
    addTearDown(() async {
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    });
    final certPath = '${temp.path}/cert.pem';
    final keyPath = '${temp.path}/key.pem';
    final openssl = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-keyout',
      keyPath,
      '-out',
      certPath,
      '-days',
      '1',
      '-nodes',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    expect(openssl.exitCode, 0, reason: '${openssl.stderr}');

    final context = SecurityContext()
      ..useCertificateChain(certPath)
      ..usePrivateKey(keyPath);
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.headers.contentType = ContentType.html;
      req.response.write(
          '<html><head><title>Secure</title></head><body>ok</body></html>');
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final url = 'https://127.0.0.1:${server.port}/';

    await expectLater(
      PageLoader.fetch(engine, url),
      throwsA(isA<HandshakeException>()),
    );

    PageLoader.tlsAllowBadCertHosts.add('127.0.0.1');
    PageLoader.closeHttpClients();
    final loaded = await PageLoader.fetch(engine, url);
    expect(loaded.title, 'Secure');
    expect(loaded.statusCode, 200);
  });

  test('keep-alive client pool reuses TCP connections across requests',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final remotePorts = <int>[];
    server.listen((req) async {
      remotePorts.add(req.connectionInfo!.remotePort);
      req.response.headers.contentType = ContentType.html;
      req.response.write('<html><head><title>KeepAlive</title></head><body>${
          req.uri.path
      }</body></html>');
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    await PageLoader.fetch(engine, '$base/one');
    await PageLoader.fetch(engine, '$base/two');
    expect(remotePorts.length, 2);
    expect(
      remotePorts[0],
      remotePorts[1],
      reason: 'sequential requests should reuse the keep-alive connection',
    );
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/net_config.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/protocol_capabilities.dart';
import 'package:rust_browser/net/socks5.dart';
import 'package:rust_browser/net/socks5_http.dart';
import 'package:rust_browser/net/tls_state.dart';

void main() {
  late Directory cacheDir;

  setUp(() {
    cacheDir = Directory.systemTemp.createTempSync('rb_net_transport_');
    PageLoader.httpCacheDirOverride = cacheDir.path;
    PageLoader.proxyOverride = null;
    PageLoader.tlsStrict = true;
    PageLoader.tlsBlockOnCertChange = false;
    PageLoader.tlsAllowBadCertHosts.clear();
    PageLoader.requestTimeout = const Duration(seconds: 30);
    PageLoader.maxRedirects = RedirectPolicy.defaultMaxRedirects;
    PageLoader.maxRetries = 1;
    PageLoader.maxDocumentBytes = 25 * 1024 * 1024;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
    PageLoader.clearTlsState();
    PageLoader.clearAltSvcCache();
  });

  tearDown(() async {
    PageLoader.closeHttpClients();
    PageLoader.proxyOverride = null;
    PageLoader.tlsStrict = true;
    PageLoader.tlsBlockOnCertChange = false;
    PageLoader.tlsAllowBadCertHosts.clear();
    PageLoader.requestTimeout = const Duration(seconds: 30);
    PageLoader.maxRedirects = RedirectPolicy.defaultMaxRedirects;
    PageLoader.maxRetries = 1;
    PageLoader.maxDocumentBytes = 25 * 1024 * 1024;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
    await PageLoader.clearTlsState();
    await PageLoader.clearAltSvcCache();
    PageLoader.httpCacheDirOverride = null;
    try {
      cacheDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('SOCKS5 endpoint parsing', () {
    test('parses socks5/socks5h/socks URLs with credentials and ports', () {
      final basic = parseSocks5Endpoint('socks5://proxy.local:1080');
      expect(basic, isNotNull);
      expect(basic!.host, 'proxy.local');
      expect(basic.port, 1080);
      expect(basic.hasCredentials, isFalse);

      final withCreds =
          parseSocks5Endpoint('socks5h://alice:p%40ss@[::1]:1081');
      expect(withCreds, isNotNull);
      expect(withCreds!.host, '::1');
      expect(withCreds.port, 1081);
      expect(withCreds.username, 'alice');
      expect(withCreds.password, 'p@ss');
      expect(withCreds.remoteDns, isTrue);
      expect(withCreds.hasCredentials, isTrue);
      expect(withCreds.authority, '[::1]:1081');

      final defPort = parseSocks5Endpoint('socks://proxy.local');
      expect(defPort?.port, 1080);
      expect(defPort?.scheme, 'socks5');

      expect(parseSocks5Endpoint('http://proxy.local:8080'), isNull);
      expect(parseSocks5Endpoint('socks5://'), isNull);
      expect(parseSocks5Endpoint('socks5://proxy.local:70000'), isNull);
      expect(parseSocks5Endpoint('   '), isNull);
      expect(parseSocks5Endpoint(null), isNull);
    });

    test('ProxyConfig selects SOCKS5 endpoints per scheme and honors NO_PROXY',
        () {
      final config = ProxyConfig(
        allProxy: 'socks5h://127.0.0.1:1080',
        noProxy: 'localhost, 10.0.0.0/8',
      );
      expect(config.socksProxyConfigured, isTrue,
          reason: 'legacy unsupportedSocks/getter remains for compatibility');
      expect(config.hasSocksProxy, isTrue);
      expect(config.socksEndpointFor(Uri.parse('http://example.test/'))?.host,
          '127.0.0.1');
      expect(config.socksEndpointFor(Uri.parse('https://example.test/'))?.port,
          1080);
      expect(config.socksEndpointFor(Uri.parse('http://localhost/')), isNull);
      expect(config.socksEndpointFor(Uri.parse('http://10.1.2.3/')), isNull);
    });
  });

  group('SOCKS5 handshake and tunnel', () {
    test('no-auth CONNECT tunnels to a local HTTP server', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.contentType = ContentType.text;
        req.response.write('socks-ok:${req.uri.path}');
        await req.response.close();
      });
      final proxy = await MockSocks5Server.start();
      addTearDown(proxy.close);

      final endpoint =
          parseSocks5Endpoint('socks5://127.0.0.1:${proxy.port}')!;
      final tunnel = await const Socks5Client().connect(
        proxy: endpoint,
        targetHost: '127.0.0.1',
        targetPort: server.port,
        timeout: const Duration(seconds: 5),
      );
      addTearDown(tunnel.close);
      expect(proxy.connectRequests, 1);
      expect(proxy.requestedHost, '127.0.0.1');
      expect(proxy.requestedPort, server.port);

      tunnel.socket.add(utf8.encode(
        'GET /probe HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n',
      ));
      await tunnel.socket.flush();
      final collected = BytesBuilder(copy: false);
      while (true) {
        final chunk =
            await tunnel.reader.readChunk(const Duration(seconds: 5));
        if (chunk == null) break;
        collected.add(chunk);
      }
      final text = latin1.decode(collected.takeBytes());
      expect(text, contains('200 OK'));
      expect(text, contains('socks-ok:/probe'));
    });

    test('username/password auth succeeds with valid credentials and fails '
        'with wrong/missing credentials', () async {
      final proxy = await MockSocks5Server.start(
        requireAuth: true,
        expectedUser: 'alice',
        expectedPass: 'secret',
      );
      addTearDown(proxy.close);
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      http.listen((req) async {
        req.response.write('authed');
        await req.response.close();
      });

      final okProxy = parseSocks5Endpoint(
          'socks5://alice:secret@127.0.0.1:${proxy.port}')!;
      final tunnel = await const Socks5Client().connect(
        proxy: okProxy,
        targetHost: '127.0.0.1',
        targetPort: http.port,
        timeout: const Duration(seconds: 5),
      );
      expect(proxy.authSucceeded, isTrue);
      expect(proxy.authUser, 'alice');
      tunnel.close();

      final badProxy = parseSocks5Endpoint(
          'socks5://alice:wrong@127.0.0.1:${proxy.port}')!;
      await expectLater(
        const Socks5Client().connect(
          proxy: badProxy,
          targetHost: '127.0.0.1',
          targetPort: http.port,
          timeout: const Duration(seconds: 5),
        ),
        throwsA(isA<Socks5Exception>().having(
            (e) => e.message, 'message', contains('rejected'))),
      );

      final noCreds =
          parseSocks5Endpoint('socks5://127.0.0.1:${proxy.port}')!;
      await expectLater(
        const Socks5Client().connect(
          proxy: noCreds,
          targetHost: '127.0.0.1',
          targetPort: http.port,
          timeout: const Duration(seconds: 5),
        ),
        throwsA(isA<Socks5Exception>()),
      );
    });

    test('failure reply produces a clear Socks5Exception', () async {
      final proxy = await MockSocks5Server.start(failReply: 0x05);
      addTearDown(proxy.close);
      final endpoint =
          parseSocks5Endpoint('socks5h://127.0.0.1:${proxy.port}')!;
      await expectLater(
        const Socks5Client().connect(
          proxy: endpoint,
          targetHost: 'blocked.example',
          targetPort: 80,
          timeout: const Duration(seconds: 5),
        ),
        throwsA(isA<Socks5Exception>()
            .having((e) => e.replyCode, 'replyCode', 0x05)
            .having((e) => e.message, 'message', contains('refused'))),
      );
      expect(proxy.requestedHost, 'blocked.example');
      expect(proxy.requestedPort, 80);
    });

    test('handshake timeout is reported promptly', () async {
      final proxy = await MockSocks5Server.start(hang: true);
      addTearDown(proxy.close);
      final endpoint =
          parseSocks5Endpoint('socks5://127.0.0.1:${proxy.port}')!;
      final stopwatch = Stopwatch()..start();
      await expectLater(
        const Socks5Client().connect(
          proxy: endpoint,
          targetHost: '127.0.0.1',
          targetPort: 8080,
          timeout: const Duration(milliseconds: 250),
        ),
        throwsA(isA<TimeoutException>()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsedMilliseconds, lessThan(3000));
    });

    test('Socks5HttpClient decodes chunked gzip responses and multi headers',
        () async {
      final rawServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => rawServer.close());
      final gzipBytes = gzip.encode(utf8.encode('compressed-through-socks'));
      rawServer.listen((socket) {
        socket.listen((data) {
          if (data.isEmpty) return;
          final chunk = gzipBytes;
          final response = BytesBuilder(copy: false)
            ..add(utf8.encode('HTTP/1.1 200 OK\r\n'
                'Content-Type: text/plain; charset=utf-8\r\n'
                'Content-Encoding: gzip\r\n'
                'Transfer-Encoding: chunked\r\n'
                'Set-Cookie: a=1; Path=/\r\n'
                'Set-Cookie: b=2; Path=/\r\n'
                '\r\n'))
            ..add(utf8.encode('${chunk.length.toRadixString(16)}\r\n'))
            ..add(chunk)
            ..add(utf8.encode('\r\n0\r\n\r\n'));
          socket.add(response.takeBytes());
          socket.close().catchError((_) {});
        }, onError: (_) {
          socket.destroy();
        });
      });
      final proxy = await MockSocks5Server.start();
      addTearDown(proxy.close);
      final response = await const Socks5HttpClient().send(
        proxy: parseSocks5Endpoint('socks5://127.0.0.1:${proxy.port}')!,
        uri: Uri.parse('http://127.0.0.1:${rawServer.port}/data'),
        timeout: const Duration(seconds: 5),
      );
      expect(response.statusCode, 200);
      expect(response.protocolVersion, '1.1');
      expect(utf8.decode(response.body), 'compressed-through-socks');
      expect(response.headerValues['set-cookie'],
          ['a=1; Path=/', 'b=2; Path=/']);
    });

    test('Socks5HttpClient decodes deflate Content-Length responses', () async {
      final rawServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => rawServer.close());
      final body = zlib.encode(utf8.encode('deflated-through-socks'));
      rawServer.listen((socket) {
        var sent = false;
        socket.listen((data) {
          if (data.isEmpty || sent) return;
          sent = true;
          final response = BytesBuilder(copy: false)
            ..add(utf8.encode('HTTP/1.1 200 OK\r\n'
                'Content-Encoding: deflate\r\n'
                'Content-Length: ${body.length}\r\n'
                'Connection: close\r\n'
                '\r\n'))
            ..add(body);
          socket.add(response.takeBytes());
          socket.close().catchError((_) {});
        }, onError: (_) {
          socket.destroy();
        });
      });
      final proxy = await MockSocks5Server.start();
      addTearDown(proxy.close);
      final response = await const Socks5HttpClient().send(
        proxy: parseSocks5Endpoint('socks5://127.0.0.1:${proxy.port}')!,
        uri: Uri.parse('http://127.0.0.1:${rawServer.port}/deflate'),
        timeout: const Duration(seconds: 5),
      );
      expect(response.statusCode, 200);
      expect(utf8.decode(response.body), 'deflated-through-socks');
    });
  });

  group('PageLoader through SOCKS5 proxy', () {
    test('fetches document, CSS, redirects, resources and POST via SOCKS5',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      var lastPostBody = '';
      server.listen((req) async {
        final res = req.response;
        res.headers.set('Cache-Control', 'no-store');
        if (req.uri.path == '/') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Socks Page</title>'
              '<link rel="stylesheet" href="/style.css"></head>'
              '<body><h1>through socks</h1></body></html>');
        } else if (req.uri.path == '/style.css') {
          res.headers.contentType = ContentType('text', 'css');
          res.write('h1 { color: rgb(1, 2, 3); }');
        } else if (req.uri.path == '/redirect') {
          res.statusCode = 302;
          res.headers.set('Location', '/');
        } else if (req.uri.path == '/img.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add([137, 80, 78, 71, 9, 8, 7]);
        } else if (req.uri.path == '/echo') {
          lastPostBody = await utf8.decoder.bind(req).join();
          res.headers.contentType = ContentType.text;
          res.write('echo:${req.method}:$lastPostBody');
        } else if (req.uri.path == '/direct') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Direct</title></head>'
              '<body>direct</body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final proxy = await MockSocks5Server.start();
      addTearDown(proxy.close);
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      PageLoader.proxyOverride = ProxyConfig(
        allProxy: 'socks5h://127.0.0.1:${proxy.port}',
        noProxy: '',
      );

      final loaded = await PageLoader.fetch(engine, '$base/');
      expect(loaded.title, 'Socks Page');
      expect(loaded.css, contains('rgb(1, 2, 3)'));
      expect(proxy.connectRequests, greaterThanOrEqualTo(2));

      final redirected = await PageLoader.fetch(engine, '$base/redirect');
      expect(redirected.finalUrl, '$base/');
      expect(redirected.title, 'Socks Page');

      final img = await PageLoader.fetchResource(engine, '$base/img.png');
      expect(img, [137, 80, 78, 71, 9, 8, 7]);

      final sent = await PageLoader.send(
        engine,
        '$base/echo',
        method: 'POST',
        body: 'hello=socks',
        headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
      );
      expect(sent.status, 200);
      expect(sent.body, 'echo:POST:hello=socks');

      final beforeBypass = proxy.connectRequests;
      PageLoader.proxyOverride = ProxyConfig(
        allProxy: 'socks5h://127.0.0.1:${proxy.port}',
        noProxy: '127.0.0.1',
      );
      PageLoader.closeHttpClients();
      final direct = await PageLoader.fetch(engine, '$base/direct');
      expect(direct.title, 'Direct');
      expect(proxy.connectRequests, beforeBypass,
          reason: 'NO_PROXY must bypass the SOCKS5 transport');
    });

    test('HTTPS over SOCKS5 upgrades TLS, records certificate metadata',
        () async {
      final certDir = Directory.systemTemp.createTempSync('rb_socks_tls_');
      addTearDown(() {
        try {
          certDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final certPath = '${certDir.path}/cert.pem';
      final keyPath = '${certDir.path}/key.pem';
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
        req.response.headers.set('Cache-Control', 'no-store');
        req.response
            .write('<html><head><title>Socks TLS</title></head><body>ok</body></html>');
        await req.response.close();
      });
      final proxy = await MockSocks5Server.start();
      addTearDown(proxy.close);
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      PageLoader.tlsAllowBadCertHosts.add('127.0.0.1');
      PageLoader.proxyOverride = ProxyConfig(
        allProxy: 'socks5h://127.0.0.1:${proxy.port}',
        noProxy: '',
      );

      final loaded =
          await PageLoader.fetch(engine, 'https://127.0.0.1:${server.port}/');
      expect(loaded.title, 'Socks TLS');
      expect(PageLoader.tlsStateFor('127.0.0.1'), isNotNull);
      final record = PageLoader.tlsStateFor('127.0.0.1')!;
      expect(record.fingerprint, hasLength(64));
      expect(record.allowBadCert, isTrue);
      expect(PageLoader.tlsStateStore.checkCertificateChange(
              '127.0.0.1', record.fingerprint!),
          TlsCertStatus.same);
    });
  });

  group('TLS state store', () {
    test('sha256Hex matches known vector', () {
      expect(sha256Hex(utf8.encode('abc')),
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(TlsCertStatus.newCert.label, 'new');
      expect(TlsCertStatus.newCert.toString(), 'new');
      expect(TlsCertStatus.same.isSame, isTrue);
    });

    test('persists fingerprints, detects rotation, records errors and clears',
        () async {
      final dir = await Directory.systemTemp.createTemp('rb_tls_state_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final store = TlsStateStore(directoryOverride: dir.path);
      final certA = Uint8List.fromList([1, 2, 3, 4, 5]);
      final certB = Uint8List.fromList([1, 2, 3, 4, 6]);
      final t1 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      final t2 = DateTime.fromMillisecondsSinceEpoch(1700000010000);
      final t3 = DateTime.fromMillisecondsSinceEpoch(1700000020000);

      expect(store.checkCertificateChange('Example.TEST', certA),
          TlsCertStatus.newCert);
      expect(
          await store.recordTlsConnection('example.test', certA,
              port: 443, now: t1),
          TlsCertStatus.newCert);
      expect(File('${dir.path}/tls_state.json').existsSync(), isTrue);
      expect(store.checkCertificateChange('example.test', certA),
          TlsCertStatus.same);
      expect(store.checkCertificateChange('example.test', certB),
          TlsCertStatus.changed);

      final first = store.recordFor('example.test')!;
      expect(first.firstSeen.millisecondsSinceEpoch, t1.millisecondsSinceEpoch);
      expect(first.fingerprint, sha256Hex(certA));

      // Same cert updates lastSeen without rotating.
      expect(
          store.recordTlsConnectionSync('example.test', certA, now: t2),
          TlsCertStatus.same);
      final same = store.recordFor('example.test')!;
      expect(same.firstSeen.millisecondsSinceEpoch,
          t1.millisecondsSinceEpoch);
      expect(same.lastSeen.millisecondsSinceEpoch, t2.millisecondsSinceEpoch);
      expect(same.previousFingerprint, isNull);

      // Rotated certificate updates fingerprint and keeps firstSeen.
      expect(
          store.recordTlsConnectionSync('example.test', certB,
              allowBadCert: true, now: t3),
          TlsCertStatus.changed);
      final changed = store.recordFor('example.test')!;
      expect(changed.fingerprint, sha256Hex(certB));
      expect(changed.previousFingerprint, sha256Hex(certA));
      expect(changed.firstSeen.millisecondsSinceEpoch,
          t1.millisecondsSinceEpoch);
      expect(changed.changedAt?.millisecondsSinceEpoch,
          t3.millisecondsSinceEpoch);
      expect(changed.allowBadCert, isTrue);

      await store.recordTlsError('example.test', 'handshake failed', port: 443, at: t3);
      expect(store.recordFor('example.test')?.lastError, 'handshake failed');
      expect(store.recordFor('example.test')?.lastErrorAt?.millisecondsSinceEpoch,
          t3.millisecondsSinceEpoch);

      // New instance loads persisted JSON from disk.
      final reloaded = TlsStateStore(directoryOverride: dir.path);
      final persisted = reloaded.recordFor('example.test');
      expect(persisted, isNotNull);
      expect(persisted!.fingerprint, sha256Hex(certB));
      expect(persisted.previousFingerprint, sha256Hex(certA));
      expect(persisted.lastError, 'handshake failed');
      expect(reloaded.checkCertificateChange('example.test', certA),
          TlsCertStatus.changed);

      await store.clearTlsState();
      expect(File('${dir.path}/tls_state.json').existsSync(), isFalse);
      expect(store.recordFor('example.test'), isNull);
    });

    test('supports synthetic DER X509-like bytes and fingerprint strings', () {
      final fpA = sha256Hex(utf8.encode('cert-a'));
      final fpB = sha256Hex(utf8.encode('cert-b'));
      expect(tlsFingerprintOf(fpA), fpA);
      expect(tlsFingerprintOf(utf8.encode('cert-a')), fpA);
      expect(tlsFingerprintOf(utf8.encode('cert-b')), fpB);
    });
  });

  group('Alt-Svc and protocol capabilities', () {
    test('parses h2/h3 alternatives with ma, persist, IPv6 and clear', () {
      final origin = Uri.parse('https://example.com');
      final entries = parseAltSvcHeader(
        'h3=":443"; ma=2592000, '
        'h2="alt.example.com:8443"; ma=60; persist=1, '
        'h3="[2001:db8::1]:443"; ma=120',
        origin: origin,
        now: DateTime.fromMillisecondsSinceEpoch(1000000),
      );
      expect(entries.length, 3);
      expect(entries[0].protocol, 'h3');
      expect(entries[0].host, 'example.com');
      expect(entries[0].port, 443);
      expect(entries[0].maxAgeSeconds, 2592000);
      expect(entries[0].persist, isFalse);
      expect(entries[1].protocol, 'h2');
      expect(entries[1].host, 'alt.example.com');
      expect(entries[1].port, 8443);
      expect(entries[1].maxAgeSeconds, 60);
      expect(entries[1].persist, isTrue);
      expect(entries[2].host, '2001:db8::1');
      expect(entries[2].authority, '[2001:db8::1]:443');
      expect(parseAltSvcHeader('clear', origin: origin), isEmpty);
      expect(parseAltSvcHeader(null, origin: origin), isEmpty);
    });

    test('caches Alt-Svc alternatives, persists across instances and expires',
        () async {
      final dir = await Directory.systemTemp.createTemp('rb_alt_svc_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final cache = AltSvcCache(directoryOverride: dir.path);
      final origin = Uri.parse('https://example.com');
      cache.record(
          origin, 'h3=":443"; ma=600, h2="alt.example.com:8443"; ma=60');
      expect(cache.entriesFor('https://example.com/path').length, 2);
      expect(cache.preferredProtocolFor('https://example.com'), 'h3');
      expect(File('${dir.path}/alt_svc.json').existsSync(), isTrue);

      final reloaded = AltSvcCache(directoryOverride: dir.path);
      expect(reloaded.entriesFor('https://example.com').length, 2);
      expect(reloaded.preferredFor('https://example.com')?.protocol, 'h3');

      final future = DateTime.now().add(const Duration(hours: 2));
      expect(reloaded.entriesFor('https://example.com', now: future), isEmpty);

      final shortCache = reloaded;
      shortCache.record(Uri.parse('http://short.test:8080'), 'h2=":8080"; ma=1');
      expect(shortCache.preferredProtocolFor('http://short.test:8080'), 'h2');
      expect(
        shortCache.entriesFor('http://short.test:8080',
            now: DateTime.now().add(const Duration(seconds: 5))),
        isEmpty,
      );

      reloaded.record(origin, 'clear');
      expect(reloaded.entriesFor('https://example.com'), isEmpty);

      cache.record(origin, 'h2=":443"; ma=60');
      await cache.clearAltSvcCache();
      expect(File('${dir.path}/alt_svc.json').existsSync(), isFalse);
      expect(cache.entriesFor('https://example.com'), isEmpty);
    });

    test('PageLoader records Alt-Svc from responses and reports capabilities',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers
            .set('Alt-Svc', 'h3=":443"; ma=600, h2=":8443"; ma=60');
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><head><title>Alt</title></head><body>a</body></html>');
        await req.response.close();
      });
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final loaded = await PageLoader.fetch(engine, '$base/alt');
      expect(loaded.title, 'Alt');
      expect(PageLoader.altSvcFor(base).length, 2);
      expect(PageLoader.altSvcFor('$base/other').length, 2);
      expect(PageLoader.preferredAltSvcFor(base)?.protocol, 'h3');
      expect(File('${cacheDir.path}/alt_svc.json').existsSync(), isTrue);

      await PageLoader.clearAltSvcCache();
      expect(PageLoader.altSvcFor(base), isEmpty);

      expect(ProtocolCapabilities.http2Supported, isTrue);
      expect(ProtocolCapabilities.http3Supported, isFalse);
      expect(ProtocolCapabilities.alpnProtocols, ['h2', 'http/1.1']);
      expect(
          ProtocolCapabilities.parseHttpVersionFromStatusLine(
              'HTTP/1.1 200 OK'),
          '1.1');
      expect(ProtocolCapabilities.detectHttpVersion(statusLine: 'HTTP/1.0 200 OK'),
          'http/1.0');
      expect(ProtocolCapabilities.detectHttpVersion(), 'http/1.1');
      final report = ProtocolCapabilities.describe();
      expect(report['http2Supported'], isTrue);
      expect(report['http3Supported'], isFalse);
      expect(report['alpnNegotiationAvailable'], isTrue);
    });
  });
}

/// Minimal local SOCKS5 proxy for tests. It supports no-auth and RFC 1929
/// username/password auth, CONNECT tunneling to TCP targets, configurable
/// failure replies, and a stalled-handshake mode for timeout tests.
class MockSocks5Server {
  final ServerSocket server;
  final bool requireAuth;
  final String? expectedUser;
  final String? expectedPass;
  final int? failReply;
  final bool hang;
  final List<Socket> _sockets = <Socket>[];

  int connections = 0;
  int connectRequests = 0;
  String? requestedHost;
  int? requestedPort;
  String? authUser;
  bool authSucceeded = false;

  MockSocks5Server._(
    this.server, {
    required this.requireAuth,
    required this.expectedUser,
    required this.expectedPass,
    required this.failReply,
    required this.hang,
  });

  int get port => server.port;

  static Future<MockSocks5Server> start({
    bool requireAuth = false,
    String? expectedUser,
    String? expectedPass,
    int? failReply,
    bool hang = false,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final instance = MockSocks5Server._(
      server,
      requireAuth: requireAuth,
      expectedUser: expectedUser,
      expectedPass: expectedPass,
      failReply: failReply,
      hang: hang,
    );
    server.listen(instance._handle);
    return instance;
  }

  Future<void> close() async {
    for (final socket in _sockets) {
      try {
        socket.destroy();
      } catch (_) {}
    }
    _sockets.clear();
    try {
      await server.close();
    } catch (_) {}
  }

  Future<void> _handle(Socket socket) async {
    connections++;
    _sockets.add(socket);
    if (hang) return;
    BufferedSocketReader? reader;
    Socket? upstream;
    StreamSubscription<Uint8List>? upstreamSub;
    try {
      reader = BufferedSocketReader(socket);
      final greeting = await reader.readExact(2, const Duration(seconds: 5));
      if (greeting[0] != 5) throw StateError('bad version');
      final methods =
          await reader.readExact(greeting[1], const Duration(seconds: 5));
      int selected;
      if (requireAuth) {
        selected = methods.contains(2) ? 2 : 0xFF;
      } else if (methods.contains(0)) {
        selected = 0;
      } else {
        selected = methods.contains(2) ? 2 : 0xFF;
      }
      socket.add([5, selected]);
      await socket.flush();
      if (selected == 0xFF) {
        socket.destroy();
        return;
      }
      if (selected == 2) {
        final authHead =
            await reader.readExact(2, const Duration(seconds: 5));
        if (authHead[0] != 1) throw StateError('bad auth version');
        final userBytes =
            await reader.readExact(authHead[1], const Duration(seconds: 5));
        final plen = await reader.readByte(const Duration(seconds: 5));
        final passBytes =
            await reader.readExact(plen, const Duration(seconds: 5));
        final user = utf8.decode(userBytes);
        final pass = utf8.decode(passBytes);
        authUser = user;
        final ok = (expectedUser == null || user == expectedUser) &&
            (expectedPass == null || pass == expectedPass);
        authSucceeded = ok;
        socket.add([1, ok ? 0 : 1]);
        await socket.flush();
        if (!ok) {
          socket.destroy();
          return;
        }
      }

      final head = await reader.readExact(4, const Duration(seconds: 5));
      if (head[0] != 5 || head[1] != 1) {
        socket.add([5, 7, 0, 1, 0, 0, 0, 0, 0, 0]);
        await socket.flush();
        socket.destroy();
        return;
      }
      final atyp = head[3];
      String host;
      if (atyp == 1) {
        final raw = await reader.readExact(4, const Duration(seconds: 5));
        host = InternetAddress.fromRawAddress(raw).address;
      } else if (atyp == 4) {
        final raw = await reader.readExact(16, const Duration(seconds: 5));
        host = InternetAddress.fromRawAddress(raw).address;
      } else if (atyp == 3) {
        final len = await reader.readByte(const Duration(seconds: 5));
        final raw = await reader.readExact(len, const Duration(seconds: 5));
        host = utf8.decode(raw);
      } else {
        throw StateError('bad atyp');
      }
      final portBytes =
          await reader.readExact(2, const Duration(seconds: 5));
      final port = (portBytes[0] << 8) | portBytes[1];
      connectRequests++;
      requestedHost = host;
      requestedPort = port;
      final fail = failReply;
      if (fail != null) {
        socket.add([5, fail, 0, 1, 0, 0, 0, 0, 0, 0]);
        await socket.flush();
        socket.destroy();
        return;
      }
      upstream = await Socket.connect(host, port,
          timeout: const Duration(seconds: 5));
      try {
        upstream.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      socket.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
      await socket.flush();

      final up = upstream;
      upstreamSub = up.listen((data) {
        try {
          socket.add(data);
        } catch (_) {}
      }, onError: (_) {
        try {
          socket.destroy();
        } catch (_) {}
      }, onDone: () {
        try {
          socket.close();
        } catch (_) {}
      });

      try {
        while (true) {
          final chunk = await reader
              .readChunk(const Duration(seconds: 15));
          if (chunk == null) break;
          up.add(chunk);
        }
      } catch (_) {}
      try {
        up.destroy();
      } catch (_) {}
      try {
        socket.destroy();
      } catch (_) {}
    } catch (_) {
      try {
        upstream?.destroy();
      } catch (_) {}
      try {
        socket.destroy();
      } catch (_) {}
    } finally {
      try {
        await upstreamSub?.cancel();
      } catch (_) {}
    }
  }
}

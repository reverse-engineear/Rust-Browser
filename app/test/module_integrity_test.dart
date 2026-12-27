import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/integrity.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/realtime_bridge.dart';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 6),
  String? reason,
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException(reason ?? 'waitFor timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

class _FakeWorkerEngine implements RealtimeEngine {
  @override
  bool get supportsRealtimeApis => true;

  final List<List<dynamic>> _workerRequests = [];
  final List<Map<String, dynamic>> workerPosts = [];
  final Map<String, String> workerScripts = {};
  final Map<String, String> modules = {};
  final Map<String, String> cookies = {};

  void queueWorker(int id, String url, String type) {
    _workerRequests.add([
      {'id': id, 'url': url, 'type': type}
    ]);
  }

  String _drainRequests() {
    if (_workerRequests.isEmpty) return '[]';
    final all = _workerRequests.expand((e) => e).toList();
    _workerRequests.clear();
    return jsonEncode(all);
  }

  @override
  String jsDrainWorkerRequests() => _drainRequests();

  @override
  String jsTakeWorkerPosts() {
    if (workerPosts.isEmpty) return '[]';
    final out = jsonEncode(workerPosts);
    workerPosts.clear();
    return out;
  }

  @override
  void jsWorkerMessage(int workerId, String data) {}

  @override
  String jsTakeWorkerCloses() => '[]';

  @override
  void jsWorkerScript(String url, String source) {
    workerScripts[url] = source;
  }

  void addModule(String url, String source) {
    modules[url] = source;
  }

  @override
  String cookieHeader(String url) => cookies[url] ?? cookies['*'] ?? '';

  @override
  bool shouldBlock(String url, String kind) => false;

  @override
  String jsDrainWsRequests() => '[]';

  @override
  void jsWsEvent(int id, String kind, {String data = ''}) {}

  @override
  String jsTakeWsSends() => '[]';

  @override
  String jsDrainWsOutgoing() => '[]';

  @override
  void jsWsClose(int id) {}

  @override
  int jsWsState(int id) => -1;

  @override
  String jsDrainSseRequests() => '[]';

  @override
  void jsSseEvent(int id, String event,
      {String data = '', String lastEventId = ''}) {}

  @override
  String jsTakeSseCloses() => '[]';
}

void main() {
  setUp(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
  });

  tearDown(() {
    PageLoader.clearSecurityState();
  });

  group('Pure-Dart SHA-2', () {
    test('matches RFC 6234 / FIPS 180-4 vectors', () {
      expect(
        _hex(sha256(utf8.encode('abc'))),
        'ba7816bf8f01cfea414140de5dae2223'
        'b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        _hex(sha256(const <int>[])),
        'e3b0c44298fc1c149afbf4c8996fb924'
        '27ae41e4649b934ca495991b7852b855',
      );
      expect(
        _hex(sha256(utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'))),
        '248d6a61d20638b8e5c026930c3e6039'
        'a33ce45964ff2167f6ecedd419db06c1',
      );
      expect(
        _hex(sha384(utf8.encode('abc'))),
        'cb00753f45a35e8bb5a03d699ac65007'
        '272c32ab0eded1631a8b605a43ff5bed'
        '8086072ba1e7cc2358baeca134c825a7',
      );
      expect(
        _hex(sha512(utf8.encode('abc'))),
        'ddaf35a193617abacc417349ae204131'
        '12e6fa4e89a97ea20a9eeee64b55d39a'
        '2192992a274fc1a836ba3c23a3feebbd'
        '454d4423643ce80e2a9ac94fa54ca49f',
      );
      expect(
        _hex(sha384(utf8
            .encode('abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn'
                'hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu'))),
        '09330c33f71147e83d192fc782cd1b4753111b173b3b05d2'
        '2fa08086e3b0f712fcc7c71a557e2db966c3e9fa91746039',
      );
      expect(
        _hex(sha512(utf8
            .encode('abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn'
                'hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu'))),
        '8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aead'
        'b6889018501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545'
        'e96e55b874be909',
      );
    });

    test('streaming updates match one-shot digests across chunk boundaries',
        () {
      final data = Uint8List.fromList(
          List<int>.generate(700, (i) => (i * 37 + 11) & 0xff));
      for (final chunks in <List<int>>[
        [1, 2, 17, 63, 64, 65, 127, 128, 129, 700],
        [0, 0, 3, 5, 692],
        [700],
      ]) {
        final s256 = Sha256();
        final s384 = Sha384();
        final s512 = Sha512();
        var offset = 0;
        for (final size in chunks) {
          final end = (offset + size).clamp(0, data.length);
          final chunk = data.sublist(offset, end);
          s256.add(chunk);
          s384.add(chunk);
          s512.add(chunk);
          offset = end;
        }
        expect(_hex(s256.close()), _hex(sha256(data)));
        expect(_hex(s384.close()), _hex(sha384(data)));
        expect(_hex(s512.close()), _hex(sha512(data)));
      }
    });
  });

  group('Base64 + SRI', () {
    test('base64 helpers roundtrip and reject malformed input', () {
      for (var len = 0; len < 12; len++) {
        final bytes = List<int>.generate(len, (i) => (i * 29 + 7) & 0xff);
        final encoded = base64EncodeBytes(bytes);
        expect(_hex(base64DecodeBytes(encoded)), _hex(bytes));
        expect(
          _hex(base64DecodeBytes(encoded.replaceAll('=', ''))),
          _hex(bytes),
        );
      }
      expect(base64EncodeBytes([102, 111, 111]), 'Zm9v');
      expect(base64EncodeBytes([102, 111]), 'Zm8=');
      expect(utf8.decode(base64DecodeBytes('Zm9vYmFy')), 'foobar');
      expect(utf8.decode(base64DecodeBytes('Zm9vYmFy'.replaceAll('+', '-'))),
          'foobar');
      expect(() => base64DecodeBytes('A'), throwsFormatException);
      expect(() => base64DecodeBytes('***'), throwsFormatException);
      expect(() => base64DecodeBytes('A==='), throwsFormatException);
    });

    test('verifySri handles tokens, strongest algorithm, options and errors',
        () {
      final body = utf8.encode('window.integrityBody = 42;');
      final other = utf8.encode('different bytes');
      final h256 = sriHashForBytes(body, 'sha256');
      final h384 = sriHashForBytes(body, 'sha384');
      final h512 = sriHashForBytes(body, 'sha512');
      final wrong384 = sriHashForBytes(other, 'sha384');

      expect(verifySri(body, null).ok, isTrue);
      expect(verifySri(body, '   ').ok, isTrue);
      expect(verifySri(body, h256).ok, isTrue);
      expect(verifySri(body, '  $h384\t$h256\n$h512 ').ok, isTrue);
      expect(verifySri(body, '$h256 $h384').algorithm, 'sha384');
      expect(verifySri(body, '$h256 $h512').algorithm, 'sha512');
      expect(verifySri(body, '$h384?foo=bar').ok, isTrue);
      expect(verifySri(body, 'md5-AAAA $h256').ok, isTrue);

      final mismatch = verifySri(body, wrong384);
      expect(mismatch.ok, isFalse);
      expect(mismatch.error, isNotNull);
      expect(mismatch.algorithm, 'sha384');

      // Strongest present algorithm governs; a matching weaker token does not
      // rescue a mismatched stronger one.
      expect(verifySri(body, '$wrong384 $h256').ok, isFalse);
      // Multiple tokens of the strongest algorithm are OR-ed.
      expect(verifySri(body, '$wrong384 $h384').ok, isTrue);

      final unsupported = verifySri(body, 'md5-AAAA sha1-BBBB');
      expect(unsupported.ok, isFalse);
      expect(unsupported.error, contains('unsupported'));
      expect(verifySri(body, 'sha384-not!base64').ok, isFalse);
      expect(
        verifySri(body, 'sha384-${base64EncodeBytes([1, 2, 3])}').ok,
        isFalse,
      );

      final tokens = parseSri('$wrong384 $h256 garbage');
      expect(tokens.map((t) => t.algorithm).toList(), ['sha384', 'sha256']);
      expect(tokens.first.strength, greaterThan(tokens.last.strength));
      expect(strongestIntegrityToken('$h256 $h512 $h384'), isNotNull);
      expect(strongestIntegrityToken('md5-AAAA'), isNull);

      // URL-safe base64 token variant.
      final urlSafe = h384.replaceAll('+', '-').replaceAll('/', '_');
      expect(verifySri(body, urlSafe).ok, isTrue);
    });

    test('applyIntegrityMetadata normalizes and merges URL-keyed metadata', () {
      final body = utf8.encode('export const x = 1;');
      final sri = sriHashForBytes(body, 'sha384');
      final baseUri = Uri.parse('https://example.test/app/page.html');
      final doc = applyIntegrityMetadata(
        <String, dynamic>{
          'imports': {'@lib/': '/lib/'},
          'integrity': {
            '/lib/a.js': sri,
            'https://cdn.test/b.js': sri,
            'bad': 42,
          },
        },
        integrity: {'/lib/c.js': sri},
        baseUri: baseUri,
      );
      final map = (doc['integrity'] as Map).cast<String, String>();
      expect(map['https://example.test/lib/a.js'], sri);
      expect(map['https://cdn.test/b.js'], sri);
      expect(map['https://example.test/lib/c.js'], sri);
      expect(map.containsKey('bad'), isFalse);
      expect(
        lookupIntegrityForUrl(map, 'https://example.test/lib/a.js#frag'),
        sri,
      );
      expect(
          lookupIntegrityForUrl(map, 'https://example.test/none.js'), isNull);
    });
  });

  group('PageLoader SRI + import-map integrity', () {
    test('verifies link/script SRI and blocks mismatches/unsupported metadata',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      const okCss = '.ok-sri { color: #00aa00; }';
      const badCss = '.bad-sri { color: #ff0000; }';
      const okJs = 'window.__sriGood = 7;';
      const badJs = 'window.__sriBad = 9;';
      final okCssSri = sriHashForBytes(utf8.encode(okCss), 'sha384');
      final badCssWrong = sriHashForBytes(utf8.encode(okCss), 'sha384');
      final okJsSri384 = sriHashForBytes(utf8.encode(okJs), 'sha384');
      final okJsSri256Other =
          sriHashForBytes(utf8.encode('not the script'), 'sha256');
      final badJsWrong = sriHashForBytes(utf8.encode(okJs), 'sha384');

      server.listen((req) async {
        final res = req.response;
        switch (req.uri.path) {
          case '/ok.css':
            res.headers.contentType = ContentType('text', 'css');
            res.write(okCss);
            break;
          case '/bad.css':
            res.headers.contentType = ContentType('text', 'css');
            res.write(badCss);
            break;
          case '/unsupported.css':
            res.headers.contentType = ContentType('text', 'css');
            res.write('.unsupported-sri { color: #0000ff; }');
            break;
          case '/ok.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(okJs);
            break;
          case '/bad.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(badJs);
            break;
          default:
            res.headers.contentType = ContentType.html;
            res.write(
              '<html><head><title>SRI page</title>'
              '<link rel="stylesheet" href="/ok.css" integrity="$okCssSri">'
              '<link rel="stylesheet" href="/bad.css" integrity="$badCssWrong">'
              '<link rel="stylesheet" href="/unsupported.css" integrity="sha1-AAAA">'
              '</head><body><h1>SRI</h1>'
              '<script src="/ok.js" integrity="$okJsSri256Other $okJsSri384"></script>'
              '<script src="/bad.js" integrity="$badJsWrong"></script>'
              '<script src="/unsupported.js" integrity="sha1-AAAA"></script>'
              '</body></html>',
            );
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      engine.setViewport(390, 800);
      final loaded = await PageLoader.fetch(engine, '$base/');
      expect(loaded.css, contains(okCss));
      expect(loaded.css, isNot(contains(badCss)));
      expect(loaded.css, isNot(contains('.unsupported-sri')));
      expect(loaded.html, contains(okJs));
      expect(loaded.html, isNot(contains(badJs)));
      expect(loaded.html, isNot(contains('src="/bad.js"')));
      expect(loaded.html, isNot(contains('src="/unsupported.js"')));

      engine.setUrl(loaded.finalUrl);
      engine.loadHtml(loaded.html);
      expect(engine.jsEval('window.__sriGood'), '7');
      expect(engine.jsEval('typeof window.__sriBad'), 'undefined');
    });

    test('import-map integrity and import attributes gate module graph fetches',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      const goodDep = "export const value = 'good';";
      const badDep = "export const value = 'bad';";
      const plainDep = "export const value = 'plain';";
      final goodSri = sriHashForBytes(utf8.encode(goodDep), 'sha384');
      final badSriMismatch = sriHashForBytes(utf8.encode(goodDep), 'sha384');
      final attrBadSri = sriHashForBytes(utf8.encode(goodDep), 'sha512');

      final mainOk = "import { value } from './good-dep.js';\n"
          "window.__modGood = value;";
      final mainMapBad = "import { value } from './bad-dep.js';\n"
          "window.__modBad = value;";
      final mainAttrGood =
          "import { value } from './good-dep.js' with { integrity: '$goodSri' };\n"
          "window.__attrGood = value;";
      final mainAttrBad =
          "import { value } from './bad-dep.js' with { integrity: '$attrBadSri' };\n"
          "window.__attrBad = value;";
      final mainPlain = "import { value } from './plain-dep.js';\n"
          "window.__plain = value;";

      server.listen((req) async {
        final res = req.response;
        switch (req.uri.path) {
          case '/app/good-dep.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(goodDep);
            break;
          case '/app/bad-dep.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(badDep);
            break;
          case '/app/plain-dep.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(plainDep);
            break;
          case '/app/main-ok.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(mainOk);
            break;
          case '/app/main-map-bad.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(mainMapBad);
            break;
          case '/app/main-attr-good.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(mainAttrGood);
            break;
          case '/app/main-attr-bad.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(mainAttrBad);
            break;
          case '/app/main-plain.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(mainPlain);
            break;
          case '/map.html':
            res.headers.contentType = ContentType.html;
            res.write(
              '<html><head><title>Map integrity</title>'
              '<script type="importmap">'
              '{"imports":{"@app/":"/app/"},'
              '"integrity":{"/app/good-dep.js":"$goodSri",'
              '"/app/bad-dep.js":"$badSriMismatch"}}'
              '</script></head><body>'
              '<script type="module" src="/app/main-ok.js"></script>'
              '<script type="module" src="/app/main-map-bad.js"></script>'
              '</body></html>',
            );
            break;
          case '/attr.html':
            res.headers.contentType = ContentType.html;
            res.write(
              '<html><head><title>Attr integrity</title></head><body>'
              '<script type="module" src="/app/main-attr-good.js"></script>'
              '<script type="module" src="/app/main-attr-bad.js"></script>'
              '<script type="module" src="/app/main-plain.js"></script>'
              '</body></html>',
            );
            break;
          default:
            res.statusCode = 404;
        }
        await res.close();
      });

      final mapHtml = '<html><head><script type="importmap">'
          '{"imports":{"@app/":"/app/"},"integrity":{"/app/good-dep.js":"$goodSri"}}'
          '</script></head></html>';
      final parsed = PageLoader.parseImportMapIntegrity(
        mapHtml,
        Uri.parse('$base/map.html'),
      );
      expect(parsed['$base/app/good-dep.js'], goodSri);
      final doc = PageLoader.parseImportMapDocument(mapHtml, '$base/map.html');
      expect((doc['integrity'] as Map)['$base/app/good-dep.js'], goodSri);

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      final loadedMap = await PageLoader.fetch(engine, '$base/map.html');
      expect(loadedMap.modules.keys, contains('$base/app/main-ok.js'));
      expect(loadedMap.modules.keys, contains('$base/app/good-dep.js'));
      expect(loadedMap.modules.keys, contains('$base/app/main-map-bad.js'));
      expect(loadedMap.modules.keys, isNot(contains('$base/app/bad-dep.js')));
      expect(loadedMap.modules['$base/app/good-dep.js'], goodDep);

      final loadedAttr = await PageLoader.fetch(engine, '$base/attr.html');
      expect(loadedAttr.modules.keys, contains('$base/app/main-attr-good.js'));
      expect(loadedAttr.modules.keys, contains('$base/app/main-attr-bad.js'));
      expect(loadedAttr.modules.keys, contains('$base/app/good-dep.js'));
      expect(loadedAttr.modules.keys, contains('$base/app/main-plain.js'));
      expect(loadedAttr.modules.keys, contains('$base/app/plain-dep.js'));
      expect(loadedAttr.modules.keys, isNot(contains('$base/app/bad-dep.js')));
    });
  });

  group('Dynamic module worker networking', () {
    test('fetches module graph, registers modules and notifies posts',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      final hits = <String, int>{};
      const main = '''
import { greet } from './worker-dep.js';
import data from './data.json' with { type: 'json' };
import('./worker-dynamic.js');
self.onmessage = e => self.postMessage(greet(e.data) + ':' + data.name);
''';
      const dep = "export const greet = who => 'hi:' + who;";
      const dynamicDep = 'export const loaded = true;';
      const jsonData = '{"name":"rust"}';
      server.listen((req) async {
        hits[req.uri.path] = (hits[req.uri.path] ?? 0) + 1;
        final res = req.response;
        switch (req.uri.path) {
          case '/w/main.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(main);
            break;
          case '/w/worker-dep.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(dep);
            break;
          case '/w/worker-dynamic.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write(dynamicDep);
            break;
          case '/w/data.json':
            res.headers.contentType = ContentType('application', 'json');
            res.write(jsonData);
            break;
          default:
            res.statusCode = 404;
        }
        await res.close();
      });

      final engine = _FakeWorkerEngine();
      final posts = <String>[];
      final bridge = RealtimeBridge(
        engine: engine,
        onWorkerPost: (id, data) => posts.add('$id:$data'),
      );
      addTearDown(bridge.dispose);
      bridge.start(
        engine,
        baseUrl: '$base/page.html',
        pageUrl: '$base/page.html',
        startTimer: false,
      );
      engine.queueWorker(21, '/w/main.js', 'module');
      engine.queueWorker(22, '/w/main.js', 'module');
      await bridge.pumpOnce();
      await _waitFor(
        () =>
            engine.modules.length >= 4 &&
            engine.workerScripts.containsKey('$base/w/main.js'),
        reason: 'modules=${engine.modules.keys} '
            'scripts=${engine.workerScripts.keys}',
      );
      expect(engine.modules.keys, contains('$base/w/main.js'));
      expect(engine.modules.keys, contains('$base/w/worker-dep.js'));
      expect(engine.modules.keys, contains('$base/w/worker-dynamic.js'));
      expect(engine.modules.keys, contains('$base/w/data.json'));
      expect(engine.modules['$base/w/worker-dep.js'], dep);
      expect(engine.modules['$base/w/data.json'], jsonData);
      expect(engine.workerScripts['$base/w/main.js'], main);
      expect(hits['/w/main.js'], 1, reason: 'graph fetch should be deduped');
      expect(hits['/w/worker-dep.js'], 1);
      expect(hits['/w/worker-dynamic.js'], 1);
      expect(hits['/w/data.json'], 1);

      engine.workerPosts.add({'workerId': 21, 'data': 'bob'});
      await bridge.pumpOnce();
      expect(posts, ['21:bob']);

      // Custom moduleLoader callback is used when supplied.
      final calls = <String>[];
      final engine2 = _FakeWorkerEngine();
      final bridge2 = RealtimeBridge(
        engine: engine2,
        moduleLoader: (url) async {
          calls.add(url);
          return {
            url: "import { x } from './dep.js'; self.postMessage(x);",
            '$base/custom/dep.js': "export const x = 'custom';",
          };
        },
      );
      addTearDown(bridge2.dispose);
      bridge2.start(engine2,
          baseUrl: base, pageUrl: '$base/page.html', startTimer: false);
      engine2.queueWorker(3, '/custom/main.js', 'module');
      await bridge2.pumpOnce();
      await _waitFor(
        () => engine2.workerScripts.containsKey('$base/custom/main.js'),
        reason: 'custom module graph not registered',
      );
      expect(calls, ['$base/custom/main.js']);
      expect(engine2.modules.keys, contains('$base/custom/dep.js'));
      expect(engine2.modules.keys, contains('$base/custom/main.js'));
    });

    test('worker graph fetch failure invokes onWorkerError and custom loader',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.statusCode = 404;
        await req.response.close();
      });
      final engine = _FakeWorkerEngine();
      final errors = <String>[];
      final bridge = RealtimeBridge(
        engine: engine,
        onWorkerError: (id, message) => errors.add('$id:$message'),
      );
      addTearDown(bridge.dispose);
      bridge.start(engine, baseUrl: base, pageUrl: base, startTimer: false);
      engine.queueWorker(7, '/missing-main.js', 'module');
      await bridge.pumpOnce();
      await _waitFor(() => errors.isNotEmpty,
          reason: 'no worker error reported');
      expect(errors.single, startsWith('7:'));
      expect(engine.workerScripts, isEmpty);
    });

    test('PageLoader.fetchWorkerScript applies SRI to classic workers',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      const source = "self.onmessage = e => self.postMessage('ok');";
      final good = sriHashForBytes(utf8.encode(source), 'sha384');
      final wrong = sriHashForBytes(utf8.encode('other'), 'sha384');
      server.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/classic.js') {
          res.headers.contentType = ContentType('text', 'javascript');
          res.write(source);
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      expect(
        await PageLoader.fetchWorkerScript('$base/classic.js', integrity: good),
        source,
      );
      expect(
        await PageLoader.fetchWorkerScript('$base/classic.js',
            integrity: wrong),
        isNull,
      );
    });

    test('real BrowserEngine executes prefetched module worker imports',
        () async {
      late BrowserEngine engine;
      try {
        engine = BrowserEngine.open();
      } catch (_) {
        return;
      }
      addTearDown(engine.dispose);
      if (!engine.supportsRealtimeApis) return;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        final res = req.response;
        switch (req.uri.path) {
          case '/worker/main.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write('''
import { greet } from './dep.js';
import data from './data.json' with { type: 'json' };
self.onmessage = e => self.postMessage(greet(e.data) + ':' + data.name);
''');
            break;
          case '/worker/dep.js':
            res.headers.contentType = ContentType('text', 'javascript');
            res.write("export const greet = who => 'mod:' + who;");
            break;
          case '/worker/data.json':
            res.headers.contentType = ContentType('application', 'json');
            res.write('{"name":"engine"}');
            break;
          default:
            res.statusCode = 404;
        }
        await res.close();
      });

      engine.setViewport(390, 800);
      engine.setUrl('$base/');
      engine.loadHtml('<html><body><div id="out">0</div></body></html>');
      final fetched = Completer<void>();
      final bridge = RealtimeBridge(
        engine: engine,
        onNetworkEvent: (url, status, bytes, kind) {
          if (kind == 'worker' &&
              url == '$base/worker/main.js' &&
              !fetched.isCompleted) {
            fetched.complete();
          }
        },
      );
      addTearDown(bridge.dispose);
      bridge.start(engine,
          baseUrl: '$base/', pageUrl: '$base/', startTimer: true);
      engine.jsEval(
          "window.__reqWorker = new Worker('/worker/main.js', {type: 'module'}); 'ok';");
      await fetched.future.timeout(const Duration(seconds: 6));
      await _waitFor(
        () => engine
            .jsEval(
                "window.__w2 = new Worker('/worker/main.js', {type: 'module'});"
                "window.__w2.onmessage = e => window.__mwmsg = e.data;"
                "window.__w2.postMessage('hi'); window.__mwmsg || ''")
            .contains('mod:hi:engine'),
        timeout: const Duration(seconds: 6),
        reason: 'worker eval=${engine.jsEval('window.__mwmsg || ""')} '
            'logs=${engine.jsLogs()}',
      );
    });
  });
}

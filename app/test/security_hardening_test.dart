import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/security.dart';
import 'package:rust_browser/security/download_scanner.dart';
import 'package:rust_browser/security/html_sanitizer.dart';
import 'package:rust_browser/security/safe_browsing.dart';

List<int> _le16(int value) => [value & 0xff, (value >> 8) & 0xff];

List<int> _le32(int value) => [
      value & 0xff,
      (value >> 8) & 0xff,
      (value >> 16) & 0xff,
      (value >> 24) & 0xff,
    ];

Uint8List _buildZip(List<MapEntry<String, List<int>>> entries) {
  final out = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);
  var offset = 0;
  for (final entry in entries) {
    final name = utf8.encode(entry.key);
    final data = entry.value;
    final compressed = ZLibEncoder(raw: true).convert(data);
    final local = BytesBuilder(copy: false)
      ..add(const [0x50, 0x4b, 0x03, 0x04])
      ..add(_le16(20))
      ..add(_le16(0x0800))
      ..add(_le16(8))
      ..add(_le16(0))
      ..add(_le16(0))
      ..add(_le32(0))
      ..add(_le32(compressed.length))
      ..add(_le32(data.length))
      ..add(_le16(name.length))
      ..add(_le16(0))
      ..add(name)
      ..add(compressed);
    final localBytes = local.toBytes();
    out.add(localBytes);
    central
      ..add(const [0x50, 0x4b, 0x01, 0x02])
      ..add(_le16(20))
      ..add(_le16(20))
      ..add(_le16(0x0800))
      ..add(_le16(8))
      ..add(_le16(0))
      ..add(_le16(0))
      ..add(_le32(0))
      ..add(_le32(compressed.length))
      ..add(_le32(data.length))
      ..add(_le16(name.length))
      ..add(_le16(0))
      ..add(_le16(0))
      ..add(_le16(0))
      ..add(_le16(0))
      ..add(_le32(0))
      ..add(_le32(offset))
      ..add(name);
    offset += localBytes.length;
  }
  final centralBytes = central.toBytes();
  final cdOffset = out.length;
  out.add(centralBytes);
  out
    ..add(const [0x50, 0x4b, 0x05, 0x06])
    ..add(_le16(0))
    ..add(_le16(0))
    ..add(_le16(entries.length))
    ..add(_le16(entries.length))
    ..add(_le32(centralBytes.length))
    ..add(_le32(cdOffset))
    ..add(_le16(0));
  return out.toBytes();
}

void main() {
  setUp(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
    PageLoader.scanDownloads = false;
    PageLoader.onDownloadScan = null;
    PageLoader.lastDownloadScan = null;
    PageLoader.enableSafeBrowsing = true;
    PageLoader.enablePhishingHeuristics = true;
  });

  tearDown(() {
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
    PageLoader.scanDownloads = false;
    PageLoader.onDownloadScan = null;
    PageLoader.lastDownloadScan = null;
    PageLoader.enableSafeBrowsing = true;
    PageLoader.enablePhishingHeuristics = true;
    PageLoader.closeHttpClients();
  });

  group('COOP / COEP / CORP', () {
    test('parses policies and computes cross-origin isolation', () {
      expect(parseCoopHeader('same-origin'), CoopPolicy.sameOrigin);
      expect(parseCoopHeader('same-origin-allow-popups'),
          CoopPolicy.sameOriginAllowPopups);
      expect(parseCoopHeader('unsafe-none'), CoopPolicy.unsafeNone);
      expect(parseCoopHeader('bogus'), CoopPolicy.unsafeNone);
      expect(parseCoopHeader(null), CoopPolicy.unsafeNone);

      expect(parseCoepHeader('require-corp'), CoepPolicy.requireCorp);
      expect(parseCoepHeader('credentialless'), CoepPolicy.credentialless);
      expect(parseCoepHeader('unsafe-none'), CoepPolicy.unsafeNone);
      expect(parseCoepHeader('nonsense'), CoepPolicy.unsafeNone);

      expect(parseCorpHeader('same-origin'), CorpPolicy.sameOrigin);
      expect(parseCorpHeader('same-site'), CorpPolicy.sameSite);
      expect(parseCorpHeader('cross-origin'), CorpPolicy.crossOrigin);
      expect(parseCorpHeader('bad'), isNull);

      expect(
        isCrossOriginIsolated({
          'Cross-Origin-Opener-Policy': 'same-origin',
          'Cross-Origin-Embedder-Policy': 'require-corp',
        }),
        isTrue,
      );
      expect(
        isCrossOriginIsolated({
          'cross-origin-opener-policy': 'same-origin',
          'cross-origin-embedder-policy': 'credentialless',
        }),
        isTrue,
      );
      expect(
        isCrossOriginIsolated({
          'Cross-Origin-Opener-Policy': 'same-origin-allow-popups',
          'Cross-Origin-Embedder-Policy': 'require-corp',
        }),
        isFalse,
      );
      expect(
        isCrossOriginIsolated({
          'Cross-Origin-Opener-Policy': 'same-origin',
          'Cross-Origin-Embedder-Policy': 'unsafe-none',
        }),
        isFalse,
      );
      expect(isCrossOriginIsolated(const {}), isFalse);
    });

    test('CORP allows cross-origin, same-origin and same-site correctly', () {
      const page = 'https://app.example';
      const sameOrigin = 'https://app.example';
      const crossOrigin = 'https://cdn.other.example';
      const sameSiteSub = 'https://cdn.app.example';
      expect(corpAllows(const {}, page, crossOrigin), isTrue);
      expect(
        corpAllows(
          {'Cross-Origin-Resource-Policy': 'cross-origin'},
          page,
          crossOrigin,
        ),
        isTrue,
      );
      expect(
        corpAllows(
          {'cross-origin-resource-policy': 'same-origin'},
          page,
          sameOrigin,
        ),
        isTrue,
      );
      expect(
        corpAllows(
          {'Cross-Origin-Resource-Policy': 'same-origin'},
          page,
          crossOrigin,
        ),
        isFalse,
      );
      expect(
        corpAllows(
          {'Cross-Origin-Resource-Policy': 'same-origin'},
          page,
          sameSiteSub,
        ),
        isFalse,
      );
      expect(
        corpAllows(
          {'Cross-Origin-Resource-Policy': 'same-site'},
          page,
          sameSiteSub,
        ),
        isTrue,
      );
      expect(
        corpAllows(
          {'Cross-Origin-Resource-Policy': 'same-site'},
          'http://app.example',
          'https://cdn.app.example',
        ),
        isFalse,
      );
      expect(
        corpAllows(
          {'Cross-Origin-Resource-Policy': 'same-site'},
          page,
          crossOrigin,
        ),
        isFalse,
      );
    });

    test('X-Frame-Options and CSP frame-ancestors are enforced', () {
      const page = 'https://app.example/page';
      expect(
        frameAncestorsAllows(const {}, 'https://friend.example', page),
        isTrue,
      );
      expect(
        frameAncestorsAllows(
          {'X-Frame-Options': 'DENY'},
          'https://app.example/frame',
          page,
        ),
        isFalse,
      );
      expect(
        frameAncestorsAllows(
          {'X-Frame-Options': 'SAMEORIGIN'},
          'https://app.example/frame',
          page,
        ),
        isTrue,
      );
      expect(
        frameAncestorsAllows(
          {'x-frame-options': 'sameorigin'},
          'https://evil.example/frame',
          page,
        ),
        isFalse,
      );
      expect(
        frameAncestorsAllows(
          {'Content-Security-Policy': "frame-ancestors 'none'"},
          'https://app.example/frame',
          page,
        ),
        isFalse,
      );
      expect(
        frameAncestorsAllows(
          {'content-security-policy': "frame-ancestors 'self'"},
          'https://app.example/frame',
          page,
        ),
        isTrue,
      );
      expect(
        frameAncestorsAllows(
          {
            'Content-Security-Policy':
                'frame-ancestors https://trusted.example *.ok.example',
          },
          'https://sub.ok.example/frame',
          page,
        ),
        isTrue,
      );
      expect(
        frameAncestorsAllows(
          {
            'Content-Security-Policy':
                'frame-ancestors https://trusted.example',
          },
          'https://evil.example/frame',
          page,
        ),
        isFalse,
      );
      expect(
        frameAncestorsAllows(
          {
            'X-Frame-Options': 'SAMEORIGIN',
            'Content-Security-Policy': 'frame-ancestors https://other.example',
          },
          'https://app.example/frame',
          page,
        ),
        isFalse,
      );
    });
  });

  group('Referrer-Policy', () {
    const page = 'https://app.example/secret/path?token=1#frag';
    const sameOriginTarget = 'https://app.example/other';
    const crossOriginTarget = 'https://cdn.other.example/img.png';
    const downgradeTarget = 'http://cdn.other.example/img.png';

    test('parses comma-separated policies with last recognized token', () {
      expect(parseReferrerPolicy('no-referrer'), ReferrerPolicy.noReferrer);
      expect(parseReferrerPolicy('origin, unsafe-url'), ReferrerPolicy.unsafeUrl);
      expect(
        parseReferrerPolicy('bogus, strict-origin'),
        ReferrerPolicy.strictOrigin,
      );
      expect(
        parseReferrerPolicy('unsafe-url, bogus'),
        ReferrerPolicy.unsafeUrl,
      );
      expect(parseReferrerPolicy(''), isNull);
      expect(parseReferrerPolicy(null), isNull);
    });

    test('computes Referer header values for each policy', () {
      expect(referrerHeaderFor('no-referrer', page, crossOriginTarget), isNull);
      expect(
        referrerHeaderFor('origin', page, crossOriginTarget),
        'https://app.example/',
      );
      expect(
        referrerHeaderFor('origin', page, downgradeTarget),
        'https://app.example/',
      );
      expect(
        referrerHeaderFor('same-origin', page, sameOriginTarget),
        'https://app.example/secret/path?token=1',
      );
      expect(referrerHeaderFor('same-origin', page, crossOriginTarget), isNull);
      expect(
        referrerHeaderFor('strict-origin', page, crossOriginTarget),
        'https://app.example/',
      );
      expect(
        referrerHeaderFor('strict-origin', page, downgradeTarget),
        isNull,
      );
      expect(
        referrerHeaderFor(
          'strict-origin-when-cross-origin',
          page,
          sameOriginTarget,
        ),
        'https://app.example/secret/path?token=1',
      );
      expect(
        referrerHeaderFor(
          'strict-origin-when-cross-origin',
          page,
          crossOriginTarget,
        ),
        'https://app.example/',
      );
      expect(
        referrerHeaderFor(
          'strict-origin-when-cross-origin',
          page,
          downgradeTarget,
        ),
        isNull,
      );
      expect(
        referrerHeaderFor('unsafe-url', page, downgradeTarget),
        'https://app.example/secret/path?token=1',
      );
      expect(
        referrerHeaderFor(null, page, crossOriginTarget),
        'https://app.example/secret/path?token=1',
      );
      expect(
        referrerHeaderFor(
          ReferrerPolicy.noReferrer,
          page,
          sameOriginTarget,
        ),
        isNull,
      );
    });
  });

  group('Permissions-Policy', () {
    test('parses allowlists/deny directives into features map', () {
      final policy = parsePermissionsPolicy(
        'geolocation=(self "https://maps.example"), camera=(), '
        'microphone=*, usb=("https://a.example" "https://b.example")',
      );
      expect(policy.features.keys,
          containsAll(['geolocation', 'camera', 'microphone', 'usb']));
      expect(policy.features['camera']!.denied, isTrue);
      expect(policy.features['microphone']!.allowAll, isTrue);
      expect(
        policy.allows(
          'geolocation',
          'https://app.example',
          selfOrigin: 'https://app.example',
        ),
        isTrue,
      );
      expect(
        policy.allows(
          'geolocation',
          'https://maps.example',
          selfOrigin: 'https://app.example',
        ),
        isTrue,
      );
      expect(
        policy.allows(
          'geolocation',
          'https://evil.example',
          selfOrigin: 'https://app.example',
        ),
        isFalse,
      );
      expect(
        policy.allows(
          'camera',
          'https://app.example',
          selfOrigin: 'https://app.example',
        ),
        isFalse,
      );
      expect(policy.allows('microphone', 'https://any.example'), isTrue);
      expect(
        policy.allows('usb', 'https://b.example', selfOrigin: 'https://app.example'),
        isTrue,
      );
      expect(
        policy.allows('usb', 'https://c.example', selfOrigin: 'https://app.example'),
        isFalse,
      );
      expect(policy.allows('fullscreen', 'https://any.example'), isTrue);
    });
  });

  group('HTML sanitizer', () {
    test('removes scripts, event handlers, javascript URLs and active embeds',
        () {
      const dirty = '<div onclick="evil()">'
          '<script>alert(1)</script>'
          '<a href="javascript:alert(1)">bad</a>'
          '<a href="java&#x73;cript:alert(2)">obf</a>'
          '<img src="ok.png" onerror="steal()">'
          '<iframe srcdoc="<script>parent.pwned()</script>"></iframe>'
          '<object data="x.swf"><param name="a" value="b"></object>'
          '<embed src="x.swf">'
          '<p style="width:expression(alert(1))">ok</p>'
          '<a href="https://example.com" title="safe">safe</a>'
          '</div>';
      final clean = sanitizeHtml(dirty);
      expect(clean, isNot(contains('<script')));
      expect(clean, isNot(contains('alert(1)')));
      expect(clean, isNot(contains('onclick')));
      expect(clean, isNot(contains('onerror')));
      expect(clean, isNot(contains('javascript:')));
      expect(clean, isNot(contains('srcdoc')));
      expect(clean, isNot(contains('<iframe')));
      expect(clean, isNot(contains('<object')));
      expect(clean, isNot(contains('<embed')));
      expect(clean, isNot(contains('expression(')));
      expect(clean, contains('<p>ok</p>'));
      expect(clean, contains('<a href="https://example.com" title="safe">safe</a>'));
      expect(clean, contains('<img src="ok.png">'));
    });

    test('preserves safe markup and forms only when allowed', () {
      const safe = '<p>Hello <a href="https://example.com/?a=1&amp;b=2">link</a>'
          '<img src="data:image/png;base64,AAAA" alt="pic"></p>';
      expect(sanitizeHtml(safe), contains('<p>Hello'));
      expect(sanitizeHtml(safe),
          contains('<a href="https://example.com/?a=1&amp;b=2">link</a>'));
      expect(sanitizeHtml(safe), contains('<img src="data:image/png;base64,AAAA" alt="pic">'));

      const form = '<form action="/go"><input name="q" onclick="bad()">'
          '<button type="submit">Go</button></form>';
      final stripped = sanitizeHtml(form);
      expect(stripped, isNot(contains('<form')));
      expect(stripped, isNot(contains('<input')));
      expect(stripped, contains('Go'));
      final kept = sanitizeHtml(form, allowForms: true);
      expect(kept, contains('<form action="/go">'));
      expect(kept, contains('<input name="q">'));
      expect(kept, contains('<button type="submit">Go</button>'));
      expect(kept, isNot(contains('onclick')));
    });
  });

  group('Safe Browsing / phishing', () {
    test('blocklists and heuristics', () {
      expect(
        evaluateSafeBrowsingUrl(
          'https://evil.example/login',
          blockedHosts: const ['evil.example'],
          environment: const {},
        ).allowed,
        isFalse,
      );
      expect(
        evaluateSafeBrowsingUrl(
          'https://sub.evil.example/login',
          blockedHosts: const ['evil.example'],
          environment: const {},
        ).allowed,
        isFalse,
      );
      expect(
        evaluateSafeBrowsingUrl(
          'https://stop.example/x',
          urlBlocklist: const ['*://stop.example/*'],
          environment: const {},
        ).allowed,
        isFalse,
      );
      expect(
        evaluateSafeBrowsingUrl(
          'https://bad.example/x',
          environment: const {'BROWSER_BLOCKLIST': 'bad.example, *.phish.test'},
        ).allowed,
        isFalse,
      );
      expect(
        evaluateSafeBrowsingUrl(
          'https://a.phish.test/x',
          environment: const {'BROWSER_BLOCKLIST': '*.phish.test'},
        ).allowed,
        isFalse,
      );

      final puny = evaluateSafeBrowsingUrl(
        'http://xn--pypal-4ve.com/login',
        environment: const {},
      );
      expect(puny.allowed, isFalse);
      expect(puny.category, 'phishing');

      final atTrick = evaluateSafeBrowsingUrl(
        'http://paypal.com@evil.example/verify',
        environment: const {},
      );
      expect(atTrick.allowed, isFalse);

      final hyphen = evaluateSafeBrowsingUrl(
        'http://pay-pal-secure-login-verify.com/account',
        environment: const {},
      );
      expect(hyphen.allowed, isFalse);

      final longUrl = evaluateSafeBrowsingUrl(
        'https://example.com/${'a' * 300}',
        environment: const {},
      );
      expect(longUrl.allowed, isFalse);

      expect(
        evaluateSafeBrowsingUrl('https://example.com/path', environment: const {})
            .allowed,
        isTrue,
      );
      expect(
        evaluateSafeBrowsingUrl('http://127.0.0.1:8080/img.png',
                environment: const {})
            .allowed,
        isTrue,
      );
    });

    test('PageLoader blocks configured URL before network I/O', () async {
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        hits++;
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><head><title>Ok</title></head><body>ok</body></html>');
        await req.response.close();
      });
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      PageLoader.blockedHosts.add('127.0.0.1:${server.port}');
      Object? error;
      try {
        await PageLoader.fetch(engine, '$base/page');
      } catch (e) {
        error = e;
      }
      expect(error, isA<HttpException>());
      expect('$error', contains('Blocked by Safe Browsing'));
      expect(hits, 0);

      PageLoader.blockedHosts.clear();
      PageLoader.urlBlocklist.add('*://127.0.0.1:${server.port}/blocked*');
      await expectLater(
        PageLoader.fetch(engine, '$base/blocked-page'),
        throwsA(isA<HttpException>()),
      );
      expect(hits, 0);

      PageLoader.urlBlocklist.clear();
      final loaded = await PageLoader.fetch(engine, '$base/page');
      expect(loaded.title, 'Ok');
      expect(hits, 1);
    });
  });

  group('Download scanner', () {
    test('passes clean PNG/PDF and flags disguised executables/EICAR', () {
      final png = Uint8List.fromList([
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d,
      ]);
      final pngReport = scanDownloadBytes('photo.png', png);
      expect(pngReport.riskLevel, 'safe');
      expect(pngReport.flags, isEmpty);

      final pdf = Uint8List.fromList(utf8.encode('%PDF-1.4\n1 0 obj\n<<>>\nendobj\n'));
      final pdfReport = scanDownloadBytes('document.pdf', pdf);
      expect(pdfReport.riskLevel, 'safe');
      expect(pdfReport.flags, isEmpty);

      final mz = Uint8List.fromList([
        0x4d, 0x5a, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00, 0xff, 0xff, 0x00, 0x00,
      ]);
      final mzAsJpg = scanDownloadBytes('photo.jpg', mz);
      expect(mzAsJpg.riskLevel, 'high');
      expect(mzAsJpg.flags, contains('magic_mismatch'));
      expect(mzAsJpg.flags, contains('disguised_executable'));

      final elf = Uint8List.fromList([
        0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      ]);
      final elfAsPdf = scanDownloadBytes('invoice.pdf', elf);
      expect(elfAsPdf.riskLevel, 'high');
      expect(elfAsPdf.flags, contains('disguised_executable'));

      final eicar = Uint8List.fromList(utf8.encode(
        r'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*',
      ));
      final eicarReport = scanDownloadBytes('notes.txt', eicar);
      expect(eicarReport.riskLevel, 'high');
      expect(eicarReport.flags, contains('eicar'));

      final exeReport = scanDownloadBytes('setup.exe', mz);
      expect(exeReport.riskLevel, 'high');
      expect(exeReport.flags, contains('dangerous_extension'));

      final htmlImage = Uint8List.fromList(utf8.encode(
        '<!doctype html><html><body><script>alert(1)</script></body></html>',
      ));
      final disguisedHtml = scanDownloadBytes('photo.png', htmlImage);
      expect(disguisedHtml.riskLevel, 'high');
      expect(disguisedHtml.flags, contains('html_with_script'));
      expect(disguisedHtml.flags, contains('disguised_executable'));

      final oversize = scanDownloadBytes(
        'big.bin',
        Uint8List.fromList(List<int>.filled(32, 1)),
        maxSafeBytes: 8,
      );
      expect(oversize.riskLevel, 'low');
      expect(oversize.flags, contains('oversize'));
    });

    test('flags zip-slip entries and embedded executables', () {
      final mz = <int>[
        0x4d, 0x5a, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00, 0xff, 0xff, 0x00, 0x00,
      ];
      final zip = _buildZip([
        MapEntry('../../escape.txt', utf8.encode('escape')),
        MapEntry('payload.bin', mz),
        MapEntry('readme.txt', utf8.encode('hello')),
      ]);
      final report = scanDownloadBytes('bundle.zip', zip);
      expect(report.riskLevel, 'high');
      expect(report.flags, contains('zip_slip'));
      expect(report.flags, contains('embedded_executable'));

      final cleanZip = _buildZip([
        MapEntry('readme.txt', utf8.encode('hello world')),
      ]);
      final cleanReport = scanDownloadBytes('clean.zip', cleanZip);
      expect(cleanReport.riskLevel, 'safe');
      expect(cleanReport.flags, isEmpty);
    });

    test('scanDownloadFile reads from disk', () async {
      final dir = await Directory.systemTemp.createTemp('rb_dl_scan_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final pdfPath = '${dir.path}/doc.pdf';
      await File(pdfPath).writeAsBytes(
        utf8.encode('%PDF-1.4\nclean\n'),
      );
      final pdfReport = await scanDownloadFile(pdfPath);
      expect(pdfReport.filename, 'doc.pdf');
      expect(pdfReport.riskLevel, 'safe');

      final fakePath = '${dir.path}/fake.jpg';
      await File(fakePath).writeAsBytes([
        0x4d, 0x5a, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00,
      ]);
      final fakeReport = await scanDownloadFile(fakePath);
      expect(fakeReport.riskLevel, 'high');
      expect(fakeReport.flags, contains('disguised_executable'));
    });
  });

  group('PageLoader integration', () {
    test('applies COEP/CORP/referrer/frame/permissions contexts', () async {
      final extServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => extServer.close(force: true));
      final extBase = 'http://127.0.0.1:${extServer.port}';
      final extReferers = <String, List<String?>>{};
      final pngBytes = [137, 80, 78, 71];
      extServer.listen((req) async {
        extReferers
            .putIfAbsent(req.uri.path, () => <String?>[])
            .add(req.headers.value('referer'));
        final res = req.response;
        if (req.uri.path == '/no-corp.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add(pngBytes);
        } else if (req.uri.path == '/corp-cross.png') {
          res.headers.set('Cross-Origin-Resource-Policy', 'cross-origin');
          res.headers.contentType = ContentType('image', 'png');
          res.add(pngBytes);
        } else if (req.uri.path == '/corp-sameorigin.png') {
          res.headers.set('Cross-Origin-Resource-Policy', 'same-origin');
          res.headers.contentType = ContentType('image', 'png');
          res.add(pngBytes);
        } else if (req.uri.path == '/cors.png') {
          res.headers.set('Access-Control-Allow-Origin', '*');
          res.headers.contentType = ContentType('image', 'png');
          res.add(pngBytes);
        } else if (req.uri.path == '/data.json') {
          res.headers.set('Access-Control-Allow-Origin', '*');
          res.headers.contentType = ContentType.json;
          res.write('{"ok":true}');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      String? mainReferer;
      final mainServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => mainServer.close(force: true));
      final pageBase = 'http://127.0.0.1:${mainServer.port}';
      mainServer.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/coep') {
          res.headers.set('Cross-Origin-Opener-Policy', 'same-origin');
          res.headers.set('Cross-Origin-Embedder-Policy', 'require-corp');
          res.headers.set('Referrer-Policy', 'no-referrer');
          res.headers.set('X-Frame-Options', 'DENY');
          res.headers.set('Permissions-Policy', 'geolocation=(self), camera=()');
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>COEP</title></head><body>coep</body></html>');
        } else if (req.uri.path == '/referrer') {
          res.headers.set('Referrer-Policy', 'strict-origin-when-cross-origin');
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Ref</title></head><body>ref</body></html>');
        } else if (req.uri.path == '/img.png') {
          mainReferer = req.headers.value('referer');
          res.headers.contentType = ContentType('image', 'png');
          res.add(pngBytes);
        } else if (req.uri.path == '/plain') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Plain</title></head><body>plain</body></html>');
        } else if (req.uri.path == '/error') {
          res.statusCode = 500;
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Err</title><script>badPageJs()</script>'
              '</head><body><h1>Oops</h1><img src="x" onerror="bad()"></body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      final coepPage = await PageLoader.fetch(engine, '$pageBase/coep');
      expect(coepPage.title, 'COEP');
      expect(PageLoader.activeCrossOriginIsolated, isTrue);
      expect(PageLoader.activeCoopPolicy, CoopPolicy.sameOrigin);
      expect(PageLoader.activeCoepPolicy, CoepPolicy.requireCorp);
      expect(PageLoader.activeReferrerPolicy, ReferrerPolicy.noReferrer);
      expect(
        PageLoader.activeFrameAncestorsAllows('https://evil.example'),
        isFalse,
      );
      expect(PageLoader.activePermissionsPolicyAllows('geolocation', pageBase),
          isTrue);
      expect(PageLoader.activePermissionsPolicyAllows('camera', pageBase),
          isFalse);

      // COEP require-corp blocks cross-origin no-CORP/no-CORS resources.
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/no-corp.png',
          kind: 'image',
          referer: '$pageBase/coep',
        ),
        isNull,
      );
      // CORP cross-origin and CORS-enabled resources are allowed.
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/corp-cross.png',
          kind: 'image',
          referer: '$pageBase/coep',
        ),
        isNotNull,
      );
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/cors.png',
          kind: 'image',
          referer: '$pageBase/coep',
        ),
        isNotNull,
      );
      // Explicit CORP same-origin rejects a cross-origin request.
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/corp-sameorigin.png',
          kind: 'image',
          referer: '$pageBase/coep',
        ),
        isNull,
      );
      // Referrer-Policy: no-referrer suppresses the Referer header.
      expect(extReferers['/corp-cross.png']!.last, isNull);
      expect(extReferers['/cors.png']!.last, isNull);

      // strict-origin-when-cross-origin sends full URL same-origin, origin
      // only cross-origin (both image and fetch()).
      await PageLoader.fetch(engine, '$pageBase/referrer');
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/corp-cross.png',
          kind: 'image',
          referer: '$pageBase/referrer',
        ),
        isNotNull,
      );
      expect(extReferers['/corp-cross.png']!.last, '$pageBase/');
      expect(
        await PageLoader.fetchResource(
          engine,
          '$pageBase/img.png',
          kind: 'image',
          referer: '$pageBase/referrer',
        ),
        isNotNull,
      );
      expect(mainReferer, '$pageBase/referrer');
      final sent = await PageLoader.send(
        engine,
        '$extBase/data.json',
        pageUrl: '$pageBase/referrer',
      );
      expect(sent.status, 200);
      expect(extReferers['/data.json']!.last, '$pageBase/');

      // A plain document without a Referrer-Policy preserves legacy full
      // referer behavior.
      await PageLoader.fetch(engine, '$pageBase/plain');
      expect(PageLoader.activeReferrerPolicy, isNull);
      expect(
        await PageLoader.fetchResource(
          engine,
          '$extBase/corp-cross.png',
          kind: 'image',
          referer: '$pageBase/page',
        ),
        isNotNull,
      );
      expect(extReferers['/corp-cross.png']!.last, '$pageBase/page');

      // Error pages are sanitized.
      final errorPage = await PageLoader.fetch(engine, '$pageBase/error');
      expect(errorPage.title, 'Err');
      expect(errorPage.statusCode, 500);
      expect(errorPage.html, isNot(contains('<script')));
      expect(errorPage.html, isNot(contains('onerror')));
      expect(errorPage.html, contains('Oops'));
    });

    test('optional download scanning hook blocks high-risk fetchResource',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/fake.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add([0x4d, 0x5a, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00]);
        } else if (req.uri.path == '/real.png') {
          res.headers.contentType = ContentType('image', 'png');
          res.add([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
        } else if (req.uri.path == '/') {
          res.headers.contentType = ContentType.html;
          res.write('<html><head><title>Home</title></head><body>home</body></html>');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);
      await PageLoader.fetch(engine, '$base/');

      PageLoader.scanDownloads = true;
      var hookCalls = 0;
      PageLoader.onDownloadScan = (filename, bytes) {
        hookCalls++;
        return scanDownloadBytes(filename, bytes);
      };
      final blocked = await PageLoader.fetchResource(engine, '$base/fake.png');
      expect(blocked, isNull);
      expect(hookCalls, 1);
      expect(PageLoader.lastDownloadScan?.riskLevel, 'high');
      final allowed = await PageLoader.fetchResource(engine, '$base/real.png');
      expect(allowed, isNotNull);
      expect(hookCalls, 2);
      expect(PageLoader.lastDownloadScan?.riskLevel, 'safe');
    });
  });
}

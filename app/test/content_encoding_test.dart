import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/content_encoding.dart';
import 'package:rust_browser/net/page_loader.dart';

void main() {
  group('decodeContentEncodingBytes', () {
    final payload = utf8.encode('hello compressed world');
    final payloadBytes = Uint8List.fromList(payload);

    test('decodes gzip, x-gzip and zlib-wrapped deflate', () {
      expect(
        decodeContentEncodingBytes(gzip.encode(payload), 'gzip'),
        payloadBytes,
      );
      expect(
        decodeContentEncodingBytes(gzip.encode(payload), 'X-GZIP'),
        payloadBytes,
      );
      expect(
        decodeContentEncodingBytes(zlib.encode(payload), 'deflate'),
        payloadBytes,
      );
    });

    test('decodes raw deflate (no zlib wrapper)', () {
      final raw = Uint8List.fromList(ZLibEncoder(raw: true).convert(payload));
      expect(decodeContentEncodingBytes(raw, 'deflate'), payloadBytes);
    });

    test('applies stacked encodings in reverse order and ignores identity', () {
      // Body encoded with deflate first, then gzip.
      final stacked = gzip.encode(zlib.encode(payload));
      expect(
        decodeContentEncodingBytes(stacked, 'deflate, gzip'),
        payloadBytes,
      );
      expect(
        decodeContentEncodingBytes(
          gzip.encode(payload),
          'identity, gzip',
        ),
        payloadBytes,
      );
    });

    test('leaves unknown encodings untouched', () {
      final original = Uint8List.fromList([1, 2, 3, 4]);
      expect(decodeContentEncodingBytes(original, 'br'), original);
      expect(
        decodeContentEncodingBytes(gzip.encode(payload), 'gzip, br'),
        gzip.encode(payload),
      );
      expect(decodeContentEncodingBytes(original, 'identity'), original);
      expect(decodeContentEncodingBytes(original, null), original);
      expect(decodeContentEncodingBytes(const [], 'gzip'), isEmpty);
    });

    test('throws ContentDecodingException for corrupt data', () {
      expect(
        () => decodeContentEncodingBytes([1, 2, 3, 4], 'gzip'),
        throwsA(
          isA<ContentDecodingException>().having(
            (e) => e.encoding,
            'encoding',
            'gzip',
          ),
        ),
      );
      expect(
        () => decodeContentEncodingBytes([9, 9, 9, 9], 'deflate'),
        throwsA(
          isA<ContentDecodingException>().having(
            (e) => e.encoding,
            'encoding',
            'deflate',
          ),
        ),
      );
    });
  });

  group('PageLoader HTTP content encoding', () {
    setUp(() {
      PageLoader.clearSecurityState();
      PageLoader.clearHttpCache(disk: false);
      PageLoader.closeHttpClients();
      PageLoader.maxRetries = 0;
    });

    tearDown(() {
      PageLoader.closeHttpClients();
      PageLoader.clearSecurityState();
      PageLoader.clearHttpCache(disk: false);
      PageLoader.maxRetries = 1;
    });

    test('HTTP/1.1 decodes gzip/x-gzip/deflate and preserves unknown bodies',
        () async {
      final seenAcceptEncoding = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      final text = 'decoded-body-123';
      final textBytes = utf8.encode(text);
      final rawDeflate =
          Uint8List.fromList(ZLibEncoder(raw: true).convert(textBytes));

      server.listen((req) async {
        final accept = req.headers.value('accept-encoding');
        if (accept != null) seenAcceptEncoding.add(accept);
        final res = req.response;
        switch (req.uri.path) {
          case '/gzip':
            res.headers.set('Content-Encoding', 'gzip');
            res.add(gzip.encode(textBytes));
            break;
          case '/x-gzip':
            res.headers.set('Content-Encoding', 'x-gzip');
            res.add(gzip.encode(textBytes));
            break;
          case '/deflate':
            res.headers.set('Content-Encoding', 'deflate');
            res.add(zlib.encode(textBytes));
            break;
          case '/deflate-raw':
            res.headers.set('Content-Encoding', 'deflate');
            res.add(rawDeflate);
            break;
          case '/unknown':
            res.headers.set('Content-Encoding', 'br');
            res.add(utf8.encode('plain-unknown-body'));
            break;
          case '/corrupt-gzip':
            res.headers.set('Content-Encoding', 'gzip');
            res.add([1, 2, 3, 4]);
            break;
          case '/corrupt-deflate':
            res.headers.set('Content-Encoding', 'deflate');
            res.add([9, 9, 9, 9]);
            break;
          case '/deflate-page':
            res.headers.set('Content-Encoding', 'deflate');
            res.headers.contentType = ContentType.html;
            res.add(zlib.encode(utf8.encode(
              '<html><head><title>Deflated</title></head><body>ok</body></html>',
            )));
            break;
          case '/gz.css':
            res.headers.set('Cache-Control', 'no-store');
            res.headers.set('Content-Encoding', 'gzip');
            res.headers.contentType = ContentType('text', 'css');
            res.add(gzip.encode(utf8.encode('.gz{color:#123456}')));
            break;
          case '/deflate.css':
            res.headers.set('Cache-Control', 'no-store');
            res.headers.set('Content-Encoding', 'deflate');
            res.headers.contentType = ContentType('text', 'css');
            res.add(zlib.encode(utf8.encode('.df{color:#654321}')));
            break;
          case '/page':
            res.headers.contentType = ContentType.html;
            res.write('<html><head><title>Encoded</title>'
                '<link rel="stylesheet" href="/gz.css">'
                '<link rel="stylesheet" href="/deflate.css">'
                '</head><body>encoded</body></html>');
            break;
          default:
            res.statusCode = 404;
        }
        await res.close();
      });

      final engine = BrowserEngine.open();
      addTearDown(engine.dispose);

      for (final path in const [
        '/gzip',
        '/x-gzip',
        '/deflate',
        '/deflate-raw',
      ]) {
        final resp = await PageLoader.send(engine, '$base$path');
        expect(resp.status, 200, reason: path);
        expect(resp.body, text, reason: path);
      }
      expect(seenAcceptEncoding, isNotEmpty);
      expect(seenAcceptEncoding.every((h) => h.contains('gzip')), isTrue);
      expect(seenAcceptEncoding.every((h) => h.contains('deflate')), isTrue);

      final unknown = await PageLoader.send(engine, '$base/unknown');
      expect(unknown.status, 200);
      expect(unknown.body, 'plain-unknown-body');

      await expectLater(
        PageLoader.send(engine, '$base/corrupt-gzip'),
        throwsA(isA<HttpException>()),
      );
      await expectLater(
        PageLoader.send(engine, '$base/corrupt-deflate'),
        throwsA(isA<HttpException>()),
      );

      final page = await PageLoader.fetch(engine, '$base/deflate-page');
      expect(page.title, 'Deflated');
      expect(page.statusCode, 200);

      final cssPage = await PageLoader.fetch(engine, '$base/page');
      expect(cssPage.css, contains('.gz{color:#123456}'));
      expect(cssPage.css, contains('.df{color:#654321}'));
    });
  });
}

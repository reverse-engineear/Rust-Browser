import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/page_loader.dart';

class _Received {
  final String method;
  final String path;
  final String? contentType;
  final Uint8List bytes;

  _Received({
    required this.method,
    required this.path,
    required this.contentType,
    required this.bytes,
  });

  String get text => latin1.decode(bytes);
}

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

  test('sendMultipart uploads fields and binary file bytes', () async {
    final tmp = Directory.systemTemp.createTempSync('rb_upload_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final fileBytes = <int>[0x00, 0x01, 0xFE, 0xFF, 0x0A, 0x0D, 0x41, 0x42];
    final file = File('${tmp.path}/sample.bin');
    file.writeAsBytesSync(fileBytes);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received = <_Received>[];
    server.listen((req) async {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in req) {
        builder.add(chunk);
      }
      received.add(_Received(
        method: req.method,
        path: req.uri.path,
        contentType: req.headers.value('content-type'),
        bytes: builder.takeBytes(),
      ));
      req.response.headers.contentType = ContentType('text', 'plain');
      req.response.write('ok');
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);

    final res = await PageLoader.sendMultipart(
      engine,
      'http://127.0.0.1:${server.port}/upload',
      fields: const [
        {'name': 'title', 'value': 'Hello multipart'},
        {'name': 'notes', 'value': 'line one\r\nline two'},
      ],
      files: [
        {
          'name': 'upload',
          'path': file.path,
          'filename': 'sample.bin',
        },
      ],
      pageUrl: 'http://127.0.0.1:${server.port}/form',
    );
    expect(res.status, 200);
    expect(res.body, 'ok');
    expect(received, hasLength(1));
    final req = received.single;
    expect(req.method, 'POST');
    expect(req.path, '/upload');
    expect(req.contentType, isNotNull);
    expect(req.contentType!, startsWith('multipart/form-data; boundary='));
    final boundary = req.contentType!.split('boundary=').last;
    final text = req.text;
    expect(text, startsWith('--$boundary\r\n'));
    expect(text, endsWith('--$boundary--\r\n'));
    expect(
      text,
      contains('Content-Disposition: form-data; name="title"\r\n\r\n'
          'Hello multipart\r\n'),
    );
    expect(
      text,
      contains('Content-Disposition: form-data; name="notes"\r\n\r\n'
          'line one\r\nline two\r\n'),
    );
    expect(
      text,
      contains('Content-Disposition: form-data; name="upload"; '
          'filename="sample.bin"\r\nContent-Type: application/octet-stream\r\n\r\n'),
    );
    final headerEnd =
        text.indexOf('filename="sample.bin"') + 'filename="sample.bin"'.length;
    final dataStart = text.indexOf('\r\n\r\n', headerEnd) + 4;
    final stored = req.bytes.sublist(dataStart, dataStart + fileBytes.length);
    expect(stored, equals(fileBytes));
    final afterFile = req.bytes.sublist(dataStart + fileBytes.length);
    expect(
      latin1.decode(afterFile.take(2).toList()),
      '\r\n',
    );
    expect(text.substring(text.indexOf('--$boundary--')), '--$boundary--\r\n');
  });

  test('missing local file is sent as an error text part', () async {
    final tmp = Directory.systemTemp.createTempSync('rb_upload_missing_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    _Received? received;
    server.listen((req) async {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in req) {
        builder.add(chunk);
      }
      received = _Received(
        method: req.method,
        path: req.uri.path,
        contentType: req.headers.value('content-type'),
        bytes: builder.takeBytes(),
      );
      req.response.write('done');
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final missing = '${tmp.path}/not-here.txt';
    final res = await PageLoader.sendMultipart(
      engine,
      'http://127.0.0.1:${server.port}/upload',
      fields: const [
        {'name': 'caption', 'value': 'still delivered'},
      ],
      files: [
        {'name': 'upload', 'path': missing, 'filename': 'not-here.txt'},
      ],
    );
    expect(res.status, 200);
    expect(received, isNotNull);
    final text = received!.text;
    expect(text, contains('name="caption"\r\n\r\nstill delivered\r\n'));
    expect(
      text,
      contains('Content-Disposition: form-data; name="upload"\r\n\r\n'),
    );
    expect(text, contains('Error: file not found: $missing'));
    expect(text, isNot(contains('filename="not-here.txt"')));
  });

  test('PageLoader.fetch posts multipart data as a document request', () async {
    final tmp = Directory.systemTemp.createTempSync('rb_upload_doc_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/report.txt');
    file.writeAsStringSync('report body 123');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    _Received? received;
    server.listen((req) async {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in req) {
        builder.add(chunk);
      }
      received = _Received(
        method: req.method,
        path: req.uri.path,
        contentType: req.headers.value('content-type'),
        bytes: builder.takeBytes(),
      );
      req.response.headers.contentType = ContentType('text', 'html');
      req.response.write(
        '<html><head><title>Uploaded</title></head>'
        '<body><h1 id="out">Received</h1></body></html>',
      );
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final loaded = await PageLoader.fetch(
      engine,
      'http://127.0.0.1:${server.port}/save',
      multipartFields: const [
        {'name': 'title', 'value': 'Document upload'},
      ],
      multipartFiles: [
        {'name': 'attachment', 'path': file.path},
      ],
    );
    expect(loaded.title, 'Uploaded');
    expect(loaded.statusCode, 200);
    expect(loaded.html, contains('Received'));
    expect(received, isNotNull);
    expect(received!.method, 'POST');
    expect(received!.path, '/save');
    expect(
        received!.contentType!, startsWith('multipart/form-data; boundary='));
    final text = received!.text;
    expect(text, contains('name="title"\r\n\r\nDocument upload\r\n'));
    expect(
      text,
      contains('name="attachment"; filename="report.txt"\r\n'
          'Content-Type: application/octet-stream\r\n\r\n'
          'report body 123\r\n'),
    );
  });

  test('multipart uploads enforce file count and size limits', () async {
    final tmp = Directory.systemTemp.createTempSync('rb_upload_limits_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/big.bin');
    file.writeAsBytesSync(List<int>.filled(32, 0x7A));
    final oldMaxFiles = PageLoader.maxUploadFiles;
    final oldMaxFileBytes = PageLoader.maxUploadFileBytes;
    addTearDown(() {
      PageLoader.maxUploadFiles = oldMaxFiles;
      PageLoader.maxUploadFileBytes = oldMaxFileBytes;
    });
    PageLoader.maxUploadFiles = 1;
    await expectLater(
      PageLoader.buildMultipartBody(
        files: [
          {'name': 'a', 'path': file.path},
          {'name': 'b', 'path': file.path},
        ],
      ),
      throwsA(isA<HttpException>()),
    );
    PageLoader.maxUploadFiles = oldMaxFiles;
    PageLoader.maxUploadFileBytes = 8;
    await expectLater(
      PageLoader.buildMultipartBody(
        files: [
          {'name': 'a', 'path': file.path},
        ],
      ),
      throwsA(isA<HttpException>()),
    );
    PageLoader.maxUploadFileBytes = oldMaxFileBytes;
    final payload = await PageLoader.buildMultipartBody(
      fields: const [
        {'name': 'k', 'value': 'v'},
      ],
      files: [
        {'name': 'a', 'path': file.path},
      ],
    );
    expect(payload.contentType, contains('boundary='));
    expect(payload.bytes, isNotEmpty);
  });
}

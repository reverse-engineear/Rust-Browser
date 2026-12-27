import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/http2_client.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/subresource_scheduler.dart';
import 'package:rust_browser/net/integrity.dart';

Uint8List _frameBytes(int type, int flags, int streamId, List<int> payload) {
  final out = Uint8List(9 + payload.length);
  final len = payload.length;
  out[0] = (len >> 16) & 0xff;
  out[1] = (len >> 8) & 0xff;
  out[2] = len & 0xff;
  out[3] = type;
  out[4] = flags;
  out[5] = (streamId >> 24) & 0x7f;
  out[6] = (streamId >> 16) & 0xff;
  out[7] = (streamId >> 8) & 0xff;
  out[8] = streamId & 0xff;
  out.setRange(9, 9 + len, payload);
  return out;
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 4),
  String reason = 'condition',
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw StateError('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _H2PerfConnection {
  final Socket socket;
  final _H2PerfServer server;
  final List<int> _rx = <int>[];
  late final HpackDecoder _decoder = HpackDecoder();
  late final HpackEncoder _encoder =
      HpackEncoder(maxTableSize: 4096, useHuffman: false);
  bool _prefaceDone = false;
  bool closed = false;
  int? _pendingHeaderStream;
  bool _pendingHeaderEndStream = false;
  final List<int> _pendingHeader = <int>[];

  _H2PerfConnection(this.socket, this.server) {
    socket.listen(_onData, onError: (_) => _close(), onDone: _close);
    // Server connection preface: SETTINGS frame.
    _writeFrame(Http2FrameType.settings, 0, 0, const <int>[]);
  }

  void _close() {
    if (closed) return;
    closed = true;
    try {
      socket.destroy();
    } catch (_) {}
  }

  void destroy() => _close();

  void _writeFrame(int type, int flags, int streamId, List<int> payload) {
    if (closed) return;
    try {
      socket.add(_frameBytes(type, flags, streamId, payload));
    } catch (_) {
      _close();
    }
  }

  void _onData(List<int> chunk) {
    if (closed) return;
    _rx.addAll(chunk);
    _drain();
  }

  void _drain() {
    var offset = 0;
    if (!_prefaceDone) {
      const preface = <int>[
        0x50, 0x52, 0x49, 0x20, 0x2a, 0x20, 0x48, 0x54, 0x54, 0x50, 0x2f,
        0x32, 0x2e, 0x30, 0x0d, 0x0a, 0x0d, 0x0a, 0x53, 0x4d, 0x0d, 0x0a,
        0x0d, 0x0a,
      ];
      if (_rx.length < preface.length) return;
      for (var i = 0; i < preface.length; i++) {
        if (_rx[i] != preface[i]) {
          _close();
          return;
        }
      }
      offset = preface.length;
      _prefaceDone = true;
    }
    while (_rx.length - offset >= 9 && !closed) {
      final len = (_rx[offset] << 16) |
          (_rx[offset + 1] << 8) |
          _rx[offset + 2];
      if (_rx.length - offset < 9 + len) break;
      final type = _rx[offset + 3];
      final flags = _rx[offset + 4];
      final streamId = ((_rx[offset + 5] & 0x7f) << 24) |
          (_rx[offset + 6] << 16) |
          (_rx[offset + 7] << 8) |
          _rx[offset + 8];
      final payload =
          Uint8List.fromList(_rx.sublist(offset + 9, offset + 9 + len));
      offset += 9 + len;
      _handleFrame(type, flags, streamId, payload);
    }
    if (offset > 0) _rx.removeRange(0, offset);
  }

  void _handleFrame(int type, int flags, int streamId, Uint8List payload) {
    switch (type) {
      case Http2FrameType.settings:
        if ((flags & Http2Flags.ack) == 0) {
          _writeFrame(Http2FrameType.settings, Http2Flags.ack, 0,
              const <int>[]);
        }
      case Http2FrameType.ping:
        if ((flags & Http2Flags.ack) == 0 && payload.length == 8) {
          _writeFrame(Http2FrameType.ping, Http2Flags.ack, 0, payload);
        }
      case Http2FrameType.headers:
        var start = 0;
        var end = payload.length;
        if ((flags & Http2Flags.padded) != 0 && payload.isNotEmpty) {
          final pad = payload[0];
          start = 1;
          end = math.max(start, payload.length - pad);
        }
        if ((flags & Http2Flags.priority) != 0 && start + 5 <= end) {
          start += 5;
        }
        _pendingHeader.addAll(payload.sublist(start, end));
        _pendingHeaderEndStream = (flags & Http2Flags.endStream) != 0;
        if ((flags & Http2Flags.endHeaders) != 0) {
          _finishHeaders(streamId);
        } else {
          _pendingHeaderStream = streamId;
        }
      case Http2FrameType.continuation:
        if (_pendingHeaderStream == streamId) {
          _pendingHeader.addAll(payload);
          if ((flags & Http2Flags.endHeaders) != 0) {
            _finishHeaders(streamId);
          }
        }
      case Http2FrameType.data:
        if ((flags & Http2Flags.endStream) != 0) {
          server.requests.add('DATA:$streamId');
        }
      default:
        break;
    }
  }

  void _finishHeaders(int streamId) {
    final block = List<int>.from(_pendingHeader);
    _pendingHeader.clear();
    _pendingHeaderStream = null;
    List<HpackHeader> decoded;
    try {
      decoded = _decoder.decode(block);
    } catch (_) {
      return;
    }
    var method = 'GET';
    var path = '/';
    final headers = <String, List<String>>{};
    for (final h in decoded) {
      if (h.name == ':method') {
        method = h.value;
      } else if (h.name == ':path') {
        path = h.value;
      } else if (h.name.startsWith(':')) {
        continue;
      } else {
        headers.putIfAbsent(h.name, () => <String>[]).add(h.value);
      }
    }
    if (!_pendingHeaderEndStream && method != 'GET') {
      // The client sends an end-stream DATA frame for bodies; only GET/HEAD
      // are used by this performance fixture.
      return;
    }
    server.requests.add('$method $path');
    server._startRoute(this, streamId, path, headers);
  }

  void sendResponse(
    int streamId,
    int status,
    Map<String, String> headers,
    List<int> body,
  ) {
    if (closed) return;
    final headerList = <HpackHeader>[
      HpackHeader(':status', '$status'),
      for (final entry in headers.entries)
        HpackHeader(entry.key.toLowerCase(), entry.value),
      HpackHeader('content-length', '${body.length}'),
    ];
    _writeFrame(
      Http2FrameType.headers,
      Http2Flags.endHeaders,
      streamId,
      _encoder.encode(headerList),
    );
    if (body.isNotEmpty) {
      _writeFrame(
        Http2FrameType.data,
        Http2Flags.endStream,
        streamId,
        body,
      );
    } else {
      _writeFrame(
        Http2FrameType.headers,
        Http2Flags.endHeaders | Http2Flags.endStream,
        streamId,
        const <int>[],
      );
    }
  }
}

class _H2PerfServer {
  final ServerSocket _server;
  final List<_H2PerfConnection> connections = <_H2PerfConnection>[];
  final List<String> requests = <String>[];
  final List<String> errors = <String>[];
  int activeRoutes = 0;
  int maxActiveRoutes = 0;
  bool _closed = false;

  _H2PerfServer._(this._server) {
    _server.listen((socket) {
      if (_closed) {
        socket.destroy();
        return;
      }
      connections.add(_H2PerfConnection(socket, this));
    });
  }

  static Future<_H2PerfServer> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _H2PerfServer._(server);
  }

  int get port => _server.port;

  void _startRoute(
    _H2PerfConnection connection,
    int streamId,
    String path,
    Map<String, List<String>> headers,
  ) {
    activeRoutes++;
    if (activeRoutes > maxActiveRoutes) maxActiveRoutes = activeRoutes;
    unawaited(_route(connection, streamId, path, headers).catchError((Object e) {
      errors.add('$e');
    }).whenComplete(() {
      activeRoutes = math.max(0, activeRoutes - 1);
    }));
  }

  Future<void> _route(
    _H2PerfConnection connection,
    int streamId,
    String rawPath,
    Map<String, List<String>> headers,
  ) async {
    final path = Uri.parse(rawPath).path;
    if (path == '/page') {
      final html = '<html><head><title>H2 Perf</title>'
          '<link rel="stylesheet" href="/style.css"></head><body>'
          '<script src="/a.js"></script><script src="/b.js"></script>'
          '<script src="/c.js"></script></body></html>';
      connection.sendResponse(
        streamId,
        200,
        const {'content-type': 'text/html; charset=utf-8'},
        utf8.encode(html),
      );
      return;
    }
    if (path == '/style.css') {
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final gz = gzip.encode(utf8.encode('.h2-gzip { color: #abcdef; }'));
      connection.sendResponse(
        streamId,
        200,
        const {
          'content-type': 'text/css',
          'content-encoding': 'gzip',
          'cache-control': 'max-age=60',
        },
        gz,
      );
      return;
    }
    if (path.startsWith('/')) {
      final acceptEncoding =
          headers['accept-encoding']?.join(',') ?? 'none';
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final name = path.endsWith('.js') ? path.substring(1) : path;
      final body = utf8.encode('/* $name gzip-ok=$acceptEncoding */');
      connection.sendResponse(
        streamId,
        200,
        const {
          'content-type': 'text/javascript',
          'cache-control': 'max-age=60',
        },
        body,
      );
      return;
    }
    connection.sendResponse(
      streamId,
      404,
      const {'content-type': 'text/plain'},
      utf8.encode('missing'),
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close();
    for (final connection in connections) {
      connection.destroy();
    }
  }
}

void main() {
  late Directory cacheDir;

  setUp(() {
    cacheDir = Directory.systemTemp.createTempSync('rb_net_perf_');
    PageLoader.httpCacheDirOverride = cacheDir.path;
    PageLoader.proxyOverride = null;
    PageLoader.tlsStrict = true;
    PageLoader.enableHttp2 = true;
    PageLoader.subresourceMaxConcurrency = 8;
    PageLoader.subresourcePerHostConcurrency = 6;
    PageLoader.prefetchSubresources = true;
    PageLoader.requestTimeout = const Duration(seconds: 20);
    PageLoader.maxRetries = 1;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
    PageLoader.resetNetworkMetrics();
  });

  tearDown(() async {
    PageLoader.cancelActiveLoads();
    PageLoader.closeHttpClients();
    PageLoader.http2PriorKnowledgeHosts.clear();
    PageLoader.enableHttp2 = true;
    PageLoader.subresourceMaxConcurrency = 8;
    PageLoader.subresourcePerHostConcurrency = 6;
    PageLoader.prefetchSubresources = true;
    PageLoader.requestTimeout = const Duration(seconds: 20);
    PageLoader.maxRetries = 1;
    PageLoader.clearSecurityState();
    PageLoader.clearHttpCache(disk: false);
    PageLoader.httpCacheDirOverride = null;
    PageLoader.resetNetworkMetrics();
    try {
      cacheDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('SubresourceScheduler', () {
    test('caps global and per-host concurrency with stable result order',
        () async {
      final scheduler = SubresourceScheduler(
        maxConcurrency: 3,
        perHostConcurrency: 2,
      );
      final items = <({String host, int index})>[
        (host: 'https://a.test/0.js', index: 0),
        (host: 'https://a.test/1.js', index: 1),
        (host: 'https://a.test/2.js', index: 2),
        (host: 'https://b.test/3.js', index: 3),
        (host: 'https://a.test/4.js', index: 4),
        (host: 'https://b.test/5.js', index: 5),
        (host: 'https://b.test/6.js', index: 6),
      ];
      var active = 0;
      var maxActive = 0;
      final hostActive = <String, int>{};
      final hostMax = <String, int>{};
      final results = await scheduler.scheduleAll<({String host, int index}), int>(
        items,
        (item) async {
          active++;
          if (active > maxActive) maxActive = active;
          final host = Uri.parse(item.host).host;
          hostActive[host] = (hostActive[host] ?? 0) + 1;
          if (hostActive[host]! > (hostMax[host] ?? 0)) {
            hostMax[host] = hostActive[host]!;
          }
          // Complete later items first to prove result ordering is stable.
          await Future<void>.delayed(
            Duration(milliseconds: 15 + (items.length - item.index) * 3),
          );
          active--;
          hostActive[host] = hostActive[host]! - 1;
          return item.index * 10;
        },
        hostOf: (item) => item.host,
      );
      expect(results, [for (var i = 0; i < items.length; i++) i * 10]);
      expect(maxActive, lessThanOrEqualTo(3));
      expect(maxActive, greaterThanOrEqualTo(2));
      expect(hostMax['a.test'], 2);
      expect(hostMax['b.test']! <= 2, isTrue);
      final stats = scheduler.stats;
      expect(stats.scheduled, items.length);
      expect(stats.started, items.length);
      expect(stats.completed, items.length);
      expect(stats.failed, 0);
      expect(stats.peakConcurrency, maxActive);
      expect(stats.peakPerHost['a.test'], 2);
      expect(stats.active, 0);
      expect(stats.pending, 0);
    });

    test('cancellation stops queued tasks, fails waiters promptly and is fail-soft',
        () async {
      final token = SubresourceCancelToken();
      final scheduler = SubresourceScheduler(
        maxConcurrency: 1,
        perHostConcurrency: 1,
        cancelToken: token,
      );
      final gate = Completer<void>();
      var started = 0;
      final future1 = scheduler.run<int>(() async {
        started++;
        await gate.future;
        return 1;
      }, host: 'https://a.test/1.js');
      // Give queued entries their cancel-error listeners before cancelling.
      final future2 = scheduler.run<int>(() async {
        started++;
        return 2;
      }, host: 'https://a.test/2.js');
      final future3 = scheduler.run<int>(() async {
        started++;
        return 3;
      }, host: 'https://b.test/3.js');
      await _waitFor(() => started == 1, reason: 'first task started');
      final expect1 =
          expectLater(future1, throwsA(isA<SubresourceCancelledException>()));
      final expect2 =
          expectLater(future2, throwsA(isA<SubresourceCancelledException>()));
      final expect3 =
          expectLater(future3, throwsA(isA<SubresourceCancelledException>()));
      final sw = Stopwatch()..start();
      token.cancel();
      await Future.wait<dynamic>(<Future<dynamic>>[expect1, expect2, expect3]);
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(started, 1, reason: 'queued tasks must never start');
      expect(scheduler.stats.cancelled, greaterThanOrEqualTo(3));
      expect(scheduler.activeCount, 0);
      expect(scheduler.pendingCount, 0);
      gate.complete();
      await Future<void>.delayed(Duration.zero);

      final token2 = SubresourceCancelToken();
      final scheduler2 = SubresourceScheduler(
        maxConcurrency: 1,
        perHostConcurrency: 1,
        cancelToken: token2,
      );
      final gate2 = Completer<void>();
      final resultsFuture = scheduler2.scheduleAll<int, String>(
        <int>[1, 2, 3],
        (value) async {
          await gate2.future;
          return 'ok$value';
        },
        hostOf: (_) => 'https://a.test/x.js',
        onCancel: (_) => 'cancelled',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      token2.cancel();
      final results = await resultsFuture.timeout(const Duration(seconds: 1));
      expect(results, ['cancelled', 'cancelled', 'cancelled']);
      gate2.complete();
    });

    test('fail-soft per-resource errors do not abort other scheduled work',
        () async {
      final scheduler = SubresourceScheduler(maxConcurrency: 2);
      final results = await scheduler.scheduleAll<int, String>(
        <int>[1, 2, 3, 4],
        (value) async {
          if (value == 2) throw StateError('boom $value');
          return 'v$value';
        },
        hostOf: (_) => 'https://h.test/r.js',
        onError: (item, error) => 'err$item',
      );
      expect(results, ['v1', 'err2', 'v3', 'v4']);
      expect(scheduler.stats.failed, 1);
      expect(scheduler.stats.completed, 3);
    });
  });

  test(
      'page load fetches scripts, CSS imports, module graph and images concurrently with deterministic order',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final hits = <String, int>{};
    var active = 0;
    var maxActive = 0;
    const resourceDelay = Duration(milliseconds: 80);

    Future<void> respond(HttpRequest req, String path, String body,
        {String contentType = 'text/plain', bool cacheable = true}) async {
      if (cacheable) {
        req.response.headers.set('Cache-Control', 'max-age=120');
      }
      req.response.headers.contentType = ContentType.parse(contentType);
      req.response.write(body);
      await req.response.close();
    }

    server.listen((req) async {
      final path = req.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      if (path == '/page') {
        req.response.headers.contentType = ContentType.html;
        req.response.headers.set('Cache-Control', 'no-store');
        req.response.write('''
<html><head><title>Perf Page</title>
<link rel="stylesheet" href="/css/a.css">
<link rel="stylesheet" href="/css/b.css">
</head><body>
<img src="/img/hero.png" srcset="/img/hero-1x.png 1x, /img/hero-2x.png 2x">
<script src="/js/s0.js"></script>
<script src="/js/s1.js"></script>
<script src="/js/s2.js"></script>
<script src="/js/s3.js"></script>
<script src="/js/s4.js"></script>
<script src="/js/s5.js"></script>
<script type="module" src="/mod/main.js"></script>
<img src="/img/hero.png">
</body></html>
''');
        await req.response.close();
        return;
      }
      if (path == '/mod/main.js') {
        await Future<void>.delayed(resourceDelay);
        await respond(req, path,
            "import './dep1.js';import './dep2.js';import './dep3.js';window.__mod=1;",
            contentType: 'text/javascript');
        return;
      }
      if (path == '/mod/dep1.js' ||
          path == '/mod/dep2.js' ||
          path == '/mod/dep3.js') {
        await Future<void>.delayed(resourceDelay);
        await respond(req, path, '/* $path */ export const v = 1;',
            contentType: 'text/javascript');
        return;
      }
      if (path == '/font/f1.woff2' ||
          path.startsWith('/img/') ||
          path.startsWith('/js/') ||
          path.startsWith('/css/')) {
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(resourceDelay);
        active--;
        if (path == '/img/missing.png') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        if (path.startsWith('/js/')) {
          await respond(req, path, '/* ${path.substring(4)} */ window.__s = 1;',
              contentType: 'text/javascript');
        } else if (path == '/css/a.css') {
          await respond(
            req,
            path,
            '@import "import1.css";\n@import "import2.css";\n.a{background:url("/img/bg.png")}\n@font-face{src:url("/font/f1.woff2")}',
            contentType: 'text/css',
          );
        } else if (path == '/css/import1.css') {
          await respond(req, path, '.import1{color:red}',
              contentType: 'text/css');
        } else if (path == '/css/import2.css') {
          await respond(req, path, '.import2{color:blue}',
              contentType: 'text/css');
        } else if (path == '/css/b.css') {
          await respond(req, path, '.b{color:green}', contentType: 'text/css');
        } else if (path.startsWith('/img/')) {
          req.response.headers.set('Cache-Control', 'max-age=120');
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(const <int>[137, 80, 78, 71]);
          await req.response.close();
        } else {
          req.response.headers.set('Cache-Control', 'max-age=120');
          req.response.headers.contentType = ContentType('font', 'woff2');
          req.response.add(const <int>[0x77, 0x4f, 0x46, 0x32]);
          await req.response.close();
        }
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    PageLoader.subresourceMaxConcurrency = 4;
    PageLoader.subresourcePerHostConcurrency = 4;
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);

    final page = await PageLoader.fetch(engine, '$base/page');
    expect(page.title, 'Perf Page');
    final metrics = PageLoader.networkMetrics;
    expect(maxActive, lessThanOrEqualTo(4));
    expect(maxActive, greaterThanOrEqualTo(2));
    expect(metrics.pageLoads, 1);
    expect(metrics.lastPageLoadMs, greaterThan(0));
    expect(metrics.peakConcurrency, lessThanOrEqualTo(4));
    expect(metrics.peakConcurrency, greaterThanOrEqualTo(2));
    expect(metrics.requests, greaterThanOrEqualTo(20));
    expect(metrics.bytes, greaterThan(0));
    expect(metrics.totalMs, greaterThan(0));
    expect(metrics.schedulerPeakConcurrency, lessThanOrEqualTo(4));
    expect(metrics.schedulerPeakConcurrency, greaterThanOrEqualTo(2));

    // Scripts preserve document order and are inlined.
    var lastScriptIndex = -1;
    for (var i = 0; i < 6; i++) {
      final idx = page.html.indexOf('/* s$i.js */');
      expect(idx, greaterThan(lastScriptIndex), reason: 'script s$i order');
      lastScriptIndex = idx;
    }
    expect(page.html, isNot(contains('src="/js/s0.js')));
    // CSS output order: external sheet order, @import order inside a.css.
    final css = page.css;
    expect(css.indexOf('.import1'), greaterThanOrEqualTo(0));
    expect(css.indexOf('.import1'), lessThan(css.indexOf('.import2')));
    expect(css.indexOf('.import2'), lessThan(css.indexOf('.a{')));
    expect(css.indexOf('.a{'), lessThan(css.indexOf('.b{')));
    expect(css, contains('url("$base/img/bg.png")'));
    // Module graph main + deps in deterministic source order.
    final moduleKeys = page.modules.keys.toList();
    expect(moduleKeys.first, '$base/mod/main.js');
    expect(moduleKeys.indexOf('$base/mod/dep1.js'),
        lessThan(moduleKeys.indexOf('$base/mod/dep2.js')));
    expect(moduleKeys.indexOf('$base/mod/dep2.js'),
        lessThan(moduleKeys.indexOf('$base/mod/dep3.js')));
    // All prefetched resources fetched exactly once.
    for (final path in <String>[
      '/js/s0.js',
      '/js/s5.js',
      '/css/a.css',
      '/css/import1.css',
      '/css/import2.css',
      '/css/b.css',
      '/mod/main.js',
      '/mod/dep1.js',
      '/mod/dep2.js',
      '/mod/dep3.js',
      '/img/hero.png',
      '/img/hero-1x.png',
      '/img/hero-2x.png',
      '/img/bg.png',
      '/font/f1.woff2',
    ]) {
      expect(hits[path], 1, reason: '$path hits');
    }

    // Cached resources are served from memory on a repeat load; only the
    // top-level document (no-store/fetch bypass) hits the network.
    PageLoader.resetNetworkMetrics();
    final page2 = await PageLoader.fetch(engine, '$base/page');
    expect(page2.css, page.css);
    expect(page2.modules, page.modules);
    expect(hits['/js/s0.js'], 1);
    expect(hits['/css/import1.css'], 1);
    expect(hits['/img/hero.png'], 1);
    expect(hits['/mod/dep3.js'], 1);
    final metrics2 = PageLoader.networkMetrics;
    expect(metrics2.requests, 1);
    expect(metrics2.cacheHits, greaterThanOrEqualTo(15));
    expect(metrics2.cacheMisses, 0);

    // A later fetchResource for a prefetched cacheable image is a cache hit.
    final img = await PageLoader.fetchResource(engine, '$base/img/hero.png');
    expect(img, isNotNull);
    expect(hits['/img/hero.png'], 1);
  });

  test('per-host limit and global concurrency cap are enforced on the wire',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final hits = <String, int>{};
    var active = 0;
    var maxActive = 0;

    server.listen((req) async {
      final path = req.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      if (path == '/page-host') {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><head><title>Host Cap</title></head><body>'
            '${List.generate(8, (i) => '<script src="/s$i.js"></script>').join()}'
            '</body></html>');
        await req.response.close();
        return;
      }
      if (path == '/page-global') {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><head><title>Global Cap</title></head><body>'
            '${List.generate(9, (i) => '<script src="/g$i.js"></script>').join()}'
            '</body></html>');
        await req.response.close();
        return;
      }
      if (path.startsWith('/s') || path.startsWith('/g')) {
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 80));
        active--;
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write('/* $path */');
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);

    // Warm up engine/HTTP connection setup so timings compare steady-state
    // subresource scheduling rather than first-request startup.
    PageLoader.subresourceMaxConcurrency = 8;
    PageLoader.subresourcePerHostConcurrency = 8;
    await PageLoader.fetch(engine, '$base/page-host');
    PageLoader.clearHttpCache(disk: false);
    PageLoader.resetNetworkMetrics();
    maxActive = 0;

    PageLoader.subresourceMaxConcurrency = 8;
    PageLoader.subresourcePerHostConcurrency = 2;
    await PageLoader.fetch(engine, '$base/page-host');
    expect(maxActive, lessThanOrEqualTo(2));
    expect(maxActive, greaterThanOrEqualTo(2));
    expect(PageLoader.networkMetrics.schedulerPeakConcurrency,
        lessThanOrEqualTo(2));

    PageLoader.clearHttpCache(disk: false);
    maxActive = 0;
    PageLoader.subresourceMaxConcurrency = 3;
    PageLoader.subresourcePerHostConcurrency = 6;
    PageLoader.resetNetworkMetrics();
    await PageLoader.fetch(engine, '$base/page-global');
    expect(maxActive, lessThanOrEqualTo(3));
    expect(maxActive, greaterThanOrEqualTo(2));
    expect(PageLoader.networkMetrics.schedulerPeakConcurrency,
        lessThanOrEqualTo(3));
  });

  test('SRI, CSP, service-worker interception and failed resources are fail-soft',
      () async {
    final ext = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => ext.close(force: true));
    final extHit = <String, int>{};
    ext.listen((req) async {
      extHit[req.uri.path] = (extHit[req.uri.path] ?? 0) + 1;
      req.response.headers.contentType = ContentType('text', 'javascript');
      req.response.write('window.__extExecuted = 1;');
      await req.response.close();
    });
    final extBase = 'http://127.0.0.1:${ext.port}';

    final hits = <String, int>{};
    const swSource = r'''
      self.addEventListener('fetch', e => {
        const u = new URL(e.request.url);
        if (u.pathname === '/sw-style.css') {
          e.respondWith(new Response('.from-sw { color: #123456; }', {
            status: 200, headers: { 'content-type': 'text/css' }
          }));
        } else if (u.pathname === '/img/ok.png') {
          e.respondWith(new Response('SWIMG', {
            status: 200, headers: { 'content-type': 'image/png' }
          }));
        }
      });
    ''';
    const goodSource = 'window.__good = 1;';
    const badSource = 'window.__bad = 1;';
    final goodSri = sriHashForBytes(utf8.encode(goodSource), 'sha384');
    final badSri = sriHashForBytes(utf8.encode('other'), 'sha384');

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      if (path == '/register') {
        req.response.headers.contentType = ContentType.html;
        req.response.write(
            '<html><head><title>Register</title></head><body>'
            '<script>navigator.serviceWorker.register("/sw.js", { scope: "/" });</script>'
            '</body></html>');
      } else if (path == '/sw.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write(swSource);
      } else if (path == '/page') {
        req.response.headers.contentType = ContentType.html;
        req.response.headers.set(
          'Content-Security-Policy',
          "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'",
        );
        req.response.write(
          '<html><head><title>Security Perf</title>'
          '<link rel="stylesheet" href="/sw-style.css">'
          '<link rel="stylesheet" href="/missing.css">'
          '</head><body>'
          '<img src="/img/ok.png"><img src="/img/missing.png">'
          '<script src="/good.js" integrity="$goodSri"></script>'
          '<script src="/bad-sri.js" integrity="$badSri"></script>'
          '<script src="/missing.js"></script>'
          '<script src="$extBase/ext.js"></script>'
          '<script src="/blocked.js"></script>'
          '</body></html>',
        );
      } else if (path == '/good.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write(goodSource);
      } else if (path == '/bad-sri.js') {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write(badSource);
      } else if (path == '/blocked.js' || path == '/sw-style.css' || path == '/img/ok.png') {
        req.response.statusCode = 500;
        req.response.write('network should not be hit for $path');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(390, 800);
    engine.addRule('*blocked.js', 'script', 'block');
    expect(engine.swScript('$base/sw.js', swSource), isTrue);
    final reg = await PageLoader.fetch(engine, '$base/register');
    engine.setUrl(reg.finalUrl);
    engine.loadHtml(reg.html);
    expect(engine.jsLastError(), isEmpty);

    final page = await PageLoader.fetch(engine, '$base/page');
    expect(page.title, 'Security Perf');
    expect(page.css, contains('.from-sw'));
    expect(page.css, isNot(contains('missing')));
    expect(page.html, contains('window.__good = 1;'));
    expect(page.html, isNot(contains('window.__bad = 1;')));
    expect(page.html, isNot(contains('window.__extExecuted = 1;')));
    expect(page.html, isNot(contains('src="/bad-sri.js"')));
    expect(page.html, isNot(contains('src="/blocked.js"')));
    expect(hits['/sw-style.css'] ?? 0, 0);
    expect(hits['/img/ok.png'] ?? 0, 0);
    expect(hits['/blocked.js'] ?? 0, 0);
    expect(extHit['/ext.js'] ?? 0, 0);
    final swImg = await PageLoader.fetchResource(engine, '$base/img/ok.png');
    expect(swImg, isNotNull);
    expect(utf8.decode(swImg!), 'SWIMG');
  });

  test('ETag revalidation still returns cached CSS (304) with metrics', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    var hits = 0;
    var notModified = 0;
    server.listen((req) async {
      if (req.uri.path == '/page') {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><head><title>ETag</title>'
            '<link rel="stylesheet" href="/etag.css"></head><body>etag</body></html>');
      } else if (req.uri.path == '/etag.css') {
        hits++;
        if (req.headers.value('if-none-match') == '"v1"') {
          notModified++;
          req.response.statusCode = 304;
        } else {
          req.response.headers.set('Cache-Control', 'no-cache');
          req.response.headers.set('ETag', '"v1"');
          req.response.headers.contentType = ContentType('text', 'css');
          req.response.write('.etag{color:#445566}');
        }
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final first = await PageLoader.fetch(engine, '$base/page');
    expect(first.css, contains('#445566'));
    PageLoader.resetNetworkMetrics();
    final second = await PageLoader.fetch(engine, '$base/page');
    expect(second.css, contains('#445566'));
    expect(hits, 2);
    expect(notModified, 1);
    final metrics = PageLoader.networkMetrics;
    expect(metrics.revalidations, greaterThanOrEqualTo(1));
    expect(metrics.cacheHits, greaterThanOrEqualTo(1));
  });

  test('page fetch cancellation aborts in-flight and queued subresources',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final hits = <String, int>{};
    server.listen((req) async {
      final path = req.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      try {
        if (path == '/cancel-page') {
          req.response.headers.contentType = ContentType.html;
          req.response.write('<html><head><title>Cancel</title></head><body>'
              '${List.generate(10, (i) => '<script src="/slow$i.js"></script>').join()}'
              '</body></html>');
        } else if (path == '/quick') {
          req.response.headers.contentType = ContentType.html;
          req.response.write(
              '<html><head><title>Quick</title></head><body><script src="/quick.js"></script></body></html>');
        } else if (path == '/quick.js') {
          req.response.headers.contentType = ContentType('text', 'javascript');
          req.response.write('window.__quick = true;');
        } else if (path.startsWith('/slow')) {
          await Future<void>.delayed(const Duration(seconds: 5));
          req.response.headers.contentType = ContentType('text', 'javascript');
          req.response.write('/* late */');
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      } catch (_) {}
    });

    PageLoader.subresourceMaxConcurrency = 2;
    PageLoader.subresourcePerHostConcurrency = 2;
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final token = SubresourceCancelToken();
    final fetchFuture = PageLoader.fetch(
      engine,
      '$base/cancel-page',
      cancelToken: token,
    );
    int slowHits() => hits.entries
        .where((entry) => entry.key.startsWith('/slow'))
        .fold<int>(0, (sum, entry) => sum + entry.value);
    await _waitFor(() => slowHits() >= 2,
        reason: 'slow script requests reached concurrency cap');
    final startedBeforeCancel = slowHits();
    final sw = Stopwatch()..start();
    PageLoader.cancelActiveLoads('navigation');
    await expectLater(
      fetchFuture.timeout(const Duration(seconds: 2)),
      throwsA(isA<SubresourceCancelledException>()),
    );
    expect(sw.elapsedMilliseconds, lessThan(1000));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final startedAfterCancel = slowHits();
    expect(startedAfterCancel, startedBeforeCancel,
        reason: 'queued resources must not start after cancellation');
    expect(PageLoader.activeLoadCount, 0);
    expect(PageLoader.networkMetrics.cancelled, greaterThan(0));

    final quick = await PageLoader.fetch(engine, '$base/quick');
    expect(quick.title, 'Quick');
    expect(quick.html, contains('window.__quick = true;'));
  });

  test('HTTP/2 connection is reused and multiplexed across page requests',
      () async {
    final server = await _H2PerfServer.start();
    addTearDown(server.close);
    final base = 'http://127.0.0.1:${server.port}';
    PageLoader.http2PriorKnowledgeHosts.add('127.0.0.1:${server.port}');
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);

    final page = await PageLoader.fetch(engine, '$base/page');
    expect(page.title, 'H2 Perf');
    expect(page.css, contains('.h2-gzip'));
    expect(page.html, contains('/* a.js gzip-ok=gzip */'));
    expect(page.css, contains('#abcdef'));
    expect(server.errors, isEmpty);
    expect(server.connections.length, 1,
        reason: 'all h2 streams should share one connection');
    expect(server.connections.single.closed, isFalse);
    expect(server.maxActiveRoutes, greaterThanOrEqualTo(2));
    final metrics = PageLoader.networkMetrics;
    expect(metrics.http2Connections, 1);
    expect(metrics.http2Streams, greaterThanOrEqualTo(5));
    expect(metrics.http2Reused, greaterThanOrEqualTo(4));
    expect(metrics.http2Fallbacks, 0);

    // A second navigation to the same origin reuses the live connection.
    final page2 = await PageLoader.fetch(engine, '$base/page');
    expect(page2.title, 'H2 Perf');
    expect(server.connections.length, 1);
    expect(PageLoader.networkMetrics.http2Connections, 1);
    expect(PageLoader.networkMetrics.http2Reused,
        greaterThan(metrics.http2Reused));
  });

  test('gzip responses are decoded and cached over HTTP/1.1', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    var cssHits = 0;
    server.listen((req) async {
      if (req.uri.path == '/page') {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><head><title>Gzip</title>'
            '<link rel="stylesheet" href="/gz.css"></head><body>gz</body></html>');
      } else if (req.uri.path == '/gz.css') {
        cssHits++;
        req.response.headers.set('Cache-Control', 'max-age=60');
        req.response.headers.set('Content-Encoding', 'gzip');
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.add(gzip.encode(utf8.encode('.gz{color:#abcdef}')));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    final page = await PageLoader.fetch(engine, '$base/page');
    expect(page.css, contains('.gz{color:#abcdef}'));
    expect(PageLoader.networkMetrics.bytes, greaterThan(0));
    PageLoader.resetNetworkMetrics();
    final page2 = await PageLoader.fetch(engine, '$base/page');
    expect(page2.css, contains('.gz{color:#abcdef}'));
    expect(cssHits, 1);
    expect(PageLoader.networkMetrics.cacheHits, greaterThanOrEqualTo(1));
  });

  test('synthetic page load: parallel load beats serialized baseline', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    const delayMs = 70;
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/page') {
        req.response.headers.contentType = ContentType.html;
        req.response.headers.set('Cache-Control', 'no-store');
        req.response.write('''
<html><head><title>Synthetic</title>
<link rel="stylesheet" href="/c1.css"><link rel="stylesheet" href="/c2.css">
</head><body>
<img src="/img1.png" srcset="/img2.png 2x">
<script src="/s1.js"></script><script src="/s2.js"></script>
<script src="/s3.js"></script><script src="/s4.js"></script>
</body></html>
''');
        await req.response.close();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: delayMs));
      if (path.endsWith('.js')) {
        req.response.headers.contentType = ContentType('text', 'javascript');
        req.response.write('/* $path */');
      } else if (path == '/c1.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('@import "c3.css"; .c1{color:red}');
      } else if (path == '/c2.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('.c2{color:blue}');
      } else if (path == '/c3.css') {
        req.response.headers.contentType = ContentType('text', 'css');
        req.response.write('.c3{color:green}');
      } else if (path.endsWith('.png')) {
        req.response.headers.contentType = ContentType('image', 'png');
        req.response.add(const <int>[137, 80, 78, 71]);
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);

    // Warm up parser/engine/HTTP setup before measuring serial vs parallel.
    await PageLoader.fetch(engine, '$base/page');
    PageLoader.clearHttpCache(disk: false);

    PageLoader.subresourceMaxConcurrency = 1;
    PageLoader.subresourcePerHostConcurrency = 1;
    var sw = Stopwatch()..start();
    await PageLoader.fetch(engine, '$base/page');
    final serialMs = sw.elapsedMilliseconds;

    PageLoader.clearHttpCache(disk: false);
    PageLoader.resetNetworkMetrics();
    PageLoader.subresourceMaxConcurrency = 9;
    PageLoader.subresourcePerHostConcurrency = 9;
    sw = Stopwatch()..start();
    await PageLoader.fetch(engine, '$base/page');
    final parallelMs = sw.elapsedMilliseconds;
    final parallelMetrics = PageLoader.networkMetrics;

    // 9 delayed resources (~630ms serialized) should complete in ~2 waves.
    expect(parallelMs, lessThan(serialMs * 0.7),
        reason: 'serial=${serialMs}ms parallel=${parallelMs}ms');
    expect(parallelMetrics.peakConcurrency, greaterThanOrEqualTo(2));
    expect(parallelMetrics.peakConcurrency, lessThanOrEqualTo(9));
    expect(parallelMetrics.requests, greaterThanOrEqualTo(10));
    if (Platform.environment['BROWSER_PERF_REPORT'] == '1') {
      stderr.writeln(jsonEncode(<String, dynamic>{
        'serialMs': serialMs,
        'parallelMs': parallelMs,
        'speedup': serialMs <= 0
            ? null
            : double.parse((serialMs / math.max(1, parallelMs)).toStringAsFixed(2)),
        'peakConcurrency': parallelMetrics.peakConcurrency,
        'requests': parallelMetrics.requests,
        'bytes': parallelMetrics.bytes,
      }));
    }
  });
}

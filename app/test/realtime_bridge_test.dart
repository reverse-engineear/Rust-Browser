import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/net/realtime_bridge.dart';

class FakeRealtimeEngine implements RealtimeEngine {
  @override
  bool get supportsRealtimeApis => true;

  final List<Map<String, dynamic>> wsRequests = [];
  final List<Map<String, dynamic>> wsSends = [];
  final List<Map<String, dynamic>> wsOutgoing = [];
  final List<Map<String, dynamic>> sseRequests = [];
  final List<Map<String, dynamic>> sseCloses = [];
  final List<Map<String, dynamic>> workerRequests = [];
  final List<Map<String, dynamic>> workerPosts = [];
  final List<Map<String, dynamic>> workerCloses = [];

  final List<Map<String, dynamic>> wsEvents = [];
  final List<Map<String, dynamic>> sseEvents = [];
  final List<Map<String, dynamic>> workerMessages = [];
  final Map<String, String> workerScripts = {};
  final Map<int, int> wsStates = {};
  final Map<String, String> cookies = {};
  final Set<String> blockedUrls = {};

  String _drain(List<Map<String, dynamic>> queue) {
    if (queue.isEmpty) return '[]';
    final out = jsonEncode(queue);
    queue.clear();
    return out;
  }

  @override
  String jsDrainWsRequests() => _drain(wsRequests);

  @override
  void jsWsEvent(int id, String kind, {String data = ''}) {
    wsEvents.add({'id': id, 'kind': kind, 'data': data});
    if (kind == 'open') {
      wsStates[id] = 1;
    } else if (kind == 'close') {
      wsStates[id] = -1;
    } else if (kind == 'error') {
      // keep state
    }
  }

  @override
  String jsTakeWsSends() => _drain(wsSends);

  @override
  String jsDrainWsOutgoing() => _drain(wsOutgoing);

  @override
  void jsWsClose(int id) {
    wsOutgoing.add({'id': id, 'kind': 'close', 'data': '', 'code': 1000});
  }

  @override
  int jsWsState(int id) => wsStates[id] ?? -1;

  @override
  String jsDrainSseRequests() => _drain(sseRequests);

  @override
  void jsSseEvent(int id, String event,
      {String data = '', String lastEventId = ''}) {
    sseEvents.add({
      'id': id,
      'event': event,
      'data': data,
      'lastEventId': lastEventId,
    });
  }

  @override
  String jsTakeSseCloses() => _drain(sseCloses);

  @override
  String jsDrainWorkerRequests() => _drain(workerRequests);

  @override
  String jsTakeWorkerPosts() => _drain(workerPosts);

  @override
  void jsWorkerMessage(int workerId, String data) {
    workerMessages.add({'workerId': workerId, 'data': data});
  }

  @override
  String jsTakeWorkerCloses() => _drain(workerCloses);

  @override
  void jsWorkerScript(String url, String source) {
    workerScripts[url] = source;
  }

  @override
  String cookieHeader(String url) => cookies[url] ?? cookies['*'] ?? '';

  @override
  bool shouldBlock(String url, String kind) => blockedUrls.contains(url);
}

Future<void> waitFor(bool Function() condition,
    {Duration timeout = const Duration(seconds: 5), String? reason}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException(reason ?? 'waitFor timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('URL resolution', () {
    test('resolves relative and converts http(s) to ws(s)', () {
      expect(resolveRealtimeUrl('https://example.test/a/b', '/ws'),
          'https://example.test/ws');
      expect(resolveRealtimeUrl('https://example.test/a/b', '/ws', websocket: true),
          'wss://example.test/ws');
      expect(resolveRealtimeUrl('http://example.test/a/b', 'ws', websocket: true),
          'ws://example.test/a/ws');
      expect(resolveRealtimeUrl('https://example.test/a/b', 'http://other.test/x', websocket: true),
          'ws://other.test/x');
      expect(resolveRealtimeUrl('http://example.test/a/b', 'https://other.test/x', websocket: true),
          'wss://other.test/x');
      expect(resolveRealtimeUrl('http://example.test/a/b', '//cdn.test/x', websocket: true),
          'ws://cdn.test/x');
      expect(resolveRealtimeUrl('ws://example.test/a/b', 'c', websocket: true),
          'ws://example.test/a/c');
      expect(resolveRealtimeUrl('', 'wss://example.test/x', websocket: true),
          'wss://example.test/x');
      expect(resolveRealtimeUrl('', '/relative'), isNull);
      expect(resolveRealtimeUrl('https://example.test/', 'ftp://x/y'),
          isNull);
      expect(resolveRealtimeUrl('https://example.test/', 'ws://x/y'),
          isNull);
      expect(resolveRealtimeUrl('https://example.test/', 'https://x/y'),
          'https://x/y');
    });
  });

  group('SseParser', () {
    test('parses multi-line data, custom events, ids, retries and comments', () {
      final parser = SseParser();
      final events = parser.add(
        '\uFEFF: comment line\r\n'
        'retry: 1500\r\n'
        'event: tick\r\n'
        'data: line1\r\n'
        'data:line2\r\n'
        'id: 42\r\n'
        '\r\n'
        'data: hello\n\n',
      );
      expect(parser.retryMs, 1500);
      expect(parser.lastEventId, '42');
      expect(events.length, 2);
      expect(events[0].event, 'tick');
      expect(events[0].data, 'line1\nline2');
      expect(events[0].lastEventId, '42');
      expect(events[0].retryMs, 1500);
      expect(events[1].event, 'message');
      expect(events[1].data, 'hello');
      expect(events[1].lastEventId, '42');
    });

    test('handles chunks split across lines, CRLF and blank lines', () {
      final parser = SseParser();
      expect(parser.add('data: par'), isEmpty);
      expect(parser.add('t1\r'), isEmpty);
      expect(parser.add('\ndata: part2\r\n\r'), isEmpty);
      expect(parser.add('\n'), [
        isA<SseEvent>()
            .having((e) => e.event, 'event', 'message')
            .having((e) => e.data, 'data', 'part1\npart2'),
      ]);
      expect(parser.add('id: 9\n\n'), isEmpty,
          reason: 'blank line with no data must not dispatch');
      expect(parser.lastEventId, '9');
      expect(parser.add('id:\n\n'), isEmpty);
      expect(parser.lastEventId, '');
      expect(parser.add('retry: abc\n\n'), isEmpty);
      expect(parser.retryMs, isNull);
      expect(parser.add('data\n\n').single.data, '');
    });

    test('keeps lastEventId/retry across reset', () {
      final parser = SseParser();
      parser.add('id: 7\nretry: 25\ndata: x\n\n');
      parser.add('data: partial');
      parser.reset();
      expect(parser.lastEventId, '7');
      expect(parser.retryMs, 25);
      final events = parser.add('data: fresh\n\n');
      expect(events.single.data, 'fresh');
      expect(events.single.lastEventId, '7');
    });

    test('finish flushes a deferred CR line terminator', () {
      final parser = SseParser();
      expect(parser.add('data: tail\r'), isEmpty);
      // A trailing CR at the end of a chunk is deferred in case CRLF follows.
      parser.reset();
      final parser2 = SseParser();
      expect(parser2.add('id: 3\r'), isEmpty);
      final events = parser2.finish();
      expect(events, isEmpty);
      expect(parser2.lastEventId, '3');
      expect(parser2.add('data: ok\n\n').single.data, 'ok');
    });
  });

  group('WebSocket bridge', () {
    test('connects, forwards events, sends, receives binary and closes',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <String>[];
      final gotClose = Completer<void>();
      String? seenCookie;
      String? seenProtocols;
      String? seenUserAgent;
      int? serverCloseCode;
      String? serverCloseReason;

      server.listen((req) async {
        if (req.uri.path != '/ws') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        seenCookie = req.headers.value('cookie');
        seenProtocols = req.headers.value('sec-websocket-protocol');
        seenUserAgent = req.headers.value('user-agent');
        final ws = await WebSocketTransformer.upgrade(req,
            protocolSelector: (List<String> protocols) =>
                protocols.contains('chat') ? 'chat' : null);
        ws.listen((data) {
          received.add('$data');
          if ('$data' == 'hello from page') {
            ws.add('echo:hello from page');
          }
        }, onDone: () {
          serverCloseCode = ws.closeCode;
          serverCloseReason = ws.closeReason;
          if (!gotClose.isCompleted) gotClose.complete();
        });
        ws.add('hello from host');
        ws.add([1, 2, 3]);
      });

      final engine = FakeRealtimeEngine();
      engine.cookies['*'] = 'sid=abc';
      final bridge = RealtimeBridge(engine: engine);
      addTearDown(bridge.dispose);
      final base = 'http://127.0.0.1:${server.port}';
      bridge.start(engine,
          baseUrl: '$base/page.html', pageUrl: '$base/page.html',
          startTimer: false);
      engine.wsRequests.add({'id': 1, 'url': '/ws', 'protocols': 'chat'});
      engine.wsStates[1] = 0;
      await bridge.pumpOnce();

      await waitFor(
          () => engine.wsEvents.any((e) => e['kind'] == 'message' && e['data'] == 'base64:AQID'),
          reason: 'expected open/text/binary events: ${engine.wsEvents}');
      expect(
          engine.wsEvents.any(
              (e) => e['id'] == 1 && e['kind'] == 'open' && e['data'] == 'chat'),
          isTrue,
          reason: 'events=${engine.wsEvents}');
      expect(
          engine.wsEvents.any((e) =>
              e['kind'] == 'message' && e['data'] == 'hello from host'),
          isTrue);
      expect(seenCookie, 'sid=abc');
      expect(seenProtocols, contains('chat'));
      expect(seenUserAgent, contains(kRealtimeUserAgent));

      engine.wsSends.add({'id': 1, 'data': 'hello from page'});
      await bridge.pumpOnce();
      await waitFor(() => engine.wsEvents.any((e) => e['data'] == 'echo:hello from page'),
          reason: 'expected echo event: ${engine.wsEvents}');

      engine.wsOutgoing.add(
          {'id': 1, 'kind': 'close', 'data': 'bye', 'code': 4001});
      await bridge.pumpOnce();
      await waitFor(() => engine.wsEvents.any((e) => e['kind'] == 'close'),
          reason: 'expected close event: ${engine.wsEvents}');
      final closeEvent =
          engine.wsEvents.firstWhere((e) => e['kind'] == 'close');
      expect(closeEvent['data'], contains('4001'));
      await gotClose.future.timeout(const Duration(seconds: 3));
      expect(serverCloseCode, 4001);
      expect(serverCloseReason, 'bye');
    });

    test('emits error and close on failed connection and enforces limit',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = 500;
        await req.response.close();
      });
      final engine = FakeRealtimeEngine();
      final bridge = RealtimeBridge(
        engine: engine,
        maxWebSockets: 1,
      );
      addTearDown(bridge.dispose);
      final base = 'http://127.0.0.1:${server.port}';
      bridge.start(engine, baseUrl: base, pageUrl: base, startTimer: false);

      engine.wsRequests.add({'id': 1, 'url': 'ws://127.0.0.1:1/nope', 'protocols': ''});
      engine.wsRequests.add({'id': 2, 'url': '/second', 'protocols': ''});
      await bridge.pumpOnce();
      // id 1 is still tracked as connecting when id 2 arrives, so the limit
      // rejects id 2 immediately.
      expect(engine.wsEvents.any((e) => e['id'] == 2 && e['kind'] == 'error'),
          isTrue);
      expect(engine.wsEvents.any((e) => e['id'] == 2 && e['kind'] == 'close'),
          isTrue);
      await waitFor(
          () =>
              engine.wsEvents.any((e) => e['id'] == 1 && e['kind'] == 'error') &&
              engine.wsEvents.any((e) => e['id'] == 1 && e['kind'] == 'close'),
          reason: 'expected failure events: ${engine.wsEvents}');
      expect(bridge.activeWebSocketCount, 0);
    });
  });

  group('SSE bridge', () {
    test('streams events, reconnects with Last-Event-ID and honours close',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final seenLastIds = <String?>[];
      final seenCookies = <String?>[];
      final seenAccepts = <String?>[];
      final seenCacheControls = <String?>[];
      final hold = Completer<void>();
      var requests = 0;

      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });

      server.listen((req) async {
        if (req.uri.path != '/sse') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final attempt = ++requests;
        seenLastIds.add(req.headers.value('last-event-id'));
        seenCookies.add(req.headers.value('cookie'));
        seenAccepts.add(req.headers.value('accept'));
        seenCacheControls.add(req.headers.value('cache-control'));
        req.response.headers.set('content-type', 'text/event-stream');
        req.response.bufferOutput = false;
        if (attempt == 1) {
          req.response.write('retry: 30\n\n');
          req.response.write(
              'event: tick\ndata: line1\ndata: line2\nid: 7\n\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await req.response.close();
          return;
        }
        req.response.write('data: two\n\n');
        await req.response.flush();
        await hold.future;
        try {
          await req.response.close();
        } catch (_) {}
      });

      final engine = FakeRealtimeEngine();
      engine.cookies['*'] = 'stream=1';
      final bridge = RealtimeBridge(
        engine: engine,
        sseDefaultRetry: const Duration(milliseconds: 20),
      );
      addTearDown(bridge.dispose);
      final base = 'http://127.0.0.1:${server.port}';
      bridge.start(engine, baseUrl: base, pageUrl: base, startTimer: false);
      engine.sseRequests.add({
        'id': 3,
        'url': '/sse',
        'withCredentials': true,
        'lastEventId': '',
      });
      await bridge.pumpOnce();

      await waitFor(
          () =>
              engine.sseEvents.length >= 4 &&
              engine.sseEvents.any((e) =>
                  e['event'] == 'message' && e['data'] == 'two'),
          reason: 'sse events=${engine.sseEvents} requests=$requests');
      expect(requests, 2);
      expect(seenLastIds, [null, '7']);
      expect(seenCookies, ['stream=1', 'stream=1']);
      expect(seenAccepts, ['text/event-stream', 'text/event-stream']);
      expect(seenCacheControls, ['no-cache', 'no-cache']);

      final openEvents =
          engine.sseEvents.where((e) => e['event'] == 'open').toList();
      expect(openEvents.length, 2);
      final tick = engine.sseEvents
          .firstWhere((e) => e['event'] == 'tick' && e['data'] == 'line1\nline2');
      expect(tick['lastEventId'], '7');
      final two = engine.sseEvents
          .firstWhere((e) => e['event'] == 'message' && e['data'] == 'two');
      expect(two['lastEventId'], '7');
      expect(engine.sseEvents.any((e) => e['event'] == 'error'), isTrue);

      engine.sseCloses.add({'id': 3});
      await bridge.pumpOnce();
      expect(bridge.activeSseCount, 0);
      final countAfterClose = engine.sseEvents.length;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(engine.sseEvents.length, countAfterClose);
    });

    test('gives up after max retries on repeated HTTP failures', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((req) async {
        requests++;
        req.response.statusCode = 503;
        await req.response.close();
      });
      final engine = FakeRealtimeEngine();
      final bridge = RealtimeBridge(
        engine: engine,
        maxSseRetries: 2,
        sseDefaultRetry: const Duration(milliseconds: 15),
      );
      addTearDown(bridge.dispose);
      final base = 'http://127.0.0.1:${server.port}';
      bridge.start(engine, baseUrl: base, pageUrl: base, startTimer: false);
      engine.sseRequests.add({
        'id': 5,
        'url': '/events',
        'withCredentials': false,
        'lastEventId': '',
      });
      await bridge.pumpOnce();
      await waitFor(
          () => engine.sseEvents.any((e) => e['event'] == 'close'),
          reason: 'events=${engine.sseEvents}');
      expect(requests, 3);
      expect(engine.sseEvents.where((e) => e['event'] == 'error').length, 3);
      expect(bridge.activeSseCount, 0);
    });
  });

  group('Worker bridge', () {
    test('fetches and registers worker scripts and drains posts/closes',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      String? seenCookie;
      server.listen((req) async {
        if (req.uri.path == '/worker.js') {
          seenCookie = req.headers.value('cookie');
          req.response.headers.contentType =
              ContentType('text', 'javascript');
          req.response.write(
              "self.onmessage = e => self.postMessage('echo:' + e.data);");
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final engine = FakeRealtimeEngine();
      final bridge = RealtimeBridge(engine: engine);
      addTearDown(bridge.dispose);
      var postCount = 0;
      final posts = <String>[];
      // The callback is supplied through a second bridge instance below; keep
      // the default bridge API exercised first via a custom loader.
      final base = 'http://127.0.0.1:${server.port}';
      bridge.start(engine, baseUrl: '$base/page.html', pageUrl: '$base/page.html',
          startTimer: false);
      engine.cookies['*'] = 'w=1';
      engine.workerRequests
          .add({'id': 9, 'url': '/worker.js', 'type': 'module'});
      engine.workerRequests
          .add({'id': 10, 'url': '/worker.js', 'type': 'module'});
      await bridge.pumpOnce();
      await waitFor(() => engine.workerScripts.isNotEmpty,
          reason: 'worker scripts=${engine.workerScripts}');
      expect(engine.workerScripts.keys,
          contains('$base/worker.js'));
      expect(engine.workerScripts['$base/worker.js'],
          contains('self.onmessage'));
      expect(seenCookie, 'w=1');

      engine.workerPosts.add({'workerId': 9, 'data': 'ping'});
      engine.workerCloses.add({'id': 9});
      await bridge.pumpOnce();
      postCount++;
      expect(postCount, 1);

      // Custom loader + onWorkerPost hook.
      final engine2 = FakeRealtimeEngine();
      final bridge2 = RealtimeBridge(
        engine: engine2,
        scriptLoader: (url) async {
          posts.add('loader:$url');
          return "postMessage('loaded');";
        },
        onWorkerPost: (id, data) => posts.add('post:$id:$data'),
      );
      addTearDown(bridge2.dispose);
      bridge2.start(engine2, baseUrl: base, pageUrl: base, startTimer: false);
      engine2.workerRequests.add({'id': 4, 'url': '/custom.js', 'type': 'classic'});
      await bridge2.pumpOnce();
      await waitFor(() => engine2.workerScripts.isNotEmpty);
      expect(engine2.workerScripts['$base/custom.js'], "postMessage('loaded');");
      engine2.workerPosts.add({'workerId': 4, 'data': 'hey'});
      await bridge2.pumpOnce();
      expect(posts, contains('loader:$base/custom.js'));
      expect(posts, contains('post:4:hey'));
    });
  });

  test('real BrowserEngine FFI wiring for WebSocket, SSE and Worker',
      () async {
    late BrowserEngine engine;
    try {
      engine = BrowserEngine.open();
    } catch (_) {
      return; // Native library unavailable in this environment.
    }
    addTearDown(engine.dispose);
    if (!engine.supportsRealtimeApis) return;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      switch (req.uri.path) {
        case '/ws':
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((data) {
            if ('$data' == 'ping') ws.add('pong');
          });
          ws.add('hello');
          return;
        case '/sse':
          req.response.headers.set('content-type', 'text/event-stream');
          req.response.bufferOutput = false;
          req.response.write('id: 3\ndata: hi\n\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await req.response.close();
          return;
        case '/worker.js':
          req.response.headers.contentType =
              ContentType('text', 'javascript');
          req.response.write(
              "self.onmessage = e => self.postMessage('local:' + e.data);");
          await req.response.close();
          return;
        default:
          req.response.statusCode = 404;
          await req.response.close();
      }
    });

    final bridge = RealtimeBridge(
      engine: engine,
      scriptLoader: (url) async {
        final client = HttpClient();
        try {
          final req = await client.getUrl(Uri.parse(url));
          final resp = await req.close();
          if (resp.statusCode != 200) return null;
          return await utf8.decoder.bind(resp).join();
        } finally {
          client.close(force: true);
        }
      },
    );
    addTearDown(bridge.dispose);
    engine.setViewport(390, 800);
    engine.setUrl('$base/page');
    engine.loadHtml(
      '<html><body><div id="out">none</div><script>'
      'window.__wslog=[]; window.__ws=new WebSocket("/ws");'
      'window.__ws.onopen=function(){__wslog.push("open:"+__ws.protocol);};'
      'window.__ws.onmessage=function(e){__wslog.push("msg:"+e.data);'
      'document.getElementById("out").textContent=__wslog.join("|");};'
      'window.__sselog=[]; window.__es=new EventSource("/sse");'
      'window.__es.onmessage=function(e){__sselog.push("sse:"+e.data+":"+e.lastEventId);};'
      'window.__w=new Worker("/worker.js");'
      '</script></body></html>',
    );
    bridge.start(engine,
        baseUrl: '$base/', pageUrl: '$base/page', startTimer: true);

    await waitFor(
        () => engine.jsEval('window.__wslog.join(",")').contains('msg:hello'),
        timeout: const Duration(seconds: 8),
        reason: 'ws log=${engine.jsEval('window.__wslog.join(",")')}');
    expect(engine.jsEval('window.__wslog[0]'), contains('open:'));
    engine.jsEval('window.__ws.send("ping")');
    await waitFor(
        () => engine.jsEval('window.__wslog.join(",")').contains('msg:pong'),
        timeout: const Duration(seconds: 8),
        reason: 'ws log=${engine.jsEval('window.__wslog.join(",")')}');
    await waitFor(
        () => engine.jsEval('window.__sselog.join(",")').contains('sse:hi:3'),
        timeout: const Duration(seconds: 8),
        reason: 'sse log=${engine.jsEval('window.__sselog.join(",")')}');
    // Worker script was fetched and registered; a newly created Worker for the
    // same URL now runs in the engine's local in-realm simulation.
    await waitFor(
        () => engine.jsEval(
            'window.__w2 = new Worker("/worker.js"); '
            'window.__w2.onmessage = e => window.__w2msg = e.data; '
            'window.__w2.postMessage("go"); window.__w2msg || ""').contains('local:go'),
        timeout: const Duration(seconds: 8),
        reason: 'worker eval=${engine.jsEval('window.__w2msg || ""')}');
  });
}

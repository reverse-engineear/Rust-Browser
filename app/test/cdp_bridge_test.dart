import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/devtools/cdp_server.dart';
import 'package:rust_browser/devtools/headless_session.dart';
import 'package:rust_browser/devtools/mcp_cli_options.dart';
import 'package:rust_browser/devtools/mcp_server.dart';
import 'package:rust_browser/devtools/mcp_tools.dart';
import 'package:rust_browser/engine/engine.dart';

// ---------------------------------------------------------------------------
// Fake shared session
// ---------------------------------------------------------------------------

class FakeCdpTab {
  String url;
  String title;

  FakeCdpTab(this.url, this.title);
}

class FakeCdpSession extends McpBrowserSession {
  final List<FakeCdpTab> tabs = <FakeCdpTab>[
    FakeCdpTab('https://example.test/start', 'Example Start'),
    FakeCdpTab('https://example.test/second', 'Second'),
  ];
  int activeTab = 0;
  final List<String> calls = <String>[];
  final List<String> logs = <String>[];
  final List<Map<String, dynamic>> netEntries = <Map<String, dynamic>>[];
  final Map<String, String> evalResults = <String, String>{};
  String? evaluateError;
  Map<String, dynamic>? screenshotResponse;
  double viewportWidth = 800;
  double viewportHeight = 600;

  FakeCdpTab get active => tabs[activeTab];

  void addNetwork({
    required String url,
    String method = 'GET',
    int status = 200,
    int size = 128,
    String type = 'document',
    String? error,
  }) {
    netEntries.insert(0, <String, dynamic>{
      'url': url,
      'method': method,
      'status': status,
      'ms': 4,
      'size': size,
      'type': type,
      'time': DateTime.now().toIso8601String(),
      if (error != null) 'error': error,
    });
  }

  @override
  String get adapterName => 'fake-cdp';

  @override
  Future<Map<String, dynamic>> navigate(String url) async {
    calls.add('navigate:$url');
    final tab = active;
    tab.url = url;
    tab.title = 'Loaded $url';
    addNetwork(url: url);
    return <String, dynamic>{
      'ok': true,
      'url': tab.url,
      'title': tab.title,
      'statusCode': 200,
    };
  }

  @override
  Future<Map<String, dynamic>> back() async {
    calls.add('back');
    return <String, dynamic>{
      'ok': true,
      'url': active.url,
      'title': active.title,
    };
  }

  @override
  Future<Map<String, dynamic>> forward() async {
    calls.add('forward');
    return <String, dynamic>{
      'ok': true,
      'url': active.url,
      'title': active.title,
    };
  }

  @override
  Future<Map<String, dynamic>> reload() async {
    calls.add('reload');
    addNetwork(url: active.url);
    return <String, dynamic>{
      'ok': true,
      'url': active.url,
      'title': active.title,
    };
  }

  Map<String, dynamic> _eval(String result, {String? error}) =>
      <String, dynamic>{
        'result': result,
        'logs': <String>[],
        'error': error,
      };

  @override
  Future<Map<String, dynamic>> evaluate(String script) async {
    calls.add('evaluate:$script');
    if (evaluateError != null) {
      return _eval('', error: evaluateError);
    }
    if (evalResults.containsKey(script)) {
      return _eval(evalResults[script]!);
    }
    if (script == '1 + 2') return _eval('3');
    if (script == 'document.title') return _eval(active.title);
    final logMatch =
        RegExp(r'^console\.log\("(.*)"\)$').firstMatch(script.trim());
    if (logMatch != null) {
      logs.add(logMatch.group(1)!);
      return _eval('');
    }
    final allMatch = RegExp(r'document\.querySelectorAll\(("(?:\\.|[^"\\])*")\)')
        .firstMatch(script);
    if (allMatch != null) {
      final selector = jsonDecode(allMatch.group(1)!) as String;
      if (selector == '###') return _eval('Error:SyntaxError');
      const counts = <String, int>{'.item': 2, '#title': 1, 'input': 1};
      return _eval('${counts[selector] ?? 0}');
    }
    final oneMatch = RegExp(r'document\.querySelector\(("(?:\\.|[^"\\])*")\)')
        .firstMatch(script);
    if (oneMatch != null) {
      final selector = jsonDecode(oneMatch.group(1)!) as String;
      if (selector == '###') return _eval('Error:SyntaxError');
      const found = <String>{
        '#title',
        'h1',
        '#q',
        'input',
        '.item',
      };
      return _eval(found.contains(selector) ? 'found:H1' : '');
    }
    return _eval('undefined');
  }

  @override
  Future<Map<String, dynamic>> snapshot({
    required int maxChars,
    required int maxBoxes,
  }) async {
    calls.add('snapshot:$maxChars:$maxBoxes');
    final tab = active;
    final html = '<html><head><title>${tab.title}</title></head><body>'
        '<h1 id="title">${tab.title}</h1>'
        '<p>Hello CDP</p>'
        '<ul><li class="item">One</li><li class="item">Two</li></ul>'
        '<input id="q" name="q" type="text">'
        '</body></html>';
    return buildBrowserSnapshot(
      title: tab.title,
      url: tab.url,
      html: html,
      maxChars: maxChars,
      maxBoxes: maxBoxes,
    );
  }

  @override
  Future<Map<String, dynamic>> click({
    String? selector,
    double? x,
    double? y,
  }) async {
    calls.add(selector != null ? 'click:$selector' : 'click:$x,$y');
    return <String, dynamic>{
      'clicked': true,
      if (selector != null) 'selector': selector,
      if (x != null) 'x': x,
      if (y != null) 'y': y,
    };
  }

  @override
  Future<Map<String, dynamic>> typeText({
    String? selector,
    required String text,
    bool submit = false,
  }) async {
    calls.add('type:${selector ?? 'active'}:$text:$submit');
    return <String, dynamic>{
      'ok': true,
      'length': text.length,
      if (selector != null) 'selector': selector,
    };
  }

  @override
  Future<Map<String, dynamic>> setValue({
    required String selector,
    required String value,
  }) async {
    calls.add('set_value:$selector:$value');
    return <String, dynamic>{'ok': true, 'selector': selector};
  }

  @override
  Future<Map<String, dynamic>> scroll({
    required double dx,
    required double dy,
  }) async {
    calls.add('scroll:$dx:$dy');
    return <String, dynamic>{
      'ok': true,
      'dx': dx,
      'dy': dy,
      'scrollX': dx,
      'scrollY': dy,
    };
  }

  @override
  Future<Map<String, dynamic>> screenshot({required String format}) async {
    calls.add('screenshot:$format');
    final response = screenshotResponse;
    if (response == null) {
      throw const McpToolException('Screenshot unavailable: fake session');
    }
    return response;
  }

  @override
  Future<Map<String, dynamic>> consoleLogs({required int limit}) async {
    calls.add('console:$limit');
    final slice =
        logs.length > limit ? logs.sublist(logs.length - limit) : logs;
    return <String, dynamic>{
      'logs': List<String>.from(slice),
      'count': logs.length,
    };
  }

  @override
  Future<Map<String, dynamic>> networkLog({required int limit}) async {
    calls.add('network:$limit');
    final slice =
        netEntries.length > limit ? netEntries.sublist(0, limit) : netEntries;
    return <String, dynamic>{
      'entries': slice.map((e) => Map<String, dynamic>.from(e)).toList(),
      'count': netEntries.length,
    };
  }

  @override
  Future<Map<String, dynamic>> tabsList() async {
    return <String, dynamic>{
      'tabs': <Map<String, dynamic>>[
        for (var i = 0; i < tabs.length; i++)
          <String, dynamic>{
            'index': i,
            'title': tabs[i].title,
            'url': tabs[i].url,
            'active': i == activeTab,
          },
      ],
      'activeIndex': activeTab,
    };
  }

  Map<String, dynamic> _tabsPayload(Map<String, dynamic> extra) =>
      <String, dynamic>{
        'tabs': <Map<String, dynamic>>[
          for (var i = 0; i < tabs.length; i++)
            <String, dynamic>{
              'index': i,
              'title': tabs[i].title,
              'url': tabs[i].url,
              'active': i == activeTab,
            },
        ],
        'activeIndex': activeTab,
        ...extra,
      };

  @override
  Future<Map<String, dynamic>> selectTab(int index) async {
    calls.add('select_tab:$index');
    if (index < 0 || index >= tabs.length) {
      throw McpToolException('Tab index $index out of range');
    }
    activeTab = index;
    return _tabsPayload(<String, dynamic>{
      'selected': index,
      'url': active.url,
      'title': active.title,
    });
  }

  @override
  Future<Map<String, dynamic>> newTab({String? url}) async {
    calls.add('new_tab:${url ?? ''}');
    if (url != null &&
        url.isNotEmpty &&
        !url.startsWith('http://') &&
        !url.startsWith('https://')) {
      throw const McpToolException(
          'URL must be an absolute http:// or https:// URL');
    }
    final hasUrl = url != null && url.isNotEmpty;
    tabs.add(FakeCdpTab(
      hasUrl ? url : 'about:blank',
      hasUrl ? 'Loaded $url' : 'New Tab',
    ));
    activeTab = tabs.length - 1;
    return _tabsPayload(<String, dynamic>{
      'ok': true,
      'selected': activeTab,
      'url': active.url,
      'title': active.title,
    });
  }

  @override
  Future<Map<String, dynamic>> closeTab(int index) async {
    calls.add('close_tab:$index');
    if (index < 0 || index >= tabs.length) {
      throw McpToolException('Tab index $index out of range');
    }
    if (tabs.length == 1) {
      tabs[0] = FakeCdpTab('about:blank', 'New Tab');
      activeTab = 0;
    } else {
      tabs.removeAt(index);
      if (activeTab == index) {
        activeTab = index < tabs.length ? index : tabs.length - 1;
      } else if (activeTab > index) {
        activeTab--;
      }
    }
    return _tabsPayload(<String, dynamic>{
      'ok': true,
      'closed': index,
      'url': active.url,
      'title': active.title,
    });
  }

  @override
  Future<Map<String, dynamic>> navigationHistory() async {
    calls.add('navigation_history');
    return <String, dynamic>{
      'currentIndex': 0,
      'entries': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 0,
          'url': active.url,
          'title': active.title,
          'transitionType': 'typed',
        },
      ],
    };
  }

  @override
  Future<void> setViewport({
    required double width,
    required double height,
  }) async {
    calls.add('set_viewport:$width:$height');
    viewportWidth = width;
    viewportHeight = height;
  }

  @override
  Future<Map<String, dynamic>> getScene({required int maxBoxes}) async {
    return <String, dynamic>{
      'width': viewportWidth,
      'height': viewportHeight,
      'background': '#ffffff',
      'boxCount': 0,
      'boxes': <Map<String, dynamic>>[],
      'truncated': false,
    };
  }

  @override
  Future<Map<String, dynamic>> waitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  }) async {
    return <String, dynamic>{'matched': true, 'elapsedMs': 1};
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

class HttpReply {
  final int status;
  final String body;
  final Map<String, String> headers;

  const HttpReply(this.status, this.body, this.headers);
}

Future<HttpReply> httpCall(
  String url, {
  String method = 'GET',
  Map<String, dynamic>? body,
  String? rawBody,
  Map<String, String>? headers,
  String? contentType = 'application/json',
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    headers?.forEach(request.headers.set);
    if (contentType != null) {
      request.headers.set(HttpHeaders.contentTypeHeader, contentType);
    }
    final payload = rawBody ?? (body == null ? '' : jsonEncode(body));
    if (payload.isNotEmpty) request.write(payload);
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    final responseHeaders = <String, String>{};
    response.headers.forEach((name, values) {
      responseHeaders[name.toLowerCase()] = values.join(',');
    });
    return HttpReply(response.statusCode, text, responseHeaders);
  } finally {
    client.close(force: true);
  }
}

class CdpTestClient {
  final WebSocket socket;
  final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[];
  final StreamController<Map<String, dynamic>> _incoming =
      StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final Map<Object?, Completer<Map<String, dynamic>>> _pending =
      <Object?, Completer<Map<String, dynamic>>>{};
  late final StreamSubscription<dynamic> _sub;
  int _nextId = 1;

  CdpTestClient(this.socket) {
    _sub = socket.listen(
      (dynamic data) {
        final String text;
        if (data is String) {
          text = data;
        } else {
          text = utf8.decode(data as List<int>);
        }
        final decoded = jsonDecode(text);
        if (decoded is! Map) return;
        final message = Map<String, dynamic>.from(decoded);
        messages.add(message);
        _incoming.add(message);
        if (message.containsKey('id')) {
          final completer = _pending.remove(message['id']);
          if (completer != null && !completer.isCompleted) {
            completer.complete(message);
          }
        }
      },
      onError: (Object error, StackTrace stack) {},
    );
  }

  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, dynamic>? params,
    String? sessionId,
  ]) {
    final id = _nextId++;
    final message = <String, dynamic>{
      'id': id,
      'method': method,
      if (params != null) 'params': params,
      if (sessionId != null) 'sessionId': sessionId,
    };
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    socket.add(jsonEncode(message));
    return completer.future.timeout(const Duration(seconds: 3));
  }

  Future<Map<String, dynamic>> sendResult(
    String method, [
    Map<String, dynamic>? params,
    String? sessionId,
  ]) async {
    final response = await send(method, params, sessionId);
    expect(response['error'], isNull,
        reason: '$method returned error: $response');
    return Map<String, dynamic>.from(response['result'] as Map);
  }

  Future<void> sendRaw(String raw) async {
    socket.add(raw);
  }

  Future<Map<String, dynamic>> waitForMessage(
    bool Function(Map<String, dynamic> message) predicate, {
    int from = 0,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    for (var i = from; i < messages.length; i++) {
      if (predicate(messages[i])) return messages[i];
    }
    final completer = Completer<Map<String, dynamic>>();
    late StreamSubscription<Map<String, dynamic>> sub;
    sub = _incoming.stream.listen((message) {
      if (!completer.isCompleted && predicate(message)) {
        completer.complete(message);
      }
    });
    try {
      return await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
    }
  }

  Future<Map<String, dynamic>> waitForEvent(
    String method, {
    String? sessionId,
    int from = 0,
  }) =>
      waitForMessage(
        (message) =>
            message['method'] == method &&
            (sessionId == null || message['sessionId'] == sessionId),
        from: from,
      );

  Future<void> close() async {
    try {
      await _sub.cancel();
    } catch (_) {}
    try {
      await _incoming.close();
    } catch (_) {}
    try {
      await socket.close();
    } catch (_) {}
  }
}

Future<CdpTestClient> connectCdp(
  String url, {
  Map<String, dynamic>? headers,
}) async {
  final socket = await WebSocket.connect(url, headers: headers)
      .timeout(const Duration(seconds: 3));
  return CdpTestClient(socket);
}

CdpServer makeCdp(
  FakeCdpSession session, {
  String? token,
  int maxClients = 32,
}) =>
    CdpServer(
      session: session,
      requestedPort: 0,
      token: token,
      maxClients: maxClients,
      onLog: (_) {},
    );

void main() {
  // -------------------------------------------------------------------------
  // HTTP endpoints
  // -------------------------------------------------------------------------
  group('CDP HTTP endpoints', () {
    test('serves /json/version, /json/list, /json and /json/protocol',
        () async {
      final session = FakeCdpSession();
      final server = makeCdp(session);
      await server.start();
      addTearDown(() => server.stop(force: true));
      expect(server.isRunning, isTrue);
      expect(server.port, greaterThan(0));
      expect(server.bindAddress, '127.0.0.1');

      final version = await httpCall('${server.httpEndpoint}/json/version');
      expect(version.status, 200);
      final versionJson = jsonDecode(version.body) as Map<String, dynamic>;
      expect('${versionJson['Browser']}', contains('RustBrowser'));
      expect(versionJson['Protocol-Version'], '1.3');
      expect(versionJson['User-Agent'], isNotEmpty);
      expect(versionJson['webSocketDebuggerUrl'], server.wsBrowserEndpoint);
      expect(versionJson['webSocketDebuggerUrl'],
          startsWith('ws://127.0.0.1:${server.port}/devtools/browser/'));

      final list = await httpCall('${server.httpEndpoint}/json/list');
      expect(list.status, 200);
      final targets = (jsonDecode(list.body) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      expect(targets, hasLength(2));
      expect(targets[0]['id'], 'TAB-1');
      expect(targets[0]['type'], 'page');
      expect(targets[0]['title'], 'Example Start');
      expect(targets[0]['url'], 'https://example.test/start');
      expect(targets[0]['webSocketDebuggerUrl'],
          server.wsPageEndpoint('TAB-1'));
      expect(targets[1]['id'], 'TAB-2');
      expect(targets[1]['webSocketDebuggerUrl'],
          server.wsPageEndpoint('TAB-2'));

      final alias = await httpCall('${server.httpEndpoint}/json');
      expect(alias.status, 200);
      expect(jsonDecode(alias.body) as List, hasLength(2));

      final protocol = await httpCall('${server.httpEndpoint}/json/protocol');
      expect(protocol.status, 200);
      final protocolJson = jsonDecode(protocol.body) as Map<String, dynamic>;
      expect(protocolJson['version']['major'], '1');
      final domains = (protocolJson['domains'] as List)
          .map((e) => '${(e as Map)['domain']}')
          .toSet();
      expect(
        domains,
        containsAll(<String>[
          'Browser',
          'Target',
          'Page',
          'Runtime',
          'DOM',
          'Network',
          'Log',
          'Emulation',
          'Input',
        ]),
      );

      final wrongMethod = await httpCall(
        '${server.httpEndpoint}/json/version',
        method: 'POST',
        body: <String, dynamic>{},
      );
      expect(wrongMethod.status, 405);

      final missing = await httpCall('${server.httpEndpoint}/nope');
      expect(missing.status, 404);
    });

    test('creates, activates and closes tabs via /json/new|activate|close',
        () async {
      final session = FakeCdpSession();
      final server = makeCdp(session);
      await server.start();
      addTearDown(() => server.stop(force: true));

      final third = 'https://example.test/third';
      final created = await httpCall(
        '${server.httpEndpoint}/json/new?url=${Uri.encodeQueryComponent(third)}',
      );
      expect(created.status, 200);
      final createdJson = jsonDecode(created.body) as Map<String, dynamic>;
      expect(createdJson['id'], 'TAB-3');
      expect(createdJson['url'], third);
      expect(createdJson['title'], 'Loaded $third');
      expect(createdJson['webSocketDebuggerUrl'],
          server.wsPageEndpoint('TAB-3'));
      expect(session.tabs, hasLength(3));
      expect(session.activeTab, 2);
      expect(session.calls, contains('new_tab:$third'));

      final activated =
          await httpCall('${server.httpEndpoint}/json/activate/TAB-1');
      expect(activated.status, 200);
      expect(activated.body, contains('Target activated'));
      expect(session.activeTab, 0);
      expect(session.calls, contains('select_tab:0'));

      final badActivate =
          await httpCall('${server.httpEndpoint}/json/activate/TAB-99');
      expect(badActivate.status, 404);

      final closed =
          await httpCall('${server.httpEndpoint}/json/close/TAB-3');
      expect(closed.status, 200);
      expect(closed.body, contains('closing'));
      expect(session.tabs, hasLength(2));
      expect(session.calls, contains('close_tab:2'));

      final closeAgain =
          await httpCall('${server.httpEndpoint}/json/close/TAB-3');
      expect(closeAgain.status, 404);

      final blank = await httpCall('${server.httpEndpoint}/json/new');
      expect(blank.status, 200);
      final blankJson = jsonDecode(blank.body) as Map<String, dynamic>;
      expect(blankJson['url'], 'about:blank');
      expect(blankJson['title'], 'New Tab');

      final posted = await httpCall(
        '${server.httpEndpoint}/json/new',
        method: 'POST',
        body: <String, dynamic>{'url': 'https://example.test/posted'},
      );
      expect(posted.status, 200);
      final postedJson = jsonDecode(posted.body) as Map<String, dynamic>;
      expect(postedJson['url'], 'https://example.test/posted');
      expect(session.calls,
          contains('new_tab:https://example.test/posted'));

      final badNew = await httpCall(
        '${server.httpEndpoint}/json/new?url=not-a-url',
      );
      expect(badNew.status, 400);
    });

    test('optional token auth, Origin/Host checks and WebSocket auth', () async {
      final session = FakeCdpSession();
      final server = makeCdp(session, token: 'cdp-secret');
      await server.start();
      addTearDown(() => server.stop(force: true));
      expect(server.authRequired, isTrue);
      expect(server.token, 'cdp-secret');

      final noAuth = await httpCall('${server.httpEndpoint}/json/version');
      expect(noAuth.status, 401);
      expect(noAuth.headers['www-authenticate'], contains('Bearer'));

      final wrongAuth = await httpCall(
        '${server.httpEndpoint}/json/version',
        headers: <String, String>{'Authorization': 'Bearer wrong'},
      );
      expect(wrongAuth.status, 401);

      final rightAuth = await httpCall(
        '${server.httpEndpoint}/json/version',
        headers: <String, String>{'Authorization': 'Bearer cdp-secret'},
      );
      expect(rightAuth.status, 200);

      final queryAuth = await httpCall(
          '${server.httpEndpoint}/json/version?token=cdp-secret');
      expect(queryAuth.status, 200);

      final evilOrigin = await httpCall(
        '${server.httpEndpoint}/json/version',
        headers: <String, String>{
          'Authorization': 'Bearer cdp-secret',
          'Origin': 'https://evil.example',
        },
      );
      expect(evilOrigin.status, 403);

      final localOrigin = await httpCall(
        '${server.httpEndpoint}/json/version',
        headers: <String, String>{
          'Authorization': 'Bearer cdp-secret',
          'Origin': 'http://127.0.0.1:9222',
        },
      );
      expect(localOrigin.status, 200);

      final evilHostSocket = await Socket.connect('127.0.0.1', server.port);
      evilHostSocket.write('GET /json/version HTTP/1.1\r\n'
          'Host: evil.example\r\n'
          'Authorization: Bearer cdp-secret\r\n'
          'Connection: close\r\n\r\n');
      await evilHostSocket.flush();
      final evilHostResponse = await utf8.decoder
          .bind(evilHostSocket)
          .join()
          .timeout(const Duration(seconds: 3));
      evilHostSocket.destroy();
      expect(evilHostResponse, startsWith('HTTP/1.1 400'));

      await expectLater(
        connectCdp(server.wsBrowserEndpoint),
        throwsA(anything),
      );
      final viaQuery = await connectCdp(
          '${server.wsBrowserEndpoint}?token=cdp-secret');
      addTearDown(viaQuery.close);
      final version = await viaQuery.sendResult('Browser.getVersion');
      expect(version['protocolVersion'], '1.3');
      await viaQuery.close();

      final viaHeader = await connectCdp(
        server.wsBrowserEndpoint,
        headers: <String, dynamic>{
          'Authorization': 'Bearer cdp-secret',
        },
      );
      addTearDown(viaHeader.close);
      final ping = await viaHeader.sendResult('Browser.getVersion');
      expect('${ping['product']}', contains('RustBrowser'));
      await viaHeader.close();
    });

    test('rejects unknown WebSocket target and bounds clients', () async {
      final session = FakeCdpSession();
      final server = makeCdp(session, maxClients: 1);
      await server.start();
      addTearDown(() => server.stop(force: true));

      await expectLater(
        connectCdp(server.wsPageEndpoint('TAB-99')),
        throwsA(anything),
      );

      final first = await connectCdp(server.wsPageEndpoint('TAB-1'));
      addTearDown(first.close);
      expect(server.clientCount, 1);
      expect(first.socket.readyState, WebSocket.open);

      await expectLater(
        connectCdp(server.wsBrowserEndpoint),
        throwsA(anything),
      );

      await server.stop(force: true);
      expect(server.isRunning, isFalse);
      expect(server.clientCount, 0);
      await expectLater(
        connectCdp(server.wsBrowserEndpoint),
        throwsA(anything),
      );
      await expectLater(
        httpCall('${server.httpEndpoint}/json/version'),
        throwsA(anything),
      );
    });
  });

  // -------------------------------------------------------------------------
  // Page WebSocket subset
  // -------------------------------------------------------------------------
  group('CDP page WebSocket subset', () {
    test('Runtime, Page, DOM, Emulation and Input commands', () async {
      final session = FakeCdpSession();
      final server = makeCdp(session);
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));
      addTearDown(client.close);

      final version = await client.sendResult('Browser.getVersion');
      expect(version['protocolVersion'], '1.3');
      expect('${version['product']}', contains('RustBrowser'));

      final targets = await client.sendResult('Target.getTargets');
      final infos = targets['targetInfos'] as List;
      expect(infos, hasLength(2));
      expect((infos[0] as Map)['targetId'], 'TAB-1');
      expect((infos[1] as Map)['targetId'], 'TAB-2');

      // Runtime.enable + execution context event.
      await client.sendResult('Runtime.enable');
      final contextEvent = await client.waitForEvent(
          'Runtime.executionContextCreated');
      final context = (contextEvent['params'] as Map)['context'] as Map;
      expect(context['id'], 1);
      expect(context['origin'], 'https://example.test');

      final eval = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': '1 + 2',
          'returnByValue': true,
        },
      );
      final evalResult = eval['result'] as Map;
      expect(evalResult['type'], 'number');
      expect(evalResult['value'], 3);

      final titleEval = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'document.title',
          'returnByValue': true,
        },
      );
      expect((titleEval['result'] as Map)['value'], 'Example Start');

      session.evalResults['({a:1,b:"x"})'] = '{"a":1,"b":"x"}';
      final objEval = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': '({a:1,b:"x"})'},
      );
      final objResult = objEval['result'] as Map;
      expect(objResult['type'], 'object');
      expect(objResult['className'], 'Object');
      expect('${objResult['objectId']}', startsWith('cdp-object-'));
      final props = await client.sendResult(
        'Runtime.getProperties',
        <String, dynamic>{'objectId': objResult['objectId']},
      );
      final propList = (props['result'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final propA = propList.firstWhere((p) => p['name'] == 'a');
      final propB = propList.firstWhere((p) => p['name'] == 'b');
      expect((propA['value'] as Map)['value'], 1);
      expect((propB['value'] as Map)['value'], 'x');

      final objByValue = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': '({a:1,b:"x"})',
          'returnByValue': true,
        },
      );
      expect((objByValue['result'] as Map)['value'], <String, dynamic>{
        'a': 1,
        'b': 'x',
      });

      session.evaluateError = 'ReferenceError: boom';
      final failedEval = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': 'boom()'},
      );
      expect(failedEval['exceptionDetails'], isA<Map>());
      expect('${failedEval['exceptionDetails']['exception']['description']}',
          contains('boom'));
      session.evaluateError = null;

      // Page lifecycle, navigation, history, screenshot.
      await client.sendResult('Page.enable');
      final nav = await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/page2'},
      );
      expect(nav['url'], 'https://example.test/page2');
      expect(nav['frameId'], 'main');
      expect(session.calls, contains('navigate:https://example.test/page2'));
      final frameEvent =
          await client.waitForEvent('Page.frameNavigated', from: 0);
      final frame = (frameEvent['params'] as Map)['frame'] as Map;
      expect(frame['url'], 'https://example.test/page2');
      expect(frame['id'], 'main');
      final loadEvent = await client.waitForEvent('Page.loadEventFired');
      expect((loadEvent['params'] as Map)['timestamp'], isA<num>());

      final history = await client.sendResult('Page.getNavigationHistory');
      expect(history['currentIndex'], 0);
      final entries = history['entries'] as List;
      expect(entries, hasLength(1));
      expect((entries[0] as Map)['url'], 'https://example.test/page2');
      expect((entries[0] as Map)['title'],
          'Loaded https://example.test/page2');

      final frameTree = await client.sendResult('Page.getFrameTree');
      expect(
        frameTree['frameTree']['frame']['url'],
        'https://example.test/page2',
      );

      await client.sendResult('Page.reload');
      expect(session.calls, contains('reload'));
      final layout = await client.sendResult('Page.getLayoutMetrics');
      expect(layout['layoutViewport']['clientWidth'], 800);
      expect(layout['layoutViewport']['clientHeight'], 600);

      session.screenshotResponse = <String, dynamic>{
        'mimeType': 'image/png',
        'width': 1,
        'height': 1,
        'base64': base64Encode(<int>[137, 80, 78, 71]),
      };
      final screenshot = await client.sendResult(
        'Page.captureScreenshot',
        <String, dynamic>{'format': 'png'},
      );
      expect(screenshot['data'], session.screenshotResponse!['base64']);
      session.screenshotResponse = null;
      final noScreenshot = await client.send(
        'Page.captureScreenshot',
        <String, dynamic>{'format': 'png'},
      );
      expect(noScreenshot['error']['code'], -32000);
      expect('${noScreenshot['error']['message']}',
          contains('Screenshot unavailable'));
      final badFormat = await client.send(
        'Page.captureScreenshot',
        <String, dynamic>{'format': 'jpeg'},
      );
      expect(badFormat['error']['code'], -32602);

      // DOM.
      await client.sendResult('DOM.enable');
      final document = await client.sendResult(
        'DOM.getDocument',
        <String, dynamic>{'depth': -1},
      );
      final root = document['root'] as Map;
      expect(root['nodeType'], 9);
      expect(root['nodeName'], '#document');
      final htmlNode = (root['children'] as List).first as Map;
      expect(htmlNode['nodeName'], 'HTML');
      final bodyNode = (htmlNode['children'] as List).first as Map;
      expect(bodyNode['nodeName'], 'BODY');
      expect((bodyNode['children'] as List), isNotEmpty);
      expect('${(bodyNode['children'] as List).first['nodeValue']}',
          contains('Loaded https://example.test/page2'));

      final found = await client.sendResult(
        'DOM.querySelector',
        <String, dynamic>{'nodeId': 1, 'selector': '#title'},
      );
      expect(found['nodeId'], greaterThan(0));
      final missing = await client.sendResult(
        'DOM.querySelector',
        <String, dynamic>{'nodeId': 1, 'selector': '#missing'},
      );
      expect(missing['nodeId'], 0);
      final many = await client.sendResult(
        'DOM.querySelectorAll',
        <String, dynamic>{'nodeId': 1, 'selector': '.item'},
      );
      expect((many['nodeIds'] as List), hasLength(2));
      final badSelector = await client.send(
        'DOM.querySelector',
        <String, dynamic>{'nodeId': 1, 'selector': '###'},
      );
      expect(badSelector['error']['code'], -32000);
      final described = await client.sendResult(
        'DOM.describeNode',
        <String, dynamic>{'nodeId': 1},
      );
      expect((described['node'] as Map)['nodeName'], '#document');

      // Emulation + Input.
      await client.sendResult(
        'Emulation.setDeviceMetricsOverride',
        <String, dynamic>{
          'width': 640,
          'height': 480,
          'deviceScaleFactor': 2,
          'mobile': true,
        },
      );
      expect(session.calls, contains('set_viewport:640.0:480.0'));
      expect(session.viewportWidth, 640);
      await client.sendResult('Emulation.setTouchEmulationEnabled',
          <String, dynamic>{'enabled': true});
      await client.sendResult('Page.stopLoading');
      await client.sendResult(
        'Input.dispatchMouseEvent',
        <String, dynamic>{
          'type': 'mousePressed',
          'x': 12.5,
          'y': 34.5,
          'button': 'left',
          'clickCount': 1,
        },
      );
      expect(session.calls, contains('click:12.5,34.5'));
      await client.sendResult(
        'Input.dispatchMouseEvent',
        <String, dynamic>{
          'type': 'mouseReleased',
          'x': 12.5,
          'y': 34.5,
          'button': 'left',
          'clickCount': 1,
        },
      );
      expect(
          session.calls.where((c) => c == 'click:12.5,34.5'), hasLength(1));
      await client.sendResult(
        'Input.insertText',
        <String, dynamic>{'text': 'hello'},
      );
      expect(session.calls, contains('type:active:hello:false'));
    });

    test('streams Network and Log/Runtime console events', () async {
      final session = FakeCdpSession();
      final server = makeCdp(session);
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));
      addTearDown(client.close);

      await client.sendResult('Runtime.enable');
      await client.sendResult('Network.enable');
      final logStart = client.messages.length;
      await client.sendResult('Log.enable');

      await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': 'console.log("hello cdp")'},
      );
      final consoleEvent = await client.waitForEvent(
        'Runtime.consoleAPICalled',
        from: logStart,
      );
      final args = (consoleEvent['params'] as Map)['args'] as List;
      expect((args.first as Map)['value'], 'hello cdp');
      final logEvent = await client.waitForEvent(
        'Log.entryAdded',
        from: logStart,
      );
      final entry = (logEvent['params'] as Map)['entry'] as Map;
      expect(entry['text'], 'hello cdp');
      expect(entry['source'], 'javascript');
      expect(entry['level'], 'info');
      expect(entry['timestamp'], isA<num>());

      final networkStart = client.messages.length;
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/net'},
      );
      final requestEvent = await client.waitForEvent(
        'Network.requestWillBeSent',
        from: networkStart,
      );
      final requestParams = requestEvent['params'] as Map;
      expect((requestParams['request'] as Map)['url'],
          'https://example.test/net');
      expect((requestParams['request'] as Map)['method'], 'GET');
      expect(requestParams['type'], 'Document');
      final responseEvent = await client.waitForEvent(
        'Network.responseReceived',
        from: networkStart,
      );
      final responseParams = responseEvent['params'] as Map;
      expect((responseParams['response'] as Map)['status'], 200);
      expect((responseParams['response'] as Map)['url'],
          'https://example.test/net');
      final finishedEvent = await client.waitForEvent(
        'Network.loadingFinished',
        from: networkStart,
      );
      expect((finishedEvent['params'] as Map)['requestId'],
          requestParams['requestId']);

      // Error network entries emit loadingFailed.
      final failureStart = client.messages.length;
      session.addNetwork(
        url: 'https://example.test/broken',
        status: 0,
        size: 0,
        type: 'fetch',
        error: 'connection refused',
      );
      await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': '1 + 2'},
      );
      final failedEvent = await client.waitForEvent(
        'Network.loadingFailed',
        from: failureStart,
      );
      expect((failedEvent['params'] as Map)['errorText'],
          'connection refused');
    });

    test('validates JSON-RPC framing, ids, params and unknown methods',
        () async {
      final session = FakeCdpSession();
      final server = makeCdp(session);
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));
      addTearDown(client.close);

      var from = client.messages.length;
      await client.sendRaw('{not json');
      final parseError = await client.waitForMessage(
        (m) =>
            m['id'] == null &&
            m['error'] is Map &&
            m['error']['code'] == -32700,
        from: from,
      );
      expect('${parseError['error']['message']}', contains('Parse error'));

      from = client.messages.length;
      await client.sendRaw(jsonEncode(<String, dynamic>{
        'id': true,
        'method': 'Browser.getVersion',
      }));
      final invalidId = await client.waitForMessage(
        (m) =>
            m['id'] == null &&
            m['error'] is Map &&
            m['error']['code'] == -32600,
        from: from,
      );
      expect('${invalidId['error']['message']}', contains('id'));

      from = client.messages.length;
      await client.sendRaw(jsonEncode(<String, dynamic>{
        'id': 99,
        'method': 'Runtime.evaluate',
        'params': 'not-an-object',
      }));
      final invalidParams = await client.waitForMessage(
        (m) => m['id'] == 99 && m['error'] is Map,
        from: from,
      );
      expect(invalidParams['error']['code'], -32602);

      final unknown = await client.send(
        'Bogus.method',
        <String, dynamic>{},
      );
      expect(unknown['error']['code'], -32601);
      expect('${unknown['error']['message']}', contains('Bogus.method'));

      from = client.messages.length;
      await client.sendRaw(jsonEncode(<String, dynamic>{
        'id': 'string-id',
        'method': 'Browser.getVersion',
      }));
      final stringId = await client.waitForMessage(
        (m) => m['id'] == 'string-id',
        from: from,
      );
      expect(stringId['result']['protocolVersion'], '1.3');

      // Notification without id produces no response but does not break.
      from = client.messages.length;
      await client.sendRaw(jsonEncode(<String, dynamic>{
        'method': 'Runtime.evaluate',
        'params': <String, dynamic>{'expression': '1 + 2'},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        client.messages
            .sublist(from)
            .where((m) => m.containsKey('id') || m.containsKey('error')),
        isEmpty,
      );
      final afterNotification =
          await client.sendResult('Browser.getVersion');
      expect(afterNotification['protocolVersion'], '1.3');
    });
  });

  // -------------------------------------------------------------------------
  // Browser endpoint / targets / sessions
  // -------------------------------------------------------------------------
  group('CDP browser WebSocket and targets', () {
    test('Target methods, flattened sessions and auto-attach events',
        () async {
      final session = FakeCdpSession();
      final server = makeCdp(session);
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsBrowserEndpoint);
      addTearDown(client.close);

      final browserVersion = await client.sendResult('Browser.getVersion');
      expect(browserVersion['protocolVersion'], '1.3');

      final targets = await client.sendResult('Target.getTargets');
      expect(targets['targetInfos'] as List, hasLength(2));

      await client.sendResult(
        'Target.activateTarget',
        <String, dynamic>{'targetId': 'TAB-2'},
      );
      expect(session.activeTab, 1);

      final created = await client.sendResult(
        'Target.createTarget',
        <String, dynamic>{'url': 'https://example.test/created'},
      );
      expect(created['targetId'], 'TAB-3');
      expect(session.tabs, hasLength(3));
      expect(session.activeTab, 2);
      final createdEvent = await client.waitForEvent('Target.targetCreated');
      expect((createdEvent['params'] as Map)['targetInfo']['targetId'],
          'TAB-3');

      final attached = await client.sendResult(
        'Target.attachToTarget',
        <String, dynamic>{'targetId': 'TAB-1', 'flatten': true},
      );
      final sid = attached['sessionId'] as String;
      expect(sid, isNotEmpty);
      final evalResponse = await client.send(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'document.title',
          'returnByValue': true,
        },
        sid,
      );
      expect(evalResponse['sessionId'], sid);
      expect(
        (evalResponse['result'] as Map)['result']['value'],
        'Example Start',
      );
      expect(session.activeTab, 0);

      final autoStart = client.messages.length;
      await client.sendResult(
        'Target.setAutoAttach',
        <String, dynamic>{
          'autoAttach': true,
          'waitForDebuggerOnStart': false,
          'flatten': true,
        },
      );
      final autoEvent = await client.waitForEvent(
        'Target.attachedToTarget',
        from: autoStart,
      );
      expect(
        (autoEvent['params'] as Map)['targetInfo']['targetId'],
        isIn(<String>['TAB-2', 'TAB-3']),
      );

      final closed = await client.sendResult(
        'Target.closeTarget',
        <String, dynamic>{'targetId': 'TAB-3'},
      );
      expect(closed['success'], isTrue);
      expect(session.tabs, hasLength(2));
      final destroyed = await client.waitForEvent('Target.targetDestroyed');
      expect((destroyed['params'] as Map)['targetId'], 'TAB-3');

      await client.sendResult(
        'Target.detachFromTarget',
        <String, dynamic>{'sessionId': sid},
      );
      final detached = await client.send(
        'Runtime.evaluate',
        <String, dynamic>{'expression': '1 + 2'},
        sid,
      );
      expect(detached['error']['code'], -32000);
      expect('${detached['error']['message']}', contains('No session'));

      final badAttach = await client.send(
        'Target.attachToTarget',
        <String, dynamic>{'targetId': 'TAB-99'},
      );
      expect(badAttach['error']['code'], -32000);
      final badClose = await client.send(
        'Target.closeTarget',
        <String, dynamic>{'targetId': 'TAB-99'},
      );
      expect(badClose['error']['code'], -32000);

      // Browser endpoint fallback routes page commands to the active target.
      final fallback = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'document.title',
          'returnByValue': true,
        },
      );
      expect((fallback['result'] as Map)['value'], 'Example Start');
    });
  });

  // -------------------------------------------------------------------------
  // MCP HTTP + CDP shared-session integration
  // -------------------------------------------------------------------------
  group('MCP bridge + CDP integration', () {
    test('BrowserMcpHttpServer starts/stops CDP alongside MCP on one session',
        () async {
      final session = FakeCdpSession();
      final rpc = BrowserMcpServer(
        session: session,
        policy: const McpPermissionPolicy.allowAll(),
      );
      final cdp = CdpServer(session: session, requestedPort: 0);
      final http = BrowserMcpHttpServer(
        server: rpc,
        requestedPort: 0,
        token: 'mcp-token',
        cdpServer: cdp,
        onLog: (_) {},
      );
      await http.start();
      addTearDown(() => http.stop(force: true));
      expect(http.isRunning, isTrue);
      expect(cdp.isRunning, isTrue);

      final mcp = await httpCall(
        http.endpoint,
        method: 'POST',
        headers: <String, String>{'Authorization': 'Bearer mcp-token'},
        body: <String, dynamic>{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
      );
      expect(mcp.status, 200);
      expect(jsonDecode(mcp.body)['result'], <String, dynamic>{});

      final version =
          await httpCall('${cdp.httpEndpoint}/json/version');
      expect(version.status, 200);
      expect(jsonDecode(version.body)['Protocol-Version'], '1.3');

      final client = await connectCdp(cdp.wsPageEndpoint('TAB-1'));
      addTearDown(client.close);
      final eval = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': '1 + 2',
          'returnByValue': true,
        },
      );
      expect((eval['result'] as Map)['value'], 3);
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/shared'},
      );
      expect(session.active.url, 'https://example.test/shared');

      await http.stop(force: true);
      expect(http.isRunning, isFalse);
      expect(cdp.isRunning, isFalse);
    });

    test('BrowserMcpHttpServer rejects bad CDP port without leaking HTTP',
        () async {
      final blocker = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => blocker.close(force: true));
      final session = FakeCdpSession();
      final rpc = BrowserMcpServer(
        session: session,
        policy: const McpPermissionPolicy.allowAll(),
      );
      final cdp = CdpServer(session: session, requestedPort: blocker.port);
      final http = BrowserMcpHttpServer(
        server: rpc,
        requestedPort: 0,
        token: 'mcp-token',
        cdpServer: cdp,
        onLog: (_) {},
      );
      await expectLater(http.start(), throwsA(isA<SocketException>()));
      expect(http.isRunning, isFalse);
      expect(cdp.isRunning, isFalse);
    });
  });

  // -------------------------------------------------------------------------
  // Headless adapter additions (guarded by the real Rust engine)
  // -------------------------------------------------------------------------
  group('HeadlessBrowserSession CDP adapter', () {
    String? engineSkip;
    try {
      final probe = BrowserEngine.open();
      probe.dispose();
    } catch (e) {
      engineSkip = 'Rust engine library unavailable: $e';
    }

    test('newTab, closeTab, navigationHistory and setViewport', () async {
      final fixture = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      fixture.listen((request) async {
        request.response.headers.contentType = ContentType.html;
        if (request.uri.path == '/next') {
          request.response
              .write('<html><head><title>Next</title></head>'
                  '<body><h1>Next page</h1></body></html>');
        } else {
          request.response
              .write('<html><head><title>Start</title></head>'
                  '<body><h1 id="title">Start page</h1></body></html>');
        }
        await request.response.close();
      });
      final session = HeadlessBrowserSession(
        viewportWidth: 800,
        viewportHeight: 600,
        navigationTimeout: const Duration(seconds: 10),
      );
      try {
        final base = 'http://127.0.0.1:${fixture.port}';
        await session.navigate('$base/');
        await expectLater(
          session.newTab(url: 'not-a-url'),
          throwsA(isA<McpToolException>()),
        );
        final created = await session.newTab(url: '$base/next');
        expect((created['tabs'] as List), hasLength(2));
        expect(created['activeIndex'], 1);
        expect(created['title'], 'Next');
        expect(created['selected'], 1);

        final history = await session.navigationHistory();
        expect(history['currentIndex'], 0);
        final entries = history['entries'] as List;
        expect(entries, hasLength(1));
        expect((entries.first as Map)['url'], '$base/next');

        await session.setViewport(width: 640, height: 480);
        expect(session.viewportWidth, 640);
        expect(session.viewportHeight, 480);
        final scene = await session.getScene(maxBoxes: 5);
        expect(scene['width'], 640);
        expect(scene['height'], greaterThan(0));
        await expectLater(
          session.setViewport(width: 0, height: 480),
          throwsA(isA<McpToolException>()),
        );

        final closed = await session.closeTab(1);
        expect((closed['tabs'] as List), hasLength(1));
        expect(closed['url'], '$base/');
        expect(closed['title'], 'Start');

        // Closing the last tab resets it to about:blank.
        final lastClosed = await session.closeTab(0);
        expect((lastClosed['tabs'] as List), hasLength(1));
        expect(lastClosed['url'], 'about:blank');
      } finally {
        await session.close();
        await fixture.close(force: true);
      }
    }, skip: engineSkip);
  });

  // -------------------------------------------------------------------------
  // CLI parsing
  // -------------------------------------------------------------------------
  group('MCP CLI CDP option parsing', () {
    test('parses defaults and CDP flags', () {
      final defaults = parseBrowserMcpCliArgs(const <String>[]);
      expect(defaults.http, isFalse);
      expect(defaults.port, 8765);
      expect(defaults.cdp, isFalse);
      expect(defaults.cdpPort, 9222);
      expect(defaults.cdpToken, isNull);
      expect(defaults.allowRead, isTrue);
      expect(defaults.allowEval, isFalse);

      final cdpOn = parseBrowserMcpCliArgs(<String>['--cdp']);
      expect(cdpOn.cdp, isTrue);
      expect(cdpOn.cdpPort, 9222);

      final cdpPort = parseBrowserMcpCliArgs(<String>['--cdp-port', '0']);
      expect(cdpPort.cdp, isTrue);
      expect(cdpPort.cdpPort, 0);

      final cdpEquals =
          parseBrowserMcpCliArgs(<String>['--cdp-port=9333']);
      expect(cdpEquals.cdp, isTrue);
      expect(cdpEquals.cdpPort, 9333);

      final cdpShort = parseBrowserMcpCliArgs(<String>['--cdp=9444']);
      expect(cdpShort.cdp, isTrue);
      expect(cdpShort.cdpPort, 9444);

      final combined = parseBrowserMcpCliArgs(<String>[
        '--http',
        '--port',
        '0',
        '--token',
        'mcp-token',
        '--cdp-port',
        '9222',
        '--cdp-token',
        'cdp-token',
        '--allow-all',
        '--viewport',
        '800x600',
        '--url',
        'https://example.test/',
      ]);
      expect(combined.http, isTrue);
      expect(combined.port, 0);
      expect(combined.token, 'mcp-token');
      expect(combined.cdp, isTrue);
      expect(combined.cdpPort, 9222);
      expect(combined.cdpToken, 'cdp-token');
      expect(combined.allowRead, isTrue);
      expect(combined.allowEval, isTrue);
      expect(combined.allowNavigation, isTrue);
      expect(combined.allowInteraction, isTrue);
      expect(combined.viewportWidth, 800);
      expect(combined.viewportHeight, 600);
      expect(combined.url, 'https://example.test/');

      final help = parseBrowserMcpCliArgs(<String>['--help']);
      expect(help.help, isTrue);
    });

    test('rejects invalid CDP ports, tokens and unknown options', () {
      expect(
        () => parseBrowserMcpCliArgs(<String>['--cdp-port', 'nope']),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseBrowserMcpCliArgs(<String>['--cdp-port=70000']),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseBrowserMcpCliArgs(<String>['--cdp-port']),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseBrowserMcpCliArgs(<String>['--cdp-token=']),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseBrowserMcpCliArgs(<String>['--cdp=abc']),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseBrowserMcpCliArgs(<String>['--unknown-flag']),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

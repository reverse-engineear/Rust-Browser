import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/devtools/cdp_server.dart';
import 'package:rust_browser/devtools/headless_session.dart';
import 'package:rust_browser/devtools/mcp_tools.dart';
import 'package:rust_browser/engine/engine.dart';

// ---------------------------------------------------------------------------
// Mock session implementing the extended CDP adapter surface
// ---------------------------------------------------------------------------

class MockAdvancedSession extends McpBrowserSession {
  MockAdvancedSession({
    this.interceptSupported = false,
    this.html = '<html><body><div id="box" style="color: red" class="box">'
        'Hi</div><script>var inlineScript = 1;</script></body></html>',
    this.css = '.box { color: rgb(1, 2, 3); font-weight: 700; }',
  });

  final bool interceptSupported;
  String html;
  final String css;
  final List<Map<String, dynamic>> tabs = <Map<String, dynamic>>[
    <String, dynamic>{
      'url': 'https://example.test/start',
      'title': 'Example Start',
      'active': true,
    },
  ];
  int activeTab = 0;
  final List<String> calls = <String>[];
  final List<String> evaluatedScripts = <String>[];
  final List<Map<String, dynamic>> cookies = <Map<String, dynamic>>[];
  final Map<String, String> attributes = <String, String>{};
  final Map<String, dynamic> computedProperties = <String, dynamic>{
    'display': 'block',
    'color': 'rgb(1, 2, 3)',
  };
  final List<String> newDocScripts = <String>[];
  String? userAgent;
  List<Map<String, String>> mediaFeatures = <Map<String, String>>[];
  bool scriptDisabled = false;

  Map<String, dynamic> get active => tabs[activeTab];

  @override
  String get adapterName => 'mock-advanced';

  @override
  bool get supportsRequestInterception => interceptSupported;

  @override
  bool get supportsNewDocumentScripts => false;

  @override
  Future<void> setUserAgent({
    required String userAgent,
    String? acceptLanguage,
    String? platform,
  }) async {
    this.userAgent = userAgent;
    await super.setUserAgent(
      userAgent: userAgent,
      acceptLanguage: acceptLanguage,
      platform: platform,
    );
  }

  @override
  Future<void> setEmulatedMedia({
    List<Map<String, String>> features = const <Map<String, String>>[],
  }) async {
    mediaFeatures = features;
    await super.setEmulatedMedia(features: features);
  }

  @override
  Future<void> setScriptExecutionDisabled(bool disabled) async {
    scriptDisabled = disabled;
    await super.setScriptExecutionDisabled(disabled);
  }

  @override
  Future<Map<String, dynamic>> navigate(String url) async {
    calls.add('navigate:$url');
    if (supportsRequestInterception && requestPausedHandler != null) {
      final decision = await requestPausedHandler!(<String, dynamic>{
        'url': url,
        'method': 'GET',
        'resourceType': 'Document',
        'headers': <String, dynamic>{'Accept': 'text/html'},
      });
      final action = '${decision['action'] ?? 'continue'}';
      if (action == 'fail') {
        throw McpToolException(
            'Request failed: ${decision['errorReason'] ?? 'Failed'}');
      }
      if (action == 'fulfill') {
        final body = '${decision['body'] ?? ''}';
        final titleMatch =
            RegExp(r'<title>([^<]*)</title>', caseSensitive: false)
                .firstMatch(body);
        final title = titleMatch?.group(1) ?? 'Fulfilled';
        active['url'] = url;
        active['title'] = title;
        return <String, dynamic>{
          'ok': true,
          'url': url,
          'title': title,
          'statusCode': (decision['statusCode'] as num?)?.toInt() ?? 200,
        };
      }
    }
    active['url'] = url;
    active['title'] = 'Loaded $url';
    return <String, dynamic>{
      'ok': true,
      'url': url,
      'title': active['title'],
      'statusCode': 200,
    };
  }

  @override
  Future<Map<String, dynamic>> back() async =>
      <String, dynamic>{'ok': true, 'url': active['url'], 'title': active['title']};

  @override
  Future<Map<String, dynamic>> forward() async =>
      <String, dynamic>{'ok': true, 'url': active['url'], 'title': active['title']};

  @override
  Future<Map<String, dynamic>> reload() async {
    calls.add('reload');
    return <String, dynamic>{
      'ok': true,
      'url': active['url'],
      'title': active['title'],
    };
  }

  @override
  Future<Map<String, dynamic>> evaluate(String script) async {
    calls.add('evaluate:$script');
    if (scriptDisabled) {
      return <String, dynamic>{
        'result': '',
        'logs': <String>[],
        'error': 'Script execution is disabled',
      };
    }
    if (script == '1 + 2') {
      return <String, dynamic>{'result': '3', 'logs': <String>[], 'error': null};
    }
    if (script == 'document.title') {
      return <String, dynamic>{
        'result': active['title'],
        'logs': <String>[],
        'error': null,
      };
    }
    if (script == '1 + 3') {
      return <String, dynamic>{'result': '4', 'logs': <String>[], 'error': null};
    }
    if (script.contains('window.__injected') &&
        !script.contains('JSON.stringify')) {
      evaluatedScripts.add(script);
      return <String, dynamic>{
        'result': 'yes',
        'logs': <String>[],
        'error': null,
      };
    }
    if (script.startsWith('(function(){try{var el=document.querySelector(')) {
      if (script.contains('__CDP_NOT_FOUND__')) {
        return <String, dynamic>{
          'result': '__CDP_NOT_FOUND__',
          'logs': <String>[],
          'error': null,
        };
      }
    }
    if (script.contains('"a":1') || script.contains('a:1')) {
      return <String, dynamic>{
        'result': '{"a":1,"b":"x"}',
        'logs': <String>[],
        'error': null,
      };
    }
    return <String, dynamic>{
      'result': 'undefined',
      'logs': <String>[],
      'error': null,
    };
  }

  @override
  Future<Map<String, dynamic>> snapshot({
    required int maxChars,
    required int maxBoxes,
  }) async {
    return <String, dynamic>{
      'title': active['title'],
      'url': active['url'],
      'text': 'Hi',
      'boxes': <dynamic>[],
    };
  }

  @override
  Future<Map<String, dynamic>> click({
    String? selector,
    double? x,
    double? y,
  }) async =>
      <String, dynamic>{'clicked': true};

  @override
  Future<Map<String, dynamic>> typeText({
    String? selector,
    required String text,
    bool submit = false,
  }) async =>
      <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> setValue({
    required String selector,
    required String value,
  }) async =>
      <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> scroll({
    required double dx,
    required double dy,
  }) async =>
      <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> screenshot({required String format}) async =>
      throw const McpToolException('screenshot unavailable');

  @override
  Future<Map<String, dynamic>> consoleLogs({required int limit}) async =>
      <String, dynamic>{'logs': <String>[], 'count': 0};

  @override
  Future<Map<String, dynamic>> networkLog({required int limit}) async =>
      <String, dynamic>{'entries': <dynamic>[], 'count': 0};

  @override
  Future<Map<String, dynamic>> tabsList() async => <String, dynamic>{
        'tabs': <Map<String, dynamic>>[
          for (var i = 0; i < tabs.length; i++)
            <String, dynamic>{
              'index': i,
              'title': tabs[i]['title'],
              'url': tabs[i]['url'],
              'active': i == activeTab,
            },
        ],
        'activeIndex': activeTab,
      };

  @override
  Future<Map<String, dynamic>> selectTab(int index) async {
    activeTab = index;
    return <String, dynamic>{...await tabsList(), 'selected': index};
  }

  @override
  Future<Map<String, dynamic>> getScene({required int maxBoxes}) async =>
      <String, dynamic>{
        'width': 800,
        'height': 600,
        'background': '#ffffff',
        'boxCount': 0,
        'boxes': <dynamic>[],
        'truncated': false,
      };

  @override
  Future<Map<String, dynamic>> waitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  }) async =>
      <String, dynamic>{'matched': true, 'elapsedMs': 1};

  @override
  Future<Map<String, dynamic>> computedStyle({
    required String selector,
    String? pseudo,
  }) async {
    calls.add('computedStyle:$selector');
    return <String, dynamic>{
      'found': true,
      'properties': computedProperties,
    };
  }

  @override
  Future<Map<String, dynamic>> getOuterHTML({required String selector}) async {
    calls.add('outerHTML:$selector');
    final attrs = attributes.entries
        .map((e) => ' ${e.key}="${e.value}"')
        .join();
    final styleMatch =
        RegExp(r'style="([^"]*)"').firstMatch(html)?.group(1) ?? 'color: red';
    return <String, dynamic>{
      'found': true,
      'outerHTML':
          '<div id="box" class="box" style="$styleMatch"$attrs>Hi</div>',
    };
  }

  @override
  Future<Map<String, dynamic>> setAttribute({
    required String selector,
    required String name,
    required String value,
  }) async {
    calls.add('setAttribute:$selector:$name:$value');
    attributes[name] = value;
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> removeAttribute({
    required String selector,
    required String name,
  }) async {
    calls.add('removeAttribute:$selector:$name');
    attributes.remove(name);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> getCookies({String? url}) async {
    calls.add('getCookies:${url ?? ''}');
    return <String, dynamic>{
      'cookies': cookies.map((c) => Map<String, dynamic>.from(c)).toList(),
    };
  }

  @override
  Future<void> setCookie(Map<String, dynamic> cookie) async {
    calls.add('setCookie:${cookie['name']}');
    cookies.removeWhere((c) => c['name'] == cookie['name']);
    cookies.add(Map<String, dynamic>.from(cookie));
  }

  @override
  Future<void> deleteCookies({
    String? name,
    String? url,
    String? domain,
    String? path,
  }) async {
    calls.add('deleteCookies:${name ?? ''}');
    cookies.removeWhere((c) => name == null || c['name'] == name);
  }

  @override
  Future<void> clearCookies() async {
    calls.add('clearCookies');
    cookies.clear();
  }

  @override
  Future<String> documentStylesheetText() async {
    calls.add('stylesheetText');
    return css;
  }

  @override
  Future<List<Map<String, dynamic>>> listResources() async =>
      <Map<String, dynamic>>[
        <String, dynamic>{
          'url': active['url'],
          'type': 'Document',
          'mimeType': 'text/html',
          'contentSize': html.length,
        },
      ];

  @override
  Future<Map<String, dynamic>> resourceContent(String url) async {
    if (url == active['url']) {
      return <String, dynamic>{'content': html, 'base64Encoded': false};
    }
    throw McpToolException('No resource found for URL: $url');
  }
}

// ---------------------------------------------------------------------------
// Loopback CDP test client
// ---------------------------------------------------------------------------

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
        final String text =
            data is String ? data : utf8.decode(data as List<int>);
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
    return completer.future.timeout(const Duration(seconds: 4));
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

  Future<Map<String, dynamic>> waitForMessage(
    bool Function(Map<String, dynamic> message) predicate, {
    int from = 0,
    Duration timeout = const Duration(seconds: 4),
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

Future<CdpTestClient> connectCdp(String url) async {
  final socket = await WebSocket.connect(url)
      .timeout(const Duration(seconds: 3));
  final client = CdpTestClient(socket);
  addTearDown(client.close);
  return client;
}

String b64(String text) => base64Encode(utf8.encode(text));

void main() {
  // -------------------------------------------------------------------------
  // Adapter hooks
  // -------------------------------------------------------------------------
  group('CallbackMcpSession advanced hooks', () {
    test('forwards optional hooks and reports capabilities', () async {
      final calls = <String>[];
      CdpRequestPausedHandler? installed;
      final session = CallbackMcpSession(
        onTabsList: () async => <String, dynamic>{
          'tabs': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'title': 'Mock',
              'url': 'https://example.test/',
              'active': true,
            },
          ],
          'activeIndex': 0,
        },
        onSelectTab: ({required int index}) async =>
            <String, dynamic>{'selected': index},
        onComputedStyle: ({required String selector, String? pseudo}) async {
          calls.add('computed:$selector');
          return <String, dynamic>{
            'found': true,
            'properties': <String, String>{'color': 'rgb(1, 2, 3)'},
          };
        },
        onGetOuterHTML: ({required String selector}) async {
          calls.add('outer:$selector');
          return <String, dynamic>{
            'found': true,
            'outerHTML': '<div id="x">X</div>',
          };
        },
        onSetAttribute: ({
          required String selector,
          required String name,
          required String value,
        }) async {
          calls.add('setAttr:$selector:$name=$value');
          return <String, dynamic>{'ok': true};
        },
        onRemoveAttribute: ({
          required String selector,
          required String name,
        }) async {
          calls.add('removeAttr:$selector:$name');
          return <String, dynamic>{'ok': true};
        },
        onGetCookies: ({String? url}) async {
          calls.add('getCookies:${url ?? ''}');
          return <String, dynamic>{
            'cookies': <Map<String, dynamic>>[
              <String, dynamic>{'name': 'sid', 'value': '1'},
            ],
          };
        },
        onSetCookie: (Map<String, dynamic> cookie) async {
          calls.add('setCookie:${cookie['name']}');
        },
        onDeleteCookies: ({
          String? name,
          String? url,
          String? domain,
          String? path,
        }) async {
          calls.add('deleteCookies:${name ?? ''}');
        },
        onClearCookies: () async {
          calls.add('clearCookies');
        },
        onSetUserAgent: (
          String userAgent, {
          String? acceptLanguage,
          String? platform,
        }) async {
          calls.add('ua:$userAgent:$acceptLanguage:$platform');
        },
        onSetEmulatedMedia: (List<Map<String, String>> features) async {
          calls.add('media:${features.length}');
        },
        onSetScriptExecutionDisabled: (bool disabled) async {
          calls.add('scriptDisabled:$disabled');
        },
        onAddScriptOnNewDocument: (String source) async {
          calls.add('addScript:$source');
          return 'hook-script-1';
        },
        onRemoveScriptOnNewDocument: (String identifier) async {
          calls.add('removeScript:$identifier');
        },
        onStylesheetText: () async {
          calls.add('stylesheetText');
          return '.x { color: red; }';
        },
        onListResources: () async => <Map<String, dynamic>>[
          <String, dynamic>{
            'url': 'https://example.test/',
            'type': 'Document',
            'mimeType': 'text/html',
          },
        ],
        onGetResourceContent: (String url) async {
          calls.add('resource:$url');
          return <String, dynamic>{
            'content': '<html></html>',
            'base64Encoded': false,
          };
        },
        onRequestPaused: (CdpRequestPausedHandler? handler) async {
          installed = handler;
          calls.add('installPaused:${handler != null}');
        },
        onPumpEventLoop: () async {
          calls.add('pump');
          return 2;
        },
      );
      expect(session.adapterName, 'callback');
      expect(session.supportsRequestInterception, isTrue);
      expect(session.supportsNewDocumentScripts, isTrue);

      final style =
          await session.computedStyle(selector: '#x', pseudo: '::before');
      expect(style['properties']['color'], 'rgb(1, 2, 3)');
      final outer = await session.getOuterHTML(selector: '#x');
      expect(outer['outerHTML'], contains('<div id="x">'));
      await session.setAttribute(selector: '#x', name: 'data-a', value: '1');
      await session.removeAttribute(selector: '#x', name: 'data-a');
      final cookies = await session.getCookies(url: 'https://example.test/');
      expect((cookies['cookies'] as List), hasLength(1));
      await session.setCookie(<String, dynamic>{'name': 'sid', 'value': '1'});
      await session.deleteCookies(name: 'sid');
      await session.clearCookies();
      await session.setUserAgent(
        userAgent: 'UA/1',
        acceptLanguage: 'en-US',
        platform: 'Linux',
      );
      expect(session.userAgentOverride, 'UA/1');
      await session.setEmulatedMedia(features: <Map<String, String>>[
        <String, String>{'name': 'prefers-color-scheme', 'value': 'dark'},
      ]);
      expect(session.emulatedMediaFeatures, hasLength(1));
      await session.setScriptExecutionDisabled(true);
      expect(session.scriptExecutionDisabled, isTrue);
      final scriptId = await session.addScriptOnNewDocument('window.x=1');
      expect(scriptId, 'hook-script-1');
      await session.removeScriptOnNewDocument(scriptId);
      expect(await session.documentStylesheetText(), contains('.x'));
      expect(await session.listResources(), hasLength(1));
      final resource =
          await session.resourceContent('https://example.test/');
      expect(resource['content'], '<html></html>');
      Future<Map<String, dynamic>> onPause(Map<String, dynamic> request) async =>
          <String, dynamic>{'action': 'continue'};
      await session.installRequestPausedHandler(onPause);
      expect(installed, same(onPause));
      expect(await session.pumpEventLoop(), 2);
      await session.installRequestPausedHandler(null);
      expect(installed, isNull);

      expect(
        calls,
        containsAll(<String>[
          'computed:#x',
          'outer:#x',
          'setAttr:#x:data-a=1',
          'removeAttr:#x:data-a',
          'getCookies:https://example.test/',
          'setCookie:sid',
          'deleteCookies:sid',
          'clearCookies',
          'ua:UA/1:en-US:Linux',
          'media:1',
          'scriptDisabled:true',
          'addScript:window.x=1',
          'removeScript:hook-script-1',
          'stylesheetText',
          'resource:https://example.test/',
          'installPaused:true',
          'pump',
        ]),
      );
    });

    test('sessions without advanced hooks fail honestly', () async {
      final session = CallbackMcpSession(
        onTabsList: () async => <String, dynamic>{
          'tabs': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'title': 'Empty',
              'url': 'about:blank',
              'active': true,
            },
          ],
          'activeIndex': 0,
        },
      );
      expect(session.supportsRequestInterception, isFalse);
      await expectLater(
        session.getCookies(),
        throwsA(isA<McpToolException>()),
      );
      await expectLater(
        session.installRequestPausedHandler((request) async =>
            <String, dynamic>{'action': 'continue'}),
        throwsA(isA<McpToolException>()),
      );
      await expectLater(
        session.getOuterHTML(selector: 'body'),
        throwsA(isA<McpToolException>()),
      );
      await expectLater(
        session.resourceContent('https://example.test/'),
        throwsA(isA<McpToolException>()),
      );
    });
  });

  // -------------------------------------------------------------------------
  // Mock CDP advanced commands
  // -------------------------------------------------------------------------
  group('CDP advanced domains (mock adapter)', () {
    test('CSS, DOM, Storage, Debugger, Page and Emulation', () async {
      final session = MockAdvancedSession();
      final server = CdpServer(
        session: session,
        requestedPort: 0,
        onLog: (_) {},
      );
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));

      // CSS domain.
      var from = client.messages.length;
      await client.sendResult('CSS.enable');
      final sheetEvent = await client.waitForEvent('CSS.styleSheetAdded',
          from: from);
      expect(
        (sheetEvent['params'] as Map)['header']['styleSheetId'],
        'stylesheet-1',
      );
      final computed = await client.sendResult(
        'CSS.getComputedStyleForNode',
        <String, dynamic>{'nodeId': 3},
      );
      final computedList = (computed['computedStyle'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      expect(
        computedList.any((e) => e['name'] == 'color' && e['value'] == 'rgb(1, 2, 3)'),
        isTrue,
      );
      expect(
        computedList.any((e) => e['name'] == 'display' && e['value'] == 'block'),
        isTrue,
      );
      final matched = await client.sendResult(
        'CSS.getMatchedStylesForNode',
        <String, dynamic>{'nodeId': 3},
      );
      final matchedRules = (matched['matchedCSSRules'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      expect(matchedRules, isNotEmpty);
      expect(
        matchedRules.first['rule']['selectorList']['text'],
        contains('.box'),
      );
      expect(
        matchedRules.first['rule']['style']['cssProperties'],
        isNotEmpty,
      );
      final inline = await client.sendResult(
        'CSS.getInlineStylesForNode',
        <String, dynamic>{'nodeId': 3},
      );
      expect(inline['inlineStyle'], isNotNull);
      expect(
        (inline['inlineStyle']['cssProperties'] as List)
            .any((p) => p['name'] == 'color' && p['value'] == 'red'),
        isTrue,
      );
      await client.sendResult('CSS.disable');

      // DOM extensions.
      final outer = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': 3},
      );
      expect(outer['outerHTML'], contains('<div id="box"'));
      await client.sendResult(
        'DOM.setAttributeValue',
        <String, dynamic>{'nodeId': 3, 'name': 'data-cdp', 'value': 'yes'},
      );
      final updated = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': 3},
      );
      expect(updated['outerHTML'], contains('data-cdp="yes"'));
      await client.sendResult(
        'DOM.removeAttribute',
        <String, dynamic>{'nodeId': 3, 'name': 'data-cdp'},
      );
      final removed = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': 3},
      );
      expect(removed['outerHTML'], isNot(contains('data-cdp')));

      // Storage cookies and storage keys.
      expect(
        (await client.sendResult('Storage.getCookies'))['cookies'],
        isEmpty,
      );
      final setCookie = await client.sendResult(
        'Storage.setCookie',
        <String, dynamic>{
          'cookie': <String, dynamic>{
            'name': 'sid',
            'value': 'abc',
            'url': 'https://example.test/',
          },
        },
      );
      expect(setCookie['success'], isTrue);
      final listed = await client.sendResult('Storage.getCookies');
      expect((listed['cookies'] as List), hasLength(1));
      expect((listed['cookies'] as List).first['name'], 'sid');
      await client.sendResult(
        'Storage.deleteCookies',
        <String, dynamic>{'name': 'sid'},
      );
      expect(
        (await client.sendResult('Storage.getCookies'))['cookies'],
        isEmpty,
      );
      await client.sendResult(
        'Storage.setCookie',
        <String, dynamic>{
          'cookie': <String, dynamic>{
            'name': 'theme',
            'value': 'dark',
            'url': 'https://example.test/',
          },
        },
      );
      await client.sendResult('Storage.clearCookies');
      expect(
        (await client.sendResult('Storage.getCookies'))['cookies'],
        isEmpty,
      );
      final storageKey = await client.sendResult(
        'Storage.getStorageKeyForFrame',
        <String, dynamic>{'frameId': 'main'},
      );
      expect(storageKey['storageKey'], 'https://example.test');

      // Debugger synthetic behavior.
      from = client.messages.length;
      final debuggerEnable = await client.sendResult('Debugger.enable');
      expect(debuggerEnable['debuggerId'], isNotEmpty);
      final parsedEvent = await client.waitForEvent('Debugger.scriptParsed',
          from: from);
      final parsed = parsedEvent['params'] as Map;
      final scriptId = '${parsed['scriptId']}';
      expect(parsed['url'], 'https://example.test/start');
      final source = await client.sendResult(
        'Debugger.getScriptSource',
        <String, dynamic>{'scriptId': scriptId},
      );
      expect(source['scriptSource'], contains('inlineScript'));

      final setBreakpoint = await client.sendResult(
        'Debugger.setBreakpoint',
        <String, dynamic>{
          'location': <String, dynamic>{
            'scriptId': scriptId,
            'lineNumber': 0,
            'columnNumber': 0,
          },
        },
      );
      final breakpointId = setBreakpoint['breakpointId'] as String;
      expect(breakpointId, startsWith('bp-'));
      expect(setBreakpoint['actualLocation']['lineNumber'], 0);

      from = client.messages.length;
      final byUrl = await client.sendResult(
        'Debugger.setBreakpointsByUrl',
        <String, dynamic>{
          'url': 'https://example.test/start',
          'breakpoints': <Map<String, dynamic>>[
            <String, dynamic>{'lineNumber': 1},
          ],
        },
      );
      expect((byUrl['breakpointIds'] as List), hasLength(1));
      await client.waitForEvent('Debugger.breakpointResolved', from: from);
      await client.sendResult(
        'Debugger.removeBreakpoint',
        <String, dynamic>{'breakpointId': breakpointId},
      );
      final removeUnknown = await client.send(
        'Debugger.removeBreakpoint',
        <String, dynamic>{'breakpointId': 'bp-nope'},
      );
      expect(removeUnknown['error']['code'], -32000);

      from = client.messages.length;
      await client.sendResult('Debugger.pause');
      final pausedEvent = await client.waitForEvent('Debugger.paused', from: from);
      final callFrame = (pausedEvent['params']['callFrames'] as List).first
          as Map;
      expect(callFrame['callFrameId'], 'call-frame-1');
      final evaluated = await client.sendResult(
        'Debugger.evaluateOnCallFrame',
        <String, dynamic>{
          'callFrameId': 'call-frame-1',
          'expression': '1 + 2',
          'returnByValue': true,
        },
      );
      expect((evaluated['result'] as Map)['value'], 3);
      from = client.messages.length;
      await client.sendResult('Debugger.stepOver');
      await client.waitForEvent('Debugger.resumed', from: from);
      await client.waitForEvent('Debugger.paused', from: from);
      from = client.messages.length;
      await client.sendResult('Debugger.resume');
      await client.waitForEvent('Debugger.resumed', from: from);
      final stepNotPaused = await client.send('Debugger.stepInto');
      expect(stepNotPaused['error']['code'], -32000);
      await client.sendResult('Debugger.disable');

      // Page new-document scripts (adapter lacks support => server evaluates
      // after navigation), resources.
      final added = await client.sendResult(
        'Page.addScriptToEvaluateOnNewDocument',
        <String, dynamic>{'source': "window.__injected = 'yes';"},
      );
      final identifier = added['identifier'] as String;
      expect(identifier, startsWith('newdoc-'));
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/next'},
      );
      expect(session.evaluatedScripts, contains("window.__injected = 'yes';"));
      await client.sendResult(
        'Page.removeScriptToEvaluateOnNewDocument',
        <String, dynamic>{'identifier': identifier},
      );
      session.evaluatedScripts.clear();
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/next2'},
      );
      expect(session.evaluatedScripts, isEmpty);
      final tree = await client.sendResult('Page.getResourceTree');
      expect(
        tree['frameTree']['resources'].first['url'],
        'https://example.test/next2',
      );
      final content = await client.sendResult(
        'Page.getResourceContent',
        <String, dynamic>{
          'frameId': 'main',
          'url': 'https://example.test/next2',
        },
      );
      expect(content['content'], contains('inlineScript'));
      expect(content['base64Encoded'], isFalse);
      final missingResource = await client.send(
        'Page.getResourceContent',
        <String, dynamic>{
          'frameId': 'main',
          'url': 'https://example.test/missing',
        },
      );
      expect(missingResource['error']['code'], -32000);

      // Emulation with session state.
      await client.sendResult(
        'Emulation.setUserAgentOverride',
        <String, dynamic>{
          'userAgent': 'RustCdpTest/1.0',
          'acceptLanguage': 'en-US',
          'platform': 'Linux',
        },
      );
      expect(session.userAgentOverride, 'RustCdpTest/1.0');
      expect(session.userAgent, 'RustCdpTest/1.0');
      final version = await client.sendResult('Browser.getVersion');
      expect(version['userAgent'], 'RustCdpTest/1.0');
      await client.sendResult(
        'Emulation.setEmulatedMedia',
        <String, dynamic>{
          'features': <Map<String, dynamic>>[
            <String, dynamic>{'name': 'prefers-color-scheme', 'value': 'dark'},
          ],
        },
      );
      expect(session.mediaFeatures, hasLength(1));
      await client.sendResult(
        'Emulation.setScriptExecutionDisabled',
        <String, dynamic>{'value': true},
      );
      final blocked = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': '1 + 2', 'returnByValue': true},
      );
      expect(
        '${blocked['exceptionDetails']['exception']['description']}',
        contains('Script execution is disabled'),
      );
      await client.sendResult(
        'Emulation.setScriptExecutionDisabled',
        <String, dynamic>{'value': false},
      );
      final allowed = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': '1 + 2', 'returnByValue': true},
      );
      expect((allowed['result'] as Map)['value'], 3);
    });

    test('Runtime.callFunctionOn, object groups and terminateExecution',
        () async {
      final session = MockAdvancedSession();
      final server = CdpServer(
        session: session,
        requestedPort: 0,
        onLog: (_) {},
      );
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));

      final obj = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': '({a:1,b:"x"})',
          'objectGroup': 'group-1',
        },
      );
      final objectId = (obj['result'] as Map)['objectId'] as String;
      expect(objectId, startsWith('cdp-object-'));

      final added = await client.sendResult(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': objectId,
          'functionDeclaration': 'function() { return this.a + 1; }',
          'returnByValue': true,
        },
      );
      expect((added['result'] as Map)['value'], 2);

      final withArg = await client.sendResult(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': objectId,
          'functionDeclaration': '(arg) => this.b + arg',
          'arguments': <Map<String, dynamic>>[
            <String, dynamic>{'value': '!'},
          ],
          'returnByValue': true,
        },
      );
      expect((withArg['result'] as Map)['value'], 'x!');

      final jsonCall = await client.sendResult(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': objectId,
          'functionDeclaration': 'function() { return JSON.stringify(this); }',
          'returnByValue': true,
        },
      );
      expect((jsonCall['result'] as Map)['value'], '{"a":1,"b":"x"}');

      final missingProp = await client.sendResult(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': objectId,
          'functionDeclaration': 'function() { return this.missing; }',
        },
      );
      expect((missingProp['result'] as Map)['type'], 'undefined');

      final unsupported = await client.send(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': objectId,
          'functionDeclaration': 'function() { return Math.max(this.a, 2); }',
        },
      );
      expect(unsupported['error']['code'], -32000);
      expect('${unsupported['error']['message']}', contains('callFunctionOn'));

      final unknownObject = await client.send(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': 'cdp-object-404',
          'functionDeclaration': 'function() { return this; }',
        },
      );
      expect(unknownObject['error']['code'], -32000);

      await client.sendResult(
        'Runtime.releaseObjectGroup',
        <String, dynamic>{'objectGroup': 'group-1'},
      );
      final propsAfterRelease = await client.send(
        'Runtime.getProperties',
        <String, dynamic>{'objectId': objectId},
      );
      expect(propsAfterRelease['error']['code'], -32000);

      final terminated =
          await client.sendResult('Runtime.terminateExecution');
      expect(terminated, isEmpty);
    });

    test('Fetch interception mock: enable, continue, fulfill, fail', () async {
      final session = MockAdvancedSession(interceptSupported: true);
      final server = CdpServer(
        session: session,
        requestedPort: 0,
        onLog: (_) {},
      );
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));

      await client.sendResult(
        'Fetch.enable',
        <String, dynamic>{
          'patterns': <Map<String, dynamic>>[
            <String, dynamic>{
              'urlPattern': 'https://example.test/*',
              'resourceType': 'Document',
              'requestStage': 'Request',
            },
          ],
        },
      );

      // Continue.
      var from = client.messages.length;
      final navFuture = client.send(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/one'},
      );
      final paused = await client.waitForEvent('Fetch.requestPaused', from: from);
      final pausedParams = paused['params'] as Map;
      final requestId = pausedParams['requestId'] as String;
      expect(
        (pausedParams['request'] as Map)['url'],
        'https://example.test/one',
      );
      expect(pausedParams['resourceType'], 'Document');
      await client.sendResult(
        'Fetch.continueRequest',
        <String, dynamic>{'requestId': requestId},
      );
      final navResponse = await navFuture;
      expect(navResponse['error'], isNull);

      // Fulfill with custom body.
      from = client.messages.length;
      final fulfillFuture = client.send(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/two'},
      );
      final paused2 = await client.waitForEvent('Fetch.requestPaused', from: from);
      final requestId2 = (paused2['params'] as Map)['requestId'] as String;
      await client.sendResult(
        'Fetch.fulfillRequest',
        <String, dynamic>{
          'requestId': requestId2,
          'responseCode': 201,
          'responseHeaders': <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'content-type',
              'value': 'text/html; charset=utf-8',
            },
          ],
          'body': b64(
              '<html><head><title>Fulfilled</title></head><body>ok</body></html>'),
        },
      );
      final fulfillResponse = await fulfillFuture;
      expect(fulfillResponse['error'], isNull);
      final fulfilledTitle = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': 'document.title', 'returnByValue': true},
      );
      expect((fulfilledTitle['result'] as Map)['value'], 'Fulfilled');

      // Fail.
      from = client.messages.length;
      final failFuture = client.send(
        'Page.navigate',
        <String, dynamic>{'url': 'https://example.test/three'},
      );
      final paused3 = await client.waitForEvent('Fetch.requestPaused', from: from);
      final requestId3 = (paused3['params'] as Map)['requestId'] as String;
      await client.sendResult(
        'Fetch.failRequest',
        <String, dynamic>{
          'requestId': requestId3,
          'errorReason': 'BlockedByClient',
        },
      );
      final failResponse = await failFuture;
      expect(failResponse['error']['code'], -32000);
      expect(
        '${failResponse['error']['message']}',
        contains('BlockedByClient'),
      );

      final unknown = await client.send(
        'Fetch.continueRequest',
        <String, dynamic>{'requestId': 'fetch-404'},
      );
      expect(unknown['error']['code'], -32000);
      await client.sendResult('Fetch.disable');
    });

    test('unsupported adapters and invalid params return errors', () async {
      final mock = MockAdvancedSession(interceptSupported: false);
      final server = CdpServer(
        session: mock,
        requestedPort: 0,
        onLog: (_) {},
      );
      await server.start();
      addTearDown(() => server.stop(force: true));
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));

      final fetchError = await client.send('Fetch.enable');
      expect(fetchError['error']['code'], -32000);
      expect('${fetchError['error']['message']}', contains('Fetch interception'));

      final missingNode = await client.send('CSS.getComputedStyleForNode', {});
      expect(missingNode['error']['code'], -32602);

      final badCookie = await client.send(
        'Storage.setCookie',
        <String, dynamic>{
          'cookie': <String, dynamic>{'name': 'sid', 'value': '1'},
        },
      );
      expect(badCookie['error']['code'], -32602);

      final badStep = await client.send('Debugger.stepOver');
      expect(badStep['error']['code'], -32000);

      final badScriptDisabled = await client.send(
        'Emulation.setScriptExecutionDisabled',
        <String, dynamic>{'value': 'yes'},
      );
      expect(badScriptDisabled['error']['code'], -32602);

      final noRequestId = await client.send('Fetch.continueRequest');
      expect(noRequestId['error']['code'], -32602);

      // A session without cookie/resource/script hooks errors honestly.
      final bare = CallbackMcpSession(
        onTabsList: () async => <String, dynamic>{
          'tabs': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'title': 'Bare',
              'url': 'https://bare.test/',
              'active': true,
            },
          ],
          'activeIndex': 0,
        },
      );
      final bareServer = CdpServer(
        session: bare,
        requestedPort: 0,
        onLog: (_) {},
      );
      await bareServer.start();
      addTearDown(() => bareServer.stop(force: true));
      final bareClient =
          await connectCdp(bareServer.wsPageEndpoint('TAB-1'));
      final noCookies = await bareClient.send('Storage.getCookies');
      expect(noCookies['error']['code'], -32000);
      expect('${noCookies['error']['message']}', contains('Cookie access'));
      final noResource = await bareClient.send(
        'Page.getResourceContent',
        <String, dynamic>{
          'frameId': 'main',
          'url': 'https://bare.test/',
        },
      );
      expect(noResource['error']['code'], -32000);
      expect(
        '${noResource['error']['message']}',
        contains('not available'),
      );
    });
  });

  // -------------------------------------------------------------------------
  // Real headless engine integration
  // -------------------------------------------------------------------------
  group('HeadlessBrowserSession advanced CDP', () {
    String? engineSkip;
    try {
      final probe = BrowserEngine.open();
      probe.dispose();
    } catch (e) {
      engineSkip = 'Rust engine library unavailable: $e';
    }

    test('CSS, DOM, Storage, Debugger, Page, Emulation, awaitPromise, Fetch',
        () async {
      final fixture = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fixture.close(force: true));
      final requests = <String>[];
      var lastUserAgent = '';
      fixture.listen((request) async {
        requests.add(request.uri.path);
        lastUserAgent = request.headers.value('user-agent') ?? '';
        if (request.uri.path == '/style.css') {
          request.response.headers.contentType = ContentType('text', 'css');
          request.response.write(
              '#box { color: rgb(12, 34, 56); }\n.box { font-weight: 700; }');
          await request.response.close();
          return;
        }
        request.response.headers.contentType = ContentType.html;
        if (request.uri.path == '/page' || request.uri.path == '/next') {
          request.response.write('<html><head><title>Advanced</title>'
              '<link rel="stylesheet" href="/style.css"></head><body>'
              '<div id="box" class="box" '
              'style="color: rgb(10, 20, 30); background-color: rgb(9, 8, 7); '
              'font-weight: 700">Hello</div>'
              '<script>var inlineScript = 1;</script>'
              '</body></html>');
        } else {
          request.response.write('<html><head><title>Other</title></head>'
              '<body><p id="other">Other page</p></body></html>');
        }
        await request.response.close();
      });

      final session = HeadlessBrowserSession(
        viewportWidth: 800,
        viewportHeight: 600,
        navigationTimeout: const Duration(seconds: 10),
      );
      final server = CdpServer(
        session: session,
        requestedPort: 0,
        onLog: (_) {},
      );
      await server.start();
      addTearDown(() async {
        await server.stop(force: true);
        await session.close();
      });
      final client = await connectCdp(server.wsPageEndpoint('TAB-1'));
      final base = 'http://127.0.0.1:${fixture.port}';

      final nav = await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': '$base/page'},
      );
      expect(nav['url'], '$base/page');

      // Real computed styles and stylesheet rules.
      final query = await client.sendResult(
        'DOM.querySelector',
        <String, dynamic>{'nodeId': 1, 'selector': '#box'},
      );
      final boxNodeId = query['nodeId'] as int;
      expect(boxNodeId, greaterThan(0));
      final computed = await client.sendResult(
        'CSS.getComputedStyleForNode',
        <String, dynamic>{'nodeId': boxNodeId},
      );
      final styleMap = <String, String>{
        for (final item in computed['computedStyle'] as List)
          '${item['name']}': '${item['value']}',
      };
      expect(styleMap['color'], contains('10, 20, 30'));
      expect(styleMap['font-weight'], contains('700'));
      expect(styleMap['background-color'], contains('9, 8, 7'));
      expect(styleMap['display'], isNotEmpty);

      final matched = await client.sendResult(
        'CSS.getMatchedStylesForNode',
        <String, dynamic>{'nodeId': boxNodeId},
      );
      final rules = (matched['matchedCSSRules'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      expect(
        rules.any((r) =>
            '${r['rule']['selectorList']['text']}'.contains('#box')),
        isTrue,
      );
      expect(
        (matched['inlineStyle']['cssProperties'] as List)
            .any((p) => p['name'] == 'background-color'),
        isTrue,
      );

      // DOM outerHTML / attribute mutation.
      final outer = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': boxNodeId},
      );
      expect(outer['outerHTML'], contains('<div id="box"'));
      expect(outer['outerHTML'], contains('Hello'));
      await client.sendResult(
        'DOM.setAttributeValue',
        <String, dynamic>{'nodeId': boxNodeId, 'name': 'data-cdp', 'value': '1'},
      );
      final outer2 = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': boxNodeId},
      );
      expect(outer2['outerHTML'], contains('data-cdp="1"'));
      await client.sendResult(
        'DOM.removeAttribute',
        <String, dynamic>{'nodeId': boxNodeId, 'name': 'data-cdp'},
      );
      final outer3 = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': boxNodeId},
      );
      expect(outer3['outerHTML'], isNot(contains('data-cdp')));

      // Real cookie jar via Storage.
      final cookieBase = '$base/';
      await client.sendResult(
        'Storage.setCookie',
        <String, dynamic>{
          'cookie': <String, dynamic>{
            'name': 'sid',
            'value': 'abc123',
            'url': cookieBase,
            'path': '/',
          },
        },
      );
      var cookies = (await client.sendResult('Storage.getCookies'))['cookies']
          as List;
      expect(
        cookies.any((c) => c['name'] == 'sid' && c['value'] == 'abc123'),
        isTrue,
      );
      await client.sendResult(
        'Storage.deleteCookies',
        <String, dynamic>{'name': 'sid'},
      );
      cookies = (await client.sendResult('Storage.getCookies'))['cookies']
          as List;
      expect(cookies.any((c) => c['name'] == 'sid'), isFalse);
      await client.sendResult(
        'Storage.setCookie',
        <String, dynamic>{
          'cookie': <String, dynamic>{
            'name': 'theme',
            'value': 'dark',
            'url': cookieBase,
          },
        },
      );
      await client.sendResult('Storage.clearCookies');
      cookies = (await client.sendResult('Storage.getCookies'))['cookies']
          as List;
      expect(cookies, isEmpty);
      final storageKey = await client.sendResult(
        'Storage.getStorageKeyForFrame',
        <String, dynamic>{'frameId': 'main'},
      );
      expect(storageKey['storageKey'], base);

      // Debugger synthetic scripts / pausing / call-frame evaluation.
      var from = client.messages.length;
      await client.sendResult('Debugger.enable');
      final parsedEvent =
          await client.waitForEvent('Debugger.scriptParsed', from: from);
      final parsed = parsedEvent['params'] as Map;
      final scriptId = '${parsed['scriptId']}';
      final source = await client.sendResult(
        'Debugger.getScriptSource',
        <String, dynamic>{'scriptId': scriptId},
      );
      expect(source['scriptSource'], contains('inlineScript'));
      await client.sendResult(
        'Debugger.setBreakpoint',
        <String, dynamic>{
          'location': <String, dynamic>{
            'scriptId': scriptId,
            'lineNumber': 0,
          },
        },
      );
      from = client.messages.length;
      await client.sendResult('Debugger.pause');
      await client.waitForEvent('Debugger.paused', from: from);
      final frameEval = await client.sendResult(
        'Debugger.evaluateOnCallFrame',
        <String, dynamic>{
          'callFrameId': 'call-frame-1',
          'expression': 'document.title',
          'returnByValue': true,
        },
      );
      expect((frameEval['result'] as Map)['value'], 'Advanced');
      await client.sendResult('Debugger.resume');
      await client.sendResult('Debugger.disable');

      // awaitPromise actually polls the engine timer queue.
      final promiseResult = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'new Promise(function(resolve){'
              'setTimeout(function(){ resolve(42); }, 30); })',
          'awaitPromise': true,
          'returnByValue': true,
        },
      );
      expect((promiseResult['result'] as Map)['value'], 42);
      final immediatePromise = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': "Promise.resolve('ok')",
          'awaitPromise': true,
          'returnByValue': true,
        },
      );
      expect((immediatePromise['result'] as Map)['value'], 'ok');
      final rejectedPromise = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': "Promise.reject(new Error('bad promise'))",
          'awaitPromise': true,
          'returnByValue': true,
        },
      );
      expect(
        '${rejectedPromise['exceptionDetails']['exception']['description']}',
        contains('bad promise'),
      );

      // Runtime.callFunctionOn on real engine stored objects.
      final obj = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'JSON.stringify({a:2,b:"y"})',
          'objectGroup': 'real-group',
        },
      );
      final objectId = (obj['result'] as Map)['objectId'] as String;
      final call = await client.sendResult(
        'Runtime.callFunctionOn',
        <String, dynamic>{
          'objectId': objectId,
          'functionDeclaration': 'function() { return this.a * 3; }',
          'returnByValue': true,
        },
      );
      expect((call['result'] as Map)['value'], 6);
      await client.sendResult(
        'Runtime.releaseObjectGroup',
        <String, dynamic>{'objectGroup': 'real-group'},
      );

      // Page resources.
      final tree = await client.sendResult('Page.getResourceTree');
      expect(
        (tree['frameTree']['resources'] as List)
            .any((r) => r['url'] == '$base/page' && r['type'] == 'Document'),
        isTrue,
      );
      final content = await client.sendResult(
        'Page.getResourceContent',
        <String, dynamic>{'frameId': 'main', 'url': '$base/page'},
      );
      expect(content['content'], contains('id="box"'));
      expect(content['base64Encoded'], isFalse);
      final missing = await client.send(
        'Page.getResourceContent',
        <String, dynamic>{
          'frameId': 'main',
          'url': '$base/missing',
        },
      );
      expect(missing['error']['code'], -32000);

      // Page.addScriptToEvaluateOnNewDocument runs after navigation.
      final addedScript = await client.sendResult(
        'Page.addScriptToEvaluateOnNewDocument',
        <String, dynamic>{
          'source': "window.__injected = 'yes';"
              "document.documentElement.setAttribute('data-injected','1');",
        },
      );
      final scriptIdent = addedScript['identifier'] as String;
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': '$base/next'},
      );
      final injected = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'window.__injected',
          'returnByValue': true,
        },
      );
      expect((injected['result'] as Map)['value'], 'yes');
      final htmlOuter = await client.sendResult(
        'DOM.getOuterHTML',
        <String, dynamic>{'nodeId': 2},
      );
      expect(htmlOuter['outerHTML'], contains('data-injected="1"'));
      await client.sendResult(
        'Page.removeScriptToEvaluateOnNewDocument',
        <String, dynamic>{'identifier': scriptIdent},
      );
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': '$base/next'},
      );
      final cleared = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'window.__injected === undefined',
          'returnByValue': true,
        },
      );
      expect((cleared['result'] as Map)['value'], isTrue);

      // Emulation.setUserAgentOverride reaches outgoing requests.
      await client.sendResult(
        'Emulation.setUserAgentOverride',
        <String, dynamic>{'userAgent': 'RustCdpHeadlessTest/9.9'},
      );
      await client.sendResult(
        'Page.navigate',
        <String, dynamic>{'url': '$base/page'},
      );
      expect(lastUserAgent, 'RustCdpHeadlessTest/9.9');
      final navigatorUa = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'navigator.userAgent',
          'returnByValue': true,
        },
      );
      expect(
        (navigatorUa['result'] as Map)['value'],
        'RustCdpHeadlessTest/9.9',
      );
      await client.sendResult(
        'Emulation.setEmulatedMedia',
        <String, dynamic>{
          'features': <Map<String, dynamic>>[
            <String, dynamic>{'name': 'prefers-color-scheme', 'value': 'dark'},
          ],
        },
      );
      expect(session.emulatedMediaFeatures, hasLength(1));
      await client.sendResult(
        'Emulation.setScriptExecutionDisabled',
        <String, dynamic>{'value': true},
      );
      final disabledEval = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{'expression': '1 + 2', 'returnByValue': true},
      );
      expect(
        '${disabledEval['exceptionDetails']['exception']['description']}',
        contains('Script execution is disabled'),
      );
      await client.sendResult(
        'Emulation.setScriptExecutionDisabled',
        <String, dynamic>{'value': false},
      );

      // Fetch interception with real engine navigation.
      await client.sendResult(
        'Fetch.enable',
        <String, dynamic>{
          'patterns': <Map<String, dynamic>>[
            <String, dynamic>{
              'urlPattern': '*',
              'resourceType': 'Document',
              'requestStage': 'Request',
            },
          ],
        },
      );

      // Continue request.
      from = client.messages.length;
      final navFuture = client.send(
        'Page.navigate',
        <String, dynamic>{'url': '$base/page'},
      );
      final paused = await client.waitForEvent('Fetch.requestPaused', from: from);
      final pausedParams = paused['params'] as Map;
      final requestId = pausedParams['requestId'] as String;
      expect((pausedParams['request'] as Map)['url'], '$base/page');
      expect(pausedParams['resourceType'], 'Document');
      await client.sendResult(
        'Fetch.continueRequest',
        <String, dynamic>{'requestId': requestId},
      );
      final continued = await navFuture;
      expect(continued['error'], isNull);
      expect((continued['result'] as Map)['url'], '$base/page');

      // Fulfill request with synthetic document.
      from = client.messages.length;
      final fulfillFuture = client.send(
        'Page.navigate',
        <String, dynamic>{'url': '$base/should-not-be-fetched'},
      );
      final paused2 = await client.waitForEvent('Fetch.requestPaused', from: from);
      final requestId2 = (paused2['params'] as Map)['requestId'] as String;
      final requestedBeforeFulfill = requests.length;
      await client.sendResult(
        'Fetch.fulfillRequest',
        <String, dynamic>{
          'requestId': requestId2,
          'responseCode': 200,
          'responseHeaders': <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'content-type',
              'value': 'text/html; charset=utf-8',
            },
          ],
          'body': b64('<html><head><title>Injected Title</title></head>'
              '<body><h1 id="ok">Injected body</h1></body></html>'),
        },
      );
      final fulfilled = await fulfillFuture;
      expect(fulfilled['error'], isNull);
      expect(requests.length, requestedBeforeFulfill);
      final fulfilledTitle = await client.sendResult(
        'Runtime.evaluate',
        <String, dynamic>{
          'expression': 'document.title',
          'returnByValue': true,
        },
      );
      expect((fulfilledTitle['result'] as Map)['value'], 'Injected Title');
      final injectedNode = await client.sendResult(
        'DOM.querySelector',
        <String, dynamic>{'nodeId': 1, 'selector': '#ok'},
      );
      expect(injectedNode['nodeId'], greaterThan(0));

      // Fail request.
      from = client.messages.length;
      final failFuture = client.send(
        'Page.navigate',
        <String, dynamic>{'url': '$base/blocked'},
      );
      final paused3 = await client.waitForEvent('Fetch.requestPaused', from: from);
      final requestId3 = (paused3['params'] as Map)['requestId'] as String;
      await client.sendResult(
        'Fetch.failRequest',
        <String, dynamic>{
          'requestId': requestId3,
          'errorReason': 'BlockedByClient',
        },
      );
      final failed = await failFuture;
      expect(failed['error']['code'], -32000);
      expect('${failed['error']['message']}', contains('BlockedByClient'));
      await client.sendResult('Fetch.disable');
    }, skip: engineSkip);
  });
}

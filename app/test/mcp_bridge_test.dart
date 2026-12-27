import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/devtools/headless_session.dart';
import 'package:rust_browser/devtools/mcp_protocol.dart';
import 'package:rust_browser/devtools/mcp_server.dart';
import 'package:rust_browser/devtools/mcp_tools.dart';
import 'package:rust_browser/devtools/png_encoder.dart';
import 'package:rust_browser/engine/engine.dart';

// ---------------------------------------------------------------------------
// Fake session
// ---------------------------------------------------------------------------

class FakeMcpSession extends McpBrowserSession {
  String url = 'https://example.test/start';
  String title = 'Example Start';
  final List<String> calls = <String>[];
  final List<String> navigated = <String>[];
  List<String> logs = <String>['hello', 'world'];
  List<Map<String, dynamic>> net = <Map<String, dynamic>>[
    <String, dynamic>{
      'url': 'https://example.test/start',
      'method': 'GET',
      'status': 200,
      'type': 'document',
    },
    <String, dynamic>{
      'url': 'https://example.test/app.js',
      'method': 'GET',
      'status': 200,
      'type': 'script',
    },
  ];
  int activeTab = 0;
  Map<String, dynamic> evalResponse = <String, dynamic>{
    'result': '42',
    'logs': <String>['log1'],
    'error': null,
  };
  Map<String, dynamic>? screenshotResponse;
  bool throwOnEvaluate = false;
  bool hangEvaluate = false;
  int _snapshotCalls = 0;

  @override
  String get adapterName => 'fake';

  @override
  Future<Map<String, dynamic>> navigate(String url) async {
    calls.add('navigate:$url');
    navigated.add(url);
    this.url = url;
    title = 'Loaded $url';
    return <String, dynamic>{
      'ok': true,
      'url': url,
      'title': title,
      'statusCode': 200,
    };
  }

  @override
  Future<Map<String, dynamic>> back() async {
    calls.add('back');
    return <String, dynamic>{'ok': true, 'action': 'back', 'url': url, 'title': title};
  }

  @override
  Future<Map<String, dynamic>> forward() async {
    calls.add('forward');
    return <String, dynamic>{
      'ok': true,
      'action': 'forward',
      'url': url,
      'title': title
    };
  }

  @override
  Future<Map<String, dynamic>> reload() async {
    calls.add('reload');
    return <String, dynamic>{
      'ok': true,
      'action': 'reload',
      'url': url,
      'title': title
    };
  }

  @override
  Future<Map<String, dynamic>> evaluate(String script) async {
    calls.add('evaluate:$script');
    if (throwOnEvaluate) throw const McpToolException('eval exploded');
    if (hangEvaluate) return Completer<Map<String, dynamic>>().future;
    return evalResponse;
  }

  @override
  Future<Map<String, dynamic>> snapshot({
    required int maxChars,
    required int maxBoxes,
  }) async {
    _snapshotCalls++;
    calls.add('snapshot:$maxChars:$maxBoxes');
    return buildBrowserSnapshot(
      title: title,
      url: url,
      html: '<html><head><title>$title</title></head><body>'
          '<h1>$title</h1><a href="/next">Next</a>'
          '<form action="/submit" method="post"><input name="q" placeholder="Search"></form>'
          '</body></html>',
      maxChars: maxChars,
      maxBoxes: maxBoxes,
    );
  }

  int get snapshotCalls => _snapshotCalls;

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
    calls.add('type:$selector:$submit');
    return <String, dynamic>{
      'ok': true,
      if (selector != null) 'selector': selector,
      'length': text.length,
      if (submit) 'submitted': true,
    };
  }

  @override
  Future<Map<String, dynamic>> setValue({
    required String selector,
    required String value,
  }) async {
    calls.add('set_value:$selector');
    return <String, dynamic>{
      'ok': true,
      'selector': selector,
      'length': value.length,
    };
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
    final slice = logs.length > limit
        ? logs.sublist(logs.length - limit)
        : List<String>.from(logs);
    return <String, dynamic>{'logs': slice, 'count': logs.length};
  }

  @override
  Future<Map<String, dynamic>> networkLog({required int limit}) async {
    calls.add('network:$limit');
    final slice = net.length > limit ? net.sublist(0, limit) : net;
    return <String, dynamic>{
      'entries': slice.map((e) => Map<String, dynamic>.from(e)).toList(),
      'count': net.length,
    };
  }

  @override
  Future<Map<String, dynamic>> tabsList() async {
    calls.add('tabs_list');
    return <String, dynamic>{
      'tabs': <Map<String, dynamic>>[
        <String, dynamic>{
          'index': 0,
          'title': title,
          'url': url,
          'active': activeTab == 0,
        },
        <String, dynamic>{
          'index': 1,
          'title': 'Second',
          'url': 'https://example.test/second',
          'active': activeTab == 1,
        },
      ],
      'activeIndex': activeTab,
    };
  }

  @override
  Future<Map<String, dynamic>> selectTab(int index) async {
    calls.add('select_tab:$index');
    if (index < 0 || index >= 2) {
      throw McpToolException('Tab index $index out of range');
    }
    activeTab = index;
    return <String, dynamic>{
      'ok': true,
      'selected': index,
      'activeIndex': activeTab,
      'url': url,
      'title': title,
    };
  }

  @override
  Future<Map<String, dynamic>> waitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  }) async {
    calls.add(
        'wait:$selector:$text:$expression:$timeoutMs');
    return <String, dynamic>{
      'matched': true,
      'elapsedMs': 3,
      'selector': selector,
      'timeoutMs': timeoutMs,
    };
  }

  @override
  Future<Map<String, dynamic>> getScene({required int maxBoxes}) async {
    calls.add('get_scene:$maxBoxes');
    return <String, dynamic>{
      'width': 800.0,
      'height': 600.0,
      'background': '#000000',
      'boxCount': 1,
      'boxes': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 1,
          'kind': 'text',
          'x': 0.0,
          'y': 0.0,
          'w': 100.0,
          'h': 20.0,
          'text': 'Hello',
        },
      ],
      'truncated': false,
    };
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

Future<Map<String, dynamic>> rpcCall(
  BrowserMcpServer server,
  String method, [
  Map<String, dynamic>? params,
  Object? id = 1,
]) async {
  final raw = await server.handleRawMessage(jsonEncode(<String, dynamic>{
    'jsonrpc': '2.0',
    'id': id,
    'method': method,
    if (params != null) 'params': params,
  }));
  expect(raw, isNotNull);
  return jsonDecode(raw!) as Map<String, dynamic>;
}

Future<Map<String, dynamic>> toolCall(
  BrowserMcpServer server,
  String name,
  Map<String, dynamic> args, {
  Object? id = 1,
}) =>
    rpcCall(
      server,
      'tools/call',
      <String, dynamic>{'name': name, 'arguments': args},
      id,
    );

Map<String, dynamic> resultOf(Map<String, dynamic> resp) {
  final result = resp['result'];
  expect(result, isA<Map>(), reason: 'expected result, got $resp');
  return Map<String, dynamic>.from(result as Map);
}

String textOf(Map<String, dynamic> resp) {
  final result = resultOf(resp);
  final content = result['content'] as List;
  final first = content.first as Map;
  return '${first['text'] ?? ''}';
}

Map<String, dynamic>? structuredOf(Map<String, dynamic> resp) {
  final result = resp['result'];
  if (result is! Map) return null;
  final structured = result['structuredContent'];
  if (structured is! Map) return null;
  return Map<String, dynamic>.from(structured);
}

Map<String, dynamic> errorOf(Map<String, dynamic> resp) {
  final err = resp['error'];
  expect(err, isA<Map>(), reason: 'expected JSON-RPC error, got $resp');
  return Map<String, dynamic>.from(err as Map);
}

class HttpResult {
  final int status;
  final String body;
  final Map<String, dynamic>? json;
  final String? wwwAuthenticate;
  final String? allow;

  const HttpResult({
    required this.status,
    required this.body,
    this.json,
    this.wwwAuthenticate,
    this.allow,
  });
}

Future<HttpResult> httpRequest(
  String url, {
  String method = 'POST',
  Map<String, dynamic>? body,
  String? rawBody,
  String? token,
  String? contentType = 'application/json',
  Map<String, String>? extraHeaders,
}) async {
  final client = HttpClient();
  try {
    final uri = Uri.parse(url);
    final req = await client.openUrl(method, uri);
    if (token != null) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    if (contentType != null) {
      req.headers.set(HttpHeaders.contentTypeHeader, contentType);
    }
    extraHeaders?.forEach(req.headers.set);
    final payload = rawBody ?? (body == null ? '' : jsonEncode(body));
    if (payload.isNotEmpty) req.write(payload);
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    Map<String, dynamic>? json;
    if (text.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return HttpResult(
      status: resp.statusCode,
      body: text,
      json: json,
      wwwAuthenticate: resp.headers.value(HttpHeaders.wwwAuthenticateHeader),
      allow: resp.headers.value(HttpHeaders.allowHeader),
    );
  } finally {
    client.close(force: true);
  }
}

const McpPermissionPolicy allowAllPolicy = McpPermissionPolicy.allowAll();

String repeatStr(String s, int n) => List<String>.filled(n, s).join();

BrowserMcpServer makeServer(
  FakeMcpSession session, {
  McpPermissionPolicy policy = allowAllPolicy,
  McpLimits limits = const McpLimits(),
  McpAuditLog? audit,
}) =>
    BrowserMcpServer(
      session: session,
      policy: policy,
      limits: limits,
      audit: audit,
    );

void main() {
  // -------------------------------------------------------------------------
  // Protocol framing + JSON-RPC
  // -------------------------------------------------------------------------
  group('MCP protocol framing', () {
    test('line framer handles split chunks, CRLF, blank lines and finish', () {
      final framer = McpLineFramer(maxLineBytes: 1024);
      expect(framer.addBytes(utf8.encode('{"a":1}\r\n\n{"b":')), <String>['{"a":1}']);
      expect(framer.addBytes(utf8.encode('2}\n')), <String>['{"b":2}']);
      expect(framer.addBytes(utf8.encode('{"c":3}')), isEmpty);
      expect(framer.bufferedBytes, greaterThan(0));
      expect(framer.finish(), <String>['{"c":3}']);
      expect(framer.finish(), isEmpty);
      expect(McpLineFramer.encodeLine(<String, dynamic>{'x': 1}), '{"x":1}\n');
    });

    test('line framer splits multi-byte UTF-8 at arbitrary boundaries', () {
      final framer = McpLineFramer(maxLineBytes: 1024);
      final bytes = utf8.encode('{"t":"héllo ✓"}\n');
      final collected = <String>[];
      for (final byte in bytes) {
        collected.addAll(framer.addBytes(<int>[byte]));
      }
      expect(collected, <String>['{"t":"héllo ✓"}']);
    });

    test('line framer drops oversize lines and reports once', () {
      var oversize = 0;
      final framer = McpLineFramer(
        maxLineBytes: 8,
        onOversize: () => oversize++,
      );
      final lines = framer.addBytes(utf8.encode('123456789012345\nok\n'));
      expect(lines, <String>['ok']);
      expect(oversize, 1);
      expect(framer.oversizeLines, 1);
    });

    test('JSON-RPC parse/invalid/method/params errors and notifications',
        () async {
      final session = FakeMcpSession();
      final server = makeServer(session);

      final parse = jsonDecode((await server.handleRawMessage('not-json'))!)
          as Map<String, dynamic>;
      expect(errorOf(parse)['code'], JsonRpcErrorCode.parseError);
      expect(parse['id'], isNull);

      final badVersion = jsonDecode((await server.handleRawMessage(
              jsonEncode(<String, dynamic>{
            'jsonrpc': '1.0',
            'id': 1,
            'method': 'ping',
          })))!)
          as Map<String, dynamic>;
      expect(errorOf(badVersion)['code'], JsonRpcErrorCode.invalidRequest);

      final badMethod = jsonDecode((await server.handleRawMessage(
              jsonEncode(<String, dynamic>{
            'jsonrpc': '2.0',
            'id': 'm1',
            'method': '',
          })))!)
          as Map<String, dynamic>;
      expect(errorOf(badMethod)['code'], JsonRpcErrorCode.invalidRequest);
      expect(badMethod['id'], 'm1');

      final unknown = await rpcCall(server, 'does/not/exist');
      expect(errorOf(unknown)['code'], JsonRpcErrorCode.methodNotFound);

      final badParams = jsonDecode((await server.handleRawMessage(
              jsonEncode(<String, dynamic>{
            'jsonrpc': '2.0',
            'id': 7,
            'method': 'ping',
            'params': <int>[1, 2],
          })))!)
          as Map<String, dynamic>;
      expect(errorOf(badParams)['code'], JsonRpcErrorCode.invalidParams);
      expect(badParams['id'], 7);

      // Notifications never produce a response.
      expect(
        await server.handleRawMessage(
            jsonEncode(<String, dynamic>{
              'jsonrpc': '2.0',
              'method': 'notifications/initialized',
            }),
            source: 'test'),
        isNull,
      );
      expect(server.initialized, isTrue);
      expect(
        await server.handleRawMessage(
            jsonEncode(<String, dynamic>{
              'jsonrpc': '2.0',
              'method': 'notifications/unknown',
            })),
        isNull,
      );

      // Batch containing one request and one notification.
      final batch = jsonDecode((await server.handleRawMessage(jsonEncode(<dynamic>[
            <String, dynamic>{'jsonrpc': '2.0', 'id': 9, 'method': 'ping'},
            <String, dynamic>{'jsonrpc': '2.0', 'method': 'notifications/initialized'},
          ])))!)
          as List;
      expect(batch, hasLength(1));
      expect((batch.first as Map)['id'], 9);
      expect((batch.first as Map)['result'], isEmpty);

      final emptyBatch = jsonDecode(
          (await server.handleRawMessage('[]'))!) as Map<String, dynamic>;
      expect(errorOf(emptyBatch)['code'], JsonRpcErrorCode.invalidRequest);
    });

    test('initialize negotiates protocol version and advertises capabilities',
        () async {
      final session = FakeMcpSession();
      final server = makeServer(session);

      final supported = await rpcCall(server, 'initialize', <String, dynamic>{
        'protocolVersion': '2025-03-26',
        'capabilities': <String, dynamic>{},
        'clientInfo': <String, dynamic>{'name': 'test-agent', 'version': '1'},
      });
      final result = resultOf(supported);
      expect(result['protocolVersion'], '2025-03-26');
      expect(server.negotiatedProtocolVersion, '2025-03-26');
      expect(result['serverInfo'], isA<Map>());
      expect((result['serverInfo'] as Map)['name'], 'rust-browser-mcp');
      expect((result['serverInfo'] as Map)['version'], isA<String>());
      final caps = result['capabilities'] as Map;
      expect(caps['tools'], isA<Map>());
      expect((caps['tools'] as Map)['listChanged'], isFalse);
      expect(result['instructions'], isA<String>());
      expect('${result['instructions']}'.toLowerCase(), contains('read-only'));

      final unsupported =
          await rpcCall(server, 'initialize', <String, dynamic>{
        'protocolVersion': '1999-01-01',
      });
      expect(resultOf(unsupported)['protocolVersion'], mcpLatestProtocolVersion);

      final ping = await rpcCall(server, 'ping');
      expect(resultOf(ping), isEmpty);

      final badVersion = await rpcCall(server, 'initialize', <String, dynamic>{
        'protocolVersion': 123,
      });
      expect(errorOf(badVersion)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('in-memory byte streams serve ordered responses and audit source',
        () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final input = StreamController<List<int>>();
      final output = StreamController<List<int>>(sync: true);
      final bytes = <int>[];
      output.stream.listen(bytes.addAll);

      final serveFuture = server.serveStream(
        input.stream,
        output.sink,
        source: 'in-memory',
        closeOutput: true,
      );

      // Split a request mid-line to exercise framing.
      final init = utf8.encode(jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': <String, dynamic>{'protocolVersion': '2025-06-18'},
      }));
      input.add(init.sublist(0, 10));
      input.add(init.sublist(10));
      input.add(utf8.encode('\n${jsonEncode(<String, dynamic>{
            'jsonrpc': '2.0',
            'method': 'notifications/initialized',
          })}\n'));
      input.add(utf8.encode(jsonEncode(<String, dynamic>{
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'tools/call',
            'params': <String, dynamic>{
              'name': 'browser_snapshot',
              'arguments': <String, dynamic>{'maxChars': 512},
            },
          })));
      // Final frame without trailing newline.
      input.add(utf8.encode('\n${jsonEncode(<String, dynamic>{
            'jsonrpc': '2.0',
            'id': 3,
            'method': 'tools/list',
          })}'));
      await input.close();
      await serveFuture;
      await Future<void>.delayed(Duration.zero);

      final lines = utf8
          .decode(bytes)
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      expect(lines, hasLength(3));
      final responses =
          lines.map((l) => jsonDecode(l) as Map<String, dynamic>).toList();
      expect(responses.map((r) => r['id']).toList(), <dynamic>[1, 2, 3]);
      expect((responses[0]['result'] as Map)['protocolVersion'], '2025-06-18');
      expect((responses[2]['result'] as Map)['tools'], isA<List>());
      expect(server.tools.audit.snapshot().last.source, 'in-memory');
    });

    test('serveStream reports oversize requests', () async {
      final session = FakeMcpSession();
      final server = makeServer(
        session,
        limits: const McpLimits(maxRequestBytes: 64),
      );
      final input = Stream<List<int>>.fromIterable(<List<int>>[
        utf8.encode('${repeatStr('x', 100)}\n'),
      ]);
      final output = StreamController<List<int>>(sync: true);
      final bytes = <int>[];
      output.stream.listen(bytes.addAll);
      await server.serveStream(input, output.sink,
          source: 'stdio', closeOutput: true);
      await Future<void>.delayed(Duration.zero);
      final decoded = jsonDecode(utf8.decode(bytes).trim())
          as Map<String, dynamic>;
      expect(errorOf(decoded)['code'], JsonRpcErrorCode.invalidRequest);
      expect('${errorOf(decoded)['message']}', contains('too large'));
    });
  });

  // -------------------------------------------------------------------------
  // tools/list + schemas
  // -------------------------------------------------------------------------
  group('tools/list and schemas', () {
    test('lists every browser tool with schema and annotation flags', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final resp = await rpcCall(server, 'tools/list');
      final tools = (resultOf(resp)['tools'] as List)
          .map((t) => Map<String, dynamic>.from(t as Map))
          .toList();
      final byName = <String, Map<String, dynamic>>{
        for (final t in tools) '${t['name']}': t,
      };
      const expected = <String>[
        'browser_navigate',
        'browser_back',
        'browser_forward',
        'browser_reload',
        'browser_eval_js',
        'browser_snapshot',
        'browser_get_scene',
        'browser_click',
        'browser_type',
        'browser_set_value',
        'browser_scroll',
        'browser_screenshot',
        'browser_console_logs',
        'browser_network_log',
        'browser_tabs_list',
        'browser_tabs_select',
        'browser_wait_for',
        'browser_audit_log',
      ];
      expect(byName.keys.toSet(), expected.toSet());
      for (final entry in byName.entries) {
        expect(entry.key, startsWith('browser_'));
        final tool = entry.value;
        expect(tool['title'], isA<String>());
        expect(tool['description'], isA<String>());
        final schema = tool['inputSchema'] as Map;
        expect(schema['type'], 'object');
        expect(schema['properties'], isA<Map>());
        expect(schema['additionalProperties'], isFalse);
        final annotations = tool['annotations'] as Map;
        for (final key in <String>[
          'readOnlyHint',
          'destructiveHint',
          'idempotentHint',
          'openWorldHint',
        ]) {
          expect(annotations[key], isA<bool>(),
              reason: '${entry.key} missing $key');
        }
        final lower = entry.key.toLowerCase();
        expect(lower.contains('shell'), isFalse);
        expect(lower.contains('file'), isFalse);
        expect(lower.contains('exec'), isFalse);
      }

      final nav = byName['browser_navigate']!;
      final navSchema = nav['inputSchema'] as Map;
      expect(navSchema['required'], <String>['url']);
      expect(((navSchema['properties'] as Map)['url'] as Map)['type'], 'string');
      expect((navSchema['properties'] as Map)['url']['pattern'], '^https?://');
      expect((nav['annotations'] as Map)['readOnlyHint'], isFalse);
      expect((nav['annotations'] as Map)['openWorldHint'], isTrue);

      final eval = byName['browser_eval_js']!;
      final evalSchema = eval['inputSchema'] as Map;
      expect(evalSchema['required'], <String>['script']);
      expect((evalSchema['properties'] as Map)['script']['maxLength'],
          const McpLimits().maxScriptChars);
      expect((eval['annotations'] as Map)['destructiveHint'], isTrue);

      final click = byName['browser_click']!;
      final clickSchema = click['inputSchema'] as Map;
      expect(clickSchema['anyOf'], hasLength(2));
      expect((click['annotations'] as Map)['readOnlyHint'], isFalse);

      for (final readTool in <String>[
        'browser_snapshot',
        'browser_get_scene',
        'browser_console_logs',
        'browser_network_log',
        'browser_tabs_list',
        'browser_wait_for',
        'browser_audit_log',
        'browser_screenshot',
      ]) {
        expect((byName[readTool]!['annotations'] as Map)['readOnlyHint'], isTrue,
            reason: '$readTool should be readOnlyHint');
      }

      expect(session.calls, isEmpty);
    });

    test('schema validator enforces types, required, enum and extra props', () {
      final schema = <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'name': <String, dynamic>{
            'type': 'string',
            'minLength': 2,
            'maxLength': 5,
            'pattern': r'^[a-z]+$',
          },
          'count': <String, dynamic>{
            'type': 'integer',
            'minimum': 1,
            'maximum': 3,
          },
          'mode': <String, dynamic>{
            'type': 'string',
            'enum': <String>['a', 'b'],
          },
        },
        'required': <String>['name'],
        'additionalProperties': false,
      };
      expect(McpSchemaValidator.validate(schema, <String, dynamic>{'name': 'abc'}),
          isEmpty);
      expect(
          McpSchemaValidator.validate(schema, <String, dynamic>{}),
          contains('arguments.name is required'));
      expect(
          McpSchemaValidator.validate(
              schema, <String, dynamic>{'name': 'A'}),
          isNotEmpty);
      expect(
          McpSchemaValidator.validate(
              schema, <String, dynamic>{'name': 'abcdef'}),
          isNotEmpty);
      expect(
          McpSchemaValidator.validate(
              schema, <String, dynamic>{'name': 'abc', 'extra': 1}),
          contains('arguments.extra is not allowed'));
      expect(
          McpSchemaValidator.validate(
              schema, <String, dynamic>{'name': 'abc', 'count': 1.5}),
          isNotEmpty);
      expect(
          McpSchemaValidator.validate(
              schema, <String, dynamic>{'name': 'abc', 'count': 4}),
          isNotEmpty);
      expect(
          McpSchemaValidator.validate(
              schema, <String, dynamic>{'name': 'abc', 'mode': 'c'}),
          isNotEmpty);
    });
  });

  // -------------------------------------------------------------------------
  // tools/call behavior
  // -------------------------------------------------------------------------
  group('tools/call', () {
    test('navigate validates URL and returns structured result + audit', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final resp = await toolCall(server, 'browser_navigate', <String, dynamic>{
        'url': 'https://example.test/page',
      });
      expect(resp.containsKey('error'), isFalse);
      final structured = structuredOf(resp)!;
      expect(structured['url'], 'https://example.test/page');
      expect(structured['title'], 'Loaded https://example.test/page');
      expect(textOf(resp), contains('https://example.test/page'));
      expect(session.navigated, <String>['https://example.test/page']);

      final audit = server.tools.audit.snapshot();
      expect(audit, hasLength(1));
      expect(audit.last.tool, 'browser_navigate');
      expect(audit.last.ok, isTrue);
      expect(audit.last.source, 'stdio');
      expect(audit.last.arguments['url'], 'https://example.test/page');
      expect(audit.last.summary(), contains('browser_navigate ok'));

      final missing =
          await toolCall(server, 'browser_navigate', <String, dynamic>{});
      expect(errorOf(missing)['code'], JsonRpcErrorCode.invalidParams);
      final badScheme = await toolCall(
          server, 'browser_navigate', <String, dynamic>{'url': 'file:///etc/passwd'});
      expect(errorOf(badScheme)['code'], JsonRpcErrorCode.invalidParams);
      final extra = await toolCall(server, 'browser_navigate',
          <String, dynamic>{'url': 'https://example.test', 'extra': true});
      expect(errorOf(extra)['code'], JsonRpcErrorCode.invalidParams);
      final noHost = await toolCall(
          server, 'browser_navigate', <String, dynamic>{'url': 'https://'});
      final noHostResult = resultOf(noHost);
      expect(noHostResult['isError'], isTrue);
      expect(textOf(noHost), contains('absolute http'));
      expect(session.navigated, hasLength(1));
    });

    test('back/forward/reload dispatch to session', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      expect(structuredOf(await toolCall(server, 'browser_back', {}))!['action'],
          'back');
      expect(
          structuredOf(await toolCall(server, 'browser_forward', {}))!['action'],
          'forward');
      expect(
          structuredOf(await toolCall(server, 'browser_reload', {}))!['action'],
          'reload');
      expect(session.calls, containsAll(<String>['back', 'forward', 'reload']));
    });

    test('eval_js returns result/logs/error and enforces size bounds', () async {
      final session = FakeMcpSession();
      session.evalResponse = <String, dynamic>{
        'result': '42',
        'logs': <String>['log1', 'log2'],
        'error': null,
      };
      final server = makeServer(session);
      final resp = await toolCall(server, 'browser_eval_js', <String, dynamic>{
        'script': '1 + 41',
      });
      expect(resp.containsKey('error'), isFalse);
      final structured = structuredOf(resp)!;
      expect(structured['result'], '42');
      expect(structured['logs'], <String>['log1', 'log2']);
      expect(structured['error'], isNull);
      expect(session.calls, contains('evaluate:1 + 41'));

      // JS errors are returned in the result payload, not as tool errors.
      session.evalResponse = <String, dynamic>{
        'result': 'Error: boom',
        'logs': <String>[],
        'error': 'boom',
      };
      final jsError = await toolCall(server, 'browser_eval_js', <String, dynamic>{
        'script': 'throw new Error("boom")',
      });
      expect(resultOf(jsError)['isError'], isFalse);
      expect(structuredOf(jsError)!['error'], 'boom');

      // Log count is bounded by maxLogEntries.
      final logLimited = makeServer(
        session,
        limits: const McpLimits(maxLogEntries: 2),
      );
      session.evalResponse = <String, dynamic>{
        'result': 'ok',
        'logs': <String>['a', 'b', 'c', 'd'],
        'error': null,
      };
      final boundedLogs =
          await toolCall(logLimited, 'browser_eval_js', <String, dynamic>{
        'script': 'console.log("x")',
      });
      final logData = structuredOf(boundedLogs)!;
      expect(logData['logs'], <String>['c', 'd']);
      expect(logData['truncated'], isTrue);

      // Result size is bounded by maxResultChars.
      final sizeLimited = makeServer(
        session,
        limits: const McpLimits(maxResultChars: 200),
      );
      session.evalResponse = <String, dynamic>{
        'result': repeatStr('R', 2000),
        'logs': <String>[repeatStr('L', 500)],
        'error': null,
      };
      final boundedResult =
          await toolCall(sizeLimited, 'browser_eval_js', <String, dynamic>{
        'script': 'huge()',
      });
      final resultData = resultOf(boundedResult);
      expect(resultData['isError'], isFalse);
      expect(textOf(boundedResult).length, lessThanOrEqualTo(200));
      final structuredSize = structuredOf(boundedResult);
      if (structuredSize != null && structuredSize['truncated'] == true) {
        expect(jsonEncode(structuredSize).length, lessThanOrEqualTo(200));
      }

      // Session exceptions become tool errors.
      session.throwOnEvaluate = true;
      final thrown = await toolCall(server, 'browser_eval_js', <String, dynamic>{
        'script': 'boom()',
      });
      expect(resultOf(thrown)['isError'], isTrue);
      expect(textOf(thrown), contains('eval exploded'));

      // Schema validation: missing script / empty script / unknown arg.
      final missing =
          await toolCall(server, 'browser_eval_js', <String, dynamic>{});
      expect(errorOf(missing)['code'], JsonRpcErrorCode.invalidParams);
      final empty =
          await toolCall(server, 'browser_eval_js', <String, dynamic>{'script': ''});
      expect(errorOf(empty)['code'], JsonRpcErrorCode.invalidParams);
      final tooLong = await toolCall(server, 'browser_eval_js',
          <String, dynamic>{'script': 'x' * (const McpLimits().maxScriptChars + 1)});
      expect(errorOf(tooLong)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('snapshot summarizes page and caps output chars', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final resp = await toolCall(server, 'browser_snapshot', <String, dynamic>{
        'maxChars': 512,
        'maxBoxes': 5,
      });
      final structured = structuredOf(resp)!;
      expect(structured['title'], 'Example Start');
      expect(structured['url'], 'https://example.test/start');
      expect(structured['text'], contains('Example Start'));
      expect(structured['links'], isA<List>());
      expect(structured['forms'], isA<List>());
      expect(structured['inputs'], isA<List>());
      expect(structured['boxes'], isA<List>());
      expect(structured['counts'], isA<Map>());
      expect(jsonEncode(structured).length, lessThanOrEqualTo(512));
      expect(session.calls, contains('snapshot:512:5'));

      final badMax = await toolCall(server, 'browser_snapshot',
          <String, dynamic>{'maxChars': 10});
      expect(errorOf(badMax)['code'], JsonRpcErrorCode.invalidParams);
      final badBoxes = await toolCall(server, 'browser_snapshot',
          <String, dynamic>{'maxBoxes': 0});
      expect(errorOf(badBoxes)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('buildBrowserSnapshot extracts scene + DOM-ish structures safely', () {
      final scene = EngineScene(
        width: 800,
        height: 600,
        background: '#ffffff',
        boxes: <SceneBox>[
          SceneBox(
            id: 1,
            domId: 10,
            kind: 'text',
            x: 10,
            y: 20,
            w: 300,
            h: 30,
            text: 'Hello world paragraph',
          ),
          SceneBox(
            id: 2,
            domId: 11,
            kind: 'text',
            x: 10,
            y: 60,
            w: 80,
            h: 20,
            text: 'Docs',
            href: '/docs',
          ),
          SceneBox(
            id: 3,
            domId: 12,
            kind: 'input',
            x: 10,
            y: 100,
            w: 200,
            h: 32,
            inputType: 'text',
            value: 'abc',
            placeholder: 'Search',
          ),
        ],
      );
      const html = '<html><body>'
          '<a href="/fallback">Fallback</a>'
          '<form id="f" action="/submit" method="post">'
          '<input name="q" placeholder="Query">'
          '<input name="secret" type="password">'
          '</form></body></html>';
      final snap = buildBrowserSnapshot(
        title: 'Fixture',
        url: 'https://example.test/',
        html: html,
        scene: scene,
        maxChars: 8000,
        maxBoxes: 10,
        scrollX: 0,
        scrollY: 42,
      );
      expect(snap['title'], 'Fixture');
      expect(snap['url'], 'https://example.test/');
      expect(snap['viewport']['width'], 800.0);
      expect(snap['scroll']['y'], 42.0);
      expect(snap['text'], contains('Hello world paragraph'));
      final links = snap['links'] as List;
      expect(links.first['href'], '/docs');
      expect(links.first['text'], 'Docs');
      final inputs = snap['inputs'] as List;
      expect(inputs.first['domId'], 12);
      expect(inputs.first['placeholder'], 'Search');
      expect(inputs.first['value'], 'abc');
      expect(inputs.first['rect'], <double>[10.0, 100.0, 200.0, 32.0]);
      final forms = snap['forms'] as List;
      expect(forms.first['action'], '/submit');
      expect(forms.first['method'], 'post');
      expect(forms.first['id'], 'f');
      expect(forms.first['controlCount'], 2);
      expect(forms.first['fieldNames'], <String>['q', 'secret']);
      expect((snap['boxes'] as List).length, 3);
      expect(snap['counts']['boxes'], 3);

      // HTML fallback when no scene is available.
      final fallback = buildBrowserSnapshot(
        title: 'HTML only',
        url: 'https://example.test/',
        html: html,
        maxChars: 4000,
      );
      expect((fallback['links'] as List).first['href'], '/fallback');
      expect((fallback['inputs'] as List).length, 2);
      expect((fallback['inputs'] as List).first['placeholder'], 'Query');
      expect(fallback['text'], contains('Fallback'));

      // Huge content is capped and marked truncated.
      final huge = buildBrowserSnapshot(
        title: repeatStr('Huge ', 50),
        url: 'https://example.test/${repeatStr('p', 500)}',
        html: '<html><body>${repeatStr('lorem ipsum ', 5000)}</body></html>',
        maxChars: 600,
        maxBoxes: 10,
      );
      expect(jsonEncode(huge).length, lessThanOrEqualTo(600));
      expect(huge['truncated'], isTrue);
    });

    test('get_scene returns bounded scene JSON', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final resp = await toolCall(server, 'browser_get_scene',
          <String, dynamic>{'maxBoxes': 10});
      final data = structuredOf(resp)!;
      expect(data['width'], 800.0);
      expect((data['boxes'] as List), hasLength(1));
      expect(session.calls, contains('get_scene:10'));
    });

    test('click supports selector and coordinates with validation', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final bySelector =
          await toolCall(server, 'browser_click', <String, dynamic>{
        'selector': '#submit',
      });
      expect(structuredOf(bySelector)!['clicked'], isTrue);
      expect(structuredOf(bySelector)!['selector'], '#submit');
      expect(session.calls, contains('click:#submit'));

      final byPoint = await toolCall(server, 'browser_click', <String, dynamic>{
        'x': 12,
        'y': 34.5,
      });
      expect(structuredOf(byPoint)!['clicked'], isTrue);
      expect(session.calls, contains('click:12.0,34.5'));

      final none = await toolCall(server, 'browser_click', <String, dynamic>{});
      expect(errorOf(none)['code'], JsonRpcErrorCode.invalidParams);
      final onlyX = await toolCall(
          server, 'browser_click', <String, dynamic>{'x': 1});
      expect(errorOf(onlyX)['code'], JsonRpcErrorCode.invalidParams);
      final mixed = await toolCall(server, 'browser_click',
          <String, dynamic>{'selector': '#a', 'x': 1, 'y': 2});
      expect(errorOf(mixed)['code'], JsonRpcErrorCode.invalidParams);
      final extra = await toolCall(server, 'browser_click',
          <String, dynamic>{'selector': '#a', 'button': 'left'});
      expect(errorOf(extra)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('findSceneBoxAtPoint prefers interactive boxes on top', () {
      final scene = EngineScene(
        width: 400,
        height: 400,
        background: '#000',
        boxes: <SceneBox>[
          SceneBox(
              id: 1, domId: 0, kind: 'button', x: 0, y: 0, w: 100, h: 40),
          SceneBox(
              id: 2, domId: 20, kind: 'text', x: 0, y: 0, w: 100, h: 40, text: 'bg'),
          SceneBox(
              id: 3, domId: 30, kind: 'button', x: 10, y: 5, w: 50, h: 20),
        ],
      );
      final hit = findSceneBoxAtPoint(scene, 20, 10);
      expect(hit, isNotNull);
      expect(hit!.domId, 30);
      expect(findSceneBoxAtPoint(scene, 90, 30)!.domId, 20);
      expect(findSceneBoxAtPoint(scene, 200, 200), isNull);
      expect(findSceneBoxAtPoint(null, 1, 1), isNull);
    });

    test('type and set_value validate and dispatch', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final typed = await toolCall(server, 'browser_type', <String, dynamic>{
        'selector': '#q',
        'text': 'hello',
        'submit': true,
      });
      expect(structuredOf(typed)!['ok'], isTrue);
      expect(structuredOf(typed)!['submitted'], isTrue);
      expect(session.calls, contains('type:#q:true'));

      final setResp =
          await toolCall(server, 'browser_set_value', <String, dynamic>{
        'selector': '#q',
        'value': 'world',
      });
      expect(structuredOf(setResp)!['ok'], isTrue);
      expect(session.calls, contains('set_value:#q'));

      final missingText =
          await toolCall(server, 'browser_type', <String, dynamic>{
        'selector': '#q',
      });
      expect(errorOf(missingText)['code'], JsonRpcErrorCode.invalidParams);
      final missingSel =
          await toolCall(server, 'browser_set_value', <String, dynamic>{
        'value': 'v',
      });
      expect(errorOf(missingSel)['code'], JsonRpcErrorCode.invalidParams);
      final tooLongText = await toolCall(
          server,
          'browser_type',
          <String, dynamic>{
            'selector': '#q',
            'text': 'x' * (const McpLimits().maxTextChars + 1),
          });
      expect(errorOf(tooLongText)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('scroll, console logs, network log, tabs', () async {
      final session = FakeMcpSession();
      session.logs = <String>['a', 'b', 'c', 'd', 'e'];
      final server = makeServer(session);

      final scroll = await toolCall(server, 'browser_scroll',
          <String, dynamic>{'dy': 120});
      expect(structuredOf(scroll)!['scrollY'], 120.0);
      expect(session.calls, contains('scroll:0.0:120.0'));

      final console = await toolCall(server, 'browser_console_logs',
          <String, dynamic>{'limit': 2});
      expect(structuredOf(console)!['logs'], <String>['d', 'e']);
      expect(structuredOf(console)!['count'], 5);

      final net = await toolCall(server, 'browser_network_log',
          <String, dynamic>{'limit': 1});
      expect((structuredOf(net)!['entries'] as List), hasLength(1));
      expect(structuredOf(net)!['count'], 2);

      final badLimit = await toolCall(server, 'browser_console_logs',
          <String, dynamic>{'limit': 0});
      expect(errorOf(badLimit)['code'], JsonRpcErrorCode.invalidParams);

      final tabs = await toolCall(server, 'browser_tabs_list', {});
      expect((structuredOf(tabs)!['tabs'] as List), hasLength(2));
      expect(structuredOf(tabs)!['activeIndex'], 0);

      final select = await toolCall(server, 'browser_tabs_select',
          <String, dynamic>{'index': 1});
      expect(structuredOf(select)!['selected'], 1);
      expect(structuredOf(select)!['activeIndex'], 1);

      final badIndex = await toolCall(server, 'browser_tabs_select',
          <String, dynamic>{'index': 5});
      expect(resultOf(badIndex)['isError'], isTrue);
      expect(textOf(badIndex), contains('out of range'));

      final missingIndex = await toolCall(
          server, 'browser_tabs_select', <String, dynamic>{});
      expect(errorOf(missingIndex)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('wait_for validates conditions, passes timeout, gates expression', () async {
      final session = FakeMcpSession();
      final server = makeServer(session, policy: const McpPermissionPolicy());
      final byText = await toolCall(server, 'browser_wait_for',
          <String, dynamic>{'text': 'Ready'});
      expect(structuredOf(byText)!['matched'], isTrue);
      expect(session.calls.last, 'wait:null:Ready:null:5000');
      final selectorWait = await toolCall(server, 'browser_wait_for',
          <String, dynamic>{'selector': '#app', 'timeoutMs': 250});
      expect(structuredOf(selectorWait)!['matched'], isTrue);
      expect(session.calls.last, 'wait:#app:null:null:250');

      // Expression requires eval permission.
      final denied = await toolCall(server, 'browser_wait_for',
          <String, dynamic>{'expression': 'window.ready', 'timeoutMs': 50});
      expect(resultOf(denied)['isError'], isTrue);
      expect(textOf(denied), contains('Permission denied'));
      expect(session.calls.any((c) => c.contains('window.ready')), isFalse);

      final noConditions =
          await toolCall(server, 'browser_wait_for', <String, dynamic>{});
      expect(errorOf(noConditions)['code'], JsonRpcErrorCode.invalidParams);
      final badTimeout = await toolCall(server, 'browser_wait_for',
          <String, dynamic>{'selector': '#a', 'timeoutMs': 999999});
      expect(errorOf(badTimeout)['code'], JsonRpcErrorCode.invalidParams);

      server.tools.updatePolicy(allowAllPolicy);
      final allowed = await toolCall(server, 'browser_wait_for',
          <String, dynamic>{'expression': 'window.ready', 'timeoutMs': 50});
      expect(structuredOf(allowed)!['matched'], isTrue);
      expect(session.calls.last, 'wait:null:null:window.ready:50');
    });

    test('screenshot returns image content or honest error', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final unavailable =
          await toolCall(server, 'browser_screenshot', <String, dynamic>{});
      expect(resultOf(unavailable)['isError'], isTrue);
      expect(textOf(unavailable), contains('Screenshot unavailable'));

      final png = encodeRgbPng(1, 1, Uint8List.fromList(<int>[255, 0, 0]));
      session.screenshotResponse = <String, dynamic>{
        'mimeType': 'image/png',
        'width': 1,
        'height': 1,
        'base64': base64Encode(png),
      };
      final ok = await toolCall(server, 'browser_screenshot',
          <String, dynamic>{'format': 'png'});
      final result = resultOf(ok);
      expect(result['isError'], isFalse);
      final content = result['content'] as List;
      final image = content.first as Map;
      expect(image['type'], 'image');
      expect(image['mimeType'], 'image/png');
      expect(base64Decode('${image['data']}'), png);
      expect((result['structuredContent'] as Map)['width'], 1);

      final badFormat = await toolCall(server, 'browser_screenshot',
          <String, dynamic>{'format': 'jpeg'});
      expect(errorOf(badFormat)['code'], JsonRpcErrorCode.invalidParams);
    });

    test('permission policy denies and updates live; audit records denials',
        () async {
      final session = FakeMcpSession();
      final server = makeServer(session, policy: const McpPermissionPolicy());

      final snapshot = await toolCall(server, 'browser_snapshot', {});
      expect(resultOf(snapshot)['isError'], isFalse);

      final nav = await toolCall(server, 'browser_navigate',
          <String, dynamic>{'url': 'https://example.test/'});
      expect(resultOf(nav)['isError'], isTrue);
      expect(textOf(nav), contains('Permission denied'));
      expect(session.calls.any((c) => c.startsWith('navigate:')), isFalse);

      final eval = await toolCall(server, 'browser_eval_js',
          <String, dynamic>{'script': '1+1'});
      expect(resultOf(eval)['isError'], isTrue);
      expect(textOf(eval), contains('eval'));

      final click = await toolCall(server, 'browser_click',
          <String, dynamic>{'selector': '#x'});
      expect(resultOf(click)['isError'], isTrue);
      expect(textOf(click), contains('interaction'));

      final deniedAudit =
          server.tools.audit.snapshot().where((e) => !e.ok).toList();
      expect(deniedAudit.length, greaterThanOrEqualTo(3));
      expect(deniedAudit.first.error, contains('Permission denied'));

      server.tools.updatePolicy(allowAllPolicy);
      final navOk = await toolCall(server, 'browser_navigate',
          <String, dynamic>{'url': 'https://example.test/'});
      expect(resultOf(navOk)['isError'], isFalse);
      expect(session.navigated, <String>['https://example.test/']);
    });

    test('unknown tool and tool timeout are handled', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final unknown =
          await toolCall(server, 'browser_missing', <String, dynamic>{});
      expect(errorOf(unknown)['code'], JsonRpcErrorCode.invalidParams);
      expect(server.tools.audit.snapshot().last.ok, isFalse);

      final slow = makeServer(
        session,
        limits: const McpLimits(toolTimeout: Duration(milliseconds: 40)),
      );
      session.hangEvaluate = true;
      final timedOut = await toolCall(slow, 'browser_eval_js',
          <String, dynamic>{'script': 'never()'});
      expect(resultOf(timedOut)['isError'], isTrue);
      expect(textOf(timedOut), contains('timed out'));
      expect(slow.tools.audit.snapshot().last.ok, isFalse);
      expect(slow.tools.audit.snapshot().last.error, contains('timed out'));
    });

    test('audit log is bounded and exposed by browser_audit_log', () async {
      final session = FakeMcpSession();
      final audit = McpAuditLog(maxEntries: 2);
      final server = makeServer(session, audit: audit);
      await toolCall(server, 'browser_back', {});
      await toolCall(server, 'browser_forward', {});
      await toolCall(server, 'browser_reload', {});
      expect(audit.snapshot(), hasLength(2));
      expect(audit.snapshot().map((e) => e.tool).toList(),
          <String>['browser_forward', 'browser_reload']);

      await toolCall(server, 'browser_eval_js', <String, dynamic>{
        'script': repeatStr('x', 500),
      });
      final logResp = await toolCall(
          server, 'browser_audit_log', <String, dynamic>{'limit': 10});
      final data = structuredOf(logResp)!;
      final entries = (data['entries'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      expect(entries, hasLength(2));
      expect(entries.last['tool'], 'browser_eval_js');
      expect(entries.last['ok'], isTrue);
      expect(entries.last['arguments'], isA<Map>());
      expect(entries.last['source'], 'stdio');
      final args = entries.last['arguments'] as Map;
      expect('${args['script']}'.length, lessThanOrEqualTo(61));
      expect(data['total'], 2);
    });
  });

  // -------------------------------------------------------------------------
  // PNG encoder
  // -------------------------------------------------------------------------
  group('PNG encoder', () {
    test('encodes RGB pixels with valid PNG signature and chunks', () {
      final png = encodeRgbPng(
          2, 1, Uint8List.fromList(<int>[255, 0, 0, 0, 255, 0]));
      expect(png.sublist(0, 8), <int>[137, 80, 78, 71, 13, 10, 26, 10]);
      // IHDR width/height at offsets 16..23, bit depth/color type at 24..25.
      expect(png.sublist(16, 20), <int>[0, 0, 0, 2]);
      expect(png.sublist(20, 24), <int>[0, 0, 0, 1]);
      expect(png[24], 8);
      expect(png[25], 2);
      expect(utf8.decode(png.sublist(png.length - 8, png.length - 4)), 'IEND');
      expect(() => encodeRgbPng(0, 1, Uint8List(3)), throwsArgumentError);
      expect(() => encodeRgbPng(2, 2, Uint8List(3)), throwsArgumentError);
    });
  });

  // -------------------------------------------------------------------------
  // HTTP transport
  // -------------------------------------------------------------------------
  group('HTTP transport', () {
    test('binds loopback, generates tokens, and enforces bearer auth', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final http1 = BrowserMcpHttpServer(server: server, requestedPort: 0);
      final http2 = BrowserMcpHttpServer(server: server, requestedPort: 0);
      expect(http1.token, isNotEmpty);
      expect(http1.token.length, greaterThanOrEqualTo(32));
      expect(http1.token, isNot(http2.token));
      expect(http1.bindAddress, '127.0.0.1');

      await http1.start();
      addTearDown(() async {
        await http1.stop(force: true);
      });
      expect(http1.isRunning, isTrue);
      expect(http1.port, greaterThan(0));
      expect(http1.endpoint, 'http://127.0.0.1:${http1.port}/mcp');

      final noAuth = await httpRequest(http1.endpoint, body: <String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'ping',
      });
      expect(noAuth.status, 401);
      expect(noAuth.wwwAuthenticate, contains('Bearer'));
      expect(noAuth.json?['error'], contains('Unauthorized'));

      final wrong = await httpRequest(http1.endpoint,
          token: 'wrong-token',
          body: <String, dynamic>{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'});
      expect(wrong.status, 401);

      final origin = await httpRequest(http1.endpoint,
          token: http1.token,
          extraHeaders: <String, String>{'Origin': 'https://evil.example'},
          body: <String, dynamic>{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'});
      expect(origin.status, 403);

      final wrongPath = await httpRequest(
          'http://127.0.0.1:${http1.port}/nope',
          token: http1.token,
          body: <String, dynamic>{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'});
      expect(wrongPath.status, 404);

      final getReq = await httpRequest(http1.endpoint,
          method: 'GET', token: http1.token, contentType: null);
      expect(getReq.status, 405);
      expect(getReq.allow, 'POST');

      final wrongType = await httpRequest(http1.endpoint,
          token: http1.token,
          contentType: 'text/plain',
          rawBody: '{"jsonrpc":"2.0","id":1,"method":"ping"}');
      expect(wrongType.status, 415);

      // No audit entries should have been created by rejected requests.
      expect(server.tools.audit.length, 0);

      await http1.stop(force: true);
      expect(http1.isRunning, isFalse);
      await expectLater(
        Socket.connect('127.0.0.1', http1.port,
            timeout: const Duration(milliseconds: 500)),
        throwsA(isA<SocketException>()),
      );
    });

    test('rejects non-loopback Host headers (DNS rebinding defense)', () async {
      final session = FakeMcpSession();
      final server = makeServer(session);
      final http = BrowserMcpHttpServer(server: server, requestedPort: 0);
      await http.start();
      addTearDown(() => http.stop(force: true));
      final socket = await Socket.connect('127.0.0.1', http.port);
      socket.write('POST /mcp HTTP/1.1\r\n'
          'Host: evil.example\r\n'
          'Authorization: Bearer ${http.token}\r\n'
          'Content-Type: application/json\r\n'
          'Content-Length: 2\r\n'
          'Connection: close\r\n\r\n'
          '{}');
      await socket.flush();
      final response = await utf8.decoder.bind(socket).join();
      socket.destroy();
      expect(response, startsWith('HTTP/1.1 400'));
      expect(response.toLowerCase(), contains('invalid host'));
    });

    test('authorized HTTP initialize, tools/call, notification, size limit',
        () async {
      final session = FakeMcpSession();
      session.evalResponse = <String, dynamic>{
        'result': 'ok',
        'logs': <String>[],
        'error': null,
      };
      final server = makeServer(
        session,
        limits: const McpLimits(maxRequestBytes: 512),
      );
      final http = BrowserMcpHttpServer(
        server: server,
        requestedPort: 0,
        token: 'test-token-123',
        onLog: (_) {},
      );
      await http.start();
      addTearDown(() => http.stop(force: true));
      expect(http.token, 'test-token-123');

      final init = await httpRequest(http.endpoint,
          token: http.token,
          body: <String, dynamic>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'initialize',
            'params': <String, dynamic>{'protocolVersion': '2025-06-18'},
          });
      expect(init.status, 200);
      expect(init.json?['result']['protocolVersion'], '2025-06-18');

      final notif = await httpRequest(http.endpoint,
          token: http.token,
          body: <String, dynamic>{
            'jsonrpc': '2.0',
            'method': 'notifications/initialized',
          });
      expect(notif.status, 202);
      expect(notif.body, isEmpty);

      final call = await httpRequest(http.endpoint,
          token: http.token,
          body: <String, dynamic>{
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'tools/call',
            'params': <String, dynamic>{
              'name': 'browser_eval_js',
              'arguments': <String, dynamic>{'script': '1+1'},
            },
          });
      expect(call.status, 200);
      expect(call.json?['id'], 2);
      final content = (call.json?['result']['content'] as List).first as Map;
      expect(jsonDecode('${content['text']}')['result'], 'ok');

      final audit = server.tools.audit.snapshot();
      expect(audit, hasLength(1));
      expect(audit.last.tool, 'browser_eval_js');
      expect(audit.last.source, startsWith('http:127.0.0.1'));

      // Oversize body -> 413.
      final huge = await httpRequest(http.endpoint,
          token: http.token,
          rawBody: jsonEncode(<String, dynamic>{
            'jsonrpc': '2.0',
            'id': 3,
            'method': 'ping',
            'params': <String, dynamic>{'pad': repeatStr('x', 1000)},
          }));
      expect(huge.status, 413);

      // Malformed JSON still gets a JSON-RPC parse error response.
      final bad = await httpRequest(http.endpoint,
          token: http.token, rawBody: '{not json');
      expect(bad.status, 200);
      expect(bad.json?['error']['code'], JsonRpcErrorCode.parseError);
    });
  });

  // -------------------------------------------------------------------------
  // Real Rust engine session (guarded)
  // -------------------------------------------------------------------------
  group('HeadlessBrowserSession with real BrowserEngine', () {
    String? engineSkip;
    try {
      final probe = BrowserEngine.open();
      probe.dispose();
    } catch (e) {
      engineSkip = 'Rust engine library unavailable: $e';
    }

    test('loads, snapshots, evaluates, clicks, types, logs, tabs, waits',
        () async {
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      httpServer.listen((request) async {
        final path = request.uri.path;
        request.response.headers.contentType = ContentType.html;
        if (path == '/next') {
          request.response.write('<!doctype html><html><head>'
              '<title>Next Page</title></head><body>'
              '<h1>Second page</h1><p>second page text</p>'
              '</body></html>');
        } else {
          request.response.write('<!doctype html><html><head>'
              '<title>MCP Fixture</title></head><body>'
              '<h1 id="title">Hello MCP</h1>'
              '<a id="next" href="/next">Go next</a>'
              '<form id="searchForm" action="/next" method="get">'
              '<input id="q" name="q" type="text" placeholder="Search">'
              '<button id="btn" type="button">Go</button>'
              '</form>'
              '<div id="out">idle</div>'
              '<script>'
              'console.log("fixture loaded");'
              'document.getElementById("btn").addEventListener("click", function(){'
              '  document.getElementById("out").textContent = "clicked";'
              '});'
              '</script>'
              '</body></html>');
        }
        await request.response.close();
      });
      final session = HeadlessBrowserSession(
        viewportWidth: 800,
        viewportHeight: 600,
        navigationTimeout: const Duration(seconds: 10),
      );
      try {
        final base = 'http://127.0.0.1:${httpServer.port}';
        final nav = await session.navigate('$base/');
        expect(nav['ok'], isTrue);
        expect(nav['url'], '$base/');
        expect(nav['title'], 'MCP Fixture');
        expect(nav['statusCode'], 200);

        final snap = await session.snapshot(maxChars: 8000, maxBoxes: 100);
        expect(snap['title'], 'MCP Fixture');
        expect(snap['url'], '$base/');
        expect('${snap['text']}', contains('Hello MCP'));
        expect((snap['links'] as List).isNotEmpty, isTrue);
        final linkHrefs = (snap['links'] as List)
            .map((e) => '${(e as Map)['href']}')
            .toList();
        expect(linkHrefs, contains('/next'));
        expect((snap['forms'] as List).isNotEmpty, isTrue);
        expect((snap['boxes'] as List).isNotEmpty, isTrue);
        expect(jsonEncode(snap).length, lessThanOrEqualTo(8000));

        final scene = await session.getScene(maxBoxes: 50);
        expect(scene['boxCount'], greaterThan(0));
        expect((scene['boxes'] as List).isNotEmpty, isTrue);

        final logs = await session.consoleLogs(limit: 10);
        expect((logs['logs'] as List).map((e) => '$e').toList(),
            contains('fixture loaded'));

        final evaluated = await session.evaluate('1 + 2');
        expect('${evaluated['result']}'.trim(), '3');
        final titleEval = await session.evaluate('document.title');
        expect('${titleEval['result']}'.trim(), 'MCP Fixture');

        final click = await session.click(selector: '#btn');
        expect(click['clicked'], isTrue);
        final outEval =
            await session.evaluate('document.getElementById("out").textContent');
        expect('${outEval['result']}'.trim(), 'clicked');

        final typed = await session.typeText(selector: '#q', text: 'rust');
        expect(typed['ok'], isTrue);
        final valueEval = await session.evaluate(
            'document.getElementById("q").value');
        expect('${valueEval['result']}'.trim(), 'rust');
        await session.setValue(selector: '#q', value: 'browser');
        final valueEval2 = await session.evaluate(
            'document.getElementById("q").value');
        expect('${valueEval2['result']}'.trim(), 'browser');

        final scrolled = await session.scroll(dx: 0, dy: 50);
        expect(scrolled['ok'], isTrue);
        expect(scrolled['scrollY'], isA<num>());

        final net = await session.networkLog(limit: 10);
        final entries = (net['entries'] as List)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        expect(entries, isNotEmpty);
        expect(entries.first['type'], 'document');
        expect(entries.first['url'], '$base/');
        expect(entries.first['status'], 200);

        final wait = await session.waitFor(
            text: 'Hello MCP', timeoutMs: 1000);
        expect(wait['matched'], isTrue);
        await expectLater(
          session.waitFor(selector: '#never', timeoutMs: 80),
          throwsA(isA<McpToolException>()),
        );

        final tabs = await session.tabsList();
        expect((tabs['tabs'] as List), hasLength(1));

        final next = await session.navigate('$base/next');
        expect(next['title'], 'Next Page');
        final back = await session.back();
        expect(back['url'], '$base/');
        expect(back['title'], 'MCP Fixture');
        final forward = await session.forward();
        expect(forward['url'], '$base/next');
        final reload = await session.reload();
        expect(reload['title'], 'Next Page');
        final selected = await session.selectTab(0);
        expect(selected['selected'], 0);
        await expectLater(
          session.selectTab(4),
          throwsA(isA<McpToolException>()),
        );

        await expectLater(
          session.screenshot(format: 'png'),
          throwsA(isA<McpToolException>().having(
              (e) => e.message, 'message', contains('Screenshot unavailable'))),
        );
        session.screenshotCallback = ({required String format}) async =>
            <String, dynamic>{
              'mimeType': 'image/png',
              'width': 1,
              'height': 1,
              'base64': base64Encode(
                  encodeRgbPng(1, 1, Uint8List.fromList(<int>[1, 2, 3]))),
            };
        final shot = await session.screenshot(format: 'png');
        expect(shot['mimeType'], 'image/png');
        expect(shot['base64'], isA<String>());

        // Full MCP server over the real session.
        final server = BrowserMcpServer(
          session: session,
          policy: allowAllPolicy,
        );
        final snapRpc =
            await toolCall(server, 'browser_snapshot', <String, dynamic>{
          'maxChars': 2000,
        });
        expect(resultOf(snapRpc)['isError'], isFalse);
        expect(textOf(snapRpc), contains('Next Page'));
        final shotRpc =
            await toolCall(server, 'browser_screenshot', <String, dynamic>{});
        expect((resultOf(shotRpc)['content'] as List).first['type'], 'image');
      } finally {
        await session.close();
        await httpServer.close(force: true);
      }
    }, skip: engineSkip);
  });
}

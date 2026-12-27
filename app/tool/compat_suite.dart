// JavaScript-driven page-loading compatibility / conformance harness.
//
// Starts a local HTTP server that serves `testdata/compat/` fixtures plus
// configurable API endpoints (JSON, echo, cookies, redirects, delayed
// resources, 404s, import maps) and loads each fixture through the real
// `PageLoader.fetch` + `BrowserEngine.loadHtml` pipeline, pumping fetch/XHR
// requests and timers exactly like the Flutter shell does.
//
// Usage (from app/):
//   WEBENGINE_LIB=../engine/target/release/libwebengine.so \
//     dart run tool/compat_suite.dart [--only pattern] [--verbose] [--list] \
//     [--allow-pending] [--require-all]
//
// Checks marked `PENDING` document expected Chromium/Gecko behavior that is
// still being implemented by concurrent engine/loader work. By default every
// check (including pending ones) is reported and any failure exits nonzero;
// `--allow-pending` exits 0 when only pending checks fail.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/engine/engine.dart';
import '../lib/net/dynamic_asset_loader.dart';
import '../lib/net/page_loader.dart';

// ---------------------------------------------------------------------------
// CLI options
// ---------------------------------------------------------------------------

class CompatOptions {
  final List<String> onlyPatterns;
  final bool verbose;
  final bool list;
  final bool requireAll;
  final bool allowPending;
  final String? fixturesDir;
  final bool help;

  const CompatOptions({
    this.onlyPatterns = const [],
    this.verbose = false,
    this.list = false,
    this.requireAll = false,
    this.allowPending = false,
    this.fixturesDir,
    this.help = false,
  });
}

CompatOptions parseCompatArgs(List<String> args) {
  final only = <String>[];
  var verbose = false;
  var list = false;
  var requireAll = false;
  var allowPending = false;
  var help = false;
  String? fixturesDir;
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--verbose' || arg == '-v') {
      verbose = true;
    } else if (arg == '--list') {
      list = true;
    } else if (arg == '--require-all') {
      requireAll = true;
    } else if (arg == '--allow-pending') {
      allowPending = true;
    } else if (arg == '--help' || arg == '-h') {
      help = true;
    } else if (arg == '--only') {
      if (i + 1 >= args.length) {
        throw const FormatException('--only requires a pattern');
      }
      only.add(args[++i]);
    } else if (arg.startsWith('--only=')) {
      only.add(arg.substring('--only='.length));
    } else if (arg == '--fixtures') {
      if (i + 1 >= args.length) {
        throw const FormatException('--fixtures requires a directory');
      }
      fixturesDir = args[++i];
    } else if (arg.startsWith('--fixtures=')) {
      fixturesDir = arg.substring('--fixtures='.length);
    } else {
      throw FormatException('Unknown option: $arg');
    }
  }
  return CompatOptions(
    onlyPatterns: only,
    verbose: verbose,
    list: list,
    requireAll: requireAll,
    allowPending: allowPending,
    fixturesDir: fixturesDir,
    help: help,
  );
}

const String compatUsage = '''
Usage: dart run tool/compat_suite.dart [options]
  --only <pattern>   Run cases whose id, group, title or check name contains
                     <pattern> (case-insensitive; may be repeated/comma-joined)
  --verbose          Print fixture logs, JS results, requests and scene summary
  --list             List all cases/checks without opening the engine
  --require-all      Strict mode (default): every check must pass, including
                     checks marked PENDING
  --allow-pending    Exit 0 when only PENDING checks failed
  --fixtures <dir>   Override fixture directory (default ../testdata/compat)
  --help             Show this help
''';

// ---------------------------------------------------------------------------
// Local fixture HTTP server
// ---------------------------------------------------------------------------

typedef CompatRouteHandler = FutureOr<void> Function(
  HttpRequest request,
  CompatServer server,
);

class CompatRequestRecord {
  final String method;
  final String path;
  final String query;
  final Map<String, String> headers;

  const CompatRequestRecord({
    required this.method,
    required this.path,
    required this.query,
    required this.headers,
  });

  @override
  String toString() => '$method $path${query.isEmpty ? '' : '?$query'}';
}

class CompatServer {
  final HttpServer _server;
  final Directory fixturesDir;
  final Map<String, CompatRouteHandler> _routes = <String, CompatRouteHandler>{};
  final List<CompatRequestRecord> requests = <CompatRequestRecord>[];

  CompatServer._(this._server, this.fixturesDir) {
    _server.listen(_handle);
  }

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  static Future<CompatServer> start({
    required Directory fixturesDir,
    Map<String, CompatRouteHandler>? routes,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final compat = CompatServer._(server, fixturesDir);
    if (routes != null) {
      compat._routes.addAll(routes);
    }
    return compat;
  }

  /// Registers (or overrides) an exact-path endpoint.
  void route(String path, CompatRouteHandler handler) {
    _routes[path] = handler;
  }

  void clearRequests() => requests.clear();

  Future<void> close() => _server.close(force: true);

  void _record(HttpRequest req) {
    final headers = <String, String>{};
    req.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    requests.add(CompatRequestRecord(
      method: req.method,
      path: req.uri.path,
      query: req.uri.query,
      headers: headers,
    ));
  }

  Future<void> _handle(HttpRequest req) async {
    _record(req);
    try {
      final decodedPath = _safeDecodePath(req.uri.path);
      final custom = _routes[decodedPath] ?? _routes[req.uri.path];
      if (custom != null) {
        await custom(req, this);
        return;
      }
      if (await _handleBuiltin(req, decodedPath)) return;
      await _serveStatic(req, decodedPath);
    } catch (e) {
      try {
        req.response.statusCode = 500;
        req.response.headers.contentType =
            ContentType('text', 'plain', charset: 'utf-8');
        req.response.write('compat server error: $e');
        await req.response.close();
      } catch (_) {
        // The response may already be committed/closed.
      }
    }
  }

  String _safeDecodePath(String raw) {
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  Future<void> _respondJson(
    HttpRequest req,
    Object value, {
    int status = 200,
    Map<String, String> headers = const {},
  }) async {
    await _respondText(
      req,
      jsonEncode(value),
      status: status,
      contentType: 'application/json; charset=utf-8',
      headers: {
        'Access-Control-Allow-Origin': '*',
        ...headers,
      },
    );
  }

  Future<void> _respondText(
    HttpRequest req,
    String body, {
    int status = 200,
    String contentType = 'text/plain; charset=utf-8',
    Map<String, String> headers = const {},
  }) async {
    final res = req.response;
    res.statusCode = status;
    res.headers.set(HttpHeaders.contentTypeHeader, contentType);
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    headers.forEach(res.headers.set);
    if (req.method != 'HEAD') res.write(body);
    await res.close();
  }

  Future<bool> _handleBuiltin(HttpRequest req, String path) async {
    final query = req.uri.queryParameters;
    switch (path) {
      case '/api/data.json':
        await _respondJson(req, {
          'message': 'compat-ok',
          'answer': 42,
          'list': [1, 2, 3],
          'nested': {'ok': true},
          'user': {'name': 'Ada'},
        });
        return true;
      case '/api/text':
        await _respondText(req, 'hello-compat');
        return true;
      case '/api/echo':
        final rawBody = await utf8.decoder.bind(req).join();
        dynamic jsonBody;
        try {
          jsonBody = jsonDecode(rawBody);
        } catch (_) {
          jsonBody = null;
        }
        await _respondJson(req, {
          'method': req.method,
          'path': req.uri.path,
          'query': req.uri.query,
          'rawBody': rawBody,
          'json': jsonBody,
          'headers': {
            'content-type': req.headers.value('content-type') ?? '',
            'x-compat': req.headers.value('x-compat') ?? '',
            'cookie': req.headers.value('cookie') ?? '',
            'referer': req.headers.value('referer') ?? '',
          },
        });
        return true;
      case '/api/missing.json':
        await _respondJson(
          req,
          {'error': 'not-found'},
          status: 404,
        );
        return true;
      case '/api/cookies/set':
        await _respondText(
          req,
          'cookie-set',
          headers: {
            'Set-Cookie': 'server_cookie=1; Path=/; SameSite=Lax',
          },
        );
        return true;
      case '/api/cookies/echo':
        await _respondJson(req, {
          'cookie': req.headers.value('cookie') ?? '',
        });
        return true;
      case '/api/cookies/clear':
        await _respondText(
          req,
          'cookie-cleared',
          headers: {
            'Set-Cookie': 'compat=; Path=/; Max-Age=0',
          },
        );
        return true;
      case '/importmap.json':
        await _respondJson(req, {
          'imports': {'fmt/': '/js/fmt/'},
        });
        return true;
      case '/redirect':
        final code = int.tryParse(query['code'] ?? '') ?? 302;
        final status =
            (code == 301 || code == 302 || code == 303 || code == 307 || code == 308)
                ? code
                : 302;
        final to = (query['to'] ?? '/api/text').trim();
        await _respondText(
          req,
          'redirecting to $to',
          status: status,
          headers: {'Location': to.isEmpty ? '/api/text' : to},
        );
        return true;
    }
    if (path.startsWith('/status/')) {
      final code = int.tryParse(path.substring('/status/'.length));
      if (code != null && code >= 200 && code < 600) {
        await _respondText(
          req,
          '<!doctype html><html><head><title>Status $code</title></head>'
          '<body><h1>Status $code</h1></body></html>',
          status: code,
          contentType: 'text/html; charset=utf-8',
        );
        return true;
      }
    }
    return false;
  }

  String _mimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return 'text/html; charset=utf-8';
    }
    if (lower.endsWith('.css')) return 'text/css; charset=utf-8';
    if (lower.endsWith('.js') || lower.endsWith('.mjs')) {
      return 'text/javascript; charset=utf-8';
    }
    if (lower.endsWith('.json')) return 'application/json; charset=utf-8';
    if (lower.endsWith('.svg')) return 'image/svg+xml; charset=utf-8';
    if (lower.endsWith('.txt') || lower.endsWith('.md')) {
      return 'text/plain; charset=utf-8';
    }
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.ico')) return 'image/x-icon';
    return 'application/octet-stream';
  }

  bool _isTextMime(String mime) =>
      mime.startsWith('text/') ||
      mime.contains('json') ||
      mime.contains('svg') ||
      mime.contains('javascript');

  Future<void> _serveStatic(HttpRequest req, String path) async {
    final delayRaw = req.uri.queryParameters['delay'];
    final delayMs = int.tryParse(delayRaw ?? '');
    if (delayMs != null && delayMs > 0) {
      await Future<void>.delayed(
        Duration(milliseconds: delayMs.clamp(0, 3000)),
      );
    }
    if (req.method != 'GET' && req.method != 'HEAD') {
      await _respondText(req, 'method not allowed', status: 405);
      return;
    }
    var relative = path;
    if (relative == '/') relative = '/index.html';
    final segments = relative.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.any((s) => s == '..' || s == '.' || s.contains('\\'))) {
      await _respondText(req, 'bad path', status: 400);
      return;
    }
    final rootPath = fixturesDir.absolute.path;
    final filePath = '$rootPath/${segments.join('/')}';
    final file = File(filePath);
    if (!file.existsSync() ||
        !file.absolute.path.startsWith(rootPath)) {
      await _respondText(
        req,
        '<!doctype html><html><head><title>404 Not Found</title></head>'
        '<body><h1>Not Found</h1><p>Missing: ${_escapeHtml(path)}</p></body></html>',
        status: 404,
        contentType: 'text/html; charset=utf-8',
      );
      return;
    }
    final mime = _mimeForPath(filePath);
    final res = req.response;
    res.statusCode = 200;
    res.headers.set(HttpHeaders.contentTypeHeader, mime);
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.headers.set('Access-Control-Allow-Origin', '*');
    if (req.method == 'HEAD') {
      await res.close();
      return;
    }
    if (_isTextMime(mime)) {
      res.write(utf8.decode(await file.readAsBytes(), allowMalformed: true));
    } else {
      res.add(await file.readAsBytes());
    }
    await res.close();
  }

  String _escapeHtml(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}

// ---------------------------------------------------------------------------
// Case/check model and run model
// ---------------------------------------------------------------------------

enum CheckTier { baseline, pending }

class CompatCheck {
  final String name;
  final String description;
  final CheckTier tier;
  final String? pendingReason;
  final bool Function(CompatRun run) verify;
  final String Function(CompatRun run)? detail;

  const CompatCheck({
    required this.name,
    required this.description,
    required this.verify,
    this.tier = CheckTier.baseline,
    this.pendingReason,
    this.detail,
  });
}

CompatCheck baselineCheck(
  String name,
  String description,
  bool Function(CompatRun run) verify, {
  String Function(CompatRun run)? detail,
}) =>
    CompatCheck(
      name: name,
      description: description,
      verify: verify,
      detail: detail,
    );

CompatCheck pendingCheck(
  String name,
  String description,
  String reason,
  bool Function(CompatRun run) verify, {
  String Function(CompatRun run)? detail,
}) =>
    CompatCheck(
      name: name,
      description: description,
      tier: CheckTier.pending,
      pendingReason: reason,
      verify: verify,
      detail: detail,
    );

class CompatCase {
  final String group;
  final String id;
  final String title;
  final String fixture;
  final String? pathOverride;
  final double viewportWidth;
  final double viewportHeight;
  final Duration maxPump;
  final List<CompatCheck> checks;

  const CompatCase({
    required this.group,
    required this.id,
    required this.title,
    required this.fixture,
    this.pathOverride,
    this.viewportWidth = 390,
    this.viewportHeight = 844,
    this.maxPump = const Duration(milliseconds: 1600),
    required this.checks,
  });

  String get path => pathOverride ?? '/$fixture';
  String get fullName => '$group/$id';
  String get urlPath => path;
}

class CompatHandledRequest {
  final String method;
  final String url;
  final int status;
  final int bodyLength;
  final String? error;

  const CompatHandledRequest({
    required this.method,
    required this.url,
    required this.status,
    required this.bodyLength,
    this.error,
  });
}

class CompatRun {
  final CompatCase testCase;
  final LoadedPage? page;
  final EngineScene scene;
  final Map<String, dynamic> results;
  final String resultsRaw;
  final String? resultsParseError;
  final String lastError;
  final List<dynamic> logs;
  final String cookieLines;
  final int dynamicAssetsResolved;
  final int dynamicAssetsFailed;
  final List<CompatHandledRequest> handledRequests;
  final List<dynamic> navigations;
  final String? loadError;
  final int elapsedMs;
  final int pumpRounds;

  const CompatRun({
    required this.testCase,
    required this.page,
    required this.scene,
    required this.results,
    required this.resultsRaw,
    this.resultsParseError,
    this.lastError = '',
    this.logs = const [],
    this.cookieLines = '',
    this.dynamicAssetsResolved = 0,
    this.dynamicAssetsFailed = 0,
    this.handledRequests = const [],
    this.navigations = const [],
    this.loadError,
    required this.elapsedMs,
    this.pumpRounds = 0,
  });

  String get pageTitle => page?.title ?? '';
  int? get pageStatus => page?.statusCode;
  String get finalUrl => page?.finalUrl ?? '';

  dynamic result(String key) => results[key];
  String resultString(String key) {
    final value = results[key];
    return value == null ? '' : '$value';
  }

  Map<String, dynamic> resultMap(String key) {
    final value = results[key];
    if (value is Map) {
      return value.map((k, v) => MapEntry('$k', v));
    }
    return const <String, dynamic>{};
  }

  List<String> resultList(String key) {
    final value = results[key];
    if (value is List) return value.map((e) => '$e').toList();
    return const [];
  }

  bool resultTrue(String key) {
    final value = results[key];
    return value == true || value == 'true';
  }

  bool get loadFailed => loadError != null;

  String allText() =>
      scene.boxes.map((b) => b.text ?? '').where((t) => t.isNotEmpty).join('|');

  bool hasText(String needle) => allText().contains(needle);

  bool hasBg(String bg) => scene.boxes.any((b) => b.bg == bg);

  SceneBox? boxByBg(String bg) {
    for (final b in scene.boxes) {
      if (b.bg == bg) return b;
    }
    return null;
  }

  SceneBox? boxByText(String needle) {
    for (final b in scene.boxes) {
      final text = b.text;
      if (text != null && text.contains(needle)) return b;
    }
    return null;
  }

  int boxesWithBg(String bg) => scene.boxes.where((b) => b.bg == bg).length;

  List<SceneBox> boxesOfKind(String kind) =>
      scene.boxes.where((b) => b.kind == kind).toList();
}

class CompatCheckResult {
  final String group;
  final String caseId;
  final String checkName;
  final String description;
  final CheckTier tier;
  final String? pendingReason;
  final bool passed;
  final String detail;

  const CompatCheckResult({
    required this.group,
    required this.caseId,
    required this.checkName,
    required this.description,
    required this.tier,
    required this.pendingReason,
    required this.passed,
    required this.detail,
  });

  String get fullName => '$group/$checkName';
  bool get failed => !passed;
  bool get isPending => tier == CheckTier.pending;
  bool get pendingFailed => failed && isPending;
  bool get baselineFailed => failed && tier == CheckTier.baseline;
}

class CompatSummary {
  final List<CompatCheckResult> results;
  final List<String> loadErrors;
  final int elapsedMs;
  final int caseCount;
  final int handledRequestCount;

  const CompatSummary({
    required this.results,
    required this.loadErrors,
    required this.elapsedMs,
    required this.caseCount,
    required this.handledRequestCount,
  });

  int get passedCount => results.where((r) => r.passed).length;
  int get failedCount => results.where((r) => r.failed).length;
  int get baselineFailedCount => results.where((r) => r.baselineFailed).length;
  int get pendingFailedCount => results.where((r) => r.pendingFailed).length;
  int get pendingPassedCount =>
      results.where((r) => r.passed && r.isPending).length;
  bool get ok => failedCount == 0;
  bool get okAllowingPending => baselineFailedCount == 0;
}

// ---------------------------------------------------------------------------
// Fixture directory / result helpers
// ---------------------------------------------------------------------------

String resolveFixturesDir([String? override]) {
  final candidates = <String>[
    if (override != null && override.isNotEmpty) override,
    if ((Platform.environment['COMPAT_FIXTURES'] ?? '').isNotEmpty)
      Platform.environment['COMPAT_FIXTURES']!,
    '${Directory.current.path}/../testdata/compat',
    '${Directory.current.path}/testdata/compat',
    '${Directory.current.path}/app/../testdata/compat',
    '/root/rust_browser/testdata/compat',
  ];
  for (final candidate in candidates) {
    final dir = Directory(candidate);
    if (dir.existsSync() &&
        File('${dir.path}/a-classic-order.html').existsSync()) {
      return dir.absolute.path;
    }
  }
  throw StateError(
    'Could not locate testdata/compat fixtures (tried: ${candidates.join(', ')})',
  );
}

String _clip(String value, [int max = 180]) {
  final flat = value.replaceAll('\n', ' ').replaceAll('\r', '');
  return flat.length <= max ? flat : '${flat.substring(0, max)}...';
}

List<dynamic> _parseJsonList(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) return decoded;
  } catch (_) {
    // Ignore malformed/non-JSON logs from older engine libraries.
  }
  return const [];
}

Map<String, dynamic> _parseResults(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      return decoded.map((k, v) => MapEntry('$k', v));
    }
  } catch (_) {
    // Handled by caller.
  }
  return const <String, dynamic>{};
}

List<Map<String, dynamic>> _drainEngineRequests(BrowserEngine engine) {
  final raw = engine.jsDrainRequests();
  if (raw.trim().isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded
          .whereType<Map>()
          .map((e) => e.map((k, v) => MapEntry('$k', v)))
          .toList();
    }
  } catch (_) {
    // Ignore malformed request queue output.
  }
  return const [];
}

String _resolveRequestUrl(String baseUrl, String rawUrl) {
  try {
    return Uri.parse(baseUrl).resolve(rawUrl).toString();
  } catch (_) {
    return rawUrl;
  }
}

Future<void> _pumpRuntime({
  required BrowserEngine engine,
  required CompatRunBuilder builder,
  required CompatCase testCase,
  DynamicAssetLoader? dynamicLoader,
}) async {
  final sw = Stopwatch()..start();
  final baseUrl = builder.finalUrl.isNotEmpty
      ? builder.finalUrl
      : '${builder.serverBaseUrl}${testCase.path}';
  var idleRounds = 0;
  var rounds = 0;
  final maxMs = testCase.maxPump.inMilliseconds;
  while (rounds < 96 && sw.elapsedMilliseconds <= maxMs) {
    rounds++;
    var worked = false;

    if (dynamicLoader != null && !dynamicLoader.isDisposed) {
      final before = dynamicLoader.resolved + dynamicLoader.failed;
      try {
        await dynamicLoader.pump();
      } catch (_) {
        // Dynamic asset loader failures are surfaced by the affected checks.
      }
      final after = dynamicLoader.resolved + dynamicLoader.failed;
      if (after > before) {
        worked = true;
      }
      builder.dynamicAssetsResolved = dynamicLoader.resolved;
      builder.dynamicAssetsFailed = dynamicLoader.failed;
    }

    final requests = _drainEngineRequests(engine);
    if (requests.isNotEmpty) {
      worked = true;
      for (final req in requests) {
        final id = (req['id'] as num?)?.toInt() ?? 0;
        final rawUrl = '${req['url'] ?? ''}';
        final method = '${req['method'] ?? 'GET'}'.toUpperCase();
        final body = '${req['body'] ?? ''}';
        final headers = <String, String>{};
        final rawHeaders = req['headers'];
        if (rawHeaders is Map) {
          rawHeaders.forEach((k, v) => headers['$k'] = '$v');
        }
        final resolved = _resolveRequestUrl(baseUrl, rawUrl);
        try {
          final res = await PageLoader.send(
            engine,
            resolved,
            method: method,
            body: (method == 'GET' || method == 'HEAD') ? null : body,
            headers: headers,
          ).timeout(const Duration(seconds: 4));
          engine.jsResolveRequest(id, res.status, res.body);
          builder.handledRequests.add(CompatHandledRequest(
            method: method,
            url: resolved,
            status: res.status,
            bodyLength: res.body.length,
          ));
        } catch (e) {
          final message = '$e';
          engine.jsResolveRequest(id, 0, '', error: message);
          builder.handledRequests.add(CompatHandledRequest(
            method: method,
            url: resolved,
            status: 0,
            bodyLength: 0,
            error: message,
          ));
        }
      }
    }

    // Flush Boa jobs/microtasks between network and timer turns.
    try {
      engine.jsEval('0');
    } catch (_) {
      // Some classic-only realms are not evaluable; harmless.
    }

    final nextMs = engine.jsNextTimerMs();
    if (nextMs >= 0 && nextMs <= 1000) {
      final wait = nextMs.ceil().clamp(1, 200);
      await Future<void>.delayed(Duration(milliseconds: wait));
      final ran = engine.jsRunTimers();
      if (ran > 0) {
        worked = true;
        try {
          engine.jsEval('0');
        } catch (_) {
          // Ignore.
        }
      }
    }

    if (!worked) {
      idleRounds++;
      if (idleRounds >= 3) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    } else {
      idleRounds = 0;
      await Future<void>.delayed(Duration.zero);
    }
  }
  builder.pumpRounds = rounds;
}

class CompatRunBuilder {
  final CompatServer server;
  final String serverBaseUrl;
  LoadedPage? page;
  String finalUrl = '';
  final List<CompatHandledRequest> handledRequests = [];
  int pumpRounds = 0;
  int dynamicAssetsResolved = 0;
  int dynamicAssetsFailed = 0;

  CompatRunBuilder(this.server) : serverBaseUrl = server.baseUrl;
}

Future<CompatRun> runCompatCase(
  BrowserEngine engine,
  CompatServer server,
  CompatCase testCase,
) async {
  final sw = Stopwatch()..start();
  final builder = CompatRunBuilder(server);
  DynamicAssetLoader? dynamicLoader;
  EngineScene scene = EngineScene(
    width: testCase.viewportWidth,
    height: testCase.viewportHeight,
    background: '#ffffff',
    boxes: const [],
  );
  try {
    engine.clearCookies();
    engine.storageClear();
    engine.clearStylesheets();
    engine.clearModules();
    engine.clearImportMap();
    engine.setViewport(testCase.viewportWidth, testCase.viewportHeight);
    // Drain stale queues from a previous fixture.
    engine.jsDrainRequests();
    engine.jsDrainNavigations();
    server.clearRequests();

    final url = '${server.baseUrl}${testCase.path}';
    final page = await PageLoader.fetch(engine, url).timeout(
      const Duration(seconds: 8),
      onTimeout: () => throw TimeoutException('PageLoader.fetch timeout for $url'),
    );
    builder.page = page;
    builder.finalUrl = page.finalUrl;

    engine.clearStylesheets();
    engine.clearModules();
    for (final entry in page.modules.entries) {
      engine.addModule(entry.key, entry.value);
    }
    if (page.css.isNotEmpty) engine.addStylesheet(page.css);
    engine.setUrl(page.finalUrl);
    scene = engine.loadHtml(page.html);

    if (engine.supportsDynamicAssets) {
      dynamicLoader = DynamicAssetLoader(
        engine: engine,
        pageUrl: page.baseUrl.isNotEmpty ? page.baseUrl : page.finalUrl,
        pollInterval: const Duration(hours: 1),
      );
      dynamicLoader.start(timer: false);
    }

    await _pumpRuntime(
      engine: engine,
      builder: builder,
      testCase: testCase,
      dynamicLoader: dynamicLoader,
    );
    try {
      engine.jsEval('0');
    } catch (_) {
      // Ignore.
    }
    scene = engine.sceneJson();

    final resultsRaw = engine.jsEval(
      "JSON.stringify((typeof window !== 'undefined' && window.__results) ? window.__results : {})",
    );
    final results = _parseResults(resultsRaw);
    String? parseError;
    if (resultsRaw.trim().isEmpty || resultsRaw.startsWith('Error')) {
      parseError = resultsRaw;
    } else if (!resultsRaw.trimLeft().startsWith('{')) {
      parseError = resultsRaw;
    }

    final logs = _parseJsonList(engine.jsLogs());
    final lastError = engine.jsLastError();
    final cookieLines = engine.cookieLines();
    final navRaw = engine.jsDrainNavigations();
    final navigations = _parseJsonList(navRaw);
    // Drain any follow-up requests so the next fixture starts clean.
    engine.jsDrainRequests();
    dynamicLoader?.dispose();

    return CompatRun(
      testCase: testCase,
      page: page,
      scene: scene,
      results: results,
      resultsRaw: resultsRaw,
      resultsParseError: parseError,
      lastError: lastError,
      logs: logs,
      cookieLines: cookieLines,
      dynamicAssetsResolved: builder.dynamicAssetsResolved,
      dynamicAssetsFailed: builder.dynamicAssetsFailed,
      handledRequests: List.unmodifiable(builder.handledRequests),
      navigations: navigations,
      elapsedMs: sw.elapsedMilliseconds,
      pumpRounds: builder.pumpRounds,
    );
  } catch (e) {
    dynamicLoader?.dispose();
    try {
      scene = engine.sceneJson();
    } catch (_) {
      // Keep the empty placeholder scene.
    }
    String logsError = '';
    try {
      logsError = engine.jsLastError();
    } catch (_) {
      // Ignore.
    }
    return CompatRun(
      testCase: testCase,
      page: builder.page,
      scene: scene,
      results: const <String, dynamic>{},
      resultsRaw: '',
      loadError: '$e',
      lastError: logsError,
      handledRequests: List.unmodifiable(builder.handledRequests),
      elapsedMs: sw.elapsedMilliseconds,
      pumpRounds: builder.pumpRounds,
    );
  }
}

// ---------------------------------------------------------------------------
// Check helpers
// ---------------------------------------------------------------------------

const String _pendingDynamicScript =
    'dynamic script loading FFI/loader (createElement/append/onload/onerror)';
const String _pendingDynamicStylesheet =
    'dynamic stylesheet link loader + style refresh';

bool _eqList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _near(num? a, num? b, [double eps = 0.75]) =>
    a != null && b != null && (a - b).abs() <= eps;

bool _truthy(dynamic value) => value == true || value == 'true' || value == 1;

String _fmtValue(dynamic value) {
  if (value == null) return 'null';
  if (value is Map || value is List) {
    try {
      return _clip(jsonEncode(value), 200);
    } catch (_) {
      return _clip('$value', 200);
    }
  }
  return _clip('$value', 160);
}

String _runDetail(CompatRun run) {
  if (run.loadError != null) return 'loadError=${_clip(run.loadError!)}';
  final parts = <String>[];
  if (run.lastError.isNotEmpty) parts.add('jsError=${_clip(run.lastError, 120)}');
  parts.add('results=${_fmtValue(run.results)}');
  parts.add('text=${_clip(run.allText(), 120)}');
  if (run.handledRequests.isNotEmpty) {
    parts.add('requests=${run.handledRequests.map((r) => '${r.method}:${r.status}:${_clip(r.url, 60)}').join(',')}');
  }
  return parts.join(' ');
}

bool _evalCheck(CompatCheck check, CompatRun run) {
  if (run.loadError != null) return false;
  try {
    return check.verify(run);
  } catch (_) {
    return false;
  }
}

String _checkDetail(CompatCheck check, CompatRun run) {
  try {
    final custom = check.detail?.call(run);
    if (custom != null && custom.isNotEmpty) {
      return run.loadError == null
          ? custom
          : '${_clip(run.loadError!)} | $custom';
    }
  } catch (_) {
    // Fall back to the generic snapshot.
  }
  return _runDetail(run);
}

// ---------------------------------------------------------------------------
// Fixture cases
// ---------------------------------------------------------------------------

List<CompatCase> buildCompatCases() {
  return <CompatCase>[
    // -----------------------------------------------------------------------
    // A. Script loading / ordering
    // -----------------------------------------------------------------------
    CompatCase(
      group: 'scripts',
      id: 'classic-order',
      title: 'Classic inline/external script order, ignored non-JS types, nomodule',
      fixture: 'a-classic-order.html',
      checks: [
        baselineCheck(
          'classic-order',
          'inline head -> external -> inline body -> late external -> final inline',
          (r) {
            final order = r.resultList('order');
            return _eqList(order, [
              'head-inline',
              'external',
              'body-inline',
              'late',
              'after-external',
            ]) &&
                r.resultTrue('externalLoaded') &&
                r.resultTrue('lateLoaded') &&
                r.resultString('done') == 'yes';
          },
          detail: (r) => 'order=${r.resultList('order')}',
        ),
        baselineCheck(
          'non-js-types-ignored',
          'type="application/json" / text/template / text/plain scripts never execute',
          (r) =>
              !_truthy(r.result('jsonRan')) &&
              !_truthy(r.result('templateRan')) &&
              !r.hasText('template only'),
          detail: (r) => 'jsonRan=${r.result('jsonRan')} templateRan=${r.result('templateRan')}',
        ),
        baselineCheck(
          'nomodule-ignored',
          '<script nomodule> is skipped in modern (module-capable) browsers',
          (r) => !_truthy(r.result('nomoduleRan')),
          detail: (r) => 'nomoduleRan=${r.result('nomoduleRan')}',
        ),
      ],
    ),
    CompatCase(
      group: 'scripts',
      id: 'module-imports',
      title: 'type=module with static imports, inline module, DOM update',
      fixture: 'a-module-imports.html',
      checks: [
        baselineCheck(
          'module-graph-imports',
          'external module graph executes dependency before importer',
          (r) {
            final order = r.resultList('order');
            return r.resultString('moduleDep') == 'dep-ok' &&
                r.resultString('moduleMain').startsWith('main:dep-ok') &&
                order.indexOf('module-dep') >= 0 &&
                order.indexOf('module-main') > order.indexOf('module-dep');
          },
          detail: (r) => 'order=${r.resultList('order')} moduleMain=${r.resultString('moduleMain')}',
        ),
        baselineCheck(
          'inline-module-import-and-dom',
          'inline module imports ./js/fmt/format.js and updates the scene DOM',
          (r) =>
              r.resultString('importMap') == 'fmt[ok]' &&
              r.resultList('order').contains('importmap-module') &&
              r.hasText('module:main:dep-ok') &&
              r.hasText('fmt[ok]'),
          detail: (r) => 'importMap=${r.resultString('importMap')} text=${_clip(r.allText(), 120)}',
        ),
      ],
    ),
    CompatCase(
      group: 'scripts',
      id: 'importmap',
      title: 'import map resolves bare module specifier to server endpoint',
      fixture: 'a-importmap.html',
      checks: [
        baselineCheck(
          'importmap-bare-specifier',
          'import "fmt/format.js" resolves through <script type="importmap">',
          (r) =>
              r.resultString('importMap') == 'fmt[ok]' &&
              r.resultList('order').contains('importmap-module'),
          detail: (r) => 'importMap=${r.resultString('importMap')} order=${r.resultList('order')}',
        ),
      ],
    ),
    CompatCase(
      group: 'scripts',
      id: 'defer-async',
      title: 'defer order and async non-blocking parser behavior',
      fixture: 'a-defer-async.html',
      checks: [
        baselineCheck(
          'defer-after-parse',
          'defer scripts execute after the parser reaches the end of the document',
          (r) {
            final order = r.resultList('order');
            return order.contains('body-inline') &&
                order.contains('defer-1') &&
                order.contains('defer-2') &&
                order.indexOf('body-inline') < order.indexOf('defer-1') &&
                order.indexOf('body-inline') < order.indexOf('defer-2') &&
                r.resultTrue('deferOne') &&
                r.resultTrue('deferTwo');
          },
          detail: (r) => 'order=${r.resultList('order')}',
        ),
        baselineCheck(
          'defer-document-order',
          'slower defer-1 still executes before defer-2, before DOMContentLoaded',
          (r) {
            final order = r.resultList('order');
            return r.resultTrue('deferOne') &&
                r.resultTrue('deferTwo') &&
                order.indexOf('defer-1') >= 0 &&
                order.indexOf('defer-2') > order.indexOf('defer-1') &&
                order.indexOf('DOMContentLoaded') > order.indexOf('defer-2');
          },
          detail: (r) => 'order=${r.resultList('order')}',
        ),
        baselineCheck(
          'async-non-blocking',
          'async scripts execute without blocking inline parser scripts',
          (r) {
            final order = r.resultList('order');
            return r.resultTrue('bodyInline') &&
                r.resultTrue('asyncOne') &&
                r.resultTrue('asyncTwo') &&
                order.contains('body-inline') &&
                order.indexOf('body-inline') < order.indexOf('async-1') &&
                order.indexOf('body-inline') < order.indexOf('async-2');
          },
          detail: (r) => 'order=${r.resultList('order')}',
        ),
      ],
    ),
    CompatCase(
      group: 'scripts',
      id: 'module-order',
      title: 'module script execution is deferred until after classic parse',
      fixture: 'a-module-order.html',
      checks: [
        baselineCheck(
          'module-deferred-after-classics',
          'classic head/inline run before module import graph; module before DCL',
          (r) {
            final order = r.resultList('order');
            return order.isNotEmpty &&
                order.first == 'classic-head' &&
                order.contains('classic-after') &&
                order.contains('module-dep') &&
                order.contains('module-main') &&
                order.indexOf('classic-after') < order.indexOf('module-dep') &&
                order.indexOf('module-dep') < order.indexOf('module-main') &&
                order.indexOf('DOMContentLoaded') > order.indexOf('module-main');
          },
          detail: (r) => 'order=${r.resultList('order')}',
        ),
      ],
    ),

    // -----------------------------------------------------------------------
    // B. Dynamic loading / document.write
    // -----------------------------------------------------------------------
    CompatCase(
      group: 'dynamic',
      id: 'dynamic-script',
      title: 'document.createElement("script") append, inline execute, onload/onerror',
      fixture: 'b-dynamic-script.html',
      checks: [
        pendingCheck(
          'dynamic-inline-script',
          'appending an inline script element executes its text synchronously',
          _pendingDynamicScript,
          (r) =>
              r.resultTrue('dynamicInline') &&
              r.resultList('dynamicOrder').contains('inline-appended'),
          detail: (r) => 'dynamicInline=${r.result('dynamicInline')} order=${r.resultList('dynamicOrder')}',
        ),
        pendingCheck(
          'dynamic-external-onload',
          'external dynamic script fetches, executes, then fires onload',
          _pendingDynamicScript,
          (r) {
            final order = r.resultList('dynamicOrder');
            return r.resultTrue('dynamicOnload') &&
                r.resultString('dynamicLoaded') == 'loaded' &&
                order.contains('dynamic-loaded') &&
                order.contains('onload') &&
                order.indexOf('dynamic-loaded') < order.indexOf('onload');
          },
          detail: (r) => 'onload=${r.result('dynamicOnload')} loaded=${r.result('dynamicLoaded')} order=${r.resultList('dynamicOrder')}',
        ),
        pendingCheck(
          'dynamic-external-onerror',
          '404 dynamic script fires onerror and not onload',
          _pendingDynamicScript,
          (r) =>
              r.resultTrue('dynamicOnerror') &&
              !_truthy(r.result('badLoaded')) &&
              r.resultList('dynamicOrder').contains('bad-error'),
          detail: (r) => 'onerror=${r.result('dynamicOnerror')} badLoaded=${r.result('badLoaded')} order=${r.resultList('dynamicOrder')}',
        ),
        pendingCheck(
          'dynamic-script-dom-scene',
          'onload callback mutates DOM/scene after dynamic script executes',
          _pendingDynamicScript,
          (r) =>
              r.resultTrue('dynamicOnload') &&
              r.hasText('loaded:loaded/true'),
          detail: (r) => 'text=${_clip(r.allText(), 160)}',
        ),
      ],
    ),
    CompatCase(
      group: 'dynamic',
      id: 'dynamic-stylesheet',
      title: 'dynamic <link rel=stylesheet> apply/onload/onerror',
      fixture: 'b-dynamic-stylesheet.html',
      checks: [
        baselineCheck(
          'static-stylesheet-baseline',
          'static PageLoader-fetched stylesheet applies to scene',
          (r) =>
              r.hasBg('#0f766e') &&
              r.hasText('static stylesheet target'),
          detail: (r) => 'bgs=${r.scene.boxes.map((b) => b.bg).where((b) => b != null).toSet()}',
        ),
        pendingCheck(
          'dynamic-stylesheet-applied',
          'appended stylesheet link loads and recomputes scene styles',
          _pendingDynamicStylesheet,
          (r) => r.resultTrue('linkOnload') && r.hasBg('#123456'),
          detail: (r) => 'linkOnload=${r.result('linkOnload')} hasBg=${r.hasBg('#123456')}',
        ),
        pendingCheck(
          'dynamic-stylesheet-onerror',
          'missing dynamic stylesheet fires onerror, not onload',
          _pendingDynamicStylesheet,
          (r) =>
              r.resultTrue('linkOnerror') &&
              !_truthy(r.result('badLinkLoaded')),
          detail: (r) => 'linkOnerror=${r.result('linkOnerror')} badLoaded=${r.result('badLinkLoaded')}',
        ),
      ],
    ),
    CompatCase(
      group: 'dynamic',
      id: 'document-write',
      title: 'document.write inserts markup and executes written scripts',
      fixture: 'b-document-write.html',
      checks: [
        baselineCheck(
          'document-write-markup',
          'document.write inserts markup into the rendered document',
          (r) =>
              r.hasText('written-by-document-write') &&
              r.hasText('second-write') &&
              r.hasText('before-write') &&
              r.hasText('after-write'),
          detail: (r) => 'text=${_clip(r.allText(), 180)}',
        ),
        pendingCheck(
          'document-write-script-executes',
          'document.write of a <script> executes it synchronously',
          'document.write inserted script execution + serialization',
          (r) =>
              r.resultTrue('wroteInlineScript') &&
              r.resultTrue('wroteMarker'),
          detail: (r) => 'wroteInlineScript=${r.result('wroteInlineScript')} wroteMarker=${r.result('wroteMarker')}',
        ),
      ],
    ),

    // -----------------------------------------------------------------------
    // C. Fetch/XHR, Web APIs, DOM, events, forms, observers
    // -----------------------------------------------------------------------
    CompatCase(
      group: 'webapi',
      id: 'fetch-xhr',
      title: 'fetch/XHR promises, JSON, POST, redirect, 404, cookies',
      fixture: 'c-fetch-xhr.html',
      maxPump: const Duration(milliseconds: 2200),
      checks: [
        baselineCheck(
          'fetch-json-promise',
          'fetch().then(r.json()) parses JSON and updates DOM/scene',
          (r) {
            final data = r.resultMap('fetchJson');
            final nested = data['nested'];
            final list = data['list'];
            return r.resultTrue('fetchPromise') &&
                r.resultString('fetchStatus') == '200' &&
                data['message'] == 'compat-ok' &&
                data['answer'] == 42 &&
                nested is Map &&
                nested['ok'] == true &&
                list is List &&
                list.join(',') == '1,2,3' &&
                r.resultString('fetchError').isEmpty &&
                r.hasText('fetch:compat-ok:42');
          },
          detail: (r) => 'json=${_fmtValue(r.result('fetchJson'))} error=${r.result('fetchError')} text=${_clip(r.allText(), 120)}',
        ),
        baselineCheck(
          'xhr-basic',
          'XMLHttpRequest GET delivers status, responseText and readyState 4',
          (r) =>
              r.resultString('xhrStatus') == '200' &&
              r.resultString('xhrText') == 'hello-compat' &&
              r.resultList('xhrReadyStates').contains('4') &&
              !_truthy(r.result('xhrError')),
          detail: (r) => 'status=${r.result('xhrStatus')} text=${r.resultString('xhrText')} states=${r.resultList('xhrReadyStates')}',
        ),
        baselineCheck(
          'fetch-post-json',
          'fetch POST sends JSON body and custom content-type header',
          (r) {
            final post = r.resultMap('fetchPost');
            final jsonBody = post['json'];
            final headers = post['headers'];
            return post['method'] == 'POST' &&
                jsonBody is Map &&
                jsonBody['hello'] == 'world' &&
                jsonBody['n'] == 7 &&
                headers is Map &&
                '${headers['content-type']}'.toLowerCase().contains('application/json');
          },
          detail: (r) => 'post=${_fmtValue(r.result('fetchPost'))}',
        ),
        baselineCheck(
          'fetch-follows-redirect',
          'fetch follows 302 redirect through PageLoader',
          (r) => r.resultMap('fetchRedirect')['message'] == 'compat-ok',
          detail: (r) => 'redirect=${_fmtValue(r.result('fetchRedirect'))} error=${r.result('fetchRedirectError')}',
        ),
        baselineCheck(
          'fetch-404-response',
          'fetch 404 resolves with ok=false and status=404',
          (r) {
            final nf = r.resultMap('fetchNotFound');
            return nf['ok'] == false && nf['status'] == 404;
          },
          detail: (r) => 'notFound=${_fmtValue(r.result('fetchNotFound'))}',
        ),
        baselineCheck(
          'fetch-cookie-roundtrip',
          'document.cookie value is sent on the next same-origin fetch',
          (r) => r.resultString('cookieEcho').contains('js_cookie=1'),
          detail: (r) => 'cookieEcho=${r.result('cookieEcho')} error=${r.result('cookieError')} jar=${_clip(r.cookieLines.replaceAll('\n', ' | '), 120)}',
        ),
        pendingCheck(
          'fetch-set-cookie-roundtrip',
          'Set-Cookie from fetch response is stored and sent on the next fetch',
          'Boa resolve_request sync overwrites host cookie jar captured from Set-Cookie',
          (r) => r.resultString('setCookieEcho').contains('server_cookie=1'),
          detail: (r) => 'setCookieEcho=${r.result('setCookieEcho')} error=${r.result('setCookieError')} jar=${_clip(r.cookieLines.replaceAll('\n', ' | '), 120)}',
        ),
      ],
    ),
    CompatCase(
      group: 'webapi',
      id: 'url-json-promise',
      title: 'URL/URLSearchParams, JSON parse/stringify, encoding, Promise/timer',
      fixture: 'c-web-apis.html',
      checks: [
        baselineCheck(
          'url-parsing',
          'URL absolute/relative resolution and component fields',
          (r) {
            final u = r.resultMap('url');
            return u['protocol'] == 'https:' &&
                u['hostname'] == 'example.test' &&
                u['port'] == '8443' &&
                u['pathname'] == '/a/b' &&
                u['search'] == '?x=1&y=two' &&
                u['hash'] == '#frag' &&
                '${u['origin']}'.contains('https://example.test') &&
                u['searchX'] == '1' &&
                u['relPath'] == '/other/path' &&
                u['relK'] == 'z' &&
                u['relExtra'] == '1' &&
                '${u['relHref']}'.contains('/other/path');
          },
          detail: (r) => 'url=${_fmtValue(r.result('url'))}',
        ),
        baselineCheck(
          'urlsearchparams',
          'URLSearchParams get/getAll/set/append/delete round-trip',
          (r) {
            final p = r.resultMap('params');
            return p['initialA'] == '1' &&
                p['allA'] == '1,3' &&
                p['b'] == 'two words' &&
                p['c'] == 'hello world' &&
                p['hasA'] == true &&
                p['hasZ'] == false &&
                p['reparsedB'] == 'two words' &&
                p['reparsedC'] == 'hello world' &&
                '${p['toString']}'.contains('b=') &&
                '${p['toString']}'.contains('c=');
          },
          detail: (r) => 'params=${_fmtValue(r.result('params'))}',
        ),
        pendingCheck(
          'urlsearchparams-form-encoding',
          'URLSearchParams.toString uses application/x-www-form-urlencoded "+" for spaces',
          'URLSearchParams.toString serializes spaces as %20 instead of +',
          (r) {
            final str = r.resultMap('params')['toString'] ?? '';
            return '$str'.contains('b=two+words') &&
                '$str'.contains('c=hello+world');
          },
          detail: (r) => 'toString=${r.resultMap('params')['toString']}',
        ),
        pendingCheck(
          'url-href-reflects-searchparams',
          'mutating URL.searchParams updates URL.href/search',
          'URL.href is not re-serialized after URL.searchParams set/append',
          (r) {
            final href = '${r.resultMap('url')['relHref'] ?? ''}';
            return href.contains('k=z') && href.contains('extra=1');
          },
          detail: (r) => 'relHref=${r.resultMap('url')['relHref']}',
        ),
        baselineCheck(
          'json-roundtrip',
          'JSON.parse/stringify round-trips nested objects/arrays',
          (r) {
            final j = r.resultMap('json');
            return j['n'] == 42 &&
                j['ok'] == true &&
                j['list'] == '1,2,3' &&
                j['name'] == 'Ada';
          },
          detail: (r) => 'json=${_fmtValue(r.result('json'))}',
        ),
        baselineCheck(
          'uri-encoding',
          'encodeURIComponent/decodeURIComponent handle reserved chars',
          (r) => r.resultString('encoding') == 'a%20b%26c%3Dd|a b&c',
          detail: (r) => 'encoding=${r.result('encoding')}',
        ),
        baselineCheck(
          'promise-chain-and-timer',
          'Promise.resolve().then chain and setTimeout callback both run',
          (r) => r.resultTrue('promiseChain') && r.resultTrue('timerFired'),
          detail: (r) => 'promiseChain=${r.result('promiseChain')} timerFired=${r.result('timerFired')}',
        ),
      ],
    ),
    CompatCase(
      group: 'webapi',
      id: 'dom-apis',
      title: 'closest, insertAdjacentHTML, replaceChildren, cloneNode, outerHTML',
      fixture: 'c-dom-apis.html',
      checks: [
        baselineCheck(
          'dom-matches-closest-contains',
          'matches()/closest()/contains() traverse and test the DOM',
          (r) =>
              r.resultString('matches') == 'true|true|false' &&
              r.resultString('closest') == 'true|true|true' &&
              r.resultString('contains') == 'true|false|true',
          detail: (r) => 'matches=${r.result('matches')} closest=${r.result('closest')} contains=${r.result('contains')}',
        ),
        baselineCheck(
          'dom-clone-node',
          'cloneNode(true/false) copies attrs/subtree independently',
          (r) {
            final c = r.resultMap('clone');
            final deepp1 = '${c['deepP1'] ?? ''}';
            return c['deepDifferent'] == true &&
                c['deepId'] == 'root' &&
                c['deepClass'] == 'a b' &&
                deepp1.contains('one') &&
                deepp1.contains('inner') &&
                c['deepP1Different'] == true &&
                c['shallowId'] == 'root' &&
                c['shallowData'] == '42' &&
                c['shallowHasP1'] == false &&
                c['originalP2'] == 'two' &&
                c['copyP2'] == 'changed-copy';
          },
          detail: (r) => 'clone=${_fmtValue(r.result('clone'))}',
        ),
        baselineCheck(
          'dom-outer-html',
          'outerHTML getter and setter replace the element in place',
          (r) {
            final o = r.resultMap('outer');
            return '${o['before'] ?? ''}'.contains('old') &&
                o['afterText'] == 'new' &&
                o['oldGone'] == true &&
                '${o['html'] ?? ''}'.contains('new');
          },
          detail: (r) => 'outer=${_fmtValue(r.result('outer'))}',
        ),
        baselineCheck(
          'dom-insert-adjacent-html',
          'insertAdjacentHTML supports beforebegin/afterbegin/beforeend/afterend',
          (r) {
            final a = r.resultMap('adjacent');
            final expected = '${'BB'}${'AB'}${'A'}${'BE'}${'AE'}';
            return a['text'] == expected &&
                a['anchorText'] == 'ABABE' &&
                a['bb'] == true &&
                a['ab'] == true &&
                a['be'] == true &&
                a['ae'] == true;
          },
          detail: (r) => 'adjacent=${_fmtValue(r.result('adjacent'))}',
        ),
        baselineCheck(
          'dom-replace-children',
          'replaceChildren removes old children and inserts new nodes/text',
          (r) {
            final rc = r.resultMap('replaceChildren');
            return rc['text'] == 'x' &&
                rc['oldGone'] == true &&
                rc['hasU'] == true;
          },
          detail: (r) => 'replaceChildren=${_fmtValue(r.result('replaceChildren'))}',
        ),
      ],
    ),
    CompatCase(
      group: 'webapi',
      id: 'events',
      title: 'capture/bubble propagation, once, preventDefault, CustomEvent, stopPropagation',
      fixture: 'c-events.html',
      checks: [
        baselineCheck(
          'event-capture-bubble-order',
          'capture outer -> capture inner -> target -> bubble inner -> bubble outer',
          (r) {
            final log = r.resultList('log');
            return _eqList(log, [
              'outer-capture:1',
              'inner-capture:1',
              'target:2:true:true',
              'inner-bubble:3',
              'outer-bubble:3',
            ]);
          },
          detail: (r) => 'log=${r.resultList('log')}',
        ),
        baselineCheck(
          'event-once-listener',
          'addEventListener({once:true}) fires at most once',
          (r) => r.result('once') == 1,
          detail: (r) => 'once=${r.result('once')}',
        ),
        baselineCheck(
          'event-prevent-default',
          'preventDefault sets defaultPrevented and dispatchEvent returns false',
          (r) => r.resultTrue('prevented') && r.result('dispatchReturn') == false,
          detail: (r) => 'prevented=${r.result('prevented')} dispatchReturn=${r.result('dispatchReturn')}',
        ),
        baselineCheck(
          'event-custom-detail',
          'CustomEvent detail propagates through bubbling dispatch',
          (r) => r.result('detail') == 42,
          detail: (r) => 'detail=${r.result('detail')}',
        ),
        baselineCheck(
          'event-stop-propagation',
          'stopPropagation halts bubble phase after target listener',
          (r) => _eqList(r.resultList('stopLog'), ['target']),
          detail: (r) => 'stopLog=${r.resultList('stopLog')}',
        ),
      ],
    ),
    CompatCase(
      group: 'webapi',
      id: 'forms',
      title: 'FormData entries/API, constraint validation, scene form controls',
      fixture: 'c-forms.html',
      checks: [
        baselineCheck(
          'formdata-from-form',
          'new FormData(form) collects text/email/checkbox/select/textarea values',
          (r) => r.resultString('formData') == 'Ada|ada@example.com|on|b|hello',
          detail: (r) => 'formData=${r.result('formData')}',
        ),
        baselineCheck(
          'formdata-api',
          'FormData append/set/get/getAll/has/delete behave per spec',
          (r) =>
              r.resultString('formDataApi') == '1|1,2,3|true|false' &&
              r.result('formDataAfterDelete') == false,
          detail: (r) => 'api=${r.result('formDataApi')} afterDelete=${r.result('formDataAfterDelete')}',
        ),
        baselineCheck(
          'constraint-validation',
          'required/customError/typeMismatch/checkValidity/reportValidity/invalid event',
          (r) =>
              r.resultString('initialValid') == 'true|true|true' &&
              r.resultString('emptyValidation') == 'false|true|false|1|true' &&
              r.resultString('customValidation') == 'false|true|custom-bad' &&
              r.resultString('emailInvalid') == 'false|true' &&
              r.resultString('agreeRequired') == 'false|true',
          detail: (r) => 'initial=${r.result('initialValid')} empty=${r.result('emptyValidation')} custom=${r.result('customValidation')} email=${r.result('emailInvalid')} agree=${r.result('agreeRequired')}',
        ),
        baselineCheck(
          'select-textarea-values',
          'select value/options and textarea value are scriptable',
          (r) =>
              r.resultString('selectValue') == 'b|a|2' &&
              r.resultString('textareaValue') == 'hello',
          detail: (r) => 'select=${r.result('selectValue')} textarea=${r.result('textareaValue')}',
        ),
        baselineCheck(
          'form-scene-controls',
          'layout emits input/select/button boxes with types, checked state and options',
          (r) {
            final inputs = r.boxesOfKind('input');
            final selects = r.boxesOfKind('select');
            final buttons = r.boxesOfKind('button');
            return inputs.any((b) => b.inputType == 'email') &&
                inputs.any((b) => b.inputType == 'checkbox' && b.checked) &&
                selects.isNotEmpty &&
                selects.first.options.length == 2 &&
                buttons.any((b) => (b.text ?? '').contains('Send'));
          },
          detail: (r) => 'kinds=${r.scene.boxes.map((b) => b.kind).toSet()} inputs=${r.boxesOfKind('input').map((b) => b.inputType).toList()} selects=${r.boxesOfKind('select').length}',
        ),
      ],
    ),
    CompatCase(
      group: 'webapi',
      id: 'observers',
      title: 'MutationObserver, ResizeObserver and IntersectionObserver basics',
      fixture: 'c-observers.html',
      maxPump: const Duration(milliseconds: 2200),
      checks: [
        baselineCheck(
          'observer-constructors',
          'MutationObserver/ResizeObserver/IntersectionObserver are exposed',
          (r) => r.resultString('observerTypes') == 'function|function|function',
          detail: (r) => 'types=${r.result('observerTypes')}',
        ),
        baselineCheck(
          'mutation-observer-delivery',
          'attribute + childList mutations are batched and delivered to callback',
          (r) {
            final types = r.resultList('mutationTypes');
            return r.resultTrue('mutationDelivered') &&
                types.contains('attributes') &&
                types.contains('childList') &&
                r.hasText('mut:') &&
                r.hasText('attributes') &&
                r.hasText('childList');
          },
          detail: (r) => 'delivered=${r.result('mutationDelivered')} types=${r.resultList('mutationTypes')} text=${_clip(r.allText(), 140)}',
        ),
        baselineCheck(
          'resize-observer-initial',
          'ResizeObserver reports initial contentRect for styled box',
          (r) {
            final entries = r.resultList('resizeLog');
            return entries.any((e) => e.contains('box:120x40:true'));
          },
          detail: (r) => 'resizeLog=${r.resultList('resizeLog')}',
        ),
        baselineCheck(
          'intersection-observer-initial',
          'IntersectionObserver reports visible target intersecting viewport',
          (r) {
            final entries = r.resultList('intersectionLog');
            return entries.any((e) => e.contains('visible:true:true:true'));
          },
          detail: (r) => 'intersectionLog=${r.resultList('intersectionLog')}',
        ),
        baselineCheck(
          'observer-cleanup-api',
          'disconnect/unobserve/takeRecords are callable',
          (r) => r.resultString('disconnectTypes') == 'function|function|function',
          detail: (r) => 'cleanup=${r.result('disconnectTypes')}',
        ),
      ],
    ),

    // -----------------------------------------------------------------------
    // D. CSS selectors / values / layout
    // -----------------------------------------------------------------------
    CompatCase(
      group: 'css',
      id: 'selectors',
      title: ':is/:where/:not/:has, attribute operators, structural and sibling selectors',
      fixture: 'd-css-selectors.html',
      checks: [
        baselineCheck(
          'css-is-where',
          ':is() colors both matches and :where() applies zero-specificity background',
          (r) {
            final a = r.boxByText('IS-A');
            final b = r.boxByText('IS-B');
            return a?.color == '#ff0000' &&
                b?.color == '#ff0000' &&
                r.hasBg('#00aa00');
          },
          detail: (r) => 'a=${r.boxByText('IS-A')?.color} b=${r.boxByText('IS-B')?.color} where=${r.hasBg('#00aa00')}',
        ),
        baselineCheck(
          'css-not-list',
          '.x:not(.skip) matches only the non-skip element',
          (r) =>
              r.hasBg('#0000ff') &&
              r.boxesWithBg('#0000ff') == 1 &&
              r.hasText('skip'),
          detail: (r) => 'count=${r.boxesWithBg('#0000ff')}',
        ),
        baselineCheck(
          'css-has',
          ':has(> .has-child) matches only the parent with the child',
          (r) =>
              r.hasBg('#aa0000') &&
              r.boxesWithBg('#aa0000') == 1,
          detail: (r) => 'count=${r.boxesWithBg('#aa0000')}',
        ),
        baselineCheck(
          'css-attribute-operators',
          '[attr=], ^=, \$=, *= selectors map to distinct backgrounds',
          (r) =>
              r.hasBg('#123456') &&
              r.hasBg('#234567') &&
              r.hasBg('#345678') &&
              r.hasBg('#456789'),
          detail: (r) => 'bgs=${r.scene.boxes.map((b) => b.bg).whereType<String>().toSet()}',
        ),
        baselineCheck(
          'css-structural-pseudos',
          ':first-child and :nth-child(2) target list items',
          (r) =>
              r.boxByText('FirstItem')?.color == '#008800' &&
              r.hasBg('#654321'),
          detail: (r) => 'firstColor=${r.boxByText('FirstItem')?.color} secondBg=${r.hasBg('#654321')}',
        ),
        baselineCheck(
          'css-sibling-combinators',
          'h1 + p and h1 ~ span style adjacent/general siblings',
          (r) =>
              r.boxByText('AdjacentParagraph')?.color == '#aa00aa' &&
              r.boxByText('SiblingSpan')?.color == '#00aaaa',
          detail: (r) => 'p=${r.boxByText('AdjacentParagraph')?.color} span=${r.boxByText('SiblingSpan')?.color}',
        ),
        baselineCheck(
          'css-root-custom-property',
          ':root custom property is read through var()',
          (r) => r.boxByText('RootVarText')?.color == '#556677',
          detail: (r) => 'color=${r.boxByText('RootVarText')?.color}',
        ),
      ],
    ),
    CompatCase(
      group: 'css',
      id: 'values',
      title: 'CSS var/calc/clamp/rem/%/aspect-ratio/media/logical props',
      fixture: 'd-css-values.html',
      checks: [
        baselineCheck(
          'css-vars-and-fallback',
          'var(--x) and var(--missing, fallback) resolve for colors/fonts/backgrounds',
          (r) {
            final card = r.boxByText('var card');
            return r.hasBg('#123456') &&
                r.hasBg('#abcdef') &&
                card?.color == '#223344';
          },
          detail: (r) => 'cardColor=${r.boxByText('var card')?.color} bgs=${r.scene.boxes.map((b) => b.bg).whereType<String>().toSet()}',
        ),
        pendingCheck(
          'css-var-fallback-border-radius',
          'border-radius: var(--missing, 7px) resolves the fallback radius',
          'var() fallback not expanded in border-radius shorthand/longhand',
          (r) {
            final card = r.boxByText('var card');
            return _near(card?.radius, 7);
          },
          detail: (r) => 'radius=${r.boxByText('var card')?.radius}',
        ),
        baselineCheck(
          'css-calc-px',
          'calc(100px + 20px) mixes absolute lengths = 120px',
          (r) => _near(r.boxByBg('#2a3b4c')?.w, 120, 1.0),
          detail: (r) => 'calcPx=${r.boxByBg('#2a3b4c')?.w}',
        ),
        pendingCheck(
          'css-calc-percent-consistency',
          'calc(50% + 20px) uses the same containing-block basis as width:50% + 20px',
          'percentage calc() basis (390*50%) differs from block width:50% (358*50%)',
          (r) {
            final half = r.boxByBg('#111111');
            final calc = r.boxByBg('#222222');
            return half != null &&
                calc != null &&
                _near(calc.w, half.w + 20, 1.5);
          },
          detail: (r) => 'half=${r.boxByBg('#111111')?.w} calc=${r.boxByBg('#222222')?.w}',
        ),
        baselineCheck(
          'css-clamp-and-rem',
          'clamp(100px,80vw,200px)=200px at 390 viewport and 2rem=32px',
          (r) => _near(r.boxByBg('#333333')?.w, 200, 1.0) &&
              _near(r.boxByBg('#444444')?.w, 32, 1.0),
          detail: (r) => 'clamp=${r.boxByBg('#333333')?.w} rem=${r.boxByBg('#444444')?.w}',
        ),
        baselineCheck(
          'css-percent-and-aspect-ratio',
          '25% width inside 300px parent = 75px; 160px @ 16/9 = 90px high',
          (r) {
            final pct = r.boxByBg('#555555');
            final ar = r.boxByBg('#666666');
            return _near(pct?.w, 75, 1.0) &&
                _near(ar?.w, 160, 1.0) &&
                _near(ar?.h, 90, 1.0);
          },
          detail: (r) => 'pct=${r.boxByBg('#555555')?.w} ar=${r.boxByBg('#666666')?.w}x${r.boxByBg('#666666')?.h}',
        ),
        baselineCheck(
          'css-colors-radius-opacity',
          'rgb()/hsl() normalize to hex, multi-corner radius and opacity emitted',
          (r) {
            final radiusBox = r.boxByBg('#777777');
            final opacityBox = r.boxByBg('#888888');
            final corners = radiusBox?.radiusCorners;
            return r.hasBg('#123456') &&
                r.hasBg('#008000') &&
                radiusBox != null &&
                corners != null &&
                corners.length == 4 &&
                _near(corners[0], 6) &&
                _near(corners[1], 8) &&
                _near(corners[2], 10) &&
                _near(corners[3], 12) &&
                opacityBox != null &&
                _near(opacityBox.opacity, 0.5, 0.01);
          },
          detail: (r) => 'hsl008000=${r.hasBg('#008000')} corners=${r.boxByBg('#777777')?.radiusCorners} opacity=${r.boxByBg('#888888')?.opacity}',
        ),
        baselineCheck(
          'css-transform',
          'transform translateX + rotate emits scene tf matrix',
          (r) {
            final tf = r.boxByBg('#999999')?.tf;
            return tf != null &&
                tf.length >= 4 &&
                (tf[1].abs() > 0.1 || tf[4].abs() > 1.0);
          },
          detail: (r) => 'tf=${r.boxByBg('#999999')?.tf}',
        ),
        baselineCheck(
          'css-media-query',
          '@media max-width matches 390px viewport; min-width:600px does not',
          (r) => r.hasBg('#0a0b0c') && !r.hasBg('#0d0e0f'),
          detail: (r) => 'match=${r.hasBg('#0a0b0c')} nonmatch=${r.hasBg('#0d0e0f')}',
        ),
        baselineCheck(
          'css-logical-properties',
          'margin-inline-start/padding-block apply logical spacing',
          (r) {
            final box = r.boxByBg('#1a2b3c');
            return box != null && box.x >= 23.0;
          },
          detail: (r) => 'x=${r.boxByBg('#1a2b3c')?.x}',
        ),
      ],
    ),
    CompatCase(
      group: 'css',
      id: 'flex-grid',
      title: 'Flexbox gap/order/column and Grid columns/span/repeat/fr',
      fixture: 'd-css-flex-grid.html',
      checks: [
        baselineCheck(
          'css-flex-row-gap-grow',
          'flex row gap positions items and flex:1 fills remaining width',
          (r) {
            final a = r.boxByBg('#111111');
            final b = r.boxByBg('#222222');
            final c = r.boxByBg('#333333');
            return a != null &&
                b != null &&
                c != null &&
                _near(b.x, a.x + a.w + 10, 1.0) &&
                _near(c.x, b.x + b.w + 10, 1.0) &&
                c.w > 100 &&
                _near(b.y, a.y, 0.5);
          },
          detail: (r) => 'a=${_boxSummary(r.boxByBg('#111111'))} b=${_boxSummary(r.boxByBg('#222222'))} c=${_boxSummary(r.boxByBg('#333333'))}',
        ),
        baselineCheck(
          'css-flex-order',
          'flex order -1/1/2 rearranges visual x positions',
          (r) {
            final o1 = r.boxByBg('#444444');
            final o2 = r.boxByBg('#555555');
            final o3 = r.boxByBg('#666666');
            return o1 != null &&
                o2 != null &&
                o3 != null &&
                o2.x < o3.x &&
                o3.x < o1.x;
          },
          detail: (r) => 'x=${r.boxByBg('#444444')?.x},${r.boxByBg('#555555')?.x},${r.boxByBg('#666666')?.x}',
        ),
        baselineCheck(
          'css-flex-column-gap',
          'flex-direction:column stacks items with row-gap',
          (r) {
            final a = r.boxByBg('#888888');
            final b = r.boxByBg('#999999');
            return a != null &&
                b != null &&
                _near(b.y, a.y + a.h + 5, 1.0) &&
                _near(a.x, b.x, 0.5);
          },
          detail: (r) => 'a=${_boxSummary(r.boxByBg('#888888'))} b=${_boxSummary(r.boxByBg('#999999'))}',
        ),
        baselineCheck(
          'css-grid-columns-span',
          'grid 100px 1fr gap 10px and grid-column:1/-1 full-width span',
          (r) {
            final g1 = r.boxByBg('#0b0c0d');
            final g2 = r.boxByBg('#1b1c1d');
            final span = r.boxByBg('#2b2c2d');
            return g1 != null &&
                g2 != null &&
                span != null &&
                _near(g1.w, 100, 1.0) &&
                _near(g2.x, g1.x + 110, 1.0) &&
                g2.w > 150 &&
                _near(g2.y, g1.y, 0.5) &&
                span.y > g1.y &&
                span.w >= 300;
          },
          detail: (r) => 'g1=${_boxSummary(r.boxByBg('#0b0c0d'))} g2=${_boxSummary(r.boxByBg('#1b1c1d'))} span=${_boxSummary(r.boxByBg('#2b2c2d'))}',
        ),
        baselineCheck(
          'css-grid-repeat-fr-wrap',
          'repeat(2,1fr) gap 8px in 208px gives 100px columns and wraps third cell',
          (r) {
            final cells = r.scene.boxes.where((b) => b.bg == '#3b3c3d').toList();
            return cells.length == 3 &&
                _near(cells[0].w, 100, 1.0) &&
                _near(cells[1].x, cells[0].x + cells[0].w + 8, 1.0) &&
                _near(cells[1].y, cells[0].y, 0.5) &&
                cells[2].y > cells[0].y &&
                _near(cells[2].x, cells[0].x, 1.0);
          },
          detail: (r) => 'cells=${r.scene.boxes.where((b) => b.bg == '#3b3c3d').map(_boxSummary).toList()}',
        ),
      ],
    ),

    // -----------------------------------------------------------------------
    // E. RTL/Bengali/Arabic + forms/accessibility
    // -----------------------------------------------------------------------
    CompatCase(
      group: 'intl',
      id: 'rtl-text',
      title: 'Arabic/Hebrew RTL, Bengali LTR, direction/alignment and font family',
      fixture: 'e-rtl-text.html',
      checks: [
        baselineCheck(
          'rtl-document-attrs-and-text',
          'dir attribute and Arabic/Bengali/Hebrew strings survive DOM + scene',
          (r) {
            final text = r.allText();
            return r.resultString('dir') == 'rtl' &&
                r.resultString('rtlText').contains('مرحبا') &&
                text.contains('مرحبا') &&
                text.contains('বাংলা') &&
                text.contains('שלום');
          },
          detail: (r) => 'dir=${r.result('dir')} text=${_clip(r.allText(), 160)}',
        ),
        pendingCheck(
          'html-root-dir-lang-attributes',
          'documentElement preserves <html lang/dir> attributes for inherited RTL',
          'html5ever arena conversion drops <html> root attributes (documentElement lang/dir null)',
          (r) =>
              r.resultString('htmlDir') == 'rtl' &&
              r.resultString('lang') == 'ar',
          detail: (r) => 'htmlDir=${r.result('htmlDir')} lang=${r.result('lang')}',
        ),
        baselineCheck(
          'rtl-direction-and-align',
          'dir=rtl sets direction rtl and resolves text-align:start to right; Bengali stays ltr/left',
          (r) {
            final ar = r.boxByText('مرحبا');
            final bn = r.boxByText('বাংলা');
            final auto = r.boxByText('العربية');
            final mixed = r.boxByText('Hello');
            return ar != null &&
                ar.direction == 'rtl' &&
                ar.align == 'right' &&
                bn != null &&
                bn.direction == 'ltr' &&
                bn.align == 'left' &&
                auto != null &&
                auto.direction == 'rtl' &&
                mixed != null &&
                mixed.direction == 'rtl';
          },
          detail: (r) => 'ar=${r.boxByText('مرحبا')?.direction}/${r.boxByText('مرحبا')?.align} bn=${r.boxByText('বাংলা')?.direction}/${r.boxByText('বাংলা')?.align} auto=${r.boxByText('العربية')?.direction} mixed=${r.boxByText('Hello')?.direction}',
        ),
        baselineCheck(
          'rtl-inherited-direction',
          'descendant of dir=rtl element inherits direction rtl',
          (r) {
            final child = r.boxByText('InheritedRtlChild');
            return child != null && child.direction == 'rtl';
          },
          detail: (r) => 'child=${r.boxByText('InheritedRtlChild')?.direction}',
        ),
        baselineCheck(
          'complex-script-font-family',
          'font-family values for Noto Naskh Arabic / Noto Sans Bengali reach scene boxes',
          (r) {
            final ar = r.boxByText('مرحبا')?.fontFamily ?? '';
            final bn = r.boxByText('বাংলা')?.fontFamily ?? '';
            return ar.contains('Noto Naskh Arabic') &&
                bn.contains('Noto Sans Bengali');
          },
          detail: (r) => 'ar=${r.boxByText('مرحبا')?.fontFamily} bn=${r.boxByText('বাংলা')?.fontFamily}',
        ),
      ],
    ),
    CompatCase(
      group: 'a11y',
      id: 'forms-sample',
      title: 'Accessible form labels/ARIA/alt text with typed scene controls',
      fixture: 'e-forms-a11y.html',
      checks: [
        baselineCheck(
          'a11y-dom-attributes',
          'label[for], aria-label/live, placeholder, alt, checked and disabled state in DOM',
          (r) {
            final inputs = r.resultString('inputs');
            return r.resultString('formAction') == '/submit' &&
                r.resultString('labelFor') == 'Email address' &&
                r.result('checked') == true &&
                r.resultString('headingText') == 'Accessibility Form' &&
                r.resultString('liveRole') == 'status' &&
                r.resultString('liveAria') == 'polite' &&
                r.resultString('alt') == 'Compat logo' &&
                r.resultString('placeholder') == 'you@example.com' &&
                inputs.contains('fullname:text:enabled:Full name') &&
                inputs.contains('email:email:enabled:') &&
                inputs.contains('subscribe:checkbox:enabled:') &&
                inputs.contains('role:select:enabled:') &&
                inputs.contains('send:submit:enabled:Send form') &&
                inputs.contains('help:button:disabled:Help');
          },
          detail: (r) => 'inputs=${r.result('inputs')} label=${r.result('labelFor')} live=${r.result('liveRole')}/${r.result('liveAria')} alt=${r.result('alt')}',
        ),
        baselineCheck(
          'a11y-scene-controls',
          'scene exposes labels, input types/placeholder/checked, select options, buttons and image alt',
          (r) {
            final inputs = r.boxesOfKind('input');
            final selects = r.boxesOfKind('select');
            final buttons = r.boxesOfKind('button');
            final images = r.boxesOfKind('image');
            final email = inputs.where((b) => b.inputType == 'email').toList();
            return r.hasText('Accessibility Form') &&
                r.hasText('Full name') &&
                r.hasText('Email address') &&
                r.hasText('Ready') &&
                email.isNotEmpty &&
                (email.first.placeholder.contains('you@example.com') ||
                    email.first.placeholder.contains('Email address')) &&
                inputs.any((b) => b.inputType == 'text') &&
                inputs.any((b) => b.inputType == 'checkbox' && b.checked) &&
                selects.isNotEmpty &&
                selects.first.options.length == 2 &&
                buttons.any((b) => (b.text ?? '').contains('Send')) &&
                images.any((b) => (b.alt ?? '').contains('Compat logo'));
          },
          detail: (r) => 'kinds=${r.scene.boxes.map((b) => b.kind).toSet()} inputs=${r.boxesOfKind('input').map((b) => '${b.inputType}:${b.placeholder}:${b.checked}').toList()} selects=${r.boxesOfKind('select').length} buttons=${r.boxesOfKind('button').map((b) => b.text).toList()} images=${r.boxesOfKind('image').map((b) => b.alt).toList()}',
        ),
      ],
    ),

    // -----------------------------------------------------------------------
    // Server endpoints: redirects + 404 error documents
    // -----------------------------------------------------------------------
    CompatCase(
      group: 'server',
      id: 'redirect-follow',
      title: 'PageLoader follows /redirect?to=... and updates final URL',
      fixture: 'e-rtl-text.html',
      pathOverride: '/redirect?to=%2Fe-rtl-text.html&code=302',
      checks: [
        baselineCheck(
          'server-redirect-follow',
          '302 redirect resolves to fixture finalUrl with status 200 and content',
          (r) =>
              r.pageStatus == 200 &&
              r.finalUrl.endsWith('/e-rtl-text.html') &&
              r.hasText('مرحبا'),
          detail: (r) => 'status=${r.pageStatus} finalUrl=${r.finalUrl} text=${_clip(r.allText(), 120)}',
        ),
      ],
    ),
    CompatCase(
      group: 'server',
      id: 'status-404-document',
      title: 'PageLoader renders server 404 HTML error body',
      fixture: '(server 404)',
      pathOverride: '/missing-compat-page',
      checks: [
        baselineCheck(
          'server-404-rendered',
          '404 status is preserved and custom error body title/heading render',
          (r) =>
              r.pageStatus == 404 &&
              r.pageTitle.contains('404') &&
              r.hasText('Not Found'),
          detail: (r) => 'status=${r.pageStatus} title=${r.pageTitle} text=${_clip(r.allText(), 120)}',
        ),
      ],
    ),
  ];
}

String _boxSummary(SceneBox? b) {
  if (b == null) return 'null';
  return '${b.x.toStringAsFixed(1)},${b.y.toStringAsFixed(1)},'
      '${b.w.toStringAsFixed(1)}x${b.h.toStringAsFixed(1)}';
}

// ---------------------------------------------------------------------------
// Selection / execution / reporting
// ---------------------------------------------------------------------------

bool matchesCompatPatterns(CompatCase testCase, List<String> patterns) {
  if (patterns.isEmpty) return true;
  final haystack = <String>[
    testCase.group,
    testCase.id,
    testCase.title,
    testCase.fixture,
    testCase.path,
    ...testCase.checks.map((c) => c.name),
  ].join(' ').toLowerCase();
  for (final raw in patterns) {
    for (final part in raw.split(',')) {
      final token = part.trim().toLowerCase();
      if (token.isEmpty) continue;
      if (haystack.contains(token)) return true;
    }
  }
  return false;
}

List<CompatCase> filterCompatCases(
  List<CompatCase> cases,
  List<String> patterns,
) =>
    cases.where((c) => matchesCompatPatterns(c, patterns)).toList();

Future<CompatSummary> runCompatSuite({
  List<CompatCase>? cases,
  List<String> onlyPatterns = const [],
  String? fixturesDir,
  bool verbose = false,
  bool printOutput = false,
  BrowserEngine? engine,
}) async {
  final allCases = cases ?? buildCompatCases();
  final selected = filterCompatCases(allCases, onlyPatterns);
  final sw = Stopwatch()..start();
  final out = printOutput ? stdout.writeln : (String _) {};
  final fixtures = Directory(resolveFixturesDir(fixturesDir));
  PageLoader.clearHttpCache(disk: false);
  final server = await CompatServer.start(fixturesDir: fixtures);
  BrowserEngine? owned;
  final activeEngine = engine ?? (owned = BrowserEngine.open());
  final results = <CompatCheckResult>[];
  final loadErrors = <String>[];
  var handledRequestCount = 0;
  try {
    if (printOutput) {
      out('COMPAT fixtures=${fixtures.path} cases=${selected.length}');
    }
    for (final testCase in selected) {
      final run = await runCompatCase(activeEngine, server, testCase);
      handledRequestCount += run.handledRequests.length;
      if (run.loadError != null) {
        loadErrors.add('${testCase.fullName}: ${run.loadError}');
      }
      if (printOutput && verbose) {
        out('CASE  ${testCase.fullName} (${testCase.path}) ${run.elapsedMs}ms '
            'pump=${run.pumpRounds} status=${run.pageStatus ?? '-'} '
            'title="${_clip(run.pageTitle, 50)}" '
            'boxes=${run.scene.boxes.length} '
            'requests=${run.handledRequests.length}');
        if (run.loadError != null) {
          out('      loadError=${_clip(run.loadError!, 240)}');
        }
        if (run.lastError.isNotEmpty) {
          out('      jsError=${_clip(run.lastError, 240)}');
        }
        if (run.logs.isNotEmpty) {
          out('      logs=${_clip(run.logs.map((e) => '$e').join(' | '), 240)}');
        }
        if (run.handledRequests.isNotEmpty) {
          out('      handled=${run.handledRequests.map((q) => '${q.method} ${q.status} ${_clip(q.url, 70)}').join('; ')}');
        }
        if (run.cookieLines.isNotEmpty) {
          out('      cookies=${_clip(run.cookieLines.replaceAll('\n', ' | '), 240)}');
        }
        if (run.dynamicAssetsResolved != 0 || run.dynamicAssetsFailed != 0) {
          out('      dynamicAssets=resolved:${run.dynamicAssetsResolved} failed:${run.dynamicAssetsFailed}');
        }
        if (run.results.isNotEmpty) {
          out('      results=${_clip(run.resultsRaw, 360)}');
        } else if (run.resultsParseError != null) {
          out('      resultsRaw=${_clip(run.resultsParseError!, 240)}');
        }
      }
      for (final check in testCase.checks) {
        final passed = _evalCheck(check, run);
        final detail = (passed && !verbose) ? '' : _checkDetail(check, run);
        results.add(CompatCheckResult(
          group: testCase.group,
          caseId: testCase.id,
          checkName: check.name,
          description: check.description,
          tier: check.tier,
          pendingReason: check.pendingReason,
          passed: passed,
          detail: detail,
        ));
        if (printOutput) {
          final tierSuffix = check.tier == CheckTier.pending
              ? (passed
                  ? '  [pending: passed]'
                  : '  [PENDING: ${check.pendingReason ?? 'expected future feature'}]')
              : '';
          out('${passed ? 'PASS' : 'FAIL'}  ${testCase.group}/${check.name}$tierSuffix');
          if (!passed) {
            out('      ${check.description}');
            if (detail.isNotEmpty) out('      $detail');
          } else if (verbose && detail.isNotEmpty) {
            out('      ${check.description} ($detail)');
          }
        }
      }
    }
  } finally {
    await server.close();
    owned?.dispose();
  }
  final summary = CompatSummary(
    results: results,
    loadErrors: loadErrors,
    elapsedMs: sw.elapsedMilliseconds,
    caseCount: selected.length,
    handledRequestCount: handledRequestCount,
  );
  if (printOutput) {
    out('SUMMARY cases=${summary.caseCount} checks=${results.length} '
        'passed=${summary.passedCount} failed=${summary.failedCount} '
        'baselineFailed=${summary.baselineFailedCount} '
        'pendingFailed=${summary.pendingFailedCount} '
        'pendingPassed=${summary.pendingPassedCount} '
        'loadErrors=${loadErrors.length} '
        'requests=${summary.handledRequestCount} '
        'elapsed=${summary.elapsedMs}ms');
    if (summary.baselineFailedCount == 0 && summary.pendingFailedCount > 0) {
      out('NOTE ${summary.pendingFailedCount} expected pending feature check(s) failed '
          '(see [PENDING] lines above; use --allow-pending to exit 0).');
    }
  }
  return summary;
}

void printCompatList(List<CompatCase> cases) {
  final selected = cases;
  for (final testCase in selected) {
    stdout.writeln('${testCase.fullName}  [${testCase.path}]  ${testCase.title}');
    for (final check in testCase.checks) {
      final tier = check.tier == CheckTier.pending
          ? 'PENDING (${check.pendingReason ?? 'future feature'})'
          : 'baseline';
      stdout.writeln('  - ${check.name} ($tier): ${check.description}');
    }
  }
  final checkCount = selected.fold<int>(0, (n, c) => n + c.checks.length);
  final pendingCount = selected.fold<int>(
      0, (n, c) => n + c.checks.where((k) => k.tier == CheckTier.pending).length);
  stdout.writeln('TOTAL cases=${selected.length} checks=$checkCount '
      'pendingChecks=$pendingCount');
}

Future<void> main(List<String> args) async {
  CompatOptions options;
  try {
    options = parseCompatArgs(args);
  } catch (e) {
    stderr.writeln('compat_suite: $e');
    stderr.writeln(compatUsage);
    exit(64);
  }
  if (options.help) {
    stdout.writeln(compatUsage);
    return;
  }
  final cases = buildCompatCases();
  if (options.list) {
    printCompatList(filterCompatCases(cases, options.onlyPatterns));
    return;
  }
  try {
    final summary = await runCompatSuite(
      cases: cases,
      onlyPatterns: options.onlyPatterns,
      fixturesDir: options.fixturesDir,
      verbose: options.verbose,
      printOutput: true,
    );
    final ok = options.requireAll
        ? summary.ok
        : (options.allowPending ? summary.okAllowingPending : summary.ok);
    exit(ok ? 0 : 1);
  } catch (e, st) {
    stderr.writeln('compat_suite fatal: $e');
    stderr.writeln(st);
    exit(2);
  }
}

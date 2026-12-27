// Live multi-site smoke test for the Rust engine + Flutter page loader.
// Usage (from app/):
//   WEBENGINE_LIB=../engine/target/release/libwebengine.so \
//     dart run tool/live_smoke.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../lib/engine/engine.dart';
import '../lib/net/dynamic_asset_loader.dart';
import '../lib/net/page_loader.dart';

const sites = <String>[
  'https://example.com/',
  'https://news.ycombinator.com/',
  'https://en.wikipedia.org/wiki/Web_browser',
  'https://github.com/',
  'https://www.google.com/',
  'https://www.bing.com/',
  'https://html.duckduckgo.com/html/?q=rust',
  'https://www.python.org/',
  'https://developer.mozilla.org/en-US/',
  'https://www.bbc.com/',
  'https://www.w3.org/',
  'https://www.rust-lang.org/',
  'https://nodejs.org/en',
  'https://lobste.rs/',
  'https://old.reddit.com/',
  'https://httpbin.org/html',
];

const Duration _pumpBudget = Duration(milliseconds: 2000);

String clip(String s, int max) =>
    s.length <= max ? s : '${s.substring(0, max)}…';

List<Map<String, dynamic>> _drainRequests(BrowserEngine engine) {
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

class _LivePumpResult {
  final int rounds;
  final int handledRequests;
  final int fetched;
  final int resolved;
  final int failed;

  const _LivePumpResult({
    required this.rounds,
    required this.handledRequests,
    required this.fetched,
    required this.resolved,
    required this.failed,
  });
}

/// Bounded fetch/timer/dynamic-asset pump mirroring the shell event loop so
/// JS-driven pages (login/SPA pages such as old.reddit) can load their
/// dynamically appended scripts/modules and initial API requests.
Future<_LivePumpResult> _pumpLiveRuntime({
  required BrowserEngine engine,
  required String baseUrl,
  DynamicAssetLoader? dynamicLoader,
  Duration budget = _pumpBudget,
}) async {
  final sw = Stopwatch()..start();
  var rounds = 0;
  var idleRounds = 0;
  var handled = 0;
  while (rounds < 64 &&
      (rounds < 2 || sw.elapsedMilliseconds < budget.inMilliseconds)) {
    rounds++;
    var worked = false;

    if (dynamicLoader != null && !dynamicLoader.isDisposed) {
      final before = dynamicLoader.resolved + dynamicLoader.failed;
      try {
        await dynamicLoader.pump();
      } catch (_) {
        // Dynamic asset failures are reported by the loader stats.
      }
      if (dynamicLoader.resolved + dynamicLoader.failed > before) {
        worked = true;
      }
    }

    final requests = _drainRequests(engine);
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
        final remaining = budget.inMilliseconds - sw.elapsedMilliseconds;
        if (remaining <= 0) {
          engine.jsResolveRequest(id, 0, '',
              error: 'live smoke pump budget exceeded');
          handled++;
          continue;
        }
        final resolved = _resolveRequestUrl(baseUrl, rawUrl);
        final timeoutMs = remaining < 4000 ? remaining : 4000;
        try {
          final res = await PageLoader.send(
            engine,
            resolved,
            method: method,
            body: (method == 'GET' || method == 'HEAD') ? null : body,
            headers: headers,
          ).timeout(Duration(milliseconds: timeoutMs));
          engine.jsResolveRequest(id, res.status, res.body);
        } catch (e) {
          engine.jsResolveRequest(id, 0, '', error: '$e');
        }
        handled++;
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
      final wait = nextMs.ceil().clamp(1, 200).toInt();
      final remaining = budget.inMilliseconds - sw.elapsedMilliseconds;
      if (remaining > 0) {
        final delay = wait > remaining ? remaining : wait;
        await Future<void>.delayed(Duration(milliseconds: delay));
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
  return _LivePumpResult(
    rounds: rounds,
    handledRequests: handled,
    fetched: dynamicLoader?.fetched ?? 0,
    resolved: dynamicLoader?.resolved ?? 0,
    failed: dynamicLoader?.failed ?? 0,
  );
}

Future<void> main() async {
  final engine = BrowserEngine.open();
  engine.setViewport(390, 844);
  var failures = 0;
  final sw = Stopwatch()..start();
  try {
    for (final url in sites) {
      final t0 = Stopwatch()..start();
      DynamicAssetLoader? dynamicLoader;
      try {
        final page = await PageLoader.fetch(engine, url).timeout(
          const Duration(seconds: 25),
          onTimeout: () => throw TimeoutException('fetch timeout'),
        );
        final fetchMs = t0.elapsedMilliseconds;
        engine.clearStylesheets();
        engine.clearModules();
        for (final entry in page.modules.entries) {
          engine.addModule(entry.key, entry.value);
        }
        if (page.css.isNotEmpty) engine.addStylesheet(page.css);
        engine.setUrl(page.finalUrl);
        final l0 = Stopwatch()..start();
        var scene = engine.loadHtml(page.html);
        final layoutMs = l0.elapsedMilliseconds;
        final baseUrl = page.baseUrl.isNotEmpty ? page.baseUrl : page.finalUrl;
        if (engine.supportsDynamicAssets) {
          dynamicLoader = DynamicAssetLoader(
            engine: engine,
            pageUrl: baseUrl,
            pollInterval: const Duration(hours: 1),
          );
          dynamicLoader.start(timer: false);
        }
        final pumpResult = await _pumpLiveRuntime(
          engine: engine,
          baseUrl: baseUrl,
          dynamicLoader: dynamicLoader,
        );
        if (pumpResult.resolved > 0 || pumpResult.handledRequests > 0) {
          try {
            scene = engine.sceneJson();
          } catch (_) {
            // Keep the post-load scene snapshot if relayout JSON is unavailable.
          }
        }
        final textBoxes = scene.boxes
            .where((b) => b.kind == 'text' && (b.text ?? '').trim().isNotEmpty)
            .length;
        final images = scene.boxes.where((b) => b.kind == 'image').length;
        final links =
            scene.boxes.where((b) => b.kind == 'text' && b.href != null).length;
        final err = engine.jsLastError();
        stdout.writeln('OK   ${url.padRight(48)} status=${page.statusCode} '
            'fetch=${fetchMs}ms layout=${layoutMs}ms '
            'pump=${pumpResult.rounds} dyn=${pumpResult.resolved}/${pumpResult.failed} '
            'req=${pumpResult.handledRequests} '
            'html=${page.html.length} css=${page.css.length} '
            'boxes=${scene.boxes.length} text=$textBoxes links=$links img=$images '
            'h=${scene.height.toStringAsFixed(0)} '
            'title="${clip(page.title, 34)}"${err.isEmpty ? '' : ' jsErr="${clip(err, 60)}"'}');
      } catch (e) {
        failures++;
        stdout
            .writeln('FAIL ${url.padRight(48)} ${t0.elapsedMilliseconds}ms $e');
      } finally {
        try {
          dynamicLoader?.dispose();
        } catch (_) {
          // Best-effort cleanup.
        }
      }
    }
    stdout.writeln(
        'SUMMARY sites=${sites.length} failures=$failures total=${sw.elapsedMilliseconds}ms');
  } finally {
    try {
      engine.dispose();
    } catch (_) {
      // Best-effort cleanup.
    }
    try {
      PageLoader.closeHttpClients();
    } catch (_) {}
    try {
      PageLoader.clearHttpCache();
    } catch (_) {}
    try {
      PageLoader.clearSecurityState();
    } catch (_) {}
  }
  exit(failures == 0 ? 0 : 1);
}

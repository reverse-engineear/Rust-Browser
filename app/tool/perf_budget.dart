// Performance / memory budget tool for the Rust engine + Dart page loader.
//
// Usage (from app/):
//   WEBENGINE_LIB=../engine/target/debug/libwebengine.so \
//     dart run tool/perf_budget.dart
//
// Loads synthetic large HTML/CSS/JS generated in memory (default 500 nodes +
// 200 CSS rules) plus the deterministic screenshot fixture, and optionally
// fetches a couple of pages from a local loopback HTTP server through
// PageLoader. Budgets are configurable via environment variables; any
// violation prints FAIL and exits non-zero.
//
// Environment:
//   WEBENGINE_LIB               path to libwebengine.so (used by engineLibrary)
//   PERF_NODES                  synthetic DOM elements      (default 500)
//   PERF_RULES                  synthetic CSS rules         (default 200)
//   PERF_REPEAT_RUNS            repeated layout iterations  (default 5)
//   PERF_HTTP_NODES             HTTP page DOM elements      (default 150)
//   PERF_HTTP_RULES             HTTP page CSS rules         (default 80)
//   PERF_SKIP_HTTP=1            skip local HTTP server tests
//   PERF_FIXTURE=path           override fixture HTML path
//   PERF_MAX_LAYOUT_MS          single load+layout budget   (default 1500)
//   PERF_MAX_AVG_LAYOUT_MS      repeated layout average     (default 1200)
//   PERF_MAX_FETCH_MS           PageLoader.fetch budget     (default 3000)
//   PERF_MAX_HTML_BYTES         max HTML input bytes        (default 2097152)
//   PERF_MAX_CSS_BYTES          max CSS input bytes         (default 1048576)
//   PERF_MAX_SCENE_JSON_BYTES   max scene JSON output bytes (default 4194304)
//   PERF_MAX_BOXES              max scene box count         (default 10000)
//   PERF_MIN_BOXES              min scene box count         (default 50)
//   PERF_MAX_RSS_MB             max process RSS (MiB)       (default 512)
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/engine/engine.dart';
import '../lib/net/page_loader.dart';

int _envInt(String name, int fallback) {
  final raw = Platform.environment[name];
  if (raw == null || raw.trim().isEmpty) return fallback;
  final parsed = int.tryParse(raw.trim());
  if (parsed == null) {
    stderr.writeln('WARN ignoring non-integer $name="$raw" (using $fallback)');
    return fallback;
  }
  return parsed;
}

bool _envFlag(String name) {
  final raw = (Platform.environment[name] ?? '').trim().toLowerCase();
  return raw == '1' || raw == 'true' || raw == 'yes';
}

void _log(String line) => stdout.writeln(line);

// ---------------------------------------------------------------------------
// Budget accounting
// ---------------------------------------------------------------------------

class Budgets {
  int passed = 0;
  int failed = 0;

  void check(String name, num value, num max, String unit, {String? note}) {
    final ok = value <= max;
    final suffix = note == null || note.isEmpty ? '' : ' ($note)';
    final verdict = ok ? 'PASS' : 'FAIL';
    _log('$verdict $name: $value $unit <= $max $unit$suffix');
    if (ok) {
      passed++;
    } else {
      failed++;
    }
  }

  void checkMin(String name, num value, num min, String unit) {
    final ok = value >= min;
    final verdict = ok ? 'PASS' : 'FAIL';
    _log('$verdict $name: $value $unit >= $min $unit');
    if (ok) {
      passed++;
    } else {
      failed++;
    }
  }

  void info(String name, Object value, [String unit = '']) {
    _log('INFO $name: $value${unit.isEmpty ? '' : ' $unit'}');
  }
}

// ---------------------------------------------------------------------------
// Synthetic workload generation (deterministic, no external crates/packages)
// ---------------------------------------------------------------------------

String _hexColor(int i) {
  const palette = ['#0b57d0', '#1f883d', '#d1242f', '#6639ba', '#9a6700', '#1b2430'];
  return palette[i % palette.length];
}

String generateCss(int rules) {
  final sb = StringBuffer();
  sb.writeln('body { background-color: #ffffff; color: #1f2328; margin: 0; }');
  sb.writeln('h1 { font-size: 26px; margin: 0 0 8px 0; }');
  sb.writeln('.card { padding: 10px; border: 1px solid #d0d7de; border-radius: 8px; '
      'background-color: #f6f8fa; }');
  sb.writeln('.grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; }');
  sb.writeln('.row { display: flex; gap: 8px; align-items: center; }');
  for (var i = 0; i < rules; i++) {
    final color = _hexColor(i);
    switch (i % 8) {
      case 0:
        sb.writeln('.c$i { color: $color; font-size: ${12 + (i % 8)}px; '
            'margin: ${i % 6}px; padding: ${2 + (i % 5)}px; }');
        break;
      case 1:
        sb.writeln('.c$i { background-color: $color; border-radius: ${i % 12}px; '
            'border: 1px solid ${_hexColor(i + 1)}; }');
        break;
      case 2:
        sb.writeln('.c$i > span { color: $color; font-weight: bold; }');
        break;
      case 3:
        sb.writeln('.c$i:hover { background-color: ${_hexColor(i + 2)}; opacity: 0.9; }');
        break;
      case 4:
        sb.writeln('.c$i { display: grid; grid-template-columns: repeat(2, 1fr); '
            'gap: ${i % 7}px; }');
        break;
      case 5:
        sb.writeln('.c$i { display: flex; flex-direction: row; gap: ${i % 5}px; '
            'padding: ${i % 9}px; }');
        break;
      case 6:
        sb.writeln('@media (min-width: 320px) { .c$i { color: $color; } }');
        break;
      default:
        sb.writeln('.c$i { width: calc(100% - ${i % 13}px); '
            'min-height: ${18 + (i % 20)}px; }');
    }
  }
  for (var k = 0; k < 4; k++) {
    sb.writeln('@keyframes perfFade$k { from { opacity: 0; transform: translateY(4px); } '
        'to { opacity: 1; } }');
    sb.writeln('.anim$k { animation: perfFade$k 1s ease infinite; }');
  }
  return sb.toString();
}

String generateJs(int scripts) {
  if (scripts <= 0) return '';
  final sb = StringBuffer();
  sb.writeln("document.addEventListener('DOMContentLoaded', function () {");
  sb.writeln("  const first = document.querySelector('.c0');");
  sb.writeln("  if (first) first.setAttribute('data-perf', '1');");
  sb.writeln('  const cards = document.querySelectorAll(".card");');
  sb.writeln(r'  if (cards && cards.length) { cards[0].title = `cards=${cards.length}`; }');
  sb.writeln('});');
  for (var i = 1; i < scripts; i++) {
    // Modern syntax (template literal) exercises the Boa fallback path.
    sb.writeln('const perfFlag$i = `p$i-${i + 1}`;');
  }
  return sb.toString();
}

/// Builds a synthetic page with roughly [nodes] DOM elements and [rules] CSS
/// rules. Returns (html, css). The HTML has no external resources.
({String html, String css}) generateSyntheticPage({
  required int nodes,
  required int rules,
  int scripts = 8,
}) {
  final css = generateCss(rules);
  final js = generateJs(scripts);
  final sb = StringBuffer();
  sb.writeln('<!doctype html>');
  sb.writeln('<html><head><meta charset="utf-8"><title>Perf Budget Synthetic</title>');
  sb.writeln('<style>');
  sb.writeln('.hero { padding: 16px; background-color: #dbeafe; text-align: center; }');
  sb.writeln('</style></head><body>');
  sb.writeln('<header class="row"><span class="c0">Perf Budget</span>'
      '<span class="c1">Synthetic workload</span></header>');
  sb.writeln('<div class="hero"><h1>Performance Budget Fixture</h1>'
      '<p>Deterministic synthetic DOM + CSS + JS.</p></div>');
  sb.writeln('<main class="grid" id="main">');

  var produced = 0;
  var i = 0;
  while (produced < nodes) {
    final cls = 'card c${i % (rules == 0 ? 1 : rules)}';
    if (i % 4 == 0) {
      // A flex/grid card with 3 elements.
      sb.writeln('<div class="$cls"><span class="label">Card $i</span>'
          '<p>Row content for synthetic node $i with some longer text to wrap '
          'across the layout width.</p></div>');
      produced += 3;
    } else if (i % 17 == 0) {
      sb.writeln('<div class="row"><button class="c${i % (rules == 0 ? 1 : rules)}">Action $i</button>'
          '<input type="text" name="q$i" value="v$i" placeholder="search">'
          '<a href="https://example.test/item/$i">link $i</a></div>');
      produced += 3;
    } else if (i % 23 == 0) {
      sb.writeln('<ul class="c${i % (rules == 0 ? 1 : rules)}">'
          '<li>Item A $i</li><li>Item B $i</li></ul>');
      produced += 3;
    } else if (i % 29 == 0) {
      sb.writeln('<div class="c${i % (rules == 0 ? 1 : rules)}">'
          '<svg width="24" height="24" viewBox="0 0 16 16">'
          '<path fill="currentColor" d="M0 0h16v16H0z"/></svg>'
          '<span>SVG $i</span></div>');
      produced += 3;
    } else {
      final tag = i % 3 == 0 ? 'section' : (i % 3 == 1 ? 'div' : 'p');
      sb.writeln('<$tag class="$cls" id="node$i">Node $i '
          '\u2014 synthetic layout content ${i % 97}.</$tag>');
      produced += 1;
    }
    i++;
  }
  sb.writeln('</main>');
  if (js.isNotEmpty) {
    sb.writeln('<script>');
    sb.writeln(js);
    sb.writeln('</script>');
  }
  sb.writeln('</body></html>');
  return (html: sb.toString(), css: css);
}

// ---------------------------------------------------------------------------
// Scene JSON size estimation
// ---------------------------------------------------------------------------
//
// BrowserEngine exposes the parsed EngineScene, not the raw JSON string, so we
// re-encode the scene fields to get a stable, comparable byte size. This
// closely tracks the Rust `Scene::to_json` output for budget regression
// purposes without touching the shared Dart bindings.

int estimatedSceneJsonBytes(EngineScene scene) {
  final boxes = <Map<String, dynamic>>[];
  for (final b in scene.boxes) {
    final m = <String, dynamic>{
      'id': b.id,
      'domId': b.domId,
      'x': b.x,
      'y': b.y,
      'w': b.w,
      'h': b.h,
      'kind': b.kind,
    };
    if (b.opacity < 0.999) m['opacity'] = b.opacity;
    if (b.fixed) m['fixed'] = true;
    if (b.sticky) {
      m['sticky'] = true;
      m['stickyTop'] = b.stickyTop;
      m['stickyBottom'] = b.stickyBottom;
    }
    if (b.animation != null) m['animation'] = b.animation;
    if (b.filter != null) m['filter'] = b.filter;
    if (b.clipPath != null) m['clipPath'] = b.clipPath;
    if (b.tf != null) m['tf'] = b.tf;
    if (b.zIndex != 0) m['z'] = b.zIndex;
    if (b.text != null) m['text'] = b.text;
    if (b.fontSize != 16.0) m['fontSize'] = b.fontSize;
    if (b.bold) m['bold'] = true;
    if (b.color != null) m['color'] = b.color;
    if (b.bg != null) m['bg'] = b.bg;
    if (b.align != 'left') m['align'] = b.align;
    if (b.gradient != null) m['gradient'] = b.gradient;
    if (b.radius != 0.0) m['radius'] = b.radius;
    if (b.border != null) m['border'] = b.border;
    if (b.borderWidth != 0.0) m['borderWidth'] = b.borderWidth;
    if (b.shadow) m['shadow'] = true;
    if (b.src != null) m['src'] = b.src;
    if (b.alt != null) m['alt'] = b.alt;
    if (b.href != null) m['href'] = b.href;
    if (b.nowrap) m['nowrap'] = true;
    if (b.italic) m['italic'] = true;
    if (b.underline) m['underline'] = true;
    if (b.strike) m['strike'] = true;
    if (b.kind == 'input' || b.kind == 'button') {
      m['inputType'] = b.inputType;
      m['value'] = b.value;
      m['placeholder'] = b.placeholder;
      m['checked'] = b.checked;
      m['disabled'] = b.disabled;
      m['buttonType'] = b.buttonType;
    }
    if (b.options.isNotEmpty) {
      m['options'] = b.options.map((o) => {'value': o.value, 'label': o.label}).toList();
    }
    if (b.kind == 'svg') {
      m['viewBox'] = b.viewBox;
      m['shapes'] = b.svgShapes;
    }
    if (b.canvasCommands.isNotEmpty) m['commands'] = b.canvasCommands;
    boxes.add(m);
  }
  return utf8.encode(jsonEncode({
    'width': scene.width,
    'height': scene.height,
    'background': scene.background,
    'boxes': boxes,
  })).length;
}

// ---------------------------------------------------------------------------
// Benchmarks
// ---------------------------------------------------------------------------

class EngineMeasurement {
  final int layoutMs;
  final int boxes;
  final int sceneJsonBytes;
  final double height;
  final String jsError;
  final int htmlBytes;

  const EngineMeasurement({
    required this.layoutMs,
    required this.boxes,
    required this.sceneJsonBytes,
    required this.height,
    required this.jsError,
    required this.htmlBytes,
  });
}

EngineMeasurement loadAndMeasure(
  BrowserEngine engine,
  String html, {
  String css = '',
  String url = 'https://perf.test/synthetic',
  double width = 390,
  double height = 844,
}) {
  engine.setUrl(url);
  engine.clearStylesheets();
  if (css.isNotEmpty) {
    // Add the stylesheet before timing: addStylesheet may re-layout whatever
    // document was loaded previously (e.g. the fixture). The layout of the
    // target page re-parses inline + extra CSS inside engine_load_html.
    engine.addStylesheet(css);
  }
  final sw = Stopwatch()..start();
  final scene = engine.loadHtml(html);
  sw.stop();
  final jsErr = engine.jsLastError();
  return EngineMeasurement(
    layoutMs: sw.elapsedMilliseconds,
    boxes: scene.boxes.length,
    sceneJsonBytes: estimatedSceneJsonBytes(scene),
    height: scene.height,
    jsError: jsErr,
    htmlBytes: utf8.encode(html).length,
  );
}

Future<void> benchmarkLocalHttp(
  Budgets budgets,
  BrowserEngine engine, {
  required int maxLayoutMs,
  required int maxFetchMs,
  required int maxHtmlBytes,
  required int maxCssBytes,
  required int maxSceneBytes,
  required int maxBoxes,
  required int minBoxes,
  required int nodes,
  required int rules,
}) async {
  final page = generateSyntheticPage(nodes: nodes, rules: rules, scripts: 4);
  final htmlBytes = utf8.encode(page.html).length;
  final cssBytes = utf8.encode(page.css).length;

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  server.listen((req) async {
    final path = req.uri.path;
    if (path == '/index.html' || path == '/') {
      // Link an external stylesheet + script so the loader pipeline runs.
      final html = page.html.replaceFirst(
        '</head>',
        '<link rel="stylesheet" href="/style.css"></head>',
      ).replaceFirst(
        '<script>',
        '<script src="/app.js"></script><script>',
      );
      req.response.headers.contentType = ContentType('text', 'html', charset: 'utf-8');
      req.response.headers.set('cache-control', 'no-store');
      req.response.write(html);
    } else if (path == '/style.css') {
      req.response.headers.contentType = ContentType('text', 'css', charset: 'utf-8');
      req.response.headers.set('cache-control', 'no-store');
      req.response.write(page.css);
    } else if (path == '/app.js') {
      req.response.headers.contentType =
          ContentType('application', 'javascript', charset: 'utf-8');
      req.response.headers.set('cache-control', 'no-store');
      req.response.write(
          "document.addEventListener('DOMContentLoaded', () => { "
          "const m = document.getElementById('main'); "
          "if (m) m.setAttribute('data-http', `loaded`); });");
    } else {
      req.response.statusCode = 404;
      req.response.write('not found');
    }
    await req.response.close();
  });

  try {
    PageLoader.clearHttpCache(disk: false);
    PageLoader.clearSecurityState();
    engine.setViewport(390, 844);
    final sw = Stopwatch()..start();
    final loaded = await PageLoader.fetch(engine, 'http://127.0.0.1:$port/index.html')
        .timeout(const Duration(seconds: 20));
    sw.stop();
    final fetchMs = sw.elapsedMilliseconds;
    final m = loadAndMeasure(
      engine,
      loaded.html,
      css: loaded.css,
      url: loaded.finalUrl,
    );
    budgets.check('http_fetch_ms', fetchMs, maxFetchMs, 'ms',
        note: 'local loopback page');
    budgets.check('http_layout_ms', m.layoutMs, maxLayoutMs, 'ms',
        note: 'PageLoader + engine load');
    budgets.check('http_html_bytes', m.htmlBytes, maxHtmlBytes, 'B');
    budgets.check('http_css_bytes', utf8.encode(loaded.css).length, maxCssBytes, 'B');
    budgets.check('http_scene_json_bytes', m.sceneJsonBytes, maxSceneBytes, 'B');
    budgets.check('http_boxes', m.boxes, maxBoxes, 'boxes');
    budgets.checkMin('http_min_boxes', m.boxes, minBoxes, 'boxes');
    if (loaded.css.contains('.c0')) {
      budgets.passed++;
      _log('PASS http_loader_collected_css: external CSS fetched into page.css '
          '(${loaded.css.length} chars)');
    } else {
      budgets.failed++;
      _log('FAIL http_loader_collected_css: PageLoader did not collect /style.css');
    }
    if (!loaded.html.contains('/app.js')) {
      budgets.passed++;
      _log('PASS http_loader_inlined_js: external script inlined by PageLoader');
    } else {
      budgets.failed++;
      _log('FAIL http_loader_inlined_js: external script src still present');
    }
    if (m.jsError.isNotEmpty) {
      budgets.info('http_js_last_error', m.jsError.split('\n').first);
    }
    budgets.info('http_fixture_bytes', htmlBytes);
    budgets.info('http_style_bytes', cssBytes);
  } finally {
    await server.close(force: true);
  }
}

Future<int> run() async {
  final budgets = Budgets();
  final maxLayoutMs = _envInt('PERF_MAX_LAYOUT_MS', 1500);
  final maxAvgLayoutMs = _envInt('PERF_MAX_AVG_LAYOUT_MS', 1200);
  final maxFetchMs = _envInt('PERF_MAX_FETCH_MS', 3000);
  final maxHtmlBytes = _envInt('PERF_MAX_HTML_BYTES', 2 * 1024 * 1024);
  final maxCssBytes = _envInt('PERF_MAX_CSS_BYTES', 1 * 1024 * 1024);
  final maxSceneBytes = _envInt('PERF_MAX_SCENE_JSON_BYTES', 4 * 1024 * 1024);
  final maxBoxes = _envInt('PERF_MAX_BOXES', 10000);
  final minBoxes = _envInt('PERF_MIN_BOXES', 50);
  final maxRssMb = _envInt('PERF_MAX_RSS_MB', 512);
  final nodes = _envInt('PERF_NODES', 500);
  final rules = _envInt('PERF_RULES', 200);
  final repeatRuns = _envInt('PERF_REPEAT_RUNS', 5);
  final httpNodes = _envInt('PERF_HTTP_NODES', 150);
  final httpRules = _envInt('PERF_HTTP_RULES', 80);

  _log('== perf_budget: engine=${Platform.environment['WEBENGINE_LIB'] ?? '(default search)'} '
      'nodes=$nodes rules=$rules repeat=$repeatRuns ==');

  final page = generateSyntheticPage(nodes: nodes, rules: rules);
  final htmlBytes = utf8.encode(page.html).length;
  final cssBytes = utf8.encode(page.css).length;
  _log('INFO synthetic_input: html=$htmlBytes B css=$cssBytes B');

  final tempCache = Directory.systemTemp.createTempSync('rb_perf_cache_');
  PageLoader.httpCacheDirOverride = tempCache.path;
  final engine = BrowserEngine.open();
  try {
    engine.setViewport(390, 844);
    engine.setUrl('https://perf.test/synthetic');

    // 1. Synthetic large HTML/CSS/JS: add stylesheet + load/layout/JS.
    final sw = Stopwatch()..start();
    engine.clearStylesheets();
    engine.addStylesheet(page.css);
    final scene = engine.loadHtml(page.html);
    sw.stop();
    final initialMs = sw.elapsedMilliseconds;
    final jsErr = engine.jsLastError();
    final sceneBytes = estimatedSceneJsonBytes(scene);
    _log('INFO synthetic_result: load_layout=${initialMs}ms boxes=${scene.boxes.length} '
        'scene_json~=${sceneBytes}B height=${scene.height.toStringAsFixed(1)} '
        'js_error=${jsErr.isEmpty ? 'none' : jsonEncode(jsErr.split('\n').first)}');

    budgets.check('synthetic_layout_ms', initialMs, maxLayoutMs, 'ms');
    budgets.check('synthetic_html_bytes', htmlBytes, maxHtmlBytes, 'B');
    budgets.check('synthetic_css_bytes', cssBytes, maxCssBytes, 'B');
    budgets.check('synthetic_scene_json_bytes', sceneBytes, maxSceneBytes, 'B',
        note: 'estimated from parsed scene');
    budgets.check('synthetic_boxes', scene.boxes.length, maxBoxes, 'boxes');
    budgets.checkMin('synthetic_min_boxes', scene.boxes.length, minBoxes, 'boxes');

    // 2. Repeated layout of the same large DOM/CSS (warm cache / no one-off
    //    engine open cost).
    final runs = <int>[];
    var lastBoxes = scene.boxes.length;
    var lastSceneBytes = sceneBytes;
    for (var r = 0; r < repeatRuns; r++) {
      final t = Stopwatch()..start();
      final s = engine.loadHtml(page.html);
      t.stop();
      runs.add(t.elapsedMilliseconds);
      lastBoxes = s.boxes.length;
      lastSceneBytes = estimatedSceneJsonBytes(s);
    }
    final totalRepeat = runs.fold<int>(0, (a, b) => a + b);
    final avgMs = runs.isEmpty ? 0.0 : totalRepeat / runs.length;
    budgets.info('repeat_layout_ms', runs.join(','));
    budgets.check('repeat_avg_layout_ms', avgMs.round(), maxAvgLayoutMs, 'ms',
        note: 'avg of ${runs.length} runs; last boxes=$lastBoxes '
            'scene~=${lastSceneBytes}B');

    // 3. Small deterministic local fixture (exercises flex/grid/SVG/forms).
    final fixturePath = Platform.environment['PERF_FIXTURE'] ??
        File.fromUri(Platform.script).parent.parent.parent.path +
            '/testdata/screenshots/fixture.html';
    final fixtureFile = File(fixturePath);
    if (fixtureFile.existsSync()) {
      final fixtureHtml = fixtureFile.readAsStringSync();
      final fm = loadAndMeasure(engine, fixtureHtml,
          url: 'https://perf.test/fixture', css: '');
      _log('INFO fixture_result: load_layout=${fm.layoutMs}ms boxes=${fm.boxes} '
          'scene_json~=${fm.sceneJsonBytes}B html=${fm.htmlBytes}B');
      budgets.check('fixture_layout_ms', fm.layoutMs, maxLayoutMs, 'ms',
          note: fixturePath);
      budgets.check('fixture_html_bytes', fm.htmlBytes, maxHtmlBytes, 'B');
      budgets.check('fixture_scene_json_bytes', fm.sceneJsonBytes, maxSceneBytes, 'B');
      budgets.check('fixture_boxes', fm.boxes, maxBoxes, 'boxes');
      budgets.checkMin('fixture_min_boxes', fm.boxes, 1, 'boxes');
    } else {
      budgets.info('fixture', 'skipped (not found: $fixturePath)');
    }

    // 4. Optional local HTTP server + PageLoader measurement.
    if (_envFlag('PERF_SKIP_HTTP')) {
      budgets.info('http', 'skipped (PERF_SKIP_HTTP=1)');
    } else {
      try {
        await benchmarkLocalHttp(
          budgets,
          engine,
          maxLayoutMs: maxLayoutMs,
          maxFetchMs: maxFetchMs,
          maxHtmlBytes: maxHtmlBytes,
          maxCssBytes: maxCssBytes,
          maxSceneBytes: maxSceneBytes,
          maxBoxes: maxBoxes,
          minBoxes: minBoxes,
          nodes: httpNodes,
          rules: httpRules,
        );
      } catch (e) {
        budgets.failed++;
        _log('FAIL http_pipeline: $e');
      }
    }

    // 5. Process memory budget (RSS after all workloads).
    try {
      final rssBytes = ProcessInfo.currentRss;
      final rssMb = (rssBytes / (1024 * 1024)).round();
      budgets.check('process_rss_mb', rssMb, maxRssMb, 'MiB');
    } catch (e) {
      budgets.info('process_rss_mb', 'unavailable ($e)');
    }
  } finally {
    engine.dispose();
    try {
      tempCache.deleteSync(recursive: true);
    } catch (_) {}
  }

  _log('SUMMARY passed=${budgets.passed} failed=${budgets.failed} '
      'result=${budgets.failed == 0 ? 'PASS' : 'FAIL'}');
  return budgets.failed == 0 ? 0 : 1;
}

Future<void> main(List<String> args) async {
  if (args.contains('-h') || args.contains('--help')) {
    _log('Usage: WEBENGINE_LIB=/path/to/libwebengine.so dart run tool/perf_budget.dart');
    _log('Budgets are read from PERF_* environment variables (see header comment).');
    exit(0);
  }
  final code = await run();
  exit(code);
}

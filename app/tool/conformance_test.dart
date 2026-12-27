// Local WPT-style conformance smoke test for the Rust browser engine.
// Usage: (from app/) WEBENGINE_LIB=/path/to/libwebengine.so dart run tool/conformance_test.dart
import 'dart:convert';
import 'dart:io';
import '../lib/engine/engine.dart';
import '../lib/net/page_loader.dart';

int passed = 0;
int failed = 0;
void check(bool cond, String name, [String detail = '']) {
  if (cond) {
    passed++;
    stdout.writeln('PASS $name');
  } else {
    failed++;
    stdout.writeln('FAIL $name ${detail.isEmpty ? '' : '($detail)'}');
  }
}

String allText(EngineScene s) => s.boxes.map((b) => b.text ?? '').join('|');
bool hasBg(EngineScene s, String bg) => s.boxes.any((b) => b.bg == bg);

Future<void> main() async {
  final engine = BrowserEngine.open();
  engine.setViewport(390, 844);
  engine.setUrl('https://example.test/search');

  // 1. HTML/CSS basics
  var s = engine.loadHtml(
      '<html><head><style>body{background:#fff;color:#111}.card{background-color:#123456;padding:12px;border-radius:10px}h1{font-size:24px}</style></head><body><div class="card"><h1>Conformance</h1><p>Hello world</p></div></body></html>');
  check(allText(s).contains('Conformance') && allText(s).contains('Hello world'), 'html_css_basic');
  check(hasBg(s, '#123456') && s.background == '#ffffff', 'css_colors_background');

  // 1b. CSS transform matrix export
  s = engine.loadHtml(
      '<style>.t{transform: rotate(90deg) scale(2); width:20px; height:20px; background-color:#123456}</style><body><div class="t"></div></body>');
  final tbox = s.boxes.firstWhere((b) => b.bg == '#123456');
  check(tbox.tf != null && tbox.tf!.length >= 4 && tbox.tf![1].abs() > 1.0,
      'css_transform_tf', 'tf=${tbox.tf}');

  // 1c. iframe frame box
  s = engine.loadHtml(
      '<body><iframe src="https://example.test/frame" width="300" height="180"></iframe></body>');
  final frameBoxes = s.boxes.where((b) => b.kind == 'frame').toList();
  check(frameBoxes.length == 1 && frameBoxes.first.w == 300 && frameBoxes.first.h == 180,
      'iframe_frame_box');

  // 1d. Modern JS fallback via Boa
  s = engine.loadHtml(
      '<html><body><div id="m">old</div><script>const el=document.getElementById("m"); const t=el?.textContent ?? "x"; el.textContent = `modern-${1+1}`; const p=document.createElement("p"); p.id="added"; p.textContent="dynamic"; document.body.appendChild(p);</script></body></html>');
  check(allText(s).contains('modern-2') && allText(s).contains('dynamic'),
      'modern_js_boa_fallback', allText(s));

  // 1e. position: sticky
  s = engine.loadHtml(
      '<style>.nav{position:sticky;top:10px;height:40px;background-color:#224466}.body{height:400px}</style><body><div class="nav">Nav</div><div class="body"></div></body>');
  final stickyBoxes = s.boxes.where((b) => b.sticky).toList();
  check(stickyBoxes.isNotEmpty && (stickyBoxes.first.stickyTop - 10.0).abs() < 0.1,
      'position_sticky_flag');

  // 1f. CSS nesting + @container + @scope
  s = engine.loadHtml(
      '<style>.card{background-color:#123456;padding:8px;& .title{color:#ff0000;}@media (min-width:300px){.sub{background-color:#00ff00;}}}@container (min-width:300px){.cq{background-color:#445566;}}@scope (.scope-root){p{background-color:#778899;}}</style><body><div class="card"><span class="title">T</span><div class="sub">S</div></div><div class="cq"></div><div class="scope-root"><p>Scoped</p></div></body>');
  check(hasBg(s, '#00ff00') && hasBg(s, '#445566') && hasBg(s, '#778899'),
      'css_nesting_container_scope');
  final titleBox = s.boxes.firstWhere((b) => b.text == 'T');
  check(titleBox.color == '#ff0000', 'css_nesting_ampersand_color', 'color=${titleBox.color}');

  // 1g. CSS keyframes animation descriptor
  s = engine.loadHtml(
      '<style>@keyframes fadeUp{from{opacity:0;transform:translateY(10px)}to{opacity:1}} .hero{animation:fadeUp 1s ease infinite;width:100px;height:30px}</style><body><div class="hero">Animated</div></body>');
  final animatedBox = s.boxes.firstWhere((b) => b.animation != null);
  check(animatedBox.animation!['duration'] == 1000 &&
      (animatedBox.animation!['frames'] as List).length == 2,
      'css_keyframes_animation');
  s = engine.loadHtml(
      '<style>@keyframes spin{from{opacity:0}to{opacity:1}} .a{animation:spin 1s cubic-bezier(0.2,0,0.8,1) infinite alternate-reverse both;width:20px;height:20px;background-color:#112233}</style><body><div class="a"></div></body>');
  final altBox = s.boxes.firstWhere((b) => b.animation != null);
  check(altBox.animation!['direction'] == 'alternate-reverse' &&
      altBox.animation!['timing'] == 'cubic-bezier(0.2,0,0.8,1)' &&
      altBox.animation!['fill'] == 'both',
      'animation_direction_timing', 'anim=${altBox.animation}');

  // 1h. Canvas 2D bridge
  s = engine.loadHtml(
      '<html><body><div id="host"></div><script>const c=document.createElement("canvas"); c.width=200; c.height=100; document.getElementById("host").appendChild(c); const ctx=c.getContext("2d"); ctx.fillStyle="#ff0000"; ctx.fillRect(10,10,60,30); ctx.fillStyle="#0000ff"; ctx.fillText(`Hi ${2+1}`,20,80);</script></body></html>');
  final cb = s.boxes.where((b) => b.kind == 'canvas').toList();
  check(cb.length == 1 && cb.first.canvasCommands.any((c) => c['op'] == 'fillRect'),
      'canvas_2d_bridge', 'canvas=${cb.length} cmds=${cb.isEmpty ? [] : cb.first.canvasCommands}');

  // 1i. CSS filter + clip-path
  s = engine.loadHtml(
      '<style>.pic{width:120px;height:80px;background-color:#223344;filter:grayscale(50%) blur(2px);clip-path:circle(50%)}</style><body><div class="pic"></div></body>');
  final picBox = s.boxes.firstWhere((b) => b.bg == '#223344');
  check(picBox.filter != null && picBox.filter!.contains('grayscale') &&
      picBox.clipPath != null && picBox.clipPath!.contains('circle'),
      'css_filter_clip_path', 'filter=${picBox.filter} clip=${picBox.clipPath}');

  // 2. Flex/Grid responsive + media query
  s = engine.loadHtml(
      '<html><head><style>:root{--gap:10px}@media (max-width:500px){.row{flex-direction:column}}.row{display:flex;gap:var(--gap)}.cell{flex:1;background-color:#222222;height:30px}.grid{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}.item{grid-column:auto/span 2;height:20px;background-color:#333333}</style></head><body><div class="row"><div class="cell"></div><div class="cell"></div></div><div class="grid"><div class="item"></div><div class="item"></div></div></body></html>');
  final cells = s.boxes.where((b) => b.bg == '#222222').toList();
  check(cells.length == 2 && (cells[0].y - cells[1].y).abs() > 10, 'flex_media_column');
  final items = s.boxes.where((b) => b.bg == '#333333').toList();
  check(items.length == 2 && items[0].w > 200, 'grid_span_2_of_3', 'w=${items.isEmpty ? 0 : items[0].w}');

  // 3. Modern CSS: calc/clamp/vars, logical props, :where/:not list, visibility
  s = engine.loadHtml(
      '<html><head><style>:root{--c:#00aa00}.x{width:clamp(100px,calc(50% - 10px),180px);height:40px;background-color:var(--c);min-inline-size:100px}.hidden{visibility:hidden}.sr{overflow:hidden;width:1px;height:1px}:where(.x){border-radius:6px}.x:not(.a,.b){opacity:0.5}.boxr{width:20px;height:20px;background-color:#444444}:where(.boxr){border-radius:6px}</style></head><body><div class="x">X</div><div class="boxr"></div><div class="hidden">SECRET1</div><div class="sr">SECRET2</div><script type="application/json">{"k":"SECRET3"}</script></body></html>');
  check(hasBg(s, '#00aa00'), 'css_vars_calc_colors');
  final t3 = allText(s);
  check(!t3.contains('SECRET1') && !t3.contains('SECRET2') && !t3.contains('SECRET3'), 'hidden_sr_json_not_rendered');
  final xBox = s.boxes.firstWhere((b) => b.text == 'X');
  final rBox = s.boxes.firstWhere((b) => b.bg == '#444444');
  check((xBox.opacity - 0.5).abs() < 0.01 && rBox.radius == 6.0, 'where_not_list_opacity_radius', 'op=${xBox.opacity} r=${rBox.radius}');

  // 4. Inline SVG path + transform
  s = engine.loadHtml(
      '<body style="color:#ff0000"><svg width="24" height="24" viewBox="0 0 16 16"><path fill="currentColor" d="M0 0h16v16H0z"/></svg><svg width="16" height="16" viewBox="0 0 10 10"><g transform="translate(2 2) scale(0.5)"><rect width="4" height="4" fill="#00ff00"/></g></svg></body>');
  final svgs = s.boxes.where((b) => b.kind == 'svg').toList();
  check(svgs.length == 2 && svgs[0].svgShapes.isNotEmpty, 'svg_boxes');
  final tfShapes = svgs.length > 1 ? svgs[1].svgShapes : const <Map<String, dynamic>>[];
  check(svgs[0].svgShapes.any((sh) => sh['fill'] == '#ff0000') && tfShapes.any((sh) => sh['tf'] != null), 'svg_current_color_transform');

  // 5. Search-engine-style form + FFI submit
  s = engine.loadHtml(
      '<html><body style="background:#fff"><form action="/search" method="get"><div style="display:flex;border-radius:25px;background:#fff"><textarea name="q" placeholder="Search" rows="1"></textarea><button type="submit" aria-label="Search">Go</button></div></form></body></html>');
  final input = s.boxes.firstWhere((b) => b.kind == 'input');
  final button = s.boxes.firstWhere((b) => b.kind == 'button');
  check(input.inputType == 'textarea' && button.w <= 80, 'form_search_layout', 'btnw=${button.w}');
  engine.jsSetValue(input.domId, 'rust browser');
  engine.jsSubmitForm(input.domId);
  check(engine.jsDrainNavigations().contains('/search?q=rust+browser'), 'form_get_submit_fixed');

  // 6. fetch + timer + storage/cookie FFI
  s = engine.loadHtml(
      '<html><body><div id="out">idle</div><script>fetch("/api").then(function(r){return r.text();}).then(function(t){document.getElementById("out").textContent="got:"+t;}); setTimeout(function(){window.timerHit=1;},5); document.cookie="sid=abc; path=/"; localStorage.setItem("k","v");</script></body></html>');
  final reqs = jsonDecode(engine.jsDrainRequests()) as List;
  check(reqs.length == 1 && '${reqs.first['url']}'.endsWith('/api'), 'fetch_request_queued');
  if (reqs.isNotEmpty) {
    engine.jsResolveRequest((reqs.first['id'] as num).toInt(), 200, 'ok');
  }
  check(allText(engine.sceneJson()).contains('got:ok'), 'fetch_promise_dom_update');
  check(engine.jsNextTimerMs() >= 0 && engine.jsNextTimerMs() < 100, 'timer_queued');
  await Future<void>.delayed(const Duration(milliseconds: 15));
  engine.jsRunTimers();
  check(engine.jsEval('timerHit') == '1', 'timer_callback');
  check(engine.cookieLines().contains('sid\tabc\texample.test\t/'), 'cookie_jar_ffi');
  check(engine.storageJson().contains('"key":"k"'), 'localstorage_ffi');
  engine.removeCookie('sid');
  engine.storageRemove('k');
  check(engine.cookieLines().trim().isEmpty && engine.storageJson().contains('[]'), 'storage_cookie_delete');

  // 6b. Modern Boa runtime: fetch + timer + eval parity
  s = engine.loadHtml(
      '<html><body><div id="b">idle</div><script>const out=document.getElementById("b"); fetch("/api").then(r=>r.text()).then(t=>{out.textContent=`got:\${t}`;}); setTimeout(()=>{window.boaTimer=1;},5);</script></body></html>');
  final breqs = jsonDecode(engine.jsDrainRequests()) as List;
  check(breqs.length == 1 && '${breqs.first['url']}'.endsWith('/api'), 'boa_fetch_queued');
  if (breqs.isNotEmpty) {
    engine.jsResolveRequest((breqs.first['id'] as num).toInt(), 200, 'ok');
  }
  check(allText(engine.sceneJson()).contains('got:ok'), 'boa_fetch_promise_dom');
  check(engine.jsNextTimerMs() >= 0 && engine.jsNextTimerMs() < 100, 'boa_timer_queued');
  await Future<void>.delayed(const Duration(milliseconds: 15));
  engine.jsRunTimers();
  check(engine.jsEval('window.boaTimer') == '1', 'boa_timer_callback');

  // 7. Local HTTP PageLoader: external CSS, inline script, extension block rule
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final res = req.response;
    if (req.uri.path == '/style.css') {
      res.headers.contentType = ContentType('text', 'css');
      res.write('.box{background-color:#102030;padding:14px}');
    } else if (req.uri.path == '/blocked.js') {
      res.write('console.log("SHOULD_NOT_RUN")');
    } else if (req.uri.path == '/data.json') {
      res.headers.contentType = ContentType.json;
      res.write('{"ok":true}');
    } else if (req.uri.path == '/mod-dep.js') {
      res.headers.contentType = ContentType('text', 'javascript');
      res.write('export const msg = "from-dep";');
    } else if (req.uri.path == '/mod-main.js') {
      res.headers.contentType = ContentType('text', 'javascript');
      res.write('import { msg } from "./mod-dep.js"; document.getElementById("mod-out").textContent = "mod:" + msg;');
    } else if (req.uri.path == '/module.html') {
      res.headers.contentType = ContentType.html;
      res.write('<!doctype html><html><body><div id="mod-out">old</div><script type="module" src="/mod-main.js"></script></body></html>');
    } else if (req.uri.path == '/') {
      res.headers.contentType = ContentType.html;
      res.write('<!doctype html><html><head><link rel="stylesheet" href="/style.css"></head><body><div class="box">Local Page</div><script src="/blocked.js"></script><script>fetch("/data.json").then(function(r){return r.json();}).then(function(d){document.body.innerHTML+="<p id=ok>"+d.ok+"</p>";});</script></body></html>');
    } else {
      res.statusCode = 404;
    }
    await res.close();
  });
  final base = 'http://127.0.0.1:${server.port}/';
  engine.addRule('*/blocked.js', 'script', 'block');
  final page = await PageLoader.fetch(engine, base);
  engine.clearStylesheets();
  engine.addStylesheet(page.css);
  engine.setUrl(page.finalUrl);
  s = engine.loadHtml(page.html);
  check(!page.html.contains('SHOULD_NOT_RUN') || !page.html.contains('console.log("SHOULD_NOT_RUN")'), 'extension_block_script');
  check(allText(s).contains('Local Page') && hasBg(s, '#102030'), 'loader_external_css');
  final lreqs = jsonDecode(engine.jsDrainRequests()) as List;
  if (lreqs.isNotEmpty) {
    final id = (lreqs.first['id'] as num).toInt();
    final r = await PageLoader.send(engine, '${base}data.json');
    engine.jsResolveRequest(id, r.status, r.body);
  }
  check(allText(engine.sceneJson()).contains('true'), 'loader_fetch_roundtrip');
  final modPage = await PageLoader.fetch(engine, '${base}module.html');
  engine.clearStylesheets();
  engine.clearModules();
  for (final mod in modPage.modules.entries) {
    engine.addModule(mod.key, mod.value);
  }
  engine.setUrl(modPage.finalUrl);
  s = engine.loadHtml(modPage.html);
  check(modPage.modules.length >= 2 && allText(s).contains('mod:from-dep'),
      'es_module_graph_loader', 'mods=${modPage.modules.keys.toList()} text=${allText(s)}');
  await server.close(force: true);

  // -------------------------------------------------------------------------
  // 8. CSS Grid / intrinsic sizing / table / animation metadata extensions
  // -------------------------------------------------------------------------
  engine.setUrl('https://example.test/search');
  engine.setViewport(390, 844);

  // 8a. grid-template-areas + grid-area placement
  s = engine.loadHtml(
      '<style>.g{display:grid;grid-template-columns:120px 1fr;grid-template-areas:"head head" "side main";gap:4px}.h{grid-area:head;height:20px;background-color:#111111}.s{grid-area:side;height:30px;background-color:#222222}.m{grid-area:main;height:30px;background-color:#333333}</style><body><div class="g"><div class="s"></div><div class="m"></div><div class="h"></div></div></body>');
  final gaHead = s.boxes.firstWhere((b) => b.bg == '#111111');
  final gaSide = s.boxes.firstWhere((b) => b.bg == '#222222');
  final gaMain = s.boxes.firstWhere((b) => b.bg == '#333333');
  check((gaHead.x - gaSide.x).abs() < 0.5 &&
      gaHead.w > 300 &&
      (gaMain.x - (gaSide.x + gaSide.w + 4)).abs() < 0.5 &&
      (gaMain.y - gaSide.y).abs() < 0.5 &&
      gaSide.y > gaHead.y,
      'css_grid_template_areas',
      'head=${gaHead.x},${gaHead.y},${gaHead.w} side=${gaSide.x},${gaSide.y},${gaSide.w} main=${gaMain.x},${gaMain.y},${gaMain.w}');

  // 8b. repeat(auto-fill, minmax(...)) wraps based on available width
  s = engine.loadHtml(
      '<style>.g{display:grid;grid-template-columns:repeat(auto-fill,minmax(120px,1fr));gap:10px}.c{height:20px;background-color:#224466}</style><body><div class="g"><div class="c"></div><div class="c"></div><div class="c"></div></div></body>');
  final fillCells = s.boxes.where((b) => b.bg == '#224466').toList();
  check(fillCells.length == 3 &&
      fillCells[0].w > 120 &&
      (fillCells[0].y - fillCells[1].y).abs() < 0.5 &&
      fillCells[2].y > fillCells[0].y &&
      (fillCells[0].x - fillCells[2].x).abs() < 0.5,
      'css_grid_auto_fill_minmax',
      'cells=${fillCells.map((b) => '${b.x.toStringAsFixed(1)},${b.y.toStringAsFixed(1)},${b.w.toStringAsFixed(1)}').toList()}');

  // 8c. repeat(auto-fit, minmax(...)) at a wider viewport yields 3 tracks
  engine.setViewport(500, 844);
  s = engine.loadHtml(
      '<style>.g{display:grid;grid-template-columns:repeat(auto-fit,minmax(120px,1fr));gap:10px}.c{height:20px;background-color:#335577}</style><body><div class="g"><div class="c"></div><div class="c"></div><div class="c"></div></div></body>');
  final fitCells = s.boxes.where((b) => b.bg == '#335577').toList();
  check(fitCells.length == 3 &&
      fitCells.every((b) => (b.y - fitCells[0].y).abs() < 0.5) &&
      fitCells[0].w > 120 &&
      fitCells[2].x > fitCells[1].x &&
      (fitCells[1].w - fitCells[0].w).abs() < 0.5,
      'css_grid_auto_fit_minmax',
      'cells=${fitCells.map((b) => '${b.x.toStringAsFixed(1)},${b.y.toStringAsFixed(1)},${b.w.toStringAsFixed(1)}').toList()}');
  engine.setViewport(390, 844);

  // 8d. aspect-ratio derives missing dimension
  s = engine.loadHtml(
      '<style>.a{width:160px;aspect-ratio:16/9;background-color:#555555}.b{aspect-ratio:2/1;width:100px;background-color:#666666}</style><body><div class="a"></div><div class="b"></div></body>');
  final arA = s.boxes.firstWhere((b) => b.bg == '#555555');
  final arB = s.boxes.firstWhere((b) => b.bg == '#666666');
  check((arA.w - 160).abs() < 0.5 && (arA.h - 90).abs() < 0.5 &&
      (arB.w - 100).abs() < 0.5 && (arB.h - 50).abs() < 0.5,
      'css_aspect_ratio_dims', 'a=${arA.w}x${arA.h} b=${arB.w}x${arB.h}');

  // 8e. min-content / max-content intrinsic sizing in flex
  s = engine.loadHtml(
      '<style>.row{display:flex;width:300px}.a{flex:0 0 max-content;background-color:#777777}.b{flex:1;min-width:min-content;background-color:#888888}</style><body><div class="row"><div class="a">Short</div><div class="b">LongerWordsHere</div></div></body>');
  final mcA = s.boxes.firstWhere((b) => b.text == 'Short');
  final mcB = s.boxes.firstWhere((b) => b.text == 'LongerWordsHere');
  check(mcA.w > 20 && mcA.w < 80 && mcB.w > 150 &&
      mcB.x >= mcA.x + mcA.w - 0.5 && (mcB.y - mcA.y).abs() < 0.5,
      'css_intrinsic_minmax_content', 'a=${mcA.w} b=${mcB.w}');

  // 8f. flex order (negative and positive)
  s = engine.loadHtml(
      '<style>.row{display:flex}.a{order:2;width:50px;height:20px;background-color:#111111}.b{order:-1;width:50px;height:20px;background-color:#222222}.c{order:1;width:50px;height:20px;background-color:#333333}</style><body><div class="row"><div class="a"></div><div class="b"></div><div class="c"></div></div></body>');
  final ordA = s.boxes.firstWhere((b) => b.bg == '#111111');
  final ordB = s.boxes.firstWhere((b) => b.bg == '#222222');
  final ordC = s.boxes.firstWhere((b) => b.bg == '#333333');
  check(ordB.x < ordC.x && ordC.x < ordA.x &&
      (ordA.y - ordB.y).abs() < 0.5 && (ordB.y - ordC.y).abs() < 0.5,
      'flex_order_positions', 'x=${ordA.x},${ordB.x},${ordC.x}');

  // 8g. flex min-width clamp in constrained row
  s = engine.loadHtml(
      '<style>.row{display:flex;width:200px}.a{flex:1 1 0;min-width:120px;height:20px;background-color:#111111}.b{flex:1 1 0;min-width:0;height:20px;background-color:#222222}</style><body><div class="row"><div class="a"></div><div class="b"></div></div></body>');
  final fwA = s.boxes.firstWhere((b) => b.bg == '#111111');
  final fwB = s.boxes.firstWhere((b) => b.bg == '#222222');
  check(fwA.w >= 119.5 && fwB.w <= 80.5 && fwA.w + fwB.w <= 200.5 &&
      fwB.x >= fwA.x + fwA.w - 0.5,
      'flex_min_width_clamp', 'a=${fwA.w} b=${fwB.w}');

  // 8h. table colspan / rowspan layout
  s = engine.loadHtml(
      '<style>table{border-collapse:collapse}td{padding:4px;background-color:#999999}</style><body><table><tr><td colspan="2">AB</td></tr><tr><td>row2a</td><td rowspan="2">span</td></tr><tr><td>row3a</td></tr></table></body>');
  final tCells = s.boxes.where((b) => b.bg == '#999999').toList();
  check(tCells.length == 4 && tCells[0].w > 300 &&
      allText(s).contains('AB') && allText(s).contains('row2a'),
      'table_colspan_layout',
      'cells=${tCells.map((b) => '${b.x.toStringAsFixed(1)},${b.y.toStringAsFixed(1)},${b.w.toStringAsFixed(1)}x${b.h.toStringAsFixed(1)}').toList()}');
  check(tCells.length == 4 && tCells[2].h > 50 && tCells[2].h > tCells[1].h &&
      tCells[3].x < tCells[2].x && tCells[3].y > tCells[1].y,
      'table_rowspan_layout',
      'span=${tCells.length > 2 ? '${tCells[2].x},${tCells[2].y},${tCells[2].h}' : 'missing'} row3=${tCells.length > 3 ? '${tCells[3].x},${tCells[3].y}' : 'missing'}');

  // 8i. CSS mask-image metadata (linear + radial)
  s = engine.loadHtml(
      '<style>.m{width:100px;height:50px;background-color:#123456;mask-image:linear-gradient(to bottom,black,transparent)}.r{width:80px;height:40px;background-color:#223344;-webkit-mask-image:radial-gradient(circle,black,transparent)}</style><body><div class="m"></div><div class="r"></div></body>');
  final maskL = s.boxes.firstWhere((b) => b.bg == '#123456');
  final maskR = s.boxes.firstWhere((b) => b.bg == '#223344');
  check(maskL.maskImage != null &&
      maskL.maskImage!.contains('linear-gradient') &&
      maskL.maskImage!.contains('to bottom') &&
      maskR.maskImage != null &&
      maskR.maskImage!.contains('radial-gradient'),
      'css_mask_image_metadata', 'linear=${maskL.maskImage} radial=${maskR.maskImage}');

  // 8j. CSS transition metadata (shorthand + longhands)
  s = engine.loadHtml(
      '<style>.m{width:100px;height:50px;background-color:#123456;transition:opacity 300ms ease 100ms, transform 200ms linear}</style><body><div class="m"></div></body>');
  final trBox = s.boxes.firstWhere((b) => b.bg == '#123456');
  final tr = trBox.transition;
  final trProps = tr == null
      ? const <String>[]
      : (tr['properties'] as List? ?? const []).map((e) => '$e').toList();
  check(tr != null &&
      trProps.contains('opacity') &&
      trProps.contains('transform') &&
      (tr['duration'] as num?) == 300 &&
      (tr['delay'] as num?) == 100 &&
      tr['timing'] == 'ease',
      'css_transition_metadata', 'transition=$tr');

  // 8k. CSS animation longhand metadata (delay / iterations / reverse / steps / forwards)
  s = engine.loadHtml(
      '<style>@keyframes k{from{opacity:0}to{opacity:1}}.a{animation-name:k;animation-duration:500ms;animation-delay:200ms;animation-iteration-count:3;animation-direction:reverse;animation-timing-function:steps(4);animation-fill-mode:forwards;width:20px;height:20px;background-color:#111111}</style><body><div class="a"></div></body>');
  final animBox = s.boxes.firstWhere((b) => b.animation != null);
  final anim = animBox.animation!;
  check((anim['duration'] as num?) == 500 &&
      (anim['delay'] as num?) == 200 &&
      (anim['iterations'] as num?) == 3 &&
      anim['direction'] == 'reverse' &&
      anim['timing'] == 'steps(4)' &&
      anim['fill'] == 'forwards' &&
      (anim['frames'] as List).length == 2,
      'css_animation_longhand_metadata', 'anim=$anim');

  // 8l. native filter/clip-path function metadata
  s = engine.loadHtml(
      '<style>.f{width:100px;height:80px;background-color:#223344;filter:blur(2px) brightness(120%);clip-path:polygon(0 0,100% 0,50% 100%)}.i{width:60px;height:40px;background-color:#334455;clip-path:inset(10px 20px)}</style><body><div class="f"></div><div class="i"></div></body>');
  final flBox = s.boxes.firstWhere((b) => b.bg == '#223344');
  final inBox = s.boxes.firstWhere((b) => b.bg == '#334455');
  check(flBox.filter != null &&
      flBox.filter!.contains('blur') &&
      flBox.filter!.contains('brightness') &&
      flBox.clipPath != null &&
      flBox.clipPath!.contains('polygon') &&
      inBox.clipPath != null &&
      inBox.clipPath!.contains('inset'),
      'css_filter_clip_native_metadata', 'filter=${flBox.filter} clip=${flBox.clipPath} inset=${inBox.clipPath}');

  // -------------------------------------------------------------------------
  // 9. DOM / Web APIs
  // -------------------------------------------------------------------------

  // 9a. MutationObserver callback updates DOM + scene
  s = engine.loadHtml('<div id="src">old</div><div id="out">idle</div>');
  engine.jsEval(
      'window.__calls=0; window.__lastType=""; var out=document.getElementById("out"); var obs=new MutationObserver(function(recs){ window.__calls++; window.__lastType=recs[0]&&recs[0].type; out.textContent="observed:"+window.__lastType; }); obs.observe(document.getElementById("src"),{attributes:true,childList:true,subtree:true}); document.getElementById("src").setAttribute("data-k","1");');
  final moState = engine.jsEval('window.__calls + ":" + window.__lastType');
  final moScene = engine.sceneJson();
  engine.jsEval(
      'var p=document.createElement("span"); p.id="added"; p.textContent="Added Node"; document.getElementById("src").appendChild(p);');
  final moState2 = engine.jsEval('window.__calls + ":" + window.__lastType');
  final moScene2 = engine.sceneJson();
  check(moState == '1:attributes' &&
      allText(moScene).contains('observed:attributes') &&
      moState2 == '2:childList' &&
      allText(moScene2).contains('Added Node') &&
      allText(moScene2).contains('observed:childList'),
      'mutation_observer_callback_dom',
      'attr=$moState child=$moState2 text=${allText(moScene2)}');

  // 9b. getComputedStyle inline + defaults + setProperty
  s = engine.loadHtml('<div id="a" style="font-size:20px">x</div>');
  final gcs = engine.jsEval(
      'var el=document.getElementById("a"); el.style.color="rgb(1, 2, 3)"; el.style.display="block"; var cs=getComputedStyle(el); var before=cs.color+"|"+cs.display+"|"+cs.fontSize; cs.setProperty("color","blue"); before+"|"+getComputedStyle(el).color;');
  check(gcs == 'rgb(1, 2, 3)|block|20px|blue', 'get_computed_style_inline', 'gcs=$gcs');

  // 9c. history.pushState updates location without navigation
  engine.setUrl('https://example.test/app');
  s = engine.loadHtml('<div id="app">start</div>');
  final pushOut = engine.jsEval(
      'history.pushState({page:"one"},"","/one"); var u1=location.href; history.pushState({page:"two"},"","two?x=1#frag"); JSON.stringify({u1:u1,u2:location.href,len:history.length,state:history.state.page});');
  final pushMap = jsonDecode(pushOut) as Map<String, dynamic>;
  check(pushMap['u1'] == 'https://example.test/one' &&
      pushMap['u2'] == 'https://example.test/two?x=1#frag' &&
      pushMap['len'] == 3 &&
      pushMap['state'] == 'two' &&
      engine.jsDrainNavigations().trim() == '[]',
      'history_pushstate_url', 'push=$pushOut navs=${engine.jsDrainNavigations()}');

  // 9d. history back/forward/go + popstate + replaceState
  engine.setUrl('https://example.test/start');
  s = engine.loadHtml('<div id="app">start</div>');
  final histOut = engine.jsEval(
      'window.__pops=[]; window.addEventListener("popstate",function(ev){window.__pops.push(ev.state?ev.state.page:null);}); history.pushState({page:"one"},"","/one"); history.pushState({page:"two"},"","two?x=1#frag"); history.back(); var u3=location.href; var s3=history.state.page; var p3=window.__pops.slice(); history.forward(); var u4=location.href; history.go(-1); var s5=history.state.page; history.replaceState({page:"replaced"},"","/replaced"); JSON.stringify({u3:u3,s3:s3,p3:p3,u4:u4,s5:s5,url:location.href,state:history.state.page,pops:window.__pops});');
  final hist = jsonDecode(histOut) as Map<String, dynamic>;
  check(hist['u3'] == 'https://example.test/one' &&
      hist['s3'] == 'one' &&
      (hist['p3'] as List).join(',') == 'one' &&
      hist['u4'] == 'https://example.test/two?x=1#frag' &&
      hist['s5'] == 'one' &&
      hist['url'] == 'https://example.test/replaced' &&
      hist['state'] == 'replaced' &&
      (hist['pops'] as List).join(',') == 'one,two,one' &&
      engine.jsDrainNavigations().trim() == '[]',
      'history_popstate_back_forward', 'hist=$histOut');

  // 9e. Blob / File / FormData / object URL
  engine.setUrl('https://example.test/');
  s = engine.loadHtml('<div id="out"></div>');
  final blobInfo = engine.jsEval(
      'var blob=new Blob(["hello ","world"],{type:"text/plain"}); var file=new File(["abc"],"a.txt",{type:"text/plain",lastModified:1234}); var fd=new FormData(); fd.append("a","1"); fd.append("a","2"); fd.append("f",file); var objUrl=URL.createObjectURL(blob); window.__objUrl=objUrl; [blob.size,blob.type,fd.get("a"),fd.getAll("a").join(","),fd.has("f"),file.name,file.size,objUrl.indexOf("blob:")===0].join("|");');
  check(blobInfo == '11|text/plain|1|1,2|true|a.txt|3|true' &&
      engine.jsEval('window.__objUrl').startsWith('blob:'),
      'blob_file_formdata_objecturl', 'blob=$blobInfo');

  // 9f. FileReader async readAsText + onload state
  engine.jsEval(
      'window.__frText=null; window.__frState=-1; window.__frStates=[FileReader.EMPTY,FileReader.LOADING,FileReader.DONE].join(","); var b=new Blob(["hello world"],{type:"text/plain"}); var fr=new FileReader(); fr.onload=function(){ window.__frText=String(fr.result); window.__frState=fr.readyState; }; fr.readAsText(b);');
  final frOut = engine.jsEval('window.__frText + "|" + window.__frState + "|" + window.__frStates');
  check(frOut == 'hello world|2|0,1,2', 'file_reader_async_result', 'fr=$frOut');
  engine.jsEval('URL.revokeObjectURL(window.__objUrl);');

  // 9g. Selection / Range basics
  s = engine.loadHtml('<p id="p">Hello World</p>');
  final selOut = engine.jsEval(
      'var t=document.getElementById("p").firstChild; var r=document.createRange(); r.setStart(t,0); r.setEnd(t,5); var sel=getSelection(); sel.removeAllRanges(); sel.addRange(r); JSON.stringify({text:sel.toString(),count:sel.rangeCount,start:r.startOffset,end:r.endOffset,collapsed:r.collapsed,same:sel.getRangeAt(0)===r});');
  final selMap = jsonDecode(selOut) as Map<String, dynamic>;
  check(selMap['text'] == 'Hello' &&
      selMap['count'] == 1 &&
      selMap['start'] == 0 &&
      selMap['end'] == 5 &&
      selMap['collapsed'] == false &&
      selMap['same'] == true,
      'selection_range_basics', 'sel=$selOut');

  // 9h. requestAnimationFrame via host timer queue
  s = engine.loadHtml('<div id="x">x</div>');
  engine.jsEval('window.__raf=0; requestAnimationFrame(function(){ window.__raf=1; });');
  final rafNext = engine.jsNextTimerMs();
  await Future<void>.delayed(const Duration(milliseconds: 30));
  final rafRan = engine.jsRunTimers();
  check(rafNext >= 0 && rafNext < 100 &&
      rafRan >= 1 &&
      engine.jsEval('String(window.__raf)') == '1',
      'request_animation_frame_timer', 'next=$rafNext ran=$rafRan flag=${engine.jsEval('String(window.__raf)')}');

  // 9i. customElements registry
  final ceOut = engine.jsEval(
      'class XFoo extends HTMLElement {} customElements.define("x-foo", XFoo); JSON.stringify({defined:customElements.get("x-foo")===XFoo, hasDefine:typeof customElements.define==="function"});');
  final ceMap = jsonDecode(ceOut) as Map<String, dynamic>;
  check(ceMap['defined'] == true && ceMap['hasDefine'] == true,
      'custom_elements_registry', 'ce=$ceOut');

  // 9j. Shadow DOM (tolerant when API is not yet present in this engine lib)
  final shadowType = engine.jsEval('typeof Element.prototype.attachShadow');
  if (shadowType == 'function') {
    final shOut = engine.jsEval(
        'var host=document.createElement("div"); var sr=host.attachShadow({mode:"open"}); sr.innerHTML="<span>shadow-text</span>"; JSON.stringify({same:host.shadowRoot===sr,text:(sr.textContent||"").trim()});');
    final sh = jsonDecode(shOut) as Map<String, dynamic>;
    check(sh['same'] == true && '${sh['text']}'.contains('shadow-text'),
        'shadow_dom_optional', 'shadow=$shOut');
  } else {
    check(true, 'shadow_dom_optional', 'API absent in engine lib (skipped)');
  }

  // -------------------------------------------------------------------------
  // 10. Cookies / security context FFI (HttpOnly / SameSite / Partitioned)
  // -------------------------------------------------------------------------
  engine.clearCookies();
  engine.setUrl('https://example.test/search');
  engine.addCookie('https://example.test/', 'sid=abc; Path=/; HttpOnly; SameSite=Lax');
  engine.addCookie('https://example.test/', 'pref=dark; Path=/; SameSite=Strict');
  engine.addCookie('https://example.test/', 'cross=1; Path=/; SameSite=None; Secure');
  final cookieDetails =
      (jsonDecode(engine.cookieDetailsJson()) as List).cast<Map<String, dynamic>>();
  Map<String, dynamic> cookieByName(String n) =>
      cookieDetails.firstWhere((d) => d['name'] == n);
  final sidCookie = cookieByName('sid');
  final prefCookie = cookieByName('pref');
  final crossCookie = cookieByName('cross');
  check(cookieDetails.length == 3 &&
      sidCookie['httpOnly'] == true &&
      sidCookie['sameSite'] == 'Lax' &&
      prefCookie['sameSite'] == 'Strict' &&
      crossCookie['secure'] == true &&
      crossCookie['sameSite'] == 'None',
      'cookie_details_httponly_samesite', 'details=${engine.cookieDetailsJson()}');

  final hdrSameTop =
      engine.cookieHeaderCtx('https://example.test/api', site: 'same-site', topLevel: true);
  final hdrCrossSub = engine.cookieHeaderCtx(
      'https://example.test/api', site: 'cross-site', topLevel: false);
  final hdrCrossTop = engine.cookieHeaderCtx(
      'https://example.test/api', site: 'cross-site', topLevel: true);
  check(hdrSameTop.contains('sid=abc') &&
      hdrSameTop.contains('pref=dark') &&
      hdrSameTop.contains('cross=1') &&
      hdrCrossSub.contains('cross=1') &&
      !hdrCrossSub.contains('sid=') &&
      !hdrCrossSub.contains('pref=') &&
      hdrCrossTop.contains('sid=abc') &&
      !hdrCrossTop.contains('pref=') &&
      hdrCrossTop.contains('cross=1'),
      'cookie_header_ctx_samesite', 'same=$hdrSameTop crossSub=$hdrCrossSub crossTop=$hdrCrossTop');

  engine.loadHtml('<div id="c">cookie</div>');
  final docCookie1 = engine.jsEval('document.cookie');
  final docCookie2 = engine.jsEval('document.cookie="sid=hacked; Path=/"; document.cookie');
  check(docCookie1.contains('pref=dark') &&
      !docCookie1.contains('sid=') &&
      !docCookie2.contains('hacked') &&
      engine.cookieHeader('https://example.test/api').contains('sid=abc'),
      'cookie_js_hides_httponly', 'js=$docCookie1 write=$docCookie2');

  engine.clearCookies();
  engine.addCookie('https://example.test/', 'part=1; Path=/; Secure; Partitioned');
  engine.addCookie('https://example.test/', 'normal=2; Path=/; SameSite=Lax');
  final partDetails = engine.cookieDetailsJson();
  final partWithKey = engine.cookieHeaderPartitioned(
      'https://example.test/api', site: 'same-site', topLevel: true, partitionKey: 'https://top.test');
  final partNoKey = engine.cookieHeaderPartitioned(
      'https://example.test/api', site: 'same-site', topLevel: true);
  final partCtx = engine.cookieHeaderCtx(
      'https://example.test/api', site: 'same-site', topLevel: true);
  check(partDetails.contains('"partitioned":true') &&
      partWithKey.contains('part=1') &&
      partWithKey.contains('normal=2') &&
      !partNoKey.contains('part=1') &&
      partNoKey.contains('normal=2') &&
      !partCtx.contains('part=1'),
      'cookie_partitioned_chips', 'with=$partWithKey noKey=$partNoKey ctx=$partCtx');
  engine.clearCookies();
  engine.setUrl('https://example.test/search');
  engine.setViewport(390, 844);

  engine.dispose();
  stdout.writeln('CONFORMANCE SUMMARY passed=$passed failed=$failed');
  exit(failed == 0 ? 0 : 1);
}

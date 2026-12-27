// WPT-style table-driven micro conformance suite for the Rust browser engine.
// Independent of conformance_test.dart; uses only the local engine FFI and
// inline fixtures (no external network).
//
// Usage: (from app/)
//   WEBENGINE_LIB=/path/to/libwebengine.so dart run tool/wpt_suite.dart
import 'dart:convert';
import 'dart:io';
import '../lib/engine/engine.dart';

int passed = 0;
int failed = 0;

String allText(EngineScene s) => s.boxes.map((b) => b.text ?? '').join('|');
bool hasBg(EngineScene s, String bg) => s.boxes.any((b) => b.bg == bg);
SceneBox? boxByBg(EngineScene s, String bg) {
  for (final b in s.boxes) {
    if (b.bg == bg) return b;
  }
  return null;
}

SceneBox? boxByText(EngineScene s, String exact) {
  for (final b in s.boxes) {
    if (b.text == exact) return b;
  }
  return null;
}

List<SceneBox> boxesByKind(EngineScene s, String kind) =>
    s.boxes.where((b) => b.kind == kind).toList();

class WptCase {
  final String group;
  final String name;
  final String html;
  final String url;
  final bool Function(BrowserEngine, EngineScene) check;
  final String Function(BrowserEngine, EngineScene)? detail;

  WptCase(this.group, this.name, this.html, this.check,
      {this.url = 'https://wpt.test/', this.detail});
}

final List<WptCase> cases = <WptCase>[
  // -------------------------------------------------------------------------
  // HTML parsing
  // -------------------------------------------------------------------------
  WptCase('HTML parsing', 'implied_paragraph_tags', '<p>Alpha<p>Beta',
      (e, s) => allText(s).contains('Alpha') && allText(s).contains('Beta')),
  WptCase('HTML parsing', 'named_and_numeric_entities',
      '<div>&amp; &lt; &#65; &#x42; &gt;</div>',
      (e, s) =>
          allText(s).contains('&') &&
          allText(s).contains('<') &&
          allText(s).contains('A') &&
          allText(s).contains('B') &&
          allText(s).contains('>')),
  WptCase('HTML parsing', 'raw_script_and_style_text',
      '<style>.x{background-color:#123456}</style><script>const tag="<b>SECRET_TAG</b>";</script><div class="x">OK</div>',
      (e, s) =>
          hasBg(s, '#123456') &&
          allText(s).contains('OK') &&
          !allText(s).contains('SECRET_TAG')),
  WptCase('HTML parsing', 'implied_table_rows_cells',
      '<table><tr><td style="background-color:#123456">TA<td style="background-color:#223344">TB</table>',
      (e, s) =>
          allText(s).contains('TA') &&
          allText(s).contains('TB') &&
          hasBg(s, '#123456') &&
          hasBg(s, '#223344')),
  WptCase('HTML parsing', 'misnested_formatting_repaired',
      '<b><i>Hi</b>there</i>',
      (e, s) => allText(s).contains('Hi') && allText(s).contains('there')),
  WptCase('HTML parsing', 'template_contents_not_rendered',
      '<template><p>HiddenTemplate</p></template><div>Visible</div>',
      (e, s) =>
          allText(s).contains('Visible') &&
          !allText(s).contains('HiddenTemplate')),

  // -------------------------------------------------------------------------
  // Selectors
  // -------------------------------------------------------------------------
  WptCase(
      'Selectors',
      'class_id_and_child_combinator',
      '<style>#main{background-color:#123456}.card > .title{color:#ff0000}</style><body><div id="main"><div class="card"><span class="title">Title</span></div></div></body>',
      (e, s) =>
          hasBg(s, '#123456') && boxByText(s, 'Title')?.color == '#ff0000'),
  WptCase(
      'Selectors',
      'attribute_operators',
      '<style>[data-role="btn"]{background-color:#112233}[data-x^="pre"]{color:#ff0000}[data-y\$="end"]{color:#00aa00}[data-z*="mid"]{color:#0000ff}</style><body><div data-role="btn" style="height:10px"></div><span data-x="prefix">P</span><span data-y="the-end">E</span><span data-z="amidst">M</span></body>',
      (e, s) =>
          hasBg(s, '#112233') &&
          boxByText(s, 'P')?.color == '#ff0000' &&
          boxByText(s, 'E')?.color == '#00aa00' &&
          boxByText(s, 'M')?.color == '#0000ff'),
  WptCase(
      'Selectors',
      'nth_child_and_first_child',
      '<style>li:nth-child(2){background-color:#123456}li:first-child{color:#ff0000}</style><body><ul><li>A</li><li>B</li><li>C</li></ul></body>',
      (e, s) =>
          hasBg(s, '#123456') && boxByText(s, 'A')?.color == '#ff0000'),
  WptCase(
      'Selectors',
      'not_is_where_pseudo_classes',
      '<style>.x:not(.skip){background-color:#123456}:is(.a,.b){color:#ff0000}:where(.w){background-color:#223344}</style><body><div class="x" style="height:10px"></div><div class="x skip" style="height:10px"></div><span class="b">IS</span><div class="w" style="height:10px"></div></body>',
      (e, s) =>
          hasBg(s, '#123456') &&
          boxByText(s, 'IS')?.color == '#ff0000' &&
          hasBg(s, '#223344')),
  WptCase(
      'Selectors',
      'adjacent_and_general_siblings',
      '<style>h1 + p{background-color:#123456}h1 ~ span{color:#ff0000}</style><body><h1>H</h1><p>P</p><span>S</span></body>',
      (e, s) =>
          hasBg(s, '#123456') && boxByText(s, 'S')?.color == '#ff0000'),
  WptCase(
      'Selectors',
      'has_relational_selector',
      '<style>.card:has(.badge){background-color:#123456}</style><body><div class="card" style="height:10px"><span class="badge">New</span></div><div class="card" style="height:10px"></div></body>',
      (e, s) => hasBg(s, '#123456')),

  // -------------------------------------------------------------------------
  // Forms
  // -------------------------------------------------------------------------
  WptCase(
      'Forms',
      'input_types_values_placeholder_disabled',
      '<form><input id="i1" type="email" value="a@b.c" placeholder="Email"><input id="i2" type="checkbox" checked><input id="i3" type="text" disabled></form>',
      (e, s) {
        final inputs = boxesByKind(s, 'input');
        if (inputs.length < 3) return false;
        final email = inputs.firstWhere((b) => b.inputType == 'email',
            orElse: () => inputs.first);
        final cb =
            inputs.firstWhere((b) => b.inputType == 'checkbox', orElse: () => inputs.first);
        final dis =
            inputs.firstWhere((b) => b.disabled, orElse: () => inputs.first);
        return email.value == 'a@b.c' &&
            email.placeholder == 'Email' &&
            cb.checked &&
            dis.disabled;
      },
      detail: (e, s) => boxesByKind(s, 'input')
          .map((b) => '${b.inputType}:${b.value}:${b.placeholder}:${b.checked}:${b.disabled}')
          .join('|')),
  WptCase(
      'Forms',
      'select_options',
      '<select><option value="a">Apple</option><option value="b">Banana</option></select>',
      (e, s) {
        final selects = boxesByKind(s, 'select');
        if (selects.isEmpty) return false;
        final opts = selects.first.options;
        return opts.length == 2 &&
            opts[0].value == 'a' &&
            opts[0].label == 'Apple' &&
            opts[1].value == 'b' &&
            opts[1].label == 'Banana';
      }),
  WptCase(
      'Forms',
      'textarea_and_button_kinds',
      '<form><textarea rows="3" placeholder="Bio"></textarea><button type="button">Click</button></form>',
      (e, s) {
        final inputs = boxesByKind(s, 'input');
        final buttons = boxesByKind(s, 'button');
        return inputs.isNotEmpty &&
            inputs.first.inputType == 'textarea' &&
            inputs.first.placeholder == 'Bio' &&
            buttons.isNotEmpty &&
            buttons.first.buttonType == 'button';
      }),
  WptCase(
      'Forms',
      'get_form_submission_urlencoded',
      '<form action="/search" method="get"><input name="q"><button type="submit">Go</button></form>',
      (e, s) {
        final inputs = boxesByKind(s, 'input');
        if (inputs.isEmpty) return false;
        e.jsDrainNavigations();
        e.jsSetValue(inputs.first.domId, 'wpt query');
        e.jsSubmitForm(inputs.first.domId);
        final navs = e.jsDrainNavigations();
        return navs.contains('/search?q=wpt+query');
      },
      detail: (e, s) => 'navs=${e.jsDrainNavigations()}'),

  // -------------------------------------------------------------------------
  // CSS variables / calc
  // -------------------------------------------------------------------------
  WptCase(
      'CSS vars/calc',
      'custom_properties_inheritance',
      '<style>:root{--brand:#00aa00}.child{background-color:var(--brand)}</style><body><div class="child" style="height:10px"></div></body>',
      (e, s) => hasBg(s, '#00aa00')),
  WptCase(
      'CSS vars/calc',
      'custom_property_fallback',
      '<style>.x{background-color:var(--missing, #123456)}</style><body><div class="x" style="height:10px"></div></body>',
      (e, s) => hasBg(s, '#123456')),
  WptCase(
      'CSS vars/calc',
      'calc_width_evaluation',
      '<style>.x{width:calc(100px + 50px);height:20px;background-color:#123456}</style><body><div class="x"></div></body>',
      (e, s) => ((boxByBg(s, '#123456')?.w ?? 0) - 150).abs() < 0.5),
  WptCase(
      'CSS vars/calc',
      'clamp_min_max_widths',
      '<style>.a{width:clamp(100px,50%,150px);height:20px;background-color:#111111}.b{width:min(80px,100px);height:20px;background-color:#222222}.c{width:max(120px,100px);height:20px;background-color:#333333}</style><body><div class="a"></div><div class="b"></div><div class="c"></div></body>',
      (e, s) =>
          ((boxByBg(s, '#111111')?.w ?? 0) - 150).abs() < 0.5 &&
          ((boxByBg(s, '#222222')?.w ?? 0) - 80).abs() < 0.5 &&
          ((boxByBg(s, '#333333')?.w ?? 0) - 120).abs() < 0.5,
      detail: (e, s) =>
          'a=${boxByBg(s, "#111111")?.w} b=${boxByBg(s, "#222222")?.w} c=${boxByBg(s, "#333333")?.w}'),

  // -------------------------------------------------------------------------
  // Grid / flex layout
  // -------------------------------------------------------------------------
  WptCase(
      'Grid/flex',
      'flex_row_gap_and_grow',
      '<style>.row{display:flex;gap:10px}.a{flex-grow:1;flex-basis:0;height:20px;background-color:#111111}.b{flex-grow:2;flex-basis:0;height:20px;background-color:#222222}</style><body><div class="row"><div class="a"></div><div class="b"></div></div></body>',
      (e, s) {
        final a = boxByBg(s, '#111111');
        final b = boxByBg(s, '#222222');
        if (a == null || b == null) return false;
        return (a.y - b.y).abs() < 0.5 &&
            (b.x - (a.x + a.w + 10)).abs() < 0.5 &&
            b.w > a.w * 1.8 &&
            a.w > 80;
      }),
  WptCase(
      'Grid/flex',
      'flex_column_media_query',
      '<style>@media (max-width:500px){.row{flex-direction:column}}.row{display:flex;gap:8px}.c{height:20px;background-color:#123456}</style><body><div class="row"><div class="c"></div><div class="c"></div></div></body>',
      (e, s) {
        final cells = s.boxes.where((b) => b.bg == '#123456').toList();
        return cells.length == 2 &&
            (cells[0].x - cells[1].x).abs() < 0.5 &&
            (cells[0].y - cells[1].y).abs() > 10;
      }),
  WptCase(
      'Grid/flex',
      'flex_wrap_wraps_overflowing_items',
      '<style>.row{display:flex;flex-wrap:wrap;width:200px;gap:10px}.c{width:110px;height:20px;background-color:#123456}</style><body><div class="row"><div class="c"></div><div class="c"></div></div></body>',
      (e, s) {
        final cells = s.boxes.where((b) => b.bg == '#123456').toList();
        return cells.length == 2 &&
            (cells[0].x - cells[1].x).abs() < 0.5 &&
            cells[1].y > cells[0].y;
      }),
  WptCase(
      'Grid/flex',
      'grid_repeat_three_equal_columns',
      '<style>.g{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}.c{height:20px;background-color:#123456}</style><body><div class="g"><div class="c"></div><div class="c"></div><div class="c"></div></div></body>',
      (e, s) {
        final cells = s.boxes.where((b) => b.bg == '#123456').toList();
        return cells.length == 3 &&
            cells.every((b) => (b.y - cells[0].y).abs() < 0.5) &&
            (cells[1].w - cells[0].w).abs() < 0.5 &&
            cells[1].x > cells[0].x &&
            cells[2].x > cells[1].x;
      }),
  WptCase(
      'Grid/flex',
      'grid_column_span_two',
      '<style>.g{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}.c{grid-column:span 2;height:20px;background-color:#123456}</style><body><div class="g"><div class="c"></div></div></body>',
      (e, s) => (boxByBg(s, '#123456')?.w ?? 0) > 200),
  WptCase(
      'Grid/flex',
      'grid_template_areas_named_placement',
      '<style>.g{display:grid;grid-template-columns:120px 1fr;grid-template-areas:"head head" "side main";gap:4px}.h{grid-area:head;height:20px;background-color:#111111}.s{grid-area:side;height:30px;background-color:#222222}.m{grid-area:main;height:30px;background-color:#333333}</style><body><div class="g"><div class="s"></div><div class="m"></div><div class="h"></div></div></body>',
      (e, s) {
        final h = boxByBg(s, '#111111');
        final side = boxByBg(s, '#222222');
        final main = boxByBg(s, '#333333');
        if (h == null || side == null || main == null) return false;
        return (h.x - side.x).abs() < 0.5 &&
            h.w > 300 &&
            main.x > side.x &&
            (main.y - side.y).abs() < 0.5;
      }),
  WptCase(
      'Grid/flex',
      'flex_order_property',
      '<style>.row{display:flex}.a{order:2;width:50px;height:20px;background-color:#111111}.b{order:-1;width:50px;height:20px;background-color:#222222}.c{order:1;width:50px;height:20px;background-color:#333333}</style><body><div class="row"><div class="a"></div><div class="b"></div><div class="c"></div></div></body>',
      (e, s) {
        final a = boxByBg(s, '#111111');
        final b = boxByBg(s, '#222222');
        final c = boxByBg(s, '#333333');
        if (a == null || b == null || c == null) return false;
        return b.x < c.x && c.x < a.x;
      }),
  WptCase(
      'Grid/flex',
      'aspect_ratio_derived_height',
      '<style>.a{width:120px;aspect-ratio:4/3;background-color:#123456}</style><body><div class="a"></div></body>',
      (e, s) {
        final a = boxByBg(s, '#123456');
        return a != null && (a.w - 120).abs() < 0.5 && (a.h - 90).abs() < 0.5;
      }),

  // -------------------------------------------------------------------------
  // Animation metadata
  // -------------------------------------------------------------------------
  WptCase(
      'Animation metadata',
      'keyframes_duration_and_frames',
      '<style>@keyframes fadeUp{from{opacity:0;transform:translateY(10px)}to{opacity:1}}.hero{animation:fadeUp 1s ease infinite;width:100px;height:30px}</style><body><div class="hero">Animated</div></body>',
      (e, s) {
        final b = s.boxes.firstWhere((b) => b.animation != null,
            orElse: () => s.boxes.first);
        final anim = b.animation;
        return anim != null &&
            (anim['duration'] as num) == 1000 &&
            (anim['frames'] as List).length == 2;
      }),
  WptCase(
      'Animation metadata',
      'animation_direction_timing_fill',
      '<style>@keyframes spin{from{opacity:0}to{opacity:1}}.a{animation:spin 1s cubic-bezier(0.2,0,0.8,1) infinite alternate-reverse both;width:20px;height:20px;background-color:#112233}</style><body><div class="a"></div></body>',
      (e, s) {
        final b = s.boxes.firstWhere((b) => b.animation != null,
            orElse: () => s.boxes.first);
        final anim = b.animation;
        return anim != null &&
            anim['direction'] == 'alternate-reverse' &&
            anim['timing'] == 'cubic-bezier(0.2,0,0.8,1)' &&
            anim['fill'] == 'both';
      }),
  WptCase(
      'Animation metadata',
      'animation_longhand_fields',
      '<style>@keyframes k{from{opacity:0}to{opacity:1}}.a{animation-name:k;animation-duration:500ms;animation-delay:200ms;animation-iteration-count:3;animation-direction:reverse;animation-timing-function:steps(4);animation-fill-mode:forwards;width:20px;height:20px;background-color:#111111}</style><body><div class="a"></div></body>',
      (e, s) {
        final b = s.boxes.firstWhere((b) => b.animation != null,
            orElse: () => s.boxes.first);
        final anim = b.animation;
        return anim != null &&
            (anim['duration'] as num) == 500 &&
            (anim['delay'] as num) == 200 &&
            (anim['iterations'] as num) == 3 &&
            anim['direction'] == 'reverse' &&
            anim['timing'] == 'steps(4)' &&
            anim['fill'] == 'forwards';
      }),
  WptCase(
      'Animation metadata',
      'transition_metadata_fields',
      '<style>.m{width:100px;height:50px;background-color:#123456;transition:opacity 300ms ease 100ms, transform 200ms linear}</style><body><div class="m"></div></body>',
      (e, s) {
        final b = boxByBg(s, '#123456');
        final tr = b?.transition;
        if (tr == null) return false;
        final props =
            (tr['properties'] as List).map((e) => '$e').toList();
        return props.contains('opacity') &&
            props.contains('transform') &&
            (tr['duration'] as num) == 300 &&
            (tr['delay'] as num) == 100 &&
            tr['timing'] == 'ease';
      }),
  WptCase(
      'Animation metadata',
      'mask_image_linear_gradient',
      '<style>.m{width:100px;height:50px;background-color:#123456;mask-image:linear-gradient(to bottom,black,transparent)}</style><body><div class="m"></div></body>',
      (e, s) {
        final mask = boxByBg(s, '#123456')?.maskImage ?? '';
        return mask.contains('linear-gradient') && mask.contains('to bottom');
      }),
  WptCase(
      'Animation metadata',
      'filter_and_clip_path_metadata',
      '<style>.f{width:100px;height:80px;background-color:#223344;filter:grayscale(50%) blur(2px);clip-path:circle(50%)}</style><body><div class="f"></div></body>',
      (e, s) {
        final b = boxByBg(s, '#223344');
        return b != null &&
            (b.filter ?? '').contains('grayscale') &&
            (b.filter ?? '').contains('blur') &&
            (b.clipPath ?? '').contains('circle');
      }),

  // -------------------------------------------------------------------------
  // SVG
  // -------------------------------------------------------------------------
  WptCase(
      'SVG',
      'svg_box_size_and_viewbox',
      '<body><svg width="24" height="24" viewBox="0 0 16 16"><path fill="#00ff00" d="M0 0h16v16H0z"/></svg></body>',
      (e, s) {
        final svgs = boxesByKind(s, 'svg');
        return svgs.length == 1 &&
            svgs.first.w == 24 &&
            svgs.first.h == 24 &&
            svgs.first.viewBox.length == 4 &&
            svgs.first.viewBox[2] == 16;
      }),
  WptCase(
      'SVG',
      'svg_current_color_fill',
      '<body style="color:#ff0000"><svg width="24" height="24" viewBox="0 0 16 16"><path fill="currentColor" d="M0 0h16v16H0z"/></svg></body>',
      (e, s) {
        final svgs = boxesByKind(s, 'svg');
        return svgs.length == 1 &&
            svgs.first.svgShapes.any((sh) => sh['fill'] == '#ff0000');
      }),
  WptCase(
      'SVG',
      'svg_group_transform',
      '<body><svg width="16" height="16" viewBox="0 0 10 10"><g transform="translate(2 2) scale(0.5)"><rect width="4" height="4" fill="#00ff00"/></g></svg></body>',
      (e, s) {
        final svgs = boxesByKind(s, 'svg');
        return svgs.length == 1 &&
            svgs.first.svgShapes.isNotEmpty &&
            svgs.first.svgShapes.any((sh) => sh['tf'] != null);
      }),
  WptCase(
      'SVG',
      'svg_multiple_shapes_fill_colors',
      '<body><svg width="20" height="20" viewBox="0 0 20 20"><rect x="0" y="0" width="8" height="8" fill="#112233"/><circle cx="14" cy="14" r="4" fill="#445566"/></svg></body>',
      (e, s) {
        final svgs = boxesByKind(s, 'svg');
        if (svgs.isEmpty) return false;
        final fills =
            svgs.first.svgShapes.map((sh) => sh['fill']).toList();
        return fills.contains('#112233') && fills.contains('#445566');
      }),

  // -------------------------------------------------------------------------
  // Canvas
  // -------------------------------------------------------------------------
  WptCase(
      'Canvas',
      'canvas_box_dimensions',
      '<body><canvas id="c" width="200" height="100"></canvas><script>const ctx=document.getElementById("c").getContext("2d"); ctx.fillRect(0,0,10,10);</script></body>',
      (e, s) {
        final cb = boxesByKind(s, 'canvas');
        return cb.length == 1 && cb.first.w == 200 && cb.first.h == 100;
      },
      detail: (e, s) =>
          'canvas=${boxesByKind(s, 'canvas').map((b) => '${b.w}x${b.h}').toList()}'),
  WptCase(
      'Canvas',
      'canvas_fill_rect_command',
      '<body><canvas id="c" width="200" height="100"></canvas><script>const ctx=document.getElementById("c").getContext("2d"); ctx.fillStyle="#ff0000"; ctx.fillRect(10,10,60,30);</script></body>',
      (e, s) {
        final cb = boxesByKind(s, 'canvas');
        if (cb.isEmpty) return false;
        final cmds = cb.first.canvasCommands;
        return cmds.any((c) =>
            c['op'] == 'fillRect' &&
            c['fill'] == '#ff0000' &&
            (c['w'] as num) == 60 &&
            (c['h'] as num) == 30);
      }),
  WptCase(
      'Canvas',
      'canvas_path_stroke_and_fill_text',
      '<body><canvas id="c" width="200" height="100"></canvas><script>const ctx=document.getElementById("c").getContext("2d"); ctx.beginPath(); ctx.moveTo(0,0); ctx.lineTo(40,20); ctx.strokeStyle="#00ff00"; ctx.lineWidth=2; ctx.stroke(); ctx.fillStyle="#0000ff"; ctx.fillText("Hi",20,80);</script></body>',
      (e, s) {
        final cb = boxesByKind(s, 'canvas');
        if (cb.isEmpty) return false;
        final cmds = cb.first.canvasCommands;
        return cmds.any((c) =>
                c['op'] == 'strokePath' && c['stroke'] == '#00ff00') &&
            cmds.any((c) => c['op'] == 'fillText' && c['text'] == 'Hi');
      },
      detail: (e, s) => 'cmds=${boxesByKind(s, 'canvas').isEmpty ? [] : boxesByKind(s, 'canvas').first.canvasCommands}'),

  // -------------------------------------------------------------------------
  // Boa JS
  // -------------------------------------------------------------------------
  WptCase(
      'Boa JS',
      'template_literal_optional_chaining_dom',
      r'<div id="m">old</div><script>const el=document.getElementById("m"); const t=el?.textContent ?? "x"; el.textContent = `modern-${1+1}-${t}`;</script>',
      (e, s) => allText(s).contains('modern-2-old')),
  WptCase(
      'Boa JS',
      'fetch_request_queue_and_promise_dom',
      r'<div id="b">idle</div><script>const out=document.getElementById("b"); fetch("/api").then(r=>r.text()).then(t=>{ out.textContent=`got:${t}`; });</script>',
      (e, s) {
        final reqs = jsonDecode(e.jsDrainRequests()) as List;
        if (reqs.isEmpty) return false;
        e.jsResolveRequest(
            (reqs.first['id'] as num).toInt(), 200, 'ok');
        return allText(e.sceneJson()).contains('got:ok');
      }),
  WptCase(
      'Boa JS',
      'create_element_append_inner_html',
      '<div id="host"></div><script>const p=document.createElement("p"); p.id="added"; p.textContent="dynamic"; document.getElementById("host").appendChild(p); const s=document.createElement("span"); s.textContent="inner"; document.getElementById("host").innerHTML += "<b>bold</b>";</script>',
      (e, s) =>
          allText(s).contains('dynamic') || allText(s).contains('bold')),
  WptCase(
      'Boa JS',
      'localstorage_bridge',
      '<div id="out">idle</div><script>localStorage.setItem("k","v"); document.getElementById("out").textContent="ls:"+localStorage.getItem("k");</script>',
      (e, s) =>
          allText(s).contains('ls:v') &&
          e.storageJson().contains('"key":"k"')),

  // -------------------------------------------------------------------------
  // DOM APIs
  // -------------------------------------------------------------------------
  WptCase(
      'DOM APIs',
      'get_computed_style_inline',
      '<div id="a" style="font-size:20px;color:rgb(1, 2, 3);display:block">x</div>',
      (e, s) {
        final out = e.jsEval(
            'const el=document.getElementById("a"); const cs=getComputedStyle(el); cs.color+"|"+cs.display+"|"+cs.fontSize;');
        return out == 'rgb(1, 2, 3)|block|20px';
      }),
  WptCase(
      'DOM APIs',
      'history_pushstate_updates_location',
      '<div id="app">start</div>',
      (e, s) {
        e.jsDrainNavigations();
        final out = e.jsEval(
            'history.pushState({page:"one"},"","/wpt-one"); JSON.stringify({href:location.href,state:history.state.page});');
        final m = jsonDecode(out) as Map<String, dynamic>;
        return m['href'] == 'https://wpt.test/wpt-one' &&
            m['state'] == 'one' &&
            e.jsDrainNavigations().trim() == '[]';
      }),
  WptCase(
      'DOM APIs',
      'blob_formdata_and_object_url',
      '<div id="out"></div>',
      (e, s) {
        final out = e.jsEval(
            'const b=new Blob(["hello ","world"],{type:"text/plain"}); const fd=new FormData(); fd.append("a","1"); fd.append("a","2"); const o=URL.createObjectURL(b); [b.size,b.type,fd.getAll("a").join(","),o.indexOf("blob:")===0].join("|");');
        return out == '11|text/plain|1,2|true';
      }),
  WptCase(
      'DOM APIs',
      'file_reader_read_as_text',
      '<div id="out"></div>',
      (e, s) {
        e.jsEval(
            'window.__frText=""; var b=new Blob(["hello world"],{type:"text/plain"}); var fr=new FileReader(); fr.onload=function(){ window.__frText=String(fr.result); }; fr.readAsText(b);');
        return e.jsEval('window.__frText') == 'hello world';
      }),
  WptCase(
      'DOM APIs',
      'selection_and_range',
      '<p id="p">Hello World</p>',
      (e, s) {
        final out = e.jsEval(
            'var t=document.getElementById("p").firstChild; var r=document.createRange(); r.setStart(t,0); r.setEnd(t,5); var sel=getSelection(); sel.removeAllRanges(); sel.addRange(r); JSON.stringify({text:sel.toString(),count:sel.rangeCount,collapsed:r.collapsed});');
        final m = jsonDecode(out) as Map<String, dynamic>;
        return m['text'] == 'Hello' &&
            m['count'] == 1 &&
            m['collapsed'] == false;
      }),
  WptCase(
      'DOM APIs',
      'mutation_observer_callback',
      '<div id="src">old</div><div id="out">idle</div>',
      (e, s) {
        e.jsEval(
            'window.__calls=0; const out=document.getElementById("out"); const obs=new MutationObserver(function(recs){ window.__calls++; out.textContent="observed:"+recs[0].type; }); obs.observe(document.getElementById("src"),{attributes:true,childList:true,subtree:true}); document.getElementById("src").setAttribute("data-k","1");');
        final st = e.jsEval('window.__calls + ":" + window.__lastType');
        return allText(e.sceneJson()).contains('observed:attributes') &&
            st.startsWith('1:');
      }),
  WptCase(
      'DOM APIs',
      'custom_elements_registry',
      '<div id="out"></div>',
      (e, s) {
        final out = e.jsEval(
            'class XFoo extends HTMLElement {} customElements.define("x-foo", XFoo); String(customElements.get("x-foo")===XFoo);');
        return out == 'true';
      }),
];

void main() {
  final engine = BrowserEngine.open();
  engine.setViewport(390, 844);
  String? group;
  final sw = Stopwatch()..start();
  for (final tc in cases) {
    if (tc.group != group) {
      group = tc.group;
      stdout.writeln('== $group ==');
    }
    final label = '${tc.group}::${tc.name}';
    try {
      engine.setUrl(tc.url);
      final scene = engine.loadHtml(tc.html);
      final ok = tc.check(engine, scene);
      if (ok) {
        passed++;
        stdout.writeln('PASS $label');
      } else {
        failed++;
        String d = '';
        try {
          d = tc.detail?.call(engine, scene) ?? '';
        } catch (_) {}
        stdout.writeln('FAIL $label ${d.isEmpty ? '' : '($d)'}');
      }
    } catch (e) {
      failed++;
      stdout.writeln('FAIL $label (error: $e)');
    }
  }
  engine.dispose();
  stdout.writeln(
      'WPT SUMMARY passed=$passed failed=$failed total=${cases.length} ms=${sw.elapsedMilliseconds}');
  exit(failed == 0 ? 0 : 1);
}

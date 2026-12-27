//! Self-contained timing benchmark for the Rust browser engine core.
//!
//! Usage:
//!   cargo build --release --bin engine_bench
//!   ./target/release/engine_bench [--quick] [--json] [--filter SUBSTR]
//!
//! Measures, using only the public engine API:
//!   * HTML parse (html5ever -> arena DOM) + inline script extraction
//!   * CSS parse / selector matching / layout for synthetic 500/2000/5000 box
//!     pages, shadow DOM + slots, tables, flex, grid and 500/2000 CSS rules
//!   * Scene JSON serialization (no binary scene codec exists yet)
//!   * Boa JS loops / DOM queries and the JS-level WebAssembly polyfill
//!   * Resident set size from /proc/self/statm (and VmHWM from status)
//!
//! Each row reports median/min/max wall-clock milliseconds over the timed
//! iterations after warmup, plus BOX count / page height validation and output
//! size where relevant. Validation failures are reported in the `ok` column
//! and JSON rows rather than aborting the whole run.

use std::cell::RefCell;
use std::env;
use std::fmt::Write as _;
use std::fs;
use std::rc::Rc;
use std::time::Instant;

use webengine::html::Document;
use webengine::js::{inline_scripts, run_scripts, JsHost};
use webengine::layout::layout_with_css_sized;
use webengine::scene::{Scene, SceneBox};

const PAGE_W: f32 = 390.0;
const PAGE_H: f32 = 844.0;

#[derive(Clone, Default)]
struct Outcome {
    valid: bool,
    boxes: Option<usize>,
    height: Option<f32>,
    nodes: Option<usize>,
    bytes: Option<usize>,
    detail: String,
}

impl Outcome {
    fn ok(mut self) -> Self {
        self.valid = true;
        self
    }
    fn fail(mut self) -> Self {
        self.valid = false;
        self
    }
}

struct Row {
    group: String,
    name: String,
    median_ms: f64,
    min_ms: f64,
    max_ms: f64,
    mean_ms: f64,
    iters: usize,
    boxes: Option<usize>,
    height: Option<f32>,
    nodes: Option<usize>,
    bytes: Option<usize>,
    rss_kb: u64,
    ok: bool,
    detail: String,
}

struct Config {
    quick: bool,
    json: bool,
    filter: Option<String>,
}

impl Config {
    fn warmup(&self) -> usize {
        if self.quick {
            1
        } else {
            2
        }
    }
    fn iters(&self) -> usize {
        if self.quick {
            2
        } else {
            5
        }
    }
    fn js_loop_n(&self) -> usize {
        if self.quick {
            20_000
        } else {
            200_000
        }
    }
    fn wasm_n(&self) -> usize {
        if self.quick {
            200
        } else {
            500
        }
    }
    fn matches(&self, group: &str, name: &str) -> bool {
        match &self.filter {
            None => true,
            Some(f) => {
                let f = f.to_ascii_lowercase();
                group.to_ascii_lowercase().contains(&f)
                    || name.to_ascii_lowercase().contains(&f)
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Synthetic inputs
// ---------------------------------------------------------------------------

fn boxes_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 72 + 1024);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str(
        "body{margin:0;font-family:sans-serif;background:#fff;color:#222}\
         #root{padding:4px}.box{height:18px;margin:1px 0;padding:2px 4px;border:1px solid #ccc}\
         .b0{background:#fafafa}.b1{background:#f5f5f5}.b2{background:#f0f0f0}.b3{background:#ebebeb}\
         .b4{background:#e8e8e8}.b5{background:#e5e5e5}.b6{background:#e2e2e2}.b7{background:#dfdfdf}",
    );
    s.push_str("</style></head><body><div id=\"root\">");
    for i in 0..n {
        let _ = write!(
            s,
            "<div class=\"box b{}\" data-i=\"{}\">Item {}</div>",
            i % 8,
            i,
            i
        );
    }
    s.push_str("</div><script>window.__bench = 1;</script></body></html>");
    s
}

/// A 500-box document that also carries a unique `r{i}` class per box, so extra
/// CSS rules `.rN` can match a subset while still forcing rule scanning.
fn rules_base_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 72 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str("body{margin:0}.item{height:14px;margin:1px 0;padding:1px 3px;border:1px solid #ddd}");
    s.push_str("</style></head><body><div id=\"root\">");
    for i in 0..n {
        let _ = write!(
            s,
            "<div class=\"item r{}\" id=\"i{}\">Row {}</div>",
            i, i, i
        );
    }
    s.push_str("</div></body></html>");
    s
}

fn css_rules(k: usize) -> String {
    let mut s = String::with_capacity(k * 52 + 16);
    for i in 0..k {
        let _ = write!(
            s,
            ".r{i}{{color:rgb({},{},{});padding-left:{}px}}\n",
            (i * 17) % 255,
            (i * 31) % 255,
            (i * 47) % 255,
            i % 5
        );
    }
    s
}

fn shadow_slots_html(hosts: usize) -> String {
    let mut s = String::with_capacity(hosts * 420 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str("body{margin:0}.host{display:block;margin:2px 0;border:1px solid #ccc}");
    s.push_str("</style></head><body><div id=\"root\">");
    for i in 0..hosts {
        let _ = write!(
            s,
            "<div class=\"host\" id=\"h{i}\">\
             <template shadowrootmode=\"open\"><style>\
             :host{{display:block;padding:2px}} .sh{{padding:2px;border:1px solid #ddd}} \
             ::slotted(span){{color:#b00}}</style>\
             <div class=\"sh\"><slot></slot><em>s{i}</em></div></template>\
             <span class=\"light\">L{i}</span>\
             <div class=\"host\" id=\"hi{i}\"><template shadowrootmode=\"open\"><style>\
             .sh2{{padding:1px}}</style><div class=\"sh2\"><slot></slot><b>i{i}</b></div>\
             </template><span>IN{i}</span></div></div>",
            i = i
        );
    }
    s.push_str("</div></body></html>");
    s
}

fn table_html(rows: usize, cols: usize) -> String {
    let mut s = String::with_capacity(rows * cols * 48 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str(
        "body{margin:0}table{border-collapse:collapse;width:100%}\
         th,td{border:1px solid #bbb;padding:2px 3px;font-size:11px}",
    );
    s.push_str("</style></head><body><table><thead><tr>");
    for c in 0..cols {
        let _ = write!(s, "<th>H{c}</th>");
    }
    s.push_str("</tr></thead><tbody>");
    for r in 0..rows {
        s.push_str("<tr>");
        for c in 0..cols {
            let _ = write!(s, "<td>r{r}c{c}</td>");
        }
        s.push_str("</tr>");
    }
    s.push_str("</tbody></table></body></html>");
    s
}

fn flex_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 60 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str(
        "body{margin:0}.flex{display:flex;flex-wrap:wrap;gap:4px;padding:4px}\
         .fi{width:44px;height:18px;margin:2px;background:#eef;border:1px solid #99c}",
    );
    s.push_str("</style></head><body><div class=\"flex\" id=\"root\">");
    for i in 0..n {
        let _ = write!(s, "<div class=\"fi\">F{i}</div>");
    }
    s.push_str("</div></body></html>");
    s
}

fn grid_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 60 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str(
        "body{margin:0}.grid{display:grid;grid-template-columns:repeat(10,1fr);gap:4px;padding:4px}\
         .gi{height:18px;background:#efe;border:1px solid #9c9}",
    );
    s.push_str("</style></head><body><div class=\"grid\" id=\"root\">");
    for i in 0..n {
        let _ = write!(s, "<div class=\"gi\">G{i}</div>");
    }
    s.push_str("</div></body></html>");
    s
}

fn dom_query_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 40 + 256);
    s.push_str("<html><body><div id=\"root\">");
    for i in 0..n {
        let _ = write!(s, "<div class=\"item\" id=\"item-{i}\">Item {i}</div>");
    }
    s.push_str("</div></body></html>");
    s
}

// ---------------------------------------------------------------------------
// Validation and measurement
// ---------------------------------------------------------------------------

fn scene_finite(scene: &Scene) -> Result<(), String> {
    if !scene.width.is_finite() || !scene.height.is_finite() {
        return Err(format!(
            "non-finite scene size {}x{}",
            scene.width, scene.height
        ));
    }
    if scene.height < 0.0 {
        return Err(format!("negative scene height {}", scene.height));
    }
    for (idx, b) in scene.boxes.iter().enumerate() {
        if !(b.x.is_finite() && b.y.is_finite() && b.w.is_finite() && b.h.is_finite()) {
            return Err(format!(
                "box {idx} has non-finite geometry ({},{},{},{})",
                b.x, b.y, b.w, b.h
            ));
        }
        if b.w < 0.0 || b.h < 0.0 {
            return Err(format!(
                "box {idx} has negative size ({}x{})",
                b.w, b.h
            ));
        }
    }
    Ok(())
}

fn scene_outcome(scene: &Scene, min_boxes: usize) -> Outcome {
    let mut out = Outcome {
        boxes: Some(scene.boxes.len()),
        height: Some(scene.height),
        ..Outcome::default()
    };
    if let Err(e) = scene_finite(scene) {
        out.detail = e;
        return out.fail();
    }
    if scene.boxes.len() < min_boxes {
        out.detail = format!(
            "expected at least {min_boxes} boxes, got {}",
            scene.boxes.len()
        );
        return out.fail();
    }
    if scene.height <= 0.0 {
        out.detail = format!("expected positive height, got {}", scene.height);
        return out.fail();
    }
    out.ok()
}

fn layout_outcome(scene: &Scene, min_boxes: usize) -> Outcome {
    scene_outcome(scene, min_boxes)
}

fn read_rss_kb() -> u64 {
    // sysconf(_SC_PAGESIZE) == 30 on Linux; fall back to 4 KiB.
    let page_kb: u64 = unsafe {
        let ps = sysconf(30);
        if ps > 0 {
            (ps as u64) / 1024
        } else {
            4
        }
    };
    if let Ok(statm) = fs::read_to_string("/proc/self/statm") {
        if let Some(resident) = statm.split_whitespace().nth(1) {
            if let Ok(pages) = resident.parse::<u64>() {
                return pages.saturating_mul(page_kb.max(1));
            }
        }
    }
    0
}

fn read_peak_rss_kb() -> u64 {
    if let Ok(status) = fs::read_to_string("/proc/self/status") {
        for line in status.lines() {
            if let Some(rest) = line.strip_prefix("VmHWM:") {
                if let Some(kb) = rest.split_whitespace().next() {
                    if let Ok(v) = kb.parse::<u64>() {
                        return v;
                    }
                }
            }
        }
    }
    0
}

extern "C" {
    fn sysconf(name: i32) -> i64;
}

fn measure<F>(cfg: &Config, group: &str, name: &str, mut f: F) -> Row
where
    F: FnMut() -> Outcome,
{
    // Warmup (not timed, results discarded).
    let mut last = Outcome::default();
    for _ in 0..cfg.warmup() {
        last = f();
    }
    let iters = cfg.iters();
    let mut samples = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        let out = f();
        let dt = t0.elapsed();
        samples.push(dt.as_secs_f64() * 1000.0);
        last = out;
    }
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let min_ms = samples[0];
    let max_ms = *samples.last().unwrap_or(&0.0);
    let median_ms = if samples.len() % 2 == 1 {
        samples[samples.len() / 2]
    } else {
        (samples[samples.len() / 2 - 1] + samples[samples.len() / 2]) / 2.0
    };
    let mean_ms = samples.iter().sum::<f64>() / samples.len().max(1) as f64;
    Row {
        group: group.to_string(),
        name: name.to_string(),
        median_ms,
        min_ms,
        max_ms,
        mean_ms,
        iters,
        boxes: last.boxes,
        height: last.height,
        nodes: last.nodes,
        bytes: last.bytes,
        rss_kb: read_rss_kb(),
        ok: last.valid,
        detail: last.detail,
    }
}

// ---------------------------------------------------------------------------
// Benchmark fixtures
// ---------------------------------------------------------------------------

fn bench_html(cfg: &Config, rows: &mut Vec<Row>) {
    for n in [500usize, 2000, 5000] {
        let name = format!("html_parse_{n}");
        if !cfg.matches("html", &name) {
            continue;
        }
        let src = boxes_html(n);
        rows.push(measure(cfg, "html", &name, || {
            let doc = Document::parse(&src);
            let scripts = inline_scripts(&doc);
            let mut out = Outcome {
                nodes: Some(doc.nodes.len()),
                detail: format!("scripts={}", scripts.len()),
                ..Outcome::default()
            };
            if doc.nodes.len() < n {
                out.detail = format!("expected >= {n} nodes, got {}", doc.nodes.len());
                return out.fail();
            }
            if scripts.len() != 1 || scripts[0].trim() != "window.__bench = 1;" {
                out.detail = format!("unexpected inline scripts: {:?}", scripts);
                return out.fail();
            }
            out.ok()
        }));
    }
}

fn bench_layout(cfg: &Config, rows: &mut Vec<Row>) {
    for n in [500usize, 2000, 5000] {
        let name = format!("layout_boxes_{n}");
        if !cfg.matches("layout", &name) {
            continue;
        }
        let src = boxes_html(n);
        let doc = Document::parse(&src);
        rows.push(measure(cfg, "layout", &name, || {
            let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
            let out = layout_outcome(&scene, n);
            drop(scene);
            out
        }));
    }
}

fn bench_css(cfg: &Config, rows: &mut Vec<Row>) {
    let doc = Document::parse(&rules_base_html(500));
    for rules_n in [500usize, 2000] {
        let name = format!("css_rules_{rules_n}");
        if !cfg.matches("css", &name) {
            continue;
        }
        let extra_css = css_rules(rules_n);
        rows.push(measure(cfg, "css", &name, || {
            let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, &extra_css);
            let out = layout_outcome(&scene, 500);
            drop(scene);
            out
        }));
    }
}

fn bench_features(cfg: &Config, rows: &mut Vec<Row>) {
    if cfg.matches("features", "layout_shadow_slots") {
        let src = shadow_slots_html(64);
        let doc = Document::parse(&src);
        let shadow_count = doc.shadow_roots.len();
        rows.push(measure(cfg, "features", "layout_shadow_slots", || {
            let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
            let mut out = layout_outcome(&scene, 200);
            if out.valid && shadow_count < 128 {
                out.valid = false;
                out.detail = format!(
                    "expected >= 128 shadow roots in fixture, found {shadow_count}"
                );
            }
            if out.valid {
                out.detail = format!("{shadow_count} shadow roots");
            }
            drop(scene);
            out
        }));
    }

    if cfg.matches("features", "layout_table_500_cells") {
        let src = table_html(50, 10);
        let doc = Document::parse(&src);
        rows.push(measure(cfg, "features", "layout_table_500_cells", || {
            let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
            let out = layout_outcome(&scene, 400);
            drop(scene);
            out
        }));
    }

    if cfg.matches("features", "layout_flex_500") {
        let src = flex_html(500);
        let doc = Document::parse(&src);
        rows.push(measure(cfg, "features", "layout_flex_500", || {
            let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
            let out = layout_outcome(&scene, 500);
            drop(scene);
            out
        }));
    }

    if cfg.matches("features", "layout_grid_500") {
        let src = grid_html(500);
        let doc = Document::parse(&src);
        rows.push(measure(cfg, "features", "layout_grid_500", || {
            let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
            let out = layout_outcome(&scene, 500);
            drop(scene);
            out
        }));
    }
}

fn bench_scene(cfg: &Config, rows: &mut Vec<Row>) {
    for n in [500usize, 2000, 5000] {
        let json_name = format!("scene_json_{n}");
        let enc_name = format!("scene_binary_encode_{n}");
        let dec_name = format!("scene_binary_decode_{n}");
        let want_json = cfg.matches("scene", &json_name);
        let want_enc = cfg.matches("scene", &enc_name);
        let want_dec = cfg.matches("scene", &dec_name);
        if !(want_json || want_enc || want_dec) {
            continue;
        }
        let doc = Document::parse(&boxes_html(n));
        let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
        let pre = scene_outcome(&scene, n);
        if !pre.valid {
            rows.push(Row {
                group: "scene".into(),
                name: json_name,
                median_ms: f64::NAN,
                min_ms: f64::NAN,
                max_ms: f64::NAN,
                mean_ms: f64::NAN,
                iters: 0,
                boxes: pre.boxes,
                height: pre.height,
                nodes: None,
                bytes: None,
                rss_kb: read_rss_kb(),
                ok: false,
                detail: format!("setup layout invalid: {}", pre.detail),
            });
            continue;
        }
        if want_json {
            rows.push(measure(cfg, "scene", &json_name, || {
                let json = scene.to_json();
                let mut out = Outcome {
                    boxes: Some(scene.boxes.len()),
                    height: Some(scene.height),
                    bytes: Some(json.len()),
                    ..Outcome::default()
                };
                if !json.starts_with("{\"width\":") || !json.ends_with('}') {
                    out.detail = "JSON shape mismatch".into();
                    return out.fail();
                }
                if !json.contains("\"boxes\":[") {
                    out.detail = "missing boxes array".into();
                    return out.fail();
                }
                out.ok()
            }));
        }
        if want_enc || want_dec {
            let sample = scene.to_binary();
            let roundtrip_ok = match Scene::from_binary(&sample) {
                Ok(decoded) => {
                    let o = scene_outcome(&decoded, n);
                    o.valid && decoded.boxes.len() == scene.boxes.len()
                }
                Err(_) => false,
            };
            if want_enc {
                rows.push(measure(cfg, "scene", &enc_name, || {
                    let bytes = scene.to_binary();
                    let mut out = Outcome {
                        boxes: Some(scene.boxes.len()),
                        height: Some(scene.height),
                        bytes: Some(bytes.len()),
                        detail: if roundtrip_ok {
                            String::new()
                        } else {
                            "binary roundtrip failed".into()
                        },
                        ..Outcome::default()
                    };
                    if bytes.len() < 24 || !roundtrip_ok {
                        if out.detail.is_empty() {
                            out.detail = format!("binary output too short: {}", bytes.len());
                        }
                        return out.fail();
                    }
                    out.ok()
                }));
            }
            if want_dec {
                rows.push(measure(cfg, "scene", &dec_name, || {
                    match Scene::from_binary(&sample) {
                        Ok(decoded) => {
                            let mut out = scene_outcome(&decoded, n);
                            out.bytes = Some(sample.len());
                            if !out.valid {
                                return out;
                            }
                            if decoded.boxes.len() != scene.boxes.len() {
                                out.valid = false;
                                out.detail = format!(
                                    "decoded {} boxes, expected {}",
                                    decoded.boxes.len(),
                                    scene.boxes.len()
                                );
                            }
                            out
                        }
                        Err(e) => Outcome {
                            bytes: Some(sample.len()),
                            detail: format!("decode error: {e}"),
                            ..Outcome::default()
                        }
                        .fail(),
                    }
                }));
            }
        }
    }
}

fn bench_js(cfg: &Config, rows: &mut Vec<Row>) {
    let loop_n = cfg.js_loop_n();
    let loop_name = format!("js_loop_{}", if loop_n >= 1000 { format!("{}k", loop_n / 1000) } else { loop_n.to_string() });
    if cfg.matches("js", &loop_name) {
        let expected_sum: i128 = loop_n as i128 * (loop_n as i128 + 1) / 2;
        let script = format!(
            "var s = 0; for (var i = 1; i <= {loop_n}; i++) {{ s += i; }} console.log(String(s));"
        );
        let doc_template = Document::parse("<html><body><div id=\"out\">0</div></body></html>");
        rows.push(measure(cfg, "js", &loop_name, || {
            let doc = Rc::new(RefCell::new(doc_template.clone()));
            let mut host = JsHost::default();
            run_scripts(
                doc,
                "https://bench.test/",
                &mut host,
                &[script.clone()],
            );
            let mut out = Outcome::default();
            if let Some(err) = &host.last_error {
                out.detail = format!("JS error: {err}");
                return out.fail();
            }
            let won = host.logs.iter().any(|l| l.trim() == format!("[boa] {expected_sum}"));
            if !won {
                out.detail = format!("unexpected logs: {:?}", host.logs);
                return out.fail();
            }
            out.ok()
        }));
    }

    let dom_n = 200usize;
    let dom_name = "js_dom_query";
    if cfg.matches("js", dom_name) {
        let html = dom_query_html(dom_n);
        let doc_template = Document::parse(&html);
        let script = r#"
            var items = document.querySelectorAll('.item');
            var total = 0;
            for (var i = 0; i < items.length; i++) { total += items[i].textContent.length; }
            var byId = document.getElementById('item-100');
            if (byId) { byId.textContent = 'updated'; }
            console.log(items.length + ':' + total + ':' + (byId ? byId.textContent : 'missing'));
        "#
        .to_string();
        rows.push(measure(cfg, "js", dom_name, || {
            let doc = Rc::new(RefCell::new(doc_template.clone()));
            let mut host = JsHost::default();
            run_scripts(
                doc,
                "https://bench.test/",
                &mut host,
                &[script.clone()],
            );
            let mut out = Outcome {
                nodes: Some(dom_n),
                ..Outcome::default()
            };
            if let Some(err) = &host.last_error {
                out.detail = format!("JS error: {err}");
                return out.fail();
            }
            let ok = host.logs.iter().any(|l| {
                l.starts_with(&format!("[boa] {dom_n}:")) && l.ends_with(":updated")
            });
            if !ok {
                out.detail = format!("unexpected logs: {:?}", host.logs);
                return out.fail();
            }
            out.ok()
        }));
    }

    let wasm_n = cfg.wasm_n();
    let wasm_name = "js_wasm_sum_loop";
    if cfg.matches("js", wasm_name) {
        // Module exports `sum(n)` = 1+2+...+n using a wasm loop (same module
        // shape the Boa WASM tests use). The engine implements WebAssembly at
        // the JS level inside Boa, not as a native wasm engine.
        let bytes = "0,97,115,109,1,0,0,0,1,13,2,96,1,127,1,127,96,3,127,127,127,1,127,3,4,3,0,0,1,7,22,3,3,115,117,109,0,0,6,99,104,111,111,115,101,0,1,3,115,101,108,0,2,10,84,3,37,1,1,127,65,0,33,1,2,64,3,64,32,0,69,13,1,32,1,32,0,106,33,1,32,0,65,1,107,33,0,12,0,11,11,32,1,11,34,1,1,127,2,64,2,64,2,64,32,0,14,2,0,1,2,11,65,10,33,1,12,1,11,65,20,33,1,12,0,11,32,1,11,9,0,32,0,32,1,32,2,27,11";
        let expected: u64 = wasm_n as u64 * (wasm_n as u64 + 1) / 2;
        let script = format!(
            "const bytes = new Uint8Array([{bytes}]);\
             const mod = new WebAssembly.Module(bytes);\
             const e = new WebAssembly.Instance(mod).exports;\
             console.log(String(e.sum({wasm_n})));"
        );
        let doc_template = Document::parse("<html><body></body></html>");
        rows.push(measure(cfg, "js", wasm_name, || {
            let doc = Rc::new(RefCell::new(doc_template.clone()));
            let mut host = JsHost::default();
            run_scripts(
                doc,
                "https://bench.test/",
                &mut host,
                &[script.clone()],
            );
            let mut out = Outcome::default();
            if let Some(err) = &host.last_error {
                out.detail = format!("WASM JS error: {err}");
                return out.fail();
            }
            let ok = host.logs.iter().any(|l| l.trim() == format!("[boa] {expected}"));
            if !ok {
                out.detail = format!("unexpected logs: {:?}", host.logs);
                return out.fail();
            }
            out.ok()
        }));
    }
}

// ---------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------

fn print_table(rows: &[Row], quick: bool) {
    println!(
        "engine_bench ({}{})",
        if quick { "quick, " } else { "" },
        format!(
            "{}-{} / profile={}",
            env::consts::OS,
            env::consts::ARCH,
            if cfg!(debug_assertions) { "debug" } else { "release" }
        )
    );
    println!(
        "RSS now {} kB, peak {} kB; SceneBox struct {} B; rows with invalid geometry/checks marked !",
        read_rss_kb(),
        read_peak_rss_kb(),
        std::mem::size_of::<SceneBox>()
    );
    println!();
    println!(
        "{:<9} {:<24} {:>6} {:>10} {:>10} {:>10} {:>10} {:>5} {:>8} {:>9} {:<3} {}",
        "GROUP", "BENCHMARK", "BOXES", "HEIGHT", "MEDIAN_MS", "MIN_MS", "MAX_MS", "ITERS", "RSS_KB", "BYTES", "OK", "NOTE"
    );
    for r in rows {
        let boxes = r
            .boxes
            .map(|v| v.to_string())
            .unwrap_or_else(|| "-".to_string());
        let height = r
            .height
            .map(|v| format!("{v:.1}"))
            .unwrap_or_else(|| "-".to_string());
        let bytes = r
            .bytes
            .map(|v| v.to_string())
            .unwrap_or_else(|| "-".to_string());
        let note = if r.detail.is_empty() {
            r.nodes
                .map(|n| format!("nodes={n}"))
                .unwrap_or_default()
        } else if let Some(n) = r.nodes {
            format!("nodes={n}; {}", r.detail)
        } else {
            r.detail.clone()
        };
        println!(
            "{:<9} {:<24} {:>6} {:>10} {:>10.3} {:>10.3} {:>10.3} {:>5} {:>8} {:>9} {:<3} {}",
            r.group,
            r.name,
            boxes,
            height,
            r.median_ms,
            r.min_ms,
            r.max_ms,
            r.iters,
            r.rss_kb,
            bytes,
            if r.ok { "ok" } else { "ERR" },
            note
        );
    }
    println!();
    println!(
        "Notes: layout/html rows include fixture validation after timing; JS rows include \
         parsing/cloning the small document and creating a fresh Boa realm. WebAssembly is \
         emulated in JS inside Boa. Scene binary rows encode/decode via Scene::to_binary / \
         from_binary (docs/scene_protocol.md); JSON remains the FFI string API."
    );
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

fn print_json(rows: &[Row], cfg: &Config) {
    let mut s = String::new();
    s.push('{');
    let _ = write!(
        s,
        "\"tool\":\"engine_bench\",\"quick\":{},\"filter\":{},\"os\":\"{}\",\"arch\":\"{}\",\
         \"debug_assertions\":{},\"profile\":\"{}\",\"page_width\":{},\"page_height\":{},\
         \"rss_kb\":{},\"peak_rss_kb\":{},\"scene_box_struct_bytes\":{},\
         \"scene_binary_codec\":true,\"rows\":[",
        cfg.quick,
        cfg.filter
            .as_ref()
            .map(|f| format!("\"{}\"", json_escape(f)))
            .unwrap_or_else(|| "null".to_string()),
        env::consts::OS,
        env::consts::ARCH,
        cfg!(debug_assertions),
        if cfg!(debug_assertions) { "debug" } else { "release" },
        PAGE_W,
        PAGE_H,
        read_rss_kb(),
        read_peak_rss_kb(),
        std::mem::size_of::<SceneBox>(),
    );
    for (i, r) in rows.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push('{');
        let num = |v: f64| {
            if v.is_finite() {
                format!("{v:.4}")
            } else {
                "null".to_string()
            }
        };
        let _ = write!(
            s,
            "\"group\":\"{}\",\"name\":\"{}\",\"median_ms\":{},\"min_ms\":{},\
             \"max_ms\":{},\"mean_ms\":{},\"iters\":{},",
            json_escape(&r.group),
            json_escape(&r.name),
            num(r.median_ms),
            num(r.min_ms),
            num(r.max_ms),
            num(r.mean_ms),
            r.iters
        );
        match r.boxes {
            Some(v) => {
                let _ = write!(s, "\"boxes\":{v},");
            }
            None => s.push_str("\"boxes\":null,"),
        }
        match r.height {
            Some(v) if v.is_finite() => {
                let _ = write!(s, "\"height\":{v:.2},");
            }
            _ => s.push_str("\"height\":null,"),
        }
        match r.nodes {
            Some(v) => {
                let _ = write!(s, "\"nodes\":{v},");
            }
            None => s.push_str("\"nodes\":null,"),
        }
        match r.bytes {
            Some(v) => {
                let _ = write!(s, "\"bytes\":{v},");
            }
            None => s.push_str("\"bytes\":null,"),
        }
        let _ = write!(
            s,
            "\"rss_kb\":{},\"ok\":{},\"detail\":\"{}\"}}",
            r.rss_kb,
            r.ok,
            json_escape(&r.detail)
        );
    }
    s.push_str("]}");
    println!("{s}");
}

fn main() {
    let mut cfg = Config {
        quick: false,
        json: false,
        filter: None,
    };
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--quick" => cfg.quick = true,
            "--json" => cfg.json = true,
            "--filter" => {
                cfg.filter = Some(
                    args.next()
                        .expect("--filter requires a substring argument"),
                );
            }
            other if other.starts_with("--filter=") => {
                cfg.filter = Some(other["--filter=".len()..].to_string());
            }
            "--help" | "-h" => {
                eprintln!(
                    "Usage: engine_bench [--quick] [--json] [--filter SUBSTR]\n\
                     \n\
                     --quick       1 warmup + 2 timed iterations, smaller JS/WASM loop counts\n\
                     --json        machine-readable JSON output (no table)\n\
                     --filter S    only run benchmarks whose group or name contains S"
                );
                return;
            }
            other => {
                eprintln!("unknown argument: {other}");
                std::process::exit(2);
            }
        }
    }

    let _ = read_rss_kb();
    let mut rows: Vec<Row> = Vec::new();
    bench_html(&cfg, &mut rows);
    bench_layout(&cfg, &mut rows);
    bench_css(&cfg, &mut rows);
    bench_features(&cfg, &mut rows);
    bench_scene(&cfg, &mut rows);
    bench_js(&cfg, &mut rows);

    if cfg.json {
        print_json(&rows, &cfg);
    } else {
        print_table(&rows, cfg.quick);
    }
    if rows.iter().any(|r| !r.ok) {
        std::process::exit(1);
    }
}

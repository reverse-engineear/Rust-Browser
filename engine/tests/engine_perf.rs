//! Deterministic performance sanity tests for the Rust engine core.
//!
//! These are not microbenchmarks: they use fixed synthetic inputs and generous
//! wall-clock ceilings to catch accidental super-linear blowups in HTML
//! parsing, CSS rule matching, layout (boxes, shadow DOM/slots, tables, flex,
//! grid), scene JSON serialization and Boa script execution. Geometry checks
//! are deterministic; timing checks only assert coarse scaling/budget bounds.
//!
//! Run with: cargo test --release --test engine_perf -- --nocapture

use std::cell::RefCell;
use std::fmt::Write as _;
use std::rc::Rc;
use std::time::{Duration, Instant};

use webengine::html::Document;
use webengine::js::{inline_scripts, run_scripts, JsHost};
use webengine::layout::layout_with_css_sized;
use webengine::scene::Scene;

const PAGE_W: f32 = 390.0;
const PAGE_H: f32 = 844.0;

fn boxes_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 72 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str(
        "body{margin:0}#root{padding:4px}\
         .box{height:18px;margin:1px 0;padding:2px 4px;border:1px solid #ccc}\
         .b0{background:#fafafa}.b1{background:#f0f0f0}.b2{background:#e8e8e8}",
    );
    s.push_str("</style></head><body><div id=\"root\">");
    for i in 0..n {
        let _ = write!(
            s,
            "<div class=\"box b{}\" data-i=\"{}\">Item {}</div>",
            i % 3,
            i,
            i
        );
    }
    s.push_str("</div><script>window.__perf = 1;</script></body></html>");
    s
}

fn rules_base_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 64 + 256);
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
    let mut s = String::with_capacity(k * 48 + 16);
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
    s.push_str("<!doctype html><html><head><style>body{margin:0}.host{display:block;margin:2px 0}</style></head><body>");
    for i in 0..hosts {
        let _ = write!(
            s,
            "<div class=\"host\" id=\"h{i}\">\
             <template shadowrootmode=\"open\"><style>:host{{display:block;padding:2px}} \
             .sh{{padding:2px;border:1px solid #ddd}} ::slotted(span){{color:#b00}}</style>\
             <div class=\"sh\"><slot></slot><em>s{i}</em></div></template>\
             <span class=\"light\">L{i}</span>\
             <div class=\"host\" id=\"hi{i}\"><template shadowrootmode=\"open\">\
             <style>.sh2{{padding:1px}}</style>\
             <div class=\"sh2\"><slot></slot><b>i{i}</b></div></template>\
             <span>IN{i}</span></div></div>",
            i = i
        );
    }
    s.push_str("</body></html>");
    s
}

fn table_html(rows: usize, cols: usize) -> String {
    let mut s = String::with_capacity(rows * cols * 40 + 512);
    s.push_str("<!doctype html><html><head><style>");
    s.push_str("body{margin:0}table{border-collapse:collapse;width:100%}th,td{border:1px solid #bbb;padding:2px 3px;font-size:11px}");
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
    let mut s = String::with_capacity(n * 56 + 512);
    s.push_str("<!doctype html><html><head><style>body{margin:0}\
        .flex{display:flex;flex-wrap:wrap;gap:4px;padding:4px}\
        .fi{width:44px;height:18px;margin:2px;background:#eef;border:1px solid #99c}\
        </style></head><body><div class=\"flex\">");
    for i in 0..n {
        let _ = write!(s, "<div class=\"fi\">F{i}</div>");
    }
    s.push_str("</div></body></html>");
    s
}

fn grid_html(n: usize) -> String {
    let mut s = String::with_capacity(n * 56 + 512);
    s.push_str("<!doctype html><html><head><style>body{margin:0}\
        .grid{display:grid;grid-template-columns:repeat(10,1fr);gap:4px;padding:4px}\
        .gi{height:18px;background:#efe;border:1px solid #9c9}\
        </style></head><body><div class=\"grid\">");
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

fn assert_scene_finite(scene: &Scene, label: &str, min_boxes: usize) {
    assert!(
        scene.width.is_finite() && scene.height.is_finite(),
        "{label}: non-finite scene size {}x{}",
        scene.width,
        scene.height
    );
    assert!(
        scene.height > 0.0,
        "{label}: expected positive height, got {}",
        scene.height
    );
    assert!(
        scene.boxes.len() >= min_boxes,
        "{label}: expected >= {min_boxes} boxes, got {}",
        scene.boxes.len()
    );
    for (i, b) in scene.boxes.iter().enumerate() {
        assert!(
            b.x.is_finite() && b.y.is_finite() && b.w.is_finite() && b.h.is_finite(),
            "{label}: box {i} has non-finite geometry ({},{},{},{})",
            b.x,
            b.y,
            b.w,
            b.h
        );
        assert!(
            b.w >= 0.0 && b.h >= 0.0,
            "{label}: box {i} has negative size ({}x{})",
            b.w,
            b.h
        );
    }
}

fn timed_best<F: FnMut() -> Scene>(runs: usize, mut f: F) -> (Duration, Scene) {
    let mut best = Duration::from_secs(u64::MAX / 2);
    let mut last = f();
    for _ in 0..runs.max(1) {
        let t0 = Instant::now();
        last = f();
        let dt = t0.elapsed();
        if dt < best {
            best = dt;
        }
    }
    (best, last)
}

#[test]
fn large_document_parse_layout_scaling_stays_bounded() {
    let sizes = [500usize, 2000, 5000];
    let mut timings = Vec::new();
    for &n in &sizes {
        let src = boxes_html(n);
        let t0 = Instant::now();
        let doc = Document::parse(&src);
        let scripts = inline_scripts(&doc);
        let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
        let elapsed = t0.elapsed();
        assert!(
            doc.nodes.len() >= n,
            "n={n}: parsed only {} nodes",
            doc.nodes.len()
        );
        assert_eq!(scripts.len(), 1, "n={n}: inline script extraction");
        assert_eq!(scripts[0].trim(), "window.__perf = 1;");
        assert_scene_finite(&scene, &format!("boxes_{n}"), n);

        let budget = Duration::from_millis(20_000 + n as u64 * 4);
        assert!(
            elapsed <= budget,
            "n={n}: parse+layout took {:?}, over budget {:?}",
            elapsed,
            budget
        );
        eprintln!("boxes_{n}: parse+inline+layout {:?}, {} boxes", elapsed, scene.boxes.len());
        timings.push((n, elapsed));
    }

    // Linear scaling would be ~10x from 500 to 5000 boxes; a 100x blowup would
    // be quadratic. Allow generous additive slack, but reject > 40x growth.
    let small = timings[0].1;
    let large = timings[2].1;
    let threshold = small * 40 + Duration::from_millis(2_000);
    assert!(
        large <= threshold,
        "super-linear layout growth suspected: 500 boxes {:?}, 5000 boxes {:?}, threshold {:?}",
        small,
        large,
        threshold
    );
}

#[test]
fn css_rule_scaling_stays_bounded_and_finite() {
    let doc = Document::parse(&rules_base_html(500));
    let (t500, scene500) = timed_best(2, || {
        layout_with_css_sized(&doc, PAGE_W, PAGE_H, &css_rules(500))
    });
    assert_scene_finite(&scene500, "css_rules_500", 500);

    let (t2000, scene2000) = timed_best(2, || {
        layout_with_css_sized(&doc, PAGE_W, PAGE_H, &css_rules(2000))
    });
    assert_scene_finite(&scene2000, "css_rules_2000", 500);

    assert!(
        t500 <= Duration::from_millis(20_000),
        "500 CSS rules layout took {:?}",
        t500
    );
    assert!(
        t2000 <= Duration::from_millis(30_000),
        "2000 CSS rules layout took {:?}",
        t2000
    );
    // 4x rules should stay well under quadratic (16x): allow 10x + slack.
    let threshold = t500 * 10 + Duration::from_millis(1_000);
    assert!(
        t2000 <= threshold,
        "CSS rule matching growth suspicious: 500 rules {:?}, 2000 rules {:?}, threshold {:?}",
        t500,
        t2000,
        threshold
    );
    eprintln!(
        "css_rules_500 {:?} ({} boxes), css_rules_2000 {:?} ({} boxes)",
        t500,
        scene500.boxes.len(),
        t2000,
        scene2000.boxes.len()
    );
}

#[test]
fn shadow_slots_tables_flex_grid_layout_are_deterministic_and_finite() {
    // Shadow DOM + nested slots.
    let shadow_src = shadow_slots_html(64);
    let doc = Document::parse(&shadow_src);
    assert!(
        doc.shadow_roots.len() >= 128,
        "expected >=128 shadow roots, got {}",
        doc.shadow_roots.len()
    );
    let (t_shadow, shadow_scene) = timed_best(2, || {
        layout_with_css_sized(&doc, PAGE_W, PAGE_H, "")
    });
    assert_scene_finite(&shadow_scene, "shadow_slots", 200);
    assert!(
        t_shadow <= Duration::from_millis(20_000),
        "shadow/slots layout took {:?}",
        t_shadow
    );

    // Re-layout must be deterministic.
    let shadow_again = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
    assert_eq!(shadow_scene.boxes.len(), shadow_again.boxes.len());
    assert_eq!(shadow_scene.height, shadow_again.height);

    // Table fallback layout.
    let table_doc = Document::parse(&table_html(50, 10));
    let (t_table, table_scene) = timed_best(2, || {
        layout_with_css_sized(&table_doc, PAGE_W, PAGE_H, "")
    });
    assert_scene_finite(&table_scene, "table_500_cells", 400);
    assert!(
        t_table <= Duration::from_millis(20_000),
        "table layout took {:?}",
        t_table
    );

    // Flex layout.
    let flex_doc = Document::parse(&flex_html(500));
    let (t_flex, flex_scene) = timed_best(2, || {
        layout_with_css_sized(&flex_doc, PAGE_W, PAGE_H, "")
    });
    assert_scene_finite(&flex_scene, "flex_500", 500);
    assert!(
        t_flex <= Duration::from_millis(20_000),
        "flex layout took {:?}",
        t_flex
    );

    // Grid layout.
    let grid_doc = Document::parse(&grid_html(500));
    let (t_grid, grid_scene) = timed_best(2, || {
        layout_with_css_sized(&grid_doc, PAGE_W, PAGE_H, "")
    });
    assert_scene_finite(&grid_scene, "grid_500", 500);
    assert!(
        t_grid <= Duration::from_millis(20_000),
        "grid layout took {:?}",
        t_grid
    );

    // Resizing the viewport reflows without non-finite geometry.
    let narrow = layout_with_css_sized(&grid_doc, 320.0, 844.0, "");
    assert_scene_finite(&narrow, "grid_500_narrow", 500);
    assert_eq!(narrow.width, 320.0);

    eprintln!(
        "shadow {:?} ({} boxes), table {:?} ({} boxes), flex {:?} ({} boxes), grid {:?} ({} boxes)",
        t_shadow,
        shadow_scene.boxes.len(),
        t_table,
        table_scene.boxes.len(),
        t_flex,
        flex_scene.boxes.len(),
        t_grid,
        grid_scene.boxes.len()
    );
}

#[test]
fn scene_json_for_large_document_is_finite_and_bounded() {
    let doc = Document::parse(&boxes_html(2000));
    let scene = layout_with_css_sized(&doc, PAGE_W, PAGE_H, "");
    assert_scene_finite(&scene, "json_2000", 2000);
    let t0 = Instant::now();
    let json = scene.to_json();
    let elapsed = t0.elapsed();
    assert!(json.starts_with("{\"width\":"), "JSON prefix mismatch");
    assert!(json.ends_with('}'), "JSON suffix mismatch");
    assert!(json.contains("\"boxes\":["), "JSON boxes array missing");
    assert!(!json.contains("NaN") && !json.contains("inf"), "JSON has non-finite values");
    assert!(
        json.len() > 2000 * 40,
        "JSON unexpectedly small: {} bytes for {} boxes",
        json.len(),
        scene.boxes.len()
    );
    assert!(
        json.len() < 32 * 1024 * 1024,
        "JSON unexpectedly large: {} bytes",
        json.len()
    );
    assert!(
        elapsed <= Duration::from_millis(10_000),
        "scene JSON serialization took {:?}",
        elapsed
    );
    let t1 = Instant::now();
    let bytes = scene.to_binary();
    let enc_elapsed = t1.elapsed();
    let decoded = Scene::from_binary(&bytes).expect("binary roundtrip decodes");
    let dec_elapsed = t1.elapsed();
    assert_scene_finite(&decoded, "binary_2000", 2000);
    assert_eq!(decoded.boxes.len(), scene.boxes.len());
    assert!(
        bytes.len() < json.len(),
        "binary scene unexpectedly larger than JSON: {} vs {}",
        bytes.len(),
        json.len()
    );
    assert!(
        enc_elapsed + dec_elapsed <= Duration::from_millis(10_000),
        "scene binary roundtrip took {:?}",
        dec_elapsed
    );
    eprintln!(
        "scene_json_2000: {:?}, {} boxes, {} bytes; binary: {} bytes, roundtrip {:?}",
        elapsed,
        scene.boxes.len(),
        json.len(),
        bytes.len(),
        dec_elapsed
    );
}

#[test]
fn boa_js_loop_dom_query_and_wasm_complete_within_budget() {
    let t0 = Instant::now();
    let doc = Rc::new(RefCell::new(Document::parse(&dom_query_html(200))));
    let mut host = JsHost::default();
    let scripts = vec![
        "var s = 0; for (var i = 1; i <= 20000; i++) { s += i; } console.log('sum=' + s);".to_string(),
        r#"
            var items = document.querySelectorAll('.item');
            var total = 0;
            for (var i = 0; i < items.length; i++) { total += items[i].textContent.length; }
            var byId = document.getElementById('item-100');
            if (byId) { byId.textContent = 'updated'; }
            console.log('dom=' + items.length + ':' + (byId ? byId.textContent : 'missing'));
        "#
        .to_string(),
    ];
    run_scripts(doc, "https://perf.test/", &mut host, &scripts);
    assert_eq!(host.last_error, None, "logs={:?}", host.logs);
    assert!(
        host.logs.iter().any(|l| l.trim() == "[boa] sum=200010000"),
        "loop log missing: {:?}",
        host.logs
    );
    assert!(
        host.logs.iter().any(|l| l.trim() == "[boa] dom=200:updated"),
        "DOM query log missing: {:?}",
        host.logs
    );

    // Small WebAssembly loop module (sum 1..=200), executed by the engine's
    // JS-level WebAssembly implementation inside Boa.
    let wasm_doc = Rc::new(RefCell::new(Document::parse("<html><body></body></html>")));
    let mut wasm_host = JsHost::default();
    let bytes = "0,97,115,109,1,0,0,0,1,13,2,96,1,127,1,127,96,3,127,127,127,1,127,3,4,3,0,0,1,7,22,3,3,115,117,109,0,0,6,99,104,111,111,115,101,0,1,3,115,101,108,0,2,10,84,3,37,1,1,127,65,0,33,1,2,64,3,64,32,0,69,13,1,32,1,32,0,106,33,1,32,0,65,1,107,33,0,12,0,11,11,32,1,11,34,1,1,127,2,64,2,64,2,64,32,0,14,2,0,1,2,11,65,10,33,1,12,1,11,65,20,33,1,12,0,11,32,1,11,9,0,32,0,32,1,32,2,27,11";
    let wasm_script = format!(
        "const bytes = new Uint8Array([{bytes}]);\
         const mod = new WebAssembly.Module(bytes);\
         const e = new WebAssembly.Instance(mod).exports;\
         console.log('wasm=' + e.sum(200));"
    );
    run_scripts(
        wasm_doc,
        "https://perf.test/",
        &mut wasm_host,
        &[wasm_script],
    );
    assert_eq!(
        wasm_host.last_error, None,
        "logs={:?}",
        wasm_host.logs
    );
    assert!(
        wasm_host.logs.iter().any(|l| l.trim() == "[boa] wasm=20100"),
        "wasm log missing: {:?}",
        wasm_host.logs
    );

    let elapsed = t0.elapsed();
    assert!(
        elapsed <= Duration::from_secs(30),
        "JS/WASM sanity workload took {:?}",
        elapsed
    );
    eprintln!("boa js loop+dom+wasm: {:?}", elapsed);
}

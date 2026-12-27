//! Integration tests for the incremental layout/paint invalidation
//! foundations: Document revision + dirty tracking, layout scene caching in
//! `Engine`, conservative invalidation across every mutation path exposed by
//! the FFI, and a synthetic benchmark proving repeated scene reads / no-op JS
//! evaluation avoid full relayout.

use std::ffi::{CStr, CString};
use std::ptr;
use std::time::{Duration, Instant};

use webengine::ffi::*;

unsafe fn take(ptr: *mut std::ffi::c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
    engine_string_free(ptr);
    s
}

fn load(e: *mut Engine, html: &str) -> i32 {
    engine_load_html(e, html.as_ptr(), html.len() as u64)
}

fn eval(e: *mut Engine, code: &str) -> String {
    unsafe { take(engine_js_eval(e, code.as_ptr(), code.len() as u64)) }
}

fn scene_json(e: *mut Engine) -> String {
    unsafe { take(engine_scene_json(e)) }
}

fn scene_binary(e: *mut Engine) -> Vec<u8> {
    let mut len: u64 = 0;
    let ptr = engine_scene_binary(e, &mut len);
    assert!(!ptr.is_null(), "engine_scene_binary returned null");
    assert!(len > 0);
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len as usize) }.to_vec();
    engine_scene_binary_free(ptr, len);
    bytes
}

fn stats_json(e: *mut Engine) -> String {
    unsafe { take(engine_layout_stats_json(e)) }
}

fn json_u64(json: &str, key: &str) -> u64 {
    let pat = format!("\"{key}\":");
    let start = json
        .find(&pat)
        .unwrap_or_else(|| panic!("missing key {key} in {json}"))
        + pat.len();
    let rest = &json[start..];
    let end = rest
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(rest.len());
    rest[..end].parse().unwrap_or_else(|_| panic!("bad number for {key} in {json}"))
}

fn page_with_n_boxes(n: usize) -> String {
    let mut html = String::with_capacity(n * 64 + 512);
    html.push_str(
        "<!doctype html><html><head><style>\
         body{margin:0;color:#111}\
         .row{height:16px;margin:1px 0;padding:1px 4px;border:1px solid #ddd}\
         .hot{color:#ff00ff}\
         </style></head><body><div id=\"root\">",
    );
    for i in 0..n {
        html.push_str(&format!(
            "<div class=\"row r{}\" data-i=\"{}\">Row {}</div>",
            i % 5,
            i,
            i
        ));
    }
    html.push_str("</div><p id=\"target\">Target</p></body></html>");
    html
}

#[test]
fn repeated_scene_reads_and_noop_eval_reuse_cached_scene() {
    let e = engine_new();
    engine_set_viewport(e, 390.0, 844.0);
    let html = r#"<!doctype html><html><head><style>
        body { margin: 0; color: #111; }
        .hot { color: #00ff00; }
        #title { font-size: 24px; }
        </style></head><body>
        <h1 id="title" class="hot">Cached Title</h1>
        <div id="root"><p id="p">Body paragraph</p><span>Inline</span></div>
        <input id="inp" value="abc"><button id="btn">Go</button>
        </body></html>"#;
    assert_eq!(load(e, html), 0);
    assert_eq!(engine_layout_count(e), 1, "initial load lays out once");

    let first = scene_json(e);
    assert!(first.contains("Cached Title"), "scene={first}");
    assert!(first.contains("#00ff00"), "scene={first}");
    let layouts_after_first = engine_layout_count(e);
    assert_eq!(layouts_after_first, 1);
    let hits_before = engine_layout_cache_hits(e);

    let second = scene_json(e);
    let third = scene_json(e);
    assert_eq!(first, second);
    assert_eq!(second, third);
    assert_eq!(engine_layout_count(e), 1, "scene reads must not relayout");
    assert!(
        engine_layout_cache_hits(e) >= hits_before + 2,
        "cache hits did not advance: {} -> {}",
        hits_before,
        engine_layout_cache_hits(e)
    );

    // Binary reads reuse the same cached scene as well.
    let b1 = scene_binary(e);
    let b2 = scene_binary(e);
    assert_eq!(b1, b2);
    assert_eq!(engine_layout_count(e), 1, "binary reads must not relayout");

    // Pure JS evaluation with no DOM mutation, and even a no-op DOM write,
    // must not trigger a fresh layout.
    assert_eq!(eval(e, "1 + 2"), "3");
    assert_eq!(eval(e, "document.getElementById('title').textContent"), "Cached Title");
    assert_eq!(eval(e, "document.body.children.length"), "4");
    let _ = eval(e, "document.getElementById('p').textContent = document.getElementById('p').textContent");
    assert_eq!(
        engine_layout_count(e),
        1,
        "no-op eval/no-op DOM write triggered relayout"
    );
    assert_eq!(scene_json(e), first);

    // Actual DOM mutation through JS invalidates exactly once and updates the
    // cached scene, including subsequent cached reads.
    let out = eval(
        e,
        "var t = document.getElementById('title'); t.textContent = 'Mutated Title'; t.textContent",
    );
    assert_eq!(out, "Mutated Title");
    assert_eq!(engine_layout_count(e), 2, "DOM mutation must relayout once");
    let mutated = scene_json(e);
    assert!(mutated.contains("Mutated Title"), "scene={mutated}");
    assert!(!mutated.contains("Cached Title"), "stale scene: {mutated}");
    assert_eq!(scene_json(e), mutated);
    assert_eq!(engine_layout_count(e), 2, "cached read after mutation relaid out");

    // Dynamic class mutation + inline style mutation each invalidate.
    let _ = eval(e, "document.getElementById('title').classList.remove('hot')");
    assert_eq!(engine_layout_count(e), 3);
    let no_hot = scene_json(e);
    assert!(!no_hot.contains("\"color\":\"#00ff00\""), "scene={no_hot}");
    let _ = eval(e, "document.getElementById('title').style.color = '#123456'");
    assert_eq!(engine_layout_count(e), 4);
    let styled = scene_json(e);
    assert!(styled.contains("#123456"), "style mutation not reflected: {styled}");

    // Attribute mutation invalidates conservatively.
    let rev_before_attr = engine_dom_revision(e);
    let _ = eval(e, "document.getElementById('title').setAttribute('data-flag', 'yes')");
    assert!(engine_dom_revision(e) > rev_before_attr);
    assert_eq!(engine_layout_count(e), 5);
    assert!(scene_json(e).contains("Mutated Title"));

    engine_free(e);
}

#[test]
fn css_viewport_stylesheet_and_load_reset_invalidate() {
    let e = engine_new();
    engine_set_viewport(e, 390.0, 844.0);
    let html = r#"<!doctype html><html><head></head><body>
        <p id="p" class="hot">Styled text</p>
        <div id="d" style="height:40px">Block</div>
        </body></html>"#;
    assert_eq!(load(e, html), 0);
    assert_eq!(engine_layout_count(e), 1);
    let base = scene_json(e);
    assert!(!base.contains("\"color\":\"#ff00ff\""), "scene={base}");

    // add_stylesheet invalidates and changes style.
    let css = ".hot { color: #ff00ff; }";
    assert_eq!(engine_add_stylesheet(e, css.as_ptr(), css.len() as u64), 0);
    assert_eq!(engine_layout_count(e), 2);
    let colored = scene_json(e);
    assert!(colored.contains("#ff00ff"), "scene={colored}");
    assert_eq!(engine_layout_count(e), 2);

    // Repeated read after add_stylesheet is cached.
    assert_eq!(scene_json(e), colored);
    assert_eq!(engine_layout_count(e), 2);

    // clear_stylesheets invalidates and reverts style.
    engine_clear_stylesheets(e);
    assert_eq!(engine_layout_count(e), 3);
    let cleared = scene_json(e);
    assert!(!cleared.contains("#ff00ff"), "scene={cleared}");
    assert_eq!(cleared, base);

    // Viewport resize invalidates; same viewport is a no-op.
    engine_set_viewport(e, 520.0, 700.0);
    assert_eq!(engine_layout_count(e), 4);
    let resized = scene_json(e);
    assert!(resized.starts_with("{\"width\":520.0"), "scene={resized}");
    engine_set_viewport(e, 520.0, 700.0);
    assert_eq!(engine_layout_count(e), 4, "unchanged viewport must not relayout");

    // load_html resets the cache even when new HTML is equivalent to old.
    assert_eq!(load(e, html), 0);
    assert_eq!(engine_layout_count(e), 5, "load_html must reset layout cache");
    let reloaded = scene_json(e);
    assert!(reloaded.contains("Styled text"));
    assert!(!reloaded.contains("#ff00ff"));
    assert_eq!(engine_layout_count(e), 5);

    // load_html with different content must never serve the previous scene.
    assert_eq!(load(e, "<html><body><h1>Fresh Document</h1></body></html>"), 0);
    assert_eq!(engine_layout_count(e), 6);
    let fresh = scene_json(e);
    assert!(fresh.contains("Fresh Document"));
    assert!(!fresh.contains("Styled text"), "stale scene after loadHtml: {fresh}");

    engine_free(e);
}

#[test]
fn shadow_dom_timers_and_direct_arena_mutations_invalidate() {
    let e = engine_new();
    engine_set_viewport(e, 390.0, 844.0);
    let html = r#"<!doctype html><html><head><style>
        body { margin: 0; }
        </style></head><body>
        <div id="shost"><template shadowrootmode="open"><p id="sp">ShadowOld</p></template></div>
        <div id="order"><span id="one">ONE</span><span id="two">TWO</span></div>
        <p id="timer">TimerBefore</p>
        <p id="attach">AttachHost</p>
        </body></html>"#;
    assert_eq!(load(e, html), 0);
    assert_eq!(engine_layout_count(e), 1);
    let initial = scene_json(e);
    assert!(initial.contains("ShadowOld"));

    // Mutate text inside a declarative shadow root through JS.
    let _ = eval(
        e,
        "var sr = document.getElementById('shost').shadowRoot; \
         sr.querySelector('#sp').textContent = 'ShadowNew';",
    );
    assert!(engine_layout_count(e) >= 2, "declarative shadow mutation must invalidate");
    let shadowed = scene_json(e);
    assert!(shadowed.contains("ShadowNew"), "scene={shadowed}");
    assert!(!shadowed.contains("ShadowOld"), "scene={shadowed}");

    // Dynamic attachShadow + shadow innerHTML mutation.
    let before_attach = engine_layout_count(e);
    let _ = eval(
        e,
        "var h = document.getElementById('attach'); \
         var s = h.attachShadow({ mode: 'open' }); \
         s.innerHTML = '<p id=\"inside\">AttachedShadow</p>';",
    );
    assert!(engine_layout_count(e) > before_attach, "attachShadow must invalidate");
    let attached = scene_json(e);
    assert!(attached.contains("AttachedShadow"), "scene={attached}");

    // Direct Boa prelude DOM path (`insertBefore` -> __rb_insert_at edits
    // arena fields without bumping Document helpers). The content fingerprint
    // fallback must still detect it.
    let rev_before = engine_dom_revision(e);
    let layouts_before = engine_layout_count(e);
    let _ = eval(
        e,
        "var o = document.getElementById('order'); \
         o.insertBefore(document.getElementById('two'), document.getElementById('one'));",
    );
    assert_eq!(
        engine_dom_revision(e),
        rev_before,
        "this path is expected to bypass Document helper bumps"
    );
    assert!(
        engine_layout_count(e) > layouts_before,
        "fingerprint fallback failed to invalidate direct arena mutation"
    );
    let reordered = scene_json(e);
    let two_pos = reordered.find("TWO").expect("TWO in scene");
    let one_pos = reordered.find("ONE").expect("ONE in scene");
    assert!(two_pos < one_pos, "order not updated: TWO@{two_pos} ONE@{one_pos}");

    // Timer callback DOM mutation through engine_js_run_timers invalidates.
    let layouts_before_timer = engine_layout_count(e);
    let _ = eval(
        e,
        "setTimeout(function() { document.getElementById('timer').textContent = 'TimerAfter'; }, 5);",
    );
    std::thread::sleep(Duration::from_millis(40));
    let ran = unsafe { engine_js_run_timers(e) };
    assert!(ran >= 1, "timer did not run: {ran}");
    assert!(
        engine_layout_count(e) > layouts_before_timer,
        "timer DOM mutation did not invalidate"
    );
    let timed = scene_json(e);
    assert!(timed.contains("TimerAfter"), "scene={timed}");
    assert!(!timed.contains("TimerBefore"), "scene={timed}");

    // Dirty-node tracking is exposed through the FFI.
    assert!(unsafe { engine_dom_dirty_count(e) } > 0);

    engine_free(e);
}

#[test]
fn synthetic_benchmark_repeated_reads_and_noop_eval_avoid_relayout() {
    let e = engine_new();
    engine_set_viewport(e, 390.0, 844.0);
    let html = page_with_n_boxes(450);
    let load_start = Instant::now();
    assert_eq!(load(e, html), 0);
    let load_elapsed = load_start.elapsed();
    assert_eq!(engine_layout_count(e), 1, "load should produce exactly one layout");

    let stats_before = stats_json(e);
    let layouts_before = json_u64(&stats_before, "layouts");
    let total_layout_before = json_u64(&stats_before, "total_layout_nanos");
    let last_layout_nanos = json_u64(&stats_before, "last_layout_nanos");
    let hits_before = engine_layout_cache_hits(e);

    let reads_start = Instant::now();
    let mut first = String::new();
    for i in 0..25 {
        let json = scene_json(e);
        if i == 0 {
            first = json;
        } else {
            assert_eq!(json, first, "cached scene read changed");
        }
    }
    let cached_reads_elapsed = reads_start.elapsed();

    let evals_start = Instant::now();
    for _ in 0..5 {
        assert_eq!(eval(e, "1 + 2"), "3");
        assert_eq!(eval(e, "document.body.children.length > 0"), "true");
    }
    let noop_evals_elapsed = evals_start.elapsed();

    assert_eq!(engine_layout_count(e), 1, "no-op reads/evals relaid out");
    assert_eq!(
        engine_layout_cache_hits(e),
        hits_before + 25 + 10,
        "expected one cache hit per read/eval"
    );
    assert_eq!(
        json_u64(&stats_json(e), "total_layout_nanos"),
        total_layout_before,
        "full layout budget changed during cached operations"
    );

    let noop_mutation_start = Instant::now();
    for _ in 0..5 {
        let _ = eval(
            e,
            "var t = document.getElementById('target'); t.textContent = t.textContent;",
        );
    }
    let noop_mutation_elapsed = noop_mutation_start.elapsed();
    assert_eq!(
        engine_layout_count(e),
        1,
        "re-setting identical text should not invalidate"
    );

    // One real mutation produces one fresh layout.
    let _ = eval(
        e,
        "document.getElementById('target').textContent = 'Changed';",
    );
    assert_eq!(engine_layout_count(e), 2);
    assert!(scene_json(e).contains("Changed"));
    assert_eq!(engine_layout_count(e), 2);

    let stats_after = stats_json(e);
    assert_eq!(json_u64(&stats_after, "layouts"), 2);
    assert_eq!(json_u64(&stats_after, "layouts"), layouts_before + 1);
    let cached_per_read = cached_reads_elapsed.as_nanos() as f64 / 25.0;
    let speedup = if cached_per_read > 0.0 {
        last_layout_nanos as f64 / cached_per_read
    } else {
        f64::INFINITY
    };
    eprintln!(
        "INCREMENTAL_PERF boxes={} load={:?} last_layout={}ns total_layout_before={}ns \
         25_cached_reads={:?} (avg {:.0}ns, ~{:.1}x vs layout) 10_noop_evals={:?} \
         5_noop_text_writes={:?} layouts_before={} layouts_after={} hits={}->{}",
        first.matches("\"kind\":").count(),
        load_elapsed,
        last_layout_nanos,
        total_layout_before,
        cached_reads_elapsed,
        cached_per_read,
        speedup,
        noop_evals_elapsed,
        noop_mutation_elapsed,
        layouts_before,
        json_u64(&stats_after, "layouts"),
        hits_before,
        engine_layout_cache_hits(e),
    );
    // Generous wall-clock sanity ceiling; the correctness assertions above are
    // the deterministic proof that no layout occurred.
    assert!(
        cached_reads_elapsed < Duration::from_secs(10),
        "cached scene reads unexpectedly slow: {cached_reads_elapsed:?}"
    );

    engine_free(e);
}

#[test]
fn null_engine_layout_helpers_are_safe() {
    let null = ptr::null_mut();
    assert_eq!(engine_dom_revision(null), 0);
    assert_eq!(engine_dom_dirty_count(null), 0);
    assert_eq!(engine_layout_count(null), 0);
    assert_eq!(engine_layout_cache_hits(null), 0);
    assert!(engine_layout_stats_json(null).is_null());
    // Silence unused import warning on platforms where CString is only used
    // by helper expansions.
    let _ = CString::new("x").unwrap();
}

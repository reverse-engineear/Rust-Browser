//! C ABI exported to the Flutter shell (dart:ffi).

use std::cell::RefCell;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::rc::Rc;

use crate::ext::ExtState;
use crate::html::Document;
use crate::js::{self, JsHost};
use crate::layout;
use crate::media::Player;

pub struct Engine {
    width: f32,
    height: f32,
    html: String,
    extra_css: String,
    /// Cached last scene + input key; avoids recomputing layout when DOM, CSS,
    /// viewport and extra stylesheets have not changed.
    layout_cache: layout::LayoutCache,
    /// Cached serialization of the current cached scene, invalidated whenever
    /// a fresh layout is computed.
    scene_json_cache: Option<String>,
    pub ext: ExtState,
    doc: Rc<RefCell<Document>>,
    js_host: JsHost,
    url: String,
    /// Scroll offsets pushed by the Flutter shell before a Boa page realm
    /// existed; applied as a prefix to the next `engine_js_eval`.
    pending_scroll_offsets: Option<String>,
}

impl Engine {
    fn new() -> Self {
        let width = 390.0;
        let height = 844.0;
        Engine {
            width,
            height,
            html: String::new(),
            extra_css: String::new(),
            layout_cache: layout::LayoutCache::new(width),
            scene_json_cache: None,
            ext: ExtState::new(),
            doc: Rc::new(RefCell::new(Document::parse(""))),
            js_host: JsHost::default(),
            url: String::new(),
            pending_scroll_offsets: None,
        }
    }

    fn reset_layout_cache(&mut self) {
        self.layout_cache.invalidate();
        self.scene_json_cache = None;
    }

    /// Re-lays out only when a relevant input changed. Returns `true` when a
    /// fresh scene was computed.
    fn ensure_layout(&mut self) -> bool {
        let recomputed = {
            let doc = self.doc.borrow();
            self.layout_cache
                .ensure_layout(&doc, self.width, self.height, &self.extra_css)
        };
        if recomputed {
            self.scene_json_cache = None;
        }
        recomputed
    }

    fn relayout(&mut self) {
        let _ = self.ensure_layout();
    }

    fn scene_json_text(&mut self) -> String {
        if let Some(cached) = &self.scene_json_cache {
            return cached.clone();
        }
        let json = self.layout_cache.scene().to_json();
        self.scene_json_cache = Some(json.clone());
        json
    }

    fn sync_backgrounds(&mut self) {
        self.js_host.background_scripts = self.ext.background_scripts.clone();
    }

    fn run_page_scripts(&mut self) {
        self.sync_backgrounds();
        let inline = {
            let doc = self.doc.borrow();
            js::inline_script_entries(&doc)
        };
        let mut entries: Vec<js::ScriptEntry> = Vec::new();
        let matched: Vec<(String, String, String)> = self
            .ext
            .scripts_for(&self.url)
            .into_iter()
            .map(|s| (s.id.clone(), s.run_at.clone(), s.js.clone()))
            .collect();
        for (id, stage, code) in &matched {
            if stage == "document_start" {
                entries.push(js::ScriptEntry::content(id.clone(), code.clone()));
            }
        }
        entries.extend(inline);
        for (id, stage, code) in &matched {
            if stage != "document_start" {
                entries.push(js::ScriptEntry::content(id.clone(), code.clone()));
            }
        }
        let navs = js::run_scripts_with_content(
            self.doc.clone(),
            &self.url,
            &mut self.js_host,
            &entries,
        );
        self.js_host.navigations.extend(navs);
    }
}

fn to_c_string(s: String) -> *mut c_char {
    let mut bytes: Vec<u8> = s.into_bytes();
    bytes.retain(|&b| b != 0);
    CString::new(bytes).map(|c| c.into_raw()).unwrap_or(ptr::null_mut())
}

unsafe fn opt_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        None
    } else {
        CStr::from_ptr(p).to_str().ok()
    }
}

unsafe fn bytes_to_str<'a>(p: *const u8, len: u64) -> Option<&'a str> {
    if p.is_null() || len == 0 {
        return Some("");
    }
    let slice = std::slice::from_raw_parts(p, len as usize);
    std::str::from_utf8(slice).ok()
}

// ---------------------------------------------------------------------------
// Engine lifecycle / DOM / layout
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn engine_new() -> *mut Engine {
    Box::into_raw(Box::new(Engine::new()))
}

#[no_mangle]
pub extern "C" fn engine_free(e: *mut Engine) {
    if !e.is_null() {
        unsafe {
            drop(Box::from_raw(e));
        }
    }
}

#[no_mangle]
pub extern "C" fn engine_set_viewport(e: *mut Engine, width: f32, height: f32) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    let w = if width.is_finite() { width.max(200.0) } else { 390.0 };
    let h = if height.is_finite() { height.max(100.0) } else { 844.0 };
    let changed = (engine.width - w).abs() > 0.5 || (engine.height - h).abs() > 0.5;
    engine.width = w;
    engine.height = h;
    if changed && !engine.html.is_empty() {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    }
}

#[no_mangle]
pub extern "C" fn engine_add_stylesheet(e: *mut Engine, css: *const u8, len: u64) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(text) = (unsafe { bytes_to_str(css, len) }) else {
        return -2;
    };
    engine.extra_css.push_str(text);
    engine.extra_css.push('\n');
    if !engine.html.is_empty() {
        let result = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        if result.is_err() {
            return -3;
        }
    }
    0
}

#[no_mangle]
pub extern "C" fn engine_clear_stylesheets(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.extra_css.clear();
    if !engine.html.is_empty() {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    }
}

#[no_mangle]
pub extern "C" fn engine_load_html(e: *mut Engine, html: *const u8, len: u64) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(text) = (unsafe { bytes_to_str(html, len) }) else {
        return -2;
    };
    engine.html = text.to_string();
    engine.js_host.logs.clear();
    engine.js_host.alerts.clear();
    engine.js_host.last_error = None;
    engine.js_host.reset_realm();
    engine.pending_scroll_offsets = None;
    engine.doc = Rc::new(RefCell::new(Document::parse(text)));
    engine.reset_layout_cache();
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.run_page_scripts();
        engine.relayout();
    }));
    if result.is_ok() { 0 } else { -3 }
}

#[no_mangle]
pub extern "C" fn engine_set_url(e: *mut Engine, url: *const c_char) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    if let Some(url) = unsafe { opt_str(url) } {
        engine.url = url.to_string();
    }
}

#[no_mangle]
pub extern "C" fn engine_js_logs(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.js_host.logs_json())
}

#[no_mangle]
pub extern "C" fn engine_js_last_error(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.js_host.last_error.clone().unwrap_or_default())
}

#[no_mangle]
pub extern "C" fn engine_js_alerts_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let items: Vec<String> = engine
        .js_host
        .alerts
        .iter()
        .map(|a| format!("\"{}\"", crate::json::escape(a)))
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

#[no_mangle]
pub extern "C" fn engine_js_drain_navigations(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let navs = engine.js_host.drain_navigations();
    let items: Vec<String> = navs
        .iter()
        .map(|a| format!("\"{}\"", crate::json::escape(a)))
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

#[no_mangle]
pub extern "C" fn engine_js_eval(e: *mut Engine, code: *const u8, len: u64) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let Some(text) = (unsafe { bytes_to_str(code, len) }) else {
        return to_c_string("Error: invalid UTF-8".to_string());
    };
    let source = if let Some(payload) = engine.pending_scroll_offsets.take() {
        format!(
            "window.__rbApplyScrollOffsets && window.__rbApplyScrollOffsets(JSON.parse(\"{}\"));\n{}",
            crate::json::escape(&payload),
            text
        )
    } else {
        text.to_string()
    };
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.sync_backgrounds();
        match js::eval_in_realm(
            engine.doc.clone(),
            &engine.url,
            &mut engine.js_host,
            &source,
        ) {
            Ok(v) => v,
            Err(err) => format!("Error: {err}"),
        }
    }));
    let out = match result {
        Ok(s) => s,
        Err(_) => "Error: JS runtime panic".to_string(),
    };
    // Re-layout so DOM mutations from eval show up in the scene.
    let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    to_c_string(out)
}

/// Pushes the Flutter shell's scroll offsets and scroll metrics into the page
/// realm (JSON payload: `{x, y, elements: {<domId>: {x, y, scrollWidth,
/// scrollHeight, clientWidth, clientHeight}}}`). Returns 0 on success, -1 for
/// a null engine, -2 for invalid UTF-8/JSON shape, or -3 if evaluating the
/// realm helper failed.
#[no_mangle]
pub extern "C" fn engine_apply_scroll_offsets(
    e: *mut Engine,
    data: *const u8,
    len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(text) = (unsafe { bytes_to_str(data, len) }) else {
        return -2;
    };
    let trimmed = text.trim();
    if !trimmed.starts_with('{') || !trimmed.ends_with('}') {
        return -2;
    }
    if engine.js_host.boa_realm.is_none() {
        engine.pending_scroll_offsets = Some(trimmed.to_string());
        return 0;
    }
    let script = format!(
        "window.__rbApplyScrollOffsets && window.__rbApplyScrollOffsets(JSON.parse(\"{}\"))",
        crate::json::escape(trimmed)
    );
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.sync_backgrounds();
        js::eval_in_realm(engine.doc.clone(), &engine.url, &mut engine.js_host, &script)
    }));
    match result {
        Ok(Ok(_)) => {
            if !engine.html.is_empty() {
                engine.relayout();
            }
            0
        }
        _ => -3,
    }
}

/// Returns a JSON array of scroll requests queued by page JavaScript
/// (`scrollTop`/`scrollLeft` setters, `scrollTo`/`scrollBy`, `scrollIntoView`).
/// Each item is `{domId, x, y, behavior}` with `domId == 0` targeting the root
/// viewport and `behavior` either `auto` or `smooth` (CSS `scroll-behavior` or
/// scroll options). The queue is drained atomically and bounded in the JS prelude.
#[no_mangle]
pub extern "C" fn engine_js_drain_scroll_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    if engine.js_host.boa_realm.is_none() {
        return to_c_string("[]".to_string());
    }
    let script = "JSON.stringify(window.__rbDrainScrollRequests ? window.__rbDrainScrollRequests() : [])";
    let result = catch_unwind(AssertUnwindSafe(|| {
        js::eval_in_realm(engine.doc.clone(), &engine.url, &mut engine.js_host, script)
    }));
    let out = match result {
        Ok(Ok(s)) if s.trim().starts_with('[') => s,
        _ => "[]".to_string(),
    };
    to_c_string(out)
}

fn percent_encode_query(input: &str) -> String {
    let mut out = String::new();
    for b in input.as_bytes() {
        match *b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(*b as char)
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

fn find_ancestor_tag(doc: &Document, id: usize, tag: &str) -> Option<usize> {
    let mut cur = Some(id);
    while let Some(n) = cur {
        if doc.tag(n) == Some(tag) {
            return Some(n);
        }
        cur = doc.parent_of(n);
    }
    None
}

#[derive(Debug, Clone)]
struct FormFileEntry {
    name: String,
    path: String,
    filename: String,
}

fn collect_form_successful_controls(
    doc: &Document,
    id: usize,
    out: &mut Vec<(String, String)>,
    files: &mut Vec<FormFileEntry>,
) {
    let Some(node) = doc.nodes.get(id) else { return };
    if let Some(tag) = doc.tag(id) {
        if tag == "input" || tag == "textarea" || tag == "select" {
            let name = doc.attr(id, "name").unwrap_or("").to_string();
            let disabled = doc.attr(id, "disabled").is_some();
            if !name.is_empty() && !disabled {
                match tag {
                    "input" => {
                        let itype = doc
                            .attr(id, "type")
                            .unwrap_or("text")
                            .to_ascii_lowercase();
                        if itype == "file" {
                            // The file input's DOM value is the selected local
                            // path (populated by the shell's file picker).
                            let path = doc.attr(id, "value").unwrap_or("").trim().to_string();
                            if !path.is_empty() {
                                let filename = path
                                    .rsplit(|c| c == '/' || c == '\\')
                                    .next()
                                    .filter(|s| !s.is_empty())
                                    .unwrap_or("upload.bin")
                                    .to_string();
                                files.push(FormFileEntry {
                                    name,
                                    path,
                                    filename,
                                });
                            }
                        } else if !matches!(
                            itype.as_str(),
                            "submit" | "button" | "reset" | "image"
                        ) {
                            let checked = doc.attr(id, "checked").is_some();
                            if matches!(itype.as_str(), "checkbox" | "radio") {
                                if checked {
                                    let v = doc.attr(id, "value").unwrap_or("on");
                                    out.push((name, v.to_string()));
                                }
                            } else {
                                let v = doc.attr(id, "value").unwrap_or("");
                                out.push((name, v.to_string()));
                            }
                        }
                    }
                    "textarea" => {
                        let v = doc
                            .attr(id, "value")
                            .map(|s| s.to_string())
                            .unwrap_or_else(|| doc.text_content(id));
                        out.push((name, v));
                    }
                    "select" => {
                        let opts = doc.nodes.get(id).map(|n| n.children.clone()).unwrap_or_default();
                        let mut chosen: Option<String> = None;
                        let mut first: Option<String> = None;
                        for c in opts {
                            if doc.tag(c) == Some("option") {
                                let label = doc.text_content(c).trim().to_string();
                                let val = doc
                                    .attr(c, "value")
                                    .map(|s| s.to_string())
                                    .unwrap_or_else(|| label.clone());
                                if first.is_none() {
                                    first = Some(val.clone());
                                }
                                if doc.attr(c, "selected").is_some() {
                                    chosen = Some(val);
                                    break;
                                }
                            }
                        }
                        if let Some(v) = chosen.or(first) {
                            out.push((name, v));
                        }
                    }
                    _ => {}
                }
            }
            return;
        }
    }
    for &c in &node.children {
        collect_form_successful_controls(doc, c, out, files);
    }
}

fn build_form_submission(
    doc: &Document,
    node_id: usize,
    current_url: &str,
    submitter: Option<usize>,
) -> Option<js::FormSubmission> {
    let form = find_ancestor_tag(doc, node_id, "form")?;
    let action = submitter
        .and_then(|s| doc.attr(s, "formaction"))
        .filter(|a| !a.trim().is_empty())
        .or_else(|| doc.attr(form, "action").filter(|a| !a.trim().is_empty()))
        .unwrap_or(current_url)
        .trim()
        .to_string();
    let method = submitter
        .and_then(|s| doc.attr(s, "formmethod"))
        .filter(|m| !m.trim().is_empty())
        .or_else(|| doc.attr(form, "method"))
        .unwrap_or("get")
        .trim()
        .to_ascii_lowercase();
    let enctype = submitter
        .and_then(|s| doc.attr(s, "formenctype"))
        .filter(|e| !e.trim().is_empty())
        .or_else(|| doc.attr(form, "enctype").filter(|e| !e.trim().is_empty()))
        .unwrap_or("application/x-www-form-urlencoded")
        .trim()
        .to_ascii_lowercase();
    let mut pairs = Vec::new();
    let mut files = Vec::new();
    collect_form_successful_controls(doc, form, &mut pairs, &mut files);
    if let Some(s) = submitter {
        let name = doc.attr(s, "name").unwrap_or("").trim().to_string();
        if !name.is_empty() {
            let value = doc.attr(s, "value").unwrap_or("").to_string();
            pairs.push((name, value));
        }
    }
    let multipart = enctype == "multipart/form-data"
        || enctype.starts_with("multipart/form-data;")
        || !files.is_empty();
    if method == "post" && multipart {
        // The Flutter shell reads the selected files, builds the binary
        // multipart/form-data body and performs the network request itself.
        // The metadata payload is stored in `body` and expanded into
        // `fields`/`files` arrays by `engine_js_drain_submissions`.
        let fields_json = pairs
            .iter()
            .map(|(name, value)| {
                format!(
                    "{{\"name\":\"{}\",\"value\":\"{}\"}}",
                    crate::json::escape(name),
                    crate::json::escape(value)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        let files_json = files
            .iter()
            .map(|f| {
                format!(
                    "{{\"name\":\"{}\",\"path\":\"{}\",\"filename\":\"{}\"}}",
                    crate::json::escape(&f.name),
                    crate::json::escape(&f.path),
                    crate::json::escape(&f.filename)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        let metadata = format!("\"fields\":[{}],\"files\":[{}]", fields_json, files_json);
        return Some(js::FormSubmission {
            url: action,
            method: "POST".into(),
            body: metadata,
            enctype: "multipart/form-data".into(),
        });
    }
    let encoded = pairs
        .iter()
        .map(|(k, v)| format!("{}={}", percent_encode_query(k), percent_encode_query(v)))
        .collect::<Vec<_>>()
        .join("&");
    if method == "post" {
        // The Flutter shell sends the POST request and loads the response.
        return Some(js::FormSubmission {
            url: action,
            method: "POST".into(),
            body: encoded,
            enctype: "application/x-www-form-urlencoded".into(),
        });
    }
    let base = action.split('#').next().unwrap_or(&action);
    let base_no_query = base.split('?').next().unwrap_or(base);
    let hash = action.find('#').map(|i| &action[i..]).unwrap_or("");
    let url = if encoded.is_empty() {
        format!("{base_no_query}{hash}")
    } else {
        format!("{base_no_query}?{encoded}{hash}")
    };
    Some(js::FormSubmission {
        url,
        method: "GET".into(),
        body: String::new(),
        enctype: String::new(),
    })
}

enum ClickAction {
    Navigate(String),
    Submit(usize, Option<usize>),
}

fn default_click_action(doc: &Document, node_id: usize) -> Option<ClickAction> {
    // Anchor navigation.
    if let Some(a) = find_ancestor_tag(doc, node_id, "a") {
        if let Some(href) = doc.attr(a, "href") {
            let href = href.trim();
            if !href.is_empty() && !href.starts_with("javascript:") {
                return Some(ClickAction::Navigate(href.to_string()));
            }
        }
    }
    // Submit buttons inside a form.
    let tag = doc.tag(node_id)?;
    if tag == "button" || tag == "input" {
        if doc.attr(node_id, "disabled").is_some() {
            return None;
        }
        let btype = doc
            .attr(node_id, "type")
            .unwrap_or(if tag == "button" { "submit" } else { "text" })
            .to_ascii_lowercase();
        if (tag == "button" && (btype.is_empty() || btype == "submit"))
            || (tag == "input" && (btype == "submit" || btype == "image"))
        {
            let form = find_ancestor_tag(doc, node_id, "form")?;
            return Some(ClickAction::Submit(form, Some(node_id)));
        }
    }
    None
}

fn queue_form_submission(host: &mut JsHost, sub: js::FormSubmission) {
    if sub.method.eq_ignore_ascii_case("post") {
        host.submissions.push(sub);
    } else {
        host.navigations.push(sub.url);
    }
}

#[no_mangle]
pub extern "C" fn engine_js_click(e: *mut Engine, dom_id: u32) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let node = dom_id as usize;
    let existed = engine.doc.borrow().nodes.get(node).is_some();
    if !existed {
        return -1;
    }
    let allowed = js::dispatch_event(engine.doc.clone(), &engine.url, &mut engine.js_host, node, "click");
    if allowed {
        let action = {
            let doc = engine.doc.borrow();
            default_click_action(&doc, node)
        };
        match action {
            Some(ClickAction::Navigate(nav)) => {
                let is_hash = find_ancestor_tag(&engine.doc.borrow(), node, "a")
                    .and_then(|a| engine.doc.borrow().attr(a, "href").map(|h| h.starts_with('#')))
                    .unwrap_or(false);
                if !is_hash {
                    engine.js_host.navigations.push(nav);
                }
            }
            Some(ClickAction::Submit(form, submitter)) => {
                // Fire the cancelable `submit` event on the form first.
                let ok = js::dispatch_event(
                    engine.doc.clone(),
                    &engine.url,
                    &mut engine.js_host,
                    form,
                    "submit",
                );
                if ok {
                    let sub = {
                        let doc = engine.doc.borrow();
                        build_form_submission(&doc, node, &engine.url, submitter)
                    };
                    if let Some(sub) = sub {
                        queue_form_submission(&mut engine.js_host, sub);
                    }
                }
            }
            None => {}
        }
    }
    let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    0
}

#[no_mangle]
pub extern "C" fn engine_js_set_value(e: *mut Engine, dom_id: u32, value: *const c_char) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(value) = (unsafe { opt_str(value) }) else {
        return -2;
    };
    let node = dom_id as usize;
    if engine.doc.borrow().nodes.get(node).is_none() {
        return -1;
    }
    js::set_form_value(engine.doc.clone(), &engine.url, &mut engine.js_host, node, value);
    let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    0
}

#[no_mangle]
pub extern "C" fn engine_js_submit_form(e: *mut Engine, dom_id: u32) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let node = dom_id as usize;
    let form = {
        let doc = engine.doc.borrow();
        find_ancestor_tag(&doc, node, "form").or_else(|| {
            if doc.tag(node) == Some("form") { Some(node) } else { None }
        })
    };
    let Some(form) = form else {
        return -1;
    };
    // Scripts may cancel submission with `form.addEventListener("submit",
    // e => e.preventDefault())`.
    let ok = js::dispatch_event(
        engine.doc.clone(),
        &engine.url,
        &mut engine.js_host,
        form,
        "submit",
    );
    if !ok {
        return 0;
    }
    let sub = {
        let doc = engine.doc.borrow();
        build_form_submission(&doc, form, &engine.url, None)
    };
    if let Some(sub) = sub {
        queue_form_submission(&mut engine.js_host, sub);
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn engine_js_drain_submissions(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let subs = engine.js_host.drain_submissions();
    let items: Vec<String> = subs
        .iter()
        .map(|s| {
            let is_multipart = s.enctype.eq_ignore_ascii_case("multipart/form-data");
            let body = if is_multipart { "" } else { s.body.as_str() };
            let mut item = format!(
                "{{\"url\":\"{}\",\"method\":\"{}\",\"body\":\"{}\",\"enctype\":\"{}\"",
                crate::json::escape(&s.url),
                crate::json::escape(&s.method),
                crate::json::escape(body),
                crate::json::escape(&s.enctype)
            );
            if is_multipart && !s.body.is_empty() {
                item.push(',');
                item.push_str(&s.body);
            }
            item.push('}');
            item
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

#[no_mangle]
pub extern "C" fn engine_add_cookie(
    e: *mut Engine,
    url: *const c_char,
    header: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let (Some(url), Some(header)) = (unsafe { opt_str(url) }, unsafe { opt_str(header) }) else {
        return -2;
    };
    engine.js_host.set_cookie(url, header);
    0
}

#[no_mangle]
pub extern "C" fn engine_cookie_header(e: *mut Engine, url: *const c_char) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let Some(url) = (unsafe { opt_str(url) }) else {
        return to_c_string(String::new());
    };
    // Legacy behavior: same-site, top-level request context (so existing
    // callers still receive HttpOnly/Secure/Strict cookies for their URL).
    to_c_string(engine.js_host.request_cookie_header(url))
}

/// Context-aware cookie header lookup.
///
/// `site` is `"same-site"` or `"cross-site"`; `is_top_level` is non-zero for
/// top-level navigations. `SameSite=Strict` cookies are omitted for
/// cross-site requests, `SameSite=Lax` cookies only for cross-site top-level
/// navigations, and partitioned (CHIPS) cookies are omitted without a
/// partition key.
#[no_mangle]
pub extern "C" fn engine_cookie_header_ctx(
    e: *mut Engine,
    url: *const c_char,
    site: *const c_char,
    is_top_level: i32,
) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let Some(url) = (unsafe { opt_str(url) }) else {
        return to_c_string(String::new());
    };
    let site = unsafe { opt_str(site) }.unwrap_or("same-site");
    to_c_string(
        engine
            .js_host
            .cookie_header_ctx(url, site, is_top_level != 0),
    )
}

/// Context-aware cookie header including CHIPS `Partitioned` cookies whose
/// partition key matches `partition_key` (empty/null key omits them).
#[no_mangle]
pub extern "C" fn engine_cookie_header_partitioned(
    e: *mut Engine,
    url: *const c_char,
    site: *const c_char,
    is_top_level: i32,
    partition_key: *const c_char,
) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let Some(url) = (unsafe { opt_str(url) }) else {
        return to_c_string(String::new());
    };
    let site = unsafe { opt_str(site) }.unwrap_or("same-site");
    let key = unsafe { opt_str(partition_key) }.filter(|k| !k.is_empty());
    to_c_string(engine.js_host.cookie_header_partitioned(
        url,
        site,
        is_top_level != 0,
        key,
    ))
}

/// JSON array with full cookie attributes (for UI/debugging).
#[no_mangle]
pub extern "C" fn engine_cookie_details_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.js_host.cookie_details_json())
}

#[no_mangle]
pub extern "C" fn engine_cookie_lines(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.js_host.cookie_lines())
}

#[no_mangle]
pub extern "C" fn engine_load_cookie_line(e: *mut Engine, line: *const c_char) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(line) = (unsafe { opt_str(line) }) else {
        return -2;
    };
    engine.js_host.load_cookie_line(line);
    0
}

#[no_mangle]
pub extern "C" fn engine_clear_cookies(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.clear_active_cookies();
}

#[no_mangle]
pub extern "C" fn engine_js_drain_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = engine.js_host.drain_requests();
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            let headers: Vec<String> = r
                .headers
                .iter()
                .map(|(k, v)| {
                    format!(
                        "\"{}\":\"{}\"",
                        crate::json::escape(k),
                        crate::json::escape(v)
                    )
                })
                .collect();
            format!(
                "{{\"id\":{},\"url\":\"{}\",\"method\":\"{}\",\"body\":\"{}\",\"headers\":{{{}}}}}",
                r.id,
                crate::json::escape(&r.url),
                crate::json::escape(&r.method),
                crate::json::escape(&r.body),
                headers.join(",")
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

// ---------------------------------------------------------------------------
// Dynamic <script>/<link> asset bridge
// ---------------------------------------------------------------------------

fn dispatch_dynamic_asset_event(engine: &mut Engine, element_id: usize, ok: bool, error: &str) {
    if element_id == 0 {
        return;
    }
    if let Some(mut realm) = engine.js_host.boa_realm.take() {
        realm.sync_state_from_host(&engine.js_host);
        realm.finish_dynamic_asset(element_id, ok, error);
        realm.sync_into(&mut engine.js_host);
        engine.js_host.boa_realm = Some(realm);
    }
}

fn flush_dynamic_asset_resolutions(engine: &mut Engine) {
    for _round in 0..4096 {
        let pick_id = {
            let host = &engine.js_host;
            let mut pick = None;
            // Async scripts and stylesheets execute as soon as their response
            // arrives (stylesheets block layout only via relayout ordering).
            for a in &host.dynamic_assets {
                if !a.resolved {
                    continue;
                }
                if a.kind == "script" && !a.async_flag {
                    continue;
                }
                pick = Some(a.id);
                break;
            }
            if pick.is_none() {
                // Classic/deferred (non-async) scripts run strictly in queue
                // insertion order: only the earliest pending one may run, and
                // only once its own response has arrived.
                if let Some(first) = host
                    .dynamic_assets
                    .iter()
                    .find(|a| a.kind == "script" && !a.async_flag)
                {
                    if first.resolved {
                        pick = Some(first.id);
                    }
                }
            }
            pick
        };
        let Some(id) = pick_id else { break; };
        let Some(pos) = engine
            .js_host
            .dynamic_assets
            .iter()
            .position(|a| a.id == id)
        else {
            break;
        };
        let asset = engine.js_host.dynamic_assets.remove(pos);
        let Some(rpos) = engine
            .js_host
            .dynamic_resolutions
            .iter()
            .position(|r| r.id == id)
        else {
            engine.js_host.dynamic_assets.insert(pos, asset);
            break;
        };
        let resolution = engine.js_host.dynamic_resolutions.remove(rpos);
        if asset.kind == "stylesheet" {
            if resolution.ok {
                engine.extra_css.push_str(&resolution.body);
                engine.extra_css.push('\n');
            }
            if !engine.html.is_empty() {
                let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
            }
            dispatch_dynamic_asset_event(engine, asset.element_id, resolution.ok, &resolution.error);
        } else {
            if resolution.ok {
                let effective_url = if resolution.url.trim().is_empty() {
                    asset.url.clone()
                } else {
                    resolution.url.clone()
                };
                let doc = engine.doc.clone();
                let page_url = engine.url.clone();
                let result = js::eval_dynamic_script(
                    doc,
                    &page_url,
                    &mut engine.js_host,
                    asset.element_id,
                    &effective_url,
                    asset.module,
                    &resolution.body,
                );
                if let Err(e) = result {
                    engine.js_host.last_error = Some(e);
                }
                if !engine.html.is_empty() {
                    let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
                }
            }
            dispatch_dynamic_asset_event(engine, asset.element_id, resolution.ok, &resolution.error);
        }
    }
}

/// Drains dynamically queued `<script src>` / `<link rel="stylesheet">`
/// asset requests as a JSON array. Each request is returned once; it stays
/// pending until `engine_js_resolve_dynamic_asset` resolves it.
#[no_mangle]
pub extern "C" fn engine_js_drain_dynamic_assets(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = engine.js_host.drain_dynamic_assets();
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"kind\":\"{}\",\"url\":\"{}\",\"module\":{},\"async\":{},\"defer\":{},\"integrity\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.kind),
                crate::json::escape(&r.url),
                r.module,
                r.async_flag,
                r.defer,
                crate::json::escape(&r.integrity)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Resolves a previously drained dynamic script/stylesheet request. For
/// successful scripts the body is evaluated in the page realm with
/// `document.currentScript` set (classic) or as an ES module. For stylesheets
/// the body is appended to the engine stylesheet set. The originating element
/// receives a `load` or `error` event and the scene is relayouted. Returns 0
/// for a known request id, -1 for null engine/unknown id.
#[no_mangle]
pub extern "C" fn engine_js_resolve_dynamic_asset(
    e: *mut Engine,
    id: u64,
    ok: i32,
    url: *const c_char,
    body: *const u8,
    body_len: u64,
    error: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let exists = engine
        .js_host
        .dynamic_assets
        .iter()
        .any(|a| a.id == id && !a.resolved);
    if !exists {
        return -1;
    }
    let parsed_body = unsafe { bytes_to_str(body, body_len) };
    let body_valid = parsed_body.is_some();
    let body_text = parsed_body.unwrap_or("").to_string();
    let err_opt = unsafe { opt_str(error) }
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let url_opt = unsafe { opt_str(url) }
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let succeeded = ok != 0 && err_opt.is_none() && body_valid;
    let err_msg = err_opt.unwrap_or_else(|| {
        if body_valid {
            String::new()
        } else {
            "invalid UTF-8 body".to_string()
        }
    });
    {
        let host = &mut engine.js_host;
        if let Some(asset) = host.dynamic_assets.iter_mut().find(|a| a.id == id) {
            asset.resolved = true;
        }
        host.dynamic_resolutions.retain(|r| r.id != id);
        host.dynamic_resolutions.push(js::DynamicAssetResolution {
            id,
            ok: succeeded,
            url: url_opt.unwrap_or_default(),
            body: body_text,
            error: err_msg,
        });
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        flush_dynamic_asset_resolutions(engine);
        if !engine.html.is_empty() {
            engine.relayout();
        }
    }));
    if result.is_err() {
        return -2;
    }
    0
}

#[no_mangle]
pub extern "C" fn engine_js_drain_ws_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = std::mem::take(&mut engine.js_host.ws_connect_requests);
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"url\":\"{}\",\"protocols\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.url),
                crate::json::escape(&r.protocols)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Backwards-compatible alias for `engine_js_drain_ws_requests`.
#[no_mangle]
pub extern "C" fn engine_js_drain_ws_connect(e: *mut Engine) -> *mut c_char {
    engine_js_drain_ws_requests(e)
}

#[no_mangle]
pub extern "C" fn engine_js_drain_ws_outgoing(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let actions = std::mem::take(&mut engine.js_host.ws_outgoing);
    let items: Vec<String> = actions
        .iter()
        .map(|a| {
            format!(
                "{{\"id\":{},\"kind\":\"{}\",\"data\":\"{}\",\"code\":{}}}",
                a.id,
                crate::json::escape(&a.kind),
                crate::json::escape(&a.data),
                a.code
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Drains queued page-side `ws.send()` calls as `[{"id","data"}]`.
/// Non-send outgoing actions (e.g. closes) stay queued for
/// `engine_js_drain_ws_outgoing`.
#[no_mangle]
pub extern "C" fn engine_js_take_ws_sends(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let actions = std::mem::take(&mut engine.js_host.ws_outgoing);
    let mut sends = Vec::new();
    let mut rest = Vec::new();
    for a in actions {
        if a.kind == "send" {
            sends.push(a);
        } else {
            rest.push(a);
        }
    }
    engine.js_host.ws_outgoing = rest;
    let items: Vec<String> = sends
        .iter()
        .map(|a| {
            format!(
                "{{\"id\":{},\"data\":\"{}\"}}",
                a.id,
                crate::json::escape(&a.data)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Pushes a host WebSocket event (`open`, `message`, `error`, `close`) into
/// the page's Boa realm. `data` is a UTF-8 byte slice (may be empty/null).
#[no_mangle]
pub extern "C" fn engine_js_ws_event(
    e: *mut Engine,
    id: u32,
    kind: *const c_char,
    data: *const u8,
    len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(kind) = (unsafe { opt_str(kind) }) else {
        return -1;
    };
    let data = unsafe { bytes_to_str(data, len) }.unwrap_or("");
    let ok = js::push_ws_event(&mut engine.js_host, id, kind, data);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Backwards-compatible NUL-terminated variant of `engine_js_ws_event`.
#[no_mangle]
pub extern "C" fn engine_js_ws_push_event(
    e: *mut Engine,
    id: u32,
    kind: *const c_char,
    data: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(kind) = (unsafe { opt_str(kind) }) else {
        return -1;
    };
    let data = unsafe { opt_str(data) }.unwrap_or("");
    let ok = js::push_ws_event(&mut engine.js_host, id, kind, data);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn engine_js_ws_connect(e: *mut Engine, url: *const c_char) -> u32 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &mut *e };
    let Some(url) = (unsafe { opt_str(url) }) else {
        return 0;
    };
    if url.is_empty() {
        return 0;
    }
    if engine.js_host.next_ws_id == 0 {
        engine.js_host.next_ws_id = 1;
    }
    let id = engine.js_host.next_ws_id;
    engine.js_host.next_ws_id += 1;
    engine.js_host.ws_connect_requests.push(js::WsConnectRequest {
        id,
        url: url.to_string(),
        protocols: String::new(),
    });
    id
}

/// Queues an outbound WebSocket `send` frame (UTF-8 bytes).
#[no_mangle]
pub extern "C" fn engine_js_ws_send(
    e: *mut Engine,
    id: u32,
    data: *const u8,
    len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let data = unsafe { bytes_to_str(data, len) }.unwrap_or("");
    engine.js_host.ws_outgoing.push(js::WsOutgoing {
        id,
        kind: "send".into(),
        data: data.to_string(),
        code: 0,
    });
    0
}

/// Default close action queued for a WebSocket (code 1000).
#[no_mangle]
pub extern "C" fn engine_js_ws_close(e: *mut Engine, id: u32) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.ws_outgoing.push(js::WsOutgoing {
        id,
        kind: "close".into(),
        data: String::new(),
        code: 1000,
    });
    0
}

#[no_mangle]
pub extern "C" fn engine_js_ws_close_ex(
    e: *mut Engine,
    id: u32,
    code: i32,
    reason: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let reason = unsafe { opt_str(reason) }.unwrap_or("");
    engine.js_host.ws_outgoing.push(js::WsOutgoing {
        id,
        kind: "close".into(),
        data: reason.to_string(),
        code: if code == 0 { 1000 } else { code },
    });
    0
}

/// Returns the JS WebSocket readyState (0..3) or -1 when unknown.
#[no_mangle]
pub extern "C" fn engine_js_ws_state(e: *mut Engine, id: u32) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    js::ws_state(&mut engine.js_host, id).unwrap_or(-1)
}

// ---------------------------------------------------------------------------
// Server-Sent Events (EventSource)
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn engine_js_drain_sse_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = std::mem::take(&mut engine.js_host.sse_connect_requests);
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"url\":\"{}\",\"withCredentials\":{},\"lastEventId\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.url),
                if r.with_credentials { "true" } else { "false" },
                crate::json::escape(&r.last_event_id)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Pushes an SSE event (`open`, `message`, `error`, `close`, or a custom SSE
/// `event:` name) into the page's EventSource handlers.
#[no_mangle]
pub extern "C" fn engine_js_sse_event(
    e: *mut Engine,
    id: u32,
    event: *const c_char,
    data: *const c_char,
    last_event_id: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let event_name = unsafe { opt_str(event) }.unwrap_or("message");
    let data_str = unsafe { opt_str(data) }.unwrap_or("");
    let last_id = unsafe { opt_str(last_event_id) }.unwrap_or("");
    let ok = js::push_sse_event(&mut engine.js_host, id, event_name, data_str, last_id);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Byte-length variant of `engine_js_sse_event` for payloads with arbitrary
/// content (e.g. newlines/NULs).
#[no_mangle]
pub extern "C" fn engine_js_sse_event_bytes(
    e: *mut Engine,
    id: u32,
    event: *const c_char,
    data: *const u8,
    len: u64,
    last_event_id: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let event_name = unsafe { opt_str(event) }.unwrap_or("message");
    let data_str = unsafe { bytes_to_str(data, len) }.unwrap_or("");
    let last_id = unsafe { opt_str(last_event_id) }.unwrap_or("");
    let ok = js::push_sse_event(&mut engine.js_host, id, event_name, data_str, last_id);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn engine_js_take_sse_closes(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let ids: Vec<String> = engine
        .js_host
        .sse_closes
        .drain(..)
        .map(|id| format!("{{\"id\":{id}}}"))
        .collect();
    to_c_string(format!("[{}]", ids.join(",")))
}

#[no_mangle]
pub extern "C" fn engine_js_sse_state(e: *mut Engine, id: u32) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    js::sse_state(&mut engine.js_host, id).unwrap_or(-1)
}

// ---------------------------------------------------------------------------
// Media Source Extensions (MSE)
// ---------------------------------------------------------------------------

fn json_f64(n: f64) -> String {
    if !n.is_finite() {
        "null".into()
    } else if n == n.trunc() && n.abs() < 1e15 {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

/// Drains queued MSE control requests as JSON:
/// `[{"id","type","mediaSourceId","sourceBufferId","mime","start","end","detail"}]`.
#[no_mangle]
pub extern "C" fn engine_js_drain_mse_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = std::mem::take(&mut engine.js_host.mse_requests);
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"type\":\"{}\",\"mediaSourceId\":{},\"sourceBufferId\":{},\"mime\":\"{}\",\"start\":{},\"end\":{},\"detail\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.kind),
                r.media_source_id,
                r.source_buffer_id,
                crate::json::escape(&r.mime),
                json_f64(r.start),
                json_f64(r.end),
                crate::json::escape(&r.detail)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Drains queued `SourceBuffer.appendBuffer` payloads as JSON with lowercase
/// hex bytes: `[{"id","mediaSourceId","sourceBufferId","mime","dataHex"}]`.
#[no_mangle]
pub extern "C" fn engine_js_take_mse_chunks(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let chunks = std::mem::take(&mut engine.js_host.mse_chunks);
    let items: Vec<String> = chunks
        .iter()
        .map(|c| {
            format!(
                "{{\"id\":{},\"mediaSourceId\":{},\"sourceBufferId\":{},\"mime\":\"{}\",\"dataHex\":\"{}\"}}",
                c.id,
                c.media_source_id,
                c.source_buffer_id,
                crate::json::escape(&c.mime),
                crate::json::escape(&c.data_hex)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Pushes a host MSE event (`sourceopen`, `sourceended`, `sourceclose`,
/// `updateend`, `error`, `abort`, `bufferedchange`, ...) into the Boa realm.
/// `detail` is optional JSON (e.g. `[[0,2.5]]` for updated buffered ranges).
#[no_mangle]
pub extern "C" fn engine_js_mse_event(
    e: *mut Engine,
    media_source_id: u32,
    source_buffer_id: u32,
    kind: *const c_char,
    detail: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(kind) = (unsafe { opt_str(kind) }) else {
        return -1;
    };
    let detail = unsafe { opt_str(detail) }.unwrap_or("");
    let ok = js::push_mse_event(&mut engine.js_host, media_source_id, source_buffer_id, kind, detail);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Byte-length variant of `engine_js_mse_event` for non-NUL detail payloads.
#[no_mangle]
pub extern "C" fn engine_js_mse_event_bytes(
    e: *mut Engine,
    media_source_id: u32,
    source_buffer_id: u32,
    kind: *const c_char,
    detail: *const u8,
    detail_len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(kind) = (unsafe { opt_str(kind) }) else {
        return -1;
    };
    let detail = unsafe { bytes_to_str(detail, detail_len) }.unwrap_or("");
    let ok = js::push_mse_event(&mut engine.js_host, media_source_id, source_buffer_id, kind, detail);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Returns JSON state for a MediaSource (readyState, duration, sourceBuffers,
/// buffered ranges, updating flags, ...) or an empty string if unknown.
#[no_mangle]
pub extern "C" fn engine_js_mse_state(e: *mut Engine, media_source_id: u32) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    match js::mse_state(&mut engine.js_host, media_source_id) {
        Some(s) => to_c_string(s),
        None => to_c_string(String::new()),
    }
}

// ---------------------------------------------------------------------------
// Encrypted Media Extensions (EME)
// ---------------------------------------------------------------------------

/// Drains queued EME requests as JSON:
/// `[{"id","type","keySystem","sessionId","initDataType","initDataHex","sessionType","dataHex"}]`.
#[no_mangle]
pub extern "C" fn engine_js_drain_eme_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = std::mem::take(&mut engine.js_host.eme_requests);
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"type\":\"{}\",\"keySystem\":\"{}\",\"sessionId\":\"{}\",\"initDataType\":\"{}\",\"initDataHex\":\"{}\",\"sessionType\":\"{}\",\"dataHex\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.kind),
                crate::json::escape(&r.key_system),
                crate::json::escape(&r.session_id),
                crate::json::escape(&r.init_data_type),
                crate::json::escape(&r.init_data_hex),
                crate::json::escape(&r.session_type),
                crate::json::escape(&r.data_hex)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Host response for a queued EME license request: resolves pending
/// `MediaKeySession.update()` promises and marks the license as acknowledged.
#[no_mangle]
pub extern "C" fn engine_js_eme_license(
    e: *mut Engine,
    id: u32,
    license_bytes_hex: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let hex = unsafe { opt_str(license_bytes_hex) }.unwrap_or("");
    let ok = js::push_eme_license(&mut engine.js_host, id, hex);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Host error for a queued EME license request: rejects pending
/// `update()`/`closed` promises and dispatches an `error` event.
#[no_mangle]
pub extern "C" fn engine_js_eme_error(
    e: *mut Engine,
    id: u32,
    message: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let msg = unsafe { opt_str(message) }.unwrap_or("EME error");
    let ok = js::push_eme_error(&mut engine.js_host, id, msg);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Updates a key status in a MediaKeySession (`usable`, `output-restricted`,
/// `output-downgraded`, `internal-error`, `expired`, `released`,
/// `status-pending`) and dispatches `keystatuseschange`.
#[no_mangle]
pub extern "C" fn engine_js_eme_key_status(
    e: *mut Engine,
    session_id: *const c_char,
    key_id_hex: *const c_char,
    status: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(session_id) = (unsafe { opt_str(session_id) }) else {
        return -1;
    };
    let key_id = unsafe { opt_str(key_id_hex) }.unwrap_or("");
    let status = unsafe { opt_str(status) }.unwrap_or("internal-error");
    let ok = js::push_eme_key_status(&mut engine.js_host, session_id, key_id, status);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Pushes a host EME session message (`license-request`, `license-renewal`,
/// `license-release`) with hex bytes to a session.
#[no_mangle]
pub extern "C" fn engine_js_eme_message(
    e: *mut Engine,
    session_id: *const c_char,
    message_type: *const c_char,
    message_bytes_hex: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(session_id) = (unsafe { opt_str(session_id) }) else {
        return -1;
    };
    let message_type = unsafe { opt_str(message_type) }.unwrap_or("license-request");
    let hex = unsafe { opt_str(message_bytes_hex) }.unwrap_or("");
    let ok = js::push_eme_message(&mut engine.js_host, session_id, message_type, hex);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Dispatches a `keystorechange` event to a session (or all sessions when
/// `session_id` is empty/null).
#[no_mangle]
pub extern "C" fn engine_js_eme_keystorechange(
    e: *mut Engine,
    session_id: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let sid = unsafe { opt_str(session_id) }.unwrap_or("");
    let ok = js::push_eme_keystorechange(&mut engine.js_host, sid);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

/// Dispatches an `encrypted` event on a media element (by DOM node id).
#[no_mangle]
pub extern "C" fn engine_js_eme_encrypted(
    e: *mut Engine,
    dom_id: u32,
    init_data_type: *const c_char,
    init_data_hex: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let init_data_type = unsafe { opt_str(init_data_type) }.unwrap_or("cenc");
    let hex = unsafe { opt_str(init_data_hex) }.unwrap_or("");
    let ok = js::push_eme_encrypted(&mut engine.js_host, dom_id, init_data_type, hex);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

// ---------------------------------------------------------------------------
// Web Workers
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn engine_js_drain_worker_requests(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let reqs = std::mem::take(&mut engine.js_host.worker_requests);
    let items: Vec<String> = reqs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"url\":\"{}\",\"type\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.url),
                crate::json::escape(&r.worker_type)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Drains messages posted from page scripts to Workers via
/// `worker.postMessage(...)` as `[{"workerId","data"}]`.
#[no_mangle]
pub extern "C" fn engine_js_take_worker_posts(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let posts = std::mem::take(&mut engine.js_host.worker_posts);
    let items: Vec<String> = posts
        .iter()
        .map(|p| {
            format!(
                "{{\"workerId\":{},\"data\":\"{}\"}}",
                p.worker_id,
                crate::json::escape(&p.data)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Delivers a message from a Worker to the page-side `Worker` object's
/// `onmessage`/`addEventListener('message')` handlers.
#[no_mangle]
pub extern "C" fn engine_js_worker_message(
    e: *mut Engine,
    worker_id: u32,
    data: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let data_str = unsafe { opt_str(data) }.unwrap_or("");
    let ok = js::push_worker_message(&mut engine.js_host, worker_id, data_str);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn engine_js_worker_message_bytes(
    e: *mut Engine,
    worker_id: u32,
    data: *const u8,
    len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let data_str = unsafe { bytes_to_str(data, len) }.unwrap_or("");
    let ok = js::push_worker_message(&mut engine.js_host, worker_id, data_str);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn engine_js_take_worker_closes(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let ids: Vec<String> = engine
        .js_host
        .worker_closes
        .drain(..)
        .map(|id| format!("{{\"id\":{id}}}"))
        .collect();
    to_c_string(format!("[{}]", ids.join(",")))
}

/// Registers a fetched worker script in the engine module map so the
/// in-realm Worker simulation can execute it locally (keyed by URL).
#[no_mangle]
pub extern "C" fn engine_js_worker_script(
    e: *mut Engine,
    url: *const c_char,
    src: *const u8,
    len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let (Some(url), Some(src)) = (unsafe { opt_str(url) }, unsafe { bytes_to_str(src, len) })
    else {
        return -2;
    };
    if url.is_empty() {
        return -2;
    }
    engine.js_host.modules.insert(url.to_string(), src.to_string());
    0
}

// ---------------------------------------------------------------------------
// Service Worker / PWA registration
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn engine_js_drain_sw_registrations(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let regs = std::mem::take(&mut engine.js_host.sw_registrations);
    let items: Vec<String> = regs
        .iter()
        .map(|r| {
            format!(
                "{{\"id\":{},\"url\":\"{}\",\"scope\":\"{}\"}}",
                r.id,
                crate::json::escape(&r.url),
                crate::json::escape(&r.scope)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Registers Service Worker script source keyed by URL so registration can
/// run its `install`/`activate`/`fetch` handlers in the lightweight worker
/// simulation. Returns 0 on success, -1 null engine, -2 invalid args.
#[no_mangle]
pub extern "C" fn engine_js_sw_script(
    e: *mut Engine,
    url: *const c_char,
    src: *const u8,
    len: u64,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let (Some(url), Some(src)) = (unsafe { opt_str(url) }, unsafe { bytes_to_str(src, len) })
    else {
        return -2;
    };
    if url.is_empty() {
        return -2;
    }
    engine.js_host.register_script_source(url, src);
    0
}

/// Dispatches a `fetch` event to the active Service Worker whose scope
/// matches `url`. Returns a JSON decision object:
/// `{"intercepted":true,"response":{"status","statusText","headers","body","url"}}`
/// or `{"intercepted":false}` (optionally `pending`/`error`).
#[no_mangle]
pub extern "C" fn engine_js_sw_intercept(
    e: *mut Engine,
    url: *const c_char,
    method: *const c_char,
    mode: *const c_char,
) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let Some(url) = (unsafe { opt_str(url) }) else {
        return to_c_string("{\"intercepted\":false}".to_string());
    };
    let method = unsafe { opt_str(method) }.unwrap_or("GET");
    let method = if method.trim().is_empty() { "GET" } else { method };
    let mode = unsafe { opt_str(mode) }.unwrap_or("cors");
    let doc = engine.doc.clone();
    let page_url = engine.url.clone();
    let decision = js::sw_intercept(
        doc,
        &page_url,
        &mut engine.js_host,
        url,
        method,
        mode,
    );
    to_c_string(decision)
}

/// Alias for `engine_js_drain_sw_registrations`.
#[no_mangle]
pub extern "C" fn engine_js_drain_service_worker_requests(e: *mut Engine) -> *mut c_char {
    engine_js_drain_sw_registrations(e)
}

#[no_mangle]
pub extern "C" fn engine_js_current_url(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let url = js::boa_current_url(&engine.js_host).unwrap_or_else(|| engine.url.clone());
    to_c_string(url)
}

#[no_mangle]
pub extern "C" fn engine_js_resolve_request(
    e: *mut Engine,
    id: u32,
    status: i32,
    body: *const u8,
    len: u64,
    error: *const c_char,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let body_str = unsafe { bytes_to_str(body, len) }.unwrap_or("");
    let err = unsafe { opt_str(error) }.filter(|s| !s.is_empty());
    let url = engine.url.clone();
    let doc = engine.doc.clone();
    let ok = js::resolve_request(doc, &url, &mut engine.js_host, id, status, body_str, err);
    if ok {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn engine_js_next_timer_ms(e: *mut Engine) -> f64 {
    if e.is_null() {
        return -1.0;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.next_timer_ms().unwrap_or(-1.0)
}

#[no_mangle]
pub extern "C" fn engine_js_run_timers(e: *mut Engine) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let url = engine.url.clone();
    let doc = engine.doc.clone();
    let count = js::run_due_timers(doc, &url, &mut engine.js_host);
    if count > 0 {
        let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    }
    count as i32
}

#[no_mangle]
pub extern "C" fn engine_add_background_script(
    e: *mut Engine,
    id: *const c_char,
    js: *const u8,
    js_len: u64,
) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    let (Some(id), Some(js)) = (unsafe { opt_str(id) }, unsafe { bytes_to_str(js, js_len) })
    else {
        return;
    };
    let id = if id.is_empty() { "background" } else { id };
    engine.ext.add_background_script(id, js);
    engine.sync_backgrounds();
}

#[no_mangle]
pub extern "C" fn engine_clear_background_scripts(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.ext.clear_background_scripts();
    engine.js_host.background_scripts.clear();
}

#[no_mangle]
pub extern "C" fn engine_storage_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let mut keys: Vec<&String> = engine.js_host.storage.keys().collect();
    keys.sort();
    let items: Vec<String> = keys
        .iter()
        .map(|k| {
            let v = engine.js_host.storage.get(*k).map(String::as_str).unwrap_or("");
            format!(
                "{{\"key\":\"{}\",\"value\":\"{}\"}}",
                crate::json::escape(k),
                crate::json::escape(v)
            )
        })
        .collect();
    to_c_string(format!("[{}]", items.join(",")))
}

/// Returns the persisted IndexedDB + Cache API JSON snapshot.
#[no_mangle]
pub extern "C" fn engine_web_storage_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.js_host.web_storage_json())
}

/// Imports a previously exported IndexedDB + Cache API JSON snapshot. The
/// live Boa realm is dropped so the next script execution hydrates it.
/// Returns 0 on success, -1 null engine, -2 invalid UTF-8, -3 invalid JSON.
#[no_mangle]
pub extern "C" fn engine_load_web_storage(e: *mut Engine, data: *const u8, len: u64) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(text) = (unsafe { bytes_to_str(data, len) }) else {
        return -2;
    };
    let trimmed = text.trim();
    if !trimmed.is_empty() && crate::js::json_mini::parse(trimmed).is_err() {
        return -3;
    }
    engine.js_host.load_web_storage(text);
    0
}

/// Supplies an import map JSON document (`imports` + `scopes`) to the module
/// loader. Returns 0 on success, -1 null engine, -2 invalid UTF-8, -3 invalid
/// JSON.
#[no_mangle]
pub extern "C" fn engine_set_import_map(e: *mut Engine, data: *const u8, len: u64) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(text) = (unsafe { bytes_to_str(data, len) }) else {
        return -2;
    };
    let trimmed = text.trim();
    if !trimmed.is_empty() && crate::js::json_mini::parse(trimmed).is_err() {
        return -3;
    }
    engine.js_host.set_import_map(text);
    0
}

/// Clears any import map previously configured via `engine_set_import_map`.
#[no_mangle]
pub extern "C" fn engine_clear_import_map(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.set_import_map("");
}

#[no_mangle]
pub extern "C" fn engine_storage_remove(e: *mut Engine, key: *const c_char) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(key) = (unsafe { opt_str(key) }) else { return -2 };
    engine.js_host.remove_storage_item(key);
    0
}

#[no_mangle]
pub extern "C" fn engine_storage_clear(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.clear_storage();
}

/// JSON snapshot of storage quota accounting:
/// `{entries,bytes,quotaBytes,oldestKey,localStorageBytes,cookieBytes,...}`.
#[no_mangle]
pub extern "C" fn engine_storage_usage_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.js_host.storage_usage_json())
}

/// Sets the storage quota in bytes and evicts LRU entries if the current
/// usage exceeds the new limit. Returns 0 on success, -1 for null engine and
/// -2 for a negative quota.
#[no_mangle]
pub extern "C" fn engine_set_storage_quota(e: *mut Engine, bytes: i64) -> i32 {
    if e.is_null() {
        return -1;
    }
    if bytes < 0 {
        return -2;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.set_storage_quota(bytes as usize);
    0
}

/// Evicts LRU non-protected localStorage entries until usage is at or below
/// `target_bytes`. Returns the number of evicted entries (or -1 for null).
#[no_mangle]
pub extern "C" fn engine_storage_evict(e: *mut Engine, target_bytes: i64) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let target = if target_bytes < 0 { 0 } else { target_bytes as usize };
    engine.js_host.storage_evict_to(target) as i32
}

/// Protects (protected != 0) or unprotects a localStorage key from LRU
/// eviction. Returns 0 on success, -1 for null engine, -2 for a null key.
#[no_mangle]
pub extern "C" fn engine_storage_protect(
    e: *mut Engine,
    key: *const c_char,
    protected: i32,
) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(key) = (unsafe { opt_str(key) }) else { return -2 };
    engine.js_host.protect_storage_key(key, protected != 0);
    0
}

/// Enables (enabled != 0) or disables engine-level incognito isolation. The
/// normal storage/cookie namespaces are preserved untouched while incognito
/// is active.
#[no_mangle]
pub extern "C" fn engine_set_incognito(e: *mut Engine, enabled: i32) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.set_incognito(enabled != 0);
    0
}

#[no_mangle]
pub extern "C" fn engine_is_incognito(e: *mut Engine) -> i32 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &*e };
    if engine.js_host.is_incognito() { 1 } else { 0 }
}

/// Clears ephemeral incognito storage and cookies without touching normal
/// session state. Leaves the incognito mode flag unchanged.
#[no_mangle]
pub extern "C" fn engine_reset_incognito(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.reset_incognito();
}

#[no_mangle]
pub extern "C" fn engine_remove_cookie(e: *mut Engine, name: *const c_char) -> i32 {
    if e.is_null() {
        return -1;
    }
    let engine = unsafe { &mut *e };
    let Some(name) = (unsafe { opt_str(name) }) else { return -2 };
    engine.js_host.remove_active_cookie(name);
    0
}

#[no_mangle]
pub extern "C" fn engine_scene_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let json = catch_unwind(AssertUnwindSafe(|| {
        engine.relayout();
        engine.scene_json_text()
    }))
    .unwrap_or_else(|_| "{\"width\":0,\"height\":0,\"background\":\"#000000\",\"boxes\":[]}".to_string());
    to_c_string(json)
}

/// Serializes the current scene into the compact versioned binary format.
///
/// On success writes the byte length to `out_len` (which must be non-null) and
/// returns an owned buffer that the caller must release with
/// [`engine_scene_binary_free`]. Returns null and leaves `*out_len = 0` when
/// the engine pointer is null, `out_len` is null, or encoding fails (for
/// example after a caught panic). Layout: `docs/scene_protocol.md`.
#[no_mangle]
pub extern "C" fn engine_scene_binary(e: *mut Engine, out_len: *mut u64) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    unsafe {
        *out_len = 0;
    }
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let encoded = catch_unwind(AssertUnwindSafe(|| {
        engine.relayout();
        let title = engine.doc.borrow().document_title().unwrap_or_default();
        engine
            .layout_cache
            .scene()
            .to_binary_with_meta(&title, &engine.url)
    }));
    match encoded {
        Ok(bytes) if !bytes.is_empty() => {
            let len = bytes.len();
            if len > u32::MAX as usize {
                return ptr::null_mut();
            }
            let mut boxed = bytes.into_boxed_slice();
            let ptr = boxed.as_mut_ptr();
            std::mem::forget(boxed);
            unsafe {
                *out_len = len as u64;
            }
            ptr
        }
        _ => ptr::null_mut(),
    }
}

/// Releases a buffer returned by [`engine_scene_binary`]. `len` must be the
/// exact length written by `engine_scene_binary`; passing a mismatched length
/// or freeing twice is undefined behaviour.
#[no_mangle]
pub extern "C" fn engine_scene_binary_free(p: *mut u8, len: u64) {
    if p.is_null() || len == 0 {
        return;
    }
    if len > usize::MAX as u64 {
        return;
    }
    unsafe {
        let slice = ptr::slice_from_raw_parts_mut(p, len as usize);
        drop(Box::from_raw(slice));
    }
}

/// Returns the Document mutation revision (bumped by DOM helper mutations).
/// Direct JS-runtime field writes that bypass helpers are still detected by
/// the layout cache's content fingerprint at the next layout check.
#[no_mangle]
pub extern "C" fn engine_dom_revision(e: *mut Engine) -> u64 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &*e };
    engine.doc.borrow().revision()
}

/// Number of dirty node ids currently recorded by the document (mutated
/// nodes plus their marked ancestors).
#[no_mangle]
pub extern "C" fn engine_dom_dirty_count(e: *mut Engine) -> u64 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &*e };
    engine.doc.borrow().dirty_count() as u64
}

/// Number of full-document layout runs performed by this engine.
#[no_mangle]
pub extern "C" fn engine_layout_count(e: *mut Engine) -> u64 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &*e };
    engine.layout_cache.stats().layouts
}

/// Number of layout checks served from the cached scene.
#[no_mangle]
pub extern "C" fn engine_layout_cache_hits(e: *mut Engine) -> u64 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &*e };
    engine.layout_cache.stats().hits
}

/// Diagnostic JSON for the layout cache, DOM revision and dirty-node counter.
#[no_mangle]
pub extern "C" fn engine_layout_stats_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let stats = engine.layout_cache.stats();
    let (revision, dirty) = {
        let doc = engine.doc.borrow();
        (doc.revision(), doc.dirty_count())
    };
    let json = format!(
        "{{\"dom_revision\":{},\"dirty_nodes\":{},\"layouts\":{},\"cache_hits\":{},\"invalidations\":{},\"last_layout_nanos\":{},\"total_layout_nanos\":{}}}",
        revision,
        dirty,
        stats.layouts,
        stats.hits,
        stats.invalidations,
        stats.last_layout_nanos,
        stats.total_layout_nanos
    );
    to_c_string(json)
}

#[no_mangle]
pub extern "C" fn engine_video_src(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &mut *e };
    let _ = catch_unwind(AssertUnwindSafe(|| engine.relayout()));
    let src = engine
        .layout_cache
        .scene()
        .video_src()
        .unwrap_or("")
        .to_string();
    to_c_string(src)
}

#[no_mangle]
pub extern "C" fn engine_string_free(p: *mut c_char) {
    if !p.is_null() {
        unsafe {
            drop(CString::from_raw(p));
        }
    }
}

// ---------------------------------------------------------------------------
// Extension runtime hooks
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn engine_add_rule(
    e: *mut Engine,
    pattern: *const c_char,
    kinds: *const c_char,
    action: *const c_char,
) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    let (Some(pattern), Some(kinds), Some(action)) = (
        unsafe { opt_str(pattern) },
        unsafe { opt_str(kinds) },
        unsafe { opt_str(action) },
    ) else {
        return;
    };
    engine.ext.add_rule(pattern, kinds, action);
}

#[no_mangle]
pub extern "C" fn engine_clear_extensions(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.ext = ExtState::new();
    engine.js_host.background_scripts.clear();
}

#[no_mangle]
pub extern "C" fn engine_should_block(e: *mut Engine, url: *const c_char, kind: *const c_char) -> i32 {
    if e.is_null() {
        return 0;
    }
    let engine = unsafe { &*e };
    let (Some(url), Some(kind)) = (unsafe { opt_str(url) }, unsafe { opt_str(kind) }) else {
        return 0;
    };
    if engine.ext.should_block(url, kind) { 1 } else { 0 }
}

#[no_mangle]
pub extern "C" fn engine_add_module(e: *mut Engine, url: *const c_char, src: *const u8, len: u64) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    let (Some(url), Some(src)) = (unsafe { opt_str(url) }, unsafe { bytes_to_str(src, len) }) else {
        return;
    };
    if !url.is_empty() {
        engine.js_host.modules.insert(url.to_string(), src.to_string());
    }
}

#[no_mangle]
pub extern "C" fn engine_clear_modules(e: *mut Engine) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    engine.js_host.modules.clear();
}

#[no_mangle]
pub extern "C" fn engine_add_script(
    e: *mut Engine,
    pattern: *const c_char,
    run_at: *const c_char,
    js: *const u8,
    js_len: u64,
) {
    if e.is_null() {
        return;
    }
    let engine = unsafe { &mut *e };
    let (Some(pattern), Some(run_at), Some(js)) = (
        unsafe { opt_str(pattern) },
        unsafe { opt_str(run_at) },
        unsafe { bytes_to_str(js, js_len) },
    ) else {
        return;
    };
    engine.ext.add_script(pattern, run_at, js);
}

#[no_mangle]
pub extern "C" fn engine_scripts_json(e: *mut Engine, url: *const c_char) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    let url = unsafe { opt_str(url) }.unwrap_or("");
    to_c_string(engine.ext.scripts_json(url))
}

#[no_mangle]
pub extern "C" fn engine_rules_json(e: *mut Engine) -> *mut c_char {
    if e.is_null() {
        return ptr::null_mut();
    }
    let engine = unsafe { &*e };
    to_c_string(engine.ext.rules_json())
}

// ---------------------------------------------------------------------------
// Media player (FFmpeg-backed)
// ---------------------------------------------------------------------------

#[repr(C)]
pub struct FrameInfo {
    pub ptr: *const u8,
    pub len: u64,
    pub width: u32,
    pub height: u32,
    pub pts_ms: f64,
    pub serial: u64,
    pub duration_ms: f64,
}

fn empty_frame_info() -> FrameInfo {
    FrameInfo {
        ptr: ptr::null(),
        len: 0,
        width: 0,
        height: 0,
        pts_ms: 0.0,
        serial: 0,
        duration_ms: 0.0,
    }
}

#[no_mangle]
pub extern "C" fn player_open(path: *const c_char, width: u32, height: u32) -> *mut Player {
    let Some(path) = (unsafe { opt_str(path) }) else {
        return ptr::null_mut();
    };
    match Player::open(path, width, height) {
        Ok(p) => Box::into_raw(Box::new(p)),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn player_free(p: *mut Player) {
    if !p.is_null() {
        unsafe {
            drop(Box::from_raw(p));
        }
    }
}

#[no_mangle]
pub extern "C" fn player_play(p: *mut Player) {
    if !p.is_null() {
        unsafe { &*p }.play();
    }
}

#[no_mangle]
pub extern "C" fn player_pause(p: *mut Player) {
    if !p.is_null() {
        unsafe { &*p }.pause();
    }
}

#[no_mangle]
pub extern "C" fn player_seek(p: *mut Player, ms: f64) {
    if !p.is_null() {
        unsafe { &*p }.seek(ms);
    }
}

#[no_mangle]
pub extern "C" fn player_set_rate(p: *mut Player, rate: f64) {
    if !p.is_null() {
        unsafe { &*p }.set_rate(rate);
    }
}

#[no_mangle]
pub extern "C" fn player_set_volume(p: *mut Player, volume: f64) {
    if !p.is_null() {
        unsafe { &*p }.set_volume(volume);
    }
}

#[no_mangle]
pub extern "C" fn player_is_playing(p: *mut Player) -> i32 {
    if p.is_null() {
        return 0;
    }
    if unsafe { &*p }.is_playing() { 1 } else { 0 }
}

#[no_mangle]
pub extern "C" fn player_duration_ms(p: *mut Player) -> f64 {
    if p.is_null() {
        return 0.0;
    }
    unsafe { &*p }.duration_ms
}

#[no_mangle]
pub extern "C" fn player_read_frame(p: *mut Player, out: *mut FrameInfo) -> i32 {
    if p.is_null() || out.is_null() {
        return 0;
    }
    let view = unsafe { &*p }.frame_view();
    let info = FrameInfo {
        ptr: view.ptr,
        len: view.len as u64,
        width: view.width,
        height: view.height,
        pts_ms: view.pts_ms,
        serial: view.serial,
        duration_ms: view.duration_ms,
    };
    unsafe {
        ptr::write(out, info);
    }
    1
}

#[no_mangle]
pub extern "C" fn player_frame_info_empty() -> FrameInfo {
    empty_frame_info()
}

// ---------------------------------------------------------------------------
// Widevine L3 DRM session + CENC decryption
// ---------------------------------------------------------------------------

use crate::drm::{self, DrmSession};

static DRM_LAST_ERROR: std::sync::Mutex<String> = std::sync::Mutex::new(String::new());

fn set_drm_error(message: String) {
    if let Ok(mut guard) = DRM_LAST_ERROR.lock() {
        *guard = message;
    }
}

#[no_mangle]
pub extern "C" fn drm_session_new(wvd_path: *const c_char) -> *mut DrmSession {
    let Some(path) = (unsafe { opt_str(wvd_path) }) else {
        set_drm_error("missing WVD path".into());
        return ptr::null_mut();
    };
    match DrmSession::from_wvd_path(path) {
        Ok(session) => Box::into_raw(Box::new(session)),
        Err(e) => {
            set_drm_error(e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_session_free(session: *mut DrmSession) {
    if !session.is_null() {
        unsafe {
            drop(Box::from_raw(session));
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_session_error(session: *mut DrmSession) -> *mut c_char {
    if session.is_null() {
        return to_c_string(String::new());
    }
    let msg = unsafe { &*session }.last_error.clone();
    to_c_string(msg)
}

#[no_mangle]
pub extern "C" fn drm_session_info(session: *mut DrmSession) -> *mut c_char {
    if session.is_null() {
        return to_c_string("{}".to_string());
    }
    to_c_string(unsafe { &*session }.device_info_json())
}

#[no_mangle]
pub extern "C" fn drm_session_challenge(
    session: *mut DrmSession,
    pssh: *const u8,
    pssh_len: u64,
    license_type: *const c_char,
    out_len: *mut u64,
) -> *mut u8 {
    if !out_len.is_null() {
        unsafe {
            *out_len = 0;
        }
    }
    if session.is_null() || pssh.is_null() || pssh_len == 0 || out_len.is_null() {
        set_drm_error("invalid arguments to drm_session_challenge".into());
        return ptr::null_mut();
    }
    let session_ref = unsafe { &mut *session };
    let pssh_bytes = unsafe { std::slice::from_raw_parts(pssh, pssh_len as usize) };
    let license_type = unsafe { opt_str(license_type) }.unwrap_or("STREAMING");
    match session_ref.challenge(pssh_bytes, license_type) {
        Ok(bytes) => {
            let len = bytes.len();
            let boxed = bytes.into_boxed_slice();
            let raw = Box::into_raw(boxed) as *mut u8;
            unsafe {
                *out_len = len as u64;
            }
            raw
        }
        Err(e) => {
            session_ref.last_error = e.clone();
            set_drm_error(e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_bytes_free(ptr: *mut u8, len: u64) {
    if !ptr.is_null() {
        unsafe {
            let raw = ptr::slice_from_raw_parts_mut(ptr, len as usize);
            drop(Box::from_raw(raw));
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_session_parse_license(
    session: *mut DrmSession,
    license: *const u8,
    license_len: u64,
) -> *mut c_char {
    if session.is_null() || license.is_null() || license_len == 0 {
        return to_c_string("{\"error\":\"invalid arguments to drm_session_parse_license\"}".to_string());
    }
    let session_ref = unsafe { &mut *session };
    let data = unsafe { std::slice::from_raw_parts(license, license_len as usize) };
    match session_ref.parse_license(data) {
        Ok(_) => to_c_string(session_ref.keys_json()),
        Err(e) => {
            session_ref.last_error = e.clone();
            set_drm_error(e.clone());
            to_c_string(session_ref.keys_json_or_error(&e))
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_extract_pssh_b64(media_path: *const c_char) -> *mut c_char {
    let Some(path) = (unsafe { opt_str(media_path) }) else {
        set_drm_error("missing media path".into());
        return to_c_string(String::new());
    };
    match drm::extract_pssh_from_mp4_file(path) {
        Ok(box_bytes) => to_c_string(drm::base64_encode(&box_bytes)),
        Err(e) => {
            set_drm_error(e);
            to_c_string(String::new())
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_decrypt_file(
    input: *const c_char,
    output: *const c_char,
    key_hex: *const c_char,
) -> i32 {
    let (Some(input), Some(output), Some(key)) = (
        unsafe { opt_str(input) },
        unsafe { opt_str(output) },
        unsafe { opt_str(key_hex) },
    ) else {
        set_drm_error("invalid arguments to drm_decrypt_file".into());
        return -1;
    };
    match drm::decrypt_mp4_with_key(input, output, key) {
        Ok(()) => 0,
        Err(e) => {
            set_drm_error(e);
            -2
        }
    }
}

#[no_mangle]
pub extern "C" fn drm_last_error() -> *mut c_char {
    let msg = DRM_LAST_ERROR
        .lock()
        .map(|guard| guard.clone())
        .unwrap_or_default();
    to_c_string(msg)
}

/// Decrypt using KID->key pairs (one `kid:key` per line) — supports key
/// rotation and separate audio/video keys.
#[no_mangle]
pub extern "C" fn drm_decrypt_file_keys(
    input: *const c_char,
    output: *const c_char,
    key_pairs: *const c_char,
) -> i32 {
    let (Some(input), Some(output), Some(pairs_text)) = (
        unsafe { opt_str(input) },
        unsafe { opt_str(output) },
        unsafe { opt_str(key_pairs) },
    ) else {
        set_drm_error("invalid arguments to drm_decrypt_file_keys".into());
        return -1;
    };
    let mut keys: Vec<(String, String)> = Vec::new();
    for line in pairs_text.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some((kid, key)) = line.split_once(':') {
            keys.push((kid.trim().to_string(), key.trim().to_string()));
        } else {
            keys.push((String::new(), line.to_string()));
        }
    }
    match drm::decrypt_mp4_with_keys(input, output, &keys) {
        Ok(()) => 0,
        Err(e) => {
            set_drm_error(e);
            -2
        }
    }
}

/// AES-128-CBC decrypt with PKCS#7 unpad (HLS AES-128 whole-segment decrypt).
#[no_mangle]
pub extern "C" fn drm_aes128_decrypt(
    key_hex: *const c_char,
    iv_hex: *const c_char,
    data: *const u8,
    data_len: u64,
    out_len: *mut u64,
) -> *mut u8 {
    if !out_len.is_null() {
        unsafe {
            *out_len = 0;
        }
    }
    let (Some(key), Some(iv)) = (unsafe { opt_str(key_hex) }, unsafe { opt_str(iv_hex) }) else {
        set_drm_error("invalid arguments to drm_aes128_decrypt".into());
        return ptr::null_mut();
    };
    if data.is_null() || data_len == 0 || out_len.is_null() {
        set_drm_error("missing data for drm_aes128_decrypt".into());
        return ptr::null_mut();
    }
    let input = unsafe { std::slice::from_raw_parts(data, data_len as usize) };
    match drm::aes128_decrypt_pkcs7(key, iv, input) {
        Ok(out) => {
            let len = out.len();
            let raw = Box::into_raw(out.into_boxed_slice()) as *mut u8;
            unsafe {
                *out_len = len as u64;
            }
            raw
        }
        Err(e) => {
            set_drm_error(e);
            ptr::null_mut()
        }
    }
}

/// Legacy hand-coded TS SAMPLE-AES is delegated to FFmpeg's native HLS demuxer.
#[no_mangle]
pub extern "C" fn drm_fetch_hls(
    url: *const c_char,
    output: *const c_char,
    headers_text: *const c_char,
) -> i32 {
    let (Some(url), Some(output)) = (unsafe { opt_str(url) }, unsafe { opt_str(output) }) else {
        set_drm_error("invalid arguments to drm_fetch_hls".into());
        return -1;
    };
    let headers = unsafe { opt_str(headers_text) }.unwrap_or("");
    match drm::fetch_hls_with_ffmpeg(url, output, headers) {
        Ok(()) => 0,
        Err(e) => {
            set_drm_error(e);
            -2
        }
    }
}

/// Remux a single assembled TS/fMP4 stream into MP4 (`-c copy`).
#[no_mangle]
pub extern "C" fn drm_remux_single(input: *const c_char, output: *const c_char) -> i32 {
    let (Some(input), Some(output)) = (unsafe { opt_str(input) }, unsafe { opt_str(output) }) else {
        set_drm_error("invalid arguments to drm_remux_single".into());
        return -1;
    };
    match drm::remux_single(input, output) {
        Ok(()) => 0,
        Err(e) => {
            set_drm_error(e);
            -2
        }
    }
}

/// Mux decrypted video + audio into one MP4 without re-encoding.
#[no_mangle]
pub extern "C" fn drm_mux_av(
    video: *const c_char,
    audio: *const c_char,
    output: *const c_char,
) -> i32 {
    let (Some(video), Some(audio), Some(output)) = (
        unsafe { opt_str(video) },
        unsafe { opt_str(audio) },
        unsafe { opt_str(output) },
    ) else {
        set_drm_error("invalid arguments to drm_mux_av".into());
        return -1;
    };
    match drm::mux_video_audio(video, audio, output) {
        Ok(()) => 0,
        Err(e) => {
            set_drm_error(e);
            -2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe fn take(ptr: *mut c_char) -> String {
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

    fn take_binary(e: *mut Engine) -> Vec<u8> {
        let mut len: u64 = 0;
        let ptr = engine_scene_binary(e, &mut len);
        assert!(!ptr.is_null(), "engine_scene_binary returned null");
        assert!(len > 0);
        let bytes = unsafe { std::slice::from_raw_parts(ptr, len as usize) }.to_vec();
        engine_scene_binary_free(ptr, len);
        bytes
    }

    #[test]
    fn scene_binary_ffi_roundtrip_and_metadata() {
        let e = engine_new();
        let url = CString::new("https://example.test/binary").unwrap();
        engine_set_url(e, url.as_ptr());
        engine_set_viewport(e, 390.0, 800.0);
        let html = r#"<html><head><title>Binary Scene</title></head><body>
            <h1 style="color:#ff0000">Binary title</h1>
            <p><a href="/next">Link</a></p>
            <input value="abc" placeholder="Type">
            <button>Go</button>
            <video src="v.mp4" width="320" height="180"></video>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        let bytes = take_binary(e);
        assert_eq!(&bytes[..4], b"RBSB");
        assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 1);
        let total = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
        assert_eq!(total, bytes.len());
        let title = b"Binary Scene";
        assert!(bytes.windows(title.len()).any(|w| w == title));
        let page_url = b"https://example.test/binary";
        assert!(bytes.windows(page_url.len()).any(|w| w == page_url));

        let decoded = crate::scene::Scene::from_binary(&bytes).expect("decode engine bytes");
        assert_eq!(decoded.width, 390.0);
        assert_eq!(decoded.video_src(), Some("v.mp4"));
        assert!(decoded.boxes.len() >= 5, "boxes={}", decoded.boxes.len());
        assert!(decoded.boxes.iter().any(|b| matches!(
            &b.kind,
            crate::scene::BoxKind::Text { text, .. } if text == "Binary title"
        )));
        assert!(decoded.boxes.iter().any(|b| matches!(
            &b.kind,
            crate::scene::BoxKind::Text { href: Some(h), .. } if h == "/next"
        )));

        // Deterministic while the scene is unchanged.
        assert_eq!(bytes, take_binary(e));

        // Invalid arguments are handled without crashing.
        let mut len = 7u64;
        assert!(engine_scene_binary(ptr::null_mut(), &mut len).is_null());
        assert_eq!(len, 0);
        assert!(engine_scene_binary(e, ptr::null_mut()).is_null());
        engine_scene_binary_free(ptr::null_mut(), 0);

        engine_free(e);
    }

    #[test]
    fn engine_executes_inline_and_content_scripts_and_relayouts() {
        let e = engine_new();
        let url = CString::new("https://example.test/article").unwrap();
        engine_set_url(e, url.as_ptr());
        let pat = CString::new("https://example.test/*").unwrap();
        let stage = CString::new("document_end").unwrap();
        let content = b"console.log('content-script'); var h = document.getElementById('title'); h.textContent = 'Changed by content script'; h.classList.add('ext');";
        engine_add_script(e, pat.as_ptr(), stage.as_ptr(), content.as_ptr(), content.len() as u64);
        let html = r#"<html><head><style>.ext { color: #00ff00; }</style></head><body>
            <h1 id="title" style="font-size: 28px">Original</h1>
            <script>
              console.log('inline', 6 * 7);
              document.body.appendChild(document.createElement('p')).textContent = 'Injected paragraph';
            </script>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
            let logs = take(engine_js_logs(e));
            assert!(logs.contains("content-script"), "logs={logs}");
            assert!(logs.contains("inline 42"), "logs={logs}");
        }
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("Changed by content script"), "scene={scene}");
        assert!(scene.contains("Injected paragraph"), "scene={scene}");
        // Eval mutates the same DOM and triggers a fresh layout.
        let out = eval(
            e,
            "var t = document.getElementById('title'); t.textContent = 'Eval edit'; t.className",
        );
        assert_eq!(out, "ext");
        let scene2 = unsafe { take(engine_scene_json(e)) };
        assert!(scene2.contains("Eval edit"), "scene={scene2}");
        engine_free(e);
    }

    #[test]
    fn persistent_realm_dom_events_forms_and_click_navigation() {
        let e = engine_new();
        let url = CString::new("https://example.test/search").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body>
            <form action="/results" method="get">
              <input id="q" name="q" placeholder="Search">
              <button id="go" type="submit">Go</button>
            </form>
            <div id="out">idle</div>
            <script>
              var clicks = 0;
              document.getElementById("go").addEventListener("click", function() {
                clicks++;
                document.getElementById("out").textContent = "clicked " + clicks;
              });
              document.getElementById("q").addEventListener("input", function(ev) {
                console.log("input", this.value);
              });
            </script>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
        }
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("\"kind\":\"input\""), "scene={scene}");
        assert!(scene.contains("\"kind\":\"button\""), "scene={scene}");
        let (q_id, go_id) = unsafe {
            let engine = &*e;
            let doc = engine.doc.borrow();
            (
                doc.query_selector(doc.root, "#q").expect("q input"),
                doc.query_selector(doc.root, "#go").expect("go button"),
            )
        };
        // Page globals and listeners survive across evals and dispatches.
        assert_eq!(eval(e, "clicks"), "0");
        assert_eq!(eval(e, "window.__probe = 7; __probe + 1"), "8");
        assert_eq!(eval(e, "__probe"), "7");
        let val = CString::new("rust browser").unwrap();
        engine_js_set_value(e, q_id as u32, val.as_ptr());
        assert_eq!(eval(e, "document.getElementById('q').value"), "rust browser");
        engine_js_click(e, go_id as u32);
        assert_eq!(eval(e, "clicks"), "1");
        let scene2 = unsafe { take(engine_scene_json(e)) };
        assert!(scene2.contains("clicked 1"), "scene={scene2}");
        let logs = unsafe { take(engine_js_logs(e)) };
        assert!(logs.contains("input rust browser"), "logs={logs}");
        // Default form submission queues a GET navigation with the field.
        let navs = unsafe { take(engine_js_drain_navigations(e)) };
        assert!(navs.contains("/results?q=rust+browser"), "navs={navs}");
        // Loading a new document resets the realm but keeps storage.
        let html2 = r#"<html><body><script>console.log(typeof __probe, typeof clicks);</script></body></html>"#;
        assert_eq!(load(e, html2), 0);
        unsafe {
            let logs2 = take(engine_js_logs(e));
            assert!(logs2.contains("undefined undefined"), "logs2={logs2}");
        }
        engine_free(e);
    }

    #[test]
    fn post_forms_submit_event_cookies_and_cookie_jar() {
        let e = engine_new();
        let url = CString::new("https://example.test/login").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body>
            <form action="/login" method="post" id="f">
              <input id="u" name="user" value="rahim">
              <input name="pass" type="password" value="s3cret">
              <button id="go" name="btn" value="signin">Sign in</button>
            </form>
            <form action="/blocked" method="post" id="blocked">
              <input id="a" name="a" value="1"><button id="no">No</button>
            </form>
            <script>
              document.cookie = "sid=abc123; path=/";
              document.cookie = "theme=dark; path=/";
              console.log("cookies", document.cookie);
              document.getElementById("blocked").addEventListener("submit", function(ev) {
                ev.preventDefault();
              });
            </script>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
            let logs = take(engine_js_logs(e));
            assert!(logs.contains("cookies sid=abc123; theme=dark"), "logs={logs}");
        }
        let (go_id, no_id, a_id) = unsafe {
            let doc = (&*e).doc.borrow();
            (
                doc.query_selector(doc.root, "#go").unwrap(),
                doc.query_selector(doc.root, "#no").unwrap(),
                doc.query_selector(doc.root, "#a").unwrap(),
            )
        };
        engine_js_click(e, go_id as u32);
        unsafe {
            let subs = take(engine_js_drain_submissions(e));
            assert!(subs.contains("\"url\":\"/login\""), "subs={subs}");
            assert!(subs.contains("\"method\":\"POST\""), "subs={subs}");
            assert!(
                subs.contains("\"body\":\"user=rahim&pass=s3cret&btn=signin\""),
                "subs={subs}"
            );
            let navs = take(engine_js_drain_navigations(e));
            assert_eq!(navs, "[]");
        }
        // Cancelled submit event blocks both click and programmatic submits.
        engine_js_click(e, no_id as u32);
        engine_js_submit_form(e, a_id as u32);
        // Programmatic submit on the non-cancelled form still queues a POST.
        engine_js_submit_form(e, go_id as u32);
        unsafe {
            let subs = take(engine_js_drain_submissions(e));
            assert!(subs.contains("\"url\":\"/login\""), "subs={subs}");
            assert!(!subs.contains("/blocked"), "subs={subs}");
        }
        unsafe {
            assert_eq!(take(engine_js_drain_submissions(e)), "[]");
            assert_eq!(take(engine_js_drain_navigations(e)), "[]");
        }
        // Cookies survive a document load and are scoped by host/path.
        let html2 = r#"<html><body><script>console.log("again", document.cookie);</script></body></html>"#;
        assert_eq!(load(e, html2), 0);
        unsafe {
            let logs = take(engine_js_logs(e));
            assert!(logs.contains("again sid=abc123; theme=dark"), "logs={logs}");
            let host = CString::new("https://example.test/other").unwrap();
            let hdr = take(engine_cookie_header(e, host.as_ptr()));
            assert!(hdr.contains("sid=abc123"), "hdr={hdr}");
            let other = CString::new("https://other.test/").unwrap();
            assert_eq!(take(engine_cookie_header(e, other.as_ptr())), "");
            let url = CString::new("https://example.test/").unwrap();
            let set = CString::new("token=xyz; Path=/; Max-Age=3600; HttpOnly").unwrap();
            engine_add_cookie(e, url.as_ptr(), set.as_ptr());
            let gone = CString::new("sid=; Path=/; Max-Age=0").unwrap();
            engine_add_cookie(e, url.as_ptr(), gone.as_ptr());
            let hdr = take(engine_cookie_header(e, host.as_ptr()));
            assert!(hdr.contains("token=xyz"), "hdr={hdr}");
            assert!(!hdr.contains("sid="), "hdr={hdr}");
            let lines = take(engine_cookie_lines(e));
            assert!(lines.contains("token\txyz\texample.test\t/\t0\t"), "lines={lines}");
            engine_free(e);
            let e2 = engine_new();
            for line in lines.lines() {
                let line_c = CString::new(line).unwrap();
                engine_load_cookie_line(e2, line_c.as_ptr());
            }
            let url2 = CString::new("https://example.test/").unwrap();
            let hdr2 = take(engine_cookie_header(e2, url2.as_ptr()));
            assert!(hdr2.contains("token=xyz"), "hdr2={hdr2}");
            engine_free(e2);
        }
    }

    #[test]
    fn fetch_promise_xhr_and_pending_request_resolution() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body>
            <div id="out">idle</div>
            <script>
              var out = document.getElementById("out");
              fetch("/api/data").then(function(r) { return r.json(); }).then(function(d) {
                out.textContent = "fetch:" + d.name;
              });
              var xhr = new XMLHttpRequest();
              xhr.open("POST", "/submit");
              xhr.setRequestHeader("X-Test", "1");
              xhr.onload = function() {
                var p = document.createElement("p");
                p.id = "xhr";
                p.textContent = "xhr:" + xhr.status + ":" + xhr.responseText;
                document.body.appendChild(p);
              };
              xhr.send("a=1");
              fetch("/missing").then(function(r) {
                if (!r.ok) throw new Error("bad " + r.status);
              }).catch(function(err) { console.log("caught", err.message); });
              fetch("/netfail").catch(function(err) { console.log("neterr", err); });
            </script>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
            let reqs = take(engine_js_drain_requests(e));
            assert!(reqs.contains("\"url\":\"https://example.test/api/data\""), "reqs={reqs}");
            assert!(reqs.contains("\"url\":\"https://example.test/submit\""), "reqs={reqs}");
            assert!(reqs.contains("\"method\":\"POST\""), "reqs={reqs}");
            assert!(reqs.contains("\"X-Test\":\"1\""), "reqs={reqs}");
            let ids: Vec<u32> = reqs
                .split("\"id\":")
                .skip(1)
                .filter_map(|s| s.split(',').next().and_then(|n| n.parse().ok()))
                .collect();
            assert_eq!(ids.len(), 4, "reqs={reqs}");
            let body = b"{\"name\":\"Rahim\"}";
            assert_eq!(engine_js_resolve_request(e, ids[0], 200, body.as_ptr(), body.len() as u64, ptr::null()), 0);
            let body2 = b"saved";
            assert_eq!(engine_js_resolve_request(e, ids[1], 200, body2.as_ptr(), body2.len() as u64, ptr::null()), 0);
            let body3 = b"nope";
            assert_eq!(engine_js_resolve_request(e, ids[2], 404, body3.as_ptr(), body3.len() as u64, ptr::null()), 0);
            let err = CString::new("offline").unwrap();
            assert_eq!(engine_js_resolve_request(e, ids[3], 0, body3.as_ptr(), 0, err.as_ptr()), 0);
            assert_eq!(take(engine_js_last_error(e)), "");
            let scene = take(engine_scene_json(e));
            assert!(scene.contains("\"text\":\"fetch:Rahim\""), "scene={scene}");
            assert!(scene.contains("\"text\":\"xhr:200:saved\""), "scene={scene}");
            let logs = take(engine_js_logs(e));
            assert!(logs.contains("caught"), "logs={logs}");
            assert!(logs.contains("404"), "logs={logs}");
            assert!(logs.contains("neterr") && logs.contains("offline"), "logs={logs}");
        }
        engine_free(e);
    }

    #[test]
    fn async_timers_deferred_run_due_intervals_and_clear() {
        let e = engine_new();
        let url = CString::new("https://example.test/timers").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body>
            <div id="out">now</div>
            <script>
              var out = document.getElementById("out");
              setTimeout(function() { out.textContent = "later"; }, 500);
              window.ticks = 0;
              var iv = setInterval(function() {
                window.ticks++;
                if (window.ticks >= 2) clearInterval(iv);
              }, 500);
              var cancelled = setTimeout(function() { console.log("nope"); }, 200);
              clearTimeout(cancelled);
              setTimeout(function(msg) { console.log("arg", msg); }, 450, "ok");
            </script>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        assert_eq!(eval(e, "out.textContent"), "now");
        let wait = engine_js_next_timer_ms(e);
        assert!(wait >= 0.0 && wait < 1000.0, "wait={wait}");
        // Use long enough timer deadlines that parallel test load cannot make
        // the first interval fire multiple times during a single poll.
        std::thread::sleep(std::time::Duration::from_millis(650));
        let ran = engine_js_run_timers(e);
        assert!(ran >= 2, "ran={ran}");
        assert_eq!(eval(e, "ticks"), "1");
        // The interval is rescheduled; the next shell poll fires it again and
        // the callback clears it.
        std::thread::sleep(std::time::Duration::from_millis(600));
        let ran2 = engine_js_run_timers(e);
        assert!(ran2 >= 1, "ran2={ran2}");
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("\"text\":\"later\""), "scene={scene}");
        assert_eq!(eval(e, "ticks"), "2");
        let logs = unsafe { take(engine_js_logs(e)) };
        assert!(logs.contains("arg ok"), "logs={logs}");
        assert!(!logs.contains("nope"), "logs={logs}");
        // Cleared interval leaves no pending timers.
        assert!(engine_js_next_timer_ms(e) < 0.0);
        engine_free(e);
    }

    #[test]
    fn chrome_runtime_background_message_bus_ffi() {
        let e = engine_new();
        let url = CString::new("https://example.test/").unwrap();
        engine_set_url(e, url.as_ptr());
        let id = CString::new("bg").unwrap();
        let bg = br#"
            chrome.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
                sendResponse({ ok: msg.n + 1 });
            });
        "#;
        engine_add_background_script(e, id.as_ptr(), bg.as_ptr(), bg.len() as u64);
        let html = r#"<html><body><div id="out">0</div><script>
            chrome.runtime.sendMessage({ n: 41 }, function (res) {
                document.getElementById('out').textContent = String(res && res.ok);
                console.log('reply', res && res.ok);
            });
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            let err = take(engine_js_last_error(e));
            assert_eq!(err, "", "err={err}");
        }
        let out = eval(e, "document.getElementById('out').textContent");
        assert_eq!(out, "42");
        let logs = unsafe { take(engine_js_logs(e)) };
        assert!(logs.contains("reply 42"), "logs={logs}");
        // Eval in the same persistent Boa realm still sees chrome APIs.
        let eval_reply = eval(
            e,
            "window.__late = null; chrome.runtime.sendMessage({ n: 9 }, function (r) { window.__late = r.ok; }); window.__late",
        );
        assert_eq!(eval_reply, "10");
        // Clearing background scripts is reset-safe for the next load.
        engine_clear_background_scripts(e);
        let html2 = r#"<html><body><div id="out">fresh</div></body></html>"#;
        assert_eq!(load(e, html2), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
        }
        engine_free(e);
    }

    #[test]
    fn chrome_storage_local_and_tabs_create_ffi() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><div id="out">0</div><script>
            chrome.storage.local.set({ theme: 'dark', count: 3 });
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
        }
        let stored = unsafe { take(engine_storage_json(e)) };
        assert!(stored.contains("ext:rustbrowser-extension:local:theme"), "stored={stored}");
        assert!(stored.contains("dark"), "stored={stored}");
        let out = eval(
            e,
            "window.__got = 'pending'; chrome.storage.local.get(['theme', 'count']).then(function (r) { window.__got = r.theme + ':' + r.count; }); document.getElementById('out').textContent",
        );
        assert_eq!(out, "0");
        assert_eq!(
            eval(
                e,
                "window.__got"
            ),
            "dark:3"
        );
        let html2 = r#"<html><body><div id="out">0</div><script>
            chrome.tabs.create({ url: 'https://example.test/next' });
            chrome.storage.local.get('theme').then(function (r) {
                document.getElementById('out').textContent = r.theme;
            });
        </script></body></html>"#;
        assert_eq!(load(e, html2), 0);
        let navs = unsafe { take(engine_js_drain_navigations(e)) };
        assert!(navs.contains("https://example.test/next"), "navs={navs}");
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "dark");
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
        }
        engine_free(e);
    }

    #[test]
    fn engine_reports_script_errors_and_navigation_requests() {
        let e = engine_new();
        let url = CString::new("https://example.test/").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><script>location.href = "https://example.test/next"; throw new Error("boom");</script></body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            let err = take(engine_js_last_error(e));
            assert!(err.contains("Error: boom"), "err={err}");
            let navs = take(engine_js_drain_navigations(e));
            assert!(navs.contains("https://example.test/next"), "navs={navs}");
            let navs2 = take(engine_js_drain_navigations(e));
            assert_eq!(navs2, "[]");
        }
        engine_free(e);
    }

    #[test]
    fn cookie_ctx_ffi_enforces_samesite_partitioning_and_details() {
        let e = engine_new();
        let url = CString::new("https://example.test/").unwrap();
        let strict = CString::new("strict=1; Path=/; SameSite=Strict; HttpOnly").unwrap();
        let lax = CString::new("lax=1; Path=/; SameSite=Lax").unwrap();
        let none = CString::new("none=1; Path=/; SameSite=None; Secure").unwrap();
        let part = CString::new("part=1; Path=/; Secure; Partitioned").unwrap();
        engine_add_cookie(e, url.as_ptr(), strict.as_ptr());
        engine_add_cookie(e, url.as_ptr(), lax.as_ptr());
        engine_add_cookie(e, url.as_ptr(), none.as_ptr());
        engine_add_cookie(e, url.as_ptr(), part.as_ptr());
        let cross = CString::new("cross-site").unwrap();
        let same = CString::new("same-site").unwrap();
        let normal_key = CString::new("https://top.test").unwrap();
        unsafe {
            let cross_sub = take(engine_cookie_header_ctx(e, url.as_ptr(), cross.as_ptr(), 0));
            assert!(!cross_sub.contains("strict=1"), "cross_sub={cross_sub}");
            assert!(!cross_sub.contains("lax=1"), "cross_sub={cross_sub}");
            assert!(cross_sub.contains("none=1"), "cross_sub={cross_sub}");
            assert!(!cross_sub.contains("part=1"), "cross_sub={cross_sub}");
            let cross_top = take(engine_cookie_header_ctx(e, url.as_ptr(), cross.as_ptr(), 1));
            assert!(!cross_top.contains("strict=1"), "cross_top={cross_top}");
            assert!(cross_top.contains("lax=1"), "cross_top={cross_top}");
            let same_hdr = take(engine_cookie_header_ctx(e, url.as_ptr(), same.as_ptr(), 1));
            assert!(same_hdr.contains("strict=1"), "same_hdr={same_hdr}");
            assert!(!same_hdr.contains("part=1"), "same_hdr={same_hdr}");
            let part_hdr = take(engine_cookie_header_partitioned(
                e,
                url.as_ptr(),
                same.as_ptr(),
                1,
                normal_key.as_ptr(),
            ));
            assert!(part_hdr.contains("part=1"), "part_hdr={part_hdr}");
            let details = take(engine_cookie_details_json(e));
            assert!(details.contains("\"httpOnly\":true"), "details={details}");
            assert!(details.contains("\"sameSite\":\"Strict\""), "details={details}");
            assert!(details.contains("\"partitioned\":true"), "details={details}");
        }
        engine_free(e);
    }

    #[test]
    fn engine_js_current_url_tracks_history_pushstate_without_navigation() {
        let e = engine_new();
        let url = CString::new("https://example.test/start").unwrap();
        engine_set_url(e, url.as_ptr());
        assert_eq!(load(e, "<html><body><div id=\"app\">start</div></body></html>"), 0);
        let out = eval(
            e,
            "history.pushState({ page: 'two' }, '', '/two'); history.state.page + '|' + location.href + '|' + history.length",
        );
        assert_eq!(out, "two|https://example.test/two|2");
        unsafe {
            assert_eq!(take(engine_js_current_url(e)), "https://example.test/two");
            assert_eq!(take(engine_js_drain_navigations(e)), "[]");
        }
        let back = eval(
            e,
            "let log = []; window.addEventListener('popstate', ev => log.push(ev.state ? ev.state.page : 'null')); history.back(); log.join(',') + '|' + location.href + '|' + JSON.stringify(history.state)",
        );
        assert_eq!(back, "null|https://example.test/start|null");
        unsafe {
            assert_eq!(take(engine_js_current_url(e)), "https://example.test/start");
        }
        // DOM/style mutations performed in the Boa realm still reflow into the scene.
        let styled = eval(
            e,
            "const app = document.getElementById('app'); app.style.color = 'rgb(255, 0, 0)'; app.textContent = `classic ${1 + 1}`; getComputedStyle(app).color + '|' + app.textContent",
        );
        assert_eq!(styled, "rgb(255, 0, 0)|classic 2");
        unsafe {
            let scene = take(engine_scene_json(e));
            assert!(scene.contains("classic 2"), "scene={scene}");
            assert_eq!(take(engine_js_last_error(e)), "");
        }
        engine_free(e);
    }

    #[test]
    fn multipart_form_submissions_emit_fields_and_files_metadata() {
        let e = engine_new();
        let url = CString::new("https://example.test/upload").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body>
            <form action="/upload" method="post" enctype="multipart/form-data" id="f">
              <input name="title" value="Hello &quot;world&quot;">
              <input name="disabled_field" value="no" disabled>
              <input type="checkbox" name="agree" value="yes" checked>
              <textarea name="notes">line one
line two</textarea>
              <select name="kind">
                <option value="a">A</option>
                <option value="b" selected>B</option>
              </select>
              <input type="file" name="upload" value="/tmp/photo one.png">
              <input type="file" name="empty" value="">
              <input type="file" name="blocked" value="/tmp/secret.bin" disabled>
              <button id="go" name="action" value="send">Upload</button>
            </form>
            <form action="/auto" method="post" id="f2">
              <input name="caption" value="auto multipart">
              <input type="file" name="doc" value="/home/user/report.pdf">
              <button id="go2">Send</button>
            </form>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        let (go, go2) = unsafe {
            let doc = (&*e).doc.borrow();
            (
                doc.query_selector(doc.root, "#go").unwrap(),
                doc.query_selector(doc.root, "#go2").unwrap(),
            )
        };
        engine_js_click(e, go as u32);
        unsafe {
            let subs = take(engine_js_drain_submissions(e));
            assert!(subs.contains("\"url\":\"/upload\""), "subs={subs}");
            assert!(subs.contains("\"method\":\"POST\""), "subs={subs}");
            assert!(subs.contains("\"body\":\"\""), "subs={subs}");
            assert!(
                subs.contains("\"enctype\":\"multipart/form-data\""),
                "subs={subs}"
            );
            assert!(
                subs.contains("\"fields\":[{\"name\":\"title\",\"value\":\"Hello \\\"world\\\"\"}"),
                "subs={subs}"
            );
            assert!(
                subs.contains("{\"name\":\"agree\",\"value\":\"yes\"}"),
                "subs={subs}"
            );
            assert!(
                subs.contains("{\"name\":\"notes\",\"value\":\"line one\\nline two\"}"),
                "subs={subs}"
            );
            assert!(
                subs.contains("{\"name\":\"kind\",\"value\":\"b\"}"),
                "subs={subs}"
            );
            assert!(
                subs.contains(
                    "{\"name\":\"upload\",\"path\":\"/tmp/photo one.png\",\"filename\":\"photo one.png\"}"
                ),
                "subs={subs}"
            );
            assert!(
                subs.contains("{\"name\":\"action\",\"value\":\"send\"}"),
                "subs={subs}"
            );
            assert!(!subs.contains("disabled_field"), "subs={subs}");
            assert!(!subs.contains("secret.bin"), "subs={subs}");
            assert!(!subs.contains("\"name\":\"empty\""), "subs={subs}");
        }
        // A file input forces multipart encoding even without an enctype attr.
        engine_js_click(e, go2 as u32);
        unsafe {
            let subs = take(engine_js_drain_submissions(e));
            assert!(subs.contains("\"url\":\"/auto\""), "subs={subs}");
            assert!(
                subs.contains("\"enctype\":\"multipart/form-data\""),
                "subs={subs}"
            );
            assert!(
                subs.contains("{\"name\":\"caption\",\"value\":\"auto multipart\"}"),
                "subs={subs}"
            );
            assert!(
                subs.contains(
                    "{\"name\":\"doc\",\"path\":\"/home/user/report.pdf\",\"filename\":\"report.pdf\"}"
                ),
                "subs={subs}"
            );
        }
        engine_free(e);
    }

    fn first_id(json: &str) -> u32 {
        let rest = json
            .split("\"id\":")
            .nth(1)
            .or_else(|| json.split("\"workerId\":").nth(1))
            .unwrap_or_else(|| panic!("no id in {json}"));
        rest.chars()
            .take_while(|c| c.is_ascii_digit())
            .collect::<String>()
            .parse()
            .unwrap_or_else(|_| panic!("bad id in {json}"))
    }

    #[test]
    fn engine_js_websocket_ffi_queue_events_sends_and_close() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        let out = eval(
            e,
            "window.__log=[]; window.__ws=new WebSocket('/ws', ['p1']); \
             window.__ws.onopen=()=>__log.push('open:'+window.__ws.readyState); \
             window.__ws.onmessage=ev=>__log.push('msg:'+ev.data); \
             window.__ws.onclose=ev=>__log.push('close:'+ev.code+':'+ev.reason); 'ok'",
        );
        assert_eq!(out, "ok");
        let reqs = unsafe { take(engine_js_drain_ws_requests(e)) };
        assert!(reqs.contains("\"url\":\"wss://example.test/ws\""), "reqs={reqs}");
        assert!(reqs.contains("\"protocols\":\"p1\""), "reqs={reqs}");
        let id = first_id(&reqs);
        assert_eq!(unsafe { engine_js_ws_state(e, id) }, 0);
        let kind_open = CString::new("open").unwrap();
        let data_open = b"p1";
        assert_eq!(
            unsafe {
                engine_js_ws_event(e, id, kind_open.as_ptr(), data_open.as_ptr(), data_open.len() as u64)
            },
            0
        );
        let kind_msg = CString::new("message").unwrap();
        let data_msg = b"hello from host";
        assert_eq!(
            unsafe {
                engine_js_ws_event(e, id, kind_msg.as_ptr(), data_msg.as_ptr(), data_msg.len() as u64)
            },
            0
        );
        assert_eq!(unsafe { engine_js_ws_state(e, id) }, 1);
        assert_eq!(eval(e, "window.__ws.send('reply'); String(window.__ws.readyState)"), "1");
        let sends = unsafe { take(engine_js_take_ws_sends(e)) };
        assert!(sends.contains(&format!("\"id\":{id}")), "sends={sends}");
        assert!(sends.contains("\"data\":\"reply\""), "sends={sends}");
        // Host-side send FFI queues an outgoing frame too.
        let host_data = b"from-shell";
        assert_eq!(unsafe { engine_js_ws_send(e, id, host_data.as_ptr(), host_data.len() as u64) }, 0);
        let sends2 = unsafe { take(engine_js_take_ws_sends(e)) };
        assert!(sends2.contains("\"data\":\"from-shell\""), "sends2={sends2}");
        assert_eq!(eval(e, "window.__ws.close(4001, 'bye'); String(window.__ws.readyState)"), "2");
        let outgoing = unsafe { take(engine_js_drain_ws_outgoing(e)) };
        assert!(outgoing.contains("\"kind\":\"close\""), "outgoing={outgoing}");
        assert!(outgoing.contains("\"code\":4001"), "outgoing={outgoing}");
        assert!(outgoing.contains("\"data\":\"bye\""), "outgoing={outgoing}");
        let kind_close = CString::new("close").unwrap();
        let data_close = b"4001|bye";
        assert_eq!(
            unsafe {
                engine_js_ws_event(e, id, kind_close.as_ptr(), data_close.as_ptr(), data_close.len() as u64)
            },
            0
        );
        assert_eq!(unsafe { engine_js_ws_state(e, id) }, -1);
        let log = eval(e, "window.__log.join(';')");
        assert!(log.contains("open:1"), "log={log}");
        assert!(log.contains("msg:hello from host"), "log={log}");
        assert!(log.contains("close:4001:bye"), "log={log}");
        // Backwards-compatible helpers still drain/queue.
        let id2 = unsafe { engine_js_ws_connect(e, CString::new("wss://example.test/old").unwrap().as_ptr()) };
        assert!(id2 > 0);
        assert!(unsafe { take(engine_js_drain_ws_connect(e)) }.contains("wss://example.test/old"));
        engine_free(e);
    }

    #[test]
    fn engine_js_sse_ffi_requests_events_state_and_close() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        eval(
            e,
            "window.__sse=[]; window.__es = new EventSource('/stream', {withCredentials:true}); \
             window.__es.onopen=()=>__sse.push('open'); \
             window.__es.onmessage=ev=>__sse.push('msg:'+ev.data+':'+ev.lastEventId); \
             window.__es.addEventListener('tick', ev=>__sse.push('tick:'+ev.data)); \
             window.__es.onerror=()=>__sse.push('error');",
        );
        let reqs = unsafe { take(engine_js_drain_sse_requests(e)) };
        assert!(reqs.contains("\"url\":\"https://example.test/stream\""), "reqs={reqs}");
        assert!(reqs.contains("\"withCredentials\":true"), "reqs={reqs}");
        let id = first_id(&reqs);
        let ev_open = CString::new("open").unwrap();
        let empty = CString::new("").unwrap();
        assert_eq!(unsafe { engine_js_sse_event(e, id, ev_open.as_ptr(), empty.as_ptr(), empty.as_ptr()) }, 0);
        assert_eq!(unsafe { engine_js_sse_state(e, id) }, 1);
        let ev_msg = CString::new("message").unwrap();
        let data = CString::new("hello").unwrap();
        let last = CString::new("42").unwrap();
        assert_eq!(unsafe { engine_js_sse_event(e, id, ev_msg.as_ptr(), data.as_ptr(), last.as_ptr()) }, 0);
        let ev_custom = CString::new("tick").unwrap();
        let data2 = CString::new("1").unwrap();
        assert_eq!(unsafe { engine_js_sse_event(e, id, ev_custom.as_ptr(), data2.as_ptr(), last.as_ptr()) }, 0);
        let ev_err = CString::new("error").unwrap();
        assert_eq!(unsafe { engine_js_sse_event(e, id, ev_err.as_ptr(), empty.as_ptr(), empty.as_ptr()) }, 0);
        let log = eval(e, "window.__sse.join(';') + '|' + window.__es.lastEventId");
        for expected in ["open", "msg:hello:42", "tick:1", "error", "|42"] {
            assert!(log.contains(expected), "missing {expected} in {log}");
        }
        assert_eq!(eval(e, "window.__es.close(); String(window.__es.readyState)"), "2");
        let closes = unsafe { take(engine_js_take_sse_closes(e)) };
        assert!(closes.contains(&format!("\"id\":{id}")), "closes={closes}");
        assert_eq!(unsafe { engine_js_sse_state(e, id) }, -1);
        engine_free(e);
    }

    #[test]
    fn engine_js_worker_ffi_requests_posts_messages_and_scripts() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        eval(
            e,
            "window.__wlog=[]; window.__w = new Worker('/worker.js', {type:'module'}); \
             window.__w.onmessage = ev => __wlog.push('m:'+ev.data); \
             window.__w.postMessage('ping');",
        );
        let reqs = unsafe { take(engine_js_drain_worker_requests(e)) };
        assert!(reqs.contains("\"url\":\"https://example.test/worker.js\""), "reqs={reqs}");
        assert!(reqs.contains("\"type\":\"module\""), "reqs={reqs}");
        let wid = first_id(&reqs);
        let posts = unsafe { take(engine_js_take_worker_posts(e)) };
        assert!(posts.contains(&format!("\"workerId\":{wid}")), "posts={posts}");
        assert!(posts.contains("\"data\":\"ping\""), "posts={posts}");
        let msg = CString::new("pong").unwrap();
        assert_eq!(unsafe { engine_js_worker_message(e, wid, msg.as_ptr()) }, 0);
        assert_eq!(eval(e, "window.__wlog.join(';')"), "m:pong");
        eval(e, "window.__w.terminate()");
        let closes = unsafe { take(engine_js_take_worker_closes(e)) };
        assert!(closes.contains(&format!("\"id\":{wid}")), "closes={closes}");
        // Register a worker script after the realm exists; the next eval syncs
        // the module map and the in-realm worker can execute it locally.
        let wurl = CString::new("https://example.test/local.js").unwrap();
        let src = b"self.onmessage = e => self.postMessage('local:' + e.data);";
        assert_eq!(unsafe { engine_js_worker_script(e, wurl.as_ptr(), src.as_ptr(), src.len() as u64) }, 0);
        eval(
            e,
            "window.__llog=[]; window.__lw = new Worker('/local.js'); \
             window.__lw.onmessage = ev => __llog.push(ev.data); window.__lw.postMessage('go');",
        );
        assert_eq!(eval(e, "window.__llog.join(',')"), "local:go");
        engine_free(e);
    }

    #[test]
    fn engine_js_service_worker_and_caches_ffi() {
        let e = engine_new();
        let url = CString::new("https://example.test/app/page").unwrap();
        engine_set_url(e, url.as_ptr());
        eval(
            e,
            "window.__sw = []; navigator.serviceWorker.register('/sw.js', {scope:'/app/'}).then(r => __sw.push(r.scriptURL + '|' + r.scope)); \
             navigator.serviceWorker.ready.then(r => __sw.push('ready:' + r.scope));",
        );
        let regs = unsafe { take(engine_js_drain_sw_registrations(e)) };
        assert!(regs.contains("\"url\":\"https://example.test/sw.js\""), "regs={regs}");
        assert!(regs.contains("\"scope\":\"https://example.test/app/\""), "regs={regs}");
        let sw = eval(e, "window.__sw.join(';')");
        assert!(sw.contains("https://example.test/sw.js|https://example.test/app/"), "sw={sw}");
        assert!(sw.contains("ready:https://example.test/app/"), "sw={sw}");
        eval(
            e,
            "caches.open('v2').then(c => c.put('/data', new Response('cached body', {status:200})) \
               .then(() => c.match('/data')).then(r => { window.__cacheBody = r.status + ':' + r._body; }));",
        );
        assert_eq!(eval(e, "window.__cacheBody"), "200:cached body");
        engine_free(e);
    }

    #[test]
    fn storage_quota_usage_evict_and_protect_ffi() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        eval(
            e,
            "localStorage.setItem('a', '1'); localStorage.setItem('b', '22'); localStorage.setItem('c', '333');",
        );
        let usage = unsafe { take(engine_storage_usage_json(e)) };
        assert!(usage.contains("\"entries\":3"), "usage={usage}");
        assert!(usage.contains("\"bytes\":9"), "usage={usage}");
        assert!(usage.contains("\"quotaBytes\":5242880"), "usage={usage}");
        // Protect "a" after making it oldest, then lower quota: "b" is evicted.
        let key_a = CString::new("a").unwrap();
        let key_b = CString::new("b").unwrap();
        assert_eq!(engine_storage_protect(e, key_a.as_ptr(), 1), 0);
        assert_eq!(engine_set_storage_quota(e, 7), 0);
        let after = unsafe { take(engine_storage_usage_json(e)) };
        assert!(after.contains("\"entries\":2"), "after={after}");
        assert!(after.contains("\"quotaBytes\":7"), "after={after}");
        assert!(after.contains("\"key\":\"a\""), "after={after}");
        assert!(!after.contains("\"key\":\"b\""), "after={after}");
        assert_eq!(engine_set_storage_quota(e, -1), -2);
        // Protected "a" survives until unprotected; then explicit eviction to
        // zero removes every remaining localStorage entry.
        let removed_protected = engine_storage_evict(e, 0);
        assert_eq!(removed_protected, 1, "only c is evictable"); // c is evicted
        assert_eq!(engine_storage_protect(e, key_a.as_ptr(), 0), 0);
        let removed = engine_storage_evict(e, 0);
        assert!(removed >= 1, "removed={removed}");
        let empty = unsafe { take(engine_storage_usage_json(e)) };
        assert!(empty.contains("\"entries\":0"), "empty={empty}");
        assert!(empty.contains("\"oldestKey\":null"), "empty={empty}");
        // Clear resets metadata and usage.
        eval(e, "localStorage.setItem('z', '9');");
        engine_storage_clear(e);
        let cleared = unsafe { take(engine_storage_usage_json(e)) };
        assert!(cleared.contains("\"entries\":0"), "cleared={cleared}");
        assert!(cleared.contains("\"bytes\":0"), "cleared={cleared}");
        assert_eq!(engine_storage_remove(e, key_b.as_ptr()), 0);
        engine_free(e);
    }

    #[test]
    fn incognito_isolation_and_reset_ffi() {
        let e = engine_new();
        let url = CString::new("https://example.test/").unwrap();
        engine_set_url(e, url.as_ptr());
        let normal_cookie = CString::new("sid=normal; Path=/").unwrap();
        engine_add_cookie(e, url.as_ptr(), normal_cookie.as_ptr());
        eval(e, "localStorage.setItem('normal', 'kept');");
        assert!(unsafe { take(engine_cookie_lines(e)) }.contains("sid\tnormal"));

        assert_eq!(engine_set_incognito(e, 1), 0);
        assert_eq!(engine_is_incognito(e), 1);
        unsafe {
            assert_eq!(take(engine_cookie_header(e, url.as_ptr())), "");
            assert_eq!(take(engine_cookie_lines(e)), "");
            assert!(take(engine_storage_json(e)).contains("\"key\"") == false);
        }
        let incognito_cookie = CString::new("sid=incognito; Path=/").unwrap();
        engine_add_cookie(e, url.as_ptr(), incognito_cookie.as_ptr());
        eval(e, "localStorage.setItem('temp', 'secret');");
        unsafe {
            let hdr = take(engine_cookie_header(e, url.as_ptr()));
            assert!(hdr.contains("sid=incognito"), "hdr={hdr}");
            assert!(!hdr.contains("sid=normal"), "hdr={hdr}");
            assert_eq!(take(engine_cookie_lines(e)), "");
            let stored = take(engine_storage_json(e));
            assert!(stored.contains("temp") && stored.contains("secret"), "stored={stored}");
            assert!(!stored.contains("normal"), "stored={stored}");
        }
        engine_reset_incognito(e);
        unsafe {
            assert_eq!(take(engine_cookie_header(e, url.as_ptr())), "");
            assert_eq!(take(engine_cookie_lines(e)), "");
            assert!(!take(engine_storage_json(e)).contains("temp"));
        }
        // Re-populate incognito, then leave: normal state is untouched.
        engine_add_cookie(e, url.as_ptr(), incognito_cookie.as_ptr());
        eval(e, "localStorage.setItem('temp', 'again');");
        assert_eq!(engine_set_incognito(e, 0), 0);
        assert_eq!(engine_is_incognito(e), 0);
        unsafe {
            let hdr = take(engine_cookie_header(e, url.as_ptr()));
            assert!(hdr.contains("sid=normal"), "hdr={hdr}");
            assert!(!hdr.contains("sid=incognito"), "hdr={hdr}");
            assert!(take(engine_cookie_lines(e)).contains("sid\tnormal"));
            let stored = take(engine_storage_json(e));
            assert!(stored.contains("normal") && stored.contains("kept"), "stored={stored}");
            assert!(!stored.contains("temp"), "stored={stored}");
        }
        engine_free(e);
    }
    #[test]
    fn engine_js_mse_ffi_requests_chunks_events_and_state() {
        let e = engine_new();
        let url = CString::new("https://example.test/mse").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><video id="v"></video></body></html>"#;
        assert_eq!(load(e, html), 0);
        let src = r#"
          window.__ffiMse = { events: [] };
          const log = window.__ffiMse.events;
          const ms = new MediaSource();
          window.__ms = ms;
          const v = document.getElementById('v');
          window.__v = v;
          ms.addEventListener('sourceopen', () => log.push('sourceopen:' + ms.readyState));
          ms.addEventListener('sourceended', () => log.push('sourceended:' + ms.readyState));
          const url = URL.createObjectURL(ms);
          window.__mseUrl = url;
          v.addEventListener('loadedmetadata', () => log.push('loadedmetadata'));
          v.addEventListener('durationchange', () => log.push('durationchange:' + v.duration));
          v.addEventListener('canplay', () => log.push('canplay:' + v.readyState));
          v.src = url;
          const sb = ms.addSourceBuffer('video/mp4; codecs="avc1.42E01E, mp4a.40.2"');
          window.__sb = sb;
          sb.onupdateend = () => log.push('updateend:' + sb.updating + ':' + sb.buffered.length);
          sb.onerror = ev => log.push('error:' + ev.message);
          sb.appendBuffer(new Uint8Array([0x00, 0x11, 0x22, 0xff]));
          window.__updatingAfter = sb.updating;
          ms.duration = 4;
          JSON.stringify({url: window.__mseUrl, ready: ms.readyState, updating: sb.updating});
        "#;
        let out = eval(e, src);
        assert!(out.contains("blob:rb-media-source/1"), "out={out}");
        assert!(out.contains("\"ready\":\"open\""), "out={out}");
        // Metadata/loadstart jobs run before eval returns.
        unsafe {
            let reqs = take(engine_js_drain_mse_requests(e));
            assert!(reqs.contains("\"type\":\"addSourceBuffer\""), "reqs={reqs}");
            assert!(reqs.contains("\"mediaSourceId\":1"), "reqs={reqs}");
            assert!(reqs.contains("\"sourceBufferId\":1"), "reqs={reqs}");
            assert!(reqs.contains("avc1.42E01E"), "reqs={reqs}");
            assert!(reqs.contains("\"type\":\"appendBuffer\""), "reqs={reqs}");
            assert!(reqs.contains("\"mime\":\"video/mp4; codecs=\\\"avc1.42E01E, mp4a.40.2\\\"\""), "reqs={reqs}");
            let chunks = take(engine_js_take_mse_chunks(e));
            assert!(chunks.contains("\"dataHex\":\"001122ff\""), "chunks={chunks}");
            assert!(chunks.contains("\"sourceBufferId\":1"), "chunks={chunks}");
            assert!(chunks.contains("\"mediaSourceId\":1"), "chunks={chunks}");
            // Next drain is empty.
            assert_eq!(take(engine_js_take_mse_chunks(e)), "[]");

            let kind = CString::new("updateend").unwrap();
            let detail = CString::new("[[0,2.5]]").unwrap();
            assert_eq!(engine_js_mse_event(e, 1, 1, kind.as_ptr(), detail.as_ptr()), 0);
            let state = take(engine_js_mse_state(e, 1));
            assert!(state.contains("\"readyState\":\"open\""), "state={state}");
            assert!(state.contains("\"duration\":4"), "state={state}");
            assert!(state.contains("\"buffered\":[[0,2.5]]"), "state={state}");
            assert!(state.contains("\"updating\":false"), "state={state}");
            let check = eval(
                e,
                "JSON.stringify({u: window.__sb.updating, b: [window.__sb.buffered.length, window.__sb.buffered.start(0), window.__sb.buffered.end(0)], d: window.__v.duration, rs: window.__v.readyState, l: window.__ffiMse.events})",
            );
            assert!(check.contains("\"u\":false"), "check={check}");
            assert!(check.contains("\"b\":[1,0,2.5]"), "check={check}");
            assert!(check.contains("\"d\":4"), "check={check}");
            assert!(check.contains("loadedmetadata"), "check={check}");
            assert!(check.contains("canplay:3"), "check={check}");
            assert!(check.contains("updateend:false:1"), "check={check}");

            // remove + abort + changeType + endOfStream request queue via FFI eval.
            eval(
                e,
                "window.__sb.remove(0, 1); window.__sb.onabort = () => window.__ffiMse.events.push('abort'); window.__sb.abort(); window.__sb.changeType('audio/mp4; codecs=\\\"mp4a.40.2\\\"'); window.__sb2 = window.__ms.addSourceBuffer('video/webm; codecs=\\\"vp9\\\"'); window.__ms.endOfStream();",
            );
            let reqs = take(engine_js_drain_mse_requests(e));
            for kind in ["remove", "abort", "changeType", "endOfStream", "addSourceBuffer"] {
                assert!(reqs.contains(&format!("\"type\":\"{kind}\"")), "missing {kind} in {reqs}");
            }
            // Error event path with byte-length variant.
            let kind = CString::new("error").unwrap();
            let detail = b"{\"message\":\"bad segment\"}";
            assert_eq!(engine_js_mse_event_bytes(e, 1, 1, kind.as_ptr(), detail.as_ptr(), detail.len() as u64), 0);
            let check2 = eval(
                e,
                "JSON.stringify({updating: window.__sb.updating, errs: window.__ffiMse.events.filter(x => x.indexOf('error:') === 0)})",
            );
            assert!(check2.contains("\"updating\":false"), "check2={check2}");
            assert!(check2.contains("error:bad segment"), "check2={check2}");
            // Unknown event/state fail gracefully.
            let kind = CString::new("nope").unwrap();
            assert_eq!(engine_js_mse_event(e, 1, 1, kind.as_ptr(), ptr::null()), -1);
            assert_eq!(take(engine_js_mse_state(e, 99)), "");
        }
        engine_free(e);
    }

    #[test]
    fn engine_js_eme_ffi_requests_license_error_status_and_events() {
        let e = engine_new();
        let url = CString::new("https://example.test/eme").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><video id="v"></video></body></html>"#;
        assert_eq!(load(e, html), 0);
        let src = r#"
          window.__ffiEme = { log: [] };
          const e = window.__ffiEme;
          navigator.requestMediaKeySystemAccess('com.widevine.alpha', [{
            initDataTypes: ['cenc'],
            videoCapabilities: [{ contentType: 'video/mp4; codecs="avc1.42E01E"' }]
          }]).then(access => access.createMediaKeys()).then(keys => {
            e.keys = keys;
            const session = keys.createSession();
            e.session = session;
            e.sessionType = 'temporary';
            session.onmessage = ev => {
              e.log.push('message:' + ev.messageType + ':' + Array.from(new Uint8Array(ev.message)).join(','));
            };
            session.onkeystatuseschange = () => {
              const k = new Uint8Array([0, 17, 34, 51]);
              e.log.push('keys:' + session.keyStatuses.size + ':' + session.keyStatuses.get(k) + ':' + session.keyStatuses.has(k));
            };
            session.closed.then(() => e.log.push('closed'));
            return session.generateRequest('cenc', new Uint8Array([1, 2, 3, 4])).then(() => {
              e.sessionId = session.sessionId;
              e.update = session.update(new Uint8Array([0xaa, 0xbb])).then(() => e.log.push('updated'));
              return keys.setServerCertificate(new Uint8Array([0xca, 0xfe]));
            }).then(ok => { e.cert = ok; });
          });
          window.__v = document.getElementById('v');
          window.__v.addEventListener('encrypted', ev => window.__ffiEme.log.push('encrypted:' + ev.initDataType + ':' + Array.from(new Uint8Array(ev.initData)).join(',')));
        "#;
        let out = eval(e, src);
        let _ = out;
        let reqs = unsafe { take(engine_js_drain_eme_requests(e)) };
        assert!(reqs.contains("\"type\":\"generateRequest\""), "reqs={reqs}");
        assert!(reqs.contains("\"keySystem\":\"com.widevine.alpha\""), "reqs={reqs}");
        assert!(reqs.contains("\"initDataType\":\"cenc\""), "reqs={reqs}");
        assert!(reqs.contains("\"initDataHex\":\"01020304\""), "reqs={reqs}");
        assert!(reqs.contains("\"sessionType\":\"temporary\""), "reqs={reqs}");
        assert!(reqs.contains("\"type\":\"update\""), "reqs={reqs}");
        assert!(reqs.contains("\"dataHex\":\"aabb\""), "reqs={reqs}");
        assert!(reqs.contains("\"type\":\"setServerCertificate\""), "reqs={reqs}");
        assert!(reqs.contains("\"dataHex\":\"cafe\""), "reqs={reqs}");
        // Extract id robustly from the generateRequest object.
        let gen_obj = reqs
            .split('{')
            .find(|part| part.contains("\"type\":\"generateRequest\""))
            .expect("generateRequest object");
        let gen_id: u32 = gen_obj
            .split("\"id\":")
            .nth(1)
            .and_then(|s| s.split(',').next())
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0);
        assert!(gen_id > 0, "gen_id={gen_id} reqs={reqs}");
        let session_id = gen_obj
            .split("\"sessionId\":\"")
            .nth(1)
            .and_then(|s| s.split('"').next())
            .expect("sessionId")
            .to_string();
        // update() is pending until the host pushes license bytes.
        let pending = eval(e, "window.__ffiEme.log.indexOf('updated') >= 0");
        assert_eq!(pending, "false");
        let lic = CString::new("deadbeef").unwrap();
        assert_eq!(engine_js_eme_license(e, gen_id, lic.as_ptr()), 0);
        let updated = eval(e, "window.__ffiEme.log.join(';')");
        assert!(updated.contains("message:license-request:1,2,3,4"), "updated={updated}");
        assert!(updated.contains("updated"), "updated={updated}");
        // Host key status update.
        let sid = CString::new(session_id).unwrap();
        let kid = CString::new("00112233").unwrap();
        let status = CString::new("usable").unwrap();
        assert_eq!(engine_js_eme_key_status(e, sid.as_ptr(), kid.as_ptr(), status.as_ptr()), 0);
        let after_status = eval(e, "window.__ffiEme.log.join(';')");
        assert!(after_status.contains("keys:1:usable:true"), "after_status={after_status}");
        // encrypted event on media element.
        let ctype = CString::new("cenc").unwrap();
        let cdata = CString::new("ffeedd").unwrap();
        let vid = unsafe {
            let engine = &*e;
            let doc = engine.doc.borrow();
            doc.query_selector(doc.root, "#v").expect("video")
        };
        assert_eq!(engine_js_eme_encrypted(e, vid as u32, ctype.as_ptr(), cdata.as_ptr()), 0);
        // keystorechange and close.
        let keystore = eval(e, "window.__ffiEme.keys.addEventListener('keystorechange', () => window.__ffiEme.log.push('keystore')); 1");
        assert_eq!(keystore, "1");
        assert_eq!(engine_js_eme_keystorechange(e, sid.as_ptr()), 0);
        let closed_ok = eval(e, "window.__ffiEme.session.close(); window.__ffiEme.log.join(';')");
        assert!(!closed_ok.is_empty(), "closed_ok={closed_ok}");
        let final_log = eval(e, "window.__ffiEme.log.join(';')");
        for expected in [
            "keystore",
            "encrypted:cenc:255,238,221",
            "keys:1:usable:true",
            "closed",
        ] {
            assert!(final_log.contains(expected), "missing {expected} in {final_log}");
        }
        // close queues an EME request; then test host error rejects a pending update.
        let reqs2 = unsafe { take(engine_js_drain_eme_requests(e)) };
        assert!(reqs2.contains("\"type\":\"close\""), "reqs2={reqs2}");
        eval(
            e,
            r#"
              const s2 = window.__ffiEme.keys.createSession('persistent-license');
              window.__ffiEme.s2 = s2;
              s2.onerror = ev => window.__ffiEme.log.push('s2err:' + ev.message);
              s2.closed.catch(err => window.__ffiEme.log.push('s2closed:' + err.name));
              s2.generateRequest('cenc', new Uint8Array([9, 9])).then(() => {
                window.__ffiEme.s2id = s2.sessionId;
                return s2.update(new Uint8Array([1]));
              }).catch(err => window.__ffiEme.log.push('s2update:' + err.name));
            "#,
        );
        let reqs3 = unsafe { take(engine_js_drain_eme_requests(e)) };
        let gen2_obj = reqs3
            .split('{')
            .find(|p| p.contains("\"type\":\"generateRequest\""))
            .expect("s2 generate req");
        let gen2_id: u32 = gen2_obj
            .split("\"id\":")
            .nth(1)
            .and_then(|s| s.split(',').next())
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0);
        assert!(gen2_id > 0, "reqs3={reqs3}");
        let emsg = CString::new("denied by cdm").unwrap();
        assert_eq!(engine_js_eme_error(e, gen2_id, emsg.as_ptr()), 0);
        let err_log = eval(e, "window.__ffiEme.log.join(';')");
        for expected in ["s2err:denied by cdm", "s2closed:UnknownError"] {
            assert!(err_log.contains(expected), "missing {expected} in {err_log}");
        }
        // Unknown dispatch targets fail cleanly.
        let missing = CString::new("no-such-session").unwrap();
        assert_eq!(engine_js_eme_key_status(e, missing.as_ptr(), kid.as_ptr(), status.as_ptr()), -1);
        assert_eq!(engine_js_eme_license(e, 99999, lic.as_ptr()), -1);
        engine_free(e);
    }


    #[test]
    fn persistent_web_storage_ffi_export_import_roundtrip() {
        let e = engine_new();
        let url = CString::new("https://example.test/").unwrap();
        engine_set_url(e, url.as_ptr());
        assert_eq!(load(e, "<html><body><div id=\"out\">0</div></body></html>"), 0);
        let script = r#"
          window.__ffiStore = {};
          const req = indexedDB.open('ffidb', 1);
          req.onupgradeneeded = e => { e.target.result.createObjectStore('s', { keyPath: 'id' }); };
          req.onsuccess = e => {
            const tx = e.target.result.transaction('s', 'readwrite');
            tx.objectStore('s').put({ id: 'a', v: `hello` });
          };
          caches.open('ffcache').then(c => c.put('/x', new Response('cached-body', { status: 200, headers: { 'x-ffi': '1' } })));
          'ok';
        "#;
        let _ = eval(e, script);
        let json = unsafe { take(engine_web_storage_json(e)) };
        assert!(json.contains("ffidb"), "json={json}");
        assert!(json.contains("ffcache"), "json={json}");
        assert!(json.contains("cached-body"), "json={json}");
        engine_free(e);

        // Import the snapshot into a fresh engine and read the records back.
        let e2 = engine_new();
        let url2 = CString::new("https://example.test/").unwrap();
        engine_set_url(e2, url2.as_ptr());
        assert_eq!(load(e2, "<html><body><div id=\"out\">0</div></body></html>"), 0);
        assert_eq!(
            engine_load_web_storage(e2, json.as_ptr(), json.len() as u64),
            0
        );
        let bad = CString::new("{not json").unwrap();
        assert_eq!(
            engine_load_web_storage(e2, bad.as_ptr() as *const u8, bad.as_bytes().len() as u64),
            -3
        );
        let read = r#"
          window.__out = {};
          const open = indexedDB.open('ffidb');
          open.onsuccess = ev => {
            const g = ev.target.result.transaction('s').objectStore('s').get('a');
            g.onsuccess = () => { window.__out.v = g.result ? g.result.v : 'missing'; };
          };
          caches.open('ffcache').then(c => c.match('/x')).then(r => {
            window.__out.c = r ? r._body : 'missing';
            window.__out.h = r ? r.headers.get('x-ffi') : 'none';
          });
          `ok`;
        "#;
        let _ = eval(e2, read);
        let out = eval(e2, "JSON.stringify(window.__out)");
        assert!(out.contains("\"v\":\"hello\""), "out={out}");
        assert!(out.contains("\"c\":\"cached-body\""), "out={out}");
        assert!(out.contains("\"h\":\"1\""), "out={out}");
        engine_free(e2);
    }

    #[test]
    fn service_worker_and_import_map_ffi_apis() {
        let e = engine_new();
        let url = CString::new("https://example.test/app/page").unwrap();
        engine_set_url(e, url.as_ptr());
        assert_eq!(load(e, "<html><body><div id=\"out\">0</div></body></html>"), 0);
        let sw_url = CString::new("https://example.test/sw.js").unwrap();
        let sw_src = r#"
          self.addEventListener('fetch', e => {
            if (new URL(e.request.url).pathname === '/api') {
              e.respondWith(new Response('sw-ffi', { status: 202, headers: { 'x-sw': 'ffi' } }));
            }
          });
        "#;
        assert_eq!(
            engine_js_sw_script(e, sw_url.as_ptr(), sw_src.as_ptr(), sw_src.len() as u64),
            0
        );
        let _ = eval(
            e,
            r#"
              const tag = `sw`;
              navigator.serviceWorker.register('/sw.js', { scope: '/' }).then(reg => {
                window.__reg = reg;
                window.__swTag = tag;
              });
            "#,
        );
        let req_url = CString::new("https://example.test/api").unwrap();
        let method = CString::new("GET").unwrap();
        let mode = CString::new("cors").unwrap();
        let decision = unsafe {
            take(engine_js_sw_intercept(
                e,
                req_url.as_ptr(),
                method.as_ptr(),
                mode.as_ptr(),
            ))
        };
        assert!(decision.contains("\"intercepted\":true"), "decision={decision}");
        assert!(decision.contains("\"status\":202"), "decision={decision}");
        assert!(decision.contains("\"body\":\"sw-ffi\""), "decision={decision}");
        assert!(decision.contains("\"x-sw\":\"ffi\""), "decision={decision}");

        // Import map via FFI with scoped resolution.
        let map = r#"{"imports":{"@lib/":"https://example.test/lib/"},"scopes":{"https://example.test/app/":{"imports":{"@lib/":"https://example.test/app-lib/"}}}}"#;
        assert_eq!(
            engine_set_import_map(e, map.as_ptr(), map.len() as u64),
            0
        );
        let add = |u: &str, src: &str| {
            let cu = CString::new(u).unwrap();
            engine_add_module(e, cu.as_ptr(), src.as_ptr(), src.len() as u64);
        };
        add("https://example.test/app-lib/u.js", "export const v = 'scoped-ffi';");
        add(
            "https://example.test/app/mod.js",
            "import { v } from '@lib/u.js'; window.__ffiMap = v;",
        );
        let _ = eval(e, "window.__rb_importModule(`https://example.test/app/mod.js`); 'ok';");
        assert_eq!(eval(e, "window.__ffiMap"), "scoped-ffi");
        engine_clear_import_map(e);
        engine_free(e);
    }

    #[test]
    fn content_scripts_use_isolated_classic_realms_and_share_dom() {
        let e = engine_new();
        let url = CString::new("https://example.test/isolated").unwrap();
        engine_set_url(e, url.as_ptr());
        let pat = CString::new("https://example.test/*").unwrap();
        let start_stage = CString::new("document_start").unwrap();
        let end_stage = CString::new("document_end").unwrap();
        let start = br#"
            console.log('ext-start');
            window.__extSecret = 'ext0';
            var extLocal = 'only-ext0';
            document.getElementById('out').textContent = 'start';
        "#;
        engine_add_script(e, pat.as_ptr(), start_stage.as_ptr(), start.as_ptr(), start.len() as u64);
        let end = br#"
            console.log('ext-end:' + typeof window.__extSecret + ':' + typeof window.__pageSecret + ':' + document.getElementById('out').getAttribute('data-page'));
            document.getElementById('out').textContent = document.getElementById('out').textContent + ':end';
            var ext1Local = 'ext1';
            document.getElementById('btn').addEventListener('click', function () {
                console.log('ext-click:' + typeof window.__pageSecret + ':' + typeof window.__extSecret);
                document.getElementById('out').textContent = 'clicked';
            });
        "#;
        engine_add_script(e, pat.as_ptr(), end_stage.as_ptr(), end.as_ptr(), end.len() as u64);
        let html = r#"<html><body>
            <div id="out">base</div><button id="btn">Go</button>
            <script>
              console.log('page:' + typeof window.__extSecret + ':' + typeof window.__pageSecret + ':' + typeof extLocal);
              window.__pageSecret = 'page';
              document.getElementById('out').setAttribute('data-page', 'yes');
              console.log('stage:' + document.getElementById('out').textContent);
              document.getElementById('btn').addEventListener('click', function () {
                console.log('page-click:' + typeof window.__extSecret + ':' + typeof ext1Local);
              });
            </script>
        </body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
            let logs = take(engine_js_logs(e));
            let idx_start = logs.find("ext-start").expect("start log");
            let idx_page = logs.find("page:undefined:undefined:undefined").expect("page isolation log");
            let idx_end = logs.find("ext-end:undefined:undefined:yes").expect("end isolation log");
            assert!(idx_start < idx_page, "document_start must run before page: {logs}");
            assert!(idx_page < idx_end, "document_end must run after page: {logs}");
            assert!(logs.contains("stage:start"), "page sees document_start DOM mutation: {logs}");
        }
        let out = eval(e, "window.__pageSecret + ':' + typeof window.__extSecret + ':' + document.getElementById('out').textContent");
        assert_eq!(out, "page:undefined:start:end");
        let (btn_id) = unsafe {
            let engine = &*e;
            let doc = engine.doc.borrow();
            (doc.query_selector(doc.root, "#btn").expect("btn"),)
        }.0;
        engine_js_click(e, btn_id as u32);
        unsafe {
            let logs = take(engine_js_logs(e));
            assert!(logs.contains("page-click:undefined:undefined"), "page click realm isolated: {logs}");
            assert!(logs.contains("ext-click:undefined:undefined"), "content click realm isolated: {logs}");
        }
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "clicked");
        engine_free(e);
    }

    #[test]
    fn boa_content_scripts_use_per_script_realms_chrome_api_and_shared_dom() {
        let e = engine_new();
        let url = CString::new("https://example.test/modern").unwrap();
        engine_set_url(e, url.as_ptr());
        let pat = CString::new("https://example.test/*").unwrap();
        let start_stage = CString::new("document_start").unwrap();
        let idle_stage = CString::new("document_idle").unwrap();
        let start = br#"
            window.__extSecret = 'ext0';
            chrome.storage.local.set({ fromContent: 'yes' });
            document.getElementById('out').textContent = 'ext-start';
            console.log('boa-ext-start:' + typeof window.__pageSecret + ':' + typeof chrome.runtime.sendMessage + ':' + !!chrome.runtime.id);
        "#;
        engine_add_script(e, pat.as_ptr(), start_stage.as_ptr(), start.as_ptr(), start.len() as u64);
        let idle = br#"
            console.log('boa-ext-idle:' + typeof window.__extSecret + ':' + typeof window.__pageSecret + ':' + document.getElementById('out').getAttribute('data-page'));
            const el = document.getElementById('out');
            el.setAttribute('data-ext-idle', 'yes');
            document.getElementById('btn').addEventListener('click', () => {
                document.getElementById('out').textContent = 'boa-click:' + typeof window.__pageSecret;
            });
        "#;
        engine_add_script(e, pat.as_ptr(), idle_stage.as_ptr(), idle.as_ptr(), idle.len() as u64);
        let html = r#"<html><body><div id="out">base</div><button id="btn">Go</button><script>
            const seenExt = typeof window.__extSecret;
            window.__pageSecret = 'page';
            document.getElementById('out').setAttribute('data-page', 'yes');
            console.log(`boa-page:${seenExt}:${document.getElementById('out').textContent}`);
            const label = `modern-${1 + 1}`;
            console.log(label);
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
            let logs = take(engine_js_logs(e));
            let idx_start = logs.find("boa-ext-start:undefined:function:true").expect("ext start log");
            let idx_page = logs.find("boa-page:undefined:ext-start").expect("page log");
            let idx_idle = logs.find("boa-ext-idle:undefined:undefined:yes").expect("ext idle log");
            assert!(idx_start < idx_page, "start before page: {logs}");
            assert!(idx_page < idx_idle, "idle after page: {logs}");
        }
        let out = eval(e, "typeof window.__extSecret + ':' + window.__pageSecret + ':' + document.getElementById('out').getAttribute('data-ext-idle')");
        assert_eq!(out, "undefined:page:yes");
        let stored = unsafe { take(engine_storage_json(e)) };
        assert!(stored.contains("ext:rustbrowser-extension:local:fromContent"), "stored={stored}");
        assert!(stored.contains("yes"), "stored={stored}");
        let btn_id = unsafe {
            let engine = &*e;
            let doc = engine.doc.borrow();
            doc.query_selector(doc.root, "#btn").expect("btn")
        };
        engine_js_click(e, btn_id as u32);
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "boa-click:undefined");
        engine_free(e);
    }

    #[test]
    fn content_script_chrome_runtime_messages_reach_background_realm() {
        let e = engine_new();
        let url = CString::new("https://example.test/extmsg").unwrap();
        engine_set_url(e, url.as_ptr());
        let bg_id = CString::new("bg").unwrap();
        let bg = br#"
            chrome.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
                if (msg && msg.type === 'sync') { sendResponse({ ok: msg.n + 1 }); return; }
                if (msg && msg.type === 'async') {
                    setTimeout(function () { sendResponse({ ok: msg.n * 2 }); }, 5);
                    return true;
                }
            });
        "#;
        engine_add_background_script(e, bg_id.as_ptr(), bg.as_ptr(), bg.len() as u64);
        let pat = CString::new("https://example.test/*").unwrap();
        let stage = CString::new("document_end").unwrap();
        let content = br#"
            chrome.runtime.sendMessage({ type: 'sync', n: 41 }, function (res) {
                document.getElementById('out').textContent = 'sync:' + (res && res.ok);
                console.log('content-ext-msg:' + (res && res.ok));
            });
            document.getElementById('out').setAttribute('data-async', 'pending');
            chrome.runtime.sendMessage({ type: 'async', n: 21 }).then(function (res) {
                document.getElementById('out').setAttribute('data-async', String(res && res.ok));
            });
        "#;
        engine_add_script(e, pat.as_ptr(), stage.as_ptr(), content.as_ptr(), content.len() as u64);
        let html = r#"<html><body><div id="out">0</div></body></html>"#;
        assert_eq!(load(e, html), 0);
        unsafe {
            assert_eq!(take(engine_js_last_error(e)), "");
            let logs = take(engine_js_logs(e));
            assert!(logs.contains("content-ext-msg:42"), "logs={logs}");
        }
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "sync:42");
        assert_eq!(eval(e, "document.getElementById('out').getAttribute('data-async')"), "pending");
        std::thread::sleep(std::time::Duration::from_millis(20));
        assert!(engine_js_run_timers(e) >= 1);
        assert_eq!(eval(e, "document.getElementById('out').getAttribute('data-async')"), "42");
        engine_free(e);
    }

    #[test]
    fn boa_realm_survives_cross_thread_ffi_handoffs() {
        let e = engine_new();
        engine_set_viewport(e, 390.0, 844.0);
        let addr = e as usize;
        for i in 0..4 {
            let addr = addr;
            std::thread::spawn(move || {
                let e = addr as *mut Engine;
                let url = CString::new(format!("https://example.test/handoff{i}")).unwrap();
                engine_set_url(e, url.as_ptr());
                let req = CString::new(format!("https://example.test/asset{i}")).unwrap();
                let method = CString::new("GET").unwrap();
                let mode = CString::new("cors").unwrap();
                unsafe {
                    let p = engine_js_sw_intercept(e, req.as_ptr(), method.as_ptr(), mode.as_ptr());
                    if !p.is_null() {
                        engine_string_free(p);
                    }
                }
                let html = format!(
                    "<html><body><div id=\"out\">x</div><script>\
                     const n = {i}; const label = `page-${{n}}`;\
                     document.getElementById('out').textContent = label;\
                     window.__vals = [1, 2, 3].map(v => v * 2);\
                     </script></body></html>"
                );
                assert_eq!(engine_load_html(e, html.as_ptr(), html.len() as u64), 0);
                unsafe {
                    let err = take(engine_js_last_error(e));
                    assert_eq!(err, "");
                }
            })
            .join()
            .unwrap();
        }
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "page-3");
        engine_free(e);
    }

    #[test]
    fn engine_loads_many_modern_pages_without_gc_crash() {
        let e = engine_new();
        engine_set_viewport(e, 390.0, 844.0);
        let pat = CString::new("https://example.test/*").unwrap();
        let idle = CString::new("document_idle").unwrap();
        let content = br#"
            chrome.storage.local.get('k', function () {});
            const el = document.getElementById('out');
            el.setAttribute('data-ext', 'yes');
            document.getElementById('btn').addEventListener('click', () => {
                el.textContent = 'clicked:' + typeof window.__pageSecret;
            });
        "#;
        engine_add_script(e, pat.as_ptr(), idle.as_ptr(), content.as_ptr(), content.len() as u64);
        for i in 0..8 {
            let req = CString::new(format!("https://example.test/res{i}")).unwrap();
            let method = CString::new("GET").unwrap();
            let mode = CString::new("cors").unwrap();
            unsafe {
                let p = engine_js_sw_intercept(e, req.as_ptr(), method.as_ptr(), mode.as_ptr());
                if !p.is_null() {
                    engine_string_free(p);
                }
            }
            let url = CString::new(format!("https://example.test/page{i}")).unwrap();
            engine_set_url(e, url.as_ptr());
            let html = format!(
                "<html><body><div id=\"out\">old-{i}</div><button id=\"btn\">Go</button>\
                 <style>.x {{ color: red; }}</style>\
                 <script>\
                   const el = document.getElementById('out');\
                   el.textContent = `modern-${{ {i} }}`;\
                   el.style.color = 'blue'; el.dataset.k = 'v' + {i};\
                   class Box {{ constructor(v) {{ this.v = v; }} two() {{ return this.v * 2; }} }}\
                   window.__box = new Box({i}).two();\
                   window.__arr = []; for (let k = 0; k < 200; k++) window.__arr.push({{ k, f: () => k * 2 }});\
                   const mo = new MutationObserver(m => {{ window.__muts = m.length; }});\
                   mo.observe(document.body, {{ childList: true, subtree: true }});\
                   const ro = new ResizeObserver(e => {{ window.__ro = e.length; }}); ro.observe(document.body);\
                   const io = new IntersectionObserver(e => {{ window.__io = e.length; }}); io.observe(document.body);\
                   setTimeout(() => {{ window.__t = 1; }}, 5);\
                   requestAnimationFrame(() => {{ window.__raf = 1; }});\
                   requestIdleCallback(d => {{ window.__idle = d.timeRemaining(); }});\
                   Promise.resolve({i}).then(v => {{ window.__prom = v; }});\
                   fetch('/api').then(r => r.json()).then(j => {{ window.__j = j; }});\
                   console.log('page-{i}', window.__box);\
                 </script></body></html>"
            );
            assert_eq!(load(e, &html), 0, "page {i}");
            unsafe {
                let logs = take(engine_js_logs(e));
                assert!(logs.contains(&format!("page-{i} {}", i * 2)), "logs={logs}");
            }
            let _ = engine_js_drain_requests(e);
            let _ = engine_js_run_timers(e);
            let ext = eval(e, "document.getElementById('out').getAttribute('data-ext')");
            assert_eq!(ext, "yes", "page {i}");
            let _ = engine_js_drain_requests(e);
        }
        assert_eq!(eval(e, "String(window.__box)"), "14");
        engine_free(e);
    }

    #[test]
    fn dynamic_classic_script_resolves_executes_load_event_and_relayouts() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><head></head><body><div id="out">before</div><script>
            window.__loadCount = 0;
            window.__attrLoad = false;
            const s = document.createElement('script');
            s.src = '/dyn.js';
            s.async = false;
            s.onload = () => { window.__loadCount++; document.getElementById('out').setAttribute('data-loaded', '1'); };
            s.addEventListener('load', () => { window.__attrLoad = true; });
            s.setAttribute('onload', 'window.__attrHandler = true;');
            window.__dynScript = s;
            document.head.appendChild(s);
            document.head.appendChild(s);
            window.__ctorCheck = (s instanceof HTMLScriptElement);
            window.__srcCheck = s.src;
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        assert_eq!(eval(e, "String(window.__ctorCheck) + '|' + window.__srcCheck"), "true|https://example.test/dyn.js");
        let assets = unsafe { take(engine_js_drain_dynamic_assets(e)) };
        assert!(assets.contains("\"id\":1"), "assets={assets}");
        assert!(assets.contains("\"kind\":\"script\""), "assets={assets}");
        assert!(assets.contains("\"url\":\"https://example.test/dyn.js\""), "assets={assets}");
        assert!(assets.contains("\"module\":false"), "assets={assets}");
        assert!(assets.contains("\"async\":false"), "assets={assets}");
        assert!(assets.contains("\"defer\":false"), "assets={assets}");
        assert!(assets.contains("\"integrity\":\"\""), "assets={assets}");
        assert_eq!(unsafe { take(engine_js_drain_dynamic_assets(e)) }, "[]", "drain must not duplicate");
        let body = "window.__duringCurrent = (document.currentScript === window.__dynScript); document.getElementById('out').textContent = 'after-dynamic';";
        assert_eq!(
            engine_js_resolve_dynamic_asset(
                e,
                1,
                1,
                ptr::null(),
                body.as_ptr(),
                body.len() as u64,
                ptr::null(),
            ),
            0
        );
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "after-dynamic");
        assert_eq!(eval(e, "String(window.__duringCurrent) + '|' + String(window.__loadCount) + '|' + String(window.__attrLoad) + '|' + String(window.__attrHandler)"), "true|1|true|true");
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("after-dynamic"), "scene={scene}");
        assert_eq!(unsafe { take(engine_js_last_error(e)) }, "");
        engine_free(e);
    }

    #[test]
    fn dynamic_script_error_fires_error_and_stylesheet_updates_scene() {
        let e = engine_new();
        let url = CString::new("https://example.test/page").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><head><style>#box { color: #000000; }</style></head><body><div id="box">styled</div><div id="out">x</div><script>
            const bad = document.createElement('script');
            bad.src = 'https://example.test/missing.js';
            bad.onerror = () => { window.__badError = true; document.getElementById('out').textContent = 'error-fired'; };
            document.head.appendChild(bad);
            window.__badEl = bad;
            const l = document.createElement('link');
            l.rel = 'stylesheet';
            l.href = '/dyn.css';
            l.onload = () => { window.__cssLoaded = true; };
            document.head.appendChild(l);
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        let assets = unsafe { take(engine_js_drain_dynamic_assets(e)) };
        assert!(assets.contains("\"kind\":\"script\""), "assets={assets}");
        assert!(assets.contains("\"kind\":\"stylesheet\""), "assets={assets}");
        assert!(assets.contains("\"url\":\"https://example.test/dyn.css\""), "assets={assets}");
        let err = CString::new("net::ERR_FAILED").unwrap();
        assert_eq!(
            engine_js_resolve_dynamic_asset(e, 1, 0, ptr::null(), ptr::null(), 0, err.as_ptr()),
            0
        );
        assert_eq!(eval(e, "String(window.__badError) + '|' + document.getElementById('out').textContent"), "true|error-fired");
        assert_eq!(eval(e, "window.__badEl.readyState"), "complete");
        let css = "#box { color: #12ab34; }";
        let curl = CString::new("https://example.test/dyn.css").unwrap();
        assert_eq!(
            engine_js_resolve_dynamic_asset(
                e,
                2,
                1,
                curl.as_ptr(),
                css.as_ptr(),
                css.len() as u64,
                ptr::null(),
            ),
            0
        );
        assert_eq!(eval(e, "String(window.__cssLoaded)"), "true");
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("12ab34") || scene.contains("18, 171, 52"), "scene={scene}");
        engine_free(e);
    }

    #[test]
    fn dynamic_module_script_request_and_evaluation() {
        let e = engine_new();
        let url = CString::new("https://example.test/app/page").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><div id="out">idle</div><script>
            window.__modLoaded = 0;
            const s = document.createElement('script');
            s.type = 'module';
            s.src = './mod.js';
            s.onload = () => { window.__modLoaded++; };
            document.head.appendChild(s);
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        let assets = unsafe { take(engine_js_drain_dynamic_assets(e)) };
        assert!(assets.contains("\"kind\":\"script\""), "assets={assets}");
        assert!(assets.contains("\"module\":true"), "assets={assets}");
        assert!(assets.contains("\"url\":\"https://example.test/app/mod.js\""), "assets={assets}");
        let body = "document.getElementById('out').textContent = 'module-ok'; window.__moduleRan = 1; export const answer = 42;";
        let murl = CString::new("https://example.test/app/mod.js").unwrap();
        assert_eq!(
            engine_js_resolve_dynamic_asset(
                e,
                1,
                1,
                murl.as_ptr(),
                body.as_ptr(),
                body.len() as u64,
                ptr::null(),
            ),
            0
        );
        assert_eq!(eval(e, "document.getElementById('out').textContent"), "module-ok");
        assert_eq!(eval(e, "String(window.__moduleRan) + '|' + String(window.__modLoaded)"), "1|1");
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("module-ok"), "scene={scene}");
        engine_free(e);
    }

    #[test]
    fn dynamic_scripts_non_async_preserve_queue_order() {
        let e = engine_new();
        let url = CString::new("https://example.test/order").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><script>
            window.__order = [];
            for (const u of ['/one.js', '/two.js']) {
              const s = document.createElement('script');
              s.src = u;
              s.async = false;
              document.head.appendChild(s);
            }
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        let assets = unsafe { take(engine_js_drain_dynamic_assets(e)) };
        assert!(assets.contains("\"id\":1") && assets.contains("\"id\":2"), "assets={assets}");
        let two = "window.__order.push('two');";
        assert_eq!(
            engine_js_resolve_dynamic_asset(e, 2, 1, ptr::null(), two.as_ptr(), two.len() as u64, ptr::null()),
            0
        );
        assert_eq!(eval(e, "String(window.__order.join(','))"), "", "second script must wait for earlier non-async");
        let one = "window.__order.push('one');";
        assert_eq!(
            engine_js_resolve_dynamic_asset(e, 1, 1, ptr::null(), one.as_ptr(), one.len() as u64, ptr::null()),
            0
        );
        assert_eq!(eval(e, "window.__order.join(',')"), "one,two");
        engine_free(e);
    }

    #[test]
    fn static_inline_script_current_script_readystate_and_document_write() {
        let e = engine_new();
        let url = CString::new("https://example.test/write").unwrap();
        engine_set_url(e, url.as_ptr());
        let html = r#"<html><body><div id="out">old</div><script id="inline1">
            window.__readyLog = [];
            document.addEventListener('readystatechange', () => window.__readyLog.push(document.readyState));
            window.__startReady = document.readyState;
            window.__currentId = document.currentScript ? document.currentScript.id : 'none';
            document.write('<span id="written">from-write</span>');
        </script></body></html>"#;
        assert_eq!(load(e, html), 0);
        assert_eq!(
            eval(e, "window.__startReady + '|' + window.__currentId + '|' + document.getElementById('written').textContent + '|' + document.readyState + '|' + window.__readyLog.join(',')"),
            "loading|inline1|from-write|complete|interactive,complete"
        );
        let scene = unsafe { take(engine_scene_json(e)) };
        assert!(scene.contains("from-write"), "scene={scene}");
        engine_free(e);
    }

}

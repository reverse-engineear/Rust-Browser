//! Embedded JavaScript host layer for page and content scripts.
//!
//! Production execution uses Boa 0.22 (`boa_runtime`) on a dedicated thread
//! for page realms and isolated per-content-script realms, with a DOM / Web API
//! host layer backed by the engine's arena `Document`. Boa is the only
//! JavaScript runtime.

pub mod boa_runtime;
pub(crate) mod json_mini;

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use crate::html::{Document, NodeKind};

/// Persistent isolated realm owned by one extension content script. Boa pages
/// use a dedicated `BoaRealm` (separate `Context`/global) per content script.
/// The DOM `Document`, storage, cookies and host logs remain shared.
pub enum ContentRealmKind {
    Boa(Box<boa_runtime::BoaRealm>),
}

pub struct ContentRealm {
    pub id: String,
    pub kind: ContentRealmKind,
}

/// One script in document execution order. `content_id` is `Some` for
/// extension content scripts (run in their own isolated realm) and `None` for
/// page inline/module scripts (run in the page realm).
#[derive(Clone, Debug)]
pub struct ScriptEntry {
    pub code: String,
    pub content_id: Option<String>,
    /// Arena node id of the source <script> element for inline page scripts
    /// (exposed as `document.currentScript` while evaluating).
    pub current_script: Option<usize>,
}

impl ScriptEntry {
    pub fn page(code: impl Into<String>) -> Self {
        ScriptEntry {
            code: code.into(),
            content_id: None,
            current_script: None,
        }
    }

    pub fn page_at(code: impl Into<String>, node_id: usize) -> Self {
        ScriptEntry {
            code: code.into(),
            content_id: None,
            current_script: Some(node_id),
        }
    }

    pub fn content(id: impl Into<String>, code: impl Into<String>) -> Self {
        ScriptEntry {
            code: code.into(),
            content_id: Some(id.into()),
            current_script: None,
        }
    }
}

/// A form submission queued by a default action (POST). The Flutter shell
/// performs the network request and loads the response document.
#[derive(Debug, Clone)]
pub struct FormSubmission {
    pub url: String,
    pub method: String,
    pub body: String,
    pub enctype: String,
}

/// One cookie stored in the engine's browser-session jar.
#[derive(Debug, Clone)]
pub struct HostCookie {
    pub name: String,
    pub value: String,
    pub domain: String,
    pub path: String,
    pub secure: bool,
    pub expires: Option<f64>,
    /// Set by `Set-Cookie: ...; HttpOnly` (never visible to scripts, and
    /// cannot be overwritten from `document.cookie`).
    pub http_only: bool,
    /// Normalized SameSite policy: `"None"`, `"Lax"` (default) or `"Strict"`.
    pub same_site: String,
    /// CHIPS `Partitioned` attribute. Partitioned cookies are omitted from
    /// ordinary request headers and from `document.cookie`.
    pub partitioned: bool,
    /// Optional top-level partition/site key when known.
    pub partition_key: Option<String>,
    /// True when no `Domain` attribute was supplied (host-only cookie).
    pub host_only: bool,
}

impl HostCookie {
    /// Whether this cookie is visible through `document.cookie`.
    pub fn is_script_visible(&self) -> bool {
        !self.http_only && !self.partitioned
    }
}

/// How a pending network request is delivered when the shell resolves it.
#[derive(Clone)]
pub enum PendingKind {
    Boa,
}

/// A `fetch()`/`XMLHttpRequest` request queued by page scripts. The Flutter
/// shell performs the network I/O (cookies, proxies, extension rules) and then
/// calls `engine_js_resolve_request`.
#[derive(Clone)]
pub struct PendingRequest {
    pub id: u32,
    pub url: String,
    pub method: String,
    pub body: String,
    pub headers: Vec<(String, String)>,
    pub kind: PendingKind,
}

/// A dynamically inserted `<script src>` / `<link rel="stylesheet" href>`
/// asset request queued by the DOM bridge. The shell fetches the resource and
/// resolves it through `engine_js_resolve_dynamic_asset`.
#[derive(Debug, Clone)]
pub struct DynamicAssetRequest {
    pub id: u64,
    pub kind: String,
    pub url: String,
    pub module: bool,
    pub async_flag: bool,
    pub defer: bool,
    pub integrity: String,
    pub element_id: usize,
    pub dispatched: bool,
    pub resolved: bool,
}

/// Fetched body/status buffered until ordered dynamic script execution can
/// run it (classic scripts without `async` execute in insertion order).
#[derive(Debug, Clone)]
pub struct DynamicAssetResolution {
    pub id: u64,
    pub ok: bool,
    pub url: String,
    pub body: String,
    pub error: String,
}

/// A WebSocket connection requested by page script that the shell should
/// open on the engine's behalf.
#[derive(Debug, Clone)]
pub struct WsConnectRequest {
    pub id: u32,
    pub url: String,
    pub protocols: String,
}

/// An outbound WebSocket action (`send` / `close`) queued by page script.
#[derive(Debug, Clone)]
pub struct WsOutgoing {
    pub id: u32,
    pub kind: String,
    pub data: String,
    pub code: i32,
}

/// A Server-Sent Events (`EventSource`) connection requested by page script.
#[derive(Debug, Clone)]
pub struct SseConnectRequest {
    pub id: u32,
    pub url: String,
    pub with_credentials: bool,
    pub last_event_id: String,
}

/// A Web Worker requested by page script (`new Worker(scriptUrl)`).
#[derive(Debug, Clone)]
pub struct WorkerRequest {
    pub id: u32,
    pub url: String,
    pub worker_type: String,
}

/// A message posted from page script to a Worker (or `close()` action).
#[derive(Debug, Clone)]
pub struct WorkerPost {
    pub worker_id: u32,
    pub data: String,
}

/// A Service Worker registration requested by `navigator.serviceWorker.register`.
#[derive(Debug, Clone)]
pub struct ServiceWorkerRegistrationRequest {
    pub id: u32,
    pub url: String,
    pub scope: String,
}

/// A Media Source Extensions control request queued by page script.
#[derive(Debug, Clone)]
pub struct MseRequest {
    pub id: u32,
    pub kind: String,
    pub media_source_id: u32,
    pub source_buffer_id: u32,
    pub mime: String,
    pub start: f64,
    pub end: f64,
    pub detail: String,
}

/// A binary media segment queued by `SourceBuffer.appendBuffer`.
/// `data_hex` carries the raw bytes as lowercase hexadecimal.
#[derive(Debug, Clone)]
pub struct MseChunk {
    pub id: u32,
    pub media_source_id: u32,
    pub source_buffer_id: u32,
    pub mime: String,
    pub data_hex: String,
}

/// An Encrypted Media Extensions request queued by page script.
#[derive(Debug, Clone)]
pub struct EmeRequest {
    pub id: u32,
    pub kind: String,
    pub key_system: String,
    pub session_id: String,
    pub init_data_type: String,
    pub init_data_hex: String,
    pub session_type: String,
    pub data_hex: String,
}

fn canonical_header_name(name: &str) -> String {
    if name.is_empty() || name.bytes().any(|b| b.is_ascii_uppercase()) {
        return name.to_string();
    }
    let mut out = String::with_capacity(name.len());
    let mut upper = true;
    for ch in name.chars() {
        if ch == '-' {
            out.push(ch);
            upper = true;
        } else if ch.is_ascii_alphabetic() {
            if upper {
                out.push(ch.to_ascii_uppercase());
                upper = false;
            } else {
                out.push(ch);
            }
        } else {
            out.push(ch);
        }
    }
    out
}

/// Default localStorage + cookie quota (5 MiB).
pub const DEFAULT_STORAGE_QUOTA_BYTES: usize = 5 * 1024 * 1024;

/// Persistent host state shared across script executions of the engine.
pub struct JsHost {
    pub logs: Vec<String>,
    pub alerts: Vec<String>,
    pub navigations: Vec<String>,
    pub submissions: Vec<FormSubmission>,
    /// Active localStorage namespace (normal mode, or the ephemeral incognito
    /// namespace while `incognito` is true).
    pub storage: HashMap<String, String>,
    /// Active cookie jar (normal, or incognito while `incognito` is true).
    pub cookies: Vec<HostCookie>,
    /// Per-key last-used tick for the active storage namespace. Used to evict
    /// least-recently-used entries when the storage quota is exceeded.
    pub storage_meta: HashMap<String, u64>,
    /// Monotonic access counter feeding `storage_meta`.
    pub storage_clock: u64,
    /// Fingerprint of the last value observed for each key, used to refresh
    /// metadata when direct/interpreter mutations happen outside helpers.
    pub storage_fingerprints: HashMap<String, u64>,
    /// Total active storage + cookie byte quota.
    pub storage_quota_bytes: usize,
    /// Keys excluded from automatic eviction (e.g. extension state).
    pub storage_protected: HashSet<String>,
    /// When true the active `storage`/`cookies` namespaces are ephemeral and
    /// `cookie_lines` never exposes them for persistence.
    pub incognito: bool,
    /// Incognito storage namespace saved while normal mode is active.
    pub incognito_storage: HashMap<String, String>,
    pub incognito_storage_meta: HashMap<String, u64>,
    pub incognito_storage_fingerprints: HashMap<String, u64>,
    pub incognito_cookies: Vec<HostCookie>,
    /// Normal namespace saved while incognito mode is active.
    normal_storage: HashMap<String, String>,
    normal_storage_meta: HashMap<String, u64>,
    normal_storage_fingerprints: HashMap<String, u64>,
    normal_cookies: Vec<HostCookie>,
    pub pending_requests: Vec<PendingRequest>,
    pub dispatched_requests: Vec<PendingRequest>,
    pub next_request_id: u32,
    /// Dynamically inserted external scripts/stylesheets (Boa DOM bridge).
    pub dynamic_assets: Vec<DynamicAssetRequest>,
    pub dynamic_resolutions: Vec<DynamicAssetResolution>,
    pub next_dynamic_asset_id: u64,
    pub ws_connect_requests: Vec<WsConnectRequest>,
    pub ws_outgoing: Vec<WsOutgoing>,
    pub next_ws_id: u32,
    pub sse_connect_requests: Vec<SseConnectRequest>,
    pub sse_closes: Vec<u32>,
    pub next_sse_id: u32,
    pub worker_requests: Vec<WorkerRequest>,
    pub worker_posts: Vec<WorkerPost>,
    pub worker_closes: Vec<u32>,
    pub next_worker_id: u32,
    pub sw_registrations: Vec<ServiceWorkerRegistrationRequest>,
    pub next_sw_id: u32,
    pub mse_requests: Vec<MseRequest>,
    pub mse_chunks: Vec<MseChunk>,
    pub next_mse_id: u32,
    pub eme_requests: Vec<EmeRequest>,
    pub next_eme_id: u32,
    /// `(polled_at_ms, wait_ms)` from the most recent `next_timer_ms` poll.
    /// Allows `run_due_timers` to skip expensive Boa JS timer polls when the
    /// host already knows the earliest timer is not due yet.
    timer_poll: Option<(f64, f64)>,
    pub last_error: Option<String>,
    pub boa_realm: Option<Box<boa_runtime::BoaRealm>>,
    pub modules: HashMap<String, String>,
    /// Persisted IndexedDB + Cache API snapshot as JSON. Survives document
    /// reloads (`reset_realm`) for the lifetime of the engine.
    pub web_storage: String,
    /// Import map JSON supplied through the engine API (imports + scopes).
    pub import_map: String,
    /// Active Service Worker registrations `(script_url, scope)` persisted
    /// across document reloads within the engine lifetime.
    pub sw_persistent: Vec<(String, String)>,
    /// Registered background scripts `(id, source)`, synced from `ExtState`
    /// by the engine before page/eval execution.
    pub background_scripts: Vec<(String, String)>,
    /// Isolated persistent realms for extension content scripts, keyed by
    /// `ContentScript.id`. Cleared when a new document is loaded.
    pub content_realms: Vec<ContentRealm>,
    /// Async chrome.runtime.sendMessage forwards waiting for a background
    /// listener response: `(token, content-script id, callback id)`.
    pub pending_ext_forwards: Vec<(u32, String, u32)>,
    pub next_ext_forward_token: u32,
}

impl Default for JsHost {
    fn default() -> Self {
        JsHost {
            logs: Vec::new(),
            alerts: Vec::new(),
            navigations: Vec::new(),
            submissions: Vec::new(),
            storage: HashMap::new(),
            cookies: Vec::new(),
            storage_meta: HashMap::new(),
            storage_clock: 0,
            storage_fingerprints: HashMap::new(),
            storage_quota_bytes: DEFAULT_STORAGE_QUOTA_BYTES,
            storage_protected: HashSet::new(),
            incognito: false,
            incognito_storage: HashMap::new(),
            incognito_storage_meta: HashMap::new(),
            incognito_storage_fingerprints: HashMap::new(),
            incognito_cookies: Vec::new(),
            normal_storage: HashMap::new(),
            normal_storage_meta: HashMap::new(),
            normal_storage_fingerprints: HashMap::new(),
            normal_cookies: Vec::new(),
            pending_requests: Vec::new(),
            dispatched_requests: Vec::new(),
            next_request_id: 0,
            dynamic_assets: Vec::new(),
            dynamic_resolutions: Vec::new(),
            next_dynamic_asset_id: 1,
            ws_connect_requests: Vec::new(),
            ws_outgoing: Vec::new(),
            next_ws_id: 0,
            sse_connect_requests: Vec::new(),
            sse_closes: Vec::new(),
            next_sse_id: 0,
            worker_requests: Vec::new(),
            worker_posts: Vec::new(),
            worker_closes: Vec::new(),
            next_worker_id: 0,
            sw_registrations: Vec::new(),
            next_sw_id: 0,
            mse_requests: Vec::new(),
            mse_chunks: Vec::new(),
            next_mse_id: 0,
            eme_requests: Vec::new(),
            next_eme_id: 0,
            timer_poll: None,
            last_error: None,
            boa_realm: None,
            modules: HashMap::new(),
            web_storage: String::new(),
            import_map: String::new(),
            sw_persistent: Vec::new(),
            background_scripts: Vec::new(),
            content_realms: Vec::new(),
            pending_ext_forwards: Vec::new(),
            next_ext_forward_token: 1,
        }
    }
}

impl JsHost {
    fn invalidate_timer_poll(&mut self) {
        self.timer_poll = None;
    }

    /// Drops page globals/listeners when a new document is loaded, while
    /// keeping localStorage, cookies and other browser-session state.
    pub fn reset_realm(&mut self) {
        self.boa_realm = None;
        self.content_realms.clear();
        self.pending_ext_forwards.clear();
        self.next_ext_forward_token = 1;
        self.pending_requests.clear();
        self.dispatched_requests.clear();
        self.dynamic_assets.clear();
        self.dynamic_resolutions.clear();
        self.next_dynamic_asset_id = 1;
        self.ws_connect_requests.clear();
        self.ws_outgoing.clear();
        self.next_ws_id = 0;
        self.sse_connect_requests.clear();
        self.sse_closes.clear();
        self.next_sse_id = 0;
        self.worker_requests.clear();
        self.worker_posts.clear();
        self.worker_closes.clear();
        self.next_worker_id = 0;
        self.sw_registrations.clear();
        self.next_sw_id = 0;
        self.mse_requests.clear();
        self.mse_chunks.clear();
        self.next_mse_id = 0;
        self.eme_requests.clear();
        self.next_eme_id = 0;
        self.timer_poll = None;
    }

    /// Returns the persisted IndexedDB + Cache API JSON snapshot.
    pub fn web_storage_json(&self) -> String {
        if self.web_storage.trim().is_empty() {
            "{\"version\":1,\"indexedDB\":{},\"caches\":{}}".to_string()
        } else {
            self.web_storage.clone()
        }
    }

    /// Replaces the persisted web-storage snapshot and drops the live Boa
    /// realm so the next script execution hydrates the imported state.
    pub fn load_web_storage(&mut self, json: &str) {
        self.web_storage = if json.trim().is_empty() {
            String::new()
        } else {
            json.to_string()
        };
        self.boa_realm = None;
    }

    /// Sets the import map JSON used by the module loader.
    pub fn set_import_map(&mut self, json: &str) {
        self.import_map = json.to_string();
    }

    /// Registers source for a Service Worker / Worker script URL.
    pub fn register_script_source(&mut self, url: &str, source: &str) {
        self.modules.insert(url.to_string(), source.to_string());
    }

    /// Milliseconds until the earliest queued timer in any Boa realm is due
    /// (0 when overdue).
    pub fn next_timer_ms(&mut self) -> Option<f64> {
        let mut best: Option<f64> = None;
        if let Some(realm) = self.boa_realm.as_mut() {
            if let Some(wait) = realm.next_timer_ms() {
                best = Some(match best {
                    Some(m) => m.min(wait),
                    None => wait,
                });
            }
        }
        for entry in self.content_realms.iter_mut() {
            let ContentRealmKind::Boa(realm) = &mut entry.kind;
            if let Some(wait) = realm.next_timer_ms() {
                best = Some(match best {
                    Some(m) => m.min(wait),
                    None => wait,
                });
            }
        }
        let finished = now_ms();
        self.timer_poll = best.map(|wait| (finished, wait));
        best
    }

    /// Queues a network request for the shell and returns its id.
    pub fn queue_request(
        &mut self,
        url: String,
        method: String,
        body: String,
        headers: Vec<(String, String)>,
        kind: PendingKind,
    ) -> u32 {
        if self.next_request_id == 0 {
            self.next_request_id = 1;
        }
        let id = self.next_request_id;
        self.next_request_id += 1;
        self.pending_requests.push(PendingRequest {
            id,
            url,
            method,
            body,
            headers,
            kind,
        });
        id
    }

    /// Returns dynamic script/stylesheet requests not yet dispatched to the
    /// shell and marks them dispatched (so repeated drains do not duplicate).
    pub fn drain_dynamic_assets(&mut self) -> Vec<DynamicAssetRequest> {
        let mut out = Vec::new();
        for asset in self.dynamic_assets.iter_mut() {
            if asset.dispatched || asset.resolved {
                continue;
            }
            asset.dispatched = true;
            out.push(asset.clone());
        }
        out
    }

    /// Moves newly queued requests to the dispatched list and returns them
    /// for the shell to perform. Boa's Fetch/XHR prelude normalizes outgoing
    /// header names to lowercase per spec; restore conventional `Title-Case`
    /// spelling for host/shell serialization compatibility.
    pub fn drain_requests(&mut self) -> Vec<PendingRequest> {
        for req in self.pending_requests.iter_mut() {
            for (name, _) in req.headers.iter_mut() {
                *name = canonical_header_name(name);
            }
        }
        let drained: Vec<PendingRequest> = std::mem::take(&mut self.pending_requests);
        self.dispatched_requests.extend(drained.iter().cloned());
        drained
    }

    pub fn take_request(&mut self, id: u32) -> Option<PendingRequest> {
        if let Some(pos) = self.dispatched_requests.iter().position(|r| r.id == id) {
            return Some(self.dispatched_requests.remove(pos));
        }
        if let Some(pos) = self.pending_requests.iter().position(|r| r.id == id) {
            return Some(self.pending_requests.remove(pos));
        }
        None
    }
}

impl JsHost {
    pub fn logs_json(&self) -> String {
        let mut s = String::from("[");
        for (i, l) in self.logs.iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            s.push('"');
            s.push_str(&crate::json::escape(l));
            s.push('"');
        }
        s.push(']');
        s
    }

    pub fn drain_navigations(&mut self) -> Vec<String> {
        std::mem::take(&mut self.navigations)
    }

    pub fn drain_submissions(&mut self) -> Vec<FormSubmission> {
        std::mem::take(&mut self.submissions)
    }

    /// Parses a `Set-Cookie`-style header in the context of `url` and updates
    /// the cookie jar (honouring `Path`, `Domain`, `Secure`, `HttpOnly`,
    /// `SameSite`, `Partitioned`, `Max-Age` and `Expires`). `SameSite=None`
    /// without `Secure` is rejected, as are `Partitioned` cookies without
    /// `Secure`. Script `document.cookie = ...` assignments are applied by the
    /// Boa bridge via `set_document_cookie_in_jar`.
    pub fn set_cookie(&mut self, url: &str, header: &str) {
        set_cookie_in_jar(&mut self.cookies, url, header, false);
        let evicted = self.enforce_storage_quota(self.storage_quota_bytes);
        if evicted > 0 && self.boa_realm.is_some() {
            // The live Boa realm still holds the pre-eviction storage map and
            // would overwrite the host copy on its next sync.
            self.boa_realm = None;
        }
    }

    /// Builds the `Cookie:` request header value for a URL using a same-site,
    /// top-level navigation context.
    pub fn cookie_header(&self, url: &str) -> String {
        self.request_cookie_header_with_context(url, "same-site", true, None)
    }

    /// Returns the JS-visible `document.cookie` string for `url` (hides
    /// `HttpOnly`, partitioned, expired, cross-domain, wrong-path and secure
    /// cookies on non-https URLs).
    pub fn document_cookie(&self, url: &str) -> String {
        document_cookie_value(&self.cookies, url)
    }

    /// Builds the `Cookie:` request header for a same-site request.
    pub fn request_cookie_header(&self, url: &str) -> String {
        self.request_cookie_header_with_context(url, "same-site", true, None)
    }

    /// Builds the `Cookie:` request header for a URL with a SameSite context.
    /// `site` is `"same-site"` (default) or `"cross-site"`; `top_level`
    /// indicates a top-level navigation (required for `SameSite=Lax` cookies
    /// on cross-site requests). `SameSite=Strict` cookies are never sent on
    /// cross-site requests.
    pub fn cookie_header_ctx(&self, url: &str, site: &str, top_level: bool) -> String {
        self.request_cookie_header_with_context(url, site, top_level, None)
    }

    /// Like `cookie_header_ctx` but includes CHIPS `Partitioned` cookies when
    /// `partition_key` matches the cookie's partition key. Normal
    /// `cookie_header_ctx` calls (no partition key) never send partitioned
    /// cookies.
    pub fn cookie_header_partitioned(
        &self,
        url: &str,
        site: &str,
        top_level: bool,
        partition_key: Option<&str>,
    ) -> String {
        self.request_cookie_header_with_context(url, site, top_level, partition_key)
    }

    fn request_cookie_header_with_context(
        &self,
        url: &str,
        site: &str,
        top_level: bool,
        partition_key: Option<&str>,
    ) -> String {
        let (scheme, host, req_path) = url_scheme_host_path(url);
        if host.is_empty() {
            return String::new();
        }
        let host = host.to_ascii_lowercase();
        let now = unix_now();
        let cross_site = matches!(
            site.trim().to_ascii_lowercase().as_str(),
            "cross-site" | "cross_site" | "crosssite" | "cross"
        );
        let mut out: Vec<String> = Vec::new();
        for c in &self.cookies {
            if !cookie_matches_url(c, &scheme, &host, &req_path, now) {
                continue;
            }
            if !partitioned_cookie_matches(c, partition_key) {
                continue;
            }
            if !same_site_allows(c, cross_site, top_level) {
                continue;
            }
            out.push(format!("{}={}", c.name, c.value));
        }
        out.join("; ")
    }

    /// Serializes the jar as newline-separated TSV lines for shell persistence.
    /// Columns 0..5 keep the legacy format
    /// (`name, value, domain, path, secure, expires`); newer fields follow
    /// (`httpOnly, sameSite, partitioned, partitionKey, hostOnly`).
    pub fn cookie_lines(&self) -> String {
        // Incognito cookies are ephemeral and must never be serialized for
        // shell persistence.
        if self.incognito {
            return String::new();
        }
        let now = unix_now();
        let mut lines: Vec<String> = Vec::new();
        for c in &self.cookies {
            if c.expires.map(|e| e <= now).unwrap_or(false) {
                continue;
            }
            let expires = c
                .expires
                .map(|e| format!("{e:.0}"))
                .unwrap_or_default();
            lines.push(format!(
                "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
                c.name,
                c.value,
                c.domain,
                c.path,
                if c.secure { "1" } else { "0" },
                expires,
                if c.http_only { "1" } else { "0" },
                c.same_site,
                if c.partitioned { "1" } else { "0" },
                c.partition_key.as_deref().unwrap_or(""),
                if c.host_only { "1" } else { "0" }
            ));
        }
        lines.join("\n")
    }

    /// Imports one line produced by `cookie_lines` (including legacy lines
    /// without the extended columns).
    pub fn load_cookie_line(&mut self, line: &str) {
        let cols: Vec<&str> = line.split('\t').collect();
        if cols.len() < 5 || cols[0].is_empty() {
            return;
        }
        let secure = cols[4] == "1";
        let expires = cols.get(5).and_then(|s| s.trim().parse::<f64>().ok());
        let http_only = cols.get(6).map(|s| s.trim() == "1").unwrap_or(false);
        let same_site = cols
            .get(7)
            .and_then(|s| normalize_same_site(s))
            .unwrap_or_else(|| "Lax".to_string());
        let partitioned = cols.get(8).map(|s| s.trim() == "1").unwrap_or(false);
        let partition_key = cols
            .get(9)
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string());
        let host_only = cols.get(10).map(|s| s.trim() == "1").unwrap_or(true);
        let cookie = HostCookie {
            name: cols[0].to_string(),
            value: cols[1].to_string(),
            domain: cols[2].to_ascii_lowercase(),
            path: if cols[3].is_empty() { "/".into() } else { cols[3].to_string() },
            secure,
            expires,
            http_only,
            same_site,
            partitioned,
            partition_key,
            host_only,
        };
        self.cookies.retain(|c| {
            !(c.name == cookie.name && c.domain == cookie.domain && c.path == cookie.path)
        });
        self.cookies.push(cookie);
        let evicted = self.enforce_storage_quota(self.storage_quota_bytes);
        if evicted > 0 && self.boa_realm.is_some() {
            self.boa_realm = None;
        }
    }

    /// JSON array describing all live cookies and their security attributes.
    pub fn cookie_details_json(&self) -> String {
        let now = unix_now();
        let mut out = String::from("[");
        let mut first = true;
        for c in &self.cookies {
            if c.expires.map(|e| e <= now).unwrap_or(false) {
                continue;
            }
            if !first {
                out.push(',');
            }
            first = false;
            let expires = c
                .expires
                .map(|e| format!("{e:.0}"))
                .unwrap_or_default();
            out.push_str(&format!(
                "{{\"name\":\"{}\",\"value\":\"{}\",\"domain\":\"{}\",\"path\":\"{}\",\"secure\":{},\"httpOnly\":{},\"sameSite\":\"{}\",\"partitioned\":{},\"partitionKey\":{},\"hostOnly\":{},\"expires\":{}}}",
                crate::json::escape(&c.name),
                crate::json::escape(&c.value),
                crate::json::escape(&c.domain),
                crate::json::escape(&c.path),
                c.secure,
                c.http_only,
                crate::json::escape(&c.same_site),
                c.partitioned,
                match c.partition_key.as_deref() {
                    Some(k) if !k.is_empty() => format!("\"{}\"", crate::json::escape(k)),
                    _ => "null".to_string(),
                },
                c.host_only,
                if expires.is_empty() { "null".to_string() } else { expires }
            ));
        }
        out.push(']');
        out
    }
}

// ---------------------------------------------------------------------------
// Storage quota, LRU eviction and incognito isolation
// ---------------------------------------------------------------------------

fn storage_fingerprint(key: &str, value: &str) -> u64 {
    // FNV-1a 64-bit; cheap and deterministic, used only to notice value changes
    // between reconciliations.
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in key
        .as_bytes()
        .iter()
        .chain(std::iter::once(&0u8))
        .chain(value.as_bytes())
    {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

impl JsHost {
    /// Approximate byte cost of one localStorage entry: UTF-8 key + value.
    pub fn storage_entry_bytes(key: &str, value: &str) -> usize {
        key.len() + value.len()
    }

    /// Approximate UTF-8 bytes held by the active localStorage namespace.
    pub fn storage_bytes(&self) -> usize {
        self.storage
            .iter()
            .map(|(k, v)| Self::storage_entry_bytes(k, v))
            .sum()
    }

    /// Alias for [`JsHost::storage_bytes`].
    pub fn local_storage_bytes(&self) -> usize {
        self.storage_bytes()
    }

    /// Approximate UTF-8 bytes held by the active cookie jar (name + value).
    pub fn cookie_usage_bytes(&self) -> usize {
        self.cookies
            .iter()
            .map(|c| c.name.len() + c.value.len())
            .sum()
    }

    /// Total tracked usage: active localStorage + active cookies.
    pub fn storage_usage_bytes(&self) -> usize {
        self.storage_bytes() + self.cookie_usage_bytes()
    }

    fn next_storage_tick(&mut self) -> u64 {
        self.storage_clock = self.storage_clock.wrapping_add(1);
        if self.storage_clock == 0 {
            self.storage_clock = 1;
        }
        self.storage_clock
    }

    /// Marks `key` as most-recently-used if it currently exists.
    pub fn touch_storage_key(&mut self, key: &str) -> bool {
        if !self.storage.contains_key(key) {
            self.storage_meta.remove(key);
            self.storage_fingerprints.remove(key);
            return false;
        }
        let tick = self.next_storage_tick();
        self.storage_meta.insert(key.to_string(), tick);
        if let Some(value) = self.storage.get(key) {
            let fp = storage_fingerprint(key, value);
            self.storage_fingerprints.insert(key.to_string(), fp);
        }
        true
    }

    /// Reads a localStorage value and refreshes its LRU timestamp.
    pub fn get_storage_item(&mut self, key: &str) -> Option<String> {
        let value = self.storage.get(key).cloned();
        if value.is_some() {
            self.touch_storage_key(key);
        }
        value
    }

    /// Protects or unprotects a key from automatic LRU eviction.
    pub fn protect_storage_key(&mut self, key: &str, protected: bool) {
        if protected {
            self.storage_protected.insert(key.to_string());
        } else {
            self.storage_protected.remove(key);
        }
    }

    pub fn is_storage_key_protected(&self, key: &str) -> bool {
        self.storage_protected.contains(key)
    }

    /// Least-recently-used evictable key (skips protected keys and `exclude`).
    fn lru_storage_key(&self, exclude: Option<&str>) -> Option<String> {
        let mut best: Option<(u64, &str)> = None;
        for key in self.storage.keys() {
            if Some(key.as_str()) == exclude || self.storage_protected.contains(key) {
                continue;
            }
            let tick = self.storage_meta.get(key).copied().unwrap_or(0);
            match best {
                None => best = Some((tick, key.as_str())),
                Some((best_tick, best_key)) => {
                    if tick < best_tick || (tick == best_tick && key.as_str() < best_key) {
                        best = Some((tick, key.as_str()));
                    }
                }
            }
        }
        best.map(|(_, key)| key.to_string())
    }

    fn remove_storage_entry_raw(&mut self, key: &str) -> bool {
        let removed = self.storage.remove(key).is_some();
        self.storage_meta.remove(key);
        self.storage_fingerprints.remove(key);
        removed
    }

    /// Removes an entry from the active namespace and updates metadata.
    pub fn remove_storage_item(&mut self, key: &str) -> bool {
        let removed = self.remove_storage_entry_raw(key);
        if removed && self.boa_realm.is_some() {
            self.boa_realm = None;
        }
        removed
    }

    /// Clears the active localStorage namespace and its LRU metadata.
    pub fn clear_storage(&mut self) {
        self.storage.clear();
        self.storage_meta.clear();
        self.storage_fingerprints.clear();
        if self.boa_realm.is_some() {
            self.boa_realm = None;
        }
    }

    /// Evicts the least-recently-used non-protected entries until tracked
    /// usage (localStorage + cookies) is at or below `target_bytes`.
    pub fn storage_evict_to(&mut self, target_bytes: usize) -> usize {
        let mut removed = 0;
        while self.storage_usage_bytes() > target_bytes {
            let Some(key) = self.lru_storage_key(None) else {
                break;
            };
            if self.remove_storage_entry_raw(&key) {
                removed += 1;
            }
        }
        if removed > 0 && self.boa_realm.is_some() {
            self.boa_realm = None;
        }
        removed
    }

    fn enforce_storage_quota(&mut self, quota: usize) -> usize {
        let mut removed = 0;
        while self.storage_usage_bytes() > quota {
            let Some(key) = self.lru_storage_key(None) else {
                break;
            };
            if self.remove_storage_entry_raw(&key) {
                removed += 1;
            }
        }
        removed
    }

    /// Writes `key = value` while enforcing `quota` bytes for active
    /// localStorage + cookies. Existing least-recently-used non-protected
    /// entries are evicted to make room. Returns `false` (leaving previous
    /// state untouched) when the write still cannot fit. Protected keys are
    /// never evicted and may exceed the quota.
    pub fn set_storage_item(&mut self, key: &str, value: &str, quota: usize) -> bool {
        let protected = self.storage_protected.contains(key);
        let prev_value = self.storage.get(key).cloned();
        let prev_meta = self.storage_meta.get(key).copied();
        let prev_fp = self.storage_fingerprints.get(key).copied();

        let new_entry_bytes = Self::storage_entry_bytes(key, value);
        let old_entry_bytes = prev_value
            .as_deref()
            .map(|v| Self::storage_entry_bytes(key, v))
            .unwrap_or(0);
        let base_without_key = self.storage_usage_bytes().saturating_sub(old_entry_bytes);
        let required = base_without_key + new_entry_bytes;

        if !protected && required > quota {
            // Check whether evicting other non-protected LRU entries can make
            // room before mutating anything.
            let mut candidates: Vec<(u64, String)> = self
                .storage
                .iter()
                .filter(|(k, _)| k.as_str() != key && !self.storage_protected.contains(*k))
                .map(|(k, _)| {
                    (self.storage_meta.get(k).copied().unwrap_or(0), k.clone())
                })
                .collect();
            candidates.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
            let mut projected = required;
            for (_, k) in candidates {
                let bytes = self
                    .storage
                    .get(&k)
                    .map(|v| Self::storage_entry_bytes(&k, v))
                    .unwrap_or(0);
                projected = projected.saturating_sub(bytes);
                if projected <= quota {
                    break;
                }
            }
            if projected > quota {
                return false;
            }
        }

        self.storage.insert(key.to_string(), value.to_string());
        let tick = self.next_storage_tick();
        self.storage_meta.insert(key.to_string(), tick);
        self.storage_fingerprints
            .insert(key.to_string(), storage_fingerprint(key, value));
        let evicted = self.enforce_storage_quota(quota);
        if !protected && self.storage_usage_bytes() > quota {
            // Roll back to the previous state.
            match prev_value {
                Some(v) => {
                    self.storage.insert(key.to_string(), v);
                }
                None => {
                    self.storage.remove(key);
                }
            }
            match prev_meta {
                Some(t) => {
                    self.storage_meta.insert(key.to_string(), t);
                }
                None => {
                    self.storage_meta.remove(key);
                }
            }
            match prev_fp {
                Some(fp) => {
                    self.storage_fingerprints.insert(key.to_string(), fp);
                }
                None => {
                    self.storage_fingerprints.remove(key);
                }
            }
            return false;
        }
        if evicted > 0 && self.boa_realm.is_some() {
            self.boa_realm = None;
        }
        true
    }

    /// Sets using the host's configured `storage_quota_bytes`.
    pub fn try_set_storage_item(&mut self, key: &str, value: &str) -> bool {
        let quota = self.storage_quota_bytes;
        self.set_storage_item(key, value, quota)
    }

    /// Updates the configured quota and immediately evicts LRU entries down
    /// to the new limit. Returns the number of evicted entries.
    pub fn set_storage_quota(&mut self, bytes: usize) -> usize {
        self.storage_quota_bytes = bytes;
        let evicted = self.reconcile_storage_quota();
        if evicted > 0 {
            self.boa_realm = None;
        }
        evicted
    }

    /// Reconciles metadata with direct mutations of `storage` (lightweight
    /// interpreter, Boa sync, FFI), updates LRU ticks for new/changed keys,
    /// prunes removed keys and enforces the current quota.
    pub fn reconcile_storage_quota(&mut self) -> usize {
        let mut changed: Vec<(String, u64)> = Vec::new();
        let mut seen: HashSet<String> = HashSet::with_capacity(self.storage.len());
        for (key, value) in self.storage.iter() {
            seen.insert(key.clone());
            let fp = storage_fingerprint(key, value);
            let is_changed = self.storage_fingerprints.get(key).copied() != Some(fp);
            if is_changed || !self.storage_meta.contains_key(key) {
                changed.push((key.clone(), fp));
            }
        }
        changed.sort_by(|a, b| a.0.cmp(&b.0));
        for (key, fp) in changed {
            let tick = self.next_storage_tick();
            self.storage_meta.insert(key.clone(), tick);
            self.storage_fingerprints.insert(key, fp);
        }
        self.storage_meta.retain(|k, _| seen.contains(k));
        self.storage_fingerprints.retain(|k, _| seen.contains(k));
        let evicted = self.enforce_storage_quota(self.storage_quota_bytes);
        if evicted > 0 && self.boa_realm.is_some() {
            self.boa_realm = None;
        }
        evicted
    }

    /// Oldest (least-recently-used) key in the active namespace.
    pub fn oldest_storage_key(&self) -> Option<String> {
        let mut best: Option<(u64, &str)> = None;
        for key in self.storage.keys() {
            let tick = self.storage_meta.get(key).copied().unwrap_or(0);
            match best {
                None => best = Some((tick, key.as_str())),
                Some((best_tick, best_key)) => {
                    if tick < best_tick || (tick == best_tick && key.as_str() < best_key) {
                        best = Some((tick, key.as_str()));
                    }
                }
            }
        }
        best.map(|(_, key)| key.to_string())
    }

    /// JSON snapshot of quota usage for UI / debugging.
    pub fn storage_usage_json(&self) -> String {
        let storage_bytes = self.storage_bytes();
        let cookie_bytes = self.cookie_usage_bytes();
        let total = storage_bytes + cookie_bytes;
        let oldest = match self.oldest_storage_key() {
            Some(k) => format!("\"{}\"", crate::json::escape(&k)),
            None => "null".to_string(),
        };
        let mut keys: Vec<(&String, &String)> = self.storage.iter().collect();
        keys.sort_by(|a, b| a.0.cmp(b.0));
        let key_items: Vec<String> = keys
            .iter()
            .map(|(k, v)| {
                let bytes = Self::storage_entry_bytes(k, v);
                let last_used = self.storage_meta.get(*k).copied().unwrap_or(0);
                format!(
                    "{{\"key\":\"{}\",\"bytes\":{},\"lastUsed\":{}}}",
                    crate::json::escape(k),
                    bytes,
                    last_used
                )
            })
            .collect();
        format!(
            "{{\"entries\":{},\"bytes\":{},\"quotaBytes\":{},\"oldestKey\":{},\"localStorageBytes\":{},\"storageBytes\":{},\"cookieBytes\":{},\"incognito\":{},\"keys\":[{}]}}",
            self.storage.len(),
            total,
            self.storage_quota_bytes,
            oldest,
            storage_bytes,
            storage_bytes,
            cookie_bytes,
            self.incognito,
            key_items.join(",")
        )
    }

    /// Enables/disables engine-level incognito isolation. Toggling swaps the
    /// active storage/cookie namespaces with the saved normal/incognito ones;
    /// nothing is copied or leaked between them.
    pub fn set_incognito(&mut self, enabled: bool) {
        if enabled == self.incognito {
            return;
        }
        if enabled {
            self.normal_storage = std::mem::take(&mut self.storage);
            self.normal_storage_meta = std::mem::take(&mut self.storage_meta);
            self.normal_storage_fingerprints =
                std::mem::take(&mut self.storage_fingerprints);
            self.normal_cookies = std::mem::take(&mut self.cookies);
            self.storage = std::mem::take(&mut self.incognito_storage);
            self.storage_meta = std::mem::take(&mut self.incognito_storage_meta);
            self.storage_fingerprints =
                std::mem::take(&mut self.incognito_storage_fingerprints);
            self.cookies = std::mem::take(&mut self.incognito_cookies);
            self.incognito = true;
        } else {
            self.incognito_storage = std::mem::take(&mut self.storage);
            self.incognito_storage_meta = std::mem::take(&mut self.storage_meta);
            self.incognito_storage_fingerprints =
                std::mem::take(&mut self.storage_fingerprints);
            self.incognito_cookies = std::mem::take(&mut self.cookies);
            self.storage = std::mem::take(&mut self.normal_storage);
            self.storage_meta = std::mem::take(&mut self.normal_storage_meta);
            self.storage_fingerprints =
                std::mem::take(&mut self.normal_storage_fingerprints);
            self.cookies = std::mem::take(&mut self.normal_cookies);
            self.incognito = false;
        }
        // A live Boa realm still carries the old namespace's storage/cookies;
        // drop it so the next script run starts from the active namespace.
        self.boa_realm = None;
        self.reconcile_storage_quota();
    }

    pub fn is_incognito(&self) -> bool {
        self.incognito
    }

    /// Clears ephemeral incognito storage and cookies without touching normal
    /// state. Leaves the `incognito` flag unchanged.
    pub fn reset_incognito(&mut self) {
        if self.incognito {
            self.storage.clear();
            self.storage_meta.clear();
            self.storage_fingerprints.clear();
            self.cookies.clear();
            self.boa_realm = None;
        } else {
            self.incognito_storage.clear();
            self.incognito_storage_meta.clear();
            self.incognito_storage_fingerprints.clear();
            self.incognito_cookies.clear();
        }
    }

    /// Clears the active cookie jar (normal or incognito depending on mode).
    pub fn clear_active_cookies(&mut self) {
        self.cookies.clear();
    }

    /// Removes cookies with `name` from the active jar.
    pub fn remove_active_cookie(&mut self, name: &str) {
        self.cookies.retain(|c| c.name != name);
    }
}

/// Normalizes a `SameSite` attribute value to `None`, `Lax` or `Strict`.
fn normalize_same_site(raw: &str) -> Option<String> {
    match raw.trim().trim_matches('"').to_ascii_lowercase().as_str() {
        "none" => Some("None".to_string()),
        "lax" => Some("Lax".to_string()),
        "strict" => Some("Strict".to_string()),
        _ => None,
    }
}

/// Applies a `document.cookie = ...` assignment to a cookie jar. Scripts
/// cannot create `HttpOnly` cookies (the attribute is ignored) and cannot
/// overwrite or delete existing `HttpOnly` cookies.
pub(crate) fn set_document_cookie_in_jar(cookies: &mut Vec<HostCookie>, url: &str, header: &str) {
    set_cookie_in_jar(cookies, url, header, true);
}

fn set_cookie_in_jar(
    cookies: &mut Vec<HostCookie>,
    url: &str,
    header: &str,
    from_script: bool,
) {
    let (scheme, host, req_path) = url_scheme_host_path(url);
    if host.is_empty() {
        return;
    }
    let now = unix_now();
    let mut parts = header.split(';');
    let first = parts.next().unwrap_or("").trim();
    let Some((name, raw_value)) = first.split_once('=') else {
        return;
    };
    let name = name.trim().to_string();
    if name.is_empty() {
        return;
    }
    let value = raw_value.trim().to_string();
    let mut path = default_cookie_path(&req_path);
    let mut domain = host.clone();
    let mut host_only = true;
    let mut secure = false;
    let mut http_only = false;
    let mut same_site = "Lax".to_string();
    let mut partitioned = false;
    let mut partition_key: Option<String> = None;
    let mut max_age: Option<i64> = None;
    let mut expires_attr: Option<f64> = None;
    for attr in parts {
        let attr = attr.trim();
        if attr.is_empty() {
            continue;
        }
        let (k, v) = match attr.split_once('=') {
            Some((k, v)) => (k.trim().to_ascii_lowercase(), v.trim().to_string()),
            None => (attr.to_ascii_lowercase(), String::new()),
        };
        match k.as_str() {
            "path" if v.starts_with('/') => path = v,
            "domain" => {
                let d = v
                    .trim()
                    .trim_matches('"')
                    .trim_start_matches('.')
                    .to_ascii_lowercase();
                if !d.is_empty() {
                    // Reject foreign domains and bare single-label suffixes
                    // unless they exactly equal the request host.
                    if !cookie_domain_matches(&host, &d) || (!d.contains('.') && d != host) {
                        return;
                    }
                    domain = d;
                    host_only = false;
                }
            }
            "secure" => secure = true,
            "httponly" => {
                // Real browsers ignore the HttpOnly attribute in
                // document.cookie assignments.
                if !from_script {
                    http_only = true;
                }
            }
            "samesite" => {
                if let Some(s) = normalize_same_site(&v) {
                    same_site = s;
                }
            }
            "partitioned" => partitioned = true,
            "partition_key" => {
                let pk = v.trim();
                if !pk.is_empty() {
                    partition_key = Some(pk.to_string());
                    partitioned = true;
                }
            }
            "max-age" => {
                if let Ok(secs) = v.trim().parse::<i64>() {
                    max_age = Some(secs);
                }
            }
            "expires" => {
                if let Some(t) = parse_cookie_date(&v) {
                    expires_attr = Some(t);
                }
            }
            _ => {}
        }
    }
    // Secure cookies may only be set from https documents.
    if secure && scheme != "https" {
        return;
    }
    // Modern browser rules: SameSite=None requires Secure, and CHIPS
    // partitioned cookies require Secure.
    if (same_site == "None" && !secure) || (partitioned && !secure) {
        return;
    }
    let expired = match max_age {
        Some(secs) if secs <= 0 => true,
        Some(_) => false,
        None => expires_attr.map(|e| e <= now).unwrap_or(false),
    };
    let expires = match max_age {
        Some(secs) if secs > 0 => Some(now + secs as f64),
        Some(_) => None,
        None => expires_attr,
    };
    let key_matches = |c: &HostCookie| {
        c.name == name && c.domain == domain && c.path == path
    };
    if from_script && cookies.iter().any(|c| key_matches(c) && c.http_only) {
        // Script assignments must not overwrite (or delete) HttpOnly cookies.
        return;
    }
    cookies.retain(|c| !key_matches(c));
    if expired || expires.map(|e| e <= now).unwrap_or(false) {
        return;
    }
    cookies.push(HostCookie {
        name,
        value,
        domain,
        path,
        secure,
        expires,
        http_only,
        same_site,
        partitioned,
        partition_key,
        host_only,
    });
}

fn cookie_domain_matches_host(c: &HostCookie, host: &str) -> bool {
    if c.host_only {
        host.eq_ignore_ascii_case(&c.domain)
    } else {
        cookie_domain_matches(host, &c.domain)
    }
}

fn cookie_matches_url(
    c: &HostCookie,
    scheme: &str,
    host: &str,
    req_path: &str,
    now: f64,
) -> bool {
    if c.expires.map(|e| e <= now).unwrap_or(false) {
        return false;
    }
    if c.secure && scheme != "https" {
        return false;
    }
    if !cookie_domain_matches_host(c, host) {
        return false;
    }
    if !cookie_path_matches(req_path, &c.path) {
        return false;
    }
    true
}

fn partitioned_cookie_matches(c: &HostCookie, partition_key: Option<&str>) -> bool {
    if !c.partitioned {
        return true;
    }
    let Some(key) = partition_key else {
        return false;
    };
    if key.is_empty() {
        return false;
    }
    match c.partition_key.as_deref() {
        Some(k) if !k.is_empty() => k == key,
        _ => true,
    }
}

fn same_site_allows(c: &HostCookie, cross_site: bool, top_level: bool) -> bool {
    match c.same_site.to_ascii_lowercase().as_str() {
        "strict" => !cross_site,
        // SameSite=None is only valid with Secure (enforced on set, and
        // defensively checked here for loaded/legacy jars).
        "none" => c.secure,
        // Lax (the default): same-site requests always, cross-site only for
        // top-level navigations.
        _ => !cross_site || top_level,
    }
}

/// Returns the `document.cookie` string for a cookie jar at `url`. Hides
/// `HttpOnly`, partitioned, expired, mismatched and non-secure (on http)
/// cookies.
pub(crate) fn document_cookie_value(cookies: &[HostCookie], url: &str) -> String {
    let (scheme, host, req_path) = url_scheme_host_path(url);
    if host.is_empty() {
        return String::new();
    }
    let host = host.to_ascii_lowercase();
    let now = unix_now();
    let mut out: Vec<String> = Vec::new();
    for c in cookies {
        if !c.is_script_visible() {
            continue;
        }
        if !cookie_matches_url(c, &scheme, &host, &req_path, now) {
            continue;
        }
        out.push(format!("{}={}", c.name, c.value));
    }
    out.join("; ")
}

pub fn now_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64() * 1000.0)
        .unwrap_or(0.0)
}

fn unix_now() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn url_scheme_host_path(url: &str) -> (String, String, String) {
    let (scheme, rest) = url.split_once("://").unwrap_or(("https", url));
    let (authority, path_and_more) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    let authority = authority.rsplit('@').next().unwrap_or(authority);
    let host_port = authority;
    let host = match host_port.rsplit_once(':') {
        Some((h, p)) if p.chars().all(|c| c.is_ascii_digit()) => h,
        _ => host_port,
    };
    let path = match path_and_more.find(|c| c == '?' || c == '#') {
        Some(i) => &path_and_more[..i],
        None => path_and_more,
    };
    (
        scheme.to_ascii_lowercase(),
        host.to_ascii_lowercase(),
        if path.is_empty() { "/".into() } else { path.to_string() },
    )
}

fn default_cookie_path(req_path: &str) -> String {
    if !req_path.starts_with('/') {
        return "/".into();
    }
    match req_path.rfind('/') {
        Some(0) | None => "/".into(),
        Some(i) => req_path[..i].to_string(),
    }
}

fn cookie_domain_matches(host: &str, domain: &str) -> bool {
    let domain = domain.trim_start_matches('.').to_ascii_lowercase();
    if domain.is_empty() {
        return false;
    }
    host == domain || host.ends_with(&format!(".{domain}"))
}

fn cookie_path_matches(req_path: &str, cookie_path: &str) -> bool {
    if cookie_path.is_empty() || cookie_path == "/" {
        return true;
    }
    if req_path == cookie_path {
        return true;
    }
    if let Some(rest) = req_path.strip_prefix(cookie_path) {
        return cookie_path.ends_with('/') || rest.starts_with('/');
    }
    false
}

/// Parses common HTTP cookie date formats (RFC 1123 / RFC 850 / asctime)
/// into Unix seconds.
fn parse_cookie_date(raw: &str) -> Option<f64> {
    let cleaned = raw.replace(',', " ");
    let tokens: Vec<&str> = cleaned.split_whitespace().collect();
    if tokens.len() < 4 {
        return None;
    }
    const MONTHS: [&str; 12] = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ];
    let month = tokens.iter().position(|t| {
        let tl = t.to_ascii_lowercase();
        MONTHS.iter().any(|m| tl.starts_with(m))
    })?;
    let month_num = month as i64 + 1;
    let day_idx = if month > 0 { month - 1 } else { 1 };
    let day: i64 = tokens.get(day_idx)?.parse().ok()?;
    let time_idx = tokens.iter().position(|t| t.contains(':'))?;
    let year_idx = (0..tokens.len())
        .rev()
        .find(|&i| i != time_idx && tokens[i].chars().all(|c| c.is_ascii_digit()) && tokens[i].len() >= 2 && tokens[i].len() <= 4)?;
    let mut year: i64 = tokens[year_idx].parse().ok()?;
    if year < 70 {
        year += 2000;
    } else if year < 100 {
        year += 1900;
    }
    let time_parts: Vec<&str> = tokens[time_idx].split(':').collect();
    let hour: i64 = time_parts.first().and_then(|s| s.parse().ok()).unwrap_or(0);
    let minute: i64 = time_parts.get(1).and_then(|s| s.parse().ok()).unwrap_or(0);
    let second: i64 = time_parts.get(2).and_then(|s| s.parse().ok()).unwrap_or(0);
    let days = days_from_civil(year, month_num, day);
    Some((days * 86_400 + hour * 3600 + minute * 60 + second) as f64)
}

/// Days since 1970-01-01 for a proleptic Gregorian date.
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Cheap precheck for whitespace/comment-only scripts. Skipping these avoids
/// constructing a full Boa realm for trivial or boilerplate inline scripts.
/// Any unclosed block comment counts as executable code so Boa still reports
/// the syntax error instead of silently dropping it.
pub(crate) fn script_has_executable_code(src: &str) -> bool {
    let bytes = src.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let c = bytes[i];
        if c.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if c == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
            continue;
        }
        if c == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            match src[i + 2..].find("*/") {
                Some(end) => {
                    i += 2 + end + 2;
                    continue;
                }
                None => return true,
            }
        }
        // An HTML-style close comment at the start of a line is ignored by
        // classic scripts; treat the two marker forms as comments as well.
        if c == b'<' && src[i..].starts_with("<!--") {
            i += 4;
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
            continue;
        }
        if c == b'-' && src[i..].starts_with("-->") {
            i += 3;
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
            continue;
        }
        return true;
    }
    false
}

fn ensure_page_boa_realm(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
) -> Result<(), String> {
    if host.boa_realm.is_some() {
        return Ok(());
    }
    let realm = boa_runtime::create_page_realm(doc, url, host)?;
    host.boa_realm = Some(Box::new(realm));
    Ok(())
}

fn run_page_boa_script(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    src: &str,
    current_script: Option<usize>,
) -> Result<String, String> {
    // Validate syntax before constructing a full browser realm when this is
    // the first modern script. Malformed scripts then fail without paying the
    // prelude/realm construction cost (important for hostile/fuzz inputs).
    if host.boa_realm.is_none() && host.background_scripts.is_empty() {
        boa_runtime::check_script_syntax(src)?;
    }
    ensure_page_boa_realm(doc.clone(), url, host)?;
    let mut realm = host.boa_realm.take().unwrap();
    realm.sync_state_from_host(host);
    host.invalidate_timer_poll();
    let result = if current_script.is_some() {
        realm.eval_script_at(src, current_script)
    } else {
        realm.eval_script(src)
    };
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    pump_ext_forward_replies(doc, url, host);
    result
}

fn create_content_boa_realm(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &JsHost,
    id: &str,
) -> Result<Box<boa_runtime::BoaRealm>, String> {
    let modules = host.modules.clone();
    let storage = host.storage.clone();
    let cookies = host.cookies.clone();
    let realm = boa_runtime::BoaRealm::new_extension(
        doc,
        url,
        &storage,
        host.next_request_id,
        host.next_ws_id,
        modules,
        &cookies,
        &host.web_storage,
        &host.import_map,
        &host.sw_persistent,
        id,
    )?;
    Ok(Box::new(realm))
}

enum ForwardOutcome {
    Response(String),
    Pending,
    None,
    Error(String),
}

fn deliver_forward_to_page_background(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    content_id: &str,
    cid: u32,
    message_json: &str,
) -> ForwardOutcome {
    if host.boa_realm.is_none() {
        if host.background_scripts.is_empty() {
            return ForwardOutcome::None;
        }
        if let Err(e) = ensure_page_boa_realm(doc, url, host) {
            return ForwardOutcome::Error(e);
        }
    }
    let Some(mut page) = host.boa_realm.take() else {
        return ForwardOutcome::None;
    };
    page.sync_state_from_host(host);
    if host.next_ext_forward_token == 0 {
        host.next_ext_forward_token = 1;
    }
    let token = host.next_ext_forward_token;
    host.next_ext_forward_token += 1;
    let out = page.deliver_ext_forward(message_json, token);
    let replies = page.take_ext_forward_replies();
    page.sync_into(host);
    host.boa_realm = Some(page);
    if let Some(e) = out.strip_prefix("error:") {
        return ForwardOutcome::Error(e.to_string());
    }
    if out == "none" {
        return ForwardOutcome::None;
    }
    if out == "pending" {
        if let Some((_, body)) = replies.into_iter().find(|(t, _)| *t == token) {
            return ForwardOutcome::Response(body);
        }
        host.pending_ext_forwards
            .push((token, content_id.to_string(), cid));
        return ForwardOutcome::Pending;
    }
    ForwardOutcome::Response(out)
}

/// Delivers any asynchronous chrome.runtime background responses captured in
/// the page realm timer/microtask callbacks back to waiting content realms.
pub(crate) fn pump_ext_forward_replies(
    _doc: Rc<RefCell<Document>>,
    _url: &str,
    host: &mut JsHost,
) {
    let replies = if let Some(page) = host.boa_realm.as_mut() {
        page.take_ext_forward_replies()
    } else {
        return;
    };
    for (token, body_json) in replies {
        let Some(pos) = host
            .pending_ext_forwards
            .iter()
            .position(|p| p.0 == token)
        else {
            continue;
        };
        let (_, content_id, cid) = host.pending_ext_forwards.remove(pos);
        let Some(idx) = host.content_realms.iter().position(|r| {
            r.id == content_id && matches!(r.kind, ContentRealmKind::Boa(_))
        }) else {
            continue;
        };
        let entry = host.content_realms.remove(idx);
        let ContentRealm {
            id,
            kind: ContentRealmKind::Boa(mut realm),
        } = entry;
        realm.sync_state_from_host(host);
        realm.deliver_ext_response(cid, true, &body_json, "");
        realm.sync_into(host);
        host.content_realms.insert(
            idx,
            ContentRealm {
                id,
                kind: ContentRealmKind::Boa(realm),
            },
        );
    }
}

fn run_content_boa(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    id: &str,
    src: &str,
    slot: usize,
    existing: Option<ContentRealm>,
) -> Result<String, String> {
    let mut realm = match existing {
        Some(ContentRealm {
            kind: ContentRealmKind::Boa(realm),
            ..
        }) => realm,
        _ => create_content_boa_realm(doc.clone(), url, host, id)?,
    };
    host.invalidate_timer_poll();
    realm.sync_state_from_host(host);
    let result = realm.eval_extension(src);
    realm.sync_into(host);
    let mut forwards = realm.take_ext_forward_out();
    let mut rounds = 0usize;
    while !forwards.is_empty() && rounds < 8 {
        rounds += 1;
        for (cid, message_json) in forwards {
            let outcome = deliver_forward_to_page_background(
                doc.clone(),
                url,
                host,
                id,
                cid,
                &message_json,
            );
            realm.sync_state_from_host(host);
            match outcome {
                ForwardOutcome::Response(body) => {
                    realm.deliver_ext_response(cid, true, &body, "");
                }
                ForwardOutcome::None => {
                    realm.deliver_ext_response(
                        cid,
                        false,
                        "null",
                        "Could not establish connection. Receiving end does not exist.",
                    );
                }
                ForwardOutcome::Error(e) => {
                    realm.deliver_ext_response(cid, false, "null", &e);
                }
                ForwardOutcome::Pending => {}
            }
        }
        realm.sync_into(host);
        forwards = realm.take_ext_forward_out();
    }
    realm.sync_state_from_host(host);
    realm.sync_into(host);
    let insert_at = slot.min(host.content_realms.len());
    host.content_realms.insert(
        insert_at,
        ContentRealm {
            id: id.to_string(),
            kind: ContentRealmKind::Boa(realm),
        },
    );
    result
}

fn run_content_script(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    id: &str,
    src: &str,
) {
    let idx = host.content_realms.iter().position(|r| r.id == id);
    let existing = idx.map(|i| host.content_realms.remove(i));
    let slot = idx.unwrap_or_else(|| host.content_realms.len());
    if let Err(e) = run_content_boa(doc, url, host, id, src, slot, existing) {
        host.last_error = Some(e);
    }
}

fn fire_ready_realms(doc: Rc<RefCell<Document>>, url: &str, host: &mut JsHost) {
    let _ = doc;
    let _ = url;
    host.invalidate_timer_poll();
    if let Some(mut realm) = host.boa_realm.take() {
        realm.fire_ready();
        realm.sync_into(host);
        host.boa_realm = Some(realm);
    }
    let mut i = 0usize;
    while i < host.content_realms.len() {
        let entry = host.content_realms.remove(i);
        let ContentRealm {
            id,
            kind: ContentRealmKind::Boa(mut realm),
        } = entry;
        realm.fire_ready();
        realm.sync_into(host);
        host.content_realms.insert(
            i,
            ContentRealm {
                id,
                kind: ContentRealmKind::Boa(realm),
            },
        );
        i += 1;
    }
}

/// Runs page scripts in the page realm and content scripts in their own
/// isolated per-script Boa realms, in the supplied execution order. Page and
/// content realms share the arena Document/storage but not JS globals.
pub fn run_scripts_with_content(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    entries: &[ScriptEntry],
) -> Vec<String> {
    if !host.background_scripts.is_empty() {
        if let Err(e) = ensure_page_boa_realm(doc.clone(), url, host) {
            host.last_error = Some(e);
        }
    }
    let mut i = 0usize;
    while i < entries.len() {
        if let Some(id) = entries[i].content_id.clone() {
            let src = entries[i].code.clone();
            if script_has_executable_code(&src) {
                run_content_script(doc.clone(), url, host, &id, &src);
            }
            i += 1;
            continue;
        }
        let mut batch: Vec<(String, Option<usize>)> = Vec::new();
        while i < entries.len() && entries[i].content_id.is_none() {
            if script_has_executable_code(&entries[i].code) {
                batch.push((entries[i].code.clone(), entries[i].current_script));
            }
            i += 1;
        }
        if batch.is_empty() {
            continue;
        }
        for (src, current_script) in batch {
            if let Err(e) =
                run_page_boa_script(doc.clone(), url, host, &src, current_script)
            {
                host.last_error = Some(e);
            }
        }
    }
    if !host.background_scripts.is_empty() && host.boa_realm.is_none() {
        if let Err(e) = ensure_page_boa_realm(doc.clone(), url, host) {
            host.last_error = Some(e);
        }
    }
    fire_ready_realms(doc, url, host);
    host.reconcile_storage_quota();
    host.drain_navigations()
}

/// Run a batch of page scripts against a shared document in one JS realm.
/// Scripts are executed in order, followed by queued timers / DOMContentLoaded
/// handlers. Errors are recorded in `host.last_error`.
pub fn run_scripts(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    scripts: &[String],
) -> Vec<String> {
    let entries: Vec<ScriptEntry> = scripts
        .iter()
        .map(|s| ScriptEntry::page(s.clone()))
        .collect();
    run_scripts_with_content(doc, url, host, &entries)
}

/// Evaluates a dynamically loaded classic/module script body in the page Boa
/// realm with `document.currentScript` associated with `element_id`.
pub fn eval_dynamic_script(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    element_id: usize,
    script_url: &str,
    module: bool,
    src: &str,
) -> Result<String, String> {
    ensure_page_boa_realm(doc.clone(), url, host)?;
    host.invalidate_timer_poll();
    let mut realm = host.boa_realm.take().unwrap();
    realm.sync_state_from_host(host);
    let result = realm.eval_dynamic_script(element_id, script_url, module, src);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    pump_ext_forward_replies(doc, url, host);
    result
}

/// Dispatches a DOM event (click / input / change / submit ...) inside the
/// persistent page realm and every isolated content-script realm. Returns
/// `true` if the default action was not prevented by any listener.
pub fn dispatch_event(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    node_id: usize,
    event_type: &str,
) -> bool {
    host.invalidate_timer_poll();
    let mut allowed = if let Some(mut realm) = host.boa_realm.take() {
        realm.sync_state_from_host(host);
        let ok = realm.dispatch_event(node_id, event_type);
        realm.sync_into(host);
        host.boa_realm = Some(realm);
        ok
    } else {
        // No page realm exists yet (no page script has run), so there are no
        // page listeners to cancel the default action.
        true
    };
    let mut i = 0usize;
    while i < host.content_realms.len() {
        let entry = host.content_realms.remove(i);
        let ContentRealm {
            id,
            kind: ContentRealmKind::Boa(mut realm),
        } = entry;
        realm.sync_state_from_host(host);
        let ok = realm.dispatch_event(node_id, event_type);
        realm.sync_into(host);
        allowed = allowed && ok;
        host.content_realms.insert(
            i,
            ContentRealm {
                id,
                kind: ContentRealmKind::Boa(realm),
            },
        );
        i += 1;
    }
    pump_ext_forward_replies(doc, url, host);
    host.reconcile_storage_quota();
    allowed
}

/// Updates a form control's `value`/`checked` state and fires `input` and
/// `change` events in the persistent realm.
pub fn set_form_value(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    node_id: usize,
    value: &str,
) -> bool {
    {
        let mut d = doc.borrow_mut();
        let tag = d.tag(node_id).unwrap_or("").to_string();
        let input_type = d.attr(node_id, "type").unwrap_or("text").to_ascii_lowercase();
        if tag == "input" && (input_type == "checkbox" || input_type == "radio") {
            if value == "true" || value == "1" || value == "checked" {
                d.set_attr(node_id, "checked", "");
                d.set_attr(node_id, "value", "on");
            } else {
                d.remove_attr(node_id, "checked");
                d.set_attr(node_id, "value", "off");
            }
        } else if tag == "select" {
            d.set_attr(node_id, "value", value);
            // Mark the matching <option> as selected.
            let opts = d.nodes.get(node_id).map(|n| n.children.clone()).unwrap_or_default();
            let mut found = false;
            for c in opts {
                if d.tag(c) == Some("option") {
                    let selected = !found && d.attr(c, "value").unwrap_or("").eq_ignore_ascii_case(value);
                    if selected {
                        d.set_attr(c, "selected", "");
                        found = true;
                    } else {
                        d.remove_attr(c, "selected");
                    }
                }
            }
        } else {
            d.set_attr(node_id, "value", value);
        }
    }
    let a = dispatch_event(doc.clone(), url, host, node_id, "input");
    let b = dispatch_event(doc, url, host, node_id, "change");
    a && b
}

/// Evaluate a standalone script (console / devtools style) and return its
/// completion value as a string. Used by the FFI `engine_js_eval`.
pub fn eval_in_realm(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    src: &str,
) -> Result<String, String> {
    let fresh = host.boa_realm.is_none();
    ensure_page_boa_realm(doc.clone(), url, host)?;
    host.invalidate_timer_poll();
    let mut realm = host.boa_realm.take().unwrap();
    realm.sync_state_from_host(host);
    // Evaluate without an extra ready pass when the page realm already
    // exists; a fresh realm preserves eval+ready semantics.
    let out = realm.eval_script(src);
    if fresh {
        realm.fire_ready();
    }
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    pump_ext_forward_replies(doc, url, host);
    host.reconcile_storage_quota();
    out
}

/// Extract inline `<script>` bodies from a document in document order,
/// skipping non-JavaScript types and external `src` scripts (those are
/// fetched by the shell and inlined before parsing).
pub fn inline_scripts(doc: &Document) -> Vec<String> {
    inline_script_entries(doc)
        .into_iter()
        .map(|e| e.code)
        .collect()
}

/// Like [`inline_scripts`], but preserves the originating `<script>` node id
/// so the Boa runtime can expose `document.currentScript`.
pub fn inline_script_entries(doc: &Document) -> Vec<ScriptEntry> {
    let mut out = Vec::new();
    for node in &doc.nodes {
        if let NodeKind::Element { tag, attrs } = &node.kind {
            if tag == "script" {
                let has_src = attrs.iter().any(|(k, _)| k == "src");
                let is_js = attrs
                    .iter()
                    .find(|(k, _)| k == "type")
                    .map(|(_, v)| {
                        let t = v.trim().to_ascii_lowercase();
                        t.is_empty()
                            || t == "text/javascript"
                            || t == "application/javascript"
                            || t == "module"
                            || t == "text/ecmascript"
                    })
                    .unwrap_or(true);
                if has_src || !is_js {
                    continue;
                }
                let mut body = String::new();
                for &c in &node.children {
                    if let Some(NodeKind::Text(t)) = doc.nodes.get(c).map(|n| &n.kind) {
                        body.push_str(t);
                    }
                }
                if !body.trim().is_empty() {
                    out.push(ScriptEntry::page_at(body, node.id));
                }
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Promises, fetch(), XMLHttpRequest and URL resolution
// ---------------------------------------------------------------------------

/// Resolves a relative URL against a base document URL (absolute scheme,
/// protocol-relative `//host/...`, root-relative `/path` and directory
/// relative paths with `.`/`..` segments).
pub fn resolve_url(base: &str, rel: &str) -> String {
    let rel = rel.trim();
    if rel.starts_with("http://") || rel.starts_with("https://") {
        return rel.to_string();
    }
    if let Some(rest) = rel.strip_prefix("//") {
        let scheme = base.split("://").next().unwrap_or("https");
        return format!("{scheme}://{rest}");
    }
    let (scheme, rest) = base.split_once("://").unwrap_or(("https", base));
    let (authority, path_and_more) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    let origin = format!("{scheme}://{authority}");
    let base_path = path_and_more
        .split(['?', '#'])
        .next()
        .unwrap_or("/");
    let base_path = if base_path.is_empty() { "/" } else { base_path };
    let (rel_path, suffix) = match rel.find(['?', '#']) {
        Some(i) => (&rel[..i], &rel[i..]),
        None => (rel, ""),
    };
    if rel_path.is_empty() {
        if rel.starts_with('#') {
            return format!("{origin}{base_path}{rel}");
        }
        return format!("{origin}{base_path}{suffix}");
    }
    let joined = if rel_path.starts_with('/') {
        rel_path.to_string()
    } else {
        let dir = match base_path.rfind('/') {
            Some(i) => &base_path[..=i],
            None => "/",
        };
        format!("{dir}{rel_path}")
    };
    format!("{origin}{}{suffix}", normalize_url_path(&joined))
}

fn normalize_url_path(path: &str) -> String {
    let trailing_slash = path.ends_with('/');
    let mut out: Vec<&str> = Vec::new();
    for seg in path.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    let mut joined = format!("/{}", out.join("/"));
    if trailing_slash && joined != "/" {
        joined.push('/');
    }
    joined
}

/// Fulfils a pending `fetch()`/`XMLHttpRequest` request with the shell's
/// network response and runs the script callbacks inside the page realm.
pub fn resolve_request(
    _doc: Rc<RefCell<Document>>,
    _url: &str,
    host: &mut JsHost,
    id: u32,
    status: i32,
    body: &str,
    error: Option<&str>,
) -> bool {
    if host.take_request(id).is_none() {
        return false;
    }
    host.invalidate_timer_poll();
    let mut any_realm = false;
    let mut ok = false;
    if let Some(mut realm) = host.boa_realm.take() {
        any_realm = true;
        realm.sync_state_from_host(host);
        let r = realm.resolve_request(id, status, body, error);
        realm.sync_into(host);
        host.boa_realm = Some(realm);
        ok |= r;
    }
    let mut i = 0usize;
    while i < host.content_realms.len() {
        let entry = host.content_realms.remove(i);
        let ContentRealm {
            id: ext_id,
            kind: ContentRealmKind::Boa(mut realm),
        } = entry;
        any_realm = true;
        realm.sync_state_from_host(host);
        let r = realm.resolve_request(id, status, body, error);
        realm.sync_into(host);
        host.content_realms.insert(
            i,
            ContentRealm {
                id: ext_id,
                kind: ContentRealmKind::Boa(realm),
            },
        );
        ok |= r;
        i += 1;
    }
    host.reconcile_storage_quota();
    any_realm && ok
}

/// Delivers a host-side WebSocket event (`open`, `message`, `error`, `close`)
/// to the page's persistent Boa realm.
pub fn push_ws_event(host: &mut JsHost, id: u32, kind: &str, data: &str) -> bool {
    host.invalidate_timer_poll();
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_ws_event(id, kind, data);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Delivers a host-side Server-Sent Event (`open`, `message`, `error`,
/// `close`, or a custom event name) to the page's persistent Boa realm.
pub fn push_sse_event(
    host: &mut JsHost,
    id: u32,
    event: &str,
    data: &str,
    last_event_id: &str,
) -> bool {
    host.invalidate_timer_poll();
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_sse_event(id, event, data, last_event_id);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Runs Service Worker fetch interception for `url`/`method`/`mode` in the
/// persistent Boa realm and returns a JSON decision object. Boots a Boa realm
/// when needed so persisted registrations can intercept after a document
/// reload.
pub fn sw_intercept(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
    req_url: &str,
    method: &str,
    mode: &str,
) -> String {
    host.invalidate_timer_poll();
    if host.boa_realm.is_none() {
        let _ = boa_runtime::run_modern_script(doc, url, host, "window.__rb_sw_boot = typeof caches;");
    }
    let Some(mut realm) = host.boa_realm.take() else {
        return "{\"intercepted\":false}".to_string();
    };
    realm.sync_state_from_host(host);
    let out = realm.sw_intercept(req_url, method, mode);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    out
}

/// Delivers a message from a Worker to the page-side `Worker` object.
pub fn push_worker_message(host: &mut JsHost, worker_id: u32, data: &str) -> bool {
    host.invalidate_timer_poll();
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_worker_message(worker_id, data);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Delivers a host-side MSE event (`sourceopen`, `sourceended`, `sourceclose`,
/// `updateend`, `error`, `abort`, ...) to the page's persistent Boa realm.
pub fn push_mse_event(
    host: &mut JsHost,
    media_source_id: u32,
    source_buffer_id: u32,
    kind: &str,
    detail: &str,
) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_mse_event(media_source_id, source_buffer_id, kind, detail);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Reads the MSE MediaSource/SourceBuffer state tracked by the Boa prelude as
/// JSON, or `None` when no MSE realm/MediaSource exists.
pub fn mse_state(host: &mut JsHost, media_source_id: u32) -> Option<String> {
    let mut realm = host.boa_realm.take()?;
    let state = realm.mse_state(media_source_id);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    state
}

/// Delivers a host-side EME license response for a queued license request.
pub fn push_eme_license(host: &mut JsHost, id: u32, license_hex: &str) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_eme_license(id, license_hex);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Delivers a host-side EME error for a queued license request.
pub fn push_eme_error(host: &mut JsHost, id: u32, message: &str) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_eme_error(id, message);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Updates a key status in an EME MediaKeySession (`usable`,
/// `output-restricted`, `internal-error`, ...).
pub fn push_eme_key_status(
    host: &mut JsHost,
    session_id: &str,
    key_id_hex: &str,
    status: &str,
) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_eme_key_status(session_id, key_id_hex, status);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Delivers a host-side EME session message (`license-request`,
/// `license-renewal`, `license-release`).
pub fn push_eme_message(
    host: &mut JsHost,
    session_id: &str,
    message_type: &str,
    message_hex: &str,
) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_eme_message(session_id, message_type, message_hex);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Dispatches an EME `keystorechange` event to MediaKeys/sessions.
pub fn push_eme_keystorechange(host: &mut JsHost, session_id: &str) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_eme_keystorechange(session_id);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Dispatches an EME `encrypted` event on a media element (DOM node id).
pub fn push_eme_encrypted(
    host: &mut JsHost,
    dom_id: u32,
    init_data_type: &str,
    init_data_hex: &str,
) -> bool {
    let Some(mut realm) = host.boa_realm.take() else {
        return false;
    };
    let ok = realm.push_eme_encrypted(dom_id, init_data_type, init_data_hex);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    ok
}

/// Returns the current WebSocket readyState tracked by the Boa prelude.
pub fn ws_state(host: &mut JsHost, id: u32) -> Option<i32> {
    let mut realm = host.boa_realm.take()?;
    let state = realm.ws_state(id);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    state
}

/// Returns the current EventSource readyState tracked by the Boa prelude.
pub fn sse_state(host: &mut JsHost, id: u32) -> Option<i32> {
    let mut realm = host.boa_realm.take()?;
    let state = realm.sse_state(id);
    realm.sync_into(host);
    host.boa_realm = Some(realm);
    host.reconcile_storage_quota();
    state
}

/// Current SPA URL tracked by a live Boa realm (updated by history.pushState
/// / replaceState / back), or `None` when no Boa realm is active.
pub fn boa_current_url(host: &JsHost) -> Option<String> {
    host.boa_realm.as_ref().map(|r| r.current_url())
}

/// Executes timers whose due time has passed inside the persistent page realm
/// and every isolated content-script realm. Intervals are rescheduled;
/// one-shot timers are removed. Returns how many callbacks ran.
pub fn run_due_timers(
    doc: Rc<RefCell<Document>>,
    url: &str,
    host: &mut JsHost,
) -> usize {
    if let Some((polled_at, wait)) = host.timer_poll {
        let age = now_ms() - polled_at;
        // If the last host poll saw a positive wait and less than that
        // time has elapsed, no Boa timer can be due yet. Bound the reuse
        // window so host events that queue an earlier timer stay prompt.
        if wait > 0.0 && age >= 0.0 && age < wait.min(10.0) {
            host.reconcile_storage_quota();
            return 0;
        }
    }
    let mut total = 0usize;
    if let Some(mut realm) = host.boa_realm.take() {
        realm.sync_state_from_host(host);
        total += realm.run_due_timers();
        realm.sync_into(host);
        host.boa_realm = Some(realm);
        pump_ext_forward_replies(doc, url, host);
    }
    let mut i = 0usize;
    while i < host.content_realms.len() {
        let entry = host.content_realms.remove(i);
        let ContentRealm {
            id,
            kind: ContentRealmKind::Boa(mut realm),
        } = entry;
        realm.sync_state_from_host(host);
        total += realm.run_due_timers();
        realm.sync_into(host);
        host.content_realms.insert(
            i,
            ContentRealm {
                id,
                kind: ContentRealmKind::Boa(realm),
            },
        );
        i += 1;
    }
    host.invalidate_timer_poll();
    host.reconcile_storage_quota();
    total
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(doc: Rc<RefCell<Document>>, url: &str, host: &mut JsHost, src: &str) -> Vec<String> {
        run_scripts(doc, url, host, &[src.to_string()])
    }

    fn html_doc(html: &str) -> Rc<RefCell<Document>> {
        Rc::new(RefCell::new(Document::parse(html)))
    }

    #[test]
    fn js_arithmetic_control_flow_and_functions() {
        let doc = html_doc("<html><body></body></html>");
        let mut host = JsHost::default();
        let src = r##"
            var total = 0;
            for (var i = 1; i <= 10; i++) { total += i; }
            function fib(n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
            const add = (a, b) => a + b;
            let out = [total, fib(10), add(2, 3)].join(",");
            console.log("result", out);
            var obj = { a: 1, b: [2, 3] };
            console.log(JSON.stringify(obj));
        "##;
        let navs = run(doc, "https://example.test/", &mut host, src);
        assert!(navs.is_empty());
        assert_eq!(host.last_error, None);
        assert_eq!(host.logs[0], "[boa] result 55,55,5");
        assert_eq!(host.logs[1], "[boa] {\"a\":1,\"b\":[2,3]}");
    }

    #[test]
    fn js_closures_objects_and_array_methods() {
        let doc = html_doc("<html><body></body></html>");
        let mut host = JsHost::default();
        let src = r##"
            function counter() { let n = 0; return function() { n++; return n; }; }
            const c = counter();
            c(); c();
            const arr = [1, 2, 3, 4];
            const mapped = arr.filter(x => x % 2 === 0).map(x => x * 10);
            const o = { x: 7 };
            o.y = 8;
            console.log(c(), mapped.join("-"), Object.keys(o).join("|"), o.hasOwnProperty("x"));
            console.log("abc".toUpperCase(), " a ".trim(), "a,b".split(",").length);
        "##;
        run(doc, "https://example.test/", &mut host, src);
        assert_eq!(host.last_error, None);
        assert_eq!(host.logs[0], "[boa] 3 20-40 x|y true");
        assert_eq!(host.logs[1], "[boa] ABC a 2");
    }

    #[test]
    fn js_dom_queries_and_mutations() {
        let doc = html_doc(r##"<html><body><div id="app" class="box"><p class="msg">hi</p></div></body></html>"##);
        let mut host = JsHost::default();
        let src = r##"
            const app = document.getElementById("app");
            app.innerHTML = '<span class="tag">hello</span>';
            const span = document.querySelector("#app .tag");
            span.style.color = "red";
            span.setAttribute("data-x", "42");
            span.classList.add("big", "loud");
            const p = document.createElement("p");
            p.textContent = "added";
            app.appendChild(p);
            console.log(span.textContent, span.style.color, span.getAttribute("data-x"), span.className);
            console.log(app.querySelectorAll("span, p").length);
        "##;
        run(doc.clone(), "https://example.test/", &mut host, src);
        assert_eq!(host.last_error, None, "logs={:?}", host.logs);
        assert_eq!(host.logs[1], "[boa] 2");
        let d = doc.borrow();
        let app = d.query_selector(d.root, "#app").expect("app");
        let out = d.inner_html(app);
        assert!(out.contains("data-x=\"42\""), "out={out}");
        assert!(out.contains("style=\"color: red;\""), "out={out}");
        assert!(out.contains("class=\"tag big loud\""), "out={out}");
        assert!(out.contains("<p>added</p>"), "out={out}");
    }

    #[test]
    fn js_events_storage_and_navigation() {
        let doc = html_doc(r##"<html><body><button id="go">Go</button></body></html>"##);
        let mut host = JsHost::default();
        let src = r##"
            localStorage.setItem("k", "v");
            console.log(localStorage.getItem("k"));
            const b = document.getElementById("go");
            let n = 0;
            b.addEventListener("click", function() { n++; console.log("clicked", n); });
            b.click();
            b.click();
            location.href = "https://example.test/next";
        "##;
        let navs = run(doc, "https://example.test/start", &mut host, src);
        assert_eq!(host.last_error, None);
        assert_eq!(
            host.logs,
            vec!["[boa] v", "[boa] clicked 1", "[boa] clicked 2"]
        );
        assert_eq!(host.storage.get("k").map(String::as_str), Some("v"));
        assert_eq!(navs, vec!["https://example.test/next".to_string()]);
    }

    #[test]
    fn js_event_prevent_default_and_persistent_realm() {
        let doc = html_doc(r##"<html><body><button id="b">Go</button><script>
            window.hits = 0;
            document.getElementById("b").addEventListener("click", function(ev) {
              window.hits++;
              ev.preventDefault();
            });
        </script></body></html>"##);
        let mut host = JsHost::default();
        run_scripts(doc.clone(), "https://example.test/", &mut host, &inline_scripts(&doc.borrow()));
        assert_eq!(host.last_error, None);
        let b = doc.borrow().query_selector(doc.borrow().root, "#b").expect("#b");
        // Listener survives into a later dispatch in the same persistent Boa realm.
        let allowed = dispatch_event(doc.clone(), "https://example.test/", &mut host, b, "click");
        assert!(!allowed, "preventDefault must report handled=false");
        // Globals defined via `window.` or `var` persist across eval calls.
        assert_eq!(eval_in_realm(doc.clone(), "https://example.test/", &mut host, "window.hits").unwrap(), "1");
        let _ = eval_in_realm(doc.clone(), "https://example.test/", &mut host, "window.extra = 5");
        assert_eq!(eval_in_realm(doc.clone(), "https://example.test/", &mut host, "extra + hits").unwrap(), "6");
    }

    #[test]
    fn js_eval_and_inline_script_extraction() {
        let doc = html_doc(r##"<html><head><script>window.x = 21;</script><script type="application/json">{}</script></head><body><script>document.body.innerHTML = "<h1 id='t'>" + (x * 2) + "</h1>";</script></body></html>"##);
        let inline = inline_scripts(&doc.borrow());
        assert_eq!(inline.len(), 2, "inline={inline:?}");
        let mut host = JsHost::default();
        run_scripts(doc.clone(), "https://example.test/", &mut host, &inline);
        let body_html = doc
            .borrow()
            .body_element()
            .map(|b| doc.borrow().inner_html(b))
            .unwrap_or_default();
        assert_eq!(host.last_error, None, "body={body_html}");
        assert!(host.boa_realm.is_some(), "inline scripts must use Boa");
        assert!(body_html.contains(">42<"), "body={body_html}");
        let out = eval_in_realm(doc.clone(), "https://example.test/", &mut host, "21 * 2").unwrap();
        assert_eq!(out, "42");
    }

    #[test]
    fn boa_resolve_request_preserves_host_set_cookie_and_document_cookie() {
        let doc = html_doc("<html><body></body></html>");
        let url = "https://example.test/page";
        let mut host = JsHost::default();
        host.set_cookie(url, "preset=1; Path=/");
        let src = r#"
            document.cookie = 'client=1; Path=/';
            fetch('/api').then(r => r.text()).then(t => {
                window.__resolved = t + '|' + document.cookie;
            });
        "#;
        run(doc.clone(), url, &mut host, src);
        assert_eq!(host.last_error, None, "logs={:?}", host.logs);
        let reqs = host.drain_requests();
        assert_eq!(
            reqs.len(),
            1,
            "reqs={:?}",
            reqs.iter().map(|r| &r.url).collect::<Vec<_>>()
        );
        // PageLoader.send stores Set-Cookie in the host jar before resolving.
        host.set_cookie(url, "server_cookie=1; Path=/");
        assert!(resolve_request(
            doc.clone(),
            url,
            &mut host,
            reqs[0].id,
            200,
            "ok",
            None
        ));
        // Host cookies must be merged into the Boa realm before sync_into.
        let header = host.request_cookie_header(url);
        assert!(header.contains("server_cookie=1"), "hdr={header}");
        assert!(header.contains("preset=1"), "hdr={header}");
        assert!(header.contains("client=1"), "hdr={header}");
        let resolved =
            eval_in_realm(doc.clone(), url, &mut host, "window.__resolved").unwrap();
        assert!(resolved.starts_with("ok|"), "resolved={resolved}");
        assert!(resolved.contains("server_cookie=1"), "resolved={resolved}");
        assert!(resolved.contains("client=1"), "resolved={resolved}");
        assert!(resolved.contains("preset=1"), "resolved={resolved}");
        let after = eval_in_realm(doc.clone(), url, &mut host, "document.cookie").unwrap();
        assert!(after.contains("server_cookie=1"), "after={after}");
        assert!(after.contains("client=1"), "after={after}");
    }

    #[test]
    fn requests_keep_canonical_header_names_for_host_serialization() {
        assert_eq!(canonical_header_name("x-test"), "X-Test");
        assert_eq!(canonical_header_name("content-type"), "Content-Type");
        assert_eq!(canonical_header_name("x-api-key"), "X-Api-Key");
        assert_eq!(canonical_header_name("X-Keep"), "X-Keep");

        let doc = html_doc("<html><body></body></html>");
        let mut host = JsHost::default();
        let src = r#"
            fetch('/api', {
                method: 'POST',
                headers: { 'x-test': '1', 'x-api-key': 'abc' },
                body: 'payload'
            });
            var xhr = new XMLHttpRequest();
            xhr.open('POST', '/submit');
            xhr.setRequestHeader('X-One', 'a');
            xhr.send('data');
        "#;
        run(doc, "https://example.test/page", &mut host, src);
        assert_eq!(host.last_error, None, "logs={:?}", host.logs);
        let reqs = host.drain_requests();
        assert_eq!(reqs.len(), 2, "reqs={:?}", reqs.iter().map(|r| (&r.url, &r.headers)).collect::<Vec<_>>());
        assert!(
            reqs[0].headers.iter().any(|(k, v)| k == "X-Test" && v == "1"),
            "headers={:?}",
            reqs[0].headers
        );
        assert!(
            reqs[0].headers.iter().any(|(k, v)| k == "X-Api-Key" && v == "abc"),
            "headers={:?}",
            reqs[0].headers
        );
        assert!(
            reqs[1].headers.iter().any(|(k, v)| k == "X-One" && v == "a"),
            "headers={:?}",
            reqs[1].headers
        );
    }

    #[test]
    fn cookie_attributes_flags_and_serialization() {
        let mut host = JsHost::default();
        host.set_cookie(
            "https://example.test/app/page",
            "sid=abc; Path=/; HttpOnly; SameSite=Strict; Secure; Max-Age=3600",
        );
        assert_eq!(host.cookies.len(), 1);
        let c = &host.cookies[0];
        assert!(c.http_only);
        assert!(c.secure);
        assert_eq!(c.same_site, "Strict");
        assert_eq!(c.domain, "example.test");
        assert_eq!(c.path, "/");
        assert!(c.host_only);
        assert!(c.expires.map(|e| e > unix_now()).unwrap_or(false));

        // SameSite=None requires Secure.
        host.set_cookie("https://example.test/", "bad=1; Path=/; SameSite=None");
        assert!(!host.cookies.iter().any(|c| c.name == "bad"));
        host.set_cookie(
            "https://example.test/",
            "none=1; Path=/; SameSite=None; Secure",
        );
        assert!(host.cookies.iter().any(|c| c.name == "none" && c.same_site == "None"));

        // Partitioned requires Secure and is hidden from normal headers.
        host.set_cookie("https://example.test/", "part=1; Path=/; Partitioned");
        assert!(!host.cookies.iter().any(|c| c.name == "part"));
        host.set_cookie(
            "https://example.test/",
            "part=1; Path=/; Secure; Partitioned",
        );
        let normal = host.request_cookie_header("https://example.test/");
        assert!(!normal.contains("part=1"), "normal={normal}");
        let partitioned = host.cookie_header_partitioned(
            "https://example.test/",
            "same-site",
            true,
            Some("https://top.test"),
        );
        assert!(partitioned.contains("part=1"), "partitioned={partitioned}");

        // Max-Age takes precedence over Expires; expired cookies are removed.
        host.set_cookie(
            "https://example.test/",
            "live=1; Path=/; Max-Age=3600; Expires=Thu, 01 Jan 1970 00:00:00 GMT",
        );
        assert!(host.request_cookie_header("https://example.test/").contains("live=1"));
        host.set_cookie("https://example.test/", "live=; Path=/; Max-Age=0");
        assert!(!host.request_cookie_header("https://example.test/").contains("live="));

        // Extended persistence columns round-trip, legacy columns still load.
        let lines = host.cookie_lines();
        let mut loaded = JsHost::default();
        for line in lines.lines() {
            loaded.load_cookie_line(line);
        }
        let sid = loaded.cookies.iter().find(|c| c.name == "sid").unwrap();
        assert!(sid.http_only && sid.secure);
        assert_eq!(sid.same_site, "Strict");
        let mut legacy = JsHost::default();
        legacy.load_cookie_line("old\tv\texample.test\t/\t0\t");
        let old = &legacy.cookies[0];
        assert!(!old.http_only && old.same_site == "Lax" && !old.partitioned);
    }

    #[test]
    fn cookie_domain_path_secure_and_document_view() {
        let mut host = JsHost::default();
        host.set_cookie(
            "https://example.test/",
            "hostonly=1; Path=/; Secure; HttpOnly",
        );
        host.set_cookie(
            "https://example.test/",
            "shared=2; Path=/; Domain=.example.test; SameSite=Lax",
        );
        host.set_cookie("https://example.test/app/x", "scoped=3");
        // Host-only cookies are not sent to subdomains; Domain cookies are.
        let sub = host.request_cookie_header("https://sub.example.test/");
        assert!(!sub.contains("hostonly=1"), "sub={sub}");
        assert!(sub.contains("shared=2"), "sub={sub}");
        // Path scoping: /app/x defaults to /app.
        assert!(host.request_cookie_header("https://example.test/app/y").contains("scoped=3"));
        assert!(!host.request_cookie_header("https://example.test/other").contains("scoped=3"));
        // Secure cookies are only sent over https.
        let http = host.request_cookie_header("http://example.test/");
        assert!(!http.contains("hostonly=1"), "http={http}");
        assert!(http.contains("shared=2"), "http={http}");
        // document.cookie hides HttpOnly.
        let js = host.document_cookie("https://example.test/");
        assert!(!js.contains("hostonly=1"), "js={js}");
        assert!(js.contains("shared=2"), "js={js}");
    }

    #[test]
    fn cookies_samesite_context_rules() {
        let mut host = JsHost::default();
        host.set_cookie("https://example.test/", "strict=1; Path=/; SameSite=Strict");
        host.set_cookie("https://example.test/", "lax=1; Path=/; SameSite=Lax");
        host.set_cookie(
            "https://example.test/",
            "none=1; Path=/; SameSite=None; Secure",
        );
        let same = host.cookie_header_ctx("https://example.test/", "same-site", true);
        assert!(same.contains("strict=1"), "same={same}");
        assert!(same.contains("lax=1"), "same={same}");
        assert!(same.contains("none=1"), "same={same}");

        let cross_top = host.cookie_header_ctx("https://example.test/", "cross-site", true);
        assert!(!cross_top.contains("strict=1"), "cross_top={cross_top}");
        assert!(cross_top.contains("lax=1"), "cross_top={cross_top}");
        assert!(cross_top.contains("none=1"), "cross_top={cross_top}");

        let cross_sub = host.cookie_header_ctx("https://example.test/", "cross-site", false);
        assert!(!cross_sub.contains("strict=1"), "cross_sub={cross_sub}");
        assert!(!cross_sub.contains("lax=1"), "cross_sub={cross_sub}");
        assert!(cross_sub.contains("none=1"), "cross_sub={cross_sub}");

        // Legacy cookie_header remains same-site top-level and compatible.
        let legacy = host.cookie_header("https://example.test/");
        assert!(legacy.contains("strict=1") && legacy.contains("lax=1") && legacy.contains("none=1"));
    }

    #[test]
    fn default_runtime_document_cookie_hides_httponly_and_protects_it() {
        let doc = html_doc("<html><body></body></html>");
        let mut host = JsHost::default();
        host.set_cookie(
            "https://example.test/",
            "secret=top; Path=/; HttpOnly; Secure",
        );
        let src = r#"
            document.cookie = "visible=yes; Path=/";
            document.cookie = "secret=overwritten; Path=/; HttpOnly";
            console.log("doc", document.cookie);
        "#;
        run(doc, "https://example.test/page", &mut host, src);
        assert_eq!(host.last_error, None);
        let log = &host.logs[0];
        assert!(log.contains("visible=yes"), "log={log}");
        assert!(!log.contains("secret"), "log={log}");
        let secret = host.cookies.iter().find(|c| c.name == "secret").unwrap();
        assert_eq!(secret.value, "top");
        assert!(secret.http_only);
        // Script-created cookie must not gain HttpOnly.
        let visible = host.cookies.iter().find(|c| c.name == "visible").unwrap();
        assert!(!visible.http_only);
        // The network header still includes HttpOnly cookies.
        assert!(host.request_cookie_header("https://example.test/").contains("secret=top"));
    }

    #[test]
    fn storage_quota_usage_lru_eviction_and_protection() {
        let mut host = JsHost::default();
        assert_eq!(host.storage_quota_bytes, DEFAULT_STORAGE_QUOTA_BYTES);
        assert!(host.set_storage_item("a", "1", 100));
        assert!(host.set_storage_item("b", "22", 100));
        assert!(host.set_storage_item("c", "333", 100));
        assert_eq!(host.storage_usage_bytes(), 2 + 3 + 4);
        // Reading "a" refreshes its LRU timestamp, making "b" oldest.
        assert_eq!(host.get_storage_item("a").as_deref(), Some("1"));
        assert_eq!(host.oldest_storage_key().as_deref(), Some("b"));
        host.set_storage_quota(7);
        assert_eq!(host.storage.get("b"), None);
        assert!(host.storage.contains_key("a") && host.storage.contains_key("c"));
        assert!(host.storage_usage_bytes() <= 7);

        // Protected keys are skipped during eviction.
        let mut protected = JsHost::default();
        assert!(protected.set_storage_item("old", "1234", 100));
        assert!(protected.set_storage_item("keep", "12", 100));
        protected.protect_storage_key("old", true);
        assert!(protected.is_storage_key_protected("old"));
        protected.storage_meta.insert("old".into(), 0);
        protected.storage_meta.insert("keep".into(), 1);
        assert_eq!(protected.storage_evict_to(8), 1);
        assert!(protected.storage.contains_key("old"));
        assert!(!protected.storage.contains_key("keep"));
        assert!(protected.storage_usage_bytes() <= 8);

        // A write that cannot fit is rejected without changing prior state.
        let mut reject = JsHost::default();
        assert!(reject.set_storage_item("k", "1234", 6));
        assert!(!reject.set_storage_item("big", "12345678", 6));
        assert_eq!(reject.storage.get("k").map(String::as_str), Some("1234"));
        assert!(!reject.storage.contains_key("big"));
        assert!(!reject.set_storage_item("k", "1234567890", 6));
        assert_eq!(reject.storage.get("k").map(String::as_str), Some("1234"));

        reject.set_storage_quota(6);
        let usage = reject.storage_usage_json();
        assert!(usage.contains("\"entries\":1"), "usage={usage}");
        assert!(usage.contains("\"bytes\":5"), "usage={usage}");
        assert!(usage.contains("\"quotaBytes\":6"), "usage={usage}");
        assert!(usage.contains("\"oldestKey\":\"k\""), "usage={usage}");
        assert!(usage.contains("\"keys\":[{\"key\":\"k\",\"bytes\":5"), "usage={usage}");

        // Cookies contribute to usage; clearing resets metadata and usage.
        reject.set_storage_quota(DEFAULT_STORAGE_QUOTA_BYTES);
        reject.set_cookie("https://example.test/", "sid=abc; Path=/");
        assert_eq!(reject.cookie_usage_bytes(), 6);
        assert_eq!(reject.storage_usage_bytes(), 11);
        reject.clear_storage();
        assert!(reject.storage.is_empty());
        assert!(reject.storage_meta.is_empty());
        assert!(reject.storage_fingerprints.is_empty());
        let cleared = reject.storage_usage_json();
        assert!(cleared.contains("\"entries\":0"), "cleared={cleared}");
        assert!(cleared.contains("\"localStorageBytes\":0"), "cleared={cleared}");
        assert!(cleared.contains("\"oldestKey\":null"), "cleared={cleared}");
    }

    #[test]
    fn storage_reconcile_tracks_direct_mutations_and_boa_sync() {
        let mut host = JsHost::default();
        host.storage.insert("direct".into(), "v".into());
        host.storage_meta.insert("stale".into(), 1);
        host.set_storage_quota(20);
        assert!(host.storage_meta.contains_key("direct"));
        assert!(!host.storage_meta.contains_key("stale"));
        assert!(host.storage_usage_bytes() <= 20);

        let doc = html_doc("<html><body></body></html>");
        let mut boa_host = JsHost::default();
        boa_host.set_storage_quota(50);
        let src = r#"
            localStorage.setItem('a', `xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx`);
            localStorage.setItem('b', `yyyyyyyyyyyyyyyyyyyyyyyyyyyyyy`);
        "#;
        run(doc, "https://example.test/", &mut boa_host, src);
        assert_eq!(boa_host.last_error, None);
        assert!(boa_host.storage_usage_bytes() <= 50);
        assert!(boa_host
            .storage_meta
            .keys()
            .all(|k| boa_host.storage.contains_key(k)));
        assert_eq!(boa_host.storage.len(), 1, "entries={:?}", boa_host.storage.keys());
    }

    #[test]
    fn storage_incognito_isolates_namespaces_and_resets() {
        let url = "https://example.test/";
        let mut host = JsHost::default();
        assert!(host.set_storage_item("normal", "kept", 1000));
        host.set_cookie(url, "sid=normal; Path=/");
        assert!(
            host.cookie_lines().contains("sid\tnormal"),
            "cookies={:?} lines={:?}",
            host.cookies,
            host.cookie_lines()
        );

        host.set_incognito(true);
        assert!(host.is_incognito());
        assert!(host.storage.is_empty());
        assert!(host.cookies.is_empty());
        assert_eq!(host.request_cookie_header(url), "");
        assert_eq!(host.cookie_lines(), "");

        assert!(host.set_storage_item("ephemeral", "secret", 1000));
        host.set_cookie(url, "sid=incognito; Path=/");
        let incog_header = host.request_cookie_header(url);
        assert!(incog_header.contains("sid=incognito"), "hdr={incog_header}");
        assert!(!incog_header.contains("sid=normal"), "hdr={incog_header}");
        assert_eq!(host.cookie_lines(), "");

        // Scripts running in incognito write only into the active namespace.
        let doc = html_doc("<html><body></body></html>");
        run(
            doc,
            url,
            &mut host,
            "localStorage.setItem('js','x'); document.cookie = 'jsc=1; Path=/';",
        );
        assert_eq!(host.last_error, None);
        assert_eq!(host.storage.get("js").map(String::as_str), Some("x"));
        assert!(host.cookies.iter().any(|c| c.name == "jsc"));

        // Leave incognito: normal storage/cookies are restored untouched.
        host.set_incognito(false);
        assert!(!host.is_incognito());
        assert_eq!(host.storage.get("normal").map(String::as_str), Some("kept"));
        assert!(!host.storage.contains_key("ephemeral"));
        assert!(!host.storage.contains_key("js"));
        let normal_header = host.request_cookie_header(url);
        assert!(normal_header.contains("sid=normal"), "hdr={normal_header}");
        assert!(!normal_header.contains("sid=incognito"), "hdr={normal_header}");
        assert!(!normal_header.contains("jsc=1"), "hdr={normal_header}");
        let saved_lines = host.cookie_lines();
        assert!(saved_lines.contains("sid\tnormal"), "lines={saved_lines}");
        assert!(!saved_lines.contains("incognito"), "lines={saved_lines}");

        // Incognito state survives toggling until explicitly reset.
        host.set_incognito(true);
        assert_eq!(host.storage.get("ephemeral").map(String::as_str), Some("secret"));
        assert!(host.request_cookie_header(url).contains("sid=incognito"));
        host.reset_incognito();
        assert!(host.storage.is_empty());
        assert!(host.cookies.is_empty());
        assert_eq!(host.request_cookie_header(url), "");
        host.set_incognito(false);
        assert_eq!(host.storage.get("normal").map(String::as_str), Some("kept"));
        assert!(host.request_cookie_header(url).contains("sid=normal"));
    }

    #[test]
    fn boa_is_primary_runtime_for_classic_scripts_and_skips_comment_only() {
        let doc = html_doc(r##"<html><body><div id="out">old</div></body></html>"##);
        let mut host = JsHost::default();
        // Whitespace / comment-only scripts must not pay Boa realm construction.
        run_scripts(
            doc.clone(),
            "https://example.test/",
            &mut host,
            &["  // comment\n/* block */\n<!-- html\n".to_string()],
        );
        assert_eq!(host.last_error, None);
        assert!(host.boa_realm.is_none());

        let setup = r##"
            var sum = 0;
            for (var i = 1; i <= 4; i++) { sum += i; }
            function twice(n) { return n * 2; }
            var el = document.getElementById("out");
            el.textContent = String(sum) + ":" + String(twice(sum));
            console.log("first");
        "##;
        let use_globals = r##"
            console.log(document.getElementById("out").textContent);
        "##;
        run_scripts(
            doc.clone(),
            "https://example.test/",
            &mut host,
            &[setup.to_string(), use_globals.to_string()],
        );
        assert_eq!(host.last_error, None);
        assert!(host.boa_realm.is_some(), "classic script must use Boa");
        assert_eq!(host.logs, vec!["[boa] first", "[boa] 10:20"]);
        let out_id = doc
            .borrow()
            .query_selector(doc.borrow().root, "#out")
            .expect("#out");
        assert_eq!(doc.borrow().text_content(out_id), "10:20");
    }

    #[test]
    fn boa_records_syntax_error_without_fallback() {
        let doc = html_doc("<html><body></body></html>");
        let mut host = JsHost::default();
        run_scripts(
            doc.clone(),
            "https://example.test/",
            &mut host,
            &["function broken( {".to_string()],
        );
        let err = host.last_error.clone().expect("syntax error recorded");
        assert!(
            err.contains("BoaError") || err.contains("SyntaxError"),
            "err={err}"
        );
        assert!(host.boa_realm.is_none());

        // A later valid script still initializes the Boa realm normally.
        host.last_error = None;
        run_scripts(
            doc.clone(),
            "https://example.test/",
            &mut host,
            &["console.log('recovered');".to_string()],
        );
        assert_eq!(host.last_error, None);
        assert!(host.boa_realm.is_some());
        assert_eq!(host.logs, vec!["[boa] recovered"]);
    }

    #[test]
    fn content_scripts_use_isolated_boa_realms_and_share_dom() {
        let doc = html_doc(
            r##"<html><body><div id="out">old</div><div id="side">x</div></body></html>"##,
        );
        let mut host = JsHost::default();
        let entries = vec![
            ScriptEntry::content(
                "c1",
                r#"
                    window.marker = "c1";
                    var localOnly = 7;
                    document.getElementById("out").textContent = "from-content";
                    console.log("c1", typeof window.marker);
                "#,
            ),
            ScriptEntry::page(
                r#"
                    console.log("page", typeof window.marker, document.getElementById("out").textContent);
                    window.pageMarker = "page";
                "#,
            ),
            ScriptEntry::content(
                "c2",
                r#"
                    console.log("c2", typeof window.marker, typeof window.pageMarker, document.getElementById("out").textContent);
                    window.marker = "c2";
                "#,
            ),
            ScriptEntry::content(
                "c1",
                r#"
                    console.log("c1-again", window.marker, localOnly);
                "#,
            ),
        ];
        run_scripts_with_content(doc.clone(), "https://example.test/", &mut host, &entries);
        assert_eq!(host.last_error, None, "logs={:?}", host.logs);
        assert_eq!(
            host.logs,
            vec![
                "[boa] c1 string",
                "[boa] page undefined from-content",
                "[boa] c2 undefined undefined from-content",
                "[boa] c1-again c1 7",
            ]
        );
        assert!(host.boa_realm.is_some());
        assert_eq!(host.content_realms.len(), 2);
        assert!(host.content_realms.iter().all(|r| matches!(
            &r.kind,
            ContentRealmKind::Boa(_)
        )));
        assert_eq!(host.content_realms[0].id, "c1");
        assert_eq!(host.content_realms[1].id, "c2");
        let out_id = doc
            .borrow()
            .query_selector(doc.borrow().root, "#out")
            .expect("#out");
        assert_eq!(doc.borrow().text_content(out_id), "from-content");
    }

    #[test]
    fn background_script_bridges_content_script_in_boa_default() {
        let doc = html_doc(r##"<html><body><div id="out">0</div></body></html>"##);
        let mut host = JsHost::default();
        host.background_scripts.push((
            "bg".into(),
            r#"
                chrome.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
                    if (msg.type === "add") { sendResponse({ ok: msg.n + 1 }); }
                });
            "#
            .into(),
        ));
        let entries = vec![ScriptEntry::content(
            "c1",
            r#"
                chrome.runtime.sendMessage({ type: "add", n: 41 }, function (resp) {
                    window.__bg = resp && resp.ok;
                    document.getElementById("out").textContent = String(window.__bg);
                });
            "#,
        )];
        run_scripts_with_content(doc.clone(), "https://example.test/", &mut host, &entries);
        assert_eq!(host.last_error, None, "logs={:?}", host.logs);
        // Background scripts run once when the page Boa realm starts.
        assert!(host.boa_realm.is_some());
        assert!(host.content_realms.iter().all(|r| matches!(
            &r.kind,
            ContentRealmKind::Boa(_)
        )));
        let out_id = doc
            .borrow()
            .query_selector(doc.borrow().root, "#out")
            .expect("#out");
        assert_eq!(doc.borrow().text_content(out_id), "42");
    }

    #[test]
    fn boa_default_timers_and_dynamic_asset_queue() {
        let doc = html_doc(
            r##"<html><head></head><body><div id="out">0</div></body></html>"##,
        );
        let mut host = JsHost::default();
        let src = r#"
            setTimeout(function () {
                document.getElementById("out").textContent = "fired";
            }, 0);
            var s = document.createElement("script");
            s.src = "/dyn.js";
            document.head.appendChild(s);
            console.log("queued");
        "#;
        run_scripts(
            doc.clone(),
            "https://example.test/",
            &mut host,
            &[src.to_string()],
        );
        assert_eq!(host.last_error, None, "logs={:?}", host.logs);
        assert_eq!(host.logs, vec!["[boa] queued"]);
        let wait = host.next_timer_ms().expect("timer queued in Boa realm");
        assert!(wait.is_finite() && wait >= 0.0, "wait={wait}");
        let ran = run_due_timers(doc.clone(), "https://example.test/", &mut host);
        assert!(ran >= 1, "ran={ran} logs={:?}", host.logs);
        let out_id = doc
            .borrow()
            .query_selector(doc.borrow().root, "#out")
            .expect("#out");
        assert_eq!(doc.borrow().text_content(out_id), "fired");
        let assets = host.drain_dynamic_assets();
        assert_eq!(assets.len(), 1, "assets={assets:?}");
        assert_eq!(assets[0].kind, "script");
        assert!(assets[0].url.ends_with("/dyn.js"), "asset={:?}", assets[0]);
        assert!(host.drain_dynamic_assets().is_empty());
    }
}

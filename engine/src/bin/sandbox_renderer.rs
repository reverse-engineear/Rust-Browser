//! Standalone Rust engine renderer worker for the OS sandbox layer.
//!
//! Speaks bounded JSON-lines on stdin/stdout and runs the real browser engine
//! pipeline (HTML parse -> inline scripts via the engine JS runtime -> layout)
//! to return scene JSON. It is designed to be launched by
//! `sandbox_helper --worker` (directly or through `sandbox_helper --supervise`)
//! and consumes/produces the same envelope shape as the supervisor IPC:
//!
//!   {"id":"req-1","type":"request","payload":{"method":"render","url":...,
//!     "html":"...","width":800,"height":844,"ops":[{"op":"eval","script":"..."}]}}
//!
//! Responses are compact envelopes:
//!
//!   {"id":"req-1","type":"response","payload":{"ok":true,"method":"render",
//!     "scene":{...},"height":...,"logs":[...],"errors":[...]}}
//!
//! Supported commands (envelope style `type=hello|request|ping|shutdown` with
//! `payload.method`, or direct style `{"id":"x","cmd":"render",...}`):
//!   hello      -> renderer capabilities/protocol
//!   ping       -> pong
//!   render     -> parse HTML, run inline scripts + optional `ops` eval/style,
//!                 layout at viewport width/height, return scene JSON
//!   navigate   -> acknowledge/record current URL (HTML arrives with render)
//!   command    -> `ping` / `self-test` / generic acknowledgement
//!   resource.fetch -> forward a `net.fetch` request envelope to the host via
//!                 stdout and wait for the correlated response (the host
//!                 broker applies policy/capability checks), then relay it
//!   shutdown   -> respond and exit 0
//!
//! Malformed/oversized input never panics the worker; errors are returned as
//! `error` envelopes and diagnostics go to stderr only.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::rc::Rc;
use std::time::{SystemTime, UNIX_EPOCH};

use webengine::html::Document;
use webengine::js;
use webengine::layout;
use webengine::{json as engine_json, scene::Scene};

const RENDERER_PROTOCOL_VERSION: u32 = 1;
const MAX_MESSAGE_BYTES: usize = 1024 * 1024;
const MAX_OUTPUT_BYTES: usize = 900 * 1024;
const MAX_JSON_DEPTH: usize = 64;
const MAX_HTML_BYTES: usize = 512 * 1024;
const MAX_URL_BYTES: usize = 4096;
const MAX_OPS: usize = 16;
const MAX_SCRIPT_BYTES: usize = 64 * 1024;
const MAX_CSS_BYTES: usize = 64 * 1024;
const MAX_LOGS: usize = 128;

// ---------------------------------------------------------------------------
// Minimal bounded JSON parser / serializer (std-only)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
enum JsonValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(Vec<(String, JsonValue)>),
}

impl JsonValue {
    fn as_str(&self) -> Option<&str> {
        match self {
            JsonValue::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    fn as_object(&self) -> Option<&[(String, JsonValue)]> {
        match self {
            JsonValue::Object(pairs) => Some(pairs.as_slice()),
            _ => None,
        }
    }

    fn get(&self, key: &str) -> Option<&JsonValue> {
        obj_get(self.as_object()?, key)
    }
}

fn obj_get<'a>(obj: &'a [(String, JsonValue)], key: &str) -> Option<&'a JsonValue> {
    obj.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

fn parse_json(input: &str) -> Result<JsonValue, String> {
    let mut parser = JsonParser {
        bytes: input.as_bytes(),
        pos: 0,
    };
    parser.skip_ws();
    let value = parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err("trailing characters after JSON value".to_string());
    }
    Ok(value)
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn next(&mut self) -> Option<u8> {
        let b = self.peek()?;
        self.pos += 1;
        Some(b)
    }

    fn parse_value(&mut self, depth: usize) -> Result<JsonValue, String> {
        if depth > MAX_JSON_DEPTH {
            return Err("JSON nesting depth exceeded".to_string());
        }
        self.skip_ws();
        match self.peek() {
            Some(b'{') => self.parse_object(depth),
            Some(b'[') => self.parse_array(depth),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b't') => {
                self.expect_literal(b"true")?;
                Ok(JsonValue::Bool(true))
            }
            Some(b'f') => {
                self.expect_literal(b"false")?;
                Ok(JsonValue::Bool(false))
            }
            Some(b'n') => {
                self.expect_literal(b"null")?;
                Ok(JsonValue::Null)
            }
            Some(b'-') | Some(b'0'..=b'9') => self.parse_number().map(JsonValue::Number),
            Some(_) => Err("unexpected character in JSON value".to_string()),
            None => Err("unexpected end of JSON input".to_string()),
        }
    }

    fn expect_literal(&mut self, literal: &[u8]) -> Result<(), String> {
        if self.bytes.len() < self.pos + literal.len()
            || &self.bytes[self.pos..self.pos + literal.len()] != literal
        {
            return Err("invalid JSON literal".to_string());
        }
        self.pos += literal.len();
        Ok(())
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.next() != Some(b'"') {
            return Err("expected string".to_string());
        }
        let mut out: Vec<u8> = Vec::new();
        loop {
            let b = self.next().ok_or_else(|| "unterminated string".to_string())?;
            match b {
                b'"' => {
                    return String::from_utf8(out)
                        .map_err(|_| "invalid UTF-8 in JSON string".to_string());
                }
                b'\\' => {
                    let esc = self.next().ok_or_else(|| "unterminated escape".to_string())?;
                    match esc {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'/' => out.push(b'/'),
                        b'b' => out.push(0x08),
                        b'f' => out.push(0x0c),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'u' => {
                            let first = self.parse_hex4()?;
                            let code = if (0xD800..=0xDBFF).contains(&first) {
                                if self.next() != Some(b'\\') || self.next() != Some(b'u') {
                                    return Err("unpaired high surrogate".to_string());
                                }
                                let second = self.parse_hex4()?;
                                if !(0xDC00..=0xDFFF).contains(&second) {
                                    return Err("invalid low surrogate".to_string());
                                }
                                0x10000
                                    + (((first as u32 - 0xD800) << 10)
                                        | (second as u32 - 0xDC00))
                            } else {
                                first as u32
                            };
                            let ch = char::from_u32(code)
                                .ok_or_else(|| "invalid unicode escape".to_string())?;
                            let mut buf = [0u8; 4];
                            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        _ => return Err("invalid escape sequence".to_string()),
                    }
                }
                0x00..=0x1f => return Err("unescaped control character in string".to_string()),
                other => out.push(other),
            }
        }
    }

    fn parse_hex4(&mut self) -> Result<u16, String> {
        let mut value: u16 = 0;
        for _ in 0..4 {
            let b = self.next().ok_or_else(|| "truncated unicode escape".to_string())?;
            let digit = match b {
                b'0'..=b'9' => (b - b'0') as u16,
                b'a'..=b'f' => (b - b'a' + 10) as u16,
                b'A'..=b'F' => (b - b'A' + 10) as u16,
                _ => return Err("invalid hex digit in unicode escape".to_string()),
            };
            value = (value << 4) | digit;
        }
        Ok(value)
    }

    fn parse_number(&mut self) -> Result<f64, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err("invalid JSON number".to_string()),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err("invalid JSON number fraction".to_string());
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e') | Some(b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+') | Some(b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err("invalid JSON number exponent".to_string());
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        let raw = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| "invalid JSON number".to_string())?;
        let value = raw
            .parse::<f64>()
            .map_err(|_| "invalid JSON number".to_string())?;
        if !value.is_finite() {
            return Err("JSON number is not finite".to_string());
        }
        Ok(value)
    }

    fn parse_array(&mut self, depth: usize) -> Result<JsonValue, String> {
        if self.next() != Some(b'[') {
            return Err("expected array".to_string());
        }
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            let value = self.parse_value(depth + 1)?;
            items.push(value);
            self.skip_ws();
            match self.next() {
                Some(b',') => continue,
                Some(b']') => break,
                _ => return Err("expected ',' or ']' in array".to_string()),
            }
        }
        Ok(JsonValue::Array(items))
    }

    fn parse_object(&mut self, depth: usize) -> Result<JsonValue, String> {
        if self.next() != Some(b'{') {
            return Err("expected object".to_string());
        }
        let mut pairs = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(pairs));
        }
        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err("expected string key in object".to_string());
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.next() != Some(b':') {
                return Err("expected ':' after object key".to_string());
            }
            let value = self.parse_value(depth + 1)?;
            pairs.push((key, value));
            self.skip_ws();
            match self.next() {
                Some(b',') => continue,
                Some(b'}') => break,
                _ => return Err("expected ',' or '}' in object".to_string()),
            }
        }
        Ok(JsonValue::Object(pairs))
    }
}

fn write_json_string(value: &str, out: &mut String) {
    out.push('"');
    out.push_str(&engine_json::escape(value));
    out.push('"');
}

fn write_json_value(value: &JsonValue, out: &mut String) {
    match value {
        JsonValue::Null => out.push_str("null"),
        JsonValue::Bool(true) => out.push_str("true"),
        JsonValue::Bool(false) => out.push_str("false"),
        JsonValue::Number(n) => {
            if n.fract() == 0.0
                && *n >= (i64::MIN as f64)
                && *n <= (i64::MAX as f64)
                && n.abs() < 9.0e15
            {
                out.push_str(&format!("{}", *n as i64));
            } else {
                out.push_str(&format!("{}", n));
            }
        }
        JsonValue::String(s) => write_json_string(s, out),
        JsonValue::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_value(item, out);
            }
            out.push(']');
        }
        JsonValue::Object(pairs) => {
            out.push('{');
            for (i, (key, val)) in pairs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_string(key, out);
                out.push(':');
                write_json_value(val, out);
            }
            out.push('}');
        }
    }
}

fn json_value_to_string(value: &JsonValue) -> String {
    let mut out = String::new();
    write_json_value(value, &mut out);
    out
}

fn json_str(s: &str) -> JsonValue {
    JsonValue::String(s.to_string())
}

fn json_num_i(n: i64) -> JsonValue {
    JsonValue::Number(n as f64)
}

fn json_num_u(n: u64) -> JsonValue {
    JsonValue::Number(n as f64)
}

fn json_bool(b: bool) -> JsonValue {
    JsonValue::Bool(b)
}

fn json_str_array(values: &[String]) -> JsonValue {
    JsonValue::Array(values.iter().map(|s| json_str(s)).collect())
}

fn jobj(pairs: Vec<(&str, JsonValue)>) -> JsonValue {
    JsonValue::Object(
        pairs
            .into_iter()
            .map(|(k, v)| (k.to_string(), v))
            .collect(),
    )
}

// ---------------------------------------------------------------------------
// Bounded line reader
// ---------------------------------------------------------------------------

enum LineMsg {
    Line(String),
    Oversize,
    InvalidUtf8,
    Eof,
}

struct LineReader<R: Read> {
    reader: R,
    buf: Vec<u8>,
    discarding: bool,
    events: VecDeque<LineMsg>,
    eof: bool,
}

impl<R: Read> LineReader<R> {
    fn new(reader: R) -> Self {
        LineReader {
            reader,
            buf: Vec::new(),
            discarding: false,
            events: VecDeque::new(),
            eof: false,
        }
    }

    fn next_msg(&mut self) -> LineMsg {
        loop {
            if let Some(msg) = self.events.pop_front() {
                return msg;
            }
            if self.eof {
                return LineMsg::Eof;
            }
            let mut chunk = [0u8; 4096];
            let n = match self.reader.read(&mut chunk) {
                Ok(0) => {
                    self.eof = true;
                    if self.discarding {
                        self.discarding = false;
                        self.events.push_back(LineMsg::Oversize);
                    } else if !self.buf.is_empty() {
                        let bytes = std::mem::take(&mut self.buf);
                        self.push_line_bytes(bytes);
                    }
                    self.events.push_back(LineMsg::Eof);
                    continue;
                }
                Ok(n) => n,
                Err(ref err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    self.eof = true;
                    if self.discarding {
                        self.discarding = false;
                        self.events.push_back(LineMsg::Oversize);
                    } else if !self.buf.is_empty() {
                        let bytes = std::mem::take(&mut self.buf);
                        self.push_line_bytes(bytes);
                    }
                    self.events.push_back(LineMsg::Eof);
                    continue;
                }
            };
            for &b in &chunk[..n] {
                if self.discarding {
                    if b == b'\n' {
                        self.discarding = false;
                        self.events.push_back(LineMsg::Oversize);
                    }
                    continue;
                }
                if b == b'\n' {
                    let mut bytes = std::mem::take(&mut self.buf);
                    if bytes.last() == Some(&b'\r') {
                        bytes.pop();
                    }
                    self.push_line_bytes(bytes);
                } else {
                    self.buf.push(b);
                    if self.buf.len() > MAX_MESSAGE_BYTES {
                        self.buf.clear();
                        self.discarding = true;
                    }
                }
            }
        }
    }

    fn push_line_bytes(&mut self, bytes: Vec<u8>) {
        if bytes.is_empty() {
            return;
        }
        match String::from_utf8(bytes) {
            Ok(s) => self.events.push_back(LineMsg::Line(s)),
            Err(_) => self.events.push_back(LineMsg::InvalidUtf8),
        }
    }
}

// ---------------------------------------------------------------------------
// Renderer protocol
// ---------------------------------------------------------------------------

struct Emitter {
    seq: u64,
}

impl Emitter {
    fn new() -> Self {
        Emitter { seq: 0 }
    }

    fn envelope(&mut self, id: Option<&str>, kind: &str, payload: JsonValue) -> String {
        self.seq = self.seq.wrapping_add(1);
        let obj = JsonValue::Object(vec![
            (
                "id".to_string(),
                match id {
                    Some(s) => JsonValue::String(s.to_string()),
                    None => JsonValue::Null,
                },
            ),
            ("type".to_string(), json_str(kind)),
            ("payload".to_string(), payload),
            ("seq".to_string(), json_num_u(self.seq)),
            ("pid".to_string(), json_num_i(std::process::id() as i64)),
        ]);
        json_value_to_string(&obj)
    }

    fn response(&mut self, id: Option<&str>, payload: JsonValue) -> String {
        self.envelope(id, "response", payload)
    }

    fn error(&mut self, id: Option<&str>, code: &str, message: &str) -> String {
        self.envelope(
            id,
            "error",
            jobj(vec![
                ("ok", json_bool(false)),
                ("code", json_str(code)),
                ("message", json_str(message)),
            ]),
        )
    }
}

fn write_line(stdout: &mut io::StdoutLock<'_>, line: &str) -> bool {
    if line.len() > MAX_OUTPUT_BYTES {
        let err = json_value_to_string(&jobj(vec![
            ("id", JsonValue::Null),
            ("type", json_str("error")),
            ("payload", jobj(vec![
                ("ok", json_bool(false)),
                ("code", json_str("oversize_response")),
                ("message", json_str("renderer response exceeds maximum message size")),
            ])),
        ]));
        let _ = writeln!(stdout, "{}", err);
        let _ = stdout.flush();
        return false;
    }
    if writeln!(stdout, "{}", line).is_err() {
        return false;
    }
    let _ = stdout.flush();
    true
}

fn now_millis() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

fn truncate_chars(s: &str, max: usize) -> String {
    if s.len() <= max {
        return s.to_string();
    }
    let mut out = String::new();
    for ch in s.chars() {
        if out.len() + ch.len_utf8() > max {
            break;
        }
        out.push(ch);
    }
    out
}

fn string_field<'a>(obj: &'a [(String, JsonValue)], keys: &[&str]) -> Option<&'a str> {
    for key in keys {
        if let Some(JsonValue::String(s)) = obj_get(obj, key) {
            return Some(s.as_str());
        }
    }
    None
}

fn num_field(obj: &[(String, JsonValue)], keys: &[&str]) -> Option<f64> {
    for key in keys {
        if let Some(JsonValue::Number(n)) = obj_get(obj, key) {
            if n.is_finite() {
                return Some(*n);
            }
        }
    }
    None
}

struct ParsedOps {
    eval_scripts: Vec<String>,
    extra_css: String,
}

fn parse_ops(value: Option<&JsonValue>) -> Result<ParsedOps, String> {
    let mut ops = ParsedOps {
        eval_scripts: Vec::new(),
        extra_css: String::new(),
    };
    let Some(value) = value else {
        return Ok(ops);
    };
    let items = match value {
        JsonValue::Null => return Ok(ops),
        JsonValue::Array(items) => items,
        _ => return Err("ops must be an array".to_string()),
    };
    if items.len() > MAX_OPS {
        return Err(format!("too many ops (max {MAX_OPS})"));
    }
    for item in items {
        match item {
            JsonValue::String(script) => {
                if script.len() > MAX_SCRIPT_BYTES {
                    return Err("op script exceeds size limit".to_string());
                }
                ops.eval_scripts.push(script.clone());
            }
            JsonValue::Object(obj) => {
                let name = string_field(obj, &["op", "type", "name"])
                    .unwrap_or("eval")
                    .to_ascii_lowercase();
                match name.as_str() {
                    "eval" | "script" | "js" => {
                        let script = string_field(obj, &["script", "code", "source"])
                            .ok_or_else(|| "eval op requires a string script".to_string())?;
                        if script.len() > MAX_SCRIPT_BYTES {
                            return Err("op script exceeds size limit".to_string());
                        }
                        ops.eval_scripts.push(script.to_string());
                    }
                    "css" | "style" => {
                        let css = string_field(obj, &["css", "style", "content"])
                            .ok_or_else(|| "style op requires a string css field".to_string())?;
                        if css.len() > MAX_CSS_BYTES {
                            return Err("op css exceeds size limit".to_string());
                        }
                        if ops.extra_css.len() + css.len() > MAX_CSS_BYTES {
                            return Err("total op css exceeds size limit".to_string());
                        }
                        ops.extra_css.push_str(css);
                        ops.extra_css.push('\n');
                    }
                    other => {
                        return Err(format!("unknown render op: {other}"));
                    }
                }
            }
            _ => return Err("ops entries must be strings or objects".to_string()),
        }
    }
    Ok(ops)
}

struct RenderOutput {
    payload: JsonValue,
    scene_bytes: usize,
    box_count: usize,
}

fn render_document(
    html: &str,
    url: &str,
    width: f64,
    height: f64,
    ops: ParsedOps,
) -> Result<RenderOutput, String> {
    let doc = Document::parse(html);
    let doc_rc = Rc::new(RefCell::new(doc));
    let mut host = js::JsHost::default();

    let inline = {
        let doc_ref = doc_rc.borrow();
        js::inline_scripts(&doc_ref)
    };
    let mut script_count = inline.len();
    let mut script_errors: Vec<String> = Vec::new();
    if !inline.is_empty() {
        let entries: Vec<js::ScriptEntry> =
            inline.into_iter().map(js::ScriptEntry::page).collect();
        let navs = js::run_scripts_with_content(doc_rc.clone(), url, &mut host, &entries);
        if !navs.is_empty() {
            host.navigations.extend(navs);
        }
    }
    for script in &ops.eval_scripts {
        script_count += 1;
        if let Err(err) = js::eval_in_realm(doc_rc.clone(), url, &mut host, script) {
            script_errors.push(truncate_chars(&err, 512));
        }
    }

    let scene: Scene = {
        let doc_ref = doc_rc.borrow();
        layout::layout_with_css_sized(&doc_ref, width as f32, height as f32, &ops.extra_css)
    };
    let scene_json = scene.to_json();
    let scene_value = parse_json(&scene_json)
        .map_err(|e| format!("engine scene JSON was not parseable: {e}"))?;

    let mut errors: Vec<String> = script_errors;
    if let Some(last) = &host.last_error {
        errors.push(truncate_chars(last, 512));
    }
    errors.truncate(32);
    let logs: Vec<String> = host
        .logs
        .iter()
        .take(MAX_LOGS)
        .map(|l| truncate_chars(l, 1024))
        .collect();
    let alerts: Vec<String> = host
        .alerts
        .iter()
        .take(MAX_LOGS)
        .map(|l| truncate_chars(l, 1024))
        .collect();
    let box_count = scene.boxes.len();
    let scene_height = scene.height;
    let scene_width = scene.width;

    let payload = jobj(vec![
        ("ok", json_bool(true)),
        ("method", json_str("render")),
        ("renderer", json_str("sandbox_renderer")),
        ("url", json_str(url)),
        ("width", json_num_u(scene_width.round().max(0.0) as u64)),
        ("height", JsonValue::Number(scene_height as f64)),
        ("boxCount", json_num_u(box_count as u64)),
        ("scriptCount", json_num_u(script_count as u64)),
        ("scene", scene_value),
        ("logs", json_str_array(&logs)),
        ("alerts", json_str_array(&alerts)),
        ("errors", json_str_array(&errors)),
    ]);
    Ok(RenderOutput {
        payload,
        scene_bytes: scene_json.len(),
        box_count,
    })
}

fn hello_payload() -> JsonValue {
    jobj(vec![
        ("ok", json_bool(true)),
        ("renderer", json_str("sandbox_renderer")),
        ("rendererVersion", json_str(env!("CARGO_PKG_VERSION"))),
        ("protocol", json_num_u(RENDERER_PROTOCOL_VERSION as u64)),
        (
            "capabilities",
            jobj(vec![
                ("html", json_bool(true)),
                ("js", json_bool(true)),
                ("layout", json_bool(true)),
                ("scene", json_bool(true)),
                ("ops", json_bool(true)),
                ("resourceBroker", json_bool(true)),
                (
                    "limits",
                    jobj(vec![
                        ("maxHtmlBytes", json_num_u(MAX_HTML_BYTES as u64)),
                        ("maxMessageBytes", json_num_u(MAX_MESSAGE_BYTES as u64)),
                        ("maxOps", json_num_u(MAX_OPS as u64)),
                        ("maxScriptBytes", json_num_u(MAX_SCRIPT_BYTES as u64)),
                    ]),
                ),
            ]),
        ),
        ("pid", json_num_i(std::process::id() as i64)),
        ("timestampMs", json_num_u(now_millis() as u64)),
    ])
}

struct RendererState {
    last_url: String,
    render_count: u64,
    resource_seq: u64,
}

impl RendererState {
    fn new() -> Self {
        RendererState {
            last_url: "about:blank".to_string(),
            render_count: 0,
            resource_seq: 0,
        }
    }
}

enum Action {
    Reply(JsonValue),
    ReplyError(&'static str, String),
    ResourceFetch {
        original_id: Option<String>,
        payload: JsonValue,
    },
    Shutdown(JsonValue),
    None,
}

fn handle_render_request(obj: &[(String, JsonValue)]) -> Action {
    let html = match obj_get(obj, "html") {
        Some(JsonValue::String(s)) => s.clone(),
        None | Some(JsonValue::Null) => String::new(),
        Some(_) => return Action::ReplyError("invalid_request", "html must be a string".to_string()),
    };
    if html.len() > MAX_HTML_BYTES {
        return Action::ReplyError("html_too_large",
            format!("html exceeds {MAX_HTML_BYTES} bytes"),
        );
    }
    let url_raw = string_field(obj, &["url", "documentUrl"])
        .unwrap_or("about:blank")
        .trim()
        .to_string();
    if url_raw.len() > MAX_URL_BYTES {
        return Action::ReplyError("invalid_url",
            format!("url exceeds {MAX_URL_BYTES} bytes"),
        );
    }
    let url = if url_raw.is_empty() {
        "about:blank".to_string()
    } else {
        url_raw
    };
    let width = num_field(obj, &["width", "viewportWidth"])
        .unwrap_or(800.0)
        .clamp(200.0, 4096.0);
    let height = num_field(obj, &["height", "viewportHeight"])
        .unwrap_or(844.0)
        .clamp(200.0, 8192.0);
    let ops = match parse_ops(obj_get(obj, "ops")) {
        Ok(ops) => ops,
        Err(err) => return Action::ReplyError("invalid_ops", err),
    };
    let result = catch_unwind(AssertUnwindSafe(|| {
        render_document(&html, &url, width, height, ops)
    }));
    match result {
        Ok(Ok(out)) => {
            if out.scene_bytes > MAX_OUTPUT_BYTES / 2 {
                Action::ReplyError("scene_too_large",
                    format!(
                        "scene JSON ({} bytes, {} boxes) exceeds renderer output budget",
                        out.scene_bytes, out.box_count
                    ),
                )
            } else {
                Action::Reply(out.payload)
            }
        }
        Ok(Err(err)) => Action::ReplyError("render_failed", err),
        Err(_) => Action::ReplyError("render_panicked",
            "engine panicked while rendering document".to_string(),
        ),
    }
}

fn dispatch(obj: &[(String, JsonValue)], state: &mut RendererState) -> Action {
    let envelope_type = obj_get(obj, "type").and_then(|v| v.as_str());
    let id = match obj_get(obj, "id") {
        None | Some(JsonValue::Null) => None,
        Some(JsonValue::String(s)) if !s.is_empty() && s.len() <= 256 => Some(s.clone()),
        Some(_) => return Action::ReplyError("invalid_id", "id must be a non-empty string".to_string()),
    };

    // Direct protocol style: {"id":"1","cmd":"render", ...fields}
    if envelope_type.is_none() {
        let cmd = match string_field(obj, &["cmd", "method", "command", "action"]) {
            Some(c) if !c.is_empty() => c.to_ascii_lowercase(),
            _ => {
                return Action::ReplyError("invalid_request",
                    "missing type or command field".to_string(),
                )
            }
        };
        return dispatch_command(&cmd, obj, id, state, true);
    }

    let kind = envelope_type.unwrap();
    let payload_map = obj_get(obj, "payload").and_then(|v| v.as_object());
    match kind {
        "hello" => Action::Reply(hello_payload()),
        "ping" | "pong" => Action::Reply(jobj(vec![
            ("ok", json_bool(true)),
            ("pong", json_bool(true)),
            ("renderer", json_str("sandbox_renderer")),
            ("protocol", json_num_u(RENDERER_PROTOCOL_VERSION as u64)),
        ])),
        "shutdown" => Action::Shutdown(jobj(vec![
            ("ok", json_bool(true)),
            ("shuttingDown", json_bool(true)),
            ("renderer", json_str("sandbox_renderer")),
        ])),
        "event" => Action::None,
        "request" => {
            let payload = payload_map.unwrap_or(&[]);
            let method = string_field(payload, &["method", "cmd", "command"])
                .unwrap_or("")
                .to_ascii_lowercase();
            if method.is_empty() {
                return Action::ReplyError("invalid_request",
                    "request payload requires a method".to_string(),
                );
            }
            dispatch_command(&method, payload, id, state, false)
        }
        other => Action::ReplyError("unknown_type",
            format!("unknown renderer envelope type: {other}"),
        ),
    }
}

fn dispatch_command(
    command: &str,
    fields: &[(String, JsonValue)],
    id: Option<String>,
    state: &mut RendererState,
    direct: bool,
) -> Action {
    match command {
        "hello" => Action::Reply(hello_payload()),
        "ping" => Action::Reply(jobj(vec![
            ("ok", json_bool(true)),
            ("pong", json_bool(true)),
            ("renderer", json_str("sandbox_renderer")),
            ("protocol", json_num_u(RENDERER_PROTOCOL_VERSION as u64)),
        ])),
        "render" => {
            let action = handle_render_request(fields);
            if let Action::Reply(ref payload) = action {
                state.render_count += 1;
                if let Some(url) = payload.get("url").and_then(|v| v.as_str()) {
                    state.last_url = url.to_string();
                }
                let mut payload = payload.clone();
                if let JsonValue::Object(pairs) = &mut payload {
                    pairs.insert(
                        0,
                        (
                            "renderCount".to_string(),
                            json_num_u(state.render_count),
                        ),
                    );
                }
                return Action::Reply(payload);
            }
            action
        }
        "navigate" => {
            let url = string_field(fields, &["url"])
                .unwrap_or("")
                .trim()
                .to_string();
            if url.is_empty() {
                return Action::ReplyError("invalid_url", "navigate requires a url".to_string());
            }
            if url.len() > MAX_URL_BYTES {
                return Action::ReplyError("invalid_url",
                    format!("url exceeds {MAX_URL_BYTES} bytes"),
                );
            }
            state.last_url = url.clone();
            Action::Reply(jobj(vec![
                ("ok", json_bool(true)),
                ("method", json_str("navigate")),
                ("renderer", json_str("sandbox_renderer")),
                ("url", json_str(&url)),
            ]))
        }
        "command" => {
            let name = string_field(fields, &["command", "cmd"])
                .unwrap_or("")
                .to_ascii_lowercase();
            match name.as_str() {
                "ping" | "self-test" => Action::Reply(jobj(vec![
                    ("ok", json_bool(true)),
                    ("method", json_str("command")),
                    ("command", json_str(&name)),
                    ("renderer", json_str("sandbox_renderer")),
                    ("protocol", json_num_u(RENDERER_PROTOCOL_VERSION as u64)),
                    ("renderCount", json_num_u(state.render_count)),
                ])),
                "" => Action::ReplyError("invalid_request",
                    "command request requires a command name".to_string(),
                ),
                other => Action::Reply(jobj(vec![
                    ("ok", json_bool(true)),
                    ("method", json_str("command")),
                    ("command", json_str(other)),
                    ("renderer", json_str("sandbox_renderer")),
                    ("acknowledged", json_bool(true)),
                ])),
            }
        }
        "resource.fetch" | "net.fetch" | "fetch" => {
            let url = string_field(fields, &["url"]).unwrap_or("").trim().to_string();
            if url.is_empty() {
                return Action::ReplyError("invalid_url",
                    "resource.fetch requires a url".to_string(),
                );
            }
            let method = string_field(fields, &["httpMethod", "http_method", "verb"])
                .unwrap_or("GET")
                .to_ascii_uppercase();
            let resource_type = string_field(fields, &["resourceType", "resource_type"]);
            let headers = obj_get(fields, "headers")
                .cloned()
                .unwrap_or_else(|| JsonValue::Object(Vec::new()));
            let request_payload = jobj(vec![
                ("method", json_str("net.fetch")),
                ("url", json_str(&url)),
                ("httpMethod", json_str(&method)),
                ("resourceType", json_str(resource_type.unwrap_or("fetch"))),
                ("headers", headers),
            ]);
            state.resource_seq += 1;
            Action::ResourceFetch {
                original_id: id,
                payload: request_payload,
            }
        }
        "resource.request" => {
            let method = string_field(fields, &["resourceMethod", "resource_method"])
                .unwrap_or("")
                .to_string();
            if method.is_empty() {
                return Action::ReplyError("invalid_request",
                    "resource.request requires resourceMethod".to_string(),
                );
            }
            let mut pairs: Vec<(String, JsonValue)> = vec![("method".to_string(), json_str(&method))];
            for (k, v) in fields {
                if k != "method" && k != "resourceMethod" && k != "resource_method" {
                    pairs.push((k.clone(), v.clone()));
                }
            }
            state.resource_seq += 1;
            Action::ResourceFetch {
                original_id: id,
                payload: JsonValue::Object(pairs),
            }
        }
        "state" | "get-state" => Action::Reply(jobj(vec![
            ("ok", json_bool(true)),
            ("renderer", json_str("sandbox_renderer")),
            ("url", json_str(&state.last_url)),
            ("renderCount", json_num_u(state.render_count)),
            (
                "protocol",
                json_num_u(RENDERER_PROTOCOL_VERSION as u64),
            ),
            ("direct", json_bool(direct)),
        ])),
        other => Action::ReplyError("unknown_method",
            format!("unknown renderer method: {other}"),
        ),
    }
}

fn resource_request_id(seq: u64) -> String {
    format!("engine-res-{seq}")
}

fn forward_resource_fetch<R: Read>(
    pid: u32,
    seq: u64,
    payload: JsonValue,
    reader: &mut LineReader<R>,
    stdout: &mut io::StdoutLock<'_>,
    header: &str,
) -> Option<(bool, JsonValue)> {
    let req_id = resource_request_id(seq);
    let request = jobj(vec![
        ("id", json_str(&req_id)),
        ("type", json_str("request")),
        ("payload", payload),
        ("seq", json_num_u(seq)),
        ("pid", json_num_i(pid as i64)),
    ]);
    if !write_line(stdout, &json_value_to_string(&request)) {
        return None;
    }
    let _ = header;
    loop {
        match reader.next_msg() {
            LineMsg::Line(line) => {
                let value = match parse_json(&line) {
                    Ok(v) => v,
                    Err(_) => continue,
                };
                let Some(obj) = value.as_object() else {
                    continue;
                };
                let reply_id = obj_get(obj, "id").and_then(|v| v.as_str());
                if reply_id != Some(req_id.as_str()) {
                    continue;
                }
                let kind = obj_get(obj, "type").and_then(|v| v.as_str()).unwrap_or("");
                let payload = obj_get(obj, "payload")
                    .cloned()
                    .unwrap_or(JsonValue::Null);
                match kind {
                    "response" => return Some((true, payload)),
                    "error" => return Some((false, payload)),
                    _ => continue,
                }
            }
            LineMsg::Oversize => continue,
            LineMsg::InvalidUtf8 => continue,
            LineMsg::Eof => return None,
        }
    }
}

fn handle_line<R: Read>(
    line: &str,
    reader: &mut LineReader<R>,
    stdout: &mut io::StdoutLock<'_>,
    state: &mut RendererState,
    emitter: &mut Emitter,
) -> bool {
    let value = match parse_json(line) {
        Ok(value) => value,
        Err(err) => {
            let msg = emitter.error(None, "malformed", &format!("invalid JSON: {err}"));
            return write_line(stdout, &msg);
        }
    };
    let Some(obj) = value.as_object() else {
        let msg = emitter.error(None, "malformed", "message must be a JSON object");
        return write_line(stdout, &msg);
    };
    // Validate id early so error responses can echo valid ids.
    let id = match obj_get(obj, "id") {
        None | Some(JsonValue::Null) => None,
        Some(JsonValue::String(s)) if !s.is_empty() && s.len() <= 256 => Some(s.clone()),
        Some(_) => None,
    };
    match dispatch(obj, state) {
        Action::Reply(payload) => {
            let msg = emitter.response(id.as_deref(), payload);
            write_line(stdout, &msg)
        }
        Action::ReplyError(code, message) => {
            let msg = emitter.error(id.as_deref(), &code, &message);
            write_line(stdout, &msg)
        }
        Action::ResourceFetch {
            original_id,
            payload,
        } => {
            let pid = std::process::id();
            let seq = state.resource_seq;
            match forward_resource_fetch(pid, seq, payload, reader, stdout, line) {
                Some((true, reply_payload)) => {
                    let msg = emitter.response(original_id.as_deref(), reply_payload);
                    write_line(stdout, &msg)
                }
                Some((false, err_payload)) => {
                    let code = err_payload
                        .get("code")
                        .and_then(|v| v.as_str())
                        .unwrap_or("resource_denied")
                        .to_string();
                    let message = err_payload
                        .get("message")
                        .and_then(|v| v.as_str())
                        .or_else(|| err_payload.get("error").and_then(|v| v.as_str()))
                        .unwrap_or("resource request denied by host")
                        .to_string();
                    let msg = emitter.error(original_id.as_deref(), &code, &message);
                    write_line(stdout, &msg)
                }
                None => {
                    let msg = emitter.error(
                        original_id.as_deref(),
                        "host_unavailable",
                        "host closed input while waiting for resource response",
                    );
                    write_line(stdout, &msg)
                }
            }
        }
        Action::Shutdown(payload) => {
            let msg = emitter.response(id.as_deref(), payload);
            let ok = write_line(stdout, &msg);
            let _ = ok;
            return false;
        }
        Action::None => true,
    }
}

fn usage() {
    println!(
        "sandbox_renderer - bounded JSON-lines engine renderer worker for sandbox_helper\n\n\
         Reads JSON-lines envelopes on stdin and writes envelope responses on stdout.\n\
         Commands: hello, ping, render {{url?, html, width?, height?, ops?}}, navigate,\n\
         command, resource.fetch, shutdown. Designed to run under sandbox_helper --worker.\n\n\
         Environment:\n  \
           SANDBOX_RENDERER_MAX_HTML_BYTES  (informational; fixed compile-time cap {MAX_HTML_BYTES})\n"
    );
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "--help" || a == "-h") {
        usage();
        return;
    }
    eprintln!(
        "sandbox_renderer: starting pid={} protocol={RENDERER_PROTOCOL_VERSION}",
        std::process::id()
    );
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = LineReader::new(stdin.lock());
    let mut state = RendererState::new();
    let mut emitter = Emitter::new();
    loop {
        let msg = reader.next_msg();
        let stdout_lock = stdout.lock();
        let mut out = stdout_lock;
        match msg {
            LineMsg::Line(line) => {
                if !handle_line(&line, &mut reader, &mut out, &mut state, &mut emitter) {
                    break;
                }
            }
            LineMsg::Oversize => {
                let err = emitter.error(
                    None,
                    "oversize",
                    "input line exceeds maximum message size (1048576 bytes)",
                );
                if !write_line(&mut out, &err) {
                    break;
                }
            }
            LineMsg::InvalidUtf8 => {
                let err = emitter.error(None, "malformed", "input line is not valid UTF-8");
                if !write_line(&mut out, &err) {
                    break;
                }
            }
            LineMsg::Eof => break,
        }
    }
    eprintln!("sandbox_renderer: exiting render_count={}", state.render_count);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_and_rejects_json_safely() {
        assert!(parse_json("{\"a\":1}").is_ok());
        assert!(parse_json("{").is_err());
        assert!(parse_json(&"[".repeat(MAX_JSON_DEPTH + 5)).is_err());
    }

    #[test]
    fn render_produces_scene_boxes_and_runs_scripts() {
        let html = r#"<html><body><h1 id="t">Hello</h1><script>
            document.getElementById('t').textContent = 'Changed';
        </script></body></html>"#;
        let out = render_document(
            html,
            "https://example.test/",
            390.0,
            844.0,
            ParsedOps {
                eval_scripts: vec![],
                extra_css: String::new(),
            },
        )
        .expect("render");
        let payload = json_value_to_string(&out.payload);
        assert!(payload.contains("\"boxCount\""));
        assert!(payload.contains("Changed"), "payload={payload}");
    }
}

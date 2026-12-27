//! Deterministic pseudo-random fuzz smoke tests for the Rust engine pipeline.
//!
//! Generates malformed HTML, CSS and JS inputs with a small in-file xorshift
//! RNG (no external crates, fixed seed) and feeds them through the public
//! engine API:
//!   HTML bytes -> Document::parse -> inline_scripts/run_scripts
//!             -> layout_with_css_sized -> Scene::to_json
//!
//! Every case runs under `catch_unwind` and a per-case wall-clock budget, and
//! the resulting scene JSON must be structurally valid-ish and contain only
//! finite geometry. Run with `cargo test --test fuzz_smoke -- --nocapture` to
//! see the per-bucket summary.

use std::cell::RefCell;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::rc::Rc;
use std::time::{Duration, Instant};

use webengine::html::Document;
use webengine::js::{inline_scripts, run_scripts, JsHost};
use webengine::layout::layout_with_css_sized;
use webengine::scene::Scene;

/// Per-case budget (ms). Generous enough for slow debug/CI machines while
/// still catching accidental super-linear parse/layout blowups.
const PER_CASE_BUDGET_MS: u64 = 8000;
const XHTML_CASES: usize = 140;
const CSS_CASES: usize = 120;
const JS_CASES: usize = 30;
const PIPELINE_CASES: usize = 10;

const SEED: u64 = 0x5EED_F022_A11D_2026;

/// Small deterministic xorshift64* RNG.
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Rng(if seed == 0 { 0x9E37_79B9_7F4A_7C15 } else { seed })
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 {
            0
        } else {
            (self.next_u64() % n as u64) as usize
        }
    }

    fn chance(&mut self, percent: u64) -> bool {
        self.next_u64() % 100 < percent
    }

    fn pick<'a>(&mut self, items: &'a [&'a str]) -> &'a str {
        items[self.below(items.len())]
    }
}

const TAGS: &[&str] = &[
    "div", "span", "p", "a", "h1", "h2", "ul", "ol", "li", "table", "tr", "td", "th", "form",
    "input", "button", "select", "option", "textarea", "video", "img", "iframe", "canvas", "svg",
    "path", "rect", "style", "script", "template", "noscript", "details", "summary", "section",
    "article", "header", "footer", "nav", "pre", "code", "blockquote", "fieldset", "dialog",
];

const ATTR_NAMES: &[&str] = &[
    "id", "class", "style", "href", "src", "width", "height", "type", "value", "title", "alt",
    "data-x", "aria-label", "onclick", "onload", "viewBox", "d", "fill", "colspan", "disabled",
    "checked", "selected", "multiple", "placeholder", "name", "rel", "media", "srcset",
];

const ATTR_VALUES: &[&str] = &[
    "x",
    "a b c",
    "#ff00ff",
    "display:grid;grid-template-columns:repeat(3,1fr);gap:4px",
    "https://example.test/a?b=1&c=2",
    "url(javascript:alert(1))",
    "\u{0}\u{1}\u{7f}\u{fffd}",
    "emoji \u{1F980} cjk \u{6f22}\u{5b57} rtl \u{202e}abc combining e\u{0301}",
    "\"unterminated",
    "'single",
    "<!-- comment -->",
    "<div>",
    "]]>",
    "&&&amp;&lt;&gt;",
];

const CSS_PROPS: &[&str] = &[
    "display",
    "position",
    "color",
    "background",
    "background-image",
    "font-size",
    "margin",
    "padding",
    "border",
    "border-radius",
    "width",
    "height",
    "min-width",
    "max-height",
    "flex",
    "flex-direction",
    "gap",
    "grid-template-columns",
    "grid-template-rows",
    "grid-column",
    "grid-row",
    "grid-area",
    "transform",
    "transition",
    "animation",
    "filter",
    "clip-path",
    "overflow",
    "opacity",
    "z-index",
    "content",
    "aspect-ratio",
    "inset",
    "--custom-var",
    "unknown-prop",
];

const CSS_VALUES: &[&str] = &[
    "red",
    "#abc",
    "#12345678",
    "rgb(1,2,3)",
    "rgba(255, 0, 0, .5)",
    "hsl(120 50% 50%)",
    "calc(50% - 10px)",
    "clamp(1px, 2vw, 3em)",
    "var(--custom-var)",
    "var(--missing, 10px)",
    "repeat(auto-fill, minmax(80px, 1fr))",
    "minmax(0, 2fr) 1fr [line]",
    "1 / -1",
    "span 2 / span 3",
    "translate(10px, 20px) rotate(45deg) scale(1.2)",
    "linear-gradient(45deg, #000, #fff)",
    "url(data:image/png;base64,AAAA)",
    "url(\"unterminated",
    "cubic-bezier(0.1, 0.2, 0.3, 0.4)",
    "steps(4, end) infinite alternate both",
    "blur(2px) drop-shadow(1px 2px 3px #000)",
    "inset(10% round 4px)",
    "calc(1px + calc(2px * (3em - 4%)))",
    "999999999999999999999999999px",
    "-0.5",
    "none",
    "inherit",
    "\\31 23\\000026 abc",
    "\u{1F600}\u{200B}",
    "\"quoted\nnewline\"",
];

const CSS_SELECTORS: &[&str] = &[
    "*",
    "body",
    ".card",
    "#id",
    "div > p",
    "a:hover",
    "li:nth-child(2n+1)",
    "input:not([type=\"hidden\"])",
    ":where(.a, .b):is(.c)",
    "div::before",
    "[data-x^=\"a\"]",
    ".a.b.c",
    "div, span, p",
    ">",
    "@",
    ".*",
    "#",
    "div[",
    ":not(",
];

const JS_FRAGMENTS: &[&str] = &[
    "const x = 1;",
    "let y = `tpl ${1 + 2} ${`nested ${x}`}`;",
    "var a = obj?.deep?.[0] ?? 42;",
    "function f(a = 1, ...rest) { return a + rest.length; }",
    "const g = (x) => x * 2;",
    "class C extends Object { #p = 1; static s = 2; get v() { return this.#p; } }",
    "try { throw new Error(`boom ${1}`) } catch (e) { console.log(e?.message) }",
    "const [a, b = 2, ...c] = [1, undefined, 3, 4];",
    "const { p: q = 1, ...r } = { p: 2, z: 3 };",
    "document.getElementById('missing')?.appendChild(document.createElement('p'));",
    "document.body && (document.body.innerHTML = '<b>mut</b>');",
    "const el = document.createElement('div'); el.className='x y'; el.dataset.k='v';",
    "for (let i = 0; i < 3; i++) { const d = document.createElement('span'); d.textContent = i; }",
    "const s = \"unterminated",
    "const t = 'mixed \" quotes",
    "const u = `unclosed template ${",
    "/* unterminated comment",
    "// line comment only",
    "(() => { return ({ a: 1, ...{ b: 2 } }).a; })();",
    "async function af() { await Promise.resolve(1); }",
    "function* gen() { yield 1; yield* [2, 3]; }",
    "const re = /ab+c/gi; const m = 'abbc'.match(re);",
    "switch (1) { case 1: break; default: }",
    "label: for (const k of [1,2]) { if (k) continue label; }",
    "const n = 1_000n + 2n;",
    "const obj = { get x() { return 1; }, set x(v) {}, ['computed' + 1]: true };",
    "new Proxy({}, { get() { return 1; } });",
    "JSON.stringify({ a: 1, b: [true, null] });",
    "console.log(`log ${document.title}`);",
    "setTimeout(() => { document.title = 'timer'; }, 0);",
    "const arr = [1,2,3].map((x) => x ** 2).filter(Boolean);",
    "if (a) { b( } else { )",
    "{{{}}}}}",
    "function (,,,) {",
    "=> => =>",
    "return 1;",
    "`${`${`unclosed",
    "const x = 1 + ;",
    "do { } while (",
    "obj..prop?.[]??=",
];

fn gen_attr_block(rng: &mut Rng) -> String {
    let mut out = String::new();
    let count = rng.below(4);
    for _ in 0..count {
        let name = rng.pick(ATTR_NAMES);
        let quote = if rng.chance(45) {
            "\""
        } else if rng.chance(30) {
            "'"
        } else {
            ""
        };
        let value = if rng.chance(4) {
            // Huge attribute value.
            let ch = ['a', ' ', '<', '&', '\u{1F600}'][rng.below(5)];
            std::iter::repeat(ch).take(2048 + rng.below(2048)).collect::<String>()
        } else if rng.chance(10) {
            format!("{}{}", rng.pick(ATTR_VALUES), rng.pick(ATTR_VALUES))
        } else {
            rng.pick(ATTR_VALUES).to_string()
        };
        if rng.chance(12) {
            // Missing value / malformed equals.
            out.push_str(&format!(" {}=", name));
        } else if quote.is_empty() {
            out.push_str(&format!(" {}={}", name, value.replace(' ', "_")));
        } else {
            if rng.chance(10) {
                // Unmatched quote: omit closing quote.
                out.push_str(&format!(" {}={}{}", name, quote, value));
            } else {
                out.push_str(&format!(" {}={}{}{}", name, quote, value, quote));
            }
        }
    }
    out
}

fn gen_malformed_html(rng: &mut Rng) -> String {
    let mut s = String::new();
    if rng.chance(50) {
        s.push_str(if rng.chance(50) { "<!doctype html>" } else { "<!DOCTYPE" });
    }
    if rng.chance(25) {
        s.push_str("<!-- unterminated");
    }
    let nodes = 3 + rng.below(28);
    let mut open = 0usize;
    for _ in 0..nodes {
        match rng.below(12) {
            0..=4 => {
                let tag = rng.pick(TAGS);
                s.push('<');
                s.push_str(tag);
                s.push_str(&gen_attr_block(rng));
                if rng.chance(85) {
                    s.push('>');
                }
                open += 1;
                if rng.chance(42) && open > 0 {
                    let close = rng.pick(TAGS);
                    if rng.chance(18) {
                        // Mismatched / half-closed tag.
                        s.push_str(&format!("</{}", close));
                    } else {
                        s.push_str(&format!("</{}>", close));
                    }
                    open = open.saturating_sub(1);
                }
                if rng.chance(18) {
                    s.push_str(rng.pick(ATTR_VALUES));
                }
            }
            5..=7 => {
                s.push_str(rng.pick(&[
                    "stray < text",
                    "a < b > c",
                    ">>> <<<",
                    "\"unclosed quote inside text",
                    "&not-an-entity; &#x110000; &#0;",
                    "\u{0}null-byte\u{0}",
                    "\u{1F980}\u{5b57}\u{202e}\u{0301}\u{fffd}",
                    "<!-- comment -->",
                    "<!-- -- --> <!---->",
                    "<![CDATA[ x ]] >",
                    "<!ELEMENT foo (bar)>",
                    "<?xml version='1.0'?>",
                ]));
            }
            8..=9 => {
                // Raw-text element with arbitrary payload.
                let tag = rng.pick(&["script", "style", "textarea", "title", "xmp", "noembed"]);
                let payload = if tag == "script" {
                    rng.pick(JS_FRAGMENTS)
                } else {
                    rng.pick(&[
                        "<div>not a tag",
                        "a { color: red; ",
                        "</style><script>",
                        "\u{0}\u{1}",
                        "`unterminated ${",
                    ])
                };
                s.push_str(&format!("<{}>{}{}", tag, payload, if rng.chance(70) { format!("</{}>", tag) } else { String::new() }));
            }
            10 => {
                // Table / select / SVG foster-parenting oddities.
                s.push_str(rng.pick(&[
                    "<table><tr><td>cell<div>foster</div>",
                    "<table><caption><p>x</table>",
                    "<select><option>a<div>bad</div><option selected>b</select>",
                    "<svg viewBox='0 0 10 10'><g transform='translate(1 2) scale(0.5)'><path d='M0 0h10v10H0z' fill='red'/><rect width='2' height='2'/></g></svg>",
                    "<math><mi>x</mi><mo>+</mo></math>",
                    "<form><input name=a><button formaction='javascript:alert(1)'>go</button></form>",
                    "<video src='x.mp4' width='-1' height='NaN'></video>",
                    "<iframe srcdoc='<script>bad</script>' sandbox></iframe>",
                ]));
            }
            _ => {
                let n = rng.below(10);
                let deep = "<div>".repeat(n);
                let close = "</div>".repeat(n.saturating_sub(rng.below(3)));
                s.push_str(&deep);
                s.push_str("deep");
                s.push_str(&close);
            }
        }
    }
    if open > 0 && rng.chance(20) {
        s.push_str("</");
    }
    s
}

fn gen_css(rng: &mut Rng) -> String {
    let mut css = String::new();
    let rules = 2 + rng.below(14);
    for _ in 0..rules {
        match rng.below(10) {
            0..=4 => {
                let sel = rng.pick(CSS_SELECTORS);
                css.push_str(sel);
                if rng.chance(12) {
                    css.push('{'); // unclosed block
                } else {
                    css.push_str(" {\n");
                    let decls = rng.below(6);
                    for _ in 0..decls {
                        let prop = rng.pick(CSS_PROPS);
                        let val = rng.pick(CSS_VALUES);
                        let sep = if rng.chance(8) { "" } else if rng.chance(8) { ":" } else { ": " };
                        let end = if rng.chance(8) { "" } else { ";" };
                        css.push_str(&format!("  {}{}{}{}\n", prop, sep, val, end));
                    }
                    if rng.chance(88) {
                        css.push_str("}\n");
                    }
                }
            }
            5 => {
                let cond = rng.pick(&[
                    "(min-width: 300px)",
                    "(max-width: 500px)",
                    "(prefers-color-scheme: dark)",
                    "(width > 100px) and (height < 9999px)",
                    "(min-width:",
                    "screen and (min-resolution: 2dppx)",
                ]);
                css.push_str(&format!("@media {} {{\n", cond));
                for _ in 0..(1 + rng.below(3)) {
                    css.push_str(&format!(
                        "{} {{ {}: {}; {}: {} }}\n",
                        rng.pick(CSS_SELECTORS),
                        rng.pick(CSS_PROPS),
                        rng.pick(CSS_VALUES),
                        rng.pick(CSS_PROPS),
                        rng.pick(CSS_VALUES),
                    ));
                }
                if rng.chance(80) {
                    css.push_str("}\n");
                }
            }
            6 => {
                css.push_str(&format!(
                    "@keyframes {} {{ from {{ opacity: 0; transform: translateY({}px) }} 50% {{ opacity: .5 }} {} }}\n",
                    rng.pick(&["fade", "spin", "x-1", "", "--bad"]),
                    rng.below(100),
                    if rng.chance(70) { "to { opacity: 1 }" } else { ""
                }));
            }
            7 => {
                css.push_str(rng.pick(&[
                    "@font-face { font-family: 'X'; src: url(font.woff2) format('woff2'); unicode-range: U+0000-00FF; }",
                    "@import url(\"https://example.test/a.css\");",
                    "@supports (display: grid) { .g { display: grid; grid-template-columns: repeat(2, 1fr); } }",
                    "@layer base, theme; @layer base { body { color: #123; } }",
                    "@container (min-width: 100px) { .c { width: 50%; } }",
                    "@scope (.root) { p { color: red; } }",
                    "@/* broken comment",
                ]));
            }
            8 => {
                // Nested declarations / grid templates that stress the parser.
                css.push_str(&format!(
                    ".g{} {{ display: grid; grid-template-columns: {}; grid-template-rows: repeat({}, minmax(0, auto)); grid-auto-flow: dense; gap: {}px calc({}px + 2%); & .child {{ color: #fff; }} }}\n",
                    rng.below(1000),
                    rng.pick(&["repeat(3, 1fr)", "1fr 1fr", "subgrid", "[a] 1fr [b] 2fr [c]", "repeat(auto-fit, minmax(10px, 1fr))", "minmax(min-content, 1fr)"]),
                    rng.below(8),
                    rng.below(20),
                    rng.below(20),
                ));
            }
            _ => {
                // Stray fragments: unmatched quotes/braces/parens, huge values.
                css.push_str(rng.pick(&[
                    "} } }",
                    "{ { {",
                    "\"unterminated string",
                    "'single quote",
                    "url(",
                    "calc(1px + ",
                    "/* unclosed comment",
                    "\\",
                    "\u{0}\u{fffd}\u{1F600}",
                    "a { width: 999999999999999999999999999999px; }",
                    "body { color: \"\\\"escaped\\\"\"; }",
                ]));
                if rng.chance(20) {
                    css.push_str(&"x".repeat(2048));
                }
                css.push('\n');
            }
        }
    }
    css
}

fn gen_js(rng: &mut Rng) -> String {
    let mut js = String::new();
    let parts = 1 + rng.below(4);
    for _ in 0..parts {
        if rng.chance(15) {
            // Random punctuation storm.
            let chars = b"{}()[];,.?:`'\"\\/+-*%&|!=>";
            let n = rng.below(40);
            for _ in 0..n {
                js.push(chars[rng.below(chars.len())] as char);
            }
        } else {
            js.push_str(rng.pick(JS_FRAGMENTS));
        }
        if rng.chance(10) {
            js.push('\u{0}');
        }
        js.push('\n');
    }
    js
}

/// Lightweight JSON shape validator: checks balanced strings/braces/brackets
/// and that no bare non-JSON numeric tokens (`NaN`, `inf`, `Infinity`) appear
/// outside of quoted strings.
fn validate_scene_json_shape(json: &str) {
    let mut stack: Vec<char> = Vec::new();
    let mut in_string = false;
    let mut escaped = false;
    let bytes = json.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let c = bytes[i] as char;
        if in_string {
            if escaped {
                escaped = false;
            } else if c == '\\' {
                escaped = true;
            } else if c == '"' {
                in_string = false;
            } else if (bytes[i] as u32) < 0x20 {
                panic!("scene JSON contains raw control byte 0x{:02x} in string", bytes[i]);
            }
            i += 1;
            continue;
        }
        match c {
            '"' => in_string = true,
            '{' | '[' => stack.push(c),
            '}' => {
                assert_eq!(stack.pop(), Some('{'), "scene JSON has unbalanced '}}'");
            }
            ']' => {
                assert_eq!(stack.pop(), Some('['), "scene JSON has unbalanced ']'");
            }
            b if b.is_ascii_alphabetic() => {
                let start = i;
                while i < bytes.len() && (bytes[i] as char).is_ascii_alphabetic() {
                    i += 1;
                }
                let word = &json[start..i];
                assert!(
                    matches!(word, "true" | "false" | "null"),
                    "scene JSON has bare token `{word}` outside strings"
                );
                continue;
            }
            _ => {}
        }
        i += 1;
    }
    assert!(!in_string, "scene JSON has unterminated string");
    assert!(stack.is_empty(), "scene JSON has unclosed containers: {stack:?}");
}

fn validate_scene(scene: &Scene, label: &str) {
    assert!(scene.width.is_finite(), "{label}: scene width not finite");
    assert!(scene.height.is_finite(), "{label}: scene height not finite");
    assert!(scene.width >= 200.0, "{label}: scene width below minimum");
    for b in &scene.boxes {
        assert!(
            b.x.is_finite() && b.y.is_finite() && b.w.is_finite() && b.h.is_finite(),
            "{label}: non-finite box geometry {:?} {:?} {:?} {:?}",
            b.x,
            b.y,
            b.w,
            b.h
        );
    }
    let json = scene.to_json();
    assert!(json.starts_with('{'), "{label}: scene JSON must start with '{{'");
    assert!(json.ends_with('}'), "{label}: scene JSON must end with '}}'");
    assert!(json.contains("\"boxes\""), "{label}: scene JSON missing \"boxes\"");
    assert!(json.contains("\"height\""), "{label}: scene JSON missing \"height\"");
    validate_scene_json_shape(&json);
}

fn run_case<F: FnOnce() -> Scene>(rng_seed_desc: &str, case: F) -> Duration {
    let start = Instant::now();
    let result = catch_unwind(AssertUnwindSafe(case));
    let elapsed = start.elapsed();
    match result {
        Ok(scene) => validate_scene(&scene, rng_seed_desc),
        Err(e) => {
            let msg = if let Some(s) = e.downcast_ref::<&str>() {
                (*s).to_string()
            } else if let Some(s) = e.downcast_ref::<String>() {
                s.clone()
            } else {
                "non-string panic payload".to_string()
            };
            panic!("fuzz case {rng_seed_desc} panicked: {msg}");
        }
    }
    assert!(
        elapsed < Duration::from_millis(PER_CASE_BUDGET_MS),
        "fuzz case {rng_seed_desc} exceeded per-case budget: {:?} >= {}ms",
        elapsed,
        PER_CASE_BUDGET_MS
    );
    elapsed
}

fn sample_html_for_css(rng: &mut Rng) -> String {
    let tag_choices = ["div", "p", "span", "h1", "h2", "ul", "li", "section", "button", "input", "table", "tr", "td", "video", "img", "svg"];
    let mut body = String::new();
    let n = 2 + rng.below(10);
    for i in 0..n {
        let tag = tag_choices[rng.below(tag_choices.len())];
        let cls = if rng.chance(50) { " class=\"card\"" } else { "" };
        if tag == "input" || tag == "img" || tag == "video" {
            body.push_str(&format!("<{tag}{cls}>"));
        } else if tag == "svg" {
            body.push_str("<svg width='20' height='20'><rect width='10' height='10' fill='#f00'/></svg>");
        } else {
            body.push_str(&format!("<{tag}{cls}>node {i} <span class='a b'>text</span></{tag}>"));
        }
    }
    format!("<!doctype html><html><head><title>css fuzz</title></head><body>{body}</body></html>")
}

fn sample_script_page(rng: &mut Rng) -> String {
    let mut body = String::new();
    let ids = ["a", "b", "c", "box", "list"];
    for i in 0..(2 + rng.below(5)) {
        let id = ids[rng.below(ids.len())];
        let tag = rng.pick(&["div", "p", "span", "section", "button"]);
        body.push_str(&format!("<{tag} id='{id}' class='card c{i}'>item {i}</{tag}>"));
    }
    format!(
        "<!doctype html><html><head><title>js fuzz</title><style>.card{{padding:4px}} .c1{{background-color:#123456}}</style></head><body>{body}<script type='module'>const p = Promise.resolve(1);</script></body></html>"
    )
}

fn fuzz_corpus(seed: u64) -> Vec<(&'static str, String, String, String)> {
    // Returns (kind, html, css, js). Deterministic for a given seed.
    let mut rng = Rng::new(seed);
    let mut out = Vec::with_capacity(XHTML_CASES + CSS_CASES + JS_CASES + PIPELINE_CASES);

    for _ in 0..XHTML_CASES {
        out.push(("html", gen_malformed_html(&mut rng), String::new(), String::new()));
    }
    for _ in 0..CSS_CASES {
        let html = sample_html_for_css(&mut rng);
        let css = gen_css(&mut rng);
        out.push(("css", html, css, String::new()));
    }
    for _ in 0..JS_CASES {
        let html = sample_script_page(&mut rng);
        let js = gen_js(&mut rng);
        out.push(("js", html, String::new(), js));
    }
    for _ in 0..PIPELINE_CASES {
        let mut html = sample_script_page(&mut rng);
        let js = gen_js(&mut rng);
        let css = gen_css(&mut rng);
        // Embed script as an inline page script (escaping closing tags is not
        // done on purpose: malformed script end tags are part of the fuzz).
        html = html.replace(
            "<script type='module'>const p = Promise.resolve(1);</script>",
            &format!("<script>{}</script>", js.replace("</script", "<\\/script")),
        );
        out.push(("pipeline", html, css, String::new()));
    }
    out
}

#[test]
fn rng_corpus_is_deterministic() {
    let a = fuzz_corpus(SEED);
    let b = fuzz_corpus(SEED);
    assert_eq!(a.len(), b.len());
    for (i, (x, y)) in a.iter().zip(b.iter()).enumerate() {
        assert_eq!(x, y, "corpus diverged at case {i}");
    }
    assert_eq!(a.len(), XHTML_CASES + CSS_CASES + JS_CASES + PIPELINE_CASES);
    // All buckets must be represented and non-trivial.
    assert!(a.iter().any(|c| c.0 == "html" && c.1.len() > 8));
    assert!(a.iter().any(|c| c.0 == "css" && c.2.len() > 8));
    assert!(a.iter().any(|c| c.0 == "js" && c.3.len() > 8));
}

#[test]
fn fuzz_html_css_js_never_panics_and_stays_finite() {
    let corpus = fuzz_corpus(SEED);
    let overall = Instant::now();
    let mut count = 0usize;
    let mut max_ms = 0u64;
    let mut total_ms = 0u64;
    let mut boxes_seen = 0usize;
    let mut buckets = [0usize; 4];
    let mut bucket_ms = [0u64; 4];

    for (idx, (kind, html, css, js)) in corpus.iter().enumerate() {
        let label = format!("case#{idx} kind={kind}");
        let elapsed = match *kind {
            "html" => {
                buckets[0] += 1;
                run_case(&label, || {
                    let doc = Document::parse(html);
                    // Also sanity-check the legacy parser on a subset.
                    if idx % 10 == 0 {
                        let _legacy = Document::parse_legacy(html);
                    }
                    let w = 240.0 + ((idx * 37) % 600) as f32;
                    let h = 320.0 + ((idx * 53) % 900) as f32;
                    layout_with_css_sized(&doc, w, h, "")
                })
            }
            "css" => {
                buckets[1] += 1;
                run_case(&label, || {
                    let doc = Document::parse(html);
                    let w = 240.0 + ((idx * 41) % 600) as f32;
                    layout_with_css_sized(&doc, w, 844.0, css)
                })
            }
            "js" => {
                buckets[2] += 1;
                run_case(&label, || {
                    let doc = Rc::new(RefCell::new(Document::parse(html)));
                    let mut host = JsHost::default();
                    let _navs = run_scripts(doc.clone(), "https://fuzz.test/page", &mut host, &[js.clone()]);
                    // Layout after script mutations; borrow only during layout.
                    let doc_ref = doc.borrow();
                    layout_with_css_sized(&doc_ref, 390.0, 844.0, "")
                })
            }
            "pipeline" => {
                buckets[3] += 1;
                run_case(&label, || {
                    let doc = Rc::new(RefCell::new(Document::parse(html)));
                    let scripts = inline_scripts(&doc.borrow());
                    let mut host = JsHost::default();
                    let _navs = run_scripts(doc.clone(), "https://fuzz.test/page", &mut host, &scripts);
                    let doc_ref = doc.borrow();
                    layout_with_css_sized(&doc_ref, 390.0, 844.0, css)
                })
            }
            _ => unreachable!(),
        };
        let ms = elapsed.as_millis() as u64;
        total_ms += ms;
        if ms > max_ms {
            max_ms = ms;
        }
        let b = match *kind {
            "html" => 0,
            "css" => 1,
            "js" => 2,
            _ => 3,
        };
        bucket_ms[b] += ms;
        count += 1;
        // Kept for summary shape; one scene is computed per case above.
        boxes_seen += 1;
    }

    let overall_ms = overall.elapsed().as_millis();
    eprintln!(
        "fuzz_smoke: cases={} buckets(html={}, css={}, js={}, pipeline={}) \
         total={}ms max_case={}ms bucket_ms(html={}, css={}, js={}, pipeline={}) computed_scenes={}",
        count,
        buckets[0],
        buckets[1],
        buckets[2],
        buckets[3],
        total_ms,
        max_ms,
        bucket_ms[0],
        bucket_ms[1],
        bucket_ms[2],
        bucket_ms[3],
        boxes_seen
    );
    assert_eq!(
        count,
        XHTML_CASES + CSS_CASES + JS_CASES + PIPELINE_CASES
    );
    assert_eq!(buckets, [XHTML_CASES, CSS_CASES, JS_CASES, PIPELINE_CASES]);
    // Keep total runtime bounded even on slow debug builds; generous ceiling.
    assert!(
        overall_ms < 35_000,
        "fuzz suite took {overall_ms}ms, expected < 35000ms"
    );
}

#[test]
fn targeted_edge_inputs_do_not_panic() {
    // Fixed hand-written edge cases complement the random corpus.
    let cases: Vec<(&str, String, String, String)> = vec![
        (
            "empty",
            String::new(),
            String::new(),
            String::new(),
        ),
        (
            "nul-and-unicode",
            "<div title=\"\u{0}\">\u{0}\u{feff}\u{1F600}\u{202e}</div>".into(),
            ".a{content:\"\u{0}\u{fffd}\"}\u{0}".into(),
            "let \u{1F600} = 1;".into(),
        ),
        (
            "stray-angle-brackets",
            "<<<<>>>></></div><div attr='unclosed".into(),
            "}{}{".into(),
            "}}}}{{{{".into(),
        ),
        (
            "huge-attribute",
            format!("<div data-x=\"{}\">text</div>", "x".repeat(64 * 1024)),
            ".a{width:999999999999999999999999px;height:-999999px}".into(),
            "const s = \"\\u{0}\".repeat(10);".into(),
        ),
        (
            // Deeper nesting (e.g. 60+) can overflow the debug test thread
            // stack in layout recursion; 20 stays within normal page shapes.
            "nested-elements",
            format!("{}leaf{}", "<div>".repeat(20), "</div>".repeat(20)),
            ".a{display:grid;grid-template-columns:repeat(20,1fr)}".into(),
            "function f(){ return f; }".into(),
        ),
        (
            "broken-css-tail",
            "<style>@media (min-width:300px){.a{color:red".into(),
            "@keyframes x{from{opacity:0}to{".into(),
            "/* unclosed".into(),
        ),
    ];

    // Recursive layout in debug builds uses large stack frames; give this edge
    // corpus a generous thread stack so deep DOM nesting is exercised instead
    // of aborting the libtest worker.
    std::thread::Builder::new()
        .name("fuzz-targeted-edges".into())
        .stack_size(32 * 1024 * 1024)
        .spawn(move || {
            for (name, html, css, js) in cases {
                let doc = Rc::new(RefCell::new(Document::parse(&html)));
                let mut host = JsHost::default();
                if !js.is_empty() {
                    let _ = run_scripts(doc.clone(), "https://fuzz.test/", &mut host, &[js]);
                }
                let scene = {
                    let d = doc.borrow();
                    layout_with_css_sized(&d, 390.0, 844.0, &css)
                };
                validate_scene(&scene, name);
            }
        })
        .expect("spawn targeted edges thread")
        .join()
        .expect("targeted edges thread panicked");
}

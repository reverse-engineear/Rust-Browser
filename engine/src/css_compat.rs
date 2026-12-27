//! CSS compatibility helpers shared by the selector parser and value resolver.
//!
//! The escape/identifier tokenization follows CSS Syntax Level 3 and is
//! adapted from the parsing model used by Servo's `cssparser` crate
//! (MPL-2.0, https://github.com/servo/rust-cssparser).  We keep a small local
//! implementation so the engine builds without pulling in the Servo crate
//! graph, while preserving the spec semantics that matter for utility-first
//! frameworks such as Tailwind (`sm\:flex`, `w-\[100px\]`, `\32 xl\:...`).

/// Number of bytes consumed by a CSS escape starting at `bytes[i] == b'\\'`.
pub fn scan_escape_len(s: &str, i: usize) -> usize {
    let bytes = s.as_bytes();
    if i >= bytes.len() || bytes[i] != b'\\' {
        return 0;
    }
    let mut j = i + 1;
    if j >= bytes.len() {
        return 1;
    }
    // Escaped newline is a line continuation (zero-width).
    if bytes[j] == b'\n' || bytes[j] == b'\r' || bytes[j] == 0x0c {
        if bytes[j] == b'\r' && j + 1 < bytes.len() && bytes[j + 1] == b'\n' {
            return 3;
        }
        return 2;
    }
    if bytes[j].is_ascii_hexdigit() {
        let start = j;
        while j < bytes.len() && j - start < 6 && bytes[j].is_ascii_hexdigit() {
            j += 1;
        }
        // A single whitespace after a hex escape is consumed as its terminator.
        if j < bytes.len() {
            if bytes[j] == b'\r' && j + 1 < bytes.len() && bytes[j + 1] == b'\n' {
                j += 2;
            } else if matches!(bytes[j], b' ' | b'\t' | b'\n' | b'\r' | 0x0c) {
                j += 1;
            }
        }
        return j - i;
    }
    let ch = s[j..].chars().next().unwrap();
    j + ch.len_utf8() - i
}

/// True for characters that continue a CSS identifier unescaped.
pub fn is_ident_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '-' || c == '_' || (c as u32) >= 0x80
}

/// Returns the byte length of an identifier starting at the beginning of `s`.
/// Supports backslash escapes (including escaped spaces/colons/brackets).
pub fn scan_ident(s: &str) -> usize {
    let mut i = 0usize;
    let bytes = s.as_bytes();
    while i < bytes.len() {
        if bytes[i] == b'\\' {
            let n = scan_escape_len(s, i);
            if n == 0 {
                break;
            }
            i += n;
            continue;
        }
        let ch = s[i..].chars().next().unwrap();
        if is_ident_char(ch) {
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    i
}

fn push_hex_escape(out: &mut String, s: &str, start: usize, end_digits: usize) -> usize {
    let digits = &s[start..start + end_digits];
    let mut j = start + end_digits;
    let bytes = s.as_bytes();
    if j < bytes.len() {
        if bytes[j] == b'\r' && j + 1 < bytes.len() && bytes[j + 1] == b'\n' {
            j += 2;
        } else if matches!(bytes[j], b' ' | b'\t' | b'\n' | b'\r' | 0x0c) {
            j += 1;
        }
    }
    let cp = u32::from_str_radix(digits, 16).unwrap_or(0);
    let ch = if cp == 0 || (0xD800..=0xDFFF).contains(&cp) || cp > 0x10FFFF {
        '\u{FFFD}'
    } else {
        char::from_u32(cp).unwrap_or('\u{FFFD}')
    };
    out.push(ch);
    j
}

/// Decodes CSS backslash escapes in an identifier.  `s` may be a raw escaped
/// identifier (`sm\:flex`) or contain plain text.
pub fn unescape_ident(s: &str) -> String {
    let bytes = s.as_bytes();
    if !bytes.contains(&b'\\') {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] != b'\\' {
            let ch = s[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
            continue;
        }
        i += 1;
        if i >= bytes.len() {
            out.push('\u{FFFD}');
            break;
        }
        if bytes[i] == b'\n' || bytes[i] == b'\r' || bytes[i] == 0x0c {
            if bytes[i] == b'\r' && i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        if bytes[i].is_ascii_hexdigit() {
            let start = i;
            while i < bytes.len() && i - start < 6 && bytes[i].is_ascii_hexdigit() {
                i += 1;
            }
            i = push_hex_escape(&mut out, s, start, i - start);
            continue;
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Decodes the contents of a CSS string literal (without surrounding quotes).
pub fn unescape_string(s: &str) -> String {
    unescape_ident(s)
}

/// Parses the value of a CSS `content` declaration, resolving quoted strings
/// and `attr(name)` references.  Returns `None` for `none`/`normal` and for
/// values that cannot be rendered as text.
pub fn parse_content_value(raw: &str, attr: impl Fn(&str) -> Option<String>) -> Option<String> {
    // The legacy helper ignores counter functions (callers that need counter
    // values use `parse_content_value_with`).
    parse_content_value_impl(raw, attr, |_, _, _| None)
}

/// Parses `content` with explicit callbacks for `attr()` and CSS counters.
/// `counter(name, separator, style)` receives `Some(separator)` for
/// `counters(name, sep, style)` and `None` for `counter(name, style)`.
/// Callers that want a missing counter omitted can return `None`.
pub fn parse_content_value_with(
    raw: &str,
    attr: impl Fn(&str) -> Option<String>,
    counter: impl FnMut(&str, Option<&str>, &str) -> Option<String>,
) -> Option<String> {
    parse_content_value_impl(raw, attr, counter)
}

fn scan_paren_end(s: &str, open: usize) -> Option<usize> {
    let bytes = s.as_bytes();
    if open >= bytes.len() || bytes[open] != b'(' {
        return None;
    }
    let mut depth = 0i32;
    let mut i = open;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(s, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                i = scan_string(s, i);
                continue;
            }
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    return Some(i);
                }
            }
            _ => {}
        }
        i += 1;
    }
    None
}

fn parse_string_literal(raw: &str) -> String {
    let t = raw.trim();
    let bytes = t.as_bytes();
    if bytes.len() >= 2
        && ((bytes[0] == b'"' && bytes[bytes.len() - 1] == b'"')
            || (bytes[0] == b'\'' && bytes[bytes.len() - 1] == b'\''))
    {
        unescape_string(&t[1..t.len() - 1])
    } else {
        unescape_ident(t)
    }
}

fn parse_content_value_impl(
    raw: &str,
    attr: impl Fn(&str) -> Option<String>,
    mut counter: impl FnMut(&str, Option<&str>, &str) -> Option<String>,
) -> Option<String> {
    let t = raw.trim();
    if t.is_empty()
        || t.eq_ignore_ascii_case("none")
        || t.eq_ignore_ascii_case("normal")
    {
        return None;
    }
    let bytes = t.as_bytes();
    let mut i = 0usize;
    let mut out = String::new();
    let mut saw_token = false;
    let mut guard = 0usize;
    while i < bytes.len() && guard < 4096 {
        guard += 1;
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        match bytes[i] {
            b'"' | b'\'' => {
                let quote = bytes[i];
                let start = i + 1;
                let mut j = start;
                while j < bytes.len() {
                    if bytes[j] == b'\\' {
                        let n = scan_escape_len(t, j);
                        j += n.max(1);
                        continue;
                    }
                    if bytes[j] == quote {
                        break;
                    }
                    j += 1;
                }
                if j >= bytes.len() {
                    // Unclosed string: consume the rest.
                    out.push_str(&unescape_string(&t[start..]));
                    saw_token = true;
                    i = bytes.len();
                } else {
                    out.push_str(&unescape_string(&t[start..j]));
                    saw_token = true;
                    i = j + 1;
                }
            }
            b'/' => {
                // Alt text separator: ignore the remainder.
                break;
            }
            _ => {
                let start = i;
                // Read an identifier or function name (escapes allowed).
                while i < bytes.len() {
                    if bytes[i] == b'\\' {
                        i += scan_escape_len(t, i).max(1);
                        continue;
                    }
                    let ch = t[i..].chars().next().unwrap();
                    if is_ident_char(ch) {
                        i += ch.len_utf8();
                    } else {
                        break;
                    }
                }
                if i == start {
                    // Unexpected punctuation; skip it to guarantee progress.
                    let ch = t[i..].chars().next().unwrap();
                    i += ch.len_utf8();
                    continue;
                }
                let name_raw = &t[start..i];
                let lower = unescape_ident(name_raw).to_ascii_lowercase();
                if i < bytes.len() && bytes[i] == b'(' {
                    let Some(close) = scan_paren_end(t, i) else {
                        // Unbalanced function: consume the rest.
                        break;
                    };
                    let inner = &t[i + 1..close];
                    let next = close + 1;
                    match lower.as_str() {
                        "attr" => {
                            let parts = split_top_level_commas(inner);
                            let name = parts
                                .first()
                                .map(|p| unescape_ident(p.trim()).to_ascii_lowercase())
                                .unwrap_or_default();
                            let fallback = parts.get(1).map(|p| parse_string_literal(p));
                            if !name.is_empty() {
                                if let Some(v) = attr(&name) {
                                    out.push_str(&v);
                                    saw_token = true;
                                } else if let Some(fb) = fallback {
                                    out.push_str(&fb);
                                    saw_token = true;
                                }
                            }
                        }
                        "counter" | "counters" => {
                            let parts = split_top_level_commas(inner);
                            let name = parts
                                .first()
                                .map(|p| unescape_ident(p.trim()))
                                .unwrap_or_default();
                            if !name.is_empty() {
                                let (sep, style_idx) = if lower == "counters" {
                                    let sep = parts
                                        .get(1)
                                        .map(|p| parse_string_literal(p))
                                        .unwrap_or_else(|| ".".into());
                                    (Some(sep), 2usize)
                                } else {
                                    (None, 1usize)
                                };
                                let style = parts
                                    .get(style_idx)
                                    .map(|p| p.trim().to_ascii_lowercase())
                                    .filter(|s| !s.is_empty())
                                    .unwrap_or_else(|| "decimal".into());
                                if let Some(v) = counter(&name, sep.as_deref(), &style) {
                                    out.push_str(&v);
                                    saw_token = true;
                                }
                            }
                        }
                        _ => {
                            // Images / gradients and other functions are not
                            // rendered as text.
                        }
                    }
                    i = next;
                } else if lower == "open-quote" {
                    out.push('"');
                    saw_token = true;
                } else if lower == "close-quote" {
                    out.push('"');
                    saw_token = true;
                } else if lower == "no-open-quote" || lower == "no-close-quote" {
                    // No text emitted.
                }
            }
        }
    }
    if saw_token {
        Some(out)
    } else {
        None
    }
}

/// Replaces CSS `env(...)` functions (safe-area insets and similar) with
/// `0px`, which is the desktop/emulator fallback browsers use when the
/// environment variables are unavailable.
/// True when `input` contains a CSS `env(` function call (ASCII
/// case-insensitive), without allocating a lowercased copy.
pub fn contains_env_function(input: &str) -> bool {
    input.as_bytes().windows(4).any(|w| {
        w[0].eq_ignore_ascii_case(&b'e')
            && w[1].eq_ignore_ascii_case(&b'n')
            && w[2].eq_ignore_ascii_case(&b'v')
            && w[3] == b'('
    })
}

pub fn replace_env_functions(input: &str) -> String {
    let bytes = input.as_bytes();
    let has_env = contains_env_function(input);
    if !has_env {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if i + 4 <= bytes.len()
            && bytes[i].eq_ignore_ascii_case(&b'e')
            && bytes[i + 1].eq_ignore_ascii_case(&b'n')
            && bytes[i + 2].eq_ignore_ascii_case(&b'v')
            && bytes[i + 3] == b'('
        {
            let mut depth = 1i32;
            let mut j = i + 4;
            while j < bytes.len() {
                match bytes[j] {
                    b'(' => depth += 1,
                    b')' => {
                        depth -= 1;
                        if depth == 0 {
                            j += 1;
                            break;
                        }
                    }
                    _ => {}
                }
                j += 1;
            }
            out.push_str("0px");
            i = j;
        } else {
            let ch = input[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

/// Finds the end byte offset of a quoted CSS string starting at `i` (`s[i]`
/// is the opening quote), or `s.len()` if unterminated.
pub fn scan_string(s: &str, i: usize) -> usize {
    let bytes = s.as_bytes();
    if i >= bytes.len() || (bytes[i] != b'"' && bytes[i] != b'\'') {
        return i;
    }
    let quote = bytes[i];
    let mut j = i + 1;
    while j < bytes.len() {
        if bytes[j] == b'\\' {
            j += scan_escape_len(s, j).max(1);
            continue;
        }
        if bytes[j] == quote {
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

/// Splits a CSS selector argument on top-level commas while respecting
/// escapes, strings, parentheses and brackets.  Used by forgiveable selector
/// lists in `:is()` / `:where()` / `:has()`.
pub fn split_top_level_commas(text: &str) -> Vec<&str> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let mut depth_paren = 0i32;
    let mut depth_bracket = 0i32;
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(text, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                i = scan_string(text, i);
                continue;
            }
            b'(' => depth_paren += 1,
            b')' => depth_paren -= 1,
            b'[' => depth_bracket += 1,
            b']' => depth_bracket -= 1,
            b',' if depth_paren <= 0 && depth_bracket <= 0 => {
                out.push(&text[start..i]);
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    out.push(&text[start..]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_css_escapes_in_identifiers() {
        assert_eq!(unescape_ident(r"sm\:flex"), "sm:flex");
        assert_eq!(unescape_ident(r"hover\:bg-red-500"), "hover:bg-red-500");
        assert_eq!(unescape_ident(r"w-\[100px\]"), "w-[100px]");
        assert_eq!(unescape_ident(r"\32 xl\:grid"), "2xl:grid");
        assert_eq!(unescape_ident(r"a\\b"), "a\\b");
        assert_eq!(unescape_ident(r"\e9"), "é");
    }

    #[test]
    fn scans_identifiers_with_escaped_delimiters() {
        let s = r"sm\:flex:hover";
        assert_eq!(scan_ident(s), r"sm\:flex".len());
        let s2 = r"w-\[100px\]";
        assert_eq!(scan_ident(s2), s2.len());
        let s3 = r"\32 xl\:grid";
        assert_eq!(scan_ident(s3), s3.len());
    }

    #[test]
    fn parses_content_strings_and_attr() {
        assert_eq!(parse_content_value(r#""hello""#, |_| None), Some("hello".into()));
        assert_eq!(
            parse_content_value(r#""\2022  " attr(data-label)"#, |n| {
                if n == "data-label" { Some("News".into()) } else { None }
            }),
            Some("• News".into())
        );
        assert_eq!(parse_content_value("none", |_| None), None);
        assert_eq!(
            parse_content_value(r#""x" / "alt""#, |_| None),
            Some("x".into())
        );
    }

    #[test]
    fn replaces_env_functions() {
        assert_eq!(replace_env_functions("env(safe-area-inset-bottom)"), "0px");
        assert_eq!(
            replace_env_functions("calc(100vh - env(safe-area-inset-top, 10px))"),
            "calc(100vh - 0px)"
        );
    }

    #[test]
    fn parses_content_attr_fallback_and_empty_string() {
        assert_eq!(
            parse_content_value(r#"attr(data-label, "Fallback Label")"#, |_| None),
            Some("Fallback Label".into())
        );
        assert_eq!(
            parse_content_value(r#"attr(data-label, "a, b")"#, |_| None),
            Some("a, b".into())
        );
        assert_eq!(
            parse_content_value(r#"attr(data-label, "fallback")"#, |n| {
                if n == "data-label" { Some("Real".into()) } else { None }
            }),
            Some("Real".into())
        );
        assert_eq!(parse_content_value(r#""""#, |_| None), Some(String::new()));
    }

    #[test]
    fn parses_content_counters_and_counters_function() {
        let mut calls = 0usize;
        let out = parse_content_value_with(
            r#"counter(sec) ". " counters(item, ".")"#,
            |_| None,
            |name, sep, _style| {
                calls += 1;
                if name == "sec" {
                    Some("2".into())
                } else {
                    Some(match sep {
                        Some(s) => format!("1{s}3"),
                        None => "1".into(),
                    })
                }
            },
        );
        assert_eq!(out, Some("2. 1.3".into()));
        assert_eq!(calls, 2);
    }

    #[test]
    fn splits_commas_respecting_nested_tokens() {
        let parts = split_top_level_commas(":is(.a, .b), [data-x=\",\"]:has(.c, .d)");
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0].trim(), ":is(.a, .b)");
    }
}

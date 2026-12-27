//! Extension runtime hooks that live *inside* the engine:
//! - declarative network rules (block / allow, per resource kind)
//! - content scripts matched by URL pattern and run-at stage
//! These are evaluated by the engine before anything leaves the browser; the
//! JS realm / chrome.* API layer will sit on top of this state.

use crate::json::escape;

#[derive(Debug, Clone)]
pub struct Rule {
    pub pattern: String,
    pub kinds: Vec<String>,
    pub action: String, // "block" | "allow"
}

#[derive(Debug, Clone)]
pub struct ContentScript {
    /// Stable per-extension-script identifier (`content-<index>` unless set
    /// explicitly). Used to associate an isolated content-script JS realm with
    /// the script across document loads and event dispatches.
    pub id: String,
    pub pattern: String,
    pub run_at: String,
    pub js: String,
}

#[derive(Debug, Default)]
pub struct ExtState {
    pub rules: Vec<Rule>,
    pub scripts: Vec<ContentScript>,
    /// Extension background scripts as `(id, source)` pairs. They are run in
    /// the persistent Boa realm before page/content scripts.
    pub background_scripts: Vec<(String, String)>,
}

impl ExtState {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add_rule(&mut self, pattern: &str, kinds: &str, action: &str) {
        let kinds = kinds
            .split(',')
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        self.rules.push(Rule {
            pattern: pattern.to_string(),
            kinds,
            action: action.to_ascii_lowercase(),
        });
    }

    pub fn add_script(&mut self, pattern: &str, run_at: &str, js: &str) {
        let id = format!("content-{}", self.scripts.len());
        self.add_script_with_id(&id, pattern, run_at, js);
    }

    /// Registers a content script with an explicit extension/script id.
    pub fn add_script_with_id(&mut self, id: &str, pattern: &str, run_at: &str, js: &str) {
        let id = if id.trim().is_empty() {
            format!("content-{}", self.scripts.len())
        } else {
            id.trim().to_string()
        };
        // Keep ids unique so each content script gets its own isolated realm.
        let mut unique = id.clone();
        let mut suffix = 1usize;
        while self.scripts.iter().any(|s| s.id == unique) {
            unique = format!("{id}-{suffix}");
            suffix += 1;
        }
        self.scripts.push(ContentScript {
            id: unique,
            pattern: pattern.to_string(),
            run_at: run_at.to_string(),
            js: js.to_string(),
        });
    }

    pub fn add_background_script(&mut self, id: &str, js: &str) {
        self.background_scripts
            .push((id.to_string(), js.to_string()));
    }

    pub fn clear_background_scripts(&mut self) {
        self.background_scripts.clear();
    }

    pub fn should_block(&self, url: &str, kind: &str) -> bool {
        let kind = kind.to_ascii_lowercase();
        let mut decision = false;
        for rule in &self.rules {
            if glob_match(&rule.pattern, url)
                && (rule.kinds.is_empty() || rule.kinds.iter().any(|k| k == &kind))
            {
                decision = rule.action == "block";
            }
        }
        decision
    }

    pub fn scripts_for(&self, url: &str) -> Vec<&ContentScript> {
        self.scripts
            .iter()
            .filter(|s| glob_match(&s.pattern, url))
            .collect()
    }

    pub fn rules_json(&self) -> String {
        let mut s = String::from("[");
        for (i, r) in self.rules.iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            s.push_str(&format!(
                "{{\"pattern\":\"{}\",\"kinds\":\"{}\",\"action\":\"{}\"}}",
                escape(&r.pattern),
                escape(&r.kinds.join(",")),
                escape(&r.action)
            ));
        }
        s.push(']');
        s
    }

    pub fn scripts_json(&self, url: &str) -> String {
        let mut s = String::from("[");
        for (i, c) in self.scripts_for(url).iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            s.push_str(&format!(
                "{{\"id\":\"{}\",\"pattern\":\"{}\",\"runAt\":\"{}\",\"js\":\"{}\"}}",
                escape(&c.id),
                escape(&c.pattern),
                escape(&c.run_at),
                escape(&c.js)
            ));
        }
        s.push(']');
        s
    }
}

/// Glob matcher supporting `*` and `?`, case-insensitive.
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.to_ascii_lowercase().chars().collect();
    let t: Vec<char> = text.to_ascii_lowercase().chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star, mut mark) = (None::<usize>, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some(pi);
            pi += 1;
            mark = ti;
        } else if let Some(sp) = star {
            pi = sp + 1;
            mark += 1;
            ti = mark;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn glob_matching() {
        assert!(glob_match("*://*.example.com/*", "https://ads.example.com/x.js"));
        assert!(glob_match("*doubleclick.net/*", "https://stats.g.doubleclick.net/pixel.gif"));
        assert!(!glob_match("*://*.example.com/*", "https://example.org/x"));
        assert!(glob_match("*", "anything"));
        assert!(glob_match("ab?d", "abcd"));
        assert!(!glob_match("ab?d", "abd"));
    }

    #[test]
    fn rules_block_by_pattern_and_resource_kind() {
        let mut ext = ExtState::new();
        ext.add_rule("*doubleclick.net/*", "script,image,xhr", "block");
        ext.add_rule("*example.com/ok.js", "", "block");
        ext.add_rule("*example.com/ok.js", "script", "allow");

        assert!(ext.should_block("https://stats.doubleclick.net/ad.js", "script"));
        assert!(!ext.should_block("https://stats.doubleclick.net/ad.js", "document"));
        assert!(ext.should_block("https://example.com/ok.js", "image"));
        // Later allow rule overrides for scripts.
        assert!(!ext.should_block("https://example.com/ok.js", "script"));
    }

    #[test]
    fn content_scripts_match_url_and_stage() {
        let mut ext = ExtState::new();
        ext.add_script("*", "document_start", "window.__ext = 1;");
        ext.add_script("*://*.example.com/*", "document_idle", "darkMode();");
        let scripts = ext.scripts_for("https://news.example.com/article");
        assert_eq!(scripts.len(), 2);
        assert!(ext.scripts_json("https://news.example.com/article").contains("darkMode()"));
        assert_eq!(ext.scripts_for("https://other.org").len(), 1);
    }
}

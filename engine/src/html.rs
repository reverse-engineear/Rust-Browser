//! HTML5 parser + arena DOM.
//! Uses the Servo/Firefox `html5ever` tree-construction algorithm and converts
//! its DOM into the engine's compact arena representation. The old hand-written
//! parser is retained as `parse_legacy` for fallback/debugging.

use std::collections::{HashMap, HashSet};

use html5ever::tendril::TendrilSink;
use html5ever::parse_document;
use markup5ever_rcdom::{Handle, NodeData, RcDom};

/// Tag used for the synthetic container node that represents a shadow root.
/// It is never rendered as an element itself; layout renders its children.
pub const SHADOW_ROOT_TAG: &str = "#shadow-root";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShadowRootMode {
    Open,
    Closed,
}

impl ShadowRootMode {
    pub fn as_str(self) -> &'static str {
        match self {
            ShadowRootMode::Open => "open",
            ShadowRootMode::Closed => "closed",
        }
    }

    pub fn from_str(raw: &str) -> Self {
        if raw.trim().eq_ignore_ascii_case("closed") {
            ShadowRootMode::Closed
        } else {
            ShadowRootMode::Open
        }
    }
}

/// A shadow root attached to a host element. `root` is the arena node id of
/// the synthetic `#shadow-root` container; its children are the shadow tree.
#[derive(Debug, Clone)]
pub struct ShadowRoot {
    pub host: usize,
    pub root: usize,
    pub mode: ShadowRootMode,
}

#[derive(Debug, Clone, PartialEq)]
pub enum NodeKind {
    Element { tag: String, attrs: Vec<(String, String)> },
    Text(String),
}

#[derive(Debug, Clone)]
pub struct Node {
    pub id: usize,
    pub parent: Option<usize>,
    pub children: Vec<usize>,
    pub kind: NodeKind,
}

#[derive(Debug, Clone)]
pub struct Document {
    pub nodes: Vec<Node>,
    pub root: usize,
    /// Attached shadow roots keyed by host element node id.
    pub shadow_roots: HashMap<usize, ShadowRoot>,
    /// Document doctype name (`<!doctype html>` -> `Some("html")`).
    pub doctype: Option<String>,
    /// Serialized inner HTML of `<template>` elements, keyed by the template
    /// element node id. Template contents are inert (not part of the light DOM
    /// and never executed by page scripts).
    pub template_contents: HashMap<usize, String>,
    /// Namespace of parsed elements. HTML elements are omitted; SVG/MathML
    /// elements are recorded here.
    pub namespaces: HashMap<usize, ElementNamespace>,
    /// Case-preserved source tag names for foreign (SVG/MathML) elements where
    /// HTML parsing adjusted the casing (e.g. `linearGradient`, `foreignObject`).
    pub foreign_tags: HashMap<usize, String>,
    /// Monotonic DOM mutation revision, bumped by all arena mutation helpers.
    /// Layout/paint caches use this as an O(1) invalidation signal; direct
    /// (non-helper) field edits are caught by [`Document::fingerprint`].
    pub revision: u64,
    /// Node ids whose subtree style/layout may be stale. Mutating a node marks
    /// it and its ancestor chain (crossing shadow-root hosts) dirty.
    dirty_nodes: HashSet<usize>,
}

/// Element namespace classification for parsed foreign content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ElementNamespace {
    Html,
    Svg,
    MathMl,
    Other,
}

const VOID_TAGS: &[&str] = &[
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
    "track", "wbr",
];

fn is_text_tag(tag: &str) -> bool {
    matches!(
        tag,
        "h1" | "h2" | "h3" | "h4" | "p" | "span" | "a" | "li" | "strong" | "em" | "label" | "button"
            | "small" | "blockquote" | "code"
    )
}

impl Document {
    /// Current DOM mutation revision.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// Advances the document mutation revision without touching the dirty set.
    pub fn bump_revision(&mut self) {
        self.revision = self.revision.wrapping_add(1);
    }

    /// Marks `id` and all of its ancestors dirty. The ancestor chain crosses
    /// from a shadow root to its host element so host-level style/layout
    /// consumers are notified as well.
    pub fn mark_dirty(&mut self, id: usize) {
        if id >= self.nodes.len() {
            return;
        }
        let mut cur = Some(id);
        let mut guard = 0usize;
        let limit = self.nodes.len().saturating_mul(2).saturating_add(4);
        while let Some(node) = cur {
            if node >= self.nodes.len() {
                break;
            }
            if !self.dirty_nodes.insert(node) {
                // Ancestors were marked when this node was first inserted.
                break;
            }
            let mut parent = self.parent_of(node);
            if parent.is_none() && self.tag(node) == Some(SHADOW_ROOT_TAG) {
                parent = self.host_of_shadow_root(node);
            }
            cur = parent;
            guard += 1;
            if guard > limit {
                break;
            }
        }
    }

    /// Marks `id` and every descendant (including shadow trees hosted below
    /// it) dirty. Ancestors of `id` are marked as well.
    pub fn mark_dirty_subtree(&mut self, id: usize) {
        self.mark_dirty(id);
        let mut stack = vec![id];
        let mut seen: HashSet<usize> = HashSet::new();
        while let Some(node) = stack.pop() {
            if node >= self.nodes.len() || !seen.insert(node) {
                continue;
            }
            self.dirty_nodes.insert(node);
            if let Some(n) = self.nodes.get(node) {
                stack.extend(n.children.iter().copied());
            }
            if let Some(root_id) = self.shadow_root_id(node) {
                stack.push(root_id);
            }
        }
    }

    /// Bumps the revision and marks `id` (and its ancestors) dirty.
    pub fn touch(&mut self, id: usize) {
        self.bump_revision();
        self.mark_dirty(id);
    }

    /// True when `id` is in the dirty-node set.
    pub fn is_dirty(&self, id: usize) -> bool {
        self.dirty_nodes.contains(&id)
    }

    /// Number of dirty node ids (mutated nodes plus their ancestors).
    pub fn dirty_count(&self) -> usize {
        self.dirty_nodes.len()
    }

    /// Returns the dirty node ids in ascending order.
    pub fn dirty_nodes(&self) -> Vec<usize> {
        let mut out: Vec<usize> = self.dirty_nodes.iter().copied().collect();
        out.sort_unstable();
        out
    }

    /// Clears the dirty-node set (for example after a full layout pass).
    pub fn clear_dirty(&mut self) {
        self.dirty_nodes.clear();
    }

    /// Removes and returns the dirty node ids in ascending order.
    pub fn take_dirty_nodes(&mut self) -> Vec<usize> {
        let mut out: Vec<usize> = self.dirty_nodes.drain().collect();
        out.sort_unstable();
        out
    }

    /// Deterministic 128-bit content fingerprint of the render-relevant DOM.
    /// Used as a conservative fallback invalidation key when a mutation path
    /// edits arena fields without going through the Document helpers
    /// (for example direct JS runtime writes), and to guard against stale
    /// layout caches.
    pub fn fingerprint(&self) -> u128 {
        let mut h1: u64 = 0xcbf2_9ce4_8422_2325;
        let mut h2: u64 = 0x9e37_79b9_7f4a_7c15;
        let mut feed = |bytes: &[u8]| {
            for &b in bytes {
                h1 ^= b as u64;
                h1 = h1.wrapping_mul(0x0000_0100_0000_01b3);
                h2 ^= (b as u64).wrapping_add(0x9e);
                h2 = h2.wrapping_mul(0x9e37_79b1_85eb_ca87).rotate_left(7);
            }
        };
        let feed_usize = |v: usize, feed: &mut dyn FnMut(&[u8])| {
            feed(&(v as u64).to_le_bytes());
        };
        let feed_str = |s: &str, feed: &mut dyn FnMut(&[u8])| {
            feed(&(s.len() as u64).to_le_bytes());
            feed(s.as_bytes());
        };
        feed_usize(self.root, &mut feed);
        feed_usize(self.nodes.len(), &mut feed);
        feed_usize(self.doctype.as_ref().map(|s| s.len()).unwrap_or(usize::MAX), &mut feed);
        for node in &self.nodes {
            feed_usize(node.id, &mut feed);
            match node.parent {
                Some(p) => {
                    feed(&[1]);
                    feed_usize(p, &mut feed);
                }
                None => feed(&[0]),
            }
            feed_usize(node.children.len(), &mut feed);
            for &c in &node.children {
                feed_usize(c, &mut feed);
            }
            match &node.kind {
                NodeKind::Text(t) => {
                    feed(&[1]);
                    feed_str(t, &mut feed);
                }
                NodeKind::Element { tag, attrs } => {
                    feed(&[2]);
                    feed_str(tag, &mut feed);
                    feed_usize(attrs.len(), &mut feed);
                    for (k, v) in attrs {
                        feed_str(k, &mut feed);
                        feed_str(v, &mut feed);
                    }
                }
            }
        }
        let mut shadow: Vec<(&usize, &ShadowRoot)> = self.shadow_roots.iter().collect();
        shadow.sort_by_key(|(host, _)| **host);
        feed_usize(shadow.len(), &mut feed);
        for (host, sr) in shadow {
            feed_usize(*host, &mut feed);
            feed_usize(sr.root, &mut feed);
            feed(&[match sr.mode {
                ShadowRootMode::Open => 1,
                ShadowRootMode::Closed => 2,
            }]);
        }
        let mut ns: Vec<(&usize, &ElementNamespace)> = self.namespaces.iter().collect();
        ns.sort_by_key(|(id, _)| **id);
        feed_usize(ns.len(), &mut feed);
        for (id, n) in ns {
            feed_usize(*id, &mut feed);
            feed(&[match n {
                ElementNamespace::Html => 0,
                ElementNamespace::Svg => 1,
                ElementNamespace::MathMl => 2,
                ElementNamespace::Other => 3,
            }]);
        }
        let mut ft: Vec<(&usize, &String)> = self.foreign_tags.iter().collect();
        ft.sort_by_key(|(id, _)| **id);
        feed_usize(ft.len(), &mut feed);
        for (id, tag) in ft {
            feed_usize(*id, &mut feed);
            feed_str(tag, &mut feed);
        }
        ((h1 as u128) << 64) | (h2 as u128)
    }

    /// HTML5 tree-construction parser (Servo html5ever) converted to arena DOM.
    pub fn parse(src: &str) -> Self {
        let mut opts = html5ever::ParseOpts::default();
        // Match a modern browser with scripting enabled: `<noscript>`
        // contents are parsed as inert raw text instead of live markup.
        opts.tree_builder.scripting_enabled = true;
        let dom = parse_document(RcDom::default(), opts)
            .from_utf8()
            .read_from(&mut src.as_bytes())
            .expect("html5ever parse");
        let mut doc = Document {
            nodes: vec![Node {
                id: 0,
                parent: None,
                children: Vec::new(),
                kind: NodeKind::Element { tag: "#document".into(), attrs: Vec::new() },
            }],
            root: 0,
            shadow_roots: HashMap::new(),
            doctype: None,
            template_contents: HashMap::new(),
            namespaces: HashMap::new(),
            foreign_tags: HashMap::new(),
            revision: 0,
            dirty_nodes: HashSet::new(),
        };
        convert_html5ever_node(&dom.document, &mut doc, 0);
        // Parsing builds a fresh document; internal declarative-shadow helper
        // bumps are not user-visible mutations.
        doc.dirty_nodes.clear();
        doc.revision = 0;
        doc
    }

    /// Legacy hand-written parser retained for comparison/fallback.
    pub fn parse_legacy(src: &str) -> Self {
        let mut doc = Document {
            nodes: vec![Node {
                id: 0,
                parent: None,
                children: Vec::new(),
                kind: NodeKind::Element { tag: "#document".into(), attrs: Vec::new() },
            }],
            root: 0,
            shadow_roots: HashMap::new(),
            doctype: None,
            template_contents: HashMap::new(),
            namespaces: HashMap::new(),
            foreign_tags: HashMap::new(),
            revision: 0,
            dirty_nodes: HashSet::new(),
        };
        let mut stack: Vec<usize> = vec![0];
        let bytes = src.as_bytes();
        let len = bytes.len();
        let mut i = 0usize;

        while i < len {
            if bytes[i] == b'<' {
                if src[i..].starts_with("<!--") {
                    if let Some(pos) = src[i + 4..].find("-->") {
                        i = i + 4 + pos + 3;
                    } else {
                        i = len;
                    }
                    continue;
                }
                if src[i..].starts_with("<!") || src[i..].starts_with("<?") {
                    if let Some(pos) = src[i..].find('>') {
                        i = i + pos + 1;
                    } else {
                        i = len;
                    }
                    continue;
                }
                if src[i..].starts_with("</") {
                    let start = i + 2;
                    let mut j = start;
                    while j < len
                        && (bytes[j].is_ascii_alphanumeric()
                            || bytes[j] == b'-'
                            || bytes[j] == b':'
                            || bytes[j] == b'_')
                    {
                        j += 1;
                    }
                    let tag = src[start..j].to_ascii_lowercase();
                    while j < len && bytes[j] != b'>' {
                        j += 1;
                    }
                    i = if j < len { j + 1 } else { len };
                    if let Some(pos) = stack.iter().rposition(|&id| doc.tag(id) == Some(tag.as_str())) {
                        if pos > 0 {
                            stack.truncate(pos);
                        }
                    }
                    continue;
                }
                if i + 1 < len && bytes[i + 1].is_ascii_alphabetic() {
                    let (kind, next_i, self_closing, raw) = parse_start_tag(src, i);
                    let node_id = doc.nodes.len();
                    let parent = *stack.last().unwrap_or(&0);
                    let tag = match &kind {
                        NodeKind::Element { tag, .. } => tag.clone(),
                        _ => String::new(),
                    };
                    doc.nodes.push(Node {
                        id: node_id,
                        parent: Some(parent),
                        children: Vec::new(),
                        kind,
                    });
                    doc.nodes[parent].children.push(node_id);
                    i = next_i;
                    if raw {
                        let close = format!("</{}", tag);
                        if let Some(pos) = find_ci(src, &close, i) {
                            if tag == "style" || tag == "script" {
                                // Keep <style> text for the layout cascade and
                                // <script> text so the JS runtime can execute it.
                                let raw_text = &src[i..pos];
                                if !raw_text.is_empty() {
                                    let text_id = doc.nodes.len();
                                    doc.nodes.push(Node {
                                        id: text_id,
                                        parent: Some(node_id),
                                        children: Vec::new(),
                                        kind: NodeKind::Text(raw_text.to_string()),
                                    });
                                    doc.nodes[node_id].children.push(text_id);
                                }
                            }
                            if let Some(gt) = src[pos..].find('>') {
                                i = pos + gt + 1;
                            } else {
                                i = len;
                            }
                        } else {
                            i = len;
                        }
                    } else if !self_closing && !VOID_TAGS.contains(&tag.as_str()) {
                        stack.push(node_id);
                    }
                    continue;
                }
            }

            // Text run until next '<'
            let mut j = i + 1;
            while j < len && bytes[j] != b'<' {
                j += 1;
            }
            let raw = &src[i..j];
            if !raw.is_empty() {
                let parent = *stack.last().unwrap_or(&0);
                let id = doc.nodes.len();
                doc.nodes.push(Node {
                    id,
                    parent: Some(parent),
                    children: Vec::new(),
                    kind: NodeKind::Text(decode_entities(raw)),
                });
                doc.nodes[parent].children.push(id);
            }
            i = j;
        }
        doc
    }

    pub fn tag(&self, id: usize) -> Option<&str> {
        self.nodes.get(id).and_then(|n| match &n.kind {
            NodeKind::Element { tag, .. } => Some(tag.as_str()),
            _ => None,
        })
    }

    pub fn attr(&self, id: usize, name: &str) -> Option<&str> {
        self.nodes.get(id).and_then(|n| match &n.kind {
            NodeKind::Element { attrs, .. } => attrs
                .iter()
                .find(|(k, _)| k == name || k.eq_ignore_ascii_case(name))
                .map(|(_, v)| v.as_str()),
            _ => None,
        })
    }

    pub fn text_content(&self, id: usize) -> String {
        let mut out = String::new();
        self.collect_text(id, &mut out);
        out
    }

    fn collect_text(&self, id: usize, out: &mut String) {
        if let Some(node) = self.nodes.get(id) {
            match &node.kind {
                NodeKind::Text(t) => out.push_str(t),
                NodeKind::Element { .. } => {
                    for &c in &node.children {
                        self.collect_text(c, out);
                    }
                }
            }
        }
    }

    fn is_raw_text_parent(&self, id: usize) -> bool {
        let Some(parent) = self.parent_of(id) else { return false };
        self.tag(parent)
            .map(|tag| {
                matches!(
                    tag,
                    "script"
                        | "style"
                        | "xmp"
                        | "iframe"
                        | "noembed"
                        | "noframes"
                        | "plaintext"
                        | "noscript"
                )
            })
            .unwrap_or(false)
    }

    pub fn find_first(&self, tag: &str) -> Option<usize> {
        self.nodes
            .iter()
            .find(|n| matches!(&n.kind, NodeKind::Element { tag: t, .. } if t == tag))
            .map(|n| n.id)
    }

    /// Original source tag name for foreign (SVG/MathML) elements. HTML
    /// elements return their lower-cased tag.
    pub fn original_tag(&self, id: usize) -> Option<&str> {
        self.foreign_tags
            .get(&id)
            .map(|s| s.as_str())
            .or_else(|| self.tag(id))
    }

    /// Namespace of an element node (defaults to HTML for arena-created nodes).
    pub fn namespace_of(&self, id: usize) -> Option<ElementNamespace> {
        self.tag(id)?;
        Some(
            self.namespaces
                .get(&id)
                .copied()
                .unwrap_or(ElementNamespace::Html),
        )
    }

    /// Serialized inner HTML of a `<template>` element, preserving inert
    /// template contents (markup, comments and nested templates).
    pub fn template_content_html(&self, template_id: usize) -> Option<&str> {
        self.template_contents.get(&template_id).map(|s| s.as_str())
    }

    /// Document title: text content of the first `<title>` element with ASCII
    /// whitespace collapsed and trimmed (matching document.title behaviour).
    pub fn document_title(&self) -> Option<String> {
        let id = self.find_first("title")?;
        let raw = self.text_content(id);
        let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
        Some(collapsed)
    }

    /// Value of the first `<base href>` element in document order.
    pub fn base_href(&self) -> Option<String> {
        for node in &self.nodes {
            if let NodeKind::Element { tag, attrs } = &node.kind {
                if tag == "base" {
                    if let Some((_, v)) = attrs.iter().find(|(k, _)| k.eq_ignore_ascii_case("href")) {
                        return Some(v.clone());
                    }
                }
            }
        }
        None
    }

    /// Charset declared by a `<meta charset>` or
    /// `<meta http-equiv="content-type" content="...; charset=...">` element.
    pub fn meta_charset(&self) -> Option<String> {
        for node in &self.nodes {
            if let NodeKind::Element { tag, attrs } = &node.kind {
                if tag != "meta" {
                    continue;
                }
                if let Some((_, v)) = attrs.iter().find(|(k, _)| k.eq_ignore_ascii_case("charset")) {
                    let charset = v.trim().to_ascii_lowercase();
                    if !charset.is_empty() {
                        return Some(charset);
                    }
                }
                let http_equiv = attrs
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case("http-equiv"))
                    .map(|(_, v)| v.trim().to_ascii_lowercase());
                if http_equiv.as_deref() == Some("content-type") {
                    if let Some((_, content)) =
                        attrs.iter().find(|(k, _)| k.eq_ignore_ascii_case("content"))
                    {
                        if let Some(pos) = content.to_ascii_lowercase().find("charset=") {
                            let rest = &content[pos + "charset=".len()..];
                            let charset = rest
                                .trim_start_matches(['"', '\''])
                                .split(|c: char| c == ';' || c.is_whitespace() || c == '"' || c == '\'')
                                .next()
                                .unwrap_or("")
                                .trim()
                                .to_ascii_lowercase();
                            if !charset.is_empty() {
                                return Some(charset);
                            }
                        }
                    }
                }
            }
        }
        None
    }

    // -----------------------------------------------------------------------
    // Shadow DOM helpers.
    // -----------------------------------------------------------------------

    /// Attaches a new shadow root to `host`. Returns `None` if the host is not
    /// an element or already has a shadow root attached.
    pub fn attach_shadow_root(&mut self, host: usize, mode: ShadowRootMode) -> Option<usize> {
        if host >= self.nodes.len() || self.shadow_roots.contains_key(&host) {
            return None;
        }
        let tag = self.tag(host)?;
        if tag.starts_with('#') {
            return None;
        }
        let root = self.nodes.len();
        self.nodes.push(Node {
            id: root,
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Element {
                tag: SHADOW_ROOT_TAG.to_string(),
                attrs: vec![("data-shadow-mode".to_string(), mode.as_str().to_string())],
            },
        });
        self.shadow_roots.insert(host, ShadowRoot { host, root, mode });
        self.bump_revision();
        self.mark_dirty(host);
        self.mark_dirty(root);
        Some(root)
    }

    pub fn shadow_root(&self, host: usize) -> Option<&ShadowRoot> {
        self.shadow_roots.get(&host)
    }

    pub fn shadow_root_id(&self, host: usize) -> Option<usize> {
        self.shadow_roots.get(&host).map(|sr| sr.root)
    }

    pub fn shadow_mode(&self, host: usize) -> Option<ShadowRootMode> {
        self.shadow_roots.get(&host).map(|sr| sr.mode)
    }

    pub fn host_of_shadow_root(&self, root_id: usize) -> Option<usize> {
        self.shadow_roots
            .values()
            .find(|sr| sr.root == root_id)
            .map(|sr| sr.host)
    }

    /// Returns the nearest enclosing `#shadow-root` node id containing `node`
    /// (or `Some(node)` if `node` itself is a shadow root). Parent links are
    /// followed; the shadow-root -> host relationship is not crossed.
    pub fn enclosing_shadow_root_id(&self, node: usize) -> Option<usize> {
        if self.shadow_roots.is_empty() {
            return None;
        }
        let mut cur = Some(node);
        let mut guard = 0usize;
        let limit = self.nodes.len() + 1;
        while let Some(id) = cur {
            if self.tag(id) == Some(SHADOW_ROOT_TAG) {
                return Some(id);
            }
            cur = self.parent_of(id);
            guard += 1;
            if guard > limit {
                break;
            }
        }
        None
    }

    /// If `node` is inside a shadow tree, returns the host element of the
    /// nearest enclosing shadow root.
    pub fn containing_shadow_host(&self, node: usize) -> Option<usize> {
        let mut cur = Some(node);
        let mut guard = 0usize;
        while let Some(id) = cur {
            if self.tag(id) == Some(SHADOW_ROOT_TAG) {
                return self.host_of_shadow_root(id);
            }
            cur = self.parent_of(id);
            guard += 1;
            if guard > self.nodes.len() + 1 {
                break;
            }
        }
        None
    }

    /// True when `ancestor` is an inclusive host-including ancestor of `node`:
    /// the parent chain is followed and crossing a shadow root visits its host.
    pub fn is_host_including_inclusive_ancestor(&self, ancestor: usize, node: usize) -> bool {
        let mut cur = Some(node);
        let mut guard = 0usize;
        let limit = self.nodes.len() * 2 + 4;
        while let Some(id) = cur {
            if id == ancestor {
                return true;
            }
            let mut parent = self.parent_of(id);
            if parent.is_none() && self.tag(id) == Some(SHADOW_ROOT_TAG) {
                parent = self.host_of_shadow_root(id);
            }
            cur = parent;
            guard += 1;
            if guard > limit {
                break;
            }
        }
        false
    }

    /// Children that should participate in rendering for `id`. Shadow hosts
    /// render their shadow tree instead of their light DOM children.
    pub fn rendered_children(&self, id: usize) -> Vec<usize> {
        if let Some(root_id) = self.shadow_root_id(id) {
            self.nodes
                .get(root_id)
                .map(|n| n.children.clone())
                .unwrap_or_default()
        } else {
            self.nodes
                .get(id)
                .map(|n| n.children.clone())
                .unwrap_or_default()
        }
    }

    /// Light DOM nodes assigned to a `<slot>` inside a shadow tree. If the
    /// slot is not in a shadow tree this returns an empty list.
    ///
    /// Mirrors the basic slot-assignment rules: only the first `<slot>` with a
    /// given name in a shadow tree receives nodes (so duplicate slots never
    /// render the same light DOM node twice), named slots receive elements
    /// whose `slot` attribute matches, and the default slot receives text nodes
    /// and elements without a matching `slot` attribute.
    pub fn slot_assigned_nodes(&self, slot_id: usize) -> Vec<usize> {
        if self.tag(slot_id) != Some("slot") {
            return Vec::new();
        }
        let Some(root_id) = self.enclosing_shadow_root_id(slot_id) else {
            return Vec::new();
        };
        if self.tag(root_id) != Some(SHADOW_ROOT_TAG) {
            return Vec::new();
        }
        let Some(host) = self.host_of_shadow_root(root_id) else {
            return Vec::new();
        };
        let slot_name = self.slot_name(slot_id);
        if self.first_matching_slot_in_shadow_tree(root_id, &slot_name) != Some(slot_id) {
            return Vec::new();
        }
        let Some(host_node) = self.nodes.get(host) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for &c in &host_node.children {
            match &self.nodes[c].kind {
                NodeKind::Text(_) => {
                    if slot_name.is_empty() {
                        out.push(c);
                    }
                }
                NodeKind::Element { tag, attrs } => {
                    if tag == "template" {
                        continue;
                    }
                    // Slot names are case-sensitive and are matched exactly
                    // against the element's `slot` attribute value.
                    let assigned = attrs
                        .iter()
                        .find(|(k, _)| k.eq_ignore_ascii_case("slot"))
                        .map(|(_, v)| v.as_str())
                        .unwrap_or("");
                    if assigned == slot_name {
                        out.push(c);
                    }
                }
            }
        }
        out
    }

    /// Flattened assigned nodes of a `<slot>` (the semantics of
    /// `assignedNodes({ flatten: true })`): nested `<slot>` slottables are
    /// replaced by their own assigned nodes, or by their fallback children when
    /// nothing is assigned to them. Active-slot tracking guards against cyclic
    /// re-projection graphs.
    pub fn slot_flattened_nodes(&self, slot_id: usize) -> Vec<usize> {
        self.flatten_slot_nodes(slot_id, true)
    }

    /// Flattened assigned nodes of a `<slot>` ignoring fallback content. Used
    /// by `::slotted()` matching so re-projected light DOM nodes are matched
    /// while slot fallback nodes are not.
    pub fn slot_flattened_assigned_nodes(&self, slot_id: usize) -> Vec<usize> {
        self.flatten_slot_nodes(slot_id, false)
    }

    fn flatten_slot_nodes(&self, slot_id: usize, use_fallback: bool) -> Vec<usize> {
        if self.tag(slot_id) != Some("slot") {
            return Vec::new();
        }
        fn walk(
            doc: &Document,
            ids: &[usize],
            out: &mut Vec<usize>,
            active: &mut HashSet<usize>,
            depth: usize,
            use_fallback: bool,
        ) {
            if depth > 64 {
                return;
            }
            for &id in ids {
                if doc.tag(id) == Some("slot") {
                    if !active.insert(id) {
                        continue;
                    }
                    let assigned = doc.slot_assigned_nodes(id);
                    if !assigned.is_empty() {
                        walk(doc, &assigned, out, active, depth + 1, use_fallback);
                    } else if use_fallback {
                        let fallback = doc
                            .nodes
                            .get(id)
                            .map(|n| n.children.clone())
                            .unwrap_or_default();
                        walk(doc, &fallback, out, active, depth + 1, use_fallback);
                    }
                    active.remove(&id);
                } else {
                    out.push(id);
                }
            }
        }
        let mut out = Vec::new();
        let mut active = HashSet::new();
        active.insert(slot_id);
        let assigned = self.slot_assigned_nodes(slot_id);
        if !assigned.is_empty() {
            walk(self, &assigned, &mut out, &mut active, 0, use_fallback);
        } else if use_fallback {
            let fallback = self
                .nodes
                .get(slot_id)
                .map(|n| n.children.clone())
                .unwrap_or_default();
            walk(self, &fallback, &mut out, &mut active, 0, use_fallback);
        }
        out
    }

    fn slot_name(&self, slot_id: usize) -> String {
        self.attr(slot_id, "name").unwrap_or("").to_string()
    }

    fn first_matching_slot_in_shadow_tree(&self, root_id: usize, slot_name: &str) -> Option<usize> {
        fn walk(doc: &Document, id: usize, name: &str, depth: usize) -> Option<usize> {
            if depth > 512 {
                return None;
            }
            let node = doc.nodes.get(id)?;
            if doc.tag(id) == Some("slot") && doc.slot_name(id) == name {
                return Some(id);
            }
            for &c in &node.children {
                if let Some(found) = walk(doc, c, name, depth + 1) {
                    return Some(found);
                }
            }
            None
        }
        walk(self, root_id, slot_name, 0)
    }

    /// True if `node` is connected to the document root through parent links.
    /// A shadow root is connected when its host element is connected.
    pub fn is_connected(&self, node: usize) -> bool {
        if self.tag(node) == Some(SHADOW_ROOT_TAG) {
            return self
                .host_of_shadow_root(node)
                .map(|host| self.is_connected(host))
                .unwrap_or(false);
        }
        let mut cur = Some(node);
        let mut guard = 0usize;
        while let Some(id) = cur {
            if id == self.root {
                return true;
            }
            if self.tag(id) == Some(SHADOW_ROOT_TAG) {
                return self
                    .host_of_shadow_root(id)
                    .map(|host| self.is_connected(host))
                    .unwrap_or(false);
            }
            cur = self.parent_of(id);
            guard += 1;
            if guard > self.nodes.len() + 1 {
                break;
            }
        }
        false
    }

    /// Collects all element node ids in the subtree rooted at `root`. When
    /// `include_shadow` is true, shadow trees hosted by elements in the subtree
    /// are traversed as well.
    pub fn all_element_ids(&self, root: usize, include_shadow: bool) -> Vec<usize> {
        fn walk(
            doc: &Document,
            id: usize,
            include_shadow: bool,
            out: &mut Vec<usize>,
            depth: usize,
        ) {
            if depth > 512 {
                return;
            }
            let Some(node) = doc.nodes.get(id) else { return };
            if let NodeKind::Element { tag, .. } = &node.kind {
                if !tag.starts_with('#') {
                    out.push(id);
                }
                if include_shadow {
                    if let Some(root_id) = doc.shadow_root_id(id) {
                        if let Some(root_node) = doc.nodes.get(root_id) {
                            for &c in &root_node.children {
                                walk(doc, c, include_shadow, out, depth + 1);
                            }
                        }
                    }
                }
            }
            for &c in &node.children {
                walk(doc, c, include_shadow, out, depth + 1);
            }
        }
        let mut out = Vec::new();
        walk(self, root, include_shadow, &mut out, 0);
        out
    }

    // -----------------------------------------------------------------------
    // DOM mutation helpers used by the JS runtime.
    // -----------------------------------------------------------------------

    pub fn create_element(&mut self, tag: &str, attrs: Vec<(String, String)>) -> usize {
        let id = self.nodes.len();
        self.nodes.push(Node {
            id,
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Element { tag: tag.to_ascii_lowercase(), attrs },
        });
        id
    }

    pub fn create_text(&mut self, text: &str) -> usize {
        let id = self.nodes.len();
        self.nodes.push(Node {
            id,
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Text(text.to_string()),
        });
        id
    }

    pub fn append_child(&mut self, parent: usize, child: usize) -> bool {
        if parent >= self.nodes.len() || child >= self.nodes.len() || parent == child {
            return false;
        }
        // Reject moves that would create a parent/child cycle, including
        // through the shadow-root -> host relationship.
        if self.is_host_including_inclusive_ancestor(child, parent) {
            return false;
        }
        let old_parent = self.nodes[child].parent;
        if let Some(old) = old_parent {
            if let Some(p) = self.nodes.get_mut(old) {
                p.children.retain(|&c| c != child);
            }
        }
        self.nodes[child].parent = Some(parent);
        self.nodes[parent].children.push(child);
        self.bump_revision();
        self.mark_dirty(parent);
        if let Some(old) = old_parent {
            if old != parent {
                self.mark_dirty(old);
            }
        }
        self.mark_dirty(child);
        true
    }

    pub fn remove_node(&mut self, id: usize) -> bool {
        let Some(node) = self.nodes.get(id) else { return false };
        let Some(parent) = node.parent else { return false };
        if let Some(p) = self.nodes.get_mut(parent) {
            p.children.retain(|&c| c != id);
        }
        self.nodes[id].parent = None;
        self.bump_revision();
        self.mark_dirty(parent);
        self.mark_dirty(id);
        true
    }

    pub fn set_attr(&mut self, id: usize, name: &str, value: &str) {
        let mut changed = false;
        let Some(node) = self.nodes.get_mut(id) else { return };
        if let NodeKind::Element { attrs, .. } = &mut node.kind {
            if let Some((_, v)) = attrs.iter_mut().find(|(k, _)| k.eq_ignore_ascii_case(name)) {
                if v != value {
                    *v = value.to_string();
                    changed = true;
                }
            } else {
                attrs.push((name.to_ascii_lowercase(), value.to_string()));
                changed = true;
            }
        }
        if changed {
            self.touch(id);
        }
    }

    pub fn remove_attr(&mut self, id: usize, name: &str) {
        let mut changed = false;
        let Some(node) = self.nodes.get_mut(id) else { return };
        if let NodeKind::Element { attrs, .. } = &mut node.kind {
            let before = attrs.len();
            attrs.retain(|(k, _)| !k.eq_ignore_ascii_case(name));
            changed = attrs.len() != before;
        }
        if changed {
            self.touch(id);
        }
    }

    /// Replaces the node's content with plain text.
    pub fn set_text(&mut self, id: usize, text: &str) {
        if id >= self.nodes.len() {
            return;
        }
        if let NodeKind::Text(existing) = &self.nodes[id].kind {
            if existing == text {
                return;
            }
            self.nodes[id].kind = NodeKind::Text(text.to_string());
            self.touch(id);
            return;
        }
        let same = {
            let children = &self.nodes[id].children;
            if text.is_empty() {
                children.is_empty()
            } else if children.len() == 1 {
                matches!(self.nodes.get(children[0]).map(|n| &n.kind), Some(NodeKind::Text(t)) if t == text)
            } else {
                false
            }
        };
        if same {
            return;
        }
        self.nodes[id].children.clear();
        if !text.is_empty() {
            let t = self.create_text(text);
            self.nodes[t].parent = Some(id);
            self.nodes[id].children.push(t);
        }
        self.touch(id);
    }

    /// Serialised inner HTML of a node (children only).
    pub fn inner_html(&self, id: usize) -> String {
        let mut out = String::new();
        if let Some(node) = self.nodes.get(id) {
            if self.tag(id) == Some("template") {
                if let Some(content) = self.template_contents.get(&id) {
                    out.push_str(content);
                } else {
                    for &c in &node.children {
                        self.serialize_node(c, &mut out);
                    }
                }
            } else {
                for &c in &node.children {
                    self.serialize_node(c, &mut out);
                }
            }
        }
        out
    }

    /// Serialised outer HTML of a node.
    pub fn outer_html(&self, id: usize) -> String {
        let mut out = String::new();
        self.serialize_node(id, &mut out);
        out
    }

    fn serialize_node(&self, id: usize, out: &mut String) {
        let Some(node) = self.nodes.get(id) else { return };
        match &node.kind {
            NodeKind::Text(t) => {
                if self.is_raw_text_parent(id) {
                    // Browsers serialize script/style/etc. text verbatim; HTML
                    // entities are not decoded in raw text elements.
                    out.push_str(t);
                } else {
                    for ch in t.chars() {
                        match ch {
                            '&' => out.push_str("&amp;"),
                            '<' => out.push_str("&lt;"),
                            '>' => out.push_str("&gt;"),
                            _ => out.push(ch),
                        }
                    }
                }
            }
            NodeKind::Element { tag, attrs } => {
                out.push('<');
                out.push_str(tag);
                for (k, v) in attrs {
                    out.push(' ');
                    out.push_str(k);
                    out.push_str("=\"");
                    for ch in v.chars() {
                        match ch {
                            '&' => out.push_str("&amp;"),
                            '"' => out.push_str("&quot;"),
                            '<' => out.push_str("&lt;"),
                            _ => out.push(ch),
                        }
                    }
                    out.push('"');
                }
                out.push('>');
                if !VOID_TAGS.contains(&tag.as_str()) {
                    if tag == "template" {
                        if let Some(content) = self.template_contents.get(&id) {
                            out.push_str(content);
                        } else {
                            for &c in &node.children {
                                self.serialize_node(c, out);
                            }
                        }
                    } else {
                        for &c in &node.children {
                            self.serialize_node(c, out);
                        }
                    }
                    out.push_str("</");
                    out.push_str(tag);
                    out.push('>');
                }
            }
        }
    }

    /// Parses an HTML fragment and replaces the children of `parent`.
    pub fn set_inner_html(&mut self, parent: usize, html: &str) {
        if parent >= self.nodes.len() {
            return;
        }
        if matches!(self.nodes[parent].kind, NodeKind::Text(_)) {
            if matches!(&self.nodes[parent].kind, NodeKind::Text(t) if t == html) {
                return;
            }
            self.nodes[parent].kind = NodeKind::Text(html.to_string());
            self.touch(parent);
            return;
        }
        let fragment = Document::parse(&format!("<body>{}</body>", html));
        self.nodes[parent].children.clear();
        let Some(body) = fragment.find_first("body") else {
            self.touch(parent);
            return;
        };
        let mut mapping: Vec<usize> = vec![usize::MAX; fragment.nodes.len()];
        mapping[body] = parent;
        if let Some(sr) = fragment.shadow_roots.get(&body) {
            if let Some(new_root) = self.attach_shadow_root(parent, sr.mode) {
                if sr.root < mapping.len() {
                    mapping[sr.root] = new_root;
                }
            }
        }
        for n in &fragment.nodes {
            let mapped = mapping[n.id];
            if mapped == usize::MAX {
                continue;
            }
            if fragment.tag(n.id) == Some(SHADOW_ROOT_TAG) {
                let new_root = mapped;
                for &c in &n.children {
                    if c < mapping.len() {
                        mapping[c] = new_root;
                    }
                }
                continue;
            }
            match &n.kind {
                NodeKind::Text(t) => {
                    if mapped == parent {
                        let tid = self.create_text(t);
                        self.nodes[tid].parent = Some(parent);
                        self.nodes[parent].children.push(tid);
                    } else {
                        let tid = self.create_text(t);
                        self.nodes[tid].parent = Some(mapped);
                        self.nodes[mapped].children.push(tid);
                    }
                }
                NodeKind::Element { tag, attrs } => {
                    if n.id == body {
                        for &c in &n.children {
                            if c < mapping.len() {
                                mapping[c] = parent;
                            }
                        }
                        continue;
                    }
                    let eid = self.create_element(tag, attrs.clone());
                    self.nodes[eid].parent = Some(mapped);
                    self.nodes[mapped].children.push(eid);
                    if let Some(ns) = fragment.namespaces.get(&n.id) {
                        self.namespaces.insert(eid, *ns);
                    }
                    if let Some(orig) = fragment.foreign_tags.get(&n.id) {
                        self.foreign_tags.insert(eid, orig.clone());
                    }
                    if let Some(tc) = fragment.template_contents.get(&n.id) {
                        self.template_contents.insert(eid, tc.clone());
                    }
                    if let Some(sr) = fragment.shadow_roots.get(&n.id) {
                        if let Some(new_root) = self.attach_shadow_root(eid, sr.mode) {
                            if sr.root < mapping.len() {
                                mapping[sr.root] = new_root;
                            }
                        }
                    }
                    for &c in &n.children {
                        if c < mapping.len() {
                            mapping[c] = eid;
                        }
                    }
                }
            }
        }
        self.touch(parent);
    }

    /// Parses an HTML fragment and appends its nodes to `parent`.
    pub fn append_html(&mut self, parent: usize, html: &str) {
        self.import_fragment(parent, html, None);
    }

    /// Parses an HTML fragment and inserts its nodes right after `anchor`
    /// (or appends to the anchor's parent if possible).
    pub fn insert_html_after(&mut self, anchor: usize, html: &str) {
        let Some(parent) = self.parent_of(anchor) else {
            self.append_html(anchor, html);
            return;
        };
        self.import_fragment(parent, html, Some(anchor));
    }

    fn import_fragment(&mut self, parent: usize, html: &str, after: Option<usize>) {
        if parent >= self.nodes.len() {
            return;
        }
        let fragment = Document::parse(&format!("<body>{}</body>", html));
        let Some(body) = fragment.find_first("body") else { return };
        let mut mapping: Vec<usize> = vec![usize::MAX; fragment.nodes.len()];
        mapping[body] = parent;
        let mut roots: Vec<usize> = Vec::new();
        for n in &fragment.nodes {
            let mapped = mapping[n.id];
            if mapped == usize::MAX {
                continue;
            }
            if fragment.tag(n.id) == Some(SHADOW_ROOT_TAG) {
                let new_root = mapped;
                for &c in &n.children {
                    if c < mapping.len() {
                        mapping[c] = new_root;
                    }
                }
                continue;
            }
            if n.id == body {
                if let Some(sr) = fragment.shadow_roots.get(&body) {
                    if let Some(new_root) = self.attach_shadow_root(parent, sr.mode) {
                        if sr.root < mapping.len() {
                            mapping[sr.root] = new_root;
                        }
                    }
                }
                for &c in &n.children {
                    if c < mapping.len() {
                        mapping[c] = parent;
                    }
                }
                continue;
            }
            let new_id = match &n.kind {
                NodeKind::Text(t) => self.create_text(t),
                NodeKind::Element { tag, attrs } => self.create_element(tag, attrs.clone()),
            };
            self.nodes[new_id].parent = Some(mapped);
            if mapped == parent {
                roots.push(new_id);
            } else {
                self.nodes[mapped].children.push(new_id);
            }
            if let Some(ns) = fragment.namespaces.get(&n.id) {
                self.namespaces.insert(new_id, *ns);
            }
            if let Some(orig) = fragment.foreign_tags.get(&n.id) {
                self.foreign_tags.insert(new_id, orig.clone());
            }
            if let Some(tc) = fragment.template_contents.get(&n.id) {
                self.template_contents.insert(new_id, tc.clone());
            }
            if let Some(sr) = fragment.shadow_roots.get(&n.id) {
                if let Some(new_root) = self.attach_shadow_root(new_id, sr.mode) {
                    if sr.root < mapping.len() {
                        mapping[sr.root] = new_root;
                    }
                }
            }
            for &c in &n.children {
                if c < mapping.len() {
                    mapping[c] = new_id;
                }
            }
        }
        if let Some(anchor) = after {
            let children = &mut self.nodes[parent].children;
            let idx = children
                .iter()
                .position(|&c| c == anchor)
                .map(|i| i + 1)
                .unwrap_or(children.len());
            for (offset, r) in roots.into_iter().enumerate() {
                children.insert((idx + offset).min(children.len()), r);
            }
        } else {
            if roots.is_empty() {
                return;
            }
            self.nodes[parent].children.extend(roots);
        }
        self.touch(parent);
    }

    pub fn body_element(&self) -> Option<usize> {
        self.find_first("body").or_else(|| self.find_first("html"))
    }

    pub fn head_element(&self) -> Option<usize> {
        self.find_first("head")
    }

    pub fn document_element(&self) -> Option<usize> {
        self.find_first("html").or_else(|| self.body_element())
    }

    pub fn parent_of(&self, id: usize) -> Option<usize> {
        self.nodes.get(id).and_then(|n| n.parent)
    }

    pub fn classes_of(&self, id: usize) -> Vec<String> {
        self.attr(id, "class")
            .map(|c| c.split_whitespace().map(|s| s.to_string()).collect())
            .unwrap_or_default()
    }

    pub fn has_class(&self, id: usize, class: &str) -> bool {
        self.attr(id, "class")
            .map(|c| c.split_whitespace().any(|part| part == class))
            .unwrap_or(false)
    }

    /// Does element `id` match a simple CSS selector (tag, #id, .class,
    /// [attr], `*`, compound parts, descendant and child combinators, comma)?
    pub fn matches_selector(&self, id: usize, selector: &str) -> bool {
        selector.split(',').any(|part| self.matches_selector_complex(id, part.trim()))
    }

    fn matches_selector_complex(&self, id: usize, selector: &str) -> bool {
        if selector.is_empty() {
            return false;
        }
        // Tokenise into compound selectors separated by whitespace or '>'.
        let mut compounds: Vec<(String, bool)> = Vec::new(); // (compound, child_combinator)
        let mut cur = String::new();
        let mut child_comb = false;
        let mut chars = selector.chars().peekable();
        while let Some(ch) = chars.next() {
            if ch.is_whitespace() || ch == '>' {
                if !cur.is_empty() {
                    compounds.push((std::mem::take(&mut cur), child_comb));
                    child_comb = false;
                }
                if ch == '>' {
                    child_comb = true;
                } else {
                    // Look ahead for '>' skipping spaces.
                    let mut ahead = chars.clone();
                    while let Some(&n) = ahead.peek() {
                        if n.is_whitespace() {
                            ahead.next();
                        } else {
                            break;
                        }
                    }
                    if ahead.peek() == Some(&'>') {
                        // Next token is a child combinator.
                        child_comb = true;
                    }
                }
            } else {
                cur.push(ch);
            }
        }
        if !cur.is_empty() {
            compounds.push((cur, false));
        }
        if compounds.is_empty() {
            return false;
        }
        let last = compounds.len() - 1;
        if !self.matches_compound(id, &compounds[last].0) {
            return false;
        }
        self.match_ancestors(id, &compounds, last)
    }

    fn match_ancestors(&self, id: usize, compounds: &[(String, bool)], idx: usize) -> bool {
        if idx == 0 {
            return true;
        }
        let child_comb = compounds[idx].1;
        let target = &compounds[idx - 1].0;
        let mut parent = self.parent_of(id);
        if child_comb {
            return match parent {
                Some(p) => {
                    self.matches_compound(p, target) && self.match_ancestors(p, compounds, idx - 1)
                }
                None => false,
            };
        }
        while let Some(p) = parent {
            if self.tag(p).is_some()
                && self.matches_compound(p, target)
                && self.match_ancestors(p, compounds, idx - 1)
            {
                return true;
            }
            parent = self.parent_of(p);
        }
        false
    }

    pub fn matches_compound(&self, id: usize, compound: &str) -> bool {
        let Some(tag) = self.tag(id) else { return false };
        let mut rest = compound;
        // Optional tag or '*'.
        let mut i = 0;
        let bytes = rest.as_bytes();
        while i < bytes.len()
            && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-' || bytes[i] == b'*')
        {
            i += 1;
        }
        if i > 0 {
            let t = &rest[..i];
            if t != "*" && !tag.eq_ignore_ascii_case(t) {
                return false;
            }
        }
        rest = &rest[i..];
        let mut chars = rest.chars().peekable();
        while let Some(ch) = chars.next() {
            match ch {
                '#' => {
                    let mut name = String::new();
                    while let Some(&c) = chars.peek() {
                        if c.is_alphanumeric() || c == '-' || c == '_' {
                            name.push(c);
                            chars.next();
                        } else {
                            break;
                        }
                    }
                    if self.attr(id, "id") != Some(name.as_str()) {
                        return false;
                    }
                }
                '.' => {
                    let mut name = String::new();
                    while let Some(&c) = chars.peek() {
                        if c.is_alphanumeric() || c == '-' || c == '_' {
                            name.push(c);
                            chars.next();
                        } else {
                            break;
                        }
                    }
                    if !self.has_class(id, &name) {
                        return false;
                    }
                }
                '[' => {
                    let mut inner = String::new();
                    for c in chars.by_ref() {
                        if c == ']' {
                            break;
                        }
                        inner.push(c);
                    }
                    if let Some(eq) = inner.find('=') {
                        let name = inner[..eq].trim();
                        let val = inner[eq + 1..].trim().trim_matches('"').trim_matches('\'');
                        if self.attr(id, name) != Some(val) {
                            return false;
                        }
                    } else if self.attr(id, inner.trim()).is_none() {
                        return false;
                    }
                }
                _ => {}
            }
        }
        true
    }

    pub fn query_selector(&self, root: usize, selector: &str) -> Option<usize> {
        let mut found = None;
        self.walk_elements(root, &mut |id| {
            if id != root && found.is_none() && self.matches_selector(id, selector) {
                found = Some(id);
            }
        });
        found
    }

    pub fn query_selector_all(&self, root: usize, selector: &str) -> Vec<usize> {
        let mut out = Vec::new();
        self.walk_elements(root, &mut |id| {
            if id != root && self.matches_selector(id, selector) {
                out.push(id);
            }
        });
        out
    }

    pub fn walk_elements(&self, root: usize, f: &mut dyn FnMut(usize)) {
        let Some(node) = self.nodes.get(root) else { return };
        if matches!(node.kind, NodeKind::Element { .. }) {
            f(root);
        }
        for &c in &node.children {
            self.walk_elements(c, f);
        }
    }
}

fn parse_start_tag(src: &str, start: usize) -> (NodeKind, usize, bool, bool) {
    let bytes = src.as_bytes();
    let len = bytes.len();
    let mut i = start + 1;
    let name_start = i;
    while i < len
        && (bytes[i].is_ascii_alphanumeric()
            || bytes[i] == b'-'
            || bytes[i] == b':'
            || bytes[i] == b'_')
    {
        i += 1;
    }
    let tag = src[name_start..i].to_ascii_lowercase();
    let mut attrs: Vec<(String, String)> = Vec::new();
    let mut self_closing = false;

    loop {
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }
        if bytes[i] == b'>' {
            i += 1;
            break;
        }
        if bytes[i] == b'/' {
            if i + 1 < len && bytes[i + 1] == b'>' {
                self_closing = true;
                i += 2;
                break;
            }
            i += 1;
            continue;
        }
        let ns = i;
        while i < len
            && !bytes[i].is_ascii_whitespace()
            && bytes[i] != b'='
            && bytes[i] != b'>'
            && bytes[i] != b'/'
        {
            i += 1;
        }
        if i == ns {
            i += 1;
            continue;
        }
        let name = src[ns..i].to_ascii_lowercase();
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let mut value = String::new();
        if i < len && bytes[i] == b'=' {
            i += 1;
            while i < len && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i < len && (bytes[i] == b'"' || bytes[i] == b'\'') {
                let quote = bytes[i];
                i += 1;
                let vs = i;
                while i < len && bytes[i] != quote {
                    i += 1;
                }
                value = decode_entities(&src[vs..i.min(len)]);
                if i < len {
                    i += 1;
                }
            } else {
                let vs = i;
                while i < len && !bytes[i].is_ascii_whitespace() && bytes[i] != b'>' {
                    i += 1;
                }
                value = decode_entities(&src[vs..i]);
            }
        }
        attrs.push((name, value));
    }

    let raw = tag == "script" || tag == "style";
    (NodeKind::Element { tag, attrs }, i, self_closing, raw)
}

fn find_ci(haystack: &str, needle: &str, from: usize) -> Option<usize> {
    if from >= haystack.len() {
        return None;
    }
    let lower = haystack[from..].to_ascii_lowercase();
    lower.find(&needle.to_ascii_lowercase()).map(|p| from + p)
}

fn decode_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = rest.find('&') {
        out.push_str(&rest[..pos]);
        let after = &rest[pos..];
        let semi = after.find(';');
        let mut replaced = false;
        if let Some(semi) = semi {
            if semi <= 10 {
                let entity = &after[1..semi];
                let replacement = match entity {
                    "amp" => Some("&"),
                    "lt" => Some("<"),
                    "gt" => Some(">"),
                    "quot" => Some("\""),
                    "apos" | "#39" => Some("'"),
                    "nbsp" => Some(" "),
                    _ => None,
                };
                if let Some(r) = replacement {
                    out.push_str(r);
                    rest = &after[semi + 1..];
                    replaced = true;
                }
            }
        }
        if !replaced {
            out.push('&');
            rest = &after[1..];
        }
    }
    out.push_str(rest);
    out
}

#[allow(dead_code)]
pub fn is_inline_text_tag(tag: &str) -> bool {
    is_text_tag(tag)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_nested_document_and_attrs() {
        let doc = Document::parse(
            "<html><body><h1 id=\"t\">Hello &amp; hi</h1><p>One <b>two</b></p><video src='demo.mp4' width=320></video></body></html>",
        );
        let h1 = doc.find_first("h1").expect("h1");
        assert_eq!(doc.attr(h1, "id"), Some("t"));
        assert_eq!(doc.text_content(h1), "Hello & hi");
        let video = doc.find_first("video").expect("video");
        assert_eq!(doc.attr(video, "src"), Some("demo.mp4"));
        assert_eq!(doc.attr(video, "width"), Some("320"));
    }

    #[test]
    fn skips_comments_doctype_and_script_bodies() {
        let doc = Document::parse(
            "<!doctype html><!-- hidden --><body><script>var x = '<video>';</script><p>Visible</p></body>",
        );
        assert!(doc.find_first("video").is_none());
        assert_eq!(doc.text_content(doc.find_first("p").unwrap()).trim(), "Visible");
    }

    #[test]
    fn parses_declarative_shadow_root_and_consumes_template() {
        let doc = Document::parse(
            "<html><body>\
             <div id=\"host\"><template shadowrootmode=\"open\"><p>Shadow text</p></template><span>Light</span></div>\
             </body></html>",
        );
        let host = doc.query_selector(doc.root, "#host").expect("host");
        let sr = doc.shadow_root(host).expect("declarative shadow root");
        assert_eq!(sr.mode, ShadowRootMode::Open);
        assert_eq!(doc.tag(sr.root), Some(SHADOW_ROOT_TAG));
        let shadow_p = doc.query_selector(sr.root, "p").expect("shadow p");
        assert_eq!(doc.text_content(shadow_p).trim(), "Shadow text");
        // The declarative template is consumed by the parser and the light
        // child remains a light DOM child of the host.
        assert!(!doc.nodes[host]
            .children
            .iter()
            .any(|&c| doc.tag(c) == Some("template")));
        assert!(doc.nodes[host]
            .children
            .iter()
            .any(|&c| doc.tag(c) == Some("span")));
    }

    #[test]
    fn declarative_shadow_closed_and_legacy_attribute() {
        let doc = Document::parse(
            "<body><x-a id=\"a\"><template shadowrootmode=\"closed\"><b>Secret</b></template></x-a>\
             <x-b id=\"b\"><template shadowroot=\"open\"><i>Legacy</i></template></x-b></body>",
        );
        let a = doc.query_selector(doc.root, "#a").unwrap();
        let sa = doc.shadow_root(a).unwrap();
        assert_eq!(sa.mode, ShadowRootMode::Closed);
        assert_eq!(
            doc.text_content(doc.query_selector(sa.root, "b").unwrap()).trim(),
            "Secret"
        );
        let b = doc.query_selector(doc.root, "#b").unwrap();
        let sb = doc.shadow_root(b).unwrap();
        assert_eq!(sb.mode, ShadowRootMode::Open);
        assert_eq!(
            doc.text_content(doc.query_selector(sb.root, "i").unwrap()).trim(),
            "Legacy"
        );
    }

    #[test]
    fn regular_template_contents_are_not_rendered_in_light_dom() {
        let doc = Document::parse(
            "<body><div id=\"h\"><template><p>Hidden</p></template><span>Shown</span></div></body>",
        );
        let h = doc.query_selector(doc.root, "#h").unwrap();
        assert!(doc.shadow_root(h).is_none());
        assert!(doc.find_first("template").is_some());
        assert!(doc.find_first("p").is_none());
        assert_eq!(doc.text_content(h).trim(), "Shown");
    }

    #[test]
    fn template_contents_are_preserved_but_inert() {
        let doc = Document::parse(
            "<body><template id=\"t\"><div class=\"a\">Hi &amp; bye</div>\
             <script>window.__templateRan = true;</script>\
             <template id=\"nested\"><span>Inner</span></template></template>\
             <p>Light</p></body>",
        );
        let tpl = doc.query_selector(doc.root, "#t").unwrap();
        let content = doc.template_content_html(tpl).expect("template content");
        assert!(content.contains("<div class=\"a\">Hi &amp; bye</div>"), "content={content}");
        assert!(content.contains("<script>window.__templateRan = true;</script>"), "content={content}");
        assert!(content.contains("<template id=\"nested\"><span>Inner</span></template>"), "content={content}");
        // Template content is not inserted into the light DOM and scripts
        // inside templates are never collected for execution.
        assert!(doc.find_first("span").is_none());
        assert!(doc.query_selector(doc.root, "script").is_none());
        assert!(crate::js::inline_scripts(&doc).is_empty());
        assert_eq!(doc.find_first("p").map(|p| doc.text_content(p)).as_deref(), Some("Light"));
    }

    #[test]
    fn template_outer_html_and_inner_html_include_contents() {
        let doc = Document::parse(
            "<body><div id=\"host\"><template id=\"t\"><b>x</b></template></div></body>",
        );
        let tpl = doc.query_selector(doc.root, "#t").expect("template");
        assert!(doc.find_first("b").is_none(), "template contents stay inert");
        assert_eq!(doc.template_content_html(tpl), Some("<b>x</b>"));
        assert_eq!(doc.inner_html(tpl), "<b>x</b>");
        assert_eq!(
            doc.outer_html(tpl),
            "<template id=\"t\"><b>x</b></template>"
        );
        let host = doc.query_selector(doc.root, "#host").unwrap();
        assert_eq!(doc.inner_html(host), "<template id=\"t\"><b>x</b></template>");
    }

    #[test]
    fn document_metadata_title_base_meta_charset_and_doctype() {
        let doc = Document::parse(
            "<!DOCTYPE html><!-- leading comment --><html><head>\
             <meta charset=\"UTF-8\">\
             <base href=\"/assets/\"><base href=\"/ignored/\">\
             <title>  Hello &amp;  World  </title></head>\
             <body><p>Body</p></body></html>",
        );
        assert_eq!(doc.doctype.as_deref(), Some("html"));
        assert_eq!(doc.document_title().as_deref(), Some("Hello & World"));
        assert_eq!(doc.base_href().as_deref(), Some("/assets/"));
        assert_eq!(doc.meta_charset().as_deref(), Some("utf-8"));

        let doc2 = Document::parse(
            "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1252\"></head><body></body></html>",
        );
        assert_eq!(doc2.meta_charset().as_deref(), Some("windows-1252"));
    }

    #[test]
    fn implicit_html_head_body_duplicate_attrs_and_malformed_markup() {
        let doc = Document::parse(
            "<title>T</title><p id=first id=second>one<p>two</p>\
             <table><tr><td>Cell</table><div><span>unclosed",
        );
        assert!(doc.find_first("html").is_some());
        assert!(doc.find_first("head").is_some());
        let body = doc.find_first("body").expect("implicit body");
        assert!(doc.find_first("title").is_some());
        let p = doc.find_first("p").unwrap();
        assert_eq!(doc.attr(p, "id"), Some("first"));
        // html5ever repairs misnested markup: table cell content is preserved
        // and the unclosed <div>/<span> remain inside the body.
        assert!(doc.text_content(body).contains("Cell"));
        assert!(doc.text_content(body).contains("unclosed"));
        assert_eq!(doc.tag(doc.nodes[p].parent.unwrap()), Some("body"));
    }

    #[test]
    fn script_raw_text_and_outer_html_preserve_javascript_verbatim() {
        let doc = Document::parse(
            "<body><script id=\"s\">if (a < b && c > d) { var x = \"<\\/script>\"; }</script>\
             <p>After</p></body>",
        );
        let s = doc.query_selector(doc.root, "#s").unwrap();
        let raw = doc.text_content(s);
        assert!(raw.contains("a < b && c > d"), "raw={raw}");
        assert!(raw.contains("<\\/script>"), "raw={raw}");
        let outer = doc.outer_html(s);
        assert!(outer.contains("a < b && c > d"), "outer={outer}");
        assert!(outer.contains("&lt;") == false, "script text must not be entity-escaped: {outer}");
        assert_eq!(doc.text_content(doc.find_first("p").unwrap()), "After");
    }

    #[test]
    fn noscript_is_inert_raw_text_when_scripting_enabled() {
        let doc = Document::parse(
            "<html><head><noscript><meta name=\"x\" content=\"y\"></noscript></head>\
             <body><noscript><p id=\"fallback\">Enable JS</p><script>window.bad = 1;</script></noscript>\
             <p id=\"visible\">Visible</p></body></html>",
        );
        assert!(doc.query_selector(doc.root, "#fallback").is_none());
        assert!(doc.query_selector(doc.root, "script").is_none());
        let body_noscript = doc
            .query_selector(doc.root, "body noscript")
            .expect("body noscript");
        assert!(doc.text_content(body_noscript).contains("Enable JS"));
        assert_eq!(
            doc.text_content(doc.query_selector(doc.root, "#visible").unwrap()),
            "Visible"
        );
        assert!(crate::js::inline_scripts(&doc).is_empty());
    }

    #[test]
    fn svg_mathml_casing_namespaces_and_prefixed_attributes() {
        let doc = Document::parse(
            "<body><svg viewBox=\"0 0 10 10\" preserveAspectRatio=\"xMidYMid meet\">\
             <linearGradient id=\"g\" xlink:href=\"#src\" gradientUnits=\"userSpaceOnUse\">\
             <clipPath id=\"c\"><rect width=\"10\" height=\"10\"/></clipPath></linearGradient>\
             <foreignObject id=\"fo\"></foreignObject></svg>\
             <math><mi>x</mi><annotation-xml encoding=\"text/html\"><div id=\"inmath\">m</div></annotation-xml></math></body>",
        );
        let svg = doc.find_first("svg").unwrap();
        assert_eq!(doc.namespace_of(svg), Some(ElementNamespace::Svg));
        assert_eq!(doc.original_tag(svg), Some("svg"));
        assert_eq!(doc.attr(svg, "viewBox"), Some("0 0 10 10"));
        // Layout still sees lower-case tags for its SVG shape matching.
        let grad = doc.find_first("lineargradient").expect("linearGradient");
        assert_eq!(doc.namespace_of(grad), Some(ElementNamespace::Svg));
        assert_eq!(doc.original_tag(grad), Some("linearGradient"));
        assert_eq!(doc.attr(grad, "gradientUnits"), Some("userSpaceOnUse"));
        assert_eq!(doc.attr(grad, "xlink:href"), Some("#src"));
        let clip = doc.find_first("clippath").expect("clipPath");
        assert_eq!(doc.original_tag(clip), Some("clipPath"));
        let fo = doc.query_selector(doc.root, "#fo").unwrap();
        assert_eq!(doc.original_tag(fo), Some("foreignObject"));
        let math = doc.find_first("math").unwrap();
        assert_eq!(doc.namespace_of(math), Some(ElementNamespace::MathMl));
        assert_eq!(doc.original_tag(math), Some("math"));
        // HTML integration point inside annotation-xml is an HTML element.
        let inmath = doc.query_selector(doc.root, "#inmath").unwrap();
        assert_eq!(doc.namespace_of(inmath), Some(ElementNamespace::Html));
    }

    #[test]
    fn inner_html_fragment_preserves_template_contents() {
        let mut doc = Document::parse("<body><div id=\"host\"></div></body>");
        let host = doc.query_selector(doc.root, "#host").unwrap();
        doc.set_inner_html(host, "<template><b>Fragment</b></template><span>Visible</span>");
        let tpl = doc.query_selector(host, "template").expect("template");
        assert_eq!(doc.template_content_html(tpl), Some("<b>Fragment</b>"));
        assert!(doc.query_selector(host, "b").is_none());
        assert!(doc.query_selector(host, "span").is_some());
    }

    #[test]
    fn shadow_root_attachment_helpers_and_composed_children() {
        let mut doc = Document::parse(
            "<body><div id=\"host\"><span>Light</span></div><p id=\"other\">Other</p></body>",
        );
        let host = doc.query_selector(doc.root, "#host").unwrap();
        let root = doc
            .attach_shadow_root(host, ShadowRootMode::Open)
            .expect("attach shadow root");
        assert!(doc.attach_shadow_root(host, ShadowRootMode::Open).is_none());
        // The synthetic shadow-root node cannot host another shadow root.
        assert!(doc.attach_shadow_root(root, ShadowRootMode::Open).is_none());
        assert_eq!(doc.shadow_root_id(host), Some(root));
        assert_eq!(doc.shadow_mode(host), Some(ShadowRootMode::Open));
        assert_eq!(doc.host_of_shadow_root(root), Some(host));
        assert_eq!(doc.containing_shadow_host(root), Some(host));
        assert_eq!(doc.enclosing_shadow_root_id(root), Some(root));
        assert_eq!(doc.enclosing_shadow_root_id(host), None);
        assert!(doc.attach_shadow_root(doc.nodes.len(), ShadowRootMode::Open).is_none());

        let shadow_p = doc.create_element("p", Vec::new());
        assert!(doc.append_child(root, shadow_p));
        let shadow_text = doc.create_text("ShadowText");
        assert!(doc.append_child(shadow_p, shadow_text));
        assert_eq!(doc.rendered_children(host), vec![shadow_p]);
        assert_eq!(doc.containing_shadow_host(shadow_text), Some(host));
        assert_eq!(doc.enclosing_shadow_root_id(shadow_p), Some(root));
        assert!(doc.is_connected(shadow_p));
        assert_eq!(doc.text_content(shadow_p), "ShadowText");
        // Light DOM children remain under the host.
        assert_eq!(doc.rendered_children(root), vec![shadow_p]);
        assert!(doc.query_selector(doc.root, "#host span").is_some());
    }

    #[test]
    fn shadow_slot_assignment_named_default_fallback_and_first_slot() {
        let doc = Document::parse(
            "<body><div id=\"h\">\
             <template shadowrootmode=\"open\">\
             <slot name=\"title\"><b>FallbackTitle</b></slot>\
             <slot></slot>\
             <slot></slot>\
             </template>\
             <span slot=\"title\">NamedNode</span>\
             <p>DefaultNode</p>\
             <em slot=\"unmatched\">UnmatchedNode</em>\
             </div></body>",
        );
        let host = doc.query_selector(doc.root, "#h").unwrap();
        let root = doc.shadow_root_id(host).expect("shadow root");
        let slots = doc.query_selector_all(root, "slot");
        assert_eq!(slots.len(), 3);
        let named = doc.query_selector(host, "span").unwrap();
        let default = doc.query_selector(host, "p").unwrap();
        let unmatched = doc.query_selector(host, "em").unwrap();
        assert_eq!(doc.containing_shadow_host(slots[0]), Some(host));
        assert_eq!(doc.slot_assigned_nodes(slots[0]), vec![named]);
        let default_assigned = doc.slot_assigned_nodes(slots[1]);
        assert!(default_assigned.contains(&default), "assigned={default_assigned:?}");
        assert!(!default_assigned.contains(&named));
        assert!(!default_assigned.contains(&unmatched));
        // Only the first matching slot receives the light DOM nodes.
        assert!(doc.slot_assigned_nodes(slots[2]).is_empty());
        // Fallback content stays as the slot's own children.
        let fallback = doc.query_selector(slots[0], "b").expect("fallback");
        assert_eq!(doc.text_content(fallback), "FallbackTitle");
        // A slot outside any shadow tree distributes nothing.
        let mut light_doc = Document::parse("<body><slot id=\"s\"><i>LightFallback</i></slot></body>");
        let light_slot = light_doc.query_selector(light_doc.root, "#s").unwrap();
        assert!(light_doc.slot_assigned_nodes(light_slot).is_empty());
    }

    #[test]
    fn shadow_slot_reprojection_flattens_nested_slots_and_fallback() {
        let doc = Document::parse(
            "<body><x-outer id=\"outer\">\
             <template shadowrootmode=\"open\">\
               <x-inner id=\"inner\">\
                 <template shadowrootmode=\"open\">\
                   <slot name=\"inner\"><b>InnerFallback</b></slot>\
                 </template>\
                 <slot name=\"outer\" slot=\"inner\"><i>OuterFallback</i></slot>\
               </x-inner>\
             </template>\
             <span slot=\"outer\">Projected</span>\
             </x-outer></body>",
        );
        let outer = doc.query_selector(doc.root, "#outer").unwrap();
        let outer_root = doc.shadow_root_id(outer).unwrap();
        let inner = doc.query_selector(outer_root, "#inner").unwrap();
        let inner_root = doc.shadow_root_id(inner).unwrap();
        let inner_slot = doc.query_selector(inner_root, "slot").unwrap();
        let outer_slot = doc.query_selector(outer_root, "slot").unwrap();
        let projected = doc.query_selector(outer, "span").unwrap();
        assert_eq!(doc.slot_assigned_nodes(outer_slot), vec![projected]);
        assert_eq!(doc.slot_assigned_nodes(inner_slot), vec![outer_slot]);
        assert_eq!(doc.slot_flattened_nodes(inner_slot), vec![projected]);
        assert_eq!(doc.slot_flattened_assigned_nodes(inner_slot), vec![projected]);
        // Removing the light DOM assignment exposes the nested fallbacks.
        let mut empty = Document::parse(
            "<body><x-outer id=\"outer\">\
             <template shadowrootmode=\"open\">\
               <x-inner><template shadowrootmode=\"open\"><slot><b>InnerFb</b></slot></template>\
                 <slot><i>OuterFb</i></slot></x-inner>\
             </template></x-outer></body>",
        );
        let outer = empty.query_selector(empty.root, "#outer").unwrap();
        let outer_root = empty.shadow_root_id(outer).unwrap();
        let inner = empty.query_selector(outer_root, "x-inner").unwrap();
        let inner_root = empty.shadow_root_id(inner).unwrap();
        let inner_slot = empty.query_selector(inner_root, "slot").unwrap();
        let flat = empty.slot_flattened_nodes(inner_slot);
        let flat_tags: Vec<&str> = flat
            .iter()
            .filter_map(|&id| empty.tag(id))
            .collect();
        assert_eq!(flat_tags, vec!["i"]);
        assert!(empty.slot_flattened_assigned_nodes(inner_slot).is_empty());
    }

    #[test]
    fn shadow_slot_names_are_case_sensitive() {
        let doc = Document::parse(
            "<body><div id=\"host\">\
             <template shadowrootmode=\"open\">\
               <slot name=\"Title\"></slot><slot></slot>\
             </template>\
             <span slot=\"Title\">Exact</span>\
             <em slot=\"title\">WrongCase</em>\
             <b slot=\"Title \">TrailingSpace</b>\
             <i>Default</i>\
             </div></body>",
        );
        let host = doc.query_selector(doc.root, "#host").unwrap();
        let root = doc.shadow_root_id(host).unwrap();
        let slots = doc.query_selector_all(root, "slot");
        let exact = doc.query_selector(host, "span").unwrap();
        let wrong = doc.query_selector(host, "em").unwrap();
        let trailing = doc.query_selector(host, "b").unwrap();
        let default = doc.query_selector(host, "i").unwrap();
        assert_eq!(doc.slot_assigned_nodes(slots[0]), vec![exact]);
        let default_assigned = doc.slot_assigned_nodes(slots[1]);
        // Unmatched named slottables are not assigned to the default slot.
        assert!(!default_assigned.contains(&wrong));
        assert!(!default_assigned.contains(&trailing));
        assert!(default_assigned.contains(&default));
        assert!(!default_assigned.contains(&exact));
    }

    #[test]
    fn nested_shadow_roots_and_append_cycle_guard() {
        let doc = Document::parse(
            "<body><x-outer id=\"outer\">\
             <template shadowrootmode=\"open\"><x-inner id=\"inner\">\
               <template shadowrootmode=\"open\"><span>Nested</span><slot name=\"x\"></slot></template>\
               <b slot=\"x\">InnerLight</b></x-inner>\
             <slot></slot></template><i>OuterLight</i></x-outer></body>",
        );
        let outer = doc.query_selector(doc.root, "#outer").unwrap();
        let outer_root = doc.shadow_root_id(outer).expect("outer root");
        let inner = doc.query_selector(outer_root, "#inner").expect("inner host");
        let inner_root = doc.shadow_root_id(inner).expect("inner root");
        assert_ne!(outer_root, inner_root);
        let nested = doc.query_selector(inner_root, "span").expect("nested span");
        assert_eq!(doc.containing_shadow_host(nested), Some(inner));
        assert_eq!(doc.enclosing_shadow_root_id(nested), Some(inner_root));
        assert!(doc.is_connected(nested));
        let inner_slot = doc.query_selector(inner_root, "slot").expect("inner slot");
        let inner_light = doc.query_selector(inner, "b").unwrap();
        assert_eq!(doc.slot_assigned_nodes(inner_slot), vec![inner_light]);

        let mut doc2 = Document::parse(
            "<body><div id=\"a\"><span id=\"b\"></span></div><div id=\"c\"></div></body>",
        );
        let a = doc2.query_selector(doc2.root, "#a").unwrap();
        let b = doc2.query_selector(doc2.root, "#b").unwrap();
        let c = doc2.query_selector(doc2.root, "#c").unwrap();
        assert!(!doc2.append_child(a, a));
        assert!(!doc2.append_child(b, a), "ancestor into descendant must be rejected");
        assert_eq!(doc2.parent_of(a), doc2.find_first("body"));
        assert!(doc2.append_child(c, b), "valid move should still work");
        assert_eq!(doc2.parent_of(b), Some(c));

        let mut doc3 = Document::parse("<body><div id=\"h\"></div></body>");
        let h = doc3.query_selector(doc3.root, "#h").unwrap();
        let sr = doc3.attach_shadow_root(h, ShadowRootMode::Open).unwrap();
        assert!(
            !doc3.append_child(sr, h),
            "host must not be appended into its own shadow root"
        );
        assert_eq!(doc3.parent_of(h), doc3.find_first("body"));
        assert!(doc3.is_host_including_inclusive_ancestor(h, sr));
    }

    #[test]
    fn document_revision_dirty_node_tracking_and_fingerprint() {
        let mut doc = Document::parse(
            "<body><div id=\"a\"><p id=\"p\">One</p></div><div id=\"host\"></div></body>",
        );
        assert_eq!(doc.revision(), 0);
        assert_eq!(doc.dirty_count(), 0);
        let a = doc.query_selector(doc.root, "#a").unwrap();
        let p = doc.query_selector(doc.root, "#p").unwrap();
        let host = doc.query_selector(doc.root, "#host").unwrap();
        let before_fp = doc.fingerprint();

        // No-op attribute update leaves revision/dirty set unchanged.
        doc.set_attr(p, "class", "x");
        let rev = doc.revision();
        let body = doc.find_first("body").unwrap();
        assert!(doc.is_dirty(p) && doc.is_dirty(a) && doc.is_dirty(body) && doc.is_dirty(doc.root));
        assert!(doc.dirty_count() >= 4, "ancestors marked: {:?}", doc.dirty_nodes());
        doc.set_attr(p, "class", "x");
        assert_eq!(doc.revision(), rev, "same-value set_attr must not bump");
        doc.take_dirty_nodes();
        assert_eq!(doc.dirty_count(), 0);
        assert!(doc.fingerprint() != before_fp);

        // Detached node creation does not invalidate layout by itself.
        let detached = doc.create_element("span", Vec::new());
        assert_eq!(doc.revision(), rev);
        // Attaching marks the new parent and ancestors and bumps revision.
        doc.append_child(a, detached);
        assert_eq!(doc.revision(), rev + 1);
        assert!(doc.is_dirty(detached) && doc.is_dirty(a));
        doc.clear_dirty();

        // Text mutation marks node + ancestors.
        let text = doc.nodes[p].children[0];
        doc.set_text(text, "Two");
        assert_eq!(doc.text_content(p), "Two");
        assert!(doc.is_dirty(text) && doc.is_dirty(p) && doc.is_dirty(a));
        doc.clear_dirty();
        // Same text is a no-op for revision.
        let rev2 = doc.revision();
        doc.set_text(text, "Two");
        assert_eq!(doc.revision(), rev2);

        // Shadow DOM subtree mutation marks shadow root and crosses to host.
        let sr = doc.attach_shadow_root(host, ShadowRootMode::Open).unwrap();
        assert!(doc.is_dirty(host) && doc.is_dirty(sr));
        doc.clear_dirty();
        let sp = doc.create_element("p", Vec::new());
        assert!(doc.append_child(sr, sp));
        assert!(doc.is_dirty(sp) && doc.is_dirty(sr) && doc.is_dirty(host));
        doc.mark_dirty_subtree(host);
        assert!(doc.is_dirty(sp));

        // Direct arena edits bypass helpers but change the fingerprint.
        let fp = doc.fingerprint();
        doc.nodes[a].children.clear();
        assert_ne!(doc.fingerprint(), fp);
    }
}


fn convert_html5ever_node(handle: &Handle, doc: &mut Document, parent: usize) {
    enum Kind {
        Element {
            tag: String,
            original_tag: String,
            namespace: ElementNamespace,
            attrs: Vec<(String, String)>,
            template_children: Vec<Handle>,
        },
        Text(String),
        Document,
        Doctype(String),
        Ignore,
    }
    let (kind, children): (Kind, Vec<Handle>) = {
        let data = &handle.data;
        let kind = match data {
            NodeData::Element { name, attrs, template_contents, .. } => {
                let original_tag = name.local.to_string();
                let ns = name.ns.to_string();
                let namespace = match ns.as_str() {
                    "http://www.w3.org/1999/xhtml" => ElementNamespace::Html,
                    "http://www.w3.org/2000/svg" => ElementNamespace::Svg,
                    "http://www.w3.org/1998/Math/MathML" => ElementNamespace::MathMl,
                    _ => ElementNamespace::Other,
                };
                // Keep HTML tag names lower-case for layout/selector
                // compatibility; preserve SVG/MathML source casing in the
                // Document foreign_tags map.
                let tag = original_tag.to_ascii_lowercase();
                let mut out_attrs: Vec<(String, String)> = Vec::new();
                for a in attrs.borrow().iter() {
                    let local = a.name.local.to_string();
                    let attr_name = match a.name.prefix.as_ref() {
                        Some(prefix) => {
                            let p = prefix.to_string();
                            if p.is_empty() {
                                local
                            } else {
                                format!("{p}:{local}")
                            }
                        }
                        None => local,
                    };
                    // html5ever already drops duplicate attributes (first
                    // wins) and adjusts SVG attribute casing (viewBox, etc.).
                    out_attrs.push((attr_name, a.value.to_string()));
                }
                let template_children: Vec<Handle> = template_contents
                    .borrow()
                    .as_ref()
                    .map(|frag| frag.children.borrow().iter().cloned().collect())
                    .unwrap_or_default();
                Kind::Element { tag, original_tag, namespace, attrs: out_attrs, template_children }
            }
            NodeData::Text { contents } => Kind::Text(contents.borrow().to_string()),
            NodeData::Document => Kind::Document,
            NodeData::Doctype { name, .. } => Kind::Doctype(name.to_string()),
            NodeData::Comment { .. } | NodeData::ProcessingInstruction { .. } => Kind::Ignore,
        };
        let children: Vec<Handle> = handle.children.borrow().iter().cloned().collect();
        (kind, children)
    };
    match kind {
        Kind::Ignore => {}
        Kind::Document => {
            for c in children {
                convert_html5ever_node(&c, doc, parent);
            }
        }
        Kind::Doctype(name) => {
            if doc.doctype.is_none() {
                doc.doctype = Some(name.trim().to_ascii_lowercase());
            }
        }
        Kind::Text(text) => {
            if !text.is_empty() {
                let id = doc.nodes.len();
                doc.nodes.push(Node {
                    id,
                    parent: Some(parent),
                    children: Vec::new(),
                    kind: NodeKind::Text(text),
                });
                doc.nodes[parent].children.push(id);
            }
        }
        Kind::Element { tag, original_tag, namespace, attrs, template_children } => {
            if tag == "template" {
                let shadow_mode = attrs
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case("shadowrootmode"))
                    .map(|(_, v)| v.clone())
                    .or_else(|| {
                        attrs
                            .iter()
                            .find(|(k, _)| k.eq_ignore_ascii_case("shadowroot"))
                            .map(|(_, v)| v.clone())
                    });
                if let Some(raw_mode) = shadow_mode {
                    let parent_is_host = matches!(doc.tag(parent), Some(t) if !t.starts_with('#'));
                    if parent_is_host {
                        let mode = ShadowRootMode::from_str(&raw_mode);
                        if let Some(root_id) = doc.attach_shadow_root(parent, mode) {
                            for c in template_children {
                                convert_html5ever_node(&c, doc, root_id);
                            }
                            // Declarative shadow DOM consumes the template
                            // element; the host keeps its light DOM children.
                            return;
                        }
                    }
                }
            }
            let id = doc.nodes.len();
            doc.nodes.push(Node {
                id,
                parent: Some(parent),
                children: Vec::new(),
                kind: NodeKind::Element { tag, attrs },
            });
            doc.nodes[parent].children.push(id);
            if namespace != ElementNamespace::Html {
                doc.namespaces.insert(id, namespace);
                if original_tag != doc.tag(id).unwrap_or("") {
                    doc.foreign_tags.insert(id, original_tag);
                }
            }
            if doc.tag(id) == Some("template") {
                // Regular `<template>` contents live in `template_contents`;
                // preserve them as serialized HTML without inserting them into
                // the renderable light DOM (or page script execution).
                let mut content_html = String::new();
                for c in &template_children {
                    serialize_rcdom_node(c, false, &mut content_html);
                }
                doc.template_contents.insert(id, content_html);
                return;
            }
            for c in children {
                convert_html5ever_node(&c, doc, id);
            }
        }
    }
}

fn serialize_rcdom_children(handle: &Handle, raw_text: bool, out: &mut String) {
    if let NodeData::Element { template_contents, .. } = &handle.data {
        if let Some(frag) = template_contents.borrow().as_ref() {
            let raw = matches!(
                &handle.data,
                NodeData::Element { name, .. }
                    if is_rcdom_raw_text_local(&name.local.to_string())
            );
            for c in frag.children.borrow().iter() {
                serialize_rcdom_node(c, raw, out);
            }
            return;
        }
    }
    for c in handle.children.borrow().iter() {
        serialize_rcdom_node(c, raw_text, out);
    }
}

fn is_rcdom_raw_text_local(local: &str) -> bool {
    matches!(
        local,
        "script"
            | "style"
            | "xmp"
            | "iframe"
            | "noembed"
            | "noframes"
            | "plaintext"
            | "noscript"
    )
}

fn escape_html_text(text: &str, out: &mut String) {
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(ch),
        }
    }
}

fn escape_html_attr(text: &str, out: &mut String) {
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            '<' => out.push_str("&lt;"),
            _ => out.push(ch),
        }
    }
}

fn serialize_rcdom_node(handle: &Handle, raw_text: bool, out: &mut String) {
    match &handle.data {
        NodeData::Document => {
            for c in handle.children.borrow().iter() {
                serialize_rcdom_node(c, false, out);
            }
        }
        NodeData::Doctype { name, .. } => {
            out.push_str("<!DOCTYPE ");
            out.push_str(&name.to_string());
            out.push('>');
        }
        NodeData::Comment { contents } => {
            out.push_str("<!--");
            out.push_str(contents);
            out.push_str("-->");
        }
        NodeData::Text { contents } => {
            let text = contents.borrow().to_string();
            if raw_text {
                out.push_str(&text);
            } else {
                escape_html_text(&text, out);
            }
        }
        NodeData::Element { name, attrs, .. } => {
            let local = name.local.to_string();
            out.push('<');
            out.push_str(&local);
            for a in attrs.borrow().iter() {
                let attr_local = a.name.local.to_string();
                let attr_name = match a.name.prefix.as_ref() {
                    Some(prefix) => {
                        let p = prefix.to_string();
                        if p.is_empty() {
                            attr_local
                        } else {
                            format!("{p}:{attr_local}")
                        }
                    }
                    None => attr_local,
                };
                out.push(' ');
                out.push_str(&attr_name);
                out.push_str("=\"");
                escape_html_attr(&a.value.to_string(), out);
                out.push('"');
            }
            out.push('>');
            let is_html = name.ns.to_string() == "http://www.w3.org/1999/xhtml";
            if is_html && VOID_TAGS.contains(&local.as_str()) {
                return;
            }
            let raw_children = is_html && is_rcdom_raw_text_local(&local);
            serialize_rcdom_children(handle, raw_children, out);
            out.push_str("</");
            out.push_str(&local);
            out.push('>');
        }
        _ => {}
    }
}

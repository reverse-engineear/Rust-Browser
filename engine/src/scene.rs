//! Scene / display-list data model emitted by the engine to the embedder (Flutter).

use std::collections::HashMap;

use crate::json::escape;

/// Magic bytes at the start of the binary scene payload (`RBSB`).
pub const BINARY_MAGIC: [u8; 4] = *b"RBSB";
/// Current binary scene format version.
pub const BINARY_VERSION: u16 = 1;
/// Number of bytes in the fixed binary header.
pub const BINARY_HEADER_LEN: usize = 40;
/// Sentinel string-table reference meaning "absent" for optional strings.
const NONE_REF: u32 = u32::MAX;

const BOX_FLAGS_MASK: u32 = 0x0007_FFFF;
const META_FLAGS_MASK: u32 = 0x1FFF_FFFF;
const TEXT_FLAGS_MASK: u32 = 0x0000_3FFF;
const BLOCK_FLAGS_MASK: u32 = 0x0000_000F;
const FRAME_FLAGS_MASK: u32 = 0x0000_0003;
const INPUT_FLAGS_MASK: u32 = 0x0000_003F;
const BUTTON_FLAGS_MASK: u32 = 0x0000_001F;
const SELECT_FLAGS_MASK: u32 = 0x0000_0001;
const SHAPE_FLAGS_MASK: u32 = 0x0000_0007;

const KIND_TEXT: u8 = 0;
const KIND_BLOCK: u8 = 1;
const KIND_VIDEO: u8 = 2;
const KIND_FRAME: u8 = 3;
const KIND_CANVAS: u8 = 4;
const KIND_IMAGE: u8 = 5;
const KIND_INPUT: u8 = 6;
const KIND_BUTTON: u8 = 7;
const KIND_SELECT: u8 = 8;
const KIND_SVG: u8 = 9;

const SHAPE_PATH: u8 = 0;
const SHAPE_RECT: u8 = 1;
const SHAPE_CIRCLE: u8 = 2;
const SHAPE_LINE: u8 = 3;

#[derive(Debug, Clone, PartialEq)]
pub enum SvgShape {
    Path { d: String, fill: Option<String>, stroke: Option<String>, stroke_width: f32, tf: [f32; 6] },
    Rect { x: f32, y: f32, w: f32, h: f32, rx: f32, fill: Option<String>, stroke: Option<String>, stroke_width: f32, tf: [f32; 6] },
    Circle { cx: f32, cy: f32, r: f32, fill: Option<String>, stroke: Option<String>, stroke_width: f32, tf: [f32; 6] },
    Line { x1: f32, y1: f32, x2: f32, y2: f32, stroke: Option<String>, stroke_width: f32, tf: [f32; 6] },
}

#[derive(Debug, Clone, PartialEq)]
pub enum BoxKind {
    Text {
        text: String,
        font_size: f32,
        bold: bool,
        color: String,
        bg: Option<String>,
        align: String,
        href: Option<String>,
        nowrap: bool,
        italic: bool,
        underline: bool,
        strike: bool,
        white_space: String,
        line_clamp: Option<usize>,
        ellipsis: bool,
        letter_spacing: f32,
        word_spacing: f32,
        font_family: String,
        radius: f32,
    },
    Block {
        bg: Option<String>,
        gradient: Option<(String, String)>,
        radius: f32,
        border: Option<(String, f32)>,
        shadow: bool,
    },
    Video {
        src: String,
    },
    Frame {
        src: String,
        srcdoc: Option<String>,
        sandbox: Option<String>,
    },
    Canvas {
        commands: String,
    },
    Image {
        src: String,
        alt: String,
    },
    Input {
        input_type: String,
        value: String,
        placeholder: String,
        checked: bool,
        disabled: bool,
        bg: Option<String>,
        color: Option<String>,
        border: Option<String>,
        radius: f32,
    },
    Button {
        label: String,
        disabled: bool,
        button_type: String,
        bg: Option<String>,
        color: Option<String>,
        border: Option<String>,
        radius: f32,
    },
    Select {
        value: String,
        options: Vec<(String, String)>,
        disabled: bool,
    },
    Svg {
        view_box: (f32, f32, f32, f32),
        shapes: Vec<SvgShape>,
    },
}

/// Optional layout/paint metadata introduced for complete containing blocks,
/// stacking contexts, sticky bounds and overflow clipping. Every field has a
/// backward-compatible default and is serialized only when non-default, so
/// older shell builds ignore it safely.
#[derive(Debug, Clone, PartialEq)]
pub struct BoxMeta {
    /// True when this box's owning element establishes a CSS stacking context.
    pub stacking_context: bool,
    /// Effective ancestor overflow/contain clip rectangle `[x, y, w, h]`.
    pub clip: Option<[f32; 4]>,
    /// Border-radius corners `[tl, tr, br, bl]` of the nearest clipping
    /// ancestor, used by the shell to approximate rounded clipping.
    pub clip_corners: Option<[f32; 4]>,
    /// Computed CSS overflow keyword per axis (`visible`/`hidden`/`clip`/
    /// `scroll`/`auto`).
    pub overflow_x: String,
    pub overflow_y: String,
    /// True when this box is a scrollable (`scroll`/`auto`) container.
    pub scroll_container: bool,
    /// Scroll offsets reserved for shell/runtime scroll integration.
    pub scroll_x: f32,
    pub scroll_y: f32,
    /// Inline-axis sticky insets (`left`/`right`).
    pub sticky_left: f32,
    pub sticky_right: f32,
    /// Whether explicit `top`/`bottom` sticky insets were declared.
    pub sticky_top_set: bool,
    pub sticky_bottom_set: bool,
    /// Containing-block content rectangle `[x, y, w, h]` bounding a sticky
    /// box's travel.
    pub sticky_cb: Option<[f32; 4]>,
    /// Nearest scrollport ancestor DOM id (`0` = root viewport).
    pub sticky_scroll_dom_id: u32,
    /// DOM id of the sticky element shared by all boxes in its subtree.
    pub sticky_owner_dom_id: u32,
    /// CSS `object-fit` for replaced elements (`contain`, `cover`, ...);
    /// omitted when the initial `fill` applies.
    pub object_fit: Option<String>,
    /// CSS `object-position` value when it differs from the initial `50% 50%`.
    pub object_position: Option<String>,
    /// CSS `backdrop-filter` filter list declaration.
    pub backdrop_filter: Option<String>,
    /// CSS `scroll-snap-type` declaration (for example `x mandatory`).
    pub scroll_snap_type: Option<String>,
    /// CSS `scroll-snap-align` declaration (for example `start center`).
    pub scroll_snap_align: Option<String>,
    /// CSS `scroll-snap-stop: always`.
    pub scroll_snap_stop: bool,
    /// Internal marker: DOM id of the host element for a generated
    /// `::before`/`::after` box (`0` for real element boxes).
    pub pseudo_host: u32,
    /// Internal marker: `0` = real box, `1` = `::before`, `2` = `::after`.
    pub pseudo_slot: u8,
    /// Effective accessibility role: explicit `role` attribute when present,
    /// otherwise a role inferred from the element's HTML tag/type.
    pub aria_role: Option<String>,
    /// Accessible name from `aria-label` or resolved `aria-labelledby`.
    pub aria_label: Option<String>,
    /// Effective `aria-hidden` state (including inherited ancestor state).
    pub aria_hidden: bool,
    /// Explicit HTML `role` attribute (first token, lower-cased).
    pub role: Option<String>,
    /// `aria-live` politeness value (`polite`/`assertive`) when declared.
    pub aria_live: Option<String>,
    /// Heading level from `aria-level` or `h1`-`h6` semantics.
    pub aria_level: Option<i32>,
}

impl Default for BoxMeta {
    fn default() -> Self {
        BoxMeta {
            stacking_context: false,
            clip: None,
            clip_corners: None,
            overflow_x: "visible".into(),
            overflow_y: "visible".into(),
            scroll_container: false,
            scroll_x: 0.0,
            scroll_y: 0.0,
            sticky_left: 0.0,
            sticky_right: 0.0,
            sticky_top_set: false,
            sticky_bottom_set: false,
            sticky_cb: None,
            sticky_scroll_dom_id: 0,
            sticky_owner_dom_id: 0,
            object_fit: None,
            object_position: None,
            backdrop_filter: None,
            scroll_snap_type: None,
            scroll_snap_align: None,
            scroll_snap_stop: false,
            pseudo_host: 0,
            pseudo_slot: 0,
            aria_role: None,
            aria_label: None,
            aria_hidden: false,
            role: None,
            aria_live: None,
            aria_level: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct SceneBox {
    pub id: u32,
    /// DOM node id, used by the embedder to send input/click events back to JS.
    pub dom_id: u32,
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    /// Effective CSS opacity (1.0 = fully opaque).
    pub opacity: f32,
    /// Optional 2D linear CSS transform matrix [a,b,c,d,0,0] around box center.
    pub tf: [f32; 6],
    /// `position: sticky` box: pinned to viewport while scrolling.
    pub sticky: bool,
    pub sticky_top: f32,
    pub sticky_bottom: f32,
    /// Serialized CSS @keyframes animation descriptor for this box.
    pub animation: Option<String>,
    /// CSS filter declaration (e.g. grayscale(50%) blur(2px)).
    pub filter: Option<String>,
    /// CSS clip-path declaration (inset/circle/polygon).
    pub clip_path: Option<String>,
    /// CSS mask-image gradient declaration (e.g. linear-gradient(...)).
    pub mask_image: Option<String>,
    /// Serialized CSS transition descriptor for this box.
    pub transition: Option<String>,
    /// `position: fixed` boxes are painted relative to the viewport (not the
    /// scrolling page) by the embedder.
    pub fixed: bool,
    pub z_index: i32,
    /// Explicit CSS `direction` (`ltr`/`rtl`) or `auto`/empty when unset.
    pub direction: String,
    /// CSS `unicode-bidi` keyword (`normal`, `embed`, `isolate`, ...).
    pub unicode_bidi: String,
    /// Resolved `background-image: url(...)`.
    pub bg_image: Option<String>,
    /// CSS `background-size` keyword/length list.
    pub bg_size: String,
    /// CSS `background-position` value list.
    pub bg_position: String,
    /// CSS `background-repeat` keyword.
    pub bg_repeat: String,
    /// CSS `mix-blend-mode`.
    pub blend_mode: String,
    /// CSS `background-blend-mode`.
    pub bg_blend_mode: String,
    /// Per-corner border radii `[top-left, top-right, bottom-right, bottom-left]`.
    pub radius_corners: Option<[f32; 4]>,
    /// Optional clipping/stacking/sticky metadata.
    pub meta: BoxMeta,
    pub kind: BoxKind,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Scene {
    pub width: f32,
    pub height: f32,
    pub background: String,
    pub boxes: Vec<SceneBox>,
}

fn push_tf(s: &mut String, tf: &[f32; 6]) {
    let ident = (tf[0] - 1.0).abs() < 1e-4 && tf[1].abs() < 1e-4 && tf[2].abs() < 1e-4 && (tf[3] - 1.0).abs() < 1e-4 && tf[4].abs() < 1e-4 && tf[5].abs() < 1e-4;
    if !ident {
        s.push_str(&format!(",\"tf\":[{:.4},{:.4},{:.4},{:.4},{:.4},{:.4}]", tf[0], tf[1], tf[2], tf[3], tf[4], tf[5]));
    }
}

fn push_paint(s: &mut String, fill: &Option<String>, stroke: &Option<String>, sw: f32) {
    if let Some(c) = fill { s.push_str(&format!(",\"fill\":\"{}\"", escape(c))); }
    if let Some(c) = stroke { s.push_str(&format!(",\"stroke\":\"{}\"", escape(c))); }
    if stroke.is_some() || sw > 0.0 { s.push_str(&format!(",\"sw\":{:.2}", sw)); }
}

// ---------------------------------------------------------------------------
// Compact binary scene format (version 1)
// ---------------------------------------------------------------------------

struct StringTable<'a> {
    strings: Vec<&'a str>,
    index: HashMap<&'a str, u32>,
}

impl<'a> StringTable<'a> {
    fn new() -> Self {
        StringTable {
            strings: Vec::new(),
            index: HashMap::new(),
        }
    }

    fn intern(&mut self, s: &'a str) -> u32 {
        if let Some(&i) = self.index.get(s) {
            return i;
        }
        let i = self.strings.len() as u32;
        self.strings.push(s);
        self.index.insert(s, i);
        i
    }
}

struct BinWriter {
    buf: Vec<u8>,
}

impl BinWriter {
    fn new() -> Self {
        BinWriter { buf: Vec::new() }
    }

    fn u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    fn u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    fn i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    fn f32(&mut self, v: f32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    fn ref_str<'a>(&mut self, strings: &mut StringTable<'a>, s: &'a str) {
        let idx = strings.intern(s);
        self.u32(idx);
    }

    fn rect4(&mut self, r: &[f32; 4]) {
        for v in r {
            self.f32(*v);
        }
    }
}

fn opt_nonempty<'a>(s: &'a Option<String>) -> Option<&'a str> {
    s.as_deref().filter(|v| !v.is_empty())
}

fn opt_filter<'a>(s: &'a Option<String>) -> Option<&'a str> {
    s.as_deref()
        .filter(|v| !v.trim().is_empty() && !v.eq_ignore_ascii_case("none"))
}

fn box_tf_non_identity(tf: &[f32; 6]) -> bool {
    !((tf[0] - 1.0).abs() < 1e-4
        && tf[1].abs() < 1e-4
        && tf[2].abs() < 1e-4
        && (tf[3] - 1.0).abs() < 1e-4)
}

fn shape_tf_non_identity(tf: &[f32; 6]) -> bool {
    !((tf[0] - 1.0).abs() < 1e-4
        && tf[1].abs() < 1e-4
        && tf[2].abs() < 1e-4
        && (tf[3] - 1.0).abs() < 1e-4
        && tf[4].abs() < 1e-4
        && tf[5].abs() < 1e-4)
}

fn encode_shape<'a>(strings: &mut StringTable<'a>, out: &mut BinWriter, shape: &'a SvgShape) {
    let mut flags = 0u32;
    let (tag, fill, stroke, sw, tf): (u8, Option<&String>, Option<&String>, f32, &[f32; 6]) =
        match shape {
            SvgShape::Path { fill, stroke, stroke_width, tf, .. } => {
                (SHAPE_PATH, fill.as_ref(), stroke.as_ref(), *stroke_width, tf)
            }
            SvgShape::Rect { fill, stroke, stroke_width, tf, .. } => {
                (SHAPE_RECT, fill.as_ref(), stroke.as_ref(), *stroke_width, tf)
            }
            SvgShape::Circle { fill, stroke, stroke_width, tf, .. } => {
                (SHAPE_CIRCLE, fill.as_ref(), stroke.as_ref(), *stroke_width, tf)
            }
            SvgShape::Line { stroke, stroke_width, tf, .. } => {
                (SHAPE_LINE, None, stroke.as_ref(), *stroke_width, tf)
            }
        };
    if fill.is_some() {
        flags |= 0x1;
    }
    if stroke.is_some() {
        flags |= 0x2;
    }
    let has_tf = shape_tf_non_identity(tf);
    if has_tf {
        flags |= 0x4;
    }
    out.u8(tag);
    out.u32(flags);
    match shape {
        SvgShape::Path { d, .. } => out.ref_str(strings, d),
        SvgShape::Rect { x, y, w, h, rx, .. } => {
            out.f32(*x);
            out.f32(*y);
            out.f32(*w);
            out.f32(*h);
            out.f32(*rx);
        }
        SvgShape::Circle { cx, cy, r, .. } => {
            out.f32(*cx);
            out.f32(*cy);
            out.f32(*r);
        }
        SvgShape::Line { x1, y1, x2, y2, .. } => {
            out.f32(*x1);
            out.f32(*y1);
            out.f32(*x2);
            out.f32(*y2);
        }
    }
    if let Some(c) = fill {
        out.ref_str(strings, c.as_str());
    }
    if let Some(c) = stroke {
        out.ref_str(strings, c.as_str());
    }
    if has_tf {
        for v in tf {
            out.f32(*v);
        }
    }
    out.f32(sw);
}

fn encode_box<'a>(strings: &mut StringTable<'a>, out: &mut BinWriter, b: &'a SceneBox) {
    let mut flags = 0u32;
    if b.opacity < 0.999 {
        flags |= 0x1;
    }
    if b.fixed {
        flags |= 0x2;
    }
    if b.sticky {
        flags |= 0x4;
    }
    let box_tf = box_tf_non_identity(&b.tf);
    if box_tf {
        flags |= 0x8;
    }
    if b.z_index != 0 {
        flags |= 0x10;
    }
    if !b.direction.is_empty() && b.direction != "auto" {
        flags |= 0x20;
    }
    if !b.unicode_bidi.is_empty() && b.unicode_bidi != "normal" {
        flags |= 0x40;
    }
    if opt_nonempty(&b.bg_image).is_some() {
        flags |= 0x80;
    }
    if !b.bg_size.is_empty() && b.bg_size != "auto" {
        flags |= 0x100;
    }
    if !b.bg_position.is_empty() && b.bg_position != "0% 0%" && b.bg_position != "0 0" {
        flags |= 0x200;
    }
    if !b.bg_repeat.is_empty() && b.bg_repeat != "repeat" {
        flags |= 0x400;
    }
    if !b.blend_mode.is_empty() && b.blend_mode != "normal" {
        flags |= 0x800;
    }
    if !b.bg_blend_mode.is_empty() && b.bg_blend_mode != "normal" {
        flags |= 0x1000;
    }
    let radius_corners = b.radius_corners.filter(|rc| {
        rc.iter().any(|v| (v - rc[0]).abs() > 0.01)
    });
    if radius_corners.is_some() {
        flags |= 0x2000;
    }
    if b.animation.is_some() {
        flags |= 0x4000;
    }
    if opt_filter(&b.filter).is_some() {
        flags |= 0x8000;
    }
    if opt_filter(&b.clip_path).is_some() {
        flags |= 0x10000;
    }
    if opt_filter(&b.mask_image).is_some() {
        flags |= 0x20000;
    }
    if b.transition.as_deref().map_or(false, |t| !t.trim().is_empty()) {
        flags |= 0x40000;
    }

    let m = &b.meta;
    let mut meta_flags = 0u32;
    if m.stacking_context {
        meta_flags |= 0x1;
    }
    if m.clip.is_some() {
        meta_flags |= 0x2;
    }
    if m.clip_corners.is_some() {
        meta_flags |= 0x4;
    }
    if !m.overflow_x.is_empty() && m.overflow_x != "visible" {
        meta_flags |= 0x8;
    }
    if !m.overflow_y.is_empty() && m.overflow_y != "visible" {
        meta_flags |= 0x10;
    }
    if m.scroll_container {
        meta_flags |= 0x20;
    }
    if m.scroll_x.abs() > 1e-4 {
        meta_flags |= 0x40;
    }
    if m.scroll_y.abs() > 1e-4 {
        meta_flags |= 0x80;
    }
    if m.sticky_left.abs() > 1e-4 {
        meta_flags |= 0x100;
    }
    if m.sticky_right.abs() > 1e-4 {
        meta_flags |= 0x200;
    }
    if b.sticky && m.sticky_top_set {
        meta_flags |= 0x400;
    }
    if b.sticky && m.sticky_bottom_set {
        meta_flags |= 0x800;
    }
    if b.sticky && m.sticky_cb.is_some() {
        meta_flags |= 0x1000;
    }
    if b.sticky && m.sticky_scroll_dom_id != 0 {
        meta_flags |= 0x2000;
    }
    if b.sticky && m.sticky_owner_dom_id != 0 {
        meta_flags |= 0x4000;
    }
    if opt_nonempty(&m.object_fit).map_or(false, |v| v != "fill") {
        meta_flags |= 0x8000;
    }
    if let Some(v) = m.object_position.as_deref() {
        if !v.is_empty() && v != "50% 50%" && v != "50%50%" {
            meta_flags |= 0x10000;
        }
    }
    if opt_filter(&m.backdrop_filter).is_some() {
        meta_flags |= 0x20000;
    }
    if m.scroll_snap_type
        .as_deref()
        .map_or(false, |v| !v.is_empty() && !v.eq_ignore_ascii_case("none"))
    {
        meta_flags |= 0x40000;
    }
    if m.scroll_snap_align
        .as_deref()
        .map_or(false, |v| !v.is_empty() && !v.eq_ignore_ascii_case("none"))
    {
        meta_flags |= 0x80000;
    }
    if m.scroll_snap_stop {
        meta_flags |= 0x100000;
    }
    if m.pseudo_host != 0 {
        meta_flags |= 0x200000;
    }
    if m.pseudo_slot != 0 {
        meta_flags |= 0x400000;
    }
    if m.aria_hidden {
        meta_flags |= 0x800000;
    }
    if m.aria_role.as_deref().map_or(false, |v| !v.is_empty()) {
        meta_flags |= 0x1000000;
    }
    if m.aria_label.as_deref().map_or(false, |v| !v.is_empty()) {
        meta_flags |= 0x2000000;
    }
    if m.role.as_deref().map_or(false, |v| !v.is_empty()) {
        meta_flags |= 0x4000000;
    }
    if m.aria_live
        .as_deref()
        .map_or(false, |v| !v.is_empty() && v != "off")
    {
        meta_flags |= 0x8000000;
    }
    if m.aria_level.is_some() {
        meta_flags |= 0x10000000;
    }

    out.u32(flags);
    out.u32(b.id);
    out.u32(b.dom_id);
    out.f32(b.x);
    out.f32(b.y);
    out.f32(b.w);
    out.f32(b.h);
    if flags & 0x1 != 0 {
        out.f32(b.opacity.clamp(0.0, 1.0));
    }
    if flags & 0x4 != 0 {
        out.f32(b.sticky_top);
        out.f32(b.sticky_bottom);
    }
    if flags & 0x8 != 0 {
        for v in &b.tf[..4] {
            out.f32(*v);
        }
    }
    if flags & 0x10 != 0 {
        out.i32(b.z_index);
    }
    if flags & 0x20 != 0 {
        out.ref_str(strings, &b.direction);
    }
    if flags & 0x40 != 0 {
        out.ref_str(strings, &b.unicode_bidi);
    }
    if flags & 0x80 != 0 {
        out.ref_str(strings, b.bg_image.as_deref().unwrap_or(""));
    }
    if flags & 0x100 != 0 {
        out.ref_str(strings, &b.bg_size);
    }
    if flags & 0x200 != 0 {
        out.ref_str(strings, &b.bg_position);
    }
    if flags & 0x400 != 0 {
        out.ref_str(strings, &b.bg_repeat);
    }
    if flags & 0x800 != 0 {
        out.ref_str(strings, &b.blend_mode);
    }
    if flags & 0x1000 != 0 {
        out.ref_str(strings, &b.bg_blend_mode);
    }
    if let Some(rc) = radius_corners {
        out.rect4(&rc);
    }
    if flags & 0x4000 != 0 {
        out.ref_str(strings, b.animation.as_deref().unwrap_or(""));
    }
    if flags & 0x8000 != 0 {
        out.ref_str(strings, &b.filter.as_deref().unwrap_or(""));
    }
    if flags & 0x10000 != 0 {
        out.ref_str(strings, &b.clip_path.as_deref().unwrap_or(""));
    }
    if flags & 0x20000 != 0 {
        out.ref_str(strings, &b.mask_image.as_deref().unwrap_or(""));
    }
    if flags & 0x40000 != 0 {
        out.ref_str(strings, b.transition.as_deref().unwrap_or(""));
    }

    out.u32(meta_flags);
    if meta_flags & 0x2 != 0 {
        out.rect4(&m.clip.unwrap_or([0.0; 4]));
    }
    if meta_flags & 0x4 != 0 {
        out.rect4(&m.clip_corners.unwrap_or([0.0; 4]));
    }
    if meta_flags & 0x8 != 0 {
        out.ref_str(strings, &m.overflow_x);
    }
    if meta_flags & 0x10 != 0 {
        out.ref_str(strings, &m.overflow_y);
    }
    if meta_flags & 0x40 != 0 {
        out.f32(m.scroll_x);
    }
    if meta_flags & 0x80 != 0 {
        out.f32(m.scroll_y);
    }
    if meta_flags & 0x100 != 0 {
        out.f32(m.sticky_left);
    }
    if meta_flags & 0x200 != 0 {
        out.f32(m.sticky_right);
    }
    if meta_flags & 0x1000 != 0 {
        out.rect4(&m.sticky_cb.unwrap_or([0.0; 4]));
    }
    if meta_flags & 0x2000 != 0 {
        out.u32(m.sticky_scroll_dom_id);
    }
    if meta_flags & 0x4000 != 0 {
        out.u32(m.sticky_owner_dom_id);
    }
    if meta_flags & 0x8000 != 0 {
        out.ref_str(strings, m.object_fit.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x10000 != 0 {
        out.ref_str(strings, m.object_position.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x20000 != 0 {
        out.ref_str(strings, m.backdrop_filter.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x40000 != 0 {
        out.ref_str(strings, m.scroll_snap_type.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x80000 != 0 {
        out.ref_str(strings, m.scroll_snap_align.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x200000 != 0 {
        out.u32(m.pseudo_host);
    }
    if meta_flags & 0x400000 != 0 {
        out.u8(m.pseudo_slot);
    }
    if meta_flags & 0x1000000 != 0 {
        out.ref_str(strings, m.aria_role.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x2000000 != 0 {
        out.ref_str(strings, m.aria_label.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x4000000 != 0 {
        out.ref_str(strings, m.role.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x8000000 != 0 {
        out.ref_str(strings, m.aria_live.as_deref().unwrap_or(""));
    }
    if meta_flags & 0x10000000 != 0 {
        out.i32(m.aria_level.unwrap_or(0));
    }

    match &b.kind {
        BoxKind::Text {
            text,
            font_size,
            bold,
            color,
            bg,
            align,
            href,
            nowrap,
            italic,
            underline,
            strike,
            white_space,
            line_clamp,
            ellipsis,
            letter_spacing,
            word_spacing,
            font_family,
            radius,
        } => {
            out.u8(KIND_TEXT);
            let mut kf = 0u32;
            if *bold { kf |= 0x1; }
            if bg.is_some() { kf |= 0x2; }
            if *radius > 0.0 { kf |= 0x4; }
            if href.is_some() { kf |= 0x8; }
            if *nowrap { kf |= 0x10; }
            if white_space != "normal" { kf |= 0x20; }
            if line_clamp.is_some() { kf |= 0x40; }
            if *ellipsis { kf |= 0x80; }
            if letter_spacing.abs() > 1e-4 { kf |= 0x100; }
            if word_spacing.abs() > 1e-4 { kf |= 0x200; }
            if *italic { kf |= 0x400; }
            if *underline { kf |= 0x800; }
            if *strike { kf |= 0x1000; }
            if !font_family.is_empty() { kf |= 0x2000; }
            out.u32(kf);
            out.ref_str(strings, text);
            out.f32(*font_size);
            out.ref_str(strings, color);
            out.ref_str(strings, align);
            if kf & 0x2 != 0 {
                out.ref_str(strings, bg.as_deref().unwrap_or(""));
            }
            if kf & 0x4 != 0 {
                out.f32(*radius);
            }
            if kf & 0x8 != 0 {
                out.ref_str(strings, href.as_deref().unwrap_or(""));
            }
            if kf & 0x20 != 0 {
                out.ref_str(strings, white_space);
            }
            if kf & 0x40 != 0 {
                out.u32(line_clamp.unwrap_or(0) as u32);
            }
            if kf & 0x100 != 0 {
                out.f32(*letter_spacing);
            }
            if kf & 0x200 != 0 {
                out.f32(*word_spacing);
            }
            if kf & 0x2000 != 0 {
                out.ref_str(strings, font_family);
            }
        }
        BoxKind::Block { bg, gradient, radius, border, shadow } => {
            out.u8(KIND_BLOCK);
            let mut kf = 0u32;
            if bg.is_some() { kf |= 0x1; }
            if gradient.is_some() { kf |= 0x2; }
            if border.is_some() { kf |= 0x4; }
            if *shadow { kf |= 0x8; }
            out.u32(kf);
            out.f32(*radius);
            if kf & 0x1 != 0 {
                out.ref_str(strings, bg.as_deref().unwrap_or(""));
            }
            if let Some((a, c)) = gradient {
                out.ref_str(strings, a);
                out.ref_str(strings, c);
            }
            if let Some((color, width)) = border {
                out.ref_str(strings, color);
                out.f32(*width);
            }
        }
        BoxKind::Video { src } => {
            out.u8(KIND_VIDEO);
            out.ref_str(strings, src);
        }
        BoxKind::Frame { src, srcdoc, sandbox } => {
            out.u8(KIND_FRAME);
            let mut kf = 0u32;
            if srcdoc.is_some() { kf |= 0x1; }
            if sandbox.is_some() { kf |= 0x2; }
            out.u32(kf);
            out.ref_str(strings, src);
            if kf & 0x1 != 0 {
                out.ref_str(strings, srcdoc.as_deref().unwrap_or(""));
            }
            if kf & 0x2 != 0 {
                out.ref_str(strings, sandbox.as_deref().unwrap_or(""));
            }
        }
        BoxKind::Canvas { commands } => {
            out.u8(KIND_CANVAS);
            let effective = if commands.trim_start().starts_with('[') {
                commands.as_str()
            } else {
                "[]"
            };
            out.ref_str(strings, effective);
        }
        BoxKind::Image { src, alt } => {
            out.u8(KIND_IMAGE);
            out.ref_str(strings, src);
            out.ref_str(strings, alt);
        }
        BoxKind::Input { input_type, value, placeholder, checked, disabled, bg, color, border, radius } => {
            out.u8(KIND_INPUT);
            let mut kf = 0u32;
            if *checked { kf |= 0x1; }
            if *disabled { kf |= 0x2; }
            if bg.is_some() { kf |= 0x4; }
            if color.is_some() { kf |= 0x8; }
            if border.is_some() { kf |= 0x10; }
            if *radius > 0.0 { kf |= 0x20; }
            out.u32(kf);
            out.ref_str(strings, input_type);
            out.ref_str(strings, value);
            out.ref_str(strings, placeholder);
            if kf & 0x4 != 0 {
                out.ref_str(strings, bg.as_deref().unwrap_or(""));
            }
            if kf & 0x8 != 0 {
                out.ref_str(strings, color.as_deref().unwrap_or(""));
            }
            if kf & 0x10 != 0 {
                out.ref_str(strings, border.as_deref().unwrap_or(""));
            }
            if kf & 0x20 != 0 {
                out.f32(*radius);
            }
        }
        BoxKind::Button { label, disabled, button_type, bg, color, border, radius } => {
            out.u8(KIND_BUTTON);
            let mut kf = 0u32;
            if *disabled { kf |= 0x1; }
            if bg.is_some() { kf |= 0x2; }
            if color.is_some() { kf |= 0x4; }
            if border.is_some() { kf |= 0x8; }
            if *radius > 0.0 { kf |= 0x10; }
            out.u32(kf);
            out.ref_str(strings, label);
            out.ref_str(strings, button_type);
            if kf & 0x2 != 0 {
                out.ref_str(strings, bg.as_deref().unwrap_or(""));
            }
            if kf & 0x4 != 0 {
                out.ref_str(strings, color.as_deref().unwrap_or(""));
            }
            if kf & 0x8 != 0 {
                out.ref_str(strings, border.as_deref().unwrap_or(""));
            }
            if kf & 0x10 != 0 {
                out.f32(*radius);
            }
        }
        BoxKind::Select { value, options, disabled } => {
            out.u8(KIND_SELECT);
            let kf = if *disabled { 0x1u32 } else { 0u32 };
            out.u32(kf);
            out.ref_str(strings, value);
            out.u32(options.len() as u32);
            for (v, label) in options {
                out.ref_str(strings, v);
                out.ref_str(strings, label);
            }
        }
        BoxKind::Svg { view_box, shapes } => {
            out.u8(KIND_SVG);
            out.f32(view_box.0);
            out.f32(view_box.1);
            out.f32(view_box.2);
            out.f32(view_box.3);
            out.u32(shapes.len() as u32);
            for shape in shapes {
                encode_shape(strings, out, shape);
            }
        }
    }
}

impl Scene {
    pub fn empty(width: f32) -> Self {
        Scene {
            width,
            height: 0.0,
            background: "#0d1117".into(),
            boxes: Vec::new(),
        }
    }

    /// Encodes this scene into the compact versioned binary format.
    ///
    /// The layout is documented in `docs/scene_protocol.md`. The encoder is
    /// deterministic: strings are de-duplicated in first-use order and no
    /// hash-map iteration order leaks into the output.
    pub fn to_binary(&self) -> Vec<u8> {
        self.to_binary_with_meta("", "")
    }

    /// Encodes this scene together with optional document metadata (`title`
    /// and `url`) into the versioned binary format. Geometry and paint fields
    /// preserve full `f32` precision (unlike the human-readable JSON API which
    /// rounds some values for compactness).
    pub fn to_binary_with_meta<'a>(&'a self, title: &'a str, url: &'a str) -> Vec<u8> {
        let mut strings = StringTable::new();
        let mut body = BinWriter::new();
        let background_ref = strings.intern(&self.background);
        let title_ref = strings.intern(title);
        let url_ref = strings.intern(url);
        for b in &self.boxes {
            encode_box(&mut strings, &mut body, b);
        }

        let mut out = Vec::with_capacity(
            BINARY_HEADER_LEN + body.buf.len() + strings.strings.len() * 8,
        );
        out.extend_from_slice(&BINARY_MAGIC);
        out.extend_from_slice(&BINARY_VERSION.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        let total_len = (BINARY_HEADER_LEN
            + strings.strings.iter().map(|s| 4 + s.len()).sum::<usize>()
            + body.buf.len()) as u32;
        out.extend_from_slice(&total_len.to_le_bytes());
        out.extend_from_slice(&self.width.to_le_bytes());
        out.extend_from_slice(&self.height.to_le_bytes());
        out.extend_from_slice(&(strings.strings.len() as u32).to_le_bytes());
        out.extend_from_slice(&(self.boxes.len() as u32).to_le_bytes());
        out.extend_from_slice(&background_ref.to_le_bytes());
        out.extend_from_slice(&title_ref.to_le_bytes());
        out.extend_from_slice(&url_ref.to_le_bytes());
        debug_assert_eq!(out.len(), BINARY_HEADER_LEN);
        for s in &strings.strings {
            out.extend_from_slice(&(s.len() as u32).to_le_bytes());
            out.extend_from_slice(s.as_bytes());
        }
        out.extend_from_slice(&body.buf);
        out
    }

    /// Decodes a binary scene payload produced by [`Scene::to_binary`] or
    /// [`Scene::to_binary_with_meta`]. Used by tests and non-Dart embedders;
    /// metadata strings are validated but not represented in [`Scene`].
    pub fn from_binary(data: &[u8]) -> Result<Scene, String> {
        decode_binary_scene(data)
    }

    pub fn to_json(&self) -> String {
        let mut s = String::new();
        s.push_str(&format!(
            "{{\"width\":{:.1},\"height\":{:.1},\"background\":\"{}\",\"boxes\":[",
            self.width,
            self.height,
            escape(&self.background)
        ));
        for (i, b) in self.boxes.iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            s.push_str(&format!(
                "{{\"id\":{},\"domId\":{},\"x\":{:.1},\"y\":{:.1},\"w\":{:.1},\"h\":{:.1},",
                b.id, b.dom_id, b.x, b.y, b.w, b.h
            ));
            if b.opacity < 0.999 {
                s.push_str(&format!("\"opacity\":{:.2},", b.opacity.clamp(0.0, 1.0)));
            }
            if b.fixed {
                s.push_str("\"fixed\":true,");
            }
            if b.sticky {
                s.push_str(&format!(
                    "\"sticky\":true,\"stickyTop\":{:.1},\"stickyBottom\":{:.1},",
                    b.sticky_top, b.sticky_bottom
                ));
            }
            if let Some(anim) = &b.animation {
                s.push_str("\"animation\":");
                s.push_str(anim);
                s.push(',');
            }
            if let Some(filter) = &b.filter {
                if !filter.trim().is_empty() && !filter.eq_ignore_ascii_case("none") {
                    s.push_str(&format!("\"filter\":\"{}\",", escape(filter)));
                }
            }
            if let Some(clip) = &b.clip_path {
                if !clip.trim().is_empty() && !clip.eq_ignore_ascii_case("none") {
                    s.push_str(&format!("\"clipPath\":\"{}\",", escape(clip)));
                }
            }
            if let Some(mask) = &b.mask_image {
                if !mask.trim().is_empty() && !mask.eq_ignore_ascii_case("none") {
                    s.push_str(&format!("\"maskImage\":\"{}\",", escape(mask)));
                }
            }
            if let Some(trans) = &b.transition {
                if !trans.trim().is_empty() {
                    s.push_str("\"transition\":");
                    s.push_str(trans);
                    s.push(',');
                }
            }
            let ident = (b.tf[0] - 1.0).abs() < 1e-4
                && b.tf[1].abs() < 1e-4
                && b.tf[2].abs() < 1e-4
                && (b.tf[3] - 1.0).abs() < 1e-4;
            if !ident {
                s.push_str(&format!(
                    "\"tf\":[{:.4},{:.4},{:.4},{:.4},0.0,0.0],",
                    b.tf[0], b.tf[1], b.tf[2], b.tf[3]
                ));
            }
            if b.z_index != 0 {
                s.push_str(&format!("\"z\":{},", b.z_index));
            }
            if !b.direction.is_empty() && b.direction != "auto" {
                s.push_str(&format!("\"direction\":\"{}\",", escape(&b.direction)));
            }
            if !b.unicode_bidi.is_empty() && b.unicode_bidi != "normal" {
                s.push_str(&format!("\"unicodeBidi\":\"{}\",", escape(&b.unicode_bidi)));
            }
            if let Some(bg) = &b.bg_image {
                if !bg.is_empty() {
                    s.push_str(&format!("\"bgImage\":\"{}\",", escape(bg)));
                }
            }
            if !b.bg_size.is_empty() && b.bg_size != "auto" {
                s.push_str(&format!("\"bgSize\":\"{}\",", escape(&b.bg_size)));
            }
            if !b.bg_position.is_empty() && b.bg_position != "0% 0%" && b.bg_position != "0 0" {
                s.push_str(&format!("\"bgPosition\":\"{}\",", escape(&b.bg_position)));
            }
            if !b.bg_repeat.is_empty() && b.bg_repeat != "repeat" {
                s.push_str(&format!("\"bgRepeat\":\"{}\",", escape(&b.bg_repeat)));
            }
            if !b.blend_mode.is_empty() && b.blend_mode != "normal" {
                s.push_str(&format!("\"blendMode\":\"{}\",", escape(&b.blend_mode)));
            }
            if !b.bg_blend_mode.is_empty() && b.bg_blend_mode != "normal" {
                s.push_str(&format!("\"bgBlendMode\":\"{}\",", escape(&b.bg_blend_mode)));
            }
            if let Some(rc) = b.radius_corners {
                if rc.iter().any(|v| (v - rc[0]).abs() > 0.01) {
                    s.push_str(&format!(
                        "\"radiusCorners\":[{:.1},{:.1},{:.1},{:.1}],",
                        rc[0], rc[1], rc[2], rc[3]
                    ));
                }
            }
            if b.meta.stacking_context {
                s.push_str("\"stackingContext\":true,");
            }
            if let Some(of) = &b.meta.object_fit {
                if !of.is_empty() && of != "fill" {
                    s.push_str(&format!("\"objectFit\":\"{}\",", escape(of)));
                }
            }
            if let Some(op) = &b.meta.object_position {
                if !op.is_empty() && op != "50% 50%" && op != "50%50%" {
                    s.push_str(&format!("\"objectPosition\":\"{}\",", escape(op)));
                }
            }
            if let Some(bf) = &b.meta.backdrop_filter {
                if !bf.trim().is_empty() && !bf.eq_ignore_ascii_case("none") {
                    s.push_str(&format!("\"backdropFilter\":\"{}\",", escape(bf)));
                }
            }
            if let Some(st) = &b.meta.scroll_snap_type {
                if !st.is_empty() && !st.eq_ignore_ascii_case("none") {
                    s.push_str(&format!("\"scrollSnapType\":\"{}\",", escape(st)));
                }
            }
            if let Some(sa) = &b.meta.scroll_snap_align {
                if !sa.is_empty() && !sa.eq_ignore_ascii_case("none") {
                    s.push_str(&format!("\"scrollSnapAlign\":\"{}\",", escape(sa)));
                }
            }
            if b.meta.scroll_snap_stop {
                s.push_str("\"scrollSnapStop\":true,");
            }
            if b.meta.aria_hidden {
                s.push_str("\"ariaHidden\":true,");
            }
            if let Some(role) = &b.meta.aria_role {
                if !role.is_empty() {
                    s.push_str(&format!("\"ariaRole\":\"{}\",", escape(role)));
                }
            }
            if let Some(label) = &b.meta.aria_label {
                if !label.is_empty() {
                    s.push_str(&format!("\"ariaLabel\":\"{}\",", escape(label)));
                }
            }
            if let Some(role) = &b.meta.role {
                if !role.is_empty() {
                    s.push_str(&format!("\"role\":\"{}\",", escape(role)));
                }
            }
            if let Some(live) = &b.meta.aria_live {
                if !live.is_empty() && live != "off" {
                    s.push_str(&format!("\"ariaLive\":\"{}\",", escape(live)));
                }
            }
            if let Some(level) = b.meta.aria_level {
                s.push_str(&format!("\"ariaLevel\":{},", level));
            }
            if let Some(clip) = b.meta.clip {
                s.push_str(&format!(
                    "\"clip\":[{:.1},{:.1},{:.1},{:.1}],",
                    clip[0], clip[1], clip[2], clip[3]
                ));
            }
            if let Some(cc) = b.meta.clip_corners {
                s.push_str(&format!(
                    "\"clipCorners\":[{:.1},{:.1},{:.1},{:.1}],",
                    cc[0], cc[1], cc[2], cc[3]
                ));
            }
            if b.meta.overflow_x != "visible" && !b.meta.overflow_x.is_empty() {
                s.push_str(&format!(
                    "\"overflowX\":\"{}\",",
                    escape(&b.meta.overflow_x)
                ));
            }
            if b.meta.overflow_y != "visible" && !b.meta.overflow_y.is_empty() {
                s.push_str(&format!(
                    "\"overflowY\":\"{}\",",
                    escape(&b.meta.overflow_y)
                ));
            }
            if b.meta.scroll_container {
                s.push_str("\"scrollContainer\":true,");
            }
            if b.meta.scroll_x.abs() > 1e-4 {
                s.push_str(&format!("\"scrollX\":{:.1},", b.meta.scroll_x));
            }
            if b.meta.scroll_y.abs() > 1e-4 {
                s.push_str(&format!("\"scrollY\":{:.1},", b.meta.scroll_y));
            }
            if b.meta.sticky_left.abs() > 1e-4 {
                s.push_str(&format!("\"stickyLeft\":{:.1},", b.meta.sticky_left));
            }
            if b.meta.sticky_right.abs() > 1e-4 {
                s.push_str(&format!("\"stickyRight\":{:.1},", b.meta.sticky_right));
            }
            if b.sticky {
                s.push_str(&format!(
                    "\"stickyTopSet\":{},\"stickyBottomSet\":{},",
                    if b.meta.sticky_top_set { "true" } else { "false" },
                    if b.meta.sticky_bottom_set { "true" } else { "false" }
                ));
                if let Some(cb) = b.meta.sticky_cb {
                    s.push_str(&format!(
                        "\"stickyCB\":[{:.1},{:.1},{:.1},{:.1}],",
                        cb[0], cb[1], cb[2], cb[3]
                    ));
                }
                if b.meta.sticky_scroll_dom_id != 0 {
                    s.push_str(&format!(
                        "\"stickyScroll\":{},",
                        b.meta.sticky_scroll_dom_id
                    ));
                }
                if b.meta.sticky_owner_dom_id != 0 {
                    s.push_str(&format!(
                        "\"stickyOwner\":{},",
                        b.meta.sticky_owner_dom_id
                    ));
                }
            }
            s.push_str("\"kind\":");
            match &b.kind {
                BoxKind::Text {
                    text,
                    font_size,
                    bold,
                    color,
                    bg,
                    align,
                    href,
                    nowrap,
                    italic,
                    underline,
                    strike,
                    white_space,
                    line_clamp,
                    ellipsis,
                    letter_spacing,
                    word_spacing,
                    font_family,
                    radius,
                } => {
                    s.push_str("\"text\",\"text\":\"");
                    s.push_str(&escape(text));
                    s.push_str(&format!(
                        "\",\"fontSize\":{:.1},\"bold\":{},\"color\":\"{}\",\"align\":\"{}\"",
                        font_size,
                        if *bold { "true" } else { "false" },
                        escape(color),
                        escape(align)
                    ));
                    if let Some(bg) = bg {
                        s.push_str(&format!(",\"bg\":\"{}\"", escape(bg)));
                    }
                    if *radius > 0.0 {
                        s.push_str(&format!(",\"radius\":{:.1}", radius));
                    }
                    if let Some(href) = href {
                        s.push_str(&format!(",\"href\":\"{}\"", escape(href)));
                    }
                    if *nowrap {
                        s.push_str(",\"nowrap\":true");
                    }
                    if white_space != "normal" {
                        s.push_str(&format!(",\"whiteSpace\":\"{}\"", escape(white_space)));
                    }
                    if let Some(n) = line_clamp {
                        s.push_str(&format!(",\"maxLines\":{}", n));
                    }
                    if *ellipsis {
                        s.push_str(",\"ellipsis\":true");
                    }
                    if letter_spacing.abs() > 1e-4 {
                        s.push_str(&format!(",\"letterSpacing\":{:.2}", letter_spacing));
                    }
                    if word_spacing.abs() > 1e-4 {
                        s.push_str(&format!(",\"wordSpacing\":{:.2}", word_spacing));
                    }
                    if *italic { s.push_str(",\"italic\":true"); }
                    if *underline { s.push_str(",\"underline\":true"); }
                    if *strike { s.push_str(",\"strike\":true"); }
                    if !font_family.is_empty() {
                        s.push_str(&format!(",\"fontFamily\":\"{}\"", escape(font_family)));
                    }
                }
                BoxKind::Block { bg, gradient, radius, border, shadow } => {
                    s.push_str("\"block\"");
                    if let Some(bg) = bg {
                        s.push_str(&format!(",\"bg\":\"{}\"", escape(bg)));
                    }
                    if let Some((a, b)) = gradient {
                        s.push_str(&format!(
                            ",\"gradient\":[\"{}\",\"{}\"]",
                            escape(a),
                            escape(b)
                        ));
                    }
                    s.push_str(&format!(",\"radius\":{:.1}", radius));
                    if let Some((color, width)) = border {
                        s.push_str(&format!(
                            ",\"border\":\"{}\",\"borderWidth\":{:.1}",
                            escape(color),
                            width
                        ));
                    }
                    if *shadow {
                        s.push_str(",\"shadow\":true");
                    }
                }
                BoxKind::Video { src } => {
                    s.push_str(&format!("\"video\",\"src\":\"{}\"", escape(src)));
                }
                BoxKind::Frame { src, srcdoc, sandbox } => {
                    s.push_str(&format!("\"frame\",\"src\":\"{}\"", escape(src)));
                    if let Some(srcdoc) = srcdoc {
                        s.push_str(&format!(",\"srcdoc\":\"{}\"", escape(srcdoc)));
                    }
                    if let Some(sandbox) = sandbox {
                        s.push_str(&format!(",\"sandbox\":\"{}\"", escape(sandbox)));
                    }
                }
                BoxKind::Canvas { commands } => {
                    s.push_str("\"canvas\",\"commands\":");
                    if commands.trim_start().starts_with('[') {
                        s.push_str(commands);
                    } else {
                        s.push_str("[]");
                    }
                }
                BoxKind::Image { src, alt } => {
                    s.push_str(&format!(
                        "\"image\",\"src\":\"{}\",\"alt\":\"{}\"",
                        escape(src),
                        escape(alt)
                    ));
                }
                BoxKind::Input { input_type, value, placeholder, checked, disabled, bg, color, border, radius } => {
                    s.push_str(&format!(
                        "\"input\",\"inputType\":\"{}\",\"value\":\"{}\",\"placeholder\":\"{}\",\"checked\":{},\"disabled\":{}",
                        escape(input_type),
                        escape(value),
                        escape(placeholder),
                        if *checked { "true" } else { "false" },
                        if *disabled { "true" } else { "false" }
                    ));
                    if let Some(bg) = bg { s.push_str(&format!(",\"bg\":\"{}\"", escape(bg))); }
                    if let Some(color) = color { s.push_str(&format!(",\"color\":\"{}\"", escape(color))); }
                    if let Some(border) = border { s.push_str(&format!(",\"border\":\"{}\"", escape(border))); }
                    if *radius > 0.0 { s.push_str(&format!(",\"radius\":{:.1}", radius)); }
                }
                BoxKind::Button { label, disabled, button_type, bg, color, border, radius } => {
                    s.push_str(&format!(
                        "\"button\",\"label\":\"{}\",\"disabled\":{},\"buttonType\":\"{}\"",
                        escape(label),
                        if *disabled { "true" } else { "false" },
                        escape(button_type)
                    ));
                    if let Some(bg) = bg { s.push_str(&format!(",\"bg\":\"{}\"", escape(bg))); }
                    if let Some(color) = color { s.push_str(&format!(",\"color\":\"{}\"", escape(color))); }
                    if let Some(border) = border { s.push_str(&format!(",\"border\":\"{}\"", escape(border))); }
                    if *radius > 0.0 { s.push_str(&format!(",\"radius\":{:.1}", radius)); }
                }
                BoxKind::Svg { view_box, shapes } => {
                    s.push_str(&format!(
                        "\"svg\",\"viewBox\":[{:.2},{:.2},{:.2},{:.2}],\"shapes\":[",
                        view_box.0, view_box.1, view_box.2, view_box.3
                    ));
                    for (i, sh) in shapes.iter().enumerate() {
                        if i > 0 { s.push(','); }
                        match sh {
                            SvgShape::Path { d, fill, stroke, stroke_width, tf } => {
                                s.push_str(&format!("{{\"t\":\"path\",\"d\":\"{}\"", escape(d)));
                                push_paint(&mut s, fill, stroke, *stroke_width);
                                push_tf(&mut s, tf);
                                s.push('}');
                            }
                            SvgShape::Rect { x, y, w, h, rx, fill, stroke, stroke_width, tf } => {
                                s.push_str(&format!("{{\"t\":\"rect\",\"x\":{:.2},\"y\":{:.2},\"w\":{:.2},\"h\":{:.2},\"rx\":{:.2}", x, y, w, h, rx));
                                push_paint(&mut s, fill, stroke, *stroke_width);
                                push_tf(&mut s, tf);
                                s.push('}');
                            }
                            SvgShape::Circle { cx, cy, r, fill, stroke, stroke_width, tf } => {
                                s.push_str(&format!("{{\"t\":\"circle\",\"cx\":{:.2},\"cy\":{:.2},\"r\":{:.2}", cx, cy, r));
                                push_paint(&mut s, fill, stroke, *stroke_width);
                                push_tf(&mut s, tf);
                                s.push('}');
                            }
                            SvgShape::Line { x1, y1, x2, y2, stroke, stroke_width, tf } => {
                                s.push_str(&format!("{{\"t\":\"line\",\"x1\":{:.2},\"y1\":{:.2},\"x2\":{:.2},\"y2\":{:.2}", x1, y1, x2, y2));
                                if let Some(c) = stroke { s.push_str(&format!(",\"stroke\":\"{}\"", escape(c))); }
                                s.push_str(&format!(",\"sw\":{:.2}", stroke_width));
                                push_tf(&mut s, tf);
                                s.push('}');
                            }
                        }
                    }
                    s.push(']');
                }
                BoxKind::Select { value, options, disabled } => {
                    s.push_str(&format!(
                        "\"select\",\"value\":\"{}\",\"disabled\":{},\"options\":[",
                        escape(value),
                        if *disabled { "true" } else { "false" }
                    ));
                    for (i, (v, label)) in options.iter().enumerate() {
                        if i > 0 {
                            s.push(',');
                        }
                        s.push_str(&format!(
                            "{{\"value\":\"{}\",\"label\":\"{}\"}}",
                            escape(v),
                            escape(label)
                        ));
                    }
                    s.push(']');
                }
            }
            s.push('}');
        }
        s.push_str("]}");
        s
    }

    pub fn video_src(&self) -> Option<&str> {
        self.boxes.iter().find_map(|b| match &b.kind {
            BoxKind::Video { src } => Some(src.as_str()),
            _ => None,
        })
    }
}

// ---------------------------------------------------------------------------
// Binary scene decoder (mirrors the Dart decoder in app/lib/engine/engine.dart)
// ---------------------------------------------------------------------------

struct BinReader<'a> {
    data: &'a [u8],
    pos: usize,
    strings: Vec<String>,
}

impl<'a> BinReader<'a> {
    fn remaining(&self) -> usize {
        self.data.len().saturating_sub(self.pos)
    }

    fn need(&self, n: usize) -> Result<(), String> {
        match self.pos.checked_add(n) {
            Some(end) if end <= self.data.len() => Ok(()),
            _ => Err(format!("truncated scene binary at offset {}", self.pos)),
        }
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        self.need(n)?;
        let start = self.pos;
        self.pos += n;
        Ok(&self.data[start..self.pos])
    }

    fn u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn u16(&mut self) -> Result<u16, String> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn u32(&mut self) -> Result<u32, String> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn i32(&mut self) -> Result<i32, String> {
        let b = self.take(4)?;
        Ok(i32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn f32(&mut self) -> Result<f32, String> {
        let b = self.take(4)?;
        Ok(f32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn rect4(&mut self) -> Result<[f32; 4], String> {
        Ok([self.f32()?, self.f32()?, self.f32()?, self.f32()?])
    }

    fn string_for(&self, idx: u32) -> Result<&str, String> {
        if idx == NONE_REF {
            return Err("unexpected null string reference".into());
        }
        self.strings
            .get(idx as usize)
            .map(|s| s.as_str())
            .ok_or_else(|| format!("string reference {} out of range", idx))
    }

    fn str_ref(&mut self) -> Result<String, String> {
        let idx = self.u32()?;
        Ok(self.string_for(idx)?.to_string())
    }
}

fn decode_binary_scene(data: &[u8]) -> Result<Scene, String> {
    if data.len() < BINARY_HEADER_LEN {
        return Err(format!(
            "truncated scene binary header ({} < {})",
            data.len(),
            BINARY_HEADER_LEN
        ));
    }
    if data[..4] != BINARY_MAGIC {
        return Err("invalid scene binary magic".into());
    }
    let mut r = BinReader {
        data,
        pos: 4,
        strings: Vec::new(),
    };
    let version = r.u16()?;
    if version != BINARY_VERSION {
        return Err(format!("unsupported scene binary version {}", version));
    }
    let flags = r.u16()?;
    if flags != 0 {
        return Err(format!("unsupported scene binary flags {:#x}", flags));
    }
    let total_len = r.u32()? as usize;
    if total_len != data.len() {
        return Err(format!(
            "scene binary length mismatch (header {} != actual {})",
            total_len,
            data.len()
        ));
    }
    let width = r.f32()?;
    let height = r.f32()?;
    let string_count = r.u32()? as usize;
    let box_count = r.u32()? as usize;
    let background_idx = r.u32()?;
    let title_idx = r.u32()?;
    let url_idx = r.u32()?;
    debug_assert_eq!(r.pos, BINARY_HEADER_LEN);

    if string_count > r.remaining() / 4 {
        return Err("string count exceeds payload".into());
    }
    let mut strings = Vec::with_capacity(string_count);
    for _ in 0..string_count {
        let len = r.u32()? as usize;
        let bytes = r.take(len)?;
        let s = std::str::from_utf8(bytes)
            .map_err(|_| "scene binary string table is not valid UTF-8".to_string())?;
        strings.push(s.to_string());
    }
    r.strings = strings;
    let background = r.string_for(background_idx)?.to_string();
    r.string_for(title_idx)?;
    r.string_for(url_idx)?;

    if box_count > r.remaining() / 8 {
        return Err("box count exceeds payload".into());
    }
    let mut boxes = Vec::with_capacity(box_count);
    for _ in 0..box_count {
        boxes.push(decode_box(&mut r)?);
    }
    if r.remaining() != 0 {
        return Err(format!("trailing bytes in scene binary: {}", r.remaining()));
    }
    Ok(Scene {
        width,
        height,
        background,
        boxes,
    })
}

fn decode_shape_paint(
    r: &mut BinReader<'_>,
    flags: u32,
) -> Result<(Option<String>, Option<String>, [f32; 6], f32), String> {
    let fill = if flags & 0x1 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let stroke = if flags & 0x2 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let tf = if flags & 0x4 != 0 {
        [
            r.f32()?,
            r.f32()?,
            r.f32()?,
            r.f32()?,
            r.f32()?,
            r.f32()?,
        ]
    } else {
        [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
    };
    let sw = r.f32()?;
    Ok((fill, stroke, tf, sw))
}

fn decode_shape(r: &mut BinReader<'_>) -> Result<SvgShape, String> {
    let tag = r.u8()?;
    let flags = r.u32()?;
    if flags & !SHAPE_FLAGS_MASK != 0 {
        return Err(format!("unknown svg shape flags {:#x}", flags));
    }
    match tag {
        SHAPE_PATH => {
            let d = r.str_ref()?;
            let (fill, stroke, tf, stroke_width) = decode_shape_paint(r, flags)?;
            Ok(SvgShape::Path { d, fill, stroke, stroke_width, tf })
        }
        SHAPE_RECT => {
            let x = r.f32()?;
            let y = r.f32()?;
            let w = r.f32()?;
            let h = r.f32()?;
            let rx = r.f32()?;
            let (fill, stroke, tf, stroke_width) = decode_shape_paint(r, flags)?;
            Ok(SvgShape::Rect { x, y, w, h, rx, fill, stroke, stroke_width, tf })
        }
        SHAPE_CIRCLE => {
            let cx = r.f32()?;
            let cy = r.f32()?;
            let rad = r.f32()?;
            let (fill, stroke, tf, stroke_width) = decode_shape_paint(r, flags)?;
            Ok(SvgShape::Circle { cx, cy, r: rad, fill, stroke, stroke_width, tf })
        }
        SHAPE_LINE => {
            let x1 = r.f32()?;
            let y1 = r.f32()?;
            let x2 = r.f32()?;
            let y2 = r.f32()?;
            let (fill, stroke, tf, stroke_width) = decode_shape_paint(r, flags)?;
            if fill.is_some() {
                return Err("svg line shape cannot carry fill".into());
            }
            Ok(SvgShape::Line { x1, y1, x2, y2, stroke, stroke_width, tf })
        }
        other => Err(format!("unknown svg shape tag {}", other)),
    }
}

fn decode_box(r: &mut BinReader<'_>) -> Result<SceneBox, String> {
    let flags = r.u32()?;
    if flags & !BOX_FLAGS_MASK != 0 {
        return Err(format!("unknown box flags {:#x}", flags));
    }
    let id = r.u32()?;
    let dom_id = r.u32()?;
    let x = r.f32()?;
    let y = r.f32()?;
    let w = r.f32()?;
    let h = r.f32()?;
    let opacity = if flags & 0x1 != 0 { r.f32()? } else { 1.0 };
    let fixed = flags & 0x2 != 0;
    let sticky = flags & 0x4 != 0;
    let (sticky_top, sticky_bottom) = if sticky {
        (r.f32()?, r.f32()?)
    } else {
        (0.0, 0.0)
    };
    let tf = if flags & 0x8 != 0 {
        let a = r.f32()?;
        let b = r.f32()?;
        let c = r.f32()?;
        let d = r.f32()?;
        [a, b, c, d, 0.0, 0.0]
    } else {
        [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
    };
    let z_index = if flags & 0x10 != 0 { r.i32()? } else { 0 };
    let direction = if flags & 0x20 != 0 {
        r.str_ref()?
    } else {
        String::new()
    };
    let unicode_bidi = if flags & 0x40 != 0 {
        r.str_ref()?
    } else {
        "normal".to_string()
    };
    let bg_image = if flags & 0x80 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let bg_size = if flags & 0x100 != 0 {
        r.str_ref()?
    } else {
        "auto".to_string()
    };
    let bg_position = if flags & 0x200 != 0 {
        r.str_ref()?
    } else {
        "0% 0%".to_string()
    };
    let bg_repeat = if flags & 0x400 != 0 {
        r.str_ref()?
    } else {
        "repeat".to_string()
    };
    let blend_mode = if flags & 0x800 != 0 {
        r.str_ref()?
    } else {
        "normal".to_string()
    };
    let bg_blend_mode = if flags & 0x1000 != 0 {
        r.str_ref()?
    } else {
        "normal".to_string()
    };
    let radius_corners = if flags & 0x2000 != 0 {
        Some(r.rect4()?)
    } else {
        None
    };
    let animation = if flags & 0x4000 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let filter = if flags & 0x8000 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let clip_path = if flags & 0x10000 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let mask_image = if flags & 0x20000 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };
    let transition = if flags & 0x40000 != 0 {
        Some(r.str_ref()?)
    } else {
        None
    };

    let meta_flags = r.u32()?;
    if meta_flags & !META_FLAGS_MASK != 0 {
        return Err(format!("unknown box meta flags {:#x}", meta_flags));
    }
    let mut meta = BoxMeta::default();
    meta.stacking_context = meta_flags & 0x1 != 0;
    if meta_flags & 0x2 != 0 {
        meta.clip = Some(r.rect4()?);
    }
    if meta_flags & 0x4 != 0 {
        meta.clip_corners = Some(r.rect4()?);
    }
    if meta_flags & 0x8 != 0 {
        meta.overflow_x = r.str_ref()?;
    }
    if meta_flags & 0x10 != 0 {
        meta.overflow_y = r.str_ref()?;
    }
    meta.scroll_container = meta_flags & 0x20 != 0;
    if meta_flags & 0x40 != 0 {
        meta.scroll_x = r.f32()?;
    }
    if meta_flags & 0x80 != 0 {
        meta.scroll_y = r.f32()?;
    }
    if meta_flags & 0x100 != 0 {
        meta.sticky_left = r.f32()?;
    }
    if meta_flags & 0x200 != 0 {
        meta.sticky_right = r.f32()?;
    }
    meta.sticky_top_set = meta_flags & 0x400 != 0;
    meta.sticky_bottom_set = meta_flags & 0x800 != 0;
    if meta_flags & 0x1000 != 0 {
        meta.sticky_cb = Some(r.rect4()?);
    }
    if meta_flags & 0x2000 != 0 {
        meta.sticky_scroll_dom_id = r.u32()?;
    }
    if meta_flags & 0x4000 != 0 {
        meta.sticky_owner_dom_id = r.u32()?;
    }
    if meta_flags & 0x8000 != 0 {
        meta.object_fit = Some(r.str_ref()?);
    }
    if meta_flags & 0x10000 != 0 {
        meta.object_position = Some(r.str_ref()?);
    }
    if meta_flags & 0x20000 != 0 {
        meta.backdrop_filter = Some(r.str_ref()?);
    }
    if meta_flags & 0x40000 != 0 {
        meta.scroll_snap_type = Some(r.str_ref()?);
    }
    if meta_flags & 0x80000 != 0 {
        meta.scroll_snap_align = Some(r.str_ref()?);
    }
    meta.scroll_snap_stop = meta_flags & 0x100000 != 0;
    if meta_flags & 0x200000 != 0 {
        meta.pseudo_host = r.u32()?;
    }
    if meta_flags & 0x400000 != 0 {
        meta.pseudo_slot = r.u8()?;
    }
    meta.aria_hidden = meta_flags & 0x800000 != 0;
    if meta_flags & 0x1000000 != 0 {
        meta.aria_role = Some(r.str_ref()?);
    }
    if meta_flags & 0x2000000 != 0 {
        meta.aria_label = Some(r.str_ref()?);
    }
    if meta_flags & 0x4000000 != 0 {
        meta.role = Some(r.str_ref()?);
    }
    if meta_flags & 0x8000000 != 0 {
        meta.aria_live = Some(r.str_ref()?);
    }
    if meta_flags & 0x10000000 != 0 {
        meta.aria_level = Some(r.i32()?);
    }

    let kind_tag = r.u8()?;
    let kind = match kind_tag {
        KIND_TEXT => {
            let kf = r.u32()?;
            if kf & !TEXT_FLAGS_MASK != 0 {
                return Err(format!("unknown text box flags {:#x}", kf));
            }
            let text = r.str_ref()?;
            let font_size = r.f32()?;
            let color = r.str_ref()?;
            let align = r.str_ref()?;
            let bg = if kf & 0x2 != 0 { Some(r.str_ref()?) } else { None };
            let radius = if kf & 0x4 != 0 { r.f32()? } else { 0.0 };
            let href = if kf & 0x8 != 0 { Some(r.str_ref()?) } else { None };
            let white_space = if kf & 0x20 != 0 {
                r.str_ref()?
            } else {
                "normal".to_string()
            };
            let line_clamp = if kf & 0x40 != 0 {
                Some(r.u32()? as usize)
            } else {
                None
            };
            let letter_spacing = if kf & 0x100 != 0 { r.f32()? } else { 0.0 };
            let word_spacing = if kf & 0x200 != 0 { r.f32()? } else { 0.0 };
            let font_family = if kf & 0x2000 != 0 {
                r.str_ref()?
            } else {
                String::new()
            };
            BoxKind::Text {
                text,
                font_size,
                bold: kf & 0x1 != 0,
                color,
                bg,
                align,
                href,
                nowrap: kf & 0x10 != 0,
                italic: kf & 0x400 != 0,
                underline: kf & 0x800 != 0,
                strike: kf & 0x1000 != 0,
                white_space,
                line_clamp,
                ellipsis: kf & 0x80 != 0,
                letter_spacing,
                word_spacing,
                font_family,
                radius,
            }
        }
        KIND_BLOCK => {
            let kf = r.u32()?;
            if kf & !BLOCK_FLAGS_MASK != 0 {
                return Err(format!("unknown block box flags {:#x}", kf));
            }
            let radius = r.f32()?;
            let bg = if kf & 0x1 != 0 { Some(r.str_ref()?) } else { None };
            let gradient = if kf & 0x2 != 0 {
                Some((r.str_ref()?, r.str_ref()?))
            } else {
                None
            };
            let border = if kf & 0x4 != 0 {
                Some((r.str_ref()?, r.f32()?))
            } else {
                None
            };
            BoxKind::Block {
                bg,
                gradient,
                radius,
                border,
                shadow: kf & 0x8 != 0,
            }
        }
        KIND_VIDEO => BoxKind::Video { src: r.str_ref()? },
        KIND_FRAME => {
            let kf = r.u32()?;
            if kf & !FRAME_FLAGS_MASK != 0 {
                return Err(format!("unknown frame box flags {:#x}", kf));
            }
            let src = r.str_ref()?;
            let srcdoc = if kf & 0x1 != 0 { Some(r.str_ref()?) } else { None };
            let sandbox = if kf & 0x2 != 0 { Some(r.str_ref()?) } else { None };
            BoxKind::Frame { src, srcdoc, sandbox }
        }
        KIND_CANVAS => BoxKind::Canvas { commands: r.str_ref()? },
        KIND_IMAGE => {
            let src = r.str_ref()?;
            let alt = r.str_ref()?;
            BoxKind::Image { src, alt }
        }
        KIND_INPUT => {
            let kf = r.u32()?;
            if kf & !INPUT_FLAGS_MASK != 0 {
                return Err(format!("unknown input box flags {:#x}", kf));
            }
            let input_type = r.str_ref()?;
            let value = r.str_ref()?;
            let placeholder = r.str_ref()?;
            let bg = if kf & 0x4 != 0 { Some(r.str_ref()?) } else { None };
            let color = if kf & 0x8 != 0 { Some(r.str_ref()?) } else { None };
            let border = if kf & 0x10 != 0 { Some(r.str_ref()?) } else { None };
            let radius = if kf & 0x20 != 0 { r.f32()? } else { 0.0 };
            BoxKind::Input {
                input_type,
                value,
                placeholder,
                checked: kf & 0x1 != 0,
                disabled: kf & 0x2 != 0,
                bg,
                color,
                border,
                radius,
            }
        }
        KIND_BUTTON => {
            let kf = r.u32()?;
            if kf & !BUTTON_FLAGS_MASK != 0 {
                return Err(format!("unknown button box flags {:#x}", kf));
            }
            let label = r.str_ref()?;
            let button_type = r.str_ref()?;
            let bg = if kf & 0x2 != 0 { Some(r.str_ref()?) } else { None };
            let color = if kf & 0x4 != 0 { Some(r.str_ref()?) } else { None };
            let border = if kf & 0x8 != 0 { Some(r.str_ref()?) } else { None };
            let radius = if kf & 0x10 != 0 { r.f32()? } else { 0.0 };
            BoxKind::Button {
                label,
                disabled: kf & 0x1 != 0,
                button_type,
                bg,
                color,
                border,
                radius,
            }
        }
        KIND_SELECT => {
            let kf = r.u32()?;
            if kf & !SELECT_FLAGS_MASK != 0 {
                return Err(format!("unknown select box flags {:#x}", kf));
            }
            let value = r.str_ref()?;
            let count = r.u32()? as usize;
            if count > r.remaining() / 8 {
                return Err("select option count exceeds payload".into());
            }
            let mut options = Vec::with_capacity(count);
            for _ in 0..count {
                options.push((r.str_ref()?, r.str_ref()?));
            }
            BoxKind::Select {
                value,
                options,
                disabled: kf & 0x1 != 0,
            }
        }
        KIND_SVG => {
            let view_box = (r.f32()?, r.f32()?, r.f32()?, r.f32()?);
            let count = r.u32()? as usize;
            if count > r.remaining() / 8 {
                return Err("svg shape count exceeds payload".into());
            }
            let mut shapes = Vec::with_capacity(count);
            for _ in 0..count {
                shapes.push(decode_shape(r)?);
            }
            BoxKind::Svg { view_box, shapes }
        }
        other => return Err(format!("unknown box kind tag {}", other)),
    };

    Ok(SceneBox {
        id,
        dom_id,
        x,
        y,
        w,
        h,
        opacity,
        tf,
        sticky,
        sticky_top,
        sticky_bottom,
        animation,
        filter,
        clip_path,
        mask_image,
        transition,
        fixed,
        z_index,
        direction,
        unicode_bidi,
        bg_image,
        bg_size,
        bg_position,
        bg_repeat,
        blend_mode,
        bg_blend_mode,
        radius_corners,
        meta,
        kind,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base_box(id: u32, kind: BoxKind) -> SceneBox {
        SceneBox {
            id,
            dom_id: id + 100,
            x: 1.5,
            y: 2.5,
            w: 100.0,
            h: 40.0,
            opacity: 1.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
            sticky: false,
            sticky_top: 0.0,
            sticky_bottom: 0.0,
            animation: None,
            filter: None,
            clip_path: None,
            mask_image: None,
            transition: None,
            fixed: false,
            z_index: 0,
            direction: String::new(),
            unicode_bidi: "normal".into(),
            bg_image: None,
            bg_size: "auto".into(),
            bg_position: "0% 0%".into(),
            bg_repeat: "repeat".into(),
            blend_mode: "normal".into(),
            bg_blend_mode: "normal".into(),
            radius_corners: None,
            meta: BoxMeta::default(),
            kind,
        }
    }

    fn rich_scene() -> Scene {
        let mut text = base_box(
            1,
            BoxKind::Text {
                text: "Hello & <world>".into(),
                font_size: 18.5,
                bold: true,
                color: "#112233".into(),
                bg: Some("#fefefe".into()),
                align: "center".into(),
                href: Some("https://example.test/a?b=1".into()),
                nowrap: true,
                italic: true,
                underline: true,
                strike: true,
                white_space: "pre-wrap".into(),
                line_clamp: Some(3),
                ellipsis: true,
                letter_spacing: 0.5,
                word_spacing: 1.25,
                font_family: "Inter".into(),
                radius: 7.0,
            },
        );
        text.opacity = 0.5;
        text.tf = [1.25, 0.5, -0.25, 1.5, 0.0, 0.0];
        text.fixed = true;
        text.z_index = 12;
        text.direction = "rtl".into();
        text.unicode_bidi = "isolate".into();
        text.bg_image = Some("https://example.test/bg.png".into());
        text.bg_size = "cover".into();
        text.bg_position = "center".into();
        text.bg_repeat = "no-repeat".into();
        text.blend_mode = "multiply".into();
        text.bg_blend_mode = "screen".into();
        text.radius_corners = Some([1.0, 2.0, 3.0, 4.0]);
        text.animation = Some("{\"duration\":100.0,\"frames\":[]}".into());
        text.filter = Some("blur(2px)".into());
        text.clip_path = Some("inset(1px)".into());
        text.mask_image = Some("linear-gradient(black, transparent)".into());
        text.transition = Some("{\"duration\":50.0,\"properties\":[\"opacity\"]}".into());

        let mut block = base_box(
            2,
            BoxKind::Block {
                bg: Some("#010203".into()),
                gradient: Some(("#000000".into(), "#ffffff".into())),
                radius: 6.5,
                border: Some(("#00ff00".into(), 2.5)),
                shadow: true,
            },
        );
        block.sticky = true;
        block.sticky_top = 8.0;
        block.sticky_bottom = 4.0;
        block.meta = BoxMeta {
            stacking_context: true,
            clip: Some([1.0, 2.0, 300.0, 200.0]),
            clip_corners: Some([4.0, 8.0, 12.0, 16.0]),
            overflow_x: "auto".into(),
            overflow_y: "scroll".into(),
            scroll_container: true,
            scroll_x: 12.5,
            scroll_y: 34.5,
            sticky_left: 2.0,
            sticky_right: 5.0,
            sticky_top_set: true,
            sticky_bottom_set: true,
            sticky_cb: Some([0.0, 0.0, 300.0, 400.0]),
            sticky_scroll_dom_id: 42,
            sticky_owner_dom_id: 43,
            object_fit: Some("cover".into()),
            object_position: Some("10% 20%".into()),
            backdrop_filter: Some("blur(4px)".into()),
            scroll_snap_type: Some("x mandatory".into()),
            scroll_snap_align: Some("start center".into()),
            scroll_snap_stop: true,
            pseudo_host: 77,
            pseudo_slot: 2,
            aria_role: Some("button".into()),
            aria_label: Some("Close dialog".into()),
            aria_hidden: true,
            role: Some("dialog".into()),
            aria_live: Some("polite".into()),
            aria_level: Some(2),
        };

        let frame = base_box(
            3,
            BoxKind::Frame {
                src: "https://example.test/frame".into(),
                srcdoc: Some("<p>inside</p>".into()),
                sandbox: Some("allow-scripts".into()),
            },
        );
        let canvas = base_box(
            4,
            BoxKind::Canvas {
                commands: "[{\"op\":\"fillRect\",\"x\":1}]".into(),
            },
        );
        let image = base_box(
            5,
            BoxKind::Image {
                src: "https://example.test/i.png".into(),
                alt: "A picture".into(),
            },
        );
        let video = base_box(
            6,
            BoxKind::Video {
                src: "https://example.test/v.mp4".into(),
            },
        );
        let input = base_box(
            7,
            BoxKind::Input {
                input_type: "checkbox".into(),
                value: "on".into(),
                placeholder: "Pick".into(),
                checked: true,
                disabled: true,
                bg: Some("#eeeeee".into()),
                color: Some("#111111".into()),
                border: Some("#222222".into()),
                radius: 3.0,
            },
        );
        let button = base_box(
            8,
            BoxKind::Button {
                label: "Submit".into(),
                disabled: true,
                button_type: "submit".into(),
                bg: Some("#336699".into()),
                color: Some("#ffffff".into()),
                border: Some("#000000".into()),
                radius: 4.0,
            },
        );
        let select = base_box(
            9,
            BoxKind::Select {
                value: "b".into(),
                options: vec![("a".into(), "Alpha".into()), ("b".into(), "Beta".into())],
                disabled: true,
            },
        );
        let svg = base_box(
            10,
            BoxKind::Svg {
                view_box: (0.0, 0.0, 24.0, 24.0),
                shapes: vec![
                    SvgShape::Path {
                        d: "M0 0 L10 10 Z".into(),
                        fill: Some("#f00".into()),
                        stroke: Some("#00f".into()),
                        stroke_width: 1.5,
                        tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
                    },
                    SvgShape::Rect {
                        x: 1.0,
                        y: 2.0,
                        w: 3.0,
                        h: 4.0,
                        rx: 0.5,
                        fill: Some("#0f0".into()),
                        stroke: None,
                        stroke_width: 0.0,
                        tf: [1.0, 0.0, 0.0, 1.0, 2.0, 3.0],
                    },
                    SvgShape::Circle {
                        cx: 5.0,
                        cy: 6.0,
                        r: 7.0,
                        fill: None,
                        stroke: Some("#fff".into()),
                        stroke_width: 2.0,
                        tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
                    },
                    SvgShape::Line {
                        x1: 0.0,
                        y1: 1.0,
                        x2: 2.0,
                        y2: 3.0,
                        stroke: Some("#333".into()),
                        stroke_width: 0.75,
                        tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
                    },
                ],
            },
        );

        Scene {
            width: 390.0,
            height: 844.5,
            background: "#0d1117".into(),
            boxes: vec![text, block, frame, canvas, image, input, button, select, svg, video],
        }
    }

    #[test]
    fn binary_scene_encoder_is_deterministic_and_roundtrips_shape() {
        let scene = rich_scene();
        let bytes1 = scene.to_binary();
        let bytes2 = scene.to_binary();
        assert_eq!(bytes1, bytes2);
        assert_eq!(&bytes1[..4], &BINARY_MAGIC);
        assert_eq!(u16::from_le_bytes([bytes1[4], bytes1[5]]), BINARY_VERSION);
        assert_eq!(u16::from_le_bytes([bytes1[6], bytes1[7]]), 0);
        let total = u32::from_le_bytes([bytes1[8], bytes1[9], bytes1[10], bytes1[11]]) as usize;
        assert_eq!(total, bytes1.len());
        assert_eq!(
            u32::from_le_bytes([bytes1[24], bytes1[25], bytes1[26], bytes1[27]]) as usize,
            scene.boxes.len()
        );
        let decoded = Scene::from_binary(&bytes1).expect("decode binary scene");
        assert_eq!(decoded, scene);
    }

    #[test]
    fn binary_scene_metadata_strings_and_dedup() {
        let scene = rich_scene();
        let bytes = scene.to_binary_with_meta("Demo title", "https://example.test/page");
        let decoded = Scene::from_binary(&bytes).expect("decode with metadata");
        assert_eq!(decoded, scene);
        // The raw UTF-8 strings are stored once in the string table.
        let haystack = &bytes[BINARY_HEADER_LEN..];
        let needle = b"https://example.test/frame";
        let count = haystack
            .windows(needle.len())
            .filter(|w| *w == needle)
            .count();
        assert_eq!(count, 1);
        let title = b"Demo title";
        assert!(haystack.windows(title.len()).any(|w| w == title));
        let url = b"https://example.test/page";
        assert!(haystack.windows(url.len()).any(|w| w == url));
    }

    #[test]
    fn binary_scene_rejects_truncated_and_invalid_payloads() {
        let scene = rich_scene();
        let bytes = scene.to_binary();
        for cut in [0usize, 1, 4, 20, BINARY_HEADER_LEN - 1, BINARY_HEADER_LEN, 64, bytes.len() - 1] {
            assert!(
                Scene::from_binary(&bytes[..cut]).is_err(),
                "truncated prefix {} should fail",
                cut
            );
        }

        let mut bad = bytes.clone();
        bad[0] = b'X';
        assert!(Scene::from_binary(&bad).is_err(), "bad magic");

        let mut bad = bytes.clone();
        bad[4] = 2;
        assert!(Scene::from_binary(&bad).is_err(), "bad version");

        let mut bad = bytes.clone();
        bad[6] = 1;
        assert!(Scene::from_binary(&bad).is_err(), "bad flags");

        let mut bad = bytes.clone();
        let wrong = (bytes.len() - 1) as u32;
        bad[8..12].copy_from_slice(&wrong.to_le_bytes());
        assert!(Scene::from_binary(&bad).is_err(), "length mismatch");

        let mut bad = bytes.clone();
        bad.push(0);
        assert!(Scene::from_binary(&bad).is_err(), "trailing byte");

        let mut bad = bytes.clone();
        bad[28..32].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Scene::from_binary(&bad).is_err(), "null background ref");

        let mut bad = bytes.clone();
        bad[28..32].copy_from_slice(&(99_999u32).to_le_bytes());
        assert!(Scene::from_binary(&bad).is_err(), "out of range ref");

        let mut bad = bytes.clone();
        bad[24..28].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Scene::from_binary(&bad).is_err(), "huge box count");

        let mut bad = bytes.clone();
        bad[20..24].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Scene::from_binary(&bad).is_err(), "huge string count");

        // Corrupt the kind tag of the last (video) box: it is immediately
        // followed by a single u32 string reference at the end of the payload.
        let mut bad = bytes.clone();
        let kind_pos = bad.len() - 5;
        bad[kind_pos] = 250;
        assert!(Scene::from_binary(&bad).is_err(), "invalid kind tag");

        // Corrupt a float to NaN? NaN is accepted as f32; just ensure empty
        // bytes and empty scene roundtrip separately.
        let empty = Scene::empty(320.0);
        let empty_bytes = empty.to_binary();
        assert_eq!(Scene::from_binary(&empty_bytes).unwrap(), empty);
    }

    #[test]
    fn json_api_remains_unchanged() {
        let scene = rich_scene();
        let json = scene.to_json();
        assert!(json.starts_with("{\"width\":390.0,\"height\":844.5,"));
        assert!(json.contains("\"kind\":\"text\""));
        assert!(json.contains("\"kind\":\"svg\""));
        assert!(json.contains("\"ariaLabel\":\"Close dialog\""));
        assert!(json.contains("\"maskImage\":\"linear-gradient(black, transparent)\""));
    }
}
